# frozen_string_literal: true

require "json"
require "uri"
require "ipaddr"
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
                ip = hop
                break unless trusted_proxy?(hop)
              end
            end
            ip
          end
        end
      end

      def trusted_proxy?(ip)
        addr = IPAddr.new(ip.to_s.delete_prefix("[").delete_suffix("]"))
        trusted_proxy_ranges.any? { |r| r.include?(addr) }
      rescue IPAddr::Error, ArgumentError
        false
      end

      def loopback_peer?
        IPAddr.new(@env["REMOTE_ADDR"].to_s.empty? ? "127.0.0.1" : @env["REMOTE_ADDR"].to_s).loopback?
      rescue IPAddr::Error, ArgumentError
        false
      end

      # Host header without the port ("localhost", "127.0.0.1", "::1"), lowercased.
      def host_name
        h = header("host").to_s.strip.downcase
        return "" if h.empty?
        return h[1...h.index("]")] if h.start_with?("[") && h.include?("]")
        h.split(":", 2).first.to_s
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
            out[k] = URI.decode_www_form_component(v.to_s) if k && !k.empty?
          end
          out
        end
      end

      def query
        @query ||= begin
          out = {}
          URI.decode_www_form(@query_string).each { |k, v| out[k] = v } unless @query_string.empty?
          out
        rescue ArgumentError
          {}
        end
      end

      # JSON nested deeper than this is refused (parsed as nil): deep nesting costs stack and time, and no form
      # or RPC call needs it
      MAX_JSON_DEPTH = 64
      # A multipart body with more parts than this is refused (413): each part costs a hash entry and a string
      MAX_MULTIPART_PARTS = 256

      def json
        return @json if defined?(@json)
        @json = @raw_body.empty? ? nil : JSON.parse(@raw_body, max_nesting: MAX_JSON_DEPTH)
      rescue JSON::ParserError, JSON::NestingError
        @json = nil
      end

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
            URI.decode_www_form(@raw_body).each { |k, v| base[k] = v } unless @raw_body.empty?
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

      private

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

          disp = head[/Content-Disposition:\s*([^\r\n]+)/i, 1].to_s
          name = disp[/name="([^"]+)"/i, 1]
          next unless name
          filename = disp[/filename="([^"]*)"/i, 1]
          ctype = head[/Content-Type:\s*([^\r\n]+)/i, 1]&.strip

          if filename && !filename.empty?
            @multipart_files[name] = UploadedFile.new(
              field_name: name,
              filename: filename,
              content_type: ctype || "application/octet-stream",
              bytes: data
            )
          else
            @multipart_fields[name] = data.force_encoding("UTF-8")
          end
        end
      end
    end
  end
end
