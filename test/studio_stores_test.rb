# frozen_string_literal: true

require_relative "support/parity_app"

# Studio with other places for the cache, the queue and the data than this process's memory and SQLite's library:
# files, Redis, a database table, the sqlite3 program, and a connection of ActiveRecord's kind.
class StudioStoresTest < Minitest::Test
  include ParityApp

  # Enough of a Redis server for Lyn::Cache::RedisStore, with real matching and expiry
  class Redis
    attr_reader :port, :data, :commands

    def initialize(password: nil)
      @password = password
      @data = {}
      @commands = []
      @server = TCPServer.new("127.0.0.1", 0)
      @port = @server.addr[1]
      @thread = Thread.new { loop { serve(@server.accept) } }
      @thread.report_on_exception = false
    end

    def stop
      @thread.kill
      @server.close
    end

    def serve(sock)
      signed_in = @password.nil?
      while (line = sock.gets("\r\n"))
        args = Array.new(line[1..].to_i) { sock.gets("\r\n").then { |l| sock.read(l[1..].to_i).tap { sock.read(2) } }.force_encoding("UTF-8") }
        @commands << args
        if args[0] == "AUTH"
          signed_in = args[1] == @password
          sock.write(signed_in ? "+OK\r\n" : "-WRONGPASS invalid password\r\n")
        else
          sock.write(signed_in ? encode(answer(*args)) : "-NOAUTH Authentication required.\r\n")
        end
      end
    rescue SystemCallError
      nil
    ensure
      sock.close
    end

    def encode(value)
      case value
      when nil then "$-1\r\n"
      when :OK then "+OK\r\n"
      when Integer then ":#{value}\r\n"
      when Array then "*#{value.length}\r\n#{value.map { |v| encode(v) }.join}"
      else "$#{value.bytesize}\r\n#{value}\r\n"
      end
    end

    def answer(name, key = nil, *rest)
      @data.delete_if { |_, (_, at)| at && at <= Time.now.to_f }
      case name
      when "GET" then @data[key]&.first
      when "SET"
        return nil if rest.include?("NX") && @data.key?(key)
        @data[key] = [rest[0], rest.include?("EX") ? Time.now.to_f + rest.last.to_i : nil]
        :OK
      when "SETEX" then (@data[key] = [rest[1], Time.now.to_f + rest[0].to_i]) && :OK
      when "DEL" then @data.delete(key) ? 1 : 0
      when "STRLEN" then @data[key].first.bytesize
      when "PTTL" then @data[key][1] ? ((@data[key][1] - Time.now.to_f) * 1000).to_i : -1
      when "SCAN"
        # Two keys a time, as the real one gives them in parts
        found = @data.keys.select { |k| File.fnmatch(rest[1], k, File::FNM_DOTMATCH) }
        from = key.to_i
        [(from + 2 < @data.length ? from + 2 : 0).to_s, @data.keys[from, 2].to_a & found]
      else raise "no #{name}"
      end
    end
  end

  def cache_view(app)
    studio(app, "cache").then { |status, body| assert_equal(200, status) && body }
  end

  # Every store: the keys with their size and expiry, never a value; forget one; flush them all
  def assert_cache_view(app, store, class_name)
    Lyn::Cache.use(store)
    assert_equal [class_name, true, [], nil], cache_view(app).values_at("store", "listed", "entries", "error")
    names = ["user:7", " spaces ", "zoë 😀", "</script>\"'"]
    names.each { |name| Lyn::Cache.put(name, { "secret" => "hunter2" }) }
    Lyn::Cache.put("soon gone", "x", ttl: 90)
    view = cache_view(app)
    entries = view["entries"].to_h { |e| [e["key"], e] }
    assert_equal [*names, "soon gone"].sort, entries.keys.sort
    refute_includes JSON.generate(view), "hunter2"
    assert_operator entries["user:7"]["bytes"], :>=, JSON.generate("secret" => "hunter2").bytesize
    assert_nil entries["user:7"]["expiresAt"]
    assert_in_delta Time.now.to_i + 90, entries["soon gone"]["expiresAt"], 2
    names.each { |name| assert_equal [200, { "ok" => true }], studio(app, "cache/forget", { key: name }) }
    assert_equal ["soon gone"], cache_view(app)["entries"].map { |e| e["key"] }
    assert_equal [200, { "ok" => true }], studio(app, "cache/flush", {})
    assert_empty cache_view(app)["entries"]
  end

  def test_the_cache_in_memory_and_in_files
    app = make_app
    assert_cache_view(app, Lyn::Cache::MemoryStore.new, "MemoryStore")
    dir = File.join(@dir, "cache with space")
    assert_cache_view(app, Lyn::Cache::FileStore.new(dir), "FileStore")

    # Files of another version or half written ones are left out, and expired ones too
    store = Lyn::Cache::FileStore.new(dir)
    store.put("old", 1, ttl: -5)
    store.put("kept", 1)
    write("cache with space/a.cache", "{broken")
    write("cache with space/b.cache", JSON.generate("value" => 1))
    Lyn::Cache.use(store)
    assert_equal ["kept"], cache_view(app)["entries"].map { |e| e["key"] }
    210.times { |i| store.put("many #{i}", i) }
    assert_equal 200, cache_view(app)["entries"].length, "at most 200"
  end

  # Expired values that nobody reads again would fill the disk: they are deleted while others are written
  def test_expired_files_are_deleted
    store = Lyn::Cache::FileStore.new(File.join(@dir, "c"))
    files = -> { Dir[File.join(@dir, "c", "*.cache")].length }
    store.put("a", 1, ttl: 1)
    store.put("b", 1, ttl: 1)
    store.put("c", 1, ttl: 60)
    store.put("d", 1)
    assert_equal 4, files.call
    sleep 1.1
    assert_equal 4, files.call, "not while there is nothing to write"
    store.instance_variable_set(:@prune_at, 0) # (a look every minute: as if that had passed)
    store.put("e", 1)
    assert_equal 3, files.call
    assert_equal [nil, 1, 1, 1], %w[a c d e].map { |k| store.get(k) }
    refute store.add("c", 2)
    assert_equal 1, store.get("c")
    assert store.add("a", 2), "an expired value doesn't count"
  end

  def test_the_cache_in_redis
    app = make_app
    redis = Redis.new(password: "pw")
    redis.data["other-app:1"] = ["\"not ours\"", nil]
    store = Lyn::Cache::RedisStore.new(port: redis.port, password: "pw", prefix: "shop[1]*:")
    assert_cache_view(app, store, "RedisStore")
    assert_equal ["other-app:1"], redis.data.keys, "another application's keys are not listed, and not flushed"
    assert_equal [true, false], [store.add("once", 1, ttl: 30), store.add("once", 2, ttl: 30)]
    assert_equal 1, store.get("once")
    205.times { |i| redis.data["shop[1]*:k#{i}"] = ["1", nil] }
    assert_equal 200, cache_view(app)["entries"].length

    # A wrong password, then no server at all: Studio says so instead of failing
    Lyn::Cache.use(Lyn::Cache::RedisStore.new(port: redis.port, password: "no", prefix: "x:"))
    assert_equal [[], "Redis error: WRONGPASS invalid password"], cache_view(app).values_at("entries", "error")
    # (port 1: nobody listens there. The port of a server that has stopped can be another program's by now. Ruby 3.3 on
    # macOS notices only when it writes: "Broken pipe")
    Lyn::Cache.use(Lyn::Cache::RedisStore.new(port: 1))
    view = cache_view(app)
    assert_empty view["entries"]
    assert_match(/refused|broken pipe/i, view["error"])
    status, answer = studio(app, "cache/flush", {})
    assert_equal 500, status
    assert_match(/refused|broken pipe/i, answer["error"])
  ensure
    redis&.stop
  end

  def test_a_store_that_cannot_list_its_keys
    app = make_app
    Lyn::Cache.use(Object.new.tap { |o| def o.forget(_key) = true })
    assert_equal ["custom", false, [], nil], cache_view(app).values_at("store", "listed", "entries", "error")
    assert_equal 3, Lyn::Cache.size_of(Float::NAN), "a value JSON has no form for counts as its text"
  end

  # --- Databases ------------------------------------------------------------------------------------------------------

  def query(app, sql, write = false)
    studio(app, "db/query", { sql: sql, allowWrite: write })
  end

  # The sqlite3 program instead of the library: reads can't write, and a write says how many rows it changed
  def test_the_sql_runner_with_the_sqlite3_program
    app = make_app
    db = Lyn::Db.connect(File.join(@dir, "with space.sqlite"), driver: :sqlite_cli)
    db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)")
    db.execute("INSERT INTO t (name) VALUES ('zoë 😀'), ('b'), (NULL)")
    status, body = query(app, "SELECT * FROM t ORDER BY id")
    assert_equal [200, 3, [{ "id" => 1, "name" => "zoë 😀" }, { "id" => 2, "name" => "b" }, { "id" => 3, "name" => nil }]], [status, *body.values_at("count", "rows")]
    assert_equal [200, 0, []], query(app, "SELECT * FROM t WHERE id > 9").then { |s, b| [s, *b.values_at("count", "rows")] }
    assert_equal 403, query(app, "UPDATE t SET name = 'x'").first
    # A write that a read-only connection has to refuse, should the guard ever miss one
    error = assert_raises(Lyn::Db::Error) { db.read_only_query("UPDATE t SET name = 'x'") }
    assert_match(/readonly|read-only/, error.message)
    assert_equal [200, "statement", 3], query(app, "UPDATE t SET name = 'x';", true).then { |s, b| [s, *b.values_at("type", "affected")] }
    assert_equal ["x"], db.query("SELECT DISTINCT name FROM t").map { |r| r["name"] }
    status, body = query(app, "UPDATE nope SET a = 1", true)
    assert_equal 422, status
    assert_includes body["error"], "no such table"
  end

  # A connection of ActiveRecord's kind on another database: which statements it gets, in which order
  class Adapter
    class Rollback < StandardError; end

    attr_reader :log, :adapter_name

    def initialize(name, rows = [])
      @adapter_name = name
      @rows = rows
      @log = []
    end

    def exec_query(sql)
      @log << sql
      return [{ "statement_timeout" => "0" }] if sql == "SHOW statement_timeout"
      sql.start_with?("SELECT") ? @rows : []
    end

    def exec_update(sql) = (@log << sql) && 7

    def transaction(requires_new: false)
      @log << "BEGIN#{' (new)' if requires_new}"
      yield.tap { @log << "COMMIT" }
    rescue Rollback
      @log << "ROLLBACK"
      nil
    end
  end

  def with_active_record
    Object.const_set(:ActiveRecord, Module.new)
    ::ActiveRecord.const_set(:Rollback, Adapter::Rollback)
    yield
  ensure
    Object.send(:remove_const, :ActiveRecord)
  end

  def test_reads_on_mysql_and_postgresql_are_in_a_read_only_transaction_that_is_undone
    rows = Array.new(203) { |i| { "id" => i } }
    with_active_record do
      { "PostgreSQL" => ["BEGIN (new)", "SET TRANSACTION READ ONLY", "SET LOCAL statement_timeout = 30000", "SELECT 1", "ROLLBACK"],
        "Mysql2" => ["SET TRANSACTION READ ONLY", "BEGIN (new)", "SELECT 1", "ROLLBACK"] }.each do |name, expected|
        adapter = Adapter.new(name, rows)
        got, count = Lyn::Db.connect(native: adapter).read_only_query("SELECT 1", keep: 200)
        assert_equal expected, adapter.log, name
        assert_equal [200, 203], [got.length, count]
        assert_equal 7, Lyn::Db.connection.write_statement("DELETE FROM t"), "the adapter counts the rows"
      end
    end
    # Without ActiveRecord's way to undo it, it isn't run at all
    adapter = Adapter.new("PostgreSQL")
    error = assert_raises(Lyn::Db::Error) { Lyn::Db.connect(native: adapter).read_only_query("SELECT 1") }
    assert_includes error.message, "need an ActiveRecord connection"
    assert_empty adapter.log
  end

  # What the adapter knows of a table's columns
  def test_the_columns_of_an_active_record_connection
    column = Struct.new(:name, :sql_type, :null, :default)
    adapter = Adapter.new("PostgreSQL", [{ "n" => 3 }])
    adapter.define_singleton_method(:tables) { %w[users] }
    adapter.define_singleton_method(:primary_keys) { |_table| "uid" }
    adapter.define_singleton_method(:columns) { |_table| [column.new("uid", "uuid", false, nil), column.new("active", "boolean", true, true), column.new(:note, "text", nil, "")] }
    app = make_app
    Lyn::Db.connect(native: adapter)
    status, data = studio(app, "db/tables")
    assert_equal [200, "pgsql", "users", 3], [status, data["driver"], *data["tables"][0].values_at("name", "rows")]
    assert_equal [["uid", "uuid", false, nil, true], ["active", "boolean", true, "true", false], ["note", "text", true, "", false]],
                 data["tables"][0]["columns"].map { |c| c.values_at("name", "type", "nullable", "default", "pk") }
  end

  # A SQLite connection of another library: real statements, on Lyn's own driver underneath
  def test_reads_on_another_sqlite_library
    real = Lyn::Db::Connection.new(driver: :sqlite, path: File.join(@dir, "n.sqlite"))
    native = Object.new
    native.define_singleton_method(:execute) { |sql, params = []| sql.match?(/\A(?:SELECT|WITH)/) ? real.query(sql, params) : (real.execute(sql, params) || true) && [] }
    db = Lyn::Db.connect(native: native)
    db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)")
    assert_nil db.write_statement("INSERT INTO t (name) VALUES ('a')"), "it can't say how many rows"
    assert_equal [[{ "id" => 1, "name" => "a" }], 1], db.read_only_query("SELECT * FROM t")
    assert_raises(Lyn::Db::Error) { db.read_only_query("INSERT INTO t (name) VALUES ('b')") }
    db.execute("INSERT INTO t (name) VALUES ('c')")
    assert_equal 2, db.query("SELECT COUNT(*) AS n FROM t").first["n"], "writes are possible again afterwards, also after the refusal"
  end
end
