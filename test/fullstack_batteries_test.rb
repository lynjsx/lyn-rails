# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "stringio"
require_relative "../lib/lyn_ruby"

class FullstackBatteriesTest < Minitest::Test
  def setup
    Lyn.reset!
  end

  def teardown
    Lyn.reset!
    Lyn::Auth.secret = nil
  end

  def test_env_loader_and_typed_helpers
    Dir.mktmpdir do |dir|
      env_file = File.join(dir, ".env")
      File.write(env_file, <<~ENV)
        # Comment line
        LYN_TEST_STR="hello world"
        export LYN_TEST_INT=42
        LYN_TEST_BOOL=true
      ENV
      loaded = Lyn::Env.load(env_file, overwrite: true)
      assert_equal "hello world", loaded["LYN_TEST_STR"]
      assert_equal "hello world", Lyn::Env.get("LYN_TEST_STR")
      assert_equal 42, Lyn::Env.int("LYN_TEST_INT")
      assert_equal true, Lyn::Env.bool("LYN_TEST_BOOL")
      assert_raises(KeyError) { Lyn::Env.require!("LYN_DEFINITELY_MISSING_KEY_999") }
    ensure
      ENV.delete("LYN_TEST_STR")
      ENV.delete("LYN_TEST_INT")
      ENV.delete("LYN_TEST_BOOL")
    end
  end

  def test_db_sqlite_migrator_query_builder_and_live_model
    Dir.mktmpdir do |dir|
      db_path = File.join(dir, "app.sqlite3")
      connected = false
      Lyn::Db.register do
        connected = true
        Lyn::Db.connect(db_path, wal: true)
      end
      refute connected, "Db.register should be lazy until first query"

      migrator = Lyn::Db::Migrator.new
      ran = migrator.run([
        ["001_tasks", "CREATE TABLE tasks (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT NOT NULL, col TEXT NOT NULL, priority TEXT NOT NULL);"]
      ])
      assert connected, "First query should initialize lazy connection"
      assert_equal ["001_tasks"], ran
      assert_equal [], migrator.run([["001_tasks", "SELECT 1;"]]), "Migrations run only once"

      model_cls = Class.new(Lyn::Db::Model) do
        table_name "tasks"
        live_channel "tasks"
        fillable :title, :col, :priority
      end

      before_cursor = Lyn::Runtime::LiveHub.cursor
      t1 = model_cls.create(title: "Alpha", col: "todo", priority: "high")
      t2 = model_cls.create(title: "Beta", col: "doing", priority: "low")
      assert_equal "Alpha", t1["title"]
      assert_operator Lyn::Runtime::LiveHub.cursor, :>=, before_cursor + 2

      high = Lyn::Db.table("tasks").where("priority", "high").where("col", "IN", ["todo", "doing"]).order_by("id", :desc).get
      assert_equal 1, high.length
      assert_equal 2, Lyn::Db.table("tasks").count
      assert Lyn::Db.table("tasks").where("id", t2["id"]).exists?

      updated = model_cls.update_by_id(t1["id"], col: "done")
      assert_equal "done", updated["col"]

      model_cls.destroy(t2["id"])
      assert_equal 1, Lyn::Db.table("tasks").count
    end
  end

  def test_cache_memory_and_file_stores
    Lyn::Cache.put("k1", { "a" => 1 }, ttl: 60)
    assert_equal({ "a" => 1 }, Lyn::Cache.get("k1"))
    assert_equal 10, Lyn::Cache.remember("k2", ttl: 60) { 10 }
    assert_equal 10, Lyn::Cache.remember("k2", ttl: 60) { 999 }
    assert_equal 3, Lyn::Cache.increment("hits", 3)
    assert_equal 4, Lyn::Cache.increment("hits")
    Lyn::Cache.forget("k1")
    assert_nil Lyn::Cache.get("k1")

    Dir.mktmpdir do |dir|
      fs = Lyn::Cache::FileStore.new(dir)
      fs.put("file_k", [1, 2, 3], ttl: 60)
      assert_equal [1, 2, 3], fs.get("file_k")
      fs.flush
      assert_nil fs.get("file_k")
    end
  end

  def test_durable_queue_live_progress_and_retries
    Dir.mktmpdir do |dir|
      Lyn::Queue.use_directory(dir)
      Lyn::Queue.define("import_job", max_attempts: 2) do |payload, job|
        job.progress(50, "Halfway")
        { count: payload["rows"].length }
      end
      Lyn::Queue.define("flaky_job", max_attempts: 1) do |_payload, _job|
        raise "boom"
      end

      jid = Lyn::Queue.dispatch("import_job", { "rows" => [1, 2, 3] })
      assert_equal "queued", Lyn::Queue.progress(jid)["status"]

      fail_id = Lyn::Queue.dispatch("flaky_job", {})
      ran = Lyn::Queue.work_all
      assert_equal 2, ran.length

      done = Lyn::Queue.progress(jid)
      assert_equal "completed", done["status"]
      assert_equal 100, done["percent"]
      assert_equal({ "count" => 3 }, done["result"], "stored as JSON: what another process reads back too")

      failed = Lyn::Queue.progress(fail_id)
      assert_equal "failed", failed["status"]
      assert_equal 1, Lyn::Queue.failed_jobs.length

      # Reload persisted jobs from disk
      reloaded = Lyn::Queue::Manager.new(storage_dir: dir)
      assert_equal "completed", reloaded.progress(jid)["status"]
    end
  end

  def test_cron_scheduler
    hit = []
    Lyn::Schedule.every_minute("m1") { hit << :m1 }
    Lyn::Schedule.daily_at("d1", "02:30") { hit << :d1 }
    Lyn::Schedule.cron("c5", "*/5 * * * *") { hit << :c5 }

    t = Time.new(2026, 12, 16, 2, 30, 0)
    ran = Lyn::Schedule.run_due!(t)
    assert_equal %w[m1 d1 c5], ran

    t2 = Time.new(2026, 12, 16, 2, 31, 0)
    assert_equal %w[m1], Lyn::Schedule.run_due!(t2)
  end

  def test_storage_local_and_s3_sigv4
    Dir.mktmpdir do |dir|
      disk = Lyn::Storage::LocalDisk.new(root: dir, public_prefix: "/uploads")
      Lyn::Storage.register(:local, disk)
      disk.put("docs/a.txt", "hello ruby")
      assert disk.exists?("docs/a.txt")
      assert_equal "hello ruby", disk.get("docs/a.txt")
      assert_equal ["docs/a.txt"], disk.list("docs")
      assert_equal "/uploads/docs/a.txt", disk.url("docs/a.txt")
      assert_raises(ArgumentError) { disk.get("../etc/passwd") }
      disk.delete("docs/a.txt")
      refute disk.exists?("docs/a.txt")
    end

    s3 = Lyn::Storage::S3Disk.new(
      bucket: "demo-bucket",
      region: "auto",
      endpoint: "https://acct.r2.cloudflarestorage.com/demo-bucket",
      access_key: "AKIAEXAMPLE",
      secret_key: "SECRETEXAMPLE"
    )
    url = s3.signed_url("folder/report.pdf", method: "GET", expires: 600, now: Time.utc(2026, 12, 16, 0, 0, 0))
    assert_includes url, "X-Amz-Algorithm=AWS4-HMAC-SHA256"
    assert_includes url, "X-Amz-Credential=AKIAEXAMPLE%2F20261216%2Fauto%2Fs3%2Faws4_request"
    assert_match(/X-Amz-Signature=[0-9a-f]{64}/, url)
  end

  # The presigned GET of AWS's own documentation (Authenticating Requests: Using Query Parameters), and names that need care
  def test_signed_s3_addresses_are_those_of_the_aws_documentation
    keys = { bucket: "examplebucket", access_key: "AKIAIOSFODNN7EXAMPLE", secret_key: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", region: "us-east-1" }
    s3 = Lyn::Storage::S3Disk.new(**keys, endpoint: "https://examplebucket.s3.amazonaws.com")
    url = s3.signed_url("test.txt", expires: 86_400, now: Time.utc(2013, 5, 24))
    assert url.end_with?("&X-Amz-Signature=aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404"), url

    minio = Lyn::Storage::S3Disk.new(**keys, endpoint: "http://127.0.0.1:9000/examplebucket")
    { "photo (1)*.jpg" => "photo%20%281%29%2A.jpg", "my files/a+b~.txt" => "my%20files/a%2Bb~.txt", "\u00e9?#.png" => "%C3%A9%3F%23.png" }.each do |name, path|
      assert minio.signed_url(name).start_with?("http://127.0.0.1:9000/examplebucket/#{path}?X-Amz-Algorithm="), name
    end
    refute_equal minio.signed_url("a", now: Time.utc(2013, 5, 24))[/\w+\z/],
                 Lyn::Storage::S3Disk.new(**keys, endpoint: "http://127.0.0.1/examplebucket").signed_url("a", now: Time.utc(2013, 5, 24))[/\w+\z/], "the port is signed"
  end

  def test_mail_and_component_email
    arr = Lyn::Mail::ArrayDriver.new
    Lyn::Mail.use(arr)
    Lyn::Mail.default_from = "team@lynjsx.com"
    Lyn::Mail.deliver(to: "ada@example.com", subject: "Hello", text: "World")
    assert_equal 1, arr.sent.length
    assert_equal "team@lynjsx.com", arr.sent.first.from

    io = StringIO.new
    Lyn::Mail::LogDriver.new(io: io).deliver(arr.sent.first)
    assert_includes io.string, "ada@example.com"
  end

  def test_auth_pbkdf2_sessions_csrf_pkce_events_and_service
    Lyn::Auth.secret = "test-super-secret-key"
    h = Lyn::Auth.hash_password("hunter2", iterations: 10_000)
    assert Lyn::Auth.verify_password("hunter2", h)
    refute Lyn::Auth.verify_password("wrong", h)

    tok = Lyn::Auth.encode_session({ "id" => 7, "role" => "admin" }, ttl: 300)
    dec = Lyn::Auth.decode_session(tok)
    assert_equal 7, dec["id"]
    assert_nil Lyn::Auth.decode_session("#{tok}tampered")

    csrf = Lyn::Auth.generate_csrf_token
    assert Lyn::Auth.verify_csrf(csrf, csrf)
    refute Lyn::Auth.verify_csrf(csrf, "bad")

    pkce = Lyn::Auth.pkce_pair
    url = Lyn::Auth.oauth_authorize_url(
      endpoint: "https://accounts.google.com/o/oauth2/v2/auth",
      client_id: "cid",
      redirect_uri: "https://app.test/cb",
      code_challenge: pkce[:challenge]
    )
    assert_includes url, "code_challenge_method=S256"

    seen = []
    Lyn::Events.on("order.paid") { |p| seen << p[:id] }
    Lyn::Events.once("order.paid") { |p| seen << "once:#{p[:id]}" }
    Lyn::Events.emit("order.paid", { id: 1 })
    Lyn::Events.emit("order.paid", { id: 2 })
    assert_equal [1, "once:1", 2], seen

    sig = Lyn::Service.sign('{"fn":"ping"}', "svc-secret")
    assert Lyn::Service.verify_signature('{"fn":"ping"}', sig, "svc-secret")
    refute Lyn::Service.verify_signature('{"fn":"ping"}', "deadbeef", "svc-secret")
  end
end
