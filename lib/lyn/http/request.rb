# frozen_string_literal: true

require "json"
require "uri"
require_relative "uploaded_file"

module Lyn
  module Http
    # Rack-compatible Request wrapper (parses query, JSON, urlencoded, and multipart/form-data
    # without requiring the `rack` gem).
    class Request
      attr_reader :env, :method, :path, :query_string, :headers, :raw_body

      def initialize(env)
        @env = env
        @method = (env["REQUEST_METHOD"] || "GET").upcase
        @path = env["PATH_INFO"] || "/"
        @query_string = env["QUERY_STRING"].to_s
        @headers = extract_headers(env)
        input = env["rack.input"]
        @raw_body = input ? input.read.to_s : ""
        input.rewind if input.respond_to?(:rewind)
        @parsed_multipart = nil
      end

      def self.build(method: "GET", path: "/", headers: {}, body: "", query: nil)
        p_path, q = path.to_s.split("?", 2)
        qs = query || q || ""
        env = {
          "REQUEST_METHOD" => method.to_s.upcase,
          "PATH_INFO" => p_path.empty? ? "/" : p_path,
          "QUERY_STRING" => qs,
          "REMOTE_ADDR" => "127.0.0.1",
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

      def remote_ip
        header("x-forwarded-for")&.split(",")&.first&.strip || @env["REMOTE_ADDR"] || "127.0.0.1"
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

      def json
        return @json if defined?(@json)
        @json = @raw_body.empty? ? nil : JSON.parse(@raw_body)
      rescue JSON::ParserError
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

        parts = body.split(delim)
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
