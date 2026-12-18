# frozen_string_literal: true

require "json"
require "securerandom"
require_relative "../http/request"
require_relative "../http/app"
require_relative "browser"

module Lyn
  module Testing
    class AssertionError < StandardError; end

    class TestResponse
      attr_reader :status, :headers, :body

      def initialize(response)
        @status = response.status
        @headers = response.headers
        @body = response.body_string
      end

      def json
        @json ||= JSON.parse(@body)
      end

      def header(name)
        @headers[name.to_s.downcase]
      end

      def assert_status(code)
        unless @status == code
          raise AssertionError, "Expected HTTP #{code}, got #{@status}.\nBody: #{@body[0, 300]}"
        end
        self
      end

      def assert_ok
        assert_status(200)
      end

      def assert_see(text)
        unless @body.include?(text.to_s)
          raise AssertionError, "Expected response body to contain #{text.inspect}"
        end
        self
      end

      def assert_dont_see(text)
        if @body.include?(text.to_s)
          raise AssertionError, "Expected response body NOT to contain #{text.inspect}"
        end
        self
      end

      def assert_json_path(path, expected)
        actual = path.to_s.split(".").reduce(json) do |cur, seg|
          if cur.is_a?(Array) && seg =~ /\A\d+\z/
            cur[seg.to_i]
          elsif cur.is_a?(Hash)
            cur[seg]
          else
            nil
          end
        end
        unless actual == expected
          raise AssertionError, "Expected JSON path '#{path}' to equal #{expected.inspect}, got #{actual.inspect}"
        end
        self
      end
    end

    # Built-in HTTP, RPC, and multipart upload tester for Lyn apps (zero external gems).
    class AppTester
      attr_reader :app

      def self.from_config(path)
        new(Http::App.from_config(path))
      end

      def initialize(app)
        @app = app
        @default_headers = {}
        @acting_user = nil
      end

      def acting_as(user)
        @acting_user = user
        @app.project.config.auth_resolver = ->(_req) { @acting_user }
        @app.project.server_registry.auth_resolver = ->(_req) { @acting_user }
        self
      end

      def with_header(key, val)
        @default_headers[key.to_s] = val.to_s
        self
      end

      def get(path, headers: {})
        dispatch("GET", path, headers: headers)
      end

      def post_json(path, data = {}, headers: {})
        dispatch(
          "POST",
          path,
          headers: { "Content-Type" => "application/json", "Accept" => "application/json" }.merge(headers),
          body: JSON.generate(data)
        )
      end

      def rpc(fn_name, args = [], headers: {})
        post_json(
          @app.project.config.rpc_path,
          { "fn" => fn_name.to_s, "args" => Array(args) },
          headers: { "X-Lyn-Rpc" => "1" }.merge(headers)
        )
      end

      %w[put patch delete].each do |verb|
        define_method("#{verb}_json") do |path, data = {}, headers: {}|
          dispatch(verb.upcase, path, headers: { "Content-Type" => "application/json", "Accept" => "application/json" }.merge(headers),
                                      body: JSON.generate(data))
        end
      end

      # The live() events on these channels since `since` that the acting user may see, as the browser gets them
      def live(*channels, since: 0)
        query = URI.encode_www_form("channels" => channels.join(","), "since" => since)
        get("#{@app.project.config.live_path}?#{query}").assert_ok.json["events"]
      end

      # The block must publish on the channel, and the acting user must be allowed to hear it
      #   t.assert_live("notes") { t.rpc("save_note", ["hi"]) }
      def assert_live(channel)
        events = live_during(channel) { yield }
        raise AssertionError, "Expected an event on #{channel.inspect} that the acting user may see" if events.empty?
        events
      end

      def assert_no_live(channel)
        events = live_during(channel) { yield }
        raise AssertionError, "Expected no event on #{channel.inspect}, got #{events.inspect}" unless events.empty?
        self
      end

      # A headless browser on the app, as the same user (see Browser)
      def browser(path = nil, timeout: 20)
        Browser.new(@app, path, timeout: timeout)
      end

      def post_multipart(path, fields: {}, files: {}, headers: {})
        boundary = "----LynBoundary#{SecureRandom.hex(8)}"
        body = +"".b

        fields.each do |k, v|
          body << "--#{boundary}\r\n".b
          body << "Content-Disposition: form-data; name=\"#{k}\"\r\n\r\n".b
          body << "#{v}\r\n".b
        end

        files.each do |field, info|
          filename = info[:filename] || info["filename"] || "upload.bin"
          ctype = info[:content_type] || info["content_type"] || "application/octet-stream"
          content = (info[:content] || info["content"] || "").to_s.b
          body << "--#{boundary}\r\n".b
          body << "Content-Disposition: form-data; name=\"#{field}\"; filename=\"#{filename}\"\r\n".b
          body << "Content-Type: #{ctype}\r\n\r\n".b
          body << content << "\r\n".b
        end

        body << "--#{boundary}--\r\n".b

        dispatch(
          "POST",
          path,
          headers: { "Content-Type" => "multipart/form-data; boundary=#{boundary}" }.merge(headers),
          body: body
        )
      end

      private

      def live_during(channel)
        before = Runtime::LiveHub.cursor
        yield
        live(channel, since: before)
      end

      def dispatch(method, path, headers: {}, body: "")
        req = Http::Request.build(
          method: method,
          path: path,
          headers: @default_headers.merge(headers),
          body: body
        )
        TestResponse.new(@app.handle(req))
      end
    end
  end
end
