# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "support/parity_app"
require_relative "support/live_event_cases"

# The ids of live events, and events of writes in transactions, in this process's memory and in SQLite
class LiveEventsTest < Minitest::Test
  include LiveEventCases

  def setup
    @dir = Dir.mktmpdir("lyn-live")
    @open = []
    @events = open_db(:events)
    @other = open_db(:other)
  end

  def teardown
    Lyn::Live.reset!
    Lyn::Db.reset!
    FileUtils.rm_rf(@dir)
  end

  def open_db(name)
    Lyn::Db::Connection.new(path: File.join(@dir, "#{name}.db"))
  end

  def in_memory
    Lyn::Live.reset!
    %w[orders rare a b].each { |c| Lyn::Live.channel(c) }
  end

  def test_memory_ids_go_on_after_a_restart
    in_memory
    40.times { |n| Lyn::Live.notify("orders", n) }
    cursor = Lyn::Live.cursor
    sleep 0.05
    in_memory # another process
    data = Lyn::Live.events_since(cursor, channels: %w[orders rare])
    # What happened in between isn't known here: each channel is told once that it changed
    assert_equal([["orders", nil], ["rare", nil]], data["events"].map { |e| [e["channel"], e["payload"]] }.sort)
    assert_operator data["cursor"], :>, cursor
    assert_empty Lyn::Live.events_since(data["cursor"], channels: %w[orders rare])["events"]
    Lyn::Live.notify("orders", "new")
    assert_equal(["new"], Lyn::Live.events_since(data["cursor"], channels: ["orders"])["events"].map { |e| e["payload"] })
    # A script that asks from the beginning isn't a page that missed something
    assert_equal 1, Lyn::Live.events_since(0, channels: %w[orders rare])["events"].length
  end

  def test_memory_keeps_the_newest_event_of_each_channel
    in_memory
    from = Lyn::Live.cursor
    Lyn::Live.notify("rare", "once")
    1_500.times { |n| Lyn::Live.notify("a", n) }
    data = Lyn::Live.events_since(from, channels: %w[a b rare])
    assert_equal ["once", 500, 1_499], [data["events"].first["payload"], data["events"][1]["payload"], data["events"].last["payload"]]
    assert_equal data["events"].map { |e| e["id"] }.sort, data["events"].map { |e| e["id"] }
    refute(data["events"].any? { |e| e["channel"] == "b" }, "nothing happened there")

    # Of too many channels the oldest are forgotten, and said so
    hub = Lyn::Runtime::LiveHub
    (hub::MAX_CHANNELS + 5).times { |n| Lyn::Live.notify("job:#{n}") }
    assert_equal([nil], Lyn::Live.events_since(from, channels: ["rare"])["events"].map { |e| e["payload"] })
  end

  def test_sqlite_ids_follow_the_clock_and_the_table
    start_live
    transport = Lyn::Live.transport
    transport.publish("orders", nil, 1)
    # A table with higher numbers than the clock (the clock was set back) goes on from there
    @events.execute("INSERT INTO #{LiveEventCases::TABLE} (id, channel, created_at) VALUES (9000000000000000, 'orders', 1)")
    assert_equal 9_000_000_000_000_001, transport.publish("orders", nil, 1)
  end

  # The table of v0.11.2: its last ids are small
  def test_the_table_of_the_last_release
    @events.execute("CREATE TABLE #{LiveEventCases::TABLE} (id INTEGER PRIMARY KEY AUTOINCREMENT, channel TEXT NOT NULL, " \
                    "event TEXT NOT NULL DEFAULT 'change', payload TEXT, created_at INTEGER NOT NULL)")
    3.times { @events.execute("INSERT INTO #{LiveEventCases::TABLE} (channel, created_at) VALUES ('orders', #{Time.now.to_i})") }
    start_live
    assert_equal 3, Lyn::Live.cursor
    Lyn::Live.notify("orders", "new")
    assert_equal(["new"], heard(3).map { |e| e["payload"] })
  end

  def test_reading_makes_no_table
    start_live
    assert_equal 0, Lyn::Live.cursor
    assert_empty heard
    assert_empty Lyn::Live.recent_events
    assert_equal({ "events" => [], "channels" => [] }, Lyn::Live.kept(10, 10))
    refute @events.table_exists?(LiveEventCases::TABLE)
    # Seen in a transaction that is undone, it isn't remembered
    assert_raises(RuntimeError) do
      @events.transaction do
        @events.execute("CREATE TABLE #{LiveEventCases::TABLE} (id INTEGER PRIMARY KEY AUTOINCREMENT, channel TEXT, event TEXT, payload TEXT, created_at INTEGER)")
        assert_equal 0, Lyn::Live.cursor
        raise "back"
      end
    end
    Lyn::Live.notify("orders", 1)
    assert_equal 1, heard.length
  end

  def test_the_cli_driver
    @events = Lyn::Db::Connection.new(driver: :sqlite_cli, path: File.join(@dir, "cli.db"))
    start_live
    @events.transaction { 3.times { |n| Lyn::Live.notify("orders", n) } }
    assert_equal([0, 1, 2], heard.map { |e| e["payload"] })
  end

  def test_an_event_that_cant_be_stored_after_the_commit
    start_live
    queue = Thread::Queue.new
    Lyn::Live.register_sse_queue(queue)
    Lyn::Live.transport.define_singleton_method(:publish) { |*| raise Lyn::Db::Error, "database is locked (secret)\nmore" }
    row = nil
    _out, err = capture_io { row = Order.create({ "title" => "saved" }) }
    assert_equal "saved", row["title"]
    assert_match(/1 live event\(s\) weren't stored \(orders\): database is locked/, err)
    refute_includes err, "more"
    assert_equal "orders", queue.pop(timeout: 1).channel, "this process's visitors are told"

    # Sent by the app itself, it says so; and what isn't JSON is refused before the COMMIT
    assert_raises(Lyn::Db::Error) { Lyn::Live.notify("orders") }
    assert_raises(JSON::GeneratorError) { @events.transaction { Lyn::Live.notify("orders", Float::NAN) } }
  end

  def test_a_failed_rollback_doesnt_hide_the_error
    db = @events
    db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY)")
    _out, err = capture_io do
      error = assert_raises(ArgumentError) do
        db.transaction do
          db.define_singleton_method(:run_ffi) { |sql, *rest, **o| sql.start_with?("ROLLBACK") ? raise(Lyn::Db::Error, "disk I/O error") : super(sql, *rest, **o) }
          raise ArgumentError, "the reason"
        end
      end
      assert_equal "the reason", error.message
    end
    assert_includes err, "The rollback failed: disk I/O error"
  end

  # SQLite undid the whole transaction by itself: a nested one would begin a new one, and commit it
  def test_a_nested_transaction_needs_the_outer_one
    @events.execute("CREATE TABLE t (id INTEGER PRIMARY KEY)")
    assert_raises(Lyn::Db::Error) do
      @events.transaction do
        @events.execute("ROLLBACK")
        error = assert_raises(Lyn::Db::Error) { @events.transaction { @events.execute("INSERT INTO t VALUES (1)") } }
        assert_includes error.message, "undone already"
      end
    end
    assert_empty @events.query("SELECT * FROM t")
  end
end

# The SQL that MySQL and PostgreSQL get for Lyn's own tables, on a connection that only writes down what it is asked
class OwnTablesSqlTest < Minitest::Test
  class Paper
    attr_reader :sql, :adapter_name
    attr_accessor :tables, :fails

    def initialize(name)
      @adapter_name = name
      @sql = []
      @tables = []
    end

    def table_exists?(name) = tables.include?(name)
    Column = Struct.new(:name, :sql_type, :null, :default)
    def columns(_table) = [Column.new("available_at", "real", false, nil)]
    def quote(value) = value.is_a?(String) ? "'#{value}'" : (value.nil? ? "NULL" : value.to_s)
    def quote_column_name(name) = name
    def insert(sql) = (@sql << sql) && 12

    def exec_query(sql)
      raise "must be owner of table" if fails && sql.start_with?("ALTER")
      @sql << sql
      @tables << sql[/CREATE TABLE (?:IF NOT EXISTS )?(\w+)/, 1] if sql.start_with?("CREATE TABLE")
      [{ "id" => 11 }]
    end
  end

  def teardown
    Lyn::Live.reset!
    Lyn::Db.reset!
    Lyn::Queue.reset!
    Lyn::Permissions.reset!
  end

  def on(name)
    paper = Paper.new(name)
    Lyn::Db.reset!
    Lyn::Db.connect(native: paper)
    Lyn::Permissions.reset!
    paper
  end

  def test_live_events
    { "PostgreSQL" => [/\(id BIGINT GENERATED BY DEFAULT AS IDENTITY \(START WITH \d{13}\)/, 11, / RETURNING id\z/],
      "Mysql2" => [/channel VARCHAR\(191\).*AUTO_INCREMENT = \d{13}\z/, 12, /VALUES \('orders', 'change', NULL, \d+\)\z/] }.each do |name, (create, id, insert)|
      paper = on(name)
      Lyn::Live.reset!
      Lyn::Live.use_database
      assert_equal id, Lyn::Live.notify("orders").id
      assert_match create, paper.sql.first
      assert_match insert, paper.sql.find { |q| q.start_with?("INSERT") }
      refute(paper.sql.any? { |q| q.include?("AUTOINCREMENT") })
      # It is there: nothing is created again, by a new process either
      paper.sql.clear
      Lyn::Live.use_database
      Lyn::Live.notify("orders")
      refute(paper.sql.any? { |q| q.start_with?("CREATE") })
    end
  end

  def test_jobs_and_roles
    { "PostgreSQL" => /available_at DOUBLE PRECISION/, "Trilogy" => /id VARCHAR\(191\) PRIMARY KEY.*record LONGTEXT/ }.each do |name, create|
      paper = on(name)
      Lyn::Queue.use_database
      Lyn::Queue.define("note") { nil }
      Lyn::Queue.dispatch("note")
      assert_match create, paper.sql.first
      Lyn::Permissions.ensure_tables!
      assert_equal 9, paper.tables.length + 1
      refute(paper.sql.any? { |q| q.include?("AUTOINCREMENT") })
    end
  end

  # A table that v0.11.2 made has REAL times
  def test_the_times_of_an_earlier_queue_table
    paper = on("PostgreSQL")
    paper.tables = ["_lyn_jobs"]
    Lyn::Queue.use_database
    Lyn::Queue.define("note") { nil }
    Lyn::Queue.dispatch("note")
    assert_equal "ALTER TABLE _lyn_jobs ALTER COLUMN available_at TYPE DOUBLE PRECISION, ALTER COLUMN lease_until TYPE DOUBLE PRECISION, " \
                 "ALTER COLUMN created_at TYPE DOUBLE PRECISION", paper.sql.first
    # A user who isn't the table's owner goes on with it as it is
    paper.fails = true
    Lyn::Queue.use_database
    _out, err = capture_io { Lyn::Queue.dispatch("note") }
    assert_includes err, "couldn't be made exact: must be owner of table"
  end
end

# What a page starts from, and the stream
class LivePagesTest < Minitest::Test
  include ParityApp

  PAGES = {
    "ui/orders.lynr" => <<~LYN
      def list_orders
        $live_reads.call
      end

      def Named
        orders = live("orders", list_orders())
        return <p>{orders.length}</p>
      end

      def Tracked
        orders = live(list_orders())
        return <p>{orders.length}</p>
      end

      def Passed(first:)
        count = live("orders", first)
        return <b>{count}</b>
      end

      def Around
        first = list_orders().length
        own = live("other", 1)
        return <div>{own}<Passed first={first} /></div>
      end
    LYN
  }.merge(%w[Named Tracked Around].to_h { |n| ["ui/pages/#{n.downcase}_page.lynr", "def #{n}Page\n  return <main><#{n} /></main>\nend\n"] })
              .merge("ui/pages/plain_page.lynr" => "def PlainPage\n  return <p>plain</p>\nend\n").freeze

  def setup
    super
    @app = make_app(PAGES)
    Lyn::Live.channel("orders")
  end

  def test_a_change_while_the_page_reads_its_value_is_told_to_the_page
    %w[named tracked around].each do |page|
      changed = false
      $live_reads = lambda do # rubocop:disable Style/GlobalVars
        Lyn::Live.record_read("orders")
        list = %w[a b]
        Lyn::Live.notify("orders") unless changed # right after the rows were read
        changed = true
        list
      end
      body = @app.handle(Lyn::Http::Request.build(method: "GET", path: "/#{page}-page")).body_string
      cursors = body.scan(/"cursor":(\d+)/).flatten.map(&:to_i)
      refute_empty cursors, page
      assert_equal 1, cursors.uniq.length, "one number for the whole page"
      assert_includes body, '"rpc":null' if page == "around" # (<Passed first={...}>: a prop is no server function)
      refute_includes body, '"rpc":"first"'
      assert_equal 1, Lyn::Live.events_since(cursors.first, channels: ["orders"])["events"].length, page
    end
  end

  def test_the_number_is_asked_once_and_only_by_pages_that_need_it
    asked = 0
    broken = Object.new
    broken.define_singleton_method(:latest_cursor) { asked += 1; raise Lyn::Db::Error, "could not connect\nto 10.0.0.1" }
    Lyn::Live.use_transport(broken)
    $live_reads = -> { [] } # rubocop:disable Style/GlobalVars
    Lyn::Live.instance_variable_set(:@warned_at, nil)
    _out, err = capture_io do
      assert_equal 200, @app.handle(Lyn::Http::Request.build(method: "GET", path: "/plain-page")).status
      assert_equal 0, asked
      2.times do
        res = @app.handle(Lyn::Http::Request.build(method: "GET", path: "/around-page"))
        assert_equal 200, res.status
        assert_operator res.body_string.scan('"cursor":0').length, :==, 2
      end
    end
    assert_equal 2, asked, "once per page"
    assert_equal ["[Lyn::Live] The live events can't be read: could not connect\n"], err.lines
  end

  # An EventSource that reconnects sends its first address again, and the last id it got
  def test_a_stream_goes_on_after_the_last_event_id
    ids = Array.new(3) { |n| Lyn::Live.notify("orders", n).id }
    first = stream("since=#{ids[0]}", "last-event-id" => ids[1].to_s)
    assert_equal([2], first.map { |e| e["payload"] })
    assert_equal([1, 2], stream("since=#{ids[0]}", "last-event-id" => "5").map { |e| e["payload"] })
  end

  def test_what_comes_before_the_stream_is_registered_is_given
    asked = nil
    events = stream("since=0") { |phase| (asked = phase) && Lyn::Live.notify("orders", "between") if phase == :answered }
    assert_equal :answered, asked
    assert_equal(["between"], events.map { |e| e["payload"] })
  end

  # A store that takes an event and has it no more when it is read
  def test_an_event_that_was_stored_and_lost_still_reaches_the_streams
    lost = Object.new
    lost.define_singleton_method(:poll_interval) { 0.05 }
    lost.define_singleton_method(:latest_cursor) { 0 }
    lost.define_singleton_method(:since) { |*_args, **_o| [] }
    lost.define_singleton_method(:publish) { |*_args| 7 }
    Lyn::Live.use_transport(lost)
    events = stream("since=0") { |phase| Lyn::Live.notify("orders", "x") if phase == :streaming }
    assert_equal([[7, "x"]], events.map { |e| [e["id"], e["payload"]] })
  end

  # The events of a short stream
  def stream(query, headers = {})
    res = @app.handle(Lyn::Http::Request.build(method: "GET", path: "/_lyn/live?stream=1&channels=orders&#{query}", headers: headers))
    yield :answered if block_given?
    if block_given?
      Thread.new do
        sleep 0.1
        yield :streaming
      end
    end
    before = Lyn::Http::App::SSE_SECONDS
    quietly { Lyn::Http::App.const_set(:SSE_SECONDS, 0.4) }
    res.body.to_a.join.scan(/^data: (.*)$/).map { |(json)| JSON.parse(json) }
  ensure
    quietly { Lyn::Http::App.const_set(:SSE_SECONDS, before) } if before
  end

  def quietly
    was = $VERBOSE
    $VERBOSE = nil
    yield
  ensure
    $VERBOSE = was
  end
end
