# frozen_string_literal: true

require_relative "support/parity_app"

# A driver's message can repeat the address it was given, password included, and the password may be one that no URL
# parser reads. Every message that Studio shows is masked in one place (Lyn::Studio::Mask).
class StudioMessagesTest < Minitest::Test
  include ParityApp

  SECRET = "S3cr/et@1"
  SAYS = "can't reach redis://app:#{SECRET}@10.0.0.9:6379/0 (password=#{SECRET})"
  SHOWN = "can't reach redis://••••••••@10.0.0.9:6379/0 (password=••••••••)"

  # A store whose every call fails with that message
  def down(*methods, of: Object)
    Class.new(of) do
      methods.each { |m| define_method(m) { |*, **| raise SAYS } }
    end.new
  end

  def clean(answer, action)
    refute_match(/S3cr|et@1/, JSON.generate(answer), action)
    answer
  end

  def test_the_cache
    app = make_app
    Lyn::Cache.use(down(:entries, :get, :put, :forget, :flush))
    status, data = studio(app, "cache")
    assert_equal [200, SHOWN, [], "custom"], [status, *data.values_at("error", "entries", "store")]
    [["cache/forget", { "key" => "a" }], ["cache/flush", {}]].each { |action, body| assert_equal [500, { "error" => SHOWN }], studio(app, action, body), action }
  end

  def test_jobs
    app = make_app
    Lyn::Queue.define("fails", max_attempts: 1) { |_p| raise SAYS }
    Lyn::Queue.define("says", max_attempts: 2) { |_p, job| job.progress(10, SAYS) and raise SAYS }
    Lyn::Queue.dispatch("fails", { "n" => 1 })
    Lyn::Queue.dispatch("says", {})
    assert_equal 200, studio(app, "queue/work", {})[0]
    data = clean(studio(app, "queue")[1], "queue")
    assert_equal SHOWN, data["failed"][0]["error_message"]
    assert_equal SHOWN, data["jobs"].find { |j| j["name"] == "says" }["lastError"]
    assert_includes data["progress"].map { |p| p["error"] }, SHOWN
  end

  # `connected` speaks for the jobs' own store: the app's database may be there, and theirs not
  def test_the_jobs_own_store
    app = make_app
    Lyn::Db.connect(File.join(@dir, "main.sqlite3"))
    Lyn::Queue.use_database(connection: "jobs")
    data = studio(app, "queue")[1]
    assert_equal [false, false, nil], data.values_at("connected", "initialized", "stats")
    Lyn::Db.connect(File.join(@dir, "jobs.sqlite3"), name: "jobs")
    data = studio(app, "queue")[1]
    assert_equal [true, false, 0], [*data.values_at("connected", "initialized"), data["stats"]["pending"]]
    assert_empty Lyn::Db.connection("jobs").tables, "looking makes no table"
    Lyn::Db.reset!
    Lyn::Queue.use_directory(File.join(@dir, "jobs"))
    assert_equal [true, nil], [studio(app, "queue")[1]["connected"], studio(app, "queue")[1]["error"]], "a folder needs no database"
    Lyn::Queue.instance_variable_set(:@manager, down(:all_jobs, :stats, :retry_all, :flush_failed, :work_next, of: Lyn::Queue::Manager))
    [["queue", nil], ["queue/work", {}], ["queue/retry", { "all" => true }], ["queue/forget", { "all" => true }]].each do |action, body|
      assert_equal [500, SHOWN], studio(app, action, body).then { |status, answer| [status, answer["error"]] }, action
    end
  end

  def test_the_database
    app = make_app
    Lyn::Db.connect(File.join(@dir, "main.sqlite3"))
    Lyn::Db.connection.execute("CREATE TABLE t (a TEXT)")
    [["db/query", { "sql" => "SELECT * FROM t WHERE 'postgres://app:#{SECRET}@db/x' = nowhere" }],
     ["db/query", { "sql" => "INSERT INTO t VALUES (nowhere('password=#{SECRET}'))", "allowWrite" => true }]].each do |action, body|
      status, answer = studio(app, action, body)
      assert_equal 422, status
      clean(answer, action)
    end
    Lyn::Db.connection.singleton_class.send(:define_method, :column_details) { |*| raise SAYS }
    assert_equal [{ "name" => "t", "rows" => nil, "columns" => [], "error" => SHOWN }], studio(app, "db/tables")[1]["tables"]
    Lyn::Db.connection.singleton_class.send(:define_method, :tables) { |*| raise SAYS }
    assert_equal [500, { "error" => SHOWN }], studio(app, "db/tables")
  end

  # The values of settings that are called secret, wherever they appear
  def test_the_values_of_settings
    app = make_app
    write(".env", "MAIL_PASSWORD=correct-horse\nSHORT_KEY=abc\nPLAIN=visible-value\nODD_SECRET=\"with space/and@\"\n")
    Lyn::Env.load(File.join(@dir, ".env"))
    ENV["OTHER_TOKEN"] = "from-the-process"
    mask = Lyn::Studio::Mask
    assert_equal "•••••••• abc visible-value •••••••• •••••••• ••••••••", mask.message("correct-horse abc visible-value with space/and@ with%20space%2Fand%40 from-the-process")
    Lyn::Cache.use(Class.new { def entries(*) = raise("no: correct-horse") }.new)
    assert_equal "no: ••••••••", studio(app, "cache")[1]["error"]
    # Long ones are cut before anything is looked for in them, and never in the middle of a character
    long = mask.message("é" * 5_000_000)
    assert_equal ["é" * 1000 + "…"], [long]
    assert_equal "\uFFFD x", mask.message("\xFF x".b)
    assert_equal "", mask.message(nil)
    ["a@b.example", "see https://x.example/a?b=c", "user@host:80", "password is wrong"].each { |text| assert_equal text, mask.message(text) }
    { "Password = 'a b' x" => "Password = •••••••• x", "pwd=\"a;b" => "pwd=••••••••", "PASSWD=a;b" => "PASSWD=••••••••;b" }.each { |from, to| assert_equal to, mask.message(from) }
  end
end
