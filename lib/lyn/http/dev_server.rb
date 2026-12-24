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
      # Reason phrases (RFC 9110 and the other registered codes): a status not listed here gets none, not "OK"
      STATUS_TEXT = {
        100 => "Continue", 101 => "Switching Protocols", 103 => "Early Hints",
        200 => "OK", 201 => "Created", 202 => "Accepted", 203 => "Non-Authoritative Information", 204 => "No Content",
        205 => "Reset Content", 206 => "Partial Content", 207 => "Multi-Status",
        300 => "Multiple Choices", 301 => "Moved Permanently", 302 => "Found", 303 => "See Other", 304 => "Not Modified",
        307 => "Temporary Redirect", 308 => "Permanent Redirect",
        400 => "Bad Request", 401 => "Unauthorized", 402 => "Payment Required", 403 => "Forbidden", 404 => "Not Found",
        405 => "Method Not Allowed", 406 => "Not Acceptable", 407 => "Proxy Authentication Required",
        408 => "Request Timeout", 409 => "Conflict", 410 => "Gone", 411 => "Length Required",
        412 => "Precondition Failed", 413 => "Payload Too Large", 414 => "URI Too Long", 415 => "Unsupported Media Type",
        416 => "Range Not Satisfiable", 417 => "Expectation Failed", 418 => "I'm a teapot", 419 => "Page Expired",
        421 => "Misdirected Request", 422 => "Unprocessable Entity", 423 => "Locked", 424 => "Failed Dependency",
        425 => "Too Early", 426 => "Upgrade Required", 428 => "Precondition Required", 429 => "Too Many Requests",
        431 => "Request Header Fields Too Large", 451 => "Unavailable For Legal Reasons",
        500 => "Internal Server Error", 501 => "Not Implemented", 502 => "Bad Gateway", 503 => "Service Unavailable",
        504 => "Gateway Timeout", 505 => "HTTP Version Not Supported", 507 => "Insufficient Storage",
        508 => "Loop Detected", 511 => "Network Authentication Required"
      }.freeze

      # The status line for a status: "HTTP/1.1 409 Conflict"; an unregistered status has an empty reason
      def self.status_line(status)
        "HTTP/1.1 #{status.to_i} #{STATUS_TEXT.fetch(status.to_i, '')}".rstrip
      end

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
        @refusing = 0
        @connections_mutex = Mutex.new
      end

      attr_reader :host, :port

      # The address can't be listened on: in use, not allowed, or not this machine's
      class CannotListen < Lyn::Error; end

      def start
        @server = listen
        @port = @server.addr[1]
        @running = true
        puts "[lyn-ruby] Listening on http://#{@host}:#{@port} (hot reload: #{@app.project.config.hot_reload ? 'on' : 'off'})"
        if @app.project.config.studio_enabled?
          puts "[lyn-ruby] Lyn Studio UI: http://#{@host}:#{@port}#{@app.project.config.studio_path}"
        end
        if @app.respond_to?(:admin_enabled?) && @app.admin_enabled?
          puts "[lyn-ruby] Lyn Admin UI:  http://#{@host}:#{@port}#{@app.admin_prefix}"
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
            warn "[lyn-ruby] dev server: #{e.class}: waiting for connections to close"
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

      def listen
        TCPServer.new(@host, @port)
      rescue Errno::EADDRINUSE
        raise CannotListen, "Port #{@port} on #{@host} is in use by another program: stop it, or choose another port " \
                            "(--port=#{@port < 65_535 ? @port + 1 : 8080}, or \"port\" in lyn.json)"
      rescue Errno::EACCES, Errno::EPERM
        raise CannotListen, "Not allowed to listen on port #{@port} of #{@host}: ports below 1024 need more rights. Choose another one with --port"
      rescue Errno::EADDRNOTAVAIL, SocketError => e
        raise CannotListen, "Can't listen on #{@host}:#{@port}: #{e.message}. --host is an address of this machine"
      end

      # Serves the connection on a thread of its own, if there is room for one
      def accept_client(client)
        admitted = @connections_mutex.synchronize { @connections < MAX_CONNECTIONS && (@connections += 1) }
        unless admitted
          client.timeout = 1
          write_error(client, 503, "Too many connections")
          # (not on this thread, which takes the connections; when there are very many, some may miss the answer)
          return client.close if @connections_mutex.synchronize { @refusing >= MAX_REFUSING || !(@refusing += 1) }
          Thread.new do
            read_on(client)
            client.close
          ensure
            @connections_mutex.synchronize { @refusing -= 1 }
          end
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
      # Refused connections that are read for a moment more
      MAX_REFUSING = 32
      # What a client may still send after an answer that came before its request was read
      READ_ON_SECONDS = 3 # without a byte from the client
      READ_ON_AT_MOST = 30 # in all, for one that sends slowly
      READ_ON_BYTES = 64 * 1024 * 1024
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

      # The address that connected; nil when the connection is gone already
      def peer_address(sock)
        addr = sock.remote_address
        return addr.ip_address if addr.ip?
        "127.0.0.1" if addr.unix? # (its other end is always on this computer)
      rescue SystemCallError, IOError, SocketError
        nil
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

      # An error the server answers itself (before the app runs, or when it failed): the same JSON as the app's
      # errors, {"ok": false, "error": "..."}
      def write_error(sock, status, message)
        body = JSON.generate({ "ok" => false, "error" => message })
        sock.write("#{self.class.status_line(status)}\r\ncontent-type: application/json; charset=utf-8\r\n" \
                   "content-length: #{body.bytesize}\r\nconnection: close\r\n\r\n#{body}")
      rescue StandardError
        nil
      end

      # After an answer that came before the whole request was read: a connection closed while the client still sends is
      # reset, and the client may never see the answer. So the writing side is closed, and the rest read and dropped.
      def read_on(sock, seconds: READ_ON_SECONDS, left: READ_ON_BYTES)
        sock.close_write
        ends = now + READ_ON_AT_MOST
        while left.positive? && now < ends
          chunk = sock.read_nonblock(64 * 1024, exception: false)
          return if chunk.nil?
          chunk == :wait_readable ? (sock.wait_readable(seconds) or return) : left -= chunk.bytesize
        end
      rescue SystemCallError, IOError
        nil
      end

      def write_headers(sock, headers)
        headers.each do |k, v|
          name = k.to_s
          next unless Response::HEADER_NAME.match?(name)
          Array(Response.header_bytes(name, v)).each { |one| sock.write("#{name}: #{one}\r\n") }
        end
      end

      def serve_client(sock)
        # Asked before anything is read: a client that has reset its connection has no address any more, though what it
        # sent can still be read. Such a request came from nobody knows where, and is dropped
        peer = peer_address(sock)
        return if peer.nil?
        sock.timeout = WRITE_TIMEOUT
        lines, rest = read_head(sock)
        return unless lines

        method, raw_target, _proto = lines.shift.split(" ", 3)
        raise BadRequest.new("Bad Request") unless method && raw_target && method.match?(/\A[A-Za-z]{1,20}\z/)
        raw_target.force_encoding(Encoding::UTF_8)
        raise BadRequest.new("Bad Request") unless raw_target.valid_encoding?

        headers = parse_headers(lines)
        len = body_length(headers)
        # The app's limit for this request (JSON bodies and RPC calls have the smaller max_json_bytes), checked before
        # the body is read
        limit = if @app.respond_to?(:body_limit_for)
                  @app.body_limit_for("CONTENT_TYPE" => headers["content-type"].to_s, "PATH_INFO" => raw_target.split("?", 2).first)
                else
                  @app.project.config.max_body_bytes
                end
        raise BadRequest.new("Request body too large", 413) if limit && len > limit
        # curl and other clients send Expect: 100-continue with a large body, then wait (curl: 1 second) for the
        # server to say go on before sending it
        expect = headers["expect"].to_s.strip.downcase
        unless expect.empty?
          raise BadRequest.new("Expectation Failed", 417) unless expect == "100-continue"
          if len > rest.bytesize
            sock.write("HTTP/1.1 100 Continue\r\n\r\n")
            sock.flush
          end
        end
        body = len > 0 ? read_body(sock, len, rest.byteslice(0, len)) : ""
        raise BadRequest.new("Bad Request") if body.bytesize < len

        path, qs = raw_target.split("?", 2)
        env = {
          "REQUEST_METHOD" => method.upcase,
          "PATH_INFO" => path.empty? ? "/" : path,
          "QUERY_STRING" => qs.to_s,
          "REMOTE_ADDR" => peer,
          "rack.multithread" => true, "rack.multiprocess" => false, # (this is the only process of the app's server)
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

        if res_body.is_a?(Enumerator)
          # Streaming SSE response
          sock.write("#{self.class.status_line(status)}\r\n")
          write_headers(sock, res_headers)
          sock.write("connection: close\r\n\r\n")
          sock.flush
          res_body.each do |chunk|
            sock.write(chunk)
            sock.flush
          end
        else
          payload = res_body.is_a?(Array) ? res_body.join : res_body.to_s
          sock.write("#{self.class.status_line(status)}\r\n")
          write_headers(sock, res_headers.reject { |k, _| k.to_s.downcase == "content-length" })
          sock.write("content-length: #{payload.bytesize}\r\n")
          sock.write("connection: close\r\n\r\n")
          sock.write(payload) unless method.upcase == "HEAD"
          sock.flush
        end
      rescue BadRequest => e
        write_error(sock, e.status, e.message)
        read_on(sock) unless e.status == 408 # (that one has stopped sending)
      rescue Errno::EPIPE, Errno::ECONNRESET, IO::TimeoutError
        nil # the client went away, or stopped reading
      rescue StandardError, SystemStackError, NoMemoryError, ScriptError, SecurityError, SignalException, SystemExit => e
        # (not only StandardError: a SystemStackError ended the thread, and the client got no answer)
        frames = Lyn::SourceMap.app_frames(Lyn::SourceMap.remap!(e)).map { |f| "    #{f}" }
        warn(["[lyn-ruby] dev server: #{e.class}: #{Lyn::Config.log_message(e.message)}", *frames].join("\n"))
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
