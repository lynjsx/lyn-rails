# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "stringio"
require "open3"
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
end
