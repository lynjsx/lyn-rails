# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "stringio"
require "open3"
require "rbconfig"
require_relative "../lib/lyn_rails"

# Feature alignment with the other Lyn ports (align-features branch): each test names the gap or bug it closes.
class AlignFeaturesTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("lyn-align")
    Lyn::Db.reset!
    Lyn::Runtime::LiveHub.reset! if Lyn::Runtime::LiveHub.respond_to?(:reset!)
  end

  def teardown
    Lyn::Db.reset!
    FileUtils.rm_rf(@dir)
  end

  # --- SQLite: values can't leave their literal, and are bound, not spliced ------------------------------------------

  HOSTILE = [
    "it's", "a''); DROP TABLE t; --", "x\\'; .shell touch PWNED\n", "\n.shell touch PWNED\n.print hi",
    "a\n/\n.tables", "a\ngo\n.print hi", "line\r\nnext\r\n", "é\u2028\u{1F600}", "back\\", "?", ""
  ].freeze

  def roundtrip(conn)
    conn.execute("CREATE TABLE t (v TEXT)")
    HOSTILE.each do |v|
      conn.execute("INSERT INTO t (v) VALUES (?)", [v])
      assert_equal [{ "v" => v }], conn.query("SELECT v FROM t WHERE v = ?", [v]), v.inspect
    end
    assert_equal HOSTILE.length, conn.query("SELECT count(*) AS n FROM t").first["n"]
    refute File.exist?("PWNED")
  end

  def test_sqlite_cli_driver_round_trips_hostile_text_exactly
    roundtrip(Lyn::Db.connect(File.join(@dir, "cli.sqlite3"), driver: :sqlite_cli))
  end

  def test_sqlite_cli_driver_sends_values_as_hex_literals
    conn = Lyn::Db::Connection.new(driver: :sqlite_cli, path: File.join(@dir, "x.sqlite3"))
    sql = conn.send(:interpolate, "SELECT ?, ?, ?", ["a'\n.shell x", "\xFF".b, 7])
    assert_equal "SELECT CAST(X'61270a2e7368656c6c2078' AS TEXT), X'ff', 7", sql
  end

  def test_in_process_sqlite_driver_binds_parameters
    skip "Fiddle or libsqlite3 not available" unless Lyn::Db::SqliteFfi.available?
    conn = Lyn::Db.connect(File.join(@dir, "ffi.sqlite3"))
    assert_equal :sqlite, conn.driver
    roundtrip(conn)
    conn.execute("CREATE TABLE b (n INTEGER, f REAL, x BLOB, z TEXT)")
    conn.execute("INSERT INTO b VALUES (?, ?, ?, ?)", [2**62, 1.5, "\x00\xFF".b, nil])
    assert_equal [{ "n" => 2**62, "f" => 1.5, "x" => "\x00\xFF".b, "z" => nil }], conn.query("SELECT * FROM b")
    # The value is bound: "?" in it, or in a string literal of the SQL, is not a placeholder
    assert_equal [{ "a" => "?", "b" => "x" }], conn.query("SELECT '?' AS a, ? AS b", ["x"])
    assert_raises(Lyn::Db::Error) { conn.query("SELECT ?, ?", [1]) }
    assert_raises(Lyn::Db::Error) { conn.query("SELECT ?", [1, 2]) }
    assert_equal HOSTILE.length + 1, conn.table("t").insert("v" => "new"), "insert returns the new rowid"
  end

  def test_in_process_sqlite_driver_reads_inside_transactions_and_rolls_back_savepoints
    skip "Fiddle or libsqlite3 not available" unless Lyn::Db::SqliteFfi.available?
    db = Lyn::Db.connect(File.join(@dir, "tx.sqlite3"))
    db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT)")
    id = db.transaction do
      new_id = db.table("t").insert("a" => "one")
      assert_equal [{ "a" => "one" }], db.query("SELECT a FROM t"), "a read inside the transaction sees its write"
      begin
        db.transaction do
          db.execute("INSERT INTO t (a) VALUES ('two')")
          raise "inner"
        end
      rescue RuntimeError
        nil
      end
      new_id
    end
    assert_equal 1, id
    assert_equal [{ "a" => "one" }], db.query("SELECT a FROM t"), "the savepoint's write was rolled back"
    assert_raises(RuntimeError) { db.transaction { db.execute("INSERT INTO t (a) VALUES ('x')"); raise "boom" } }
    assert_equal 1, db.table("t").count
  end

  def test_in_process_transaction_does_not_take_in_other_threads_writes
    skip "Fiddle or libsqlite3 not available" unless Lyn::Db::SqliteFfi.available?
    db = Lyn::Db.connect(File.join(@dir, "tx2.sqlite3"))
    db.execute("CREATE TABLE t (a TEXT)")
    inside = ::Thread::Queue.new
    go_on = ::Thread::Queue.new
    thread = Thread.new do
      db.transaction do
        db.execute("INSERT INTO t VALUES ('mine')")
        inside << true
        go_on.pop
        raise "rolled back"
      end
    rescue RuntimeError
      nil
    end
    inside.pop
    assert_equal [], db.query("SELECT a FROM t"), "another thread reads while the transaction is open"
    writer = Thread.new { db.execute("INSERT INTO t VALUES ('another request')") } # waits for the COMMIT
    sleep 0.1
    go_on << true
    thread.join
    writer.join
    assert_equal [{ "a" => "another request" }], db.query("SELECT a FROM t")
  end

  # --- Models never hand out password hashes ----------------------------------------------------------------------------

  class AccountUser < Lyn::Db::Model
    table_name "users"
    fillable :email, :password_hash, :api_token
    hidden :api_token
  end

  def test_model_rows_leave_out_password_hash_and_hidden_columns
    db = Lyn::Db.connect(File.join(@dir, "users.sqlite3"))
    db.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT, password_hash TEXT, api_token TEXT)")
    created = AccountUser.create("email" => "a@x.io", "password_hash" => Lyn::Auth.hash_password("pw", iterations: 1000),
                                 "api_token" => "t0k")
    assert_equal({ "id" => 1, "email" => "a@x.io" }, created)
    assert_equal [{ "id" => 1, "email" => "a@x.io" }], AccountUser.all
    assert_equal({ "id" => 1, "email" => "a@x.io" }, AccountUser.find(1))
    assert_equal [{ "id" => 1, "email" => "a@x.io" }], AccountUser.where("email", "a@x.io").get
    assert_equal({ "id" => 1, "email" => "a@x.io" }, AccountUser.update_by_id(1, "email" => "a@x.io"))
    assert_match(/\Apbkdf2/, Lyn::Db.table("users").first["password_hash"].to_s, "the table itself still has it")
  end

  # --- F04: a handler written -> do ... rescue ... end compiles (it compiled to an empty function) ----------------------

  def test_lambda_with_rescue_and_ensure_but_no_begin_compiles_to_try_catch
    src = <<~'LYNR'
      def save_note(text)
        raise Lyn::RpcError.new(422, "empty") if text.empty?
        "ok"
      end

      def Saver
        msg = state("")
        return (
          <div>
            <button onClick={-> do
              msg = save_note("")
            rescue Lyn::RpcError => e
              msg = "failed: #{e.message}"
            ensure
              msg = msg + "!"
            end}>Save</button>
            <span>{msg}</span>
          </div>
        )
      end
    LYNR
    js = Lyn::Compiler::FileCompiler.compile_source(src, file: "saver.lynr").js_code
    assert_includes js, "try { s.msg = await __lyn.callServer(\"save_note\", [\"\"]); } catch"
    assert_includes js, "finally { s.msg = "
    refute_match(/=> \{\s*\}/, js, "no empty handler")
    if system("node", "-v", out: File::NULL, err: File::NULL)
      _o, err, st = Open3.capture3("node", "--check", stdin_data: js)
      assert st.success?, err
    end
  end

  # --- F25: queue ----------------------------------------------------------------------------------------------------

  def test_a_job_ending_with_progress_completes_instead_of_crashing_the_worker
    q = Lyn::Queue::Manager.new(storage_dir: File.join(@dir, "jobs"))
    q.define("report") { |_p, job| job.progress(50, "half"); job.progress(100, "done") }
    id = q.dispatch("report")
    rec = q.work_next
    assert_equal "completed", rec["status"]
    assert_equal "completed", q.progress(id)["status"]
    assert_equal 100, q.progress(id)["result"]["percent"], "the result is the progress, as plain data"
    assert_empty Dir.glob(File.join(@dir, "jobs", "*.tmp")), "no half-written file left behind"
    other = Lyn::Queue::Manager.new(storage_dir: File.join(@dir, "jobs"))
    other.define("weird") { |_p, _j| Object.new.tap { |o| o.instance_variable_set(:@self, o) } }
    other.dispatch("weird")
    assert_equal "completed", other.work_next["status"]
  end

  def test_progress_written_by_another_manager_is_read_back
    dir = File.join(@dir, "jobs")
    web = Lyn::Queue::Manager.new(storage_dir: dir)
    worker = Lyn::Queue::Manager.new(storage_dir: dir) # stands for `lynr queue:work`
    worker.define("j") { |_p, job| job.progress(40, "working"); "ok" }
    id = web.dispatch("j")
    assert_equal "queued", web.progress(id)["status"]
    worker.work_next
    assert_equal "completed", web.progress(id)["status"], "the web process sees what the worker wrote"
    assert_equal "ok", web.progress(id)["result"]
  end

  def test_unique_keys_priorities_owners_and_leases
    q = Lyn::Queue::Manager.new
    ran = []
    q.define("a", lease_seconds: 30) { |p, _| ran << p["n"] }
    first = q.dispatch("a", { "n" => 1 }, unique_key: "k")
    assert_equal first, q.dispatch("a", { "n" => 2 }, unique_key: "k"), "same key while queued: the same job"
    q.dispatch("a", { "n" => 3 }, priority: 10, owner: 7)
    q.work_all
    assert_equal [3, 1], ran, "higher priority first"
    refute_equal first, q.dispatch("a", { "n" => 4 }, unique_key: "k"), "a finished job frees its key"

    owned = q.dispatch("a", { "n" => 5 }, owner: 7)
    assert q.owner?(owned, 7)
    refute q.owner?(owned, 8)
    guard = q.job_guard
    assert guard.call({ "id" => 7 }, "job:#{owned}")
    refute guard.call({ "id" => 8 }, "job:#{owned}")
    refute guard.call(nil, "job:#{owned}")

    # A worker that died: its job stays "running" until the lease runs out, then another worker takes it
    stuck = Lyn::Queue::Manager.new
    stuck.define("slow", lease_seconds: 10) { |_p, _| "finished" }
    id = stuck.dispatch("slow")
    rec = stuck.send(:load, id)
    rec.merge!("status" => "running", "attempts" => 1, "lease_until" => Time.now.to_f - 1)
    assert_equal "completed", stuck.work_next["status"]
    assert_equal 2, stuck.progress(id)["attempts"]
  end

  def test_database_queue_and_live_events_cross_processes
    db_path = File.join(@dir, "app.sqlite3")
    Lyn::Db.connect(db_path)
    Lyn::Live.use_database
    Lyn::Queue.use_database
    Lyn::Live.channel("job:*", &Lyn::Queue.job_guard)
    id = Lyn::Queue.dispatch("export", { "rows" => 3 }, owner: 1)
    cursor = Lyn::Live.cursor
    worker = <<~RUBY
      require "lyn_rails"
      Lyn::Db.connect(ARGV[0])
      Lyn::Live.use_database
      Lyn::Queue.use_database
      Lyn::Queue.define("export") { |p, job| job.progress(50, "half"); "exported \#{p['rows']}" }
      Lyn::Queue.work_all
    RUBY
    lib = File.expand_path("../lib", __dir__)
    _out, err, st = Open3.capture3(RbConfig.ruby, "-I", lib, "-e", worker, db_path)
    assert st.success?, err
    prog = Lyn::Queue.progress(id)
    assert_equal "completed", prog["status"], "job_progress in the web process reads the worker's writes"
    assert_equal "exported 3", prog["result"]
    events = Lyn::Live.events_since(cursor, channels: ["job:#{id}"], user: { "id" => 1 })["events"]
    assert_equal [50, 100], events.map { |e| e["payload"]["percent"] }.last(2), "the worker's live events reach this process"
    assert_empty Lyn::Live.events_since(cursor, channels: ["job:#{id}"], user: { "id" => 2 })["events"], "not another user"
  ensure
    Lyn::Live.reset!
    Lyn::Queue.reset!
  end

  # --- F11 / F17: typed path parameters, query parameters for pages -----------------------------------------------------

  def write_project(files)
    files.each do |rel, code|
      path = File.join(@dir, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, code)
    end
    File.write(File.join(@dir, "lyn.json"), JSON.generate("sources" => ["ui"], "pages" => "ui/pages"))
    Lyn::Http::App.from_config(@dir)
  end

  def get(app, path)
    app.handle(Lyn::Http::Request.build(method: "GET", path: path, remote_addr: "203.0.113.9"))
  end

  def test_typed_path_params_and_query_params_on_pages_and_endpoints
    app = write_project(
      "ui/pages/users.lynr" => <<~'LYNR',
        route "/users/:id"
        def Users(id: Integer, tab: "profile", page: 1)
          return <h1>User {id + 1}, tab {tab}, page {page}, sort {Page.query("sort").to_s}</h1>
        end
      LYNR
      "ui/pages/item.lynr" => "def Item(id: Integer)\n  <p>item {id.class}</p>\nend\n",
      "ui/api.lynr" => <<~'LYNR'
        route "/api/notes/:id", method: "GET"
        def note(id: Integer, full: false)
          { "id" => id, "class" => id.class.name, "full" => full }
        end
      LYNR
    )
    res = get(app, "/users/41?tab=posts&page=3&sort=new")
    assert_equal 200, res.status
    assert_includes res.body_string, "User 42, tab posts, page 3, sort new"
    assert_includes get(app, "/users/41").body_string, "User 42, tab profile, page 1, sort "
    assert_equal 404, get(app, "/users/abc").status, "not an integer: the route doesn't match"
    assert_equal 400, get(app, "/users/1?page=two").status
    assert_includes get(app, "/item/7").body_string, "item Integer", "file-based route with a typed segment"
    assert_equal 404, get(app, "/item/x7").status

    ok = get(app, "/api/notes/5?full=1")
    assert_equal 200, ok.status
    assert_equal({ "id" => 5, "class" => "Integer", "full" => true }, JSON.parse(ok.body_string))
    bad = get(app, "/api/notes/abc")
    assert_equal 400, bad.status
    assert_includes bad.body_string, "expected an integer"
  end
end
