# frozen_string_literal: true

require "json"
require "securerandom"
require "uri"

module Lyn
  # Lyn Studio's request profiler: the last requests of this process with their route, parameters, headers, user,
  # response and SQL (each statement, its bindings, rows and time). Secrets are redacted before an entry is kept:
  # cookies and authorization headers, values under keys such as password or token, server function arguments by
  # their parameter names, and the SQL bindings that repeat them or look like a password hash. (lyn-php: Profiler)
  class RequestProfiler
    MAX_ENTRIES = 100
    MAX_BODY_CHARS = 4096
    MASK = "••••••••"
    REDACT_HEADERS = %w[cookie set-cookie authorization x-csrf-token x-api-key proxy-authorization].freeze
    REDACT_KEYS = %w[password password_confirmation passwd pwd passphrase secret token access_token refresh_token api_key
                     apikey private_key credit_card cvv ssn].freeze

    def initialize
      @entries = []
      @mutex = Mutex.new
    end

    # A request as the app answered it. queries: what Lyn::Db ran for it; route: {kind, pattern, handler, params};
    # param_names: a callable giving a server function's parameter names (nil when unknown)
    def record(req:, res:, duration_ms:, queries: [], route: nil, error: nil, user: nil, impersonating: false, param_names: nil)
      secrets = {}
      body = extract_body(req, secrets)
      rpc = nil
      if body.is_a?(Hash) && (body.key?("fn") || body.key?("batch"))
        body = redact_rpc(body, secrets, param_names)
        rpc = body
      end
      res_body = res.body.is_a?(Array) ? res.body.join : nil # (a stream is never read here)
      entry = {
        "id" => SecureRandom.hex(4),
        "time" => Time.now.strftime("%H:%M:%S"),
        "timestamp" => Time.now.to_f,
        "method" => req.method.to_s,
        "uri" => req.query_string.to_s.empty? ? req.path.to_s : "#{req.path}?#{req.query_string}",
        "path" => req.path.to_s,
        "ip" => req.remote_ip.to_s,
        "status" => res.status.to_i,
        "durationMs" => duration_ms.round(2),
        "memoryMb" => memory_mb,
        "route" => route && sanitize(route),
        "params" => {
          "query" => sanitize(req.query),
          "route" => sanitize(route ? route["params"] || {} : {}),
          "body" => body,
          "rpc" => rpc
        },
        "headers" => redact_headers(req.headers),
        "context" => { "user" => user_summary(user), "isImpersonating" => impersonating, "values" => {} },
        "response" => {
          "status" => res.status.to_i,
          "size" => res_body ? res_body.bytesize : nil,
          "headers" => redact_headers(res.headers),
          "preview" => res_body && preview(res_body, res.headers["content-type"].to_s)
        },
        "queryCount" => queries.length,
        "totalSqlMs" => queries.sum { |q| q["durationMs"].to_f }.round(2),
        "queries" => queries.first(50).map { |q| redact_query(q, secrets) },
        "error" => error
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
      nil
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
      text = raw.dup.force_encoding(Encoding::UTF_8).scrub
      text.length > MAX_BODY_CHARS ? "#{text[0, MAX_BODY_CHARS]}… (truncated)" : text
    rescue StandardError
      nil
    end

    def preview(body, type)
      return nil if body.empty?
      if type.include?("json")
        data = JSON.parse(body) rescue nil
        return sanitize(data) if data.is_a?(Hash) || data.is_a?(Array)
      end
      text = body.dup.force_encoding(Encoding::UTF_8).scrub
      text.length > 512 ? "#{text[0, 512]}…" : text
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
        if names.nil? ? value.is_a?(String) : (name && sensitive?(name))
          secrets[value] = true if value.is_a?(String) && !value.empty?
          MASK
        else
          value
        end
      end
      payload.merge("args" => redacted)
    end

    def redact_query(query, secrets)
      bindings = query["bindings"]
      return query unless bindings.is_a?(Array) && !bindings.empty?
      columns = placeholder_columns(query["sql"].to_s)
      redacted = bindings.each_with_index.map do |value, i|
        column = columns[i]
        hit = (column && sensitive?(column)) ||
              (value.is_a?(String) && (secrets[value] || value.match?(/\A(?:\$(?:2[abxy]|argon2i|argon2id)\$|pbkdf2)/)))
        hit ? MASK : value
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
      else secrets[value] = true if key && sensitive?(key) && value.is_a?(String) && !value.empty?
      end
    end

    def redact_headers(headers)
      (headers || {}).to_h { |k, v| [k.to_s, REDACT_HEADERS.include?(k.to_s.downcase) ? MASK : (v.is_a?(Array) ? v.join(", ") : v.to_s)] }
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
      lower = key.to_s.downcase
      REDACT_KEYS.any? { |pat| lower.include?(pat) }
    end
  end
end
