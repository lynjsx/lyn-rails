# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require_relative "../lib/lyn_ruby"
require_relative "../lib/lyn/cli"
require_relative "support/clean_env"

# `lynr make:crud`: the page it writes, opened and used in the headless browser.
class AlignCrudTest < Minitest::Test
  include CleanEnv

  def setup
    @dir = Dir.mktmpdir("lyn-crud")
    Lyn::Auth.secret = "align-test-secret-0123456789abcdef0123"
    Lyn::Db.reset!
  end

  def teardown
    @browser&.close
    Lyn::Db.reset!
    Lyn::Queue.reset!
    Lyn::Live.reset!
    Lyn::Auth.secret = nil
    FileUtils.rm_rf(@dir)
  end

  def cli(*args)
    code = nil
    out, err = capture_io { code = Lyn::Cli.run(args) }
    [code, out, err]
  end

  def tester(dir)
    t = Lyn::Testing::AppTester.from_config(dir)
    t.app.project.config.error_logger = nil
    t
  end

  def test_the_generated_page_works_behind_the_saas_presets_sign_in
    app = File.join(@dir, "shop")
    assert_equal 0, cli("new", app, "--preset=saas")[0]
    assert_equal 0, cli("migrate", app)[0]
    code, out, err = cli("make:crud", "BlogPost", app, "--fields=title:string,price:float:nullable,status:enum(open|in progress),body:text:nullable,done:boolean,stock:integer,contact:email:nullable")
    assert_equal 0, code, err
    assert_includes out, "Open http://127.0.0.1:8080/blog-posts"
    assert_equal 0, cli("check", app)[0]
    assert_match(/ran .*create_blog_posts/, cli("migrate:status", app)[1])

    t = tester(app)
    assert_equal [302, "/login?next=%2Fblog-posts"], t.get("/blog-posts").then { |res| [res.status, res.header("Location")] }
    %w[list_blog_posts save_blog_post delete_blog_post].each { |fn| assert_equal 401, t.rpc(fn, fn == "save_blog_post" ? [0, {}] : []).status, fn }

    @browser = b = t.browser("/register")
    b.fill("input[name=\"name\"]", "Ada").fill("input[name=\"email\"]", "ada@x.io").fill("input[name=\"password\"]", "longenough1").click("Sign up").assert_path("/dashboard")
    b.visit("/blog-posts").assert_see("Nothing here yet.").assert_title("Blog posts")

    b.click("New blog post").click("Save")
    b.assert_see("Title is required").assert_see("Stock is required")
    b.fill("input[name=\"title\"]", "<b>First</b>").fill("input[name=\"stock\"]", "7").fill("input[name=\"price\"]", "2.5")
     .select("select[name=\"status\"]", "in progress").check("input[name=\"done\"]").fill("textarea", "Long text").click("Save")
    b.assert_see("<b>First</b>").assert_see("1 in all").assert_dont_see("Cancel")
    row = Lyn::Db.table("blog_posts").first
    assert_equal ["<b>First</b>", 2.5, "in progress", "Long text", 1, 7, nil],
                 row.values_at("title", "price", "status", "body", "done", "stock", "contact")

    b.click("Edit").assert_see("Edit blog post #1")
    assert_equal "<b>First</b>", b.find("input[name=\"title\"]").value
    b.fill("input[name=\"contact\"]", "nonsense").click("Save").assert_see("Contact must be a valid email")
    b.fill("input[name=\"contact\"]", "bo@x.io").uncheck("input[name=\"done\"]").click("Save")
    assert_equal ["bo@x.io", 0], Lyn::Db.table("blog_posts").first.values_at("contact", "done")

    20.times { |i| Lyn::Db.table("blog_posts").insert("title" => format("Post %02d", i), "status" => "open", "stock" => i) }
    b.visit("/blog-posts").assert_see("21 in all, page 1 of 2").click("Next").assert_see("page 2 of 2").assert_see("<b>First</b>")
    b.click("Title").assert_see("page 1 of 2").click("Title")
    assert_equal "Post 19", b.find("tbody td").text
    b.fill("input[type=\"search\"]", "first").assert_see("1 in all").click("Delete").assert_see("Really delete?").click("Really delete?")
    b.assert_see("Nothing here yet.").assert_no_errors
    assert_equal 20, Lyn::Db.table("blog_posts").count
  end

  def database_app(config = "")
    File.write(File.join(@dir, "lyn.json"), JSON.generate("sources" => ["ui"], "pages" => "ui/pages", "bootstrap" => "boot#{object_id}.rb"))
    FileUtils.mkdir_p(File.join(@dir, "ui/pages"))
    File.write(File.join(@dir, "boot#{object_id}.rb"), "Lyn::Db.connect(File.expand_path(\"app.sqlite3\", __dir__))\n#{config}")
    db = Lyn::Db.connect(File.join(@dir, "app.sqlite3"))
    db.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT NOT NULL, email TEXT, notes TEXT, age INTEGER, password_hash TEXT, api_token TEXT, role TEXT, is_admin BOOLEAN, created_at TEXT)")
    db
  end

  def test_an_existing_table_gives_the_fields_without_secrets_and_roles
    db = database_app
    db.table("users").insert("name" => "Ada", "password_hash" => "s3cret", "role" => "member")
    code, out, err = cli("make:crud", "User", @dir, "--ability=users.manage")
    assert_equal 0, code, err
    assert_match(/Left out .*: password_hash, api_token, role, is_admin/, out)
    page = File.read(File.join(@dir, "ui/pages/users.lynr"))
    assert_includes page, "# Left out, as they hold secrets, rights or no text: password_hash, api_token, role, is_admin.\n"
    refute_match(/password_hash|api_token|is_admin|"role"/, page.lines.reject { |line| line.start_with?("#") }.join)
    refute_match(/A new row needs/, page)
    assert_equal 4, page.scan(/^auth "users\.manage"$/).length
    t = tester(@dir).acting_as({ "id" => 1, "abilities" => [] })
    assert_equal 403, t.get("/users").status
    t.acting_as({ "id" => 1, "abilities" => ["users.manage"] })
    t.get("/users").assert_ok.assert_see("Ada").assert_dont_see("s3cret")
    res = t.rpc("save_user", [1, { "name" => "Eve", "role" => "admin", "password_hash" => "x", "id" => 9 }]).assert_ok
    assert_equal 1, res.json["result"]
    assert_equal ["Eve", "member", "s3cret"], db.table("users").where("id", 1).first.values_at("name", "role", "password_hash")
    assert_equal 200, t.rpc("list_users", ["", "password_hash", "asc; DROP TABLE users", "1 OR 1"]).status
    assert_equal 422, t.rpc("save_user", [0, "not a form"]).status

    assert_equal 1, cli("make:crud", "User", @dir)[0], "doesn't replace a page without --force"
    assert_equal 0, cli("make:crud", "User", @dir, "--public", "--force")[0]
    refute_match(/^auth/, File.read(File.join(@dir, "ui/pages/users.lynr")))
  end

  HASH = "$2a$12$abcdefghijklmnopqrstuuJ"

  # What the page doesn't show must not be in its answers either, nor in those of its functions
  def test_no_answer_of_a_page_for_accounts_holds_a_secret
    db = database_app
    db.execute("DROP TABLE users")
    db.execute(<<~SQL)
      CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT NOT NULL, passwordHash TEXT NOT NULL, remember_token TEXT NOT NULL DEFAULT '', isAdmin INTEGER NOT NULL DEFAULT 0,
        roles TEXT, permissions TEXT, admin INTEGER, is_staff INTEGER, is_superuser INTEGER, pwd TEXT, private_key TEXT, "odd\nname" TEXT NOT NULL DEFAULT 'x', carbon_footprint TEXT, passport_no TEXT, keyword TEXT, avatar BLOB NOT NULL)
    SQL
    secrets = %w[passwordHash remember_token roles permissions admin is_staff is_superuser pwd private_key]
    db.table("users").insert({ "name" => "Ada", "avatar" => "x", "carbon_footprint" => "low", "passport_no" => "P1" }.merge(secrets.to_h { |c| [c, HASH] }))
    ["", "--virtual"].each do |option|
      code, out, err = cli(*["make:crud", "users", @dir, "--public", "--force", option].reject(&:empty?))
      assert_equal 0, code, err
      page = File.read(File.join(@dir, "ui/pages/users.lynr"))
      assert_equal 0, cli("check", @dir)[0]
      assert_match(/^# Left out, .*: passwordHash, remember_token, isAdmin, roles, permissions, admin, is_staff, is_superuser, pwd, private_key, "odd\\nname", avatar\.$/, page)
      assert_match(/^# A new row needs a value for passwordHash, avatar: set it in save_user\(\)\.$/, page)
      assert_match(/passwordHash/, out)
      t = tester(@dir)
      answers = [t.get("/users").assert_ok.assert_see("Ada").assert_see("P1")]
      answers << t.rpc("list_users", ["", "passwordHash"]).assert_ok if option.empty?
      answers << t.rpc("save_user", option.empty? ? [1, { "name" => "Ada", "passport_no" => "P1", "passwordHash" => "x", "roles" => "admin" }] : [{ "name" => "Bo", "roles" => "admin" }])
      answers.each { |answer| refute_includes answer.body, HASH }
      assert_equal [HASH, HASH], db.table("users").where("id", 1).first.values_at("passwordHash", "roles")
    end
    assert_equal 0, cli("make:crud", "users", @dir, "--public", "--force", "--fields=name:string,pwd:string")[0]
    page = File.read(File.join(@dir, "ui/pages/users.lynr"))
    refute_match(/Left out/, page)
    assert_match(/"pwd"/, page, "taken as named")
  end

  def test_columns_that_a_model_hides
    db = database_app
    db.execute("CREATE TABLE ledgers (id INTEGER PRIMARY KEY, title TEXT, iban TEXT)")
    Object.const_set(:Ledger, Class.new(Lyn::Db::Model) { table_name "ledgers"; hidden :iban })
    assert_equal 0, cli("make:crud", "Ledger", @dir)[0]
    assert_match(/^# Left out, .*: iban\.$/, File.read(File.join(@dir, "ui/pages/ledgers.lynr")))
  ensure
    Object.send(:remove_const, :Ledger) if Object.const_defined?(:Ledger)
  end

  # What was typed is what is stored
  def test_values_are_stored_as_they_were_typed
    db = database_app
    assert_equal 0, cli("make:crud", "Contact", @dir, "--public", "--fields=phone:string,notes:text:nullable")[0]
    db.execute("CREATE TABLE prices (id INTEGER PRIMARY KEY, code VARCHAR(20) NOT NULL, amount DECIMAL(30,10), weight REAL)")
    assert_equal 0, cli("make:crud", "prices", @dir, "--public")[0]
    t = tester(@dir)
    %w[007 0123 1.50 +63917 1e5 0x1F true null].each do |typed|
      t.rpc("save_contact", [0, { "phone" => typed, "notes" => typed }]).assert_ok
      assert_equal [typed, typed], db.table("contacts").order_by("id", :desc).first.values_at("phone", "notes")
      t.rpc("save_price", [0, { "code" => typed, "amount" => "", "weight" => "" }]).assert_ok
      assert_equal [typed, nil, nil], db.table("prices").order_by("id", :desc).first.values_at("code", "amount", "weight")
    end
    page = File.read(File.join(@dir, "ui/pages/prices.lynr"))
    assert_includes page, %("amount" => clean["amount"].to_s.strip.empty? ? nil : clean["amount"].to_s.strip), "a decimal goes to the database as it was typed"
    assert_equal 422, t.rpc("save_price", [0, { "code" => "a", "amount" => "1; DROP" }]).status
    assert_equal 404, t.rpc("save_price", [4711, { "code" => "a" }]).status, "a row that is gone isn't saved"
    assert_equal 200, t.rpc("save_price", [1, { "code" => "a", "amount" => "2.25" }]).status
    assert_equal ["a", 2.25], db.table("prices").where("id", 1).first.values_at("code", "amount")
  end

  # Tables that weren't made for a form: names that are words of SQL, defaults, numbers a browser rounds, a trigger that
  # leaves a row out
  def test_a_table_with_unusual_names_numbers_and_triggers
    db = database_app
    db.execute(%q{CREATE TABLE "order" (id BIGINT PRIMARY KEY, title TEXT NOT NULL, state TEXT NOT NULL DEFAULT 'open', done BOOLEAN NOT NULL DEFAULT 0, big INTEGER, "group" TEXT)})
    db.execute("CREATE TABLE guarded (id INTEGER PRIMARY KEY, name TEXT NOT NULL, remember_digest TEXT, pw_hash TEXT)")
    db.execute("CREATE TRIGGER no_insert BEFORE INSERT ON guarded WHEN NEW.name = 'no' BEGIN SELECT RAISE(IGNORE); END")
    db.execute("CREATE TRIGGER no_delete BEFORE DELETE ON guarded BEGIN SELECT RAISE(IGNORE); END")
    %w[order guarded].each { |table| assert_equal 0, cli("make:crud", table, @dir, "--public")[0] }
    t = tester(@dir)
    form = { "title" => " a ", "state" => "open", "big" => "9007199254740993", "group" => "  g" }
    refused = t.rpc("save_order", [0, form.merge("state" => "")])
    assert_equal [422, ["is required"]], [refused.status, refused.json.dig("data", "errors", "state")], "empty, it was a NULL and a 500"
    assert_equal 422, t.rpc("save_order", [0, form.merge("big" => "9223372036854775808")]).status, "it became 9.2e18"
    db.table("order").insert({ "id" => 9_007_199_254_740_993, "title" => "old" })
    db.table("order").insert({ "id" => 9_007_199_254_740_992, "title" => "its neighbour" })
    row = t.rpc("list_order", ["old"]).assert_ok.json["result"]["items"][0]
    assert_equal "9007199254740993", row["id"], "as a number, the browser would change the neighbour"
    t.rpc("save_order", [row["id"], form]).assert_ok
    assert_equal [" a ", "open", 9_007_199_254_740_993, "  g"], db.table("order").where("id", 9_007_199_254_740_993).first.values_at("title", "state", "big", "group")
    t.get("/order").assert_ok.assert_see("its neighbour")

    assert_equal 200, t.rpc("save_guarded", [0, { "name" => "yes" }]).status
    assert_equal [422, "The database didn't take the guarded"], t.rpc("save_guarded", [0, { "name" => "no" }]).then { |res| [res.status, res.json["error"]] }
    assert_equal 422, t.rpc("delete_guarded", [1]).status
    db.execute("CREATE TRIGGER no_update BEFORE UPDATE ON guarded BEGIN SELECT RAISE(IGNORE); END")
    assert_equal [422, "The database didn't change the guarded"], t.rpc("save_guarded", [1, { "name" => "other" }]).then { |res| [res.status, res.json["error"]] }
    assert_equal 1, db.table("guarded").count
    assert_match(/^# Left out, .*: remember_digest, pw_hash\.$/, File.read(File.join(@dir, "ui/pages/guarded.lynr")))
  end

  # Two rows whose ids a browser reads as the same number: what is done to the one leaves the other as it is
  def test_ids_that_a_browser_would_round
    db = database_app
    db.execute("CREATE TABLE parcels (id INTEGER PRIMARY KEY, name TEXT NOT NULL, code INTEGER)")
    one, other = 9_007_199_254_740_993, 9_007_199_254_740_992
    db.table("parcels").insert("id" => one, "name" => "the one", "code" => one)
    db.table("parcels").insert("id" => other, "name" => "the other", "code" => -other)
    db.table("parcels").insert("id" => -5, "name" => "below zero", "code" => 9_007_199_254_740_991)
    assert_equal 0, cli("make:crud", "parcels", @dir, "--public")[0]
    t = tester(@dir)
    rows = t.rpc("list_parcels", []).assert_ok.json["result"]["items"]
    assert_equal [[one.to_s, one.to_s], [other.to_s, (-other).to_s], [-5, 9_007_199_254_740_991]], rows.map { |r| r.values_at("id", "code") }

    @browser = b = t.browser("/parcels")
    b.click("Edit").assert_see("Edit parcel ##{one}").fill("input[name=\"name\"]", "changed").click("Save").assert_see("changed")
    assert_equal [["below zero", 9_007_199_254_740_991], ["the other", -other], ["changed", one]], db.table("parcels").order_by("id").get.map { |r| r.values_at("name", "code") }
    b.click("Edit", index: 2).fill("input[name=\"name\"]", "minus").click("Save").assert_see("minus")
    b.click("Delete").click("Really delete?").assert_see("2 in all").assert_no_errors
    assert_equal [[-5, "minus"], [other, "the other"]], db.table("parcels").order_by("id").get.map { |r| r.values_at("id", "name") }

    [one, one.to_s, "12abc", "#{other}.5", -5.5, "", nil, 2**64].each { |id| assert_equal 404, t.rpc("delete_parcel", [id]).status, id.inspect }
    ["#{other}x", 1.5, 2**64].each { |id| assert_equal 404, t.rpc("save_parcel", [id, { "name" => "x" }]).status, id.inspect }
    assert_equal 2, db.table("parcels").count
    assert_equal other.to_s, t.rpc("save_parcel", [other.to_s, { "name" => "again" }]).assert_ok.json["result"]
    t.rpc("delete_parcel", [other.to_s]).assert_ok
    t.rpc("delete_parcel", [-5]).assert_ok
  end

  # "Saved" is said only when a row was changed, whatever connection the app has
  def test_how_many_rows_a_write_changed
    [:sqlite, :sqlite_cli].each do |driver|
      db = Lyn::Db.connect(File.join(@dir, "n#{driver}.sqlite3"), driver: driver)
      db.execute("CREATE TABLE tags (id INTEGER PRIMARY KEY, name TEXT)")
      db.execute("CREATE TABLE log (name TEXT)")
      %w[a b kept].each { |name| db.table("tags").insert("name" => name) }
      %w[UPDATE DELETE].each { |w| db.execute("CREATE TRIGGER t#{w} BEFORE #{w} ON tags WHEN OLD.name = 'kept' BEGIN INSERT INTO log VALUES ('x'); SELECT RAISE(IGNORE); END") }
      tags = -> { db.table("tags") }
      assert_equal [3, 1, 0, 0], [tags.call.where("id", "<", 3).or_where("id", 3).count, tags.call.where("id", 1).update_count("name" => "a"),
                                  tags.call.where("id", 3).update_count("name" => "x"), tags.call.where("id", 9).update_count("name" => "x")], driver
      assert_equal [2, 0], [tags.call.where("id", "<", 3).delete_count, tags.call.delete_count], driver
      assert_nil tags.call.update_count({})
    end
    # Connections of the app's own: ActiveRecord, the sqlite3 gem, and one that can't say
    ran = []
    natives = [{ exec_query: ->(sql) { ran << sql && [] }, exec_update: ->(sql) { ran << sql && 0 } }, { execute: ->(sql, _params) { ran << sql }, changes: -> { 4 } },
               { execute: ->(sql, _params) { ran << sql } }].map { |methods| Object.new.tap { |o| methods.each { |name, body| o.define_singleton_method(name, &body) } } }
    assert_equal [0, 4, nil], natives.map { |native| Lyn::Db.connect(native: native).table("tags").where("id", 3).update_count("name" => "x") }
    assert_equal 3, ran.grep(/\AUPDATE "tags" SET "name" = /).length
  end

  def test_an_insert_that_the_database_leaves_out
    [:sqlite, :sqlite_cli].each do |driver|
      db = Lyn::Db.connect(File.join(@dir, "#{driver}.sqlite3"), driver: driver)
      db.execute("CREATE TABLE tags (id INTEGER PRIMARY KEY, name TEXT UNIQUE)")
      assert_equal [1, false, 2], ["a", "a", "b"].map { |name| db.insert("INSERT OR IGNORE INTO tags (name) VALUES (?)", [name]) }, driver
      db.execute("CREATE TRIGGER no_insert BEFORE INSERT ON tags WHEN NEW.name = 'no' BEGIN SELECT RAISE(IGNORE); END")
      tag = Class.new(Lyn::Db::Model) { table_name "tags"; fillable :name; timestamps false }
      assert_nil tag.create("name" => "no"), "it gave the row that was inserted before"
      assert_equal({ "id" => 3, "name" => "c" }, tag.create("name" => "c"))
    end
  end

  # Another migration for the same table would fail when both run
  def test_a_table_that_waits_for_its_migration
    database_app
    FileUtils.mkdir_p(File.join(@dir, "database/migrations"))
    { "001_a.rb" => ["things", "Lyn::Db.migration { up { |s| s.create(\"things\") { |t| t.id } } }"], "002_b.sql" => ["notes", "CREATE TABLE IF NOT EXISTS notes (id INTEGER)"] }.each do |file, (table, code)|
      File.write(File.join(@dir, "database/migrations", file), code)
      status, _out, err = cli("make:crud", table.capitalize.delete_suffix("s"), @dir, "--fields=title")
      assert_equal 1, status
      assert_match(/#{file} makes the table #{table}, and hasn't run yet/, err)
    end
    assert_equal 0, cli("make:crud", "Thing2", @dir, "--fields=title")[0]
  end

  def test_mistakes_are_explained_and_write_nothing
    database_app
    File.write(File.join(@dir, "ui/pages/index.lynr"), "def save_order\n  File.size(\"x\")\nend\ndef Index\n  n = state(0)\n  return <button onClick={-> { n = save_order() }}>{n}</button>\nend\n")
    {
      %w[Order --fields=title] => /save_order\(\) is a server function of another page/,
      %w[Thing] => /There is no table things: say what it holds with --fields/,
      %w[thing --fields=a] => /CamelCase/,
      %w[Thing --fields=Title] => /lowercase/,
      ["Thing", "--fields=a\"}:string"] => /lowercase/,
      %w[Thing --fields=a:strng] => /Unknown type 'strng'/,
      %w[Thing --fields=a:enum] => /needs its options/,
      ["Thing", "--fields=a:enum(x|y\"})"] => /enum options/,
      %w[Thing --fields=id:integer] => /set by Lyn/,
      %w[Thing --fields=a,a] => /twice/,
      %w[User --fields=nope] => /users has no column nope/,
      %w[User --publik] => /has no option --publik/
    }.each do |(model, *opts), message|
      code, _out, err = cli("make:crud", model, @dir, *opts)
      assert_equal 1, code, [model, opts].inspect
      assert_match(message, err)
    end
    assert_equal ["index.lynr"], Dir.children(File.join(@dir, "ui/pages"))
    refute Dir.exist?(File.join(@dir, "db"))
  end

  def test_the_ui_kit_is_copied_into_the_app_and_works
    database_app
    _, out, = cli("ui:list")
    assert_match(/^DataTable +A table/, out)
    %w[datatable Pagination VirtualList].each { |name| assert_equal 0, cli("ui:add", name, @dir)[0] }
    assert_equal 1, cli("ui:add", "DataTable", @dir)[0], "keeps the app's own copy without --force"
    assert_equal 0, cli("ui:add", "DataTable", @dir, "--force")[0]
    assert_equal 1, cli("ui:add", "../../etc", @dir)[0]
    File.write(File.join(@dir, "ui/pages/index.lynr"), <<~'LYNR')
      def Index(page: 1)
        people = (1..40).map { |i| { "id" => i, "name" => "Person #{i}", "age" => 100 - i } }
        columns = [{ "key" => "name", "label" => "Name" }, { "key" => "age", "label" => "Age" }]
        return (
          <main>
            <DataTable rows={people} columns={columns} per_page={10} title="People" />
            <Pagination page={page} last_page={9} total={180} per_page={20} base_url="/?page=" />
          </main>
        )
      end
    LYNR
    File.write(File.join(@dir, "ui/pages/long.lynr"), <<~'LYNR')
      def Long
        events = (1..2000).map { |i| { "id" => i, "name" => "Event #{i}" } }
        return <VirtualList rows={events} columns={[{ "key" => "name", "label" => "Name" }]} height={400} />
      end
    LYNR
    assert_equal 0, cli("check", @dir)[0]
    @browser = b = tester(@dir).browser("/?page=5")
    first_row = -> { b.all("tbody tr").first.text }
    b.assert_see("40 rows, page 1 of 4").assert_see("Showing 81 to 100 of 180")
    assert_equal ["/?page=4", "/?page=1", "/?page=3", "/?page=4", "/?page=5", "/?page=6", "/?page=7", "/?page=9", "/?page=6"],
                 b.all("nav a").map { |a| a.attributes["href"] }
    assert_includes first_row.call, "Person 1"
    b.click("th", index: 2)
    assert_includes first_row.call, "Person 40", "numbers are sorted as numbers"
    b.click("th", index: 2)
    assert_includes first_row.call, "Person 1"
    b.fill("input[type=\"search\"]", "person 3").assert_see("11 rows, page 1 of 2").check("tbody input").assert_see("People (1 selected)")
    b.visit("/long").assert_see("2000 rows").assert_see("Event 1").assert_no_errors
    assert_operator b.all(".virtual-list-row").length, :<, 30
  end

  # The body of `def ... rescue ... end` was compiled as a def inside the def: calling it did nothing and returned its
  # own name, so a check that ends in `rescue ... false` always said yes
  def test_a_method_with_a_rescue_of_its_own
    database_app
    File.write(File.join(@dir, "ui/pages/index.lynr"), <<~'LYNR')
      def allowed?(age)
        Integer(age) >= 18
      rescue ArgumentError
        false
      ensure
        Cache.put("asked", age)
      end
      def enter(age)
        File.exist?("x")
        allowed?(age) ? "in" : "out"
      rescue TypeError => e
        "failed: #{e.class}"
      end
      def Index
        answer = state("")
        return <button onClick={-> { answer = enter("x") }}>{answer}</button>
      end
    LYNR
    t = tester(@dir)
    assert_equal ["in", "out", "out", "failed: TypeError"], ["20", "3", "x", nil].map { |age| t.rpc("enter", [age]).json["result"] }
    error = assert_raises(Lyn::CompileError) { Lyn::Compiler::FileCompiler.compile_source("def Page1\n  return <p></p>\nrescue\n  nil\nend\n") }
    assert_match(/Page1 can't have a rescue/, error.message)
  end
end
