# frozen_string_literal: true

require "minitest/autorun"
require_relative "support/live_event_cases"

# What only a PostgreSQL server shows: ids given before the COMMIT, locks that CREATE statements wait for, users without
# the right to create, a transaction begun on the driver. Runs where TEST_POSTGRES_URL names a database that may be emptied
# and the gems activerecord and pg are there (in CI, a job of its own).
if ENV["TEST_POSTGRES_URL"]
  require "active_record"
  ActiveRecord::Base.establish_connection(ENV["TEST_POSTGRES_URL"])

  class PostgresTest < Minitest::Test
    include LiveEventCases

    # Two connections of one server. (@other has its tables in a schema of its own, as another database would)
    def setup
      @raw = []
      @events = open_db(:events)
      %w[lyn_a lyn_b].each { |s| @events.execute("DROP SCHEMA IF EXISTS #{s} CASCADE"); @events.execute("CREATE SCHEMA #{s}") }
      @other = open_db(:other)
    end

    def teardown
      Lyn::Live.reset!
      Lyn::Db.reset!
      Lyn::Queue.reset!
      @raw.each(&:disconnect!)
    end

    # name: which schema its tables are in. A test that waits for a lock fails, it doesn't hang
    def open_db(name, user: nil)
      config = ActiveRecord::Base.connection_db_config.configuration_hash
      config = config.merge(username: user, password: user) if user
      native = ActiveRecord::ConnectionAdapters::PostgreSQLAdapter.new(config)
      @raw << native
      native.execute("SET client_min_messages = warning")
      native.execute("SET search_path TO #{name == :other ? 'lyn_b' : 'lyn_a'}")
      native.execute("SET lock_timeout = '2s'")
      Lyn::Db::Connection.new(native: native)
    end

    def test_ids_come_from_the_tables_own_counter
      before = (Time.now.to_f * 1000).to_i
      start_live
      first = Lyn::Live.notify("orders", 1).id
      assert_operator first, :>=, before
      assert_equal first + 1, Lyn::Live.notify("orders", 2).id
    end

    # Begun by the app on its ActiveRecord connection, not with Lyn's transaction
    def test_a_transaction_begun_on_the_driver
      start_live
      Lyn::Live.notify("orders", "table")
      @events.native.transaction do
        Lyn::Live.notify("orders", "one")
        Order.create({ "title" => "row" })
        assert_equal 1, heard.length, "before the COMMIT"
      end
      assert_equal 3, heard.length
      assert_raises(RuntimeError) { @events.native.transaction { Order.create({ "title" => "no" }); raise "back" } }
      @events.native.transaction do
        @events.native.transaction(requires_new: true) { Lyn::Live.notify("orders", "savepoint"); raise ActiveRecord::Rollback }
      end
      assert_equal 3, heard.length

      # The events' connection is in one, the write is made elsewhere
      start_live(writes: @other)
      before = Lyn::Live.cursor
      assert_raises(RuntimeError) { @events.native.transaction { Order.create({ "title" => "kept" }); raise "back" } }
      assert_equal 1, heard(before).length
      @other.native.transaction { Order.create({ "title" => "kept" }) }
      assert_equal 2, heard(before).length

      # BEGIN on the driver itself, which ActiveRecord doesn't know of: stored in that transaction, without an error
      @events.native.execute("BEGIN")
      Lyn::Live.notify("orders", "raw")
      @events.native.execute("COMMIT")
      assert_equal 3, heard(before).length
    end

    # Two workers and two dispatchers, each with a connection of its own
    def test_the_queue_with_two_workers
      Lyn::Db.connect(native: @events.native, name: :one)
      Lyn::Db.connect(native: open_db(:events).native, name: :two)
      queues = %i[one two].map { |name| Lyn::Queue::DatabaseManager.new(connection: name) }
      ran = Thread::Queue.new
      queues.each { |queue| queue.define("pay") { |payload| ran << payload["n"] } }
      queues[0].dispatch("pay", { "n" => -1 })
      queues.map { |queue| Thread.new { 30.times { |n| queue.dispatch("pay", { "n" => n }, unique_key: "order-#{n}") } } }.each(&:join)
      queues.map { |queue| Thread.new { queue.work(stop: -> { queue.stats["queued"].zero? }, pause: 0) } }.each(&:join)
      assert_equal (-1...30).to_a, Array.new(ran.size) { ran.pop }.sort
    end

    # Lyn's own tables are looked for first: CREATE INDEX IF NOT EXISTS would wait for the open transaction
    def test_nobody_waits_for_an_open_transaction
      start_live
      Lyn::Queue.use_database(connection: :events)
      Lyn::Queue.define("note") { nil }
      Lyn::Live.notify("orders", 1)
      Lyn::Queue.dispatch("note")
      Lyn::Permissions.ensure_tables!
      open = open_db(:events)
      open.execute("BEGIN")
      open.execute("INSERT INTO #{TABLE} (channel, created_at) VALUES ('orders', 1)")
      open.execute("UPDATE _lyn_jobs SET priority = priority")
      Lyn::Permissions.own_tables(open).each_key { |t| open.execute("LOCK TABLE #{t} IN ROW EXCLUSIVE MODE") }

      again = open_db(:events) # a new process
      %i[default events].each { |name| Lyn::Db.register(name) { again } }
      Lyn::Permissions.reset!
      Lyn::Live.use_database(connection: :events)
      Lyn::Queue.use_database(connection: :events)
      Lyn::Live.notify("orders", 2)
      Lyn::Queue.dispatch("note")
      Lyn::Permissions.ensure_tables!
      assert_equal([1, 2], heard.map { |e| e["payload"] })
    ensure
      open&.execute("ROLLBACK")
    end

    # v0.11.2 made REAL columns: a time in seconds was rounded to two minutes, so jobs ran early or late
    def test_the_times_of_jobs_are_exact
      Lyn::Db.reset!
      Lyn::Db.register(:events) { @events }
      @events.execute("CREATE TABLE _lyn_jobs (id TEXT PRIMARY KEY, name TEXT NOT NULL, status TEXT NOT NULL, priority INTEGER NOT NULL DEFAULT 0, " \
                      "available_at REAL NOT NULL, lease_until REAL, unique_key TEXT, owner TEXT, created_at REAL NOT NULL, claim TEXT, record TEXT NOT NULL)")
      2.times do
        Lyn::Queue.use_database(connection: :events)
        Lyn::Queue.define("note") { nil }
        id = Lyn::Queue.dispatch("note", {}, delay: 30)
        row = @events.query_one("SELECT available_at FROM _lyn_jobs WHERE id = ?", [id])
        assert_in_delta Time.now.to_f + 30, row["available_at"].to_f, 2
        assert_nil Lyn::Queue.work_next, "not yet due"
        @events.execute("DROP TABLE _lyn_jobs")
      end
    end

    def test_roles_and_groups
      Lyn::Db.reset!
      Lyn::Db.register(:default) { @events }
      Lyn::Permissions.reset!
      Lyn::Permissions.ensure_tables!
      role = Lyn::Permissions.create_role("Editor", permissions: %w[posts.edit posts.view])
      group = Lyn::Permissions.create_user_group("Writers", role_ids: [role["id"]], member_ids: ["7"])
      assert_equal %w[posts.edit posts.view], Lyn::Permissions.get_role(role["id"])["permissions"].sort
      assert_equal ["7"], Lyn::Permissions.get_user_group(group["id"])["memberIds"].map(&:to_s)
      assert Lyn::Permissions.allowed?("posts.edit", { "id" => 7 })
      refute Lyn::Permissions.allowed?("posts.edit", { "id" => 8 })
      Lyn::Permissions.delete_role(role["id"])
      refute_equal role["id"], Lyn::Permissions.create_role("Next")["id"], "an id isn't given again"
    ensure
      Lyn::Permissions.reset!
    end

    # Studio's SQL runner: a read that never ends must not hold the connection
    # ActiveRecord's own count, also of a row that a trigger leaves out, and ids that a browser would round
    def test_how_many_rows_a_write_changed
      @events.execute("CREATE TABLE parcels (id BIGINT PRIMARY KEY, name TEXT)")
      @events.execute("CREATE FUNCTION no_change() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NULL; END'")
      one = 9_007_199_254_740_993
      [one, one - 1].each { |id| @events.table("parcels").insert("id" => id, "name" => "a") }
      rows = @events.table("parcels").where("id", one)
      assert_equal [1, 1, 0], [rows.update_count("name" => "b"), rows.delete_count, rows.delete_count]
      assert_equal [{ "id" => one - 1, "name" => "a" }], @events.table("parcels").get
      @events.execute("CREATE TRIGGER t BEFORE UPDATE OR DELETE ON parcels FOR EACH ROW EXECUTE FUNCTION no_change()")
      rows = @events.table("parcels")
      assert_equal [0, 0, 1], [rows.update_count("name" => "b"), rows.delete_count, rows.count]
    end

    def test_the_sql_runner_stops_after_its_time
      since = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      error = assert_raises(StandardError) { @events.read_only_query("SELECT pg_sleep(20)", seconds: 0.3) }
      assert_match(/statement timeout/, error.message)
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - since, :<, 10
      assert_equal [[{ "n" => 1 }], 1], @events.read_only_query("SELECT 1 AS n")
      assert_equal "0", @events.query_one("SHOW statement_timeout")["statement_timeout"], "only for that read"
      # "Allow write queries": the app's own connection is as it was afterwards
      @events.execute("SET statement_timeout = '9s'")
      @events.execute("CREATE TABLE written (n INTEGER)")
      assert_equal 2, @events.write_statement("INSERT INTO written VALUES (1), (2)")
      assert_match(/statement timeout/, assert_raises(StandardError) { @events.write_statement("INSERT INTO written SELECT 1 FROM pg_sleep(5)", seconds: 0.2) }.message)
      assert_match(/didn't end it/, assert_raises(Lyn::Db::Error) { @events.write_statement("BEGIN; DELETE FROM written") }.message)
      assert_raises(StandardError) { @events.write_statement("BEGIN; DELETE FROM written; SELECT nothing") }
      assert_equal [2, "9s"], [@events.query_one("SELECT COUNT(*) AS n FROM written")["n"], @events.query_one("SHOW statement_timeout")["statement_timeout"]]
      @events.write_statement("BEGIN; DELETE FROM written; COMMIT")
      @events.native.transaction do
        assert_equal 1, @events.write_statement("INSERT INTO written VALUES (3)")
      end
      assert_equal 1, @events.query_one("SELECT COUNT(*) AS n FROM written")["n"]
    end

    def test_administrators_behind_other_accounts
      Lyn::Db.reset!
      Lyn::Db.register(:default) { @events }
      @events.execute("CREATE TABLE users (id SERIAL PRIMARY KEY, email TEXT, role VARCHAR(40))")
      @events.execute("INSERT INTO users (email, role) SELECT 'c' || n, 'member' FROM generate_series(1, 300) AS n")
      @events.execute("INSERT INTO users (email, role) VALUES ('ada', ' Admin')")
      assert_equal ["ada"], Lyn::Auth.impersonatable_accounts(50, roles: %w[admin owner]).map { |row| row["email"] }
    end

    def test_a_user_without_the_right_to_create
      start_live
      Lyn::Queue.use_database(connection: :events)
      Lyn::Queue.define("note") { nil }
      Lyn::Live.notify("orders", 1)
      Lyn::Queue.dispatch("note")
      @events.execute("DROP ROLE IF EXISTS lyn_limited")
      @events.execute("CREATE ROLE lyn_limited LOGIN PASSWORD 'lyn_limited'")
      @events.execute("GRANT USAGE ON SCHEMA lyn_a TO lyn_limited")
      @events.execute("GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA lyn_a TO lyn_limited")
      @events.execute("GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA lyn_a TO lyn_limited")

      Lyn::Db.register(:events) { open_db(:events, user: "lyn_limited") }
      Lyn::Live.use_database(connection: :events)
      Lyn::Queue.use_database(connection: :events)
      assert_raises(StandardError) { Lyn::Db.connection(:events).execute("CREATE TABLE no (id INTEGER)") }
      Lyn::Live.notify("orders", 2)
      Lyn::Queue.dispatch("note")
      assert_equal 2, heard.length
      assert_equal 2, @events.query_one("SELECT COUNT(*) AS n FROM _lyn_jobs")["n"].to_i
    ensure
      @events.execute("DROP OWNED BY lyn_limited")
      @events.execute("DROP ROLE lyn_limited")
    end
  end
end
