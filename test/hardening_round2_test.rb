# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "open3"
require "socket"
require "stringio"
require "timeout"
require_relative "../lib/lyn_ruby"
require_relative "../lib/lyn/cli"

# Regression tests for feedback/hardening-round2.md (H-36..H-53). Each test names the item it covers.
class HardeningRound2Test < Minitest::Test
  ENV_KEYS = %w[LYN_APP_SECRET RACK_ENV RAILS_ENV APP_ENV LYN_ENV LYN_SERVICE_SECRET LYN_ADMIN_PASSWORD
                LYN_ADMIN_PASSWORD_HASH LYN_ADMIN_USER LYN_ADMIN_EMAIL LYN_ADMIN_HOSTS LYN_QUEUE_URL].freeze

  PAGES = {
    "ui/pages/index.lynr" => <<~'LYNR',
      def signing_secret(order)
        "sk_live_never_ship_this_" + order
      end

      def suffix(n)
        " x" + n.to_s
      end

      def label_of(n)
        "n=" + suffix(n)
      end

      def ping(a = 1)
        a
      end

      rate_limit max: 2, per: 60
      def limited
        "ok"
      end

      def Index
        n = state(0)
        return (<main><button onClick={-> { n = ping(n) }}>{label_of(n)}</button><button onClick={-> { limited() }}>l</button></main>)
      end
    LYNR
    "ui/pages/user.lynr" => "def User(id)\n  <p>user {id}</p>\nend\n",
    "ui/pages/who.lynr" => "def Who\n  <p>{Auth.current_user ? Auth.current_user[\"name\"] : \"nobody\"}</p>\nend\n",
    "ui/pages/link.lynr" => "def Link\n  <p><a href={Page.path + \"\\xFF\"}>x</a></p>\nend\n",
    "ui/api.lynr" => <<~'LYNR'
      route "/api/ip", method: "GET"
      def ip_of(request)
        { "ip" => request.remote_ip }
      end

      route "/api/count", method: "POST"
      def count_of(n = 1)
        { "class" => n.class.name }
      end

      admin group: "Ops", type: "action"
      def wipe_all
        { "wiped" => true }
      end
    LYNR
  }.freeze

  def setup
    @saved_env = ENV_KEYS.to_h { |k| [k, ENV.delete(k)] }
    Lyn.reset!
    Lyn::Auth.secret = "round-two-test-secret-0123456789abcdef"
    @dir = Dir.mktmpdir("lyn_r2")
    PAGES.each do |rel, code|
      path = File.join(@dir, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, code)
    end
    File.write(File.join(@dir, "lyn.json"), JSON.generate("sources" => ["ui"], "pages" => "ui/pages"))
  end

  def teardown
    Lyn::Auth.secret = nil
    Lyn.reset!
    @saved_env.each { |k, v| v ? ENV[k] = v : ENV.delete(k) }
    FileUtils.rm_rf(@dir)
  end

  def make_app
    app = Lyn::Http::App.from_config(@dir)
    @errors = []
    app.project.config.error_logger = ->(e, _r) { @errors << "#{e.class}: #{e.message}" }
    yield app.project.config if block_given?
    app
  end

  def req(method, path, headers = {}, body = "", ip: "203.0.113.5")
    Lyn::Http::Request.build(method: method, path: path, headers: headers, body: body, remote_addr: ip)
  end

  def rpc(app, body)
    app.handle(req("POST", "/_lyn/rpc", { "Content-Type" => "application/json", "X-Lyn-Rpc" => "1" }, body))
  end

  def admin(app, method, path, body = nil, cookie: nil, host: "localhost", ip: "203.0.113.5", **extra)
    headers = { "Host" => host, "X-Lyn-Admin" => "1", "Content-Type" => "application/json" }
    headers["Cookie"] = cookie if cookie
    app.handle(req(method, "/_lyn/admin#{path}", headers.merge(extra.transform_keys(&:to_s)), body ? JSON.generate(body) : "", ip: ip))
  end

  def login(app, email, password, **opts)
    res = admin(app, "POST", "/api/login", { "email" => email, "password" => password }, **opts)
    [res, res.headers["set-cookie"].to_s[/\A[^;]+/]]
  end

  def users_db!
    Lyn::Db.connect(File.join(@dir, "users.sqlite3"))
    Lyn::Db.connection.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT, role TEXT, password_hash TEXT);")
    hash = Lyn::Auth.hash_password("pw")
    [["ada@x.io", "admin"], ["bob@x.io", "member"], ["sue@x.io", "support"]].each do |email, role|
      Lyn::Db.table("users").insert("email" => email, "role" => role, "password_hash" => hash)
    end
  end

  def with_server(app)
    server = Lyn::Http::DevServer.new(app, host: "127.0.0.1", port: 0)
    out = $stdout
    $stdout = StringIO.new
    thread = Thread.new { server.start }
    thread.report_on_exception = false
    Timeout.timeout(5) { sleep 0.01 until server.port > 0 && server.instance_variable_get(:@running) }
    $stdout = out
    yield server.port, thread
  ensure
    $stdout = out if out
    server&.stop
    thread&.join(2) rescue nil
  end

  def raw_http(port, data, wait: 3)
    sock = TCPSocket.new("127.0.0.1", port)
    sock.write(data)
    out = +""
    while sock.wait_readable(wait)
      chunk = sock.read_nonblock(65_536, exception: false)
      break if chunk.nil?
      out << chunk if chunk.is_a?(String)
    end
    out
  rescue Errno::ECONNRESET, Errno::EPIPE
    out.to_s
  ensure
    sock&.close
  end

  # --- H-36: cost of hostile input --------------------------------------------------------------------------------------

  def test_h36_huge_numbers_are_refused_not_converted
    app = make_app
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_equal 400, rpc(app, %({"fn":"ping","args":[#{'9' * 900_000}]})).status
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0, :<, 1.0, "quadratic in the digits"

    digits = "9" * 5_000
    assert_equal 200, rpc(app, %({"fn":"ping","args":["id \\" #{digits}"]})).status, "digits in a string are text"
    form = app.handle(req("POST", "/api/count", { "Content-Type" => "application/x-www-form-urlencoded" }, "n=#{digits}"))
    assert_equal 400, form.status, "not turned into an Integer: refused, as a value that isn't one"
    helper = Object.new.extend(Lyn::Runtime::Helpers)
    assert_raises(Lyn::ValidationError) { helper.validate({ "n" => digits }, { "n" => "integer" }) }
  end

  def test_h36_redis_and_smtp_replies_are_bounded
    slow = TCPServer.new("127.0.0.1", 0)
    held = []
    thread = Thread.new { loop { c = slow.accept; held << c; c.write("+") } } # starts a reply, never ends it
    thread.report_on_exception = false
    store = Lyn::Cache::RedisStore.new(port: slow.addr[1], timeout: 0.2)
    Timeout.timeout(3) { assert_raises(IO::TimeoutError) { store.get("k") } }

    huge = TCPServer.new("127.0.0.1", 0)
    thread2 = Thread.new { loop { c = huge.accept; c.write("$99999999999\r\nx"); held << c } }
    thread2.report_on_exception = false
    store = Lyn::Cache::RedisStore.new(port: huge.addr[1], timeout: 0.2)
    err = assert_raises(RuntimeError) { store.get("k") }
    assert_match(/too large/, err.message)

    chatty = TCPServer.new("127.0.0.1", 0)
    thread3 = Thread.new { c = chatty.accept; loop { c.write("220-and another thing\r\n") } }
    thread3.report_on_exception = false
    msg = Lyn::Mail::Message.new(to: "a@x.io", from: "b@x.io", subject: "s", text: "t")
    Timeout.timeout(3) do
      assert_raises(Lyn::Mail::SmtpDriver::SmtpError) { Lyn::Mail::SmtpDriver.new(port: chatty.addr[1], timeout: 0.5).deliver(msg) }
    end
  ensure
    [thread, thread2, thread3].compact.each(&:kill)
    [slow, huge, chatty, *held].compact.each { |s| s.close rescue nil }
  end

  # --- H-37: built-in HTTP server ----------------------------------------------------------------------------------------

  def test_h37_ambiguous_requests_are_refused
    with_server(make_app) do |port, _|
      head = "GET /api/ip HTTP/1.1\r\nHost: a\r\n"
      status = ->(data) { raw_http(port, data)[/\AHTTP\/1\.1 (\d+)/, 1].to_i }
      assert_equal 200, status.call("#{head}\r\n")
      assert_equal 501, status.call("POST /api/ip HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n0\r\n\r\n")
      assert_equal 400, status.call("#{head}Content-Length: 0\r\nContent-Length: 5\r\n\r\nhello")
      assert_equal 400, status.call("#{head}Content-Length: 0x5\r\n\r\n")
      assert_equal 400, status.call("#{head}Host: b\r\n\r\n")
      assert_equal 400, status.call("#{head}X-Test : 1\r\n\r\n"), "space before the colon"
      assert_equal 400, status.call("#{head}X-Test: 1\r\n folded\r\n\r\n")
      assert_equal 400, status.call("#{head}X-Test: a\0b\r\n\r\n")
      assert_equal 400, status.call("GET /\xFF HTTP/1.1\r\nHost: a\r\n\r\n".b)
    end
  end

  def test_h37_underscore_header_cannot_replace_the_proxys
    with_server(make_app) do |port, _|
      res = raw_http(port, "GET /api/ip HTTP/1.1\r\nHost: a\r\nX-Forwarded-For: 203.0.113.9\r\nX_Forwarded_For: 8.8.8.8\r\n\r\n")
      assert_equal "203.0.113.9", JSON.parse(res.lines.last)["ip"]
    end
  end

  def test_h37_a_client_that_stops_mid_line_is_dropped
    server = Lyn::Http::DevServer.new(make_app)
    client, sock = UNIXSocket.pair
    client.write("GET / HT") # and then nothing
    silence_constant(Lyn::Http::DevServer, :READ_TIMEOUT, 0.3) do
      Timeout.timeout(4) { server.send(:serve_client, sock) }
    end
    assert_includes client.read, "408"
  ensure
    client&.close
  end

  def test_h37_running_out_of_file_descriptors_does_not_end_the_server
    server = Lyn::Http::DevServer.new(make_app)
    listener = TCPServer.new("127.0.0.1", 0)
    accepts = 0
    fake = Object.new
    fake.define_singleton_method(:addr) { listener.addr }
    fake.define_singleton_method(:close) { listener.close }
    fake.define_singleton_method(:accept) do
      accepts += 1
      raise Errno::EMFILE if accepts == 1
      raise IOError, "closed"
    end
    real_new = TCPServer.method(:new)
    TCPServer.define_singleton_method(:new) { |*_| fake }
    begin
      capture_io { server.start }
    ensure
      TCPServer.define_singleton_method(:new, real_new)
    end
    assert_equal 2, accepts, "accept is tried again"
  ensure
    listener&.close
  end

  def test_h37_abandoned_live_streams_give_their_slot_back
    app = make_app
    before = Lyn::Http::App.sse_streams
    3.times do
      _status, _headers, body = app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/_lyn/live", "QUERY_STRING" => "stream=1&channels=a",
                                         "REMOTE_ADDR" => "203.0.113.5", "rack.input" => StringIO.new)
      body.close if body.respond_to?(:close) # what a Rack server does when the client left before the body was sent
    end
    assert_equal before, Lyn::Http::App.sse_streams
  ensure
    Lyn::Http::App.sse_streams = before
  end

  def test_h37_one_address_cannot_take_every_live_stream
    app = make_app
    bodies = []
    codes = Array.new(100) do
      res = app.handle(req("GET", "/_lyn/live?stream=1&channels=a"))
      bodies << res.body
      res.status
    end
    assert_includes codes, 503
    assert_equal 200, app.handle(req("GET", "/_lyn/live?stream=1&channels=a", ip: "198.51.100.7")).tap { |r| bodies << r.body }.status
  ensure
    bodies&.each { |b| b.close if b.respond_to?(:close) }
    Lyn::Http::App.sse_streams = 0
  end

  def test_h37_a_slow_live_client_does_not_grow_memory
    queue = ::Thread::Queue.new
    Lyn::Runtime::LiveHub.register_sse_queue(queue)
    3_000.times { |i| Lyn::Runtime::LiveHub.notify("c", i) }
    assert_operator queue.length, :<=, Lyn::Runtime::LiveHub::MAX_EVENTS
  end

  # --- H-38: cookies and paths that aren't valid text ----------------------------------------------------------------------

  def test_h38_malformed_cookies_paths_and_forms_are_not_server_errors
    app = make_app
    assert_equal 200, app.handle(req("GET", "/", { "Cookie" => "theme=%zz; b=2" })).status
    assert_equal 404, app.handle(req("GET", "/user/%zz")).status
    assert_equal 404, app.handle(req("GET", "/user/%FF")).status
    assert_equal 400, app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/user/\xFF", "rack.input" => StringIO.new).first
    form = req("POST", "/api/count", { "Content-Type" => "application/x-www-form-urlencoded" }, "n=\xFF".b)
    assert_equal 400, app.handle(form).status
    assert_equal 200, app.handle(req("GET", "/link")).status, "bad bytes in a URL attribute"
    assert_empty @errors
  end

  # --- H-39: caching -----------------------------------------------------------------------------------------------------

  def test_h39_personal_responses_are_not_for_shared_caches
    app = make_app { |c| c.auth_resolver = ->(_r) { { "id" => 1, "name" => "ann" } } }
    assert_match(/private/, app.handle(req("GET", "/who", { "Cookie" => "_lyn_csrf=#{'a' * 32}" })).headers["cache-control"].to_s)
    assert_match(/private/, app.handle(req("GET", "/api/ip")).headers["cache-control"].to_s)
    assert_equal "no-store", rpc(app, '{"fn":"ping","args":[1]}').headers["cache-control"]
    assert_match(/private/, app.handle(req("GET", "/_lyn/live?channels=a")).headers["cache-control"])
    anonymous = make_app
    assert_match(/private/, anonymous.handle(req("GET", "/")).headers["cache-control"].to_s, "it sets the visitor's CSRF cookie")
    assert_nil anonymous.handle(req("GET", "/api/ip")).headers["cache-control"]
  end

  # --- H-40: logs ----------------------------------------------------------------------------------------------------------

  def test_h40_requests_cannot_forge_log_lines
    logger = Lyn::Config.new(root: @dir).error_logger
    _, err = capture_io { logger.call(RuntimeError.new("bad\n[lyn-ruby] GET /ok: fine\e[2J"), req("GET", "/a\e[31m\u009B")) }
    refute_includes err, "\e"
    refute_includes err, "\u009B"
    refute_match(/^\[lyn-ruby\] GET \/ok/, err)
  end

  def test_h40_database_errors_do_not_hold_the_values
    Lyn::Db.connect(File.join(@dir, "e.sqlite3"))
    err = assert_raises(Lyn::Db::Error) { Lyn::Db.connection.execute("INSERT INTO nope (a) VALUES (?)", ["hunter2"]) }
    refute_includes err.message, "hunter2"
    assert_includes err.message, "no such table"
    err = assert_raises(Lyn::Db::Error) { Lyn::Db.connection.query("SELECT ? AS a FROM t WHERE WHERE", ["hunter2"]) }
    refute_includes err.message, "hunter2", "sqlite3 quotes the statement in syntax errors"
    err = assert_raises(Lyn::Db::Error) do
      Lyn::Db.connection.transaction { Lyn::Db.connection.execute("INSERT INTO nope (a) VALUES (?)", ["hunter2"]) }
    end
    refute_includes err.message, "hunter2"
  end

  def test_h40_job_errors_shown_to_browsers_are_generic_in_production
    Lyn::Queue.define("boom", max_attempts: 1) { |_p, _j| raise "could not open /srv/app/secrets.yml" }
    ENV["LYN_ENV"] = "production"
    id = Lyn::Queue.dispatch("boom")
    Lyn::Queue.work_all
    refute_includes JSON.generate(Lyn::Queue.progress(id)), "/srv/app"
    refute_includes JSON.generate(Lyn::Runtime::LiveHub.recent_events), "/srv/app"
    assert_includes Lyn::Queue.failed_jobs.first["error"], "/srv/app", "the server still knows"
  end

  # --- H-42: child processes -----------------------------------------------------------------------------------------------

  def test_h42_a_database_file_name_is_not_an_option
    Dir.chdir(@dir) do
      Lyn::Db.connect("-version")
      Lyn::Db.connection.execute("CREATE TABLE t (a TEXT);")
      assert File.file?("-version"), "the name was read as an option"
    end
  end

  # --- H-43: files ----------------------------------------------------------------------------------------------------------

  def test_h43_new_keeps_the_files_of_an_existing_app
    mine = File.read(File.join(@dir, "ui/pages/index.lynr"))
    _out, err = capture_io { assert_equal 1, Lyn::Cli.run(["new", @dir]) }
    assert_includes err, "holds files already"
    assert_equal mine, File.read(File.join(@dir, "ui/pages/index.lynr"))
    refute File.exist?(File.join(@dir, "ui/pages/about.lynr")), "nothing is written"
  end

  def test_h43_local_disk_does_not_write_through_a_dangling_symlink
    disk = Lyn::Storage::LocalDisk.new(root: File.join(@dir, "up"))
    outside = File.join(@dir, "outside.txt")
    File.symlink(outside, File.join(@dir, "up", "x.txt"))
    assert_raises(ArgumentError) { disk.put("x.txt", "data") }
    refute File.exist?(outside)
  end

  # --- H-44: CSV ------------------------------------------------------------------------------------------------------------

  def test_h44_exported_cells_are_not_formulas
    skip "node not found" unless system("node", "--version", out: File::NULL, err: File::NULL)
    html = make_app.then { |app| Lyn::AdminPanel.new(app.project).send(:render_html) }
    # The shared page's exportCsv, and shownCols, which it calls
    fns = html[/^function shownCols\(it, row\) \{.*?^\}/m] + "\n" + html[/^function exportCsv\(id\) \{.*?^\}/m]
    js = <<~JS
      let captured = '';
      const schema = { items: [] };
      const rows = [{ a: '=HYPERLINK("http://evil")', b: '-5.25', c: '@x', d: '-2+3', e: '\\t=1', f: '+3.2e4', g: 'plain', h: -7 }];
      const extractRows = () => rows, stOf = () => ({ result: rows });
      class Blob { constructor(p) { captured = p.join(''); } }
      URL.createObjectURL = () => 'blob:x'; URL.revokeObjectURL = () => {};
      const document = { createElement: () => ({ click() {} }) };
      #{fns}
      exportCsv('x');
      console.log(JSON.stringify(captured.split('\\n')[1]));
      process.exit(0);
    JS
    out, err, status = Open3.capture3("node", "-e", js)
    assert status.success?, err
    assert_equal %q("'=HYPERLINK(""http://evil"")","-5.25","'@x","'-2+3","'	=1","+3.2e4","plain","-7"), JSON.parse(out)
  end

  # --- H-45: Admin Console --------------------------------------------------------------------------------------------------

  def test_h45_an_app_user_is_not_a_console_administrator
    ENV["LYN_ENV"] = "production"
    ENV["LYN_ADMIN_PASSWORD"] = "the-console-password"
    app = make_app { |c| c.auth_resolver = ->(r) { r.header("cookie") == "app=bob" ? { "id" => 2, "role" => "member" } : nil } }
    app.admin
    assert_equal 403, admin(app, "GET", "", cookie: "app=bob").status
    assert_equal 403, admin(app, "GET", "/api/schema", cookie: "app=bob").status
    res = admin(app, "POST", "/api/invoke", { "id" => "admin_rpc:wipe_all" }, cookie: "app=bob")
    refute_includes res.body_string, "wiped"
    assert_equal 403, res.status
    _, cookie = login(app, "admin", "the-console-password")
    assert_equal 200, admin(app, "POST", "/api/invoke", { "id" => "admin_rpc:wipe_all" }, cookie: cookie).status
    assert_equal 200, admin(app, "GET", "/api/rbac", cookie: cookie).status
  end

  def test_h45_an_ordinary_account_of_the_users_table_cannot_sign_in_to_the_console
    users_db!
    ENV["LYN_ENV"] = "production"
    app = make_app
    panel_app = Lyn::Http::App.new(app.project.tap { |pr| pr.config.admin = true })
    res, cookie = login(panel_app, "bob@x.io", "pw")
    assert_equal 403, res.status
    assert_nil cookie
    res, cookie = login(panel_app, "ada@x.io", "pw")
    assert_equal 200, res.status
    assert_equal 200, admin(panel_app, "GET", "/api/schema", cookie: cookie).status
    Lyn::Db.connection.execute("UPDATE users SET role = 'member' WHERE email = 'ada@x.io'")
    assert_equal 403, admin(panel_app, "GET", "/api/schema", cookie: cookie).status, "no longer an admin"
  end

  def test_h45_a_limited_admin_cannot_grant_themselves_more
    users_db!
    Lyn::Permissions.ensure_tables!
    support = Lyn::Permissions.create_role("Support", permissions: ["console.enter"])
    root = Lyn::Permissions.create_role("Root", permissions: ["*"])
    app = make_app
    app.admin(ability: "console.enter", require_login: true)
    res, cookie = login(app, "sue@x.io", "pw")
    assert_equal 200, res.status
    escalate = { "id" => support["id"], "name" => "Support", "permissions" => ["*"] }
    assert_equal 403, admin(app, "POST", "/api/rbac/roles", escalate, cookie: cookie).status, "no RBAC ability"
    assert_equal 403, admin(app, "GET", "/api/rbac", cookie: cookie).status

    Lyn::Permissions.set_role_permissions(support["id"], ["console.enter", "admin.rbac", "tasks.*"])
    post = ->(path, body) { admin(app, "POST", path, body, cookie: cookie).status }
    assert_equal 200, admin(app, "GET", "/api/rbac", cookie: cookie).status
    assert_equal 200, post.call("/api/rbac/roles", { "name" => "Helper", "permissions" => ["tasks.edit"] })
    assert_equal 403, post.call("/api/rbac/roles", escalate)
    assert_equal 403, post.call("/api/rbac/roles", { "name" => "X", "permissions" => ["billing.refund"] })
    assert_equal 403, post.call("/api/rbac/roles", { "name" => "Y", "permissions" => ["tasks.edit|*"] })
    assert_equal 403, post.call("/api/rbac/roles", { "id" => root["id"], "name" => "Root", "permissions" => ["tasks.edit"] }),
                 "a role above their own can't be changed"
    assert_equal 403, post.call("/api/rbac/groups", { "name" => "G", "roleIds" => [root["id"]], "memberIds" => ["3"] })
    group = Lyn::Permissions.create_user_group("Roots", role_ids: [root["id"]])
    assert_equal 403, post.call("/api/rbac/groups", { "id" => group["id"], "name" => "Roots", "roleIds" => [], "memberIds" => ["3"] })
    assert_equal 403, admin(app, "DELETE", "/api/rbac/roles", { "id" => root["id"] }, cookie: cookie).status
    assert_equal 403, admin(app, "DELETE", "/api/rbac/groups", { "id" => group["id"] }, cookie: cookie).status
    assert_equal 403, admin(app, "DELETE", "/api/rbac/permissions", { "key" => "*" }, cookie: cookie).status
    refute Lyn::Auth.can?("billing.refund", { "id" => 3, "role" => "support" })
  end

  def test_h45_logins_are_limited_per_account_and_per_ipv6_network
    users_db!
    app = make_app
    app.admin(ability: "admin", require_login: true)
    Lyn::Db.connection.execute("UPDATE users SET password_hash = ''") # quick to refuse
    Lyn::Auth.instance_variable_set(:@dummy_password_hash, "none")
    codes = Array.new(40) { |i| login(app, "ada@x.io", "bad", ip: "198.51.100.#{i}").first.status }
    assert_includes codes, 429, "one account, many addresses"
    codes = Array.new(20) { |i| login(app, "user#{i}@x.io", "bad", ip: "2001:db8:1:2::#{i.to_s(16)}").first.status }
    assert_includes codes, 429, "one IPv6 subscriber, many addresses"
  ensure
    Lyn::Auth.instance_variable_set(:@dummy_password_hash, nil)
  end

  def test_h45_login_counters_are_bounded
    6_000.times { |i| Lyn::AdminPanel.check_login_rate_limit("10.#{i / 65_536}.#{(i / 256) % 256}.#{i % 256}") }
    assert_operator Lyn::AdminPanel.instance_variable_get(:@login_buckets).size, :<=, Lyn::AdminPanel::MAX_LOGIN_BUCKETS
  end

  def test_h45_quick_dev_login_refuses_a_rebound_host
    users_db!
    app = make_app
    app.admin(ability: "admin")
    same_origin = { "Origin" => "http://evil.example:8080", "Sec-Fetch-Site" => "same-origin" }
    res = admin(app, "POST", "/api/dev-login", { "id" => "1" }, host: "evil.example:8080", ip: "127.0.0.1", **same_origin)
    assert_equal 403, res.status
    assert_nil res.headers["set-cookie"]
    refute_includes admin(app, "GET", "", host: "evil.example:8080", ip: "127.0.0.1").body_string, "ada@x.io"
    # (with no access rule either, which is when the developer has the quick sign-in: see admin_dev_sign_in_test.rb)
    app = make_app
    app.admin
    res = admin(app, "POST", "/api/dev-login", { "id" => "1" }, host: "evil.example:8080", ip: "127.0.0.1", **same_origin)
    assert_equal 403, res.status
    assert_nil res.headers["set-cookie"]
    assert_equal 200, admin(app, "POST", "/api/dev-login", { "id" => "1" }, ip: "127.0.0.1").status
  end

  def test_h45_permission_cache_does_not_mix_users_with_the_same_id
    assert Lyn::Permissions.allowed?("orders.refund", { "id" => 5, "permissions" => ["orders.refund"] })
    refute Lyn::Permissions.allowed?("orders.refund", { "id" => 5, "permissions" => [] })
  end

  # --- H-47: races ----------------------------------------------------------------------------------------------------------

  def test_h47_file_store_counts_and_adds_once_across_processes
    dir = File.join(@dir, "cache")
    store = Lyn::Cache::FileStore.new(dir)
    in_processes(4) { 50.times { store.increment("n") } }
    assert_equal 200, store.get("n")
    wins = File.join(@dir, "wins")
    in_processes(6) { File.open(wins, "a") { |f| f.puts("won") } if store.add("nonce", 1, ttl: 60) }
    assert_equal 1, File.readlines(wins).length
  end

  def test_h36_expired_cache_files_do_not_fill_the_disk
    dir = File.join(@dir, "cache")
    store = Lyn::Cache::FileStore.new(dir)
    store.put("kept", "x" * 500)
    200.times { |i| store.increment("client-#{i}", 1, ttl: 0.01) }
    sleep 0.05
    store.instance_variable_set(:@prune_at, 0) # a minute later
    store.put("live", 1, ttl: 60)
    assert_equal 2, Dir.glob(File.join(dir, "*.cache")).length
    assert_equal "x" * 500, store.get("kept")
    assert_equal 1, store.get("live")
  end

  def test_h47_a_job_is_taken_by_one_worker_only
    dir = File.join(@dir, "queue")
    web = Lyn::Queue::Manager.new(storage_dir: dir)
    40.times { |i| web.dispatch("j", { "i" => i }) }
    ran = File.join(@dir, "ran")
    in_processes(4) do
      worker = Lyn::Queue::Manager.new(storage_dir: dir)
      worker.define("j") { |p, _| sleep 0.001; File.open(ran, "a") { |f| f.puts(p["i"]) } }
      worker.work_all
    end
    assert_equal (0...40).to_a, File.readlines(ran).map(&:to_i).sort
  end

  def test_h47_a_running_worker_sees_jobs_dispatched_later
    dir = File.join(@dir, "queue")
    web = Lyn::Queue::Manager.new(storage_dir: dir)
    worker = Lyn::Queue::Manager.new(storage_dir: dir)
    worker.define("j") { |_p, _| "done" }
    assert_nil worker.work_next
    web.dispatch("j")
    assert_equal "completed", worker.work_next&.fetch("status")
  end

  def test_h47_a_transaction_does_not_take_in_other_threads_writes
    Lyn::Db.connect(File.join(@dir, "tx.sqlite3"), driver: :sqlite_cli)
    db = Lyn::Db.connection
    db.execute("CREATE TABLE t (a TEXT);")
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
    db.execute("INSERT INTO t VALUES ('another request')")
    assert_equal 1, db.query("SELECT a FROM t").length, "reads work while another thread is in a transaction"
    go_on << true
    thread.join
    assert_equal [{ "a" => "another request" }], db.query("SELECT a FROM t")
  end

  def test_h47_rate_limits_and_service_nonces_hold_across_processes_with_a_shared_store
    Lyn::Cache.use(Lyn::Cache::FileStore.new(File.join(@dir, "shared")))
    codes = Array.new(2) { make_app }.flat_map { |app| Array.new(2) { rpc(app, '{"fn":"limited","args":[]}').status } }
    assert_equal [200, 200, 429, 429], codes, "two apps stand for two processes"

    sig = Lyn::Service.sign("{}", "mesh-secret")
    assert Lyn::Service.verify_signature("{}", sig, "mesh-secret")
    Lyn::Service.reset! # what another process starts with
    refute Lyn::Service.verify_signature("{}", sig, "mesh-secret"), "a captured call works once, not once per process"
  end

  # --- H-48: what reaches the browser ---------------------------------------------------------------------------------------

  def test_h48_helpers_only_the_server_uses_are_not_shipped
    html = make_app.handle(req("GET", "/")).body_string
    refute_includes html, "sk_live_never_ship_this"
    assert_includes html, "__pe.fn.label_of = "
    assert_includes html, "__pe.fn.suffix = ", "called by a helper that is shipped"
  end

  # --- H-49: RPC --------------------------------------------------------------------------------------------------------------

  def test_h49_malformed_calls_are_refused_and_run_nothing
    app = make_app
    ['{"batch":[5]}', '{"batch":[null]}', '{"batch":["ping"]}', '{"batch":[{"fn":"ping","args":"abc"}]}', '{"fn":["ping"]}',
     '{"fn":"ping","args":[1e999]}', "{\"fn\":\"ping\",\"args\":[\"\xFF\"]}"].each do |body|
      assert_equal 400, rpc(app, body).status, body.inspect
    end
    assert_empty @errors
    assert_equal 400, rpc(app, '{"batch":[{"fn":"limited"},{"fn":"limited"},7]}').status
    assert_equal 200, rpc(app, '{"fn":"limited"}').status, "the bad batch ran nothing and used up no limit"
    assert_operator rpc(app, JSON.generate("fn" => "x" * 100_000)).body_string.length, :<, 1_000
  end

  # --- H-52: packaging and CI -----------------------------------------------------------------------------------------------

  def test_h52_the_gem_holds_no_dotfiles
    root = File.expand_path("..", __dir__)
    copy = File.join(@dir, "gem")
    FileUtils.mkdir_p(copy)
    %w[exe lib docs].each { |d| FileUtils.cp_r(File.join(root, d), copy) }
    %w[lyn-ruby.gemspec README.md LICENSE].each { |f| FileUtils.cp(File.join(root, f), copy) }
    File.write(File.join(copy, "lib", ".env"), "SECRET=1")
    File.write(File.join(copy, "docs", "._admin.md"), "x")
    code = 'puts Gem::Specification.load("lyn-ruby.gemspec").files'
    files = Open3.capture2(Gem.ruby, "-e", code, chdir: copy).first.lines(chomp: true)
    assert_includes files, "lib/lyn_ruby.rb"
    assert_empty files.select { |f| File.basename(f).start_with?(".") }
  end

  def test_h52_workflow_actions_are_pinned
    Dir[File.expand_path("../.github/workflows/*.yml", __dir__)].each do |file|
      text = File.read(file)
      text.scan(/uses:\s*(\S+)/).flatten.each { |use| assert_match(/@\h{40}\z/, use) }
      assert_equal text.scan("actions/checkout@").length, text.scan("persist-credentials: false").length
      assert_match(/^permissions:\n  contents: read$/, text)
    end
  end

  def test_h52_annotations_cannot_add_workflow_commands
    File.write(File.join(@dir, "ui/pages/a\n::stop-commands::x.lynr"), "def Broken\n  <p>\nend\n")
    out, = capture_io { Lyn::Cli.run(["check", @dir, "--format", "github"]) }
    assert_match(/^::error file=/, out)
    refute_match(/^::stop-commands/, out, "a file name in a pull request became a workflow command")
  end

  # --- H-53: sessions -------------------------------------------------------------------------------------------------------

  def test_h53_a_login_does_not_stay_on_the_server_thread
    app = make_app
    app.use(lambda do |r, nxt|
      Lyn::Auth.login({ "id" => 1, "name" => "alice" }) if r.header("cookie") == "s=alice"
      nxt.call(r)
    end)
    assert_includes app.handle(req("GET", "/who", { "Cookie" => "s=alice" })).body_string, "alice"
    assert_includes app.handle(req("GET", "/who")).body_string, "nobody", "the next visitor on this thread"
  end

  def test_h53_a_login_in_a_rails_controller_does_not_stay_on_the_thread
    controller = Class.new { include Lyn::Rails::ControllerConcern }.new
    controller.send(:_with_lyn_request_context) { Lyn::Auth.login({ "id" => 1 }) }
    assert_nil Lyn::Auth.current_user
  end

  def test_h53_changing_the_password_ends_console_sessions
    users_db!
    app = make_app
    app.admin(ability: "admin", require_login: true)
    _, cookie = login(app, "ada@x.io", "pw")
    assert_equal 200, admin(app, "GET", "/api/schema", cookie: cookie).status
    Lyn::Db.table("users").where("id", 1).update("password_hash" => Lyn::Auth.hash_password("new", iterations: 10_000))
    assert_equal 401, admin(app, "GET", "/api/schema", cookie: cookie).status

    Lyn::Db.reset!
    ENV["LYN_ADMIN_PASSWORD"] = "first-password"
    app = make_app
    app.admin
    _, cookie = login(app, "admin", "first-password")
    assert_equal 200, admin(app, "GET", "/api/schema", cookie: cookie).status
    ENV["LYN_ADMIN_PASSWORD"] = "second-password"
    assert_equal 401, admin(app, "GET", "/api/schema", cookie: cookie).status
  end

  def test_h40_studio_hides_passwords_in_urls
    ENV["LYN_QUEUE_URL"] = "redis://:hunter2@cache.internal:6379/0"
    app = make_app { |c| c.studio = true }
    body = app.handle(req("GET", "/_lyn/studio/api/overview", { "Host" => "localhost" }, ip: "127.0.0.1")).body_string
    assert_includes body, "cache.internal"
    refute_includes body, "hunter2"
  end

  # --- Leads from the other ports --------------------------------------------------------------------------------------------

  COUNTER = "def Index\n  n = state(1)\n  <main><button onClick={-> { n += 1 }}>+</button><b>{%s}</b></main>\nend\n"

  def page(source, file = "index")
    File.write(File.join(@dir, "ui/pages/#{file}.lynr"), source)
  end

  def test_h48_guarded_functions_are_not_compiled_into_the_browser
    source = ->(guard) { "#{guard}\ndef secret_price(n)\n  n * 7331\nend\n\n#{format(COUNTER, 'secret_price(n)')}" }
    ["rate_limit max: 5, per: 60", "auth", "permission \"a.b\""].each do |guard|
      page(source.call(guard)) # there is no call from outside that the guard could check
      assert_match(/never runs/, assert_raises(Lyn::CompileError, guard) { make_app }.message)
    end
    # Reactive markup that calls a guarded function can't get it in the browser: a compile error that says why
    ["admin", "permission \"a.b\", enforce: false"].each do |directive|
      page(source.call(directive))
      assert_match(/secret_price\(\) can't run in the browser \(it has a guard/, assert_raises(Lyn::CompileError) { make_app }.message)
    end
    page(source.call(""))
    assert_includes make_app.handle(req("GET", "/")).body_string, "7331)"
  end

  def test_h45_guards_that_would_be_ignored_are_errors
    call_it = "\ndef hit\n  1\nend\n\ndef Index\n  n = state(0)\n  <button onClick={-> { n = hit() }}>{n}</button>\nend\n"
    {
      "auth \"admin\"\nLIMIT = 1" => /directly above/,
      "auth \"admin\"\nauth" => /second auth/,
      "ADMIN = \"admin\"\nauth ADMIN" => /written out/,
      "auth \"member\", \"admin\"" => /written out/,
      "auth \"\"" => /written out/,
      "auth ability: \"admin\"" => /no options/,
      "ON = true\npermission \"a.b\", enforce: ON" => /enforce/,
      "permission \"a.b\", \"c.d\"" => /one key/,
      "permission \"a.b\", enforced: true" => /no option 'enforced'/,
      "MAX = 1\nrate_limit max: MAX, per: 60" => /plain numbers/,
      "rate_limit 1, 60" => /plain numbers/,
      "rate_limit limit: 1" => /no option 'limit'/,
      "rate_limit max: 1, per: 0" => /plain numbers/,
      "ROLE = \"boss\"\nadmin ability: ROLE" => /written out/,
      "admin abilty: \"boss\"" => /no option 'abilty'/
    }.each do |directive, message|
      page(directive + call_it)
      err = assert_raises(Lyn::CompileError, directive) { make_app }
      assert_match message, err.message
      out, = capture_io { assert_equal 1, Lyn::Cli.run(["check", @dir, "--format", "json"]) }
      assert_match message, JSON.parse(out)["errors"].first["message"], "lynr check says so too"
    end
    page("def Index\n  <p>x</p>\nend\n\nauth \"admin\"\n")
    assert_match(/directly above/, assert_raises(Lyn::CompileError) { make_app }.message, "at the end of the file")
    page("admin\ndef Index\n  <p>x</p>\nend\n")
    assert_match(/use auth/, assert_raises(Lyn::CompileError) { make_app }.message)
    page("rate_limit max: 1, per: 60\ndef Panel\n  <p>x</p>\nend\n\ndef Index\n  <Panel />\nend\n")
    assert_match(/not a page/, assert_raises(Lyn::CompileError) { make_app }.message)
  end

  def test_h45_documented_guards_still_compile
    page(<<~LYNR)
      # Comments, blank lines and any order are fine
      auth :admin

      route "/api/a", method: "POST"
      # why
      rate_limit max: 3, decay_seconds: 60
      permission "a.b", label: "A", group: "G", enforce: false
      permission "c.d"
      admin group: "Ops", type: Lyn::Admin::ACTION, ability: "x", hidden: true
      def a
        1
      end

      rate_limit max: 5, per: 60
      auth
      def Index
        <p>x</p>
      end
    LYNR
    fns = make_app.project.compiled_files.values.flat_map(&:functions)
    a = fns.find { |f| f.name == "a" }
    assert_equal ["admin", 3, 60, 2], [a.auth.ability, a.rate_limit.max, a.rate_limit.per, a.permissions.length]
  end

  def test_h45_auth_above_a_layout_or_a_panel_protects_it
    page("auth \"admin\"\ndef Layout(children:)\n  <div>{children}</div>\nend\n", "layout")
    page("def Index\n  <p>layout secret</p>\nend\n")
    user = nil
    app = make_app { |c| c.auth_resolver = ->(_r) { user } }
    res = app.handle(req("GET", "/"))
    assert_equal 401, res.status
    refute_includes res.body_string, "layout secret"
    user = { "id" => 1, "role" => "member" }
    assert_equal 403, app.handle(req("GET", "/")).status
    user = { "id" => 2, "role" => "admin" }
    assert_includes app.handle(req("GET", "/")).body_string, "layout secret"

    FileUtils.rm(File.join(@dir, "ui/pages/layout.lynr"))
    page("auth \"admin\"\ndef Panel\n  <p>panel secret</p>\nend\n\ndef Index\n  <main>hello<Panel /></main>\nend\n")
    app = make_app { |c| c.auth_resolver = ->(_r) { user } }
    assert_includes app.handle(req("GET", "/")).body_string, "panel secret"
    user = { "id" => 1, "role" => "member" }
    html = app.handle(req("GET", "/")).body_string
    assert_includes html, "hello"
    refute_includes html, "panel secret"
  end

  RailsHost = Struct.new(:request, :current_user) { include Lyn::Rails::ViewHelpers }

  def test_h45_auth_above_a_component_works_in_rails_views
    page("auth\ndef Panel\n  <p>panel secret</p>\nend\n\ndef Index\n  <p>x</p>\nend\n")
    Lyn.configure do |c|
      c.root = @dir
      c.sources = ["ui"]
      c.pages_dir = "ui/pages"
    end
    request = ->(env) { Struct.new(:env, :path).new({ "PATH_INFO" => "/" }.merge(env), "/") }
    warden = Struct.new(:user).new({ "id" => 1 })
    assert_includes RailsHost.new(request.call({}), { "id" => 1 }).lyn("Panel").to_s, "panel secret"
    refute_includes RailsHost.new(request.call({}), nil).lyn("Panel").to_s, "panel secret", "the next visitor on this thread"
    assert_includes RailsHost.new(request.call("warden" => warden), nil).lyn("Panel").to_s, "panel secret"
    assert_nil Lyn::Auth.current_user
  end

  def test_h45_a_permission_granted_during_a_request_is_not_for_everyone
    page("def Index\n  <p>{is_allowed(\"reports.view\") ? \"granted\" : \"refused\"}</p>\nend\n")
    app = make_app
    app.use(lambda do |r, nxt|
      Lyn::Permissions.grant(["reports.*"]) if r.header("cookie") == "s=ann"
      nxt.call(r)
    end)
    assert_includes app.handle(req("GET", "/", { "Cookie" => "s=ann" })).body_string, "granted"
    assert_includes app.handle(req("GET", "/")).body_string, "refused", "the next visitor on this thread"
    Lyn::Permissions.grant(["reports.*"])
    assert_includes Thread.new { app.handle(req("GET", "/")).body_string }.value, "refused", "a visitor on another thread"
  ensure
    Lyn::Permissions.grant(nil)
  end

  def test_h45_a_guard_that_can_never_run_is_an_error
    uses = {
      "a page that renders it" => "def Index\n  <p>{all_users()}</p>\nend\n",
      "a function the browser calls" => "def wrap\n  all_users()\nend\n\ndef Index\n  n = state(0)\n  <b onClick={-> { n = wrap() }}>{n}</b>\nend\n"
    }
    uses.each do |caller, code|
      ["auth \"admin\"", "permission \"a.b\"", "rate_limit max: 1, per: 60"].each do |guard|
        page("#{guard}\ndef all_users\n  \"secret\"\nend\n\n#{code}")
        err = assert_raises(Lyn::CompileError, "#{guard}, #{caller}") { make_app }
        assert_match(/above all_users never runs/, err.message)
      end
    end
    page("permission \"a.b\", enforce: false\ndef all_users\n  1\nend\n\n#{uses.values.first}")
    make_app # only declares the permission
  end

  def test_h45_the_global_rpc_guard_covers_console_calls
    page("admin\ndef only_admin\n  1\nend\n\nadmin\ndef both\n  1\nend\n\ndef Index\n  n = state(0)\n  <b onClick={-> { n = both() }}>{n}</b>\nend\n")
    seen = []
    app = make_app do |c|
      c.rpc_guard = lambda do |fn, args, _req, user|
        seen << [fn, args, user && user["id"]]
        false
      end
      c.auth_resolver = ->(_r) { { "id" => 7, "role" => "admin" } }
    end
    app.admin(ability: "admin")
    assert_equal 403, admin(app, "POST", "/api/invoke", { "id" => "rpc:both", "args" => { "x" => 1 } }).status
    assert_equal 403, admin(app, "POST", "/api/invoke", { "id" => "admin_rpc:only_admin" }).status
    assert_equal [["both", { "x" => 1 }, 7], ["only_admin", {}, 7]], seen
  end

  def test_h45_a_login_at_startup_does_not_sign_in_every_visitor
    page("def Index\n  <p>{Auth.current_user ? \"signed in\" : \"visitor\"} {is_allowed(\"a.b\") ? \"granted\" : \"refused\"}</p>\nend\n")
    app = make_app
    ENV["LYN_ENV"] = "production"
    Lyn::Auth.login({ "id" => 1 }) # as a line in bootstrap.rb would, on the thread that then serves requests
    Lyn::Permissions.grant(["*"])
    html = app.handle(req("GET", "/")).body_string
    assert_includes html, "visitor"
    assert_includes html, "refused"
    scoped = Lyn::Auth.with_user({ "id" => 2 }) { app.handle(req("GET", "/")).body_string }
    assert_includes scoped, "signed in", "a Rack middleware before Lyn can still say who it is"
  ensure
    Lyn::Auth.logout
    Lyn::Permissions.grant(nil)
  end

  # Every guard on every kind of target it can stand on: a visitor it should refuse never sees the secret
  def test_h45_every_guard_refuses_on_every_target
    button = "\n\ndef Index\n  n = state(0)\n  <b onClick={-> { n = hit() }}>{n}</b>\nend\n"
    fn = "def hit\n  \"s3cret\"\nend"
    get = ->(path) { ->(app) { app.handle(req("GET", path, { "Accept" => "text/html" })) } }
    console = lambda do |id|
      lambda do |app|
        app.admin(guard: ->(_r) { true })
        admin(app, "POST", "/api/invoke", { "id" => id })
      end
    end
    targets = {
      "page" => [{ "index" => "%s\ndef Index\n  <p>s3cret</p>\nend\n" }, get.call("/")],
      "component with a route" => [{ "x" => "route \"/r\"\n%s\ndef Other\n  <p>s3cret</p>\nend\n" }, get.call("/r")],
      "layout" => [{ "layout" => "%s\ndef Layout(children:)\n  <i>{children}</i>\nend\n",
                     "index" => "def Index\n  <p>s3cret</p>\nend\n" }, get.call("/")],
      "component in a page" => [{ "index" => "%s\ndef Panel\n  <p>s3cret</p>\nend\n\ndef Index\n  <b><Panel /></b>\nend\n" }, get.call("/")],
      "not found page" => [{ "not_found" => "%s\ndef NotFound\n  <p>s3cret</p>\nend\n" }, get.call("/nope")],
      "endpoint" => [{ "x" => "route \"/e\"\n%s\n#{fn}\n" }, get.call("/e")],
      "server function" => [{ "index" => "%s\n#{fn}#{button}" }, ->(app) { rpc(app, '{"fn":"hit"}') }],
      "batch item" => [{ "index" => "%s\n#{fn}#{button}" }, ->(app) { rpc(app, '{"batch":[{"fn":"hit"}]}') }],
      "admin function" => [{ "x" => "admin\n%s\n#{fn}\n" }, console.call("admin_rpc:hit")],
      "server function in the console" => [{ "index" => "admin\n%s\n#{fn}#{button}" }, console.call("rpc:hit")],
      "endpoint in the console" => [{ "x" => "admin\nroute \"/e\"\n%s\n#{fn}\n" }, console.call("endpoint:GET:/e")]
    }
    visitor = nil
    member = { "id" => 1, "role" => "member" }
    targets.each do |target, (files, call)|
      FileUtils.rm(Dir.glob(File.join(@dir, "ui/**/*.lynr")))
      [["auth", [nil]], ["auth \"boss\"", [nil, member]], ["permission \"a.b\"", [nil, member]], ["rate_limit max: 1, per: 60", [member]]].each do |guard, refused|
        files.each { |name, code| page(format(code, guard), name) }
        if guard.start_with?("rate_limit") && ["layout", "component in a page", "not found page"].include?(target)
          assert_raises(Lyn::CompileError, target) { make_app }
          next
        end
        app = make_app { |c| c.auth_resolver = ->(_r) { visitor } }
        refused.each do |who|
          visitor = who
          assert_includes call.call(app).body_string, "s3cret" if guard.start_with?("rate_limit") # the first call is fine
          refute_includes call.call(app).body_string, "s3cret", "#{guard} on #{target}, #{who ? 'member' : 'signed out'}"
        end
        visitor = { "id" => 2, "role" => "boss", "permissions" => ["a.b"] }
        assert_includes call.call(app).body_string, "s3cret", "#{guard} on #{target} lets the right one in" unless guard.start_with?("rate_limit")
      end
    end
  end

  # These held before too: the tests keep it so
  def test_h45_console_calls_run_the_functions_own_guards
    page(<<~LYNR)
      admin
      auth "boss"
      def needs_ability
        1
      end

      admin
      permission "p.q"
      def needs_permission
        1
      end

      admin
      rate_limit max: 1, per: 60
      def limited_fn
        1
      end

      def Index
        <p>x</p>
      end
    LYNR
    app = make_app { |c| c.auth_resolver = ->(_r) { { "id" => 2, "role" => "member", "permissions" => ["console.in"] } } }
    call = ->(fn) { admin(app, "POST", "/api/invoke", { "id" => "admin_rpc:#{fn}" }).status }
    app.admin(ability: "console.in")
    assert_equal [403, 403, 200, 429], %w[needs_ability needs_permission limited_fn limited_fn].map(&call)
    app.admin(guard: ->(_r) { true })
    assert_equal [403, 403, 429], %w[needs_ability needs_permission limited_fn].map(&call)
  end

  def test_h53_console_sessions_follow_the_account
    users_db!
    app = make_app
    app.admin(ability: "admin", require_login: true)
    _, cookie = login(app, "ada@x.io", "pw")
    schema = -> { admin(app, "GET", "/api/schema", cookie: cookie).status }
    assert_equal 200, schema.call
    Lyn::Db.connection.execute("UPDATE users SET role = 'member' WHERE id = 1")
    assert_equal 403, schema.call
    Lyn::Db.connection.execute("DELETE FROM users WHERE id = 1")
    assert_equal 401, schema.call
  end

  def test_h38_one_recipient_field_is_one_recipient
    Lyn::Mail.use(Lyn::Mail::ArrayDriver.new)
    ["a@x.io, b@y.io", "a@x.io;b@y.io", "a@x.io b@y.io", "<a@x.io>,b@y.io"].each do |to|
      assert_raises(ArgumentError, to) { Lyn::Mail.deliver(to: to, subject: "s", text: "t") }
    end
  ensure
    Lyn::Mail.reset!
  end

  # <object data> is a URL attribute, and a form in html={...} content whose controls are named like DOM properties
  # doesn't stop the islands of the page. (Pages are always loaded whole here, so nothing is swapped in.)
  def test_browser_runtime_html_content_leaves_islands_alone
    assert_equal ' data="about:blank"', Lyn::Runtime::RawHtml.attr("data", "java\tscript:alert(1)")
    assert_equal ' data="/files/a.pdf"', Lyn::Runtime::RawHtml.attr("data", "/files/a.pdf")
    skip "node not installed" unless system("node", "-v", out: File::NULL, err: File::NULL)

    File.write(File.join(@dir, "ui/pages/counter.lynr"), <<~'LYNR')
      def Counter
        n = state(0)
        bio = "<form data-pe-id=\"x\" data-pe-comp=\"y\"><input name=\"getAttribute\"><i data-pe-e=\"9\"></i><!--c--></form>" +
              "<form data-pe-e=\"8\"><input name=\"closest\"></form>"
        return (<div><section html={bio}></section><button onClick={-> { n += 1 }}>{n}</button></div>)
      end
    LYNR
    res = make_app.handle(req("GET", "/counter"))
    assert_equal 200, res.status
    pages = File.join(@dir, "pages.json")
    File.write(pages, JSON.generate("/counter" => { status: 200, headers: res.headers, body: Array(res.body).join }))
    out, = Timeout.timeout(30) do
      Open3.capture2e("node", File.join(__dir__, "js/runtime_hardening.js"), "forms", pages, File.join(__dir__, "../runtime/dist"))
    end
    assert_equal "ok", out.strip
  end

  private

  def in_processes(count)
    pids = Array.new(count) do
      fork do
        yield
        exit!(0)
      end
    end
    pids.each { |pid| Process.wait(pid) }
  end

  def silence_constant(mod, name, value)
    old = mod.const_get(name)
    mod.send(:remove_const, name)
    mod.const_set(name, value)
    yield
  ensure
    mod.send(:remove_const, name)
    mod.const_set(name, old)
  end
end
