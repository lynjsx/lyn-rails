# frozen_string_literal: true

require "json"
require "securerandom"
require "stringio"
require_relative "../project"
require_relative "request"
require_relative "response"
require_relative "../runtime/live_hub"
require_relative "../runtime/browser_runtime"
require_relative "../studio"

module Lyn
  module Http
    # Rack-callable Lyn application (`call(env) -> [status, headers, body]`).
    # Works directly inside Rails Engine, Puma, Falcon, Rack, OR our built-in zero-dep DevServer!
    class App
      MIME_TYPES = {
        ".html" => "text/html; charset=utf-8",
        ".css" => "text/css; charset=utf-8",
        ".js" => "application/javascript; charset=utf-8",
        ".json" => "application/json; charset=utf-8",
        ".svg" => "image/svg+xml",
        ".png" => "image/png",
        ".jpg" => "image/jpeg",
        ".jpeg" => "image/jpeg",
        ".webp" => "image/webp",
        ".ico" => "image/x-icon",
        ".txt" => "text/plain; charset=utf-8",
        ".xml" => "application/xml; charset=utf-8"
      }.freeze

      attr_reader :project

      def self.from_config(path = Dir.pwd, hot: false)
        cfg = Config.load_file(path)
        cfg.hot_reload = hot
        new(Project.new(cfg))
      end

      def initialize(project)
        @project = project
        @middlewares = []
        @profiler = Lyn::RequestProfiler.new
        @studio = Lyn::Studio.new(project, @profiler)
      end

      def use(mw = nil, &block)
        @middlewares << (mw || block)
        self
      end

      # Rack entry point
      def call(env)
        req = env.is_a?(Request) ? env : Request.new(env)
        dispatch_with_middleware(req).to_rack
      end

      def handle(req)
        dispatch_with_middleware(req)
      end

      private

      def dispatch_with_middleware(req)
        t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        chain = ->(r) { route_request(r) }
        @middlewares.reverse_each do |mw|
          next_fn = chain
          chain = ->(r) { mw.call(r, next_fn) }
        end
        res = chain.call(req)
        cfg = @project.config
        if cfg.studio_enabled? && !req.path.start_with?(cfg.studio_path) && req.path != "/_lyn/hmr"
          ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000.0
          @profiler.record(method: req.method, path: req.path, status: res.status, duration_ms: ms)
        end
        res
      end

      def route_request(req)
        @project.refresh! if @project.config.hot_reload
        cfg = @project.config
        path = req.path

        # 0. Built-in Lyn Studio Developer UI (`/_lyn/studio`)
        if cfg.studio_enabled? && (path == cfg.studio_path || path.start_with?(cfg.studio_path + "/"))
          return @studio.handle(req)
        end

        # 1. Runtime JS assets (`/_lyn/assets/{lyn,nav,hmr}.js`)
        if path.start_with?(cfg.assets_path + "/") && req.method == "GET"
          asset_name = path.delete_prefix(cfg.assets_path + "/")
          content = Runtime::BrowserRuntime.asset_content(asset_name)
          return Response.text("Not Found", status: 404) unless content
          return Response.new(
            content,
            status: 200,
            headers: {
              "content-type" => "application/javascript; charset=utf-8",
              "cache-control" => "public, max-age=3600"
            }
          )
        end

        # 2. Server Function RPC (`POST /_lyn/rpc`)
        if path == cfg.rpc_path && req.method == "POST"
          return handle_rpc(req)
        end

        # 3. Realtime live() polling & SSE (`GET /_lyn/live`)
        if path == cfg.live_path && req.method == "GET"
          return handle_live(req)
        end

        # 4. Dev hot-reload poll (`GET /_lyn/hmr`)
        if path == "/_lyn/hmr" && req.method == "GET" && cfg.hot_reload
          return Response.json({ "version" => @project.version_token })
        end

        # 5. Static files in `public/`
        if req.method == "GET" || req.method == "HEAD"
          static_res = try_static(path)
          return static_res if static_res
        end

        # 6. Custom JSON / multipart endpoints (`route "/api/..."`)
        if (hit = @project.match_endpoint(req.method, path))
          return handle_endpoint(hit[0], hit[1], req)
        end

        # 7. File-based & annotated `.lynr` Pages
        if req.method == "GET"
          if (hit = @project.match_page(path))
            return handle_page(hit[0], hit[1], req)
          elsif @project.not_found_route
            res = @project.render_page_route(@project.not_found_route, request_path: path)
            return Response.html(res[:html], status: 404)
          end
        end

        Response.html("<h1>404 Not Found</h1>", status: 404)
      rescue ValidationError => e
        Response.json({ "ok" => false, "error" => e.message, "data" => e.data }, status: 422)
      rescue RpcError => e
        Response.json({ "ok" => false, "error" => e.message, "data" => e.data }, status: e.status)
      rescue StandardError => e
        Response.json({ "ok" => false, "error" => e.message }, status: 500)
      end

      def handle_rpc(req)
        # CSRF / cross-origin protection: require JSON + X-Lyn-Rpc header (or custom CSRF verifier)
        unless req.content_type.downcase.include?("json")
          return Response.json({ "ok" => false, "error" => "RPC requires application/json" }, status: 415)
        end
        if @project.config.csrf_verifier
          unless @project.config.csrf_verifier.call(req)
            return Response.json({ "ok" => false, "error" => "Invalid CSRF token" }, status: 419)
          end
        elsif req.header("x-lyn-rpc") != "1" && req.header("x-csrf-token").to_s.empty?
          return Response.json({ "ok" => false, "error" => "Missing X-Lyn-Rpc header" }, status: 403)
        end

        payload = req.json
        return Response.json({ "ok" => false, "error" => "Invalid JSON payload" }, status: 400) unless payload.is_a?(Hash)

        user = @project.config.auth_resolver&.call(req)
        result = @project.server_registry.dispatch(payload, request: req, user: user)
        Response.json(result, status: 200)
      end

      def handle_live(req)
        channels = req.query["channels"].to_s.split(",").map(&:strip).reject(&:empty?)
        since = req.query["since"] || req.header("last-event-id") || 0
        user = @project.config.auth_resolver&.call(req)

        if req.query["stream"] == "1"
          # Native Server-Sent Events (SSE) stream!
          allowed = channels.select { |c| Runtime::LiveHub.authorized?(c, user: user) }
          allowed_set = allowed.each_with_object({}) { |c, h| h[c] = true }
          initial = Runtime::LiveHub.events_since(since, channels: allowed, user: user)

          stream_enum = Enumerator.new do |yielder|
            initial["events"].each do |ev|
              yielder << "id: #{ev['id']}\ndata: #{JSON.generate(ev)}\n\n"
            end
            q = Queue.new
            Runtime::LiveHub.register_sse_queue(q)
            begin
              deadline = Time.now + 25
              while Time.now < deadline
                begin
                  ev = q.pop(true)
                  if allowed_set[ev.channel]
                    data = { "id" => ev.id, "channel" => ev.channel, "payload" => ev.payload, "ts" => ev.ts }
                    yielder << "id: #{ev.id}\ndata: #{JSON.generate(data)}\n\n"
                  end
                rescue ThreadError
                  sleep 0.1
                end
              end
              yielder << ": keepalive\n\n"
            ensure
              Runtime::LiveHub.unregister_sse_queue(q)
            end
          end

          return Response.new(
            stream_enum,
            status: 200,
            headers: {
              "content-type" => "text/event-stream; charset=utf-8",
              "cache-control" => "no-cache",
              "x-accel-buffering" => "no"
            }
          )
        end

        data = Runtime::LiveHub.events_since(since, channels: channels, user: user)
        if req.header("if-none-match") == "\"#{data['etag']}\"" && data["events"].empty?
          return Response.new("", status: 304, headers: { "etag" => "\"#{data['etag']}\"" })
        end
        Response.json(data, status: 200, headers: { "etag" => "\"#{data['etag']}\"", "cache-control" => "no-cache" })
      end

      def handle_endpoint(route, path_params, req)
        user = @project.config.auth_resolver&.call(req)
        if route.fn_def.auth && user.nil?
          return Response.json({ "ok" => false, "error" => "Authentication required" }, status: 401)
        end

        # Build positional/keyword arguments by matching route param names, `request`, `file`, and JSON/form inputs
        all_inputs = req.params.merge(path_params)
        pos_args = []
        kw_args = {}

        route.fn_def.params.each do |p|
          val = case p.name
                when "request", "req"
                  req
                when "file", "upload"
                  req.file(p.name) || all_inputs[p.name]
                when "files"
                  req.files
                else
                  if req.files.key?(p.name)
                    req.files[p.name]
                  elsif all_inputs.key?(p.name)
                    all_inputs[p.name]
                  else
                    :__missing__
                  end
                end

          case p.kind
          when :req
            pos_args << (val == :__missing__ ? nil : val)
          when :opt
            pos_args << val unless val == :__missing__
          when :keyreq
            kw_args[p.name.to_sym] = (val == :__missing__ ? nil : val)
          when :keyopt
            kw_args[p.name.to_sym] = val unless val == :__missing__
          end
        end

        result = if kw_args.empty?
                   route.mod.public_send(route.fn_def.name, *pos_args)
                 else
                   route.mod.public_send(route.fn_def.name, *pos_args, **kw_args)
                 end

        return result if result.is_a?(Response)
        Response.json(result, status: 200)
      end

      def handle_page(route, path_params, req)
        csrf = req.cookies["_lyn_csrf"] || SecureRandom.hex(16)
        rendered = @project.render_page_route(
          route,
          params: path_params,
          request_path: req.path,
          csrf_token: csrf
        )
        return Response.redirect(rendered[:redirect], status: rendered[:status]) if rendered[:redirect]

        headers = { "x-content-type-options" => "nosniff" }
        headers["set-cookie"] = "_lyn_csrf=#{csrf}; Path=/; SameSite=Lax" unless req.cookies["_lyn_csrf"]
        Response.html(rendered[:html], status: rendered[:status], headers: headers)
      end

      def try_static(path)
        pub = @project.config.public_path
        return nil unless Dir.exist?(pub)
        clean = path.sub(/\A\/+/, "")
        return nil if clean.empty? || clean.include?("..")

        full = File.expand_path(clean, pub)
        return nil unless full.start_with?(pub + File::SEPARATOR) && File.file?(full)

        ext = File.extname(full).downcase
        mime = MIME_TYPES.fetch(ext, "application/octet-stream")
        Response.new(
          File.binread(full),
          status: 200,
          headers: { "content-type" => mime, "cache-control" => "public, max-age=300" }
        )
      end
    end
  end
end
