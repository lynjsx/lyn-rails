# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "stringio"
require_relative "../lib/lyn_ruby"
require_relative "../lib/lyn/cli"

# Lyn Studio answers the shared page's API as lyn-php's docs/studio-api.md says: every action's guard and JSON shape.
class StudioContractTest < Minitest::Test
  HOST = "localhost:4567"
  MUTATIONS = %w[impersonation/start impersonation/stop env/reveal db/query migrations/run migrations/rollback queue/work
                 queue/retry queue/forget cache/forget cache/flush profiler/clear ui/remote/install ui/add ui/crud
                 ui/export ui/install].freeze

  def setup
    Lyn.reset! if Lyn.respond_to?(:reset!)
    Lyn::Db.reset!
    Lyn::Queue.reset!
    Lyn::Cache.reset!
    Lyn::UiRemote.reset!
    @dir = Dir.mktmpdir("lyn-studio-contract")
    FileUtils.mkdir_p(File.join(@dir, "ui/pages"))
    File.write(File.join(@dir, "lyn.json"), JSON.generate("name" => "Contract", "pages" => "ui/pages",
                                                          "components" => "ui/components", "database" => "database/app.sqlite",
                                                          "migrations" => "database/migrations"))
    File.write(File.join(@dir, "ui/pages/index.lynr"), <<~'LYNR')
      auth "admin"
      rate_limit max: 5, per: 60
      def save_note(title, password = "")
        Db.table("notes").insert("title" => title)
      end

      route "/api/ping", method: "GET"
      def ping(q = "")
        { "ok" => true }
      end

      def Index
        msg = state("")
        return <button onClick={-> { msg = save_note("x") }}>{msg}</button>
      end
    LYNR
    @app = Lyn::Http::App.from_config(@dir, hot: true)
    Lyn::Db.connection.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT, name TEXT, role TEXT, password_hash TEXT)")
    Lyn::Db.connection.execute("INSERT INTO users (email, name, role, password_hash) VALUES ('ada@example.com', 'Ada', 'admin', 'x')")
  end

  def teardown
    FileUtils.rm_rf(@dir)
    Lyn::Db.reset!
    Lyn::Queue.reset!
    Lyn::Cache.reset!
    Lyn::UiRemote.reset!
  end

  def call(method, action, body: nil, headers: {}, studio: true, remote: "127.0.0.1")
    h = { "Host" => HOST }
    h["X-Lyn-Studio"] = "1" if studio
    h["Content-Type"] = "application/json" if body
    @app.handle(Lyn::Http::Request.build(method: method, path: "/_lyn/studio/api/#{action}", headers: h.merge(headers),
                                         body: body ? JSON.generate(body) : "", remote_addr: remote))
  end

  def get(action, **opts) = JSON.parse(call("GET", action, **opts).body_string)
  def post(action, body = {}, **opts) = JSON.parse(call("POST", action, body: body, **opts).body_string)

  def test_page_and_guards
    page = @app.handle(Lyn::Http::Request.build(method: "GET", path: "/_lyn/studio", headers: { "Host" => HOST }, remote_addr: "127.0.0.1"))
    assert_equal 200, page.status
    assert_equal({ "cache-control" => "no-store", "x-content-type-options" => "nosniff", "x-frame-options" => "DENY",
                   "referrer-policy" => "no-referrer" }, page.headers.slice("cache-control", "x-content-type-options", "x-frame-options", "referrer-policy"))
    assert_equal Lyn::PortInfo.ui_file("studio.html").sub("__STUDIO_GRAPH_JS__", Lyn::PortInfo.ui_file("studio-graph.js")), page.body_string

    assert_equal 403, call("GET", "overview", headers: { "Host" => "evil.example" }).status
    assert_equal 200, call("GET", "overview", headers: { "Host" => "app.localhost:4567" }).status
    assert_equal 403, call("GET", "overview", headers: { "Sec-Fetch-Site" => "cross-site" }).status
    assert_equal 403, call("GET", "overview", headers: { "Origin" => "http://evil.example" }).status
    assert_equal 200, call("GET", "overview", headers: { "Origin" => "http://localhost:4567" }).status
    assert_equal 403, call("GET", "overview", remote: "203.0.113.4").status
    assert_equal 404, call("GET", "nope").status
    assert_equal({ "error" => "Unknown studio endpoint" }, get("nope"))

    MUTATIONS.each do |action|
      res = call("GET", action)
      assert_equal [405, "POST"], [res.status, res.headers["allow"]], action
      assert_equal 403, call("POST", action, body: {}, studio: false).status, action
      assert_equal 403, call("POST", action, body: {}, headers: { "Sec-Fetch-Site" => "same-site" }).status, action
    end
    %w[ui/remote ui/remote/preview].each { |a| assert_equal 403, call("GET", a, studio: false).status, a }
    assert_equal 403, call("GET", "ui/remote/demo?file=a.lynr&demo=b.lynr").status
  end

  def test_overview_routes_and_middleware
    ov = get("overview")
    assert_equal Lyn::PortInfo.framework, ov["framework"]
    assert_equal Lyn::PortInfo::STUDIO_FEATURES, ov["features"]
    assert_equal 24, ov["features"].length
    assert_equal %w[accountsEmpty bundlePlaceholder cacheEmpty crudAuthLabel dbNotConnected envEmpty middlewareEmpty
                    queueEmpty queueProgressEmpty rpcPlaceholder servicesEmpty], ov["text"].keys.sort
    %w[root navigation filesCount componentsCount pagesCount endpointsCount serverFunctionsCount dbConnected dbDriver
       tablesCount recentRequests recentErrors lastCompile refreshMs env].each { |k| assert ov.key?(k), k }
    assert_equal [true, "sqlite"], ov.values_at("dbConnected", "dbDriver")
    refute ov.key?("phpVersion")

    routes = get("routes")
    assert_equal [{ "method" => "GET", "path" => "/", "component" => "Index" }], routes["pages"].map { |p| p.slice("method", "path", "component") }
    assert_equal "ping", routes["endpoints"][0]["function"]
    fn = routes["serverFunctions"].find { |f| f["function"] == "save_note" }
    assert_equal ["Index"], fn["callers"]
    assert_equal 'save_note(title, password = "")', fn["signature"]
    assert_equal ['auth "admin"', "rate_limit max: 5, per: 60"], fn["attributes"]
    assert_equal [{ "name" => "title", "type" => "Object", "optional" => false }, { "name" => "password", "type" => "String", "optional" => true }], fn["params"]

    mw = get("middlewares")
    assert_kind_of Array, mw["global"]
    refute_empty mw["builtin"]
    rpc = mw["routes"].find { |r| r["kind"] == "rpc" }
    assert_equal ["save_note()", true], rpc.values_at("target", "protected")

    role = ENV.delete("LYN_SPLIT_ROLE") # another test may leave it set
    assert_equal({ "self" => "app", "services" => [] }, get("services"))
    ENV["LYN_SPLIT_ROLE"] = role if role
    assert get("graph")["components"].any? { |c| c["id"] == "Index" }
    assert_equal({ "files" => 1, "problems" => [] }, get("diagnostics"))
  end

  def test_impersonation
    state = get("impersonation")
    assert_equal [nil, false, nil], state.values_at("currentUser", "isImpersonating", "impersonatorId")
    assert_equal ["ada@example.com"], state["accounts"].map { |a| a["email"] }
    refute state["accounts"][0].key?("password_hash")

    assert_equal 400, call("POST", "impersonation/start", body: {}).status
    assert_equal 404, call("POST", "impersonation/start", body: { "id" => 99 }).status
    res = call("POST", "impersonation/start", body: { "email" => "ADA@example.com" })
    data = JSON.parse(res.body_string)
    assert_equal [true, true, "Ada"], [data["ok"], data["isImpersonating"], data["currentUser"]["name"]]
    cookie = Array(res.headers["set-cookie"]).find { |c| c.start_with?("lyn_impersonate=") }
    assert_includes cookie, "HttpOnly"
    token = cookie[/lyn_impersonate=([^;]+)/, 1]
    later = get("impersonation", headers: { "Cookie" => "lyn_impersonate=#{token}" })
    assert_equal [true, "ada@example.com"], [later["isImpersonating"], later["currentUser"]["email"]]
    # Not a session cookie
    assert_nil Lyn::Auth.decode_session(token)
    stop = call("POST", "impersonation/stop", body: {}, headers: { "Cookie" => "lyn_impersonate=#{token}" })
    assert_equal false, JSON.parse(stop.body_string)["isImpersonating"]
    assert(Array(stop.headers["set-cookie"]).any? { |c| c.start_with?("lyn_impersonate=;") && c.include?("Max-Age=0") })
  end

  def test_sql_runner
    assert_equal 400, call("POST", "db/query", body: { "sql" => "" }).status
    ok = post("db/query", { "sql" => "SELECT email FROM users" })
    assert_equal ["select", [{ "email" => "ada@example.com" }], 1], ok.values_at("type", "rows", "count")
    assert_kind_of Numeric, ok["durationMs"]
    [
      "DELETE FROM users", "SELECT 1; DELETE FROM users", "WITH x AS (DELETE FROM users RETURNING *) SELECT * FROM x",
      "SELECT load_extension('x')", "PRAGMA journal_mode = DELETE", "SELECT 1 /*! DELETE */", "ATTACH 'x' AS y"
    ].each do |sql|
      res = call("POST", "db/query", body: { "sql" => sql })
      assert_equal 403, res.status, sql
      assert_match(/\ANot run, because .+\. To run it anyway, enable "Allow write queries"\z/, JSON.parse(res.body_string)["error"])
    end
    assert_equal 1, Lyn::Db.table("users").count
    w = post("db/query", { "sql" => "UPDATE users SET name = 'Ada L'", "allowWrite" => true })
    assert_equal ["statement", 1], w.values_at("type", "affected")
    assert_equal "Ada L", Lyn::Db.table("users").first["name"]
    # A read runs read-only even where the guard would miss a write
    assert_raises(Lyn::Db::Error) { Lyn::Db.connection.read_only_query("DELETE FROM users") }
    assert_equal 1, Lyn::Db.table("users").count
    assert_equal [{ "x" => 1 }], Lyn::Db.connection.query("SELECT 1 AS x") # query_only is off again
  end

  def test_db_tables_rows_and_migrations
    t = get("db/tables")
    assert_equal [true, "sqlite"], t.values_at("connected", "driver")
    users = t["tables"].find { |x| x["name"] == "users" }
    assert_equal 1, users["rows"]
    assert_equal({ "name" => "id" }, users["columns"][0])
    rows = get("db/rows?table=users")
    assert_equal "••••••••", rows["items"][0]["password_hash"]
    assert_equal [1, 1, 25], rows.values_at("total", "page", "perPage")
    assert_equal 404, call("GET", "db/rows?table=nope").status

    FileUtils.mkdir_p(File.join(@dir, "database/migrations"))
    File.write(File.join(@dir, "database/migrations/001_notes.sql"), "CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT);\n-- down\nDROP TABLE notes;\n")
    m = get("migrations")
    assert_equal ["database/migrations", "pending"], [m["directory"], m["migrations"][0]["status"]]
    assert_equal ["001_notes"], post("migrations/run")["applied"]
    assert_equal ["001_notes"], post("migrations/rollback")["rolledBack"]
  end

  def test_queue
    Lyn::Queue.define("boom") { |_p, _j| raise "no" }
    Lyn::Queue.define("fine") { |_p, job| job.progress(50, "half") && "ok" }
    Lyn::Queue.dispatch("fine", { "a" => 1 })
    id = Lyn::Queue.dispatch("boom", {}, max_attempts: 1)
    q = get("queue")
    assert_equal [true, true], q.values_at("connected", "initialized")
    assert_equal 2, q["stats"]["pending"]
    assert_equal %w[id queue name payload attempts maxAttempts priority availableAt reservedAt reservedBy uniqueKey lastError createdAt].sort,
                 (q["jobs"][0].keys & %w[id queue name payload attempts maxAttempts priority availableAt reservedAt reservedBy uniqueKey lastError createdAt]).sort
    work = post("queue/work", { "maxJobs" => 10 })
    assert_equal [true, 2], work.values_at("ok", "processed")
    q = get("queue")
    failed = q["failed"][0]
    assert_equal [Lyn::Queue.numeric_id(id), "boom", "no"], failed.values_at("id", "name", "error_message")
    assert(q["progress"].any? { |p| p["name"] == "fine" && p["progress"] == 100 })
    assert_equal 400, call("POST", "queue/retry", body: {}).status
    assert_equal [true, 1], post("queue/retry", { "id" => failed["id"] }).values_at("ok", "retried")
    post("queue/work")
    assert_equal [true, 1], post("queue/forget", { "id" => failed["id"] }).values_at("ok", "removed")
    assert_equal 0, get("queue")["stats"]["failed"]
  end

  def test_cache_and_profiler
    Lyn::Cache.put("greeting", "secret value", ttl: 60)
    c = get("cache")
    assert_equal ["MemoryStore", true, nil], c.values_at("store", "listed", "error")
    assert_equal ["greeting"], c["entries"].map { |e| e["key"] }
    refute_includes JSON.generate(c), "secret value"
    assert_equal 422, call("POST", "cache/forget", body: {}).status
    assert_equal({ "ok" => true }, post("cache/forget", { "key" => "greeting" }))
    assert_empty get("cache")["entries"]
    assert_equal({ "ok" => true }, post("cache/flush"))

    @app.handle(Lyn::Http::Request.build(method: "GET", path: "/api/ping?q=1&token=abc", headers: { "Host" => HOST, "Cookie" => "a=b" }, remote_addr: "127.0.0.1"))
    @app.handle(Lyn::Http::Request.build(method: "POST", path: "/_lyn/rpc",
                                         headers: { "Host" => HOST, "Content-Type" => "application/json", "X-Lyn-Rpc" => "1" },
                                         body: JSON.generate({ "fn" => "save_note", "args" => %w[hello hunter2] }), remote_addr: "127.0.0.1"))
    entries = get("profiler")["entries"]
    ping = entries.find { |e| e["path"] == "/api/ping" }
    assert_equal({ "kind" => "endpoint", "pattern" => "/api/ping", "handler" => "ping", "params" => {} }, ping["route"])
    assert_equal "••••••••", ping["params"]["query"]["token"]
    assert_equal "••••••••", ping["headers"]["cookie"]
    %w[id time timestamp method uri path ip status durationMs memoryMb route params headers context response queryCount
       totalSqlMs queries error].each { |k| assert ping.key?(k), k }
    rpc = entries.find { |e| e["path"] == "/_lyn/rpc" }
    assert_equal ["hello", "••••••••"], rpc["params"]["rpc"]["args"]
    refute_includes JSON.generate(entries), "hunter2"
    assert_equal({ "ok" => true }, post("profiler/clear"))
    assert_empty get("profiler")["entries"]
  end

  def test_env_reveal
    File.write(File.join(@dir, ".env"), "SOME_API_KEY=sk_live_1234567890\n")
    Lyn::Env.load(File.join(@dir, ".env"), overwrite: true)
    row = get("overview")["env"].find { |r| r["key"] == "SOME_API_KEY" }
    assert row["masked"]
    refute_equal "sk_live_1234567890", row["value"]
    assert_equal({ "key" => "SOME_API_KEY", "value" => "sk_live_1234567890" }, post("env/reveal", { "key" => "SOME_API_KEY" }))
    assert_equal 404, call("POST", "env/reveal", body: { "key" => "PATH" }).status
  ensure
    ENV.delete("SOME_API_KEY")
    Lyn::Env.reset_loaded!
  end

  def test_ui_kit_crud_export_install
    cat = get("ui/catalog")
    assert_equal %w[DataTable Pagination VirtualList], cat["catalog"].map { |c| c["name"] }
    assert_equal ["ui/components", nil], cat.values_at("componentsDir", "componentsNamespace")
    assert_includes cat["tables"], "users"
    assert_equal ["ui/pages/index.lynr"], cat["files"]

    add = post("ui/add", { "name" => "pagination" })
    assert_equal [true, "ui/components/Pagination.lynr"], add.values_at("ok", "path")
    assert_equal 500, call("POST", "ui/add", body: { "name" => "Pagination" }).status.then { |s| [422, 500].include?(s) ? 500 : s }
    assert get("ui/catalog")["catalog"].find { |c| c["name"] == "Pagination" }["installed"]

    crud = post("ui/crud", { "model" => "products", "fields" => "title:string,price:float", "auth" => true })
    assert_equal [true, "ui/pages/products.lynr", "Products", "products", "/products", "Paginated table"],
                 crud.values_at("ok", "path", "component", "table", "route", "mode")
    assert Lyn::Db.table_exists?("products")
    virt = post("ui/crud", { "model" => "Product", "virtual" => true, "force" => true })
    assert_equal "VirtualList", virt["mode"]
    assert File.exist?(File.join(@dir, "ui/components/virtual_list.lynr"))

    exp = post("ui/export", { "file" => "ui/components/Pagination.lynr", "version" => "2.0.0" })
    assert_equal ["lyn-ui/v1", "Pagination", "2.0.0", ["Pagination"]], exp["bundle"].values_at("schema", "name", "version", "components")
    assert_equal 404, call("POST", "ui/export", body: { "file" => "lyn.json" }).status
    assert_equal 400, call("POST", "ui/export", body: { "file" => "../etc/passwd" }).status

    bundle = exp["bundle"].merge("name" => "Pager")
    inst = post("ui/install", { "bundle" => JSON.generate(bundle) })
    assert_equal [true, "ui/components/Pager.lynr"], inst.values_at("ok", "path")
    assert_equal 422, call("POST", "ui/install", body: { "bundle" => '{"schema":"x"}' }).status
    assert_equal 400, call("POST", "ui/install", body: { "bundle" => "" }).status
  end

  def test_remote_explorer_is_pinned_to_a_commit
    sha = "a" * 40
    files = { "components/Data/Badge/component/Badge.lynr" => "def Badge(text: \"\")\n  return <span>{text}</span>\nend\n",
              "components/Data/Badge/demo/Demo.lynr" => "def Demo\n  return <Badge text=\"hi\" />\nend\n" }
    Lyn::UiRemote.fetcher = lambda do |url|
      case url
      when %r{/commits/main\z} then { status: 200, body: JSON.generate("sha" => sha) }
      when /registry\.json\z/ then { status: 404, body: "" }
      when %r{/git/trees/#{sha}} then { status: 200, body: JSON.generate("tree" => files.keys.map { |p| { "path" => p, "type" => "blob" } }) }
      when %r{raw\.githubusercontent\.com/lynjsx/ruby-components/#{sha}/(.+)\z}
        body = files[Regexp.last_match(1)]
        body ? { status: 200, body: body } : { status: 404, body: "" }
      else { status: 404, body: "" }
      end
    end
    list = get("ui/remote")
    assert_equal ["lynjsx/ruby-components", "main", sha, "github-tree", false], list.values_at("repo", "branch", "commit", "source", "empty")
    item = list["items"][0]
    assert_equal ["Badge", "Data", "components/Data/Badge/demo/Demo.lynr", false], item.values_at("name", "category", "demo", "installed")
    pv = get("ui/remote/preview?file=#{item['file']}")
    assert_equal ["lyn", sha], pv.values_at("kind", "commit")
    demo = call("GET", "ui/remote/demo?file=#{item['file']}&demo=#{item['demo']}", headers: { "Sec-Fetch-Site" => "same-origin" })
    assert_equal [200, "SAMEORIGIN"], [demo.status, demo.headers["x-frame-options"]]
    assert_includes demo.body_string, "hi"
    inst = post("ui/remote/install", { "file" => item["file"], "commit" => sha })
    assert_equal [true, "ui/components/Badge.lynr", sha], inst.values_at("ok", "path", "commit")
    lock = JSON.parse(File.read(File.join(@dir, "lyn-ui.lock.json")))
    assert_equal sha, lock["components"]["ui/components/Badge.lynr"]["commit"]
    assert_equal 422, call("GET", "ui/remote?repo=not a repo").status
  end
end

# lynr new writes the standard layout; old projects keep working
class ProjectFormatTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("lyn-format")
  end

  def teardown
    FileUtils.rm_rf(@dir)
    Lyn::Db.reset!
  end

  def quiet(&block)
    out = StringIO.new
    $stdout = out
    block.call
  ensure
    $stdout = STDOUT
  end

  def test_new_writes_the_standard_layout
    target = File.join(@dir, "my-shop")
    quiet { assert_equal 0, Lyn::Cli.run(["new", target]) }
    %w[lyn.json .env .gitignore app/boot.rb ui/pages/index.lynr ui/pages/layout.lynr ui/components/counter.lynr
       public/style.css database/migrations/.gitkeep].each { |f| assert File.file?(File.join(target, f)), f }
    json = JSON.parse(File.read(File.join(target, "lyn.json")))
    assert_equal({ "name" => "My Shop", "pages" => "ui/pages", "components" => "ui/components", "public" => "public",
                   "cache" => ".lyn-cache", "navigation" => "spa", "bootstrap" => "app/boot.rb",
                   "database" => "database/app.sqlite", "migrations" => "database/migrations", "port" => 8080 }, json)
    env = File.read(File.join(target, ".env"))
    assert_match(/^APP_KEY=[0-9a-f]{64}$/, env)
    assert_match(/^APP_ENV=local$/, env)
    assert_includes File.read(File.join(target, ".gitignore")), "database/*.sqlite"
    other = File.join(@dir, "other")
    quiet { Lyn::Cli.run(["new", other]) }
    refute_equal env[/APP_KEY=(\h+)/, 1], File.read(File.join(other, ".env"))[/APP_KEY=(\h+)/, 1], "a random key"

    cfg = Lyn::Config.load_file(target)
    assert_equal ["My Shop", 8080, File.join(target, "ui/components"), File.join(target, "database/app.sqlite"),
                  File.join(target, "database/migrations")],
                 [cfg.name, cfg.serve_port, cfg.components_path, cfg.database_path, cfg.migrations_path]
    # "database" is the database when the bootstrap connects none
    Lyn::Db.reset!
    Lyn::Project.new(cfg)
    assert Lyn::Db.connected?
    assert_equal File.join(target, "database/app.sqlite"), Lyn::Db.connection.path

    %w[api saas].each do |preset|
      t = File.join(@dir, preset)
      quiet { assert_equal 0, Lyn::Cli.run(["new", t, "--preset=#{preset}"]) }
      assert File.file?(File.join(t, preset == "api" ? "ui/api/health.lynr" : "ui/api/auth.lynr"))
      assert_equal 1, Dir[File.join(t, "database/migrations/*_create_users.rb")].length if preset == "saas"
    end
  end

  def test_old_projects_keep_working
    FileUtils.mkdir_p(File.join(@dir, "ui/pages"))
    FileUtils.mkdir_p(File.join(@dir, "db/migrations"))
    File.write(File.join(@dir, "lyn.json"), JSON.generate("sources" => ["ui"], "pages" => "ui/pages", "bootstrap" => "bootstrap.rb",
                                                          "navigation" => "ssr"))
    cfg = Lyn::Config.load_file(@dir)
    _out, err = capture_io { assert_equal File.join(@dir, "db/migrations"), cfg.migrations_path }
    assert_equal 1, err.lines.length
    assert_match(%r{lyn\.json: the migrations folder is now database/migrations}, err)
    _out, err = capture_io { cfg.migrations_path }
    assert_empty err, "one line, once"
    assert_equal [nil, 8080, File.join(@dir, "ui/components"), File.join(@dir, "bootstrap.rb")],
                 [cfg.name, cfg.serve_port, cfg.components_path, cfg.bootstrap_path]
    # With both folders, the standard one
    FileUtils.mkdir_p(File.join(@dir, "database/migrations"))
    assert_equal File.join(@dir, "database/migrations"), Lyn::Config.load_file(@dir).migrations_path
  end
end
