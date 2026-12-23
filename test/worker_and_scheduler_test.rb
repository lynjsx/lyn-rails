# frozen_string_literal: true

require "minitest/autorun"
require_relative "support/parity_app"

# What pages read of a failed job, a worker whose store is away, and a scheduler with tasks that can't be read
class WorkerTest < Minitest::Test
  include ParityApp

  def setup
    super
    Lyn::Live.reset!
    Lyn::Live.channel("job:*")
  end

  def teardown
    Lyn::Schedule.reset!
    super
  end

  def quietly(&block) = capture_io(&block)[1]

  # In development too: a visitor behind a tunnel, or on the network, gets the live events as well
  def test_pages_read_only_that_the_job_failed
    ENV["APP_ENV"] = "local"
    seen = []
    Lyn::Queue.define("report", max_attempts: 2) { raise "no file /srv/app/secret.csv" }
    Lyn::Queue.define("order", max_attempts: 1) { raise Lyn::RpcError.new("Only 2 left", 409) }
    id = Lyn::Queue.dispatch("report")
    err = quietly { seen << Lyn::Queue.work_next << Lyn::Queue.progress(id) }
    assert_equal ["Retry 1/2: The job failed", "The job failed", "queued"], seen.last.values_at("message", "error", "status")
    assert_match(/report \(#{id}\) failed, attempt 1 of 2: RuntimeError: no file \/srv\/app\/secret\.csv/, err)
    quietly { Lyn::Queue.work_next(now: Time.now.to_f + 60) }
    assert_equal ["The job failed", "The job failed", "failed"], Lyn::Queue.progress(id).values_at("message", "error", "status")
    refute_includes JSON.generate(Lyn::Live.recent_events(limit: 100)), "secret.csv"
    assert_equal "no file /srv/app/secret.csv", Lyn::Queue.failed_jobs.first["error"], "the developer still finds it"

    told = Lyn::Queue.dispatch("order")
    quietly { Lyn::Queue.work_next }
    assert_equal ["Only 2 left", "Only 2 left"], Lyn::Queue.progress(told).values_at("message", "error")

    # A job that an earlier version stored has the reason in its message
    old = Lyn::Queue.failed_jobs.first
    old.delete("told")
    old["message"] = "Failed: no file /srv/app/secret.csv"
    refute_includes JSON.generate(Lyn::Queue.progress(id)), "secret.csv"
  end

  def test_an_error_that_is_no_standard_error_ends_the_job_not_the_worker
    Lyn::Queue.define("deep", max_attempts: 1) { |n| raise NotImplementedError, "" }
    id = Lyn::Queue.dispatch("deep")
    quietly { Lyn::Queue.work_all }
    assert_equal ["failed", "NotImplementedError"], Lyn::Queue.failed_jobs.first.values_at("status", "error")
    assert_equal id, Lyn::Queue.failed_jobs.first["id"]
  end

  def database
    Lyn::Db.connect(File.join(@dir, "jobs.db"))
    Lyn::Queue.use_database
    Lyn::Db.connection
  end

  # It ran with nil before, and a record that wasn't JSON kept every job behind it from running
  def test_a_record_that_cant_be_read_is_a_failed_job
    ran = []
    db = database
    Lyn::Queue.define("pay") { |payload| ran << payload }
    broken = Lyn::Queue.dispatch("pay", { "a" => 1 }, priority: 9)
    empty = Lyn::Queue.dispatch("pay", { "a" => 2 }, priority: 8)
    Lyn::Queue.dispatch("pay", { "a" => 3 })
    db.execute("UPDATE _lyn_jobs SET record = '{\"id\":' WHERE id = ?", [broken])
    record = JSON.parse(db.query_one("SELECT record FROM _lyn_jobs WHERE id = ?", [empty])["record"]).except("payload")
    db.execute("UPDATE _lyn_jobs SET record = ? WHERE id = ?", [JSON.generate(record.merge("max_attempts" => 1)), empty])
    err = quietly { Lyn::Queue.work_all }
    assert_equal [{ "a" => 3 }], ran
    assert_equal [[broken, "pay", "Its payload can't be read"], [empty, "pay", "Its payload can't be read"]].sort,
                 Lyn::Queue.failed_jobs.map { |j| j.values_at("id", "name", "error") }.sort
    assert_equal 2, err.scan("Its payload can't be read").length
  end

  # The job has run: a database that is locked for a moment must not make it run again
  def test_a_finished_job_is_written_down_later
    db = database
    ran = 0
    broken = 0
    Lyn::Queue.define("once") do
      ran += 1
      real = db.method(:execute)
      db.define_singleton_method(:execute) { |sql, *args| sql.start_with?("UPDATE") && (broken += 1) <= 2 ? raise(Lyn::Db::Error, "database is locked") : real.call(sql, *args) }
      "done"
    end
    id = Lyn::Queue.dispatch("once")
    err = quietly { Lyn::Queue.work_all }
    assert_equal [1, "completed", "done"], [ran, *Lyn::Queue.progress(id).values_at("status", "result")]
    assert_equal 1, err.scan("trying again: database is locked").length
  end

  def test_the_worker_goes_on_when_the_database_was_away
    db = database
    ran = []
    Lyn::Queue.define("note") { |payload| ran << payload["n"] }
    Lyn::Queue.dispatch("note", { "n" => 1 })
    asked = 0
    real = db.method(:query_one)
    db.define_singleton_method(:query_one) { |*args| (asked += 1) <= 3 ? raise(Lyn::Db::Error, "unable to open database file") : real.call(*args) }
    err = quietly { Lyn::Queue.work(stop: -> { asked > 5 }, pause: 0.01) }
    assert_equal [1], ran
    assert_equal ["[Lyn::Queue] The jobs can't be read: unable to open database file", "[Lyn::Queue] The jobs can be read again"], err.lines(chomp: true)
  end

  def test_live_events_that_cant_be_sent_dont_fail_the_job
    Lyn::Queue.define("note") { "ok" }
    down = Object.new
    down.define_singleton_method(:publish) { |*| raise "redis is down" }
    Lyn::Live.use_transport(down)
    id = nil
    err = quietly { id = Lyn::Queue.dispatch("note"); Lyn::Queue.work_all }
    assert_equal "completed", Lyn::Queue.progress(id)["status"]
    assert_includes err, "wasn't sent: redis is down"
  end

  # --- The scheduler -----------------------------------------------------------------------------------------------------

  class NoZone
    def utc_to_local(_time) = raise("no zone data")
    def local_to_utc(_time) = raise("no zone data")
  end

  def test_an_app_starts_although_a_tasks_time_cant_be_read
    ran = []
    mistakes = {
      "expression" => ->(n) { Lyn::Schedule.cron(n, "every day") { ran << n } },
      "hour" => ->(n) { Lyn::Schedule.daily_at(n, "25:00") { ran << n } },
      "word" => ->(n) { Lyn::Schedule.daily_at(n, "noon") { ran << n } },
      "minutes" => ->(n) { Lyn::Schedule.weekly(n, day: 1, hhmm: "9:60") { ran << n } },
      "day" => ->(n) { Lyn::Schedule.weekly(n, day: "monday") { ran << n } },
      "minute" => ->(n) { Lyn::Schedule.hourly(n, minute: 75) { ran << n } },
      "zone" => ->(n) { Lyn::Schedule.every_minute(n, timezone: "Mars/Olympus") { ran << n } },
      "offset" => ->(n) { Lyn::Schedule.every_minute(n, timezone: "+99:00") { ran << n } },
      "own zone" => ->(n) { Lyn::Schedule.every_minute(n, timezone: NoZone.new) { ran << n } }
    }
    err = quietly { mistakes.each { |name, register| register.(name) } }
    Lyn::Schedule.every_minute("good") { ran << "good" }
    assert_equal mistakes.length, err.lines.length
    assert_includes err, "hour will not run: \"25:00\" isn't a time of the day (HH:MM, 00:00 to 23:59)"
    assert_match(/zone will not run: Timezone "Mars\/Olympus"/, err)

    # Each run of the scheduler says it, and runs the others
    err = quietly { assert_equal ["good"], Lyn::Schedule.run_due!(Time.at(1_800_000_000)) }
    assert_equal ["good"], ran
    mistakes.each_key { |name| assert_match(/^\[Lyn::Schedule\] #{name} failed: /, err) }

    # Studio shows it with the task, and `lynr schedule:list` too
    app = make_app
    listed = studio(app, "schedules")[1]["tasks"].to_h { |t| [t["name"], t.values_at("problem", "nextRun")] }
    assert_equal [nil, true], [listed["good"][0], listed["good"][1].is_a?(Integer)]
    mistakes.each_key do |name|
      assert_kind_of String, listed[name][0], name
      assert_nil listed[name][1]
    end
    # Run now needs no time
    quietly { assert_equal "ran", Lyn::Schedule.run_now(Lyn::Schedule.tasks.find { |t| t.name == "own zone" })["status"] }
  end

  def test_the_command_line_lists_it
    write("lyn.json", JSON.generate("sources" => ["ui"], "bootstrap" => "boot.rb"))
    write("ui/pages/index.lynr", INDEX)
    write("boot.rb", "Lyn::Schedule.daily_at(\"late\", \"25:00\") { }\nLyn::Schedule.every_minute(\"good\") { puts \"GOOD\" }\n")
    out, _err, status = run_lynr("schedule:list")
    assert_predicate status, :success?
    assert_match(/^late .* never: "25:00" isn't a time of the day/, out)
    assert_match(/^good .* next \d{4}-/, out)
    out, err, status = run_lynr("schedule:run")
    assert_predicate status, :success?
    assert_includes out, "GOOD\nRan scheduled task(s): good"
    assert_match(/late failed: "25:00"/, err)
  end

  def test_the_lock_is_given_back_before_the_run_shows_as_ended
    app = make_app
    studio(app, "schedules") # (activity is kept from here on)
    Lyn::Studio::ActivityStore.keep_in(File.join(@dir, ".lyn-cache"))
    Lyn::Schedule.every_minute("alone", without_overlapping: true) { nil }
    store = Lyn::Studio::ActivityStore.keeping
    free = nil
    store.define_singleton_method(:run_ended) { |*args| (free = Lyn::Cache.get("lyn:schedule:lock:alone").nil?) && super(*args) }
    kept = Lyn::Studio::ActivityStore.method(:keeping)
    Lyn::Studio::ActivityStore.define_singleton_method(:keeping) { store }
    assert_equal "ran", Lyn::Schedule.run_now(Lyn::Schedule.tasks.first)["status"]
    assert_equal true, free
    # A lock that expired and is another process's by now stays
    Lyn::Schedule.reset!
    Lyn::Schedule.every_minute("alone", without_overlapping: true) { Lyn::Cache.put("lyn:schedule:lock:alone", 1) }
    Lyn::Schedule.run_now(Lyn::Schedule.tasks.first)
    assert_equal 1, Lyn::Cache.get("lyn:schedule:lock:alone")
  ensure
    Lyn::Studio::ActivityStore.define_singleton_method(:keeping, kept) if kept
  end

  def test_request_files_of_servers_that_died
    dir = File.join(@dir, "task-runs")
    Dir.mkdir(dir)
    dead = Process.spawn(RbConfig.ruby, "-e", "") and Process.wait(dead)
    names = { "dead" => "#{dead}-#{'a' * 24}.json", "mine" => "#{Process.pid}-#{'b' * 24}.json", "old" => "#{'c' * 24}.json",
              "fresh" => "#{dead}-#{'d' * 24}.json", "lock" => "#{'e' * 40}.lock" }
    names.each_value { |n| File.write(File.join(dir, n), "{}") && File.utime(Time.now - 7200, Time.now - 7200, File.join(dir, n)) }
    File.utime(Time.now, Time.now, File.join(dir, names["fresh"]))
    Lyn::Studio::TaskRuns.sweep(dir)
    assert_equal names.values_at("mine", "fresh", "lock").sort, Dir.children(dir).sort
  end

  # --- The next run is the first minute in which "is it due" says yes ----------------------------------------------------

  # Around the clock changes of zones that change by half an hour, at midnight, or lost a day
  def test_next_runs_at_clock_changes
    changes = { "Australia/Lord_Howe" => [Time.utc(2026, 4, 4, 15), Time.utc(2026, 10, 3, 15, 30)], "America/Havana" => [Time.utc(2026, 3, 8, 5), Time.utc(2026, 11, 1, 5)],
                "America/Santiago" => [Time.utc(2026, 4, 5, 3), Time.utc(2026, 9, 6, 4)], "Asia/Beirut" => [Time.utc(2026, 3, 28, 22), Time.utc(2026, 10, 24, 21)],
                "Pacific/Apia" => [Time.utc(2011, 12, 30, 10)], "Europe/London" => [Time.utc(2026, 3, 29, 1)] }
    expressions = ["0 0 * * *", "30 0 * * *", "15 2 * * *", "*/30 * * * *", "45 1 * * 0", "0 5 30 12 *", "0 0 * * 6,0", "59 23 * * *", "10 */6 * * *"]
    changes.each do |zone, instants|
      ENV["TZ"] = zone
      instants.each do |instant|
        expressions.each do |expression|
          task = Lyn::Schedule::Task.new(name: "t", expression: expression)
          from = instant.to_i - 2 * 86_400
          expected = (from / 60 + 1..from / 60 + 6 * 1440).lazy.map { |m| m * 60 }.select { |t| Lyn::Schedule.matches?(expression, Time.at(t)) }.first(8)
          assert_equal expected, Lyn::Schedule.next_runs(task, from: Time.at(from), count: expected.length).map(&:to_i), "#{zone} #{expression}"
        end
      end
    end
  end

  # The answer of a task's own process is a file: gone, it is a run that failed, not a 500, and the next one works
  def test_a_task_that_deletes_the_temporary_files
    write("bootstrap.rb", <<~RUBY)
      Lyn::Schedule.cron("wipe", "0 0 * * *") { FileUtils.rm_rf(Dir.children(ENV["TMPDIR"]).map { |name| File.join(ENV["TMPDIR"], name) }) }
      Lyn::Schedule.cron("fine", "0 0 * * *") { 1 }
    RUBY
    app = make_app({}, { "bootstrap" => "bootstrap.rb" })
    ENV["TMPDIR"] = File.join(@dir, "tmp").tap { |dir| Dir.mkdir(dir) }
    ids = studio(app, "schedules")[1]["tasks"].to_h { |task| task.values_at("name", "id") }
    status, answer = studio(app, "schedules/run", { "id" => ids["wipe"] })
    assert_equal [200, false, "failed"], [status, *answer.values_at("ok", "status")]
    assert_equal [200, "ran"], studio(app, "schedules/run", { "id" => ids["fine"] }).then { |code, data| [code, data["status"]] }
  end
end
