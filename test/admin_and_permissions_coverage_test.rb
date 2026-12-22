# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require_relative "../lib/lyn_ruby"

class AdminAndPermissionsCoverageTest < Minitest::Test
  UserObj = Struct.new(:id, :name, :email, :role, :permissions, keyword_init: true)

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
    File.write(File.join(dir, "lyn.json"), JSON.generate(
      "sources" => ["ui"],
      "pages" => "ui/pages",
      "navigation" => "ssr",
      "debug" => true
    ))
    files.each do |rel, content|
      path = File.join(dir, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, content)
    end
  end

  def build_req(method, path, body: nil, headers: {}, query: {}, remote_addr: "127.0.0.1")
    h = { "Host" => "127.0.0.1:4567" }.merge(headers)
    raw = nil
    if body
      h["Content-Type"] ||= "application/json"
      h["Origin"] ||= "http://127.0.0.1:4567"
      raw = body.is_a?(String) ? body : JSON.generate(body)
    end
    Lyn::Http::Request.build(
      method: method,
      path: path,
      query: query,
      headers: h,
      body: raw,
      remote_addr: remote_addr
    )
  end

  def test_admin_discovery_types_params_group_order_and_invocations
    Dir.mktmpdir do |dir|
      make_project(dir, {
        "ui/pages/index.lynr" => <<~'LYNR',
          def Home
            return (<main>Home</main>)
          end
        LYNR
        "ui/billing/ops.lynr" => <<~'LYNR',
          def BillingClient
            n = state(0)
            return (<button onClick={-> { admin_import_csv(nil) }}>{n}</button>)
          end

          def admin_import_csv(file)
            { "imported" => 1 }
          end

          def admin_stats_summary
            { "total" => 10 }
          end

          def admin_audit_logs
            []
          end

          def admin_chart_trend
            []
          end

          def admin_health_status
            { "ok" => true }
          end

          def admin_delete_stale
            { "deleted" => true }
          end

          def admin_update_widget(name)
            { "name" => name }
          end

          def admin_ping
            "pong"
          end

          def TriggerRpcs
            return (
              <div>
                <button onClick={-> { admin_stats_summary }}>1</button>
                <button onClick={-> { admin_audit_logs }}>2</button>
                <button onClick={-> { admin_chart_trend }}>3</button>
                <button onClick={-> { admin_health_status }}>4</button>
                <button onClick={-> { admin_delete_stale }}>5</button>
                <button onClick={-> { admin_update_widget("w") }}>6</button>
                <button onClick={-> { admin_ping }}>7</button>
              </div>
            )
          end
        LYNR
        "ui/api/endpoints.lynr" => <<~'LYNR',
          auth "admin.manage"
          route "/special/items/{id}", method: "POST"
          def special_item(id, tags = [], opts = {}, calc = 1 + 2)
            { "id" => id, "tags" => tags, "opts" => opts }
          end

          admin group: "ZetaGroup", group_order: 20, type: Lyn::Admin::CUSTOM,
                fields: {
                  mode: { options: [{ value: "fast", label: "Fast" }, "slow"] },
                  region: { options: { "us" => "US East", "eu" => "EU West" } }
                }
          def zeta_first(mode:, region: "us")
            { "mode" => mode, "region" => region }
          end

          admin group: "ZetaGroup", group_order: 5, type: Lyn::Admin::ACTION
          def zeta_second
            Lyn::Http::Response.json({ "custom" => true }, status: 201)
          end

          admin group: "ZetaGroup", type: Lyn::Admin::ACTION
          def zeta_text_err
            Lyn::Http::Response.text("plain error", status: 418)
          end

          route "/admin/stale", method: "DELETE"
          def delete_stale_records
            { "deleted" => true }
          end

          admin group: "ZetaGroup", type: Lyn::Admin::ACTION
          def zeta_rpc_err
            raise Lyn::RpcError.new("bad rpc", 409, data: { "code" => "CONFLICT" })
          end

          admin group: "ZetaGroup", type: Lyn::Admin::ACTION
          def zeta_boom
            raise RuntimeError, "unexpected boom"
          end

          admin group: "ZetaGroup", type: Lyn::Admin::ACTION
          def zeta_kw_only(req, name:, extra: "def")
            { "path" => req.path, "name" => name, "extra" => extra }
          end
        LYNR
      })

      reg_fn = ->(req, a, b = "opt", k:, o: "ok") { { "path" => req.path, "a" => a, "b" => b, "k" => k, "o" => o } }
      Lyn::Admin.register("reg_complex", reg_fn, group: "ZetaGroup", type: Lyn::Admin::FORM)

      app = Lyn::Http::App.from_config(dir, hot: false)
      app.admin
      panel = app.admin_panel

      # Discovery checks
      disc = panel.discover
      types_by_fn = disc[:items].each_with_object({}) { |it, h| h[it["fn"]] = it["type"] }
      assert_equal Lyn::Admin::IMPORT, types_by_fn["admin_import_csv"]
      assert_equal Lyn::Admin::STATS, types_by_fn["admin_stats_summary"]
      assert_equal Lyn::Admin::LOG, types_by_fn["admin_audit_logs"]
      assert_equal Lyn::Admin::CHART, types_by_fn["admin_chart_trend"]
      assert_equal Lyn::Admin::DETAIL, types_by_fn["admin_health_status"]
      assert_equal Lyn::Admin::ACTION, types_by_fn["delete_stale_records"]
      assert_equal Lyn::Admin::FORM, types_by_fn["admin_update_widget"]
      assert_equal Lyn::Admin::ACTION, types_by_fn["admin_ping"]

      # Subdir group inference ("Billing")
      billing_item = disc[:items].find { |it| it["fn"] == "admin_ping" }
      assert_equal "Billing", billing_item["group"]

      # Auth ability convention + inherited ability + path param + default literals
      sp_item = disc[:items].find { |it| it["fn"] == "special_item" }
      assert_equal "admin.manage", sp_item["ability"]
      assert_equal "path", sp_item["params"].find { |p| p["name"] == "id" }["source"]
      assert_equal [], sp_item["params"].find { |p| p["name"] == "tags" }["default"]
      assert_equal({}, sp_item["params"].find { |p| p["name"] == "opts" }["default"])
      assert_equal "mixed", sp_item["params"].find { |p| p["name"] == "calc" }["valueType"]

      # Lower group_order wins for ZetaGroup
      zeta_grp = disc[:groups].find { |g| g["name"] == "ZetaGroup" }
      assert_equal 5, zeta_grp["order"]

      # Custom submitLabel ("Execute") + options parsing
      zf = disc[:items].find { |it| it["fn"] == "zeta_first" }
      assert_equal "Execute", zf["submitLabel"]
      mode_param = zf["params"].find { |p| p["name"] == "mode" }
      assert_equal "select", mode_param["input"]
      assert_equal "Fast", mode_param["options"].first["label"]
      reg_param = zf["params"].find { |p| p["name"] == "region" }
      assert_equal "US East", reg_param["options"].first["label"]

      # HTTP methods, unknown paths, and login page
      assert_equal 405, app.handle(build_req("POST", "/_lyn/admin/login")).status
      login_get = app.handle(build_req("GET", "/_lyn/admin/login"))
      assert_equal 200, login_get.status
      assert_includes login_get.body_string, "Sign in"
      login_head = app.handle(build_req("HEAD", "/_lyn/admin/login"))
      assert_equal 200, login_head.status
      assert_equal "", login_head.body_string

      assert_equal 405, app.handle(build_req("POST", "/_lyn/admin")).status
      assert_equal 404, app.handle(build_req("GET", "/_lyn/admin/does-not-exist")).status
      assert_equal 403, app.handle(build_req("POST", "/_lyn/admin/api/login", body: {})).status
      assert_equal 404, app.handle(build_req("GET", "/_lyn/admin/api/unknown", headers: { "X-Lyn-Admin" => "1" })).status

      # api_invoke edge cases
      hdr = { "X-Lyn-Admin" => "1" }
      r_empty = app.handle(build_req("POST", "/_lyn/admin/api/invoke", body: { "id" => "" }, headers: hdr))
      assert_equal 400, r_empty.status

      # Http::Response JSON return (201)
      r_json = app.handle(build_req("POST", "/_lyn/admin/api/invoke", body: { "id" => "admin_rpc:zeta_second" }, headers: hdr))
      assert_equal 200, r_json.status
      assert_equal({ "custom" => true }, JSON.parse(r_json.body_string)["result"])

      # Http::Response plain text error return (418)
      r_txt = app.handle(build_req("POST", "/_lyn/admin/api/invoke", body: { "id" => "admin_rpc:zeta_text_err" }, headers: hdr))
      assert_equal 418, r_txt.status
      assert_equal "plain error", JSON.parse(r_txt.body_string)["result"]

      # RpcError with data
      r_rpc = app.handle(build_req("POST", "/_lyn/admin/api/invoke", body: { "id" => "admin_rpc:zeta_rpc_err" }, headers: hdr))
      assert_equal 409, r_rpc.status
      assert_equal({ "code" => "CONFLICT" }, JSON.parse(r_rpc.body_string)["data"])

      # StandardError in debug mode
      r_boom = app.handle(build_req("POST", "/_lyn/admin/api/invoke", body: { "id" => "admin_rpc:zeta_boom" }, headers: hdr))
      assert_equal 500, r_boom.status
      assert_includes r_boom.body_string, "unexpected boom"

      # invoke_fn_def with kw-only args & request injection
      r_kw = app.handle(build_req("POST", "/_lyn/admin/api/invoke", body: {
        "id" => "admin_rpc:zeta_kw_only", "args" => { "name" => "Alice", "extra" => "hi" }
      }, headers: hdr))
      assert_equal 200, r_kw.status
      assert_equal "Alice", JSON.parse(r_kw.body_string).dig("result", "name")

      # invoke_registered_callable with req, pos, opt, keyreq, keyopt (including missing req/keyreq)
      r_reg = app.handle(build_req("POST", "/_lyn/admin/api/invoke", body: {
        "id" => "registered:reg_complex", "args" => { "k" => "kv", "o" => "ov" }
      }, headers: hdr))
      assert_equal 200, r_reg.status
      res_reg = JSON.parse(r_reg.body_string)["result"]
      assert_nil res_reg["a"]
      assert_equal "opt", res_reg["b"]
      assert_equal "kv", res_reg["k"]
      assert_equal "ov", res_reg["o"]

      # RBAC API endpoints: 405s, updates, ArgumentError (422), StandardError (500)
      assert_equal 405, app.handle(build_req("POST", "/_lyn/admin/api/rbac", body: {}, headers: hdr)).status
      assert_equal 405, app.handle(build_req("GET", "/_lyn/admin/api/rbac/permissions", headers: hdr)).status
      assert_equal 405, app.handle(build_req("GET", "/_lyn/admin/api/rbac/roles", headers: hdr)).status
      assert_equal 405, app.handle(build_req("GET", "/_lyn/admin/api/rbac/groups", headers: hdr)).status
      assert_equal 405, app.handle(build_req("POST", "/_lyn/admin/api/rbac/inspect", body: {}, headers: hdr)).status

      # Create + update role and group via admin API
      r_cr = app.handle(build_req("POST", "/_lyn/admin/api/rbac/roles", body: { "name" => "Editor", "permissions" => ["docs.edit"] }, headers: hdr))
      rid = JSON.parse(r_cr.body_string).dig("role", "id")
      r_ur = app.handle(build_req("POST", "/_lyn/admin/api/rbac/roles", body: { "id" => rid, "name" => "Senior Editor", "slug" => "sr_editor", "permissions" => ["docs.*"] }, headers: hdr))
      assert_equal 200, r_ur.status
      assert_equal "sr_editor", JSON.parse(r_ur.body_string).dig("role", "slug")

      # Empty role name triggers ArgumentError -> 422 in handle_api
      r_bad_role = app.handle(build_req("POST", "/_lyn/admin/api/rbac/roles", body: { "name" => "" }, headers: hdr))
      assert_equal 422, r_bad_role.status

      r_cg = app.handle(build_req("POST", "/_lyn/admin/api/rbac/groups", body: { "name" => "Writers", "roleIds" => [rid], "memberIds" => ["u1"] }, headers: hdr))
      gid = JSON.parse(r_cg.body_string).dig("group", "id")
      r_ug = app.handle(build_req("POST", "/_lyn/admin/api/rbac/groups", body: { "id" => gid, "name" => "Lead Writers", "slug" => "lead_writers", "roleIds" => [rid], "memberIds" => ["u1", "u2"] }, headers: hdr))
      assert_equal 200, r_ug.status
      assert_equal "lead_writers", JSON.parse(r_ug.body_string).dig("group", "slug")

      # Trigger StandardError inside handle_api (500)
      orig_ensure = Lyn::Permissions.method(:ensure_tables!)
      Lyn::Permissions.define_singleton_method(:ensure_tables!) { raise RuntimeError, "db explosion" }
      begin
        r_500 = app.handle(build_req("GET", "/_lyn/admin/api/rbac", headers: hdr))
        assert_equal 500, r_500.status
        assert_includes r_500.body_string, "db explosion"
      ensure
        Lyn::Permissions.define_singleton_method(:ensure_tables!, orig_ensure)
      end

      # can_user_access_item? when item has ability and no user/guard/ability -> @allow_loopback_dev
      assert_equal true, panel.send(:can_user_access_item?, { "ability" => "admin.manage" }, nil)

      # Who counts as local (localhost, IPv4, invalid)
      assert Lyn::Http::LocalVisitor.loopback?("localhost")
      assert Lyn::Http::LocalVisitor.loopback?("127.0.0.1")
      refute Lyn::Http::LocalVisitor.loopback?("not-a-valid-ip")

      # Rate limit bucket pruning branch (>= MAX_LOGIN_BUCKETS)
      buckets = Lyn::AdminPanel.instance_variable_get(:@login_buckets)
      4096.times { |i| buckets["stale-#{i}"] = [Time.now.to_f - 120] }
      ok, _ = Lyn::AdminPanel.check_login_rate_limit("127.0.0.1")
      assert ok
      assert_operator buckets.size, :<, 10
    end
  end

  def test_admin_auth_guards_login_backends_and_forbidden_html
    Dir.mktmpdir do |dir|
      make_project(dir, {
        "ui/pages/index.lynr" => "def Home; <main>Hi</main>; end\n"
      })
      hdr = { "X-Lyn-Admin" => "1" }

      # 1. No auth backend configured -> 400 on /api/login, 405 on GET /api/login, /api/logout, /api/dev-login
      app_none = Lyn::Http::App.from_config(dir, hot: false)
      app_none.admin
      assert_equal 405, app_none.handle(build_req("GET", "/_lyn/admin/api/login", headers: hdr)).status
      assert_equal 405, app_none.handle(build_req("GET", "/_lyn/admin/api/logout", headers: hdr)).status
      assert_equal 405, app_none.handle(build_req("GET", "/_lyn/admin/api/dev-login", headers: hdr)).status
      assert_equal 422, app_none.handle(build_req("POST", "/_lyn/admin/api/dev-login", body: { "id" => "" }, headers: hdr)).status
      assert_equal 422, app_none.handle(build_req("POST", "/_lyn/admin/api/login", body: { "email" => "", "password" => "" }, headers: hdr)).status
      assert_equal 400, app_none.handle(build_req("POST", "/_lyn/admin/api/login", body: { "email" => "a@b.c", "password" => "pw" }, headers: hdr)).status

      # 2. Custom authenticate callback returning true, Hash, and Struct object + @ability check failure (403)
      Lyn::Auth.define_gate("admin.access") { |u| u && (u["role"] == "admin" || (u.respond_to?(:role) && u.role == "admin")) }
      app_auth = Lyn::Http::App.from_config(dir, hot: false)
      app_auth.admin(
        ability: "admin.access",
        authenticate: lambda { |ident, pass, _req|
          return true if ident == "bool_admin" && pass == "ok"
          return UserObj.new(id: 7, name: "StructAdmin", email: "s@ex.com", role: "admin") if ident == "struct_admin" && pass == "ok"
          return { "id" => 8, "name" => "Viewer", "email" => "v@ex.com", "role" => "viewer" } if ident == "viewer" && pass == "ok"
          nil
        }
      )

      # Unauthenticated JSON / API -> 401
      assert_equal 401, app_auth.handle(build_req("GET", "/_lyn/admin/api/schema", headers: hdr)).status
      assert_equal 401, app_auth.handle(build_req("GET", "/_lyn/admin", headers: { "Accept" => "application/json" })).status

      # Login returning true -> 200
      r1 = app_auth.handle(build_req("POST", "/_lyn/admin/api/login", body: { "email" => "bool_admin", "password" => "ok" }, headers: hdr))
      assert_equal 200, r1.status

      # Login returning Struct -> exercises normalize_user non-Hash branch
      r2 = app_auth.handle(build_req("POST", "/_lyn/admin/api/login", body: { "email" => "struct_admin", "password" => "ok" }, headers: hdr))
      assert_equal 200, r2.status
      assert_equal "StructAdmin", JSON.parse(r2.body_string).dig("user", "name")

      # Login returning viewer who lacks @ability -> 403
      r3 = app_auth.handle(build_req("POST", "/_lyn/admin/api/login", body: { "email" => "viewer", "password" => "ok" }, headers: hdr))
      assert_equal 403, r3.status

      # Signed in as viewer via auth_resolver -> 403 HTML (render_forbidden_html) and 403 JSON
      Lyn::Auth.with_user({ "id" => 8, "role" => "viewer" }) do
        forb_html = app_auth.handle(build_req("GET", "/_lyn/admin"))
        assert_equal 403, forb_html.status
        assert_includes forb_html.body_string, "Access Denied"

        forb_api = app_auth.handle(build_req("GET", "/_lyn/admin/api/schema", headers: hdr))
        assert_equal 403, forb_api.status
      end

      # 3. LYN_ADMIN_PASSWORD_HASH backend
      ENV["LYN_ADMIN_PASSWORD_HASH"] = Lyn::Auth.hash_password("hashpass", iterations: 10_000)
      ENV["LYN_ADMIN_EMAIL"] = "boss@ex.com"
      app_env = Lyn::Http::App.from_config(dir, hot: false)
      app_env.admin
      r_env = app_env.handle(build_req("POST", "/_lyn/admin/api/login", body: { "email" => "boss@ex.com", "password" => "hashpass" }, headers: hdr))
      assert_equal 200, r_env.status
      ENV.delete("LYN_ADMIN_PASSWORD_HASH")
      ENV.delete("LYN_ADMIN_EMAIL")

      # 4. users_provider login backend (valid + missing/wrong password -> hits dummy_hash)
      pw_hash = Lyn::Auth.hash_password("provpass", iterations: 10_000)
      Lyn::Auth.configure(users_provider: ->(_limit) {
        [
          { "id" => 10, "email" => "p@ex.com", "username" => "puser", "password_hash" => pw_hash, "role" => "admin" },
          { "id" => 11, "email" => "nopw@ex.com", "role" => "admin" }
        ]
      })
      app_prov = Lyn::Http::App.from_config(dir, hot: false)
      app_prov.admin
      assert_equal 401, app_prov.handle(build_req("POST", "/_lyn/admin/api/login", body: { "email" => "missing@ex.com", "password" => "x" }, headers: hdr)).status
      assert_equal 401, app_prov.handle(build_req("POST", "/_lyn/admin/api/login", body: { "email" => "nopw@ex.com", "password" => "x" }, headers: hdr)).status
      assert_equal 401, app_prov.handle(build_req("POST", "/_lyn/admin/api/login", body: { "email" => "puser", "password" => "wrong" }, headers: hdr)).status
      assert_equal 200, app_prov.handle(build_req("POST", "/_lyn/admin/api/login", body: { "email" => "puser", "password" => "provpass" }, headers: hdr)).status
      Lyn::Auth.instance_variable_set(:@users_provider, nil)

      # 5. DB user lookup by username + missing user hitting dummy_hash
      Lyn::Db.connect(File.join(dir, "users_test.sqlite3"))
      Lyn::Db.connection.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT, username TEXT, password_hash TEXT, role TEXT)")
      Lyn::Db.table("users").insert("email" => "u@ex.com", "username" => "uhandle", "password_hash" => pw_hash, "role" => "admin")
      app_db = Lyn::Http::App.from_config(dir, hot: false)
      app_db.admin
      assert_equal 401, app_db.handle(build_req("POST", "/_lyn/admin/api/login", body: { "email" => "nobody", "password" => "x" }, headers: hdr)).status
      assert_equal 200, app_db.handle(build_req("POST", "/_lyn/admin/api/login", body: { "email" => "uhandle", "password" => "provpass" }, headers: hdr)).status

      # has_db_users_table? rescue StandardError branch
      orig_te = Lyn::Db.method(:table_exists?)
      Lyn::Db.define_singleton_method(:table_exists?) { |_| raise RuntimeError, "db broken" }
      begin
        refute app_db.admin_panel.send(:has_db_users_table?)
      ensure
        Lyn::Db.define_singleton_method(:table_exists?, orig_te)
      end
      Lyn::Db.reset!

      # 6. @guard returning false (HTML + API) and true
      allow_guard = false
      app_guard = Lyn::Http::App.from_config(dir, hot: false)
      app_guard.admin(guard: ->(_req) { allow_guard })
      assert_equal 403, app_guard.handle(build_req("GET", "/_lyn/admin")).status
      assert_equal 403, app_guard.handle(build_req("GET", "/_lyn/admin/api/schema", headers: hdr)).status
      allow_guard = true
      assert_equal 200, app_guard.handle(build_req("GET", "/_lyn/admin/api/schema", headers: hdr)).status

      # 7. require_login: true (HTML built_in_login true/false, JSON 401, authenticated 200)
      app_req_login = Lyn::Http::App.from_config(dir, hot: false)
      panel_req = Lyn::AdminPanel.new(app_req_login.project, require_login: true, built_in_login: true, studio_url: nil)
      assert_equal 200, panel_req.handle(build_req("GET", "/_lyn/admin")).status
      assert_equal 401, panel_req.handle(build_req("GET", "/_lyn/admin/api/schema", headers: hdr)).status
      Lyn::Auth.with_user({ "id" => 1, "role" => "admin" }) do
        assert_equal 200, panel_req.handle(build_req("GET", "/_lyn/admin/api/schema", headers: hdr)).status
      end

      app_redir = Lyn::Http::App.from_config(dir, hot: false)
      app_redir.admin(require_login: true, built_in_login: false)
      assert_equal 302, app_redir.handle(build_req("GET", "/_lyn/admin")).status

      # 8. allow_loopback_dev: true with require_login: false & authenticate set -> non-loopback hits line 1247
      panel_lb = Lyn::AdminPanel.new(app_redir.project, allow_loopback_dev: true, require_login: false, authenticate: ->(*_) { true }, allowed_hosts: ["example.com"])
      r_lb = panel_lb.handle(build_req("GET", "/_lyn/admin", headers: { "Host" => "example.com" }, remote_addr: "203.0.113.5"))
      assert_equal 403, r_lb.status

      # 9. allow_loopback_dev: false, require_login: false, no guard/ability -> hits final 403 (line 1255)
      panel_closed = Lyn::AdminPanel.new(app_redir.project, allow_loopback_dev: false, require_login: false)
      assert_equal 403, panel_closed.handle(build_req("GET", "/_lyn/admin")).status
    end
  end

  def test_permissions_value_object_memory_crud_db_errors_and_discovery
    # 1. Lyn::Permission value object
    perm = Lyn::Permission.new("tasks.edit", label: "Edit Tasks", category: "Tasks", description: "Can edit", fallback: "no", enforce: false)
    assert_equal "tasks.edit", perm.key
    assert_equal "Edit Tasks", perm.label
    assert_equal "Tasks", perm.group
    assert_equal "Can edit", perm.description
    assert_equal "no", perm.fallback
    refute perm.enforce
    assert_raises(ArgumentError) { Lyn::Permission.new("   ") }

    # 2. category_of without dot or colon -> "General"
    assert_equal "General", Lyn::Permissions.category_of("standalone")

    # 3. Direct user permissions on a non-Hash Struct object (hits lines 162-164 & 1231)
    user_obj = UserObj.new(id: 55, name: "ObjUser", email: "o@ex.com", role: "member", permissions: ["docs.read", "  "])
    assert Lyn::Permissions.allowed?("docs.read", user_obj)
    refute Lyn::Permissions.allowed?("docs.delete", user_obj)

    # 4. In-memory RBAC full CRUD (when DB is disconnected)
    Lyn::Db.reset!
    assert_equal :memory, Lyn::Permissions.ensure_tables!

    assert_raises(ArgumentError) { Lyn::Permissions.save_custom_permission("INVALID KEY!!") }
    saved = Lyn::Permissions.save_custom_permission("reports.export", label: "Export Reports", category: "Reports", description: "CSV export")
    assert_equal "reports.export", saved["key"]

    r1 = Lyn::Permissions.create_role("Analyst", permissions: ["reports.export"])
    assert_raises(ArgumentError) { Lyn::Permissions.create_role("Analyst") } # duplicate slug in memory
    r2 = Lyn::Permissions.create_role("Auditor", slug: "auditor_role")
    assert_raises(ArgumentError) { Lyn::Permissions.update_role(9999, name: "Missing") }
    assert_raises(ArgumentError) { Lyn::Permissions.update_role(r1["id"], name: "Analyst", slug: "auditor_role") }
    upd_r1 = Lyn::Permissions.update_role(r1["id"], name: "Senior Analyst", slug: "sr_analyst", description: "Updated", permissions: ["reports.*"])
    assert_equal "sr_analyst", upd_r1["slug"]

    g1 = Lyn::Permissions.create_user_group("Analytics Team", role_ids: [r1["id"]], member_ids: ["55"])
    assert_raises(ArgumentError) { Lyn::Permissions.create_user_group("Analytics Team") }
    g2 = Lyn::Permissions.create_user_group("Audit Team", slug: "audit_team")
    assert_raises(ArgumentError) { Lyn::Permissions.update_user_group(9999, name: "Missing") }
    assert_raises(ArgumentError) { Lyn::Permissions.update_user_group(g1["id"], name: "Analytics", slug: "audit_team") }
    upd_g1 = Lyn::Permissions.update_user_group(g1["id"], name: "Data Team", slug: "data_team", description: "Data", role_ids: [r1["id"]], member_ids: ["55", "56"])
    assert_equal "data_team", upd_g1["slug"]

    Lyn::Permissions.set_user_roles("56", [r2["id"]])
    Lyn::Auth.configure(users_provider: ->(_limit) { [{ "id" => "56", "name" => "ProviderUser", "role" => "auditor_role" }] })
    inspected = Lyn::Permissions.inspect_user("56")
    assert_equal "ProviderUser", inspected.dig("user", "name")
    assert_includes inspected["permissions"], "reports.*"
    Lyn::Auth.instance_variable_set(:@users_provider, nil)

    # discover_in_project with Permissions.allowed?("...") + custom permissions in memory
    Dir.mktmpdir do |dir|
      make_project(dir, {
        "ui/pages/index.lynr" => <<~'LYNR'
          def Home
            ok = Lyn::Permissions.allowed?("billing.view")
            return (<div>{ok ? "yes" : "no"}</div>)
          end
        LYNR
      })
      app = Lyn::Http::App.from_config(dir, hot: false)
      catalog = Lyn::Permissions.discover_in_project(app.project)
      keys = catalog.map { |c| c["key"] }
      assert_includes keys, "billing.view"
      assert_includes keys, "reports.export"
      bv = catalog.find { |c| c["key"] == "billing.view" }
      assert_equal "Permissions.allowed?()", bv["sources"].first["tag"]
    end

    assert Lyn::Permissions.delete_user_group(g2["id"])
    assert Lyn::Permissions.delete_role(r2["id"])
    assert Lyn::Permissions.delete_custom_permission("reports.export")

    # 5. DB-backed RBAC edge cases: duplicate slugs, updates, custom permission update, has_tables? rescue
    Dir.mktmpdir do |dbdir|
      Lyn::Permissions.reset!
      Lyn::Db.connect(File.join(dbdir, "rbac_cov.sqlite3"))
      assert_equal :db, Lyn::Permissions.ensure_tables!

      Lyn::Permissions.save_custom_permission("billing.refund", label: "Refund")
      Lyn::Permissions.save_custom_permission("billing.refund", label: "Refund Updated", description: "Updated desc")

      dr1 = Lyn::Permissions.create_role("Billing", permissions: ["billing.refund"])
      assert_raises(ArgumentError) { Lyn::Permissions.create_role("Billing") }
      dr2 = Lyn::Permissions.create_role("Support", slug: "support_team")
      assert_raises(ArgumentError) { Lyn::Permissions.update_role(dr1["id"], name: "Billing", slug: "support_team") }
      dr1_u = Lyn::Permissions.update_role(dr1["id"], name: "Billing Ops", slug: "billing_ops", permissions: ["billing.*"])
      assert_equal "billing_ops", dr1_u["slug"]

      dg1 = Lyn::Permissions.create_user_group("Finance", role_ids: [dr1["id"]], member_ids: ["100"])
      assert_raises(ArgumentError) { Lyn::Permissions.create_user_group("Finance") }
      dg2 = Lyn::Permissions.create_user_group("Legal", slug: "legal_team")
      assert_raises(ArgumentError) { Lyn::Permissions.update_user_group(9999, name: "Nope") }
      assert_raises(ArgumentError) { Lyn::Permissions.update_user_group(dg1["id"], name: "Finance", slug: "legal_team") }
      dg1_u = Lyn::Permissions.update_user_group(dg1["id"], name: "Finance Ops", slug: "finance_ops", description: "Fin", role_ids: [dr1["id"], dr2["id"]], member_ids: ["100", "101"])
      assert_equal "finance_ops", dg1_u["slug"]
      assert_equal 2, dg1_u["memberCount"]

      # Non-integer insert return fallback in create_role / create_user_group (lines 653-654, 835-836)
      orig_table = Lyn::Db.method(:table)
      wrap_insert = lambda do |tname|
        qb = orig_table.call(tname)
        orig_ins = qb.method(:insert)
        qb.define_singleton_method(:insert) { |data| orig_ins.call(data); "non-int" }
        qb
      end
      Lyn::Db.define_singleton_method(:table, wrap_insert)
      begin
        dr3 = Lyn::Permissions.create_role("FallbackRole")
        assert_operator dr3["id"], :>, 0
        dg3 = Lyn::Permissions.create_user_group("FallbackGroup")
        assert_operator dg3["id"], :>, 0
      ensure
        Lyn::Db.define_singleton_method(:table, orig_table)
      end

      # has_tables? rescue StandardError (line 217)
      orig_te = Lyn::Db.method(:table_exists?)
      Lyn::Db.define_singleton_method(:table_exists?) { |_| raise RuntimeError, "boom" }
      begin
        refute Lyn::Permissions.has_tables?
      ensure
        Lyn::Db.define_singleton_method(:table_exists?, orig_te)
      end
    end
  end
end
