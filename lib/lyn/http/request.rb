# frozen_string_literal: true

require "json"
require "uri"
require "ipaddr"
require_relative "local_visitor"
require_relative "uploaded_file"
require_relative "../config"
require_relative "../errors"

module Lyn
  module Http
    # Rack-compatible Request wrapper (parses query, JSON, urlencoded, and multipart/form-data
    # without requiring the `rack` gem).
    class Request
      attr_reader :env, :method, :path, :query_string, :headers, :raw_body
      # The signed-in user, as a middleware (Lyn::Auth.session_middleware) or config.auth_resolver found them
      attr_accessor :user
      # CIDRs whose X-Forwarded-For is believed (App sets config.trusted_proxies)
      attr_writer :trusted_proxies

      # max_body_bytes: read at most this much of the body; body_too_large? says whether there was more
      def initialize(env, max_body_bytes: nil)
        @env = env
        @method = (env["REQUEST_METHOD"] || "GET").upcase
        @path = env["PATH_INFO"] || "/"
        @query_string = env["QUERY_STRING"].to_s
        @headers = extract_headers(env)
        input = env["rack.input"]
        @body_too_large = false
        @raw_body = if input.nil?
                      ""
                    elsif max_body_bytes
                      data = input.read(max_body_bytes.to_i + 1).to_s
                      @body_too_large = data.bytesize > max_body_bytes.to_i
                      @body_too_large ? "" : data
                    else
                      input.read.to_s
                    end
        input.rewind if input.respond_to?(:rewind)
        @parsed_multipart = nil
        @user = nil
      end

      def body_too_large?
        @body_too_large
      end

      def self.build(method: "GET", path: "/", headers: {}, body: "", query: nil, remote_addr: "127.0.0.1")
        p_path, q = path.to_s.split("?", 2)
        qs = if query.is_a?(Hash)
               URI.encode_www_form(query)
             else
               query || q || ""
             end
        env = {
          "REQUEST_METHOD" => method.to_s.upcase,
          "PATH_INFO" => p_path.empty? ? "/" : p_path,
          "QUERY_STRING" => qs,
          "REMOTE_ADDR" => remote_addr.to_s,
          "rack.input" => StringIO.new(body.to_s)
        }
        headers.each do |k, v|
          up = k.to_s.upcase.tr("-", "_")
          if up == "CONTENT_TYPE" || up == "CONTENT_LENGTH"
            env[up] = v.to_s
          else
            env["HTTP_#{up}"] = v.to_s
          end
        end
        new(env)
      end

      def header(name)
        @headers[name.to_s.downcase]
      end

      def content_type
        header("content-type").to_s
      end

      # Whether a header holds what no browser sends: bytes that aren't UTF-8, or a NUL. Code that reads the name of a
      # host or site in it could see another one than the next program does.
      def unreadable_header?(name)
        value = @env["HTTP_#{name.upcase.tr('-', '_')}"].to_s.dup.force_encoding(Encoding::UTF_8) # (header() has it repaired)
        !value.valid_encoding? || value.include?("\0")
      end

      # The client's IP. X-Forwarded-For is anyone's to write, so it is believed only when the peer is a trusted
      # proxy, and then the right-most hop that isn't one is the client (earlier entries came from the client too).
      # Inside Rails, ActionDispatch::RemoteIp has already done this with the app's own proxy settings.
      def remote_ip
        @remote_ip ||= begin
          rails_ip = @env["action_dispatch.remote_ip"]
          if rails_ip
            rails_ip.to_s
          else
            peer = @env["REMOTE_ADDR"].to_s
            peer = "127.0.0.1" if peer.empty?
            hops = header("x-forwarded-for").to_s.split(",").map(&:strip).reject(&:empty?)
            ip = peer
            if trusted_proxy?(peer)
              hops.reverse_each do |hop|
                # (some proxies write the port too: with it, each connection would be another client)
                ip = LocalVisitor.hop_address(hop) || hop
                break unless trusted_proxy?(ip)
              end
            end
            ip
          end
        end
      end

      # What per-client limits count by: the IP, but the /64 network of an IPv6 address. One subscriber gets a whole
      # /64, so counting single addresses would let them start over 2**64 times.
      def rate_limit_key
        @rate_limit_key ||= self.class.network_key(remote_ip)
      end

      def self.network_key(ip)
        addr = IPAddr.new(ip.to_s.delete_prefix("[").delete_suffix("]").split("%", 2).first.to_s)
        addr = addr.native if addr.ipv6?
        addr.ipv6? ? "#{addr.mask(64)}/64" : addr.to_s
      rescue IPAddr::Error, ArgumentError
        ip.to_s
      end

      def trusted_proxy?(ip)
        addr = IPAddr.new(ip.to_s.delete_prefix("[").delete_suffix("]"))
        trusted_proxy_ranges.any? { |r| r.include?(addr) }
      rescue IPAddr::Error, ArgumentError
        false
      end

      # Whether the connection comes from a loopback address; an unknown address isn't one. That alone doesn't say who
      # the visitor is: see local_visitor?
      def loopback_peer?
        LocalVisitor.loopback?(@env["REMOTE_ADDR"])
      end

      # Whether the visitor sits at this computer, as far as a request can show it: the connection comes from a
      # loopback address, and no header says that a proxy or tunnel passed it on for somebody elsewhere. The one check
      # for everything that only the developer may use. It starts from the address that connected, whatever
      # config.trusted_proxies says: remote_ip may come from a header.
      def local_visitor?
        LocalVisitor.local?(@env["REMOTE_ADDR"], @headers)
      end

      # A local visitor who used a name of this computer (localhost, *.localhost, 127.0.0.1, [::1]). A page on a domain
      # that resolves to 127.0.0.1 (DNS rebinding) has its own name as Host, and so has a tunnel. (All of them send
      # one: a request without Host is a local program's.)
      def from_this_machine?
        local_visitor? && (header("host").nil? || LocalVisitor.local_host?(header("host")))
      end

      # Host header without the port ("localhost", "127.0.0.1", "::1"), lowercased; "" when it names none
      def host_name
        LocalVisitor.host_name(header("host"))
      end

      # Whether a browser says this request comes from another site: Sec-Fetch-Site, else an Origin whose
      # host:port isn't this request's Host. Requests with neither (curl, server-to-server) aren't cross-site.
      def cross_site?(allowed_origins = [])
        origin = header("origin").to_s.strip
        return false if !origin.empty? && Array(allowed_origins).map { |o| o.to_s.chomp("/").downcase }.include?(origin.downcase)

        site = header("sec-fetch-site").to_s.downcase
        return true if site == "cross-site"
        return false if %w[same-origin same-site none].include?(site) && origin.empty?
        return false if origin.empty?
        return true if origin == "null"

        begin
          uri = URI.parse(origin)
        rescue URI::InvalidURIError
          return true
        end
        return true unless uri.host

        origin_host = uri.host.downcase.delete_prefix("[").delete_suffix("]")
        return true unless origin_host == host_name

        # Same host name: the ports must match too. A Host without a port is 80 or 443 (TLS may end at a proxy
        # this app doesn't know about, so the scheme the app sees can't say which)
        port_str = header("host").to_s.strip.sub(/\A\[[^\]]*\]/, "")[/:(\d+)\z/, 1]
        port_str ? uri.port != port_str.to_i : ![80, 443].include?(uri.port)
      end

      def https?
        @env["HTTPS"].to_s == "on" || @env["rack.url_scheme"].to_s == "https" ||
          (trusted_proxy?(@env["REMOTE_ADDR"].to_s) && header("x-forwarded-proto").to_s.split(",").first.to_s.strip == "https")
      end

      def cookies
        @cookies ||= begin
          out = {}
          header("cookie").to_s.split(";").each do |pair|
            k, v = pair.strip.split("=", 2)
            out[k] = decode_cookie(v.to_s) if k && !k.empty?
          end
          out
        end
      end

      # The query string as a hash of strings. A key given more than once keeps its last value (?a=1&a=2 is
      # {"a" => "2"}), and brackets are part of the name (?tag[]=x is {"tag[]" => "x"}): query_all has every value.
      def query
        @query ||= query_pairs.each_with_object({}) { |(k, v), out| out[k] = v }
      end

      # Every value of each query key, in order: ?a=1&a=2&tag[]=x is {"a" => ["1", "2"], "tag[]" => ["x"]}
      def query_all
        @query_all ||= query_pairs.each_with_object({}) { |(k, v), out| (out[k] ||= []) << v }
      end

      # JSON nested deeper than this is refused (a 400): deep nesting costs stack and time, and no form or RPC call
      # needs it
      MAX_JSON_DEPTH = 64
      # A form with more fields than this is refused (413): ten million of them, in the 10 MB a request may have, took six
      # seconds in which nobody else was answered
      MAX_FORM_FIELDS = 20_000

      # Whether a body in the form a=1&b=2 has more fields than anybody sends
      def too_many_fields?
        @raw_body.b.count("&") >= MAX_FORM_FIELDS
      end

      # A multipart body with more parts than this is refused (413): each part costs a hash entry and a string
      MAX_MULTIPART_PARTS = 256

      # The parsed JSON body; nil when the body is empty. A body that isn't JSON raises Lyn::RpcError with status 400
      # (the response is {"ok": false, "error": "Invalid JSON body: ..."}), as does JSON nested deeper than
      # MAX_JSON_DEPTH, a number that isn't finite (1e400) or has more than MAX_NUMBER_DIGITS digits, and bytes that
      # aren't UTF-8. Before, all of these were nil, which looked exactly like an empty body.
      def json
        @json = parse_json_body unless defined?(@json)
        raise Lyn::RpcError.new(@json_error, 400) if @json_error
        @json
      end

      # A number with more digits than this is refused (a 400). Turning digits into an Integer
      # takes time that grows with the square of their count, with Ruby's global lock held: a 1 MB number stopped
      # the whole process for seconds. The largest Float has 309 digits.
      MAX_NUMBER_DIGITS = 400
      # (Tried only where a run of digits starts: trying at every digit of it costs 400 times as much)
      LONG_NUMBER = /(?<!\d)\d{#{MAX_NUMBER_DIGITS + 1}}/

      def multipart?
        content_type.downcase.start_with?("multipart/form-data")
      end

      def params
        @params ||= begin
          base = query.dup
          if multipart?
            parse_multipart!
            base.merge!(@multipart_fields)
          elsif content_type.downcase.include?("application/x-www-form-urlencoded")
            raise Lyn::RpcError.new("Too many form fields (max #{MAX_FORM_FIELDS})", 413) if too_many_fields?
            begin
              URI.decode_www_form(@raw_body).each { |k, v| base[k] = v } unless @raw_body.empty?
            rescue ArgumentError
              raise Lyn::RpcError.new("Malformed form body", 400)
            end
          elsif content_type.downcase.include?("json") && json.is_a?(Hash)
            base.merge!(json)
          end
          base
        end
      end

      def files
        parse_multipart! if multipart?
        @multipart_files || {}
      end

      def file(name = "file")
        f = files[name.to_s]
        return f if f
        files.values.first
      end

      # Whether the path is one a page or endpoint could have: valid UTF-8 without control characters (they would
      # raise inside the router, or reach a file name or a log line)
      def valid_path?
        @path.dup.force_encoding(Encoding::UTF_8).then { |p| p.valid_encoding? && !p.match?(/[\x00-\x1F\x7F]/) }
      end

      private

      # A cookie the app didn't write (another app on the domain, a subdomain) may not be %-encoded text: it is kept
      # as it is. Raising would turn every page into a 500 for that visitor until the cookie expires.
      def decode_cookie(value)
        URI.decode_www_form_component(value)
      rescue ArgumentError
        value
      end

      def query_pairs
        @query_pairs ||= @query_string.empty? ? [] : URI.decode_www_form(@query_string)
      rescue ArgumentError
        @query_pairs = []
      end

      def parse_json_body
        @json_error = nil
        return nil if @raw_body.b.strip.empty?
        text = @raw_body.dup.force_encoding(Encoding::UTF_8)
        return json_error("the body isn't UTF-8") unless text.valid_encoding?
        if text.match?(LONG_NUMBER)
          # Long digit runs are fine inside strings; outside them they are numbers
          if text.gsub(/"(?:[^"\\]|\\.)*"/m, '""').match?(LONG_NUMBER)
            return json_error("a number has more than #{MAX_NUMBER_DIGITS} digits")
          end
        end
        # (JSON's own max_nesting counts differently from one version to the next: it bounds the work, and the depth
        # is checked here)
        data = JSON.parse(lone_surrogates_replaced(text), max_nesting: MAX_JSON_DEPTH + 2)
        return json_error("nested deeper than #{MAX_JSON_DEPTH} levels") if too_deep?(data, MAX_JSON_DEPTH)
        # 1e999 is valid JSON but no finite number: as Infinity it passes comparisons and can't be sent back
        if text.match?(/\d[eE]\+?\d{3}|(?<!\d)\d{200}/) && !finite_numbers?(data)
          return json_error("a number is too large for a Float")
        end
        data
      rescue JSON::NestingError
        json_error("nested deeper than #{MAX_JSON_DEPTH} levels")
      rescue JSON::ParserError, EncodingError => e
        # (what JSON quotes from the body stays out of the answer and the logs: older versions quote all of it)
        json_error(e.message.to_s.split(" at line").first.to_s.sub(/:?(?: at)? ['"].*/m, "")[0, 80])
      end

      def json_error(why)
        @json_error = "Invalid JSON body: #{why}"
        nil
      end

      # "\ud800" alone (half of a UTF-16 pair: JavaScript strings can hold one) is U+FFFD, as browsers do when they
      # write such a string out. Ruby's JSON refuses it (or, in older versions, makes a string that isn't UTF-8).
      def lone_surrogates_replaced(text)
        return text unless text.match?(/\\u[dD][89a-fA-F]/)
        text.gsub(/\\(?:u[dD][89abAB]\h{2}(?:\\u[dD][c-fC-F]\h{2})?|u[dD][c-fC-F]\h{2}|.)/m) do |esc|
          if esc.length == 6 && esc.match?(/\A\\u[dD][89a-fA-F]/)
            "\\ufffd"
          else
            esc
          end
        end
      end

      # Whether arrays and hashes nest more than `left` levels deep in value
      def too_deep?(value, left)
        case value
        when Array then left.zero? || value.any? { |v| too_deep?(v, left - 1) }
        when Hash then left.zero? || value.each_value.any? { |v| too_deep?(v, left - 1) }
        else false
        end
      end

      def finite_numbers?(value)
        case value
        when Float then value.finite?
        when Array then value.all? { |v| finite_numbers?(v) }
        when Hash then value.each_value.all? { |v| finite_numbers?(v) }
        else true
        end
      end

      def trusted_proxy_ranges
        @trusted_proxy_ranges ||= Array(@trusted_proxies || Lyn::Config::DEFAULT_TRUSTED_PROXIES).filter_map do |cidr|
          cidr.is_a?(IPAddr) ? cidr : IPAddr.new(cidr.to_s)
        rescue IPAddr::Error, ArgumentError
          nil
        end
      end

      def extract_headers(env)
        out = {}
        env.each do |k, v|
          # Bytes that aren't UTF-8 would raise in whatever reads the header (a cookie: on every page)
          v = v.scrub("\uFFFD") if v.is_a?(String) && !v.valid_encoding?
          if k.start_with?("HTTP_")
            out[k.delete_prefix("HTTP_").downcase.tr("_", "-")] = v.to_s
          elsif k == "CONTENT_TYPE"
            out["content-type"] = v.to_s
          elsif k == "CONTENT_LENGTH"
            out["content-length"] = v.to_s
          end
        end
        out
      end

      def parse_multipart!
        return if @parsed_multipart
        @parsed_multipart = true
        @multipart_fields = {}
        @multipart_files = {}

        m = content_type.match(/boundary=(?:"([^"]+)"|([^;\s]+))/i)
        return unless m
        boundary = m[1] || m[2]
        delim = "--#{boundary}".b
        body = @raw_body.b

        parts = body.split(delim, MAX_MULTIPART_PARTS + 3)
        if parts.length > MAX_MULTIPART_PARTS + 2
          raise Lyn::RpcError.new("Too many multipart parts (max #{MAX_MULTIPART_PARTS})", 413)
        end
        parts.each do |part|
          next if part.empty? || part == "--" || part.start_with?("--\r\n", "--\n")
          part = part.sub(/\A\r?\n/, "")
          head, data = part.split(/\r?\n\r?\n/, 2)
          next unless head && data
          data = data.sub(/\r?\n\z/, "")

          # (names are UTF-8, as browsers send them)
          disp = head[/Content-Disposition:\s*([^\r\n]+)/i, 1].to_s.dup.force_encoding(Encoding::UTF_8).scrub
          name = disp[/(?:\A|[;\s])name="([^"]+)"/i, 1] # (filename="..." may come first)
          next unless name
          filename = disp[/(?:\A|[;\s])filename="([^"]*)"/i, 1]
          ctype = head[/Content-Type:\s*([^\r\n]+)/i, 1]&.strip

          if filename && !filename.empty?
            @multipart_files[name] = UploadedFile.new(
              field_name: name,
              filename: filename,
              content_type: ctype || "application/octet-stream",
              bytes: data
            )
          else
            @multipart_fields[name] = data.force_encoding(Encoding::UTF_8).scrub
          end
        end
      end
    end
  end
end
