# frozen_string_literal: true

require "json"

module Lyn
  module Http
    class Response
      attr_reader :status, :headers, :body

      def initialize(body = "", status: 200, headers: {})
        @status = status.to_i
        @headers = { "content-type" => "text/html; charset=utf-8" }.merge(
          headers.transform_keys { |k| k.to_s.downcase }
        )
        @body = body.is_a?(Array) ? body : [body.to_s]
      end

      def to_rack
        [@status, @headers, @body]
      end

      def body_string
        @body.is_a?(Array) ? @body.join : @body.to_s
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
