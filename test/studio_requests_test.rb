# frozen_string_literal: true

require_relative "support/parity_app"

# What Studio's actions answer to requests they shouldn't take: other sites, wrong methods, bodies of the wrong shape,
# production. And who Studio signs in as.
class StudioRequestsTest < Minitest::Test
  include ParityApp

  MUTATIONS = %w[impersonation/start impersonation/stop env/reveal db/query migrations/run migrations/rollback queue/work queue/retry
                 queue/forget cache/forget cache/flush profiler/clear ui/remote/install ui/add ui/crud ui/export ui/install live/send
                 schedules/run mail/clear].freeze
  READS = %w[overview routes graph services middlewares impersonation db/tables db/rows migrations queue cache profiler ui/catalog
             diagnostics db/connections schedules].freeze
  CALLS = %w[ui/remote ui/remote/preview live mail mail/message].freeze

  def raw(app, method, action, headers = {}, body = "{}", **opts)
    app.handle(request(method, "/_lyn/studio/api/#{action}", headers: headers, body: method == "POST" ? body : "", **opts))
  end

  def quiet_github
    Lyn::UiRemote.fetcher = ->(_url) { { status: 404, body: "" } }
  end

  # --- Guards ---------------------------------------------------------------------------------------------------------

  def test_every_action_is_guarded
    quiet_github
    app = make_app
    ok = { "X-Lyn-Studio" => "1" }
    refused = { "no header" => [{}, {}], "header is not 1" => [{ "X-Lyn-Studio" => "0" }, {}],
                "cross-site" => [ok.merge("Sec-Fetch-Site" => "cross-site"), {}], "same-site" => [ok.merge("Sec-Fetch-Site" => "same-site"), {}],
                "another origin" => [ok.merge("Origin" => "http://evil.test"), {}], "another port" => [ok.merge("Origin" => "http://127.0.0.1:9"), {}],
                "junk origin" => [ok.merge("Origin" => "%%"), {}], "file origin" => [ok.merge("Origin" => "file://"), {}],
                "rebound host" => [ok, { host: "evil.test" }], "another machine" => [ok, { ip: "192.168.0.9" }],
                "forwarded for another" => [ok.merge("X-Forwarded-For" => "203.0.113.1"), {}] }
    (MUTATIONS + CALLS).each do |action|
      refused.each do |why, (headers, opts)|
        res = raw(app, MUTATIONS.include?(action) ? "POST" : "GET", action, headers, **opts)
        assert_equal 403, res.status, "#{action}: #{why}"
        assert_kind_of String, parse(res)["error"]
      end
    end
    MUTATIONS.each do |action|
      %w[GET PUT DELETE HEAD].each do |method|
        res = raw(app, method, action, ok)
        assert_equal [405, "POST"], [res.status, res.headers["allow"]], "#{method} #{action}"
      end
    end
    READS.each do |action|
      assert_equal 403, raw(app, "GET", action, { "Sec-Fetch-Site" => "cross-site" }).status, action
      assert_equal 403, raw(app, "GET", action, {}, host: "evil.test").status, action
      assert_includes [200, 400], raw(app, "GET", action).status, action
    end
    ["http://127.0.0.1:4567", "null"].each { |o| assert_equal 200, raw(app, "POST", "cache/flush", ok.merge("Origin" => o)).status, o }
    assert_equal 404, raw(app, "GET", "nope").status
    assert_equal 404, app.handle(request("GET", "/_lyn/studio/other")).status
    assert_equal 405, app.handle(request("POST", "/_lyn/studio")).status
    ENV["LYN_STUDIO_HOSTS"] = "box.test:8080, [::1]"
    assert_equal 200, raw(app, "GET", "overview", {}, host: "box.test:8080").status, "a name the developer allows"
  end

  def test_production_has_no_studio
    ENV["RACK_ENV"] = "production"
    app = make_app
    app.project.config.studio = true
    (MUTATIONS + READS + CALLS + ["ui/remote/demo"]).each do |action|
      [["GET", {}], ["POST", { "X-Lyn-Studio" => "1" }]].each do |method, headers|
        assert_equal 404, raw(app, method, action, headers).status, "#{method} #{action}"
      end
    end
    assert_equal 404, app.handle(request("GET", "/_lyn/studio")).status
    assert_equal 404, app.handle(request("GET", "/_lyn/hmr")).status
  end

  # --- Bodies ---------------------------------------------------------------------------------------------------------

  def test_malformed_bodies
    users_table!
    app = make_app
    MUTATIONS.each do |action|
      ["{", "[1]", '"text"', "7", "null", '{"a":1', "\xFF\xFE", "{\"id\":\"\xFF\"}", '{"id":1e999}', "[" * 200 + "]" * 200].each do |body|
        status, data = studio(app, action, body)
        # (the ones without fields don't read the body)
        next if status == 200 && %w[impersonation/stop cache/flush profiler/clear mail/clear].include?(action)
        assert_equal 400, status, "#{action} #{body[0, 20].inspect}: #{data}"
        assert_kind_of String, data["error"]
      end
    end
    big = "{\"sql\":\"#{'x' * (app.project.config.max_json_bytes + 10)}\"}"
    assert_equal 413, studio(app, "db/query", big)[0]
  end

  def test_fields_of_the_wrong_type
    users_table!
    Lyn::Queue.dispatch("x", {})
    app = make_app
    fields = { "impersonation/start" => %w[id email], "env/reveal" => %w[key], "db/query" => %w[sql allowWrite], "queue/work" => %w[maxJobs queue],
               "queue/retry" => %w[id all], "queue/forget" => %w[id all], "cache/forget" => %w[key], "ui/remote/install" => %w[file repo branch commit force],
               "ui/add" => %w[name force], "ui/crud" => %w[model fields virtual auth force], "ui/export" => %w[file name version author description],
               "ui/install" => %w[bundle force], "live/send" => %w[channel payload], "schedules/run" => %w[id], "migrations/run" => %w[connection],
               "migrations/rollback" => %w[connection] }
    valid = { "db/query" => { "sql" => "SELECT 1" }, "ui/remote/install" => { "file" => "a.lynr" }, "ui/add" => { "name" => "DataTable" },
              "ui/crud" => { "model" => "Task" }, "ui/export" => { "file" => "ui/pages/index.lynr" }, "ui/install" => { "bundle" => "{}" } }
    fields.each do |action, names|
      names.each do |name|
        [[1], { "a" => 1 }, [], {}, [["x"]]].each do |value|
          status, data = studio(app, action, valid.fetch(action, {}).merge(name => value))
          assert_includes [400, 422], status, "#{action} #{name}=#{value.inspect}: #{data}"
          assert_kind_of String, data["error"]
        end
      end
      status, data = studio(app, action, "")
      assert_includes [200, 400, 404, 422], status, "#{action} with an empty body: #{data}"
      names.each { |name| assert_includes [200, 400, 422, 404], studio(app, action, { name => nil })[0], "#{action} #{name}: null" }
    end
    assert_equal 422, studio(app, "db/query", { "sql" => "SELECT 1", "allowWrite" => "yes please" })[0]
    assert_equal 422, studio(app, "queue/work", { "maxJobs" => 1.5 })[0]
    assert_equal 422, studio(app, "queue/work", { "maxJobs" => "many" })[0]
    refute File.exist?(File.join(@dir, "ui/components")), "nothing was written"
  end

  def test_an_action_that_raises_says_so
    app = make_app
    app.project.define_singleton_method(:graph) { raise "graph <broke>" }
    assert_equal [500, { "error" => "graph <broke>" }], studio(app, "graph")
  end

  # --- Impersonation --------------------------------------------------------------------------------------------------

  WHO = { "ui/pages/index.lynr" => "def whoami\n  u = Lyn::Auth.current_user\n  u ? (u.is_a?(Hash) ? \"hash \#{u[\"name\"]}\" : \"object \#{u.name}\") : \"nobody\"\nend\n\n" \
                                   "def Index\n  <main><p>{whoami}</p><button onClick={-> { whoami() }}>x</button></main>\nend\n" }.freeze

  def page_user(app, *cookies)
    app.handle(request("GET", "/", headers: { "Cookie" => cookies.compact.join("; ") })).body_string[%r{<p>(.*?)</p>}, 1]
  end

  def rpc_user(app, *cookies)
    res = app.handle(request("POST", "/_lyn/rpc", headers: { "X-Lyn-Rpc" => "1", "Content-Type" => "application/json", "Cookie" => cookies.compact.join("; ") },
                                                  body: '{"fn":"whoami","args":[]}'))
    parse(res)["result"]
  end

  # The cookies an action's answer sets, and its body
  def act(app, action, body, *cookies)
    res = raw(app, "POST", action, { "X-Lyn-Studio" => "1", "Cookie" => cookies.compact.join("; ") }, JSON.generate(body))
    [res.status, parse(res), Array(res.headers["set-cookie"]).flat_map { |c| c.to_s.split("\n") }.map { |c| c[/\A[^;]+/] }]
  end

  def session_of(id)
    "lyn_session=#{Lyn::Auth.encode_session({ '_uid' => id })}"
  end

  def test_signing_in_as_somebody_and_back
    users_table!
    app = make_app(WHO)
    mine = session_of(1)
    assert_equal "hash Maya", page_user(app, mine)
    status, data, cookies = act(app, "impersonation/start", { "id" => 2 }, mine)
    assert_equal [200, "Bob", true, 1], [status, data["currentUser"]["name"], data["isImpersonating"], data["impersonatorId"]]
    refute data["currentUser"].key?("password_hash")
    as_bob = cookies.find { |c| c.start_with?("lyn_impersonate=") }
    assert_equal ["hash Bob", "hash Bob"], [page_user(app, mine, as_bob), rpc_user(app, mine, as_bob)]
    _, state, = act(app, "impersonation/stop", {}, mine, as_bob)
    assert_equal ["Maya", false, nil], [state["currentUser"]["name"], state["isImpersonating"], state["impersonatorId"]]
    assert_equal "hash Maya", page_user(app, mine), "the developer is who they were"
  end

  # The page has one button for both: "Stop Impersonating / Sign Out"
  def test_without_an_impersonation_the_button_signs_out
    users_table!
    app = make_app(WHO)
    mine = session_of(1)
    status, data, cookies = act(app, "impersonation/stop", {}, mine)
    assert_equal [200, true, nil, false], [status, data["ok"], data["currentUser"], data["isImpersonating"]]
    assert_includes cookies, "lyn_session="
    assert_equal "nobody", page_user(app, mine), "the session is over on the server too"
  end

  def test_unknown_accounts_change_nothing
    users_table!
    app = make_app(WHO)
    [[{}, 400], [{ "id" => "" }, 400], [{ "id" => 99 }, 404], [{ "id" => "2 OR 1=1" }, 404], [{ "id" => "2x" }, 404], [{ "email" => "no@x.io" }, 404],
     [{ "id" => 99, "email" => "bob@example.com" }, 404]].each do |body, code|
      status, data, cookies = act(app, "impersonation/start", body, session_of(1))
      assert_equal [code, []], [status, cookies], body.inspect
      assert_kind_of String, data["error"]
    end
    assert_equal 200, act(app, "impersonation/start", { "email" => "BOB@example.com" }.transform_values(&:downcase))[0]
  end

  # Accounts beyond the first ones the page lists can be named too
  def test_an_account_far_down_the_table
    users_table!(Array.new(130) { |i| { "name" => "U#{i + 1}", "email" => "u#{i + 1}@x.io", "role" => "member", "password_hash" => "x" } })
    app = make_app
    assert_equal 50, studio(app, "impersonation")[1]["accounts"].length
    assert_equal "U130", studio(app, "impersonation/start", { "id" => 130 })[1]["currentUser"]["name"]
  end

  def test_a_tampered_or_expired_cookie_and_a_deleted_account
    users_table!
    app = make_app(WHO)
    _, _, cookies = act(app, "impersonation/start", { "id" => 2 })
    good = cookies.find { |c| c.start_with?("lyn_impersonate=") }
    assert_equal "hash Bob", page_user(app, good)
    assert_equal "nobody", page_user(app, "#{good}x")
    assert_equal "nobody", page_user(app, "lyn_impersonate=#{session_of(2).split('=', 2).last}"), "a session is not an impersonation"
    assert_equal "nobody", page_user(app, "lyn_session=#{good.split('=', 2).last}"), "nor the other way round"
    old = Lyn::Auth.encode_session({ "_uid" => 2, "by" => nil }, ttl: -5, purpose: "studio:impersonate")
    assert_equal "nobody", page_user(app, "lyn_impersonate=#{old}")
    Lyn::Db.table("users").where("id", 2).delete
    assert_equal "nobody", page_user(app, good)
    refute studio(app, "impersonation", nil, headers: { "Cookie" => good })[1]["isImpersonating"]
    ENV["RACK_ENV"] = "production"
    assert_equal "nobody", page_user(make_app(WHO), good)
  end

  # An app that finds its users itself (config.auth_resolver)
  AppUser = Struct.new(:id, :name, :email, :encrypted_password) do
    def self.find_by(cond)
      new(cond["id"], "Record #{cond['id']}", nil, "$2a$hash")
    end
  end

  def test_with_an_auth_resolver
    users_table!
    app = make_app(WHO)
    app.project.config.auth_resolver = ->(req) { req.cookies["me"] ? { "id" => 1, "name" => "Resolved" } : nil }
    assert_equal ["hash Resolved", "nobody"], [page_user(app, "me=1"), page_user(app)]
    _, data, cookies = act(app, "impersonation/start", { "id" => 2 }, "me=1")
    assert_equal ["Bob", 1], [data["currentUser"]["name"], data["impersonatorId"]]
    as_bob = cookies.find { |c| c.start_with?("lyn_impersonate=") }
    assert_equal ["hash Bob", "hash Bob"], [page_user(app, "me=1", as_bob), rpc_user(app, "me=1", as_bob)], "the app runs as the account"
    assert_equal "hash Bob", page_user(app, as_bob), "also when nobody is signed in"
    assert_equal ["Resolved", true], studio(app, "impersonation/stop", {}, headers: { "Cookie" => "me=1" }).then { |_, d| [d["currentUser"]["name"], d["ok"]] },
                 "Studio can't end the app's own session, and doesn't say it did"
    # An app whose users are objects gets one
    app.project.config.auth_resolver = ->(req) { AppUser.new(1, "Object", "o@x.io", "$2a$secret") if req.cookies["me"] }
    assert_equal ["object Object", "object Record 2", "object Record 2"], [page_user(app, "me=1"), page_user(app, "me=1", as_bob), rpc_user(app, "me=1", as_bob)]
    shown = studio(app, "impersonation", nil, headers: { "Cookie" => "me=1" })[1]["currentUser"]
    assert_equal({ "id" => 1, "name" => "Object", "email" => "o@x.io" }, shown, "never its password")
    app.project.config.impersonation_resolver = ->(account) { AppUser.new(account["id"], "Made of #{account['email']}") }
    assert_equal "object Made of bob@example.com", page_user(app, as_bob)
    app.project.config.auth_resolver = ->(_req) { raise "resolver down" }
    assert_nil studio(app, "impersonation")[1]["currentUser"]
  end

  # --- .env -----------------------------------------------------------------------------------------------------------

  def test_env_values_are_masked_and_only_env_file_values_revealed
    write(".env", "DB_PASS=hunter2hunter2\nPLAIN=\"va\\\"l\"\nPASSPHRASE='open sesame now'\nHASH_SALT=saltsaltsalt\nAPI_URL=https://user:pw@api.test/x\nSIGNING_PEM=abcdefghijkl\nEMPTY_SECRET=\nBUS_URL=\"amqp://app:S3cr/et@1@bus, app:S3cr/et@1@two\"\n")
    Lyn::Env.load(File.join(@dir, ".env"))
    ENV["LYN_APP_SECRET"] = "process-only-secret-value"
    app = make_app
    rows = studio(app, "overview")[1]["env"].to_h { |r| [r["key"], r] }
    { "DB_PASS" => "hunter2hunter2", "PASSPHRASE" => "open sesame now", "HASH_SALT" => "saltsaltsalt", "SIGNING_PEM" => "abcdefghijkl",
      "LYN_APP_SECRET" => "process-only-secret-value" }.each do |key, value|
      assert_equal true, rows[key]["masked"], key
      refute_includes rows[key]["value"], value, key
    end
    assert_equal ["va\"l", false], rows["PLAIN"].values_at("value", "masked")
    refute_includes rows["API_URL"]["value"], "pw@"
    assert_equal ["amqp://••••@bus, ••••@two", true], rows["BUS_URL"].values_at("value", "masked"), "a password with / and @"
    assert_equal "hunter2hunter2", studio(app, "env/reveal", { "key" => "DB_PASS" })[1]["value"]
    ["LYN_APP_SECRET", "PATH", "HOME", "", "db_pass", "../.env"].each { |k| assert_equal 404, studio(app, "env/reveal", { "key" => k })[0], k }
  ensure
    %w[DB_PASS PLAIN PASSPHRASE HASH_SALT API_URL SIGNING_PEM EMPTY_SECRET BUS_URL].each { |k| ENV.delete(k) }
  end

  # While a file doesn't compile the app shows the error: Studio must still open, with what is wrong
  def test_studio_opens_while_a_file_does_not_compile
    app = make_app({ "ui/components/card.lynr" => "def Card\n  <b>c</b>\nend\n" })
    write("ui/pages/broken.lynr", "def Broken\n  <p>\nend\n")
    assert_equal 500, app.handle(request("GET", "/")).status
    assert_equal 200, app.handle(request("GET", "/_lyn/studio")).status
    status, data = studio(app, "diagnostics")
    assert_equal [200, [["ui/pages/broken.lynr", 2]]], [status, data["problems"].map { |p| p.values_at("file", "line") }]
    assert_includes data["problems"].first["message"], "Unclosed JSX tag <p>"
    %w[overview routes graph middlewares ui/catalog].each { |a| assert_equal 200, studio(app, a)[0], a }
    assert_includes studio(app, "routes")[1]["pages"].map { |p| p["path"] }, "/", "the app as it last was"
    File.delete(File.join(@dir, "ui/pages/broken.lynr"))
    assert_equal [200, []], [app.handle(request("GET", "/")).status, studio(app, "diagnostics")[1]["problems"]]
  end
end
