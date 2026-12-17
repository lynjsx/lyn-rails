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
        500 => "Internal Server Error", 501 => "Not Implemented", 503 => "Service Unavailable"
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
        @connections = 0
        @connections_mutex = Mutex.new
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
            accept_client(client)
          rescue IOError, Errno::EBADF
            break
          rescue Errno::EMFILE, Errno::ENFILE, Errno::ENOBUFS, Errno::ENOMEM, Errno::ECONNABORTED, ThreadError => e
            # Out of file descriptors or threads, or a client that left while waiting: ending the server here let
            # anyone stop it by opening connections. Those being served end, and then there is room again.
            warn "[lyn-rails] dev server: #{e.class}: waiting for connections to close"
            sleep 0.1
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

      # Serves the connection on a thread of its own, if there is room for one
      def accept_client(client)
        admitted = @connections_mutex.synchronize { @connections < MAX_CONNECTIONS && (@connections += 1) }
        unless admitted
          client.timeout = 1
          write_error(client, 503, "Too many connections")
          client.close rescue nil
          return
        end
        Thread.new(client) do |sock|
          serve_client(sock)
        ensure
          @connections_mutex.synchronize { @connections -= 1 }
        end
      end

      MAX_LINE = 8 * 1024
      MAX_HEADERS = 100
      # Seconds without a byte from the client, and for the whole request head however it is sent
      READ_TIMEOUT = 15
      # A body may take this long, plus a second for each MIN_BODY_RATE bytes
      BODY_TIMEOUT = 30
      MIN_BODY_RATE = 10 * 1024
      # Seconds one write may wait for a client that has stopped reading
      WRITE_TIMEOUT = 30
      # Connections served at once (each has its thread); more get 503. At most half the file descriptors this process
      # may open, since pages need some too (files, sqlite3)
      MAX_CONNECTIONS = if Process.respond_to?(:getrlimit) # not on Windows
                          [1024, [Process.getrlimit(:NOFILE).first / 2, 16].max].min
                        else
                          256
                        end
      # Headers a request can have only once: which of two counts is a guess, and a proxy in front may guess otherwise
      SINGLE_HEADERS = %w[host content-length content-type transfer-encoding authorization].freeze

      class BadRequest < StandardError
        attr_reader :status

        def initialize(message, status = 400)
          @status = status
          super(message)
        end
      end

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      # At most max bytes, as soon as there are any; nil at the end of the stream. Never blocks past the idle timeout
      # or the deadline, also when the client stops in the middle of a line.
      def read_some(sock, max, deadline)
        loop do
          chunk = sock.read_nonblock(max, exception: false)
          return chunk unless chunk == :wait_readable
          wait = [READ_TIMEOUT, deadline - now].min
          raise BadRequest.new("Request Timeout", 408) if wait <= 0 || !sock.wait_readable(wait)
        end
      end

      # The lines of the request head (without their line ends) and the bytes read after it; nil when the client
      # closed the connection without sending one. The whole head has one deadline: a timeout for each read alone let
      # a client that sends a byte now and then hold its thread for ever.
      def read_head(sock)
        deadline = now + READ_TIMEOUT
        buf = "".b
        lines = []
        pos = 0
        loop do
          while (nl = buf.index("\n", pos))
            raise BadRequest.new("Request Header Fields Too Large", 431) if nl - pos > MAX_LINE
            line = buf.byteslice(pos, nl - pos).delete_suffix("\r")
            pos = nl + 1
            return [lines, buf.byteslice(pos..)] if line.empty? && !lines.empty?
            next if line.empty? # blank lines before the request line are allowed
            lines << line
            raise BadRequest.new("Request Header Fields Too Large", 431) if lines.length > MAX_HEADERS + 1
          end
          raise BadRequest.new("Request Header Fields Too Large", 431) if buf.bytesize - pos > MAX_LINE
          chunk = read_some(sock, 16 * 1024, deadline)
          if chunk.nil?
            return nil if lines.empty?
            raise BadRequest.new("Bad Request")
          end
          buf << chunk
        end
      end

      # Header lines as a Hash. Refused rather than guessed at: names that aren't tokens ("Host :", a folded line), and
      # a NUL or bare CR in a value.
      def parse_headers(lines)
        lines.each_with_object({}) do |line, headers|
          name, value = line.split(":", 2)
          raise BadRequest.new("Bad Request") if value.nil? || !Response::HEADER_NAME.match?(name)
          value = value.gsub(/\A[ \t]+|[ \t]+\z/n, "")
          raise BadRequest.new("Bad Request") if value.match?(/[\x00\r]/n)
          key = name.downcase
          # X_Forwarded_For would become the same CGI variable as X-Forwarded-For, the one a proxy sets: dropped, as
          # nginx and Apache do
          next if key.include?("_")
          value = value.force_encoding(Encoding::UTF_8)
          if !headers.key?(key)
            headers[key] = value
          elsif SINGLE_HEADERS.include?(key)
            raise BadRequest.new("Bad Request")
          else
            headers[key] = "#{headers[key]}#{key == 'cookie' ? '; ' : ', '}#{value}"
          end
        end
      end

      # The body's length. Chunked bodies aren't supported, and saying so beats dropping them: with both headers, a
      # proxy that reads the other one would see a different request than this server does.
      def body_length(headers)
        raise BadRequest.new("Not Implemented", 501) if headers.key?("transfer-encoding")
        raw = headers["content-length"]
        return 0 if raw.nil?
        raise BadRequest.new("Bad Request") unless raw.match?(/\A\d{1,18}\z/)
        raw.to_i
      end

      def read_body(sock, len, buf = +"")
        deadline = now + BODY_TIMEOUT + (len / MIN_BODY_RATE)
        while buf.bytesize < len
          chunk = read_some(sock, [len - buf.bytesize, 64 * 1024].min, deadline)
          break if chunk.nil?
          buf << chunk
        end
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
        sock.timeout = WRITE_TIMEOUT
        lines, rest = read_head(sock)
        return unless lines

        method, raw_target, _proto = lines.shift.split(" ", 3)
        return write_error(sock, 400, "Bad Request") unless method && raw_target && method.match?(/\A[A-Za-z]{1,20}\z/)
        raw_target.force_encoding(Encoding::UTF_8)
        raise BadRequest.new("Bad Request") unless raw_target.valid_encoding?

        headers = parse_headers(lines)
        len = body_length(headers)
        limit = @app.project.config.max_body_bytes
        raise BadRequest.new("Payload Too Large", 413) if limit && len > limit
        body = len > 0 ? read_body(sock, len, rest.byteslice(0, len)) : ""
        raise BadRequest.new("Bad Request") if body.bytesize < len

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
      rescue Errno::EPIPE, Errno::ECONNRESET, IO::TimeoutError
        nil # the client went away, or stopped reading
      rescue StandardError => e
        frames = Lyn::SourceMap.app_frames(Lyn::SourceMap.remap!(e)).map { |f| "    #{f}" }
        warn(["[lyn-rails] dev server: #{e.class}: #{Lyn::Config.log_message(e.message)}", *frames].join("\n"))
        write_error(sock, 500, "Internal Server Error")
      ensure
        # Rack: a body is closed when the response is over, also when the client left before it was sent
        (res_body.close rescue nil) if res_body.respond_to?(:close)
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
