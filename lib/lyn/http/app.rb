# frozen_string_literal: true

require "json"
require "securerandom"
require "stringio"
require_relative "../project"
require_relative "request"
require_relative "response"
require_relative "param_types"
require_relative "../runtime/live_hub"
require_relative "../runtime/browser_runtime"
require_relative "../studio"
require_relative "../admin_panel"
require_relative "../service"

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

      # hot: true, false, or :development (`lynr serve`): on, unless this is production. The bootstrap may be what says
      # so (it loads .env), so that is looked at again after it ran, before the Admin Console is mounted.
      def self.from_config(path = Dir.pwd, hot: false)
        cfg = Config.load_file(path)
        cfg.hot_reload = hot == :development ? !Config.production? : hot
        project = Project.new(cfg)
        cfg.hot_reload = false if hot == :development && Config.production?
        if Config.production? && !Auth.secret?
          warn "[lyn-ruby] APP_KEY is not set (nor LYN_APP_SECRET): in production nobody can sign in without one. " \
               "Make it with: ruby -rsecurerandom -e 'puts SecureRandom.hex(32)'"
        end
        new(project)
      end

      def initialize(project)
        @project = project
        @middlewares = []
        @profiler = Lyn::RequestProfiler.new
        @studio = Lyn::Studio.new(project, @profiler, global_middlewares: -> { global_middleware_names },
                                                         signed_in: ->(req) { signed_in_user(req) })
        @admin_panel = nil
        if project.config.admin_enabled?
          @admin_panel = Lyn::AdminPanel.new(
            project,
            allow_loopback_dev: !Lyn::Auth.production?,
            prefix: project.config.admin_path,
            rpc_path: project.config.rpc_path,
            studio_url: -> { @project.config.studio_enabled? ? @project.config.studio_path : nil }
          )
        end
      end

      # Mounts and configures the built-in `/_lyn/admin` Application Admin Console.
      # Fail-closed in production: raises `Lyn::Error` unless `guard:`, `ability:`, `authenticate:`,
      # or `LYN_ADMIN_PASSWORD` / `LYN_ADMIN_PASSWORD_HASH` is configured.
      def admin(
        guard: nil,
        ability: nil,
        authenticate: nil,
        title: nil,
        built_in_login: true,
        require_login: nil,
        auto_discover: true,
        include_all: false,
        allowed_hosts: [],
        prefix: Lyn::AdminPanel::PREFIX
      )
        has_auth = !guard.nil? || !ability.nil? || !authenticate.nil? || Lyn::AdminPanel.env_credentials?
        if Lyn::Auth.production? && !has_auth
          raise Lyn::Error, "app.admin() requires ability:, authenticate:, guard:, or LYN_ADMIN_PASSWORD/LYN_ADMIN_PASSWORD_HASH in production"
        end

        @admin_panel = Lyn::AdminPanel.new(
          @project,
          title: title,
          guard: guard,
          ability: ability,
          authenticate: authenticate,
          built_in_login: built_in_login,
          require_login: require_login,
          auto_discover: auto_discover,
          include_all: include_all,
          allow_loopback_dev: !Lyn::Auth.production?,
          allowed_hosts: allowed_hosts,
          prefix: prefix,
          rpc_path: @project.config.rpc_path,
          studio_url: -> { @project.config.studio_enabled? ? @project.config.studio_path : nil }
        )
        self
      end

      def admin_panel
        @admin_panel
      end

      def admin_enabled?
        !@admin_panel.nil?
      end

      def admin_prefix
        @admin_panel ? @admin_panel.prefix : @project.config.admin_path
      end

      def use(mw = nil, &block)
        @middlewares << (mw || block)
        self
      end

      # The app's middleware by name, outermost first (Lyn Studio's Auth & Middleware tab)
      def global_middleware_names
        named = @project.config.middleware.map { |n| "#{n} (lyn.json)" }
        named + @middlewares.map do |mw|
          if mw.is_a?(Proc)
            file, line = mw.source_location
            file ? "app.use block (#{file.sub("#{@project.config.root}/", '')}:#{line})" : "app.use block"
          elsif mw.is_a?(Module)
            mw.name.to_s
          else
            mw.class.name.to_s
          end
        end
      end

      MAX_LIVE_CHANNELS = 64
      # How long a live stream stays open: the browser opens it again
      SSE_SECONDS = 25
      MAX_SSE_STREAMS = 256

      # Rack entry point
      def call(env)
        Lyn::Studio::ActivityStore.served(@project.config, env) if env.is_a?(Hash)
        limit = env.is_a?(Request) ? nil : body_limit_for(env)
        return too_large.to_rack if limit && env["CONTENT_LENGTH"].to_i > limit
        req = env.is_a?(Request) ? env : Request.new(env, max_body_bytes: limit)
        return too_large.to_rack if req.body_too_large?
        dispatch_with_middleware(req).to_rack
      end

      AUTH_STATE = %i[lyn_current_user_set lyn_current_user lyn_user_scoped lyn_granted_permissions lyn_in_request
                      lyn_response_cookies lyn_http_request lyn_impersonating lyn_sql_log
                      lyn_request_error].freeze

      # Runs the block with this thread's signed-in user and Permissions.grant put back as they were afterwards. A web
      # server's threads serve one visitor after another: without this, a user a middleware or page signed in with
      # Lyn::Auth.login stayed on the thread, and the next visitor it served was that user.
      def self.isolate_auth
        saved = AUTH_STATE.map { |k| Thread.current[k] }
        # A login or grant made before any request (in the bootstrap, for trying things out) stays on that thread. On a
        # server that answers requests on it, every visitor was that user: not in production.
        if !Thread.current[:lyn_in_request] && Lyn::Config.production?
          Thread.current[:lyn_granted_permissions] = nil
          Thread.current[:lyn_current_user_set] = Thread.current[:lyn_current_user] = nil unless Thread.current[:lyn_user_scoped]
        end
        Thread.current[:lyn_in_request] = true
        yield
      ensure
        AUTH_STATE.zip(saved) { |k, v| Thread.current[k] = v } if saved
      end

      # RPC calls and JSON bodies get the smaller config.max_json_bytes; anything else (uploads) max_body_bytes
      def body_limit_for(env)
        cfg = @project.config
        media = env["CONTENT_TYPE"].to_s.scrub.split(";").first.to_s.strip.downcase
        json = env["PATH_INFO"].to_s == cfg.rpc_path || media == "application/json" || media.end_with?("+json")
        limits = [cfg.max_body_bytes, (cfg.max_json_bytes if json)].compact
        limits.min
      end

      def handle(req)
        if (limit = body_limit_for(req.env)) && req.raw_body.bytesize > limit
          return too_large
        end
        dispatch_with_middleware(req)
      end

      # Live streams open at once, in all and for one client address
      MAX_SSE_PER_CLIENT = 64

      def hmr_access_refusal(req)
        @studio.access_refusal(req)
      end

      @sse_streams = 0
      @sse_clients = Hash.new(0)
      @sse_mutex = Mutex.new
      class << self
        attr_reader :sse_mutex
        attr_accessor :sse_streams

        # Takes a stream slot for a client; nil when there is none left, else a lambda that gives it back (once)
        def acquire_sse_slot(client)
          @sse_mutex.synchronize do
            return nil if @sse_streams >= MAX_SSE_STREAMS || @sse_clients[client] >= MAX_SSE_PER_CLIENT
            @sse_streams += 1
            @sse_clients[client] += 1
          end
          held = true
          lambda do
            @sse_mutex.synchronize do
              next unless held
              held = false
              @sse_streams -= 1
              @sse_clients[client] -= 1
              @sse_clients.delete(client) if @sse_clients[client] <= 0
            end
          end
        end
      end

      private

      def too_large
        Response.json({ "ok" => false, "error" => "Request body too large" }, status: 413)
      end

      def dispatch_with_middleware(req)
        self.class.isolate_auth { run_middleware(req) }
      end

      def run_middleware(req)
        t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        req.trusted_proxies = @project.config.trusted_proxies
        chain = ->(r) { safe_route(r) }
        @middlewares.reverse_each do |mw|
          next_fn = chain
          chain = ->(r) { mw.call(r, next_fn) }
        end
        # lyn.json "middleware": named Lyn::Middleware, outside the ones added with use. One that isn't defined, or
        # that raises, answers with an error: the request never goes on without it
        unless @project.config.middleware.empty?
          inner = chain
          chain = ->(r) { answering_errors(r) { Lyn::Middleware.run(@project.config.middleware, r) { |r2| inner.call(r2) } } }
        end
        # Cookies Lyn::Auth.login/logout set while the request runs go on its response
        jar = Thread.current[:lyn_response_cookies] = []
        Thread.current[:lyn_http_request] = req
        profiling = profiled?(req)
        Thread.current[:lyn_sql_log] = profiling ? [] : nil
        Thread.current[:lyn_request_error] = nil
        res = chain.call(req)
        jar.each { |c| res.add_header("set-cookie", c) }
        cfg = @project.config
        (cfg.security_headers || {}).each do |k, v|
          key = k.to_s.downcase
          res[key] = v unless v.nil? || res.headers.key?(key)
        end
        # A response for one visitor (signed in, or given a cookie) must not be kept by a shared cache (CDN, proxy)
        # and served to the next one. An app that says otherwise (its own Cache-Control) is left alone.
        if !res.headers.key?("cache-control") && (req.user || res.headers.key?("set-cookie"))
          res["cache-control"] = "private, no-cache"
        end
        # HSTS only when the app opts in, and only on HTTPS (on plain HTTP browsers ignore it anyway)
        if cfg.hsts && !cfg.hsts.to_s.empty? && req.https? && !res.headers.key?("strict-transport-security")
          res["strict-transport-security"] = cfg.hsts.to_s
        end
        if profiling
          ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000.0
          begin
            @profiler.record(req: req, res: res, duration_ms: ms, queries: Thread.current[:lyn_sql_log] || [],
                             route: profile_route(req), error: Thread.current[:lyn_request_error], user: req.user,
                             impersonating: Lyn::Auth.impersonating?,
                             param_names: ->(fn) { @project.server_registry.fn_def(fn)&.params&.map(&:name) })
          rescue StandardError => e
            warn "[lyn-ruby] profiler: #{e.class}: #{e.message}"
          end
        end
        res
      end

      # Studio's profiler records the app's requests (not Studio's own, the hot reloader's or the runtime's files)
      def profiled?(req)
        cfg = @project.config
        cfg.studio_enabled? && req.valid_path? && !req.path.start_with?(cfg.studio_path) && req.path != "/_lyn/hmr" &&
          !req.path.start_with?("#{cfg.assets_path}/")
      end

      # What answered the request, for the profiler: {kind (page, endpoint or rpc), pattern, handler, params}, or nil
      def profile_route(req)
        cfg = @project.config
        if req.path == cfg.rpc_path
          fn = (req.json["fn"] rescue nil)
          return { "kind" => "rpc", "pattern" => cfg.rpc_path, "handler" => fn.is_a?(String) ? fn : "batch", "params" => {} }
        end
        return { "kind" => "endpoint", "pattern" => cfg.live_path, "handler" => "live", "params" => {} } if req.path == cfg.live_path
        if (hit = @project.match_endpoint(req.method, req.path))
          return { "kind" => "endpoint", "pattern" => hit[0].pattern, "handler" => hit[0].fn_def.name, "params" => hit[1] }
        end
        if (hit = @project.match_page(req.path))
          return { "kind" => "page", "pattern" => hit[0].pattern, "handler" => hit[0].comp_def.name, "params" => hit[1] }
        end
        nil
      rescue StandardError
        nil
      end

      # route_request, with errors turned into responses that don't reveal internals outside dev mode
      def safe_route(req)
        return Response.text("Bad Request", status: 400) unless req.valid_path?
        answering_errors(req) { route_request(req) }
      end

      def answering_errors(req)
        yield
      rescue ValidationError => e
        Response.json({ "ok" => false, "error" => e.message, "data" => e.data }, status: 422)
      rescue RpcError => e
        headers = {}
        if e.is_a?(RateLimitError) && e.data.is_a?(Hash) && e.data["retry_after"]
          headers["retry-after"] = e.data["retry_after"].to_i.to_s
        end
        Response.json({ "ok" => false, "error" => e.message, "data" => e.data }, status: e.status, headers: headers)
      rescue StandardError => e
        internal_error(e, req)
      rescue SystemStackError, NoMemoryError, ScriptError, SecurityError, SignalException, SystemExit => e
        # Not StandardErrors, so `rescue => e` lets them through: a too-deep recursion (SystemStackError) or a
        # `raise Interrupt` in app code ended the request's thread, and the client got no answer at all. They fail
        # this one request instead. (A real Ctrl-C goes to the main thread, not to the ones serving requests.)
        internal_error(e, req)
      end

      ERROR_PAGE_HTML = <<~HTML
        <!DOCTYPE html>
        <html lang="en">
        <head><meta charset="utf-8"><title>500 Internal Server Error</title></head>
        <body><h1>500 Internal Server Error</h1><p>Something went wrong on our side. Please try again later.</p></body>
        </html>
      HTML

      # For the visitors of a development server who aren't at this computer. (hmr.js shows this text over an open page: it
      # knows the title, and keeps the line breaks)
      DEV_ERROR_PAGE_HTML = <<~HTML
        <!DOCTYPE html>
        <html lang="en">
        <head><meta charset="utf-8"><title>Lyn error</title></head>
        <body>
        <h1>Something went wrong</h1>
        <p>The details are in the terminal of the development server, and in a browser on the developer's own computer.</p>
        </body>
        </html>
      HTML

      # Whether an answer may tell what went wrong (class, message, code, paths): in development, to a visitor at this
      # computer, by Studio's rule. `lynr serve --host 0.0.0.0` and tunnels let others in too. The log has it for everyone.
      def tells_errors?(req)
        @project.config.debug? && req.local_visitor?
      end

      def internal_error(err, req)
        cfg = @project.config
        Thread.current[:lyn_request_error] = "#{err.class}: #{err.message}"
        Lyn::SourceMap.remap!(err)
        begin
          cfg.error_logger&.call(err, req)
        rescue StandardError
          nil
        end
        unless tells_errors?(req)
          # A page answers a page, also when it fails: a visitor saw {"ok":false,...} before
          if cfg.debug? ? wants_html_error?(err, req) : req.env["lyn.page"]
            return Response.html(cfg.debug? ? DEV_ERROR_PAGE_HTML : ERROR_PAGE_HTML, status: 500, headers: { "cache-control" => "no-store" })
          end
          return Response.json({ "ok" => false, "error" => "Internal Server Error" }, status: 500)
        end

        # Dev mode: where it happened, as "ui/pages/index.lynr:12" (paths relative to the project)
        root = cfg.root.chomp(File::SEPARATOR) + File::SEPARATOR
        trace = Lyn::SourceMap.app_frames(err, limit: 5).map { |f| f.delete_prefix(root) }
        return render_dev_error_html(err, trace) if wants_html_error?(err, req)
        Response.json({ "ok" => false, "error" => Studio::Mask.secrets(err.message), "exception" => err.class.name, "trace" => trace }, status: 500)
      end

      def wants_html_error?(err, req)
        cfg = @project.config
        return false if req.path == cfg.rpc_path || req.path == cfg.live_path
        return true if req.env["lyn.page"]
        accept = req.header("accept").to_s.downcase
        return true if accept.include?("text/html") || req.header("x-lyn-navigate") == "1"
        return false if accept.include?("application/json") || req.content_type.downcase.include?("json")
        return false if req.path.start_with?("/api/")
        err.is_a?(CompileError) && req.method == "GET"
      end

      def render_dev_error_html(err, trace)
        cfg = @project.config
        kind = err.is_a?(CompileError) ? "Compile error" : err.class.name
        root = cfg.root.chomp(File::SEPARATOR) + File::SEPARATOR
        msg = Studio::Mask.secrets(err.message).gsub(root, "")
        lines = ["#{kind}: #{msg}"]
        code = source_lines(err, trace)
        lines << "" << Studio::Mask.secrets(code.join("\n")) unless code.empty?
        unless trace.empty?
          lines << ""
          trace.each { |frame| lines << "  #{frame}" }
        end
        escaped = Runtime::RawHtml.escape(lines.join("\n"))
        assets = Runtime::RawHtml.escape(cfg.assets_path)
        html = <<~HTML
          <!DOCTYPE html>
          <html lang="en">
          <head>
          <meta charset="utf-8">
          <title>Lyn error</title>
          <meta name="lyn-hmr" content="/_lyn/hmr">
          </head>
          <body>
          <pre style="white-space:pre-wrap;font:14px/1.5 ui-monospace,SFMono-Regular,Menlo,monospace;padding:1.5rem;color:#b91c1c">#{escaped}</pre>
          <script src="#{assets}/lyn.js" data-lyn-runtime></script>
          <script src="#{assets}/nav.js" data-lyn-runtime></script>
          <script src="#{assets}/hmr.js" data-lyn-runtime></script>
          </body>
          </html>
        HTML
        Response.html(html, status: 500, headers: { "cache-control" => "no-store" })
      end

      # The line that failed with the three around it, numbered: of the .lynr file a compile error names, else of the first
      # file of the app in the trace
      def source_lines(err, trace)
        file, line = err.is_a?(CompileError) ? [err.file, err.line] : trace.first.to_s.match(/\A(.+?):(\d+)/)&.captures
        path = file && File.expand_path(file, @project.config.root)
        return [] unless path&.start_with?("#{@project.config.root.chomp('/')}/") && File.file?(path)
        lines = Studio::Text.utf8(File.binread(path)).lines(chomp: true)
        at = line.to_i
        first = [at - 3, 1].max
        lines[first - 1..at + 2].to_a.each_with_index.map { |text, i| format("%s %4d | %s", first + i == at ? ">" : " ", first + i, text) }
      rescue SystemCallError
        []
      end

      # The signed-in user. With config.auth_resolver, its answer is final: nil means signed out, even if a
      # middleware found a still-valid cookie for a user the resolver no longer knows (deleted, banned).
      # Without one: what a middleware put on req.user, else the Lyn Admin session, else Lyn::Auth.current_user.
      # Lyn Studio's "Sign in as" (development only: Studio is never on in production) comes before all of them.
      def resolve_user(req)
        req.user = Lyn::Auth.impersonated(req, signed_in_user(req), @project.config)
      end

      def signed_in_user(req)
        return @project.config.auth_resolver.call(req) if @project.config.auth_resolver
        user = req.user
        user = @admin_panel.session_user(req) if user.nil? && @admin_panel
        user = Lyn::Auth.user_from_request(req) if user.nil?
        user = Lyn::Auth.current_user if user.nil?
        user
      end

      def cross_site_refusal(req)
        return nil unless req.cross_site?(@project.config.allowed_origins)
        Response.json({ "ok" => false, "error" => "Cross-site request refused" }, status: 403)
      end

      def route_request(req)
        cfg = @project.config
        path = req.path

        # 0. Dev hot-reload fingerprint (`GET /_lyn/hmr`): handled BEFORE `@project.refresh!` so a
        # compile/syntax error in a `.lynr` file still returns 200 OK with the updated `code` hash
        # (enabling `hmr.js` to fetch the page and show the live error overlay). Loopback-only, dev-only.
        if path == "/_lyn/hmr" && req.method == "GET" && cfg.hot_reload && !Lyn::Config.production?
          if (refusal = @studio.access_refusal(req))
            return refusal
          end
          return Response.json(@project.hmr_fingerprint, status: 200, headers: { "cache-control" => "no-store" })
        end

        # 1. Runtime JS assets (`/_lyn/assets/{lyn,nav,hmr}.js`): served before `refresh!` so error pages can load hmr.js
        if path.start_with?(cfg.assets_path + "/") && (req.method == "GET" || req.method == "HEAD")
          asset_name = path.delete_prefix(cfg.assets_path + "/")
          content = Runtime::BrowserRuntime.asset_content(asset_name)
          return Response.text("Not Found", status: 404) unless content
          return Response.new(
            req.method == "HEAD" ? "" : content,
            status: 200,
            headers: {
              "content-type" => "application/javascript; charset=utf-8",
              "content-length" => content.bytesize.to_s,
              # Kept only under the address of this version: never an older runtime with a newer page
              "cache-control" => req.query["v"] == Runtime::BrowserRuntime.version ? "public, max-age=31536000, immutable" : "no-cache"
            }
          )
        end

        # 2. Built-in Lyn Studio Developer UI (`/_lyn/studio`): before `refresh!`, which raises while a file doesn't
        # compile. Studio's Diagnostics is where to look then
        if cfg.studio_enabled? && (path == cfg.studio_path || path.start_with?(cfg.studio_path + "/"))
          return @studio.handle(req)
        end

        @project.refresh! if cfg.hot_reload

        # 2b. Built-in Application Admin Console (`/_lyn/admin`)
        if @admin_panel && @admin_panel.handles?(path)
          return @admin_panel.handle(req)
        end

        # 3. Server Function RPC (`POST /_lyn/rpc`)
        if path == cfg.rpc_path && req.method == "POST"
          return handle_rpc(req)
        end

        # 4. Realtime live() polling & SSE (`GET /_lyn/live`)
        if path == cfg.live_path && req.method == "GET"
          return handle_live(req)
        end

        # 4b. Signed links to stored files (Lyn::Storage LocalDisk#signed_url)
        if path.start_with?("#{Lyn::Storage::FILES_PATH}/") && (req.method == "GET" || req.method == "HEAD")
          return serve_signed_file(req)
        end

        # 5. Static files in `public/`
        if req.method == "GET" || req.method == "HEAD"
          static_res = try_static(path, head_only: req.method == "HEAD")
          return static_res if static_res
        end

        # 6. Custom JSON / multipart endpoints (`route "/api/..."`)
        if (hit = @project.match_endpoint(req.method, path))
          return with_route_middleware(hit[0].fn_def.middleware, req) { |r| handle_endpoint(hit[0], hit[1], r) }
        elsif req.method == "HEAD" && (hit = @project.match_endpoint("GET", path))
          r = with_route_middleware(hit[0].fn_def.middleware, req) { |rq| handle_endpoint(hit[0], hit[1], rq) }
          return Response.new("", status: r.status, headers: r.headers)
        end

        # 7. File-based & annotated `.lynr` Pages
        if req.method == "GET" || req.method == "HEAD"
          if (hit = @project.match_page(path))
            r = with_route_middleware(page_middleware(hit[0]), req) { |rq| handle_page(hit[0], hit[1], rq) }
            return req.method == "HEAD" ? Response.new("", status: r.status, headers: r.headers) : r
          elsif @project.not_found_route
            r = with_route_middleware(page_middleware(@project.not_found_route), req) do |rq|
              res = Lyn::Auth.with_user(resolve_user(rq)) do
                @project.render_page_route(@project.not_found_route, request_path: path)
              end
              Response.html(res[:html], status: 404)
            end
            return req.method == "HEAD" ? Response.new("", status: r.status, headers: r.headers) : r
          end
        end

        Response.html("<h1>404 Not Found</h1>", status: 404)
      end

      def handle_rpc(req)
        # CSRF / cross-origin protection: a JSON body plus X-Lyn-Rpc (or a custom CSRF verifier). Both need a CORS
        # preflight this app never grants; a browser that says the request is cross-site is refused outright.
        media = req.content_type.split(";").first.to_s.strip.downcase
        unless media == "application/json" || media.end_with?("+json")
          return Response.json({ "ok" => false, "error" => "RPC requires application/json" }, status: 415)
        end
        if (refusal = cross_site_refusal(req))
          return refusal
        end
        if (refusal = service_signature_refusal(req))
          return refusal
        end
        signed = service_signed?(req) # (its signature is checked above)
        if signed
          # From another node of the app: no browser, so no CSRF token
        elsif @project.config.csrf_verifier
          unless @project.config.csrf_verifier.call(req)
            return Response.json({ "ok" => false, "error" => "Invalid CSRF token" }, status: 419)
          end
        elsif req.header("x-lyn-rpc") != "1" && req.header("x-csrf-token").to_s.empty?
          return Response.json({ "ok" => false, "error" => "Missing X-Lyn-Rpc header" }, status: 403)
        end

        payload = req.json
        unless payload.is_a?(Hash)
          return Response.json({ "ok" => false, "error" => "Invalid JSON payload" }, status: 400, headers: NO_STORE)
        end

        user = resolve_user(req)
        result = Lyn::Auth.with_user(user) do
          @project.server_registry.dispatch(payload, request: req, user: user, signed: signed)
        end
        Response.json(result, status: 200, headers: NO_STORE)
      end

      NO_STORE = { "cache-control" => "no-store" }.freeze

      # Service-mesh calls (Lyn::Service.call): with config.service_secret, a signature that is present must be
      # valid and recent; with require_service_signature, it must be present too.
      def service_signed?(req)
        !@project.config.service_secret.to_s.empty? && !req.header("x-lyn-service-sig").to_s.empty?
      end

      def service_signature_refusal(req)
        cfg = @project.config
        secret = cfg.service_secret.to_s
        sig = req.header("x-lyn-service-sig").to_s
        if cfg.require_service_signature && secret.empty?
          return Response.json({ "ok" => false, "error" => "Service secret not configured" }, status: 500)
        end
        return nil if secret.empty? || (sig.empty? && !cfg.require_service_signature)
        return nil if Lyn::Service.verify_signature(req.raw_body, sig, secret, method: req.method, path: req.path)
        Response.json({ "ok" => false, "error" => "Invalid service signature" }, status: 401)
      end

      def handle_live(req)
        channels = req.query["channels"].to_s.split(",").map(&:strip).reject(&:empty?).uniq
        if channels.length > MAX_LIVE_CHANNELS
          return Response.json({ "ok" => false, "error" => "Too many channels (max #{MAX_LIVE_CHANNELS})" }, status: 400)
        end
        # (an EventSource that reconnects sends both: its address still has the number it began with)
        since = [req.query["since"].to_i, req.header("last-event-id").to_i].max
        user = resolve_user(req)

        if req.query["stream"] == "1"
          release = self.class.acquire_sse_slot(req.rate_limit_key)
          unless release
            return Response.json({ "ok" => false, "error" => "Too many live streams" }, status: 503,
                                                                                     headers: { "retry-after" => "5" })
          end
          # Native Server-Sent Events (SSE) stream!
          begin
            allowed = channels.select { |c| Runtime::LiveHub.authorized?(c, user: user) }
            initial = Runtime::LiveHub.events_since(since, channels: allowed, user: user)["events"]
          rescue StandardError
            release.call
            raise
          end

          stream_enum = Enumerator.new do |yielder|
            last = since
            give = lambda do |events|
              events.each do |ev|
                last = ev["id"] if ev["id"] && ev["id"] > last
                yielder << "#{"id: #{ev['id']}\n" if ev['id']}data: #{Response.generate_json(ev)}\n\n"
              end
            end
            q = ::Thread::Queue.new
            Runtime::LiveHub.register_sse_queue(q, channels: allowed)
            begin
              give.call(initial)
              deadline = Time.now + SSE_SECONDS
              # Events are read where they are kept (the queue only wakes the stream), so those that came before the stream
              # was registered are given too. Other processes' events arrive through the transport: it is asked every
              # poll interval.
              transport = Runtime::LiveHub.transport
              interval = transport.respond_to?(:poll_interval) && transport.poll_interval ? transport.poll_interval : 0.5
              woke = nil
              while Time.now < deadline
                give.call(Runtime::LiveHub.events_since(last, channels: allowed, user: user)["events"])
                # An event that was stored and lost again, or not stored at all, is still news for this process's visitors
                if woke && allowed.include?(woke.channel) && (woke.id.nil? || woke.id > last)
                  give.call([{ "id" => woke.id, "channel" => woke.channel, "payload" => woke.payload, "ts" => woke.ts }])
                end
                woke = q.pop(timeout: interval)
                # Closed by the hub: this client reads slower than events arrive. It reconnects and catches up
                break if woke.nil? && q.closed?
              end
              yielder << ": keepalive\n\n"
            ensure
              Runtime::LiveHub.unregister_sse_queue(q)
              release.call
            end
          end
          # A client that hangs up before the body is read never runs the block above. Servers call close on every
          # body (Rack requires it), so the slot comes back then too; it was lost for good before, and 256 such
          # requests ended live updates for everyone.
          stream_enum.define_singleton_method(:close) { release.call }

          return Response.new(
            stream_enum,
            status: 200,
            headers: {
              "content-type" => "text/event-stream; charset=utf-8",
              "cache-control" => "private, no-cache",
              "x-accel-buffering" => "no"
            }
          )
        end

        data = Runtime::LiveHub.events_since(since, channels: channels, user: user)
        if req.header("if-none-match") == "\"#{data['etag']}\"" && data["events"].empty?
          return Response.new("", status: 304, headers: { "etag" => "\"#{data['etag']}\"" })
        end
        Response.json(data, status: 200, headers: { "etag" => "\"#{data['etag']}\"", "cache-control" => "private, no-cache" })
      end

      # The middleware of a page: its layouts' (the outermost layout's first), then its own
      def page_middleware(route)
        [*route.layouts.flat_map { |l| Array(l.last.middleware) }, *Array(route.comp_def.middleware)]
      end

      # `middleware :name` above a page, its layouts or an endpoint, around it, with req.user already resolved
      def with_route_middleware(names, req, &handler)
        return handler.call(req) if Array(names).empty?
        resolve_user(req)
        res = Lyn::Middleware.run(names, req, &handler)
        res.is_a?(Response) ? res : Response.json(res)
      end

      def handle_endpoint(route, path_params, req)
        # A form on another site can post here with the visitor's cookies (CSRF): browsers say when it's cross-site
        unless %w[GET HEAD OPTIONS].include?(req.method)
          if (refusal = cross_site_refusal(req))
            return refusal
          end
        end
        user = resolve_user(req)
        Lyn::Auth.with_user(user) do
          @project.server_registry.authorize!(route.fn_def, user, req)

          # Build positional/keyword arguments by matching route param names, `request`, `file`, and JSON/form inputs
          all_inputs = req.params.merge(path_params)
          pos_entries = []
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
                      type = ParamTypes.type_of(p.default_code)
                      v = ParamTypes.coerce(all_inputs[p.name], type)
                      if v.equal?(ParamTypes::INVALID)
                        return Response.json({ "ok" => false, "error" => "Invalid parameter '#{p.name}': expected #{ParamTypes.describe(type)}" },
                                             status: 400)
                      end
                      v
                    elsif ParamTypes.required_marker?(p.default_code)
                      return Response.json({ "ok" => false, "error" => "Missing parameter '#{p.name}'" }, status: 400)
                    else
                      :__missing__
                    end
                  end

            case p.kind
            when :req
              pos_entries << [p, val == :__missing__ ? nil : val]
            when :opt
              pos_entries << [p, val]
            when :keyreq
              kw_args[p.name.to_sym] = (val == :__missing__ ? nil : val)
            when :keyopt
              kw_args[p.name.to_sym] = val unless val == :__missing__
            end
          end

          last_present = pos_entries.rindex { |(p, v)| p.kind == :req || v != :__missing__ }
          pos_args = if last_present
                       pos_entries[0..last_present].map do |(p, v)|
                         v == :__missing__ ? parse_param_default(p.default_code) : v
                       end
                     else
                       []
                     end

          result = if kw_args.empty?
                     route.mod.public_send(route.fn_def.name, *pos_args)
                   else
                     route.mod.public_send(route.fn_def.name, *pos_args, **kw_args)
                   end

          return result if result.is_a?(Response)
          Response.json(result, status: 200)
        end
      end

      def parse_param_default(default_code)
        s = default_code.to_s.strip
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

      def handle_page(route, path_params, req)
        req.env["lyn.page"] = true # an error while rendering it answers an HTML page (see internal_error)
        user = resolve_user(req)
        Lyn::Auth.with_user(user) do
          # The page's own guards and those of the layouts around it: `auth` above a Layout protects its pages
          guarded = [*route.layouts.map(&:last), route.comp_def].select { |c| c.auth || c.rate_limit }
          if guarded.any?
            begin
              guarded.each { |c| @project.server_registry.authorize!(c, user, req) }
            rescue AuthError => e
              login = @project.config.sign_in_path(@project.page_routes.map(&:pattern)) if e.status == 401
              if login && login != req.path
                sep = login.include?("?") ? "&" : "?"
                return Response.redirect("#{login}#{sep}next=#{URI.encode_www_form_component(req.path)}",
                                         allow_external: true)
              end
              return Response.html("<h1>#{e.status == 401 ? '401 Unauthorized' : '403 Forbidden'}</h1>", status: e.status)
            end
          end

          cookie_csrf = req.cookies["_lyn_csrf"].to_s
          csrf = cookie_csrf.match?(/\A\h{32}\z/) ? cookie_csrf : SecureRandom.hex(16)
          begin
            rendered = @project.render_page_route(
              route,
              params: path_params,
              request_path: req.path,
              csrf_token: csrf,
              query: req.query
            )
          rescue RpcError => e
            raise unless e.status == 400 && e.message.match?(/\A(Missing|Invalid) parameter '/)
            return Response.html("<h1>400 Bad Request</h1><p>#{Runtime::RawHtml.escape(e.message)}</p>", status: 400)
          end
          # Page.redirect already refused external URLs that weren't allowed
          return Response.redirect(rendered[:redirect], status: rendered[:status], allow_external: true) if rendered[:redirect]

          headers = { "x-content-type-options" => "nosniff" }
          if csrf != cookie_csrf
            headers["set-cookie"] = "_lyn_csrf=#{csrf}; Path=/; HttpOnly; SameSite=Lax#{req.https? ? '; Secure' : ''}"
          end
          Response.html(rendered[:html], status: rendered[:status], headers: headers)
        end
      end

      INLINE_TYPES = { "png" => "image/png", "jpg" => "image/jpeg", "jpeg" => "image/jpeg", "gif" => "image/gif",
                       "webp" => "image/webp", "pdf" => "application/pdf" }.freeze

      # A stored file behind a signed, unexpired link. Only images and PDFs are shown inline; anything else is a
      # download, and nothing it contains can run as this site's page (sandbox, nosniff).
      def serve_signed_file(req)
        file = Lyn::Storage.resolve_signed(req.path, req.query)
        return Response.text("Forbidden", status: 403) unless file
        ext = File.extname(file).delete_prefix(".").downcase
        type = INLINE_TYPES[ext]
        headers = {
          "content-type" => type || "application/octet-stream",
          "x-content-type-options" => "nosniff",
          "content-security-policy" => "sandbox; default-src 'none'",
          "cache-control" => "private, max-age=60"
        }
        headers["content-disposition"] = %(attachment; filename="#{File.basename(file)}") unless type
        Response.new(req.method == "HEAD" ? "" : File.binread(file), status: 200, headers: headers)
      end

      def try_static(path, head_only: false)
        pub = @project.config.public_path
        clean = path.sub(/\A\/+/, "")
        return nil if clean.empty? || clean.include?("..") || clean.include?("\0") || clean.include?("\\")
        # Dotfiles (.env, .git/config, .htpasswd) are never served; .well-known is the one dot directory meant for it
        segs = clean.split("/")
        return nil if segs.each_with_index.any? { |seg, i| seg.start_with?(".") && !(i.zero? && seg == ".well-known") }

        full = File.expand_path(clean, pub)
        return nil unless full.start_with?(pub + File::SEPARATOR) && File.file?(full)
        # ... and a symlink inside public/ must not lead out of it
        real_pub = File.realpath(pub)
        real = File.realpath(full)
        return nil unless real.start_with?(real_pub + File::SEPARATOR)

        ext = File.extname(full).downcase
        mime = MIME_TYPES.fetch(ext, "application/octet-stream")
        body = head_only ? "" : File.binread(real)
        Response.new(
          body,
          status: 200,
          headers: {
            "content-type" => mime,
            "content-length" => File.size(real).to_s,
            "cache-control" => "public, max-age=300"
          }
        )
      rescue SystemCallError
        nil
      end
    end
  end
end
