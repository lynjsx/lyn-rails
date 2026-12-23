# frozen_string_literal: true

require_relative "support/parity_app"

# The queue when its store fails at a bad moment: a claim or an end that can't be written, a job that can't be read, two
# workers at the same row. A job never runs twice for it, and none is lost.
class QueueStoresTest < Minitest::Test
  include ParityApp

  def quietly(&block) = capture_io(&block)[1]

  def folder = File.join(@dir, "jobs")
  def folder_queue = Lyn::Queue::Manager.new(storage_dir: folder)

  def table_queue
    Lyn::Db.connect(File.join(@dir, "jobs.db")) unless Lyn::Db.connected?
    Lyn::Queue::DatabaseManager.new
  end

  # The database can't be written while the block says so
  def refuse_updates(&away)
    db = Lyn::Db.connection
    real = db.method(:execute)
    db.define_singleton_method(:execute) { |sql, *args| sql.start_with?("UPDATE") && away.call ? raise(Lyn::Db::Error, "disk I/O error") : real.call(sql, *args) }
  end

  def later = Time.now.to_f + 10_000

  def test_a_folder_that_is_away_when_a_job_ends
    queue = folder_queue
    ran = 0
    away = "#{folder}-away"
    queue.define("pay", lease_seconds: 1) { (ran += 1) && File.rename(folder, away) && "paid" }
    id = queue.dispatch("pay")
    err = quietly do
      assert_equal ["completed", "paid"], queue.work_next.values_at("status", "result")
      assert_raises(Errno::ENOENT) { queue.work_next(now: later) }
    end
    assert_match(/The end of pay \(#{id}\) couldn't be stored, trying again: No such file/, err)
    File.rename(away, folder)
    assert_equal "running", folder_queue.progress(id)["status"]
    assert_match(/The end of #{id} is stored now/, quietly { assert_nil queue.work_next(now: later) })
    assert_equal [1, "completed", "paid"], [ran, *folder_queue.progress(id).values_at("status", "result")]
  end

  def test_a_database_that_is_away_when_a_job_ends
    queue = table_queue
    ran = 0
    away = false
    refuse_updates { away }
    queue.define("pay", lease_seconds: 1) { (ran += 1) && (away = true) && "paid" }
    queue.define("fails", max_attempts: 1, lease_seconds: 1) { (ran += 1) && (away = true) && raise("no paper") }
    %w[pay fails].each do |name|
      id = queue.dispatch(name)
      quietly { queue.work_next }
      away = false
      # Even when nothing but this one end can't be written: its lease is over, but it isn't run again here
      queue.define_singleton_method(:save) { |rec, **opts| rec["id"] == id ? raise(Lyn::Db::Error, "too long") : super(rec, **opts) }
      quietly { assert_equal id, queue.work_next(now: later)["id"] }
      queue.singleton_class.remove_method(:save)
      quietly { queue.work_next(now: later) }
      assert_equal name == "pay" ? "completed" : "failed", queue.progress(id)["status"]
    end
    assert_equal 2, ran
  end

  def test_the_worker_writes_the_last_end_when_it_is_stopped
    queue = table_queue
    away = false
    refuse_updates { away }
    queue.define("pay") { (away = true) && "paid" }
    stops = 0
    id = queue.dispatch("pay")
    quietly { queue.work(stop: -> { (stops += 1) > 1 && !(away = false) }, pause: 0) }
    assert_equal "completed", queue.progress(id)["status"]
    id = queue.dispatch("pay")
    stops = 0
    err = quietly { queue.work(stop: -> { (stops += 1) > 1 }, pause: 0) }
    assert_match(/The end of #{id} was never stored \(disk I\/O error\): the job will run again/, err)
  end

  # The file still says "queued": run without a claim, the job ran again and again
  def test_a_claim_that_cant_be_written
    queue = folder_queue
    ran = 0
    queue.define("pay", max_attempts: 1) { ran += 1 }
    id = queue.dispatch("pay")
    before = File.read(File.join(folder, "#{id}.json"))
    queue.define_singleton_method(:persist!) { |_rec| raise Errno::ENOSPC }
    3.times { assert_raises(Errno::ENOSPC) { queue.work_next } }
    assert_equal [0, before], [ran, File.read(File.join(folder, "#{id}.json"))]
    # There is room again: this process takes it, and it wasn't an attempt
    queue.singleton_class.remove_method(:persist!)
    assert_equal ["completed", 1], queue.work_next.values_at("status", "attempts")
    assert_equal 1, ran

    queue = table_queue
    queue.define("pay", max_attempts: 1) { ran += 1 }
    queue.dispatch("pay")
    away = true
    refuse_updates { away }
    3.times { assert_raises(Lyn::Db::Error) { queue.work_next } }
    away = false
    assert_equal ["completed", 1], queue.work_next.values_at("status", "attempts")
    assert_equal 2, ran
  end

  # The first claimed the row, and the second saw it still "queued" before the first had written "running"
  def test_two_workers_at_the_same_row
    first = table_queue
    second = table_queue
    ran = []
    [first, second].each_with_index { |queue, i| queue.define("pay") { ran << i } }
    first.dispatch("pay")
    db = Lyn::Db.connection
    real = db.method(:execute)
    inside = false
    db.define_singleton_method(:execute) do |sql, *args|
      real.call(sql, *args).tap { !inside && sql.start_with?("UPDATE") && (inside = true) && second.work_next }
    end
    assert_equal "completed", first.work_next["status"]
    assert_equal [0], ran

    # ... and the other way round: the row that was read is taken before the claim is written
    inside = false
    first.dispatch("pay")
    db.define_singleton_method(:execute) do |sql, *args|
      !inside && sql.start_with?("UPDATE") && (inside = true) && second.work_next
      real.call(sql, *args)
    end
    assert_nil first.work_next
    assert_equal [0, 1], ran
  end

  # A worker that was slower than its lease: the job is another one's by now
  def test_a_run_that_was_taken_over_changes_nothing
    { "folder" => [folder_queue, folder_queue], "table" => [table_queue, table_queue] }.each do |kind, (slow, other)|
      other.define("pay") { |_payload, job| job.progress(30, "second") && raise(Lyn::RpcError, "the second") }
      slow.define("pay", max_attempts: 2) do |_payload, job|
        other.work_next(now: later)
        assert_equal [false, 30], [job.extend_lease, job.progress(90, "first")["percent"]], kind
        "first"
      end
      id = slow.dispatch("pay")
      err = quietly { slow.work_next }
      assert_match(/pay \(#{id}\) has ended, but it was removed or taken by another worker meanwhile/, err)
      assert_equal ["failed", "the second", nil], other.progress(id).values_at("status", "error", "result"), kind
    end
  end

  def test_progress_that_cant_be_stored_doesnt_stop_the_job_halfway
    queue = table_queue
    away = false
    refuse_updates { away }
    done = []
    queue.define("send") do |_payload, job|
      done << 1
      away = true
      assert_nil job.progress(50)
      away = false
      done << 2
    end
    queue.dispatch("send")
    assert_match(/The progress of send \(job_\h+\) wasn't stored: disk I\/O error/, quietly { queue.work_next })
    assert_equal [1, 2], done
  end

  # --- What can't be read ------------------------------------------------------------------------------------------------

  def test_a_row_that_cant_be_read_keeps_its_text
    Lyn::Queue.use_database if table_queue
    ran = 0
    Lyn::Queue.define("pay") { ran += 1 }
    id = Lyn::Queue.dispatch("pay", { "order" => 7 })
    text = "{\"id\":\"#{id}\",\"payload\":{\"order\":7"
    Lyn::Db.connection.execute("UPDATE _lyn_jobs SET record = ? WHERE id = ?", [text, id])
    app = make_app
    assert_equal text, studio(app, "queue")[1]["jobs"].first["payload"], "seen while it waits"
    2.times do
      quietly { Lyn::Queue.work_all(now: later) }
      failed = studio(app, "queue")[1]["failed"]
      assert_equal [["pay", text, "Its payload can't be read"]], failed.map { |job| job.values_at("name", "payload", "error_message") }
      assert Lyn::Queue.retry(id)
    end
    assert_equal 0, ran
  end

  def test_a_file_that_cant_be_read_is_a_failed_job
    queue = folder_queue
    ran = []
    queue.define("pay") { |payload| ran << payload }
    broken, fine = [1, 2].map { |n| queue.dispatch("pay", { "n" => n }) }
    path = File.join(folder, "#{broken}.json")
    whole = File.read(path)
    File.write(path, whole[0, 40])
    err = quietly { queue.work_all }
    assert_equal [[{ "n" => 2 }], "completed"], [ran, queue.progress(fine)["status"]]
    assert_match(/#{broken}\.json can't be read as a job/, err)
    failed = quietly { assert_equal [[broken, whole[0, 40]]], folder_queue.failed_jobs.map { |job| job.values_at("id", "unreadable") } } && queue.failed_jobs
    assert_equal ["Its payload can't be read"], failed.map { |job| job["error"] }
    assert_equal whole[0, 40], File.read(path), "for whoever repairs it"
    File.write(path, whole)
    queue.work_all
    assert_equal [2, 1], ran.map { |payload| payload["n"] }
  end

  def test_a_job_whose_file_was_removed_isnt_run
    queue = folder_queue
    ran = 0
    queue.define("pay") { ran += 1 }
    gone = queue.dispatch("pay")
    File.delete(File.join(folder, "#{gone}.json"))
    assert_nil queue.work_next
    assert_equal [0, []], [ran, queue.all_jobs]
    # ... also when it is removed while it runs
    queue.define("pay") { File.delete(*Dir.glob("#{folder}/job_*.json")) }
    queue.dispatch("pay")
    assert_match(/was removed or taken/, quietly { queue.work_next })
    assert_empty Dir.glob("#{folder}/job_*.json")
  end

  # --- All failed jobs at once, unique keys, tables that were dropped --------------------------------------------------------

  def test_retry_all_goes_on_after_one_that_cant_go_back
    queue = table_queue
    queue.define("fails", max_attempts: 1) { raise "no" }
    ids = Array.new(3) { queue.dispatch("fails") }
    quietly { queue.work_all }
    refused = ids[0, 1]
    queue.define_singleton_method(:save) { |rec, **opts| refused.include?(rec["id"]) ? raise(Lyn::Db::Error, "row is locked") : super(rec, **opts) }
    assert_match(/#{ids[0]} couldn't be put back: row is locked/, quietly { assert_equal 2, queue.retry_all })
    assert_equal ids[0, 1], queue.failed_jobs.map { |job| job["id"] }
    quietly { assert_raises(Lyn::Db::Error) { queue.retry_all } }
    assert_equal 1, queue.flush_failed
  end

  # Runs the code in processes of their own, all starting at one moment, with the queue in jobs.db; what each printed
  def in_processes(count, code)
    code = "Lyn::Db.connect(ARGV[0], wal: true)\nLyn::Queue.use_database\nsleep([ARGV[1].to_f - Time.now.to_f, 0].max)\n#{code}"
    start = (Time.now.to_f + 1.5).to_s
    library = File.expand_path("../lib/lyn_ruby", __dir__)
    pipes = Array.new(count) { IO.popen([RbConfig.ruby, "-r", library, "-e", code, File.join(@dir, "jobs.db"), start]) }
    pipes.map { |io| io.read.lines(chomp: true).tap { io.close } }
  end

  # Two requests at once (a double click): each looked for the key before the other had stored its job
  def test_one_job_for_a_unique_key_from_several_processes
    table_queue.dispatch("first")
    out = in_processes(3, '20.times { |n| puts Lyn::Queue.dispatch("pay", {}, unique_key: "order-#{n}") }')
    assert_equal [20, 20, 20], out.map(&:length)
    assert_equal [out[0]], out.uniq
    assert_equal 21, table_queue.all_jobs.length
  end

  # Every fourth job ran twice with four workers: between the claim and the new state others could claim the row again
  def test_several_workers_run_each_job_once
    queue = table_queue
    Lyn::Db.connection.transaction { 200.times { |n| queue.dispatch("pay", { "n" => n }) } }
    out = in_processes(4, 'Lyn::Queue.define("pay") { |payload| puts payload["n"] }; Lyn::Queue.work(stop: -> { Lyn::Queue.stats["queued"].zero? }, pause: 0)')
    assert_equal (0...200).to_a, out.flatten.map(&:to_i).sort
    assert_operator out.count(&:any?), :>, 1, "more than one had work"
  end

  def test_the_table_is_made_again_after_all_were_dropped
    queue = table_queue
    queue.define("pay") { "paid" }
    queue.dispatch("pay")
    { "a new job" => -> { queue.dispatch("pay") }, "one with a key" => -> { queue.dispatch("pay", {}, unique_key: "k") },
      "the worker" => -> { queue.work_next }, "the list" => -> { queue.all_jobs } }.each do |what, use|
      Lyn::Db.connection.execute("DROP TABLE _lyn_jobs")
      use.call
      assert_predicate queue, :initialized?, what
    end
  end
end
