# frozen_string_literal: true

require "json"
require "ipaddr"
require_relative "version"
require_relative "env"
require_relative "http/response"
require_relative "runtime/live_hub"

module Lyn
  # Built-in Developer Management UI at `/_lyn/studio` (auto-enabled in dev / `lynr serve`),
  # sharing the unified Lyn Studio layout (topbar, collapsible left sidebar, dark/light theme,
  # Overview + Environment (secrets with their middle hidden), Routes & RPC Playground, the component graph, Live Hub Monitor, Diagnostics,
  # and live Request Profiler).
  class Studio
    SECRET_ENV_RE = /(?:SECRET|TOKEN|PASSWORD|PASSWD|KEY|CREDENTIAL|AUTH|PRIVATE|DSN|DATABASE_URL)/i

    def initialize(project, profiler)
      @project = project
      @profiler = profiler
    end

    LOOPBACK_HOSTS = %w[localhost 127.0.0.1 ::1].freeze

    def handle(req)
      if (refusal = access_refusal(req))
        return refusal
      end
      res = route(req)
      res["cache-control"] = "no-store"
      res["x-frame-options"] = "DENY"
      res
    end

    private

    # Studio shows the project's paths, routes and ENV, and can publish Live events: it answers only this machine.
    # - the peer must be loopback, and no forwarded-for hop may say the request came from elsewhere (a proxy on
    #   this machine passing on someone else's request)
    # - Host must be a loopback name (or one in config.studio_hosts): a page on a DNS-rebinding domain reaches
    #   127.0.0.1 with its own name as Host
    # - anything but GET needs X-Lyn-Studio: 1 (a header no form or no-cors fetch can send) and a same-origin request
    def access_refusal(req)
      cfg = @project.config
      forwarded = req.header("x-forwarded-for").to_s.split(",").map(&:strip).reject(&:empty?)
      local = req.loopback_peer? && forwarded.all? { |ip| loopback_ip?(ip) }
      return studio_forbidden("Lyn Studio is only available from this machine") unless local

      host = req.host_name
      allowed_hosts = LOOPBACK_HOSTS + Array(cfg.studio_hosts).map { |h| h.to_s.downcase }
      unless host.empty? || allowed_hosts.include?(host)
        return studio_forbidden("Lyn Studio does not answer to Host #{host}")
      end

      unless %w[GET HEAD].include?(req.method)
        if req.header("x-lyn-studio") != "1" || req.cross_site?
          return studio_forbidden("Lyn Studio requests must come from Studio itself")
        end
      end
      nil
    end

    public :access_refusal

    def loopback_ip?(ip)
      IPAddr.new(ip.delete_prefix("[").delete_suffix("]")).loopback?
    rescue IPAddr::Error, ArgumentError
      false
    end

    def studio_forbidden(message)
      Http::Response.json({ "ok" => false, "error" => message }, status: 403,
                                                                headers: { "cache-control" => "no-store" })
    end

    def route(req)
      base = @project.config.studio_path.chomp("/")
      sub = req.path.delete_prefix(base)
      sub = "/" if sub.empty?

      if sub == "/api/env/reveal"
        # A secret's full value: a POST from Studio's own page only (X-Lyn-Studio and same-origin, checked in
        # access_refusal), so no other site can read it
        return Http::Response.json({ "ok" => false, "error" => "Use POST" }, status: 405, headers: { "allow" => "POST" }) unless req.method == "POST"
        return env_reveal(req)
      end

      case [req.method, sub]
      when ["GET", "/"]
        Http::Response.html(render_html(base), headers: { "cache-control" => "no-store" })
      when ["GET", "/api/graph"]
        # Components, props, what renders what, and the contexts each component reads or writes
        graph_response
      when ["GET", "/api/overview"]
        Http::Response.json(overview_payload)
      when ["GET", "/api/routes"]
        Http::Response.json(routes_payload)
      when ["GET", "/api/live"]
        Http::Response.json(live_payload)
      when ["POST", "/api/live/notify"]
        data = req.json || {}
        ch = data["channel"].to_s.strip
        return Http::Response.json({ "ok" => false, "error" => "Channel required" }, status: 400) if ch.empty?
        ev = Runtime::LiveHub.notify(ch, data["payload"])
        Http::Response.json({ "ok" => true, "event" => { "id" => ev.id, "channel" => ev.channel, "payload" => ev.payload, "ts" => ev.ts } })
      when ["GET", "/api/diagnostics"]
        Http::Response.json(diagnostics_payload)
      when ["GET", "/api/profiler"]
        Http::Response.json({ "entries" => @profiler.entries })
      when ["POST", "/api/profiler/clear"]
        @profiler.clear!
        Http::Response.json({ "ok" => true })
      when ["GET", "/api/database"]
        Http::Response.json(database_payload)
      when ["GET", "/api/database/table"]
        table_response(req.query["connection"].to_s, req.query["table"].to_s, req.query["page"].to_i)
      when ["POST", "/api/database/migrate"]
        migrate_response
      when ["GET", "/api/queue"]
        Http::Response.json(defined?(Lyn::Queue) ? Lyn::Queue.stats : { "queued" => 0, "running" => 0, "completed" => 0, "failed" => 0, "recent" => [] })
      else
        Http::Response.json({ "ok" => false, "error" => "Studio endpoint not found" }, status: 404)
      end
    end

    def redacted_env
      out = {}
      ENV.keys.sort.each do |k|
        next unless k.start_with?("LYN_", "RAILS_", "RACK_", "RUBY", "PORT", "HOST") || k == "APP_ENV"
        # ... and the password in a URL (redis://:secret@host), whatever the variable is called
        val = ENV[k].to_s.gsub(%r{(://)[^/@\s]*@}, "\\1••••@")
        out[k] = SECRET_ENV_RE.match?(k) ? "•••••••• (redacted)" : val
      end
      out
    end

    # Studio's Environment view: the LYN_ / RAILS_ / RACK_ ... process variables plus every value loaded from a .env
    # file by Lyn::Env.load. A secret arrives with its middle hidden (`sk_l••••••••3f9a`) and `masked` set, and so
    # does a value whose URL password is hidden; the full value is only sent when asked for, through env/reveal,
    # and only for a value from a .env file.
    def env_rows
      rows = {}
      ENV.keys.sort.each do |k|
        rows[k] = ENV[k].to_s if k.start_with?("LYN_", "RAILS_", "RACK_", "RUBY", "PORT", "HOST") || k == "APP_ENV"
      end
      Lyn::Env.loaded_keys.each { |k| rows[k] = Lyn::Env.loaded(k).to_s }
      rows.keys.sort.map do |k|
        val = rows[k]
        if SECRET_ENV_RE.match?(k)
          shown = val.empty? ? "•••••••• (redacted)" : Lyn::Env.mask_middle(val)
          masked = true
        else
          # ... and the password in a URL (redis://:secret@host), whatever the variable is called
          shown = val.gsub(%r{(://)[^/@\s]*@}, "\\1••••@")
          masked = shown != val
        end
        { "key" => k, "value" => shown, "masked" => masked, "fromFile" => !Lyn::Env.loaded(k).nil? }
      end
    end

    def env_reveal(req)
      data = req.json
      data = {} unless data.is_a?(Hash)
      key = data["key"].is_a?(String) ? data["key"] : ""
      value = key.empty? ? nil : Lyn::Env.loaded(key)
      return Http::Response.json({ "ok" => false, "error" => "Unknown .env variable" }, status: 404) if value.nil?
      Http::Response.json({ "key" => key, "value" => value })
    end

    def overview_payload
      comps = @project.components.values
      interactive = comps.count { |c| c[:def].is_interactive }
      {
        "framework" => "lyn-ruby",
        "version" => Lyn::VERSION,
        "rubyVersion" => RUBY_VERSION,
        "root" => @project.config.root,
        "navigation" => @project.config.navigation,
        "hotReload" => @project.config.hot_reload,
        "rpcPath" => @project.config.rpc_path,
        "livePath" => @project.config.live_path,
        "filesCount" => @project.compiled_files.size,
        "componentsCount" => comps.size,
        "interactiveComponentsCount" => interactive,
        "staticComponentsCount" => comps.size - interactive,
        "pagesCount" => @project.page_routes.size,
        "endpointsCount" => @project.endpoint_routes.size,
        "serverFunctionsCount" => @project.server_registry.names.size,
        "liveChannelsCount" => Runtime::LiveHub.channel_patterns.size,
        "liveCursor" => Runtime::LiveHub.cursor,
        "env" => env_rows
      }
    end

    def routes_payload
      rpcs = []
      @project.compiled_files.each_value do |cf|
        cf.functions.each do |fn|
          next unless fn.called_from_handlers
          rpcs << {
            "name" => fn.name,
            "file" => rel_path(cf.file),
            "line" => fn.line,
            "params" => fn.params.map { |p| { "name" => p.name, "kind" => p.kind.to_s, "default" => p.default_code } },
            "auth" => fn.auth ? (fn.auth.ability || "authenticated") : nil,
            "rateLimit" => fn.rate_limit ? "#{fn.rate_limit.max}/#{fn.rate_limit.per}s" : nil
          }
        end
      end

      {
        "pages" => @project.page_routes.map do |r|
          {
            "pattern" => r.pattern,
            "component" => r.comp_def.name,
            "interactive" => r.comp_def.is_interactive,
            "file" => rel_path(r.file),
            "line" => r.comp_def.line
          }
        end,
        "endpoints" => @project.endpoint_routes.map do |r|
          {
            "methods" => r.methods,
            "pattern" => r.pattern,
            "fn" => r.fn_def.name,
            "auth" => r.fn_def.auth ? (r.fn_def.auth.ability || "authenticated") : nil,
            "file" => rel_path(r.file),
            "line" => r.fn_def.line
          }
        end,
        "rpcs" => rpcs
      }
    end

    def graph_response
      Http::Response.json(@project.graph)
    rescue StandardError, ScriptError => e
      Http::Response.json({ "ok" => false, "error" => e.message }, status: 500)
    end

    def live_payload
      {
        "cursor" => Runtime::LiveHub.cursor,
        "channels" => Runtime::LiveHub.channel_patterns,
        "events" => Runtime::LiveHub.recent_events(limit: 50)
      }
    end

    def diagnostics_payload
      errors = @project.check!
      files = @project.compiled_files.values.map do |cf|
        {
          "file" => rel_path(cf.file),
          "jsBytes" => cf.js_code.bytesize,
          "modules" => cf.used_modules,
          "rbHelpers" => cf.used_rb,
          "components" => cf.components.map do |c|
            {
              "name" => c.name,
              "interactive" => c.is_interactive,
              "stateVars" => c.state_vars.map(&:name),
              "liveVars" => c.live_vars.map(&:name),
              "callCount" => c.call_specs.size,
              "line" => c.line
            }
          end
        }
      end
      {
        "ok" => errors.empty?,
        "errors" => errors.map { |e| { "file" => rel_path(e.file), "line" => e.line, "col" => e.col, "message" => e.raw_message } },
        "files" => files
      }
    end

    ROWS_PER_PAGE = 50
    MAX_CELL = 300
    SECRET_COLUMN_RE = /passw|secret|token|api_?key|salt|otp/i

    def database_payload
      dir = @project.config.migrations_path
      {
        "connections" => Db.connection_names.map do |name|
          conn = Db.connection(name)
          tables = conn.tables.map { |t| { "name" => t, "rows" => conn.table(t).count, "columns" => conn.columns(t) } }
          { "name" => name.to_s, "dialect" => conn.dialect.to_s, "tables" => tables }
        rescue StandardError => e
          { "name" => name.to_s, "error" => e.message, "tables" => [] }
        end,
        # (a folder is only there in an app that uses Lyn's migrations: the list makes their table)
        "migrations" => if Db.connected? && Dir.exist?(dir)
                          Db::Migrator.new.status(dir).map { |name, at, batch| { "name" => name, "ranAt" => at, "batch" => batch } }
                        else
                          []
                        end
      }
    rescue StandardError, ScriptError => e
      { "connections" => [], "migrations" => [], "error" => e.message }
    end

    # One page of a table's rows, as text: secrets masked, long values cut
    def table_response(connection, table, page)
      name = Db.connection_names.find { |n| n.to_s == connection }
      conn = Db.connection(name) if name
      return Http::Response.json({ "ok" => false, "error" => "No such table" }, status: 404) unless conn&.tables&.include?(table)
      columns = conn.columns(table)
      page = [page, 1].max
      query = conn.table(table)
      query = query.order_by("id", :desc) if columns.include?("id")
      rows = query.limit(ROWS_PER_PAGE).offset((page - 1) * ROWS_PER_PAGE).get
      cells = rows.map { |row| columns.map { |c| studio_cell(c, row[c]) } }
      Http::Response.json({ "ok" => true, "columns" => columns, "rows" => cells, "page" => page,
                            "pages" => [(conn.table(table).count + ROWS_PER_PAGE - 1) / ROWS_PER_PAGE, 1].max })
    end

    def studio_cell(column, value)
      return nil if value.nil?
      return "••••••••" if SECRET_COLUMN_RE.match?(column)
      text = value.to_s.dup.force_encoding(Encoding::UTF_8)
      return "(#{text.bytesize} bytes)" unless text.valid_encoding?
      text.length > MAX_CELL ? "#{text[0, MAX_CELL]}…" : text
    end

    def migrate_response
      return Http::Response.json({ "ok" => false, "error" => "No database is connected" }, status: 400) unless Db.connected?
      Http::Response.json({ "ok" => true, "ran" => Db::Migrator.new.run_dir(@project.config.migrations_path) })
    rescue StandardError, ScriptError => e
      Http::Response.json({ "ok" => false, "error" => e.message }, status: 422)
    end

    def rel_path(file)
      root = @project.config.root.chomp(File::SEPARATOR) + File::SEPARATOR
      file.to_s.start_with?(root) ? file.to_s.delete_prefix(root) : file.to_s
    end

    # The component graph view is one file shared by every Lyn port
    GRAPH_JS = File.read(File.join(__dir__, "studio-graph.js"), encoding: "UTF-8").freeze

    def render_html(base)
      page(base).sub("</body>") { "<script>\n#{GRAPH_JS}</script>\n</body>" }
    end

    def page(base)
      rpc_path = @project.config.rpc_path
      <<~HTML
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>Lyn Studio — Developer Management UI</title>
        <script>(()=>{try{const t=localStorage.getItem('lyn_studio_theme')||(matchMedia('(prefers-color-scheme:light)').matches?'light':'dark');document.documentElement.dataset.theme=t;}catch{}})();</script>
        <style>
          :root{--bg:#262626;--panel:#303030;--panel2:#3a3a3a;--code-bg:#1c1c1c;--border:#444444;--border-hover:#5c6385;--th-bg:rgba(255,255,255,.04);--text:#e6e6e6;--muted:#a6a6a6;--group:#8c8c8c;--accent:#8892bf;--accent2:#4f5b93;--accent-text:#c8cff0;--accent-soft:rgba(136,146,191,.2);--accent-border:rgba(136,146,191,.45);--btn-text:#ffffff;--link:#99a7e0;--ok:#34d399;--ok-text:#6ee7b7;--warn:#f59e0b;--warn-text:#fcd34d;--err:#f43f5e;--err-text:#fda4af;--info-text:#93c5fd;--teal-text:#c8cff0;--h1-border:#4f5b93;--tb-bg:#4f5b93;--tb-border:#353d66;--tb-active:#353d66;--tb-text:#eef0fa;--tb-pill-bg:rgba(0,0,0,.22);--tb-pill-border:rgba(255,255,255,.22);--side-bg:#222222;--side-border:#383838;--side-text:#cccccc;--side-muted:#8f8f8f;--side-hover:#2e2e2e;--side-active:#3d4775;--side-active-text:#ffffff;--topbar-h:52px;color-scheme:dark}
          :root[data-theme="light"]{--bg:#f2f2f2;--panel:#ffffff;--panel2:#e6e8f2;--code-bg:#f7f7f7;--border:#cccccc;--border-hover:#8892bf;--th-bg:#eceef6;--text:#333333;--muted:#666666;--group:#999999;--accent:#4f5b93;--accent2:#8892bf;--accent-text:#364070;--accent-soft:rgba(79,91,147,.12);--accent-border:rgba(79,91,147,.35);--btn-text:#ffffff;--link:#336699;--ok:#059669;--ok-text:#047857;--warn:#d97706;--warn-text:#b45309;--err:#cc2244;--err-text:#b91c1c;--info-text:#336699;--teal-text:#4f5b93;--h1-border:#c4c9df;--tb-bg:#8892bf;--tb-border:#4f5b93;--tb-active:#4f5b93;--tb-text:#ffffff;--tb-pill-bg:rgba(53,61,102,.32);--tb-pill-border:rgba(255,255,255,.28);--side-bg:#333333;--side-border:#444444;--side-text:#d4d4d4;--side-muted:#999999;--side-hover:#404040;--side-active:#4f5b93;--side-active-text:#ffffff;color-scheme:light}
          *{box-sizing:border-box}
          body{margin:0;background:var(--bg);color:var(--text);font:14px/1.55 "Fira Sans",ui-sans-serif,system-ui,-apple-system,sans-serif;min-height:100vh;display:flex;flex-direction:column;overflow-x:hidden}
          .topbar{position:sticky;top:0;z-index:30;height:var(--topbar-h);background:var(--tb-bg);border-bottom:4px solid var(--tb-border);display:flex;align-items:stretch;justify-content:space-between;gap:8px;padding:0 14px;color:var(--tb-text);box-shadow:0 2px 6px rgba(0,0,0,.18)}
          .tb-left,.tb-center,.tb-right{display:flex;align-items:center;gap:6px;min-width:0}
          .tb-center{align-items:stretch;gap:0;overflow-x:auto;scrollbar-width:none}
          .tb-center::-webkit-scrollbar{display:none}
          .tb-right{flex-shrink:0}
          .tb-brand{display:flex;align-items:center;gap:7px;font-weight:700;font-size:15px;white-space:nowrap;padding-right:6px;color:#ffffff;letter-spacing:-.01em}
          .php-mark{display:inline-flex;align-items:center;justify-content:center;padding:2px 12px 4px;border-radius:999px;background:#4f5b93;border:2px solid rgba(255,255,255,.8);color:#ffffff;font:italic 800 20px/1.05 ui-sans-serif,system-ui,sans-serif;letter-spacing:-.02em;text-shadow:0 1px 2px rgba(0,0,0,.35)}
          .icon-btn{background:var(--tb-pill-bg);border:1px solid var(--tb-pill-border);color:#ffffff;width:28px;height:28px;padding:0;line-height:1;border-radius:3px;cursor:pointer;display:inline-flex;align-items:center;justify-content:center;font-size:13px;flex-shrink:0}
          .icon-btn:hover{background:rgba(0,0,0,.34)}
          .top-nav{background:none;border:none;color:var(--tb-text);padding:0 11px;border-radius:0;cursor:pointer;font:500 13px/1 "Fira Sans",ui-sans-serif,system-ui;white-space:nowrap;display:inline-flex;align-items:center;opacity:.92;transition:background .12s,opacity .12s}
          .top-nav:hover{background:rgba(0,0,0,.14);opacity:1;color:#ffffff}
          .top-nav.active{background:var(--tb-active);color:#ffffff;opacity:1;box-shadow:inset 0 3px 5px rgba(0,0,0,.22)}
          .pill{display:inline-flex;align-items:center;gap:5px;padding:4px 9px;border-radius:3px;font-size:12px;line-height:1;background:var(--panel2);border:1px solid var(--border);color:var(--text);white-space:nowrap;cursor:pointer;text-decoration:none}
          .pill:hover{border-color:var(--border-hover)}
          .topbar .pill{height:28px;padding:0 9px;line-height:1;background:var(--tb-pill-bg);border-color:var(--tb-pill-border);color:#ffffff;font-family:inherit}
          .topbar .pill:hover{background:rgba(0,0,0,.34);border-color:rgba(255,255,255,.45)}
          .shell{display:flex;flex:1;min-height:calc(100vh - var(--topbar-h));min-width:0}
          aside.sidebar{width:228px;background:var(--side-bg);color:var(--side-text);border-right:1px solid var(--side-border);padding:14px 10px;display:flex;flex-direction:column;gap:3px;flex-shrink:0;position:sticky;top:var(--topbar-h);height:calc(100vh - var(--topbar-h));overflow-y:auto;transition:width .15s ease,padding .15s ease}
          body.sidebar-collapsed aside.sidebar{width:0;padding:0;border-right:none;overflow:hidden}
          .side-group{font-size:11px;font-weight:700;letter-spacing:.06em;text-transform:uppercase;color:var(--side-muted);padding:12px 10px 4px;border-bottom:1px dotted rgba(255,255,255,.12);margin-bottom:4px}
          .side-group:first-child{padding-top:2px}
          .nav{background:none;border:none;color:var(--side-text);text-align:left;padding:7px 10px;border-radius:3px;cursor:pointer;font:500 13px/1.3 "Fira Sans",ui-sans-serif,system-ui;display:flex;justify-content:space-between;align-items:center;gap:8px;width:100%}
          .nav:hover{background:var(--side-hover);color:#ffffff}
          .nav.active{background:var(--side-active);color:var(--side-active-text)}
          .nav-count{font:600 11px/1 ui-monospace,monospace;padding:2px 6px;border-radius:3px;background:rgba(255,255,255,.1);color:var(--side-text)}
          .nav.active .nav-count{background:rgba(255,255,255,.22);color:#ffffff}
          main{flex:1;padding:20px 24px;overflow-x:hidden;min-width:0;max-width:100%}
          h1{margin:0 0 18px;padding-bottom:8px;border-bottom:1px solid var(--h1-border);font-size:20px;font-weight:600;display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap}
          .grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(175px,1fr));gap:14px;margin-bottom:20px}
          .stat{background:var(--panel);border:1px solid var(--border);border-top:3px solid var(--accent);border-radius:3px;padding:14px 16px}
          .stat .label{font-size:11px;color:var(--muted);text-transform:uppercase;letter-spacing:.05em}
          .stat .val{font-size:24px;font-weight:700;margin-top:4px}
          .card{background:var(--panel);border:1px solid var(--border);border-radius:3px;margin-bottom:18px;overflow-x:auto}
          .card-head{display:flex;justify-content:space-between;align-items:center;padding:10px 16px;border-bottom:1px solid var(--border);background:var(--th-bg);font-weight:600;font-size:12px;color:var(--muted);text-transform:uppercase;letter-spacing:.05em;gap:10px;flex-wrap:wrap}
          table{width:100%;border-collapse:collapse;font-size:13px}
          th,td{padding:9px 14px;border-bottom:1px solid var(--border);text-align:left;vertical-align:top}
          th{color:var(--muted);font-weight:600;font-size:12px;background:var(--th-bg)}
          tr:last-child td{border-bottom:none}
          code,pre{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:12px}
          pre{margin:0;padding:14px;background:var(--code-bg);overflow:auto;max-height:340px;border-radius:3px;border:1px solid var(--border)}
          .badge{display:inline-block;padding:2px 7px;border-radius:3px;font-size:11px;font-weight:600;font-family:ui-monospace,monospace}
          .b-get{background:rgba(16,185,129,.15);color:var(--ok-text)}
          .b-post{background:rgba(59,130,246,.16);color:var(--info-text)}
          .b-err{background:rgba(244,63,94,.18);color:var(--err-text)}
          .b-warn{background:rgba(245,158,11,.18);color:var(--warn-text)}
          .b-attr{background:var(--accent-soft);color:var(--teal-text);margin-right:4px}
          .btn{background:var(--accent);color:var(--btn-text);border:none;padding:7px 13px;border-radius:3px;font:600 12px/1 "Fira Sans",ui-sans-serif,system-ui;cursor:pointer}
          .btn:hover{filter:brightness(1.08)}
          .btn.sec{background:var(--panel2);border:1px solid var(--border);color:var(--text)}
          .btn.sm{padding:4px 9px;font-size:11px}
          .env-val{word-break:break-all} .env-actions{white-space:nowrap;text-align:right;width:1%}
          .row{display:flex;gap:10px;align-items:center;flex-wrap:wrap}
          input,textarea,select{background:var(--code-bg);border:1px solid var(--border);color:var(--text);border-radius:3px;padding:7px 10px;font:13px ui-monospace,monospace}
          textarea{width:100%;min-height:84px;resize:vertical}
          .pad{padding:16px}
          .muted{color:var(--muted)}
          a{color:var(--link);text-decoration:none}
          a:hover{text-decoration:underline}
          @media (max-width: 960px){.tb-center{display:none}}
        </style>
        </head>
        <body>
        <header class="topbar">
          <div class="tb-left">
            <button class="icon-btn" id="toggle-sidebar" title="Toggle sidebar" aria-label="Toggle sidebar">☰</button>
            <div class="tb-brand"><span class="php-mark">lyn</span> Studio</div>
          </div>
          <nav class="tb-center" aria-label="Primary sections">
            <button class="top-nav active" data-tab="overview">Overview</button>
            <button class="top-nav" data-tab="routes">Routes &amp; RPC</button>
            <button class="top-nav" data-tab="graph">Components</button>
            <button class="top-nav" data-tab="live">Live Hub</button>
            <button class="top-nav" data-tab="queue">Jobs &amp; Queue</button>
            <button class="top-nav" data-tab="database">Database</button>
            <button class="top-nav" data-tab="profiler">Profiler</button>
            <button class="top-nav" data-tab="diagnostics">Diagnostics</button>
          </nav>
          <div class="tb-right">
            <button class="pill" id="tb-ruby" onclick="switchTab('overview','summary')" title="Ruby runtime">Ruby #{RUBY_VERSION}</button>
            <button class="pill" id="tb-live" onclick="switchTab('live','channels')" title="Live Hub cursor">Live: —</button>
            <button class="icon-btn" id="toggle-theme" title="Switch theme" aria-label="Switch theme">☀</button>
            <button class="icon-btn" onclick="loadTab(activeTab, activeSub)" title="Refresh active view" aria-label="Refresh">↻</button>
            <a class="pill" href="#{@project.config.admin_path}">Admin ↗</a>
            <a class="pill" href="/">App ↗</a>
          </div>
        </header>
        <div class="shell">
          <aside class="sidebar" id="sidebar" aria-label="Section menu"></aside>
          <main id="studio-main"></main>
        </div>
        <script>
        const API = #{JSON.generate(base)} + '/api/';
        const RPC_URL = #{JSON.generate(rpc_path)};
        const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
        async function api(path, opts = {}) {
          const res = await fetch(API + path, {
            ...opts,
            headers: { 'X-Lyn-Studio': '1', ...(opts.body ? {'Content-Type':'application/json'} : {}), ...(opts.headers || {}) }
          });
          return res.json();
        }

        let activeTab = 'overview';
        let activeSub = null;

        function switchTab(tab, sub = null) {
          activeTab = tab;
          activeSub = sub;
          document.querySelectorAll('.top-nav').forEach(b => b.classList.toggle('active', b.dataset.tab === tab));
          loadTab(tab, sub);
        }
        window.switchTab = switchTab;

        document.querySelectorAll('.top-nav').forEach(btn => {
          btn.onclick = () => switchTab(btn.dataset.tab, null);
        });
        document.getElementById('toggle-sidebar').onclick = () => {
          document.body.classList.toggle('sidebar-collapsed');
        };

        function syncThemeBtn() {
          const isLight = document.documentElement.dataset.theme === 'light';
          const btn = document.getElementById('toggle-theme');
          if (!btn) return;
          btn.textContent = isLight ? '☾' : '☀';
          btn.title = isLight ? 'Switch to dark theme' : 'Switch to light theme';
          btn.setAttribute('aria-label', btn.title);
        }
        document.getElementById('toggle-theme').onclick = () => {
          const next = document.documentElement.dataset.theme === 'light' ? 'dark' : 'light';
          document.documentElement.dataset.theme = next;
          try { localStorage.setItem('lyn_studio_theme', next); } catch {}
          syncThemeBtn();
        };
        syncThemeBtn();

        const setSidebar = html => { document.getElementById('sidebar').innerHTML = html; };
        const setMain = html => { document.getElementById('studio-main').innerHTML = html; };

        async function refreshChrome() {
          try {
            const ov = await api('overview');
            document.getElementById('tb-ruby').textContent = `Ruby ${ov.rubyVersion} · lyn-ruby`;
            document.getElementById('tb-live').textContent = `Live: ${ov.liveChannelsCount} ch · #${ov.liveCursor}`;
          } catch (_) {}
        }

        async function loadTab(tab, sub = null) {
          refreshChrome();
          if (tab === 'overview') return renderOverview(sub || 'summary');
          if (tab === 'routes') return renderRoutes(sub || 'pages');
          if (tab === 'graph') return renderGraph();
          if (tab === 'live') return renderLive(sub || 'channels');
          if (tab === 'queue') return renderQueue(sub || 'all');
          if (tab === 'database') return renderDatabase(sub);
          if (tab === 'profiler') return renderProfiler(sub || 'all');
          if (tab === 'diagnostics') return renderDiagnostics(sub || 'check');
        }

        // --- Environment: a secret arrives with its middle hidden; its full value is fetched only for Unmask or Copy ---
        let envShown = [];
        function envRowsFrom(env) {
          envShown = Array.isArray(env)
            ? env.map(e => ({ key: e.key, value: e.value, masked: !!e.masked, fromFile: !!e.fromFile, full: e.masked ? null : e.value, open: false }))
            : Object.entries(env || {}).map(([key, value]) => ({ key, value, masked: false, fromFile: false, full: value, open: false }));
          return envShown;
        }
        async function envFull(e) {
          if (e.full !== null) return e.full;
          const res = await api('env/reveal', { method: 'POST', body: JSON.stringify({ key: e.key }) });
          if (typeof res.value !== 'string') throw new Error(res.error || 'Could not read the value');
          e.full = res.value;
          return e.full;
        }
        window.toggleEnv = async (i) => {
          const e = envShown[i];
          const val = document.getElementById('env-val-' + i);
          const eye = document.getElementById('env-eye-' + i);
          if (!e || !val || !eye) return;
          try {
            e.open = !e.open;
            val.textContent = e.open ? await envFull(e) : e.value;
            eye.textContent = e.open ? 'Mask' : 'Unmask';
          } catch (err) {
            e.open = false;
            eye.textContent = 'Unmask';
            val.textContent = e.value + ' (' + err.message + ')';
          }
        };
        function copyText(text) {
          if (navigator.clipboard && window.isSecureContext) return navigator.clipboard.writeText(text);
          const area = document.createElement('textarea');
          area.value = text;
          area.setAttribute('readonly', '');
          area.style.position = 'fixed';
          area.style.opacity = '0';
          document.body.appendChild(area);
          area.select();
          const ok = document.execCommand('copy');
          area.remove();
          return ok ? Promise.resolve() : Promise.reject(new Error('Copy is blocked by the browser'));
        }
        window.copyEnv = async (i) => {
          const e = envShown[i];
          const btn = document.getElementById('env-copy-' + i);
          if (!e || !btn) return;
          try {
            await copyText(await envFull(e));
            btn.textContent = 'Copied';
          } catch (err) {
            btn.textContent = 'Copy failed';
            btn.title = err.message;
          }
          setTimeout(() => { btn.textContent = 'Copy'; }, 1500);
        };
        // A masked value set only in the process environment is never sent to the page: it has no Unmask or Copy
        function envActions(e, i) {
          if (e.masked && !e.fromFile) return '<span class="muted" title="Set in the process environment, not a .env file">process env</span>';
          return (e.masked ? `<button class="btn sec sm" id="env-eye-${i}" onclick="toggleEnv(${i})">Unmask</button> ` : '')
            + `<button class="btn sec sm" id="env-copy-${i}" onclick="copyEnv(${i})">Copy</button>`;
        }

        // --- 1. OVERVIEW ---
        async function renderOverview(sub) {
          activeSub = sub;
          const d = await api('overview');
          const envEntries = envRowsFrom(d.env);
          setSidebar(`
            <div class="side-group">Overview</div>
            <button class="nav ${sub === 'summary' ? 'active' : ''}" onclick="renderOverview('summary')"><span>Health &amp; Summary</span></button>
            <button class="nav ${sub === 'env' ? 'active' : ''}" onclick="renderOverview('env')"><span>Environment</span><span class="nav-count">${envEntries.length}</span></button>
            <div class="side-group">Quick Jump</div>
            <button class="nav" onclick="switchTab('routes','pages')"><span>Pages</span><span class="nav-count">${d.pagesCount}</span></button>
            <button class="nav" onclick="switchTab('routes','endpoints')"><span>JSON Endpoints</span><span class="nav-count">${d.endpointsCount}</span></button>
            <button class="nav" onclick="switchTab('routes','rpc')"><span>RPC Playground</span><span class="nav-count">${d.serverFunctionsCount}</span></button>
            <button class="nav" onclick="switchTab('live','channels')"><span>Live Hub</span><span class="nav-count">${d.liveChannelsCount}</span></button>
          `);

          if (sub === 'env') {
            setMain(`
              <h1>Environment Variables (the middle of secrets is hidden) <button class="btn sec" onclick="renderOverview('env')">Refresh</button></h1>
              <div class="card">
                <div class="card-head"><span>.env files &amp; Runtime ENV</span><span>${envEntries.length} entries</span></div>
                <table>
                  <thead><tr><th>Key</th><th>Value</th><th></th></tr></thead>
                  <tbody>${envEntries.map((e, i) => `<tr>
                    <td><code>${esc(e.key)}</code></td>
                    <td><code id="env-val-${i}" class="env-val">${esc(e.value)}</code></td>
                    <td class="env-actions">${envActions(e, i)}</td></tr>`).join('') || '<tr><td colspan="3" class="muted">No .env values loaded with Lyn::Env.load, and no LYN_ / RAILS_ / RACK_ environment variables set.</td></tr>'}</tbody>
                </table>
              </div>
            `);
            return;
          }

          setMain(`
            <h1>Project Overview <span class="badge b-attr">lyn-ruby v${esc(d.version)}</span></h1>
            <div class="grid">
              <div class="stat"><div class="label">Ruby Runtime</div><div class="val">${esc(d.rubyVersion)}</div></div>
              <div class="stat"><div class="label">.lynr Files</div><div class="val">${d.filesCount}</div></div>
              <div class="stat"><div class="label">Components (Static / Int.)</div><div class="val">${d.staticComponentsCount} / ${d.interactiveComponentsCount}</div></div>
              <div class="stat"><div class="label">Pages / Endpoints</div><div class="val">${d.pagesCount} / ${d.endpointsCount}</div></div>
              <div class="stat"><div class="label">Server Functions (RPC)</div><div class="val">${d.serverFunctionsCount}</div></div>
              <div class="stat"><div class="label">Live Channels</div><div class="val">${d.liveChannelsCount}</div></div>
            </div>
            <div class="card">
              <div class="card-head"><span>Runtime Configuration</span><span class="badge ${d.hotReload ? 'b-get' : 'b-warn'}">Hot Reload: ${d.hotReload ? 'ON' : 'OFF'}</span></div>
              <table>
                <tr><th style="width:200px">Project Root</th><td><code>${esc(d.root)}</code></td></tr>
                <tr><th>Navigation Mode</th><td><span class="badge b-post">${esc(d.navigation)}</span></td></tr>
                <tr><th>Server RPC Endpoint</th><td><code>POST ${esc(d.rpcPath)}</code></td></tr>
                <tr><th>Realtime Live Endpoint</th><td><code>GET ${esc(d.livePath)}?stream=1</code></td></tr>
              </table>
            </div>
          `);
        }

        // --- 2. ROUTES & RPC ---
        async function renderRoutes(sub) {
          activeSub = sub;
          const d = await api('routes');
          setSidebar(`
            <div class="side-group">Routes &amp; RPC</div>
            <button class="nav ${sub === 'pages' ? 'active' : ''}" onclick="renderRoutes('pages')"><span>Pages</span><span class="nav-count">${d.pages.length}</span></button>
            <button class="nav ${sub === 'endpoints' ? 'active' : ''}" onclick="renderRoutes('endpoints')"><span>JSON Endpoints</span><span class="nav-count">${d.endpoints.length}</span></button>
            <button class="nav ${sub === 'rpc' ? 'active' : ''}" onclick="renderRoutes('rpc')"><span>RPC Playground</span><span class="nav-count">${d.rpcs.length}</span></button>
          `);

          if (sub === 'rpc') {
            const opts = d.rpcs.map(r => `<option value="${esc(r.name)}">${esc(r.name)}(${esc(r.params.map(p => p.name).join(', '))})</option>`).join('');
            setMain(`
              <h1>RPC Playground</h1>
              <div class="card">
                <div class="card-head"><span>Invoke Ruby Server Function</span><code>POST ${esc(RPC_URL)}</code></div>
                <div class="pad">
                  <div class="row" style="margin-bottom:10px">
                    <select id="rpc-fn" style="flex:1;min-width:240px">${opts || '<option value="">No RPCs registered</option>'}</select>
                    <button class="btn" id="rpc-run">Run RPC</button>
                  </div>
                  <label class="muted" style="display:block;margin-bottom:4px;font-size:12px">Arguments (JSON array)</label>
                  <textarea id="rpc-args">[]</textarea>
                  <pre id="rpc-out" style="margin-top:12px">Select a server function and click Run RPC.</pre>
                </div>
              </div>
              <div class="card">
                <div class="card-head"><span>Registered Server Functions</span><span>${d.rpcs.length}</span></div>
                <table>
                  <thead><tr><th>Function</th><th>Parameters</th><th>Guards</th><th>Source</th></tr></thead>
                  <tbody>${d.rpcs.map(r => `<tr>
                    <td><code>${esc(r.name)}()</code></td>
                    <td><code>${esc(r.params.map(p => p.name).join(', ') || '—')}</code></td>
                    <td>${r.auth ? `<span class="badge b-warn">auth: ${esc(r.auth)}</span> ` : ''}${r.rateLimit ? `<span class="badge b-attr">${esc(r.rateLimit)}</span>` : (!r.auth ? '<span class="muted">public</span>' : '')}</td>
                    <td><code>${esc(r.file)}:${r.line}</code></td>
                  </tr>`).join('') || '<tr><td colspan="4" class="muted">No server functions registered.</td></tr>'}</tbody>
                </table>
              </div>
            `);
            document.getElementById('rpc-run').onclick = async () => {
              const fn = document.getElementById('rpc-fn').value;
              const out = document.getElementById('rpc-out');
              if (!fn) return;
              let args;
              try { args = JSON.parse(document.getElementById('rpc-args').value || '[]'); }
              catch (err) { out.textContent = 'Invalid JSON args: ' + err.message; return; }
              const t0 = performance.now();
              const res = await fetch(RPC_URL, {
                method: 'POST',
                headers: { 'Content-Type': 'application/json', 'X-Lyn-Rpc': '1' },
                body: JSON.stringify({ fn, args })
              });
              const ms = (performance.now() - t0).toFixed(1);
              const text = await res.text();
              try { out.textContent = `HTTP ${res.status} (${ms} ms)\\n` + JSON.stringify(JSON.parse(text), null, 2); }
              catch { out.textContent = `HTTP ${res.status} (${ms} ms)\\n` + text; }
            };
            return;
          }

          if (sub === 'endpoints') {
            setMain(`
              <h1>JSON &amp; Multipart Endpoints</h1>
              <div class="card">
                <div class="card-head"><span>Registered Endpoints</span><span>${d.endpoints.length}</span></div>
                <table>
                  <thead><tr><th>Methods</th><th>Path</th><th>Handler</th><th>Auth</th><th>Source</th></tr></thead>
                  <tbody>${d.endpoints.map(e => `<tr>
                    <td>${e.methods.map(m => `<span class="badge ${m === 'GET' ? 'b-get' : 'b-post'}">${esc(m)}</span>`).join(' ')}</td>
                    <td><code>${esc(e.pattern)}</code></td>
                    <td><code>${esc(e.fn)}()</code></td>
                    <td>${e.auth ? `<span class="badge b-warn">${esc(e.auth)}</span>` : '<span class="badge b-get">public</span>'}</td>
                    <td><code>${esc(e.file)}:${e.line}</code></td>
                  </tr>`).join('') || '<tr><td colspan="5" class="muted">No endpoints defined.</td></tr>'}</tbody>
                </table>
              </div>
            `);
            return;
          }

          setMain(`
            <h1>.lynr Pages</h1>
            <div class="card">
              <div class="card-head"><span>File-Based &amp; Route Pages</span><span>${d.pages.length}</span></div>
              <table>
                <thead><tr><th>Path</th><th>Component</th><th>JS Footprint</th><th>Source</th></tr></thead>
                <tbody>${d.pages.map(p => `<tr>
                  <td><a href="${esc(p.pattern)}"><code>GET ${esc(p.pattern)}</code></a></td>
                  <td><code>&lt;${esc(p.component)} /&gt;</code></td>
                  <td><span class="badge ${p.interactive ? 'b-post' : 'b-get'}">${p.interactive ? 'Interactive Island' : 'Static (0 B JS)'}</span></td>
                  <td><code>${esc(p.file)}:${p.line}</code></td>
                </tr>`).join('') || '<tr><td colspan="4" class="muted">No pages discovered.</td></tr>'}</tbody>
              </table>
            </div>
          `);
        }

        // --- COMPONENT GRAPH (the same view in every Lyn port: studio-graph.js) ---
        async function renderGraph() {
          setSidebar(`<div class="side-group">Components</div><div class="pad muted" style="padding:8px 10px;font-size:12px">Props, what renders what, and who reads or writes each context. Click a box to see its details; scroll to zoom, drag to move.</div>`);
          setMain('<h1>Component graph <button class="btn sec" onclick="renderGraph()">Refresh</button></h1><div id="lyn-graph"><p class="muted">Reading the project…</p></div>');
          let data;
          try { data = await api('graph'); } catch (err) { data = { error: String(err) }; }
          const box = document.getElementById('lyn-graph');
          if (!box) return;
          if (data.error) { box.innerHTML = `<div class="card pad"><span class="badge b-err">Error</span> ${esc(data.error)}</div>`; return; }
          LynGraph.mount(box, data);
        }

        // --- 3. LIVE HUB ---
        async function renderLive(sub) {
          activeSub = sub;
          const d = await api('live');
          setSidebar(`
            <div class="side-group">Realtime Live Hub</div>
            <button class="nav ${sub === 'channels' ? 'active' : ''}" onclick="renderLive('channels')"><span>Channels &amp; Broadcast</span><span class="nav-count">${d.channels.length}</span></button>
            <button class="nav ${sub === 'events' ? 'active' : ''}" onclick="renderLive('events')"><span>Recent Events</span><span class="nav-count">${d.events.length}</span></button>
          `);

          setMain(`
            <h1>Realtime Live Hub <span class="badge b-attr">Cursor #${d.cursor}</span></h1>
            <div class="card">
              <div class="card-head"><span>Broadcast Test Notification</span><span>SSE &amp; Poll</span></div>
              <div class="pad">
                <div class="row">
                  <input id="live-ch" value="${esc(d.channels[0] || 'tasks')}" placeholder="channel" />
                  <input id="live-pl" value='{"ping":true}' placeholder="JSON payload" style="flex:1;min-width:220px" />
                  <button class="btn" id="live-send">Notify Channel</button>
                </div>
                <p class="muted" style="margin:10px 0 0">Authorized channels: ${d.channels.map(c => `<span class="badge b-attr">${esc(c)}</span>`).join(' ') || '<em>none registered</em>'}</p>
              </div>
            </div>
            <div class="card">
              <div class="card-head"><span>Recent Events</span><span>${d.events.length}</span></div>
              <table>
                <thead><tr><th>ID</th><th>Channel</th><th>Payload</th></tr></thead>
                <tbody>${d.events.map(e => `<tr><td><code>#${e.id}</code></td><td><code>${esc(e.channel)}</code></td><td><code>${esc(JSON.stringify(e.payload))}</code></td></tr>`).join('') || '<tr><td colspan="3" class="muted">No live events published yet.</td></tr>'}</tbody>
              </table>
            </div>
          `);
          document.getElementById('live-send').onclick = async () => {
            const channel = document.getElementById('live-ch').value;
            let payload = null;
            try { payload = JSON.parse(document.getElementById('live-pl').value || 'null'); } catch {}
            await api('live/notify', { method: 'POST', body: JSON.stringify({ channel, payload }) });
            renderLive(sub);
          };
        }

        // --- 3b. QUEUE & JOBS ---
        async function renderQueue(sub) {
          activeSub = sub;
          const d = await api('queue');
          const jobs = d.recent || [];
          const filtered = sub === 'failed' ? jobs.filter(j => j.status === 'failed') : jobs;
          setSidebar(`
            <div class="side-group">Durable Job Queue</div>
            <button class="nav ${sub === 'all' ? 'active' : ''}" onclick="renderQueue('all')"><span>Recent Jobs</span><span class="nav-count">${jobs.length}</span></button>
            <button class="nav ${sub === 'failed' ? 'active' : ''}" onclick="renderQueue('failed')"><span>Failed</span><span class="nav-count">${d.failed || 0}</span></button>
          `);
          setMain(`
            <h1>Durable Job Queue</h1>
            <div class="grid">
              <div class="stat"><div class="label">Queued</div><div class="val">${d.queued || 0}</div></div>
              <div class="stat"><div class="label">Running</div><div class="val">${d.running || 0}</div></div>
              <div class="stat"><div class="label">Completed</div><div class="val">${d.completed || 0}</div></div>
              <div class="stat"><div class="label">Failed</div><div class="val">${d.failed || 0}</div></div>
            </div>
            <div class="card">
              <div class="card-head"><span>Jobs &amp; Live Progress</span><span>${filtered.length}</span></div>
              <table>
                <thead><tr><th>ID</th><th>Job</th><th>Status</th><th>Progress</th><th>Message</th></tr></thead>
                <tbody>${filtered.map(j => `<tr>
                  <td><code>${esc(j.id)}</code></td>
                  <td><code>${esc(j.name)}</code></td>
                  <td><span class="badge ${j.status === 'completed' ? 'b-get' : j.status === 'failed' ? 'b-err' : 'b-post'}">${esc(j.status)}</span></td>
                  <td><code>${j.percent || 0}%</code></td>
                  <td>${esc(j.message || j.error || '—')}</td>
                </tr>`).join('') || '<tr><td colspan="5" class="muted">No background jobs dispatched yet.</td></tr>'}</tbody>
              </table>
            </div>
          `);
        }

        // --- 3b. DATABASE ---
        // sub: null (tables and migrations), or { connection, table, page }
        async function renderDatabase(sub) {
          activeSub = sub;
          const d = await api('database');
          const all = d.connections.flatMap(c => c.tables.map(t => ({ ...t, connection: c.name })));
          const pending = d.migrations.filter(m => !m.ranAt);
          setSidebar(`
            <div class="side-group">Database</div>
            <button class="nav ${sub ? '' : 'active'}" data-db="-1"><span>Tables &amp; Migrations</span><span class="nav-count">${pending.length ? pending.length + ' pending' : all.length}</span></button>
            ${d.connections.map(c => `<div class="side-group">${esc(c.name)} (${esc(c.dialect || 'not available')})</div>` +
              all.map((t, i) => t.connection !== c.name ? '' : `<button class="nav ${sub && sub.table === t.name && sub.connection === c.name ? 'active' : ''}" data-db="${i}"><span>${esc(t.name)}</span><span class="nav-count">${t.rows}</span></button>`).join('')).join('')}
          `);
          document.querySelectorAll('[data-db]').forEach(b => {
            const t = all[Number(b.dataset.db)];
            b.onclick = () => renderDatabase(t ? { connection: t.connection, table: t.name, page: 1 } : null);
          });
          if (sub) {
            const r = await api(`database/table?connection=${encodeURIComponent(sub.connection)}&table=${encodeURIComponent(sub.table)}&page=${sub.page}`);
            if (!r.ok) return setMain(`<h1>${esc(sub.table)}</h1><p class="muted">${esc(r.error)}</p>`);
            setMain(`
              <h1>${esc(sub.table)}</h1>
              <div class="card" style="overflow-x:auto">
                <div class="card-head"><span>Page ${r.page} of ${r.pages}</span>
                  <span><button class="btn sec" id="db-prev" ${r.page <= 1 ? 'disabled' : ''}>Previous</button> <button class="btn sec" id="db-next" ${r.page >= r.pages ? 'disabled' : ''}>Next</button></span></div>
                <table>
                  <thead><tr>${r.columns.map(c => `<th>${esc(c)}</th>`).join('')}</tr></thead>
                  <tbody>${r.rows.map(row => `<tr>${row.map(v => `<td>${v === null ? '<span class="muted">null</span>' : esc(v)}</td>`).join('')}</tr>`).join('') || `<tr><td colspan="${r.columns.length}" class="muted">No rows.</td></tr>`}</tbody>
                </table>
              </div>
            `);
            document.getElementById('db-prev').onclick = () => renderDatabase({ ...sub, page: r.page - 1 });
            document.getElementById('db-next').onclick = () => renderDatabase({ ...sub, page: r.page + 1 });
            return;
          }
          setMain(`
            <h1>Database ${pending.length ? `<button class="btn" id="db-migrate">Run ${pending.length} pending</button>` : ''}</h1>
            <p class="muted" id="db-note">${esc(d.error || '')}</p>
            <div class="card">
              <div class="card-head"><span>Tables</span><span>${all.length}</span></div>
              <table>
                <thead><tr><th>Table</th><th>Connection</th><th>Rows</th><th>Columns</th></tr></thead>
                <tbody>${all.map(t => `<tr><td><code>${esc(t.name)}</code></td><td>${esc(t.connection)}</td><td>${t.rows}</td><td><code>${t.columns.map(esc).join(', ')}</code></td></tr>`).join('') || '<tr><td colspan="4" class="muted">No tables: connect a database in bootstrap.rb with Lyn::Db.connect.</td></tr>'}</tbody>
              </table>
              ${d.connections.filter(c => c.error).map(c => `<p class="muted">${esc(c.name)}: ${esc(c.error)}</p>`).join('')}
            </div>
            <div class="card">
              <div class="card-head"><span>Migrations</span><span>${d.migrations.length}</span></div>
              <table>
                <thead><tr><th>Migration</th><th>Status</th><th>Batch</th><th>Ran at</th></tr></thead>
                <tbody>${d.migrations.map(m => `<tr><td><code>${esc(m.name)}</code></td><td><span class="badge ${m.ranAt ? 'b-get' : 'b-warn'}">${m.ranAt ? 'ran' : 'pending'}</span></td><td>${m.batch ?? ''}</td><td>${esc(m.ranAt || '')}</td></tr>`).join('') || '<tr><td colspan="4" class="muted">No migrations: lynr make:migration create_posts</td></tr>'}</tbody>
              </table>
            </div>
          `);
          const run = document.getElementById('db-migrate');
          if (run) run.onclick = async () => {
            const r = await api('database/migrate', { method: 'POST', body: '{}' });
            await renderDatabase(null);
            document.getElementById('db-note').textContent = r.ok ? `Ran ${r.ran.join(', ')}` : r.error;
          };
        }

        // --- 4. PROFILER ---
        async function renderProfiler(sub) {
          activeSub = sub;
          const d = await api('profiler');
          const entries = d.entries || [];
          const filtered = sub === 'errors' ? entries.filter(e => e.status >= 400) : entries;
          setSidebar(`
            <div class="side-group">Request Profiler</div>
            <button class="nav ${sub === 'all' ? 'active' : ''}" onclick="renderProfiler('all')"><span>All Requests</span><span class="nav-count">${entries.length}</span></button>
            <button class="nav ${sub === 'errors' ? 'active' : ''}" onclick="renderProfiler('errors')"><span>Errors (4xx/5xx)</span><span class="nav-count">${entries.filter(e => e.status >= 400).length}</span></button>
          `);
          setMain(`
            <h1>Request Profiler <button class="btn sec" id="prof-clear">Clear Log</button></h1>
            <div class="card">
              <div class="card-head"><span>Recent HTTP &amp; RPC Requests</span><span>${filtered.length}</span></div>
              <table>
                <thead><tr><th>Time</th><th>Method</th><th>Path</th><th>Status</th><th>Duration</th></tr></thead>
                <tbody>${filtered.map(e => `<tr>
                  <td><code>${esc(e.time)}</code></td>
                  <td><span class="badge ${e.method === 'GET' ? 'b-get' : 'b-post'}">${esc(e.method)}</span></td>
                  <td><code>${esc(e.path)}</code></td>
                  <td><span class="badge ${e.status < 300 ? 'b-get' : e.status < 400 ? 'b-post' : 'b-err'}">${e.status}</span></td>
                  <td><code>${e.durationMs} ms</code></td>
                </tr>`).join('') || '<tr><td colspan="5" class="muted">No matching requests recorded yet.</td></tr>'}</tbody>
              </table>
            </div>
          `);
          document.getElementById('prof-clear').onclick = async () => {
            await api('profiler/clear', { method: 'POST' });
            renderProfiler(sub);
          };
        }

        // --- 5. DIAGNOSTICS ---
        async function renderDiagnostics(sub) {
          activeSub = sub;
          const d = await api('diagnostics');
          setSidebar(`
            <div class="side-group">Diagnostics &amp; Bundles</div>
            <button class="nav ${sub === 'check' ? 'active' : ''}" onclick="renderDiagnostics('check')"><span>lynr check</span><span class="nav-count">${d.errors.length}</span></button>
            <button class="nav ${sub === 'files' ? 'active' : ''}" onclick="renderDiagnostics('files')"><span>Compiled .lynr Files</span><span class="nav-count">${d.files.length}</span></button>
          `);

          setMain(`
            <h1>Compiler Diagnostics <span class="badge ${d.ok ? 'b-get' : 'b-err'}">${d.ok ? '0 PROBLEMS' : d.errors.length + ' ERROR(S)'}</span></h1>
            <div class="card">
              <div class="card-head"><span>Prism &amp; JSX Check</span><span>${d.ok ? 'PASS' : 'FAIL'}</span></div>
              <div class="pad">
                ${d.errors.length ? `<pre>${esc(d.errors.map(e => `${e.file}:${e.line}:${e.col}: ${e.message}`).join('\\n'))}</pre>` : '<span class="badge b-get">OK</span> All .lynr templates compiled cleanly via Ruby Prism.'}
              </div>
            </div>
            <div class="card">
              <div class="card-head"><span>Compiled .lynr Files &amp; Tree-Shaken JS</span><span>${d.files.length} files</span></div>
              <table>
                <thead><tr><th>File</th><th>Components</th><th>Emitted JS</th><th>Modules</th><th>rb Helpers</th></tr></thead>
                <tbody>${d.files.map(f => `<tr>
                  <td><code>${esc(f.file)}</code></td>
                  <td>${f.components.map(c => `<span class="badge ${c.interactive ? 'b-post' : 'b-get'}">${esc(c.name)}</span>`).join(' ') || '<span class="muted">endpoints/helpers</span>'}</td>
                  <td><code>${f.jsBytes} B</code></td>
                  <td>${f.modules.map(m => `<span class="badge b-attr">${esc(m)}</span>`).join('') || '<span class="muted">—</span>'}</td>
                  <td>${f.rbHelpers.map(h => `<code>${esc(h)}</code>`).join(' ') || '<span class="muted">—</span>'}</td>
                </tr>`).join('')}</tbody>
              </table>
            </div>
          `);
        }

        loadTab('overview', 'summary');
        </script>
        </body>
        </html>
      HTML
    end
  end

  class RequestProfiler
    MAX_ENTRIES = 100

    def initialize
      @entries = []
      @mutex = Mutex.new
    end

    def record(method:, path:, status:, duration_ms:)
      @mutex.synchronize do
        @entries.unshift(
          "time" => Time.now.strftime("%H:%M:%S"),
          "method" => method.to_s,
          "path" => path.to_s,
          "status" => status.to_i,
          "durationMs" => duration_ms.round(2)
        )
        @entries.pop while @entries.length > MAX_ENTRIES
      end
    end

    def entries
      @mutex.synchronize { @entries.dup }
    end

    def clear!
      @mutex.synchronize { @entries.clear }
    end
  end
end
