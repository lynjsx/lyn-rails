# frozen_string_literal: true

require_relative "support/parity_app"

# Addresses that stay on this site, what the Admin Console tells of its items' addresses, and roles and groups that are
# checked and changed as one.
class AddressesAndRolesTest < Minitest::Test
  include ParityApp

  # What a browser reads as another site: it leaves tabs and line breaks out, and \ is a /. NUL goes from the header
  ELSEWHERE = ["//other.example", "/\t/other.example", "/\n/other.example", "/\r\n/other.example", "/\0/other.example", "/\x0b/other.example", "/\x1b/other.example", "/\x7f/other.example",
               "\\\\other.example", "/\\other.example", "\\/other.example", "/\t\\other.example", " //other.example", "\x01//other.example", "\0//other.example", "\t/\n/other.example",
               "http:/other.example", "http:other.example", "https:\\\\other.example", "ht\ttp://other.example", "h\0ttp://other.example", "HTTP://other.example", "javascript:alert(1)",
               "java\nscript:alert(1)", "/\0/other.example\xFF"].freeze

  def test_redirects_do_not_leave_the_site
    ELSEWHERE.each do |url|
      assert_raises(ArgumentError, url.inspect) { Lyn::Http::Response.redirect(url) }
      Lyn::Runtime::Page.reset!
      assert_raises(ArgumentError, url.inspect) { Lyn::Runtime::Page.redirect(url) }
      refute Lyn::Http::Response.local_url?(url)
      assert_nil Lyn::Http::Response.address(url), url.inspect unless url.start_with?("HTTP://")
    end
    ["/", "/a//b", "a", "?q=http://x", "#f", "/x?next=//y", "/é", "/a:b", " /a", "./a:b"].each { |url| assert_equal url, Lyn::Http::Response.redirect(url).headers["location"] }
  ensure
    Lyn::Runtime::Page.reset!
  end

  # In a running app: a page and an endpoint that redirect to what the visitor asks for, and the way to sign in
  def test_redirects_of_an_app
    app = make_app({ "ui/pages/go.lynr" => "def Go(to: \"\")\n  Page.redirect(to)\n  <p>x</p>\nend\n",
                     "ui/pages/members.lynr" => "auth\nroute \"/members/{name}\"\ndef Members(name:)\n  <p>x</p>\nend\n",
                     "ui/api/go.lynr" => "route \"/api/go\", methods: [\"GET\"]\ndef go_there(req)\n  Lyn::Http::Response.redirect(req.query[\"to\"].to_s)\nend\n" })
    capture_io do
      ELSEWHERE.first(24).each do |url|
        ["/go", "/api/go"].each do |path|
          res = app.handle(request("GET", "#{path}?to=#{URI.encode_www_form_component(url)}"))
          assert_equal [500, nil], [res.status, res.headers["location"]], "#{path} #{url.inspect}"
        end
      end
    end
    assert_equal "/ok", app.handle(request("GET", "/go?to=/ok")).headers["location"]
    app.project.config.login_path = "/login"
    ["/members/%09%2Fother.example", "/members/%0a", "/members/%5Cother.example"].each do |path|
      res = app.handle(request("GET", path))
      assert_equal "/login?next=", res.headers["location"][0, 12]
      refute_match(%r{[\x00-\x1f\\]|next=/}, res.headers["location"])
    end
  end

  def test_addresses
    ["/", "/_lyn/studio", "/a b", "http://localhost:3000/x", "https://é.example", "HTTPS://x.example"].each { |url| assert_equal url, Lyn::Http::Response.address(url) }
    ["", nil, "x", "studio", "ftp://x.example", "data:text/html,x", "http:///x", "http://", "http:\\\\x", "/a\tb", "https://x.example/\n"].each { |url| assert_nil Lyn::Http::Response.address(url), url.inspect }
  end

  def test_the_addresses_the_admin_console_sends
    api = <<~'LYNR'
      admin group: "Shop"
      route "/api/orders/:id/lines/{line}", methods: ["GET"]
      def order_line(id, line)
        { id: id, line: line }
      end

      admin group: "Shop"
      route "api/health:check", methods: ["GET"]
      def health_check
        { ok: true }
      end
    LYNR
    app = make_app({ "ui/api/orders.lynr" => api, "ui/pages/show.lynr" => "route \"orders/:id\"\ndef Show(id:)\n  <p>{id}</p>\nend\n" })
    items = parse(admin(app, "GET", "/api/schema"))["items"].to_h { |i| [i["fn"], i] }
    assert_equal ["/api/orders/{id}/lines/{line}", %w[id line]], items["order_line"].values_at("path", "placeholders")
    assert_equal "/api/health:check", items["health_check"]["path"]
    assert_equal ["/", "/orders/:id"], studio(app, "routes")[1]["pages"].map { |p| p["path"] }.sort
    assert_equal 200, app.handle(request("GET", "/api/orders/7/lines/2")).status

    # Settings that are no address of a page
    { "/_lyn/studio" => "/_lyn/studio", "https://studio.example/x" => "https://studio.example/x", "//other.example" => nil, "/\t/other.example" => nil, "javascript:alert(1)" => nil, nil => nil, "" => nil }.each do |set, sent|
      panel = Lyn::AdminPanel.new(app.project, allow_loopback_dev: true, studio_url: -> { set })
      assert_equal [sent], [parse(panel.handle(request("GET", "/_lyn/admin/api/schema", headers: { "X-Lyn-Admin" => "1" })))["studioUrl"]], set.inspect
    end
    { "back//office/" => "/back//office", "//office" => "/office", "/" => "/_lyn/admin", "/a\n/b" => "/_lyn/admin", "\\\\office" => "/_lyn/admin" }.each do |set, used|
      assert_equal used, Lyn::AdminPanel.new(app.project, prefix: set).prefix, set.inspect
    end
  end

  # Refresh reads again what only reads. What does something is never run without somebody asking for it
  def test_what_loads_by_itself
    app = make_app
    %w[table stats log detail chart form action import custom].each do |type|
      [nil, true, false].each { |auto| Lyn::Admin.register("#{type} #{auto.inspect}", type: type, auto_load: auto) { [] } }
    end
    loads = parse(admin(app, "GET", "/api/schema"))["items"].select { |i| i["autoLoad"] }.map { |i| i["id"].delete_prefix("registered:") }
    assert_equal %w[table stats log detail chart].flat_map { |type| ["#{type} nil", "#{type} true"] }.sort, loads.sort
  end

  # --- Roles and groups -----------------------------------------------------------------------------------------------

  STORES = { "memory" => nil, "sqlite" => :sqlite, "the sqlite3 tool" => :sqlite_cli }.freeze

  def each_store
    STORES.each do |name, driver|
      reset_lyn!
      Lyn::Db.connect(File.join(@dir, "#{driver}.sqlite3"), driver: driver) if driver
      yield name, make_app
    end
  end

  def saved
    [Lyn::Permissions.list_roles, Lyn::Permissions.list_user_groups]
  end

  def test_roles_and_groups_that_do_not_exist
    each_store do |store, app|
      call = ->(path, body) { admin(app, "POST", "/api/rbac/#{path}", body).then { |res| [res.status, parse(res)["error"]] } }
      role = parse(admin(app, "POST", "/api/rbac/roles", { name: "Editor", permissions: %w[tasks.edit tasks.see] }))["role"]
      group = parse(admin(app, "POST", "/api/rbac/groups", { name: "Team", roleIds: [role["id"]], memberIds: %w[1 nobody-yet] }))["group"]
      assert_equal [%w[tasks.edit tasks.see], [role["id"]], %w[1 nobody-yet]], [role["permissions"].sort, group["roleIds"], group["memberIds"]], store
      before = saved
      assert_equal [422, "Role #99 not found."], call.("roles", { id: 99, name: "New name", permissions: ["*"] }), store
      assert_equal [422, "User group #99 not found."], call.("groups", { id: 99, name: "New name", roleIds: [role["id"]], memberIds: ["1"] }), store
      assert_equal [422, "Role #99 not found."], call.("groups", { id: group["id"], name: "New name", roleIds: [role["id"], 99], memberIds: [] }), store
      assert_equal [422, "Role #99 not found."], call.("groups", { name: "Another", roleIds: [99] }), store
      assert_equal before, saved, "#{store}: nothing changed"

      changed = parse(admin(app, "POST", "/api/rbac/roles", { id: role["id"], name: "Writer", permissions: ["tasks.see"] }))["role"]
      assert_equal ["Writer", ["tasks.see"]], changed.values_at("name", "permissions"), "#{store}: the answer is what is stored now"
      changed = parse(admin(app, "POST", "/api/rbac/groups", { id: group["id"], name: "Crew", roleIds: [], memberIds: ["2"] }))["group"]
      assert_equal ["Crew", [], ["2"]], changed.values_at("name", "roleIds", "memberIds"), store
    end
  end

  def table(name) = Lyn::Db.table(Lyn::Permissions.const_get("TABLE_#{name}"))

  # Looking at Access Control leaves a database as it is; the first change makes the tables
  def test_reading_makes_no_tables
    app = make_app
    Lyn::Db.connect(file = File.join(@dir, "empty.sqlite3"))
    Lyn::Db.connection.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, role TEXT); INSERT INTO users VALUES (1, 'Maya', 'admin');")
    before = File.binread(file)
    @cookie = cookie_of(admin(app, "POST", "/api/dev-login", { "id" => 1 }))
    ["", "/", "/login", "/api/schema", "/api/docs", "/api/rbac", "/api/rbac/inspect?userId=1&check=a.b"].each do |path|
      assert_equal 200, admin(app, "GET", path, cookie: @cookie).status, path
    end
    state = parse(admin(app, "GET", "/api/rbac", cookie: @cookie))
    assert_equal [true, [], [], ["Maya"]], [*state.values_at("dbAvailable", "roles", "groups"), state["users"].map { |u| u["name"] }]
    assert_equal [%w[users], before], [Lyn::Db.connection.tables, File.binread(file)]
    assert_equal 200, admin(app, "POST", "/api/rbac/roles", { name: "Editor" }, cookie: @cookie).status
    assert_operator Lyn::Db.connection.tables.length, :>, 1
    Lyn::Db.reset!
    assert_equal false, parse(admin(app, "GET", "/api/rbac"))["dbAvailable"], "without a database"
  end

  # Rows of an earlier version, or written by hand: they aren't listed, give nobody a permission, and don't come back to
  # life when a role or a group gets their id
  def test_rows_of_roles_and_groups_that_are_gone
    (STORES.keys - ["memory"]).each do |store|
      reset_lyn!
      Lyn::Db.connect(File.join(@dir, "rows-#{store}.sqlite3"), driver: STORES[store])
      app = make_app
      role = Lyn::Permissions.create_role("Editor", permissions: %w[tasks.edit])["id"]
      team = Lyn::Permissions.create_user_group("Team", role_ids: [role], member_ids: %w[1])["id"]
      ghost = role + 1
      no_team = team + 1
      table(:GROUP_ROLES).insert("group_id" => team, "role_id" => ghost)
      table(:GROUP_ROLES).insert("group_id" => no_team, "role_id" => role)
      table(:GROUP_MEMBERS).insert("group_id" => no_team, "user_id" => "2")
      table(:USER_ROLES).insert("user_id" => "3", "role_id" => ghost)
      table(:ROLE_PERMISSIONS).insert("role_id" => ghost, "permission_key" => "secret.see")
      Lyn::Permissions.clear_cache!
      may = -> { %w[1 2 3].map { |id| Lyn::Permissions.effective_permissions({ "id" => id }) } }
      assert_equal [%w[tasks.edit], [], []], may.call, store
      state = parse(admin(app, "GET", "/api/rbac"))
      assert_equal [[[team], 1]], state["roles"].map { |r| r.values_at("groupIds", "groupCount") }, store
      assert_equal [[[role], ["Editor"], %w[tasks.edit]]], state["groups"].map { |g| [g["roleIds"], g["roles"].map { |r| r["name"] }, g["effectivePermissions"]] }, store
      assert_equal [], Lyn::Permissions.inspect_user({ "id" => "3" })["roles"], store

      assert_equal [ghost, no_team], [Lyn::Permissions.create_role("New")["id"], Lyn::Permissions.create_user_group("New")["id"]], "#{store}: they have those ids now"
      assert_equal [%w[tasks.edit], [], []], may.call, "#{store}: and nobody has what the old rows say"
      assert_equal [[], [], []], Lyn::Permissions.get_role(ghost).values_at("permissions", "groupIds") + [Lyn::Permissions.get_user_group(no_team)["memberIds"]], store
    end
  end

  # The app's own calls are checked as the console's are
  def test_the_apps_own_calls
    each_store do |store|
      role = Lyn::Permissions.create_role("Editor", permissions: %w[a.b])["id"]
      team = Lyn::Permissions.create_user_group("Team", role_ids: [role.to_s, "", nil, role], member_ids: [1, " "])
      assert_equal [[role], %w[1]], team.values_at("roleIds", "memberIds"), store
      before = saved
      { "Role #99 not found." => [-> { Lyn::Permissions.set_group_roles(team["id"], [role, 99]) }, -> { Lyn::Permissions.set_user_roles("1", [99]) },
                                  -> { Lyn::Permissions.set_role_permissions(99, ["*"]) }, -> { Lyn::Permissions.create_user_group("X", role_ids: [99]) },
                                  -> { Lyn::Permissions.update_user_group(team["id"], name: "X", role_ids: [99]) }, -> { Lyn::Permissions.update_role(99, name: "X") }],
        "Role #1x not found." => [-> { Lyn::Permissions.set_group_roles(team["id"], ["1x"]) }],
        "User group #99 not found." => [-> { Lyn::Permissions.set_group_roles(99, [role]) }, -> { Lyn::Permissions.set_group_members(99, ["1"]) },
                                        -> { Lyn::Permissions.update_user_group(99, name: "X") }] }.each do |message, calls|
        calls.each { |call| assert_equal message, assert_raises(ArgumentError, store, &call).message, store }
      end
      assert_equal before, saved, store
      assert_equal [role], Lyn::Permissions.set_user_roles("7", [role]), store
      assert_equal %w[a.b], Lyn::Permissions.effective_permissions({ "id" => 7 }), store
      assert_equal [true, false], [Lyn::Permissions.delete_role(role), Lyn::Permissions.delete_role(role)], store
      assert_equal [[], []], [Lyn::Permissions.effective_permissions({ "id" => 7 }), Lyn::Permissions.get_user_group(team["id"])["roleIds"]], store
      assert_equal [true, false], [Lyn::Permissions.delete_user_group(team["id"]), Lyn::Permissions.delete_user_group(team["id"])], store
    end
  end

  # Two changes at the same time: the second one's checks wait for what the first one stores
  def test_changes_one_after_the_other
    each_store do |store, _app|
      next if store == "sqlite" # (the database's transaction does it)
      order = []
      second = nil
      Lyn::Permissions.together do
        second = Thread.new { Lyn::Permissions.together { order << :second } }
        second.join(0.2)
        order << :first
      end
      second.join
      assert_equal %i[first second], order, store
    end
  end

  # A change that fails halfway leaves everything as it was: the group keeps its roles
  def test_a_change_that_fails_halfway
    each_store do |store, app|
      next unless store == "sqlite"
      role = parse(admin(app, "POST", "/api/rbac/roles", { name: "Editor", permissions: %w[tasks.edit] }))["role"]
      group = parse(admin(app, "POST", "/api/rbac/groups", { name: "Team", roleIds: [role["id"]], memberIds: %w[1] }))["group"]
      before = saved
      Lyn::Db.connection.execute("CREATE TRIGGER no_more BEFORE INSERT ON #{Lyn::Permissions::TABLE_GROUP_MEMBERS} BEGIN SELECT RAISE(ABORT, 'disk full'); END")
      Lyn::Db.connection.execute("CREATE TRIGGER no_more2 BEFORE INSERT ON #{Lyn::Permissions::TABLE_ROLE_PERMISSIONS} BEGIN SELECT RAISE(ABORT, 'disk full'); END")
      capture_io do
        assert_operator admin(app, "POST", "/api/rbac/groups", { id: group["id"], name: "Crew", roleIds: [], memberIds: ["2"] }).status, :>=, 400, store
        assert_operator admin(app, "POST", "/api/rbac/roles", { id: role["id"], name: "Writer", permissions: ["tasks.see"] }).status, :>=, 400, store
        # Taken away: from everybody, or from nobody
        [[:ROLES, "roles", role["id"]], [:GROUPS, "groups", group["id"]]].each do |table, path, id|
          Lyn::Db.connection.execute("CREATE TRIGGER stays_#{path} BEFORE DELETE ON #{Lyn::Permissions.const_get("TABLE_#{table}")} BEGIN SELECT RAISE(ABORT, 'disk full'); END")
          assert_operator admin(app, "DELETE", "/api/rbac/#{path}", { id: id }).status, :>=, 400, path
        end
      end
      assert_equal before, saved, store
    end
  end
end
