# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "socket"
require "openssl"
require "base64"
require_relative "../lib/lyn_ruby"

class BatteriesCoverageTest < Minitest::Test
  def setup
    Lyn.reset!
  end

  def teardown
    Lyn.reset!
  end

  # Helper: starts a tiny local TCP server on an ephemeral port and tears it down cleanly.
  def with_tcp_server(handler)
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    thread = Thread.new do
      loop do
        client = server.accept
        begin
          handler.call(client)
        ensure
          client.close rescue nil
        end
      end
    rescue IOError, Errno::EBADF
      nil
    end
    yield port
  ensure
    server&.close rescue nil
    thread&.join(2)
  end

  def read_resp_cmd(sock)
    line = sock.gets("\r\n")
    return nil unless line && line.start_with?("*")
    n = line[1..].to_i
    Array.new(n) do
      len_line = sock.gets("\r\n")
      len = len_line[1..].to_i
      data = sock.read(len)
      sock.read(2)
      data
    end
  end

  def test_cache_memory_file_and_redis_store
    # MemoryStore expiration & flush
    mem = Lyn::Cache::MemoryStore.new
    mem.put("exp", "v", ttl: -1)
    assert_nil mem.get("exp")
    mem.put("k", 1)
    assert mem.flush
    assert_nil mem.get("k")

    # FileStore expiration, corrupt JSON, remember, increment, forget, Cache.use
    Dir.mktmpdir do |dir|
      fs = Lyn::Cache::FileStore.new(dir)
      Lyn::Cache.use(fs)
      fs.put("expired", "old", ttl: -1)
      assert_nil fs.get("expired")

      # Corrupt file triggers rescue -> nil
      corrupt_path = fs.send(:file_for, "corrupt")
      File.write(corrupt_path, "{broken json")
      assert_nil fs.get("corrupt")

      assert_equal "computed", fs.remember("rem", ttl: 60) { "computed" }
      assert_equal "computed", fs.remember("rem", ttl: 60) { "ignored" }
      assert_equal 5, fs.increment("cnt", 5, ttl: 60)
      assert_equal 8, fs.increment("cnt", 3)
      assert fs.forget("cnt")
      assert_nil fs.get("cnt")
      assert fs.flush
    end

    # RedisStore against a local in-process RESP2 TCP server
    kv = {}
    redis_handler = lambda do |sock|
      while (cmd = read_resp_cmd(sock))
        op = cmd[0].upcase
        case op
        when "AUTH"
          sock.write("+OK\r\n")
        when "SET"
          kv[cmd[1]] = cmd[2]
          sock.write("+OK\r\n")
        when "SETEX"
          kv[cmd[1]] = cmd[3]
          sock.write("+OK\r\n")
        when "GET"
          if kv.key?(cmd[1])
            val = kv[cmd[1]]
            sock.write("$#{val.bytesize}\r\n#{val}\r\n")
          else
            sock.write("$-1\r\n")
          end
        when "INCRBY"
          kv[cmd[1]] = (kv[cmd[1]].to_i + cmd[2].to_i).to_s
          sock.write(":#{kv[cmd[1]]}\r\n")
        when "EXPIRE"
          sock.write(":1\r\n")
        when "DEL"
          kv.delete(cmd[1])
          sock.write(":1\r\n")
        when "MGET"
          sock.write("*2\r\n$1\r\na\r\n$-1\r\n")
        when "NULLARR"
          sock.write("*-1\r\n")
        when "FAIL"
          sock.write("-ERR boom\r\n")
        when "WEIRD"
          sock.write("?mystery\r\n")
        when "DROP"
          break
        end
      end
    end
    with_tcp_server(redis_handler) do |port|
      rs = Lyn::Cache::RedisStore.new(host: "127.0.0.1", port: port, password: "pw", prefix: "t:")
      assert_equal({ "a" => 1 }, rs.put("obj", { "a" => 1 }))
      assert_equal({ "a" => 1 }, rs.get("obj"))
      assert_equal "ttlval", rs.put("exp", "ttlval", ttl: 30)
      assert_equal "ttlval", rs.get("exp")
      assert_nil rs.get("missing")

      # Non-JSON raw value hits rescue JSON::ParserError
      kv["t:raw"] = "not-json-text"
      assert_equal "not-json-text", rs.get("raw")

      # remember (miss then hit)
      assert_equal "calc", rs.remember("r1", ttl: 10) { "calc" }
      assert_equal "calc", rs.remember("r1", ttl: 10) { "other" }

      # increment with ttl & forget
      assert_equal 3, rs.increment("n", 3, ttl: 20)
      assert_equal 5, rs.increment("n", 2)
      assert rs.forget("n")

      # Array, nil array, error, unknown prefix, and EOF responses
      assert_equal ["a", nil], rs.command("MGET", "a", "b")
      assert_nil rs.command("NULLARR")
      assert_raises(RuntimeError) { rs.command("FAIL") }
      assert_equal "mystery", rs.command("WEIRD")
      assert_match(/closed before the answer/, assert_raises(RuntimeError) { rs.command("DROP") }.message)
    end
  end

  def test_db_native_adapters_query_branches_and_models
    # Unregistered connection raises Db::Error
    assert_raises(Lyn::Db::Error) { Lyn::Db.connection(:unknown_db) }

    # SQLite CLI query edge cases: select, IN [], comparison operator, offset, transaction, quote_val, Model.all/where
    Dir.mktmpdir do |dir|
      Lyn::Db.connect(File.join(dir, "cov.sqlite3"))
      conn = Lyn::Db.connection
      conn.execute("CREATE TABLE items (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT, score INTEGER, active INTEGER, note TEXT)")
      conn.transaction do |c|
        c.table("items").insert("name" => "a", "score" => 10, "active" => true, "note" => nil)
        c.table("items").insert("name" => "b", "score" => 25, "active" => false, "note" => "hi")
        c.table("items").insert("name" => "c", "score" => 40, "active" => true, "note" => "yo")
      end

      rows = Lyn::Db.table("items").select(:name, :score).where("score", ">", 10).order_by("score", :asc).limit(1).offset(1).get
      assert_equal [{ "name" => "c", "score" => 40 }], rows
      assert_equal [], Lyn::Db.table("items").where("id", "IN", []).get

      # Model.all and Model.where
      item_model = Class.new(Lyn::Db::Model) do
        table_name "items"
      end
      assert_equal 3, item_model.all.size
      assert_equal 2, item_model.where("active", 1).get.size

      # table_exists? & columns rescues on Connection and Db module
      orig_q = conn.method(:query)
      conn.define_singleton_method(:query) { |*_a| raise RuntimeError, "sql fail" }
      refute conn.table_exists?("items")
      assert_equal [], conn.columns("items")
      conn.define_singleton_method(:query, orig_q)

      orig_c = Lyn::Db.method(:connection)
      Lyn::Db.define_singleton_method(:connection) { |*_a| raise RuntimeError, "conn fail" }
      begin
        refute Lyn::Db.table_exists?("items")
        assert_equal [], Lyn::Db.columns("items")
      ensure
        Lyn::Db.define_singleton_method(:connection, orig_c)
      end
    end

    # Native adapter with execute-only (no exec_query) + transaction + insert on :native driver
    exec_calls = []
    exec_only_native = Object.new
    exec_only_native.define_singleton_method(:execute) do |sql, params = nil|
      exec_calls << [sql, params]
      [{ "id" => 1 }]
    end
    exec_only_native.define_singleton_method(:transaction) { |&blk| blk.call }
    Lyn::Db.connect(name: :exec_native, native: exec_only_native)
    nc = Lyn::Db.connection(:exec_native)
    assert nc.transaction { nc.execute("SELECT 1") }
    assert_equal [{ "id" => 1 }], nc.query("SELECT * FROM t WHERE id = ?", [1])
    assert_equal true, nc.table("t").insert("name" => "x")
    assert_operator exec_calls.size, :>=, 3

    # Unsupported native adapter raises Db::Error
    bad_native = Object.new
    Lyn::Db.connect(name: :bad_native, native: bad_native)
    assert_raises(Lyn::Db::Error) { Lyn::Db.connection(:bad_native).execute("SELECT 1") }
  end

  def test_mail_smtp_driver_clear_and_deliver_component
    # ArrayDriver#clear!
    arr = Lyn::Mail::ArrayDriver.new
    Lyn::Mail.use(arr)
    Lyn::Mail.deliver(to: "a@example.com", subject: "Hi", text: "Hello", headers: { "X-Tag" => "welcome" })
    assert_equal 1, arr.sent.size
    arr.clear!
    assert_empty arr.sent

    # deliver_component with real Lyn::Project
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "ui/pages"))
      File.write(File.join(dir, "lyn.json"), JSON.generate("sources" => ["ui"], "pages" => "ui/pages"))
      File.write(File.join(dir, "ui/welcome_email.lynr"), "def WelcomeEmail(name: 'World')\n  <h1>Hello {name}</h1>\nend\n")
      proj = Lyn::Project.from_config(dir)
      msg = Lyn::Mail.deliver_component(project: proj, component: "WelcomeEmail", props: { name: "Ada" }, to: "ada@example.com", subject: "Welcome")
      assert_includes msg.html, "<h1>Hello Ada</h1>"
      assert_equal 1, arr.sent.size
    end

    # SmtpDriver against local in-process mock SMTP server (happy path with multi-line 250-)
    received_data = +""
    smtp_handler = lambda do |sock|
      sock.write("220 localhost ESMTP ready\r\n")
      while (line = sock.gets)
        case line
        when /\AEHLO/i
          sock.write("250-localhost\r\n250 OK\r\n")
        when /\AMAIL FROM/i, /\ARCPT TO/i
          sock.write("250 OK\r\n")
        when /\ADATA/i
          sock.write("354 Start mail input\r\n")
          while (dline = sock.gets)
            break if dline == ".\r\n"
            received_data << dline
          end
          sock.write("250 Queued\r\n")
        when /\AQUIT/i
          sock.write("221 Bye\r\n")
          break
        end
      end
    end
    with_tcp_server(smtp_handler) do |port|
      smtp = Lyn::Mail::SmtpDriver.new(host: "127.0.0.1", port: port, domain: "test.local")
      Lyn::Mail.use(smtp)
      Lyn::Mail.deliver(
        to: ["Alice <alice@example.com>", "bob@example.com"],
        from: "Sender <noreply@example.com>",
        subject: "SMTP Test",
        html: "<p>Hello SMTP</p>",
        headers: { "X-Custom" => "1" }
      )
      assert_includes received_data, "X-Custom: 1"
      assert_includes received_data, "<p>Hello SMTP</p>"
    end

    # SmtpDriver error code & premature close
    with_tcp_server(->(sock) { sock.write("550 Denied\r\n") }) do |port|
      smtp = Lyn::Mail::SmtpDriver.new(host: "127.0.0.1", port: port)
      assert_raises(RuntimeError) { smtp.deliver(Lyn::Mail::Message.new(to: "a@b.c", from: "x@y.z", subject: "s", text: "t")) }
    end

    with_tcp_server(->(sock) { sock.close }) do |port|
      smtp = Lyn::Mail::SmtpDriver.new(host: "127.0.0.1", port: port)
      assert_raises(RuntimeError) { smtp.deliver(Lyn::Mail::Message.new(to: "a@b.c", from: "x@y.z", subject: "s", text: "t")) }
    end
  end

  def test_storage_s3_disk_and_missing_disk_error
    assert_raises(KeyError) { Lyn::Storage.disk(:not_registered) }

    objects = {}
    s3_handler = lambda do |sock|
      req_line = sock.gets("\r\n")
      next unless req_line
      method, target, _ = req_line.split(" ", 3)
      path = target.split("?", 2).first
      len = 0
      while (hdr = sock.gets("\r\n"))
        break if hdr == "\r\n"
        len = hdr.split(":", 2)[1].to_i if hdr.downcase.start_with?("content-length:")
      end
      body = len > 0 ? sock.read(len) : ""

      if path.include?("fail_put")
        sock.write("HTTP/1.1 500 Error\r\nContent-Length: 4\r\nConnection: close\r\n\r\nboom")
      elsif path.include?("fail_get")
        sock.write("HTTP/1.1 500 Error\r\nContent-Length: 4\r\nConnection: close\r\n\r\nboom")
      elsif method == "PUT"
        objects[path] = body
        sock.write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
      elsif method == "GET"
        if objects.key?(path)
          val = objects[path]
          sock.write("HTTP/1.1 200 OK\r\nContent-Length: #{val.bytesize}\r\nConnection: close\r\n\r\n#{val}")
        else
          sock.write("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        end
      elsif method == "DELETE"
        objects.delete(path)
        sock.write("HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
      end
    end
    with_tcp_server(s3_handler) do |port|
      s3 = Lyn::Storage::S3Disk.new(
        bucket: "demo",
        access_key: "AKIA",
        secret_key: "SECRET",
        region: "us-east-1",
        endpoint: "http://127.0.0.1:#{port}/demo"
      )
      assert_equal "docs/hello.txt", s3.put("docs/hello.txt", "world", content_type: "text/plain")
      assert_equal "world", s3.get("docs/hello.txt")
      assert_nil s3.get("docs/missing.txt")
      assert s3.delete("docs/hello.txt")
      assert_nil s3.get("docs/hello.txt")

      assert_raises(RuntimeError) { s3.put("fail_put", "x") }
      assert_raises(RuntimeError) { s3.get("fail_get") }
    end
  end

  def test_auth_gates_current_user_impersonation_and_fallbacks
    refute Lyn::Auth.check?
    refute Lyn::Auth.gate?("publish")
    Lyn::Auth.define_gate("publish") { |u| u && u["role"] == "editor" }
    assert Lyn::Auth.gate?("publish")

    Lyn::Auth.current_user = { "id" => 1, "role" => "editor" }
    assert Lyn::Auth.check?
    assert Lyn::Auth.allowed?(Lyn::Auth.current_user, "publish")
    Lyn::Auth.current_user = nil
    refute Lyn::Auth.check?

    # impersonatable_accounts: empty fallback, users_provider, and rescue StandardError
    assert_equal [], Lyn::Auth.impersonatable_accounts
    Lyn::Auth.configure(users_provider: ->(_l) { [{ id: 1, email: "a@b.c", password: "secret", password_hash: "h" }] })
    accs = Lyn::Auth.impersonatable_accounts
    assert_equal 1, accs.size
    refute accs.first.key?("password")
    refute accs.first.key?("password_hash")

    Lyn::Auth.configure(users_provider: ->(_l) { raise RuntimeError, "provider down" })
    assert_equal [], Lyn::Auth.impersonatable_accounts

    # verify_password rescue StandardError (iterations = 0 raises OpenSSL::KDF::KDFError)
    refute Lyn::Auth.verify_password("pw", "pbkdf2$0$salt$abcd")

    # decode_session rescue StandardError (valid HMAC over non-JSON payload)
    b64 = Base64.urlsafe_encode64("{invalid json", padding: false)
    sig = OpenSSL::HMAC.hexdigest("SHA256", Lyn::Auth.secret, b64)
    assert_nil Lyn::Auth.decode_session("#{b64}.#{sig}")

    # secure_compare fallback loop when OpenSSL.fixed_length_secure_compare raises NoMethodError
    orig_flsc = OpenSSL.method(:fixed_length_secure_compare)
    OpenSSL.define_singleton_method(:fixed_length_secure_compare) { |_, _| raise NoMethodError }
    begin
      assert Lyn::Auth.secure_compare("abc", "abc")
      refute Lyn::Auth.secure_compare("abc", "abd")
    ensure
      OpenSSL.define_singleton_method(:fixed_length_secure_compare, orig_flsc)
    end
  end

  def test_service_mesh_rpc_signing_and_errors
    assert_raises(Lyn::Service::Error) { Lyn::Service.call("missing_svc", "fn", []) }

    seen_sig = nil
    svc_handler = lambda do |sock|
      req_line = sock.gets("\r\n")
      next unless req_line
      hdrs = {}
      while (hdr = sock.gets("\r\n"))
        break if hdr == "\r\n"
        k, v = hdr.split(":", 2)
        hdrs[k.strip.downcase] = v.strip if k && v
      end
      body = sock.read(hdrs["content-length"].to_i)
      seen_sig = hdrs["x-lyn-service-sig"]
      req_json = JSON.parse(body)
      if req_json["fn"] == "add"
        resp = JSON.generate({ "ok" => true, "result" => req_json["args"].sum })
        sock.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{resp.bytesize}\r\nConnection: close\r\n\r\n#{resp}")
      else
        resp = JSON.generate({ "ok" => false, "error" => "forbidden rpc" })
        sock.write("HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\nContent-Length: #{resp.bytesize}\r\nConnection: close\r\n\r\n#{resp}")
      end
    end
    with_tcp_server(svc_handler) do |port|
      Lyn::Service.register("billing", "http://127.0.0.1:#{port}", secret: "s3cr3t")
      assert_equal 7, Lyn::Service.call("billing", "add", [3, 4])
      assert seen_sig && seen_sig.start_with?("t=")

      err = assert_raises(Lyn::Service::Error) { Lyn::Service.call("billing", "fail_fn", []) }
      assert_includes err.message, "forbidden rpc"
    end
  end

  def test_queue_retries_unregistered_stats_and_schedule_weekly_ranges
    # Queue: unregistered handler, retry backoff (attempts < max_attempts), stats, corrupt persisted JSON
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "job_corrupt.json"), "{not json")
      Lyn::Queue.use_directory(dir)

      # Unregistered job -> fail_job (attempts=1 < max_attempts=3 -> queued for retry!)
      jid = Lyn::Queue.dispatch("no_such_handler", { "a" => 1 }, max_attempts: 2)
      rec1 = Lyn::Queue.work_next
      assert_equal "queued", rec1["status"]
      assert_includes rec1["message"], "Retry 1/2"

      st = Lyn::Queue.stats
      assert_equal 1, st["queued"]

      # Run again at future timestamp -> reaches max_attempts -> failed
      rec2 = Lyn::Queue.work_next(now: Time.now.to_f + 100)
      assert_equal "failed", rec2["status"]
      assert_equal 1, Lyn::Queue.failed_jobs.size
    end

    # Schedule: weekly helper & range field matching (10-20)
    ran = []
    Lyn::Schedule.weekly("mon_report", day: 1, hhmm: "09:15") { ran << :weekly }
    Lyn::Schedule.cron("biz_hours", "0 9-17 * * *") { ran << :biz }

    # Monday 2026-01-05 09:15 (wday == 1)
    mon_915 = Time.new(2026, 1, 5, 9, 15, 0)
    assert_equal ["mon_report"], Lyn::Schedule.run_due!(mon_915)
    assert_equal [:weekly], ran

    # 12:00 matches 9-17 range; 20:00 does not
    assert Lyn::Schedule.matches?("0 9-17 * * *", Time.new(2026, 1, 5, 12, 0, 0))
    refute Lyn::Schedule.matches?("0 9-17 * * *", Time.new(2026, 1, 5, 20, 0, 0))
  end
end
