# frozen_string_literal: true

require "cgi"
require "json"
require "securerandom"
require "uri"

module Lyn
  # Lyn Studio's request profiler: the last requests of this process with their route, parameters, headers, user,
  # response and SQL (each statement, its bindings, rows and time). Secrets are redacted before an entry is kept:
  # cookies and authorization headers, values under keys such as password or token, server function arguments by
  # their parameter names, and the SQL bindings that go to such a column or look like a password hash. What can't be
  # parsed (cut-off JSON, a URL, a page) is redacted as text, and a value redacted in one place is redacted wherever
  # else the entry repeats it: the path, a header, an error message, SQL. (lyn-php: Profiler)
  class RequestProfiler
    MAX_ENTRIES = 100
    MAX_BODY_CHARS = 4096
    MASK = "••••••••"
    REDACT_HEADERS = %w[cookie set-cookie authorization x-csrf-token x-api-key proxy-authorization].freeze
    # (compared with a name's letters and digits only: apiKey, api_key and api-key are one)
    REDACT_KEYS = %w[password passwd pwd passphrase secret token apikey privatekey credential authorization creditcard
                     cardnumber cvv].freeze
    # A password hash, or a signed token, says what it is wherever it is
    HASH_OR_TOKEN = /\$(?:2[abxy]|argon2(?:id?|d))\$[^\s"'<>&]+|\bpbkdf2[_:$-][^\s"'<>&]+|\beyJ[\w-]+\.[\w-]+(?:\.[\w-]*)?/

    def initialize
      @entries = []
      @mutex = Mutex.new
    end

    # A request as the app answered it. queries: what Lyn::Db ran for it; route: {kind, pattern, handler, params};
    # param_names: a callable giving a server function's parameter names (nil when unknown)
    def record(req:, res:, duration_ms:, queries: [], route: nil, error: nil, user: nil, impersonating: false, param_names: nil)
      secrets = {}
      collect_secrets(req.query, nil, secrets)
      collect_secrets(route["params"], nil, secrets) if route
      body = extract_body(req, secrets)
      rpc = nil
      if body.is_a?(Hash) && (body.key?("fn") || body.key?("batch"))
        body = redact_rpc(body, secrets, param_names)
        rpc = body
      end
      seen = method(:forget).curry[secrets]
      res_body = res.body.is_a?(Array) ? res.body.join : nil # (a stream is never read here)
      entry = {
        "id" => SecureRandom.hex(4),
        "time" => Time.now.strftime("%H:%M:%S"),
        "timestamp" => Time.now.to_f,
        "method" => req.method.to_s,
        "uri" => redact_text(req.query_string.to_s.empty? ? req.path.to_s : "#{req.path}?#{req.query_string}", secrets),
        "path" => seen.(req.path.to_s),
        "ip" => req.remote_ip.to_s,
        "status" => res.status.to_i,
        "durationMs" => duration_ms.round(2),
        "memoryMb" => memory_mb,
        "route" => route && seen.(sanitize(route)),
        "params" => {
          "query" => seen.(sanitize(req.query)),
          "route" => seen.(sanitize(route ? route["params"] || {} : {})),
          "body" => body.is_a?(String) ? redact_text(body, secrets) : seen.(body),
          "rpc" => seen.(rpc)
        },
        "headers" => redact_headers(req.headers, secrets),
        "context" => { "user" => user_summary(user), "isImpersonating" => impersonating, "values" => {} },
        "response" => {
          "status" => res.status.to_i,
          "size" => res_body ? res_body.bytesize : 0, # (a stream's length isn't known)
          "headers" => redact_headers(res.headers, secrets),
          "preview" => res_body && preview(res_body, res.headers["content-type"].to_s, secrets)
        },
        "queryCount" => queries.length,
        "totalSqlMs" => queries.sum { |q| q["durationMs"].to_f }.round(2),
        "queries" => queries.first(50).map { |q| redact_query(q, secrets) },
        "error" => error && redact_text(error.to_s, secrets)
      }
      @mutex.synchronize do
        @entries.unshift(entry)
        @entries.pop while @entries.length > MAX_ENTRIES
      end
      entry
    end

    def entries
      @mutex.synchronize { @entries.dup }
    end

    def clear!
      @mutex.synchronize { @entries.clear }
      true
    end

    private

    def memory_mb
      kb = File.read("/proc/self/status")[/VmRSS:\s+(\d+)/, 1] if File.readable?("/proc/self/status")
      kb ? (kb.to_i / 1024.0).round(2) : (GC.stat[:heap_live_slots].to_i * 40 / 1_048_576.0).round(2)
    rescue StandardError
      0
    end

    def user_summary(user)
      return nil unless user.is_a?(Hash)
      out = user.transform_keys(&:to_s).slice("id", "name", "fullName", "email", "role", "status")
      out.empty? ? nil : out
    end

    def extract_body(req, secrets)
      raw = req.raw_body.to_s
      return nil if raw.strip.empty?
      type = req.content_type.to_s.downcase
      if type.include?("json") || raw.lstrip.start_with?("{", "[")
        data = begin
          JSON.parse(raw)
        rescue JSON::ParserError
          nil
        end
        if data.is_a?(Hash) || data.is_a?(Array)
          collect_secrets(data, nil, secrets)
          return sanitize(data)
        end
      end
      if type.include?("application/x-www-form-urlencoded")
        form = URI.decode_www_form(raw).to_h
        collect_secrets(form, nil, secrets)
        return sanitize(form)
      end
      return "(multipart body, #{raw.bytesize} bytes)" if type.include?("multipart/")
      text = forget(secrets, utf8(raw)) # before the cut, which could leave half a secret
      text.length > MAX_BODY_CHARS ? "#{text[0, MAX_BODY_CHARS]}… (truncated)" : text
    rescue StandardError
      nil
    end

    def preview(body, type, secrets)
      return nil if body.empty?
      if type.include?("json") || body.lstrip.start_with?("{", "[")
        data = JSON.parse(body) rescue nil
        # (an answer may repeat a body that couldn't be read, so the texts in it are looked through as well)
        return redact_texts(sanitize(data), secrets) if data.is_a?(Hash) || data.is_a?(Array)
      end
      text = forget(secrets, utf8(body))
      redact_text(text.length > 512 ? "#{text[0, 512]}…" : text, secrets)
    end

    # Takes out the values redacted elsewhere in this request (not ones so short that they are in every text)
    def forget(secrets, value)
      case value
      when Hash then value.to_h { |k, v| [k, forget(secrets, v)] }
      when Array then value.map { |v| forget(secrets, v) }
      when String
        value = utf8(value).gsub(HASH_OR_TOKEN, MASK)
        value = value.gsub(%r{(://[^/\s:@"]*:)[^/\s@"]+@}) { "#{$1}#{MASK}@" } # (a connection's URL in an error message)
        forms = secrets.keys.select { |s| s.length >= 4 }.flat_map do |s|
          [s, JSON.generate(s)[1...-1], URI.encode_www_form_component(s), URI.encode_uri_component(s), CGI.escapeHTML(s)]
        end
        forms.empty? ? value : value.gsub(Regexp.union(forms.uniq.sort_by { |s| -s.length }), MASK)
      else value
      end
    end

    def redact_texts(value, secrets)
      case value
      when Hash then value.to_h { |k, v| [k, redact_texts(v, secrets)] }
      when Array then value.map { |v| redact_texts(v, secrets) }
      when String then redact_text(value, secrets)
      else value
      end
    end

    # Redacts the values of sensitive names in text that isn't parsed: JSON that is cut off or broken, a hash as Ruby
    # prints it, a form or a URL's query, a page's fields, and password hashes and signed tokens anywhere
    def redact_text(text, secrets)
      text = forget(secrets, utf8(text))
      mask = ->(m) { sensitive?(decoded(m[:key])) ? "#{m[:before]}#{MASK}" : m[0] }
      # "password": "abc or password: "abc, whose end may be missing
      text = text.gsub(/(?<before>(?:"(?<key>(?:[^"\\]|\\.)*+)"\s*(?::|=>)|\b(?<key>\w+):)\s*)(?:"(?:[^"\\]|\\.)*+"?|[^\s,}\]"\[{:]+)/m) { mask.($~) }
      # "tokens": [... or "args": [...: where it ends isn't known, and arguments go by position. All that follows goes
      text.scan(/"(?:[^"\\]|\\.)*+"\s*(?::|=>)\s*[\[{]/m) do |list|
        ends = $~.end(0)
        key = list[/\A"((?:[^"\\]|\\.)*+)"/m, 1]
        next unless key == "args" || sensitive?(key)
        text = text[0, ends] + MASK
        break
      end
      text = text.gsub(/(?<before>(?:\A|[?&;\s])(?<key>[^=&?;\s"<>]{1,200})=)[^&;\s"<>]+/) { mask.($~) }
      text = text.gsub(/(?<before>\bname="(?<key>[^"]*)"[^<>]*?\s(?:value|content)=")[^"]+/) { mask.($~) }
      text.gsub(/(?<before>\bname="(?<key>[^"]*)"[^\r\n]*(?:\r?\n[^\r\n]+)*\r?\n\r?\n)(?:(?!\r?\n--).)+/m) { mask.($~) } # (a part of a multipart body)
    end

    def decoded(name)
      utf8(URI.decode_www_form_component(name))
    rescue ArgumentError
      name
    end

    def utf8(text)
      text.dup.force_encoding(Encoding::UTF_8).scrub
    end

    # The browser sends a server function's arguments by position: they are redacted by the parameters' names
    def redact_rpc(payload, secrets, param_names)
      if payload["batch"].is_a?(Array)
        payload = payload.merge("batch" => payload["batch"].map { |c| c.is_a?(Hash) ? redact_rpc(c, secrets, param_names) : c })
        return payload
      end
      fn = payload["fn"]
      args = payload["args"]
      return payload unless fn.is_a?(String) && args.is_a?(Array)
      names = param_names&.call(fn)
      redacted = args.each_with_index.map do |value, i|
        # A function that isn't known can't be matched by name: keep nothing that could be a secret
        name = names && (names[i] || names.last)
        if names.nil? ? value.is_a?(String) || value.is_a?(Array) : (name && sensitive?(name))
          remember_secret(value, secrets)
          MASK
        else
          value
        end
      end
      payload.merge("args" => redacted)
    end

    def redact_query(query, secrets)
      query = query.merge("sql" => forget(secrets, query["sql"].to_s))
      bindings = query["bindings"]
      return query unless bindings.is_a?(Array) && !bindings.empty?
      columns = placeholder_columns(query["sql"].to_s)
      redacted = bindings.each_with_index.map do |value, i|
        column = columns[i]
        hit = (column && sensitive?(column)) ||
              ((value.is_a?(String) || value.is_a?(Numeric)) && secrets[utf8(value.to_s)])
        hit ? MASK : forget(secrets, value)
      end
      query.merge("bindings" => redacted)
    end

    # The column each ? of sql is compared with or inserted into, in order (nil when unknown)
    def placeholder_columns(sql)
      plain = sql.gsub(/'(?:[^']|'')*'/, "''")
      insert_columns = []
      if (m = plain.match(/\A\s*INSERT\s+INTO\s+\S+\s*\(([^)]*)\)\s*VALUES/i))
        insert_columns = m[1].split(",").map { |c| c.strip.delete("\"`[]") }
      end
      values_at = insert_columns.empty? ? nil : plain.index(/VALUES/i)
      columns = []
      offset = 0
      while (at = plain.index("?", offset))
        offset = at + 1
        before = plain[0...at]
        column = nil
        if values_at && at > values_at && !plain[values_at...at].match?(/\b(ON\s+(DUPLICATE|CONFLICT)|RETURNING)\b/i)
          row = before[(before.rindex("(") || 0)..]
          column = insert_columns[row.count("?")]
        elsif (c = before[-80..].to_s.then { |t| t.empty? ? before : t }.match(/([A-Za-z_][A-Za-z0-9_]*)["`\]]?\s*(=|<>|!=|<=|>=|<|>|\bLIKE|\bIN\s*\((?:\s*\?\s*,)*)\s*\z/i))
          column = c[1]
        end
        columns << column
      end
      columns
    end

    def collect_secrets(value, key, secrets, depth = 0)
      return if depth > 6
      case value
      when Hash then value.each { |k, v| collect_secrets(v, k.to_s, secrets, depth + 1) }
      when Array then value.each { |v| collect_secrets(v, key, secrets, depth + 1) }
      else remember_secret(value, secrets) if (key && sensitive?(key)) || (value.is_a?(String) && utf8(value).match?(HASH_OR_TOKEN))
      end
    end

    def remember_secret(value, secrets)
      case value
      when Array then value.each { |v| remember_secret(v, secrets) }
      when Hash then value.each_value { |v| remember_secret(v, secrets) }
      when String then secrets[utf8(value)] = true unless value.empty? || value == MASK
      when Numeric then secrets[value.to_s] = true if value.to_s.length >= 4
      end
    end

    def redact_headers(headers, secrets)
      (headers || {}).to_h do |k, v|
        name = k.to_s
        next [name, MASK] if REDACT_HEADERS.include?(name.downcase) || sensitive?(name)
        [name, redact_text(v.is_a?(Array) ? v.join(", ") : v.to_s, secrets)] # (Referer and Location have URLs)
      end
    end

    def sanitize(value, depth = 0)
      return "…" if depth > 6
      case value
      when Hash
        out = {}
        value.each_with_index do |(k, v), i|
          if i >= 100
            out["…"] = "(#{value.size - 100} more)"
            break
          end
          out[k.to_s] = sensitive?(k.to_s) ? MASK : sanitize(v, depth + 1)
        end
        out
      when Array then value.first(100).map { |v| sanitize(v, depth + 1) }
      when String then value.length > 1024 ? "#{value[0, 1024]}…" : value
      when Numeric, true, false, nil then value
      else value.class.name
      end
    end

    def sensitive?(key)
      name = key.to_s
      letters = name.downcase.gsub(/[^a-z0-9]+/, "")
      REDACT_KEYS.any? { |pat| letters.include?(pat) } || name.match?(/(?:\A|[^a-z])ssn(?:\z|[^a-z])/i)
    end
  end
end
