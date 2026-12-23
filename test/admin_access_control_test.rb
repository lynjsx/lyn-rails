# frozen_string_literal: true

require_relative "support/parity_app"

# The Admin Console's API as someone who is not its owner meets it: roles and groups, the sign-in form, sessions, the
# schema's shapes and invoke.
class AdminAccessControlTest < Minitest::Test
  include ParityApp

  RBAC = [["GET", "/api/rbac"], ["POST", "/api/rbac/permissions"], ["DELETE", "/api/rbac/permissions"],
          ["POST", "/api/rbac/roles"], ["DELETE", "/api/rbac/roles"], ["POST", "/api/rbac/groups"],
          ["DELETE", "/api/rbac/groups"], ["GET", "/api/rbac/inspect?userId=1"]].freeze

  # An app whose console is open to holders of "console" (users 1 = administrator, 2 = may edit roles, 3 = only looks)
  def guarded_app
    users_table!([{ "name" => "Maya", "email" => "maya@example.com", "role" => "admin" },
                  { "name" => "Rita", "email" => "rita@example.com", "role" => "role_editor" },
                  { "name" => "Vera", "email" => "vera@example.com", "role" => "viewer" }])
    app = make_app({}, {}, admin: { ability: "console" })
    Lyn::Permissions.create_role("Role editor", slug: "role_editor", permissions: %w[console admin.rbac tasks.edit])
    Lyn::Permissions.create_role("Viewer", slug: "viewer", permissions: %w[console])
    Lyn::Permissions.create_role("Boss", slug: "boss", permissions: %w[*])
    Lyn::Permissions.create_role("Admin", slug: "admin", permissions: %w[*])
    app
  end

  def sign_in(app, email)
    res = admin(app, "POST", "/api/login", { email: email, password: "s3cret-pass" })
    assert_equal 200, res.status, res.body_string
    cookie_of(res)
  end

  def roles
    Lyn::Permissions.list_roles.to_h { |r| [r["slug"], r] }
  end

  def test_every_access_control_route_needs_the_permission
    app = guarded_app
    viewer = sign_in(app, "vera@example.com")
    before = JSON.generate([Lyn::Permissions.list_roles, Lyn::Permissions.list_user_groups])
    RBAC.each do |method, path|
      body = method == "GET" ? nil : { id: 1, key: "tasks.edit", name: "x" }
      assert_equal 401, admin(app, method, path, body).status, "#{method} #{path} signed out"
      res = admin(app, method, path, body, cookie: viewer)
      assert_equal 403, res.status, "#{method} #{path}"
      assert_includes parse(res)["error"], "admin.rbac"
    end
    assert_equal before, JSON.generate([Lyn::Permissions.list_roles, Lyn::Permissions.list_user_groups])
    assert_equal 200, admin(app, "GET", "/api/schema", cookie: viewer).status, "the rest of the console is open to them"

    editor = sign_in(app, "rita@example.com")
    RBAC.each do |method, path|
      body = method == "GET" ? nil : { id: 1 }
      assert_equal 403, admin(app, method, path, body, cookie: editor, headers: { "X-Lyn-Admin" => "" }).status, "#{method} #{path} without the header"
      assert_equal 403, admin(app, method, path, body, cookie: editor, headers: { "Sec-Fetch-Site" => "cross-site" }).status
      wrong = method == "GET" ? "POST" : "PUT"
      assert_equal 405, admin(app, wrong, path, {}, cookie: editor).status, "#{wrong} #{path}"
    end
    assert_equal 404, admin(app, "GET", "/api/rbac/nothing", cookie: editor).status
  end

  def test_someone_who_edits_roles_gives_out_only_what_they_hold
    app = guarded_app
    editor = sign_in(app, "rita@example.com")
    call = ->(method, path, body) { admin(app, method, "/api/rbac/#{path}", body, cookie: editor) }
    all = roles

    refused = {
      "a new role with everything" => ["POST", "roles", { name: "Mine", permissions: ["*"] }],
      "a new role, spelled differently" => ["POST", "roles", { name: "Mine", permissions: [" ADMIN.Users "] }],
      "their own role made larger" => ["POST", "roles", { id: all["role_editor"]["id"], name: "Role editor", permissions: %w[console admin.rbac users.delete] }],
      "a larger role taken over" => ["POST", "roles", { id: all["boss"]["id"], name: "Boss", permissions: [] }],
      "a larger role deleted" => ["DELETE", "roles", { id: all["boss"]["id"] }],
      "a group with a larger role" => ["POST", "groups", { name: "Us", roleIds: [all["boss"]["id"]], memberIds: ["2"] }],
      "a permission they don't hold, defined" => ["POST", "permissions", { key: "users.delete" }],
      "a permission they don't hold, taken from every role" => ["DELETE", "permissions", { key: "*" }]
    }
    refused.each do |what, (method, path, body)|
      res = call.(method, path, body)
      assert_equal 403, res.status, "#{what}: #{res.body_string}"
      assert_includes parse(res)["error"], "you don't hold it yourself", what
    end
    assert_equal all, roles

    # A role that does not exist yet: whoever creates it later would hand it to these members
    res = call.("POST", "groups", { name: "Later", roleIds: [all.values.map { |r| r["id"] }.max + 1], memberIds: ["2"] })
    assert_equal 422, res.status, res.body_string
    assert_includes parse(res)["error"], "not found"
    assert_empty Lyn::Permissions.list_user_groups
    refute Lyn::Permissions.allowed?("users.delete", { "id" => 2, "role" => "role_editor" })

    res = call.("POST", "roles", { name: "Task editor", permissions: ["tasks.edit"] })
    assert_equal 200, res.status, res.body_string
    group = parse(call.("POST", "groups", { name: "Team", roleIds: [parse(res)["role"]["id"]], memberIds: [3, "x-7"] }))["group"]
    assert_equal %w[3 x-7], group["memberIds"]
    assert Lyn::Permissions.allowed?("tasks.edit", { "id" => 3, "role" => "viewer" })
  end

  def test_the_shapes_the_page_reads
    app = guarded_app
    cookie = sign_in(app, "maya@example.com")
    ask = ->(method, path, body = nil) { parse(admin(app, method, "/api/rbac#{path}", body, cookie: cookie)) }

    perm = ask.("POST", "/permissions", { key: "Tasks.Archive", label: "Archive \u{1F4E6}", category: "", description: "</script>" })["permission"]
    assert_equal({ "key" => "tasks.archive", "label" => "Archive \u{1F4E6}", "category" => "Tasks", "description" => "</script>", "isCustom" => true }, perm)
    role = ask.("POST", "/roles", { name: "Archivist", permissions: %w[tasks.archive tasks.archive tasks.edit] })["role"]
    group = ask.("POST", "/groups", { name: "Records", roleIds: [role["id"]], memberIds: ["3"] })["group"]
    assert_equal [1, [{ "id" => role["id"], "slug" => "archivist", "name" => "Archivist", "permissionCount" => 2 }], %w[tasks.archive tasks.edit]],
                 group.values_at("memberCount", "roles", "effectivePermissions")

    state = ask.("GET", "")
    assert_equal [true, true], state.values_at("ok", "dbAvailable")
    assert_equal true, state["permissions"].find { |p| p["key"] == "tasks.archive" }["isCustom"]
    role = state["roles"].find { |r| r["slug"] == "archivist" }
    assert_equal [2, 1, [group["id"]], false], role.values_at("permissionCount", "groupCount", "groupIds", "isSystem")
    assert_equal({ "id" => "3", "name" => "Vera", "email" => "vera@example.com", "role" => "viewer" }, state["users"].last)

    seen = ask.("GET", "/inspect?userId=3&check=tasks.delete%7Ctasks.archive")
    assert_equal [{ "id" => group["id"], "slug" => "records", "name" => "Records" }], seen["groups"]
    assert_equal({ "archivist" => ["group: Records"], "viewer" => ["user.role (viewer)"] }, seen["roles"].to_h { |r| r.values_at("slug", "sources") })
    assert_equal %w[console tasks.archive tasks.edit], seen["permissions"]
    assert_equal({ "key" => "tasks.delete|tasks.archive", "allowed" => true }, seen["check"])
    refute seen.key?("effectivePermissions") # (the page reads permissions)

    assert_equal [true, true], [ask.("DELETE", "/groups?id=#{group['id']}"), ask.("DELETE", "/roles", { id: role["id"].to_s })].map { |r| r["deleted"] }
    assert_equal({ "ok" => true, "deleted" => false }, ask.("DELETE", "/roles", { id: 9999 }))
    assert_equal true, ask.("DELETE", "/permissions?key=tasks.archive")["deleted"]
  end

  def test_inspect_knows_only_real_accounts_and_shows_no_secrets
    app = guarded_app
    Lyn::Db.connection.execute("ALTER TABLE users ADD COLUMN totp_secret TEXT DEFAULT 'JBSWY3DP'")
    cookie = sign_in(app, "maya@example.com")
    res = admin(app, "GET", "/api/rbac/inspect?userId=3", cookie: cookie)
    assert_equal({ "id" => "3", "name" => "Vera", "email" => "vera@example.com", "role" => "viewer" }, parse(res)["user"])
    refute_match(/JBSWY3DP|password/, res.body_string)

    ["999", "3abc", "nobody", "%27%20OR%201%3D1", "3%00x", "9007199254740993"].each do |id|
      res = admin(app, "GET", "/api/rbac/inspect?userId=#{id}&check=console", cookie: cookie)
      assert_equal 404, res.status, "#{id}: #{res.body_string}"
      assert_equal false, parse(res)["ok"]
    end
    assert_equal 400, admin(app, "GET", "/api/rbac/inspect", cookie: cookie).status
  end

  def test_fields_of_the_wrong_type
    app = guarded_app
    cookie = sign_in(app, "maya@example.com")
    before = JSON.generate([Lyn::Permissions.list_roles, Lyn::Permissions.list_user_groups])
    paths = %w[/api/rbac/permissions /api/rbac/roles /api/rbac/groups]
    paths.each do |path|
      ["", "{", "null", "[]", "7", '"x"'].each do |body|
        assert_equal 400, admin(app, "POST", path, body, cookie: cookie).status, "#{path} #{body}"
      end
      assert_equal 422, admin(app, "POST", path, {}, cookie: cookie).status, "#{path} without a name"
      assert_equal 400, admin(app, "DELETE", path, "", cookie: cookie).status, "#{path} without an id"
    end
    wrong = {
      "/api/rbac/permissions" => [{ key: ["a"] }, { key: "a.b", label: {} }, { key: "a.b", description: true }, { key: "a b" }, { key: "</script>" }],
      "/api/rbac/roles" => [{ name: ["a"] }, { name: "x", permissions: "*" }, { name: "x", permissions: [["*"]] }, { name: "x", permissions: { "0" => "*" } },
                            { name: "x", id: "1; DROP" }, { name: "x", id: 1.5 }, { name: "x", id: -1 }, { name: "x", id: true }, { name: "x", id: 99_999 }],
      "/api/rbac/groups" => [{ name: 1.5, roleIds: "1" }, { name: "x", roleIds: ["a"] }, { name: "x", roleIds: [0] }, { name: "x", memberIds: [nil] },
                             { name: "x", memberIds: [{ id: 1 }] }, { name: "x", id: 99_999 }]
    }
    wrong.each do |path, bodies|
      bodies.each do |body|
        res = admin(app, "POST", path, body, cookie: cookie)
        assert_equal 422, res.status, "#{path} #{body}: #{res.body_string}"
        assert_equal false, parse(res)["ok"]
      end
    end
    assert_equal before, JSON.generate([Lyn::Permissions.list_roles, Lyn::Permissions.list_user_groups])
  end

  # What is saved without a database is gone at the next start: the page is told, so that it doesn't offer it
  # The database is well, but the app's own lookup of who is asking throws: nobody gets in, the developer included, unless
  # the console has a way in of its own
  def test_a_lookup_of_the_apps_own_that_throws
    { {} => 503, { built_in_login: true } => 503, { require_login: false } => 200, { guard: ->(_req) { true } } => 200 }.each do |options, status|
      app = make_app({}, {}, admin: options)
      app.project.config.auth_resolver = ->(_req) { raise "no answer from the directory" }
      answer = admin(app, "GET", "/api/rbac")
      assert_equal status, answer.status, options.keys.to_s
      refute_includes answer.body_string, "directory"
      assert_equal status == 200 ? 200 : 403, admin(app, "GET", "/").status, options.keys.to_s
    end
  end

  # Lyn::Auth.users_provider as an object that looks a user up by what the sign-in form sent
  def test_users_from_an_object
    provider = Struct.new(:row) { def find_by_credentials(creds) = creds["email"] == row["email"] ? row : nil }
    Lyn::Auth.configure(users_provider: provider.new({ "id" => 7, "name" => "Ana", "email" => "ana@example.com", "role" => "admin", "password_hash" => password_hash }))
    app = make_app(admin: { require_login: true })
    sign_in = ->(email, password) { app.handle(request("POST", "/_lyn/admin/api/login", headers: { "X-Lyn-Admin" => "1", "Content-Type" => "application/json" }, body: JSON.generate({ email: email, password: password }))) }
    assert_equal "Ana", Lyn::Auth.attempt("email" => "ana@example.com", "password" => "s3cret-pass")["name"]
    assert_nil Lyn::Auth.attempt("email" => "ana@example.com", "password" => "wrong")
    # The console would have to find the account again by its id: it says what it needs, not a 500
    res = sign_in.("ana@example.com", "s3cret-pass")
    assert_equal [400, true], [res.status, parse(res)["error"].include?("authenticate:")]
    assert_equal [200, []], studio(app, "impersonation").then { |status, data| [status, data["accounts"]] }, "it can't list them"
    assert_equal 404, studio(app, "impersonation/start", { email: "ana@example.com" })[0]
  end

  # An app whose signed-in user is an object (a model), not a Hash
  def test_users_that_are_objects
    person = Struct.new(:id, :name, :role)
    nobody = Struct.new(:id)
    ENV["LYN_ADMIN_PASSWORD"] = "supersecret"
    { person.new(1, "Maya", "admin") => 200, person.new(2, "Bob", "member") => 403, nobody.new(3) => 403, nil => 401 }.each do |user, status|
      app = make_app
      app.project.config.auth_resolver = ->(_req) { user }
      assert_equal status, app.handle(request("GET", "/_lyn/admin/api/schema", headers: { "X-Lyn-Admin" => "1" })).status, user.inspect
    end
  end

  def test_without_a_database
    app = make_app
    Lyn::Permissions.create_role("From boot", permissions: %w[a.b])
    state = parse(admin(app, "GET", "/api/rbac"))
    assert_equal [true, false, []], state.values_at("ok", "dbAvailable", "users")
    assert_equal ["from_boot"], state["roles"].map { |r| r["slug"] }
    assert_equal 404, admin(app, "GET", "/api/rbac/inspect?userId=1").status
  end

  def test_a_file_with_invalid_utf_8_does_not_close_access_control
    app = make_app({ "ui/pages/index.lynr" => "def Index\n  <p permission=\"tasks.see\">Home</p>\nend\n" })
    write("ui/pages/broken.lynr", "# \xFF\xFE\ndef Broken\n  <p permission=\"other.see\">x</p>\nend\n".b)
    state = Lyn::Permissions.discover_in_project(app.project)
    assert_includes state.map { |p| p["key"] }, "tasks.see"
  end

  def test_the_sign_in_form_takes_only_text
    users_table!
    app = make_app({}, {}, admin: { require_login: true })
    login = ->(body) { admin(app, "POST", "/api/login", body) }
    ['{"email":["maya@example.com"],"password":"s3cret-pass"}', '{"email":{"a":1},"password":"x"}', '{"email":"maya@example.com","password":["s3cret-pass"]}',
     '{"email":"maya@example.com","password":{"$ne":""}}', '{"email":"maya@example.com","password":true}', "{}", ""].each do |body|
      assert_equal 422, login.(body).status, body
      Lyn::AdminPanel.reset_rate_limits!
    end
    ["{", "[]", "null", "\xFF".b].each { |body| assert_equal 400, login.(body).status, body.inspect }
    Lyn::AdminPanel.reset_rate_limits!
    assert_equal 401, login.({ email: "maya@example.com", password: " s3cret-pass" }).status, "a password is not trimmed"
    assert_equal 401, login.({ email: "maya@example.com\0x", password: "s3cret-pass" }).status
    assert_equal 200, login.({ email: " Maya@Example.com ", password: "s3cret-pass" }).status
  end

  def test_sessions_that_ended
    users_table!
    app = make_app({}, {}, admin: { require_login: true })
    cookie = sign_in(app, "maya@example.com")
    status = ->(c) { admin(app, "GET", "/api/rbac", cookie: c).status }
    assert_equal 200, status.(cookie)

    name, token = cookie.split("=", 2)
    assert_equal 401, status.("#{name}=#{token[0...-2]}xx"), "a changed signature"
    head, *rest = token.split(".")
    assert_equal 401, status.(["#{name}=#{head.swapcase}", *rest].join(".")), "changed data"
    assert_equal 401, status.("#{name}=#{Lyn::Auth.sign_token({ 'id' => 1, 'role' => 'admin' }, purpose: 'other', ttl: 60)}"), "another purpose's token"
    data = Lyn::Auth.verify_token(token, purpose: "lyn_admin_session")
    assert_in_delta Time.now.to_i + 8 * 3600, data.delete("_exp"), 60
    signed = ->(ttl) { "#{name}=#{Lyn::Auth.sign_token(data, purpose: 'lyn_admin_session', ttl: ttl)}" }
    assert_equal [200, 401], [status.(signed.(5)), status.(signed.(-5))], "until it expires"

    Lyn::Db.table("users").where("id", 1).update("role" => "member")
    assert_equal 403, status.(cookie), "no longer an administrator"
    Lyn::Db.table("users").where("id", 1).update("role" => "admin")
    assert_equal 200, status.(cookie)
    Lyn::Db.table("users").where("id", 1).delete
    assert_equal 401, status.(cookie), "deleted"

    Lyn::Db.table("users").insert("id" => 1, "name" => "New", "email" => "new@example.com", "role" => "admin", "password_hash" => "")
    assert_equal 401, status.(cookie), "another account that got the id"
  end

  def test_signing_out_ends_the_session_on_the_server
    users_table!
    app = make_app({}, {}, admin: { require_login: true })
    cookie = sign_in(app, "maya@example.com")
    assert_equal 200, admin(app, "POST", "/api/logout", {}, cookie: cookie).status
    assert_equal 401, admin(app, "GET", "/api/schema", cookie: cookie).status
  end

  def test_registered_items
    app = make_app
    Lyn::Admin.group("System", icon: "cog", order: 3)
    Lyn::Admin.register("flush cache", group: "System", type: Lyn::Admin::ACTION, fields: { "limit" => { "default" => 5 } }) do |limit, dry = true|
      { "limit" => limit, "dry" => dry }
    end
    Lyn::Admin.register("pair", group: "Other", type: Lyn::Admin::FORM) { |a = 1, b = 2| [a, b] }
    schema = parse(admin(app, "GET", "/api/schema"))
    item = schema["items"].find { |i| i["fn"] == "flush cache" }
    assert_equal ["registered:flush cache", "admin_rpc", "registered", "", nil, "POST"], item.values_at("id", "kind", "discovery", "icon", "path", "method")
    assert_equal [["limit", "arg", "int", 5, "", ""], ["dry", "arg", "mixed", nil, "", ""]],
                 item["params"].map { |p| p.values_at("name", "source", "valueType", "default", "placeholder", "help") }
    assert_equal({ "action" => 1 }, schema["groups"].find { |g| g["name"] == "System" }["types"])
    assert_equal({ "total" => 2, "groups" => 2, "endpoints" => 0, "rpcs" => 0, "adminRpcs" => 2, "byType" => { "action" => 1, "form" => 1 } }, schema["counts"])

    invoke = ->(id, args) { parse(admin(app, "POST", "/api/invoke", { id: id, args: args })) }
    assert_equal({ "limit" => 3, "dry" => true }, invoke.("registered:flush cache", { limit: 3 })["result"].merge("dry" => true))
    assert_equal [1, 7], invoke.("registered:pair", { a: 1, b: 7 })["result"]
    refused = invoke.("registered:pair", { b: 7 }) # b must not arrive as a
    assert_equal [false, 422], refused.values_at("ok", "status")
    assert_includes refused["error"], '"a"'
  end

  def test_invoke_reads_its_body_by_type
    app = make_app
    Lyn::Admin.register("echo", group: "System", type: Lyn::Admin::FORM) { |text| { "text" => text } }
    send_body = ->(body) { admin(app, "POST", "/api/invoke", body) }
    ["", "{", "[]", "null", '"registered:echo"', "{}", '{"id":""}'].each { |body| assert_equal 400, send_body.(body).status, body }
    ['{"id":["registered:echo"]}', '{"id":"registered:echo","args":"text"}', '{"id":"registered:echo","args":["x"]}', '{"id":"registered:echo","args":7}'].each do |body|
      assert_equal 422, send_body.(body).status, body
    end
    assert_equal 404, send_body.({ id: "registered:nothing" }).status
    assert_equal 405, admin(app, "GET", "/api/invoke").status
    text = "\u{1F600} \"quotes\" </script>\n\0"
    res = send_body.({ id: "registered:echo", args: { text: text } })
    assert_equal [200, text], [res.status, parse(res)["result"]["text"]]
    assert_equal [200, nil], send_body.({ id: "registered:echo", args: nil }).then { |r| [r.status, parse(r)["result"]["text"]] }
  end
end
