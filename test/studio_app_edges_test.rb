# frozen_string_literal: true

require_relative "support/parity_app"
require_relative "../lib/lyn/split"
require_relative "../lib/lyn/remote_demo_child"

# What the Studio shows of an app, and the paths of the app's own server that are rarely taken: every kind of
# parameter, middleware and service, accounts that are objects, a stream of live events, a server that can't take more
class StudioAppEdgesTest < Minitest::Test
  include ParityApp

  RPC = <<~LYNR
    auth
    rate_limit max: 5, per: 60
    def every(a, s = "x", i = 1, f = -1.5, t = true, l = [], h = {}, n = nil, *rest, k:, o: 2, **more)
      { "ok" => true }
    end

    def typed(id = Integer, share = Float, name = String)
      { "id" => id, "share" => share, "name" => name }
    end

    def Index
      n = state(0)
      <button onClick={-> { every(1, k: 2); typed(1, 2.5, "x"); n += 1 }}>{n}</button>
    end
  LYNR

  def test_every_kind_of_parameter_in_the_list_of_server_functions
    app = make_app({ "ui/pages/index.lynr" => RPC })
    status, routes = studio(app, "routes")
    assert_equal 200, status
    functions = routes["serverFunctions"].to_h { |f| [f["function"], f] }
    every = functions.fetch("every")
    assert_equal({ "a" => "Object", "s" => "String", "i" => "Integer", "f" => "Float", "t" => "Boolean", "l" => "Array", "h" => "Hash", "n" => "Object",
                   "rest" => "Object", "k" => "Object", "o" => "Integer", "more" => "Object" }, every["params"].to_h { |p| p.values_at("name", "type") })
    assert_equal %w[a k], every["params"].reject { |p| p["optional"] }.map { |p| p["name"] }
    assert_equal 'every(a, s = "x", i = 1, f = -1.5, t = true, l = [], h = {}, n = nil, *rest, k:, o: 2, **more)', every["signature"]
    assert_equal ["auth", "rate_limit max: 5, per: 60"], every["attributes"]
    assert_equal %w[Integer Float String], functions.fetch("typed")["params"].map { |p| p["type"] }
    assert_equal ["Index"], every["callers"]
  end

  # The types that a default names are checked, in a form as in JSON
  def test_typed_parameters_of_an_endpoint
    app = make_app({ "ui/api/typed.lynr" => "route \"/api/typed\", method: \"POST\"\ndef typed(id = Integer, share = Float, on = false, name = String)\n  { \"got\" => [id, share, on, name] }\nend\n" })
    post = lambda do |body, type = "application/json"|
      res = app.handle(request("POST", "/api/typed", headers: { "Content-Type" => type, "X-Lyn-Rpc" => "1" }, body: body))
      [res.status, parse(res)]
    end
    assert_equal [200, { "got" => [7, 2.5, true, "zoë"] }], post.(JSON.generate(id: 7, share: 2.5, on: true, name: "zoë"))
    assert_equal [200, { "got" => [7, 2.0, true, "a b"] }], post.("id=7&share=2&on=yes&name=a+b", "application/x-www-form-urlencoded")
    { id: "seven", share: "1e9999x", name: 5 }.each do |field, wrong|
      status, body = post.(JSON.generate({ id: 1, share: 1.0, on: false, name: "x" }.merge(field => wrong)))
      assert_equal [400, true], [status, body["error"].include?("Invalid parameter '#{field}'")], body.inspect
    end
    status, body = post.(JSON.generate(id: 1, share: 1.0))
    assert_equal [400, "Missing parameter 'name'"], [status, body["error"]]
  end

  class Stamp
    def self.call(req, next_fn) = next_fn.call(req).tap { |res| res.headers["x-class"] = "1" }
  end

  class Counter
    def call(req, next_fn) = next_fn.call(req).tap { |res| res.headers["x-object"] = "1" }
  end

  def test_the_middleware_of_an_app_by_name
    app = make_app({ "app/boot.rb" => "Lyn::Middleware.define(:audit) { |req, next_fn| next_fn.call(req) }\n",
                     "ui/api/ping.lynr" => "route \"/api/ping\"\ndef ping\n  { \"pong\" => true }\nend\n" },
                   { "bootstrap" => "app/boot.rb", "middleware" => ["audit"] })
    app.use(Stamp).use(Counter.new).use { |req, next_fn| next_fn.call(req) }
    names = studio(app, "middlewares")[1]["global"].map { |m| m.is_a?(Hash) ? m["name"] : m }
    assert_equal ["audit (lyn.json)", "StudioAppEdgesTest::Stamp", "StudioAppEdgesTest::Counter"], names.first(3)
    assert_match(/\Aapp\.use block \(.*studio_app_edges_test\.rb:\d+\)\z/, names[3])
    # HEAD is the GET without its body, with everything around it
    get = app.handle(request("GET", "/api/ping"))
    head = app.handle(request("HEAD", "/api/ping"))
    assert_equal [200, "", "1", "1"], [head.status, head.body_string, *head.headers.values_at("x-class", "x-object")]
    assert_equal get.headers["content-type"], head.headers["content-type"]
  end

  def test_the_services_of_a_split_app
    page = "service \"billing\"\ndef pay(id)\n  { \"id\" => id }\nend\n\ndef Index\n  <button onClick={-> { pay(1) }}>Pay</button>\nend\n"
    app = make_app({ "ui/pages/index.lynr" => page })
    # Every view of the functions names it (each of them failed for an app with a service)
    assert_equal [["pay", ["service \"billing\""]]], studio(app, "routes")[1]["serverFunctions"].map { |f| f.values_at("function", "attributes") }
    assert_includes JSON.generate(studio(app, "middlewares")[1]["routes"]), "service \\\"billing\\\""
    assert_equal 200, studio(app, "overview").first
    assert_equal({ "self" => "app", "services" => [] }, studio(app, "services")[1])
    Lyn::Service.register("billing", ["http://10.0.0.1:1", "http://10.0.0.2:1"], secret: "do-not-show", timeout: 3)
    status, body = studio(app, "services")
    assert_equal 200, status
    assert_equal ["billing", %w[http://10.0.0.1:1 http://10.0.0.2:1], 2, 1, true, ["pay"]],
                 body["services"].first.values_at("name", "urls", "replicas", "retries", "signed", "prefixes")
    refute_includes JSON.generate(body), "do-not-show"
  ensure
    Lyn::Service.reset!
  end

  # --- Accounts as objects --------------------------------------------------------------------------------------------

  Member = Struct.new(:id, :email, :role) do
    def self.find_by(id:) = id.to_i == 2 ? new(2, "bob@example.com", "member") : nil
  end

  def test_the_console_with_an_app_whose_users_are_objects
    app = make_app({}, {}, admin: { ability: "admin" })
    app.project.config.auth_resolver = ->(_req) { Member.new(1, "maya@example.com", "admin") }
    res = admin(app, "GET", "/api/schema")
    assert_equal 200, res.status, res.body_string
    user = parse(res)["user"]
    assert_equal ["1", "maya@example.com", "admin"], user.values_at("id", "email", "role").map(&:to_s)
    app.project.config.auth_resolver = ->(_req) { Member.new(2, "bob@example.com", "member") }
    assert_equal 403, admin(app, "GET", "/api/schema").status
  end

  def test_a_broken_session_or_sign_in_as_cookie_is_nobody
    users_table!
    app = make_app
    cookie = Lyn::Auth.impersonation_cookie(Lyn::Auth.impersonatable_accounts.last)[/\A[^;]+/]
    who = lambda do |value|
      studio(app, "impersonation", headers: { "Cookie" => value })[1]["isImpersonating"]
    end
    assert who.(cookie), "the cookie as it was made"
    name, token = cookie.split("=", 2)
    [name, "#{name}=", "#{name}=x", "#{name}=#{token}x", "#{name}=#{token.tr('a-m', 'n-z')}", "#{name}=#{token.split('.').first}."].each do |broken|
      refute who.(broken), broken
    end
    # The account is gone: nobody is signed in as it
    Lyn::Db.table("users").where("email", "bob@example.com").delete
    refute who.(cookie)
  end

  # The list of accounts is for picking one: it has none of the secrets that the users table keeps, and an id that
  # JavaScript would round still finds its account
  def test_the_accounts_studio_lists
    Lyn::Db.connect(File.join(@dir, "u.sqlite"))
    Lyn::Db.connection.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, role TEXT, password_hash TEXT, totp_secret TEXT, remember_token TEXT)")
    [[1, "Maya"], [9_007_199_254_740_993, "Zoë </script>"], [9_007_199_254_740_992, "Near"]].each do |id, name|
      Lyn::Db.table("users").insert("id" => id, "name" => name, "email" => "#{id}@example.com", "role" => "member", "password_hash" => "HASH", "totp_secret" => "SEED", "remember_token" => "TOKEN")
    end
    app = make_app
    status, body = studio(app, "impersonation")
    assert_equal [200, [1, "9007199254740992", "9007199254740993"]], [status, body["accounts"].map { |a| a["id"] }]
    res = app.handle(request("POST", "/_lyn/studio/api/impersonation/start", headers: { "X-Lyn-Studio" => "1", "Content-Type" => "application/json" }, body: JSON.generate(id: "9007199254740993")))
    assert_equal [200, "Zoë </script>"], [res.status, parse(res)["currentUser"]["name"]]
    seen = [body, parse(res), studio(app, "impersonation", headers: { "Cookie" => cookie_of(res) })[1]]
    refute_match(/HASH|SEED|TOKEN/, JSON.generate(seen))
    assert_equal ["Zoë </script>", true], seen.last.then { |b| [b["currentUser"]["name"], b["isImpersonating"]] }
  end

  # --- Jobs --------------------------------------------------------------------------------------------------------------

  def test_who_may_follow_a_job
    Lyn::Queue.use_directory(File.join(@dir, "queue"))
    Lyn::Queue.define("export") { |_payload, job| [job.extend_lease, Lyn::Queue.manager.extend_lease("nothing")] }
    id = Lyn::Queue.dispatch("export", {}, owner: 7)
    guard = Lyn::Queue.job_guard
    assert guard.call({ "id" => 7 }, "job:#{id}")
    assert guard.call({ id: "7" }, "job:#{id}")
    assert guard.call(Member.new(7, "a", "b"), "job:#{id}")
    [[nil, "job:#{id}"], [{ "id" => 7 }, "job:"], [{ "id" => 8 }, "job:#{id}"], [{}, "job:#{id}"], [Object.new, "job:#{id}"], [{ "id" => 7 }, "job:other"]].each do |user, channel|
      refute guard.call(user, channel), [user, channel].inspect
    end
    assert Lyn::Queue.job_guard("email").call(Member.new(1, "7", "b"), "job:#{id}")
    ran = Lyn::Queue.work_next
    assert_equal ["completed", [true, false]], [ran["status"], ran["result"]], "a running job keeps its lease, another has none"
    refute Lyn::Queue.manager.extend_lease(id), "it is over"
  end

  # --- The server ----------------------------------------------------------------------------------------------------------

  # Events of other processes reach an open stream through the shared table
  def test_a_live_stream_with_the_database
    Lyn::Db.connect(File.join(@dir, "live.sqlite"))
    Lyn::Live.use_database
    Lyn::Live.channel("news")
    app = make_app
    res = app.handle(request("GET", "/_lyn/live?channels=news,closed&stream=1"))
    assert_equal [200, true], [res.status, res.headers["content-type"].start_with?("text/event-stream")]
    parts = Thread::Queue.new
    reader = Thread.new { res.body.each { |part| parts << part } }
    first = parts.pop(timeout: 5)
    Lyn::Live.notify("closed", { "text" => "secret" })
    Lyn::Live.notify("news", { "text" => "zoë </script>" })
    got = +first.to_s
    got << parts.pop(timeout: 5).to_s until got.include?("data:") && got.include?("news")
    event = JSON.parse(got[/^data: (\{.*"news".*\})$/, 1])
    assert_equal({ "text" => "zoë </script>" }, event["payload"] || event["data"])
    refute_includes got, "secret"
  ensure
    reader&.kill
    reader&.join
    res.body.close if res && res.body.respond_to?(:close)
    Lyn::Http::App.sse_streams = 0
    Lyn::Live.reset!
  end

  def test_more_connections_than_the_server_takes
    server = Lyn::Http::DevServer.new(make_app)
    server.instance_variable_set(:@connections, Lyn::Http::DevServer::MAX_CONNECTIONS)
    client, sock = UNIXSocket.pair
    server.send(:accept_client, sock)
    assert_match(%r{\AHTTP/1\.1 503 }, client.read)
    client, sock = UNIXSocket.pair
    server.send(:accept_client, sock)
    client.write("POST / HTTP/1.1\r\nContent-Length: 4000000\r\n\r\n#{"x" * 4_000_000}") # (closed at once, this would fail)
    client.close_write
    assert_match(%r{\AHTTP/1\.1 503 }, client.read, "also to somebody who is still sending")
    server.instance_variable_set(:@connections, 0)
    client, sock = UNIXSocket.pair
    client.write("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
    server.send(:accept_client, sock).join
    assert_match(%r{\AHTTP/1\.1 200 }, client.read)
    assert_equal 0, server.instance_variable_get(:@connections), "its place is free again"
  end

  def exchange(server, text, close: false)
    client, sock = UNIXSocket.pair
    client.write(text)
    client.close_write if close
    server.send(:serve_client, sock)
    client.read
  ensure
    client&.close
  end

  def test_headers_that_come_twice_and_heads_that_stop_halfway
    app = make_app({ "ui/api/seen.lynr" => "route \"/api/seen\"\ndef seen(req)\n  { \"cookie\" => req.header(\"cookie\"), \"accept\" => req.header(\"accept\"), \"for\" => req.header(\"x-forwarded-for\") }\nend\n" })
    server = Lyn::Http::DevServer.new(app)
    answer = exchange(server, "GET /api/seen HTTP/1.1\r\nHost: 127.0.0.1\r\nCookie: a=1\r\nAccept: text/html\r\nCookie: b=2\r\nAccept: */*\r\nX_Forwarded_For: 1.2.3.4\r\nConnection: close\r\n\r\n")
    assert_equal({ "cookie" => "a=1; b=2", "accept" => "text/html, */*", "for" => nil }, JSON.parse(answer.split("\r\n\r\n", 2).last))
    ["Host: 127.0.0.1\r\nHost: evil.test", "Host: 127.0.0.1\r\nContent-Length: 0\r\nContent-Length: 5", "Host : 127.0.0.1", "Host: 127.0.0.1\r\nX: a\0b"].each do |headers|
      assert_match(%r{\AHTTP/1\.1 400 }, exchange(server, "GET / HTTP/1.1\r\n#{headers}\r\n\r\n"), headers)
    end
    assert_match(%r{\AHTTP/1\.1 400 }, exchange(server, "GET / HTTP/1.1\r\nHost: 127", close: true))
    assert_equal "", exchange(server, "", close: true), "nobody asked anything"
  end

  # The page listens for changes; the stream says when a file is saved, and ends when the page is closed
  def test_the_hot_reload_stream
    app = make_app
    server = Lyn::Http::DevServer.new(app, hmr_interval: 0.02)
    server.instance_variable_set(:@running, true)
    client, sock = UNIXSocket.pair
    client.write("GET /_lyn/hmr?stream=1 HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\n\r\n")
    serving = Thread.new { server.send(:serve_client, sock) }
    seen = +""
    wait_for = ->(pattern) { Timeout.timeout(10) { seen << client.readpartial(4096) until seen.match?(pattern) } }
    wait_for.(/^data: .*\n\n/)
    assert_match(%r{\AHTTP/1\.1 200 OK\r\ncontent-type: text/event-stream}, seen)
    wait_for.(/^: keepalive$/)
    seen.clear
    write("ui/pages/about.lynr", "def About\n  <p>new</p>\nend\n")
    wait_for.(/^data: \{.*"code"/)
    client.close
    assert serving.join(5), "the stream has ended with the page"
    assert_empty server.instance_variable_get(:@sse_sockets)
  end

  def test_an_answer_that_fails_while_it_is_sent
    app = make_app
    server = Lyn::Http::DevServer.new(app)
    app.define_singleton_method(:call) { |_env| raise SystemStackError, "deep\r\ninjected" }
    client, sock = UNIXSocket.pair
    client.write("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
    _out, err = capture_io { server.send(:serve_client, sock) }
    answer = client.read
    assert_match(%r{\AHTTP/1\.1 500 }, answer)
    refute_includes answer, "deep", "what went wrong is for the terminal"
    assert_includes err, "SystemStackError"
    refute_includes err, "deep\r\ninjected"
  end

  def test_ports_and_addresses_nobody_can_listen_on
    app = make_app
    real = TCPServer.method(:new)
    { Errno::EACCES => "Not allowed to listen on port 80", Errno::EADDRNOTAVAIL => "Can't listen on 127.0.0.1:80", Errno::EADDRINUSE => "(--port=81" }.each do |error, message|
      TCPServer.define_singleton_method(:new) { |*_| raise error }
      raised = assert_raises(Lyn::Http::DevServer::CannotListen) { Lyn::Http::DevServer.new(app, port: 80).start }
      assert_includes raised.message, message
    end
  ensure
    TCPServer.define_singleton_method(:new, real)
  end

  # --- The other processes ----------------------------------------------------------------------------------------------

  def test_the_process_of_a_demo_writes_one_line
    write("demo/lyn.json", JSON.generate("sources" => ["ui"], "pages" => "ui/pages"))
    write("demo/ui/pages/demo.lynr", "def Demo\n  n = state(0)\n  <button onClick={-> { n += 1 }}>{n}</button>\nend\n")
    out = Tempfile.new("answer")
    path = out.path # (it becomes the standard error)
    # (as a program of its own: what the demo prints goes to $stdout, which main has turned to the standard error)
    answered = Lyn::RemoteDemoChild.main(File.join(@dir, "demo"), out)
    assert_equal 0, answered
    lines = File.readlines(path)
    assert_equal 1, lines.length
    html = JSON.parse(lines.first)["html"]
    assert_includes html, "<button"
    refute_match(/<script[^>]+src=/, html, "the runtime is in the page")
    assert_includes html, "<script data-lyn-runtime>"
  ensure
    FileUtils.rm_f(path) if path
  end

  def test_services_that_do_not_start_or_stop
    make_app({ "app/boot.rb" => "sleep if ENV['LYN_SPLIT_ROLE'] == 'slow'\ntrap('TERM') { } if ENV['LYN_SPLIT_ROLE'] == 'stubborn'\n" }, { "bootstrap" => "app/boot.rb" })
    slow = Lyn::Split.new(@dir, ["slow"], port: free_port)
    error = assert_raises(Lyn::Split::Error) { slow.start(wait: 0.3) }
    assert_match(/\AThe slow service doesn't answer on port \d+\z/, error.message)
    assert_nil slow.nodes.first.pid, "it doesn't stay behind"

    # One that ends by itself is started again, on the same port
    split = Lyn::Split.new(@dir, ["steady"], args: ["--no-hot"])
    pid = nil
    _out, err = capture_subprocess_io do
      split.start
      node = split.nodes.first
      pid = node.pid
      assert_equal [node.url], Lyn::Service.registry["steady"][:urls]
      Process.kill("KILL", pid)
      Timeout.timeout(20) { sleep 0.1 until node.pid != pid && answers?(node.port) }
      split.stop
      assert_nil node.pid
    end
    assert_includes err, "the steady service stopped: starting it again"
  ensure
    split&.stop
    Lyn::Service.reset!
  end

  def free_port = TCPServer.open("127.0.0.1", 0) { |s| s.addr[1] }

  def answers?(port)
    TCPSocket.new("127.0.0.1", port).close
    true
  rescue SystemCallError
    false
  end

  # Ten million fields fit into the 10 MB of a request, and nobody else was answered while they were read
  def test_a_form_of_very_many_fields
    app = make_app({ "ui/api/save.lynr" => "route \"/save\", method: \"POST\"\ndef save(a)\n  { a: a }\nend\n" })
    ask = lambda do |body|
      app.handle(request("POST", "/save", headers: { "Content-Type" => "application/x-www-form-urlencoded" }, body: body)).then { |res| [res.status, parse(res)] }
    end
    assert_equal [200, { "a" => "last" }], ask.call("#{"b=&" * 19_000}a=last")
    since = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
    ["&" * 10_000_000, "a=1&" * 2_500_000].each { |body| assert_equal [413, "Too many form fields (max 20000)"], ask.call(body).then { |status, data| [status, data["error"]] } }
    assert_operator Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - since, :<, 2
    assert_equal "(a form of 10000000 bytes)", studio(app, "profiler")[1]["entries"].find { |entry| entry["status"] == 413 }.dig("params", "body")
  end
end
