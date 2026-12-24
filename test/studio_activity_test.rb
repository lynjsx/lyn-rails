# frozen_string_literal: true

require_relative "support/parity_app"

# Studio's Activity: live events, scheduled tasks with Run now, sent mail, and what Studio keeps for them.
class StudioActivityTest < Minitest::Test
  include ParityApp

  Store = Lyn::Studio::ActivityStore
  SECRET = "S3cr/et@1"

  def setup
    super
    @app = make_app
  end

  def store = Store.new(@app.project.config.cache_path)
  def kept(path = "") = File.join(@app.project.config.cache_path, "studio", path)

  # As `lynr serve` and the other commands do
  def keeping!
    Store.keep_in(@app.project.config.cache_path).start
  end

  def send!(channel, payload = nil)
    studio(@app, "live/send", { "channel" => channel, "payload" => payload }.compact)
  end

  def live(**opts)
    status, data = studio(@app, "live", **opts)
    assert_equal 200, status
    data
  end

  # --- Live Hub -------------------------------------------------------------------------------------------------------

  def test_live_events_in_memory_and_in_the_database
    [false, true].each do |database|
      if database
        Lyn::Live.reset!
        Lyn::Db.connect(File.join(@dir, "live.sqlite3"))
        Lyn::Live.use_database
        assert_equal [[], nil, []], live.values_at("events", "error", "channels")
        assert_empty Lyn::Db.connection.tables, "looking creates no table"
      end
      %w[orders orders:*].each { |name| Lyn::Live.channel(name) { true } }
      data = live
      assert_equal database ? %w[database shared] : %w[memory process], data.values_at("transport", "scope")
      assert_equal ["all", true, nil], data.values_at("history", "payloads", "error")
      assert_equal [["orders", false], ["orders:*", true]], data["channels"].map { |c| c.values_at("name", "pattern") }

      assert_equal [200, { "ok" => true, "registered" => true }], send!(" orders ", '{"n":9007199254740993,"b":{},"a":"</script>\u2028\\u0000"}')
      assert_equal true, send!("orders:7", " \r\n ")[1]["registered"]
      assert_equal false, send!("nobody", "[1.5]")[1]["registered"]
      Lyn::Live.notify("job:17", { step: 1 })
      data = live
      assert_equal ["orders", "orders:*", "job:17", "nobody", "orders:7"], data["channels"].map { |c| c["name"] }, "the app's own, then the latest first"
      assert_equal ['{"step":1}', "[1.5]", "null"], data["events"].first(3).map { |e| e["payload"] }
      last = data["events"].last
      assert_equal({ "n" => 9_007_199_254_740_993, "b" => {}, "a" => "</script>\u2028\0" }, JSON.parse(last["payload"]))
      assert_match(/\A\{"n":9007199254740993,"b":\{\},"a":/, last["payload"], "keys in order, numbers exact")
      assert_equal ["orders", nil], last.values_at("channel", "event")
      assert_in_delta Time.now.to_i, last["createdAt"], 5
      # The app's pages get it like any other event
      assert_equal 1, Lyn::Live.events_since(0, channels: ["orders"])["events"].length

      60.times { |i| Lyn::Live.notify("many:#{i}", i) }
      events = live["events"]
      assert_equal [50, "59"], [events.length, events.first["payload"]]
      assert_equal events.map { |e| -e["id"] }.sort, events.map { |e| -e["id"] }, "newest first"
      200.times { |i| Lyn::Live.notify("more:#{i}", i) }
      assert_equal 200, live["channels"].length
      assert_equal "more:199", live["channels"][2]["name"]
    end
  end

  def test_the_length_of_a_payload
    text = ->(bytes) { "\"#{'é' * ((bytes - 2) / 2)}#{'x' * ((bytes - 2) % 2)}\"" }
    assert_equal 200, send!("a", text.(64 * 1024))[0]
    assert_equal [422, { "error" => '"payload" is longer than 64 KiB' }], send!("a", text.(64 * 1024) + " ")
    assert_equal '"payload" is longer than 64 KiB', send!("a", "{" * 70_000)[1]["error"], "before it is parsed"
    shown = live["events"][0]["payload"]
    assert_predicate shown, :valid_encoding?
    assert_equal ["…", true], [shown[-1], shown.bytesize.between?(8 * 1024 - 1, 8 * 1024 + 3)]
    send!("a", text.(8 * 1024))
    assert_equal text.(8 * 1024), live["events"][0]["payload"]
  end

  def test_what_cannot_be_sent
    [nil, "", "  "].each { |channel| assert_equal [400, "A channel is required"], studio(@app, "live/send", { "channel" => channel }).then { |s, d| [s, d["error"]] } }
    assert_equal [422, '"orders:*" stands for many channels: write the name of one'], send!("orders:*", "{").then { |s, d| [s, d["error"]] }
    ["{", "abc", "1e400", "[-1e999]", "NaN", "{'a':1}", "[1,]", "#{'[' * 98}#{']' * 98}", "#{'[' * 5000}#{']' * 5000}", '{"a":1} x'].each do |payload|
      assert_equal [422, '"payload" isn\'t valid JSON'], send!("a", payload).then { |s, d| [s, d["error"]] }, payload[0, 20]
    end
    assert_equal 422, studio(@app, "live/send", { "channel" => "a", "payload" => { "x" => 1 } })[0], "JSON text, not a value"
    assert_empty live["events"]
    deep = "#{'[' * 90}#{']' * 90}"
    assert_equal [200, deep], [send!("a", deep)[0], live["events"][0]["payload"]]
  end

  # Its address, with a password that no URL parser reads, is in the driver's message
  def test_a_store_that_is_down
    down = Class.new do
      define_method(:fail!) { |*| raise "can't reach redis://app:#{SECRET}@10.0.0.9:6379/0 (password=#{SECRET})" }
      alias_method :publish, :fail!
      alias_method :recent, :fail!
    end
    Lyn::Live.use_transport(down.new)
    data = live
    assert_equal [nil, "custom", "process"], data.values_at("events", "transport", "scope")
    assert_equal "can't reach redis://••••••••@10.0.0.9:6379/0 (password=••••••••)", data["error"]
    status, answer = send!("orders", "1")
    assert_equal [500, data["error"]], [status, answer["error"]]
  end

  class KeepsNothing
    def publish(*) = 1
  end

  class HasRecent < KeepsNothing
    def recent(limit) = Array.new(limit) { |i| { "id" => 2**60 - i, "channel" => "own", "payload" => { "i" => i }, "ts" => 5 } }
  end

  def test_transports_of_the_apps_own
    Lyn::Live.use_transport(KeepsNothing.new)
    data = live
    assert_equal ["KeepsNothing", "process", nil], data.values_at("transport", "scope", "events")
    assert_includes data["error"], "can't be listed"
    Lyn::Live.use_transport(HasRecent.new)
    data = live
    assert_equal [50, (2**60).to_s, '{"i":0}', nil], [data["events"].length, *data["events"][0].values_at("id", "payload"), data["error"]]
    assert_equal ["own"], data["channels"].map { |c| c["name"] }
  end

  # A database in memory is this process's alone
  def test_the_scope_of_a_database_in_memory
    Lyn::Db.connect(":memory:")
    Lyn::Live.use_database
    assert_equal %w[database process], live.values_at("transport", "scope")
  end

  # Counted only when this process is the app's whole server
  def test_the_open_streams_of_a_channel
    %w[orders orders:* stock].each { |name| Lyn::Live.channel(name) { true } }
    streams = [%w[orders orders:1], %w[orders:1 orders:2]].map do |channels|
      queue = Thread::Queue.new
      Lyn::Live.register_sse_queue(queue, channels: channels)
      queue
    end
    counts = lambda do |env|
      req = request("GET", "/_lyn/studio/api/live", headers: { "X-Lyn-Studio" => "1" })
      req.env.merge!(env)
      parse(@app.handle(req))["channels"].to_h { |c| c.values_at("name", "subscribers") }
    end
    assert_equal({ "orders" => 1, "orders:*" => 3, "stock" => 0, "orders:1" => 2, "orders:2" => 1 }, counts.({ "rack.multiprocess" => false }))
    [{}, { "rack.multiprocess" => true }].each { |env| assert_equal({ "orders" => nil, "orders:*" => nil, "stock" => nil }, counts.(env)) }
    streams.each { |queue| Lyn::Live.unregister_sse_queue(queue) }
    assert_equal({ "orders" => 0, "orders:*" => 0, "stock" => 0 }, counts.({ "rack.multiprocess" => false }))
  end

  def test_the_built_in_server_counts_a_real_stream
    write("app/boot.rb", "Lyn::Live.channel(\"orders\") { true }\n")
    write("lyn.json", JSON.generate("sources" => ["ui"], "pages" => "ui/pages", "bootstrap" => "app/boot.rb"))
    serve(@dir) do |ask, _log, port|
      count = -> { JSON.parse(ask.("/_lyn/studio/api/live", { "X-Lyn-Studio" => "1" }).body)["channels"][0]["subscribers"] }
      assert_equal 0, count.call
      TCPSocket.open("127.0.0.1", port) do |stream|
        stream.write("GET /_lyn/live?channels=orders&stream=1 HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n\r\n")
        Timeout.timeout(10) { sleep 0.05 until count.call == 1 }
      end
    end
  end

  # --- Schedules: the list ---------------------------------------------------------------------------------------------

  Zone = Struct.new(:identifier) do
    def utc_to_local(time) = time + 9 * 3600
    def local_to_utc(time) = time - 9 * 3600
  end

  def test_the_list_of_tasks
    ENV["TZ"] = "UTC"
    Lyn::Schedule.daily_at("clean-up", "03:00") { }
    Lyn::Schedule.cron("never", "0 0 31 2 *") { }
    Lyn::Schedule.cron("leap", "30 12 29 2 *", timezone: "UTC") { }
    silently { Lyn::Schedule.cron("wrong", "a b c d e") { } }
    Lyn::Schedule.cron("clean-up", "* * * * *", timezone: "+09:00", without_overlapping: true) { }
    Lyn::Schedule.cron("tokyo", "0 9 * * *", timezone: Zone.new("Asia/Tokyo")) { }
    data = studio(@app, "schedules")[1]
    tasks = data["tasks"]
    assert_equal ["shared", ["0:clean-up", "1:never", "2:leap", "3:wrong", "4:clean-up", "5:tokyo"]], [data["scope"], tasks.map { |t| t["id"] }]
    assert_equal ["UTC", "UTC", "UTC", "UTC", "+09:00", "Asia/Tokyo"], tasks.map { |t| t["timezone"] }
    assert_equal [[nil, false, nil]] * 6, tasks.map { |t| t.values_at("description", "running", "lastRun") }
    assert_equal ["wrong"], tasks.select { |t| t["problem"] }.map { |t| t["name"] }
    assert_match(/\AInvalid cron expression "a b c d e": "a" isn't/, tasks[3]["problem"])
    assert_equal [nil, nil], [tasks[1]["nextRun"], tasks[3]["nextRun"]]
    soon = Time.at(tasks[0]["nextRun"]).utc
    assert_equal [3, 0, true], [soon.hour, soon.min, soon.to_i.between?(Time.now.to_i, Time.now.to_i + 86_400)]
    leap = Time.at(tasks[2]["nextRun"]).utc
    assert_equal [2, 29, 12, 30], [leap.month, leap.day, leap.hour, leap.min]
    assert_operator tasks[4]["nextRun"] - Time.now.to_i, :<=, 60
    assert_equal 0, Time.at(tasks[5]["nextRun"]).utc.hour, "9 o'clock in Tokyo"
    ENV.delete("TZ")
    assert_nil studio(@app, "schedules")[1]["tasks"][0]["timezone"], "this computer's time, which has no name here"
  end

  # What Studio says is what the scheduler does: the same matcher, across clock changes
  def test_next_runs_are_the_schedulers_own
    ENV["TZ"] = "Europe/Paris"
    from = Time.new(2026, 1, 1)
    ["30 2 * * *", "0 0 1 * *", "15 2 * 3 0", "*/20 5 * * 1-5", "0 0 * * 7", "10,50 23 28-31 */2 *", "1-30/7 4 13 * *", "0 3 29 3 *"].each do |expression|
      Lyn::Schedule.reset!
      task = Lyn::Schedule.cron("t", expression) { }.last
      expected = []
      t = from
      while expected.length < 3 && t < from + 90 * 86_400
        t += 60
        expected << t if Lyn::Schedule.due_tasks(t).any?
      end
      assert_equal expected.map(&:to_i), Lyn::Schedule.next_runs(task, from: from, count: expected.length).map(&:to_i), expression
      assert_operator expected.length, :>=, 1
    end
  end

  def test_expressions_that_the_scheduler_cannot_read
    ["61 * * * *", "* 24 * * *", "* * 0 * *", "* * * 13 *", "* * * * 8", "*/0 * * * *", "5-1 * * * *", "MON * * * *", "* * * * MON", "1,,2 * * * *", ", * * * *", "5/15 * * * *",
     "1-2-3 * * * *", "-1 * * * *", "* * x * 1"].each do |expression|
      _out, err = capture_io { Lyn::Schedule.cron("x", expression) { } }
      assert_match(/x will not run: Invalid cron expression/, err, expression)
      refute((0..59).any? { |m| (0..6).any? { |d| Lyn::Schedule.matches?(expression, Time.new(2026, 3, 1 + d, 0, m)) } }, expression)
    end
    ["* * * * *", "0-59/1 0 1 1 0", "*/5,7 1-3,9 */2 1,12 0-7"].each { |expression| assert_nil Lyn::Schedule.problem(expression) }
    assert_match(/3 fields, not 5/, Lyn::Schedule.problem("not a cron"))
    assert_equal "Invalid cron expression", studio(@app, "schedules")[1]["tasks"][0]["problem"][0, 23], "and the others are still listed"
  end

  # --- Schedules: Run now ----------------------------------------------------------------------------------------------

  BOOT = <<~'RUBY'
    Lyn::Auth.define("x") { true } if Lyn::Auth.respond_to?(:define)
    Lyn::Cache.use(Lyn::Cache::FileStore.new(File.expand_path("../cache", __dir__)))
    log = File.expand_path("../log.txt", __dir__)
    note = ->(text) { File.write(log, "#{text}\n", mode: "a") }
    Lyn::Schedule.hourly("plain") { note.call("plain #{Lyn::Auth.current_user.inspect} #{Process.pid}"); puts "printed by the task" }
    Lyn::Schedule.hourly("throws") { raise "no route to redis://app:S3cr/et@1@host/0" }
    Lyn::Schedule.hourly("says nothing") { raise "" }
    Lyn::Schedule.hourly("exits") { exit 7 }
    Lyn::Schedule.hourly("dies") { Process.kill(:KILL, Process.pid); sleep }
    Lyn::Schedule.hourly("slow") { note.call("slow starts"); sleep 1.2; note.call("slow ends") }
    Lyn::Schedule.hourly("alone", without_overlapping: true) { note.call("alone"); sleep 0.6 }
    Lyn::Schedule.hourly("plain") { note.call("the other plain") }
    Lyn::Schedule.hourly("not there") { raise NotImplementedError, "later" }
    Lyn::Schedule.hourly("open") { Lyn::Db.connection.execute("BEGIN"); Lyn::Db.connection.execute("INSERT INTO t VALUES (1)") }
    Lyn::Db.connect(File.expand_path("../app.sqlite3", __dir__))
  RUBY

  def with_tasks!
    write("app/boot.rb", BOOT)
    @app = make_app({}, { "bootstrap" => "app/boot.rb" })
    keeping!
  end

  def id_of(name) = studio(@app, "schedules")[1]["tasks"].find { |t| t["name"] == name }["id"]
  def task(id) = studio(@app, "schedules")[1]["tasks"].find { |t| t["id"] == id }
  def log = File.exist?(File.join(@dir, "log.txt")) ? read("log.txt") : ""

  def run!(id)
    result = nil
    _out, @said = capture_subprocess_io { result = studio(@app, "schedules/run", { "id" => id }) }
    assert_equal 200, result[0], result[1]
    result[1]
  end

  def test_run_now_runs_the_task_in_a_process_of_its_own
    with_tasks!
    Lyn::Auth.with_user({ "id" => 1, "name" => "Maya" }) do
      assert_equal [true, "ran", nil], run!("0:plain").values_at("ok", "status", "error")
    end
    assert_match(/\Aplain nil \d+\n\z/, log, "once, and nobody is signed in")
    refute_includes log, " #{Process.pid}\n"
    assert_includes @said, "printed by the task", "in the server's log"
    last = task("0:plain")["lastRun"]
    assert_equal ["ran", nil], last.values_at("status", "error")
    assert_in_delta Time.now.to_i, last["startedAt"], 10
    assert_kind_of Float, last["durationMs"]
    assert_nil task("7:plain")["lastRun"], "the other task of that name"
    run!("7:plain")
    assert_includes log, "the other plain"
    assert_equal "ran", task("7:plain")["lastRun"]["status"]
  end

  def test_tasks_that_fail
    with_tasks!
    assert_equal [false, "failed", "no route to redis://••••••••@host/0"], run!(id_of("throws")).values_at("ok", "status", "error")
    assert_equal ["failed", "no route to redis://••••••••@host/0"], task(id_of("throws"))["lastRun"].values_at("status", "error")
    refute_match(/S3cr|et@1/, Dir.glob(kept("**/*")).select { |f| File.file?(f) }.map { |f| File.read(f) }.join)
    assert_equal ["failed", "RuntimeError"], run!(id_of("says nothing")).values_at("status", "error")
    assert_equal ["failed", "later"], run!(id_of("not there")).values_at("status", "error")
    assert_equal({ "ok" => false, "status" => "failed", "durationMs" => nil, "error" => "The task ended its process (exit code 7)" }, run!(id_of("exits")))
    assert_equal "The task ended its process (signal 9)", run!(id_of("dies"))["error"]
    last = task(id_of("dies"))
    assert_equal [false, "failed", nil, Store::DIED], [last["running"], *last["lastRun"].values_at("status", "durationMs", "error")]
    # A run that was cut off is forgotten once there is a later one
    run!("0:plain")
    assert_empty Dir.children(kept("runs"))
    assert_equal Store::DIED, task(id_of("dies"))["lastRun"]["error"]
  end

  def test_a_transaction_the_task_left_open_is_rolled_back
    with_tasks!
    Lyn::Db.connection.execute("CREATE TABLE t (n INTEGER)")
    assert_equal "ran", run!(id_of("open"))["status"]
    assert_empty Lyn::Db.connection.query("SELECT * FROM t")
    Lyn::Db.connection.execute("INSERT INTO t VALUES (2)") # (nothing holds it)
  end

  def test_two_run_nows_of_the_same_task
    with_tasks!
    slow = id_of("slow")
    results = nil
    capture_subprocess_io do
      results = 2.times.map { Thread.new { studio(@app, "schedules/run", { "id" => slow })[1] } }
      Timeout.timeout(20) { sleep 0.02 until log.include?("slow starts") }
      assert_equal true, task(slow)["running"]
      # Another one isn't held up
      assert_equal "ran", studio(@app, "schedules/run", { "id" => "0:plain" })[1]["status"]
      results = results.map(&:value)
    end
    assert_equal %w[ran skipped], results.map { |r| r["status"] }.sort
    skipped = results.find { |r| r["status"] == "skipped" }
    assert_equal({ "ok" => false, "status" => "skipped", "durationMs" => nil, "error" => "Not run: it is still running" }, skipped)
    assert_equal 1, log.scan("slow starts").length
    assert_equal [false, "ran"], task(slow).then { |t| [t["running"], t["lastRun"]["status"]] }
  end

  # The scheduler's own lock against overlapping holds for Run now, and the other way round
  def test_the_lock_against_overlapping
    with_tasks!
    lock = "lyn:schedule:lock:alone"
    Lyn::Cache.put(lock, 1, ttl: 60)
    assert_equal "Not run: it is still running", run!(id_of("alone"))["error"]
    assert_nil task(id_of("alone"))["lastRun"], "a skip is no run"
    Lyn::Cache.forget(lock)
    assert_equal "ran", run!(id_of("alone"))["status"]
    assert_nil Lyn::Cache.get(lock), "given back"
    capture_subprocess_io do
      now = Thread.new { studio(@app, "schedules/run", { "id" => id_of("alone") })[1] }
      Timeout.timeout(20) { sleep 0.02 until log.scan("alone").length == 2 }
      assert_equal "skipped", Lyn::Schedule.run_now(Lyn::Schedule.tasks.find { |t| t.name == "alone" })["status"]
      assert_equal "ran", now.value["status"]
    end
    assert_equal 2, log.scan("alone").length
  end

  # A task that kills its process leaves its lock behind: the scheduler would skip it for a day
  def test_the_lock_of_a_process_that_crashed
    write("app/boot.rb", BOOT + <<~'RUBY')
      Lyn::Schedule.hourly("crashes", without_overlapping: true) { sleep 0.3 if File.exist?(File.expand_path("../slowly", __dir__)); Process.kill(:KILL, Process.pid); sleep }
    RUBY
    @app = make_app({}, { "bootstrap" => "app/boot.rb" })
    keeping!
    id = id_of("crashes")
    lock = "lyn:schedule:lock:crashes"
    2.times { assert_equal "The task ended its process (signal 9)", run!(id)["error"], "and not that it is still running" }
    assert_nil Lyn::Cache.get(lock)
    # Also when Studio has stopped waiting
    write("slowly", "")
    capture_subprocess_io do
      assert_equal "running", Lyn::Studio::TaskRuns.new(wait: 0.01).run(@app.project, id)["status"]
      Timeout.timeout(20) { sleep 0.02 until Lyn::Cache.get(lock) }
      Timeout.timeout(20) { sleep 0.02 while Lyn::Cache.get(lock) }
    end
    # Another process's lock stays
    task = Lyn::Schedule.tasks.find { |t| t.name == "crashes" }
    Lyn::Cache.put(lock, 1, ttl: 60)
    Lyn::Schedule.give_back_lock(task, 2)
    assert_equal 1, Lyn::Cache.get(lock)
    # ... also of a process with the same number on another machine: in containers every scheduler is process 1
    Lyn::Cache.put(lock, "elsewhere:#{Process.pid}", ttl: 60)
    Lyn::Schedule.give_back_lock(task, Process.pid)
    assert_equal "elsewhere:#{Process.pid}", Lyn::Cache.get(lock)
    Lyn::Cache.forget(lock)
    Lyn::Schedule.tasks.replace([task])
    task.block = ->(_at) { Lyn::Cache.put(lock, Process.pid, ttl: 60) } # (it took so long that its lock expired, and another began)
    Lyn::Schedule.run_now(task)
    assert_equal Process.pid, Lyn::Cache.get(lock)
  end

  # Without its cache the scheduler doesn't know whether a task still runs. The other tasks go on
  def test_a_cache_that_is_down
    ran = []
    Lyn::Schedule.every_minute("alone", without_overlapping: true) { ran << "alone" }
    Lyn::Schedule.every_minute("other") { ran << "other" }
    Lyn::Cache.use(Class.new { %i[add get forget].each { |m| define_method(m) { |*, **| raise "can't reach redis://app:#{SECRET}@10.0.0.9" } } }.new)
    _out, err = capture_io { assert_equal ["other"], Lyn::Schedule.run_due! }
    assert_equal ["other"], ran
    assert_match(/alone did not run: no lock against overlapping: RuntimeError: can't reach redis/, err)
    result = nil
    capture_io { result = Lyn::Schedule.run_now(Lyn::Schedule.tasks.first) }
    assert_equal ["failed", "No lock against overlapping: can't reach redis://••••••••@10.0.0.9"], [result["status"], Store.reason(result["error"])]
    # It goes down while the task runs: the task ran all the same
    Lyn::Cache.use(Class.new { def add(*, **) = true
                               def get(*) = "#{Socket.gethostname}:#{Process.pid}"
                               def forget(*) = raise("gone") }.new)
    _out, err = capture_io { assert_equal %w[alone other], Lyn::Schedule.run_due! }
    assert_match(/alone: the lock against overlapping stays until it expires: RuntimeError: gone/, err)
  end

  # Run now is not the minute's run: the scheduler still runs the task, and Run now after it as well
  def test_run_now_and_the_scheduler_in_the_same_minute
    with_tasks!
    at = Time.new(2026, 1, 1, 5, 0)
    run!("7:plain")
    capture_subprocess_io { assert_includes Lyn::Schedule.run_due!(at), "plain" } if Lyn::Schedule.tasks.reject! { |t| %w[exits dies slow open].include?(t.name) }
    assert_equal 2, log.scan("the other plain").length
  end

  def test_a_task_longer_than_the_wait_goes_on
    with_tasks!
    FileUtils.mkdir(File.join(@dir, "tmp"))
    ENV["TMPDIR"] = File.join(@dir, "tmp") # (another test run on this computer has files in the usual one)
    runs = Lyn::Studio::TaskRuns.new(wait: 10, wait_alone: 0.7)
    slow = id_of("slow")
    capture_subprocess_io do
      assert_equal({ "ok" => true, "status" => "running", "durationMs" => nil, "error" => nil }, runs.run(@app.project, slow, alone: true))
      Timeout.timeout(20) { sleep 0.05 until log.include?("slow ends") }
      Timeout.timeout(20) { sleep 0.05 until task(slow)["lastRun"] }
      assert_equal "ran", task(slow)["lastRun"]["status"]
      assert_equal "ran", runs.run(@app.project, "0:plain")["status"]
    end
    assert_operator Lyn::Studio::PrivateDir.temp("task-runs"), :start_with?, @dir
    # An app that starts more slowly than Studio waits: its task runs all the same
    capture_subprocess_io do
      assert_equal "running", Lyn::Studio::TaskRuns.new(wait: 0.001).run(@app.project, "7:plain")["status"]
      Timeout.timeout(20) { sleep 0.05 until log.include?("the other plain") }
    end
    left = -> { Dir.glob(File.join(Lyn::Studio::PrivateDir.temp("task-runs"), "*.json")) }
    Timeout.timeout(20) { sleep 0.05 until left.call.empty? }
  end

  # A server that says it has one thread waits less
  def test_a_server_with_one_thread
    asked = []
    fake = Object.new
    fake.define_singleton_method(:run) { |_project, id, alone:| asked << [id, alone] && { "ok" => true, "status" => "ran", "durationMs" => 1.0, "error" => nil } }
    Lyn::Schedule.hourly("a") { }
    panel = Lyn::Studio.new(@app.project, Lyn::RequestProfiler.new, task_runs: fake)
    [{}, { "rack.multithread" => false }, { "rack.multithread" => true }].each do |env|
      req = request("POST", "/_lyn/studio/api/schedules/run", headers: { "X-Lyn-Studio" => "1" }, body: '{"id":"0:a"}')
      req.env.merge!(env)
      assert_equal 200, panel.handle(req).status
    end
    assert_equal [["0:a", false], ["0:a", true], ["0:a", false]], asked
    assert_equal [30, 3], [Lyn::Studio::TaskRuns::WAIT, Lyn::Studio::TaskRuns::WAIT_ALONE]
  end

  def test_ids_that_find_no_task
    Lyn::Schedule.hourly("a") { flunk }
    [nil, "", " "].each { |id| assert_equal [400, "An id is required"], studio(@app, "schedules/run", { "id" => id }).then { |s, d| [s, d["error"]] } }
    [0, 7, "0", "a", "1:a", "0:A", "0:a ", "00:a", "../../x"].each do |id|
      next if id == "0:a " # (spaces around an id are taken off)
      assert_equal [404, "No task has this id"], studio(@app, "schedules/run", { "id" => id }).then { |s, d| [s, d["error"]] }, id.inspect
    end
    [[1], { "a" => 1 }, 1.5, true].each { |id| assert_equal 422, studio(@app, "schedules/run", { "id" => id })[0], id.inspect }
  end

  # A Rails app, or one configured in Ruby: the command could not find its tasks
  def test_run_now_without_what_the_command_needs
    Lyn::Schedule.hourly("only here") { }
    assert_match(/doesn't know this task: register it in the file that "bootstrap"/, run!("0:only here")["error"])
    File.delete(File.join(@dir, "lyn.json"))
    assert_match(/needs a lyn.json: there is none in #{Regexp.escape(@dir)}/, run!("0:only here")["error"])
    silently { @broken = make_app({}, nil) }
    write("lyn.json", "{}")
    runs = Lyn::Studio::TaskRuns.new
    runs.define_singleton_method(:start) { |*| raise Errno::ENOENT, "ruby password=#{SECRET}" }
    assert_equal "The task didn't run: No such file or directory - ruby password=••••••••", runs.run(@app.project, "0:only here")["error"]
  end

  # --- What the scheduler itself keeps -----------------------------------------------------------------------------------

  def test_the_scheduler_keeps_the_last_runs
    keeping!
    fails = true
    Lyn::Schedule.every_minute("a") { raise "first" if fails }
    Lyn::Schedule.every_minute("gone") { }
    capture_io { assert_equal ["gone"], Lyn::Schedule.run_due! }
    assert_equal [%w[failed first], ["ran", nil]], studio(@app, "schedules")[1]["tasks"].map { |t| t["lastRun"].values_at("status", "error") }
    fails = false
    Lyn::Schedule.tasks.pop
    Lyn::Schedule.run_due!
    assert_equal "ran", task("0:a")["lastRun"]["status"]
    assert_equal 1, JSON.parse(File.read(kept("schedule.json"))).length, "a task that is gone is forgotten"
    # What can't be read is as good as not there, and is replaced
    ["{", "[]", '{"x":1}', JSON.generate(Store.task_keys(Lyn::Schedule.tasks)[0] => { "at" => "yesterday", "status" => "ran" })].each do |broken|
      File.write(kept("schedule.json"), broken)
      assert_nil task("0:a")["lastRun"], broken
    end
    Lyn::Schedule.run_due!
    assert_equal "ran", task("0:a")["lastRun"]["status"]
  end

  # A task that may overlap: the run that started last is the last one, whichever ends last
  def test_runs_that_overlap
    keeping!
    Lyn::Schedule.every_minute("a") { }
    key, = keys = Store.task_keys(Lyn::Schedule.tasks)
    first = store.run_started(key)
    sleep 0.002
    second = store.run_started(key)
    store.run_ended(second, "failed", 2, RuntimeError.new("second"), keys)
    assert task("0:a")["running"], "the first one goes on"
    store.run_ended(first, "ran", 5, nil, keys)
    assert_equal [false, "failed", "second"], [task("0:a")["running"], *task("0:a")["lastRun"].values_at("status", "error")]
  end

  # Between making its file and locking it, a run is neither one that goes on nor one that died
  def test_a_run_that_is_about_to_start
    keeping!
    Lyn::Schedule.every_minute("a") { }
    ended = store.run_started(key = Store.task_keys(Lyn::Schedule.tasks)[0])
    store.run_ended(ended, "ran", 1, nil, [key])
    newer = -> { kept("runs/#{format('%016d', (Time.now.to_r * 1_000_000).to_i)}-00000000-#{key}.run") }
    File.write(file = newer.call, "")
    assert_equal [false, "ran"], [task("0:a")["running"], task("0:a")["lastRun"]["status"]]
    Lyn::Schedule.run_due!
    assert_path_exists file, "it isn't taken away from it"
    File.write(newer.call, "1")
    assert_equal ["failed", Store::DIED], task("0:a")["lastRun"].values_at("status", "error"), "a process that died with the lock"
  end

  def test_a_lock_that_is_held_does_not_hold_a_task_up
    keeping!
    Lyn::Schedule.every_minute("a") { }
    File.open(kept("schedule.lock"), "w") do |lock|
      lock.flock(File::LOCK_EX)
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_equal ["a"], Lyn::Schedule.run_due!
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0, :<, 3
    end
    assert_nil task("0:a")["lastRun"]
  end

  def test_the_end_of_a_run_waits_for_a_lock_that_is_held_for_a_moment
    keeping!
    Lyn::Schedule.every_minute("a") { }
    File.open(kept("schedule.lock"), "w") do |lock|
      lock.flock(File::LOCK_EX)
      other = Thread.new { sleep 0.2; lock.flock(File::LOCK_UN) }
      assert_equal ["a"], Lyn::Schedule.run_due!
      other.join
    end
    assert_equal "ran", task("0:a").dig("lastRun", "status")
  end

  # --- Sent mail ---------------------------------------------------------------------------------------------------------

  Own = Class.new do
    attr_accessor :answer

    def deliver(_msg) = answer.is_a?(Exception) ? raise(answer) : answer
  end
  ByAnotherName = Class.new(Own)

  def mail!(**fields)
    Lyn::Mail.deliver(**{ to: "Ann <ann@example.com>", from: "shop@example.com", subject: "Hello", html: "<b>Hi</b>", text: "Hi" }.merge(fields))
  end

  def mails = studio(@app, "mail")[1]["messages"]
  def kept_mail(id) = studio(@app, "mail/message?id=#{id}")[1]

  def test_a_mail_and_what_became_of_it
    keeping!
    capture_io { mail!(to: ["Ann <ann@example.com>", "bob@example.com"], headers: { "Reply-To" => "help@example.com", "X-Order" => "7" }) }
    capture_io { Lyn::Mail.use(Lyn::Mail::LogDriver.new) && mail!(subject: "Logged", html: nil, text: "") }
    own = Lyn::Mail.use(ByAnotherName.new)
    own.answer = true
    mail!(subject: "Own")
    own.answer = false
    mail!(subject: "Refused")
    own.answer = RuntimeError.new("no route to smtp://app:#{SECRET}@mail.example")
    assert_equal own.answer.message, assert_raises(RuntimeError) { mail!(subject: "Down") }.message, "the app gets it as it was"
    own.answer = RuntimeError.new("")
    assert_raises(RuntimeError) { mail!(subject: "No words") }

    assert_equal [["No words", "ByAnotherName", "failed", "RuntimeError"], ["Down", "ByAnotherName", "failed", "no route to smtp://••••••••@mail.example"],
                  ["Refused", "ByAnotherName", "failed", "The mail wasn't sent"], ["Own", "ByAnotherName", "sent", nil], ["Logged", "log", "logged", nil], ["Hello", "memory", "logged", nil]],
                 mails.map { |m| m.values_at("subject", "transport", "status", "error") }
    first = kept_mail(mails.last["id"])
    assert_equal({ "from" => "shop@example.com", "replyTo" => "help@example.com", "to" => ["Ann <ann@example.com>", "bob@example.com"], "cc" => [], "bcc" => [],
                   "recipients" => 2, "subject" => "Hello", "transport" => "memory", "status" => "logged", "error" => nil, "text" => "Hi", "html" => "<b>Hi</b>", "cut" => false,
                   "headers" => [{ "name" => "X-Order", "value" => "7" }], "attachments" => [] }, first.except("id", "sentAt"))
    assert_in_delta Time.now.to_i, first["sentAt"], 5
    assert_equal [nil, nil], kept_mail(mails[4]["id"]).values_at("text", "html")
    assert_equal [200, { "ok" => true }], studio(@app, "mail/clear", {})
    assert_empty mails
  end

  # A message has its copies as headers: they are people it goes to all the same
  def test_copies
    keeping!
    capture_io do
      mail!(headers: { "Cc" => "\"Lee, Ann\" <lee@example.com>, bob@example.com", "BCC" => "eve@example.com", "X-A" => "1" })
      mail!(headers: { "cc" => (1..130).map { |i| "a#{i}@example.com" }.join(","), "Bcc" => " , " })
    end
    many, few = mails.map { |mail| kept_mail(mail["id"]) }
    assert_equal [["\"Lee, Ann\" <lee@example.com>", "bob@example.com"], ["eve@example.com"], 4, [{ "name" => "X-A", "value" => "1" }]], few.values_at("cc", "bcc", "recipients", "headers")
    assert_equal [100, [], 131, []], [many["cc"].length, *many.values_at("bcc", "recipients", "headers")]
    assert_equal [131, 4], mails.map { |mail| mail["recipients"] }
  end

  # The names of the drivers, and the headers of a message that Lyn builds itself
  def test_mail_by_smtp_and_over_http
    keeping!
    server = TCPServer.new("127.0.0.1", 0)
    smtp = Thread.new do
      client = server.accept
      client.write("220 hi\r\n")
      while (line = client.gets)
        if line.start_with?("DATA")
          client.write("354 go\r\n")
          nil until client.gets.strip == "."
        end
        client.write(line.start_with?("QUIT") ? "221 bye\r\n" : "250 ok\r\n")
      end
    end
    Lyn::Mail.use(Lyn::Mail::SmtpDriver.new(port: server.addr[1]))
    mail!(headers: { "X-A" => "1" })
    smtp.join
    assert_equal ["smtp", "sent"], mails[0].values_at("transport", "status")
    assert_equal [["X-A", "1"], ["MIME-Version", "1.0"], ["Content-Type", "text/html; charset=utf-8"]], kept_mail(mails[0]["id"])["headers"].map(&:values)
    %i[resend postmark mailgun].each do |provider|
      Lyn::Mail.use(Lyn::Mail::HttpApiDriver.new(provider: provider, api_key: "key-#{SECRET}", domain: "d")).http = ->(*) { [provider == :mailgun ? 500 : 200, "no"] }
      mail!(subject: provider.to_s) rescue nil
    end
    assert_equal [%w[mailgun failed], %w[postmark sent], %w[resend sent]], mails.first(3).map { |m| m.values_at("transport", "status") }
    assert_equal [], kept_mail(mails[0]["id"])["headers"], "the one before it is no source"
    refute_includes JSON.generate(mails), SECRET
  ensure
    server&.close
  end

  def test_the_limits_of_what_is_kept
    keeping!
    Lyn::Mail.use(Lyn::Mail::LogDriver.new(io: StringIO.new))
    60.times { |i| mail!(subject: "Mail #{i}") }
    assert_equal [50, "Mail 59", "Mail 10"], [mails.length, mails.first["subject"], mails.last["subject"]]
    assert_equal 50, Dir.children(kept("mail")).length
    mail!(html: "é" * 150 * 1024, text: "x" * 256 * 1024, subject: "é" * 1001, to: ["a@example.com"] * 130, headers: (1..120).to_h { |i| ["X-#{i}", "v" * 1200] })
    big = kept_mail(mails[0]["id"])
    assert_equal [true, "…", true], [big["cut"], big["html"][-1], big["html"].valid_encoding?]
    assert_equal 256 * 1024 + 3, big["html"].bytesize
    assert_equal 256 * 1024, big["text"].bytesize, "exactly the limit isn't cut"
    assert_equal ["é" * 1000 + "…", 100, 130, 100, 1001], [big["subject"], big["to"].length, big["recipients"], big["headers"].length, big["headers"][0]["value"].length]
    30.times { mail!(html: "z" * 300 * 1024, text: "z" * 300 * 1024) }
    assert_operator Dir.children(kept("mail")).sum { |f| File.size(kept("mail/#{f}")) }, :<=, 8 * 1024 * 1024
    assert_operator mails.length, :<, 50
  end

  # Bytes that aren't UTF-8, many of them: sent, kept in part, and the process goes on
  def test_a_mail_of_many_megabytes
    keeping!
    Lyn::Mail.use(Own.new.tap { |own| own.answer = true })
    before = GC.stat(:total_allocated_objects)
    mail!(html: "\xFF\xFE".b * 6_000_000, subject: "Bytes \xE9".b)
    assert_operator GC.stat(:total_allocated_objects) - before, :<, 100_000
    kept = kept_mail(mails[0]["id"])
    assert_equal [true, true, "Bytes \uFFFD"], [kept["cut"], kept["html"].start_with?("\uFFFD\uFFFD"), kept["subject"]]
  end

  def test_only_this_user_can_read_what_is_kept
    old = File.umask(0)
    keeping!
    capture_io { mail! }
    Lyn::Schedule.every_minute("a") { }
    Lyn::Schedule.run_due!
    run = store.run_started("a" * 40)
    folders, files = Dir.glob(kept("**/*")).push(kept.chomp("/")).partition { |f| File.directory?(f) }
    assert_equal [0o700], folders.map { |f| File.stat(f).mode & 0o777 }.uniq
    assert_equal [0o600], files.map { |f| File.stat(f).mode & 0o777 }.uniq
    assert_equal %w[mail runs], folders.map { |f| File.basename(f) }.sort - ["studio"]
    store.run_ended(run, "ran", 1, nil, [])
    refute Lyn::Studio::PrivateDir.private?(kept("nothing"))
    File.symlink(kept("mail"), kept("link"))
    refute Lyn::Studio::PrivateDir.private?(kept("link")), "a link leads where somebody else says"
    # A folder that others can open is closed first
    File.chmod(0o755, kept.chomp("/"))
    studio(@app, "mail")
    capture_io { mail! }
    assert_equal 0o755, File.stat(kept.chomp("/")).mode & 0o777
    assert_equal 1, mails.length, "until then nothing is kept"
    File.delete(kept("on.json"))
    store.renew
    assert_equal 0o700, File.stat(kept.chomp("/")).mode & 0o777
  ensure
    File.umask(old)
  end

  def test_ids_of_mails
    keeping!
    write(".env", "A=1")
    capture_io { mail! }
    id = mails[0]["id"]
    assert_match(/\A\d{16}-[0-9a-f]{8}\z/, id)
    assert_equal [400, { "error" => "An id is required" }], studio(@app, "mail/message")
    ["../../.env", "x", "#{id}.json", id.upcase + "0", "..%2F..%2F.env", "%00", "*"].each do |other|
      assert_equal [404, { "error" => "This mail is no longer kept" }], studio(@app, "mail/message?id=#{other}"), other
    end
    # Files that aren't a mail of this version are passed over
    ["{", "[]", "{}", '{"sentAt":"now"}'].each_with_index { |text, i| File.write(kept("mail/9999999999999999-0000000#{i}.json"), text) }
    assert_equal [id], mails.map { |m| m["id"] }
  end

  def test_nothing_is_kept_unless_all_of_it_is_so
    send_one = lambda do
      capture_io { mail! }
      Dir.exist?(kept("mail")) ? Dir.children(kept("mail")).length : 0
    end
    assert_equal 0, send_one.call, "not one of the commands: a test run, a script"
    Store.keep_in(@app.project.config.cache_path)
    assert_equal 0, send_one.call, "Studio isn't in use here"
    studio(@app, "overview")
    on = JSON.parse(File.read(kept("on.json")))
    assert_equal Socket.gethostname, on["machine"]
    assert_in_delta Time.now.to_i + 86_400, on["until"], 5
    assert_equal 1, send_one.call
    %w[LYN_ENV APP_ENV RAILS_ENV RACK_ENV].each do |key|
      %w[production test].each do |env|
        ENV[key] = env
        # (in production an app without a mailer gets an error)
        Lyn::Mail.use(Lyn::Mail::LogDriver.new(io: StringIO.new)) if env == "production"
        assert_equal 1, send_one.call, "#{key}=#{env}"
        Lyn::Mail.reset!
        if env == "production"
          said = File.read(kept("on.json"))
          File.write(kept("on.json"), "{}")
          store.renew
          assert_equal "{}", File.read(kept("on.json")), "#{key}: production never says that Studio is in use"
          File.write(kept("on.json"), said)
        end
        ENV.delete(key)
      end
    end
    Lyn::Mail.fake!
    assert_equal 1, send_one.call, "a test's own mailer"
    Lyn::Mail.reset!
    File.write(kept("on.json"), JSON.generate(on.merge("machine" => "another-machine")))
    assert_equal 1, send_one.call, "a copied folder: nothing is added, and nothing deleted"
    ["{", '{"machine":"x"}', JSON.generate(on.merge("until" => "soon"))].each { |text| File.write(kept("on.json"), text) && assert_equal(1, send_one.call, text) }
    File.write(kept("on.json"), JSON.generate(on.merge("until" => Time.now.to_i - 1)))
    assert_equal 0, send_one.call, "its time is over: what was there goes too"
    File.write(kept("on.json"), JSON.generate(on))
    assert_equal 1, send_one.call
  end

  def test_mails_go_after_a_day
    keeping!
    capture_io { mail!(subject: "New") }
    message = Lyn::Mail::Message.new(to: "a@example.com", subject: "Old")
    store.add_mail(message, transport: "log", status: "logged", at: Time.now - 86_000)
    assert_equal %w[New Old], mails.map { |m| m["subject"] }
    name = Dir.children(kept("mail")).min
    File.rename(kept("mail/#{name}"), kept("mail/#{((Time.now.to_f - 86_500) * 1_000_000).to_i}-00000000.json"))
    File.write(kept("mail/abc.tmp"), "half")
    File.write(kept("mail/new.tmp"), "half")
    File.utime(Time.now - 100, Time.now - 100, kept("mail/abc.tmp"))
    keeping! # (also what a server does when it starts)
    assert_equal ["new.tmp"], Dir.children(kept("mail")).grep_v(/json/)
    assert_equal ["New"], mails.map { |m| m["subject"] }
  end

  # A read-only folder, or a full disk: the mail goes out all the same, and tasks run
  def test_keeping_never_gets_in_the_way
    keeping!
    sent = []
    Lyn::Mail.use(Own.new.tap { |own| own.define_singleton_method(:deliver) { |msg| sent << msg.subject } })
    Lyn::Schedule.every_minute("a") { sent << "task" }
    Dir.mkdir(kept("mail"), 0o500)
    Dir.mkdir(kept("runs"), 0o500)
    mail!(subject: "One")
    File.chmod(0o500, kept.chomp("/"))
    mail!(subject: "Two")
    assert_equal ["a"], Lyn::Schedule.run_due!
    assert_equal %w[One Two task], sent
    File.chmod(0o700, kept.chomp("/"))
    FileUtils.rm_rf(kept)
    File.write(kept.chomp("/"), "a file where the folder should be")
    mail!(subject: "Three")
    assert_equal 200, studio(@app, "overview")[0]
    assert_equal [], mails
    assert_equal "Three", sent.last
  end

  # --- Several processes ------------------------------------------------------------------------------------------------

  MAILER = <<~'RUBY'
    Lyn::Queue.use_directory(File.expand_path("../jobs", __dir__))
    Lyn::Mail.use(Lyn::Mail::LogDriver.new(io: File.open(File::NULL, "w")))
    Lyn::Schedule.every_minute("nightly") { Lyn::Mail.deliver(to: "a@example.com", subject: "From the task") }
  RUBY

  def test_mails_and_runs_of_other_processes
    write("app/boot.rb", MAILER)
    write("lyn.json", JSON.generate("sources" => ["ui"], "pages" => "ui/pages", "bootstrap" => "app/boot.rb"))
    studio_get = ->(ask, action) { JSON.parse(ask.("/_lyn/studio/api/#{action}", { "X-Lyn-Studio" => "1" }).body) }
    serve(@dir) do |ask, _log|
      assert_equal [], studio_get.(ask, "mail")["messages"]
      Lyn::Queue.use_directory(File.join(@dir, "jobs"))
      Lyn::Mail.queue(to: "b@example.com", subject: "From the worker")
      out, _err, status = run_lynr("queue:work", "--once")
      assert_equal ["Processed 1 job(s).\n", 0], [out, status.exitstatus]
      assert_equal ["From the worker"], studio_get.(ask, "mail")["messages"].map { |m| m["subject"] }
      out, = run_lynr("schedule:run")
      assert_includes out, "nightly"
      assert_equal ["From the task", "From the worker"], studio_get.(ask, "mail")["messages"].map { |m| m["subject"] }
      assert_equal "ran", studio_get.(ask, "schedules")["tasks"][0]["lastRun"]["status"]
      run_lynr("queue:work", "--once", env: { "LYN_ENV" => "production" }).then { Lyn::Mail.queue(to: "b@example.com", subject: "Never shown") }
      run_lynr("queue:work", "--once", env: { "LYN_ENV" => "production" })
      assert_equal 2, studio_get.(ask, "mail")["messages"].length
    end
    # After a restart they are still there
    serve(@dir) do |ask, _log|
      assert_equal ["From the task", "From the worker"], studio_get.(ask, "mail")["messages"].map { |m| m["subject"] }
      assert_equal "ran", studio_get.(ask, "schedules")["tasks"][0]["lastRun"]["status"]
    end
  end

  # While Run now's task goes on, the server can end, and a new one gets its port
  def test_a_task_does_not_hold_the_servers_port
    write("app/boot.rb", "Lyn::Schedule.hourly(\"long\") { File.write(#{File.join(@dir, 'on').dump}, Process.pid); sleep 20 }\n")
    write("lyn.json", JSON.generate("sources" => ["ui"], "pages" => "ui/pages", "bootstrap" => "app/boot.rb"))
    pid = nil
    port = nil
    serve(@dir) do |ask, _log, at|
      port = at
      asking = Thread.new { ask.("/_lyn/studio/api/schedules/run", { "X-Lyn-Studio" => "1" }, '{"id":"0:long"}') rescue nil }
      Timeout.timeout(20) { sleep 0.05 until File.size?(File.join(@dir, "on")) }
      pid = read("on").to_i
      assert_equal 200, ask.("/").code.to_i, "others are answered meanwhile"
      asking.kill
    end
    assert_equal 1, Process.kill(0, pid)
    TCPServer.new("127.0.0.1", port).close
  ensure
    Process.kill(:KILL, pid) if pid
  end

  # Puma and other servers: they say so in the request, a test's request doesn't
  def test_a_process_of_another_server_keeps_too
    env = request("GET", "/").env
    @app.call(env.dup)
    assert_nil Store.keeping
    @app.call(env.merge("HTTP_SERVER_SOFTWARE" => "puma"))
    assert_nil Store.keeping, "a header a visitor sends isn't the server's word"
    ENV["RACK_ENV"] = "test"
    @app.call(env.merge("SERVER_SOFTWARE" => "puma 7.1.0"))
    assert_nil Store.keeping
    ENV.delete("RACK_ENV")
    assert_equal kept.chomp("/"), Store.keeping.dir
    Store.keep_in(nil)
    @app.project.config.studio = false
    @app.call(env.merge("SERVER_SOFTWARE" => "puma 7.1.0"))
    assert_nil Store.keeping, "without Studio there is nobody to show it to"
    @app.project.config.studio = nil
    rails = Lyn::Rails::Middleware.new(->(_env) { [200, {}, []] }, lyn_app: @app)
    rails.call(env.merge("PATH_INFO" => "/orders", "SERVER_SOFTWARE" => "puma 7.1.0"))
    assert_equal kept.chomp("/"), Store.keeping.dir, "a request that is Rails' own"
  end

  # --- Texts ------------------------------------------------------------------------------------------------------------

  # In a Rails app the pages say what they can't know, rather than look as if nothing had happened
  def test_the_texts_in_a_rails_app
    plain = Lyn::PortInfo.studio_text(rails: false)
    rails = Lyn::PortInfo.studio_text(rails: true)
    assert_equal plain.keys, rails.keys
    refute_match(/Rails|Action Mailer|Active Job/, plain.values.join)
    { "mailEmpty" => /Action Mailer/, "queueEmpty" => /Active Job/, "schedulesNote" => /recurring jobs of Rails/, "schedulesEmpty" => /bootstrap/, "liveEmpty" => /Action Cable/,
      "liveEventsEmpty" => /Action Cable/, "dbNotConnected" => /ActiveRecord::Base.connection/ }.each { |key, says| assert_match says, rails[key], key }
    assert_equal plain, studio(@app, "overview")[1]["text"]
  end

  def silently
    old, $VERBOSE = $VERBOSE, nil
    capture_io { yield }
  ensure
    $VERBOSE = old
  end
end
