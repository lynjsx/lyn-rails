# frozen_string_literal: true

require "socket"
require "openssl"
require "net/http"
require "timeout"
require "uri"
require "json"
require_relative "errors"
require_relative "config"
require_relative "queue"
require_relative "studio/activity_store"

module Lyn
  # Zero-dependency Mailer supporting .lynr component HTML emails, ArrayDriver (tests),
  # LogDriver (dev), and a pure-Ruby TCP SmtpDriver.
  module Mail
    Message = Struct.new(:to, :from, :subject, :html, :text, :headers, keyword_init: true)
    QUEUE_JOB = "lyn.mail"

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

    class DeliveryError < Lyn::Error; end

    # Used when no driver was set. In production it refuses to deliver (a password-reset mail must not vanish into
    # memory); elsewhere it keeps the message (Mail.sent) and says on stderr that it wasn't sent.
    class UnconfiguredDriver < ArrayDriver
      def deliver(msg)
        if Lyn::Config.production?
          raise DeliveryError, "No mail driver configured: call Lyn::Mail.use(Lyn::Mail::SmtpDriver.new(...)) or " \
                               "Lyn::Mail.use(Lyn::Mail::HttpApiDriver.new(...)) in app/boot.rb"
        end
        warn "[Lyn::Mail] not sent (no mail driver configured): To: #{Config.log_safe(Array(msg.to).join(', '))} | " \
             "Subject: #{Config.log_safe(msg.subject)}"
        super
      end
    end

    # Resend, Postmark or Mailgun over their HTTP APIs (Net::HTTP, no gem):
    #   Lyn::Mail.use(Lyn::Mail::HttpApiDriver.new(provider: :resend, api_key: ENV["RESEND_API_KEY"]))
    #   Lyn::Mail.use(Lyn::Mail::HttpApiDriver.new(provider: :mailgun, api_key: key, domain: "mg.example.com"))
    class HttpApiDriver
      ENDPOINTS = {
        resend: "https://api.resend.com/emails",
        postmark: "https://api.postmarkapp.com/email",
        mailgun: "https://api.mailgun.net/v3/%<domain>s/messages"
      }.freeze

      attr_reader :provider
      attr_writer :http # ->(url, headers, body) { [status, body] }: tests replace it

      def initialize(provider:, api_key:, domain: nil, endpoint: nil, timeout: 15)
        @provider = provider.to_sym
        raise ArgumentError, "Unknown mail provider #{provider} (resend, postmark, mailgun)" unless ENDPOINTS.key?(@provider)
        raise ArgumentError, "Mailgun needs domain:" if @provider == :mailgun && domain.to_s.empty? && endpoint.nil?
        @api_key = api_key.to_s
        @url = endpoint || format(ENDPOINTS[@provider], domain: domain.to_s)
        @timeout = timeout
      end

      def deliver(msg)
        headers, body = request_for(msg)
        status, answer = http.call(@url, headers, body)
        return true if status.to_i.between?(200, 299)
        raise DeliveryError, "#{@provider} refused the message (HTTP #{status}): #{answer.to_s[0, 200]}"
      end

      def request_for(msg)
        to = Array(msg.to).map { |a| Mail.format_address(a) }
        extra = (msg.headers || {}).to_h
        case @provider
        when :resend
          [{ "authorization" => "Bearer #{@api_key}", "content-type" => "application/json" },
           JSON.generate({ "from" => Mail.format_address(msg.from), "to" => to, "subject" => msg.subject, "html" => msg.html,
                           "text" => msg.text, "headers" => extra.empty? ? nil : extra }.compact)]
        when :postmark
          [{ "x-postmark-server-token" => @api_key, "content-type" => "application/json", "accept" => "application/json" },
           JSON.generate({ "From" => Mail.format_address(msg.from), "To" => to.join(", "), "Subject" => msg.subject,
                           "HtmlBody" => msg.html, "TextBody" => msg.text,
                           "Headers" => extra.map { |k, v| { "Name" => k.to_s, "Value" => v.to_s } } }.compact)]
        when :mailgun
          form = [["from", Mail.format_address(msg.from)], *to.map { |a| ["to", a] }, ["subject", msg.subject.to_s]]
          form << ["html", msg.html] if msg.html
          form << ["text", msg.text] if msg.text
          extra.each { |k, v| form << ["h:#{k}", v.to_s] }
          [{ "authorization" => "Basic #{["api:#{@api_key}"].pack('m0')}", "content-type" => "application/x-www-form-urlencoded" },
           URI.encode_www_form(form)]
        end
      end

      private

      def http
        @http ||= lambda do |url, headers, body|
          uri = URI(url)
          Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: @timeout, read_timeout: @timeout) do |h|
            req = Net::HTTP::Post.new(uri)
            headers.each { |k, v| req[k] = v }
            req.body = body
            res = h.request(req)
            [res.code.to_i, res.body.to_s]
          end
        end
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
          begin
            cmd(sock, "QUIT", "221")
          rescue SmtpError, SystemCallError, IOError, OpenSSL::SSL::SSLError
            nil # (the server has the message: as an error, a queued mail would be sent again)
          end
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
        Timeout.timeout(@timeout) { ssl.connect }
        ssl.post_connection_check(@host) if @verify
        ssl
      rescue IO::TimeoutError, Timeout::Error
        raise SmtpError, "SMTP timeout"
      end

      def cmd(sock, line, expected)
        sock.write("#{line}\r\n")
        expect_code(sock, expected)
      end

      # RFC 5321 replies have lines of at most 512 bytes; a server that sends more, or never ends its reply, is cut off
      MAX_REPLY_LINE = 4096
      MAX_REPLY_LINES = 100

      # A TLS socket keeps what it has read in a buffer of its own: waiting for the connection would then wait for lines
      # that are here already (the whole reply comes at once), so the time is limited around the read
      def read_line(sock)
        return Timeout.timeout(@timeout) { sock.gets("\n", MAX_REPLY_LINE) } if sock.is_a?(OpenSSL::SSL::SSLSocket)
        raise SmtpError, "SMTP timeout" if sock.respond_to?(:wait_readable) && !sock.wait_readable(@timeout)
        sock.gets("\n", MAX_REPLY_LINE)
      rescue IO::TimeoutError, Timeout::Error
        raise SmtpError, "SMTP timeout"
      end

      # Reads a (multi-line) reply; returns its lines
      def expect_code(sock, expected)
        lines = []
        loop do
          raise SmtpError, "SMTP reply too long" if lines.length >= MAX_REPLY_LINES
          line = read_line(sock)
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
        Thread.current[:lyn_mail_built] = [["MIME-Version", "1.0"], ["Content-Type", ct]] # (for Studio's Sent Mail)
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
        @driver ||= UnconfiguredDriver.new
      end

      # Sends the message from a background job (Lyn::Queue) instead of now; returns the job id
      def queue(to:, subject:, html: nil, text: nil, from: nil, headers: {}, delay: 0)
        msg = Message.new(to: to, from: from || default_from || "noreply@localhost", subject: subject, html: html,
                          text: text, headers: headers)
        check_message!(msg)
        Lyn::Queue.dispatch(QUEUE_JOB, msg.to_h.transform_keys(&:to_s), delay: delay)
      end

      # Tests: every message is kept instead of sent. Returns the driver (driver.sent)
      def fake!
        use(ArrayDriver.new).tap { @fake = true }
      end

      # The messages kept by an ArrayDriver (fake!), optionally only those to an address / with a subject
      def sent(to: nil, subject: nil)
        list = driver.respond_to?(:sent) ? driver.sent : []
        list.select do |m|
          (to.nil? || Array(m.to).any? { |a| address_of(a).casecmp?(address_of(to)) }) &&
            (subject.nil? || (subject.is_a?(Regexp) ? subject.match?(m.subject.to_s) : m.subject.to_s == subject.to_s))
        end
      end

      # Raises unless a message matching to:/subject: (and the block, if given) was sent. Returns the messages.
      def assert_sent(to: nil, subject: nil, count: nil, &block)
        found = sent(to: to, subject: subject)
        found = found.select(&block) if block
        ok = count.nil? ? !found.empty? : found.length == count
        unless ok
          raise assertion_error, "Expected #{count || 'a'} mail#{" to #{to}" if to}#{" with subject #{subject.inspect}" if subject}, " \
                                 "found #{found.length} (#{sent.length} sent in all)"
        end
        found
      end

      def assert_nothing_sent
        raise assertion_error, "Expected no mail, #{sent.length} sent" unless sent.empty?
        true
      end

      def use(drv)
        @fake = false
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
        hand_over(msg)
        msg
      end

      def deliver_component(project:, component:, props: {}, to:, subject:, from: nil)
        html = project.render_component(component, props).to_s
        deliver(to: to, from: from, subject: subject, html: html)
      end

      def reset!
        @driver = UnconfiguredDriver.new
        @fake = false
        @default_from = nil
      end

      private

      # Gives the message to the driver. In development, Lyn Studio's Sent Mail keeps what became of it (not of fake!'s)
      def hand_over(msg)
        store = @fake ? nil : Lyn::Studio::ActivityStore.keeping
        return driver.deliver(msg) if store.nil?
        Thread.current[:lyn_mail_built] = nil
        at = Time.now
        kept = ->(status, error = nil) { store.add_mail(msg, transport: transport_name, status: status, at: at, error: error, built: Thread.current[:lyn_mail_built]) }
        begin
          answer = driver.deliver(msg)
        rescue StandardError => e
          kept.call("failed", e.message.to_s.empty? ? e.class.name : e.message)
          raise
        end
        nowhere = [ArrayDriver, LogDriver].any? { |kind| driver.is_a?(kind) }
        # (a driver of the app's own may say no without an exception)
        answer == false ? kept.call("failed", "The mail wasn't sent") : kept.call(nowhere ? "logged" : "sent")
        answer
      end

      # The driver's name in Studio: never a host, a user or a key
      def transport_name
        case driver
        when SmtpDriver then "smtp"
        when LogDriver then "log"
        when ArrayDriver then "memory"
        when HttpApiDriver then driver.provider.to_s
        else Lyn::Studio::Text.name_of(driver)
        end
      end

      def assertion_error
        defined?(::Minitest::Assertion) ? ::Minitest::Assertion : Lyn::Error
      end
    end
  end
end

# A queued mail is delivered by whichever process runs the job, even one that never called Mail.queue
Lyn::Queue.builtin(Lyn::Mail::QUEUE_JOB) do |payload, _job|
  m = payload.to_h
  Lyn::Mail.deliver(to: m["to"], subject: m["subject"], html: m["html"], text: m["text"], from: m["from"],
                    headers: m["headers"] || {})
  { "sent_to" => m["to"] }
end if defined?(Lyn::Queue)
