# frozen_string_literal: true

require "json"
require_relative "../errors"
require_relative "../auth"

module Lyn
  module Runtime
    # Manages registered Ruby server functions callable via POST /_lyn/rpc (zero async/await).
    class ServerRegistry
      MAX_BATCH = 100
      MAX_BUCKETS = 10_000

      Entry = Struct.new(:name, :mod, :fn_def, keyword_init: true)

      def initialize
        @entries = {}
        @rate_buckets = {}
        @bucket_windows = {}
        @mutex = Mutex.new
        @guard = nil
        @auth_resolver = nil
      end

      attr_accessor :guard, :auth_resolver

      def register(name, mod, fn_def)
        @entries[name.to_s] = Entry.new(name: name.to_s, mod: mod, fn_def: fn_def)
      end

      def registered?(name)
        @entries.key?(name.to_s)
      end

      def names
        @entries.keys
      end

      def dispatch(payload, request: nil, user: nil)
        if payload.is_a?(Hash) && payload["batch"].is_a?(Array)
          batch = payload["batch"]
          raise RpcError.new("Batch exceeds maximum size (#{MAX_BATCH})", 400) if batch.length > MAX_BATCH
          results = batch.map { |item| invoke_one(item["fn"].to_s, item["args"] || [], request: request, user: user) }
          { "ok" => true, "results" => results }
        else
          fn_name = payload["fn"].to_s
          args = payload["args"]
          args = [] unless args.is_a?(Array)
          result = invoke_one(fn_name, args, request: request, user: user)
          { "ok" => true, "result" => result }
        end
      end

      def invoke_one(fn_name, args, request: nil, user: nil)
        entry = @entries[fn_name]
        raise RpcError.new("Unknown server function '#{fn_name}'", 404) unless entry

        current_user = user
        current_user = @auth_resolver.call(request) if current_user.nil? && @auth_resolver
        current_user = request.user if current_user.nil? && request.respond_to?(:user)

        # Global RPC guard
        if @guard && !@guard.call(fn_name, args, request, current_user)
          raise AuthError.new("Forbidden", 403)
        end

        authorize!(entry.fn_def, current_user, request)
        call_with_params(entry.mod, entry.fn_def, args, request)
      end

      # `auth` and `rate_limit` above a server function, endpoint or page (fn_def: anything with #name, #auth and
      # #rate_limit). Raises AuthError (401 signed out, 403 lacking the ability) or RateLimitError.
      def authorize!(fn_def, user, request)
        if (auth = fn_def.auth)
          raise AuthError.new("Authentication required", 401) if user.nil?
          if auth.ability && !Lyn::Auth.allowed?(user, auth.ability)
            raise AuthError.new("Forbidden (#{auth.ability} required)", 403)
          end
        end
        enforce_rate_limit!(fn_def.name.to_s, fn_def.rate_limit, request) if fn_def.respond_to?(:rate_limit) && fn_def.rate_limit
        true
      end

      private

      def call_with_params(mod, fn_def, args, request)
        params = fn_def.params
        req_count = params.count { |p| p.kind == :req }
        has_kw = params.any? { |p| p.kind == :keyreq || p.kind == :keyopt || p.kind == :keyrest }

        if !has_kw
          if args.length < req_count
            raise RpcError.new("#{fn_def.name}() expects at least #{req_count} argument(s), got #{args.length}", 400)
          end
          mod.public_send(fn_def.name, *args)
        else
          # Support positional args plus trailing keyword hash
          if args.last.is_a?(Hash) && args.length > req_count
            kw = args.last.transform_keys(&:to_sym)
            pos = args[0...-1]
            mod.public_send(fn_def.name, *pos, **kw)
          else
            mod.public_send(fn_def.name, *args)
          end
        end
      end

      def enforce_rate_limit!(fn_name, rl, request)
        ip = request ? request.remote_ip : "local"
        key = "#{fn_name}:#{ip}"
        now = Time.now.to_f
        @mutex.synchronize do
          sweep_buckets!(now) if @rate_buckets.size >= MAX_BUCKETS
          bucket = (@rate_buckets[key] ||= [])
          bucket.reject! { |t| now - t > rl.per }
          if bucket.length >= rl.max
            raise RateLimitError.new("Rate limit exceeded for #{fn_name}()", retry_after: rl.per)
          end
          bucket << now
          @bucket_windows[key] = rl.per.to_f
        end
      end

      # Drops buckets whose hits have all expired; if every one is still live, the oldest go (a flood of client
      # IPs must not grow memory without bound)
      def sweep_buckets!(now)
        @rate_buckets.delete_if { |k, hits| hits.empty? || now - hits.last > @bucket_windows.fetch(k, 3600.0) }
        @bucket_windows.select! { |k, _| @rate_buckets.key?(k) }
        return if @rate_buckets.size < MAX_BUCKETS
        @rate_buckets.keys.first(@rate_buckets.size - MAX_BUCKETS / 2).each do |k|
          @rate_buckets.delete(k)
          @bucket_windows.delete(k)
        end
      end
    end
  end
end
