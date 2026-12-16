# frozen_string_literal: true

require "json"
require "socket"
require "stringio"
require "io/wait"
require_relative "app"

module Lyn
  module Http
    # Zero-dependency pure-Ruby HTTP/1.1 dev server (uses stdlib TCPServer only — no WEBrick/Puma required).
    class DevServer
      STATUS_TEXT = {
        200 => "OK", 201 => "Created", 204 => "No Content",
        301 => "Moved Permanently", 302 => "Found", 304 => "Not Modified",
        308 => "Permanent Redirect",
        400 => "Bad Request", 401 => "Unauthorized", 403 => "Forbidden",
        404 => "Not Found", 408 => "Request Timeout", 413 => "Payload Too Large",
        415 => "Unsupported Media Type", 419 => "Page Expired",
        422 => "Unprocessable Entity", 429 => "Too Many Requests", 431 => "Request Header Fields Too Large",
        500 => "Internal Server Error", 503 => "Service Unavailable"
      }.freeze

      def initialize(app, host: "127.0.0.1", port: 8080, hmr_interval: 0.15)
        @app = app
        @host = host
        @port = port.to_i
        @hmr_interval = hmr_interval.to_f
        @running = false
        @server = nil
        @sse_mutex = Mutex.new
        @sse_sockets = []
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
        if @app.respond_to?(:admin_enabled?) && @app.admin_enabled?
          puts "[lyn-rails] Lyn Admin UI:  http://#{@host}:#{@port}#{@app.admin_prefix}"
        end
        $stdout.flush

        # Closing the listening socket inside the trap itself would fight the accept() it interrupts
        trap("INT") { Thread.new { stop } } if Thread.current == Thread.main
        trap("TERM") { Thread.new { stop } } if Thread.current == Thread.main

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
        @sse_mutex.synchronize do
          @running = false
          @sse_sockets.each { |s| s.close rescue nil }
          @sse_sockets.clear
        end
        @server&.close
      rescue IOError
        nil
      end

      private

      MAX_LINE = 8 * 1024
      MAX_HEADERS = 100
      READ_TIMEOUT = 15

      class BadRequest < StandardError
        attr_reader :status

        def initialize(message, status = 400)
          @status = status
          super(message)
        end
      end

      # One line of the request head: at most MAX_LINE bytes, within READ_TIMEOUT (a client that sends nothing,
      # or a byte a minute, must not hold its thread forever)
      def read_line(sock)
        raise BadRequest.new("Request Timeout", 408) unless sock.wait_readable(READ_TIMEOUT)
        line = sock.gets("\n", MAX_LINE + 1)
        raise BadRequest.new("Request Header Fields Too Large", 431) if line && line.bytesize > MAX_LINE && !line.end_with?("\n")
        line
      end

      def read_body(sock, len)
        buf = +""
        while buf.bytesize < len
          raise BadRequest.new("Request Timeout", 408) unless sock.wait_readable(READ_TIMEOUT)
          chunk = sock.readpartial([len - buf.bytesize, 64 * 1024].min)
          buf << chunk
        end
        buf
      rescue EOFError
        buf
      end

      def write_error(sock, status, message)
        reason = STATUS_TEXT.fetch(status, "Error")
        sock.write("HTTP/1.1 #{status} #{reason}\r\ncontent-type: text/plain\r\ncontent-length: #{message.bytesize}\r\nconnection: close\r\n\r\n#{message}")
      rescue StandardError
        nil
      end

      def write_headers(sock, headers)
        headers.each do |k, v|
          name = k.to_s
          next unless Response::HEADER_NAME.match?(name)
          sock.write("#{name}: #{Response.clean_header_value(v)}\r\n")
        end
      end

      def serve_client(sock)
        req_line = read_line(sock)
        return unless req_line

        method, raw_target, _proto = req_line.strip.split(" ", 3)
        return unless method && raw_target

        headers = {}
        count = 0
        while (line = read_line(sock))
          break if line == "\r\n" || line == "\n"
          count += 1
          raise BadRequest.new("Request Header Fields Too Large", 431) if count > MAX_HEADERS
          k, v = line.split(":", 2)
          headers[k.strip.downcase] = v.strip if k && v
        end

        len = headers["content-length"].to_i
        raise BadRequest.new("Bad Request") if len.negative?
        limit = @app.project.config.max_body_bytes
        raise BadRequest.new("Payload Too Large", 413) if limit && len > limit
        body = len > 0 ? read_body(sock, len) : ""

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

        cfg = @app.project.config
        if env["REQUEST_METHOD"] == "GET" && env["PATH_INFO"] == "/_lyn/hmr" &&
           cfg.hot_reload && !Lyn::Config.production? &&
           headers["accept"].to_s.downcase.include?("text/event-stream")
          hmr_req = Request.new(env)
          if @app.hmr_access_refusal(hmr_req).nil?
            stream_hmr_sse(sock)
            return
          end
        end

        status, res_headers, res_body = @app.call(env)
        reason = STATUS_TEXT.fetch(status.to_i, "OK")

        if res_body.is_a?(Enumerator)
          # Streaming SSE response
          sock.write("HTTP/1.1 #{status} #{reason}\r\n")
          write_headers(sock, res_headers)
          sock.write("connection: close\r\n\r\n")
          sock.flush
          res_body.each do |chunk|
            sock.write(chunk)
            sock.flush
          end
        else
          payload = res_body.is_a?(Array) ? res_body.join : res_body.to_s
          sock.write("HTTP/1.1 #{status} #{reason}\r\n")
          write_headers(sock, res_headers.reject { |k, _| k.to_s.downcase == "content-length" })
          sock.write("content-length: #{payload.bytesize}\r\n")
          sock.write("connection: close\r\n\r\n")
          sock.write(payload) unless method.upcase == "HEAD"
          sock.flush
        end
      rescue BadRequest => e
        write_error(sock, e.status, e.message)
      rescue StandardError => e
        frames = Lyn::SourceMap.app_frames(Lyn::SourceMap.remap!(e)).map { |f| "    #{f}" }
        warn(["[lyn-rails] dev server: #{e.class}: #{e.message}", *frames].join("\n"))
        write_error(sock, 500, "Internal Server Error")
      ensure
        sock.close rescue nil
      end

      def stream_hmr_sse(sock)
        admitted = @sse_mutex.synchronize do
          if @running
            @sse_sockets << sock
            true
          else
            false
          end
        end
        return unless admitted

        sock.write(
          "HTTP/1.1 200 OK\r\n" \
          "content-type: text/event-stream; charset=utf-8\r\n" \
          "cache-control: no-store\r\n" \
          "x-accel-buffering: no\r\n" \
          "connection: close\r\n\r\n"
        )
        last = @app.project.hmr_fingerprint
        sock.write("data: #{JSON.generate(last)}\n\n")
        sock.flush

        ticks = 0
        while @running
          if sock.wait_readable(@hmr_interval)
            chunk = sock.read_nonblock(1024, exception: false)
            break if chunk.nil?
          end
          break unless @running

          now = @app.project.hmr_fingerprint
          if now["code"] != last["code"] || now["css"] != last["css"]
            last = now
            sock.write("data: #{JSON.generate(last)}\n\n")
            sock.flush
            ticks = 0
          else
            ticks += 1
            if ticks >= 100
              sock.write(": keepalive\n\n")
              sock.flush
              ticks = 0
            end
          end
        end
      rescue IOError, Errno::EPIPE, Errno::ECONNRESET, Errno::EBADF
        nil
      ensure
        @sse_mutex.synchronize { @sse_sockets.delete(sock) }
      end
    end
  end
end
