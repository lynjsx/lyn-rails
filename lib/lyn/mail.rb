# frozen_string_literal: true

require "socket"
require "openssl"
require_relative "errors"
require_relative "config"

module Lyn
  # Zero-dependency Mailer supporting .lynr component HTML emails, ArrayDriver (tests),
  # LogDriver (dev), and a pure-Ruby TCP SmtpDriver.
  module Mail
    Message = Struct.new(:to, :from, :subject, :html, :text, :headers, keyword_init: true)

    class ArrayDriver
      attr_reader :sent

      def initialize
        @sent = []
      end

      def deliver(msg)
        @sent << msg
        true
      end

      def clear!
        @sent.clear
      end
    end

    class LogDriver
      def initialize(io: $stdout)
        @io = io
      end

      def deliver(msg)
        @io.puts "[Lyn::Mail] To: #{Config.log_safe(msg.to)} | From: #{Config.log_safe(msg.from)} | " \
                 "Subject: #{Config.log_safe(msg.subject)}"
        true
      end
    end

    # SMTP over TCP. tls: :starttls upgrades the connection before anything else is sent, and fails if the server
    # doesn't offer it (no silent fallback to plain text); tls: :ssl (port 465) is TLS from the first byte. The
    # server's certificate and host name are verified unless verify: false. AUTH (PLAIN) is only sent over TLS:
    # with a username and no TLS, delivery raises rather than send the password in clear.
    class SmtpDriver
      # A refused command, a closed connection or a timeout (a RuntimeError, as before TLS support)
      class SmtpError < RuntimeError; end

      def initialize(host: "127.0.0.1", port: 1025, domain: "localhost", username: nil, password: nil, tls: nil,
                     verify: true, timeout: 10)
        @host = host
        @port = port.to_i
        @domain = domain
        @username = username
        @password = password
        @tls = tls&.to_sym
        @verify = verify
        @timeout = timeout
        raise ArgumentError, "tls: must be nil, :starttls or :ssl" unless [nil, :starttls, :ssl].include?(@tls)
      end

      def deliver(msg)
        Mail.check_message!(msg)
        if @username && !@username.to_s.empty? && @tls.nil?
          raise Lyn::Error, "SMTP AUTH needs tls: :starttls or :ssl (the password would be sent in clear)"
        end
        sock = Socket.tcp(@host, @port, connect_timeout: @timeout)
        sock.timeout = @timeout # each read and write, also in the middle of a line
        begin
          sock = wrap_tls(sock) if @tls == :ssl
          expect_code(sock, "220")
          ehlo = cmd(sock, "EHLO #{@domain}", "250")
          if @tls == :starttls
            unless ehlo.any? { |l| l[4..].to_s.strip.upcase.start_with?("STARTTLS") }
              raise Lyn::Error, "SMTP server #{@host} does not offer STARTTLS"
            end
            cmd(sock, "STARTTLS", "220")
            sock = wrap_tls(sock)
            cmd(sock, "EHLO #{@domain}", "250")
          end
          if @username && !@username.to_s.empty?
            token = ["\0#{@username}\0#{@password}"].pack("m0")
            cmd(sock, "AUTH PLAIN #{token}", "235")
          end
          cmd(sock, "MAIL FROM:<#{Mail.address_of(msg.from)}>", "250")
          Array(msg.to).each { |rcpt| cmd(sock, "RCPT TO:<#{Mail.address_of(rcpt)}>", "250") }
          cmd(sock, "DATA", "354")
          raw = build_mime(msg)
          sock.write("#{raw}\r\n.\r\n")
          expect_code(sock, "250")
          cmd(sock, "QUIT", "221")
        ensure
          sock.close rescue nil
        end
        true
      end

      private

      def wrap_tls(sock)
        ctx = OpenSSL::SSL::SSLContext.new
        ctx.min_version = OpenSSL::SSL::TLS1_2_VERSION
        if @verify
          ctx.verify_mode = OpenSSL::SSL::VERIFY_PEER
          ctx.verify_hostname = true
          ctx.cert_store = OpenSSL::X509::Store.new.tap(&:set_default_paths)
        else
          ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
        end
        ssl = OpenSSL::SSL::SSLSocket.new(sock, ctx)
        ssl.hostname = @host
        ssl.sync_close = true
        ssl.connect
        ssl.post_connection_check(@host) if @verify
        ssl
      end

      def cmd(sock, line, expected)
        sock.write("#{line}\r\n")
        expect_code(sock, expected)
      end

      # RFC 5321 replies have lines of at most 512 bytes; a server that sends more, or never ends its reply, is cut off
      MAX_REPLY_LINE = 4096
      MAX_REPLY_LINES = 100

      # Reads a (multi-line) reply; returns its lines
      def expect_code(sock, expected)
        lines = []
        loop do
          raise SmtpError, "SMTP reply too long" if lines.length >= MAX_REPLY_LINES
          raise SmtpError, "SMTP timeout" if sock.respond_to?(:wait_readable) && !sock.wait_readable(@timeout)
          line = begin
            sock.gets("\n", MAX_REPLY_LINE)
          rescue IO::TimeoutError
            raise SmtpError, "SMTP timeout"
          end
          raise SmtpError, "SMTP connection closed" unless line
          raise SmtpError, "SMTP reply too long" if line.bytesize >= MAX_REPLY_LINE
          raise SmtpError, "SMTP error: #{line.strip}" unless line.start_with?(expected)
          lines << line
          break if line[3] == " "
        end
        lines
      end

      def build_mime(msg)
        Mail.check_message!(msg)
        to_str = Array(msg.to).map { |a| Mail.format_address(a) }.join(", ")
        body = (msg.html || msg.text).to_s
        ct = msg.html ? "text/html; charset=utf-8" : "text/plain; charset=utf-8"
        extra = (msg.headers || {}).map { |k, v| "#{k}: #{v}\r\n" }.join
        head = "From: #{Mail.format_address(msg.from)}\r\nTo: #{to_str}\r\nSubject: #{Mail.encode_header(msg.subject)}\r\n#{extra}" \
               "MIME-Version: 1.0\r\nContent-Type: #{ct}\r\n\r\n"
        head + Mail.smtp_body(body)
      end
    end

    # local@domain, optionally inside a display name: "Ann <ann@example.com>"
    ADDRESS = /\A[^\s<>@,;:"\\]+@[^\s<>@,;:"\\]+\z/

    class << self
      attr_accessor :default_from

      # Refuses a message whose headers or addresses could add headers, recipients or SMTP commands:
      # CR, LF and NUL end a header line (or an SMTP command), and an address must be one local@domain.
      def check_message!(msg)
        [msg.from, msg.subject, *Array(msg.to)].each { |v| check_header_value!(v) }
        (msg.headers || {}).each do |k, v|
          raise ArgumentError, "Invalid mail header name #{k.inspect}" unless k.to_s.match?(/\A[A-Za-z0-9-]+\z/)
          check_header_value!(v)
        end
        [msg.from, *Array(msg.to)].each { |a| address_of(a) }
        msg
      end

      def check_header_value!(value)
        raise ArgumentError, "Mail header contains a line break or NUL" if value.to_s.match?(/[\r\n\0]/)
      end

      # The bare address of "Name <a@b.c>" or "a@b.c"; raises unless it is one valid-looking address
      def address_of(value)
        str = value.to_s.strip
        addr = str[/<([^<>]*)>\s*\z/, 1] || str
        raise ArgumentError, "Invalid mail address #{value.to_s.inspect}" unless addr.match?(ADDRESS)
        addr
      end

      # "Name <a@b.c>" for a header, with the display name quoted (or RFC 2047 encoded) so a comma or another
      # address inside it ("a@evil.com, Bob") is part of the name, not a second recipient
      def format_address(value)
        str = value.to_s.strip
        addr = address_of(str)
        name = str.sub(/<[^<>]*>\s*\z/, "").strip.delete_prefix('"').delete_suffix('"')
        return addr if name.empty? || name == addr
        shown = name.ascii_only? ? %("#{name.gsub(/["\\]/) { |c| "\\#{c}" }}") : encode_header(name)
        "#{shown} <#{addr}>"
      end

      # RFC 2047 encoded-word for non-ASCII header text
      def encode_header(value)
        str = value.to_s
        return str if str.ascii_only?
        "=?UTF-8?B?#{[str].pack('m0')}?="
      end

      # Body lines ending in CRLF (a bare CR or LF is how SMTP smuggling starts) and dot-stuffed: a line that
      # starts with "." gets another, so a line holding only "." can't end DATA early
      def smtp_body(body)
        body.to_s.gsub(/\r\n|\r|\n/, "\r\n").gsub(/^\./, "..")
      end

      def driver
        @driver ||= ArrayDriver.new
      end

      def use(drv)
        @driver = drv
      end

      def deliver(to:, subject:, html: nil, text: nil, from: nil, headers: {})
        msg = Message.new(
          to: to,
          from: from || default_from || "noreply@localhost",
          subject: subject,
          html: html,
          text: text,
          headers: headers
        )
        check_message!(msg)
        driver.deliver(msg)
        msg
      end

      def deliver_component(project:, component:, props: {}, to:, subject:, from: nil)
        html = project.render_component(component, props).to_s
        deliver(to: to, from: from, subject: subject, html: html)
      end

      def reset!
        @driver = ArrayDriver.new
        @default_from = nil
      end
    end
  end
end
