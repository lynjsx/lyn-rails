# frozen_string_literal: true

require_relative "support/parity_app"

# Studio's Database, Queue and Migrations: real data in the contract's shapes (lyn-php's docs/studio-api.md), whatever
# the tables are called and hold.
class StudioDataTest < Minitest::Test
  include ParityApp

  ODD_NAMES = ["order-items", "it's", 'say "hi"', "日本 😀", "with space", "back`tick", "semi;colon", "select", "</script>",
               "a\nb", "x.y", "[br]"].freeze

  def connect!(path = File.join(@dir, "data.sqlite3"), **opts)
    Lyn::Db.connect(path, **opts)
    Lyn::Db.connection
  end

  def query(app, sql, **body)
    studio(app, "db/query", { "sql" => sql }.merge(body.transform_keys(&:to_s)))
  end

  def odd_tables!(conn)
    ODD_NAMES.each_with_index do |name, i|
      conn.execute("CREATE TABLE #{conn.quote_name(name)} (id INTEGER PRIMARY KEY, #{conn.quote_name("col #{name}")} TEXT)")
      conn.execute("INSERT INTO #{conn.quote_name(name)} VALUES (?, ?)", [i, name])
    end
  end

  # --- Tables ---------------------------------------------------------------------------------------------------------

  def test_tables_and_rows_with_any_name
    conn = connect!
    odd_tables!(conn)
    app = make_app
    status, data = studio(app, "db/tables")
    assert_equal 200, status
    assert_equal ODD_NAMES.sort, data["tables"].map { |t| t["name"] }.sort
    data["tables"].each do |t|
      assert_equal [1, [{ "name" => "id", "type" => "INTEGER", "nullable" => true, "default" => nil, "pk" => true },
                        { "name" => "col #{t['name']}", "type" => "TEXT", "nullable" => true, "default" => nil, "pk" => false }]],
                   t.values_at("rows", "columns"), t["name"]
      status, rows = studio(app, "db/rows?table=#{URI.encode_www_form_component(t['name'])}")
      assert_equal 200, status, t["name"]
      assert_equal [{ "id" => ODD_NAMES.index(t["name"]), "col #{t['name']}" => t["name"] }], rows["items"]
      assert_equal [1, 1, 25, 1], rows.values_at("total", "page", "perPage", "lastPage")
    end
    assert_equal ODD_NAMES.length, studio(app, "overview")[1]["tablesCount"]
    # A name is matched as it is, never put into SQL as it came
    ["missing", "", "order-items; DROP TABLE x", "order%", 'order-items" --', "orderitems", "sqlite_master"].each do |name|
      assert_equal 404, studio(app, "db/rows?table=#{URI.encode_www_form_component(name)}")[0], name.inspect
    end
  end

  def test_values_of_every_kind
    conn = connect!
    conn.execute("CREATE TABLE things (v, w)") # no primary key
    values = [9_007_199_254_740_991, 9_007_199_254_740_992, -9_223_372_036_854_775_808, 1.5, nil, "", "</script><!--", "é 😀 \" ' \\ \n"]
    values.each { |v| conn.execute("INSERT INTO things VALUES (?, ?)", [v, v]) }
    conn.execute("INSERT INTO things VALUES (X'00FF80', ?)", ["\xFF\x00".b])
    app = make_app
    status, data = studio(app, "db/rows?table=things&perPage=100")
    assert_equal 200, status
    shown = data["items"].map { |r| r["v"] }
    # JavaScript would round the ones beyond 2**53: they are text
    assert_equal [9_007_199_254_740_991, "9007199254740992", "-9223372036854775808", 1.5, nil, "", "</script><!--", "é 😀 \" ' \\ \n"],
                 shown.first(8)
    assert_kind_of String, shown[8], "a binary value is shown somehow, and doesn't break the others"
    assert_equal shown, query(app, "SELECT v FROM things")[1]["rows"].map { |r| r["v"] }
    big = query(app, "SELECT 1e999 AS inf, -1e999 AS ninf, 1 AS a, 2 AS a")[1]["rows"].first
    assert_equal 2, big["a"]
    assert big.key?("inf")
  end

  def test_empty_tables_paging_and_secret_columns
    conn = connect!
    conn.execute("CREATE TABLE empty (id INTEGER PRIMARY KEY, name TEXT)")
    conn.execute("CREATE TABLE logins (id INTEGER PRIMARY KEY, password_hash TEXT, api_token TEXT, note TEXT)")
    260.times { |i| conn.execute("INSERT INTO logins VALUES (?, 'h', NULL, ?)", [i + 1, "n#{i}"]) }
    app = make_app
    assert_equal({ "items" => [], "total" => 0, "page" => 1, "perPage" => 25, "lastPage" => 1, "hasMore" => false,
                   "columns" => [{ "name" => "id", "type" => "INTEGER", "nullable" => true, "default" => nil, "pk" => true },
                                 { "name" => "name", "type" => "TEXT", "nullable" => true, "default" => nil, "pk" => false }] }, studio(app, "db/rows?table=empty")[1])
    status, data = studio(app, "db/rows?table=logins&page=99999999999999999999999&perPage=100")
    assert_equal [200, []], [status, data["items"]]
    { "" => [260, 25], "&page=2" => [235, 25], "&page=11" => [10, 10], "&page=12" => [nil, 0], "&page=0" => [260, 25], "&page=-3" => [260, 25],
      "&page=abc" => [260, 25], "&page=99999999999999999999999" => [nil, 0], "&perPage=1000" => [260, 100], "&perPage=0" => [260, 1],
      "&perPage=x" => [260, 1] }.each do |params, (first, size)|
      status, data = studio(app, "db/rows?table=logins#{params}")
      assert_equal [200, first, size, 260], [status, data["items"].first&.fetch("id"), data["items"].length, data["total"]], params
    end
    row = studio(app, "db/rows?table=logins&perPage=1")[1]["items"].first
    assert_equal ["••••••••", nil, "n259"], row.values_at("password_hash", "api_token", "note")
    # The runner shows at most 200 rows, and says how many there are
    data = query(app, "SELECT * FROM logins ORDER BY id")[1]
    assert_equal ["select", 200, 260, 1, 200], [data["type"], data["rows"].length, data["count"], data["rows"].first["id"], data["rows"].last["id"]]
    assert_kind_of Float, data["durationMs"]
  end

  def test_a_table_that_cannot_be_read_leaves_the_others
    conn = connect!
    conn.execute("CREATE TABLE fine (id INTEGER)")
    conn.execute("CREATE TABLE gone (id INTEGER)")
    app = make_app
    # (as a virtual table whose module isn't loaded here)
    conn.define_singleton_method(:query_one) do |sql, params = []|
      raise Lyn::Db::Error, "SQLite error: no such module: no_such_module" if sql.include?('"gone"')
      super(sql, params)
    end
    status, data = studio(app, "db/tables")
    assert_equal 200, status
    rows = data["tables"].to_h { |t| [t["name"], t] }
    assert_equal 0, rows["fine"]["rows"]
    assert_nil rows["gone"]["rows"]
    assert_match(/no_such_module/, rows["gone"]["error"])
    assert_equal 422, studio(app, "db/rows?table=gone")[0]
  end

  def test_without_a_database
    app = make_app
    assert_equal [200, { "connected" => false, "tables" => [] }], studio(app, "db/tables")
    assert_equal [200, { "connected" => false, "migrations" => [] }], studio(app, "migrations")
    assert_equal 400, studio(app, "db/rows?table=x")[0]
    ["db/query", "migrations/run", "migrations/rollback"].each do |action|
      status, data = studio(app, action, { "sql" => "SELECT 1" })
      assert_equal [400, "Database is not connected"], [status, data["error"]], action
    end
    overview = studio(app, "overview")[1]
    assert_equal [false, nil, 0], overview.values_at("dbConnected", "dbDriver", "tablesCount")
  end

  # --- SQL Runner -----------------------------------------------------------------------------------------------------

  # What the runner does on its connection never reaches the app's
  def test_the_runner_leaves_the_apps_connection_alone
    [File.join(@dir, "file.sqlite3"), ":memory:"].each do |path|
      conn = connect!(path)
      conn.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER)")
      app = make_app
      ["SELECT * FROM missing", "SELECT * FROM t", "SELECT abs(-9223372036854775808)", "SELECT ("].each { |sql| query(app, sql) }
      assert_equal 0, conn.query_one("PRAGMA query_only")["query_only"], path
      conn.execute("INSERT INTO t (n) VALUES (1)")
      # A transaction left open is rolled back and said so
      status, data = query(app, "BEGIN; INSERT INTO t (n) VALUES (2)", allowWrite: true)
      assert_equal 422, status
      assert_match(/transaction/, data["error"])
      status, = query(app, "BEGIN; INSERT INTO nowhere VALUES (2)", allowWrite: true)
      assert_equal 422, status
      refute_predicate conn.send(:ffi_db), :in_transaction?
      assert_equal 1, conn.query_one("SELECT COUNT(*) AS n FROM t")["n"]
      assert_equal 1, query(app, "BEGIN; INSERT INTO t (n) VALUES (2); COMMIT", allowWrite: true)[1]["affected"]
    end
  end

  def test_a_query_that_never_ends_is_stopped_and_the_app_goes_on
    [File.join(@dir, "slow.sqlite3"), ":memory:"].each do |path|
      conn = connect!(path)
      conn.execute("CREATE TABLE t (id INTEGER)")
      endless = "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT COUNT(*) FROM c"
      rows = "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT x FROM c"
      [endless, rows].each do |sql|
        e = assert_raises(Lyn::Db::Error) { conn.read_only_query(sql, seconds: 0.3) }
        assert_match(/longer than 0.3 seconds/, e.message)
      end
      e = assert_raises(Lyn::Db::Error) { conn.write_statement("INSERT INTO t #{rows}", seconds: 0.3) }
      assert_match(/longer than 0.3 seconds/, e.message)
      assert_equal 0, conn.query_one("SELECT COUNT(*) AS n FROM t")["n"]
      conn.execute("INSERT INTO t VALUES (1)")
    end
  end

  # A request ended from outside (a closed browser, a timeout) in the middle of a read
  def test_a_cancelled_read_does_not_leave_the_connection_read_only
    [File.join(@dir, "cancel.sqlite3"), ":memory:"].each do |path|
      conn = connect!(path)
      conn.execute("CREATE TABLE t (id INTEGER)")
      reading = Thread.new { conn.read_only_query("WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT x FROM c", seconds: 30) }
      sleep 0.2
      reading.kill.join
      conn.execute("INSERT INTO t VALUES (1)")
      assert_equal 1, conn.query_one("SELECT COUNT(*) AS n FROM t")["n"], path
    end
  end

  # A closed connection was closed again when Ruby collected it, and SQLite may have given its address to a new one
  def test_a_closed_connection_is_not_closed_twice
    path = File.join(@dir, "twice.sqlite3")
    conn = connect!(path)
    conn.execute("CREATE TABLE t (id INTEGER)")
    30.times do
      conn.read_only_query("SELECT * FROM t")
      others = Array.new(4) { Lyn::Db::SqliteFfi::Database.new(path, busy_timeout_ms: 1000) }
      GC.start
      others.each { |db| assert_equal [{ "id" => 1 }], db.run("SELECT 1 AS id") }
    end
  end

  def test_while_the_runner_reads_the_app_can_write
    conn = connect!(wal: true)
    conn.execute("CREATE TABLE t (id INTEGER)")
    reading = Thread.new do
      conn.read_only_query("WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT x FROM c", seconds: 1.5)
    rescue Lyn::Db::Error
      :stopped
    end
    sleep 0.2
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    conn.execute("INSERT INTO t VALUES (1)")
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0, :<, 1
    assert_equal :stopped, reading.value
  end

  def test_affected_rows
    conn = connect!
    conn.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER)")
    app = make_app
    { "INSERT INTO t (n) VALUES (1), (2), (3)" => 3, "UPDATE t SET n = 5 WHERE n > 1" => 2, "CREATE TABLE u (id INTEGER)" => 0,
      "PRAGMA user_version = 5" => 0, "DELETE FROM t" => 3, "DROP TABLE u" => 0 }.each do |sql, affected|
      status, data = query(app, sql, allowWrite: true)
      assert_equal [200, "statement", affected], [status, data["type"], data["affected"]], sql
    end
  end

  # Only true, what the page's switch sends: anything else leaves the guard on
  def test_only_true_allows_writing
    conn = connect!
    conn.execute("CREATE TABLE t (id INTEGER PRIMARY KEY)")
    app = make_app
    [false, nil, 0, 1, "", "0", "1"].each do |value|
      assert_equal 403, query(app, "INSERT INTO t VALUES (1)", allowWrite: value)[0], value.inspect
      assert_equal 200, query(app, "SELECT * FROM t", allowWrite: value)[0], value.inspect
    end
    [2, 1.0, "true", "yes", "on", [1], [true], [], {}, { "a" => true }].each do |value|
      assert_includes [403, 422], query(app, "INSERT INTO t VALUES (1)", allowWrite: value)[0], value.inspect
    end
    assert_empty conn.query("SELECT * FROM t")
    assert_equal 200, query(app, "INSERT INTO t VALUES (1)", allowWrite: true)[0]
  end

  # Studio's page shows the default connection; what listed all of them before it still answers
  def test_every_connection
    app = make_app
    assert_equal [200, { "connections" => [], "migrations" => [] }], studio(app, "database")
    conn = connect!
    conn.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, password_hash TEXT, photo BLOB)")
    60.times { |i| conn.execute("INSERT INTO users VALUES (?, ?, ?, ?)", [i + 1, i.zero? ? "x" * 400 : "<b>U#{i}</b>", "hash#{i}", nil]) }
    reports = Lyn::Db.connect(File.join(@dir, "reports.sqlite3"), name: :reports)
    odd_tables!(reports)
    reports.execute("CREATE TABLE files (body BLOB); INSERT INTO files VALUES (X'FF00')")
    Lyn::Db.register(:down) { raise Lyn::Db::Error, "no route to the server" }
    assert_equal [200, { "name" => "down", "error" => "no route to the server", "tables" => [] }], studio(app, "database").then { |s, d| [s, d["connections"].last] }
    refute_includes conn.tables, "_lyn_migrations", "looking creates no table"

    write("database/migrations/001_tags.rb", "Lyn::Db.migration do\n  up { |s| s.create(\"tags\") { |t| t.id } }\nend\n")
    data = studio(app, "database")[1]
    assert_equal [{ "name" => "001_tags", "ranAt" => nil, "batch" => nil }], data["migrations"]
    by_name = data["connections"].to_h { |c| [c["name"], c] }
    assert_includes by_name["default"]["tables"], { "name" => "users", "rows" => 60, "columns" => %w[id name password_hash photo] }
    assert_equal ["sqlite", (ODD_NAMES + ["files"]).sort], [by_name["reports"]["dialect"], by_name["reports"]["tables"].map { |t| t["name"] }.sort]

    rows = ->(**query) { studio(app, "database/table?#{URI.encode_www_form(query)}") }
    status, data = rows.(connection: "default", table: "users", page: 2)
    assert_equal [200, true, 2, 2, 10], [status, *data.values_at("ok", "page", "pages"), data["rows"].length]
    assert_equal ["1", "#{'x' * 300}…", "••••••••", nil], data["rows"].last
    ODD_NAMES.each { |name| assert_equal [[ODD_NAMES.index(name).to_s, name]], rows.(connection: "reports", table: name)[1]["rows"], name }
    assert_equal [["(2 bytes)"]], rows.(connection: "reports", table: "files")[1]["rows"]
    assert_equal [[], 1], rows.(connection: "default", table: "users", page: 10**30)[1].then { |d| [d["rows"], d["page"] / 10**12] }
    [{ connection: "x", table: "users" }, { connection: "reports", table: "users" }, { connection: "default", table: "users\";DROP" }, { table: "users" }, {}].each do |query|
      assert_equal 404, rows.(**query)[0], query.inspect
    end
  end

  def test_connections_that_cannot_answer
    conn = connect!
    app = make_app
    write("database/migrations/001_tags.rb", "Lyn::Db.migration do\n  up { |s| s.create(\"tags\") { |t| t.id } }\nend\n")
    conn.execute("CREATE TABLE _lyn_migrations (something_else)")
    status, data = studio(app, "database")
    assert_equal [200, [], []], [status, data["connections"], data["migrations"]]
    assert_kind_of String, data["error"]
    conn.define_singleton_method(:columns) { |_table| raise Lyn::Db::Error, "the table is locked" }
    assert_equal [422, { "error" => "the table is locked" }], studio(app, "database/table?connection=default&table=_lyn_migrations")
  end

  # The events of an app whose processes share them in the database (Lyn::Live.use_database)
  def test_live_events_in_the_database
    app = make_app
    connect!
    Lyn::Live.use_database
    %w[created shipped].each { |action| assert_equal 200, studio(app, "live/notify", { channel: "orders", payload: { action: action } })[0] }
    events = studio(app, "live")[1]["events"]
    assert_equal [["orders", { "action" => "shipped" }], ["orders", { "action" => "created" }]], events.map { |e| e.values_at("channel", "payload") }
    assert_equal events.first["id"], studio(app, "live")[1]["cursor"]
  end

  def test_the_files_behind_the_diagnostics
    app = make_app({ "ui/components/Tap.lynr" => "def Tap(n: 1)\n  count = state(n)\n  <button onClick={-> { count += 1 }}>{count}</button>\nend\n" })
    status, data = studio(app, "diagnostics/files")
    assert_equal 200, status
    assert_equal ["ui/components/Tap.lynr", "ui/pages/index.lynr"], data["files"].map { |f| f["file"] }.sort
    tap = data["files"].find { |f| f["file"].end_with?("Tap.lynr") }
    assert_operator tap["jsBytes"], :>, 0
    assert_equal [{ "name" => "Tap", "interactive" => true, "stateVars" => ["count"], "liveVars" => [], "callCount" => 0, "line" => 1 }], tap["components"]
    assert_equal data["files"].length, studio(app, "diagnostics")[1]["files"]
    write("ui/pages/broken.lynr", "def Broken\n  <p>\nend\n")
    assert_equal 200, studio(app, "diagnostics/files")[0], "one that doesn't compile is only left out"
  end

  # Each of these writes, or does more than read, and is refused while "Allow write queries" is off
  def test_the_read_guard_has_no_way_around
    conn = connect!
    conn.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, n TEXT); INSERT INTO t VALUES (1, 'a')")
    app = make_app
    out = File.join(@dir, "stolen.sqlite3")
    ["INSERT INTO t VALUES (2, 'b')", "SELECT 1; DELETE FROM t", "SELECT 1;\nDROP TABLE t;", "/* SELECT */ DELETE FROM t", "-- \nDELETE FROM t",
     "WITH x AS (SELECT 1) DELETE FROM t", "WITH x AS (SELECT 1) INSERT INTO t SELECT 2, 'x'", "WITH x AS (SELECT 1) UPDATE t SET n = 'z'",
     "EXPLAIN DELETE FROM t", "REPLACE INTO t VALUES (1, 'z')", "PRAGMA user_version = 7", "PRAGMA user_version(7)", "PRAGMA main.user_version = 7",
     "PRAGMA writable_schema = ON", "PRAGMA journal_mode = DELETE", "PRAGMA query_only = OFF", "ATTACH '#{out}' AS o", "VACUUM INTO '#{out}'", "VACUUM", "REINDEX",
     "BEGIN", "COMMIT", "SAVEPOINT s", "\uFEFFDELETE FROM t", "DELETE\u00A0FROM t", "SELECT writefile('#{out}', 'x')", "SELECT load_extension('x')",
     "SELECT readfile('/etc/hosts')", "SELECT edit('x')", "SELECT \"load_extension\"('x')", "SELECT fts3_tokenizer('simple')", "ALTER TABLE t RENAME TO u",
     "SELECT 1 /* unclosed", "SELECT 'unclosed", "", ";", "CREATE TEMP TABLE x (y)", "ANALYZE", "SELECT 1\0; DELETE FROM t"].each do |sql|
      status, data = query(app, sql)
      assert_includes [400, 403], status, "#{sql.inspect}: #{data}"
      assert_kind_of String, data["error"]
    end
    # Even if one got past the words, the connection itself refuses to write
    assert_raises(Lyn::Db::Error) { conn.read_only_query("DELETE FROM t") }
    assert_equal [{ "id" => 1, "n" => "a" }], conn.query("SELECT * FROM t")
    assert_equal 0, conn.query_one("PRAGMA user_version")["user_version"]
    refute File.exist?(out)
    ["SELECT 1", " select 1 ; ", "SELECT 'a; DELETE FROM t' AS x", "SELECT 1 -- DELETE", "/* c */ SELECT 1", "WITH x AS (SELECT 1 AS a) SELECT * FROM x", "VALUES (1)",
     "EXPLAIN QUERY PLAN SELECT * FROM t", "PRAGMA table_info(t)", "PRAGMA user_version", 'SELECT "n" FROM [t]', "SELECT replace(n, 'a', 'b') FROM t"].each do |sql|
      assert_equal 200, query(app, sql)[0], sql
    end
  end

  # On the others, where the words, comments and quotes are different
  def test_the_read_guard_on_mysql_and_postgresql
    guard = Lyn::Studio::SqlGuard
    refused = {
      "mysql" => ["SELECT 1 --1", "SELECT 1 # x\n; DELETE FROM t", "SELECT 1 /*! INTO OUTFILE '/tmp/x' */", "SELECT 1 /*M! ; */", "SELECT '\\'; DELETE FROM t; -- '",
                  "SELECT \"\\\"; DELETE FROM t; -- \"", "SELECT * FROM t INTO OUTFILE '/tmp/x'", "SELECT 1 INTO @a", "SELECT 1 INTO/**/DUMPFILE 'x'", "SELECT 1.0INTO @a",
                  "SELECT load_file('/etc/passwd')", "SELECT LOAD_FILE ('/etc/passwd')", "SELECT * FROM t FOR UPDATE", "SELECT get_lock('a', 10)", "SELECT sleep(100)",
                  "SELECT benchmark(1, 1)", "SHOW TABLES; DROP TABLE t", "SHOW TABLES INTO OUTFILE 'x'", "EXPLAIN ANALYZE DELETE FROM t", "DESCRIBE ANALYZE DELETE FROM t", "CALL p()", "SET GLOBAL x = 1",
                  "HANDLER t OPEN", "DO sleep(1)", "LOAD DATA INFILE 'x' INTO TABLE t", "WITH x AS (SELECT 1) DELETE FROM t", "SELECT sys_exec('id')"],
      "pgsql" => ["SELECT $$a$$", "SELECT $x$ ; $x$", "SELECT pg_read_file('/etc/passwd')", "SELECT \"pg_read_file\"('/etc/passwd')", "SELECT pg_catalog.pg_ls_dir('/')",
                  "SELECT lo_import('/etc/passwd')", "SELECT nextval('s')", "SELECT setval('s', 1)", "SELECT set_config('a.b', 'c', false)", "SELECT pg_terminate_backend(1)", "SELECT pg_sleep(9)",
                  "SELECT * INTO u FROM t", "COPY t TO PROGRAM 'id'", "EXPLAIN (ANALYZE true, BUFFERS) INSERT INTO t VALUES (1)", "SELECT dblink('host=x', 'DELETE')",
                  "SELECT query_to_xml('delete from t', true, true, '')", "SELECT * FROM t FOR NO KEY UPDATE", "WITH x AS (DELETE FROM t RETURNING *) SELECT * FROM x",
                  "WITH x AS (MERGE INTO t USING u ON true WHEN MATCHED THEN DELETE) SELECT 1", "SELECT E'\\''; DELETE FROM t; --'", "SELECT U&\"pg\\005fsleep\"(1)", "DO $$ BEGIN END $$",
                  "SELECT /* a /* b */ c */ 1", "SHOW ALL; DROP TABLE t", "LISTEN x"]
    }
    refused.each { |driver, list| list.each { |sql| assert_kind_of String, guard.problem(sql, driver), "#{driver}: #{sql}" } }
    { "mysql" => ["SELECT 1 -- x", "SELECT 1 --", "SHOW TABLES", "SHOW CREATE TABLE t", "DESCRIBE t", "SELECT `update` FROM `t`", "SELECT count(*) FROM t WHERE name = 'it''s; DELETE'", "EXPLAIN SELECT 1;"],
      "pgsql" => ["SELECT a::text, $1 FROM t", "SHOW server_version", "SELECT data #>> '{a}' FROM t", "SELECT m[1] FROM t", "SELECT 1 --1", "WITH x AS (SELECT 1) SELECT * FROM x", "SELECT \"order\" FROM \"t\""] }
      .each { |driver, list| list.each { |sql| assert_nil guard.problem(sql, driver), "#{driver}: #{sql}" } }
    assert_match(/space after the dashes/, guard.problem("SELECT 1 --1", "mysql"))
    assert_match(/# comment/, guard.problem("SELECT 1 # x", "mysql"))
    assert_match(/dollar-quoted/, guard.problem("SELECT $$a$$", "pgsql"))
  end

  # The sqlite3 command-line driver (no Fiddle) answers the same
  def test_the_command_line_driver
    conn = Lyn::Db.connect(File.join(@dir, "cli.sqlite3"), driver: :sqlite_cli)
    conn.execute("CREATE TABLE \"order-items\" (id INTEGER PRIMARY KEY, n TEXT)")
    app = make_app({}, { "migrations" => "db/m" })
    assert_equal 1, query(app, "INSERT INTO \"order-items\" (n) VALUES ('é')", allowWrite: true)[1]["affected"]
    assert_equal [{ "id" => 1, "n" => "é" }], studio(app, "db/rows?table=order-items")[1]["items"]
    data = query(app, "SELECT n FROM \"order-items\"")[1]
    assert_equal [[{ "n" => "é" }], 1], data.values_at("rows", "count")
    assert_empty query(app, "SELECT 1 WHERE 0")[1]["rows"]
    assert_equal 422, query(app, "SELECT * FROM missing")[0]
    assert_raises(Lyn::Db::Error) { conn.read_only_query("DELETE FROM \"order-items\"") }
    write("db/m/1_t.sql", "CREATE TABLE t (id INTEGER)\n-- down\nDROP TABLE t")
    assert_equal ["1_t"], studio(app, "migrations/run", {})[1]["applied"]
    assert_empty studio(app, "migrations/run", {})[1]["applied"]
    assert_equal ["1_t"], studio(app, "migrations/rollback", {})[1]["rolledBack"]
  end

  # --- Migrations -----------------------------------------------------------------------------------------------------

  def test_looking_at_migrations_changes_nothing
    conn = connect!
    write("database/migrations/001_a.sql", "CREATE TABLE a (id INTEGER);\n-- down\nDROP TABLE a;")
    write("database/migrations/002_b.rb", "Lyn::Db.migration do\n  up { |s| s.create('b') { |t| t.id } }\n  down { |s| s.drop('b') }\nend\n")
    app = make_app
    _, data = studio(app, "migrations")
    assert_equal ["database/migrations", [["001_a", "pending", nil, nil], ["002_b", "pending", nil, nil]]],
                 [data["directory"], data["migrations"].map { |m| m.values_at("migration", "status", "batch", "ran_at") }]
    refute_includes conn.tables, "_lyn_migrations", "looking creates no table"
    _, ran = studio(app, "migrations/run", {})
    assert_equal [true, %w[001_a 002_b], ["ran", 1]], [ran["ok"], ran["applied"], ran["migrations"].last.values_at("status", "batch")]
    assert_kind_of String, ran["migrations"].last["ran_at"]
    File.delete(File.join(@dir, "database/migrations/001_a.sql"))
    gone = studio(app, "migrations")[1]["migrations"]
    assert_equal [["002_b", "ran"], ["001_a", "ran"]], gone.map { |m| m.values_at("migration", "status") }, "one whose file is gone is listed too"
    status, data = studio(app, "migrations/rollback", {})
    assert_equal 422, status
    assert_match(/001_a has no down part/, data["error"])
  end

  # A table made by an older version has no batch column
  def test_a_migrations_table_without_batches
    conn = connect!
    conn.execute("CREATE TABLE _lyn_migrations (name TEXT PRIMARY KEY, applied_at TEXT NOT NULL); INSERT INTO _lyn_migrations VALUES ('001_a', '2024-01-01')")
    write("database/migrations/001_a.sql", "CREATE TABLE a (id INTEGER)")
    app = make_app
    assert_equal ["001_a", "ran", 1, "2024-01-01"], studio(app, "migrations")[1]["migrations"].first.values_at("migration", "status", "batch", "ran_at")
    refute_includes conn.columns("_lyn_migrations"), "batch"
    assert_empty studio(app, "migrations/run", {})[1]["applied"]
    assert_includes conn.columns("_lyn_migrations"), "batch"
  end

  def test_a_failing_migration_leaves_nothing
    conn = connect!
    write("database/migrations/001_a.sql", "CREATE TABLE a (id INTEGER); INSERT INTO nowhere VALUES (1)")
    write("database/migrations/002_b.rb", "raise 'broken file'")
    app = make_app
    status, data = studio(app, "migrations")
    assert_equal 500, status
    assert_match(/broken file/, data["error"])
    File.delete(File.join(@dir, "database/migrations/002_b.rb"))
    status, data = studio(app, "migrations/run", {})
    assert_equal 422, status
    assert_match(/nowhere/, data["error"])
    refute_includes conn.tables, "a"
    assert_equal "pending", studio(app, "migrations")[1]["migrations"].first["status"]
  end

  # The button pressed twice, or the page and `lynr migrate` together
  def test_two_runs_at_once_apply_a_migration_once
    app = make_app({}, { "database" => "database/app.sqlite" })
    3.times { |i| write("database/migrations/00#{i}_t#{i}.sql", "CREATE TABLE t#{i} (id INTEGER); INSERT INTO t#{i} VALUES (1)") }
    answers = 4.times.map { Thread.new { studio(app, "migrations/run", {}) } }.map(&:value)
    assert_equal [200], answers.map(&:first).uniq, answers.inspect
    assert_equal %w[000_t0 001_t1 002_t2], answers.flat_map { |_, d| d["applied"] }.sort
    # In processes of their own
    write("database/migrations/010_z.sql", "CREATE TABLE z (id INTEGER)")
    runs = 3.times.map { Thread.new { run_lynr("migrate") } }.map(&:value)
    assert_equal [true], runs.map { |_o, _e, st| st.success? }.uniq, runs.map { |o, e, _| o + e }.join
    assert_equal 1, runs.map(&:first).join.scan("010_z").length
    assert_includes Lyn::Db.connection.tables, "z"
  end

  # --- Queue ----------------------------------------------------------------------------------------------------------

  STORES = { "memory" => ->(_dir) { Lyn::Queue.reset! }, "folder" => ->(dir) { Lyn::Queue.use_directory(File.join(dir, "jobs")) },
             "table" => ->(_dir) { Lyn::Queue.use_database } }.freeze

  def test_the_queue_in_every_store
    connect!
    STORES.each do |name, use|
      use.call(@dir)
      during = nil
      app = make_app
      Lyn::Queue.define("boom", max_attempts: 1) { |_p| raise ArgumentError, "no <b>luck</b>" }
      Lyn::Queue.define("fine") { |_p, job| during = studio(app, "queue")[1]; job.progress(40, "half"); 1 }
      Lyn::Queue.dispatch("boom", { "to" => "é </script>" }, priority: 9)
      Lyn::Queue.dispatch("fine", { "n" => 1 }, unique_key: "u")
      Lyn::Queue.dispatch("fine", {}, delay: 3600)
      now = Time.now.to_f
      data = studio(app, "queue")[1]
      assert_equal [true, true], data.values_at("connected", "initialized")
      assert_equal({ "pending" => 2, "delayed" => 1, "reserved" => 0, "failed" => 0, "queues" => { "default" => 3 } }, data["stats"], name)
      data["jobs"].each do |j|
        # Unix seconds, as numbers: the page compares them with the clock and makes dates of them
        %w[availableAt createdAt].each { |k| assert_kind_of Numeric, j[k], "#{name} #{k}" }
        assert_in_delta now, j["createdAt"], 60
        assert_nil j["reservedAt"]
        assert_kind_of Integer, j["id"]
      end
      assert_equal 1, data["jobs"].count { |j| j["availableAt"] > now + 3000 }

      assert_equal [200, 2], studio(app, "queue/work", {}).then { |s, d| [s, d["processed"]] }, name
      running = during["jobs"].find { |j| j["reservedAt"] }
      assert_in_delta now, running["reservedAt"], 60
      assert_equal ["process #{Process.pid}", "u", 1], running.values_at("reservedBy", "uniqueKey", "attempts")
      assert_equal 1, during["stats"]["reserved"]

      data = studio(app, "queue")[1]
      failed = data["failed"].first
      assert_equal ["boom", "ArgumentError", "no <b>luck</b>", '{"to":"é </script>"}'], failed.values_at("name", "exception_class", "error_message", "payload")
      done = data["progress"].find { |p| p["status"] == "completed" }
      assert_equal ["fine", 100, "half", 1, running["id"]], done.values_at("name", "progress", "message", "result", "jobId")
      assert_in_delta now, done["updatedAt"], 60

      # The id goes back as it was sent: a number, the same number as text, or the app's own id
      own_id = Lyn::Queue.all_jobs.find { |j| j["name"] == "boom" }["id"]
      [failed["id"], failed["id"].to_s, own_id].each do |id|
        status, again = studio(app, "queue/retry", { "id" => id })
        assert_equal [200, 1, failed["id"]], [status, again["retried"], again["jobId"]], "#{name} #{id.inspect}"
        studio(app, "queue/work", { "maxJobs" => 1 })
      end
      [1.5, 0, -1, "x", "1.5", 2**60, "job_zz", " ", ""].each do |id|
        assert_includes [400, 422], studio(app, "queue/retry", { "id" => id })[0], "#{name} #{id.inspect}"
      end
      assert_equal 404, studio(app, "queue/retry", { "id" => 123 })[0]
      assert_equal 404, studio(app, "queue/forget", { "id" => 123 })[0]
      assert_equal [true, 1], studio(app, "queue/forget", { "id" => failed["id"].to_s })[1].values_at("ok", "removed")
      assert_equal [true, 0], studio(app, "queue/forget", { "all" => true })[1].values_at("ok", "removed")
      assert_equal 0, studio(app, "queue/retry", { "all" => true })[1]["retried"]
      assert_equal 0, studio(app, "queue/work", { "queue" => "emails" })[1]["processed"], "there is no other queue"
    end
  end

  def test_an_unknown_job_says_so_without_inventing_an_exception
    app = make_app
    Lyn::Queue.dispatch("nobody", {}, max_attempts: 1)
    studio(app, "queue/work", {})
    failed = studio(app, "queue")[1]["failed"].first
    assert_equal ["", "No job handler defined for 'nobody'"], failed.values_at("exception_class", "error_message")
  end

  def test_a_failed_job_retried_twice_at_once_runs_once
    runs = Queue.new
    Lyn::Queue.define("once", max_attempts: 1) { runs << 1; raise "x" }
    Lyn::Queue.dispatch("once")
    app = make_app
    studio(app, "queue/work", {})
    id = studio(app, "queue")[1]["failed"].first["id"]
    codes = 4.times.map { Thread.new { studio(app, "queue/retry", { "id" => id })[0] } }.map(&:value)
    assert_equal [200, 404, 404, 404], codes.sort
    4.times.map { Thread.new { studio(app, "queue/work", { "maxJobs" => 5 }) } }.each(&:join)
    assert_equal 2, runs.size, "the first run and one retry"
  end

  def test_without_jobs_or_cache
    app = make_app
    data = studio(app, "queue")[1]
    assert_equal [[], [], [], {}], [data["jobs"], data["failed"], data["progress"], data["stats"]["queues"]]
    assert_equal [200, 0], studio(app, "queue/work", {}).then { |s, d| [s, d["processed"]] }
    cache = studio(app, "cache")[1]
    assert_equal [[], nil], cache.values_at("entries", "error")
    assert_kind_of Integer, cache["now"]
  end
end
