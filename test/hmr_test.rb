# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "net/http"
require "socket"
require "open3"
require "timeout"
require_relative "../lib/lyn_rails"

class HmrTest < Minitest::Test
  ENV_KEYS = %w[LYN_ENV APP_ENV RAILS_ENV RACK_ENV].freeze

  def setup
    @saved_env = ENV_KEYS.each_with_object({}) { |k, h| h[k] = ENV[k] }
    ENV_KEYS.each { |k| ENV.delete(k) }
    @dir = Dir.mktmpdir("lyn_hmr_test")
    FileUtils.mkdir_p(File.join(@dir, "ui/pages"))
    FileUtils.mkdir_p(File.join(@dir, "app"))
    FileUtils.mkdir_p(File.join(@dir, "lib"))
    FileUtils.mkdir_p(File.join(@dir, "public"))

    File.write(File.join(@dir, "lyn.json"), JSON.pretty_generate(
      sources: ["ui"],
      pages: "ui/pages",
      cache: ".lyn-cache",
      navigation: "spa",
      public: "public"
    ))

    File.write(File.join(@dir, "public/style.css"), "body { color: #111; }\n")
    File.write(File.join(@dir, "ui/badge.lynr"), <<~'LYNR')
      def Badge(text: "v1")
        return <span class="badge">{text}</span>
      end
    LYNR

    File.write(File.join(@dir, "ui/pages/index.lynr"), <<~'LYNR')
      def Index
        Page.title("HMR Home v1")
        Page.head('<link rel="stylesheet" href="/style.css">')
        count = state(1)
        return (
          <main>
            <h1>Hello v1</h1>
            <Badge text="badge-v1" />
            <p class="count">{count}</p>
            <button onClick={-> { count += 1 }}>+</button>
          </main>
        )
      end
    LYNR

    File.write(File.join(@dir, "ui/pages/about.lynr"), <<~'LYNR')
      def About
        Page.title("Static About")
        return <section><h1>Static Page</h1></section>
      end
    LYNR
  end

  def teardown
    @saved_env.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    Lyn.reset!
    FileUtils.rm_rf(@dir)
  end

  def build_app(hot: true, navigation: "spa")
    cfg = Lyn::Config.load_file(@dir)
    cfg.hot_reload = hot
    cfg.navigation = navigation
    cfg.error_logger = ->(_err, _req) {}
    Lyn::Http::App.new(Lyn::Project.new(cfg))
  end

  def req(method, path, headers: {}, remote: "127.0.0.1")
    hdrs = { "Host" => "127.0.0.1:8080" }.merge(headers)
    Lyn::Http::Request.build(method: method, path: path, headers: hdrs, remote_addr: remote)
  end

  # 1. Dev mode HTML markers & script ordering
  def test_dev_mode_emits_hmr_meta_runtime_attrs_nav_before_hmr_and_component_attr
    # Test with navigation: "ssr" (non-SPA) to prove nav.js is ALWAYS loaded before hmr.js when hot=true
    app = build_app(hot: true, navigation: "ssr")

    res = app.handle(req("GET", "/"))
    assert_equal 200, res.status
    html = res.body_string

    assert_includes html, '<meta name="lyn-hmr" content="/_lyn/hmr">'
    assert_includes html, '<script src="/_lyn/assets/lyn.js" data-lyn-runtime></script>'
    assert_includes html, '<script src="/_lyn/assets/nav.js" data-lyn-runtime></script>'
    assert_includes html, '<script src="/_lyn/assets/hmr.js" data-lyn-runtime></script>'
    assert_includes html, "<script data-lyn-components>"

    lyn_idx = html.index('/_lyn/assets/lyn.js" data-lyn-runtime')
    nav_idx = html.index('/_lyn/assets/nav.js" data-lyn-runtime')
    hmr_idx = html.index('/_lyn/assets/hmr.js" data-lyn-runtime')
    comp_idx = html.index("<script data-lyn-components>")
    assert_operator lyn_idx, :<, nav_idx, "lyn.js must load before nav.js"
    assert_operator nav_idx, :<, hmr_idx, "nav.js must load before hmr.js"
    assert_operator hmr_idx, :<, comp_idx, "runtime scripts must load before inline components"

    # Static page in dev mode still gets runtime + nav + hmr (so edits hot-swap), but NO inline component script
    about = app.handle(req("GET", "/about"))
    assert_equal 200, about.status
    about_html = about.body_string
    assert_includes about_html, '<meta name="lyn-hmr" content="/_lyn/hmr">'
    assert_includes about_html, '<script src="/_lyn/assets/nav.js" data-lyn-runtime></script>'
    assert_includes about_html, '<script src="/_lyn/assets/hmr.js" data-lyn-runtime></script>'
    refute_includes about_html, "<script data-lyn-components>"
  end

  # 2. Production mode / hot_reload: false omits HMR meta, hmr.js, and 404s /_lyn/hmr
  def test_prod_mode_and_no_hot_omit_hmr_keep_zero_js_static_and_404_endpoint
    # A. hot_reload: false + navigation: "ssr" -> 0 bytes JS on static page, no HMR on interactive page
    app_no_hot = build_app(hot: false, navigation: "ssr")

    home_html = app_no_hot.handle(req("GET", "/")).body_string
    refute_includes home_html, 'name="lyn-hmr"'
    refute_includes home_html, "hmr.js"
    refute_includes home_html, "nav.js"
    assert_includes home_html, '<script src="/_lyn/assets/lyn.js" data-lyn-runtime></script>'
    assert_includes home_html, "<script data-lyn-components>"

    about_html = app_no_hot.handle(req("GET", "/about")).body_string
    refute_includes about_html, 'name="lyn-hmr"'
    refute_includes about_html, "<script"

    assert_equal 404, app_no_hot.handle(req("GET", "/_lyn/hmr")).status

    # B. LYN_ENV=production even with hot_reload: true -> still omits meta, hmr.js, and 404s /_lyn/hmr
    ENV["LYN_ENV"] = "production"
    app_prod = build_app(hot: true, navigation: "ssr")

    prod_home = app_prod.handle(req("GET", "/")).body_string
    refute_includes prod_home, 'name="lyn-hmr"'
    refute_includes prod_home, "hmr.js"
    refute_includes prod_home, "nav.js"

    prod_about = app_prod.handle(req("GET", "/about")).body_string
    refute_includes prod_about, 'name="lyn-hmr"'
    refute_includes prod_about, "<script"

    assert_equal 404, app_prod.handle(req("GET", "/_lyn/hmr")).status

    # C. Rails ViewHelpers & ControllerConcern also omit hmr.js / meta in production
    Lyn.configure do |c|
      c.root = @dir
      c.sources = ["ui"]
      c.pages_dir = "ui/pages"
      c.hot_reload = true
      c.navigation = "ssr"
    end
    ctrl = Class.new do
      include Lyn::Rails::ControllerConcern
      def request; Struct.new(:path).new("/"); end
    end.new
    rendered = ctrl.render_lyn("About")
    refute_includes rendered[:html], 'name="lyn-hmr"'
    refute_includes rendered[:html], "<script"
  end

  # 3. Fingerprint accuracy: .lynr / .rb / lyn.json / bootstrap.rb change `code` only; public/*.css changes `css` only
  def test_hmr_fingerprint_separates_code_and_css_and_checks_loopback
    app = build_app(hot: true)

    r1 = app.handle(req("GET", "/_lyn/hmr"))
    assert_equal 200, r1.status
    assert_equal "no-store", r1.headers["cache-control"]
    fp1 = JSON.parse(r1.body_string)
    assert fp1["code"] && !fp1["code"].empty?
    assert fp1["css"] && !fp1["css"].empty?
    assert_equal fp1["code"], fp1["version"]

    # Non-loopback and bad Host are refused (403)
    assert_equal 403, app.handle(req("GET", "/_lyn/hmr", remote: "203.0.113.9")).status
    assert_equal 403, app.handle(req("GET", "/_lyn/hmr", headers: { "Host" => "evil.example" })).status

    # Editing a .lynr file changes `code` (and `version`), NOT `css`
    index_path = File.join(@dir, "ui/pages/index.lynr")
    File.write(index_path, File.read(index_path).sub("Hello v1", "Hello v1b"))
    fp2 = JSON.parse(app.handle(req("GET", "/_lyn/hmr")).body_string)
    refute_equal fp1["code"], fp2["code"], "editing .lynr must change code hash"
    assert_equal fp2["code"], fp2["version"]
    assert_equal fp1["css"], fp2["css"], "editing .lynr must NOT change css hash"

    # Editing a public/*.css file changes `css`, NOT `code`
    css_path = File.join(@dir, "public/style.css")
    File.write(css_path, "body { color: #e11d48; background: #fff; }\n")
    fp3 = JSON.parse(app.handle(req("GET", "/_lyn/hmr")).body_string)
    assert_equal fp2["code"], fp3["code"], "editing public/*.css must NOT change code hash"
    refute_equal fp2["css"], fp3["css"], "editing public/*.css must change css hash"

    # Editing a .rb file under app/ or lib/ or bootstrap.rb or lyn.json changes `code`, NOT `css`
    File.write(File.join(@dir, "app/helper.rb"), "# helper v1\n")
    fp4 = JSON.parse(app.handle(req("GET", "/_lyn/hmr")).body_string)
    refute_equal fp3["code"], fp4["code"], "adding app/*.rb must change code hash"
    assert_equal fp3["css"], fp4["css"]

    File.write(File.join(@dir, "lib/util.rb"), "# util v1\n")
    fp5 = JSON.parse(app.handle(req("GET", "/_lyn/hmr")).body_string)
    refute_equal fp4["code"], fp5["code"], "adding lib/*.rb must change code hash"
    assert_equal fp4["css"], fp5["css"]

    File.write(File.join(@dir, "bootstrap.rb"), "# boot v1\n")
    fp6 = JSON.parse(app.handle(req("GET", "/_lyn/hmr")).body_string)
    refute_equal fp5["code"], fp6["code"], "adding bootstrap.rb must change code hash"
    assert_equal fp5["css"], fp6["css"]

    File.write(File.join(@dir, "lyn.json"), JSON.pretty_generate(
      sources: ["ui"], pages: "ui/pages", cache: ".lyn-cache", navigation: "spa", public: "public", extra: 1
    ))
    fp7 = JSON.parse(app.handle(req("GET", "/_lyn/hmr")).body_string)
    refute_equal fp6["code"], fp7["code"], "editing lyn.json must change code hash"
    assert_equal fp6["css"], fp7["css"]
  end

  # 4. Hot-recompilation + compile error overlay + non-poisoned @mtimes recovery
  def test_hot_reload_recompiles_handles_syntax_errors_without_poisoning_and_recovers
    app = build_app(hot: true)
    index_path = File.join(@dir, "ui/pages/index.lynr")
    badge_path = File.join(@dir, "ui/badge.lynr")

    # Initial render: v1
    r1 = app.handle(req("GET", "/", headers: { "Accept" => "text/html" }))
    assert_equal 200, r1.status
    assert_includes r1.body_string, "<h1>Hello v1</h1>"
    assert_includes r1.body_string, "badge-v1"
    fp_v1 = JSON.parse(app.handle(req("GET", "/_lyn/hmr")).body_string)

    # Edit index.lynr -> v2 (no stale constant/method cache)
    File.write(index_path, <<~'LYNR')
      def Index
        Page.title("HMR Home v2")
        count = state(10)
        return (
          <main>
            <h1>Hello v2</h1>
            <Badge text="badge-v2" />
            <p class="count">{count}</p>
            <button onClick={-> { count += 5 }}>+5</button>
          </main>
        )
      end
    LYNR
    r2 = app.handle(req("GET", "/", headers: { "Accept" => "text/html" }))
    assert_equal 200, r2.status
    assert_includes r2.body_string, "<h1>Hello v2</h1>"
    assert_includes r2.body_string, "badge-v2"
    assert_includes r2.body_string, '"count":10'

    # Edit child component badge.lynr -> reflected cleanly on GET /
    File.write(badge_path, <<~'LYNR')
      def Badge(text: "v2")
        return <strong class="badge-updated">{text}!</strong>
      end
    LYNR
    r2b = app.handle(req("GET", "/", headers: { "Accept" => "text/html" }))
    assert_equal 200, r2b.status
    assert_includes r2b.body_string, '<strong class="badge-updated">badge-v2!</strong>'
    fp_v2 = JSON.parse(app.handle(req("GET", "/_lyn/hmr")).body_string)
    refute_equal fp_v1["code"], fp_v2["code"]

    # Introduce JSX syntax error in index.lynr
    File.write(index_path, <<~'LYNR')
      def Index
        return <main><h1>Broken</span></main>
      end
    LYNR

    # /_lyn/hmr MUST still return 200 OK with a NEW code hash (never compiles!)
    hmr_broken = app.handle(req("GET", "/_lyn/hmr"))
    assert_equal 200, hmr_broken.status
    fp_broken = JSON.parse(hmr_broken.body_string)
    refute_equal fp_v2["code"], fp_broken["code"], "breaking .lynr must still change /_lyn/hmr code hash"

    # Runtime JS assets MUST still return 200 OK while a file is broken
    assert_equal 200, app.handle(req("GET", "/_lyn/assets/hmr.js")).status

    # GET / returns 500 HTML with <title>Lyn error</title> and <pre> for hmr.js overlay
    err_res = app.handle(req("GET", "/"))
    assert_equal 500, err_res.status
    assert_includes err_res.headers["content-type"], "text/html"
    assert_includes err_res.body_string, "<title>Lyn error</title>"
    assert_includes err_res.body_string, "<pre"
    assert_includes err_res.body_string, "Compile error:"
    assert_includes err_res.body_string, "Mismatched closing tag"

    # Ruby syntax error also returns 200 on /_lyn/hmr and 500 HTML <pre> on GET /
    File.write(index_path, "def Index\n  if true\n  return <p>unclosed</p>\nend\n")
    hmr_rb_broken = app.handle(req("GET", "/_lyn/hmr"))
    assert_equal 200, hmr_rb_broken.status
    fp_rb_broken = JSON.parse(hmr_rb_broken.body_string)
    refute_equal fp_broken["code"], fp_rb_broken["code"]

    rb_err_res = app.handle(req("GET", "/", headers: { "Accept" => "text/html" }))
    assert_equal 500, rb_err_res.status
    assert_includes rb_err_res.body_string, "<title>Lyn error</title>"
    assert_includes rb_err_res.body_string, "<pre"

    # Fix index.lynr -> v3: @mtimes was NOT poisoned, so next GET / recovers cleanly to 200!
    File.write(index_path, <<~'LYNR')
      def Index
        Page.title("HMR Home v3")
        count = state(1)
        return (
          <main>
            <h1>Recovered v3</h1>
            <p class="count">{count}</p>
            <button onClick={-> { count += 1 }}>+</button>
          </main>
        )
      end
    LYNR

    hmr_fixed = app.handle(req("GET", "/_lyn/hmr"))
    assert_equal 200, hmr_fixed.status
    fp_fixed = JSON.parse(hmr_fixed.body_string)
    refute_equal fp_rb_broken["code"], fp_fixed["code"]

    r3 = app.handle(req("GET", "/", headers: { "Accept" => "text/html" }))
    assert_equal 200, r3.status
    assert_includes r3.body_string, "<h1>Recovered v3</h1>"
    assert_includes r3.body_string, '<meta name="lyn-hmr" content="/_lyn/hmr">'
  end

  # 5. DevServer SSE push + JSON fallback + security + clean shutdown without hanging
  def test_dev_server_hmr_sse_push_json_fallback_and_clean_shutdown
    app = build_app(hot: true)
    server = Lyn::Http::DevServer.new(app, host: "127.0.0.1", port: 0, hmr_interval: 0.05)
    server_thread = Thread.new do
      orig = $stdout
      $stdout = StringIO.new
      server.start
    ensure
      $stdout = orig
    end

    Timeout.timeout(2) { sleep 0.02 until server.port > 0 }

    # A. Non-SSE Accept falls through to App JSON response
    json_res = Net::HTTP.start("127.0.0.1", server.port) do |http|
      http.request(Net::HTTP::Get.new("/_lyn/hmr", { "Accept" => "application/json" }))
    end
    assert_equal "200", json_res.code
    assert_includes json_res["content-type"], "application/json"
    assert_equal "no-store", json_res["cache-control"]
    parsed_json = JSON.parse(json_res.body)
    assert parsed_json["code"] && parsed_json["css"] && parsed_json["version"]

    # B. SSE with bad Host is refused (403), does NOT stream
    bad_sock = TCPSocket.new("127.0.0.1", server.port)
    bad_sock.write("GET /_lyn/hmr HTTP/1.1\r\nHost: rebind.example\r\nAccept: text/event-stream\r\nConnection: close\r\n\r\n")
    bad_raw = Timeout.timeout(2) { bad_sock.read }
    bad_sock.close
    assert_includes bad_raw, "HTTP/1.1 403"

    # C. SSE stream connects, emits initial fingerprint immediately, and pushes on .lynr + .css edits
    sock = TCPSocket.new("127.0.0.1", server.port)
    sock.write("GET /_lyn/hmr HTTP/1.1\r\nHost: 127.0.0.1:#{server.port}\r\nAccept: text/event-stream\r\n\r\n")

    header_block = +""
    Timeout.timeout(2) do
      while (line = sock.gets)
        header_block << line
        break if line == "\r\n"
      end
    end
    assert_includes header_block, "HTTP/1.1 200 OK"
    assert_includes header_block.downcase, "content-type: text/event-stream"

    read_sse_event = lambda do
      Timeout.timeout(2) do
        loop do
          line = sock.gets
          raise "EOF before SSE event" unless line
          return JSON.parse(line.delete_prefix("data: ").strip) if line.start_with?("data: ")
        end
      end
    end

    ev1 = read_sse_event.call
    assert ev1["code"] && ev1["css"]

    # Edit .lynr -> SSE pushes new code hash
    index_path = File.join(@dir, "ui/pages/index.lynr")
    File.write(index_path, File.read(index_path).sub("Hello v1", "Hello SSE"))
    ev2 = read_sse_event.call
    refute_equal ev1["code"], ev2["code"]
    assert_equal ev1["css"], ev2["css"]

    # Edit public/style.css -> SSE pushes new css hash
    File.write(File.join(@dir, "public/style.css"), "body { color: #2563eb; }\n")
    ev3 = read_sse_event.call
    assert_equal ev2["code"], ev3["code"]
    refute_equal ev2["css"], ev3["css"]

    # Shutdown while SSE socket is STILL open must NOT hang!
    server.stop
    assert server_thread.join(2), "DevServer#stop must shut down cleanly even with open SSE clients"
    sock.close
  ensure
    sock&.close rescue nil
    server&.stop
    server_thread&.join(1)
  end

  def test_dev_server_hmr_sse_returns_404_when_hot_reload_off
    app = build_app(hot: false)
    server = Lyn::Http::DevServer.new(app, host: "127.0.0.1", port: 0)
    server_thread = Thread.new do
      orig = $stdout
      $stdout = StringIO.new
      server.start
    ensure
      $stdout = orig
    end
    Timeout.timeout(2) { sleep 0.02 until server.port > 0 }

    sock = TCPSocket.new("127.0.0.1", server.port)
    sock.write("GET /_lyn/hmr HTTP/1.1\r\nHost: 127.0.0.1:#{server.port}\r\nAccept: text/event-stream\r\nConnection: close\r\n\r\n")
    raw = Timeout.timeout(2) { sock.read }
    sock.close
    assert_includes raw, "HTTP/1.1 404"
  ensure
    sock&.close rescue nil
    server&.stop
    server_thread&.join(1)
  end

  # 6. End-to-end JS runtime verification: real runtime/dist/{lyn,nav,hmr}.js driven by real lyn-rails HTML!
  def test_real_hmr_js_protocol_end_to_end_in_node
    app = build_app(hot: true, navigation: "ssr")
    index_path = File.join(@dir, "ui/pages/index.lynr")

    # Capture real responses across the full lifecycle: v1 -> v2 -> broken -> v3 -> css edit
    fp1 = JSON.parse(app.handle(req("GET", "/_lyn/hmr")).body_string)
    html1 = app.handle(req("GET", "/", headers: { "Accept" => "text/html" })).body_string

    File.write(index_path, File.read(index_path).sub("Hello v1", "Hello v2").sub("count += 1", "count += 5"))
    fp2 = JSON.parse(app.handle(req("GET", "/_lyn/hmr")).body_string)
    html2 = app.handle(req("GET", "/", headers: { "Accept" => "text/html" })).body_string

    File.write(index_path, "def Index\n  return <main><h1>Broken</span></main>\nend\n")
    fp_err = JSON.parse(app.handle(req("GET", "/_lyn/hmr")).body_string)
    err_res = app.handle(req("GET", "/", headers: { "Accept" => "text/html" }))
    assert_equal 500, err_res.status
    html_err = err_res.body_string

    File.write(index_path, <<~'LYNR')
      def Index
        Page.title("HMR Home v3")
        Page.head('<link rel="stylesheet" href="/style.css">')
        count = state(1)
        return (
          <main>
            <h1>Hello v3</h1>
            <p class="count">{count}</p>
            <button onClick={-> { count += 1 }}>+</button>
          </main>
        )
      end
    LYNR
    fp3 = JSON.parse(app.handle(req("GET", "/_lyn/hmr")).body_string)
    html3 = app.handle(req("GET", "/", headers: { "Accept" => "text/html" })).body_string

    File.write(File.join(@dir, "public/style.css"), "body { color: green; }\n")
    fp4 = JSON.parse(app.handle(req("GET", "/_lyn/hmr")).body_string)

    payload = JSON.generate(
      lynJs: Lyn::Runtime::BrowserRuntime.dist_file("lyn.js"),
      navJs: Lyn::Runtime::BrowserRuntime.dist_file("nav.js"),
      hmrJs: Lyn::Runtime::BrowserRuntime.dist_file("hmr.js"),
      steps: [
        { fp: fp1, status: 200, html: html1 },
        { fp: fp2, status: 200, html: html2 },
        { fp: fp_err, status: 500, html: html_err },
        { fp: fp3, status: 200, html: html3 },
        { fp: fp4, status: 200, html: html3 }
      ]
    )

    script = <<~'JS'
      const data = JSON.parse(require('fs').readFileSync(0, 'utf8'));

      // Lightweight HTML parser + DOM sufficient for real lyn.js + nav.js + hmr.js
      class NodeMock {
        constructor(type, val = '') { this.nodeType = type; this.nodeValue = val; this.parentNode = null; this.childNodes = []; }
        get nextSibling() {
          if (!this.parentNode) return null;
          const i = this.parentNode.childNodes.indexOf(this);
          return this.parentNode.childNodes[i + 1] || null;
        }
        get parentElement() { return this.parentNode && this.parentNode.nodeType === 1 ? this.parentNode : null; }
        get textContent() {
          if (this.nodeType === 3) return this.nodeValue;
          return this.childNodes.map((c) => c.textContent).join('');
        }
        set textContent(v) {
          this.childNodes = [];
          const t = new NodeMock(3, String(v));
          t.parentNode = this;
          this.childNodes.push(t);
        }
      }

      class ElMock extends NodeMock {
        constructor(tag, attrs = {}) {
          super(1);
          this.tagName = tag.toUpperCase();
          this.attrs = Object.assign({}, attrs);
          this.style = {};
          this.isConnected = true;
          this._listeners = {};
        }
        get attributes() { return Object.entries(this.attrs).map(([name, value]) => ({ name, value })); }
        get children() { return this.childNodes.filter((c) => c.nodeType === 1); }
        get outerHTML() {
          const a = Object.entries(this.attrs).map(([k, v]) => ` ${k}="${v}"`).join('');
          return `<${this.tagName.toLowerCase()}${a}>${this.childNodes.map((c) => c.nodeType === 1 ? c.outerHTML : c.nodeValue).join('')}</${this.tagName.toLowerCase()}>`;
        }
        appendChild(child) {
          if (child.parentNode) child.parentNode.removeChild(child);
          child.parentNode = this;
          this.childNodes.push(child);
          return child;
        }
        removeChild(child) {
          const i = this.childNodes.indexOf(child);
          if (i >= 0) { this.childNodes.splice(i, 1); child.parentNode = null; }
          return child;
        }
        insertBefore(node, ref) {
          if (node.parentNode) node.parentNode.removeChild(node);
          node.parentNode = this;
          const i = ref ? this.childNodes.indexOf(ref) : -1;
          if (i === -1) this.childNodes.push(node); else this.childNodes.splice(i, 0, node);
          return node;
        }
        cloneNode(deep) {
          const c = new ElMock(this.tagName, this.attrs);
          if (deep) for (const ch of this.childNodes) c.appendChild(ch.nodeType === 1 ? ch.cloneNode(true) : new NodeMock(ch.nodeType, ch.nodeValue));
          return c;
        }
        hasAttribute(k) { return Object.prototype.hasOwnProperty.call(this.attrs, k); }
        getAttribute(k) { return this.hasAttribute(k) ? this.attrs[k] : null; }
        setAttribute(k, v) { this.attrs[k] = String(v); }
        removeAttribute(k) { delete this.attrs[k]; }
        addEventListener(ev, fn) { (this._listeners[ev] ||= []).push(fn); }
        click() { for (const fn of (this._listeners.click || [])) fn({ target: this }); }
        matches(sel) {
          // Supports tag[attr="val"][attr2] and [attr="val"]
          const tagM = /^[a-z0-9-]+/i.exec(sel);
          if (tagM && this.tagName !== tagM[0].toUpperCase()) return false;
          const re = /\[([^\]=]+)(?:="([^"]*)")?\]/g;
          let m;
          while ((m = re.exec(sel))) {
            if (m[2] !== undefined) {
              if (this.getAttribute(m[1]) !== m[2]) return false;
            } else {
              if (!this.hasAttribute(m[1])) return false;
            }
          }
          return true;
        }
        closest(sel) {
          let cur = this;
          while (cur) { if (cur.matches(sel)) return cur; cur = cur.parentElement; }
          return null;
        }
        querySelectorAll(sel) {
          const out = [];
          const walk = (n) => {
            for (const c of n.childNodes) {
              if (c.nodeType === 1) {
                if (c.matches(sel)) out.push(c);
                walk(c);
              }
            }
          };
          walk(this);
          return out;
        }
        querySelector(sel) { return this.querySelectorAll(sel)[0] || null; }
      }

      const VOID_TAGS = new Set(['META', 'LINK', 'BR', 'HR', 'IMG', 'INPUT']);
      function parseAttrs(str) {
        const attrs = {};
        const re = /([a-zA-Z0-9_:-]+)(?:\s*=\s*"([^"]*)")?/g;
        let m;
        while ((m = re.exec(str))) attrs[m[1]] = m[2] !== undefined ? m[2].replace(/&quot;/g, '"').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&amp;/g, '&') : '';
        return attrs;
      }

      function parseHtml(html) {
        const root = new ElMock('html');
        const stack = [root];
        let i = 0;
        const len = html.length;
        while (i < len) {
          const cur = stack[stack.length - 1];
          if (cur.tagName === 'SCRIPT') {
            const closeIdx = html.toLowerCase().indexOf('</script>', i);
            const raw = closeIdx === -1 ? html.slice(i) : html.slice(i, closeIdx);
            if (raw) cur.appendChild(new NodeMock(3, raw));
            i = closeIdx === -1 ? len : closeIdx + 9;
            stack.pop();
            continue;
          }
          if (html.startsWith('<!--', i)) {
            const end = html.indexOf('-->', i + 4);
            const val = end === -1 ? html.slice(i + 4) : html.slice(i + 4, end);
            cur.appendChild(new NodeMock(8, val));
            i = end === -1 ? len : end + 3;
            continue;
          }
          if (html.startsWith('<!', i)) {
            const end = html.indexOf('>', i + 2);
            i = end === -1 ? len : end + 1;
            continue;
          }
          if (html[i] === '<') {
            const end = html.indexOf('>', i + 1);
            if (end === -1) break;
            const inner = html.slice(i + 1, end).trim();
            i = end + 1;
            if (inner.startsWith('/')) {
              const name = inner.slice(1).trim().toUpperCase();
              while (stack.length > 1 && stack[stack.length - 1].tagName !== name) stack.pop();
              if (stack.length > 1) stack.pop();
            } else {
              const selfClose = inner.endsWith('/');
              const body = selfClose ? inner.slice(0, -1).trim() : inner;
              const sp = body.search(/\s/);
              const tag = (sp === -1 ? body : body.slice(0, sp)).toUpperCase();
              const attrs = sp === -1 ? {} : parseAttrs(body.slice(sp + 1));
              if (tag === 'HTML') continue;
              const el = new ElMock(tag, attrs);
              cur.appendChild(el);
              if (!selfClose && !VOID_TAGS.has(tag)) stack.push(el);
            }
            continue;
          }
          const nextLt = html.indexOf('<', i);
          const txt = nextLt === -1 ? html.slice(i) : html.slice(i, nextLt);
          if (txt) cur.appendChild(new NodeMock(3, txt.replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&amp;/g, '&')));
          i = nextLt === -1 ? len : nextLt;
        }
        const head = root.querySelector('head') || new ElMock('head');
        const body = root.querySelector('body') || new ElMock('body');
        return {
          documentElement: root,
          head,
          body,
          get title() { const t = head.querySelector('title'); return t ? t.textContent : ''; },
          set title(v) { let t = head.querySelector('title'); if (!t) { t = new ElMock('title'); head.appendChild(t); } t.textContent = v; },
          readyState: 'complete',
          hidden: false,
          querySelector: (s) => root.querySelector(s),
          querySelectorAll: (s) => root.querySelectorAll(s),
          createElement: (t) => new ElMock(t),
          createTextNode: (s) => new NodeMock(3, s),
          createTreeWalker: (r) => {
            const comments = [];
            const walk = (n) => { for (const c of n.childNodes) { if (c.nodeType === 8) comments.push(c); if (c.nodeType === 1) walk(c); } };
            walk(r);
            let idx = 0;
            return { nextNode: () => comments[idx++] || null };
          },
          addEventListener() {},
          dispatchEvent(ev) { events.push(ev); return true; }
        };
      }

      const events = [];
      let stepIdx = 0;
      const doc = parseHtml(data.steps[0].html);

      globalThis.Node = class { static ELEMENT_NODE = 1; static TEXT_NODE = 3; static COMMENT_NODE = 8; };
      globalThis.NodeFilter = { SHOW_COMMENT: 128 };
      globalThis.CustomEvent = class { constructor(type, opts) { this.type = type; this.detail = opts?.detail; this.defaultPrevented = false; } };
      globalThis.window = globalThis;
      globalThis.document = doc;
      globalThis.location = { href: 'http://127.0.0.1:8080/', origin: 'http://127.0.0.1:8080', reload() { throw new Error('unexpected full reload'); } };
      globalThis.history = { state: null, replaceState() {}, pushState() {} };
      globalThis.scrollX = 0;
      globalThis.scrollY = 250;
      let scrolledTo = null;
      globalThis.scrollTo = (x, y) => { scrolledTo = [x, y]; };
      globalThis.EventSource = undefined; // force poll mode so hmrCheck() drives deterministically

      globalThis.fetch = async (url) => {
        const s = data.steps[stepIdx];
        if (String(url).includes('/_lyn/hmr')) {
          return { ok: true, status: 200, headers: new Map([['content-type', 'application/json']]), json: async () => s.fp };
        }
        return {
          ok: s.status < 400,
          status: s.status,
          url: 'http://127.0.0.1:8080/',
          headers: { get: (k) => k.toLowerCase() === 'content-type' ? 'text/html; charset=utf-8' : '' },
          text: async () => s.html
        };
      };

      // Boot real runtime scripts in exact emitted order: lyn.js -> nav.js -> hmr.js
      (0, eval)(data.lynJs);
      __lyn.parseHtml = parseHtml;
      __lyn.evalScript = (code) => (0, eval)(code);
      __lyn.hmrPoll = true;
      (0, eval)(data.navJs);
      (0, eval)(data.hmrJs);

      // Run initial inline component script
      for (const s of doc.querySelectorAll('script[data-lyn-components]')) (0, eval)(s.textContent);
      __lyn.hydrateAll();

      (async () => {
        // Seed initial fingerprint (step 0)
        await __lyn.hmrCheck();

        // Increment island state from 1 -> 3 via real click handler!
        const btn = doc.querySelector('button');
        btn.click();
        btn.click();
        await new Promise((r) => setTimeout(r, 15));
        if (doc.querySelector('p').textContent.trim() !== '3') {
          throw new Error('Expected count 3 before HMR, got: ' + doc.querySelector('p').textContent);
        }

        // Step 1: edit .lynr (Hello v1 -> Hello v2, +1 -> +5) -> hotSwap preserves state=3, scroll=(0,250), AND swaps handler!
        stepIdx = 1;
        const kind1 = await __lyn.hmrCheck();
        if (kind1 !== 'code') throw new Error('Expected code swap, got: ' + kind1);
        if (doc.querySelector('h1').textContent !== 'Hello v2') throw new Error('H1 did not update to v2');
        if (doc.querySelector('p').textContent.trim() !== '3') throw new Error('State not preserved across HMR: ' + doc.querySelector('p').textContent);
        if (!scrolledTo || scrolledTo[1] !== 250) throw new Error('Scroll position not preserved');
        if (doc.querySelectorAll('script[data-lyn-runtime]').length !== 3) throw new Error('Runtime scripts must stay intact');

        // Clicking button after HMR swap runs the NEW v2 handler (+5): 3 -> 8!
        doc.querySelector('button').click();
        await new Promise((r) => setTimeout(r, 15));
        if (doc.querySelector('p').textContent.trim() !== '8') {
          throw new Error('Expected swapped v2 handler (+5) to yield 8, got: ' + doc.querySelector('p').textContent);
        }

        // Step 2: syntax error in .lynr -> live Error Overlay displays compile error from <pre>!
        stepIdx = 2;
        await __lyn.hmrCheck();
        const overlay = doc.querySelector('[data-lyn-hmr-overlay]');
        if (!overlay || !overlay.textContent.includes('Mismatched closing tag')) {
          throw new Error('Expected error overlay with compile error, got: ' + (overlay && overlay.textContent));
        }

        // Step 3: fix .lynr -> overlay disappears, Hello v3 renders, state STILL preserved at 8!
        stepIdx = 3;
        await __lyn.hmrCheck();
        if (doc.querySelector('[data-lyn-hmr-overlay]')) throw new Error('Error overlay should be cleared after fix');
        if (doc.querySelector('h1').textContent !== 'Hello v3') throw new Error('H1 did not update to v3');
        if (doc.querySelector('p').textContent.trim() !== '8') throw new Error('State lost after error recovery: ' + doc.querySelector('p').textContent);

        // Step 4: CSS-only edit -> reloads stylesheet href with ?lyn-hmr= without touching DOM
        stepIdx = 4;
        const kind4 = await __lyn.hmrCheck();
        if (kind4 !== 'css') throw new Error('Expected css reload, got: ' + kind4);
        const link = doc.querySelector('link[rel="stylesheet"]');
        if (!link || !link.getAttribute('href').includes('lyn-hmr=')) {
          throw new Error('Stylesheet href was not cache-busted: ' + (link && link.getAttribute('href')));
        }

        console.log('HMR_E2E_NODE_OK');
      })().catch((e) => { console.error(e); process.exit(1); });
    JS

    out, err, status = Open3.capture3("node", "-e", script, stdin_data: payload)
    assert status.success?, "Node HMR end-to-end failed:\nSTDOUT: #{out}\nSTDERR: #{err}"
    assert_includes out, "HMR_E2E_NODE_OK"
  end
end
