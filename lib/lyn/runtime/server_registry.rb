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
        @service_entries = {}
        @rate_buckets = {}
        @bucket_windows = {}
        @mutex = Mutex.new
        @guard = nil
        @auth_resolver = nil
      end

      attr_writer :guard, :auth_resolver
      # The project's Config: its rpc_guard / auth_resolver are read on every call, so one set after
      # Lyn::Project.new (in an initializer, a test) still applies
      attr_accessor :config

      def guard
        (@config && @config.rpc_guard) || @guard
      end

      def auth_resolver
        (@config && @config.auth_resolver) || @auth_resolver
      end

      def register(name, mod, fn_def)
        @entries[name.to_s] = Entry.new(name: name.to_s, mod: mod, fn_def: fn_def)
      end

      # A function marked `service "name"`: other nodes may call it, whether or not browser code does
      def register_service(name, mod, fn_def)
        @service_entries[name.to_s] = Entry.new(name: name.to_s, mod: mod, fn_def: fn_def)
      end

      # { "billing" => [function definitions] }
      def services
        @service_entries.values.map(&:fn_def).group_by(&:service)
      end

      def registered?(name)
        @entries.key?(name.to_s)
      end

      def names
        @entries.keys
      end

      # The definition of a server function the browser may call, or nil
      def fn_def(name)
        @entries[name.to_s]&.fn_def
      end

      # signed: the request carries a valid service signature (Lyn::Service), so it comes from another node of the app
      def dispatch(payload, request: nil, user: nil, signed: false)
        if signed && payload["fn"].is_a?(String) && (entry = @service_entries[payload["fn"]])
          _, args = call_parts(payload)
          return { "ok" => true, "result" => serve_node(entry, args, payload["user"], request) }
        end
        if payload.is_a?(Hash) && payload["batch"].is_a?(Array)
          batch = payload["batch"]
          raise RpcError.new("Batch exceeds maximum size (#{MAX_BATCH})", 400) if batch.length > MAX_BATCH
          # The whole batch is checked before any of it runs
          calls = batch.map { |item| call_parts(item) }
          results = calls.map { |fn_name, args| invoke_one(fn_name, args, request: request, user: user) }
          { "ok" => true, "results" => results }
        else
          fn_name, args = call_parts(payload)
          result = invoke_one(fn_name, args, request: request, user: user)
          { "ok" => true, "result" => result }
        end
      end

      # [function name, arguments] of one call: {"fn": "name", "args": [...] or {...}}; args may be left out
      def call_parts(call)
        raise RpcError.new("Each RPC call must be an object with fn and args", 400) unless call.is_a?(Hash)
        fn_name = call["fn"]
        args = call["args"]
        args = [] if args.nil?
        unless fn_name.is_a?(String) && (args.is_a?(Array) || args.is_a?(Hash))
          raise RpcError.new("Each RPC call needs fn (a string) and args (an array or an object)", 400)
        end
        [fn_name, args]
      end
      private :call_parts

      def invoke_one(fn_name, args, request: nil, user: nil)
        entry = @entries[fn_name]
        raise RpcError.new("Unknown server function '#{fn_name.to_s[0, 100]}'", 404) unless entry

        current_user = user
        resolver = auth_resolver
        current_user = resolver.call(request) if current_user.nil? && resolver
        current_user = request.user if current_user.nil? && !resolver && request.respond_to?(:user)

        with_middleware(entry.fn_def, request, current_user) do |req, acting|
          check_guard!(fn_name, args, req, acting)
          authorize!(entry.fn_def, acting, req)
          run_where_it_belongs(entry.fn_def, args, acting) { call_with_params(entry.mod, entry.fn_def, args, req) }
        end
      end

      # The block, or the same call on the service the function is marked for, when that is another node. For calls from
      # outside (the browser, the Admin Console), after their guards.
      def run_where_it_belongs(fn_def, args, user)
        return yield unless fn_def.respond_to?(:service) && fn_def.service && ::Lyn::Service.remote?(fn_def.service)
        ::Lyn::Service.forward(fn_def.service, fn_def.name, args, user: user)
      end

      # A call from another node of the app, which answers for it: its guards ran there, or it is that node's own code
      def serve_node(entry, args, user, request)
        user = nil unless user.is_a?(Hash)
        request.user = user if user && request.respond_to?(:user=)
        ::Lyn::Auth.with_user(user) { call_with_params(entry.mod, entry.fn_def, args, request) }
      end
      private :serve_node

      # The block, inside the `middleware :name` above a server function (for calls from the browser and the Admin
      # Console), with the request and the user it is for. A user a middleware signs in (req.user = ...) counts,
      # unless config.auth_resolver decides who that is. A Response a middleware answers with refuses the call.
      def with_middleware(fn_def, request, user)
        names = fn_def.respond_to?(:middleware) ? Array(fn_def.middleware) : []
        return yield(request, user) if names.empty?
        reached = false
        before = request.user if request.respond_to?(:user)
        result = ::Lyn::Middleware.run(names, request) do |req|
          reached = true
          found = req.respond_to?(:user) ? req.user : nil
          if auth_resolver.nil? && !found.equal?(before)
            ::Lyn::Auth.with_user(found) { yield(req, found) }
          else
            yield(req, user)
          end
        end
        return result if reached || !result.is_a?(::Lyn::Http::Response)
        status = result.status >= 400 ? result.status : 403
        text = result.status >= 400 ? refusal_text(result) : ""
        raise RpcError.new(text.empty? ? "Refused" : text, status)
      end

      # The message of a Response a middleware refused a call with: its JSON "error", or its plain text
      def refusal_text(response)
        body = response.body_string.to_s
        data = begin
          JSON.parse(body)
        rescue JSON::ParserError
          nil
        end
        return data["error"].to_s[0, 200] if data.is_a?(Hash)
        body.lstrip.start_with?("<") ? "" : body[0, 200]
      end
      private :refusal_text

      # config.rpc_guard, which every server function call has to pass (from the Admin Console too)
      def check_guard!(fn_name, args, request, user)
        rpc_guard = guard
        raise AuthError.new("Forbidden", 403) if rpc_guard && !rpc_guard.call(fn_name, args, request, user)
      end

      # `auth`, `permission`, and `rate_limit` above a server function, endpoint or page.
      # Raises AuthError (401 signed out, 403 lacking ability/permission) or RateLimitError.
      def authorize!(fn_def, user, request)
        if (auth = fn_def.auth)
          raise AuthError.new("Authentication required", 401) if user.nil?
          if auth.ability && !Lyn::Auth.allowed?(user, auth.ability)
            raise AuthError.new("Forbidden (#{auth.ability} required)", 403)
          end
        end
        if fn_def.respond_to?(:permissions)
          Array(fn_def.permissions).each do |perm|
            next unless perm.enforce
            if user.nil? && (!defined?(Lyn::Permissions) || !Lyn::Permissions.granted_override?)
              raise AuthError.new("Authentication required", 401)
            end
            unless defined?(Lyn::Permissions) && Lyn::Permissions.allowed?(perm.key, user)
              raise AuthError.new("Forbidden (permission '#{perm.key}' required)", 403)
            end
          end
        end
        enforce_rate_limit!(fn_def.name.to_s, fn_def.rate_limit, request) if fn_def.respond_to?(:rate_limit) && fn_def.rate_limit
        true
      end

      private

      def call_with_params(mod, fn_def, args, request)
        params = fn_def.params
        if args.is_a?(Hash)
          return call_with_named_args(mod, fn_def, args, request)
        end

        req_count = params.count { |p| p.kind == :req }
        has_kw = params.any? { |p| p.kind == :keyreq || p.kind == :keyopt || p.kind == :keyrest }

        max_pos = params.any? { |p| p.kind == :rest } ? nil : params.count { |p| p.kind == :req || p.kind == :opt }

        if !has_kw
          if args.length < req_count
            raise RpcError.new("#{fn_def.name}() expects at least #{req_count} argument(s), got #{args.length}", 400)
          end
          check_positional_count!(fn_def, args.length, max_pos)
          mod.public_send(fn_def.name, *args)
        else
          # Support positional args plus trailing keyword hash
          if args.last.is_a?(Hash) && args.length > req_count
            kw = args.last.transform_keys(&:to_s)
            check_keywords!(fn_def, kw.keys)
            pos = args[0...-1]
            check_positional_count!(fn_def, pos.length, max_pos)
            mod.public_send(fn_def.name, *pos, **kw.transform_keys(&:to_sym))
          else
            check_positional_count!(fn_def, args.length, max_pos)
            mod.public_send(fn_def.name, *args)
          end
        end
      end

      # A keyword the function doesn't declare is refused (400), not passed on: with **opts it would reach the
      # function as data it never asked for, and otherwise it would raise ArgumentError (a 500)
      def check_keywords!(fn_def, names)
        return if fn_def.params.any? { |p| p.kind == :keyrest }
        declared = fn_def.params.select { |p| p.kind == :keyreq || p.kind == :keyopt }.map(&:name)
        unknown = names - declared
        return if unknown.empty?
        raise RpcError.new("#{fn_def.name}() has no argument '#{unknown.first}'", 400)
      end

      def check_positional_count!(fn_def, count, max)
        return if max.nil? || count <= max
        raise RpcError.new("#{fn_def.name}() takes at most #{max} argument(s), got #{count}", 400)
      end

      def call_with_named_args(mod, fn_def, args_hash, request)
        str_args = args_hash.transform_keys(&:to_s)
        unless fn_def.params.any? { |p| p.kind == :keyrest }
          declared = fn_def.params.map(&:name)
          unknown = str_args.keys - declared
          raise RpcError.new("#{fn_def.name}() has no argument '#{unknown.first}'", 400) unless unknown.empty?
        end
        pos_entries = []
        kw_args = {}
        fn_def.params.each do |p|
          val = if %w[request req].include?(p.name) && request
                  request
                elsif str_args.key?(p.name)
                  str_args[p.name]
                else
                  :__missing__
                end
          case p.kind
          when :req
            raise RpcError.new("#{fn_def.name}() missing required argument '#{p.name}'", 400) if val == :__missing__
            pos_entries << [p, val]
          when :opt
            pos_entries << [p, val]
          when :keyreq
            raise RpcError.new("#{fn_def.name}() missing required argument '#{p.name}'", 400) if val == :__missing__
            kw_args[p.name.to_sym] = val
          when :keyopt
            kw_args[p.name.to_sym] = val unless val == :__missing__
          end
        end
        last_present = pos_entries.rindex { |(p, v)| p.kind == :req || v != :__missing__ }
        pos_args = if last_present
                     pos_entries[0..last_present].map do |(p, v)|
                       v == :__missing__ ? parse_default_val(p.default_code) : v
                     end
                   else
                     []
                   end
        if kw_args.empty?
          mod.public_send(fn_def.name, *pos_args)
        else
          mod.public_send(fn_def.name, *pos_args, **kw_args)
        end
      end

      def parse_default_val(code)
        s = code.to_s.strip
        return nil if s.empty? || s == "nil"
        return true if s == "true"
        return false if s == "false"
        return s.to_i if s.match?(/\A-?\d+\z/)
        return s.to_f if s.match?(/\A-?\d+\.\d+\z/)
        return s[1...-1] if (s.start_with?('"') && s.end_with?('"')) || (s.start_with?("'") && s.end_with?("'"))
        return [] if s == "[]"
        return {} if s == "{}"
        nil
      end

      def enforce_rate_limit!(fn_name, rl, request)
        ip = request ? request.rate_limit_key : "local"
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
        # With a shared Lyn::Cache store (FileStore, RedisStore) the limit also holds across processes
        return unless Lyn::Cache.within_limit?(key, rl.max, rl.per) == false
        raise RateLimitError.new("Rate limit exceeded for #{fn_name}()", retry_after: rl.per)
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
