# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "rbconfig"
require_relative "../lib/lyn_rails"

# Regressions for the bugs Lyn PHP's CI found only on some runtime versions or setups, checked here too:
# notifications sent before COMMIT, cron across daylight-saving changes, a child binary that can't start,
# process-wide state surviving reset, and Prism API differences on the oldest supported Ruby.
class CiRegressionsTest < Minitest::Test
  class Order < Lyn::Db::Model
    table_name "orders"
    live_channel "orders"
    fillable :name
  end

  def setup
    Lyn.reset!
  end

  def teardown
    Lyn.reset!
  end

  def live_events
    Lyn::Runtime::LiveHub.recent_events(limit: 100).reverse.map { |e| [e["channel"], e["payload"][:action], e["payload"][:id]] }
  end

  # --- B1: Live notifications wait for COMMIT -----------------------------------------------------------------------

  def test_sqlite_cli_model_writes_notify_only_after_commit
    Dir.mktmpdir do |dir|
      db = Lyn::Db.connect(File.join(dir, "tx.sqlite3"), driver: :sqlite_cli)
      db.execute("CREATE TABLE orders (id INTEGER PRIMARY KEY, name TEXT);")
      db.execute("INSERT INTO orders (name) VALUES ('a'), ('b'), ('c');")

      db.transaction do
        Order.destroy(1)
        assert_equal 1, db.transaction_level
        assert db.in_transaction?
        assert_empty live_events, "nothing is published while the transaction is open"
      end
      assert_equal [["orders", "delete", 1]], live_events, "published once, after COMMIT"
      assert_equal 0, db.transaction_level

      Lyn::Runtime::LiveHub.reset!
      assert_raises(RuntimeError) do
        db.transaction do
          Order.destroy(2)
          raise "app error"
        end
      end
      assert_empty live_events, "a rollback publishes nothing"
      assert_equal 2, db.table("orders").count

      # Nested: a nested block's notifications wait for the outermost COMMIT; one that raises drops its own
      # writes and notifications (like a savepoint), and the outer block's still go out
      Lyn::Runtime::LiveHub.reset!
      db.transaction do
        db.transaction { Order.destroy(2) }
        begin
          db.transaction do
            assert_equal 2, db.transaction_level
            Order.destroy(3)
            raise "inner"
          end
        rescue RuntimeError
          nil
        end
        assert_empty live_events
      end
      assert_equal [["orders", "delete", 2]], live_events
      assert_equal [3], db.table("orders").get.map { |r| r["id"] }, "the inner block's delete was dropped"

      # create inside a sqlite3 CLI transaction: its id isn't known until COMMIT
      Lyn::Runtime::LiveHub.reset!
      created = db.transaction { Order.create("name" => "d") }
      assert_equal({ "name" => "d" }, created)
      assert_equal [["orders", "create", nil]], live_events
      assert_equal 2, db.table("orders").count

      # Outside a transaction: at once
      Lyn::Runtime::LiveHub.reset!
      Order.destroy(3)
      assert_equal [["orders", "delete", 3]], live_events
    end
  end

  # An ActiveRecord-like adapter: transaction() swallows Rollback, transactions can also be begun on it directly
  class FakeArAdapter
    class Rollback < StandardError; end

    Tx = Struct.new(:joinable, :user_transaction) do
      def joinable? = joinable
    end

    class UserTx
      attr_reader :callbacks

      def initialize = @callbacks = []
      def after_commit(&block) = @callbacks << block
    end

    attr_reader :sql, :requires_new_calls

    def initialize(user_transactions: true)
      @user_transactions = user_transactions
      @stack = []
      @sql = []
      @requires_new_calls = 0
    end

    def exec_query(sql)
      @sql << sql
      []
    end

    def transaction_open? = !@stack.empty?
    def current_transaction = @stack.last || Tx.new(true, nil)

    def begin!(joinable: true) = @stack.push(Tx.new(joinable, @user_transactions ? UserTx.new : nil))

    def commit!
      tx = @stack.pop
      callbacks = tx.user_transaction ? tx.user_transaction.callbacks : []
      if @stack.empty?
        callbacks.each(&:call)
      else
        callbacks.each { |cb| @stack.last.user_transaction.after_commit(&cb) }
      end
    end

    def rollback! = @stack.pop

    def transaction(requires_new: nil)
      @requires_new_calls += 1 if requires_new
      begin!
      begin
        result = yield
      rescue Rollback
        rollback!
        return nil
      rescue StandardError
        rollback!
        raise
      end
      commit!
      result
    end
  end

  def test_native_adapter_transactions_defer_notifications_until_commit
    native = FakeArAdapter.new
    conn = Lyn::Db.connect(native: native)

    # Lyn's own transaction on the adapter, nested as a savepoint
    conn.transaction do
      Order.destroy(1)
      conn.transaction { Order.destroy(2) }
      assert_empty live_events
    end
    assert_equal [["orders", "delete", 1], ["orders", "delete", 2]], live_events
    assert_equal 1, native.requires_new_calls, "a nested transaction asks the adapter for a savepoint"

    # ActiveRecord::Rollback is swallowed by the adapter: still a rollback
    Lyn::Runtime::LiveHub.reset!
    assert_nil(conn.transaction do
      Order.destroy(3)
      raise FakeArAdapter::Rollback
    end)
    assert_empty live_events

    # A transaction begun on the adapter directly (ActiveRecord::Base.transaction): after its real COMMIT
    native.begin!
    Order.destroy(4)
    conn.transaction { Order.destroy(5) } # joins it: still no COMMIT
    assert conn.in_transaction?
    assert_equal 0, conn.transaction_level
    assert_empty live_events
    native.commit!
    assert_equal [["orders", "delete", 4], ["orders", "delete", 5]], live_events

    Lyn::Runtime::LiveHub.reset!
    native.begin!
    Order.destroy(6)
    native.rollback!
    assert_empty live_events, "dropped with the adapter's rollback"

    # The transaction transactional tests wrap each test in isn't joinable and never commits: publish now
    native.begin!(joinable: false)
    Order.destroy(7)
    assert_equal [["orders", "delete", 7]], live_events
    native.rollback!
  end

  def test_untrackable_native_transaction_holds_notifications_until_it_ends
    # An adapter that reports an open transaction but can't run code after its COMMIT (sqlite3 gem)
    native = Object.new
    open = [false]
    native.define_singleton_method(:execute) { |*_| [] }
    native.define_singleton_method(:transaction_active?) { open[0] }
    conn = Lyn::Db.connect(native: native)

    open[0] = true
    Order.destroy(1)
    assert_empty live_events, "held while the transaction is open"
    conn.flush_deferred
    assert_empty live_events
    open[0] = false
    conn.flush_deferred
    assert_equal [["orders", "delete", 1]], live_events
    conn.flush_deferred
    assert_equal 1, live_events.length, "sent once"

    # Also sent by the next write once the transaction is over
    Lyn::Runtime::LiveHub.reset!
    open[0] = true
    Order.destroy(2)
    open[0] = false
    Order.destroy(3)
    assert_equal [["orders", "delete", 2], ["orders", "delete", 3]], live_events
  end

  def test_after_commit_callback_order_and_errors
    Dir.mktmpdir do |dir|
      db = Lyn::Db.connect(File.join(dir, "cb.sqlite3"))
      ran = []
      db.after_commit { ran << :now }
      assert_equal [:now], ran, "no transaction: runs at once"
      err = assert_raises(RuntimeError) do
        db.transaction do
          db.after_commit { ran << :first }
          db.after_commit { raise "callback failed" }
          db.after_commit { ran << :third }
        end
      end
      assert_equal "callback failed", err.message
      assert_equal %i[now first third], ran, "the others still run, in order"
      assert_raises(ArgumentError) { db.after_commit }
    end
  end

  # --- B2: cron across daylight-saving changes ----------------------------------------------------------------------

  def with_tz(zone)
    old = ENV.fetch("TZ", nil)
    ENV["TZ"] = zone
    yield
  ensure
    ENV["TZ"] = old
  end

  # The local times, minute by minute over `minutes` from `from_utc`, at which `expr` is due in New York
  def runs(expr, from_utc, minutes)
    start = Time.utc(*from_utc).to_i
    (0...minutes).filter_map do |i|
      at = Time.at(start + (i * 60)) # local time, in TZ
      at.strftime("%H:%M %Z") if Lyn::Schedule.matches?(expr, at)
    end
  end

  def test_cron_across_daylight_saving_changes
    with_tz("America/New_York") do
      assert_equal "EDT", Time.at(Time.utc(2026, 11, 1, 5, 0).to_i).zone, "the system's zone data knows New York"
      # 2026-11-01: 01:00-01:59 happens twice in New York
      assert_equal ["01:30 EDT"], runs("30 1 * * *", [2026, 11, 1, 4, 0], 240), "fall back: a 01:30 job runs once"
      assert_equal ["00:00 EDT", "01:00 EDT", "01:00 EST", "02:00 EST"], runs("0 * * * *", [2026, 11, 1, 4, 0], 240),
                   "an hourly job runs every real hour"
      # 2026-03-08: 02:00-02:59 doesn't exist in New York
      assert_equal ["03:00 EDT"], runs("30 2 * * *", [2026, 3, 8, 5, 0], 240), "spring forward: a 02:30 job runs at 03:00"
      assert_equal ["03:15 EDT"], runs("15 3 * * *", [2026, 3, 8, 5, 0], 240), "a job after the gap is unaffected"

      # Through the scheduler, as `lynr schedule:run` uses it
      Lyn::Schedule.daily_at("dst", "01:30") { :ok }
      assert_equal ["dst"], Lyn::Schedule.run_due!(Time.at(Time.utc(2026, 11, 1, 5, 30).to_i)), "first 01:30"
      assert_empty Lyn::Schedule.run_due!(Time.at(Time.utc(2026, 11, 1, 6, 30).to_i)), "repeated 01:30"
    end
    # UTC and fixed offsets have no changes
    assert Lyn::Schedule.matches?("30 2 * * *", Time.utc(2026, 3, 8, 2, 30))
    assert Lyn::Schedule.matches?("30 2 * * *", Time.new(2026, 3, 8, 2, 30, 0, "-05:00"))
    refute Lyn::Schedule.matches?("30 2 * * *", Time.new(2026, 3, 8, 3, 0, 0, "-04:00"))
  end

  # --- B3: a child binary that can't start ---------------------------------------------------------------------------

  def test_missing_or_unusable_sqlite3_binary_is_a_clear_error
    Dir.mktmpdir do |bin|
      db = Lyn::Db.connect(File.join(bin, "x.sqlite3"), driver: :sqlite_cli)
      old_path = ENV.fetch("PATH", nil)
      begin
        ENV["PATH"] = bin # nothing named sqlite3
        err = assert_raises(Lyn::Db::Error) { db.query("SELECT 1;") }
        assert_includes err.message, "sqlite3"
        File.write(File.join(bin, "sqlite3"), "#!/bin/sh\n")
        File.chmod(0o644, File.join(bin, "sqlite3")) # there, but not executable
        err = assert_raises(Lyn::Db::Error) { db.execute("SELECT 1;") }
        assert_includes err.message, "sqlite3"
      ensure
        ENV["PATH"] = old_path
      end
    end
  end

  # --- B4: process-wide state cleared by Lyn.reset! -----------------------------------------------------------------

  def test_reset_clears_source_maps_and_request_state
    Lyn::SourceMap.register("Lyn::Compiled::M_reset", "/tmp/reset.lynr", [1, 2, 7])
    refute_nil Lyn::SourceMap.source_line("/tmp/reset.lynr", 3, "Lyn::Compiled::M_reset")
    Lyn::Runtime::ContextStore.values["theme"] = "dark"
    Lyn::Runtime::ComponentContext.next_island_id
    Lyn::Runtime::Page.title("Old")

    Lyn.reset!
    assert_nil Lyn::SourceMap.source_line("/tmp/reset.lynr", 3, "Lyn::Compiled::M_reset")
    assert_empty Lyn::Runtime::ContextStore.values
    assert_equal "i1", Lyn::Runtime::ComponentContext.next_island_id
    assert_nil Lyn::Runtime::Page.title

    # Deferred commit callbacks belong to a connection: Db.reset! drops them with it
    native = Object.new
    native.define_singleton_method(:execute) { |*_| [] }
    native.define_singleton_method(:transaction_active?) { true }
    Lyn::Db.connect(native: native)
    Order.destroy(1)
    Lyn.reset!
    native2 = Object.new
    native2.define_singleton_method(:execute) { |*_| [] }
    Lyn::Db.connect(native: native2).flush_deferred
    assert_empty live_events
  end

  # --- B5: Prism 0.19 (Ruby 3.3) names -------------------------------------------------------------------------------

  def test_compiler_reads_prism_019_node_names
    tr = Lyn::Compiler::RbToJs.new
    # Nodes as Prism 0.19 (bundled with Ruby 3.3, the oldest Ruby supported) has them: only the old names
    old_op_write = Struct.new(:operator).new(:+)
    old_branch = Struct.new(:consequent).new(:else_part)
    assert_equal :+, tr.send(:prism_op_write_operator, old_op_write)
    assert_equal :else_part, tr.send(:prism_else, old_branch)
    assert_equal :else_part, tr.send(:prism_subsequent, old_branch)

    js = tr.emit_statements(Prism.parse(<<~RUBY).value.statements.body)
      n = 1
      n += 2
      if n > 2 then n else 0 end
      unless n > 2 then 1 else 2 end
      case n when 1 then :a else :b end
    RUBY
    assert_includes js, "(n += 2)"
    assert_includes js, "} else { 0; }"
    assert_includes js, "if (!__pe.rb.truthy(((n) > (2)))) { 1; } else { 2; }"
    assert_includes js, 'else { "b"; }'
    perm = Prism.parse("Lyn::Permissions.allowed?('a')").value.statements.body.first
    assert_includes tr.emit_expr(perm), '__pe.rb.is_allowed("a")'
  end

  # --- The gem declares no dependencies, so it may only require what ships with Ruby itself -------

  # base64 left Ruby's default gems in 3.4, and `lynr` failed to start on a clean install. --disable-gems hides
  # every installed gem, so a require of anything else fails here too.
  def test_loads_without_any_installed_gem
    lib = File.expand_path("../lib", __dir__)
    out, status = Open3.capture2e(RbConfig.ruby, "--disable-gems", "-I", lib, "-e",
                                  'require "lyn_rails"; require "lyn/cli"; print Lyn::VERSION')
    assert status.success?, out
    assert out.end_with?(Lyn::VERSION), out
  end
end
