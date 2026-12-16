# frozen_string_literal: true

require "socket"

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
        @io.puts "[Lyn::Mail] To: #{msg.to} | From: #{msg.from} | Subject: #{msg.subject}"
        true
      end
    end

    class SmtpDriver
      def initialize(host: "127.0.0.1", port: 1025, domain: "localhost")
        @host = host
        @port = port.to_i
        @domain = domain
      end

      def deliver(msg)
        Mail.check_message!(msg)
        sock = TCPSocket.new(@host, @port)
        begin
          expect_code(sock, "220")
          cmd(sock, "EHLO #{@domain}", "250")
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

      def cmd(sock, line, expected)
        sock.write("#{line}\r\n")
        expect_code(sock, expected)
      end

      def expect_code(sock, expected)
        loop do
          line = sock.gets
          raise "SMTP connection closed" unless line
          raise "SMTP error: #{line.strip}" unless line.start_with?(expected)
          break if line[3] == " "
        end
      end

      def build_mime(msg)
        Mail.check_message!(msg)
        to_str = Array(msg.to).join(", ")
        body = (msg.html || msg.text).to_s
        ct = msg.html ? "text/html; charset=utf-8" : "text/plain; charset=utf-8"
        extra = (msg.headers || {}).map { |k, v| "#{k}: #{v}\r\n" }.join
        head = "From: #{msg.from}\r\nTo: #{to_str}\r\nSubject: #{Mail.encode_header(msg.subject)}\r\n#{extra}" \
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
