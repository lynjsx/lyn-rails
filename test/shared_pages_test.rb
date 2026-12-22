# frozen_string_literal: true

require_relative "support/parity_app"

# The pages of Studio and the Admin Console as a person uses them, with what lyn-ruby really answers. The pages and the
# cases (test/js/pages.js, access.js and activity.js, which use the small DOM of dom.js) are lyn-php's, unchanged, so the
# app here has the same things in it. smoke.js, also lyn-php's, opens every view with the answers of this app and of one
# with nothing in it. activity.js and smoke.js run once more in jsdom, which reads and writes HTML the way a browser does:
# `npm ci --ignore-scripts` brings it, and CI has it.
class SharedPagesTest < Minitest::Test
  include ParityApp

  JS = File.expand_path("js", __dir__)
  UI = File.expand_path("../lib/lyn/ui", __dir__)
  COMMIT = "a1b2c3d4" * 5
  BADGE = "components/Feedback/StatusBadge"

  FILES = {
    "app/boot.rb" => "\n",
    "ui/pages/layout.lynr" => "def Layout(children:)\n  cart = context(\"cart\", [])\n  return <main><span>{cart.length}</span>{children}</main>\nend\n",
    "ui/pages/index.lynr" => <<~'LYNR',
      def Index
        cart = context("cart", [])
        return <section><b>{cart.length}</b><Card title="Cart" count={2}><Add /></Card></section>
      end
    LYNR
    "ui/components/Card.lynr" => <<~'LYNR',
      def Card(title:, count: 0, children: nil)
        locale = context("locale", "en")
        return <div lang={locale} permission="cards.view"><h2>{title}</h2>{children}</div>
      end

      def Add
        <button onClick={-> { save_card("x") }}>Add</button>
      end

      auth "admin"
      admin group: "Cards", type: "action", title: "Save a card", confirm: "Sure?", danger: true
      def save_card(title, copies = 1)
        title * copies
      end
    LYNR
    "ui/api/cards.lynr" => <<~'LYNR',
      admin group: "Cards", type: "table", title: "All cards", columns: ["title", "n"], fields: { "status" => { "label" => "Status", "input" => "select", "options" => { "open" => "Open", "done" => "Done" }, "help" => "Which ones", "placeholder" => "any" } }
      route "/api/cards", methods: ["GET"]
      auth
      def cards(status = "open", page = 1)
        { items: [{ id: 1, title: "One", n: 5 }, { id: 2, title: "Two", n: 7 }] }
      end

      admin group: "Cards", type: "import", title: "Import cards", columns: ["title", "n"]
      route "/api/cards/import", methods: ["POST"]
      def import_cards(file, dry_run = false)
        { imported: 0 }
      end

      admin group: "Reports", type: "stats", title: "Numbers", icon: "chart", group_order: 3
      def card_numbers
        { cards: 2, open: true }
      end
    LYNR
    "database/migrations/2026_01_01_000001_create_notes.rb" => "Lyn::Db.migration { up { |s| s.create(\"notes\") { |t| t.id } }; down { |s| s.drop(\"notes\") } }\n"
  }.freeze

  def test_the_pages_as_a_person_uses_them
    needs_node
    answers = File.join(@dir, "answers.json")
    File.write(answers, JSON.generate(complete(all_answers)))
    activity = cases("activity.js")
    run_pages(answers, nil, cases("pages.js") + cases("access.js") + activity)
    run_pages(answers, "activity", activity) if jsdom?
  end

  # No script error, no "undefined" or "null" where a person reads, no answer that is missing
  def test_every_view_opens
    needs_node
    smoke(answers = all_answers, 90)
    answers["studio"].delete("mail")
    code, said = run_smoke(answers)
    assert_equal [1, true], [code, said.include?("studio activity/mail: there is no answer for mail")], said
  end

  def test_every_view_of_an_app_with_nothing
    needs_node
    smoke(answers_of_nothing(nil), 50)
    reset_lyn!
    smoke(answers_of_nothing(File.join(@dir, "empty.sqlite3")), 50)
  end

  def smoke(answers, views)
    [nil, ("./jsdom.js" if jsdom?)].uniq.each do |dom|
      code, said = run_smoke(answers, dom)
      assert_equal [0, true], [code, said[/^(\d+) views, nothing wrong$/, 1].to_i >= views], said
    end
  end

  def run_smoke(answers, dom = nil)
    File.write(file = File.join(@dir, "answers.json"), JSON.generate(answers))
    said, status = Open3.capture2e(dom ? { "LYN_TEST_DOM" => dom } : {}, "node", File.join(JS, "smoke.js"), file, UI)
    [status.exitstatus, said]
  end

  # Every read of an app that has nothing, and the pages. The database's file stays as it is, and no file comes beside it
  def answers_of_nothing(database)
    app = make_app({}, { "name" => "Empty" })
    github("components" => [])
    if database
      Lyn::Db.connect(database)
      Lyn::Db.connection.query("SELECT 1")
      before = [Dir.children(@dir), File.exist?(database) && File.binread(database)]
    end
    studio = ["overview", "routes", "graph", "services", "middlewares", "impersonation", "db/connections", "db/tables", "migrations", "queue", "live", "schedules", "mail", "cache",
              "profiler", "ui/catalog", "ui/remote?repo=lynjsx/ruby-components&branch=main", "diagnostics"].to_h do |action|
      status, data = studio(app, action)
      assert_equal 200, status, "#{action}: #{data}"
      [action, data]
    end
    console = %w[schema docs rbac].to_h { |action| [action, parse(admin(app, "GET", "/api/#{action}"))] }
    { "db/rows?table=users" => database ? 404 : 400, "mail/message?id=1" => 404 }.each { |action, wanted| assert_equal wanted, studio(app, action)[0], action }
    { "/api/rbac/inspect?userId=1&check=a.b" => 404, "/login" => 200, "" => 200 }.each { |path, wanted| assert_equal wanted, admin(app, "GET", path).status, path }
    assert_equal 200, app.handle(request("GET", "/_lyn/studio")).status
    assert_equal before, [Dir.children(@dir), File.exist?(database) && File.binread(database)] if database
    { "studio" => studio, "admin" => console }
  end

  def needs_node
    skip "node not found" unless ENV["CI"] || system("node", "--version", out: File::NULL, err: File::NULL)
  end

  def jsdom?
    return true if Dir.exist?(File.expand_path("../node_modules/jsdom", __dir__))
    refute ENV["CI"], "CI has jsdom (npm ci --ignore-scripts)"
    puts "Not run with jsdom: npm ci --ignore-scripts"
  end

  def cases(file)
    names = File.read(File.join(JS, file), encoding: "UTF-8").scan(/^ {2,4}async (\w+)\(\) \{$/).flatten
    assert_operator names.length, :>, 10, file
    names
  end

  def run_pages(answers, only, names)
    out, err, = Open3.capture3(only ? { "LYN_TEST_DOM" => "./jsdom.js" } : {}, "node", File.join(JS, "pages.js"), UI, answers, *only)
    results = out.lines.map { |line| JSON.parse(line) }
    failed = results.reject { |r| r["ok"] }
    assert_empty failed.map { |r| "#{r['name']}: #{r['message']}" }, "#{only || 'all'} #{err}"
    assert_equal names.sort, results.map { |r| r["name"] }.sort, err
  end

  # --- The app and its answers ------------------------------------------------------------------------------------------

  def github(registry = nil)
    files = {
      "registry.json" => JSON.generate(registry || { "components" => [{
        "name" => "StatusBadge", "version" => "1.1.0", "category" => "Feedback", "author" => "Jane Dev", "website" => "https://janedev.example", "contributedAt" => "2026-12-10",
        "description" => "A small pill", "tags" => %w[badge status], "file" => "#{BADGE}/component/StatusBadge.lynr", "demo" => "#{BADGE}/demo/Demo.lynr",
        "docs" => "#{BADGE}/docs/README.md", "faq" => "#{BADGE}/faq/FAQ.md", "image" => "#{BADGE}/preview.png"
      }] }),
      "#{BADGE}/component/StatusBadge.lynr" => "def StatusBadge(label:)\n  <span>{label}</span>\nend\n",
      "#{BADGE}/demo/Demo.lynr" => "# (the cases look for this: function Demo)\ndef Demo\n  <StatusBadge label=\"Online\" />\nend\n",
      "#{BADGE}/docs/README.md" => "# StatusBadge\n\nA **pill**.\n",
      "#{BADGE}/faq/FAQ.md" => "## Why?\n\nBecause.\n"
    }
    Lyn::UiRemote.fetcher = lambda do |url|
      next { status: 200, body: JSON.generate("sha" => COMMIT, "commit" => { "tree" => { "sha" => COMMIT } }) } if url.include?("/commits/")
      body = files[url[%r{/#{COMMIT}/(.+)\z}, 1]]
      body ? { status: 200, body: body } : { status: 404, body: "404: Not Found" }
    end
  end

  def shop
    write(".env", "APP_NAME=Shop\nAPP_SECRET=0123456789abcdef0123456789abcdef\n")
    app = make_app(FILES, { "name" => "Shop", "migrations" => "database/migrations", "bootstrap" => "app/boot.rb" })
    Lyn::Env.load(File.join(@dir, ".env"))
    Lyn::Db.connect(":memory:")
    Lyn::Db.connection.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, role TEXT, password TEXT)")
    [[1, "Ada", "admin"], [2, "Bob", "editor"], [3, "Cy", "viewer"]].each do |id, name, role|
      Lyn::Db.table("users").insert("id" => id, "name" => name, "email" => "#{name.downcase}@example.com", "role" => role, "password" => "x")
    end
    Lyn::Service.register("billing", "http://127.0.0.1:9", secret: "a secret of more than thirty-two characters")
    Lyn::Admin.group("Cards", icon: "tasks", order: 1, description: "Every card")
    Lyn::Admin.register("rebuild", group: "Maintenance", title: "Rebuild the index") { { ok: true } }
    Lyn::Cache.put("cards.all", [1, 2], ttl: 60)
    Lyn::Cache.put("cards.kept", [1])
    app.use { |req, next_call| next_call.call(req) }

    # A job that waits, one that failed, one that says how far it is
    Lyn::Queue.define("fails", max_attempts: 1) { |_p| raise "No paper" }
    Lyn::Queue.define("counts") { |_p, job| job.progress(50, "Half") }
    Lyn::Queue.define("waits") { |_p| nil }
    Lyn::Queue.dispatch("fails", { "n" => 1 })
    Lyn::Queue.dispatch("counts", { "n" => 2 })
    Lyn::Queue.work_all
    Lyn::Queue.dispatch("waits", { "n" => 3 }, delay: 3600)

    # Roles, a group and a permission of its own
    Lyn::Permissions.save_custom_permission("cards.print", label: "Print cards", category: "Cards", description: "On paper")
    role = Lyn::Permissions.create_role("Editors", description: "Who edit", permissions: %w[cards.view cards.print])
    Lyn::Permissions.create_user_group("Desk", description: "The desk", role_ids: [role["id"]], member_ids: ["2"])

    # Events, tasks that ran, failed and can't run, and mail
    Lyn::Live.reset! # (jobs are told of too)
    Lyn::Live.channel("orders") { true }
    Lyn::Live.channel("orders:*") { true }
    Lyn::Live.notify("orders", { "id" => 1, "note" => "</script>" })
    Lyn::Live.notify("job:17", nil)
    Lyn::Studio::ActivityStore.keep_in(app.project.config.cache_path).start
    Lyn::Schedule.cron("clean-up", "0 3 * * *", timezone: Tokyo.new) { 1 }
    Lyn::Schedule.cron("report", "0 0 31 2 *") { raise "No space left" }
    capture_io do
      Lyn::Schedule.cron("odd", "a b c d e") { 1 }
      Lyn::Schedule.tasks.first(2).each { |task| Lyn::Schedule.run_now(task) }
      Lyn::Mail.deliver(from: "Shop <shop@example.com>", to: ["Ann <ann@example.com>", "bob@example.com"], subject: "Your order", text: "It is on its way",
                        html: '<h1>Hello</h1><p><a href="https://shop.example/reset?token=abc">Choose a new password</a></p>', headers: { "Reply-To" => "Desk <desk@example.com>", "X-Order" => "7" })
      down = Object.new
      down.define_singleton_method(:deliver) { |_m| raise "smtp://app:S3cr/et@1@mail.example.com doesn't answer" }
      Lyn::Mail.use(down)
      assert_raises(RuntimeError) { Lyn::Mail.deliver(from: "shop@example.com", to: "eve@example.com", subject: "", text: "Hi") }
    end
    github

    # Requests for the profiler: a page, a server function and one that fails
    app.handle(request("GET", "/?q=1"))
    app.handle(request("POST", "/_lyn/rpc", headers: { "Content-Type" => "application/json", "X-Lyn-Rpc" => "1" }, body: JSON.generate("fn" => "save_card", "args" => ["x"])))
    app.handle(request("GET", "/api/cards"))
    app
  end

  class Tokyo
    def identifier = "Asia/Tokyo"
    def utc_to_local(time) = time + (9 * 3600)
    def local_to_utc(time) = time - (9 * 3600)
  end

  def all_answers
    app = shop
    ask = lambda do |action|
      status, data = studio(app, action)
      assert_equal 200, status, "#{action}: #{data}"
      data
    end
    actions = ["overview", "routes", "services", "middlewares", "impersonation", "db/connections", "db/tables", "db/rows?table=users&page=1", "migrations", "queue", "live", "schedules", "mail",
               "cache", "ui/catalog", "ui/remote?repo=lynjsx/php-components&branch=main"]
    answers = actions.to_h { |action| [action, ask.(action)] }
    answers["mail"]["messages"].each { |mail| answers["mail/message?id=#{mail['id']}"] = ask.("mail/message?id=#{mail['id']}") }
    refute_includes JSON.generate(answers), "S3cr"
    # With a file that doesn't compile and one that uses a component there isn't
    write("ui/components/broken.lynr", "def Broken\n  return <div>\nend\n")
    write("ui/components/lost.lynr", "def Lost\n  return <Missing title=\"x\" />\nend\n")
    %w[graph diagnostics].each { |action| answers[action] = ask.(action) }
    %w[broken lost].each { |name| File.delete(File.join(@dir, "ui/components/#{name}.lynr")) }
    %w[component/StatusBadge.lynr demo/Demo.lynr docs/README.md faq/FAQ.md].each do |file|
      action = "ui/remote/preview?file=#{BADGE}/#{file}&repo=lynjsx/php-components&branch=#{COMMIT}"
      answers[action] = ask.(action)
    end
    answers["profiler"] = ask.("profiler")

    signed_in = admin(app, "POST", "/api/dev-login", { id: "1" })
    assert_equal 200, signed_in.status, signed_in.body_string
    console = %w[schema docs rbac rbac/inspect?userId=2&check=cards.view].to_h do |action|
      res = admin(app, "GET", "/api/#{action}", cookie: cookie_of(signed_in))
      assert_equal 200, res.status, "#{action}: #{res.body_string}"
      [action, parse(res)]
    end
    { "studio" => answers, "admin" => { "dev-login" => parse(signed_in) }.merge(console) }
  end

  # What the page can show and lyn-ruby has no way to say: a channel's {id}, an event's name, a task's description, a
  # mail's copies and attachments. The cases look for them, so they are put in, as the API's document describes them
  def complete(all)
    answers = all["studio"]
    live, tasks = answers.values_at("live", "schedules").map { |data| data.values_at("channels", "tasks").compact.first }
    live.find { |c| c["name"] == "orders:*" }["name"] = "orders:{id}"
    answers["live"]["events"].find { |e| e["channel"] == "job:17" }["event"] = "finished"
    tasks[0]["description"] = "Old <files> go"
    answers.each do |action, mail|
      next unless action.start_with?("mail/message") && mail["html"]
      mail.merge!("cc" => ["cy@example.com"], "bcc" => ["di@example.com"], "recipients" => 4, "attachments" => [{ "name" => "invoice.pdf", "type" => "application/pdf", "bytes" => 23 }])
      answers["mail"]["messages"].find { |m| m["id"] == mail["id"] }["recipients"] = 4
    end
    # (each compiler has its own words for this)
    answers["diagnostics"]["problems"].each { |problem| problem["message"] = problem["message"].sub("Unclosed JSX tag <div>", "<div> is never closed:") }
    all
  end
end
