# frozen_string_literal: true

require_relative "support/parity_app"
require_relative "support/api_shapes"
require_relative "../lib/lyn/cli"

# Studio's CRUD generator and UI kit write into the developer's project: what they write must work there, whatever the
# tables are called, and nothing may be left half done. (Also `lynr make:crud` and `lynr ui:add`, the same code.)
class StudioGeneratorsTest < Minitest::Test
  include ParityApp

  SHA = "b" * 40

  def app_with(*sql, config: {}, files: {})
    app = make_app(files, { "database" => "data/app.sqlite" }.merge(config))
    FileUtils.mkdir_p(File.join(@dir, "data"))
    sql.each { |q| Lyn::Db.connection.execute(q) }
    app
  end

  def crud(app, body)
    studio(app, "ui/crud", body)
  end

  def tree
    Dir.glob("**/*", base: @dir).select { |f| File.file?(File.join(@dir, f)) && !f.start_with?("data/") }.sort
  end

  def rpc(app, fn, *args)
    res = app.handle(request("POST", "/_lyn/rpc", headers: { "Content-Type" => "application/json", "X-Lyn-Rpc" => "1" }, body: JSON.generate({ "fn" => fn, "args" => args })))
    [res.status, JSON.parse(res.body_string)]
  end

  # --- CRUD ---------------------------------------------------------------------------------------------------------------

  def test_a_table_that_is_there_is_used_as_it_is
    names = { "data" => %w[data Data /data], "people" => %w[people People /people], "Guests" => %w[guests Guests /guests], "user_info" => %w[user_info UserInfo /user-info],
              "news" => %w[news News /news], "orderLines" => %w[order_lines OrderLines /order-lines], "category" => %w[category Category /category] }
    app = app_with(*names.keys.map { |t| "CREATE TABLE \"#{t}\" (id INTEGER PRIMARY KEY, title TEXT NOT NULL, fullName TEXT)" })
    names.each do |table, (file, component, route)|
      status, res = crud(app, { model: table })
      assert_equal 200, status, "#{table}: #{res}"
      assert_equal [true, "ui/pages/#{file}.lynr", component, table, route], res.values_at("ok", "path", "component", "table", "route")
      Lyn::Db.table(table).insert("title" => "Row of #{table}", "fullName" => "Ada \u{1F600}")
      page = app.handle(request("GET", route))
      assert_equal 200, page.status, table
      assert_includes page.body_string, "Row of #{table}"
      assert_includes page.body_string, "Ada \u{1F600}"
    end
    assert_empty Dir.glob("**/*_create_*", base: @dir), "no second migration for a table that is there"
    assert_equal names.keys.sort, Lyn::Db.connection.tables.reject { |t| t.start_with?("_lyn", "sqlite_") }.sort
    assert_empty app.project.check!

    status, saved = rpc(app, "save_user_info", 0, { "title" => "New", "fullName" => "Bo" })
    assert_equal [200, 2], [status, saved["result"]]
    assert_equal [200, true], rpc(app, "delete_user_info", 1).then { |s, r| [s, r["result"]] }
    assert_equal ["New"], Lyn::Db.table("user_info").get.map { |r| r["title"] }
  end

  def test_every_form_of_the_page_compiles_and_keeps_its_guard
    app = app_with("CREATE TABLE tasks (id INTEGER PRIMARY KEY, name TEXT NOT NULL)")
    [[false, false], [true, false], [false, true], [true, true]].each do |auth, virtual|
      status, res = crud(app, { model: "Task", auth: auth, virtual: virtual, force: true })
      assert_equal 200, status, res.to_s
      assert_equal auth ? 401 : 200, app.handle(request("GET", "/tasks")).status, res["mode"]
      assert_equal auth ? 401 : 422, rpc(app, "save_task", *(virtual ? [{}] : [0, {}]))[0]
      assert_empty app.project.check!
    end
  end

  def test_a_model_finds_its_table
    app = app_with("CREATE TABLE person (id INTEGER PRIMARY KEY, name TEXT)", "CREATE TABLE staff_members (id INTEGER PRIMARY KEY, name TEXT)",
                   "CREATE TABLE tasks (id INTEGER PRIMARY KEY, name TEXT)")
    Object.const_set(:ParityColleague, Class.new(Lyn::Db::Model) { table_name "staff_members" })
    assert_equal ["person", "ui/pages/persons.lynr"], crud(app, { model: "Person" })[1].values_at("table", "path")
    assert_equal "staff_members", crud(app, { model: "ParityColleague" })[1]["table"]
    assert_equal "tasks", crud(app, { model: "Task" })[1]["table"]
    assert_equal 1, Lyn::Db.connection.tables.count { |t| t.start_with?("person") }
  ensure
    Object.send(:remove_const, :ParityColleague) if Object.const_defined?(:ParityColleague)
  end

  def test_a_new_table_and_its_migration_go_where_lyn_json_says
    app = app_with(config: { "sources" => ["web"], "pages" => "web/pages", "components" => "web/parts", "migrations" => "sql" },
                   files: { "ui/pages/index.lynr" => nil, "web/pages/index.lynr" => INDEX })
    status, res = crud(app, { model: "BlogPost", fields: "title:string,done:boolean", virtual: true })
    assert_equal [200, "web/pages/blog_posts.lynr", "blog_posts", "VirtualList"], [status, *res.values_at("path", "table"), res["mode"][/\A\w+/]]
    assert_equal ["lyn.json", "web/pages/blog_posts.lynr", "web/pages/index.lynr", "web/parts/virtual_list.lynr"], tree.reject { |f| f.start_with?("sql/") }
    assert_equal 1, Dir.glob("sql/*_create_blog_posts.rb", base: @dir).length
    assert_equal 200, app.handle(request("GET", "/blog-posts")).status
    _, res = crud(app, { model: "press_release", fields: "title:string" })
    assert_equal "press_release", res["table"], "a table's name is not made plural"
    assert_empty app.project.check!
    fresh = Lyn::Http::App.from_config(@dir)
    assert_equal 200, fresh.handle(request("GET", "/press-release")).status, "after a restart"
    out, err, status = run_lynr("check", @dir)
    assert status.success?, out + err
    out, = run_lynr("migrate", @dir)
    assert_includes out, "Nothing to migrate", "the generator ran its migrations"
  end

  def test_tables_that_a_page_cannot_be_made_for
    app = app_with("CREATE TABLE no_id (code TEXT, name TEXT)", "CREATE TABLE blob_id (id BLOB PRIMARY KEY, name TEXT)", "CREATE TABLE typeless (id PRIMARY KEY, name TEXT)",
                   "CREATE TABLE texts (id INTEGER, lang TEXT, name TEXT, PRIMARY KEY (id, lang))", 'CREATE TABLE "order items" (id INTEGER PRIMARY KEY, name TEXT)',
                   'CREATE TABLE "日本" (id INTEGER PRIMARY KEY, name TEXT)', %(CREATE TABLE "x""; DROP TABLE tasks; --" (id INTEGER PRIMARY KEY, name TEXT)),
                   "CREATE TABLE only_id (id INTEGER PRIMARY KEY)", "CREATE TABLE tasks (id INTEGER PRIMARY KEY, name TEXT)")
    before = tree
    { "no_id" => "no id column", "blob_id" => "neither a whole number nor text (BLOB)", "typeless" => "(it has no type)", "texts" => "can have the same id (its key is id, lang)", "order items" => "can't name", "日本" => "can't name", 'x"; DROP TABLE tasks; --' => "can't name",
      "only_id" => "no columns to show", "missing_one" => "There is no table missing_one", "Missing" => "There is no table missings", "../x" => "CamelCase",
      "Task\nputs 1" => "CamelCase", "sqlite master" => "CamelCase" }.each do |model, message|
      status, res = crud(app, { model: model })
      assert_equal 422, status, "#{model}: #{res}"
      assert_includes res["error"], message, model
    end
    assert_equal before, tree
    assert_includes Lyn::Db.connection.tables, "tasks"
  end

  # A new row gets an id in each kind of table: the database's, the next number, the column's default, or a UUID
  def test_ids_of_every_kind
    tables = { "counted" => "(id INTEGER PRIMARY KEY, name TEXT)", "uncounted" => "(id INT PRIMARY KEY, name TEXT)",
               "no_rowids" => "(id INTEGER PRIMARY KEY, name TEXT) WITHOUT ROWID", "text_ids" => "(id TEXT PRIMARY KEY, name TEXT)",
               "text_no_rowids" => "(id VARCHAR(36) NOT NULL, name TEXT, PRIMARY KEY (id)) without rowid",
               "own_ids" => "(id TEXT PRIMARY KEY DEFAULT ('n-' || lower(hex(randomblob(4)))), name TEXT)" }
    app = app_with(*tables.map { |name, rest| "CREATE TABLE #{name} #{rest}" })
    uuid = /\A\h{8}-\h{4}-4\h{3}-[89ab]\h{3}-\h{12}\z/
    given = { "counted" => [1, 2], "uncounted" => [1, 2], "no_rowids" => [1, 2], "text_ids" => [uuid] * 2, "text_no_rowids" => [uuid] * 2, "own_ids" => [/\An-\h{8}\z/] * 2 }
    tables.each_key do |table|
      one = Lyn::Db.singular(table)
      status, res = crud(app, { model: table })
      assert_equal 200, status, res.to_s
      none = given[table][0] == 1 ? 0 : ""
      %w[Ann Bo].each { |name| assert_equal 200, rpc(app, "save_#{one}", none, { "name" => name })[0], table }
      rows = Lyn::Db.table(table).order_by("name").get
      given[table].zip(rows) { |id, row| assert_operator id, :===, row["id"], table }
      assert_equal %w[Ann Bo], rows.map { |r| r["name"] }

      ids = rows.map { |r| r["id"] }
      assert_equal 200, rpc(app, "save_#{one}", ids[1], { "name" => "Bea" })[0]
      assert_equal %w[Ann Bea], Lyn::Db.table(table).order_by("name").get.map { |r| r["name"] }, table
      assert_equal 200, rpc(app, "delete_#{one}", ids[0])[0]
      [none, "missing", nil, { "a" => 1 }].each { |id| rpc(app, "delete_#{one}", id) }
      assert_equal [[ids[1], "Bea"]], rpc(app, "list_#{table}", "Be")[1]["result"]["items"].map { |r| r.values_at("id", "name") }, table

      status, res = crud(app, { model: table, virtual: true, force: true })
      assert_equal 200, status, res.to_s
      assert_equal 200, rpc(app, "save_#{one}", { "name" => "Cy" })[0], table
      assert_equal 2, Lyn::Db.table(table).get.map { |r| r["id"] }.compact.uniq.length, table
      assert_empty app.project.check!
    end
    assert_empty tree.grep(/migrations/), "no migration for a table that is there"
  end

  # A Rails app's connection (ActiveRecord): its adapter says what the columns are, here PostgreSQL's
  class RailsConnection
    Column = Struct.new(:name, :type, :null, :default, :default_function)

    attr_reader :asked

    def initialize(tables)
      @tables = tables.transform_values { |columns| columns.map { |c| Column.new(*c) } }
      @asked = []
    end

    def adapter_name = "PostgreSQL"
    def tables = @tables.keys
    def table_exists?(name) = @tables.key?(name)
    def columns(name) = @tables.fetch(name)
    def primary_keys(name) = name == "links" ? %w[id kind] : ["id"]
    def quote_column_name(name) = "\"#{name}\""
    def quote(value) = "'#{value}'"

    def exec_query(sql)
      @asked << sql
      [{ "n" => 0 }]
    end
  end

  def test_the_table_of_a_rails_app
    app = make_app
    rest = [["title", :string, false, nil, nil], ["notes", :text, true, nil, nil], ["price", :decimal, false, "0", nil], ["active", :boolean, false, "f", nil],
            ["due", :date, true, nil, nil], ["seen_at", :datetime, true, nil, nil], ["api_token", :string, true, nil, nil]]
    Lyn::Db.connect(native: RailsConnection.new("tasks" => [["id", :integer, false, nil, "nextval('tasks_id_seq')"], *rest],
                                                "parcels" => [["id", :uuid, false, nil, "gen_random_uuid()"], *rest], "notes" => [["id", :string, false, nil, nil], *rest],
                                                "links" => [["id", :integer, false, nil, nil], ["kind", :string, false, nil, nil]], "blobs" => [["id", :binary, false, nil, nil], *rest]))
    %w[tasks parcels notes].each do |table|
      status, data = studio(app, "ui/crud", { model: table })
      assert_equal [200, table, "/#{table}"], [status, *data.values_at("table", "route")], data.to_s
      page = read(data["path"])
      %w[title notes price active due].each { |name| assert_includes page, name }
      assert_equal ["# Left out, as they hold secrets, rights or no text: api_token."], page.lines.grep(/api_token/).map(&:strip), "a secret isn't shown"
      assert_equal table == "notes", page.include?("SecureRandom.uuid"), "only an id that nobody else makes"
      assert_equal 200, app.handle(request("GET", data["route"])).status
    end
    assert_empty Dir.glob("**/migrations/*", base: @dir), "the tables are there already"
    { "links" => /same id/, "blobs" => /neither a whole number nor text/ }.each do |table, why|
      status, data = studio(app, "ui/crud", { model: table })
      assert_equal [422, true], [status, data["error"].match?(why)], data.to_s
    end
    refute Lyn::Db.connection.native.asked.any? { |sql| sql.match?(/INSERT|UPDATE|DELETE|CREATE/i) }
  end

  # The same in the browser: New, Edit and Delete of rows whose ids are text
  def test_text_ids_in_the_page
    skip "node not found" unless system("node", "--version", out: File::NULL, err: File::NULL)
    app = app_with("CREATE TABLE tags (id TEXT PRIMARY KEY, name TEXT NOT NULL)", "INSERT INTO tags VALUES ('it''s \"a\" </b>', 'Old'), ('0', 'Zero')")
    assert_equal 200, crud(app, { model: "tags" })[0]
    browser = Lyn::Testing::Browser.new(app, "/tags")
    names = -> { Lyn::Db.table("tags").order_by("name").get.map { |r| r["name"] } }
    browser.click("New tag").assert_see("New tag").fill("form input", "Fresh").click("Save").assert_see("Fresh")
    assert_equal %w[Fresh Old Zero], names.call
    [["it's \"a\" </b>", "Old", "Older"], ["0", "Zero", "Nil"]].each do |id, was, now|
      row = browser.all("tbody tr").index { |tr| tr.text.include?(was) }
      browser.click("tbody tr button", text: "Edit", index: row).assert_see("Edit tag ##{id}").fill("form input", now).click("Save").assert_see(now)
      assert_equal now, Lyn::Db.table("tags").where("id", id).first["name"]
    end
    row = browser.all("tbody tr").index { |tr| tr.text.include?("Nil") }
    browser.click("tbody tr button", text: "Delete", index: row).click("Really delete?")
    assert_equal %w[Fresh Older], names.call
  ensure
    browser&.close
  end

  def test_a_name_that_is_taken_or_means_something_gets_a_page_of_its_own
    app = app_with("CREATE TABLE layout (id INTEGER PRIMARY KEY, name TEXT)", "CREATE TABLE \"index\" (id INTEGER PRIMARY KEY, name TEXT)", "CREATE TABLE badge (id INTEGER PRIMARY KEY, name TEXT)",
                   files: { "ui/components/badge.lynr" => "def Badge\n  <b>badge</b>\nend\n" })
    %w[layout index badge].each do |table|
      status, res = crud(app, { model: table })
      assert_equal [200, "ui/pages/#{table}_page.lynr", "#{table.capitalize}Page", "/#{table}-page"], [status, *res.values_at("path", "component", "route")], res.to_s
      assert_equal 200, app.handle(request("GET", "/#{table}-page")).status
    end
    assert_includes app.handle(request("GET", "/")).body_string, "Home"
    assert_empty app.project.check!
  end

  def test_nothing_is_left_when_a_step_fails
    app = app_with("CREATE TABLE tasks (id INTEGER PRIMARY KEY, name TEXT)")
    before = tree
    broken = Lyn::Db::Migrator.instance_method(:run)
    Lyn::Db::Migrator.define_method(:run) { |*| raise Lyn::Db::Error, "disk full" }
    status, res = crud(app, { model: "Note", fields: "text:string", virtual: true })
    assert_equal [422, "disk full"], [status, res["error"]]
    assert_equal before, tree
    refute Lyn::Db.table_exists?("notes")
    Lyn::Db::Migrator.define_method(:run, broken)

    write("ui/pages/tasks.lynr", "# mine\ndef Tasks\n  <p>mine</p>\nend\n")
    assert_equal 422, crud(app, { model: "Task" })[0]
    assert_includes read("ui/pages/tasks.lynr"), "mine"
    assert_equal 200, crud(app, { model: "Task", force: true })[0]
    refute_includes read("ui/pages/tasks.lynr"), "# mine"
  ensure
    Lyn::Db::Migrator.define_method(:run, broken) if broken
  end

  # "Overwrite" while the app has the page loaded, and names that make trouble: a table with a space, very many columns
  # with long names, more rows than a page shows
  def test_overwrite_and_a_table_of_many_long_columns
    names = (1..300).map { |i| "a_rather_long_name_of_a_column_that_goes_on_and_on_#{i}" }
    app = app_with("CREATE TABLE wide (id INTEGER PRIMARY KEY, #{names.map { |n| "#{n} TEXT" }.join(', ')})", "CREATE TABLE \"my table\" (id INTEGER PRIMARY KEY, a TEXT)")
    101.times { |i| Lyn::Db.table("wide").insert(names.first => "first #{i}", names.last => "last #{i}") }
    [false, true, false].each_with_index do |virtual, i|
      status, res = crud(app, { model: "wide", virtual: virtual, force: i.positive? })
      assert_equal [200, true], [status, res["ok"]], res.to_s
      page = app.handle(request("GET", "/wide"))
      assert_equal 200, page.status
      assert_includes page.body_string, "last 100"
      refute_includes page.body_string, "last 1<" unless virtual
    end
    list = rpc(app, "list_wide", "last 1", names.last, "asc", 99)[1]["result"]
    assert_equal [12, 1, "last 1"], [list["total"], list["page"], list["items"][0][names.last]]
    assert_equal 200, rpc(app, "save_wide", 1, names.to_h { |n| [n, "x"] })[0]
    assert_equal ["x"], Lyn::Db.table("wide").where("id", 1).first.values_at(*names).uniq
    status, res = crud(app, { model: "my table" })
    assert_equal 422, status
    assert_match(/my table/, res["error"])
  end

  def test_the_same_page_twice_at_once
    app = app_with
    answers = 4.times.map { Thread.new { crud(app, { model: "Note", fields: "text:string" }) } }.map(&:value)
    assert_equal [200, 422, 422, 422], answers.map(&:first).sort, answers.to_s
    assert_equal 1, Dir.glob("database/migrations/*_create_notes.rb", base: @dir).length
    assert_empty app.project.check!
  end

  def test_make_crud_uses_the_table_too
    app_with("CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT)")
    code = nil
    out, err = capture_io { code = Lyn::Cli.run(["make:crud", "people", "--virtual", @dir]) }
    assert_equal 0, code, err
    assert_includes out, "/ui/pages/people.lynr\n"
    assert_includes out, "Open http://127.0.0.1:8080/people"
    capture_io { assert_equal 1, Lyn::Cli.run(["make:crud", "robots", @dir]) }
  end

  # --- UI kit and bundles -------------------------------------------------------------------------------------------------

  def bundle(name, source)
    { bundle: JSON.generate({ "schema" => "lyn-ui/v1", "name" => name, "source" => source }) }
  end

  def test_installing_twice_at_once_and_with_force
    app = make_app
    answers = 6.times.map { Thread.new { studio(app, "ui/add", { name: "Pagination" }) } }.map(&:value)
    assert_equal [200, 422, 422, 422, 422, 422], answers.map(&:first).sort
    File.write(File.join(@dir, "ui/components/Pagination.lynr"), "def Pagination\n  <i>mine</i>\nend\n")
    status, res = studio(app, "ui/add", { name: "Pagination" })
    assert_equal [422, true], [status, res["error"].include?("already exists")]
    assert_includes read("ui/components/Pagination.lynr"), "mine"
    assert_equal 200, studio(app, "ui/add", { name: "Pagination", force: true })[0]
    refute_includes read("ui/components/Pagination.lynr"), "<i>mine</i>"
    assert_equal ["Pagination.lynr"], Dir.children(File.join(@dir, "ui/components")), "no temporary files"
  end

  def test_installs_stay_in_the_components_folder
    app = make_app
    outside = write("outside.lynr", "secret")
    FileUtils.mkdir_p(File.join(@dir, "ui/components"))
    File.symlink(outside, File.join(@dir, "ui/components/Linked.lynr"))
    File.symlink(File.join(@dir, "not_there.lynr"), File.join(@dir, "ui/components/Dangling.lynr"))
    %w[Linked Dangling].each do |name|
      [false, true].each do |force|
        status, res = studio(app, "ui/install", bundle(name, "def #{name}\n  <b>x</b>\nend\n").merge(force: force))
        assert_equal [422, true], [status, res["error"].include?("symbolic link")], res.to_s
      end
    end
    assert_equal "secret", File.read(outside)
    refute File.exist?(File.join(@dir, "not_there.lynr"))
    ["../Evil", "..\\Evil", "a/b", "/etc/passwd", "", "123", "\u{1F600}", "."].each do |name|
      assert_equal 422, studio(app, "ui/install", bundle(name, "def Evil\n  <b>x</b>\nend\n"))[0], name.inspect
    end
    assert_empty Dir.glob("**/*vil*", base: @dir)
  end

  def test_an_install_that_would_break_the_app_is_not_kept
    counter = "def add_one(n)\n  n + 1\nend\n\ndef %s\n  n = state(0)\n  <button onClick={-> { n = add_one(n) }}>{n}</button>\nend\n"
    app = make_app({ "ui/pages/index.lynr" => counter % "Index" })
    before = tree
    status, res = studio(app, "ui/install", bundle("Clicker", counter % "Clicker"))
    assert_equal 422, status, res.to_s
    assert_includes res["error"], "was not kept: "
    assert_includes res["error"], "add_one() is also a server function"
    assert_equal before, tree
    write("ui/components/Clicker.lynr", "def Clicker\n  <b>mine</b>\nend\n")
    assert_equal 422, studio(app, "ui/install", bundle("Clicker", counter % "Clicker").merge(force: true))[0]
    assert_equal "def Clicker\n  <b>mine</b>\nend\n", read("ui/components/Clicker.lynr")
    assert_equal 200, app.handle(request("GET", "/")).status

    ["{", "[]", "null", '"x"', '{"schema":"lyn-ui/v1","name":"A"}', '{"schema":"lyn-ui/v1","name":"A","source":"def A"}', '{"schema":"lyn-ui/v2","name":"A","source":"x"}'].each do |raw|
      assert_equal 422, studio(app, "ui/install", { bundle: raw })[0], raw
    end
    write("ui/pages/broken.lynr", "def Broken\n  <p>\nend\n")
    assert_equal 200, studio(app, "ui/add", { name: "Pagination" })[0], "a mistake elsewhere doesn't stop an install"
  end

  def test_export_reads_only_the_apps_components
    app = make_app({ "ui/components/card.lynr" => "def Card(children: nil)\n  <div>{children} \u{1F600} </div>\nend\n", ".env" => "APP_KEY=abc\n", "ui/notes.txt" => "x" })
    outside = File.join(File.dirname(@dir), "#{File.basename(@dir)}-outside.lynr")
    File.write(outside, "def Outside\n  <b>x</b>\nend\n")
    File.symlink(outside, File.join(@dir, "ui/linked.lynr"))
    status, res = studio(app, "ui/export", { file: "ui/components/card.lynr", author: "Ada", name: "Nice Card" })
    assert_equal [200, "NiceCard", "Ada", ["Card"]], [status, *res["bundle"].values_at("name", "author", "components")]
    assert_equal read("ui/components/card.lynr"), res["bundle"]["source"]
    [".env", "ui/notes.txt", "/etc/passwd", "ui/../.env", "ui/linked.lynr", outside, "ui/components/none.lynr", "ui/components", "ui/components/card.lynr\0.txt"].each do |file|
      status, res = studio(app, "ui/export", { file: file })
      assert_includes [400, 404, 422], status, file
      refute_match(/APP_KEY|Outside/, res.to_s)
    end
  ensure
    FileUtils.rm_f(outside)
  end

  # --- The online explorer: GitHub as it is on a bad day -------------------------------------------------------------------

  BADGE = "def Badge(text: \"\")\n  <span>{text}</span>\nend\n"

  # url part => what is answered ({status:, body:}, or an exception)
  def github(answers)
    @asked = []
    Lyn::UiRemote.fetcher = lambda do |url|
      @asked << url
      _, answer = answers.find { |part, _| url.include?(part) }
      raise answer if answer.is_a?(Exception)
      answer || { status: 404, body: "" }
    end
  end

  def ok(body)
    { status: 200, body: body.is_a?(String) ? body : JSON.generate(body) }
  end

  def works
    { "/commits/main" => ok({ "sha" => SHA }), "registry.json" => { status: 404, body: "" },
      "/git/trees/" => ok({ "tree" => [{ "path" => "components/Data/Badge/component/Badge.lynr", "type" => "blob" }] }), "Badge.lynr" => ok(BADGE) }
  end

  def explore(app, query = "")
    res = app.handle(request("GET", "/_lyn/studio/api/ui/remote?refresh=1#{query}", headers: { "X-Lyn-Studio" => "1" }))
    [res.status, JSON.parse(res.body_string)]
  end

  def test_github_that_does_not_answer_as_it_should
    app = make_app
    junk = { "not JSON" => ok("<html>"), "a list" => ok("[]"), "null" => ok("null"), "no sha" => ok({ "sha" => 7 }), "a short sha" => ok({ "sha" => "abc" }), "an error" => { status: 500, body: "" } }
    junk.each do |what, answer|
      github(works.merge("/commits/main" => answer))
      status, res = explore(app)
      assert_equal 422, status, what
      assert_includes res["error"], "Could not resolve lynjsx/ruby-components@main", what
    end
    github(works.merge("/commits/main" => Lyn::UiRemote::Error.new("Could not reach GitHub (api.github.com): no network")))
    assert_equal [422, "Could not reach GitHub (api.github.com): no network"], explore(app).then { |s, r| [s, r["error"]] }
    [403, 429].each do |limited|
      %w[/commits/main registry.json /git/trees/].each do |part|
        github(works.merge(part => { status: limited, body: '{"message":"API rate limit exceeded"}' }))
        Lyn::UiRemote.instance_variable_set(:@commits, {})
        status, res = explore(app)
        assert_equal [422, true], [status, res["error"].include?("60 an hour")], "#{part}: #{res}"
      end
    end
    [404, 409].each do |none|
      github("/commits/main" => { status: none, body: "" })
      Lyn::UiRemote.instance_variable_set(:@commits, {})
      status, res = explore(app)
      assert_equal [200, true, []], [status, res["empty"], res["items"]], "no such repository, or an empty one"
    end
    trees = ["junk", "[]", "null", '{"tree":7}', '{"tree":"x"}', '{"tree":{"a":1}}', '{"tree":[1,null,{"path":5,"type":"blob"},{"path":"../x.lynr","type":"blob"}]}']
    trees.each do |body|
      github(works.merge("/git/trees/" => ok(body)))
      assert_equal [200, []], explore(app).then { |s, r| [s, r["items"]] }, body
    end
  end

  def test_a_registry_with_junk_in_it
    app = make_app
    entry = { "name" => "Badge </script> \u{1F600}", "file" => "components/Badge.lynr", "version" => 2, "tags" => ["a", 5, nil], "category" => nil }
    entries = [nil, 7, "x", {}, { "file" => 9 }, { "file" => "../../etc/passwd.lynr" }, { "file" => "a.rb" },
               entry.merge("website" => "javascript:alert(1)", "contributor" => "Ada", "image" => "../x.png"),
               entry.merge("contributor" => { "name" => "Ada", "website" => "https://ada.example" }, "image" => "p/a b.png")]
    github(works.merge("registry.json" => ok({ "components" => entries })))
    status, res = explore(app)
    assert_equal [200, 2], [status, res["items"].length]
    first, second = res["items"]
    assert_equal ["Badge </script> \u{1F600}", "2", nil, nil, "General", false], first.values_at("name", "version", "website", "imageUrl", "category", "installed")
    assert_equal ["https://ada.example", "Ada", "https://raw.githubusercontent.com/lynjsx/ruby-components/#{SHA}/p/a%20b.png"], second.values_at("website", "author", "imageUrl")
    ["{}", '{"components":7}', '"x"', "7"].each do |body|
      github(works.merge("registry.json" => ok(body)))
      assert_equal [200, []], explore(app).then { |s, r| [s, r["items"]] }, body
    end
  end

  # Whatever a repository holds, a listing has the fields of the contract, each of its type
  def test_every_kind_of_listing_has_the_same_fields
    app = make_app
    file = { "file" => "a/Odd.lynr" }
    junk = [{ "a" => 1 }, [[1]], true, nil].map { |v| file.merge(%w[name version description category author website date tags demo docs faq image contributor].to_h { |k| [k, v] }) }
    blobs = ["Loose.lynr", "widgets/Clock.lynr", "widgets/Kit.lyn-ui.json", "components/Data/Badge/component/Badge.lynr", "components/Data/Badge/preview/a.png"]
    [works.merge("registry.json" => ok({ "components" => junk + [file.merge("name" => 5, "tags" => ["a", { "b" => 1 }, 2026, nil, ""])] })),
     works.merge("/git/trees/" => ok({ "tree" => blobs.map { |f| { "path" => f, "type" => "blob" } } })),
     works.merge("/git/trees/" => ok({ "tree" => "x" })), works.merge("/git/trees/" => ok("7")),
     works.merge("/commits/main" => { status: 404, body: "" })].each_with_index do |answers, i|
      Lyn::UiRemote.reset! # (a branch's commit is remembered for a while)
      github(answers)
      status, res = explore(app)
      assert_equal 200, status, res.to_s
      assert_nil ApiShapes.problem(ApiShapes.all.fetch("ui/remote"), res, "ui/remote"), "listing #{i}"
      assert_equal [5, 4, 0, 0, 0][i], res["items"].length, "listing #{i}"
      next unless i.zero?
      assert_equal [["Odd", "1.0.0", "", "General", "lynjsx", nil, "", []]], res["items"].first(4).map { |c| c.values_at("name", "version", "description", "category", "author", "website", "contributedAt", "tags") }.uniq
      assert_equal ["5", %w[a 2026]], res["items"].last.values_at("name", "tags")
      assert_equal %w[2026 a], res["tags"]
    end
  end

  # Compiling takes hundreds of times the memory of the text, and a name is in a page dozens of times
  def test_what_is_far_too_large_is_refused_at_once
    app = app_with
    before = tree
    large = "def Big\n#{"  a = 1\n" * 30_000}  <b>{a}</b>\nend\n"
    install = ->(name, source) { studio(app, "ui/install", { "bundle" => JSON.generate({ "schema" => "lyn-ui/v1", "name" => name, "source" => source }) }) }
    assert_equal [422, "Big is larger than 200000 bytes, the most a component to install may have"], install.call("Big", large).then { |s, r| [s, r["error"]] }
    assert_equal [422, "A component name of 6000 characters: 128 is the most"], install.call("B" * 6000, BADGE).then { |s, r| [s, r["error"]] }
    github(works.merge("Badge.lynr" => ok(large)))
    assert_equal [422, "Badge is larger than 200000 bytes, the most a component to install may have"],
                 studio(app, "ui/remote/install", { "file" => "components/Data/Badge/component/Badge.lynr" }).then { |s, r| [s, r["error"]] }

    [["B" * 6000, "title", "A model or table name of 6000 characters: 128 is the most"],
     ["Task", "t" * 100_000, "A field name of 100000 characters: 128 is the most"],
     ["Task", (1..201).map { |i| "f#{i}" }.join(","), "A page for 201 fields: 200 is the most"]].each do |model, fields, why|
      assert_equal [422, why], crud(app, { "model" => model, "fields" => fields }).then { |s, r| [s, r["error"]] }
    end
    assert_equal before, tree, "nothing was written"

    assert_equal 200, install.call("B" * 128, BADGE)[0]
    status, res = crud(app, { "model" => "T#{'a' * 119}", "fields" => (1..200).map { |i| "#{'f' * 124}#{i}" }.join(",") })
    assert_equal 200, status, res.to_s
  end

  def test_what_is_asked_of_github
    app = make_app
    github(works)
    ["../evil", "a/..", "./x", "a", "a/b/c", "a b/c", "a/b?x=1", "https://evil.example/a/b", "a/b\n"].each do |repo|
      next assert_equal(200, explore(app, "&repo=#{URI.encode_www_form_component(repo)}")[0]) if repo == "a/b\n" # (the space around it goes)
      status, = explore(app, "&repo=#{URI.encode_www_form_component(repo)}")
      assert_equal 422, status, repo
    end
    %w[../../x a..b a?b].each { |branch| assert_equal 422, explore(app, "&branch=#{URI.encode_www_form_component(branch)}")[0], branch }
    @asked.each { |url| assert_match(%r{\Ahttps://(api|raw)\.github(usercontent)?\.com/(repos/)?(a/b|lynjsx/ruby-components)/}, url) }
    ["../../../etc/passwd", "a.rb", "..\\x.lynr", ".env"].each do |file|
      status, = studio(app, "ui/remote/preview?file=#{URI.encode_www_form_component(file)}")
      assert_equal 422, status, file
      assert_equal 422, studio(app, "ui/remote/install", { file: file })[0], file
    end
  end

  def test_remote_installs_are_recorded_and_twice_at_once_is_fine
    app = make_app
    github(works.merge("Other.lynr" => ok("def Other\n  <b>o</b>\nend\n")))
    file = "components/Data/Badge/component/Badge.lynr"
    calls = [file, file, file, "components/Other.lynr"]
    answers = calls.map { |f| Thread.new { studio(app, "ui/remote/install", { file: f, commit: SHA }) } }.map(&:value)
    assert_equal [200, 200, 422, 422], answers.map(&:first).sort, answers.to_s
    lock = JSON.parse(read("lyn-ui.lock.json"))
    assert_equal ["ui/components/Badge.lynr", "ui/components/Other.lynr"], lock["components"].keys
    assert_equal Digest::SHA256.hexdigest(BADGE), lock["components"]["ui/components/Badge.lynr"]["sha256"]

    github(works.merge("Badge.lynr" => ok(BADGE + "# changed\n")))
    status, res = studio(app, "ui/remote/install", { file: file, commit: SHA, force: true })
    assert_equal [422, true], [status, res["error"].include?("doesn't match the sha256")], "the same commit with other bytes"
    assert_equal BADGE, read("ui/components/Badge.lynr")
    write("lyn-ui.lock.json", "not json")
    status, res = studio(app, "ui/remote/install", { file: file, commit: SHA, force: true })
    assert_equal [422, "not json"], [status, read("lyn-ui.lock.json")], res.to_s
  end

  def test_a_listing_is_kept_for_a_while_and_junk_in_the_cache_is_not_believed
    app = make_app
    github(works)
    list = -> { studio(app, "ui/remote") }
    assert_equal [false, true], [list.call[1]["cached"], list.call[1]["cached"]]
    kept = Dir.glob(".lyn-cache/remote-ui-*.json", base: @dir)
    assert_equal 1, kept.length
    ["{", "[]", '{"items":7}', '{"items":["x"]}', ""].each do |junk|
      write(kept.first, junk)
      status, res = list.call
      assert_equal [200, false, 1], [status, res["cached"], res["items"].length], junk
    end
  end

  # --- A project folder that can't be written to ---------------------------------------------------------------------------

  def test_a_component_or_a_lock_file_that_cannot_be_used
    skip "root may read anything" if Process.uid.zero?
    app = app_with(files: { "ui/components/card.lynr" => "def Card\n  <b>c</b>\nend\n" })
    assert_equal 200, studio(app, "diagnostics")[0]
    card = File.join(@dir, "ui/components/card.lynr")
    File.chmod(0, card)
    status, data = studio(app, "ui/export", { file: "ui/components/card.lynr" })
    assert_equal [422, true], [status, data["error"].match?(/permission denied/i)], data.to_s
    File.chmod(0o644, card)
    # The component is there, and the answer says that its lock entry isn't
    github(works)
    FileUtils.mkdir_p(File.join(@dir, "lyn-ui.lock.json/in-the-way"))
    status, data = studio(app, "ui/remote/install", { file: "components/Data/Badge/component/Badge.lynr" })
    assert_equal 422, status, data.to_s
    assert_match(/lyn-ui\.lock\.json/, data["error"])
  end

  def test_a_read_only_project
    skip "root may write anywhere" if Process.uid.zero?
    app = app_with("CREATE TABLE tasks (id INTEGER PRIMARY KEY, name TEXT)", files: { "ui/components/card.lynr" => "def Card\n  <b>c</b>\nend\n" })
    assert_equal 200, app.handle(request("GET", "/")).status
    github(works)
    folders = [@dir, *Dir.glob("{ui,ui/*,.lyn-cache}", base: @dir).map { |f| File.join(@dir, f) }]
    folders.each { |f| File.chmod(0o555, f) }
    before = tree
    status, res = explore(app)
    assert_equal [200, 1], [status, res["items"].length], "the listing works, it is only not kept"
    { "ui/add" => { name: "Pagination" }, "ui/install" => bundle("Pager", "def Pager\n  <b>p</b>\nend\n"), "ui/remote/install" => { file: "components/Data/Badge/component/Badge.lynr" },
      "ui/crud" => { model: "tasks" } }.each do |action, body|
      status, res = studio(app, action, body)
      assert_equal 422, status, "#{action}: #{res}"
      assert_match(/can't write|permission denied/i, res["error"], action)
    end
    %w[overview routes graph db/tables migrations queue cache ui/catalog diagnostics].each { |a| assert_equal 200, studio(app, a)[0], a }
    assert_equal before, tree
  ensure
    folders&.each { |f| File.chmod(0o755, f) }
  end
end
