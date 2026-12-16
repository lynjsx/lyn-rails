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
        @headers[key] = self.class.clean_header_value(value)
      end

      def self.clean_header_value(value)
        value.to_s.delete("\r\n\0")
      end

      def to_rack
        [@status, @headers, @body]
      end

      def body_string
        @body.is_a?(Array) ? @body.join : @body.to_a.join
      end

      def self.html(content, status: 200, headers: {})
        new(content, status: status, headers: { "content-type" => "text/html; charset=utf-8" }.merge(headers))
      end

      def self.json(data, status: 200, headers: {})
        new(
          JSON.generate(data),
          status: status,
          headers: { "content-type" => "application/json; charset=utf-8" }.merge(headers)
        )
      end

      def self.text(content, status: 200, headers: {})
        new(content, status: status, headers: { "content-type" => "text/plain; charset=utf-8" }.merge(headers))
      end

      def self.redirect(location, status: 302, headers: {})
        new("", status: status, headers: { "location" => location.to_s }.merge(headers))
      end
    end
  end
end
