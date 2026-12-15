# frozen_string_literal: true

require "json"
require "net/http"
require "uri"
require "openssl"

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

      def sign(body, secret)
        OpenSSL::HMAC.hexdigest("SHA256", secret.to_s, body.to_s)
      end

      def verify_signature(body, provided_sig, secret)
        return false if provided_sig.to_s.empty? || secret.to_s.empty?
        expected = sign(body, secret)
        expected.bytesize == provided_sig.bytesize && expected == provided_sig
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
