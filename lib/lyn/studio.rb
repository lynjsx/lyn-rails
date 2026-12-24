# frozen_string_literal: true

require "json"
require "ipaddr"
require "uri"
require "fileutils"
require_relative "version"
require_relative "env"
require_relative "port_info"
require_relative "scaffold"
require_relative "ui_registry"
require_relative "remote_demo"
require_relative "http/response"
require_relative "http/json_body"
require_relative "runtime/live_hub"
require_relative "studio/sql_guard"
require_relative "studio/profiler"
require_relative "studio/mask"
require_relative "studio/activity_store"
require_relative "studio/task_runs"

module Lyn
  # Lyn Studio at `/_lyn/studio` (development only: `lynr serve`, never in production). The page is lib/lyn/ui/studio.html,
  # the same file in every Lyn port; this class serves it and answers its API as lyn-php's docs/studio-api.md says:
  # overview, routes and RPC, the component graph, auth and middleware, impersonation, the databases (tables, SQL
  # runner, migrations, queue), the cache, live events, scheduled tasks, sent mail, the UI kit and the online component
  # explorer, the CRUD generator, bundles, the request profiler and diagnostics.
  #
  # Guards, in order: the Host (DNS rebinding), cross-site requests, the peer (this machine only), then per action:
  # "studio call" (X-Lyn-Studio: 1 and same-origin), "mutation" (POST and a studio call) or "frame" (Sec-Fetch-Site:
  # same-origin, for the remote demo page).
  class Studio
    HEADER = "x-lyn-studio"
    HOSTS_ENV = "LYN_STUDIO_HOSTS"

    # global_middlewares: a callable listing the app's middleware (App#use and lyn.json "middleware") by name.
    # signed_in: a callable giving the user of a request, whoever Studio signed in as aside
    def initialize(project, profiler, global_middlewares: nil, signed_in: nil, task_runs: TaskRuns.new)
      @task_runs = task_runs
      @project = project
      @profiler = profiler
      @global_middlewares = global_middlewares
      @signed_in = signed_in || ->(req) { Lyn::Auth.user_from_request(req) }
    end

    def handle(req)
      if (refusal = access_refusal(req))
        return refusal
      end
      activity.renew
      res = route(req)
      res["cache-control"] = "no-store"
      res["x-content-type-options"] = "nosniff"
      res["x-frame-options"] = "DENY" unless res.headers.key?("x-frame-options")
      res["referrer-policy"] = "no-referrer"
      res
    end

    # Why a request to Studio (or the hot reloader's /_lyn/hmr) is refused, or nil. Studio shows the project's paths,
    # routes and ENV, runs SQL and signs in as other users: it answers only this machine.
    # - Host must be localhost, *.localhost, a loopback address, or a name in LYN_STUDIO_HOSTS / config.studio_hosts:
    #   a page on a DNS-rebinding domain reaches 127.0.0.1 with its own name as Host
    # - nothing a browser says came from another site (Sec-Fetch-Site: cross-site, or an Origin that isn't this host)
    # - the visitor must be local (Http::LocalVisitor): the connection comes from this machine, and no header says that
    #   a tunnel or proxy passed it on for somebody elsewhere
    def access_refusal(req)
      if (name = GUARD_HEADERS.find { |header| req.unreadable_header?(header) })
        return error_json("The #{name} header isn't readable text", 403)
      end
      host = req.host_name
      unless req.header("host").to_s.strip.empty? || allowed_host?(host)
        return error_json("Lyn Studio doesn't answer to the host name '#{host}': only to localhost, *.localhost, this " \
                          "machine's addresses and the names you allow, so that a page on another site can't reach it " \
                          "through DNS rebinding. To open Studio at this name, add #{HOSTS_ENV}=#{host} to .env.", 403)
      end
      # ("cross-site", or a value that no browser has)
      unless ["", "same-origin", "same-site", "none"].include?(req.header("sec-fetch-site").to_s.strip.downcase)
        return error_json("Lyn dev tools do not answer requests from other sites. Open the URL directly.", 403)
      end
      if (err = cross_origin_error(req))
        return err
      end
      unless req.local_visitor?
        return error_json("Lyn Studio is only available from this machine#{Http::LocalVisitor.reason(req.headers)}", 403)
      end
      nil
    end

    private

    GUARD_HEADERS = %w[Host Origin Sec-Fetch-Site].freeze
    private_constant :GUARD_HEADERS

    def allowed_host?(host)
      return true if Http::LocalVisitor.local_host?(host)
      listed = Array(@project.config.studio_hosts) + [Lyn::Env.loaded(HOSTS_ENV), ENV[HOSTS_ENV]].compact.flat_map { |v| v.to_s.split(",") }
      listed.map { |h| h.to_s.strip.downcase.sub(/\A\[/, "").sub(/\](:\d+)?\z/, "").sub(/:\d+\z/, "") }.reject(&:empty?).include?(host)
    end

    def error_json(message, status, headers = {})
      Http::Response.json({ "error" => message }, status: status, headers: headers)
    end

    # An Origin (other than "null") must name this Host: the same host and port (80/443 by scheme when Host has none)
    def cross_origin_error(req)
      origin = req.header("origin").to_s.strip
      return nil if origin.empty? || origin == "null"
      uri = begin
        URI.parse(origin)
      rescue URI::InvalidURIError
        nil
      end
      host_header = req.header("host").to_s.strip.downcase
      if uri.nil? || uri.host.nil? || host_header.empty?
        return error_json("Cross-origin requests to Lyn Studio are not allowed", 403)
      end
      default_port = uri.scheme.to_s.downcase == "https" ? 443 : 80
      have = host_header.match?(/(?:\]|\A[^:\[]*):\d+\z/) ? host_header : "#{host_header}:#{default_port}"
      origin_host = uri.host.downcase
      origin_host = "[#{origin_host}]" if origin_host.include?(":") && !origin_host.start_with?("[")
      have == "#{origin_host}:#{uri.port || default_port}" ? nil : error_json("Cross-origin requests to Lyn Studio are not allowed", 403)
    end

    # A call made by Studio's own page: X-Lyn-Studio (another site can't add it without a CORS preflight Studio never
    # answers), and nothing that says another site sent it
    def studio_call(req)
      return error_json("Missing X-Lyn-Studio header", 403) unless req.header(HEADER) == "1"
      site = req.header("sec-fetch-site").to_s.strip.downcase
      return error_json("Cross-site requests to Lyn Studio are not allowed", 403) unless site.empty? || %w[same-origin none].include?(site)
      cross_origin_error(req) || yield
    end

    def mutation(req, &block)
      return error_json("Method Not Allowed", 405, { "allow" => "POST" }) unless req.method == "POST"
      studio_call(req, &block)
    end

    # A page Studio loads into its own iframe (it can't carry a header): the browser must say it is same-origin.
    # Without Sec-Fetch-Site the page is refused rather than trusted, because it runs code.
    def frame(req)
      unless req.header("sec-fetch-site").to_s.strip.downcase == "same-origin"
        return Http::Response.text("Lyn Studio only shows this page inside Studio itself (it needs a browser that sends " \
                                   "Sec-Fetch-Site: same-origin).", status: 403)
      end
      cross_origin_error(req) || yield
    end

    def route(req)
      base = @project.config.studio_path.chomp("/")
      sub = req.path.delete_prefix(base)
      if sub == "" || sub == "/"
        return Http::Response.html(render_html) if %w[GET HEAD].include?(req.method)
        return error_json("Method Not Allowed", 405, { "allow" => "GET, HEAD" })
      end
      return Http::Response.text("Not Found", status: 404) unless sub.start_with?("/api/")
      api(sub.delete_prefix("/api/"), req)
    rescue Lyn::RpcError => e
      error_json(Mask.message(e.message), e.status) # what is wrong with the request
    rescue Errno::EACCES, Errno::EPERM, Errno::EROFS => e
      error_json("The file system doesn't allow it: #{Mask.message(e.message)}", 422)
    rescue StandardError, ScriptError => e
      error_json(Mask.message(e.message), 500)
    end

    def activity
      ActivityStore.new(@project.config.cache_path)
    end

    def api(action, req)
      case action
      when "overview" then overview
      when "routes" then json(routes_payload)
      when "graph" then json(@project.graph)
      when "services" then json(services_payload)
      when "middlewares" then json(middlewares_payload)
      when "impersonation" then json(impersonation_payload(req))
      when "impersonation/start" then mutation(req) { impersonate_start(req) }
      when "impersonation/stop" then mutation(req) { impersonate_stop(req) }
      # A secret's full value: a POST from Studio's own page only, so no other site can read it
      when "env/reveal" then mutation(req) { env_reveal(req) }
      when "db/connections" then json(connections_payload)
      when "db/tables" then db_tables(req)
      when "db/rows" then db_rows(req)
      when "db/query" then mutation(req) { db_query(req) }
      when "migrations" then migrations(req)
      when "migrations/run" then mutation(req) { migrations_run(req) }
      when "migrations/rollback" then mutation(req) { migrations_rollback(req) }
      when "queue" then json(queue_payload)
      when "queue/work" then mutation(req) { queue_work(req) }
      when "queue/retry" then mutation(req) { queue_retry(req) }
      when "queue/forget" then mutation(req) { queue_forget(req) }
      # What the app sent to people: a request must come from Studio's page
      when "live" then studio_call(req) { json(live_payload(req)) }
      when "live/send" then mutation(req) { live_send(req) }
      when "schedules" then json({ "scope" => "shared", "tasks" => TaskRuns.list(activity) })
      when "schedules/run" then mutation(req) { schedules_run(req) }
      when "mail" then studio_call(req) { json(mail_payload) }
      when "mail/message" then studio_call(req) { mail_message(req) }
      when "mail/clear" then mutation(req) { activity.clear_mails && json({ "ok" => true }) }
      when "cache" then json(cache_payload)
      when "cache/forget" then mutation(req) { cache_forget(req) }
      when "cache/flush" then mutation(req) { json({ "ok" => !!Lyn::Cache.flush }) }
      when "profiler" then json({ "entries" => @profiler.entries })
      when "profiler/clear" then mutation(req) { @profiler.clear! && json({ "ok" => true }) }
      when "ui/catalog" then json(ui_catalog)
      # These fetch code from GitHub (and the demo runs it): a GET from another site must not reach them
      when "ui/remote" then studio_call(req) { ui_remote(req) }
      when "ui/remote/preview" then studio_call(req) { ui_remote_preview(req) }
      when "ui/remote/demo" then frame(req) { ui_remote_demo(req) }
      when "ui/remote/install" then mutation(req) { ui_remote_install(req) }
      when "ui/add" then mutation(req) { ui_add(req) }
      when "ui/crud" then mutation(req) { ui_crud(req) }
      when "ui/export" then mutation(req) { ui_export(req) }
      when "ui/install" then mutation(req) { ui_install(req) }
      when "diagnostics" then json(diagnostics_payload)
      else error_json("Unknown studio endpoint", 404)
      end
    end

    def json(data, status: 200)
      Http::Response.json(data, status: status)
    end

    def body(req)
      Http::JsonBody.of(req)
    end

    def rel_path(file)
      root = @project.config.root.chomp(File::SEPARATOR) + File::SEPARATOR
      file.to_s.start_with?(root) ? file.to_s.delete_prefix(root) : file.to_s
    end

    # The files as they are now. While one doesn't compile, Studio shows the app as it last was, and Diagnostics what
    # is wrong
    def refresh
      @project.refresh!
    rescue CompileError
      nil
    end

    # --- Overview ---------------------------------------------------------------------------------------------------

    def overview
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      refresh
      refresh_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000).round(2)
      comps = @project.components.values
      interactive = comps.count { |c| c[:def].is_interactive }
      entries = @profiler.entries
      connected, driver, tables = database_state
      json({
             "root" => @project.config.root,
             "navigation" => @project.config.navigation,
             "filesCount" => @project.compiled_files.size,
             "componentsCount" => comps.size,
             "interactiveComponentsCount" => interactive,
             "staticComponentsCount" => comps.size - interactive,
             "pagesCount" => @project.page_routes.size,
             "endpointsCount" => @project.endpoint_routes.size,
             "serverFunctionsCount" => @project.server_registry.names.size,
             "dbConnected" => connected,
             "dbDriver" => driver,
             "tablesCount" => tables,
             "recentRequests" => entries.size,
             "recentErrors" => entries.count { |e| e["status"].to_i >= 500 || e["error"] },
             "lastCompile" => @project.last_compile,
             "refreshMs" => refresh_ms,
             "env" => env_rows,
             "framework" => PortInfo.framework(@project.config.extension),
             "features" => PortInfo::STUDIO_FEATURES,
             "text" => PortInfo.studio_text
           })
    end

    # [does it answer?, its kind, how many tables]. The overview is shown also while the database can't be reached: it
    # is asked again the next time, and the Database page says what is wrong
    def database_state
      return [false, nil, 0] unless Db.connected?
      conn = Db.connection
      [true, SqlGuard.driver_of(conn), conn.tables.size]
    rescue StandardError
      [false, conn ? SqlGuard.driver_of(conn) : (@project.config.database_path && "sqlite"), 0]
    end

    # The LYN_ / RAILS_ / RACK_ ... process variables plus every value loaded from a .env file by Lyn::Env.load. A
    # secret arrives with its middle hidden and `masked` set, and so does a value whose URL password is hidden; the
    # full value is only sent through env/reveal, and only for a value from a .env file.
    def env_rows
      rows = {}
      ENV.keys.sort.each do |k|
        rows[k] = ENV[k].to_s if k.start_with?("LYN_", "RAILS_", "RACK_", "RUBY", "PORT", "HOST") || k == "APP_ENV"
      end
      Lyn::Env.loaded_keys.each { |k| rows[k] = Lyn::Env.loaded(k).to_s }
      rows.keys.sort.map do |k|
        val = rows[k].dup.force_encoding(Encoding::UTF_8).scrub
        if SECRET_ENV_RE.match?(k)
          shown = val.empty? ? "•••••••• (redacted)" : Lyn::Env.mask_middle(val)
          masked = true
        else
          shown = val.gsub(/\S+/) { |word| Mask.address(word).sub(Mask::TEXT, "••••") } # (S3cr/et@1 is a password somebody has)
          masked = shown != val
        end
        { "key" => k, "value" => shown, "masked" => masked }
      end
    end

    def env_reveal(req)
      key = body(req).text("key")
      value = key.empty? ? nil : Lyn::Env.loaded(key)
      if value.nil?
        return error_json(ENV.key?(key) ? "#{key} comes from the process's environment: only values of .env are shown in full" : "Unknown .env variable", 404)
      end
      json({ "key" => key, "value" => value })
    end

    # --- Routes, RPC, services, middleware ----------------------------------------------------------------------------

    # A page's or function's declarations as display strings, written as in a .lynr file
    def describe(defn)
      out = []
      if defn.auth
        out << (defn.auth.ability.to_s.empty? ? "auth" : "auth #{defn.auth.ability.to_s.dump}")
      end
      out << "rate_limit max: #{defn.rate_limit.max}, per: #{defn.rate_limit.per}" if defn.rate_limit
      names = Array(defn.middleware).flat_map { |m| m.respond_to?(:names) ? Array(m.names) : [m] }
                                    .map { |m| m.to_s.match?(/\A[A-Z]/) ? m.to_s : ":#{m}" }
      out << "middleware #{names.join(', ')}" unless names.empty?
      Array(defn.permissions).each { |p| out << "permission #{p.key.to_s.dump}" }
      out << "service #{defn.service.to_s.dump}" if defn.respond_to?(:service) && defn.service
      meta = defn.admin&.meta
      if meta && !(meta.respond_to?(:hidden) && meta.hidden)
        out << "admin group: #{meta.group.to_s.dump}, type: #{meta.type.to_s.dump}"
      end
      out
    end

    def protected?(attrs)
      attrs.any? { |a| a == "auth" || a.start_with?("auth ") }
    end

    # [[FunctionDef, file, the components of its file that call it]] for every server function
    def server_functions
      list = []
      @project.compiled_files.each do |file, cf|
        # The JSX of a component is a placeholder in its Prism node, but the lines are the file's: read them there
        lines = File.exist?(file) ? File.readlines(file, encoding: "UTF-8") : []
        bodies = cf.components.to_h do |c|
          loc = c.prism_node.respond_to?(:location) ? c.prism_node.location : nil
          [c.name, loc ? lines[(loc.start_line - 1)..(loc.end_line - 1)].to_a.join : ""]
        end
        cf.functions.each do |fn|
          next unless fn.called_from_handlers
          word = /\b#{Regexp.escape(fn.name)}\b/
          callers = cf.components.select { |c| bodies[c.name].match?(word) }.map(&:name)
          list << [fn, file, callers]
        end
      end
      list
    end

    def param_type(param)
      case param.default_code.to_s.strip
      when "Integer" then "Integer"
      when "Float" then "Float"
      when "String" then "String"
      when /\A-?\d+\z/ then "Integer"
      when /\A-?\d+\.\d+\z/ then "Float"
      when /\A(?:true|false)\z/ then "Boolean"
      when /\A["']/ then "String"
      when /\A\[/ then "Array"
      when /\A\{/ then "Hash"
      else "Object"
      end
    end

    # id: Integer, String and Float mark a parameter that has to be there, though Ruby sees a default
    def param_row(param)
      splat = %i[rest keyrest].include?(param.kind)
      { "name" => param.name.to_s, "type" => param_type(param),
        "optional" => splat || (%i[opt keyopt].include?(param.kind) && !Http::ParamTypes.required_marker?(param.default_code)),
        "nullable" => param.default_code.to_s.strip == "nil", "variadic" => splat }
    end

    def param_code(param)
      case param.kind
      when :opt then "#{param.name} = #{param.default_code}"
      when :keyreq then "#{param.name}:"
      when :keyopt then "#{param.name}: #{param.default_code}"
      when :rest then "*#{param.name}"
      when :keyrest then "**#{param.name}"
      else param.name.to_s
      end
    end

    # A pattern may be written without its first /
    def at_root(route)
      "/#{route.pattern.delete_prefix('/')}"
    end

    def routes_payload
      refresh
      {
        "pages" => @project.page_routes.map do |r|
          { "method" => "GET", "path" => at_root(r), "component" => r.comp_def.name,
            "layouts" => r.layouts.map { |_mod, name, comp| (f = @project.layout_file(comp)) ? "#{rel_path(f)}:#{name}" : name },
            "attributes" => describe(r.comp_def) }
        end,
        "endpoints" => @project.endpoint_routes.map do |r|
          { "method" => r.methods.join("|"), "path" => at_root(r), "function" => r.fn_def.name,
            "params" => r.fn_def.params.map { |p| param_row(p) }, "attributes" => describe(r.fn_def) }
        end,
        "serverFunctions" => server_functions.map do |fn, file, callers|
          { "function" => fn.name, "path" => rel_path(file), "line" => fn.line, "callers" => callers,
            "params" => fn.params.map { |p| param_row(p).slice("name", "type", "optional") },
            "signature" => "#{fn.name}(#{fn.params.map { |p| param_code(p) }.join(', ')})",
            "attributes" => describe(fn) }
        end
      }
    end

    def services_payload
      owned = Hash.new { |h, k| h[k] = [] }
      @project.compiled_files.each_value do |cf|
        cf.functions.each { |fn| owned[fn.service.to_s] << fn.name if fn.service }
      end
      {
        "self" => ENV["LYN_SPLIT_ROLE"].to_s.empty? ? "app" : ENV["LYN_SPLIT_ROLE"],
        "services" => Lyn::Service.registry.map do |name, cfg|
          urls = Array(cfg[:urls])
          { "name" => name, "url" => cfg[:url], "urls" => urls, "replicas" => urls.length, "prefixes" => owned[name],
            "timeoutSeconds" => cfg[:timeout], "retries" => [urls.length - 1, 0].max, "signed" => !cfg[:secret].to_s.empty? }
        end
      }
    end

    BUILTIN_MIDDLEWARE = [
      { "name" => "auth", "usage" => 'auth  or  auth "admin"  (the line above a def)',
        "description" => "Requires a signed-in user and, with an ability, a gate or permission (sign-in redirect or 401 on pages, 401/403 on endpoints and RPC)" },
      { "name" => "rate_limit", "usage" => "rate_limit max: 60, per: 60",
        "description" => "Per-client rate limit with HTTP 429 and Retry-After" },
      { "name" => "middleware", "usage" => "middleware :billing, Audit",
        "description" => "Runs named Lyn::Middleware (or a class with .call) around one page, endpoint or server function" },
      { "name" => "permission", "usage" => 'permission "orders.view"',
        "description" => "A permission object that the Admin Console's Access Control manages" },
      { "name" => "Lyn::Middleware.define", "usage" => "Lyn::Middleware.define(:audit) { |req, next_fn| next_fn.call(req) }",
        "description" => "Names a middleware for lyn.json \"middleware\" (every request) and for middleware lines" },
      { "name" => "app.use", "usage" => "app.use { |req, next_fn| next_fn.call(req) }",
        "description" => "Wraps every request of the app; add CORS or logging here" },
      { "name" => "security_headers", "usage" => 'config.security_headers["x-frame-options"] = "DENY"',
        "description" => "X-Content-Type-Options, X-Frame-Options, Referrer-Policy and COOP on every response (config.hsts adds HSTS on HTTPS)" }
    ].freeze

    def middlewares_payload
      refresh
      rows = @project.page_routes.map do |r|
        attrs = describe(r.comp_def)
        { "kind" => "page", "method" => "GET", "target" => r.pattern, "symbol" => r.comp_def.name, "middlewares" => attrs,
          "protected" => protected?(attrs) }
      end
      @project.endpoint_routes.each do |r|
        attrs = describe(r.fn_def)
        rows << { "kind" => "endpoint", "method" => r.methods.join("|"), "target" => r.pattern, "symbol" => r.fn_def.name,
                  "middlewares" => attrs, "protected" => protected?(attrs) }
      end
      server_functions.each do |fn, _file, _callers|
        attrs = describe(fn)
        rows << { "kind" => "rpc", "method" => "RPC", "target" => "#{fn.name}()", "symbol" => fn.name, "middlewares" => attrs,
                  "protected" => protected?(attrs) }
      end
      { "global" => @global_middlewares ? Array(@global_middlewares.call).map(&:to_s) : [], "builtin" => BUILTIN_MIDDLEWARE,
        "routes" => rows }
    end

    # --- Impersonation ------------------------------------------------------------------------------------------------

    def real_user(req)
      @signed_in.call(req)
    rescue StandardError
      nil
    end

    # What Studio shows of a user: never a password hash, token or secret, and an id that JavaScript would round as text.
    # An app's own user object: only these fields
    def shown_user(user)
      if user.is_a?(Hash)
        user = Lyn::Auth.with_id(user.transform_keys(&:to_s))
        return shown_rows([Lyn::Auth.public_user(user).reject { |k, _| Mask.secret_column?(k) }]).first
      end
      user && %w[id name email role].filter_map { |k| [k, user.public_send(k)] if user.respond_to?(k) }.to_h
    end

    # imp: {user:, by:} or nil; :request reads it from the request's cookie
    def impersonation_state(req, imp = :request)
      imp = Lyn::Auth.impersonation(req) if imp == :request
      { "currentUser" => shown_user(imp ? imp[:user] : real_user(req)),
        "isImpersonating" => !imp.nil?, "impersonatorId" => imp && imp[:by] }
    end

    def impersonation_payload(req)
      impersonation_state(req).merge("accounts" => Lyn::Auth.impersonatable_accounts(50).map { |a| shown_user(a) })
    end

    def impersonate_start(req)
      data = body(req)
      id = data.id.to_s
      email = data.text("email")
      return error_json("Specify an account id or email to impersonate", 400) if id.empty? && email.empty?
      target = Lyn::Auth.account(id: id, email: email)
      return error_json("No account with that id or email", 404) unless target
      by_id = shown_user(real_user(req))&.then { |u| u[Lyn::Auth.id_column.to_s] || u["id"] }
      res = json({ "ok" => true }.merge(impersonation_state(req, { user: target, by: by_id })))
      res.add_header("set-cookie", Lyn::Auth.impersonation_cookie(target, by: by_id))
      res
    end

    # Back to who was signed in before; without an impersonation (the page has one button for both), signs out
    def impersonate_stop(req)
      if Lyn::Auth.impersonation(req).nil?
        Lyn::Auth.logout
        # (config.auth_resolver decides who is signed in: Studio can't end that)
        user = @project.config.auth_resolver ? shown_user(real_user(req)) : nil
        res = json({ "ok" => true, "currentUser" => user, "isImpersonating" => false, "impersonatorId" => nil })
      else
        res = json({ "ok" => true }.merge(impersonation_state(req, nil)))
      end
      res.add_header("set-cookie", Lyn::Auth.stop_impersonation_cookie)
      res
    end

    # --- Databases ----------------------------------------------------------------------------------------------------

    def connections_payload
      all = Db.registered
      { "default" => all.key?(:default) ? "default" : nil,
        # (one that Db.register will open is opened when it is used: its kind isn't known before)
        "connections" => all.map { |name, conn| { "name" => name.to_s, "driver" => conn && SqlGuard.driver_of(conn) } } }
    end

    # The connection an action is for: the default one when none is named, else one of the app's, spelled the same. nil
    # when the app has no default one
    def connection_for(name)
      return (Db.connection if Db.connected?) if name.to_s.empty?
      known = Db.connection_names.find { |one| one.to_s == name }
      raise Lyn::RpcError.new("No connection is called \"#{Text.cut(Text.utf8(name), 100)}\"", 404) unless known
      Db.connection(known)
    end

    def default?(conn)
      Db.connected? && conn.equal?(Db.connection)
    end

    def db_tables(req)
      conn = connection_for(req.query["connection"])
      return json({ "connected" => false, "tables" => [] }) unless conn
      # (only the app's main database is counted: another one may be a warehouse with billions of rows)
      counted = default?(conn)
      json({ "connected" => true, "driver" => SqlGuard.driver_of(conn), "tables" => conn.tables.map { |t| table_row(conn, t, counted) } })
    end

    # One table that can't be read (a virtual one whose module is missing) says so, and the others are still listed
    def table_row(conn, table, counted)
      rows = counted ? conn.query_one("SELECT COUNT(*) AS n FROM #{conn.quote_name(table)}").fetch("n").to_i : nil
      { "name" => table, "rows" => rows, "columns" => conn.column_details(table) }
    rescue StandardError => e
      { "name" => table, "rows" => nil, "columns" => [], "error" => Mask.message(e.message) }
    end

    def db_rows(req)
      conn = connection_for(req.query["connection"])
      return error_json("Database is not connected", 400) unless conn
      table = req.query["table"].to_s
      return error_json("Unknown table", 404) if table.empty? || !conn.tables.include?(table)
      page = req.query["page"].to_i.clamp(1, 10**12)
      per_page = (req.query["perPage"] || 25).to_i.clamp(1, 100)
      cols = conn.columns(table)
      from = "FROM #{conn.quote_name(table)}"
      total = conn.query_one("SELECT COUNT(*) AS n #{from}").fetch("n").to_i
      order = cols.include?("id") ? " ORDER BY #{conn.quote_name('id')} DESC" : ""
      rows = conn.query("SELECT * #{from}#{order} LIMIT #{per_page} OFFSET #{(page - 1) * per_page}")
      # (a password hash or token stays hidden; the SQL runner shows it to whoever asks for it)
      items = shown_rows(rows).map do |row|
        row.to_h { |k, v| [k, Mask.secret_column?(k) && !v.nil? ? Mask::TEXT : v] }
      end
      json({ "items" => items, "total" => total, "page" => page, "perPage" => per_page,
             "lastPage" => [(total + per_page - 1) / per_page, 1].max, "hasMore" => page * per_page < total,
             "columns" => conn.column_details(table) })
    end

    # JavaScript would round a whole number beyond 2**53: those go as text
    SAFE_INTEGERS = (-(2**53 - 1)..(2**53 - 1)).freeze

    def shown_number(value)
      value.is_a?(Integer) && !SAFE_INTEGERS.cover?(value) ? value.to_s : value
    end

    # Values as the page can show them. One that isn't text says so, with its first bytes
    def shown_rows(rows)
      rows.map do |row|
        row.transform_values do |v|
          next shown_number(v) unless v.is_a?(String)
          text = v.encoding == Encoding::BINARY ? v.dup.force_encoding(Encoding::UTF_8) : v
          text.valid_encoding? ? text : "binary, #{v.bytesize} bytes: 0x#{v.byteslice(0, 32).unpack1('H*')}#{'...' if v.bytesize > 32}"
        end
      end
    end

    def db_query(req)
      data = body(req)
      conn = connection_for(data.text("connection"))
      return error_json("Database is not connected", 400) unless conn
      sql = data["sql"].is_a?(String) ? data["sql"].strip : data.text("sql")
      write = data.flag("allowWrite") && data["allowWrite"] == true # (not 1 or "1": nothing but the switch turns writing on)
      return error_json("SQL query is required", 400) if sql.empty?
      run_query(conn, sql, write)
    end

    # (what the database says about the statement is a 422; that it can't be reached was a 500 before this)
    def run_query(conn, sql, write)
      problem = SqlGuard.problem(sql, SqlGuard.driver_of(conn))
      if problem && !write
        return error_json("Not run, because #{problem}. To run it anyway, enable \"Allow write queries\"", 403)
      end
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      if problem.nil?
        rows, count = conn.read_only_query(sql, keep: 200)
        ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000).round(2)
        return json({ "type" => "select", "rows" => shown_rows(rows), "count" => count, "durationMs" => ms })
      end
      affected = conn.write_statement(sql)
      ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000).round(2)
      json({ "type" => "statement", "affected" => affected, "durationMs" => ms })
    rescue Lyn::Db::Error => e
      error_json(Mask.message(e.message), 422)
    end

    # The migrations as they stand on a connection (only reads: its table isn't made)
    def migration_rows(conn)
      Db::Migrator.new(conn).status(@project.config.migrations_path).map do |name, at, batch|
        { "migration" => name, "status" => at ? "ran" : "pending", "batch" => batch, "ran_at" => at }
      end
    end

    def migrations(req)
      conn = connection_for(req.query["connection"])
      return json({ "connected" => false, "migrations" => [] }) unless conn
      json({ "connected" => true, "directory" => rel_path(@project.config.migrations_path), "runnable" => true, "migrations" => migration_rows(conn) })
    end

    # Runs the block with a migrator for the chosen connection. While the files run, that connection stands in for the
    # default one: a migration that names none must not change the app's main database
    def migrating(req)
      conn = connection_for(body(req).text("connection"))
      return error_json("Database is not connected", 400) unless conn
      begin
        done = Db.standing_in(conn) { yield Db::Migrator.new(conn), @project.config.migrations_path }
        json({ "ok" => true }.merge(done).merge("migrations" => migration_rows(conn)))
      rescue Lyn::RpcError
        raise
      rescue StandardError, ScriptError => e
        error_json(Mask.message(e.message), 422)
      end
    end

    def migrations_run(req)
      migrating(req) { |migrator, dir| { "applied" => migrator.run_dir(dir) } }
    end

    def migrations_rollback(req)
      migrating(req) { |migrator, dir| { "rolledBack" => migrator.rollback(dir, steps: 1) } }
    end

    # --- Queue (Lyn::Queue: memory, a folder or the _lyn_jobs table; one queue, "default") -----------------------------

    def queue_stats(jobs = Lyn::Queue.all_jobs)
      now = Time.now.to_f
      queued = jobs.select { |j| j["status"] == "queued" }
      running = jobs.count { |j| j["status"] == "running" }
      {
        "pending" => queued.count { |j| j["available_at"].to_f <= now },
        "delayed" => queued.count { |j| j["available_at"].to_f > now },
        "reserved" => running,
        "failed" => jobs.count { |j| j["status"] == "failed" },
        "queues" => queued.empty? && running.zero? ? {} : { "default" => queued.length + running }
      }
    end

    # Unix seconds, as every time in the contract
    def unix(time)
      time&.to_f&.round(3)
    end

    # A job's error, or the message that repeats it
    def masked(text)
      text && Mask.secrets(text.to_s)
    end

    # (of a job whose record can't be read: the text that is stored)
    def payload_of(job)
      job.key?("unreadable") ? job["unreadable"] : job["payload"]
    end

    def queue_payload
      manager = Lyn::Queue.manager
      unless manager.initialized?
        empty = { "pending" => 0, "delayed" => 0, "reserved" => 0, "failed" => 0, "queues" => {} }
        return { "connected" => manager.connected?, "initialized" => false, "stats" => manager.connected? ? empty : nil,
                 "jobs" => [], "failed" => [], "progress" => [] }
      end
      jobs = Lyn::Queue.all_jobs
      active = jobs.select { |j| %w[queued running].include?(j["status"]) }.last(50).reverse
      failed = jobs.select { |j| j["status"] == "failed" }.last(50).reverse
      {
        "connected" => true, "initialized" => true,
        "stats" => queue_stats(jobs),
        "jobs" => active.map do |j|
          { "id" => Lyn::Queue.numeric_id(j["id"]), "queue" => "default", "name" => j["name"], "payload" => payload_of(j),
            "attempts" => j["attempts"], "maxAttempts" => j["max_attempts"],
            "priority" => j["priority"], "availableAt" => unix(j["available_at"]),
            "reservedAt" => j["status"] == "running" ? unix(j["reserved_at"] || j["created_at"]) : nil,
            "reservedBy" => j["status"] == "running" ? j["worker"] : nil,
            "uniqueKey" => j["unique_key"], "lastError" => masked(j["error"]), "createdAt" => unix(j["created_at"]) }
        end,
        "failed" => failed.map do |j|
          # (jobs don't keep the backtrace: it is in the log)
          { "id" => Lyn::Queue.numeric_id(j["id"]), "queue" => "default", "name" => j["name"],
            "payload" => j.key?("unreadable") ? payload_of(j) : JSON.generate(j["payload"]), "attempts" => j["attempts"], "exception_class" => j["error_class"].to_s,
            "error_message" => masked(j["error"]).to_s, "trace" => nil, "failed_at" => unix(j["updated_at"]) }
        end,
        "progress" => jobs.reject { |j| j["status"] == "queued" && j["percent"].to_i.zero? }.last(25).reverse.map do |j|
          { "jobId" => Lyn::Queue.numeric_id(j["id"]), "queue" => "default", "name" => j["name"], "status" => j["status"], "progress" => j["percent"],
            "message" => masked(j["message"]).to_s, "result" => j["result"], "error" => masked(j["error"]), "updatedAt" => unix(j["updated_at"] || j["created_at"]) }
        end
      }
    end

    def queue_work(req)
      data = body(req)
      return error_json("Database is not connected", 400) unless Lyn::Queue.manager.connected?
      max = data.number("maxJobs", 25, 1..100)
      # (there is one queue, "default": another name has no jobs)
      max = 0 unless ["", "default"].include?(data.text("queue"))
      processed = 0
      processed += 1 while processed < max && Lyn::Queue.work_next
      json({ "ok" => true, "processed" => processed, "stats" => queue_stats })
    end

    # A job's id as the page was given it (a number) or as the app knows it ("job_...")
    def job_id_of(value)
      value.to_s.match?(/\Ajob_[0-9a-f]{12}\z/) ? value : Lyn::Queue.job_id(value)
    end

    def queue_retry(req)
      data = body(req)
      return error_json("Database is not connected", 400) unless Lyn::Queue.manager.connected?
      return json({ "ok" => true, "retried" => Lyn::Queue.retry_all, "stats" => queue_stats }) if data.flag("all")
      id = job_id_of(data.id)
      return error_json("Specify a failed job id or all=true", 400) unless id
      new_id = Lyn::Queue.retry(id)
      return error_json("No failed job #{data['id']}", 404) unless new_id
      json({ "ok" => true, "retried" => 1, "jobId" => Lyn::Queue.numeric_id(new_id), "stats" => queue_stats })
    end

    def queue_forget(req)
      data = body(req)
      return error_json("Database is not connected", 400) unless Lyn::Queue.manager.connected?
      return json({ "ok" => true, "removed" => Lyn::Queue.flush_failed, "stats" => queue_stats }) if data.flag("all")
      id = job_id_of(data.id)
      return error_json("Specify a failed job id or all=true", 400) unless id
      return error_json("No failed job #{data['id']}", 404) unless Lyn::Queue.forget(id)
      json({ "ok" => true, "removed" => 1, "stats" => queue_stats })
    end

    # --- Cache: the keys, never the values (those may be what one visitor saw) ---------------------------------------

    def cache_payload
      out = { "store" => Text.name_of(Lyn::Cache.store), "listed" => Lyn::Cache.listed?, "entries" => [],
              "now" => Time.now.to_i, "error" => nil }
      begin
        out["entries"] = Lyn::Cache.entries(200) || []
      rescue StandardError => e
        out["error"] = Mask.message(e.message)
      end
      out
    end

    def cache_forget(req)
      key = body(req)["key"]
      return error_json("Missing key", 422) unless key.is_a?(String) && !key.empty? # (a key may have spaces around it)
      json({ "ok" => !!Lyn::Cache.forget(key) })
    end

    # --- UI kit, online explorer, generators, bundles -----------------------------------------------------------------

    def components_dir
      @project.config.components_path
    end

    def installed?(name)
      File.exist?(SourceFile.target(components_dir, name.to_s)) || @project.components.key?(name.to_s)
    end

    # Installs what the block writes. When the app's files no longer compile together with it (a server function of a
    # name another file has), the components folder and the lock file are put back as they were.
    def unless_it_breaks_the_app
      snapshot = lambda do
        kept = SourceFile.in(components_dir) + [File.join(@project.config.root, UiRemote::LOCK_FILE)]
        kept.select { |f| File.file?(f) }.to_h { |f| [f, File.binread(f)] }
      end
      before = snapshot.call
      wrong = @project.check!.map(&:message)
      installed = yield
      news = @project.check!.map(&:message) - wrong
      if news.any?
        snapshot.call.each_key { |f| FileUtils.rm_f(f) unless before.key?(f) }
        before.each { |f, was| File.binwrite(f, was) if !File.file?(f) || File.binread(f) != was }
        raise UiKit::Error, "The app doesn't compile with it, so it was not kept: #{news.first}"
      end
      refresh
      installed
    end

    # Components have no namespace in Ruby: every file of the app uses them by name. The page shows this where the
    # other languages have theirs
    COMPONENTS_NAMESPACE = "<Name />"

    # How a component that was just installed is used
    def tag_of(path)
      name = File.read(path, encoding: "UTF-8").scrub[/^\s*def\s+([A-Z]\w*)/, 1]
      name ? "<#{name} />" : COMPONENTS_NAMESPACE
    end

    def ui_catalog
      refresh
      {
        "catalog" => UiKit.catalog.map { |c| c.reject { |k, _| k == "file" }.merge("installed" => installed?(c["name"])) },
        "componentsDir" => rel_path(components_dir),
        "componentsNamespace" => COMPONENTS_NAMESPACE,
        "tables" => Db.connected? ? Db.connection.tables.reject { |t| t.start_with?("_lyn_") } : [],
        "files" => @project.compiled_files.keys.map { |f| rel_path(f) }.sort
      }
    end

    # params: a query (its values are text) or a JsonBody
    def remote_args(params)
      repo, branch = %w[repo branch].map { |k| params.is_a?(Http::JsonBody) ? params.text(k) : params[k].to_s.strip }
      [repo.empty? ? UiRemote::DEFAULT_REPO : repo, branch.empty? ? UiRemote::DEFAULT_BRANCH : branch]
    end

    def ui_remote(req)
      repo, branch = remote_args(req.query)
      data = UiRemote.list(repo, branch, cache_dir: @project.config.cache_path, refresh: req.query["refresh"] == "1")
      data["items"] = data["items"].map do |item|
        item.merge("installed" => installed?(UiRemote.name_of(item["file"])))
      end
      json(data.merge("componentsDir" => rel_path(components_dir), "componentsNamespace" => COMPONENTS_NAMESPACE))
    rescue UiRemote::Error => e
      error_json(Mask.message(e.message), 422)
    end

    def ui_remote_preview(req)
      file = req.query["file"].to_s.strip
      return error_json("File parameter is required", 400) if file.empty?
      repo, branch = remote_args(req.query)
      json(UiRemote.preview(file, repo, branch))
    rescue UiRemote::Error => e
      error_json(Mask.message(e.message), 422)
    end

    # The remote component and its demo (a component named Demo) as a page for an iframe. Other people's code: compiled
    # and rendered in a process of its own, and shown in an origin of its own (see RemoteDemo)
    def ui_remote_demo(req)
      file = req.query["file"].to_s.strip
      demo = req.query["demo"].to_s.strip
      if file.empty? || demo.empty?
        return Http::Response.text("Both file and demo parameters are required", status: 400, headers: RemoteDemo::HEADERS)
      end
      repo, branch = remote_args(req.query)
      comp = UiRemote.preview(file, repo, branch)
      demo_src = UiRemote.preview(demo, repo, comp["commit"])
      name = UiKit.sanitize_name(UiRemote.name_of(file))
      html = RemoteDemo.page(name: name, component: comp["source"], demo: demo_src["source"],
                             key: [repo, comp["commit"], file, demo])
      Http::Response.html(html, headers: RemoteDemo::HEADERS)
    rescue UiRemote::Error, UiKit::Error, RemoteDemo::Error => e
      Http::Response.text(Mask.message(e.message), status: 500, headers: RemoteDemo::HEADERS)
    end

    def ui_remote_install(req)
      data = body(req)
      file = data.text("file")
      return error_json("Component file is required", 400) if file.empty?
      repo, branch = remote_args(data)
      # Install the commit the user looked at, not whatever the branch points to by now
      commit = data.text("commit")
      return error_json("\"commit\" must be a full commit SHA", 422) unless commit.empty? || UiRemote.commit_sha?(commit)
      res = unless_it_breaks_the_app do
        UiRemote.install_pinned(file, components_dir, repo: repo, branch: branch, overwrite: data.flag("force"),
                                                      commit: commit.empty? ? nil : commit, have: @project.method(:resolve_component), extension: @project.config.extension)
      end
      json({ "ok" => true, "path" => rel_path(res["path"]), "namespace" => tag_of(res["path"]), "commit" => res["commit"], "sha256" => res["sha256"] })
    rescue UiRemote::Error, UiKit::Error => e
      error_json(Mask.message(e.message), 422)
    end

    def ui_add(req)
      data = body(req)
      name = data.text("name")
      return error_json("Component name is required", 400) if name.empty?
      path = unless_it_breaks_the_app { UiKit.add(name, components_dir, overwrite: data.flag("force"), extension: @project.config.extension) }
      json({ "ok" => true, "path" => rel_path(path), "namespace" => tag_of(path) })
    rescue UiKit::Error => e
      error_json(Mask.message(e.message), 422)
    end

    def ui_crud(req)
      data = body(req)
      model = data.text("model")
      return error_json("Model or table name is required", 400) if model.empty?
      res = Scaffold.generate(@project, model, fields: data.text("fields"), guard: data.flag("auth") ? "auth" : "", accounts_open: false,
                                               force: data.flag("force"), virtual: data.flag("virtual"),
                                               table_names: true)
      refresh
      json({ "ok" => true, "path" => rel_path(res[:path]), "component" => res[:component], "table" => res[:table],
             "route" => res[:route], "mode" => crud_mode(res) })
    rescue Scaffold::Error => e
      error_json(Mask.message(e.message), 422)
    end

    # How the page shows the rows, and what else to know of it
    def crud_mode(res)
      who = { "" => "open to everybody", "auth" => "for signed-in people" }.fetch(res[:guard], "for admins")
      ["#{res[:mode]}, #{who}", res[:migration] && rel_path(res[:migration])].compact.join("; ")
    end

    def ui_export(req)
      data = body(req)
      rel = data.text("file").delete_prefix("/")
      return error_json("A source file of the project is required", 400) if rel.empty? || rel.include?("..")
      root = File.realpath(@project.config.root)
      abs = begin
        File.realpath(File.join(root, rel))
      rescue SystemCallError, ArgumentError # (a NUL in the name)
        nil
      end
      known = @project.compiled_files.keys.map { |f| File.exist?(f) ? File.realpath(f) : f }
      unless abs && SourceFile.source?(abs) && abs.start_with?(root + File::SEPARATOR) && known.include?(abs)
        return error_json("Only source files inside the project's source folders can be exported", 404)
      end
      meta = %w[name version author description].to_h { |k| [k, data.text(k)] }
      json({ "ok" => true, "bundle" => UiKit.export(abs, meta, requires: used_from_other_files(abs)) })
    rescue UiKit::Error => e
      error_json(Mask.message(e.message), 422)
    end

    # The app's components that a file's components render and that are declared elsewhere
    def used_from_other_files(file)
      all = @project.graph["components"]
      own, others = all.partition { |c| File.realpath(File.join(@project.config.root, c["file"])) == file }
      ids = own.flat_map { |c| c["renders"].map { |r| r["component"] } }
      others.select { |c| ids.include?(c["id"]) }.map { |c| c["name"] }.uniq.sort
    end

    def ui_install(req)
      data = body(req)
      raw = data.text("bundle")
      return error_json("Paste a .lyn-ui.json bundle to install", 400) if raw.empty?
      path = unless_it_breaks_the_app { UiKit.install(raw, components_dir, overwrite: data.flag("force"), have: @project.method(:resolve_component), extension: @project.config.extension) }
      json({ "ok" => true, "path" => rel_path(path), "namespace" => tag_of(path) })
    rescue UiKit::Error => e
      error_json(Mask.message(e.message), 422)
    end

    # --- Activity: live events, scheduled tasks, sent mail -----------------------------------------------------------

    LIVE_CHANNELS = 200
    LIVE_EVENTS = 50
    # The channels of so many kept events are listed
    LIVE_SCANNED = 1000
    LIVE_SHOWN = 8 * 1024
    LIVE_SENT = 64 * 1024

    def live_payload(req)
      hub = Runtime::LiveHub
      transport = hub.transport
      names = hub.channel_patterns
      # Every open stream of the app is one of this process only when it is the server's only one
      open = req.env["rack.multiprocess"] == false ? hub.subscribers : nil
      events = error = nil
      begin
        kept = hub.kept(LIVE_EVENTS, LIVE_SCANNED)
        if kept
          events = kept["events"].map do |event|
            { "id" => shown_number(event["id"]), "channel" => Text.utf8(event["channel"]), "event" => nil, # (events have no names here)
              "payload" => Text.cut_bytes(Text.utf8(event["payload"]), LIVE_SHOWN), "createdAt" => event["ts"] }
          end
          names |= kept["channels"].map { |name| Text.utf8(name) }
        else
          error = "#{Text.name_of(transport)} has no `recent`, so its events can't be listed"
        end
      rescue StandardError => e
        error = Mask.message(e.message)
      end
      names |= open.keys if open
      {
        "transport" => transport_name(transport), "scope" => transport.respond_to?(:shared?) && transport.shared? ? "shared" : "process",
        "history" => "all", "payloads" => true, "error" => error,
        "channels" => names.first(LIVE_CHANNELS).map do |name|
          { "name" => name, "pattern" => hub.pattern?(name), "subscribers" => open && open.sum { |channel, n| hub.fits?(name, channel) ? n : 0 } }
        end,
        "events" => events
      }
    end

    def transport_name(transport)
      case transport
      when nil then "memory"
      when Runtime::LiveHub::DatabaseTransport then "database"
      else Text.name_of(transport)
      end
    end

    def live_send(req)
      data = body(req)
      channel = data.text("channel")
      raise Lyn::RpcError.new("A channel is required", 400) if channel.empty?
      if Runtime::LiveHub.pattern?(channel)
        raise Lyn::RpcError.new("\"#{Text.cut(channel, 100)}\" stands for many channels: write the name of one", 422)
      end
      data.text("payload") # (its type)
      sent = data["payload"].to_s
      raise Lyn::RpcError.new("\"payload\" is longer than 64 KiB", 422) if sent.bytesize > LIVE_SENT
      Runtime::LiveHub.notify(channel, json_text(sent))
      json({ "ok" => true, "registered" => Runtime::LiveHub.registered?(channel) })
    end

    # The value of a JSON text; nil for an empty one. What can be read but not written again (1e400, or nested so deep
    # that no answer can hold it) isn't valid either
    def json_text(text)
      return nil if text.match?(/\A[ \t\r\n]*\z/)
      value = JSON.parse(text)
      JSON.generate([[[value]]])
      value
    rescue JSON::JSONError, EncodingError
      raise Lyn::RpcError.new("\"payload\" isn't valid JSON", 422)
    end

    def schedules_run(req)
      id = body(req).id
      raise Lyn::RpcError.new("An id is required", 400) if id.nil?
      raise Lyn::RpcError.new("No task has this id", 404) if TaskRuns.find(id.to_s).nil?
      json(@task_runs.run(@project, id.to_s, alone: req.env["rack.multithread"] == false))
    end

    def mail_payload
      fields = %w[sentAt to recipients subject transport status error]
      { "scope" => "shared", "messages" => activity.mails.map { |id, mail| { "id" => id }.merge(mail.slice(*fields)) } }
    end

    def mail_message(req)
      id = req.query["id"].to_s
      raise Lyn::RpcError.new("An id is required", 400) if id.empty?
      # Looked up among the kept ones: what a request sends is never part of a path
      mail = activity.mails[id] || raise(Lyn::RpcError.new("This mail is no longer kept", 404))
      json({ "id" => id }.merge(mail.slice(*ActivityStore::MAIL.keys)))
    end

    # --- Diagnostics --------------------------------------------------------------------------------------------------

    def diagnostics_payload
      errors = @project.check!
      problems = @project.config.problems.map { |text| { "message" => "#{text}. The default is used.", "file" => "lyn.json", "line" => 1, "column" => 1 } } +
                 errors.map { |e| { "message" => e.raw_message, "file" => rel_path(e.file), "line" => e.line.to_i, "column" => e.col.to_i } }
      files = @project.source_files.map { |file| rel_path(file) }
      count = files.to_h { |file| [file, 0] }.merge(problems.map { |p| p["file"] }.reject(&:empty?).tally)
      {
        "files" => files.length,
        "checked" => count.sort_by { |file, n| [-n, file] }.map { |file, n| { "file" => file, "errors" => n, "warnings" => 0 } },
        "problems" => problems
      }
    end

    # --- The page -------------------------------------------------------------------------------------------------------

    # lib/lyn/ui/studio.html, the same file in every Lyn port, with the shared graph view put in for its one placeholder
    def render_html
      PortInfo.fill(PortInfo.ui_file("studio.html"), "__STUDIO_GRAPH_JS__" => PortInfo.ui_file("studio-graph.js"))
    end
  end
end
