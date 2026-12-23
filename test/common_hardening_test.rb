# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "socket"
require "stringio"
require_relative "../lib/lyn_ruby"
require_relative "../lib/lyn/cli"
require_relative "support/clean_env"

# Regression tests for feedback/hardening-baseline.md (the cross-port hardening baseline, H-01..H-35).
# Each test names the item it covers.
class CommonHardeningTest < Minitest::Test
  include CleanEnv

  ENV_KEYS = %w[LYN_APP_SECRET RACK_ENV RAILS_ENV APP_ENV LYN_ENV LYN_SERVICE_SECRET].freeze

  API = <<~'LYNR'
    route "/api/ping", method: "POST"
    def ping
      { "pong" => true }
    end

    route "/api/upload", method: "POST"
    def upload(request)
      { "files" => request.files.size }
    end

    rate_limit max: 1, per: 30
    route "/api/limited", method: "GET"
    def limited
      { "ok" => true }
    end

    route "/api/boom", method: "GET"
    def boom
      raise "secret internal detail"
    end
  LYNR

  PAGES = {
    "rpcs.lynr" => <<~'LYNR',
      def add(a, b = 1)
        a + b
      end

      def greet(name:, punct: "!")
        "hi #{name}#{punct}"
      end

      def Rpcs
        r = state("")
        <div><button onClick={-> { r = add(1, 2) }}>{r}</button><button onClick={-> { r = greet(name: "x") }}>g</button></div>
      end
    LYNR
    "attrs.lynr" => <<~'LYNR',
      def Attrs(js: "alert(1)", set: "javascript:alert(1) 1x, /ok.png 2x", link: "data:image/png;base64,AAAA")
        <div onclick={js} srcdoc={js}><img srcset={set} /><a href={link}>x</a><img src={link} /></div>
      end
    LYNR
    "ctx.lynr" => <<~'LYNR',
      def Ctx
        secret = context(:billing_secret, "none")
        open = context(:theme, "light")
        n = state(0)
        <div><button onClick={-> { n = n + 1 }}>{n}</button><p>{secret}</p><p>{open}</p></div>
      end
    LYNR
    "bad_utf8.lynr" => <<~'LYNR',
      def BadUtf8(text: "x")
        t = state("caf\xE9".dup.force_encoding("BINARY").force_encoding("UTF-8"))
        <div><button onClick={-> { t = "y" }}>{t}</button></div>
      end
    LYNR
  }.freeze

  def setup
    Lyn::Runtime::LiveHub.reset!
    Lyn::Cache.reset!
    Lyn::Service.reset!
    @dir = Dir.mktmpdir("lyn_hard")
    FileUtils.mkdir_p(File.join(@dir, "ui/pages"))
    FileUtils.mkdir_p(File.join(@dir, "ui/api"))
    File.write(File.join(@dir, "ui/api/api.lynr"), API)
    PAGES.each { |name, src| File.write(File.join(@dir, "ui/pages", name), src) }
    @saved_env = ENV.to_h.slice(*ENV_KEYS)
  end

  def teardown
    FileUtils.rm_rf(@dir)
    ENV_KEYS.each { |k| ENV.delete(k) }
    @saved_env.each { |k, v| ENV[k] = v }
    Lyn::Auth.secret = nil
    Lyn::Auth.reset!
    Lyn::Runtime::ContextStore.reset_policies!
    Lyn::Db.reset!
  end

  def make_app(&blk)
    cfg = Lyn::Config.new(root: @dir)
    # Kept, not printed: a failing status assertion can show what the server raised (see server_errors)
    @server_errors = []
    cfg.error_logger = ->(err, _req) { @server_errors << "#{err.class}: #{err.message}\n  #{Array(err.backtrace).first(8).join("\n  ")}" }
    blk&.call(cfg)
    Lyn::Http::App.new(Lyn::Project.new(cfg))
  end

  def req(method, path, headers: {}, body: "", remote: "127.0.0.1")
    r = Lyn::Http::Request.build(method: method, path: path, headers: headers, body: body)
    r.env["REMOTE_ADDR"] = remote
    r
  end

  def rpc(app, fn, args = [], headers: {})
    app.handle(req("POST", "/_lyn/rpc", headers: { "Content-Type" => "application/json", "X-Lyn-Rpc" => "1" }.merge(headers),
                                        body: JSON.generate({ "fn" => fn, "args" => args })))
  end

  def production!
    ENV["LYN_ENV"] = "production"
    ENV["LYN_APP_SECRET"] = "p" * 40
  end

  # --- H-01 / H-02: dev tools and production ------------------------------------------------------------------

  def test_h01_studio_and_hmr_are_dev_and_loopback_only
    app = make_app { |c| c.hot_reload = true }
    assert_equal 200, app.handle(req("GET", "/_lyn/hmr", headers: { "Host" => "localhost:8080" })).status
    assert_equal 403, app.handle(req("GET", "/_lyn/hmr", headers: { "Host" => "localhost" }, remote: "203.0.113.5")).status
    assert_equal 403, app.handle(req("GET", "/_lyn/hmr", headers: { "Host" => "rebind.example" })).status

    production!
    cfg = Lyn::Config.new(root: @dir)
    cfg.hot_reload = true
    cfg.studio = true
    refute cfg.studio_enabled?, "Studio never runs in production"
    refute cfg.debug?, "no error details in production, even with hot reload"
  end

  def test_h01_admin_is_not_loopback_open_in_production
    production!
    app = make_app do |c|
      c.admin = true
      c.hot_reload = false
    end
    res = app.handle(req("GET", "/_lyn/admin/api/schema", headers: { "Host" => "localhost", "X-Lyn-Admin" => "1" }))
    assert_equal 403, res.status, "without auth, the admin console refuses even loopback clients in production"
  end

  def test_h02_error_details_hidden_in_production_even_with_hot_reload
    production!
    app = make_app { |c| c.hot_reload = true }
    res = app.handle(req("GET", "/api/boom"))
    assert_equal 500, res.status
    refute_includes res.body_string, "secret internal detail"
  end

  # --- H-03: signing secret -------------------------------------------------------------------------------------

  def test_h03_short_secret_refused_in_production
    ENV["LYN_ENV"] = "production"
    ENV["LYN_APP_SECRET"] = "short-secret"
    Lyn::Auth.secret = nil
    assert_raises(Lyn::Error) { Lyn::Auth.secret }
    ENV["LYN_APP_SECRET"] = "x" * 32
    assert_equal "x" * 32, Lyn::Auth.secret
  end

  # --- H-05: security headers --------------------------------------------------------------------------------------

  def test_h05_coop_and_opt_in_hsts
    app = make_app
    res = app.handle(req("GET", "/attrs"))
    assert_equal "same-origin", res.headers["cross-origin-opener-policy"]
    assert_nil res.headers["strict-transport-security"]

    hsts = make_app { |c| c.hsts = "max-age=31536000" }
    assert_nil hsts.handle(req("GET", "/attrs")).headers["strict-transport-security"], "not on plain HTTP"
    secure = req("GET", "/attrs")
    secure.env["HTTPS"] = "on"
    assert_equal "max-age=31536000", hsts.handle(secure).headers["strict-transport-security"]
  end

  # --- H-06: request limits -----------------------------------------------------------------------------------------

  def test_h06_json_body_limit_depth_and_multipart_parts
    app = make_app
    big = JSON.generate({ "fn" => "add", "args" => ["x" * (1024 * 1024 + 10)] })
    env = { "REQUEST_METHOD" => "POST", "PATH_INFO" => "/_lyn/rpc", "QUERY_STRING" => "", "REMOTE_ADDR" => "127.0.0.1",
            "CONTENT_TYPE" => "application/json", "CONTENT_LENGTH" => big.bytesize.to_s, "rack.input" => StringIO.new(big) }
    assert_equal 413, app.call(env)[0], "RPC bodies are capped at max_json_bytes (1 MiB)"
    assert_equal 10 * 1024 * 1024, Lyn::Config.new.max_body_bytes

    deep = ("[" * 200) + ("]" * 200)
    err = assert_raises(Lyn::RpcError) { Lyn::Http::Request.build(method: "POST", headers: { "Content-Type" => "application/json" }, body: deep).json }
    assert_equal [400, "Invalid JSON body: nested deeper than 64 levels"], [err.status, err.message]

    boundary = "XyZ"
    parts = (1..300).map { |i| "--#{boundary}\r\nContent-Disposition: form-data; name=\"f#{i}\"\r\n\r\nv\r\n" }.join
    body = "#{parts}--#{boundary}--\r\n"
    res = app.handle(req("POST", "/api/upload", headers: { "Content-Type" => "multipart/form-data; boundary=#{boundary}" }, body: body))
    assert_equal 413, res.status
  end

  # --- H-09: redirects --------------------------------------------------------------------------------------------

  def test_h09_redirects_stay_on_site_unless_allowed
    assert_equal "/next", Lyn::Http::Response.redirect("/next").headers["location"]
    ["https://evil.example/", "//evil.example", "/\\evil.example", " \t//evil.example", "javascript:alert(1)"].each do |url|
      assert_raises(ArgumentError, url) { Lyn::Http::Response.redirect(url) }
    end
    assert_equal "https://idp.example/x",
                 Lyn::Http::Response.redirect("https://idp.example/x", allow_external: true).headers["location"]

    # What a header is written without mustn't hide the second slash
    ["/\0/other.example", "/\t/other.example", "/\r\n/other.example", "/\x01/other.example", "\0//other.example", " \0 //other.example",
     "ht\0tps://other.example", "/\0\\other.example"].each do |url|
      assert_raises(ArgumentError, url.inspect) { Lyn::Http::Response.redirect(url) }
      assert_raises(ArgumentError, url.inspect) { Lyn::Runtime::Page.redirect(url) }
    end
    assert_equal "/caf\u00e9?q=a b", Lyn::Http::Response.redirect("/caf\u00e9?q=a b").headers["location"]
    assert_equal "/x", Lyn::Http::Response.redirect("/x\0").headers["location"], "stays on the site either way"

    Lyn::Runtime::Page.reset!
    assert_raises(ArgumentError) { Lyn::Runtime::Page.redirect("//evil.example") }
    Lyn::Runtime::Page.redirect(nil)
    Lyn::Runtime::Page.redirect("")
    assert_nil Lyn::Runtime::Page.state[:redirect], "nil / empty redirect does nothing"
  end

  # --- H-11 / H-17: tokens and sessions ------------------------------------------------------------------------------

  def test_h17_tokens_are_bound_to_a_purpose
    reset = Lyn::Auth.sign_token({ "id" => 1 }, purpose: "password_reset", ttl: 600)
    assert_equal 1, Lyn::Auth.verify_token(reset, purpose: "password_reset")["id"]
    assert_nil Lyn::Auth.decode_session(reset), "a reset token is not a session"
    session = Lyn::Auth.encode_session({ "id" => 1 })
    assert_nil Lyn::Auth.verify_token(session, purpose: "password_reset")
    assert_nil Lyn::Auth.verify_token(session, purpose: Lyn::AdminPanel::SESSION_PURPOSE), "nor an admin session"
    refute Lyn::Auth.decode_session(session).key?("_pur")

    app = make_app { |c| c.admin = true }
    tester = Lyn::Testing::AppTester.new(app)
    tester.with_header("Cookie", "#{Lyn::AdminPanel::COOKIE_NAME}=#{session}")
    assert_nil app.admin_panel.session_user(req("GET", "/", headers: { "Cookie" => "#{Lyn::AdminPanel::COOKIE_NAME}=#{session}" }))
  end

  def test_h11_logout_revokes_tokens_on_the_server
    tok = Lyn::Auth.encode_session({ "id" => 5 })
    refute_nil Lyn::Auth.decode_session(tok)
    assert Lyn::Auth.revoke_session(tok)
    assert_nil Lyn::Auth.decode_session(tok), "a copy of the cookie no longer works"

    ENV["LYN_ADMIN_PASSWORD"] = "pw-admin"
    app = make_app { |c| c.admin = true }
    hdr = { "Content-Type" => "application/json", "X-Lyn-Admin" => "1", "Host" => "localhost" }
    login = app.handle(req("POST", "/_lyn/admin/api/login", headers: hdr, body: '{"email":"admin","password":"pw-admin"}'))
    assert_equal 200, login.status
    cookie = login.headers["set-cookie"]
    assert_match(/HttpOnly/, cookie)
    assert_match(/SameSite=Lax/, cookie)
    assert_match(/Max-Age=\d+/, cookie)
    token = cookie[/=([^;]+)/, 1]
    jar = { "Cookie" => "#{Lyn::AdminPanel::COOKIE_NAME}=#{token}" }
    refute_nil app.admin_panel.session_user(req("GET", "/", headers: jar))
    app.handle(req("POST", "/_lyn/admin/api/logout", headers: hdr.merge(jar)))
    assert_nil app.admin_panel.session_user(req("GET", "/", headers: jar))
  ensure
    ENV.delete("LYN_ADMIN_PASSWORD")
  end

  def test_h11_admin_cookie_secure_in_production_and_session_follows_the_db
    Dir.mktmpdir do |dbdir|
      Lyn::Db.connect(File.join(dbdir, "u.sqlite3"))
      Lyn::Db.connection.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT, role TEXT, password_hash TEXT);")
      old_hash = Lyn::Auth.hash_password("pw", iterations: 20_000)
      Lyn::Db.connection.execute("INSERT INTO users (id, email, role, password_hash) VALUES (1, 'a@x.io', 'admin', ?);", [old_hash])
      production!
      app = make_app { |c| c.admin = true }
      app.admin(ability: "admin")
      hdr = { "Content-Type" => "application/json", "X-Lyn-Admin" => "1", "Host" => "localhost" }
      login = app.handle(req("POST", "/_lyn/admin/api/login", headers: hdr, body: '{"email":"a@x.io","password":"pw"}'))
      assert_equal 200, login.status, @server_errors.join("\n")
      assert_match(/; Secure/, login.headers["set-cookie"], "Secure in production even behind a TLS proxy")
      new_hash = Lyn::Db.table("users").where("id", 1).first["password_hash"]
      refute_equal old_hash, new_hash, "a weak hash is upgraded at login (H-15)"
      refute Lyn::Auth.needs_rehash?(new_hash)

      jar = { "Cookie" => "#{Lyn::AdminPanel::COOKIE_NAME}=#{login.headers['set-cookie'][/=([^;]+)/, 1]}" }
      assert_equal "admin", app.admin_panel.session_user(req("GET", "/", headers: jar))["role"]
      Lyn::Db.connection.execute("UPDATE users SET role = 'member' WHERE id = 1;")
      assert_equal "member", app.admin_panel.session_user(req("GET", "/", headers: jar))["role"], "role change applies at once"
      Lyn::Db.connection.execute("DELETE FROM users;")
      assert_nil app.admin_panel.session_user(req("GET", "/", headers: jar)), "a deleted account loses its session"
    end
  end

  def test_h11_auth_resolver_answer_is_final
    app = make_app { |c| c.auth_resolver = ->(_req) { nil } }
    r = req("GET", "/")
    r.user = { "id" => 9 }
    assert_nil app.send(:resolve_user, r), "a nil from the resolver means signed out"
  end

  # --- H-13: guards ---------------------------------------------------------------------------------------------------

  def test_h13_rpc_guard_set_after_project_build_applies
    app = make_app
    assert_equal 200, rpc(app, "add", [1, 2]).status
    app.project.config.rpc_guard = ->(_fn, _args, _req, _user) { false }
    assert_equal 403, rpc(app, "add", [1, 2]).status
  end

  def test_h13_context_policies_keep_values_on_the_server
    Lyn::Runtime::ContextStore.define(:billing_secret, server_only: true)
    Lyn::Runtime::ContextStore.define(:theme, allow: ["admin"])
    Lyn::Runtime::ContextStore.set(:billing_secret, "sk_live_123")
    Lyn::Runtime::ContextStore.set(:theme, "dark")
    app = make_app
    html = app.project.render_component("Ctx", {}).to_s
    state = JSON.parse(html[%r{<script type="application/json"[^>]*>(.*?)</script>}m, 1])["state"]
    assert_nil state["secret"], "server_only context never reaches the browser"
    assert_nil state["open"], "allow: [admin] keeps it from anonymous users"
    assert_includes html, "sk_live_123", "the server render still sees it"
    assert_equal "dark", Lyn::Runtime::ContextStore.client_value(:theme, "dark", user: { "role" => "admin" })
  end

  # --- H-14: rate limit ------------------------------------------------------------------------------------------------

  def test_h14_rate_limit_sends_retry_after
    app = make_app
    assert_equal 200, app.handle(req("GET", "/api/limited")).status
    res = app.handle(req("GET", "/api/limited"))
    assert_equal 429, res.status
    assert_equal "30", res.headers["retry-after"]
  end

  # --- H-15: passwords -------------------------------------------------------------------------------------------------

  def test_h15_password_hashing_parameters
    h = Lyn::Auth.hash_password("pw")
    assert_match(/\Apbkdf2\$600000\$/, h)
    assert Lyn::Auth.verify_password("pw", h)
    refute Lyn::Auth.needs_rehash?(h)
    assert Lyn::Auth.needs_rehash?(Lyn::Auth.hash_password("pw", iterations: 100_000))
    salt = "ab" * 16
    huge = "pbkdf2$2000000000$#{salt}$#{'0' * 64}"
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    refute Lyn::Auth.verify_password("pw", huge)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0, :<, 1.0, "an absurd iteration count is refused, not run"
    refute Lyn::Auth.verify_password("pw", "pbkdf2$1$#{salt}$#{'0' * 64}")
    assert_match(/\Apbkdf2\$600000\$/, Lyn::AdminPanel.dummy_hash, "unknown users cost as much as real ones")
  end

  # --- H-18: service mesh -----------------------------------------------------------------------------------------------

  def test_h18_service_signatures_are_single_use_and_bound_to_the_path
    body = '{"fn":"add","args":[1,2]}'
    sig = Lyn::Service.sign(body, "s3cret", path: "/_lyn/rpc")
    refute Lyn::Service.verify_signature(body, sig, "s3cret", path: "/other"), "bound to the path"
    refute Lyn::Service.verify_signature(body, sig, "s3cret", method: "PUT"), "bound to the method"
    assert Lyn::Service.verify_signature(body, sig, "s3cret")
    refute Lyn::Service.verify_signature(body, sig, "s3cret"), "a replay within the window is refused"
    refute Lyn::Service.verify_signature(body, "t=#{Time.now.to_i},v1=#{'0' * 64}", "s3cret"), "old format refused"

    app = make_app { |c| c.service_secret = "s3cret" }
    h = { "Content-Type" => "application/json", "X-Lyn-Rpc" => "1" }
    good = Lyn::Service.sign(body, "s3cret")
    assert_equal 200, app.handle(req("POST", "/_lyn/rpc", headers: h.merge("X-Lyn-Service-Sig" => good), body: body)).status
    assert_equal 401, app.handle(req("POST", "/_lyn/rpc", headers: h.merge("X-Lyn-Service-Sig" => good), body: body)).status
  end

  def test_h18_service_secret_read_lazily_and_split_node_refuses_without_one
    cfg = Lyn::Config.new(root: @dir)
    ENV["LYN_SERVICE_SECRET"] = "from-bootstrap"
    assert_equal "from-bootstrap", cfg.service_secret, "a secret loaded after Config.new still counts"
    ENV.delete("LYN_SERVICE_SECRET")
    production!
    out, err = capture_io { @code = Lyn::Cli.new(["serve", @dir, "--split=billing", "--port=0"]).run }
    assert_equal 1, @code
    assert_includes out + err, "refusing to start"
  end

  # --- H-21: mass assignment ----------------------------------------------------------------------------------------------

  def test_h21_model_mass_assignment_is_closed_by_default
    Dir.mktmpdir do |dbdir|
      Lyn::Db.connect(File.join(dbdir, "m.sqlite3"))
      Lyn::Db.connection.execute("CREATE TABLE accounts (id INTEGER PRIMARY KEY, name TEXT, role TEXT);")
      open_model = Class.new(Lyn::Db::Model) { table_name "accounts" }
      assert_raises(Lyn::Db::Error) { open_model.create(name: "a") }

      fill = Class.new(Lyn::Db::Model) do
        table_name "accounts"
        fillable :name
      end
      row = fill.create("name" => "bob", "role" => "admin")
      assert_nil row["role"]

      guard = Class.new(Lyn::Db::Model) do
        table_name "accounts"
        guarded :role
      end
      row = guard.create("name" => "eve", " ROLE" => "admin", "ro-le" => "admin")
      assert_nil row["role"], "guarded names are compared as SQL reads them"
    end
  end

  # --- H-22: SQL -------------------------------------------------------------------------------------------------------------

  def test_h22_null_operators_and_sqlite_transactions
    Dir.mktmpdir do |dbdir|
      db = Lyn::Db.connect(File.join(dbdir, "t.sqlite3"))
      db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT);")
      db.execute("INSERT INTO t (v) VALUES (NULL), ('a');")
      assert_equal 1, db.table("t").where("v", nil).count
      assert_equal 1, db.table("t").where("v", "!=", nil).count
      assert_raises(Lyn::Db::Error) { db.table("t").where("v", "REGEXP", "a") }

      assert_raises(Lyn::Db::Error) do
        db.transaction do |tx|
          tx.execute("INSERT INTO t (v) VALUES ('b');")
          tx.execute("INSERT INTO nope (v) VALUES ('c');")
        end
      end
      assert_equal 2, db.table("t").count, "a failing statement rolls back the whole transaction"
      assert_raises(RuntimeError) do
        db.transaction do |tx|
          tx.execute("INSERT INTO t (v) VALUES ('d');")
          raise "app error"
        end
      end
      assert_equal 2, db.table("t").count, "a block that raises writes nothing"
      db.transaction { |tx| tx.table("t").insert({ "v" => "e" }) }
      assert_equal 3, db.table("t").count

      ran = Lyn::Db::Migrator.new(db).run([["001_bad", "CREATE TABLE x (id INTEGER); INSERT INTO missing VALUES (1);"]]) rescue :failed
      assert_equal :failed, ran
      assert_empty db.query("SELECT name FROM sqlite_master WHERE name = 'x';"), "a failed migration leaves nothing"
      assert_empty db.query("SELECT name FROM _lyn_migrations;")
    end
  end

  # --- H-23: validation ---------------------------------------------------------------------------------------------------

  def test_h23_numeric_rules_and_unknown_rules
    v = Object.new.extend(Lyn::Runtime::Helpers)
    err = assert_raises(Lyn::ValidationError) { v.validate({ "n" => "999" }, { n: "integer|min:1|max:10" }) }
    assert_equal ["must be at most 10"], err.errors["n"]
    assert_equal({ "n" => "7" }, v.validate({ "n" => "7" }, { n: "integer|min:1|max:10" }))
    assert_raises(Lyn::ValidationError) { v.validate({ "age" => "17" }, { age: "integer|min:18" }) }
    assert_equal({ "s" => "abc" }, v.validate({ "s" => "abc" }, { s: "string|max:5" }))
    assert_raises(ArgumentError) { v.validate({ "a" => "x" }, { a: "requird" }) }
  end

  # --- H-24: RPC arguments ----------------------------------------------------------------------------------------------------

  def test_h24_undeclared_rpc_arguments_are_refused
    app = make_app
    assert_equal 3, JSON.parse(rpc(app, "add", [1, 2]).body_string)["result"]
    assert_equal 400, rpc(app, "add", [1, 2, 3]).status
    assert_equal 400, rpc(app, "add", { "a" => 1, "evil" => 2 }).status
    assert_equal "hi x!", JSON.parse(rpc(app, "greet", [{ "name" => "x" }]).body_string)["result"]
    assert_equal 400, rpc(app, "greet", [{ "name" => "x", "admin" => true }]).status
  end

  # --- H-25: URL and script attributes -----------------------------------------------------------------------------------------

  def test_h25_script_attributes_srcset_and_data_urls
    html = make_app.project.render_component("Attrs", {}).to_s
    refute_includes html, "onclick"
    refute_includes html, "srcdoc"
    assert_includes html, 'srcset="about:blank 1x, /ok.png 2x"'
    assert_includes html, 'href="about:blank"', "data: is not a link target"
    assert_includes html, 'src="data:image/png;base64,AAAA"', "data:image is fine as an image"
    assert_equal "about:blank", Lyn::Runtime::RawHtml.safe_url("data:image/svg+xml,<svg onload=alert(1)>")
    assert_equal "", Lyn::Runtime::RawHtml.attr("onmouseover", "alert(1)")
    js = make_app.project.compiled_files.values.map(&:js_code).join
    refute_match(/"onclick"|"srcdoc"/, js)
  end

  # --- H-27: island JSON ----------------------------------------------------------------------------------------------------------

  def test_h27_invalid_utf8_in_state_does_not_500
    res = make_app.handle(req("GET", "/bad-utf8"))
    assert_equal 200, res.status
    assert_includes res.body_string.force_encoding("UTF-8"), "caf�"
  end

  # --- H-28: SMTP --------------------------------------------------------------------------------------------------------------------

  def with_tcp_server(handler)
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      client = server.accept
      handler.call(client)
    rescue IOError, Errno::EBADF, Errno::EPIPE, Errno::ECONNRESET
      nil
    ensure
      client&.close rescue nil
    end
    yield server.addr[1]
  ensure
    server&.close rescue nil
    thread&.join(2)
  end

  def test_h28_smtp_needs_tls_for_auth_and_never_downgrades
    msg = Lyn::Mail::Message.new(to: "a@b.io", from: "x@y.io", subject: "s", text: "t")
    plain_auth = Lyn::Mail::SmtpDriver.new(port: 1, username: "u", password: "p")
    assert_raises(Lyn::Error) { plain_auth.deliver(msg) }

    no_starttls = lambda do |sock|
      sock.write("220 hi\r\n")
      sock.gets
      sock.write("250-x\r\n250 AUTH PLAIN\r\n")
      sock.gets
    end
    with_tcp_server(no_starttls) do |port|
      smtp = Lyn::Mail::SmtpDriver.new(port: port, tls: :starttls, username: "u", password: "p")
      err = assert_raises(Lyn::Error) { smtp.deliver(msg) }
      assert_includes err.message, "STARTTLS"
    end

    mime = Lyn::Mail::SmtpDriver.new.send(:build_mime, Lyn::Mail::Message.new(
      to: ["a@evil.io, Bob <bob@x.io>"], from: "App <app@x.io>", subject: "s", text: "t"
    ))
    assert_includes mime, %(To: "a@evil.io, Bob" <bob@x.io>)
  end

  # --- H-29: uploads ---------------------------------------------------------------------------------------------------------------

  def test_h29_upload_extension_from_content
    png = "\x89PNG\r\n\x1A\n".b + "rest"
    assert_equal "htaccess", Lyn::Http::UploadedFile.clean_filename(".htaccess")
    assert_equal "upload", Lyn::Http::UploadedFile.clean_filename("..")
    f = Lyn::Http::UploadedFile.new(field_name: "f", filename: "shell.php", content_type: "image/png", bytes: png)
    assert_equal "png", f.safe_extension
    fake = Lyn::Http::UploadedFile.new(field_name: "f", filename: "x.png", content_type: "image/png", bytes: "<?php")
    assert_equal "bin", fake.safe_extension
    assert_raises(Lyn::ValidationError) { fake.validate!(extensions: %w[png]) }
    Dir.mktmpdir do |root|
      key = f.store(Lyn::Storage::LocalDisk.new(root: root), "avatars")
      assert_match(%r{\Aavatars/\h{32}\.png\z}, key)
    end
  end

  # --- H-30 / H-31: storage ---------------------------------------------------------------------------------------------------------

  def test_h30_storage_symlinks_and_file_modes
    Dir.mktmpdir do |root|
      outside = Dir.mktmpdir
      File.symlink(outside, File.join(root, "link"))
      disk = Lyn::Storage::LocalDisk.new(root: root)
      assert_raises(ArgumentError) { disk.put("link/x.txt", "data") }
      refute File.exist?(File.join(outside, "x.txt"))
      FileUtils.rm_rf(outside)

      store = Lyn::Cache::FileStore.new(File.join(root, "cache"))
      store.put("k", "v")
      assert_equal 0o700, File.stat(File.join(root, "cache")).mode & 0o777
      assert_equal 0o600, File.stat(Dir.glob(File.join(root, "cache", "*.cache")).first).mode & 0o777

      q = Lyn::Queue::Manager.new(storage_dir: File.join(root, "jobs"))
      q.define("noop") { |_p| nil }
      q.dispatch("noop", {})
      assert_equal 0o700, File.stat(File.join(root, "jobs")).mode & 0o777
      assert_equal 0o600, File.stat(Dir.glob(File.join(root, "jobs", "*.json")).first).mode & 0o777
    end
  end

  def test_h31_s3_keys_cannot_leave_the_bucket
    s3 = Lyn::Storage::S3Disk.new(bucket: "b", access_key: "a", secret_key: "s", endpoint: "https://minio.local/b")
    assert_raises(ArgumentError) { s3.signed_url("../other/x") }
    assert_includes s3.signed_url("a?b#c"), "/b/a%3Fb%23c?"
  end

  # --- H-32..H-34: repo hygiene ------------------------------------------------------------------------------------------------------

  def test_h32_to_h34_repo_hygiene
    root = File.expand_path("..", __dir__)
    assert_includes File.read(File.join(root, "SECURITY.md")), "security/advisories/new"
    dep = File.read(File.join(root, ".github/dependabot.yml"))
    assert_includes dep, "bundler"
    assert_includes dep, "npm"
    ignore = File.read(File.join(root, ".gitignore")).lines.map(&:strip)
    %w[.env .env.* *.pem *.key coverage/].each { |pat| assert_includes ignore, pat }
  end
end
