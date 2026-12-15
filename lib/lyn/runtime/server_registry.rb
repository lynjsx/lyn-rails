# frozen_string_literal: true

require "json"
require_relative "../errors"

module Lyn
  module Runtime
    # Manages registered Ruby server functions callable via POST /_lyn/rpc (zero async/await).
    class ServerRegistry
      MAX_BATCH = 100

      Entry = Struct.new(:name, :mod, :fn_def, keyword_init: true)

      def initialize
        @entries = {}
        @rate_buckets = {}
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

        # Global RPC guard
        if @guard && !@guard.call(fn_name, args, request, current_user)
          raise AuthError.new("Forbidden", 403)
        end

        # Method-level `auth` annotation
        if (auth = entry.fn_def.auth)
          raise AuthError.new("Authentication required", 401) if current_user.nil?
          if auth.ability && current_user.respond_to?(:can?) && !current_user.can?(auth.ability)
            raise AuthError.new("Forbidden (#{auth.ability} required)", 403)
          elsif auth.ability && current_user.is_a?(Hash)
            abilities = Array(current_user["abilities"] || current_user[:abilities]).map(&:to_s)
            role = (current_user["role"] || current_user[:role]).to_s
            unless abilities.include?(auth.ability.to_s) || role == auth.ability.to_s || role == "admin"
              raise AuthError.new("Forbidden (#{auth.ability} required)", 403)
            end
          end
        end

        # Method-level `rate_limit`
        if (rl = entry.fn_def.rate_limit)
          enforce_rate_limit!(fn_name, rl, request)
        end

        call_with_params(entry.mod, entry.fn_def, args, request)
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
          bucket = (@rate_buckets[key] ||= [])
          bucket.reject! { |t| now - t > rl.per }
          if bucket.length >= rl.max
            raise RateLimitError.new("Rate limit exceeded for #{fn_name}()", retry_after: rl.per)
          end
          bucket << now
        end
      end
    end
  end
end
