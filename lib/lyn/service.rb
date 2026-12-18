# frozen_string_literal: true

require "json"
require "net/http"
require "uri"
require "openssl"
require "securerandom"
require_relative "auth"
require_relative "errors"

module Lyn
  # Microservices RPC mesh & `--split` service router.
  # Lets one Lyn app offload heavy server functions to dedicated service instances with HMAC-SHA256 signing.
  module Service
    # status and data: what the other node answered (503 when it couldn't be reached)
    class Error < StandardError
      attr_reader :status, :data

      def initialize(message = "The service call failed", status: nil, data: nil)
        @status = status
        @data = data
        super(message)
      end
    end

    # What a node answers when it doesn't accept the signature: a mistake in the setup, not the visitor's
    SIGNATURE_REFUSED = ["Invalid service signature", "Service secret not configured"].freeze

    class << self
      def registry
        @registry ||= {}
      end

      # base_url: one URL, or several (an array, or separated by commas): calls take turns, and go to the next one when
      # a node can't be reached. timeout: seconds a forwarded browser call may take.
      def register(name, base_url, secret: nil, rpc_path: "/_lyn/rpc", timeout: 30)
        urls = (base_url.is_a?(Array) ? base_url : base_url.to_s.split(",")).map { |u| u.to_s.strip.chomp("/") }.reject(&:empty?)
        raise ArgumentError, "The service #{name} needs a URL" if urls.empty?
        registry[name.to_s] = {
          url: urls.first, urls: urls, turn: 0,
          secret: secret || ENV["LYN_SERVICE_SECRET"],
          rpc_path: rpc_path, timeout: timeout
        }
      end

      # Whether the functions marked `service "name"` run on another node: the app knows its address, and this process
      # isn't that service itself
      def remote?(name)
        registry.key?(name.to_s) && ENV["LYN_SPLIT_ROLE"] != name.to_s
      end

      # A browser's call, sent on to the service the function belongs to. The caller has checked its guards already.
      # The function's own errors (RpcError, validate) reach the browser as they would without the service.
      def forward(service_name, fn_name, args, user: nil)
        cfg = registry.fetch(service_name.to_s)
        raise Error, "The service #{service_name} has no secret: set LYN_SERVICE_SECRET on every node" if cfg[:secret].to_s.empty?
        call(service_name, fn_name, args, timeout: cfg[:timeout], user: user)
      rescue SystemCallError, SocketError, Timeout::Error, IOError, OpenSSL::SSL::SSLError, JSON::ParserError => e
        warn "[lyn-rails] service #{service_name}: #{e.class}: #{e.message}"
        raise Lyn::RpcError.new("The #{service_name} service is not available", 503)
      rescue Error => e
        raise if e.status.nil? || e.status >= 500 || SIGNATURE_REFUSED.include?(e.message)
        raise Lyn::RpcError.new(e.message, e.status, data: e.data)
      end

      # The user a forwarded call is for, as the service's Lyn::Auth.current_user: a hash without its secrets, or the id
      # of any other object
      def carried_user(user)
        return nil if user.nil?
        return { "id" => user.respond_to?(:id) ? user.id : user.to_s } unless user.is_a?(Hash)
        user.transform_keys(&:to_s).reject { |k, _| k.match?(/password|secret|token/i) }
      end

      # How long a signed call stays valid: a captured request can't be replayed after this
      MAX_SKEW = 300
      # Nonces seen within MAX_SKEW, at most this many (oldest dropped first)
      MAX_NONCES = 100_000

      # Signature header value: "t=<unix seconds>,n=<nonce>,v1=<hex HMAC-SHA256>" over
      # "<t>.<nonce>.<METHOD>.<path>.<body>". The time bounds how long a captured call is any good, the nonce makes
      # it single-use within that time, and method + path stop it being sent to another endpoint.
      def sign(body, secret, ts: Time.now.to_i, nonce: SecureRandom.hex(16), method: "POST", path: "/_lyn/rpc")
        mac = OpenSSL::HMAC.hexdigest("SHA256", secret.to_s, signing_string(ts.to_i, nonce, method, path, body))
        "t=#{ts.to_i},n=#{nonce},v1=#{mac}"
      end

      # Whether provided_sig (an X-Lyn-Service-Sig value) signs this method, path and body with secret, was made
      # within MAX_SKEW seconds, and hasn't been seen before (a replay is refused).
      def verify_signature(body, provided_sig, secret, now: Time.now.to_i, max_skew: MAX_SKEW, method: "POST",
                           path: "/_lyn/rpc")
        return false if provided_sig.to_s.empty? || secret.to_s.empty?
        m = /\At=(\d{1,12}),n=([0-9a-f]{16,64}),v1=([0-9a-f]{64})\z/.match(provided_sig.to_s.strip)
        return false unless m
        ts = m[1].to_i
        return false if (now.to_i - ts).abs > max_skew.to_i
        expected = OpenSSL::HMAC.hexdigest("SHA256", secret.to_s, signing_string(ts, m[2], method, path, body))
        return false unless Lyn::Auth.secure_compare(expected, m[3])
        return false unless remember_nonce(m[2], now.to_i + max_skew.to_i)
        shared_nonce_unused?(m[2], max_skew.to_i)
      end

      # With a cache store shared between processes, the nonce is single-use across all of them: without this, a
      # captured call would work once per process. A store that can't be reached refuses the call.
      def shared_nonce_unused?(nonce, max_skew)
        return true unless Lyn::Cache.shared? && Lyn::Cache.store.respond_to?(:add)
        Lyn::Cache.add("lyn:nonce:#{nonce}", 1, ttl: (max_skew * 2) + 1)
      rescue StandardError
        false
      end
      private :shared_nonce_unused?

      def signing_string(ts, nonce, method, path, body)
        "#{ts}.#{nonce}.#{method.to_s.upcase}.#{path}.#{body}"
      end
      private :signing_string

      # true the first time a nonce is seen (until it expires), false after
      def remember_nonce(nonce, expires_at)
        @nonce_mutex ||= Mutex.new
        @nonce_mutex.synchronize do
          @nonces ||= {}
          now = Time.now.to_i
          @nonces.delete_if { |_, exp| exp < now } if @nonces.size >= MAX_NONCES
          @nonces.shift while @nonces.size >= MAX_NONCES
          return false if @nonces.key?(nonce) && @nonces[nonce] >= now
          @nonces[nonce] = expires_at
          true
        end
      end
      private :remember_nonce

      def call(service_name, fn_name, args = [], timeout: 10, user: nil)
        cfg = registry[service_name.to_s]
        raise Error, "Unknown Lyn service '#{service_name}'" unless cfg

        payload = { "fn" => fn_name.to_s, "args" => args.is_a?(Hash) ? args : Array(args) }
        payload["user"] = carried_user(user) if user
        body = JSON.generate(payload)
        first = (cfg[:turn] += 1)
        urls = cfg[:urls].rotate(first - 1)
        urls.each_with_index do |url, i|
          return call_node(URI.parse("#{url}#{cfg[:rpc_path]}"), body, cfg[:secret], timeout)
        rescue Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ENETUNREACH, Net::OpenTimeout, SocketError
          # The call never reached that node, so the next one may have it. (After it was sent, it may have run.)
          raise if i == urls.length - 1
        end
      end

      def call_node(uri, body, secret, timeout)
        req = Net::HTTP::Post.new(uri)
        req["Content-Type"] = "application/json"
        req["X-Lyn-Rpc"] = "1"
        req["X-Lyn-Service-Sig"] = sign(body, secret, method: "POST", path: uri.path) if secret
        req.body = body

        res = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: timeout, read_timeout: timeout) do |http|
          http.request(req)
        end
        parsed = JSON.parse(res.body)
        unless res.is_a?(Net::HTTPSuccess) && parsed["ok"] != false
          raise Error.new(parsed["error"] || "Service RPC failed (HTTP #{res.code})", status: res.code.to_i, data: parsed["data"])
        end
        parsed["result"]
      end
      private :call_node

      def reset!
        @registry = {}
        @nonces = {}
      end
    end
  end
end
