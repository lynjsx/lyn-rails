# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "stringio"
require_relative "../lib/lyn_ruby"

class AdminPanelTest < Minitest::Test
  TASKBOARD_DIR = File.expand_path("../examples/taskboard", __dir__)

  def setup
    Lyn.reset!
    Lyn::AdminPanel.reset_rate_limits!
    @saved_env = {}
    %w[
      LYN_ENV APP_ENV RAILS_ENV RACK_ENV
      LYN_ADMIN_USER LYN_ADMIN_EMAIL LYN_ADMIN_PASSWORD LYN_ADMIN_PASSWORD_HASH LYN_ADMIN_HOSTS
    ].each do |k|
      @saved_env[k] = ENV[k]
      ENV.delete(k)
    end
  end

  def teardown
    @saved_env.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    Lyn.reset!
    Lyn::AdminPanel.reset_rate_limits!
  end

  def make_project(dir, files)
    FileUtils.mkdir_p(File.join(dir, "ui/pages"))
    FileUtils.mkdir_p(File.join(dir, "ui/api"))
    File.write(File.join(dir, "lyn.json"), JSON.generate(
      "sources" => ["ui"],
      "pages" => "ui/pages",
      "navigation" => "ssr"
    ))
    files.each do |rel, content|
      path = File.join(dir, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, content)
    end
  end

  def admin_get(app, path, headers: {}, remote_addr: "127.0.0.1", query: {})
    h = { "Host" => "127.0.0.1:4567", "X-Lyn-Admin" => "1" }.merge(headers)
    req = Lyn::Http::Request.build(method: "GET", path: path, query: query, headers: h, remote_addr: remote_addr)
    app.handle(req)
  end

  def admin_post(app, path, payload = {}, headers: {}, remote_addr: "127.0.0.1")
    h = {
      "Host" => "127.0.0.1:4567",
      "Origin" => "http://127.0.0.1:4567",
      "Content-Type" => "application/json",
      "X-Lyn-Admin" => "1"
    }.merge(headers)
    req = Lyn::Http::Request.build(
      method: "POST",
      path: path,
      headers: h,
      body: JSON.generate(payload),
      remote_addr: remote_addr
    )
    app.handle(req)
  end

  def extract_cookie(res, name = Lyn::AdminPanel::COOKIE_NAME)
    raw = res.headers["set-cookie"].to_s
    m = raw.match(/#{Regexp.escape(name)}=([^;]+)/)
    m ? "#{name}=#{m[1]}" : nil
  end

  def test_admin_type_validation_rejects_unknown_type
    assert_raises(ArgumentError) { Lyn::Admin.new(group: "Ops", type: "invalid_panel_type") }
    assert_raises(ArgumentError) { Lyn::Admin.group("   ") }
    assert_raises(ArgumentError) { Lyn::Admin.register("bad_item") }

    meta = Lyn::Admin.new(group: "Users", type: Lyn::Admin::IMPORT, columns: %w[name email])
    assert_equal "import", meta.type
    assert_equal %w[name email], meta.columns
  end

  def test_admin_disabled_by_default_when_not_in_dev_and_not_configured
    Dir.mktmpdir do |dir|
      make_project(dir, "ui/pages/index.lynr" => "def Index\n  <p>Hi</p>\nend\n")
      app = Lyn::Http::App.from_config(dir, hot: false)
      refute app.admin_enabled?
      res = app.handle(Lyn::Http::Request.build(method: "GET", path: "/_lyn/admin"))
      assert_equal 404, res.status
    end
  end

  def test_admin_auto_enabled_in_dev_serves_svg_only_studio_matched_spa_with_docs_dock_and_rbac_fix
    Dir.mktmpdir do |dir|
      make_project(dir, "ui/pages/index.lynr" => "def Index\n  <p>Hi</p>\nend\n")
      app = Lyn::Http::App.from_config(dir, hot: true)
      assert app.admin_enabled?

      req = Lyn::Http::Request.build(method: "GET", path: "/_lyn/admin", headers: { "Host" => "127.0.0.1:4567" }, remote_addr: "127.0.0.1")
      res = app.handle(req)
      assert_equal 200, res.status
      html = res.body_string

      # Security headers
      assert_equal "no-store", res.headers["cache-control"]
      assert_equal "DENY", res.headers["x-frame-options"]
      assert_includes res.headers["content-security-policy"], "frame-ancestors 'none'"
      assert_equal "same-origin", res.headers["cross-origin-resource-policy"]
      assert_equal "no-referrer", res.headers["referrer-policy"]

      # Studio-matching shell, theme, and SVG-only UI
      assert_includes html, "lyn_studio_theme"
      assert_includes html, "php-mark"
      assert_includes html, "toggle-theme"
      assert_includes html, "toggle-sidebar"
      assert_includes html, "X-Lyn-Admin"
      assert_includes html, "jsArg"
      assert_includes html, '<svg class="ico"'

      # Docs topbar, fixed sidebar dock, all 9 guides, contextual Tab Docs, RBAC auto-select fix
      assert_includes html, "btn-docs"
      assert_includes html, 'data-tab="docs"'
      assert_includes html, "renderDocs"
      assert_includes html, "renderSidebar"
      assert_includes html, "side-docs-head"
      assert_includes html, "side-docs-list"
      assert_includes html, "renderGroupDocsCard"
      assert_includes html, "btn-tab-docs"
      assert_includes html, "rbacCreateRole"
      assert_includes html, "if (activeRole && !rbacLoading) rbacSelectedRoleId = activeRole.id;"
      %w[quickstart discovery attributes groups types fields csv rbac security].each do |sec|
        assert_includes html, "id: '#{sec}'"
      end

      # Zero emojis and zero Unicode UI glyphs (only ASCII + em-dash prose allowed)
      forbidden_non_ascii = html.each_char.select { |ch| ch.ord > 127 && ch != "—" }.uniq
      assert_empty forbidden_non_ascii, "Found forbidden non-ASCII/emoji/glyph chars in admin HTML: #{forbidden_non_ascii.inspect}"
      refute_includes html, ".lynrb", "Must use .lynr extension, never .lynrb"
    end
  end

  def test_admin_api_security_checks_csrf_header_origin_host_and_loopback
    Dir.mktmpdir do |dir|
      make_project(dir, "ui/pages/index.lynr" => "def Index\n  <p>Hi</p>\nend\n")
      app = Lyn::Http::App.from_config(dir, hot: true)

      # 1. Missing X-Lyn-Admin header -> 403
      r1 = app.handle(Lyn::Http::Request.build(method: "GET", path: "/_lyn/admin/api/schema", headers: { "Host" => "127.0.0.1:4567" }, remote_addr: "127.0.0.1"))
      assert_equal 403, r1.status

      # 2. Cross-site Sec-Fetch-Site -> 403
      r2 = admin_get(app, "/_lyn/admin/api/schema", headers: { "Sec-Fetch-Site" => "cross-site" })
      assert_equal 403, r2.status

      # 3. Cross-origin Origin header -> 403
      r3 = admin_post(app, "/_lyn/admin/api/invoke", { "id" => "x" }, headers: { "Origin" => "https://evil.example" })
      assert_equal 403, r3.status

      # 4. Untrusted Host header -> 403
      r4 = admin_get(app, "/_lyn/admin/api/schema", headers: { "Host" => "evil.example:4567" })
      assert_equal 403, r4.status

      # 5. Non-loopback client IP in dev-loopback mode -> 403
      r5 = admin_get(app, "/_lyn/admin/api/schema", remote_addr: "203.0.113.42")
      assert_equal 403, r5.status

      # 6. Valid loopback + X-Lyn-Admin -> 200
      r6 = admin_get(app, "/_lyn/admin/api/schema")
      assert_equal 200, r6.status
      assert_equal true, JSON.parse(r6.body_string)["ok"]
    end
  end

  def test_discovery_across_all_4_sources_convention_inference_and_invoke
    Dir.mktmpdir do |dir|
      make_project(dir, {
        "ui/pages/index.lynr" => <<~'LYNR',
          def public_ping
            "pong"
          end

          # Public RPC explicitly exposed to Admin Console
          admin group: "System", type: Lyn::Admin::ACTION, title: "Broadcast Ping"
          def admin_broadcast(message = "hello")
            { "sent" => message }
          end

          def Index
            msg = state("")
            return (
              <div>
                <button onClick={-> { msg = public_ping() }}>Ping</button>
                <button onClick={-> { msg = admin_broadcast("hi")["sent"] }}>Broadcast</button>
              </div>
            )
          end
        LYNR
        "ui/api/admin.lynr" => <<~'LYNR',
          # Overview metrics summary from doc comment
          route "/api/admin/metrics", method: "GET"
          admin group: "Overview", type: Lyn::Admin::STATS, order: 1
          def fetch_metrics
            { "active_users" => 42, "healthy" => true }
          end

          # Convention-discovered endpoint (no admin macro)
          route "/api/admin/reports/list", method: "GET"
          def list_reports(limit = 10)
            [{ "id" => 1, "limit" => limit.to_i }]
          end

          # Hidden endpoint even though under /api/admin
          route "/api/admin/secret_internal", method: "GET"
          admin hidden: true
          def secret_internal
            { "hidden" => true }
          end

          # Admin-only plain .lynr function (NOT on public /_lyn/rpc!)
          admin group: "Users", type: Lyn::Admin::FORM, title: "Invite Member", fields: { role: { type: "select", options: %w[member lead admin] } }
          def invite_member(email, role = "member", request = nil)
            clean = validate({ email: email.to_s.strip }, email: "required|email")
            { "invited" => clean["email"], "role" => role, "ip" => request&.remote_ip }
          end

          # CSV Import endpoint with multipart coercion
          route "/api/admin/users/import", method: "POST"
          admin group: "Users", type: Lyn::Admin::IMPORT, title: "Import Users CSV", columns: %w[name email role], fields: { dry_run: { type: "checkbox", default: false } }
          def import_users_csv(file = nil, dry_run = false)
            content = file.is_a?(Lyn::Http::UploadedFile) ? file.read : ""
            { "dry_run" => dry_run, "bytes" => content.bytesize }
          end
        LYNR
      })

      Lyn::Admin.group("Overview", icon: "dashboard", order: 1, description: "System KPIs")
      Lyn::Admin.register("flush_cache", group: "System", type: Lyn::Admin::ACTION, title: "Flush Cache", danger: true, confirm: "Flush now?") do |scope = "all"|
        { "flushed" => scope }
      end

      app = Lyn::Http::App.from_config(dir, hot: true)
      schema_res = admin_get(app, "/_lyn/admin/api/schema")
      assert_equal 200, schema_res.status
      schema = JSON.parse(schema_res.body_string)

      ids = schema["items"].map { |i| i["id"] }
      assert_includes ids, "endpoint:GET:/api/admin/metrics"
      assert_includes ids, "endpoint:GET:/api/admin/reports/list"
      assert_includes ids, "endpoint:POST:/api/admin/users/import"
      assert_includes ids, "rpc:admin_broadcast"
      assert_includes ids, "admin_rpc:invite_member"
      assert_includes ids, "registered:flush_cache"

      # Non-admin public RPC and hidden endpoint are excluded
      refute_includes ids, "rpc:public_ping"
      refute_includes ids, "endpoint:GET:/api/admin/secret_internal"

      # Check doc comment, convention inference, select override, request param skipped, import upload flag
      metrics = schema["items"].find { |i| i["id"] == "endpoint:GET:/api/admin/metrics" }
      assert_equal "stats", metrics["type"]
      assert_includes metrics["description"], "Overview metrics summary"

      reports = schema["items"].find { |i| i["id"] == "endpoint:GET:/api/admin/reports/list" }
      assert_equal "Reports", reports["group"]
      assert_equal "table", reports["type"]
      assert_equal "convention", reports["discovery"]

      invite = schema["items"].find { |i| i["id"] == "admin_rpc:invite_member" }
      param_names = invite["params"].map { |p| p["name"] }
      assert_equal %w[email role], param_names, "request parameter must be auto-injected and hidden from UI params"
      role_param = invite["params"].find { |p| p["name"] == "role" }
      assert_equal "select", role_param["input"]
      assert_equal %w[member lead admin], role_param["options"].map { |o| o["value"] }

      csv_item = schema["items"].find { |i| i["id"] == "endpoint:POST:/api/admin/users/import" }
      assert_equal "import", csv_item["type"]
      assert_equal true, csv_item["hasUpload"]
      assert_equal %w[name email role], csv_item["columns"]

      # Admin-only function MUST NOT be callable on public /_lyn/rpc!
      pub_rpc = app.handle(Lyn::Http::Request.build(
        method: "POST",
        path: "/_lyn/rpc",
        headers: { "Content-Type" => "application/json", "X-Lyn-Rpc" => "1" },
        body: JSON.generate({ "fn" => "invite_member", "args" => ["a@b.com"] })
      ))
      assert_equal 404, pub_rpc.status

      # Public RPC with named args works via /_lyn/rpc too
      pub_ok = app.handle(Lyn::Http::Request.build(
        method: "POST",
        path: "/_lyn/rpc",
        headers: { "Content-Type" => "application/json", "X-Lyn-Rpc" => "1" },
        body: JSON.generate({ "fn" => "admin_broadcast", "args" => { "message" => "from-admin" } })
      ))
      assert_equal 200, pub_ok.status
      assert_equal({ "sent" => "from-admin" }, JSON.parse(pub_ok.body_string)["result"])

      # /api/invoke: 405 on GET, 404 on unknown id, 422 on validation error, 200 with request injected, 200 registered callable
      assert_equal 405, admin_get(app, "/_lyn/admin/api/invoke").status
      assert_equal 404, admin_post(app, "/_lyn/admin/api/invoke", { "id" => "admin_rpc:missing" }).status

      bad = admin_post(app, "/_lyn/admin/api/invoke", { "id" => "admin_rpc:invite_member", "args" => { "email" => "not-an-email" } })
      assert_equal 422, bad.status
      bad_json = JSON.parse(bad.body_string)
      assert_equal false, bad_json["ok"]
      assert bad_json["errors"].key?("email")

      good = admin_post(app, "/_lyn/admin/api/invoke", { "id" => "admin_rpc:invite_member", "args" => { "email" => "ada@example.com", "role" => "admin" } })
      assert_equal 200, good.status
      good_res = JSON.parse(good.body_string)["result"]
      assert_equal "ada@example.com", good_res["invited"]
      assert_equal "admin", good_res["role"]
      assert_equal "127.0.0.1", good_res["ip"]

      reg = admin_post(app, "/_lyn/admin/api/invoke", { "id" => "registered:flush_cache", "args" => { "scope" => "views" } })
      assert_equal 200, reg.status
      assert_equal({ "flushed" => "views" }, JSON.parse(reg.body_string)["result"])

      # Multipart CSV upload coerces dry_run="false" -> boolean false!
      tester = Lyn::Testing::AppTester.new(app)
      up = tester.post_multipart(
        "/api/admin/users/import",
        fields: { "dry_run" => "false" },
        files: { "file" => { filename: "users.csv", content_type: "text/csv", content: "name,email,role\nAda,ada@x.io,admin\n" } }
      ).assert_ok
      assert_equal false, up.json["dry_run"]
      assert_operator up.json["bytes"], :>, 10
    end
  end

  def test_sqlite_login_logout_rate_limit_and_localhost_dev_picker
    Dir.mktmpdir do |dir|
      db_path = File.join(dir, "app.sqlite3")
      Lyn::Db.connect(db_path)
      Lyn::Db.connection.execute(<<~SQL)
        CREATE TABLE users (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          name TEXT NOT NULL,
          email TEXT NOT NULL UNIQUE,
          role TEXT NOT NULL,
          password_hash TEXT NOT NULL
        )
      SQL
      Lyn::Db.table("users").insert(
        "name" => "Ada Admin",
        "email" => "ada@acme.test",
        "role" => "admin",
        "password_hash" => Lyn::Auth.hash_password("correct-horse-99")
      )
      Lyn::Db.table("users").insert(
        "name" => "Bob Member",
        "email" => "bob@acme.test",
        "role" => "member",
        "password_hash" => Lyn::Auth.hash_password("member-pass-99")
      )

      make_project(dir, "ui/pages/index.lynr" => "def Index\n  <p>Home</p>\nend\n")
      app = Lyn::Http::App.from_config(dir, hot: true)
      # (no ability: the quick sign-in is only for an app that hasn't chosen who may come in, see admin_dev_sign_in_test)
      app.admin(require_login: true, title: "Acme Admin")

      # Unauthenticated GET /_lyn/admin renders built-in login screen with Localhost Dev Quick Admin Sign-In
      login_page = app.handle(Lyn::Http::Request.build(
        method: "GET",
        path: "/_lyn/admin",
        headers: { "Host" => "127.0.0.1:4567" },
        remote_addr: "127.0.0.1"
      ))
      assert_equal 200, login_page.status
      html = login_page.body_string
      assert_includes html, "Sign In"
      assert_includes html, "Quick Admin Sign-In"
      assert_includes html, "Ada Admin"
      refute_includes html, "Bob Member", "Non-admin member must NEVER appear in Localhost Quick Admin Picker"

      # Dev login rejects non-admin member id with 403
      dev_bad = admin_post(app, "/_lyn/admin/api/dev-login", { "userId" => "2" })
      assert_equal 403, dev_bad.status

      # Dev login signs in admin user id=1 and sets HttpOnly cookie
      dev_ok = admin_post(app, "/_lyn/admin/api/dev-login", { "userId" => "1" })
      assert_equal 200, dev_ok.status
      assert_includes dev_ok.headers["set-cookie"].to_s, "HttpOnly"
      cookie = extract_cookie(dev_ok)
      refute_nil cookie

      # Authenticated schema request succeeds
      s_ok = admin_get(app, "/_lyn/admin/api/schema", headers: { "Cookie" => cookie })
      assert_equal 200, s_ok.status
      s_json = JSON.parse(s_ok.body_string)
      assert_equal true, s_json["loggedIn"]
      assert_equal "ada@acme.test", s_json["user"]["email"]

      # Logout clears session cookie
      out = admin_post(app, "/_lyn/admin/api/logout", {}, headers: { "Cookie" => cookie })
      assert_equal 200, out.status
      assert_includes out.headers["set-cookie"].to_s, "Max-Age=0"

      # Standard password login works
      pw_ok = admin_post(app, "/_lyn/admin/api/login", { "login" => "ada@acme.test", "password" => "correct-horse-99" })
      assert_equal 200, pw_ok.status
      assert_equal "ada@acme.test", JSON.parse(pw_ok.body_string)["user"]["email"]

      # Brute-force rate limit: 10 bad attempts allowed (401), 11th returns 429
      Lyn::AdminPanel.reset_rate_limits!
      10.times do
        r = admin_post(app, "/_lyn/admin/api/login", { "login" => "ada@acme.test", "password" => "wrong" }, remote_addr: "127.0.0.1")
        assert_equal 401, r.status
      end
      r11 = admin_post(app, "/_lyn/admin/api/login", { "login" => "ada@acme.test", "password" => "correct-horse-99" }, remote_addr: "127.0.0.1")
      assert_equal 429, r11.status
    end
  end

  def test_production_fail_closed_env_credentials_dev_login_disabled_and_ability_filtering
    Dir.mktmpdir do |dir|
      make_project(dir, {
        "ui/pages/index.lynr" => "def Index\n  <p>Prod</p>\nend\n",
        "ui/api/admin.lynr" => <<~'LYNR'
          route "/api/admin/open_stats", method: "GET"
          admin group: "Ops", type: Lyn::Admin::STATS, ability: "ops.read"
          def open_stats
            { "ok" => true }
          end

          route "/api/admin/nuke", method: "POST"
          admin group: "Ops", type: Lyn::Admin::ACTION, ability: "ops.nuke"
          def nuke_all
            { "nuked" => true }
          end
        LYNR
      })

      ENV["LYN_ENV"] = "production"
      Lyn::Auth.secret = "a-very-long-production-test-secret-0123456789"

      # 1. Fail-closed: calling app.admin without auth raises Lyn::Error in production
      app1 = Lyn::Http::App.from_config(dir, hot: false)
      assert_raises(Lyn::Error) { app1.admin }

      # 2. With ENV credentials + allowed_hosts -> succeeds
      ENV["LYN_ADMIN_USER"] = "ops@prod.test"
      ENV["LYN_ADMIN_PASSWORD"] = "super-secret-prod-pass"
      app2 = Lyn::Http::App.from_config(dir, hot: false)
      app2.admin(allowed_hosts: ["admin.prod.test"])

      # Dev login is strictly disabled (403) in production
      dev_prod = app2.handle(Lyn::Http::Request.build(
        method: "POST",
        path: "/_lyn/admin/api/dev-login",
        headers: {
          "Host" => "admin.prod.test",
          "Origin" => "http://admin.prod.test",
          "Content-Type" => "application/json",
          "X-Lyn-Admin" => "1"
        },
        body: JSON.generate({ "userId" => "1" }),
        remote_addr: "127.0.0.1"
      ))
      assert_equal 403, dev_prod.status

      # Env credential login works
      env_login = app2.handle(Lyn::Http::Request.build(
        method: "POST",
        path: "/_lyn/admin/api/login",
        headers: {
          "Host" => "admin.prod.test",
          "Origin" => "http://admin.prod.test",
          "Content-Type" => "application/json",
          "X-Lyn-Admin" => "1"
        },
        body: JSON.generate({ "login" => "ops@prod.test", "password" => "super-secret-prod-pass" }),
        remote_addr: "203.0.113.5"
      ))
      assert_equal 200, env_login.status
      cookie = extract_cookie(env_login)
      refute_nil cookie

      # 3. built_in_login: false redirects guests with 302 to Auth.login_redirect
      ENV.delete("LYN_ADMIN_PASSWORD")
      Lyn::Auth.configure(login_redirect: "/custom-login")
      Lyn::Auth.define_gate("ops.enter") { |u| u && u["role"] == "ops" }
      Lyn::Auth.define_gate("ops.read") { |u| u && u["role"] == "ops" }
      Lyn::Auth.define_gate("ops.nuke") { |_u| false }

      app3 = Lyn::Http::App.from_config(dir, hot: false)
      app3.admin(ability: "ops.enter", built_in_login: false, allowed_hosts: ["admin.prod.test"])

      guest_res = app3.handle(Lyn::Http::Request.build(
        method: "GET",
        path: "/_lyn/admin",
        headers: { "Host" => "admin.prod.test" },
        remote_addr: "203.0.113.9"
      ))
      assert_equal 302, guest_res.status
      assert_equal "/custom-login", guest_res.headers["location"]

      # Signed-in ops user sees ops.read item, does NOT see ops.nuke item, and direct invoke of ops.nuke returns 403
      app3.project.config.auth_resolver = ->(_req) { { "id" => 9, "role" => "ops" } }
      s3 = app3.handle(Lyn::Http::Request.build(
        method: "GET",
        path: "/_lyn/admin/api/schema",
        headers: { "Host" => "admin.prod.test", "X-Lyn-Admin" => "1" },
        remote_addr: "203.0.113.9"
      ))
      assert_equal 200, s3.status
      ids3 = JSON.parse(s3.body_string)["items"].map { |i| i["id"] }
      assert_includes ids3, "endpoint:GET:/api/admin/open_stats"
      refute_includes ids3, "endpoint:POST:/api/admin/nuke"

      forbid = app3.handle(Lyn::Http::Request.build(
        method: "POST",
        path: "/_lyn/admin/api/invoke",
        headers: {
          "Host" => "admin.prod.test",
          "Origin" => "http://admin.prod.test",
          "Content-Type" => "application/json",
          "X-Lyn-Admin" => "1"
        },
        body: JSON.generate({ "id" => "endpoint:POST:/api/admin/nuke", "args" => {} }),
        remote_addr: "203.0.113.9"
      ))
      assert_equal 403, forbid.status
    end
  end

  def test_studio_topbar_links_to_admin_and_taskboard_csv_import_and_dev_server_banner
    app = Lyn::Http::App.from_config(TASKBOARD_DIR, hot: true)
    TaskBoardSetup.configure! if defined?(TaskBoardSetup)
    tester = Lyn::Testing::AppTester.new(app)

    # Studio topbar includes Admin link
    studio_html = tester.get("/_lyn/studio").assert_ok.body
    assert_includes studio_html, 'href="/_lyn/admin"'
    assert_includes studio_html, "Admin"

    # TaskBoard Admin schema exposes Overview, Tasks (with Table + Import CSV + Form + Action), Users & Team, Operations
    schema_res = admin_get(app, "/_lyn/admin/api/schema")
    assert_equal 200, schema_res.status
    schema = JSON.parse(schema_res.body_string)
    group_names = schema["groups"].map { |g| g["name"] }
    assert_includes group_names, "Overview"
    assert_includes group_names, "Tasks"
    assert_includes group_names, "Users & Team"
    assert_includes group_names, "Operations"

    # TaskBoard CSV import dry_run & commit
    csv_body = "title,priority,column\nShip Admin Docs,high,todo\nBad,ultra,todo\n"
    dry = tester.post_multipart(
      "/api/admin/tasks/import",
      fields: { "dry_run" => "true" },
      files: { "file" => { filename: "tasks.csv", content_type: "text/csv", content: csv_body } }
    ).assert_ok
    assert_equal true, dry.json["dry_run"]
    assert_equal 1, dry.json["imported"]
    assert_equal 1, dry.json["errors_count"]

    # Rails Middleware routes /_lyn/admin cleanly
    mw = Lyn::Rails::Middleware.new(->(_env) { [404, {}, ["fallback"]] }, lyn_app: app)
    status, _headers, body = mw.call(
      "REQUEST_METHOD" => "GET",
      "PATH_INFO" => "/_lyn/admin",
      "HTTP_HOST" => "127.0.0.1:4567",
      "REMOTE_ADDR" => "127.0.0.1",
      "rack.input" => StringIO.new
    )
    assert_equal 200, status
    assert_includes body.join, "Lyn Admin"

    # DevServer startup prints Lyn Admin UI banner
    server = Lyn::Http::DevServer.new(app, host: "127.0.0.1", port: 0)
    buf = StringIO.new
    orig_stdout = $stdout
    thread = Thread.new do
      $stdout = buf
      server.start
    end
    sleep 0.05 until server.port > 0
    sleep 0.05
    server.stop
    thread.join(1)
    $stdout = orig_stdout
    assert_includes buf.string, "Lyn Admin UI:  http://127.0.0.1:#{server.port}/_lyn/admin"
  ensure
    $stdout = orig_stdout if defined?(orig_stdout) && orig_stdout
  end
end
