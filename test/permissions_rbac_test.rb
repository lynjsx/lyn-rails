# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "open3"
require_relative "../lib/lyn_rails"

class PermissionsRbacTest < Minitest::Test
  def setup
    Lyn.reset!
    Lyn::AdminPanel.reset_rate_limits!
  end

  def teardown
    Lyn.reset!
    Lyn::AdminPanel.reset_rate_limits!
  end

  def make_project(dir, files)
    FileUtils.mkdir_p(File.join(dir, "ui/pages"))
    File.write(File.join(dir, "lyn.json"), JSON.generate(
      "sources" => ["ui"],
      "pages" => "ui/pages",
      "navigation" => "spa"
    ))
    files.each do |rel, content|
      path = File.join(dir, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, content)
    end
  end

  def admin_req(app, method, path, body = nil, query: {})
    h = {
      "Host" => "127.0.0.1:4567",
      "Origin" => "http://127.0.0.1:4567",
      "X-Lyn-Admin" => "1"
    }
    raw = nil
    if body
      h["Content-Type"] = "application/json"
      raw = JSON.generate(body)
    end
    req = Lyn::Http::Request.build(
      method: method,
      path: path,
      query: query,
      headers: h,
      body: raw,
      remote_addr: "127.0.0.1"
    )
    app.handle(req)
  end

  def test_wildcards_or_matching_grant_resolve_using_and_allowed_all
    assert Lyn::Permissions.matches?("*", "tasks.delete")
    assert Lyn::Permissions.matches?("tasks.*", "tasks.delete")
    assert Lyn::Permissions.matches?("billing:*", "billing:refund")
    refute Lyn::Permissions.matches?("tasks.*", "users.delete")

    # OR expressions (| and ,) via grant()
    Lyn::Permissions.grant(["tasks.manage"])
    assert Lyn::Permissions.allowed?("tasks.edit|tasks.manage")
    refute Lyn::Permissions.allowed?("tasks.edit|tasks.view")
    Lyn::Permissions.grant(["tasks.edit"])
    assert Lyn::Permissions.allowed?("tasks.edit,tasks.manage")
    refute Lyn::Permissions.allowed?("tasks.view,tasks.delete")

    # grant() override works even without a logged-in user
    Lyn::Permissions.grant(["tasks.*", "analytics.view"])
    assert Lyn::Permissions.allowed?("tasks.delete")
    assert Lyn::Permissions.allowed?("analytics.view")
    assert Lyn::Permissions.allowed_all?(%w[tasks.create analytics.view])
    refute Lyn::Permissions.allowed_all?(%w[tasks.create billing.refund])
    refute Lyn::Permissions.allowed?("billing.refund")

    # resolve_using custom resolver
    Lyn::Permissions.grant(nil)
    Lyn::Permissions.resolve_using { |u| u && u["tier"] == "pro" ? ["reports.*"] : [] }
    assert Lyn::Permissions.allowed?("reports.export", { "id" => 1, "tier" => "pro" })
    refute Lyn::Permissions.allowed?("reports.export", { "id" => 2, "tier" => "free" })
  end

  def test_full_rbac_crud_and_effective_union_in_sqlite_db
    Dir.mktmpdir do |dir|
      db_path = File.join(dir, "rbac.sqlite3")
      Lyn::Db.connect(db_path)

      mode = Lyn::Permissions.ensure_tables!
      assert_equal :db, mode
      [
        Lyn::Permissions::TABLE_PERMISSIONS,
        Lyn::Permissions::TABLE_ROLES,
        Lyn::Permissions::TABLE_ROLE_PERMISSIONS,
        Lyn::Permissions::TABLE_GROUPS,
        Lyn::Permissions::TABLE_GROUP_MEMBERS,
        Lyn::Permissions::TABLE_GROUP_ROLES,
        Lyn::Permissions::TABLE_USER_ROLES
      ].each do |tbl|
        assert Lyn::Db.table_exists?(tbl), "Expected SQLite RBAC table #{tbl} to exist"
      end

      # Custom permission CRUD
      saved = Lyn::Permissions.save_custom_permission("billing.refund", label: "Issue Refunds", category: "Billing", description: "Refund invoices")
      assert_equal "billing.refund", saved["key"]

      # Role CRUD
      r_tasks = Lyn::Permissions.create_role("Task Manager", slug: "task-manager", permissions: %w[tasks.create tasks.delete])
      r_bill  = Lyn::Permissions.create_role("Billing Ops", slug: "billing-ops", permissions: %w[billing.*])
      r_aud   = Lyn::Permissions.create_role("Auditor", slug: "auditor", permissions: %w[audit.read])

      Lyn::Permissions.update_role(r_tasks["id"], name: "Task Lead", description: "Updated", permissions: %w[tasks.create tasks.delete tasks.export])
      assert_equal %w[tasks.create tasks.delete tasks.export], Lyn::Permissions.get_role(r_tasks["id"])["permissions"].sort

      # User Groups CRUD + union across multiple groups + direct user_roles + role slug matching
      g1 = Lyn::Permissions.create_user_group("Engineering", slug: "engineering", role_ids: [r_tasks["id"]], member_ids: [10])
      g2 = Lyn::Permissions.create_user_group("Finance", slug: "finance", role_ids: [r_bill["id"]], member_ids: [10, 20])
      Lyn::Permissions.set_user_roles(10, [r_aud["id"]])

      user10 = { "id" => 10, "name" => "Alice", "role" => "member" }
      eff10 = Lyn::Permissions.effective_permissions(user10)
      assert_includes eff10, "tasks.export"
      assert_includes eff10, "billing.*"
      assert_includes eff10, "audit.read"
      assert Lyn::Permissions.allowed?("billing.refund", user10)
      assert Lyn::Permissions.allowed?("tasks.delete", user10)
      assert Lyn::Permissions.allowed?("audit.read", user10)
      refute Lyn::Permissions.allowed?("users.ban", user10)

      # Role slug fallback via user["role"]
      user_by_slug = { "id" => 99, "role" => "billing-ops" }
      assert Lyn::Permissions.allowed?("billing.charge", user_by_slug)

      # Inspect user reports groups, roles, and effective permissions
      insp = Lyn::Permissions.inspect_user(user10)
      assert_equal %w[Engineering Finance], insp["groups"].map { |g| g["name"] }.sort
      assert_includes insp["permissions"], "billing.*"

      # Delete group, role, custom permission
      assert Lyn::Permissions.delete_user_group(g2["id"])
      refute Lyn::Permissions.allowed?("billing.refund", user10)
      assert Lyn::Permissions.delete_role(r_bill["id"])
      assert Lyn::Permissions.delete_custom_permission("billing.refund")
      assert_equal 1, Lyn::Permissions.list_user_groups.length
      assert_equal g1["id"], Lyn::Permissions.list_user_groups.first["id"]
    end
  end

  def test_in_memory_fallback_rbac_crud_and_auth_can_integration
    refute Lyn::Db.connected?
    assert_equal :memory, Lyn::Permissions.ensure_tables!

    role = Lyn::Permissions.create_role("Support", slug: "support", permissions: %w[tickets.reply tickets.close])
    Lyn::Permissions.create_user_group("Support Desk", slug: "support-desk", role_ids: [role["id"]], member_ids: [42])

    u = { "id" => 42, "email" => "sam@help.test", "role" => "member" }
    Lyn::Auth.login(u)

    # Auth.can? falls back to Lyn::Permissions.allowed? when no explicit gate exists
    assert Lyn::Auth.can?("tickets.reply")
    assert Lyn::Auth.can?("tickets.close")
    refute Lyn::Auth.can?("billing.refund")

    # Explicit gate takes priority over RBAC
    Lyn::Auth.define_gate("tickets.close") { |_user| false }
    refute Lyn::Auth.can?("tickets.close")
    assert Lyn::Auth.can?("tickets.reply")

    # Logout clears user & permission cache
    Lyn::Auth.logout
    refute Lyn::Auth.can?("tickets.reply")
  end

  def test_lynr_compilation_ssr_client_js_meta_tag_and_endpoint_rpc_enforcement
    Dir.mktmpdir do |dir|
      make_project(dir, {
        "ui/components/widgets.lynr" => <<~'LYNR',
          permission "analytics.view", label: "View Analytics", group: "Analytics"
          def AnalyticsChip(label: "KPI")
            return <span class="chip">{label}</span>
          end

          permission "billing.view", label: "View Billing", group: "Billing", fallback: "<p class='denied'>Upgrade required</p>"
          def BillingBox
            return <section class="billing">Secret Revenue: $99k</section>
          end
        LYNR
        "ui/pages/index.lynr" => <<~'LYNR',
          permission "ops.purge", label: "Purge Queue", group: "Operations"
          def purge_queue
            { "purged" => true }
          end

          route "/api/ops/purge", method: "POST"
          permission "ops.purge"
          def api_purge
            { "purged_api" => true }
          end

          def Index
            count = state(1)
            can_top = isAllowed("board.manage")
            can_snake = is_allowed("board.inspect")
            return (
              <main>
                <h1>Dashboard {count}</h1>
                <div permission="tasks.delete" class="danger-box">DELETE_PANEL</div>
                <AnalyticsChip permission="analytics.view" label="Live KPI" />
                <BillingBox />
                {can_top ? <span class="top-ok">TOP_MANAGER</span> : nil}
                {can_snake ? <span class="snake-ok">TOP_INSPECTOR</span> : nil}
                {is_allowed("tasks.export") ? <a class="exp-link" href="/export">EXPORT_OK</a> : <span class="no-exp">NO_EXPORT</span>}
                {isAllowed("reports.run") && <button class="rep-btn" onClick={-> { count += 1 }}>RUN_REPORT</button>}
                <button class="purge-btn" onClick={-> { purge_queue() }}>Purge</button>
              </main>
            )
          end
        LYNR
      })

      role_basic = Lyn::Permissions.create_role("Basic", slug: "basic", permissions: %w[tasks.delete analytics.view board.manage])
      role_full  = Lyn::Permissions.create_role("Full", slug: "full", permissions: %w[*])
      Lyn::Permissions.create_user_group("Basic Group", slug: "basic-group", role_ids: [role_basic["id"]], member_ids: [1])
      Lyn::Permissions.create_user_group("Full Group", slug: "full-group", role_ids: [role_full["id"]], member_ids: [2])

      app = Lyn::Http::App.from_config(dir, hot: false)
      tester = Lyn::Testing::AppTester.new(app)

      # Compiled JS uses __pe.rb.is_allowed and strips permission attribute
      index_cf = app.project.compiled_files.values.find { |cf| cf.file.end_with?("index.lynr") }
      assert_includes index_cf.js_code, "__pe.rb.is_allowed"
      refute_includes index_cf.js_code, '"permission":'

      # 1. Guest user: denied everything, BillingBox renders fallback, no `permission=` leaks in HTML, meta tag injected
      guest = tester.get("/").assert_ok
      guest_dom = guest.body.gsub(%r{<script\b[^>]*>.*?</script>}m, "")
      refute_includes guest_dom, "DELETE_PANEL"
      refute_includes guest_dom, "Live KPI"
      refute_includes guest_dom, "Secret Revenue"
      assert_includes guest_dom, "Upgrade required"
      refute_includes guest_dom, "TOP_MANAGER"
      assert_includes guest_dom, "NO_EXPORT"
      refute_includes guest_dom, "RUN_REPORT"
      refute_includes guest_dom, 'permission="'
      guest.assert_see('<meta name="lyn-permissions"')

      # Guest hitting permission-guarded RPC & endpoint gets 401
      tester.rpc("purge_queue", []).assert_status(401)
      tester.post_json("/api/ops/purge", {}).assert_status(401)

      # 2. Basic user (id=1): sees tasks.delete, AnalyticsChip, TOP_MANAGER; denied BillingBox, tasks.export, ops.purge
      tester.acting_as({ "id" => 1, "role" => "member" })
      basic = tester.get("/").assert_ok
      basic_dom = basic.body.gsub(%r{<script\b[^>]*>.*?</script>}m, "")
      assert_includes basic_dom, "DELETE_PANEL"
      assert_includes basic_dom, "Live KPI"
      assert_includes basic_dom, "TOP_MANAGER"
      refute_includes basic_dom, "TOP_INSPECTOR"
      assert_includes basic_dom, "Upgrade required"
      refute_includes basic_dom, "Secret Revenue"
      assert_includes basic_dom, "NO_EXPORT"
      refute_includes basic_dom, "RUN_REPORT"
      refute_includes basic_dom, 'permission="'
      basic.assert_see("tasks.delete")

      # Basic user hitting ops.purge RPC & endpoint gets 403
      tester.rpc("purge_queue", []).assert_status(403)
      tester.post_json("/api/ops/purge", {}).assert_status(403)

      # 3. Full wildcard user (id=2): sees everything and succeeds on RPC & endpoint
      tester.acting_as({ "id" => 2, "role" => "member" })
      full = tester.get("/").assert_ok
      full_dom = full.body.gsub(%r{<script\b[^>]*>.*?</script>}m, "")
      assert_includes full_dom, "DELETE_PANEL"
      assert_includes full_dom, "Live KPI"
      assert_includes full_dom, "Secret Revenue"
      assert_includes full_dom, "TOP_MANAGER"
      assert_includes full_dom, "TOP_INSPECTOR"
      assert_includes full_dom, "EXPORT_OK"
      assert_includes full_dom, "RUN_REPORT"
      refute_includes full_dom, 'permission="'

      tester.rpc("purge_queue", []).assert_ok.assert_json_path("result.purged", true)
      tester.post_json("/api/ops/purge", {}).assert_ok.assert_json_path("purged_api", true)
    end
  end

  def test_browser_runtime_is_allowed_in_node_and_nav_js_head_merge
    rb_js = Lyn::Runtime::BrowserRuntime.rb_bundle_for(["is_allowed"])
    nav_js = Lyn::Runtime::BrowserRuntime.dist_file("nav.js")
    assert_includes nav_js, "lyn-permissions", "SPA navigation must update <meta name=\"lyn-permissions\">"

    script = <<~JS
      let metaContent = JSON.stringify(['tasks.*', 'billing:view', 'reports.read']);
      globalThis.window = globalThis;
      globalThis.document = {
        querySelector: (sel) => sel === 'meta[name="lyn-permissions"]'
          ? { getAttribute: (k) => k === 'content' ? metaContent : null }
          : null
      };
      globalThis.__pe = { rb: {} };
      #{rb_js}
      const ok = [
        __pe.rb.is_allowed('tasks.delete') === true,
        __pe.rb.is_allowed('tasks.create') === true,
        __pe.rb.is_allowed('billing:view') === true,
        __pe.rb.is_allowed('users.ban|reports.read') === true,
        __pe.rb.is_allowed('users.ban,billing:refund') === false,
        __pe.rb.is_allowed('users.ban') === false
      ];
      metaContent = JSON.stringify(['*']);
      ok.push(__pe.rb.is_allowed('anything.at.all') === true);
      metaContent = JSON.stringify([]);
      ok.push(__pe.rb.is_allowed('tasks.delete') === false);
      if (!ok.every(Boolean)) {
        console.error('FAILED:', ok);
        process.exit(1);
      }
      console.log('RB_IS_ALLOWED_OK');
    JS

    out, err, status = Open3.capture3("node", stdin_data: script)
    assert status.success?, "Node test failed:\nSTDERR: #{err}\nSTDOUT: #{out}"
    assert_includes out, "RB_IS_ALLOWED_OK"
  end

  def test_project_discovery_and_admin_rbac_api_crud_with_live_ssr_reflection
    Dir.mktmpdir do |dir|
      db_path = File.join(dir, "live_rbac.sqlite3")
      Lyn::Db.connect(db_path)
      Lyn::Db.connection.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, role TEXT, password_hash TEXT)")
      Lyn::Db.table("users").insert(
        "id" => 7,
        "name" => "Grace Dev",
        "email" => "grace@test.io",
        "role" => "member",
        "password_hash" => Lyn::Auth.hash_password("pass123")
      )

      make_project(dir, {
        "ui/pages/index.lynr" => <<~'LYNR'
          permission "reports.export", label: "Export Reports", group: "Reports"
          def ExportBadge
            return <span class="badge">EXPORT_ALLOWED</span>
          end

          def Index
            ok = isAllowed("board.edit")
            return (
              <div>
                <div permission="tasks.archive">ARCHIVE_BOX</div>
                <ExportBadge permission="reports.export" />
                {is_allowed("billing.view") ? <span>BILLING_OK</span> : nil}
                {ok ? <span>EDIT_OK</span> : nil}
              </div>
            )
          end
        LYNR
      })

      Lyn::Permissions.define("custom.programmatic", label: "Programmatic Key", category: "Custom")

      app = Lyn::Http::App.from_config(dir, hot: true)
      app.admin(require_login: false)

      # Static project discovery picks up all .lynr forms + programmatic defines
      discovered = Lyn::Permissions.discover_in_project(app.project)
      keys = discovered.map { |p| p["key"] }
      assert_includes keys, "tasks.archive"
      assert_includes keys, "reports.export"
      assert_includes keys, "billing.view"
      assert_includes keys, "board.edit"
      assert_includes keys, "custom.programmatic"

      # GET /_lyn/admin/api/rbac
      r_state = admin_req(app, "GET", "/_lyn/admin/api/rbac")
      assert_equal 200, r_state.status
      state_json = JSON.parse(r_state.body_string)
      assert_equal "db", state_json["storageMode"]
      assert_includes state_json["permissions"].map { |p| p["key"] }, "tasks.archive"
      assert_equal 1, state_json["users"].length

      # POST /_lyn/admin/api/rbac/permissions (create custom permission object)
      r_perm = admin_req(app, "POST", "/_lyn/admin/api/rbac/permissions", {
        "key" => "ops.deploy",
        "label" => "Trigger Deploy",
        "category" => "Operations",
        "description" => "Deploy releases"
      })
      assert_equal 200, r_perm.status
      assert_equal "ops.deploy", JSON.parse(r_perm.body_string)["permission"]["key"]

      # Before assigning any role, Grace (id=7) cannot see ARCHIVE_BOX or EXPORT_ALLOWED
      tester = Lyn::Testing::AppTester.new(app)
      tester.acting_as({ "id" => 7, "role" => "member" })
      tester.get("/").assert_ok.assert_dont_see("ARCHIVE_BOX").assert_dont_see("EXPORT_ALLOWED")

      # POST /_lyn/admin/api/rbac/roles -> create role granting tasks.archive + reports.export
      r_role = admin_req(app, "POST", "/_lyn/admin/api/rbac/roles", {
        "name" => "Release Ops",
        "description" => "Handles archives and report exports",
        "permissions" => %w[tasks.archive reports.export ops.deploy]
      })
      assert_equal 200, r_role.status
      role_id = JSON.parse(r_role.body_string)["role"]["id"]
      assert_operator role_id, :>, 0

      # POST /_lyn/admin/api/rbac/groups -> create group with role_id and Grace (7) as member
      r_grp = admin_req(app, "POST", "/_lyn/admin/api/rbac/groups", {
        "name" => "Release Team",
        "description" => "Ops engineers",
        "roleIds" => [role_id],
        "memberIds" => ["7"]
      })
      assert_equal 200, r_grp.status
      group_id = JSON.parse(r_grp.body_string)["group"]["id"]

      # GET /_lyn/admin/api/rbac/inspect?userId=7&check=tasks.archive -> shows Release Team, Release Ops, and effective permissions
      r_insp = admin_req(app, "GET", "/_lyn/admin/api/rbac/inspect", nil, query: { "userId" => "7", "check" => "tasks.archive" })
      assert_equal 200, r_insp.status
      insp_json = JSON.parse(r_insp.body_string)
      assert_includes insp_json["permissions"], "tasks.archive"
      assert_includes insp_json["permissions"], "reports.export"
      assert_equal true, insp_json["check"]["allowed"]

      # IMMEDIATE LIVE SSR REFLECTION: Grace now sees ARCHIVE_BOX and EXPORT_ALLOWED!
      tester.get("/").assert_ok.assert_see("ARCHIVE_BOX").assert_see("EXPORT_ALLOWED").assert_dont_see("BILLING_OK")

      # DELETE group, role, custom permission via API
      assert_equal 200, admin_req(app, "DELETE", "/_lyn/admin/api/rbac/groups", { "id" => group_id }).status
      assert_equal 200, admin_req(app, "DELETE", "/_lyn/admin/api/rbac/roles", { "id" => role_id }).status
      assert_equal 200, admin_req(app, "DELETE", "/_lyn/admin/api/rbac/permissions", { "key" => "ops.deploy" }).status

      # Grace is immediately revoked again
      tester.get("/").assert_ok.assert_dont_see("ARCHIVE_BOX").assert_dont_see("EXPORT_ALLOWED")
    end
  end
end
