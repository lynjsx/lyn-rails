# frozen_string_literal: true

require_relative "support/parity_app"
require_relative "support/api_shapes"

# The Studio's and the Admin Console's pages are the same files in every Lyn port, so what they read has to be the same
# too: every action's answer is compared with the contract, names and types (support/studio_api_shapes.txt).
class StudioContractTest < Minitest::Test
  include ParityApp

  COMMIT = "c" * 40
  CARD = "def StatusBadge(label: \"ok\")\n  <b class=\"badge\">{label}</b>\nend\n"
  REPO = Lyn::UiRemote::DEFAULT_REPO

  FILES = {
    "app/boot.rb" => <<~RUBY,
      Lyn::Env.load(File.expand_path("../.env", __dir__))
      Lyn::Middleware.define("stamp") { |req, next_call| next_call.call(req) }
      Lyn::Schedule.hourly("tidy") { }
    RUBY
    "ui/pages/index.lynr" => <<~LYNR,
      auth "admin"
      def Index
        <Card title="x">Home</Card>
      end
    LYNR
    "ui/pages/layout.lynr" => <<~LYNR,
      def Layout(children)
        <main>{children}</main>
      end
    LYNR
    "ui/components/card.lynr" => <<~LYNR,
      permission "cards.view", label: "See cards"
      def Card(title:, wide: false, children: nil)
        theme = context("theme", "dark")
        <section class={theme}><h2>{title}</h2>{isAllowed("cards.edit") && <a href="/edit">Edit</a>}{children}</section>
      end
    LYNR
    "ui/components/missing.lynr" => <<~LYNR,
      def Uses
        <Nowhere a="1" />
      end
    LYNR
    "ui/api/tasks.lynr" => <<~LYNR,
      route "/api/tasks/{id}", method: "POST"
      auth
      def save_task(id, title: "", note: nil, **rest)
        { "id" => id }
      end
    LYNR
    "ui/api/people.lynr" => <<~LYNR,
      route "/api/people"
      def people
        Lyn::Db.table("users").where("role", "admin").get
      end
    LYNR
    "ui/components/panel.lynr" => <<~LYNR
      auth "tasks.edit"
      def save_title(title, done = false)
        { "ok" => title }
      end

      def Panel
        theme = context("theme", "dark")
        <button onClick={-> { save_title("a") }} class={theme}><Card title="In the panel" /></button>
      end
    LYNR
  }.freeze

  def seen
    @seen ||= {}
  end

  def assert_shape(action, answer)
    shape = ApiShapes.all.fetch(action)
    assert_nil ApiShapes.problem(shape, answer, action, seen), "the answer of #{action}: #{JSON.generate(answer)[0, 1500]}"
    answer
  end

  # Asks the Studio, expects a 200 in the contract's shape, and returns the answer
  def ask(action, body = nil)
    status, answer = studio(@app, action, body)
    assert_equal 200, status, "#{action}: #{answer}"
    assert_shape(action.split("?").first, answer)
  end

  def ask_admin(action, body = nil, method = body ? "POST" : "GET")
    res = admin(@app, method, "/api/#{action}", body, cookie: @cookie)
    assert_equal 200, res.status, "#{action}: #{res.body_string[0, 400]}"
    assert_shape(action.split("?").first, parse(res))
  end

  # Every documented field was in some answer: one that is never sent is as wrong as one that is missing
  def assert_every_field_seen(actions, except: [])
    missing = actions.flat_map { |a| ApiShapes.paths(ApiShapes.all.fetch(a), a) }.uniq.reject { |path| seen[path] }
    assert_equal except.sort, missing.sort
  end

  def github(files)
    Lyn::UiRemote.fetcher = lambda do |url|
      next { status: 200, body: JSON.generate({ "sha" => COMMIT, "commit" => { "tree" => { "sha" => COMMIT } } }) } if url.include?("/commits/")
      body = files[url[%r{/#{COMMIT}/(.+)\z}, 1]]
      body ? { status: 200, body: body } : { status: 404, body: "404: Not Found" }
    end
  end

  LIBRARY = JSON.generate({ "components" => [
    { "name" => "StatusBadge", "version" => "1.2.0", "description" => "A badge", "category" => "Feedback", "author" => "Ada",
      "tags" => %w[badge status], "file" => "components/StatusBadge.lynr", "demo" => "components/demo.lynr", "docs" => "components/docs.md",
      "faq" => "components/faq.md", "image" => "components/shot.png", "contributor" => { "name" => "Ada", "website" => "https://ada.example", "date" => "2026-12-01" } }
  ] })

  # An app with some of everything
  def full_app
    ENV["LYN_APP_SECRET"] = "0123456789abcdef0123456789abcdef"
    write(".env", "APP_NAME=Shop\nAPP_KEY=base64:c2VjcmV0c2VjcmV0c2VjcmV0c2VjcmV0c2VjcmV0c2U=\n")
    write("database/migrations/2026_01_01_000001_create_books.rb", <<~RUBY)
      Lyn::Db.migration do
        up { |schema| schema.create("books") { |t| t.id; t.string("title").default("x") } }
        down { |schema| schema.drop("books") }
      end
    RUBY
    @app = make_app(FILES, { "bootstrap" => "app/boot.rb", "database" => "database/app.sqlite", "migrations" => "database/migrations", "name" => "Shop" })
    users_table!
    Lyn::Service.register("billing", ["http://billing-1.test", "http://billing-2.test"], secret: "s" * 32)
    github("registry.json" => LIBRARY, "components/StatusBadge.lynr" => CARD, "components/docs.md" => "# Docs")
    @app
  end

  # lyn-ruby has no durable workflows and no tracing
  NOT_HERE = %w[workflows workflows/run traces traces/trace traces/clear].freeze
  STUDIO_ACTIONS = ApiShapes.all.keys.reject { |a| a == "schema" || a.start_with?("rbac") || NOT_HERE.include?(a) }.freeze
  ADMIN_ACTIONS = (ApiShapes.all.keys - STUDIO_ACTIONS - NOT_HERE).freeze

  def test_what_this_port_does_not_have_is_unknown
    @app = make_app
    (NOT_HERE + %w[live/notify database database/table diagnostics/files]).each do |action|
      [nil, {}].each { |body| assert_equal [404, { "error" => "Unknown studio endpoint" }], studio(@app, action, body), action }
    end
    features = ask("overview")["features"]
    assert_empty features & %w[activity.workflows activity.traces]
    assert_equal %w[db.connections activity.live activity.schedules activity.mail diagnostics diagnostics.files], features.grep(/connections|activity|diagnostics/)
  end

  def test_the_studio_answers_as_the_contract_says
    full_app
    @app.handle(request("GET", "/"))
    @app.use { |req, next_call| next_call.call(req) }
    %w[overview routes graph services middlewares impersonation db/tables migrations queue cache ui/catalog diagnostics].each { |action| ask(action) }

    ask("impersonation/start", { "id" => 2, "email" => "" })
    ask("impersonation/stop", {})
    ask("env/reveal", { "key" => "APP_KEY" })
    ask("db/query", { "sql" => "SELECT * FROM users" })
    ask("db/query", { "sql" => "UPDATE users SET role = 'viewer' WHERE id = 2", "allowWrite" => true })
    ask("db/rows?table=users")
    ask("migrations/run", {})
    ask("migrations")
    ask("migrations/rollback", {})

    Lyn::Queue.define("boom", max_attempts: 1) { |_p| raise ArgumentError, "no luck" }
    Lyn::Queue.define("fine") { |_p, job| job.progress(40, "half") and { "sent" => 1 } }
    Lyn::Queue.dispatch("boom", { "to" => "x" })
    Lyn::Queue.dispatch("fine", { "n" => 1 }, unique_key: "u")
    Lyn::Queue.dispatch("fine", {}, delay: 3600)
    ask("queue")
    ask("queue/work", {})
    failed = ask("queue")["failed"][0]["id"]
    ask("queue/retry", { "id" => failed })
    ask("queue/work", {})
    ask("queue/retry", { "all" => true })
    ask("queue/work", {})
    ask("queue/forget", { "id" => ask("queue")["failed"][0]["id"] })
    ask("queue/forget", { "all" => true })

    Lyn::Cache.put("kept", 1, ttl: 60)
    Lyn::Cache.put("always", 1)
    ask("cache")
    ask("cache/forget", { "key" => "kept" })
    ask("cache/flush", {})

    ask("db/connections")
    Lyn::Live.channel("orders") { true }
    Lyn::Live.notify("orders", { "id" => 1 })
    ask("live")
    ask("live/send", { "channel" => "orders" })
    ask("schedules/run", { "id" => ask("schedules")["tasks"][0]["id"] })
    ask("schedules")
    store = Lyn::Studio::ActivityStore.keep_in(@app.project.config.cache_path)
    Lyn::Mail.deliver(to: "ann@example.com", subject: "Hi", text: "x", headers: { "X-A" => "b" })
    ask("mail/message?id=#{ask('mail')['messages'][0]['id']}")
    ask("mail/clear", {})
    assert_empty store.mails

    ask("ui/add", { "name" => "Pagination" })
    ask("ui/crud", { "model" => "User" })
    ask("ui/export", { "file" => "ui/components/card.lynr" })
    bundle = ask("ui/export", { "file" => "ui/components/panel.lynr" })["bundle"]
    assert_equal ["Card"], bundle["requires"]
    status, answer = studio(@app, "ui/install", { "bundle" => JSON.generate(bundle.merge("name" => "Other", "requires" => %w[Card Chart])) })
    assert_equal [422, "Other needs Chart, which this app doesn't have: install that first"], [status, answer["error"]]
    ask("ui/install", { "bundle" => JSON.generate({ "schema" => "lyn-ui/v1", "name" => "Added", "source" => "def Added\n  <b>1</b>\nend\n" }) })
    ask("ui/remote?repo=#{REPO}&branch=main&refresh=1")
    ask("ui/remote?repo=#{REPO}&branch=#{COMMIT}")
    ask("ui/remote/preview?file=components/StatusBadge.lynr&repo=#{REPO}&branch=#{COMMIT}")
    ask("ui/remote/preview?file=components/docs.md&repo=#{REPO}&branch=main")
    ask("ui/remote/install", { "file" => "components/StatusBadge.lynr", "repo" => REPO, "branch" => COMMIT })

    Lyn::Db.connection.execute("CREATE TABLE odd (id INTEGER PRIMARY KEY, at TEXT NOT NULL DEFAULT 'now')")
    assert_equal({ "name" => "at", "type" => "TEXT", "nullable" => false, "default" => "'now'", "pk" => false },
                 ask("db/tables")["tables"].find { |t| t["name"] == "odd" }["columns"][1])

    write("ui/components/broken.lynr", "def Broken\n  <p>\nend\n")
    ask("diagnostics")
    ask("graph")
    FileUtils.rm(File.join(@dir, "ui/components/broken.lynr"))

    ask("profiler/clear", {})
    @app.handle(request("GET", "/nothing-here", headers: { "Authorization" => "Bearer x" }))
    @app.handle(request("POST", "/api/tasks/5?x=1", headers: { "Content-Type" => "application/json" }, body: '{"title":"New"}'))
    @app.handle(request("POST", "/_lyn/rpc", headers: { "Content-Type" => "application/json", "X-Lyn-Rpc" => "1" }, body: '{"fn":["x"],"args":[]}'))
    @app.handle(request("GET", "/api/people"))
    ask("profiler")

    assert_every_field_seen(STUDIO_ACTIONS, except: %w[overview.phpVersion routes.endpoints[].params[].byRef db/tables.tables[].error
                                                        diagnostics.problems[].severity mail/message.attachments[].bytes
                                                        mail/message.attachments[].name mail/message.attachments[].type])
  end

  # Its module isn't there: it says so, and doesn't keep the others away
  def test_a_table_that_cannot_be_read
    file = File.join(@dir, "with-bad.sqlite3")
    _out, err, = Open3.capture3("sqlite3", file, stdin_data: <<~SQL)
      .dbconfig defensive off
      CREATE TABLE good (id INTEGER); CREATE TABLE bad (id INTEGER);
      PRAGMA writable_schema = ON;
      UPDATE sqlite_master SET sql = 'CREATE VIRTUAL TABLE bad USING nosuchmodule(id)', rootpage = 0 WHERE name = 'bad';
    SQL
    assert_empty err
    @app = make_app
    Lyn::Db.connect(file)
    bad, good = ask("db/tables")["tables"]
    assert_equal ["bad", nil, [], "good", 0], [bad["name"], bad["rows"], bad["columns"], good["name"], good["rows"]]
    assert_includes bad["error"], "nosuchmodule"
    assert_equal 500, studio(@app, "db/rows?table=bad")[0]
  end

  def test_the_console_answers_as_the_contract_says
    full_app
    write("ui/admin/tasks.lynr", <<~LYNR)
      admin group: "Desk", title: "Close task", confirm: "Sure?", danger: true, icon: "check", fields: { reason: { type: "select", options: %w[done late] } }
      auth "tasks.close"
      def close_task(id, reason = "", level: 3)
        { "ok" => true }
      end
    LYNR
    @cookie = cookie_of(admin(@app, "POST", "/api/dev-login", { "id" => 1 }))
    ask_admin("schema")
    ask_admin("rbac/permissions", { "key" => "tasks.edit", "label" => "Edit tasks", "category" => "Tasks", "description" => "x" })
    role = ask_admin("rbac/roles", { "name" => "Editors", "permissions" => ["tasks.edit"] })["role"]
    group = ask_admin("rbac/groups", { "name" => "Desk", "roleIds" => [role["id"]], "memberIds" => [2] })["group"]
    ask_admin("rbac")
    ask_admin("rbac/inspect?userId=2&check=tasks.edit")
    ask_admin("rbac/groups", { "id" => group["id"] }, "DELETE")
    ask_admin("rbac/roles", { "id" => role["id"] }, "DELETE")
    ask_admin("rbac/permissions", { "key" => "tasks.edit" }, "DELETE")
    # (lyn-php's own)
    assert_every_field_seen(ADMIN_ACTIONS, except: %w[schema.phpVersion schema.items[].params[].phpType])
  end

  def test_an_app_with_nothing_answers_in_the_same_shapes
    @app = make_app({}, nil)
    actions = %w[overview routes graph services middlewares impersonation db/tables migrations queue cache profiler ui/catalog diagnostics live schedules mail db/connections]
    actions.each { |action| ask(action) }
    %w[schema rbac].each { |action| ask_admin(action) }
    Lyn::Db.connect(File.join(@dir, "empty.sqlite3")) # a database with nothing in it
    actions.each { |action| ask(action) }
    %w[schema rbac].each { |action| ask_admin(action) }
  end

  # The page finds the signed-in account in the list by "id", whatever the app calls that column
  def test_an_id_column_of_another_name
    @app = make_app
    Lyn::Db.connect(File.join(@dir, "people.sqlite3"))
    Lyn::Db.connection.execute("CREATE TABLE users (uid INTEGER PRIMARY KEY, email TEXT, password_hash TEXT); INSERT INTO users VALUES (7, 'ann@example.com', 'x'), (8, 'bob@example.com', 'y');")
    Lyn::Auth.configure(id_column: "uid")
    assert_equal [{ "id" => 7, "uid" => 7, "email" => "ann@example.com" }, { "id" => 8, "uid" => 8, "email" => "bob@example.com" }], ask("impersonation")["accounts"]
    answer = ask("impersonation/start", { "id" => 8 })
    assert_equal [8, true], [answer["currentUser"]["id"], answer["isImpersonating"]]
    Lyn::Auth.with_user({ "uid" => 7, "email" => "ann@example.com" }) { assert_equal 7, ask("impersonation")["currentUser"]["id"] }
    profiler = Lyn::RequestProfiler.new
    profiler.record(req: request("GET", "/"), res: Lyn::Http::Response.text("x"), duration_ms: 1.0, user: { uid: 7, email: "ann@example.com" })
    assert_equal({ "id" => 7, "email" => "ann@example.com" }, profiler.entries[0]["context"]["user"])
    # Users of the app's own without any id: the answer has its shape
    Lyn::Auth.configure(users_provider: -> { [{ "email" => "cy@example.com" }] })
    assert_equal [{ "id" => "?", "email" => "cy@example.com" }], ask("impersonation")["accounts"]
  end

  # The contract's "Refused with"
  def test_what_is_refused_and_how
    full_app
    [["impersonation/start", {}, 400], ["impersonation/start", { "id" => 999 }, 404], ["impersonation/start", { "id" => [] }, 422],
     ["env/reveal", { "key" => "NOT_THERE" }, 404], ["env/reveal", { "key" => ["a"] }, 422],
     ["db/rows?table=nope", nil, 404], ["db/query", { "sql" => " " }, 400], ["db/query", { "sql" => "DELETE FROM users" }, 403],
     ["db/query", { "sql" => "DELETE FROM users", "allowWrite" => "yes" }, 422],
     ["queue/retry", {}, 400], ["queue/retry", { "id" => 99_999 }, 404], ["queue/forget", {}, 400], ["queue/forget", { "id" => 99_999 }, 404],
     ["queue/work", { "maxJobs" => "many" }, 422], ["cache/forget", {}, 422], ["ui/remote/preview", nil, 400],
     ["ui/remote/install", {}, 400], ["ui/remote/install", { "file" => "x.lynr", "commit" => "main" }, 422], ["ui/add", {}, 400], ["ui/crud", {}, 400],
     ["ui/export", { "file" => "../x.lynr" }, 400], ["ui/export", { "file" => "ui/none.lynr" }, 404], ["ui/install", {}, 400], ["nothing", nil, 404],
     ["db/query", "[]", 400], ["db/query", "null", 400], ["db/query", "{", 400]].each do |action, body, wanted|
      status, answer = studio(@app, action, body)
      assert_equal wanted, status, "#{action} #{body.inspect}: #{answer}"
      assert_kind_of String, answer["error"], action
    end

    @cookie = cookie_of(admin(@app, "POST", "/api/dev-login", { "id" => 1 }))
    [["rbac/permissions", {}, "POST", 422], ["rbac/permissions", {}, "DELETE", 400], ["rbac/roles", { "name" => "x", "permissions" => "all" }, "POST", 422],
     ["rbac/roles", {}, "DELETE", 400], ["rbac/roles", { "id" => 12_345, "name" => "x" }, "POST", 422], ["rbac/groups", {}, "DELETE", 400],
     ["rbac/groups", { "name" => "" }, "POST", 422], ["rbac/inspect", nil, "GET", 400], ["rbac/inspect?userId=999", nil, "GET", 404]].each do |action, body, method, wanted|
      res = admin(@app, method, "/api/#{action}", body, cookie: @cookie)
      assert_equal wanted, res.status, "#{method} #{action} #{body.inspect}: #{res.body_string}"
      assert_equal [false, String], [parse(res)["ok"], parse(res)["error"].class], action
    end

    Lyn::Db.reset!
    FileUtils.rm_rf(File.join(@dir, "app"))
    app = make_app({}, { "database" => nil })
    { "db/rows?table=users" => nil, "db/query" => { "sql" => "SELECT 1" }, "migrations/run" => {}, "migrations/rollback" => {} }.each do |action, body|
      assert_equal 400, studio(app, action, body)[0], "#{action} without a database"
    end
    # (Ruby's queue needs none: it is kept in memory or in files then)
    assert_equal [200, 404, 404], [["queue/work", {}], ["queue/retry", { "id" => 1 }], ["queue/forget", { "id" => 1 }]].map { |action, body| studio(app, action, body)[0] }
  end

  def test_shapes_are_read_strictly
    { "{a: string" => "Expected ,", "{a string}" => "Expected :", "{a: text}" => "Not a type: text", "[string" => "Expected ]", "{a: string} b" => "Left over: b",
      "{a: string, a: bool}" => "Not a field's name", "" => "Not a type" }.each do |wrong, why|
      assert_includes assert_raises(ApiShapes::Error, wrong) { ApiShapes.parse(wrong) }.message, why
    end
    shape = ApiShapes.parse('{id: number|string, kind: "a"|"b", tags?: [{n: number}], map: {<name>: bool}, ok: true}')
    check = ->(json) { ApiShapes.problem(shape, JSON.parse(json), "x") }
    assert_nil check.('{"id":1,"kind":"a","map":{"any":true},"ok":true}')
    { '{"id":"1","kind":"c","map":{},"ok":true}' => 'x.kind is "c"', '{"id":null,"kind":"a","map":{},"ok":true}' => "x.id is null",
      '{"id":1,"kind":"a","map":{"a":1},"ok":true}' => "x.map.a is 1, not bool", '{"id":1,"kind":"a","map":{},"ok":true,"more":1}' => "x.more isn't in the document",
      '{"id":1,"kind":"a","map":{}}' => "x.ok is documented but isn't there", '{"id":1,"kind":"a","map":{},"ok":true,"tags":[{"n":"5"}]}' => 'x.tags[0].n is "5", not number',
      "[]" => "not an object" }.each { |json, why| assert_includes check.(json).to_s, why }
  end
end
