# frozen_string_literal: true

require "socket"
require "stringio"
require_relative "app"

module Lyn
  module Http
    # Zero-dependency pure-Ruby HTTP/1.1 dev server (uses stdlib TCPServer only — no WEBrick/Puma required).
    class DevServer
      STATUS_TEXT = {
        200 => "OK", 201 => "Created", 204 => "No Content",
        301 => "Moved Permanently", 302 => "Found", 304 => "Not Modified",
        400 => "Bad Request", 401 => "Unauthorized", 403 => "Forbidden",
        404 => "Not Found", 415 => "Unsupported Media Type", 419 => "Page Expired",
        422 => "Unprocessable Entity", 429 => "Too Many Requests",
        500 => "Internal Server Error"
      }.freeze

      def initialize(app, host: "127.0.0.1", port: 8080)
        @app = app
        @host = host
        @port = port.to_i
        @running = false
        @server = nil
      end

      attr_reader :host, :port

      def start
        @server = TCPServer.new(@host, @port)
        @port = @server.addr[1]
        @running = true
        puts "[lyn-rails] Listening on http://#{@host}:#{@port} (hot reload: #{@app.project.config.hot_reload ? 'on' : 'off'})"
        if @app.project.config.studio_enabled?
          puts "[lyn-rails] Lyn Studio UI: http://#{@host}:#{@port}#{@app.project.config.studio_path}"
        end
        $stdout.flush

        trap("INT") { stop } if Thread.current == Thread.main
        trap("TERM") { stop } if Thread.current == Thread.main

        while @running
          begin
            client = @server.accept
            Thread.new(client) { |sock| serve_client(sock) }
          rescue IOError, Errno::EBADF
            break
          end
        end
      end

      def stop
        @running = false
        @server&.close
      rescue IOError
        nil
      end

      private

      def serve_client(sock)
        req_line = sock.gets
        return unless req_line

        method, raw_target, _proto = req_line.strip.split(" ", 3)
        return unless method && raw_target

        headers = {}
        while (line = sock.gets)
          break if line == "\r\n" || line == "\n"
          k, v = line.split(":", 2)
          headers[k.strip.downcase] = v.strip if k && v
        end

        len = headers["content-length"].to_i
        body = len > 0 ? sock.read(len).to_s : ""

        path, qs = raw_target.split("?", 2)
        env = {
          "REQUEST_METHOD" => method.upcase,
          "PATH_INFO" => path.empty? ? "/" : path,
          "QUERY_STRING" => qs.to_s,
          "REMOTE_ADDR" => (sock.peeraddr[3] rescue "127.0.0.1"),
          "rack.input" => StringIO.new(body)
        }
        headers.each do |k, v|
          up = k.upcase.tr("-", "_")
          if up == "CONTENT_TYPE" || up == "CONTENT_LENGTH"
            env[up] = v
          else
            env["HTTP_#{up}"] = v
          end
        end

        status, res_headers, res_body = @app.call(env)
        reason = STATUS_TEXT.fetch(status.to_i, "OK")

        if res_body.is_a?(Enumerator)
          # Streaming SSE response
          sock.write("HTTP/1.1 #{status} #{reason}\r\n")
          res_headers.each { |k, v| sock.write("#{k}: #{v}\r\n") }
          sock.write("connection: close\r\n\r\n")
          sock.flush
          res_body.each do |chunk|
            sock.write(chunk)
            sock.flush
          end
        else
          payload = res_body.is_a?(Array) ? res_body.join : res_body.to_s
          sock.write("HTTP/1.1 #{status} #{reason}\r\n")
          res_headers.each { |k, v| sock.write("#{k}: #{v}\r\n") }
          sock.write("content-length: #{payload.bytesize}\r\n")
          sock.write("connection: close\r\n\r\n")
          sock.write(payload) unless method.upcase == "HEAD"
          sock.flush
        end
      rescue StandardError => e
        begin
          msg = "Internal Server Error: #{e.message}"
          sock.write("HTTP/1.1 500 Internal Server Error\r\ncontent-type: text/plain\r\ncontent-length: #{msg.bytesize}\r\nconnection: close\r\n\r\n#{msg}")
        rescue StandardError
          nil
        end
      ensure
        sock.close rescue nil
      end
    end
  end
end
