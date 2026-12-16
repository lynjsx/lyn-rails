# frozen_string_literal: true

require "json"
require "net/http"
require "uri"
require "openssl"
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

      # Signature header value for body at time ts: "t=<unix seconds>,v1=<hex HMAC-SHA256 of "<t>.<body>">".
      # Covering the time means a captured call (charge_invoice(42, 4900)) can't be sent again later.
      def sign(body, secret, ts: Time.now.to_i)
        "t=#{ts.to_i},v1=#{OpenSSL::HMAC.hexdigest('SHA256', secret.to_s, "#{ts.to_i}.#{body}")}"
      end

      # Whether provided_sig (an X-Lyn-Service-Sig value) signs body with secret, made within MAX_SKEW seconds.
      def verify_signature(body, provided_sig, secret, now: Time.now.to_i, max_skew: MAX_SKEW)
        return false if provided_sig.to_s.empty? || secret.to_s.empty?
        m = /\At=(\d{1,12}),v1=([0-9a-f]{64})\z/.match(provided_sig.to_s.strip)
        return false unless m
        ts = m[1].to_i
        return false if (now.to_i - ts).abs > max_skew.to_i
        expected = OpenSSL::HMAC.hexdigest("SHA256", secret.to_s, "#{ts}.#{body}")
        Lyn::Auth.secure_compare(expected, m[2])
      end

      def call(service_name, fn_name, args = [], timeout: 10)
        cfg = registry[service_name.to_s]
        raise Error, "Unknown Lyn service '#{service_name}'" unless cfg

        uri = URI.parse("#{cfg[:url]}#{cfg[:rpc_path]}")
        body = JSON.generate({ "fn" => fn_name.to_s, "args" => Array(args) })
        req = Net::HTTP::Post.new(uri)
        req["Content-Type"] = "application/json"
        req["X-Lyn-Rpc"] = "1"
        req["X-Lyn-Service-Sig"] = sign(body, cfg[:secret]) if cfg[:secret]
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
      end
    end
  end
end
