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
        sock = TCPSocket.new(@host, @port)
        begin
          expect_code(sock, "220")
          cmd(sock, "EHLO #{@domain}", "250")
          cmd(sock, "MAIL FROM:<#{msg.from}>", "250")
          Array(msg.to).each { |rcpt| cmd(sock, "RCPT TO:<#{rcpt}>", "250") }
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
        to_str = Array(msg.to).join(", ")
        body = msg.html || msg.text.to_s
        ct = msg.html ? "text/html; charset=utf-8" : "text/plain; charset=utf-8"
        "From: #{msg.from}\r\nTo: #{to_str}\r\nSubject: #{msg.subject}\r\nMIME-Version: 1.0\r\nContent-Type: #{ct}\r\n\r\n#{body}"
      end
    end

    class << self
      attr_accessor :default_from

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
        driver.deliver(msg)
        msg
      end

      def deliver_component(project:, component:, props: {}, to:, subject:, from: nil)
        html, _ctx = project.render_fragment(component, props)
        deliver(to: to, from: from, subject: subject, html: html)
      end

      def reset!
        @driver = ArrayDriver.new
        @default_from = nil
      end
    end
  end
end
