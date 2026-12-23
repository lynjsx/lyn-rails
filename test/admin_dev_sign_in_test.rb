# frozen_string_literal: true

require_relative "support/dev_app"

# Who may use the Admin Console's sign-in without a password (the quick sign-in list and POST api/dev-login), and which
# hosts the console answers in development. The attacker here is a visitor of a tunnel, or a page after a DNS rebinding:
# the connection comes from 127.0.0.1 and everything else is theirs to choose. (Which headers count, and how they are
# read, is in local_visitor_test.rb.)
class AdminDevSignInTest < Minitest::Test
  include DevApp

  LOCAL = "localhost:8080"
  TUNNEL = "abc.example-tunnel.dev"

  def setup
    super
    users_table!
  end

  def dev_login(app, id: 1, **opts)
    admin(app, "POST", "/api/dev-login", { "id" => id }, **opts)
  end

  def assert_refused(app, why, **opts)
    res = dev_login(app, **opts)
    assert_equal 403, res.status, "#{why}: #{res.body_string[0, 300]}"
    assert_nil res.headers["set-cookie"], "#{why}: signed somebody in"
    refute_includes admin(app, "GET", "/login", **opts).body_string, "maya@example.com", "#{why}: the login page lists accounts"
  end

  def test_the_developer_may_sign_in_without_a_password
    app = make_app
    ["localhost", "localhost:8080", "LOCALHOST:8080", "myapp.localhost:3000", "127.0.0.1", "127.0.0.1:8080", "127.1.2.3:80",
     "[::1]:8080", "[::1]"].each do |host|
      assert_includes admin(app, "GET", "", host: host).body_string, "maya@example.com", host
      res = dev_login(app, host: host, headers: { "Origin" => "http://#{host.downcase}", "Sec-Fetch-Site" => "same-origin" })
      assert_equal 200, res.status, host
      assert_equal "Maya", parse(res)["user"]["name"]
      assert_equal 200, admin(app, "GET", "/api/schema", host: host, cookie: cookie_of(res)).status
    end
    assert_equal 403, dev_login(app, id: 2).status, "not an administrator"
  end

  # "Does the app have accounts?" has no answer while its database can't be reached: that is not "no"
  def test_closed_while_the_accounts_cant_be_read
    app = make_app
    session = cookie_of(dev_login(app))
    logged = []
    log_to = lambda do |a|
      a.project.config.error_logger = ->(e, _req) { logged << e.message }
      a
    end
    broken_database!
    app = log_to.(make_app)
    credentials = { "email" => "maya@example.com", "password" => "s3cret-pass", "fn" => "x" }
    [nil, session].each do |cookie|
      [["GET", "/api/schema"], ["GET", "/api/me"], ["POST", "/api/invoke"], ["POST", "/api/login"]].each do |method, path|
        res = admin(app, method, path, credentials, cookie: cookie)
        assert_equal 503, res.status, "#{method} #{path}: #{res.body_string}"
        assert_equal false, parse(res)["ok"]
        assert_match(/The accounts can't be read/, parse(res)["error"])
        refute_match(/unable to open|sqlite/i, res.body_string)
      end
      page = admin(app, "GET", "", cookie: cookie)
      assert_equal 403, page.status
      assert_match(/The accounts can.{1,6}t be read/, page.body_string)
      refute_match(/unable to open|sqlite/i, page.body_string)
      assert_equal 200, admin(app, "GET", "/login", cookie: cookie).status, "the sign-in page itself"
      assert_equal 403, dev_login(app, cookie: cookie).status
    end
    assert_match(/unable to open/, logged.first)

    # What doesn't need the accounts goes on
    { { require_login: false } => nil, { guard: ->(_req) { true } } => nil, { guard: ->(_req) { true }, require_login: true } => session }.each do |options, cookie|
      res = admin(log_to.(make_app(admin: options)), "GET", "/api/schema", cookie: cookie)
      assert_equal 200, res.status, "#{options.keys}: #{res.body_string}"
      assert_equal [0, 0, 0], parse(res)["permissions"].then { |p| p.is_a?(Hash) ? p.values_at("permissions", "roles", "groups").map(&:size) : [0, 0, 0] }
    end
    assert_equal 403, admin(log_to.(make_app(admin: { guard: ->(_req) { false } })), "GET", "/api/schema").status
    own = make_app(admin: { authenticate: ->(name, password, _req) { { "id" => 7, "name" => name, "role" => "admin" } if password == "right" } })
    signs_in_without_accounts(log_to.(own), "maya", "right")
    ENV["LYN_ADMIN_PASSWORD"] = "long-enough-password"
    signs_in_without_accounts(log_to.(make_app), "admin", "long-enough-password")
  end

  def signs_in_without_accounts(app, name, password)
    assert_equal 401, admin(app, "GET", "/api/schema").status
    assert_equal 401, admin(app, "POST", "/api/login", { "email" => name, "password" => "wrong" }).status
    res = admin(app, "POST", "/api/login", { "email" => name, "password" => password })
    assert_equal 200, res.status, res.body_string
    assert_equal 200, admin(app, "GET", "/api/schema", cookie: cookie_of(res)).status
  end

  # (a folder can't be opened as a database)
  def broken_database!
    Lyn::Db.reset!
    Lyn::Db.register { Lyn::Db::Connection.new(driver: :sqlite, path: File.join(@dir, "ui")) }
  end

  def test_closed_when_the_apps_own_lookup_of_the_user_fails
    Lyn::Db.connection.execute("DROP TABLE users")
    app = make_app
    assert_equal 200, admin(app, "GET", "/api/schema").status, "an app without accounts is open to the developer"
    app.project.config.auth_resolver = ->(_req) { raise "directory: no answer from ldap.example" }
    res = admin(app, "GET", "/api/schema")
    assert_equal 503, res.status
    refute_includes res.body_string, "ldap"
    assert_equal 403, admin(app, "GET", "").status
  end

  # The developer at a name such as myapp.test reads where the quick sign-in works; nobody else does
  def test_the_login_page_at_another_name
    told = lambda do |host, headers = {}, ip: "127.0.0.1"|
      html = admin(@app, "GET", "/login", host: host, headers: headers, ip: ip).body_string
      html.include?('"openAtLocalhost":true') && !html.include?("maya@example.com")
    end
    ENV["LYN_ADMIN_HOSTS"] = "myapp.test,#{TUNNEL}"
    @app = make_app
    assert told.("myapp.test")
    refute told.(LOCAL), "the accounts are there"
    refute told.(TUNNEL, { "X-Forwarded-For" => "203.0.113.9" })
    refute told.("myapp.test", ip: "192.168.1.20")
    refute told.("evil.test"), "not an allowed name"
    ENV["LYN_ADMIN_PASSWORD"] = "a-real-password"
    refute told.("myapp.test"), "with a password there is no quick sign-in"
    ENV.delete("LYN_ADMIN_PASSWORD")
    Lyn::Db.connection.execute("DROP TABLE users")
    refute told.("myapp.test"), "nobody to sign in as"
  end

  # Every browser and tunnel sends Host: a request without one is a program's on this computer
  def test_without_a_host
    app = make_app
    res = ask(app, "POST", "/_lyn/admin/api/dev-login", { "X-Lyn-Admin" => "1", "Content-Type" => "application/json" }, '{"id":"1"}')
    assert_equal 200, res.status, res.body_string
    assert_equal 403, dev_login(app, host: ":80").status, "a Host that names none"
  end

  # Host, X-Forwarded-For and Origin as a tunnel's visitor sends them, in each configuration of the app
  def test_a_tunnels_visitor_may_not
    attack = { "X-Forwarded-For" => "203.0.113.9", "X-Forwarded-Proto" => "https", "Origin" => "https://#{TUNNEL}", "Sec-Fetch-Site" => "same-origin" }
    [nil, "a-real-password"].each do |password|
      %w[none env option].each do |allowed|
        ENV["LYN_ADMIN_PASSWORD"] = password
        ENV["LYN_ADMIN_HOSTS"] = allowed == "env" ? TUNNEL : nil
        app = make_app(admin: allowed == "option" ? { allowed_hosts: [TUNNEL] } : nil)
        why = "#{password ? 'password' : 'no password'}, allowed: #{allowed}"
        assert_refused(app, why, host: TUNNEL, headers: attack)
        assert_refused(app, "#{why}, no forwarding header", host: TUNNEL, headers: attack.except("X-Forwarded-For", "X-Forwarded-Proto"))
        # A tunnel that rewrites Host (ngrok --host-header=localhost) still says who it forwards for
        assert_refused(app, "#{why}, Host rewritten", headers: attack.merge("Origin" => "http://#{LOCAL}"))
      end
    end
  end

  def test_the_host_must_be_this_machine
    ENV["LYN_ADMIN_HOSTS"] = "myapp.test,box.example.com"
    app = make_app
    ["myapp.test", "myapp.test:8080", "box.example.com", "localhost.evil.com", "notlocalhost", "127.0.0.1.nip.io",
     "192.168.1.20:8080", "10.0.0.1", "0.0.0.0", "[fe80::1]", "[::]", "", " "].each do |host|
      assert_refused(app, "Host #{host.inspect}", host: host)
    end
    assert_equal 200, admin(app, "GET", "/login", host: "myapp.test").status, "an allowed name still gets the login page"
    res = admin(app, "POST", "/api/login", { "email" => "maya@example.com", "password" => "s3cret-pass" }, host: "myapp.test")
    assert_equal 200, res.status, "and signs in with the password"
  end

  def test_the_peer_must_be_this_machine
    app = make_app
    ["192.168.1.50", "203.0.113.9", "fe80::1", "", "128.0.0.1", "127.0.0.1.evil", "1127.0.0.1"].each { |peer| assert_refused(app, "from #{peer.inspect}", ip: peer) }
    ["127.0.0.1", "127.8.8.8", "::1", "::ffff:127.0.0.1"].each { |peer| assert_equal 200, dev_login(app, ip: peer).status, peer }
  end

  def test_a_configured_login_turns_it_off
    { "LYN_ADMIN_PASSWORD" => "a-real-password", "LYN_ADMIN_PASSWORD_HASH" => Lyn::Auth.hash_password("a-real-password") }.each do |key, value|
      ENV[key] = value
      [make_app, make_app(admin: {})].each { |app| assert_refused(app, key) }
      res = admin(make_app, "POST", "/api/login", { "email" => "admin", "password" => "a-real-password" })
      assert_equal 200, res.status, "#{key}: the password signs in"
      ENV.delete(key)
    end
    { guard: ->(_r) { true }, ability: "admin", authenticate: ->(*_) {} }.each { |rule, value| assert_refused(make_app(admin: { rule => value }), rule.to_s) }
    ENV["RACK_ENV"] = "production"
    assert_refused(make_app(admin: { ability: "admin" }), "production")
    panel = Lyn::AdminPanel.new(make_app.project, allow_loopback_dev: true)
    res = panel.handle(Lyn::Http::Request.build(method: "POST", path: "/_lyn/admin/api/dev-login", headers: { "X-Lyn-Admin" => "1", "Host" => LOCAL }, body: '{"id":1}'))
    assert_equal 403, res.status, "production, whatever the panel was told"
  end

  def test_a_password_keeps_the_host_check_in_development
    ENV["LYN_ADMIN_PASSWORD"] = "a-real-password"
    [make_app, make_app(admin: {})].each do |app|
      { "" => "GET", "/login" => "GET", "/api/schema" => "GET", "/api/login" => "POST" }.each do |path, method|
        res = admin(app, method, path, method == "POST" ? {} : nil, host: "rebound.example.com")
        assert_equal 403, res.status, path
        assert_includes res.body_string, "rebound.example.com", "the answer names the host to allow"
      end
      ["localhost", "app.localhost", "127.0.0.1:8080", "192.168.1.20:8080", "[::1]:80"].each { |host| assert_equal 200, admin(app, "GET", "/login", host: host).status, host }
    end
    ENV["LYN_ADMIN_HOSTS"] = "myapp.test"
    app = make_app
    assert_equal [200, 200, 403], ["myapp.test", LOCAL, "other.test"].map { |h| admin(app, "GET", "/login", host: h).status }
  end

  # A server is reached by its own name: nothing to set
  def test_a_password_on_a_server_leaves_the_host_alone
    ENV["LYN_ADMIN_PASSWORD"] = "a-real-password"
    %w[production staging].each do |env|
      ENV["RACK_ENV"] = env
      ENV.delete("LYN_ADMIN_HOSTS")
      app = make_app(hot: false, admin: {})
      assert_equal 200, admin(app, "GET", "/login", host: "admin.acme.com").status, env
      ENV["LYN_ADMIN_HOSTS"] = "admin.acme.com"
      assert_equal [200, 403], %w[admin.acme.com other.acme.com].map { |h| admin(app, "GET", "/login", host: h).status }, env
    end
  end

  # The quick sign-in's session lasts as long as what let it in
  def test_changed_accounts_lose_the_session
    changes = {
      "demoted" => [-> { Lyn::Db.table("users").where("id", 1).update("role" => "member") }, 403],
      "deleted" => [-> { Lyn::Db.table("users").where("id", 1).delete }, 401],
      "a new password" => [-> { Lyn::Db.table("users").where("id", 1).update("password_hash" => "other") }, 401],
      "a password configured" => [-> { ENV["LYN_ADMIN_PASSWORD"] = "a-real-password" }, 401]
    }
    changes.each do |what, (change, status)|
      ENV.delete("LYN_ADMIN_PASSWORD")
      Lyn::Db.table("users").where("id", 1).delete
      Lyn::Db.table("users").insert("id" => 1, "name" => "Maya", "email" => "maya@example.com", "role" => "admin", "password_hash" => "x")
      app = make_app
      cookie = cookie_of(dev_login(app))
      assert_equal 200, admin(app, "GET", "/api/schema", cookie: cookie).status, what
      change.call
      assert_equal status, admin(app, "GET", "/api/schema", cookie: cookie).status, what
    end
    ENV.delete("LYN_ADMIN_PASSWORD")
    cookie = cookie_of(dev_login(make_app))
    { guard: ->(_r) { false }, ability: "admin", authenticate: ->(*_) {} }.each do |rule, value|
      refute_equal 200, admin(make_app(admin: { rule => value }), "GET", "/api/schema", cookie: cookie).status, "#{rule} configured"
    end
  end

  def test_wrong_typed_ids
    app = make_app
    ["", '{"id":null}', '{"id":""}', '{"id":["1"]}', '{"id":{"a":1}}', '{"id":true}', '{"id":1.0}'].each do |body|
      res = admin(app, "POST", "/api/dev-login", body)
      assert_equal 422, res.status, "#{body}: #{res.body_string}"
      assert_kind_of String, parse(res)["error"]
    end
    ["{", "null", "[]", '"1"'].each { |body| assert_equal 400, admin(app, "POST", "/api/dev-login", body).status, body }
    assert_equal 403, dev_login(app, id: 999).status, "no such account"
    assert_equal 403, dev_login(app, id: 2).status, "not an administrator"
    assert_equal 200, dev_login(app, id: "1").status, "an id as text is the same account"
  end

  # An app without accounts opens the console to the developer without signing in: under the same conditions
  def test_the_open_console_is_only_for_the_developer
    Lyn::Db.reset!
    ENV["LYN_ADMIN_HOSTS"] = TUNNEL
    app = make_app
    assert_equal 200, admin(app, "GET", "/api/schema").status
    assert_equal 200, admin(app, "GET", "/api/schema", host: TUNNEL).status, "at this machine, by a name that is allowed"
    { "a tunnel by an allowed name" => { host: TUNNEL, headers: { "X-Forwarded-For" => "203.0.113.9" } },
      "forwarded" => { headers: { "X-Real-IP" => "203.0.113.9" } }, "another machine" => { ip: "192.168.1.9" } }.each do |why, opts|
      res = admin(app, "GET", "/api/schema", **opts)
      assert_equal 403, res.status, why
      assert_match(/only to a browser on this machine.*LYN_ADMIN_PASSWORD/, parse(res)["error"], why)
      assert_equal 403, admin(app, "POST", "/api/rbac/roles", { "name" => "R", "permissions" => ["*"] }, **opts).status, why
    end
  end

  # require_login: false opens the console in development also when the app has a sign-in: to the developer, at a name
  # that is this machine's or allowed (not to a page on a domain that resolves to 127.0.0.1)
  def test_a_console_that_needs_no_login_is_only_for_the_developer
    ENV["LYN_ADMIN_HOSTS"] = nil
    app = make_app(admin: { require_login: false, authenticate: ->(*_) {} })
    assert_equal 200, admin(app, "GET", "/api/schema").status
    { "DNS rebinding" => { host: "evil.example" }, "a tunnel" => { headers: { "X-Real-IP" => "203.0.113.9" } }, "another machine" => { ip: "192.168.1.9" } }.each do |why, opts|
      assert_equal 403, admin(app, "GET", "/api/schema", **opts).status, why
      assert_equal 403, admin(app, "POST", "/api/rbac/roles", { "name" => "R", "permissions" => ["*"] }, **opts).status, why
    end
  end
end
