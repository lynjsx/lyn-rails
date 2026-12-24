# frozen_string_literal: true

require "json"

module Lyn
  module Http
    class Response
      attr_reader :status, :headers, :body

      HEADER_NAME = /\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/

      def initialize(body = "", status: 200, headers: {})
        @status = status.to_i
        @headers = {}
        { "content-type" => "text/html; charset=utf-8" }.merge(headers).each { |k, v| self[k] = v }
        @body = body.is_a?(Array) || body.is_a?(Enumerator) ? body : [body.to_s]
      end

      # Sets a header. A CR or LF in a value would end the header and start another (response splitting:
      # a redirect to "/x%0d%0aSet-Cookie:..."), so they are dropped along with NUL; names must be tokens.
      def []=(name, value)
        key = name.to_s.downcase
        raise ArgumentError, "Invalid header name #{name.inspect}" unless HEADER_NAME.match?(key)
        @headers[key] = self.class.header_bytes(key, value)
      end

      # Adds a value to a header that may be sent several times (set-cookie): the value becomes an Array, which Rack 3
      # and the built-in server send as one header line each
      def add_header(name, value)
        key = name.to_s.downcase
        prev = @headers[key]
        self[key] = prev.nil? ? value : [*Array(prev), value]
      end

      def self.clean_header_value(value)
        value.to_s.delete("\r\n\0")
      end

      # A header's value as it is sent. An address (location) has every byte that isn't ASCII percent-encoded: a server
      # that wrote one byte for a character would turn \u010A into a line break and \u012F into a slash.
      def self.header_bytes(name, value)
        return value.map { |v| header_bytes(name, v) } if value.is_a?(Array)
        value = clean_header_value(value)
        return value unless name.to_s.casecmp?("location") && !value.ascii_only?
        value.encode(Encoding::UTF_8).b.gsub(/[^\x00-\x7F]/n) { |byte| format("%%%02X", byte.ord) }.force_encoding(Encoding::UTF_8)
      rescue EncodingError
        value.b.gsub(/[^\x00-\x7F]/n) { |byte| format("%%%02X", byte.ord) }
      end

      def to_rack
        headers = @headers
        # (also one that was put into the headers by hand)
        headers = headers.to_h { |k, v| [k, k.to_s.casecmp?("location") ? self.class.header_bytes(k, v) : v] } if headers.any? { |k, _| k.to_s.casecmp?("location") }
        # Rack 2 takes repeated headers as one value with a newline between them
        if defined?(::Rack::RELEASE) && ::Rack::RELEASE.to_i < 3 && headers.values.any?(Array)
          headers = headers.transform_values { |v| v.is_a?(Array) ? v.join("\n") : v }
        end
        [@status, headers, @body]
      end

      def body_string
        @body.is_a?(Array) ? @body.join : @body.to_a.join
      end

      def self.html(content, status: 200, headers: {})
        new(content, status: status, headers: { "content-type" => "text/html; charset=utf-8" }.merge(headers))
      end

      def self.json(data, status: 200, headers: {})
        new(
          generate_json(data),
          status: status,
          headers: { "content-type" => "application/json; charset=utf-8" }.merge(headers)
        )
      end

      # JSON for a response, a page's island state or a live event. NaN and Infinity, which JSON has no way to write,
      # become null (JSON.generate raised, and the whole response was a 500), and bytes that aren't UTF-8 become
      # U+FFFD. Data nested deeper than JSON's default 100 levels still raises (JSON::NestingError: a 500).
      def self.generate_json(data)
        JSON.generate(data)
      rescue JSON::GeneratorError, EncodingError
        JSON.generate(json_safe(data))
      end

      def self.json_safe(value)
        case value
        when Float then value.finite? ? value : nil
        when String
          str = value.encoding == Encoding::UTF_8 ? value : value.dup.force_encoding(Encoding::UTF_8)
          str.valid_encoding? ? str : str.scrub("\uFFFD")
        when Symbol then json_safe(value.to_s)
        when Array then value.map { |v| json_safe(v) }
        when Hash then value.each_with_object({}) { |(k, v), h| h[json_safe(k.is_a?(Symbol) ? k.to_s : k)] = json_safe(v) }
        else value
        end
      end

      def self.text(content, status: 200, headers: {})
        new(content, status: status, headers: { "content-type" => "text/plain; charset=utf-8" }.merge(headers))
      end

      # A redirect to a path on this site. A URL that leaves it (https://evil.example, //evil.example, /\\evil.example,
      # which browsers read as //evil.example) raises ArgumentError unless allow_external: true says it is meant
      # (an OAuth provider): a redirect to a URL taken from the query string is otherwise an open redirect.
      def self.redirect(location, status: 302, headers: {}, allow_external: false)
        loc = location.to_s
        unless allow_external || local_url?(loc)
          raise ArgumentError, "Redirect to an external URL #{loc[0, 80].inspect}: pass allow_external: true if meant"
        end
        new("", status: status, headers: { "location" => loc }.merge(headers))
      end

      # Whether url stays on this site: a path ("/x", "x", "?q", "#f"), not a scheme or a scheme-relative //host.
      # Browsers ignore tabs and newlines in URLs and read \ as /, and a header's value is sent without NUL, so all control
      # characters are taken out before looking.
      def self.local_url?(url)
        bare = url.to_s.b.tr("\\", "/")
        # (one that begins with a space or a control character is no address that a page of this site was given)
        return false if bare.match?(/\A[\x00-\x20\x7f]/n)
        bare = bare.gsub(/[\x00-\x1f\x7f]/n, "")
        return false if bare.start_with?("//")
        !bare.match?(/\A[a-z][a-z0-9+.\-]*:/i)
      end

      # url when a page may link to it: a path of this site ("/x") or an http(s) address, without control characters;
      # else nil. For addresses that come from settings or from others.
      def self.address(url)
        text = url.to_s
        return nil if text.b.match?(/[\x00-\x1f\x7f]/n)
        text if (text.start_with?("/") && local_url?(text)) || text.b.match?(%r{\Ahttps?://[^\s/\\]}i)
      end
    end
  end
end
