# frozen_string_literal: true

require "json"
require_relative "version"
require_relative "http/response"
require_relative "runtime/live_hub"

module Lyn
  # Built-in Developer Management UI at `/_lyn/studio` (auto-enabled in dev / `lynr serve`).
  # Zero external dependencies — Overview, Routes & Endpoints, RPC Playground, Live Hub Monitor,
  # Component/Compiler Diagnostics, and live Request Profiler.
  class Studio
    def initialize(project, profiler)
      @project = project
      @profiler = profiler
    end

    def handle(req)
      base = @project.config.studio_path.chomp("/")
      sub = req.path.delete_prefix(base)
      sub = "/" if sub.empty?

      case [req.method, sub]
      when ["GET", "/"]
        Http::Response.html(render_html(base), headers: { "cache-control" => "no-store" })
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
      else
        Http::Response.json({ "ok" => false, "error" => "Studio endpoint not found" }, status: 404)
      end
    end

    private

    def overview_payload
      comps = @project.components.values
      interactive = comps.count { |c| c[:def].is_interactive }
      {
        "framework" => "lyn-rails",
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
        "liveCursor" => Runtime::LiveHub.cursor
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

    def rel_path(file)
      root = @project.config.root.chomp(File::SEPARATOR) + File::SEPARATOR
      file.to_s.start_with?(root) ? file.to_s.delete_prefix(root) : file.to_s
    end

    def render_html(base)
      rpc_path = @project.config.rpc_path
      <<~HTML
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>Lyn Studio (Ruby) — Developer Management UI</title>
        <style>
          :root{--bg:#141720;--panel:#1c202d;--panel2:#24293a;--code:#10131b;--border:#30374d;--text:#eef1f8;--muted:#9aa3b8;--ruby:#e11d48;--ruby-soft:rgba(225,29,72,.18);--ok:#34d399;--warn:#f59e0b;--err:#fb7185;--info:#60a5fa}
          *{box-sizing:border-box}
          body{margin:0;background:var(--bg);color:var(--text);font:14px/1.5 ui-sans-serif,system-ui,-apple-system,sans-serif;min-height:100vh;display:flex;flex-direction:column}
          .topbar{position:sticky;top:0;z-index:20;height:52px;background:#10131b;border-bottom:3px solid var(--ruby);padding:0 18px;display:flex;align-items:center;justify-content:space-between;gap:14px}
          .brand{display:flex;align-items:center;gap:10px;font-weight:800;font-size:15px}
          .pill{background:var(--ruby);color:#fff;padding:2px 8px;border-radius:999px;font:700 11px/1.3 ui-monospace,monospace}
          .tabs{display:flex;gap:4px;overflow-x:auto}
          .tab{background:none;border:1px solid transparent;color:var(--muted);padding:7px 12px;border-radius:6px;font:600 13px/1 inherit;cursor:pointer;white-space:nowrap}
          .tab:hover{color:#fff;background:var(--panel2)}
          .tab.active{background:var(--ruby-soft);border-color:var(--ruby);color:#fff}
          .back-link{color:#fda4af;text-decoration:none;font-weight:600;font-size:13px}
          main{max-width:1180px;width:100%;margin:22px auto;padding:0 18px 48px;flex:1}
          .grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(175px,1fr));gap:12px;margin-bottom:20px}
          .stat{background:var(--panel);border:1px solid var(--border);border-top:3px solid var(--ruby);border-radius:8px;padding:14px}
          .stat .k{font-size:11px;text-transform:uppercase;letter-spacing:.05em;color:var(--muted)}
          .stat .v{font-size:24px;font-weight:800;margin-top:4px}
          .card{background:var(--panel);border:1px solid var(--border);border-radius:8px;padding:16px 18px;margin-bottom:16px}
          .card h2{margin:0 0 12px;font-size:16px;display:flex;align-items:center;justify-content:space-between;gap:10px}
          table{width:100%;border-collapse:collapse;font-size:13px}
          th,td{padding:8px 10px;border-bottom:1px solid var(--border);text-align:left;vertical-align:top}
          th{color:var(--muted);font-size:11px;text-transform:uppercase;letter-spacing:.05em}
          code,pre{font-family:ui-monospace,SFMono-Regular,Menlo,monospace}
          code{background:var(--code);border:1px solid var(--border);padding:1px 5px;border-radius:4px;font-size:12px}
          pre{background:var(--code);border:1px solid var(--border);padding:12px;border-radius:6px;overflow:auto;font-size:12px;margin:10px 0 0;max-height:360px}
          .badge{display:inline-block;padding:2px 7px;border-radius:4px;font:700 11px ui-monospace,monospace}
          .b-ok{background:rgba(52,211,153,.16);color:var(--ok)}
          .b-warn{background:rgba(245,158,11,.16);color:var(--warn)}
          .b-err{background:rgba(251,113,133,.16);color:var(--err)}
          .b-info{background:rgba(96,165,250,.16);color:var(--info)}
          .row{display:flex;gap:8px;flex-wrap:wrap;align-items:center}
          input,select,textarea{background:var(--code);border:1px solid var(--border);color:var(--text);padding:8px 10px;border-radius:6px;font:13px ui-monospace,monospace}
          textarea{width:100%;min-height:84px}
          button.btn{background:var(--ruby);color:#fff;border:none;padding:8px 14px;border-radius:6px;font:600 13px/1 inherit;cursor:pointer}
          button.btn.sec{background:var(--panel2);border:1px solid var(--border);color:var(--text)}
          a{color:#93c5fd;text-decoration:none}
          a:hover{text-decoration:underline}
          .hidden{display:none}
        </style>
        </head>
        <body>
        <header class="topbar">
          <div class="brand">
            <span class="pill">lyn-rails</span>
            <span>Lyn Studio</span>
          </div>
          <nav class="tabs" id="tabs">
            <button class="tab active" data-tab="overview">Overview</button>
            <button class="tab" data-tab="routes">Routes &amp; RPC</button>
            <button class="tab" data-tab="live">Live Hub</button>
            <button class="tab" data-tab="diagnostics">Components &amp; Check</button>
            <button class="tab" data-tab="profiler">Request Profiler</button>
          </nav>
          <a class="back-link" href="/">← Back to App</a>
        </header>

        <main>
          <section id="tab-overview"></section>
          <section id="tab-routes" class="hidden"></section>
          <section id="tab-live" class="hidden"></section>
          <section id="tab-diagnostics" class="hidden"></section>
          <section id="tab-profiler" class="hidden"></section>
        </main>

        <script>
        const BASE = #{JSON.generate(base)};
        const RPC_URL = #{JSON.generate(rpc_path)};
        let activeTab = 'overview';
        let routesCache = null;

        const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
        const getJson = (u) => fetch(BASE + u).then((r) => r.json());

        document.getElementById('tabs').addEventListener('click', (e) => {
          const btn = e.target.closest('.tab');
          if (!btn) return;
          activeTab = btn.dataset.tab;
          document.querySelectorAll('.tab').forEach((b) => b.classList.toggle('active', b === btn));
          document.querySelectorAll('main > section').forEach((s) => s.classList.toggle('hidden', s.id !== 'tab-' + activeTab));
          loadActive();
        });

        async function loadOverview() {
          const d = await getJson('/api/overview');
          document.getElementById('tab-overview').innerHTML = `
            <div class="grid">
              <div class="stat"><div class="k">Ruby Version</div><div class="v">${esc(d.rubyVersion)}</div></div>
              <div class="stat"><div class="k">lyn-rails</div><div class="v">v${esc(d.version)}</div></div>
              <div class="stat"><div class="k">Pages / Endpoints</div><div class="v">${d.pagesCount} / ${d.endpointsCount}</div></div>
              <div class="stat"><div class="k">Components (Static / Int.)</div><div class="v">${d.staticComponentsCount} / ${d.interactiveComponentsCount}</div></div>
              <div class="stat"><div class="k">Server RPCs</div><div class="v">${d.serverFunctionsCount}</div></div>
              <div class="stat"><div class="k">Live Channels / Cursor</div><div class="v">${d.liveChannelsCount} / #${d.liveCursor}</div></div>
            </div>
            <div class="card">
              <h2>Project Runtime</h2>
              <table>
                <tr><th>Root</th><td><code>${esc(d.root)}</code></td></tr>
                <tr><th>Navigation</th><td><span class="badge b-info">${esc(d.navigation)}</span></td></tr>
                <tr><th>Hot Reload</th><td><span class="badge ${d.hotReload ? 'b-ok' : 'b-warn'}">${d.hotReload ? 'ON' : 'OFF'}</span></td></tr>
                <tr><th>RPC Endpoint</th><td><code>POST ${esc(d.rpcPath)}</code></td></tr>
                <tr><th>Live SSE / Poll</th><td><code>GET ${esc(d.livePath)}?stream=1</code></td></tr>
              </table>
            </div>`;
        }

        async function loadRoutes() {
          const d = await getJson('/api/routes');
          routesCache = d;
          const rpcOpts = d.rpcs.map((r) => `<option value="${esc(r.name)}">${esc(r.name)}(${esc(r.params.map((p) => p.name).join(', '))})</option>`).join('');
          document.getElementById('tab-routes').innerHTML = `
            <div class="card">
              <h2>RPC Playground</h2>
              <div class="row" style="margin-bottom:8px">
                <select id="rpc-fn" style="flex:1;min-width:220px">${rpcOpts || '<option value="">No RPCs</option>'}</select>
                <button class="btn" id="rpc-run">Invoke RPC</button>
              </div>
              <textarea id="rpc-args" placeholder="JSON array of arguments, e.g. []">[]</textarea>
              <pre id="rpc-out">Select a server function and click Invoke RPC.</pre>
            </div>
            <div class="card">
              <h2>.lynr Pages (${d.pages.length})</h2>
              <table>
                <thead><tr><th>Path</th><th>Component</th><th>Mode</th><th>Source</th></tr></thead>
                <tbody>
                  ${d.pages.map((p) => `<tr><td><a href="${esc(p.pattern)}"><code>GET ${esc(p.pattern)}</code></a></td><td><code>${esc(p.component)}</code></td><td><span class="badge ${p.interactive ? 'b-info' : 'b-ok'}">${p.interactive ? 'Interactive' : 'Static (0 JS)'}</span></td><td><code>${esc(p.file)}:${p.line}</code></td></tr>`).join('')}
                </tbody>
              </table>
            </div>
            <div class="card">
              <h2>JSON / Multipart Endpoints (${d.endpoints.length})</h2>
              <table>
                <thead><tr><th>Route</th><th>Function</th><th>Auth</th><th>Source</th></tr></thead>
                <tbody>
                  ${d.endpoints.map((e) => `<tr><td><code>${esc(e.methods.join('|'))} ${esc(e.pattern)}</code></td><td><code>${esc(e.fn)}()</code></td><td>${e.auth ? `<span class="badge b-warn">${esc(e.auth)}</span>` : '<span class="badge b-ok">public</span>'}</td><td><code>${esc(e.file)}:${e.line}</code></td></tr>`).join('')}
                </tbody>
              </table>
            </div>`;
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
        }

        async function loadLive() {
          const d = await getJson('/api/live');
          document.getElementById('tab-live').innerHTML = `
            <div class="card">
              <h2>Broadcast Live Event <span class="badge b-info">Cursor #${d.cursor}</span></h2>
              <div class="row">
                <input id="live-ch" value="${esc(d.channels[0] || 'tasks')}" placeholder="channel" />
                <input id="live-pl" value='{"ping":true}' placeholder='JSON payload' style="flex:1;min-width:200px" />
                <button class="btn" id="live-send">Notify Channel</button>
                <button class="btn sec" id="live-refresh">↻ Refresh</button>
              </div>
              <p style="color:var(--muted);margin:10px 0 0">Authorized channels: ${d.channels.map((c) => `<code>${esc(c)}</code>`).join(' ') || '<em>none registered</em>'}</p>
            </div>
            <div class="card">
              <h2>Recent Events (${d.events.length})</h2>
              <table>
                <thead><tr><th>ID</th><th>Channel</th><th>Payload</th></tr></thead>
                <tbody>
                  ${d.events.map((e) => `<tr><td>#${e.id}</td><td><code>${esc(e.channel)}</code></td><td><code>${esc(JSON.stringify(e.payload))}</code></td></tr>`).join('') || '<tr><td colspan="3" style="color:var(--muted)">No live events yet.</td></tr>'}
                </tbody>
              </table>
            </div>`;
          document.getElementById('live-refresh').onclick = loadLive;
          document.getElementById('live-send').onclick = async () => {
            const channel = document.getElementById('live-ch').value;
            let payload = null;
            try { payload = JSON.parse(document.getElementById('live-pl').value || 'null'); } catch {}
            await fetch(BASE + '/api/live/notify', {
              method: 'POST',
              headers: { 'Content-Type': 'application/json' },
              body: JSON.stringify({ channel, payload })
            });
            loadLive();
          };
        }

        async function loadDiagnostics() {
          const d = await getJson('/api/diagnostics');
          document.getElementById('tab-diagnostics').innerHTML = `
            <div class="card">
              <h2>Compiler Diagnostics <span class="badge ${d.ok ? 'b-ok' : 'b-err'}">${d.ok ? '0 PROBLEMS' : d.errors.length + ' ERROR(S)'}</span></h2>
              ${d.errors.length ? `<pre>${esc(d.errors.map((e) => `${e.file}:${e.line}:${e.col}: ${e.message}`).join('\\n'))}</pre>` : '<p style="color:var(--ok);margin:0">All .lynr files compiled cleanly via Ruby Prism.</p>'}
            </div>
            <div class="card">
              <h2>Compiled .lynr Files &amp; Tree-Shaking (${d.files.length})</h2>
              <table>
                <thead><tr><th>File</th><th>Components</th><th>JS Size</th><th>Modules</th><th>rb Helpers</th></tr></thead>
                <tbody>
                  ${d.files.map((f) => `<tr>
                    <td><code>${esc(f.file)}</code></td>
                    <td>${f.components.map((c) => `<span class="badge ${c.interactive ? 'b-info' : 'b-ok'}">${esc(c.name)}</span>`).join(' ') || '<span style="color:var(--muted)">endpoints/helpers</span>'}</td>
                    <td><code>${f.jsBytes} B</code></td>
                    <td>${f.modules.map((m) => `<code>${esc(m)}</code>`).join(' ') || '—'}</td>
                    <td>${f.rbHelpers.map((h) => `<code>${esc(h)}</code>`).join(' ') || '—'}</td>
                  </tr>`).join('')}
                </tbody>
              </table>
            </div>`;
        }

        async function loadProfiler() {
          const d = await getJson('/api/profiler');
          document.getElementById('tab-profiler').innerHTML = `
            <div class="card">
              <h2>Live Request Profiler (${d.entries.length})
                <span class="row">
                  <button class="btn sec" id="prof-refresh">↻ Refresh</button>
                  <button class="btn sec" id="prof-clear">Clear</button>
                </span>
              </h2>
              <table>
                <thead><tr><th>Time</th><th>Method</th><th>Path</th><th>Status</th><th>Duration</th></tr></thead>
                <tbody>
                  ${d.entries.map((e) => `<tr>
                    <td><code>${esc(e.time)}</code></td>
                    <td><code>${esc(e.method)}</code></td>
                    <td><code>${esc(e.path)}</code></td>
                    <td><span class="badge ${e.status < 300 ? 'b-ok' : e.status < 400 ? 'b-info' : 'b-err'}">${e.status}</span></td>
                    <td><code>${e.durationMs} ms</code></td>
                  </tr>`).join('') || '<tr><td colspan="5" style="color:var(--muted)">No requests recorded yet.</td></tr>'}
                </tbody>
              </table>
            </div>`;
          document.getElementById('prof-refresh').onclick = loadProfiler;
          document.getElementById('prof-clear').onclick = async () => {
            await fetch(BASE + '/api/profiler/clear', { method: 'POST' });
            loadProfiler();
          };
        }

        function loadActive() {
          if (activeTab === 'overview') loadOverview();
          else if (activeTab === 'routes') loadRoutes();
          else if (activeTab === 'live') loadLive();
          else if (activeTab === 'diagnostics') loadDiagnostics();
          else if (activeTab === 'profiler') loadProfiler();
        }
        loadActive();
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
