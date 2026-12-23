# frozen_string_literal: true

require_relative "../../lib/lyn_ruby"

# What must hold for live events kept in a database, whichever it is. The class that includes this gives `open_db(name)`
# (a new connection each time; the same name is the same database) and @events, @other (two databases, or connections).
module LiveEventCases
  class Order < Lyn::Db::Model
    table_name "orders"
    live_channel "orders"
    fillable :title
  end

  TABLE = Lyn::Live::DatabaseTransport::TABLE

  def start_live(events: @events, writes: @events)
    Lyn::Db.reset!
    Lyn::Db.register(:default) { writes }
    Lyn::Db.register(:events) { events }
    Lyn::Live.reset!
    Lyn::Live.use_database(connection: :events)
    Lyn::Live.channel("*")
    [writes, events].uniq.each do |db|
      db.execute("CREATE TABLE orders (id #{db.dialect == :postgres ? 'BIGSERIAL' : 'INTEGER'} PRIMARY KEY, title TEXT)") unless db.table_exists?("orders")
    end
  end

  def heard(since = 0, channel = "orders")
    Lyn::Live.events_since(since, channels: [channel])["events"]
  end

  def undone(db)
    assert_raises(RuntimeError) { db.transaction { yield; raise "back" } }
  end

  def test_ids_go_on_in_a_new_table
    start_live
    before = (Time.now.to_f * 1000).to_i
    5.times { |n| Lyn::Live.notify("orders", n) }
    cursor = Lyn::Live.cursor
    assert_operator cursor, :>=, before
    assert_equal 5, heard.map { |e| e["id"] }.uniq.length

    # The database is new, the pages are open. (An app doesn't restart within the same millisecond.)
    sleep 0.02
    @events.execute("DROP TABLE #{TABLE}")
    start_live
    Lyn::Live.notify("orders", "after")
    assert_equal(["after"], heard(cursor).map { |e| e["payload"] })
    assert_operator Lyn::Live.cursor, :>, cursor

    # and dropped while the app runs
    cursor = Lyn::Live.cursor
    sleep 0.02
    @events.execute("DROP TABLE #{TABLE}")
    Lyn::Live.notify("orders", "again")
    assert_equal(["again"], heard(cursor).map { |e| e["payload"] })
  end

  def test_an_event_in_a_transaction_is_stored_after_the_commit
    start_live
    Lyn::Live.notify("orders", "first") # (the table is there)
    watcher = open_db(:events)
    cursor = Lyn::Live.cursor
    @events.transaction do
      ev = Lyn::Live.notify("orders", "inside")
      assert_nil ev.id, "no number before the COMMIT"
      assert_empty heard(cursor)
      Order.create({ "title" => "a" })
      # Another visitor's event meanwhile (SQLite lets nobody else write now): a page that saw it still gets ours
      watcher.execute("INSERT INTO #{TABLE} (channel, created_at) VALUES ('orders', 1)") if watcher.dialect == :postgres
      cursor = Lyn::Live.cursor
    end
    events = heard(cursor)
    assert_equal ["inside", { "action" => "create", "id" => 1 }], events.map { |e| e["payload"] }
    assert_equal events.map { |e| e["id"] }.max, Lyn::Live.cursor
  end

  def test_a_rollback_drops_the_events
    start_live
    undone(@events) { Lyn::Live.notify("orders", "no") }
    assert_empty heard
    @events.transaction do
      Lyn::Live.notify("orders", "outer")
      undone(@events) { Lyn::Live.notify("orders", "inner") }
    end
    assert_equal(["outer"], heard.map { |e| e["payload"] })
  end

  def test_two_databases
    # Written to one, events in the other; then the other way round
    [[@other, @events], [@events, @other]].each do |writes, events|
      start_live(events: events, writes: writes)
      before = Lyn::Live.cursor
      Order.create({ "title" => "plain" })
      assert_equal 1, heard(before).length
      writes.transaction do
        Order.create({ "title" => "in a transaction" })
        assert_equal 1, heard(before).length, "before the COMMIT"
      end
      assert_equal 2, heard(before).length
      undone(writes) { Order.create({ "title" => "undone" }) }
      assert_equal 2, heard(before).length

      # The events' own connection is in a transaction that is undone: the row is in the other database
      undone(events) { Order.create({ "title" => "kept" }) }
      assert_equal 3, heard(before).length
      assert_equal 3, writes.query("SELECT id FROM orders").length
      events.transaction do
        undone(events) { Order.create({ "title" => "kept too" }) }
        assert_equal 3, heard(before).length
      end
      assert_equal 4, heard(before).length
    end
  end

  def test_begin_as_a_statement
    start_live
    Lyn::Live.notify("orders", "table")
    @events.execute("BEGIN")
    assert @events.in_transaction?
    Lyn::Live.notify("orders", "one")
    Order.create({ "title" => "x" })
    assert_equal 1, heard.length
    @events.execute("COMMIT")
    refute @events.in_transaction?
    assert_equal 3, heard.length

    @events.execute("BEGIN")
    Lyn::Live.notify("orders", "undone")
    @events.execute("ROLLBACK")
    assert_equal 3, heard.length
    refute @events.in_transaction?

    # A write elsewhere, during it: sent whatever becomes of the transaction
    start_live(writes: @other)
    before = Lyn::Live.cursor
    @events.execute("BEGIN")
    Order.create({ "title" => "elsewhere" })
    @events.execute("ROLLBACK")
    assert_equal 1, heard(before).length
  end

  def test_an_import
    start_live(writes: @other)
    before = Lyn::Live.cursor
    @other.transaction do
      1_100.times { Order.create({ "title" => "row" }) }
    end
    assert_equal 1_001, heard(before).length

    @events.transaction do
      5_000.times { |n| Lyn::Live.notify(n.even? ? "orders" : "invoices", n) }
    end
    all = Lyn::Live.events_since(Lyn::Live.recent_events(limit: 1).first["id"] - 1_100, channels: %w[orders invoices])["events"]
    assert_equal 4_998, heard(before).last["payload"]
    assert_equal 4_999, heard(before, "invoices").last["payload"]
    assert_operator all.length, :<=, 1_002
    kept = @events.query_one("SELECT COUNT(*) AS n FROM #{TABLE} WHERE channel = 'invoices'")["n"].to_i
    assert_operator kept, :<=, 502, "after the first 1,000 one per channel"
  end

  def test_a_page_far_behind_gets_the_first_events_and_the_newest_of_each_channel
    start_live
    transport = Lyn::Live.transport
    Lyn::Live.notify("rare", "old")
    from = Lyn::Live.cursor
    12.times { |n| Lyn::Live.notify("a", n) }
    Lyn::Live.notify("b", "last")
    events = transport.since(%w[a b rare], from, limit: 5)
    assert_equal [0, 1, 2, 3, 4, 11, "last"], events.map { |e| e["payload"] }
  end

  def test_old_events_go_but_the_newest_of_a_channel_stays
    start_live
    transport = Lyn::Live.transport
    now = Time.now.to_i
    transport.publish("quiet", "old", now - 7_200)
    transport.publish("quiet", "newest", now - 7_200)
    transport.publish("gone", "x", now - 90_001)
    transport.prune!(now)
    assert_equal(["newest"], heard(0, "quiet").map { |e| e["payload"] })
    assert_empty heard(0, "gone")
  end

  def test_removing_old_events_never_fails_the_sender
    start_live
    Lyn::Live.notify("orders", 1)
    transport = Lyn::Live.transport
    transport.instance_variable_set(:@last_prune, 0)
    transport.define_singleton_method(:prune!) { |_now| raise Lyn::Db::Error, "database is locked" }
    _out, err = capture_io { assert_kind_of Integer, Lyn::Live.notify("orders", 2).id }
    assert_includes err, "Old events weren't removed: database is locked"
    assert_equal 2, heard.length
  end
end
