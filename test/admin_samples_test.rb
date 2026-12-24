# frozen_string_literal: true

require_relative "support/parity_app"
require "cgi"
require "digest"

# The code the Admin Console and the Studio show (lib/lyn/admin-docs.json and Lyn::PortInfo's texts) is what people
# copy first. Every sample is run here in an app of the layout `lynr new` writes, and its answer is looked at.
class AdminSamplesTest < Minitest::Test
  include ParityApp

  DOCS = Lyn::PortInfo.admin_docs["sections"]

  # What each <pre> of the Docs tab is, in the order they are shown. A new sample has to be added here, so that none
  # is shipped without having been run.
  SAMPLES = {
    "quickstart" => %i[quickstart_boot quickstart_api],
    "discovery" => %i[scope],
    "attributes" => %i[register],
    "groups" => %i[groups],
    "types" => %i[stats_shape table_shape chart_shape action],
    "fields" => %i[role_form],
    "csv" => %i[csv_import],
    "rbac" => %i[guarded_markup guarded_component inline_checks],
    "security" => %i[mounting]
  }.freeze

  def self.pre(html)
    html.scan(%r{<pre>(.*?)</pre>}m).map { |(code)| CGI.unescapeHTML(code.gsub(/<[^>]+>/, "")) }
  end

  CODE = SAMPLES.each_with_object({}) do |(section, names), all|
    codes = pre(DOCS.find { |s| s["id"] == section }["html"])
    names.each_with_index { |name, i| all[name] = codes[i].to_s }
  end.freeze

  BOOT = <<~RUBY
    Lyn::Db.connect(File.expand_path("../database/app.sqlite", __dir__))
    Lyn::Db.connection.execute("CREATE TABLE IF NOT EXISTS users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, role TEXT)")
    Lyn::Db.connection.execute("CREATE TABLE IF NOT EXISTS orders (id INTEGER PRIMARY KEY, status TEXT)")
    Lyn::Db.table("orders").insert("status" => "open")
    Lyn::Db.table("orders").insert("status" => "sent")
    module TaskBoardStore
      def self.all = (@all ||= [])
      def self.create(title, priority) = all << [title, priority]
    end
  RUBY

  def boot(*parts) = { "app/boot.rb" => [BOOT, *parts].join("\n") }

  # (each app in a folder of its own: a bootstrap is required, so the same file runs once in a process)
  def docs_app(files, **options)
    @root ||= @dir
    @dir = File.join(@root, "app#{@apps = @apps.to_i + 1}")
    make_app(files, { "bootstrap" => "app/boot.rb", "name" => "Acme" }, **options)
  end

  # The CSV sample saves to a TaskBoardStore, and examples/taskboard, which other tests run, has the real one: it is put
  # aside meanwhile (its bootstrap runs once in a process, so nothing would make it again)
  def setup
    super
    @example_store = Object.send(:remove_const, :TaskBoardStore) if Object.const_defined?(:TaskBoardStore)
  end

  def teardown
    Object.send(:remove_const, :TaskBoardStore) if Object.const_defined?(:TaskBoardStore)
    Object.const_set(:TaskBoardStore, @example_store) if @example_store
    @dir = @root if @root
    super
  end

  # Signed in as an administrator of the app (its users table makes the console ask for one)
  def as_admin(app)
    app.project.config.auth_resolver = ->(_req) { { "id" => 1, "role" => "admin" } }
    app
  end

  def schema(app)
    res = admin(as_admin(app), "GET", "/api/schema")
    assert_equal 200, res.status, res.body_string
    parse(res)
  end

  def schema_items(app) = schema(app)["items"].to_h { |i| [i["title"], i] }
  def groups = Lyn::Admin.groups.values.sort_by { |g| g["order"] }

  def call(app, method, path, body = nil, headers: {})
    h = { "Content-Type" => "application/json", "Accept" => "application/json" }.merge(headers)
    raw = body.nil? || body.is_a?(String) ? body.to_s : JSON.generate(body)
    app.handle(request(method, path, headers: h, body: raw))
  end

  def invoke(app, id, args = {})
    admin(app, "POST", "/api/invoke", { id: id, args: args })
  end

  def test_every_sample_is_known_here
    shown = DOCS.to_h { |s| [s["id"], self.class.pre(s["html"]).length] }.reject { |_, n| n.zero? }
    assert_equal SAMPLES.transform_values(&:length), shown
    CODE.each { |name, code| refute_empty code, name }
  end

  def test_the_quickstart_runs_as_it_is_written
    app = docs_app(boot(CODE[:quickstart_boot]).merge("ui/api/admin.lynr" => CODE[:quickstart_api]))
    assert_equal %w[Dashboard Users Operations], groups.map { |g| g["name"] }
    assert_equal 401, invoke(app, "admin_rpc:create_admin_user", { name: "Ada", email: "ada@example.com" }).status, "signed out"
    items = schema_items(app)
    assert_equal %w[stats table form], ["Workspace KPIs", "All Users", "Create User"].map { |t| items.fetch(t)["type"] }
    assert_equal "Fetch workspace KPI counters.", items["Workspace KPIs"]["description"]
    assert_equal %w[id name email role], items["All Users"]["columns"]

    # The form is only reached through the console
    assert_equal "admin_rpc:create_admin_user", items["Create User"]["id"]
    assert_equal 404, call(app, "POST", "/_lyn/rpc", { fn: "create_admin_user", args: ["Ada", "a@example.com"] }, headers: { "X-Lyn-Rpc" => "1" }).status
    created = invoke(app, items["Create User"]["id"], { name: " Ada ", email: "ADA@example.com" })
    assert_equal 200, created.status, created.body_string
    assert_equal({ "name" => "Ada", "email" => "ada@example.com", "id" => 1, "role" => "member" }, parse(created)["result"])
    invalid = invoke(app, items["Create User"]["id"], { name: "x", email: "no" })
    assert_equal [422, %w[email name]], [invalid.status, parse(invalid)["errors"].keys.sort]

    assert_equal({ "healthy" => true, "users" => 1, "openOrders" => 1 }, parse(call(app, "GET", "/api/admin/kpis")))
    assert_equal [["Ada"], []], %w[member admin].map { |role| parse(call(app, "GET", "/api/admin/users?role=#{role}"))["items"].map { |u| u["name"] } }
  end

  def test_the_registered_action_and_the_groups
    app = docs_app(boot(CODE[:groups], CODE[:register]))
    # (the group "Operations" is set by both; the last one counts)
    assert_equal [["Dashboard", 1], ["Users & Team", 2], ["Tasks & Audit", 3], ["Operations", 40]],
                 groups.map { |g| g.values_at("name", "order") }
    item = schema_items(app).fetch("Flush Application Cache")
    assert_equal [true, "terminal", 10, "Flush selected cache entries now?"], item.values_at("danger", "icon", "order", "confirm")
    Lyn::Cache.put("a", 1)
    dry = invoke(app, item["id"], { tag: "views", dry_run: true })
    assert_equal({ "tag" => "views", "dryRun" => true, "ok" => true }, parse(dry)["result"])
    assert_equal 1, Lyn::Cache.get("a")
    assert_equal({ "tag" => "all", "dryRun" => false, "ok" => true }, parse(invoke(app, item["id"]))["result"])
    assert_nil Lyn::Cache.get("a")
  end

  def test_the_return_shapes_are_values_the_console_gets_whole
    %i[stats_shape table_shape chart_shape].each do |name|
      value = eval(CODE[name]) # rubocop:disable Security/Eval
      app = docs_app({ "ui/api/shape.lynr" => "admin group: \"Shapes\", type: Lyn::Admin::CUSTOM\ndef admin_shape\n#{CODE[name]}\nend\n" }.merge(boot))
      as_admin(app)
      assert_equal JSON.parse(JSON.generate(value)), parse(invoke(app, "admin_rpc:admin_shape"))["result"], name
      reset_lyn!
    end
    assert_equal %w[completionPct ok totalUsers columns].sort, eval(CODE[:stats_shape]).keys.sort # rubocop:disable Security/Eval
  end

  def test_the_action_and_the_role_form
    app = docs_app(boot.merge("ui/api/ops.lynr" => CODE[:action], "ui/api/roles.lynr" => CODE[:role_form]))
    items = schema_items(app)
    action = items.fetch("Prune Live Events")
    assert_equal [true, "Prune Events"], action.values_at("danger", "submitLabel")
    assert_equal({ "ok" => true, "pruned" => 42 }, parse(invoke(app, action["id"]))["result"])

    params = items.fetch("Update Member Role")["params"].to_h { |p| [p["name"], p] }
    assert_equal ["User ID", "number", 1, "Pick an ID from the table above"], params["user_id"].values_at("label", "input", "min", "help")
    assert_equal [%w[admin Administrator], ["lead", "Team Lead"], %w[member Member]], params["role"]["options"].map { |o| o.values_at("value", "label") }
    ok = call(app, "PATCH", "/api/admin/users/7/role", { role: "lead" })
    assert_equal [200, { "user_id" => 7, "role" => "lead", "ok" => true }], [ok.status, parse(ok)]
    refused = call(app, "PATCH", "/api/admin/users/7/role", { role: "king" })
    assert_equal [422, ["role"]], [refused.status, parse(refused).dig("data", "errors")&.keys], refused.body_string
  end

  def test_the_csv_import_recipe
    app = docs_app(boot.merge("ui/api/tasks.lynr" => CODE[:csv_import]))
    item = schema_items(app).fetch("Import Tasks CSV")
    assert_equal ["import", %w[title priority column]], item.values_at("type", "columns")
    # Written by a spreadsheet: a byte order mark, Windows line endings, quotes, a comma and an accent in a field
    csv = "\uFEFFtitle,priority,column\r\n\"Fix, \"\"the\"\" café 😀\",high,todo\r\nx,low,todo\r\nShip it,,todo\r\nOdd,urgent,todo\r\n"
    send_csv = lambda do |dry_run|
      body = "--lynB\r\nContent-Disposition: form-data; name=\"dry_run\"\r\n\r\n#{dry_run}\r\n--lynB\r\n" \
             "Content-Disposition: form-data; name=\"file\"; filename=\"tasks.csv\"\r\nContent-Type: text/csv\r\n\r\n#{csv}\r\n--lynB--\r\n"
      call(app, "POST", "/api/admin/tasks/import", body.b, headers: { "Content-Type" => "multipart/form-data; boundary=lynB", "X-Lyn-Rpc" => "1" })
    end
    dry = send_csv.("true")
    assert_equal 200, dry.status, dry.body_string
    assert_equal [true, 4, 2, 2], parse(dry).values_at("dryRun", "totalRows", "imported", "skipped")
    assert_empty TaskBoardStore.all, "a dry run saves nothing"
    real = parse(send_csv.("false"))
    assert_equal [false, 2, 2], real.values_at("dryRun", "imported", "skipped")
    assert_equal [["Fix, \"the\" café 😀", "high"], ["Ship it", "medium"]], TaskBoardStore.all
    assert_equal [3, 5], real["errors"].map { |e| e["row"] }
    assert_equal 422, call(app, "POST", "/api/admin/tasks/import", {}).status
  end

  def test_the_permission_samples_render_what_is_allowed
    page = <<~LYNR
      def delete_task(id)
        { "ok" => true, "id" => id }
      end

      #{CODE[:guarded_component]}

      def Guards(task:, project_id:)
        <main>
          #{CODE[:guarded_markup].gsub(/^#.*$/, '')}
        </main>
      end

      def Index
        <Guards task={{ "id" => 7 }} project_id={3} />
      end
    LYNR
    header = "#{CODE[:inline_checks]}\ndef HeaderPage\n  <TaskHeader task={{ \"title\" => \"Ship\" }} />\nend\n"
    header = header.gsub("onClick={open_create}", "onClick={-> { puts 1 }}").gsub("onClick={open_columns}", "onClick={-> { puts 2 }}")
    app = docs_app(boot.merge("ui/pages/index.lynr" => page, "ui/pages/header_page.lynr" => header))
    seen = lambda do |*permissions|
      app.project.config.auth_resolver = ->(_req) { { "id" => 1, "role" => "x", "permissions" => permissions } }
      %w[/ /header-page].map { |path| call(app, "GET", path, headers: { "Accept" => "text/html" }).then { |r| assert_equal(200, r.status, "#{path} #{r.body_string[0, 400]}"); r.body_string[%r{<(main|header) .*</\1>}m] } }.join
    end
    nothing = seen.call
    ["Delete Task", "class=\"card\"", "New Task", "Export CSV", "Configure Columns"].each { |text| refute_includes nothing, text }
    assert_includes nothing, "Read-only"
    assert_includes nothing, "Ship"
    everything = seen.call("tasks.*", "analytics.view", "board.manage")
    ["Delete Task", "class=\"card\"", "New Task", "Export CSV", "Configure Columns"].each { |text| assert_includes everything, text }
    refute_includes everything, " permission="
    assert_equal ["Analytics", "View Sprint Analytics"], Lyn::Permissions.discover_in_project(app.project).find { |p| p["key"] == "analytics.view" }.values_at("category", "label")
  end

  # The app.admin(...) lines: `app` is the Lyn::Http::App of the app's server.rb
  def test_the_ways_to_mount_the_console
    ENV["APP_ENV"] = "production"
    ENV["LYN_APP_SECRET"] = "a-secret-of-this-test-0123456789"
    options = CODE[:mounting].split(/^# Option \d: .*\n/).reject(&:empty?)
    assert_equal 4, options.length
    mounted = lambda do |code|
      app = docs_app(boot, hot: false)
      eval(code, binding) # rubocop:disable Security/Eval
      app
    end

    app = mounted.(options[0])
    assert_equal 403, admin(app, "GET", "").status, "another Host"
    page = admin(app, "GET", "/login", host: "admin.acme.com")
    assert_equal 200, page.status
    assert_includes page.body_string, "Acme Admin"
    assert_equal 401, admin(app, "GET", "/api/schema", host: "admin.acme.com").status

    ENV["LYN_ADMIN_HOSTS"] = HOST
    app = mounted.(options[1])
    guest = admin(app, "GET", "", headers: { "Accept" => "text/html" })
    assert_equal [302, Lyn::Auth.login_redirect], [guest.status, guest.headers["location"].to_s[/\A[^?]+/]]

    accounts = Object.const_set(:AdminAccount, Module.new)
    accounts.define_singleton_method(:authenticate) { |email, pw| pw == "right" ? { "id" => 5, "email" => email } : nil }
    app = mounted.(options[2])
    at = ->(path, body) { app.handle(request("POST", "/internal/admin#{path}", headers: { "X-Lyn-Admin" => "1", "Content-Type" => "application/json" }, body: JSON.generate(body))) }
    assert_equal [200, 401], %w[right wrong].map { |pw| at.("/api/login", { email: "a@b.co", password: pw }).status }
    assert_equal 404, admin(app, "GET", "").status, "not at the usual place"

    # The command in the comment makes the hash (run here in this process), and .env takes it in single quotes
    command = options[3][/puts (Lyn::Auth\.hash_password\("secret"\))/, 1]
    hash = eval(command) # rubocop:disable Security/Eval
    assert_equal options[3][/='(pbkdf2\$\d+)\$/, 1], hash[/\Apbkdf2\$\d+/], "the hash in the sample looks like the ones hash_password makes"
    write(".env", options[3].scan(/^#   (LYN_ADMIN_\w+=\S+)/).flatten.join("\r\n").sub(/'pbkdf2[^']*'/, "'#{hash}'"))
    Lyn::Env.load(File.join(@dir, ".env"))
    app = mounted.(options[3])
    assert_equal [401, 200], %w[wrong secret].map { |pw| admin(app, "POST", "/api/login", { email: "ops@acme.com", password: pw }).status }
  ensure
    Object.send(:remove_const, :AdminAccount) if Object.const_defined?(:AdminAccount)
  end

  def test_the_scope_of_the_discovery
    hidden, off, all = CODE[:scope].split(/^# \d\. .*\n/).reject(&:empty?)
    files = { "ui/api/hooks.lynr" => hidden,
              "ui/api/more.lynr" => "route \"/api/admin/guessed\"\ndef guessed\n  {}\nend\n\nroute \"/api/plain\"\ndef plain\n  {}\nend\n" }
    paths = lambda do |code|
      app = docs_app(boot.merge(files))
      eval(code, binding) # rubocop:disable Security/Eval
      schema(app)["items"].map { |i| i["path"] }.sort
    end
    assert_equal ["/api/admin/guessed"], paths.("app.admin")
    assert_equal [], paths.(off)
    assert_equal ["/api/admin/guessed", "/api/plain"], paths.(all)
  end

  # The page fills the snippet of a tab with the group's own name (admin.html: groupFill)
  def test_the_snippet_of_a_tab_works_for_any_group_name
    ["Users", "Café & <b>\"quoted\"</b> 😀", "Q1 / 2026"].each do |name|
      slug = Lyn::AdminPanel.new(make_app.project).send(:slugify, name)
      reset_lyn!
      fill = { "name" => name, "nameJson" => JSON.generate(name), "iconJson" => '"users"', "descriptionJson" => '""', "order" => "3",
               "nextOrder" => "20", "slug" => slug, "slugIdent" => slug.gsub(/[^a-z0-9]+/i, "_") }
      code = Lyn::PortInfo.admin_text["groupSnippet"].gsub(/\{(\w+)\}/) { fill.fetch(Regexp.last_match(1)) }
      group, item = code.split(/^# Add another .*\n/)
      app = docs_app(boot(group).merge("ui/api/panel.lynr" => item))
      assert_includes groups.map { |g| g.values_at("name", "order") }, [name, 3]
      assert_equal [name, "table"], schema_items(app).fetch("New Panel").values_at("group", "type")
      assert_equal({ "items" => [] }, parse(call(app, "GET", "/api/admin/#{slug}/example")))
      reset_lyn!
    end
  end

  def test_the_first_steps_of_an_empty_console
    app = docs_app(boot.merge("ui/api/users.lynr" => Lyn::PortInfo.admin_text["emptyCode"]))
    assert_equal ["All Users", "Import Users CSV"], schema_items(app).keys.sort
    assert_equal({ "items" => [] }, parse(call(app, "GET", "/api/admin/users")))
  end

  # The lines inside the Studio's hints
  def test_the_studio_hints_run
    code = Lyn::PortInfo.studio_text.transform_values { |html| html.scan(%r{<code>(.*?)</code>}m).map { |(c)| CGI.unescapeHTML(c) } }
    app = docs_app({ "app/boot.rb" => "#{code['dbNotConnected'].grep(/connect/).first}\n#{code['servicesEmpty'].first}\n" })
    assert_path_exists File.join(@dir, "database"), "the hint's database is in the app, wherever lynr was started"
    assert Lyn::Db.connected?
    assert Lyn::Service.registry.key?("billing")
    key = "k"
    seconds = 60
    assert_equal :slow, eval(code["cacheEmpty"].first.sub("{ ... }", "{ :slow }"), binding.tap { |b| b.local_variables.include?(:key) && [key, seconds] }) # rubocop:disable Security/Eval
    assert_equal :slow, Lyn::Cache.get("k")
    eval(code["middlewareEmpty"].first.sub("...", "next_fn.call(req).tap { |r| r.headers['x-sample'] = '1' }"), binding) # rubocop:disable Security/Eval
    assert_equal "1", call(app, "GET", "/").headers["x-sample"]

    Lyn::Queue.define("job_name") { |_payload, job| job.progress(40, "msg") }
    eval(code["queueEmpty"].first.sub("{ ... }", "{ \"a\" => 1 }")) # rubocop:disable Security/Eval
    assert_equal 1, Lyn::Queue.stats["queued"]
    eval(code["accountsEmpty"].last.sub("[...]", "[{ \"id\" => limit, \"name\" => \"Zoe\" }]")) # rubocop:disable Security/Eval
    assert_equal [{ "id" => 50, "name" => "Zoe" }], Lyn::Auth.impersonatable_accounts
    Lyn::Auth.configure(users_provider: -> { [{ "id" => 9, "name" => "All of them" }] })
    assert_equal [9], Lyn::Auth.impersonatable_accounts.map { |a| a["id"] }, "a provider without the limit"

    # Activity: a channel, an event, a task and a mail
    eval(code["liveEmpty"].first) # rubocop:disable Security/Eval
    assert Lyn::Live.authorized?("orders", user: { "id" => 1 })
    refute Lyn::Live.authorized?("orders", user: nil)
    eval(code["liveEventsEmpty"].first) # rubocop:disable Security/Eval
    assert_equal({ "id" => 1 }, Lyn::Live.recent_events.first["payload"].transform_keys(&:to_s))
    cleaned = 0
    define_singleton_method(:clean_up) { cleaned += 1 }
    eval(code["schedulesEmpty"].first, binding) # rubocop:disable Security/Eval
    assert_equal ["clean-up"], Lyn::Schedule.run_due!(Time.new(2026, 1, 1, 3, 0))
    assert_equal 1, cleaned
    %w[FileStore RedisStore].each { |store| assert Lyn::Cache.const_defined?(store) && code["schedulesNote"].join(" ").include?(store) }
    assert_empty code["schedulesNote"].grep(/lynr /).map { |c| c.delete_prefix("lynr ") } - %w[schedule:work schedule:run]
    sent = Lyn::Mail.use(Lyn::Mail::ArrayDriver.new)
    eval(code["mailEmpty"].first.sub("to: ...", 'to: "a@example.com"').sub("subject: ...", 'subject: "Hi"').sub("html: ...", 'html: "<b>x</b>"')) # rubocop:disable Security/Eval
    assert_equal ["Hi"], sent.sent.map(&:subject)
    assert_respond_to Lyn::Mail, :queue

    bundle = JSON.parse(Lyn::PortInfo.studio_text["bundlePlaceholder"])
    assert_equal %w[lyn-ui/v1 MyCard], bundle.values_at("schema", "name")
  end

  def test_the_texts_name_the_layout_and_the_names_of_this_version
    texts = [JSON.generate(DOCS), *Lyn::PortInfo.studio_text.values, *Lyn::PortInfo.admin_text.values].join("\n")
    refute_match(/(?<!\w)bootstrap\.rb|db\/migrate|ui\/Pages|Untrusted Host/, texts)
    assert_includes texts, "app/boot.rb"
    assert_includes texts, "first 5 rows"
    assert_includes texts, "&lt;name&gt; Admin"
    # The key and tab names mentioned in the hints exist
    texts.scan(/Lyn::Admin::([A-Z]+)/).flatten.uniq.each { |c| assert Lyn::Admin.const_defined?(c), c }
    texts.scan(/Lyn::(Auth|Admin|Permissions|Cache|Db|Env|Queue|Service|Middleware)\.([a-z_]+\??)/).uniq.each do |mod, name|
      assert_respond_to Lyn.const_get(mod), name, "Lyn::#{mod}.#{name}"
    end
  end
end
