# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "stringio"
require "open3"
require "rbconfig"
require "uri"
require_relative "../lib/lyn_ruby"
require_relative "support/clean_env"

# Feature alignment with the other Lyn ports (align-features branch): each test names the gap or bug it closes.
class AlignFeaturesTest < Minitest::Test
  include CleanEnv

  def setup
    @dir = Dir.mktmpdir("lyn-align")
    Lyn::Db.reset!
    Lyn::Runtime::LiveHub.reset! if Lyn::Runtime::LiveHub.respond_to?(:reset!)
  end

  def teardown
    Lyn::Db.reset!
    FileUtils.rm_rf(@dir)
  end

  # --- SQLite: values can't leave their literal, and are bound, not spliced ------------------------------------------

  HOSTILE = [
    "it's", "a''); DROP TABLE t; --", "x\\'; .shell touch PWNED\n", "\n.shell touch PWNED\n.print hi",
    "a\n/\n.tables", "a\ngo\n.print hi", "line\r\nnext\r\n", "é\u2028\u{1F600}", "back\\", "?", ""
  ].freeze

  def roundtrip(conn)
    conn.execute("CREATE TABLE t (v TEXT)")
    HOSTILE.each do |v|
      conn.execute("INSERT INTO t (v) VALUES (?)", [v])
      assert_equal [{ "v" => v }], conn.query("SELECT v FROM t WHERE v = ?", [v]), v.inspect
    end
    assert_equal HOSTILE.length, conn.query("SELECT count(*) AS n FROM t").first["n"]
    refute File.exist?("PWNED")
  end

  def test_sqlite_cli_driver_round_trips_hostile_text_exactly
    roundtrip(Lyn::Db.connect(File.join(@dir, "cli.sqlite3"), driver: :sqlite_cli))
  end

  def test_sqlite_cli_driver_sends_values_as_hex_literals
    conn = Lyn::Db::Connection.new(driver: :sqlite_cli, path: File.join(@dir, "x.sqlite3"))
    sql = conn.send(:interpolate, "SELECT ?, ?, ?", ["a'\n.shell x", "\xFF".b, 7])
    assert_equal "SELECT CAST(X'61270a2e7368656c6c2078' AS TEXT), X'ff', 7", sql
  end

  def test_in_process_sqlite_driver_binds_parameters
    skip "Fiddle or libsqlite3 not available" unless Lyn::Db::SqliteFfi.available?
    conn = Lyn::Db.connect(File.join(@dir, "ffi.sqlite3"))
    assert_equal :sqlite, conn.driver
    roundtrip(conn)
    conn.execute("CREATE TABLE b (n INTEGER, f REAL, x BLOB, z TEXT)")
    conn.execute("INSERT INTO b VALUES (?, ?, ?, ?)", [2**62, 1.5, "\x00\xFF".b, nil])
    assert_equal [{ "n" => 2**62, "f" => 1.5, "x" => "\x00\xFF".b, "z" => nil }], conn.query("SELECT * FROM b")
    # The value is bound: "?" in it, or in a string literal of the SQL, is not a placeholder
    assert_equal [{ "a" => "?", "b" => "x" }], conn.query("SELECT '?' AS a, ? AS b", ["x"])
    assert_raises(Lyn::Db::Error) { conn.query("SELECT ?, ?", [1]) }
    assert_raises(Lyn::Db::Error) { conn.query("SELECT ?", [1, 2]) }
    assert_equal HOSTILE.length + 1, conn.table("t").insert("v" => "new"), "insert returns the new rowid"
  end

  def test_in_process_sqlite_driver_reads_inside_transactions_and_rolls_back_savepoints
    skip "Fiddle or libsqlite3 not available" unless Lyn::Db::SqliteFfi.available?
    db = Lyn::Db.connect(File.join(@dir, "tx.sqlite3"))
    db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT)")
    id = db.transaction do
      new_id = db.table("t").insert("a" => "one")
      assert_equal [{ "a" => "one" }], db.query("SELECT a FROM t"), "a read inside the transaction sees its write"
      begin
        db.transaction do
          db.execute("INSERT INTO t (a) VALUES ('two')")
          raise "inner"
        end
      rescue RuntimeError
        nil
      end
      new_id
    end
    assert_equal 1, id
    assert_equal [{ "a" => "one" }], db.query("SELECT a FROM t"), "the savepoint's write was rolled back"
    assert_raises(RuntimeError) { db.transaction { db.execute("INSERT INTO t (a) VALUES ('x')"); raise "boom" } }
    assert_equal 1, db.table("t").count
  end

  def test_in_process_transaction_does_not_take_in_other_threads_writes
    skip "Fiddle or libsqlite3 not available" unless Lyn::Db::SqliteFfi.available?
    db = Lyn::Db.connect(File.join(@dir, "tx2.sqlite3"))
    db.execute("CREATE TABLE t (a TEXT)")
    inside = ::Thread::Queue.new
    go_on = ::Thread::Queue.new
    thread = Thread.new do
      db.transaction do
        db.execute("INSERT INTO t VALUES ('mine')")
        inside << true
        go_on.pop
        raise "rolled back"
      end
    rescue RuntimeError
      nil
    end
    inside.pop
    assert_equal [], db.query("SELECT a FROM t"), "another thread reads while the transaction is open"
    writer = Thread.new { db.execute("INSERT INTO t VALUES ('another request')") } # waits for the COMMIT
    sleep 0.1
    go_on << true
    thread.join
    writer.join
    assert_equal [{ "a" => "another request" }], db.query("SELECT a FROM t")
  end

  # --- Models never hand out password hashes ----------------------------------------------------------------------------

  class AccountUser < Lyn::Db::Model
    table_name "users"
    fillable :email, :password_hash, :api_token
    hidden :api_token
  end

  def test_model_rows_leave_out_password_hash_and_hidden_columns
    db = Lyn::Db.connect(File.join(@dir, "users.sqlite3"))
    db.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT, password_hash TEXT, api_token TEXT)")
    created = AccountUser.create("email" => "a@x.io", "password_hash" => Lyn::Auth.hash_password("pw", iterations: 1000),
                                 "api_token" => "t0k")
    assert_equal({ "id" => 1, "email" => "a@x.io" }, created)
    assert_equal [{ "id" => 1, "email" => "a@x.io" }], AccountUser.all
    assert_equal({ "id" => 1, "email" => "a@x.io" }, AccountUser.find(1))
    assert_equal [{ "id" => 1, "email" => "a@x.io" }], AccountUser.where("email", "a@x.io").get
    assert_equal({ "id" => 1, "email" => "a@x.io" }, AccountUser.update_by_id(1, "email" => "a@x.io"))
    assert_match(/\Apbkdf2/, Lyn::Db.table("users").first["password_hash"].to_s, "the table itself still has it")
  end

  # --- F04: a handler written -> do ... rescue ... end compiles (it compiled to an empty function) ----------------------

  def test_lambda_with_rescue_and_ensure_but_no_begin_compiles_to_try_catch
    src = <<~'LYNR'
      def save_note(text)
        raise Lyn::RpcError.new(422, "empty") if text.empty?
        "ok"
      end

      def Saver
        msg = state("")
        return (
          <div>
            <button onClick={-> do
              msg = save_note("")
            rescue Lyn::RpcError => e
              msg = "failed: #{e.message}"
            ensure
              msg = msg + "!"
            end}>Save</button>
            <span>{msg}</span>
          </div>
        )
      end
    LYNR
    js = Lyn::Compiler::FileCompiler.compile_source(src, file: "saver.lynr").js_code
    assert_includes js, "try { s.msg = await __lyn.callServer(\"save_note\", [\"\"]); } catch"
    assert_includes js, "finally { s.msg = "
    refute_match(/=> \{\s*\}/, js, "no empty handler")
    if system("node", "-v", out: File::NULL, err: File::NULL)
      _o, err, st = Open3.capture3("node", "--check", stdin_data: js)
      assert st.success?, err
    end
  end

  # --- F25: queue ----------------------------------------------------------------------------------------------------

  def test_a_job_ending_with_progress_completes_instead_of_crashing_the_worker
    q = Lyn::Queue::Manager.new(storage_dir: File.join(@dir, "jobs"))
    q.define("report") { |_p, job| job.progress(50, "half"); job.progress(100, "done") }
    id = q.dispatch("report")
    rec = q.work_next
    assert_equal "completed", rec["status"]
    assert_equal "completed", q.progress(id)["status"]
    assert_equal 100, q.progress(id)["result"]["percent"], "the result is the progress, as plain data"
    assert_empty Dir.glob(File.join(@dir, "jobs", "*.tmp")), "no half-written file left behind"
    other = Lyn::Queue::Manager.new(storage_dir: File.join(@dir, "jobs"))
    other.define("weird") { |_p, _j| Object.new.tap { |o| o.instance_variable_set(:@self, o) } }
    other.dispatch("weird")
    assert_equal "completed", other.work_next["status"]
  end

  def test_progress_written_by_another_manager_is_read_back
    dir = File.join(@dir, "jobs")
    web = Lyn::Queue::Manager.new(storage_dir: dir)
    worker = Lyn::Queue::Manager.new(storage_dir: dir) # stands for `lynr queue:work`
    worker.define("j") { |_p, job| job.progress(40, "working"); "ok" }
    id = web.dispatch("j")
    assert_equal "queued", web.progress(id)["status"]
    worker.work_next
    assert_equal "completed", web.progress(id)["status"], "the web process sees what the worker wrote"
    assert_equal "ok", web.progress(id)["result"]
  end

  def test_unique_keys_priorities_owners_and_leases
    q = Lyn::Queue::Manager.new
    ran = []
    q.define("a", lease_seconds: 30) { |p, _| ran << p["n"] }
    first = q.dispatch("a", { "n" => 1 }, unique_key: "k")
    assert_equal first, q.dispatch("a", { "n" => 2 }, unique_key: "k"), "same key while queued: the same job"
    q.dispatch("a", { "n" => 3 }, priority: 10, owner: 7)
    q.work_all
    assert_equal [3, 1], ran, "higher priority first"
    refute_equal first, q.dispatch("a", { "n" => 4 }, unique_key: "k"), "a finished job frees its key"

    owned = q.dispatch("a", { "n" => 5 }, owner: 7)
    assert q.owner?(owned, 7)
    refute q.owner?(owned, 8)
    guard = q.job_guard
    assert guard.call({ "id" => 7 }, "job:#{owned}")
    refute guard.call({ "id" => 8 }, "job:#{owned}")
    refute guard.call(nil, "job:#{owned}")

    # A worker that died: its job stays "running" until the lease runs out, then another worker takes it
    stuck = Lyn::Queue::Manager.new
    stuck.define("slow", lease_seconds: 10) { |_p, _| "finished" }
    id = stuck.dispatch("slow")
    rec = stuck.send(:load, id)
    rec.merge!("status" => "running", "attempts" => 1, "lease_until" => Time.now.to_f - 1)
    assert_equal "completed", stuck.work_next["status"]
    assert_equal 2, stuck.progress(id)["attempts"]
  end

  def test_database_queue_and_live_events_cross_processes
    db_path = File.join(@dir, "app.sqlite3")
    Lyn::Db.connect(db_path)
    Lyn::Live.use_database
    Lyn::Queue.use_database
    Lyn::Live.channel("job:*", &Lyn::Queue.job_guard)
    id = Lyn::Queue.dispatch("export", { "rows" => 3 }, owner: 1)
    cursor = Lyn::Live.cursor
    worker = <<~RUBY
      require "lyn_ruby"
      Lyn::Db.connect(ARGV[0])
      Lyn::Live.use_database
      Lyn::Queue.use_database
      Lyn::Queue.define("export") { |p, job| job.progress(50, "half"); "exported \#{p['rows']}" }
      Lyn::Queue.work_all
    RUBY
    lib = File.expand_path("../lib", __dir__)
    _out, err, st = Open3.capture3(RbConfig.ruby, "-I", lib, "-e", worker, db_path)
    assert st.success?, err
    prog = Lyn::Queue.progress(id)
    assert_equal "completed", prog["status"], "job_progress in the web process reads the worker's writes"
    assert_equal "exported 3", prog["result"]
    events = Lyn::Live.events_since(cursor, channels: ["job:#{id}"], user: { "id" => 1 })["events"]
    assert_equal [50, 100], events.map { |e| e["payload"]["percent"] }.last(2), "the worker's live events reach this process"
    assert_empty Lyn::Live.events_since(cursor, channels: ["job:#{id}"], user: { "id" => 2 })["events"], "not another user"
  ensure
    Lyn::Live.reset!
    Lyn::Queue.reset!
  end

  # --- F11 / F17: typed path parameters, query parameters for pages -----------------------------------------------------

  def write_project(files)
    files.each do |rel, code|
      path = File.join(@dir, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, code)
    end
    File.write(File.join(@dir, "lyn.json"), JSON.generate("sources" => ["ui"], "pages" => "ui/pages"))
    Lyn::Http::App.from_config(@dir)
  end

  def get(app, path)
    app.handle(Lyn::Http::Request.build(method: "GET", path: path, remote_addr: "203.0.113.9"))
  end

  def test_typed_path_params_and_query_params_on_pages_and_endpoints
    app = write_project(
      "ui/pages/users.lynr" => <<~'LYNR',
        route "/users/:id"
        def Users(id: Integer, tab: "profile", page: 1)
          return <h1>User {id + 1}, tab {tab}, page {page}, sort {Page.query("sort").to_s}</h1>
        end
      LYNR
      "ui/pages/item.lynr" => "def Item(id: Integer)\n  <p>item {id.class}</p>\nend\n",
      "ui/api.lynr" => <<~'LYNR'
        route "/api/notes/:id", method: "GET"
        def note(id: Integer, full: false)
          { "id" => id, "class" => id.class.name, "full" => full }
        end
      LYNR
    )
    res = get(app, "/users/41?tab=posts&page=3&sort=new")
    assert_equal 200, res.status
    assert_includes res.body_string, "User 42, tab posts, page 3, sort new"
    assert_includes get(app, "/users/41").body_string, "User 42, tab profile, page 1, sort "
    assert_equal 404, get(app, "/users/abc").status, "not an integer: the route doesn't match"
    assert_equal 400, get(app, "/users/1?page=two").status
    assert_includes get(app, "/item/7").body_string, "item Integer", "file-based route with a typed segment"
    assert_equal 404, get(app, "/item/x7").status

    ok = get(app, "/api/notes/5?full=1")
    assert_equal 200, ok.status
    assert_equal({ "id" => 5, "class" => "Integer", "full" => true }, JSON.parse(ok.body_string))
    bad = get(app, "/api/notes/abc")
    assert_equal 400, bad.status
    assert_includes bad.body_string, "expected an integer"
  end

  # --- F30 / F31: attempt, session cookies, typed tokens, OAuth -------------------------------------------------------

  def auth_app
    Lyn::Auth.secret = "align-test-secret-0123456789abcdef0123"
    db = Lyn::Db.connect(File.join(@dir, "auth.sqlite3"))
    db.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT, role TEXT, password_hash TEXT)")
    Lyn::Db.table("users").insert("email" => "ada@x.io", "role" => "admin",
                                  "password_hash" => Lyn::Auth.hash_password("correct horse", iterations: 10_000))
    write_project(
      "ui/api.lynr" => <<~'LYNR'
        route "/login", method: "POST"
        def sign_in(email, password)
          user = Lyn::Auth.attempt("email" => email, "password" => password)
          user ? { "ok" => true, "user" => user } : Lyn::Http::Response.json({ "ok" => false }, status: 401)
        end

        route "/logout", method: "POST"
        def sign_out
          Lyn::Auth.logout
          { "ok" => true }
        end

        auth
        route "/api/me", method: "GET"
        def me(request)
          { "user" => request.user }
        end
      LYNR
    )
  end

  def form_post(app, path, body, cookie: nil)
    headers = { "Content-Type" => "application/x-www-form-urlencoded" }
    headers["Cookie"] = cookie if cookie
    app.handle(Lyn::Http::Request.build(method: "POST", path: path, headers: headers, body: body, remote_addr: "203.0.113.9"))
  end

  def test_attempt_signs_in_with_a_session_cookie_and_logout_ends_it
    app = auth_app
    assert_equal 401, form_post(app, "/login", "email=ada@x.io&password=wrong").status
    assert_equal 401, form_post(app, "/login", "email=nobody@x.io&password=correct+horse").status
    res = form_post(app, "/login", "email=ada@x.io&password=correct+horse")
    assert_equal 200, res.status
    body = JSON.parse(res.body_string)
    refute body["user"].key?("password_hash"), "the hash never leaves the server"
    cookie = Array(res.headers["set-cookie"]).first.to_s[/\Alyn_session=[^;]+/]
    assert cookie, "login writes the session cookie"
    assert_match(/HttpOnly; SameSite=Lax; Max-Age=/, Array(res.headers["set-cookie"]).first)

    me = app.handle(Lyn::Http::Request.build(method: "GET", path: "/api/me", headers: { "Cookie" => cookie }))
    assert_equal 200, me.status
    assert_equal({ "id" => 1, "email" => "ada@x.io", "role" => "admin" }, JSON.parse(me.body_string)["user"])
    assert_equal 401, app.handle(Lyn::Http::Request.build(method: "GET", path: "/api/me")).status
    assert Lyn::Auth.needs_rehash?(Lyn::Db.table("users").first["password_hash"]) == false, "the old hash was upgraded"

    out = form_post(app, "/logout", "", cookie: cookie)
    assert_match(/\Alyn_session=; .*Max-Age=0/, Array(out.headers["set-cookie"]).first)
    again = app.handle(Lyn::Http::Request.build(method: "GET", path: "/api/me", headers: { "Cookie" => cookie }))
    assert_equal 401, again.status, "the old cookie was revoked"
  ensure
    Lyn::Auth.secret = nil
  end

  def test_bearer_tokens_with_type_audience_and_leeway
    app = auth_app
    user = Lyn::Db.table("users").first
    token = Lyn::Auth.issue_token(user, ttl: 60)
    me = app.handle(Lyn::Http::Request.build(method: "GET", path: "/api/me", headers: { "Authorization" => "Bearer #{token}" }))
    assert_equal 200, me.status
    assert_equal "ada@x.io", JSON.parse(me.body_string)["user"]["email"]

    refresh = Lyn::Auth.issue_token(user, type: "refresh")
    bad = app.handle(Lyn::Http::Request.build(method: "GET", path: "/api/me", headers: { "Authorization" => "Bearer #{refresh}" }))
    assert_equal 401, bad.status, "a refresh token is not an access token"

    aud = Lyn::Auth.sign_token({ "x" => 1 }, purpose: "api", audience: "mobile")
    assert_equal({ "x" => 1, "_exp" => Lyn::Auth.send(:token_claims, aud)["_exp"] }, Lyn::Auth.verify_token(aud, purpose: "api", audience: "mobile"))
    assert_nil Lyn::Auth.verify_token(aud, purpose: "api", audience: "web")
    assert_nil Lyn::Auth.verify_token(aud, purpose: "api"), "made for an audience: refused without it"

    old = Lyn::Auth.sign_token({ "x" => 1 }, purpose: "api", ttl: -5)
    assert_nil Lyn::Auth.verify_token(old, purpose: "api")
    assert Lyn::Auth.verify_token(old, purpose: "api", leeway: 30)
  ensure
    Lyn::Auth.secret = nil
  end

  def test_oauth_provider_preset_state_cookie_code_exchange_and_user_fetch
    Lyn::Auth.secret = "align-test-secret-0123456789abcdef0123"
    oauth = Lyn::Auth::OAuth
    oauth.reset!
    oauth.provider(:github, client_id: "cid", client_secret: "csecret", redirect_uri: "http://localhost/cb")
    calls = []
    oauth.http = lambda do |method, url, _headers, body|
      calls << [method, url, body]
      case url
      when /access_token/ then [200, '{"access_token":"gho_1"}']
      when %r{/user\z} then [200, '{"id":42,"login":"ada","name":null,"email":null,"avatar_url":"a.png"}']
      when /emails/ then [200, '[{"email":"x@y.z","primary":false,"verified":true},{"email":"ada@x.io","primary":true,"verified":true}]']
      end
    end
    res = oauth.redirect(:github, req: nil)
    assert_equal 302, res.status
    loc = URI(res.headers["location"])
    assert_equal "github.com", loc.host
    q = URI.decode_www_form(loc.query).to_h
    assert_equal "S256", q["code_challenge_method"]
    cookie = res.headers["set-cookie"][/\Alyn_oauth=[^;]+/]

    cb = ->(qs, c = cookie) { Lyn::Http::Request.build(method: "GET", path: "/cb?#{qs}", headers: { "Cookie" => c.to_s }) }
    assert_raises(oauth::Error) { oauth.callback(:github, cb.call("code=c1&state=forged")) }
    assert_raises(oauth::Error) { oauth.callback(:github, cb.call("code=c1&state=#{q['state']}", nil)) }
    profile = oauth.callback(:github, cb.call("code=c1&state=#{q['state']}"))
    assert_equal({ "provider" => "github", "id" => "42", "email" => "ada@x.io", "name" => "ada" },
                 profile.slice("provider", "id", "email", "name"))
    token_body = URI.decode_www_form(calls.first[2]).to_h
    assert_equal "c1", token_body["code"]
    refute_empty token_body["code_verifier"], "PKCE verifier sent with the exchange"
  ensure
    Lyn::Auth::OAuth.reset!
    Lyn::Auth.secret = nil
  end

  def test_oauth_refuses_a_profile_without_an_id
    Lyn::Auth.secret = "align-test-secret-0123456789abcdef0123"
    oauth = Lyn::Auth::OAuth
    oauth.reset!
    oauth.provider(:github, client_id: "cid", client_secret: "csecret", redirect_uri: "http://localhost/cb")
    answer = nil
    oauth.http = ->(_method, url, _headers, _body) { [200, url.include?("access_token") ? '{"access_token":"gho_1"}' : answer] }
    res = oauth.redirect(:github, req: nil)
    state = URI.decode_www_form(URI(res.headers["location"]).query).to_h["state"]
    req = Lyn::Http::Request.build(method: "GET", path: "/cb?code=c1&state=#{state}", headers: { "Cookie" => res.headers["set-cookie"][/\A[^;]+/] })
    ['{"email":"a@x.io"}', '{"id":null}', '{"id":""}', '{"id":"  "}', '{"id":true}', '{"id":1.5}', '{"id":{"a":1}}', '{"id":[42]}'].each do |body|
      answer = body
      e = assert_raises(oauth::Error, body) { oauth.callback(:github, req) }
      assert_match(/no id for this user/, e.message)
    end
    { '{"id":42,"email":"a@x.io"}' => "42", '{"id":0,"email":"a@x.io"}' => "0", '{"id":"u-1","email":"a@x.io"}' => "u-1" }.each do |body, id|
      answer = body
      assert_equal id, oauth.callback(:github, req)["id"]
    end
  ensure
    Lyn::Auth::OAuth.reset!
    Lyn::Auth.secret = nil
  end

  def test_oauth_email_is_only_an_address_the_provider_verified
    Lyn::Auth.secret = "align-test-secret-0123456789abcdef0123"
    oauth = Lyn::Auth::OAuth
    oauth.reset!
    urls = { authorize_url: "https://acme.test/a", token_url: "https://acme.test/t", user_url: "https://acme.test/u" }
    %i[microsoft google discord acme].each do |name|
      oauth.provider(name, client_id: "c", client_secret: "s", redirect_uri: "http://localhost/cb", **(name == :acme ? urls : {}))
    end
    sign_in = lambda do |name, raw|
      oauth.http = ->(method, *_) { [200, method == "POST" ? '{"access_token":"t"}' : JSON.generate(raw)] }
      res = oauth.redirect(name, req: nil)
      state = URI.decode_www_form(URI(res.headers["location"]).query).to_h["state"]
      cookie = res.headers["set-cookie"][/\Alyn_oauth=[^;]+/]
      oauth.callback(name, Lyn::Http::Request.build(method: "GET", path: "/cb?code=c&state=#{state}", headers: { "Cookie" => cookie }))
           .values_at("email", "unverified_email")
    end
    ann = { "sub" => "1", "id" => "1", "email" => "ann@x.io" }
    assert_equal [nil, "ann@x.io"], sign_in.call(:microsoft, ann)
    assert_equal [nil, "ann@x.io"], sign_in.call(:microsoft, ann.merge("email_verified" => true))
    %i[google acme].each do |name|
      assert_equal ["ann@x.io", nil], sign_in.call(name, ann.merge("email_verified" => true)), name
      assert_equal [nil, "ann@x.io"], sign_in.call(name, ann.merge("email_verified" => false)), name
      assert_equal [nil, "ann@x.io"], sign_in.call(name, ann), name
    end
    assert_equal ["ann@x.io", nil], sign_in.call(:discord, ann.merge("verified" => true))
    assert_equal [nil, "ann@x.io"], sign_in.call(:discord, ann.merge("verified" => false))
  ensure
    Lyn::Auth::OAuth.reset!
    Lyn::Auth.secret = nil
  end

  def test_oauth_custom_oidc_provider_over_real_http_to_a_local_fake
    require "socket"
    Lyn::Auth.secret = "align-test-secret-0123456789abcdef0123"
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    seen = []
    thread = Thread.new do
      2.times do
        c = server.accept
        line = c.gets.to_s
        headers = {}
        while (h = c.gets) && h != "\r\n"
          k, v = h.split(":", 2)
          headers[k.downcase] = v.to_s.strip
        end
        c.read(headers["content-length"].to_i) if headers["content-length"]
        seen << [line.split[0, 2].join(" "), headers["authorization"]]
        body = line.include?("/token") ? '{"access_token":"at1"}' : '{"sub":"u-9","email":"g@x.io","email_verified":true,"name":"Grace"}'
        c.write("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: #{body.bytesize}\r\nconnection: close\r\n\r\n#{body}")
        c.close
      end
    end
    oauth = Lyn::Auth::OAuth
    oauth.reset!
    oauth.provider(:acme, client_id: "c", client_secret: "s", redirect_uri: "http://localhost/cb", scope: "openid email",
                          authorize_url: "http://127.0.0.1:#{port}/authorize", token_url: "http://127.0.0.1:#{port}/token",
                          user_url: "http://127.0.0.1:#{port}/userinfo")
    res = oauth.redirect(:acme, req: nil)
    state = URI.decode_www_form(URI(res.headers["location"]).query).to_h["state"]
    cookie = res.headers["set-cookie"][/\Alyn_oauth=[^;]+/]
    req = Lyn::Http::Request.build(method: "GET", path: "/cb?code=abc&state=#{state}", headers: { "Cookie" => cookie })
    profile = oauth.callback(:acme, req)
    thread.join(5)
    assert_equal({ "provider" => "acme", "id" => "u-9", "email" => "g@x.io", "name" => "Grace" }, profile.slice("provider", "id", "email", "name"))
    assert_equal [["POST /token", nil], ["GET /userinfo", "Bearer at1"]], seen
  ensure
    server&.close
    Lyn::Auth::OAuth.reset!
    Lyn::Auth.secret = nil
  end

  # --- F27: mail -------------------------------------------------------------------------------------------------------

  def with_env(key, value)
    old = ENV[key]
    ENV[key] = value
    yield
  ensure
    old.nil? ? ENV.delete(key) : ENV[key] = old
  end

  def test_unconfigured_mail_raises_in_production_and_is_kept_elsewhere
    Lyn::Mail.reset!
    with_env("LYN_ENV", "production") do
      assert_raises(Lyn::Mail::DeliveryError) { Lyn::Mail.deliver(to: "a@x.io", subject: "Reset", text: "x") }
    end
    _out, err = capture_io { Lyn::Mail.deliver(to: "a@x.io", subject: "Reset", text: "x") }
    assert_includes err, "not sent (no mail driver configured)"
    Lyn::Mail.assert_sent(to: "a@x.io", subject: "Reset")
  ensure
    Lyn::Mail.reset!
  end

  def test_http_api_drivers_build_each_providers_request
    msg = Lyn::Mail::Message.new(to: "Ada <ada@x.io>", from: "app@x.io", subject: "Hi", html: "<p>Hi</p>", text: "Hi",
                                 headers: { "X-Tag" => "welcome" })
    seen = []
    { resend: "https://api.resend.com/emails", postmark: "https://api.postmarkapp.com/email",
      mailgun: "https://api.mailgun.net/v3/mg.x.io/messages" }.each do |provider, url|
      d = Lyn::Mail::HttpApiDriver.new(provider: provider, api_key: "k1", domain: "mg.x.io")
      d.http = ->(u, h, b) { seen << [u, h, b]; [200, "{}"] }
      assert d.deliver(msg)
      assert_equal url, seen.last[0]
    end
    assert_equal "Bearer k1", seen[0][1]["authorization"]
    assert_equal ["\"Ada\" <ada@x.io>"], JSON.parse(seen[0][2])["to"]
    assert_equal "k1", seen[1][1]["x-postmark-server-token"]
    assert_equal [{ "Name" => "X-Tag", "Value" => "welcome" }], JSON.parse(seen[1][2])["Headers"]
    form = URI.decode_www_form(seen[2][2]).to_h
    assert_equal "welcome", form["h:X-Tag"]
    assert_equal "Basic #{['api:k1'].pack('m0')}", seen[2][1]["authorization"]

    failing = Lyn::Mail::HttpApiDriver.new(provider: :resend, api_key: "k")
    failing.http = ->(*) { [422, '{"message":"bad from"}'] }
    assert_raises(Lyn::Mail::DeliveryError) { failing.deliver(msg) }
  end

  def test_queued_mail_is_sent_by_the_worker
    Lyn::Queue.reset!
    fake = Lyn::Mail.fake!
    id = Lyn::Mail.queue(to: "ada@x.io", subject: "Welcome", html: "<p>Hi</p>")
    Lyn::Mail.assert_nothing_sent
    Lyn::Queue.work_all
    assert_equal "completed", Lyn::Queue.progress(id)["status"]
    Lyn::Mail.assert_sent(to: "ada@x.io", subject: /Welc/, count: 1)
    assert_equal 1, fake.sent.length
    assert_raises(Minitest::Assertion) { Lyn::Mail.assert_sent(to: "bob@x.io") }
  ensure
    Lyn::Queue.reset!
    Lyn::Mail.reset!
  end

  # --- F28: signed links to local files, store/temporary_url ------------------------------------------------------------

  def test_local_disk_signed_urls_are_served_until_they_expire
    Lyn::Auth.secret = "align-test-secret-0123456789abcdef0123"
    Lyn::Storage.register(:local, Lyn::Storage::LocalDisk.new(root: File.join(@dir, "files")))
    up = Lyn::Http::UploadedFile.new(field_name: "f", filename: "x.php", content_type: "text/plain",
                                     bytes: "\x89PNG\r\n\x1a\nrest".b)
    key = Lyn::Storage.store(up, dir: "avatars")
    assert_match(%r{\Aavatars/\h{32}\.png\z}, key)
    note = Lyn::Storage.store("<script>alert(1)</script>", dir: "notes", extension: "html")
    app = write_project("ui/pages/index.lynr" => "def Index\n  <p>hi</p>\nend\n")
    url = Lyn::Storage.temporary_url(key, expires: 60)
    assert_match(%r{\A/_lyn/files/local/avatars/\h+\.png\?expires=\d+&sig=\h{64}\z}, url)
    ok = get(app, url)
    assert_equal 200, ok.status
    assert_equal "image/png", ok.headers["content-type"]
    assert ok.body_string.start_with?("\x89PNG".b)

    assert_equal 403, get(app, url.sub(/sig=(\h)/) { "sig=#{$1 == '0' ? '1' : '0'}" }).status, "tampered"
    assert_equal 403, get(app, url.sub("avatars/", "notes/")).status, "another key"
    expired = Lyn::Storage.disk(:local).signed_url(key, expires: 60, now: Time.now.to_i - 120)
    assert_equal 403, get(app, expired).status
    html = get(app, Lyn::Storage.temporary_url(note))
    assert_equal "application/octet-stream", html.headers["content-type"], "never served as a page"
    assert_match(/attachment/, html.headers["content-disposition"])
  ensure
    Lyn::Storage.reset!
    Lyn::Auth.secret = nil
  end

  # --- F42 / F21 / F26: CLI presets, migrations, make:*, queue and schedule commands -----------------------------------

  def cli(*args)
    require_relative "../lib/lyn/cli"
    code = nil
    out, err = capture_io { code = Lyn::Cli.run(args) }
    [code, out, err]
  end

  def test_new_saas_preset_migrates_and_signs_up
    app_dir = File.join(@dir, "shop")
    code, out, = cli("new", app_dir, "--preset=saas")
    assert_equal 0, code
    assert_includes out, "preset: saas"
    assert_equal 1, cli("new", File.join(@dir, "x"), "--saaas")[0], "an unknown option is an error, not ignored"
    assert_equal 0, cli("check", app_dir)[0]
    code, out, = cli("migrate", app_dir)
    assert_equal 0, code
    assert_match(/Migrated: [\d_]+_create_users\nMigrated: [\d_]+_create_projects/, out)
    assert_includes cli("migrate", app_dir)[1], "Nothing to migrate."
    assert_match(/ran .*create_users.*batch 1/, cli("migrate:status", app_dir)[1])

    Lyn::Auth.secret = "align-test-secret-0123456789abcdef0123"
    app = Lyn::Http::App.from_config(app_dir)
    res = form_post(app, "/register", "name=New&email=new@x.io&password=longenough1")
    assert_equal 302, res.status
    cookie = Array(res.headers["set-cookie"]).first.to_s[/\Alyn_session=[^;]+/]
    dash = app.handle(Lyn::Http::Request.build(method: "GET", path: "/dashboard", headers: { "Cookie" => cookie }))
    assert_includes dash.body_string, "Hello, New"
    assert_includes get(app, "/login?error=1").body_string, "Wrong e-mail address or password."

    assert_match(/Rolled back: [\d_]+_create_projects\nRolled back: [\d_]+_create_users/, cli("migrate:rollback", app_dir)[1])
    refute Lyn::Db.table_exists?("users")
  ensure
    Lyn::Auth.secret = nil
    Lyn::Queue.reset!
    Lyn::Live.reset!
  end

  def test_make_commands_write_files
    app_dir = File.join(@dir, "mk")
    cli("new", app_dir)
    assert_equal 0, cli("make:page", "admin/Reports", app_dir)[0]
    assert_includes File.read(File.join(app_dir, "ui/pages/admin/reports.lynr")), "def Reports"
    cli("make:component", "PriceTag", app_dir)
    assert File.exist?(File.join(app_dir, "ui/components/price_tag.lynr"))
    cli("make:model", "Invoice", app_dir)
    assert_includes File.read(File.join(app_dir, "app/models/invoice.rb")), "class Invoice < Lyn::Db::Model"
    cli("make:migration", "create_invoices", app_dir)
    file = Dir[File.join(app_dir, "database/migrations/*_create_invoices.rb")].first
    assert_includes File.read(file), 'down { |schema| schema.drop("invoices") }'
    cli("make:migration", "add_total", "--sql", app_dir)
    assert_includes File.read(Dir[File.join(app_dir, "database/migrations/*_add_total.sql")].first), "-- down"
    assert_equal 0, cli("check", app_dir)[0]
    assert_equal 1, cli("make:page", "", app_dir)[0]
  end

  def test_scheduler_timezones_overlap_locks_job_tasks_and_listing
    Lyn::Schedule.reset!
    Lyn::Cache.use(Lyn::Cache::MemoryStore.new) if defined?(Lyn::Cache::MemoryStore)
    ran = []
    Lyn::Schedule.daily_at("tokyo", "09:00", timezone: "+09:00") { |t| ran << [:tokyo, t.hour] }
    Lyn::Schedule.every_minute("busy", without_overlapping: true) { ran << :busy; Lyn::Schedule.run_due!(Time.utc(2026, 1, 1, 0, 0)) }
    Lyn::Schedule.every_minute("boom") { raise "broken task" }
    Lyn::Queue.reset!
    Lyn::Schedule.job("report", "0 0 * * *", "nightly_report", { "x" => 1 })
    _o, err = capture_io { Lyn::Schedule.run_due!(Time.utc(2026, 1, 1, 0, 0)) }
    assert_equal [:tokyo, 9], ran.first, "09:00 in Tokyo is 00:00 UTC"
    assert_equal 1, ran.count(:busy), "a run that starts while the task is still running skips it"
    assert_includes err, "boom failed: RuntimeError: broken task", "one failing task doesn't stop the others"
    assert_operator Lyn::Queue.stats["queued"], :>=, 1, "the job task dispatched its job"
    nxt = Lyn::Schedule.next_runs(Lyn::Schedule.tasks.first, from: Time.utc(2026, 1, 1, 1, 0)).first
    assert_equal Time.utc(2026, 1, 2, 0, 0), nxt.utc
    _o, err = capture_io { Lyn::Schedule.cron("bad", "* * *") {} }
    assert_includes err, "bad will not run: Invalid cron expression \"* * *\": it has 3 fields, not 5"
  ensure
    Lyn::Schedule.reset!
    Lyn::Queue.reset!
  end
end
