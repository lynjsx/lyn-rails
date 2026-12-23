# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "socket"
require "open3"
require "stringio"
require_relative "../lib/lyn_ruby"

# Regression tests for feedback/feedback1.md (security hardening audit). Each test names its finding.
class SecurityHardeningTest < Minitest::Test
  API = <<~'LYNR'
    auth "admin"
    route "/api/admin/wipe", method: "POST"
    def wipe
      { "wiped" => true }
    end

    rate_limit max: 2, per: 60
    route "/api/ping", method: "GET"
    def ping
      { "pong" => true }
    end

    route "/api/profile", method: "POST"
    def update_profile(name)
      { "name" => name }
    end

    route "/api/go", method: "GET"
    def go(to)
      Lyn::Http::Response.redirect(to, allow_external: true)
    end

    route "/api/boom", method: "GET"
    def boom
      raise "secret internal detail password=hunter2"
    end
  LYNR

  PAGES = {
    "admin.lynr" => <<~'LYNR',
      auth "admin"
      def Admin
        <h1>Admin area</h1>
      end
    LYNR
    "members.lynr" => <<~'LYNR',
      auth
      def Members
        <h1>Members only</h1>
      end
    LYNR
    "links.lynr" => <<~'LYNR',
      def Links(url: "javascript:alert(1)")
        <a href={url}>x</a>
      end
    LYNR
    "rpc_page.lynr" => <<~'LYNR',
      auth "admin"
      def admin_only
        "secret"
      end

      rate_limit max: 2, per: 60
      def limited
        "ok"
      end

      def RpcPage
        r = state("")
        <div><button onClick={-> { r = admin_only }}>{r}</button><button onClick={-> { r = limited }}>go</button></div>
      end
    LYNR
    "card.lynr" => <<~'LYNR',
      def Card(user: nil, step: 1)
        n = state(0)
        <div><button onClick={-> { n = n + step }}>{n}</button><p>{user ? user["name"] : ""}</p></div>
      end
    LYNR
    "prefs.lynr" => <<~'LYNR',
      def Prefs(data: {})
        h = state({})
        <button onClick={-> { h[data["a"]][data["b"]] = data["c"] }}>x</button>
      end
    LYNR
  }.freeze

  User = Struct.new(:name)
  RoleUser = Struct.new(:name, :role)

  def setup
    Lyn::Runtime::LiveHub.reset!
    @dir = Dir.mktmpdir("lyn_sec")
    FileUtils.mkdir_p(File.join(@dir, "ui/pages"))
    FileUtils.mkdir_p(File.join(@dir, "ui/api"))
    FileUtils.mkdir_p(File.join(@dir, "public"))
    File.write(File.join(@dir, "ui/api/api.lynr"), API)
    PAGES.each { |name, src| File.write(File.join(@dir, "ui/pages", name), src) }
    @saved_env = ENV.to_h.slice("LYN_APP_SECRET", "RACK_ENV", "RAILS_ENV", "APP_ENV", "LYN_ENV")
  end

  def teardown
    FileUtils.rm_rf(@dir)
    %w[LYN_APP_SECRET RACK_ENV RAILS_ENV APP_ENV LYN_ENV].each { |k| ENV.delete(k) }
    @saved_env.each { |k, v| ENV[k] = v }
    Lyn::Auth.secret = nil
  end

  def make_app(user: nil, &blk)
    cfg = Lyn::Config.new(root: @dir)
    cfg.auth_resolver = ->(_req) { user } if user
    cfg.error_logger = nil
    blk&.call(cfg)
    Lyn::Http::App.new(Lyn::Project.new(cfg))
  end

  def req(method, path, headers: {}, body: "", query: nil, remote: "127.0.0.1")
    r = Lyn::Http::Request.build(method: method, path: path, headers: headers, body: body, query: query)
    r.env["REMOTE_ADDR"] = remote
    r
  end

  def rpc(app, fn, args = [], headers: {}, remote: "127.0.0.1")
    app.handle(req("POST", "/_lyn/rpc",
                   headers: { "Content-Type" => "application/json", "X-Lyn-Rpc" => "1" }.merge(headers),
                   body: JSON.generate({ "fn" => fn, "args" => args }), remote: remote))
  end

  def rack_env(method, path, headers: {}, body: "", remote: "127.0.0.1")
    env = { "REQUEST_METHOD" => method, "PATH_INFO" => path, "QUERY_STRING" => "", "REMOTE_ADDR" => remote,
            "rack.input" => StringIO.new(body) }
    headers.each do |k, v|
      up = k.upcase.tr("-", "_")
      env[%w[CONTENT_TYPE CONTENT_LENGTH].include?(up) ? up : "HTTP_#{up}"] = v
    end
    env
  end

  # --- 1. Studio ---------------------------------------------------------------------------------------------

  def test_1_studio_answers_only_this_machine
    app = make_app { |c| c.hot_reload = true }
    ok = app.handle(req("GET", "/_lyn/studio/api/overview", headers: { "Host" => "localhost:8080" }))
    assert_equal 200, ok.status
    assert_equal "DENY", ok.headers["x-frame-options"]

    remote = app.handle(req("GET", "/_lyn/studio/api/overview", remote: "203.0.113.9"))
    assert_equal 403, remote.status
    refute_includes remote.body_string, @dir

    forwarded = app.handle(req("GET", "/_lyn/studio/api/overview", headers: { "X-Forwarded-For" => "203.0.113.9" }))
    assert_equal 403, forwarded.status, "a local proxy passing on someone else's request"

    rebinding = app.handle(req("GET", "/_lyn/studio/api/overview", headers: { "Host" => "attacker.example" }))
    assert_equal 403, rebinding.status, "DNS rebinding: Host is the attacker's name"

    v6 = app.handle(req("GET", "/_lyn/studio/api/overview", headers: { "Host" => "[::1]:8080" }, remote: "::1"))
    assert_equal 200, v6.status
  end

  def test_1_studio_extra_hosts
    app = make_app do |c|
      c.hot_reload = true
      c.studio_hosts = ["myapp.test"]
    end
    assert_equal 200, app.handle(req("GET", "/_lyn/studio/api/overview", headers: { "Host" => "myapp.test:3000" })).status
  end

  def test_1_studio_posts_need_studio_header_and_same_origin
    app = make_app { |c| c.hot_reload = true }
    body = JSON.generate({ "channel" => "orders", "payload" => '{"x":1}' })

    # A text/plain form / no-cors fetch from any website
    forged = app.handle(req("POST", "/_lyn/studio/api/live/send",
                            headers: { "Content-Type" => "text/plain", "Host" => "localhost:8080",
                                       "Origin" => "https://evil.example" }, body: body))
    assert_equal 403, forged.status
    assert_empty Lyn::Runtime::LiveHub.recent_events

    cross = app.handle(req("POST", "/_lyn/studio/api/live/send",
                           headers: { "Content-Type" => "application/json", "X-Lyn-Studio" => "1",
                                      "Host" => "localhost:8080", "Origin" => "http://localhost:9999" }, body: body))
    assert_equal 403, cross.status

    own = app.handle(req("POST", "/_lyn/studio/api/live/send",
                         headers: { "Content-Type" => "application/json", "X-Lyn-Studio" => "1",
                                    "Host" => "localhost:8080", "Origin" => "http://localhost:8080" }, body: body))
    assert_equal 200, own.status
  end

  # --- 2. Db quoting -------------------------------------------------------------------------------------------

  class FakeMysql
    attr_reader :sql

    def quote(val)
      case val
      when nil then "NULL"
      when Integer then val.to_s
      else "'#{val.to_s.gsub('\\', '\\\\\\\\').gsub("'", "\\\\'")}'"
      end
    end

    def quote_column_name(name)
      "`#{name}`"
    end

    def exec_query(sql)
      @sql = sql
      []
    end
  end

  def test_2_native_adapter_quotes_values
    native = FakeMysql.new
    conn = Lyn::Db::Connection.new(driver: :native, native: native)
    conn.table("users").where("name", "\\' OR 1=1 -- ").get
    assert_equal "SELECT * FROM `users` WHERE `name` = '\\\\\\' OR 1=1 -- '", native.sql
    refute_match(/'\\'' OR/, native.sql)
  end

  def test_2_sqlite_cli_refuses_nul_and_non_finite
    conn = Lyn::Db::Connection.new(driver: :sqlite_cli, path: ":memory:")
    assert_raises(Lyn::Db::Error) { conn.send(:interpolate, "SELECT ?", ["a\0b"]) }
    assert_raises(Lyn::Db::Error) { conn.send(:interpolate, "SELECT ?", [Float::NAN]) }
    assert_equal "SELECT CAST(X'69742773' AS TEXT)", conn.send(:interpolate, "SELECT ?", ["it's"])
  end

  # --- 3 / 4. auth abilities -----------------------------------------------------------------------------------

  def test_3_endpoint_auth_checks_ability_and_rate_limit
    assert_equal 401, make_app.handle(req("POST", "/api/admin/wipe")).status
    assert_equal 403, make_app(user: User.new("bob")).handle(req("POST", "/api/admin/wipe")).status
    assert_equal 403, make_app(user: { "role" => "member" }).handle(req("POST", "/api/admin/wipe")).status
    assert_equal 200, make_app(user: { "role" => "admin" }).handle(req("POST", "/api/admin/wipe")).status

    app = make_app
    2.times { assert_equal 200, app.handle(req("GET", "/api/ping")).status }
    assert_equal 429, app.handle(req("GET", "/api/ping")).status
  end

  def test_4_rpc_ability_fails_closed
    assert_equal 403, rpc(make_app(user: User.new("bob")), "admin_only").status
    assert_equal 200, rpc(make_app(user: RoleUser.new("ann", "admin")), "admin_only").status

    can_user = Object.new
    def can_user.can?(ability) = ability == "admin"
    assert_equal 200, rpc(make_app(user: can_user), "admin_only").status

    admin_q = Object.new
    def admin_q.admin? = true
    assert_equal 200, rpc(make_app(user: admin_q), "admin_only").status

    refute Lyn::Auth.allowed?(User.new("x"), "admin")
    assert Lyn::Auth.allowed?({ abilities: ["admin"] }, "admin")
    assert Lyn::Auth.allowed?({ "roles" => %w[editor admin] }, "billing")
    refute Lyn::Auth.allowed?(nil, "admin")
  end

  # --- 5. secret -----------------------------------------------------------------------------------------------

  def test_5_no_known_default_secret
    ENV.delete("LYN_APP_SECRET")
    saved_key = ENV.delete("APP_KEY") # (lynr new's .env, loaded by an earlier test)
    Lyn::Auth.secret = nil
    ENV["RACK_ENV"] = "production"
    assert_raises(Lyn::Error) { Lyn::Auth.secret }

    ENV.delete("RACK_ENV")
    Lyn::Auth.secret = nil
    _out, err = capture_io { Lyn::Auth.secret }
    dev = Lyn::Auth.secret
    refute_equal "lyn-dev-secret-change-in-production", dev
    assert_operator dev.length, :>=, 64
    assert_match(/LYN_APP_SECRET is not set/, err) unless err.empty?

    Lyn::Auth.secret = nil
    ENV["LYN_APP_SECRET"] = "from-env-secret-value"
    assert_equal "from-env-secret-value", Lyn::Auth.secret

    # Without LYN_APP_SECRET, the APP_KEY of lynr new's .env
    Lyn::Auth.secret = nil
    ENV.delete("LYN_APP_SECRET")
    ENV["APP_KEY"] = "k" * 64
    assert_equal "k" * 64, Lyn::Auth.secret
  ensure
    saved_key.nil? ? ENV.delete("APP_KEY") : ENV["APP_KEY"] = saved_key
    Lyn::Auth.secret = nil
  end

  # --- 6. prototype pollution ----------------------------------------------------------------------------------

  def test_6_index_access_compiles_to_own_key_helpers
    cf = Lyn::Compiler::FileCompiler.compile_file(File.join(@dir, "ui/pages/prefs.lynr"))
    assert_includes cf.js_code, "__pe.rb.aset(__pe.rb.at("
    refute_match(/\?\.\[/, cf.js_code)
    assert_includes cf.used_rb, "at"
    assert_includes cf.used_rb, "aset"

    bundle = Lyn::Runtime::BrowserRuntime.rb_bundle_for(cf.used_rb)
    assert_includes bundle, "hasOwn"
    skip "node not installed" unless system("node", "-v", out: File::NULL, err: File::NULL)

    script = <<~JS
      const window = globalThis; const __pe = { php: {} };
      #{bundle}
      const h = {}; const data = { a: "__proto__", b: "isAdmin", c: true };
      try { __pe.rb.aset(__pe.rb.at(h, data.a), data.b, data.c); } catch (e) {}
      __pe.rb.aset(h, "__proto__", { isAdmin: true });
      const merged = __pe.rb.merge ? __pe.rb.merge({}, JSON.parse('{"__proto__":{"x":1}}')) : {};
      console.log(JSON.stringify({ polluted: ({}).isAdmin === true, inherited: h.isAdmin === true,
                                   ctor: __pe.rb.at({}, "constructor"), last: __pe.rb.at([1, 2, 3], -1) }));
    JS
    out, status = Open3.capture2("node", "-e", script)
    assert status.success?, out
    res = JSON.parse(out)
    refute res["polluted"]
    refute res["inherited"]
    assert_nil res["ctor"]
    assert_equal 3, res["last"]
  end

  def test_6_browser_runtime_has_phpeir_hardening
    lyn = Lyn::Runtime::BrowserRuntime.asset_content("lyn.js")
    nav = Lyn::Runtime::BrowserRuntime.asset_content("nav.js")
    assert_includes lyn, "about:blank"
    assert_includes lyn, "data-pe-html"
    assert_includes lyn, "__proto__"
    assert_includes nav, "origin"
  end

  # --- 7. client IP and rate limits ----------------------------------------------------------------------------

  def test_7_forwarded_for_only_from_trusted_proxies
    direct = req("GET", "/", headers: { "X-Forwarded-For" => "1.2.3.4" }, remote: "203.0.113.9")
    assert_equal "203.0.113.9", direct.remote_ip

    proxied = req("GET", "/", headers: { "X-Forwarded-For" => "6.6.6.6, 198.51.100.7, 10.0.0.2" }, remote: "10.0.0.1")
    assert_equal "198.51.100.7", proxied.remote_ip, "right-most untrusted hop; 6.6.6.6 was written by the client"

    rails = req("GET", "/", headers: { "X-Forwarded-For" => "1.2.3.4" }, remote: "10.0.0.1")
    rails.env["action_dispatch.remote_ip"] = "198.51.100.9"
    assert_equal "198.51.100.9", rails.remote_ip

    none = req("GET", "/", headers: { "X-Forwarded-For" => "1.2.3.4" }, remote: "10.0.0.1")
    none.trusted_proxies = []
    assert_equal "10.0.0.1", none.remote_ip
  end

  def test_7_rate_limit_not_reset_by_forged_header
    app = make_app
    codes = 3.times.map do |i|
      rpc(app, "limited", headers: { "X-Forwarded-For" => "10.9.9.#{i}" }, remote: "203.0.113.9").status
    end
    assert_equal [200, 200, 429], codes
  end

  def test_7_rate_buckets_are_bounded
    registry = Lyn::Runtime::ServerRegistry.new
    rl = Struct.new(:max, :per).new(5, 60)
    now = Time.now.to_f
    (Lyn::Runtime::ServerRegistry::MAX_BUCKETS + 50).times do |i|
      r = req("GET", "/", remote: "198.51.#{i / 250}.#{i % 250}")
      registry.send(:enforce_rate_limit!, "f", rl, r)
    end
    buckets = registry.instance_variable_get(:@rate_buckets)
    assert_operator buckets.size, :<=, Lyn::Runtime::ServerRegistry::MAX_BUCKETS
    assert now
  end

  # --- 8. page auth --------------------------------------------------------------------------------------------

  def test_8_page_auth_is_enforced
    assert_equal 401, make_app.handle(req("GET", "/members")).status
    assert_equal 200, make_app(user: User.new("bob")).handle(req("GET", "/members")).status
    assert_equal 403, make_app(user: User.new("bob")).handle(req("GET", "/admin")).status
    page = make_app(user: { "role" => "admin" }).handle(req("GET", "/admin"))
    assert_equal 200, page.status
    assert_includes page.body_string, "Admin area"

    redirect = make_app { |c| c.login_path = "/login" }.handle(req("GET", "/members"))
    assert_equal 302, redirect.status
    assert_equal "/login?next=%2Fmembers", redirect.headers["location"]
  end

  # --- 9. javascript: URLs -------------------------------------------------------------------------------------

  def test_9_dangerous_url_schemes_are_neutralised
    r = Lyn::Runtime::RawHtml
    assert_equal ' href="about:blank"', r.attr("href", "javascript:alert(1)")
    assert_equal ' href="about:blank"', r.attr("href", " \tJaVa\nScRiPt:alert(1)")
    assert_equal ' src="about:blank"', r.attr("src", "data:text/html,<script>x</script>")
    assert_equal ' formaction="about:blank"', r.attr("formaction", "vbscript:x")
    assert_equal ' href="/a?b=1&amp;c=2"', r.attr("href", "/a?b=1&c=2")
    assert_equal ' href="https://example.com"', r.attr("href", "https://example.com")
    assert_equal ' href="mailto:a@b.c"', r.attr("href", "mailto:a@b.c")
    assert_equal ' src="data:image/png;base64,AA"', r.attr("src", "data:image/png;base64,AA")
    assert_equal ' title="javascript:x"', r.attr("title", "javascript:x")
    assert_equal ' style="color:red\\;position:fixed"', r.attr("style", { color: "red;position:fixed" })

    page = make_app.handle(req("GET", "/links"))
    assert_includes page.body_string, '<a href="about:blank">'
  end

  # --- 10. cross-site requests ---------------------------------------------------------------------------------

  def test_10_endpoints_refuse_cross_site_posts
    app = make_app
    form = { "Content-Type" => "application/x-www-form-urlencoded", "Host" => "app.example" }
    evil = app.handle(req("POST", "/api/profile", headers: form.merge("Origin" => "https://evil.example"), body: "name=pwned"))
    assert_equal 403, evil.status
    fetch_site = app.handle(req("POST", "/api/profile", headers: form.merge("Sec-Fetch-Site" => "cross-site"), body: "name=x"))
    assert_equal 403, fetch_site.status
    null_origin = app.handle(req("POST", "/api/profile", headers: form.merge("Origin" => "null"), body: "name=x"))
    assert_equal 403, null_origin.status

    same = app.handle(req("POST", "/api/profile", headers: form.merge("Origin" => "https://app.example"), body: "name=ann"))
    assert_equal 200, same.status
    assert_equal "ann", JSON.parse(same.body_string)["name"]
    curl = app.handle(req("POST", "/api/profile", headers: form, body: "name=bot"))
    assert_equal 200, curl.status

    other_port = app.handle(req("POST", "/api/profile",
                                headers: form.merge("Host" => "localhost:3000", "Origin" => "http://localhost:4000"), body: "name=x"))
    assert_equal 403, other_port.status

    allowed = make_app { |c| c.allowed_origins = ["https://admin.example"] }
    ok = allowed.handle(req("POST", "/api/profile", headers: form.merge("Origin" => "https://admin.example"), body: "name=x"))
    assert_equal 200, ok.status
  end

  def test_10_rpc_refuses_cross_site_and_non_json_media
    app = make_app
    assert_equal 403, rpc(app, "limited", headers: { "Sec-Fetch-Site" => "cross-site" }).status
    disguised = app.handle(req("POST", "/_lyn/rpc", headers: { "Content-Type" => "text/plain; x=json", "X-Lyn-Rpc" => "1" },
                                                    body: '{"fn":"limited","args":[]}'))
    assert_equal 415, disguised.status
    assert_equal 200, rpc(app, "limited", headers: { "Content-Type" => "application/json; charset=utf-8" }).status
  end

  # --- 11. props ------------------------------------------------------------------------------------------------

  def test_11_only_props_read_by_browser_code_are_shipped
    project = Lyn::Project.new(Lyn::Config.new(root: @dir))
    Lyn::Runtime::ComponentContext.reset!(resolver: project.method(:resolve_component))
    user = { "name" => "bob", "password_hash" => "pbkdf2$1$a$b", "api_token" => "sk_live_123" }
    html = project.render_component("Card", user: user, step: 2).to_s
    state = JSON.parse(html[%r{<script type="application/json" data-pe-state="[^"]+">(.*?)</script>}m, 1])
    assert_equal({ "step" => 2 }, state["props"], "step is read by the click handler; user only by SSR")
    refute_includes html, "sk_live_123"
    refute_includes html, "pbkdf2$"
    assert_includes html, "bob", "SSR still renders the prop"
  end

  # --- 12. mail ------------------------------------------------------------------------------------------------

  def test_12_mail_header_injection_and_dot_stuffing
    Lyn::Mail.reset!
    assert_raises(ArgumentError) { Lyn::Mail.deliver(to: "a@x.com", subject: "Hi\r\nBcc: victim@evil.com", text: "t") }
    assert_raises(ArgumentError) { Lyn::Mail.deliver(to: "a@x.com>\r\nRCPT TO:<v@evil.com", subject: "s", text: "t") }
    assert_raises(ArgumentError) { Lyn::Mail.deliver(to: "a@x.com, b@y.com", subject: "s", text: "t") }
    assert_raises(ArgumentError) { Lyn::Mail.deliver(to: "a@x.com", from: "x\nBcc: y@z.com", subject: "s", text: "t") }
    assert_raises(ArgumentError) { Lyn::Mail.deliver(to: "a@x.com", subject: "s", text: "t", headers: { "X-A\r\nB" => "1" }) }

    msg = Lyn::Mail.deliver(to: ["Ann <ann@x.com>"], subject: "Héllo", text: "a\n.\nMAIL FROM:<x@y>\r.z")
    mime = Lyn::Mail::SmtpDriver.new.send(:build_mime, msg)
    body = mime.split("\r\n\r\n", 2).last
    assert_equal "a\r\n..\r\nMAIL FROM:<x@y>\r\n..z", body
    assert_includes mime, "Subject: =?UTF-8?B?"
    assert_equal "ann@x.com", Lyn::Mail.address_of("Ann <ann@x.com>")
  end

  # --- 13. response splitting ----------------------------------------------------------------------------------

  def test_13_header_values_cannot_split_the_response
    res = make_app.handle(req("GET", "/api/go", query: "to=https://x%0d%0aSet-Cookie:%20a=b"))
    assert_equal 302, res.status
    refute_match(/[\r\n]/, res.headers["location"])
    assert_raises(ArgumentError) { Lyn::Http::Response.new("", headers: { "x-a\r\nb" => "1" }) }
  end

  # --- 14. error messages --------------------------------------------------------------------------------------

  def test_14_internal_errors_do_not_leak_outside_dev
    logged = []
    app = make_app { |c| c.error_logger = ->(e, _r) { logged << e.message } }
    res = app.handle(req("GET", "/api/boom"))
    assert_equal 500, res.status
    assert_equal "Internal Server Error", JSON.parse(res.body_string)["error"]
    assert_equal ["secret internal detail password=hunter2"], logged

    dev = make_app { |c| c.hot_reload = true }
    assert_includes dev.handle(req("GET", "/api/boom")).body_string, "secret internal detail"
  end

  # --- 15. session middleware ----------------------------------------------------------------------------------

  def test_15_session_middleware_sets_user_for_rpc
    Lyn::Auth.secret = "x" * 32
    app = make_app
    app.use(Lyn::Auth.session_middleware)
    token = Lyn::Auth.encode_session({ "id" => 1, "role" => "admin" })
    res = rpc(app, "admin_only", headers: { "Cookie" => "lyn_session=#{token}" })
    assert_equal 200, res.status
    assert_equal "secret", JSON.parse(res.body_string)["result"]
    assert_equal 401, rpc(app, "admin_only").status
  end

  # --- 16. service signatures ----------------------------------------------------------------------------------

  def test_16_service_signatures_expire_and_are_enforced
    body = '{"fn":"limited","args":[]}'
    sig = Lyn::Service.sign(body, "svc-secret")
    assert_match(/\At=\d+,n=\h{32},v1=\h{64}\z/, sig)
    assert Lyn::Service.verify_signature(body, sig, "svc-secret")
    refute Lyn::Service.verify_signature(body + " ", sig, "svc-secret")
    refute Lyn::Service.verify_signature(body, sig, "other")
    old = Lyn::Service.sign(body, "svc-secret", ts: Time.now.to_i - 3600)
    refute Lyn::Service.verify_signature(body, old, "svc-secret"), "a captured call can't be replayed an hour later"

    app = make_app { |c| c.service_secret = "svc-secret" }
    headers = { "Content-Type" => "application/json", "X-Lyn-Rpc" => "1" }
    signed = app.handle(req("POST", "/_lyn/rpc", headers: headers.merge("X-Lyn-Service-Sig" => Lyn::Service.sign(body, "svc-secret")), body: body))
    assert_equal 200, signed.status
    replayed = app.handle(req("POST", "/_lyn/rpc", headers: headers.merge("X-Lyn-Service-Sig" => old), body: body))
    assert_equal 401, replayed.status
    assert_equal 200, app.handle(req("POST", "/_lyn/rpc", headers: headers, body: body)).status, "unsigned allowed unless required"

    strict = make_app do |c|
      c.service_secret = "svc-secret"
      c.require_service_signature = true
    end
    assert_equal 401, strict.handle(req("POST", "/_lyn/rpc", headers: headers, body: body)).status
  end

  # --- 17. size limits -----------------------------------------------------------------------------------------

  def test_17_body_size_limit
    app = make_app { |c| c.max_body_bytes = 100 }
    status, = app.call(rack_env("POST", "/api/profile", headers: { "CONTENT_LENGTH" => "50000000000" }))
    assert_equal 413, status
    status, = app.call(rack_env("POST", "/api/profile", headers: { "Content-Type" => "application/x-www-form-urlencoded" },
                                                        body: "name=#{'a' * 200}"))
    assert_equal 413, status, "a body without Content-Length is cut off too"
    status, = app.call(rack_env("POST", "/api/profile", headers: { "Content-Type" => "application/x-www-form-urlencoded" },
                                                        body: "name=ok"))
    assert_equal 200, status
  end

  def test_17_dev_server_limits
    app = make_app { |c| c.max_body_bytes = 1024 }
    server = Lyn::Http::DevServer.new(app, host: "127.0.0.1", port: 0)
    thread = Thread.new { capture_io { server.start } }
    sleep 0.05 until server.instance_variable_get(:@running)
    port = server.port

    big = raw_http(port, "POST /api/profile HTTP/1.1\r\nHost: x\r\nContent-Length: 50000000000\r\n\r\n")
    assert_match(/\AHTTP\/1.1 413/, big)

    many = raw_http(port, "GET / HTTP/1.1\r\n" + (1..150).map { |i| "X-H#{i}: v\r\n" }.join + "\r\n")
    assert_match(/\AHTTP\/1.1 431/, many)

    long = raw_http(port, "GET /#{'a' * 9000} HTTP/1.1\r\n\r\n")
    assert_match(/\AHTTP\/1.1 431/, long)

    redirect = raw_http(port, "GET /api/go?to=https://x%0d%0aSet-Cookie:%20a=b HTTP/1.1\r\nHost: x\r\n\r\n")
    refute_match(/^Set-Cookie: a=b/i, redirect)
    boom = raw_http(port, "GET /api/boom HTTP/1.1\r\nHost: x\r\n\r\n")
    refute_includes boom, "hunter2"
  ensure
    server&.stop
    thread&.join(2)
  end

  # --- 18. RPC cross-site check is covered by test_10; docs are checked here -------------------------------------

  def test_18_docs_do_not_claim_rails_csrf_validation
    docs = Dir[File.expand_path("../docs/*.md", __dir__)].map { |f| File.read(f) }.join
    refute_match(/validates Rails CSRF tokens/, docs)
    refute_match(/inheriting Rails CSRF/, docs)
  end

  # --- 19. other hardening -------------------------------------------------------------------------------------

  def test_19_static_files_hide_dotfiles_and_symlinks
    pub = File.join(@dir, "public")
    File.write(File.join(pub, ".env"), "SECRET=1")
    FileUtils.mkdir_p(File.join(pub, ".git"))
    File.write(File.join(pub, ".git/config"), "[core]")
    FileUtils.mkdir_p(File.join(pub, ".well-known"))
    File.write(File.join(pub, ".well-known/security.txt"), "Contact: x")
    File.write(File.join(@dir, "outside.txt"), "outside")
    File.symlink(File.join(@dir, "outside.txt"), File.join(pub, "link.txt"))
    File.write(File.join(pub, "ok.txt"), "fine")

    app = make_app
    assert_equal 404, app.handle(req("GET", "/.env")).status
    assert_equal 404, app.handle(req("GET", "/.git/config")).status
    assert_equal 404, app.handle(req("GET", "/link.txt")).status
    assert_equal 200, app.handle(req("GET", "/.well-known/security.txt")).status
    assert_equal "fine", app.handle(req("GET", "/ok.txt")).body_string
  end

  def test_19_csrf_cookie_flags_and_values
    app = make_app
    page = app.handle(req("GET", "/links"))
    cookie = page.headers["set-cookie"]
    assert_includes cookie, "HttpOnly"
    assert_includes cookie, "SameSite=Lax"

    bad = app.handle(req("GET", "/links", headers: { "Cookie" => "_lyn_csrf=\"><script>x</script>" }))
    refute_includes bad.body_string, "<script>x</script>"
    assert_match(/_lyn_csrf=\h{32}/, bad.headers["set-cookie"])

    good_token = "a" * 32
    kept = app.handle(req("GET", "/links", headers: { "Cookie" => "_lyn_csrf=#{good_token}" }))
    assert_nil kept.headers["set-cookie"]
    assert_includes kept.body_string, good_token

    https = req("GET", "/links")
    https.env["HTTPS"] = "on"
    assert_includes app.handle(https).headers["set-cookie"], "Secure"
  end

  def test_19_script_escaping
    json = Lyn::Runtime::ComponentContext.script_json({ "a" => "</SCRIPT ><!--x&\u2028" })
    refute_match(/[<>&\u2028]/, json)
    assert_equal({ "a" => "</SCRIPT ><!--x&\u2028" }, JSON.parse(json))
  end

  def test_19_upload_names_and_signatures
    f = Lyn::Http::UploadedFile.new(field_name: "f", filename: "C:\\Users\\x\\..\\evil\0.php", content_type: "image/png", bytes: "<?php")
    assert_equal "evil.php", f.filename
    assert_raises(Lyn::ValidationError) { f.validate!(mimes: ["image/png"]) }
    png = Lyn::Http::UploadedFile.new(field_name: "f", filename: "a.png", content_type: "image/png", bytes: "\x89PNG\r\n\x1A\n....")
    assert_same png, png.validate!(mimes: ["image/png"])
    txt = Lyn::Http::UploadedFile.new(field_name: "f", filename: "a.txt", content_type: "text/plain", bytes: "anything")
    assert_same txt, txt.validate!(mimes: ["text/plain"])
  end

  # A file named in Japanese lost its whole name, and with it the extension: "unsupported file extension"
  def test_a_form_with_names_that_are_not_ascii
    part = ->(disposition, data) { "--xy\r\nContent-Disposition: form-data; #{disposition}\r\n\r\n".b + data.b + "\r\n".b }
    body = part.('name="titré"', "hé") + part.('name="photo"; filename="写真.png"', "\x89PNG\r\n\x1A\n") +
           part.('filename="résumé.pdf"; name="cv"', "%PDF-1") + part.('name="latin"', "caf\xE9") + "--xy\r\nContent-Type: text/plain\r\n\r\nno name\r\n--xy--\r\n"
    form = Lyn::Http::Request.build(method: "POST", path: "/", headers: { "content-type" => "multipart/form-data; boundary=xy" }, body: body)
    assert_equal({ "titré" => "hé", "latin" => "caf\u{FFFD}" }, form.params)
    assert_equal({ "photo" => "写真.png", "cv" => "résumé.pdf" }, form.files.transform_values(&:filename))
    form.file("photo").validate!(extensions: %w[png])
  end

  # Revoked tokens: a list that can't be read must not mean "nothing is on it"
  def test_a_revoked_token_stays_out_when_the_list_cannot_be_read
    dir = Dir.mktmpdir
    Lyn::Cache.use(Lyn::Cache::FileStore.new(dir))
    gone, good = Array.new(2) { Lyn::Auth.sign_token({ "id" => 1 }, purpose: "api") }
    assert Lyn::Auth.revoke_token(gone)
    assert_nil Lyn::Auth.verify_token(gone, purpose: "api")
    list = Dir.glob("#{dir}/*.cache").first
    ["", "{", "null", "5", "[]", '"true"', "{}", '{"expires_at": null}'].each do |damaged| # (as a power cut can leave it)
      File.write(list, damaged)
      assert_nil Lyn::Auth.verify_token(gone, purpose: "api"), damaged
      assert_nil Lyn::Cache.get("lyn:revoked:#{Lyn::Auth.send(:token_claims, gone)["_jti"]}"), "an ordinary look finds nothing"
    end
    assert_equal 1, Lyn::Auth.verify_token(good, purpose: "api")["id"]
    # Redis that hangs up: no answer isn't "there is no such key"
    ["", "$4\r\ntr"].each do |answer|
      server = TCPServer.new("127.0.0.1", 0)
      thread = Thread.new { server.accept.then { |io| io.readpartial(1000); io.write(answer); io.close } }
      Lyn::Cache.use(Lyn::Cache::RedisStore.new(port: server.addr[1]))
      assert_nil Lyn::Auth.verify_token(good, purpose: "api"), answer
      thread.join
      server.close
    end
  ensure
    Lyn::Cache.reset!
    FileUtils.remove_entry(dir)
  end

  def test_19_live_channel_cap_and_security_headers
    app = make_app
    many = (1..65).map { |i| "c#{i}" }.join(",")
    assert_equal 400, app.handle(req("GET", "/_lyn/live", query: "channels=#{many}")).status
    res = app.handle(req("GET", "/_lyn/live", query: "channels=a,b"))
    assert_equal 200, res.status
    assert_equal "nosniff", res.headers["x-content-type-options"]
    assert_equal "SAMEORIGIN", app.handle(req("GET", "/links")).headers["x-frame-options"]
  end

  def test_19_sse_stream_body_is_streamed
    Lyn::Live.channel("tasks") { true }
    res = make_app.handle(req("GET", "/_lyn/live", query: "channels=tasks&stream=1"))
    assert_equal "text/event-stream; charset=utf-8", res.headers["content-type"]
    assert_kind_of Enumerator, res.body
  end

  private

  def raw_http(port, request)
    sock = TCPSocket.new("127.0.0.1", port)
    sock.write(request)
    sock.close_write
    sock.read.to_s
  rescue Errno::ECONNRESET, Errno::EPIPE
    ""
  ensure
    sock&.close
  end
end
