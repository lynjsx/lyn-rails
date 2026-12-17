# frozen_string_literal: true

require "json"
require "net/http"
require "uri"
require "openssl"
require "securerandom"
require_relative "auth"

module Lyn
  # Microservices RPC mesh & `--split` service router.
  # Lets one Lyn app offload heavy server functions to dedicated service instances with HMAC-SHA256 signing.
  module Service
    class Error < StandardError; end

    class << self
      def registry
        @registry ||= {}
      end

      def register(name, base_url, secret: nil, rpc_path: "/_lyn/rpc")
        registry[name.to_s] = {
          url: base_url.to_s.chomp("/"),
          secret: secret || ENV["LYN_SERVICE_SECRET"],
          rpc_path: rpc_path
        }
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

      def call(service_name, fn_name, args = [], timeout: 10)
        cfg = registry[service_name.to_s]
        raise Error, "Unknown Lyn service '#{service_name}'" unless cfg

        uri = URI.parse("#{cfg[:url]}#{cfg[:rpc_path]}")
        body = JSON.generate({ "fn" => fn_name.to_s, "args" => Array(args) })
        req = Net::HTTP::Post.new(uri)
        req["Content-Type"] = "application/json"
        req["X-Lyn-Rpc"] = "1"
        req["X-Lyn-Service-Sig"] = sign(body, cfg[:secret], method: "POST", path: uri.path) if cfg[:secret]
        req.body = body

        res = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: timeout, read_timeout: timeout) do |http|
          http.request(req)
        end
        parsed = JSON.parse(res.body)
        raise Error, parsed["error"] || "Service RPC failed (HTTP #{res.code})" unless res.is_a?(Net::HTTPSuccess) && parsed["ok"] != false
        parsed["result"]
      end

      def reset!
        @registry = {}
        @nonces = {}
      end
    end
  end
end
