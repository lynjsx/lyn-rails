# frozen_string_literal: true

require_relative "support/parity_app"

# Several database connections in Studio: which there are, reading any of them, and keeping writes to the one asked for.
class StudioConnectionsTest < Minitest::Test
  include ParityApp

  def setup
    super
    @app = make_app
    @main = Lyn::Db.connect(File.join(@dir, "main.sqlite3"))
    @main.execute("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT);")
    @main.execute("INSERT INTO items VALUES (1, 'one'), (2, 'two');")
    @reports = Lyn::Db.connect(File.join(@dir, "reports.sqlite3"), name: "reports")
    @reports.execute("CREATE TABLE sums (day TEXT, shop INTEGER, total INTEGER, code TEXT UNIQUE, PRIMARY KEY (shop, day));")
    @reports.execute("INSERT INTO sums VALUES ('2026-01-01', 1, 5, 'a');")
  end

  def ask(action, body = nil)
    studio(@app, action, body)
  end

  def everything(conn)
    conn.tables.sort.to_h { |t| [t, conn.query("SELECT * FROM #{conn.quote_ident(t)}").map(&:to_h)] }
  end

  def test_the_list_of_connections
    assert_equal [200, { "default" => "default", "connections" => [{ "name" => "default", "driver" => "sqlite" }, { "name" => "reports", "driver" => "sqlite" }] }], ask("db/connections")
    opened = false
    Lyn::Db.register("archive") { opened = true and raise "opened" }
    assert_equal({ "name" => "archive", "driver" => nil }, ask("db/connections")[1]["connections"].last)
    refute opened, "listing opens none"
    assert_equal [500, { "error" => "opened" }], ask("db/tables?connection=archive")
    Lyn::Db.reset!
    assert_equal({ "default" => nil, "connections" => [] }, ask("db/connections")[1])
    # An app without a default one: the others are there by their names
    Lyn::Db.connect(":memory:", name: "other")
    assert_equal({ "default" => nil, "connections" => [{ "name" => "other", "driver" => "sqlite" }] }, ask("db/connections")[1])
    assert_equal({ "connected" => false, "tables" => [] }, ask("db/tables")[1])
    assert_equal({ "connected" => true, "driver" => "sqlite", "tables" => [] }, ask("db/tables?connection=other")[1])
  end

  ASKS = [["db/tables", nil], ["db/rows?table=items", nil], ["db/query", { "sql" => "SELECT 1 AS n" }],
          ["migrations", nil], ["migrations/run", {}], ["migrations/rollback", {}]].freeze

  def with_connection(action, body, name)
    body ? ask(action, body.merge("connection" => name)) : ask("#{action}#{action.include?('?') ? '&' : '?'}connection=#{URI.encode_www_form_component(name)}")
  end

  def test_an_unknown_connection
    write("database/migrations/001_first.sql", "CREATE TABLE first (id INTEGER);")
    before = [everything(@main), everything(@reports)]
    ASKS.each do |action, body|
      ["nope", "Reports", "reports ' --", "../reports"].each do |name|
        assert_equal [404, { "error" => "No connection is called \"#{name}\"" }], with_connection(action, body, name), action
      end
      assert_equal "No connection is called \"#{'é' * 100}…\"", with_connection(action, body, "é" * 101)[1]["error"]
      ["", "default"].each { |name| assert_equal 200, with_connection(action, body, name)[0], "#{action} #{name.inspect}" } unless action.start_with?("migrations/")
      [[1], { "a" => 1 }, true].each { |name| assert_equal 422, ask(action, body.merge("connection" => name))[0], "#{action} #{name.inspect}" } if body
    end
    assert_equal 200, ask("db/query", { "sql" => "SELECT 1 AS n", "connection" => nil })[0]
    assert_equal before, [everything(@main), everything(@reports)]
  end

  # Another connection may be a very large database: its tables aren't counted
  def test_reading_another_connection
    sent = []
    @reports.singleton_class.prepend(Module.new { %i[query query_one].each { |m| define_method(m) { |sql, *rest| sent << sql and super(sql, *rest) } } })
    data = ask("db/tables?connection=reports")[1]
    assert_equal [[["sums", nil]], true, "sqlite"], [data["tables"].map { |t| t.values_at("name", "rows") }, *data.values_at("connected", "driver")]
    assert_empty sent.grep(/count/i)
    assert_equal [["day", true], ["shop", true], ["total", false], ["code", false]], data["tables"][0]["columns"].map { |c| c.values_at("name", "pk") }, "every column of the key; unique alone is none"
    assert_equal [["items", 2]], ask("db/tables")[1]["tables"].map { |t| t.values_at("name", "rows") }
    page = ask("db/rows?table=sums&connection=reports")[1]
    assert_equal [[{ "day" => "2026-01-01", "shop" => 1, "total" => 5, "code" => "a" }], 1], page.values_at("items", "total")
    assert_equal [{ "shop" => 1, "total" => 5 }], ask("db/query", { "sql" => "SELECT shop, total FROM sums", "connection" => "reports" })[1]["rows"]
    assert_equal [404, { "error" => "Unknown table" }], ask("db/rows?table=items&connection=reports"), "a table of the default connection"
  end

  def test_writes_need_the_switch_and_go_to_the_chosen_connection
    before = [everything(@main), everything(@reports)]
    ["DELETE FROM sums", "UPDATE sums SET total = 0", "CREATE TABLE x (a)", "WITH a AS (SELECT 1) DELETE FROM sums", "PRAGMA user_version = 5", "SELECT 1; DELETE FROM sums"].each do |sql|
      assert_equal 403, ask("db/query", { "sql" => sql, "connection" => "reports" })[0], sql
    end
    assert_equal before, [everything(@main), everything(@reports)]
    assert_equal 1, ask("db/query", { "sql" => "UPDATE sums SET total = 6", "connection" => "reports", "allowWrite" => true })[1]["affected"]
    assert_equal [{ "total" => 6 }], @reports.query("SELECT total FROM sums").map(&:to_h), "and it isn't left read-only for the app"
    assert_equal before[0], everything(@main)
  end

  def test_reads_change_no_connection
    write("database/migrations/001_first.sql", "CREATE TABLE first (id INTEGER);")
    Lyn::Queue.use_database
    Lyn::Live.use_database
    before = [@main, @reports].map { |c| everything(c) }
    ["", "?connection=default", "?connection=reports"].each { |name| %w[db/tables migrations].each { |action| assert_equal 200, ask(action + name)[0] } }
    %w[overview live queue cache schedules mail db/connections profiler diagnostics routes].each { |action| assert_equal 200, ask(action)[0], action }
    assert_equal before, [@main, @reports].map { |c| everything(c) }, "no journal, no queue or live tables"
  end

  MIGRATION = <<~RUBY
    Lyn::Db.migration do
      up do |schema, _db|
        schema.create("parts") { |t| t.id; t.string "name" }
        Lyn::Db.connection.execute("INSERT INTO parts (name) VALUES ('a')")
        Lyn::Db.connection(:default).execute("INSERT INTO parts (name) VALUES ('b')")
        Lyn::Queue.use_database
        Lyn::Queue.define("nothing") { }
        Lyn::Queue.dispatch("nothing", {})
        Lyn::Live.use_database
        Lyn::Live.notify("built", 1)
      end

      down do |schema, _db|
        Lyn::Db.connection.execute("DELETE FROM parts")
        schema.drop("parts")
      end
    end
  RUBY

  # A migration that speaks of the default connection means the one it runs on, also for the tables Lyn makes
  def test_migrations_of_one_connection_leave_the_other_alone
    write("database/migrations/001_first.sql", "CREATE TABLE first (id INTEGER);\n-- down\nDROP TABLE first;\n")
    write("database/migrations/002_parts.rb", MIGRATION)
    before = everything(@main)
    status, data = ask("migrations/run", { "connection" => "reports" })
    assert_equal [200, true, %w[001_first 002_parts]], [status, *data.values_at("ok", "applied")], data
    assert_equal before, everything(@main), "its tables, its rows, and no journal"
    assert_empty %w[first parts _lyn_migrations] - @reports.tables
    assert_equal [{ "name" => "a" }, { "name" => "b" }], @reports.query("SELECT name FROM parts ORDER BY id").map(&:to_h)
    states = ->(name) { ask("migrations#{name}")[1]["migrations"].map { |m| m["status"] } }
    assert_equal [%w[pending pending], %w[ran ran]], [states.(""), states.("?connection=reports")]
    assert_same @main, Lyn::Db.connection, "afterwards the default is what it was"

    # The same on the default: the queue's and the hub's tables are made there too, though this process has made them once
    assert_equal true, ask("migrations/run", {})[1]["ok"]
    own = ->(conn) { conn.tables.grep(/\A_?lyn_/).sort }
    assert_equal own.(@reports), own.(@main)
    assert_operator own.(@main).length, :>=, 3
    kept = everything(@main)
    status, data = ask("migrations/rollback", { "connection" => "reports" })
    assert_equal [200, %w[002_parts 001_first]], [status, data["rolledBack"]], data
    refute_includes @reports.tables, "parts"
    assert_equal kept, everything(@main)
    assert_equal [{ "total" => 5 }], @reports.query("SELECT total FROM sums").map(&:to_h)
  end

  # A page that another thread answers meanwhile has the default connection
  def test_other_requests_while_a_migration_runs
    seen = nil
    ready = Thread::Queue.new
    ask_now = Thread::Queue.new
    other = Thread.new { ready.pop and ask_now << Lyn::Db.connection }
    Lyn::Db.standing_in(@reports) do
      assert_same @reports, Lyn::Db.connection
      ready << true
      assert_same @main, ask_now.pop
      assert_raises(RuntimeError) { Lyn::Db.standing_in(@main) { seen = Lyn::Db.connection and raise "x" } }
      assert_same @reports, Lyn::Db.connection
      assert_same @reports, Lyn::Db.connection("reports")
    end
    other.join
    assert_same @main, seen
    assert_same @main, Lyn::Db.connection
  end

  def test_a_migration_that_fails_on_another_connection
    write("database/migrations/001_bad.sql", "CREATE TABLE ok (id INTEGER); INSERT INTO nowhere VALUES ('x');")
    write("database/migrations/000_bad.rb", "Lyn::Db.migration { up { |_s, _db| raise 'password=S3cr/et@1 is wrong' } }")
    before = everything(@main)
    assert_equal [422, { "error" => "Migration 000_bad.rb failed: password=•••••••• is wrong" }], ask("migrations/run", { "connection" => "reports" })
    File.delete(File.join(@dir, "database/migrations/000_bad.rb"))
    status, data = ask("migrations/run", { "connection" => "reports" })
    assert_equal 422, status
    assert_match(/no such table: nowhere/, data["error"])
    refute_includes @reports.tables, "ok"
    write("database/migrations/001_bad.sql", "SELECT 1;")
    write("database/migrations/002_syntax.rb", "def (")
    assert_equal 422, ask("migrations/run", { "connection" => "reports" })[0]
    assert_equal before, everything(@main)
    assert_same @main, Lyn::Db.connection
  end
end
