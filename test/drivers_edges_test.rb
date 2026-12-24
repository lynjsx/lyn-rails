# frozen_string_literal: true

require_relative "support/parity_app"
require_relative "../lib/lyn/split"
require "openssl"

# The mail, database and process drivers where something is not as usual: TLS, a certificate nobody signed, no SQLite
# library, a database that can't be opened, a forked process, a service that won't end
class DriversEdgesTest < Minitest::Test
  include ParityApp

  # --- Mail over TLS --------------------------------------------------------------------------------------------------

  # A mail server with a certificate of its own. seen: what it was told after TLS (and before, in clear)
  def smtp_server(mode, starttls: true, hangs_up: false)
    key = OpenSSL::PKey::EC.generate("prime256v1")
    cert = OpenSSL::X509::Certificate.new
    cert.serial = 1
    cert.version = 2
    cert.subject = cert.issuer = OpenSSL::X509::Name.parse("/CN=localhost")
    cert.public_key = key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 600
    cert.sign(key, "SHA256")
    ctx = OpenSSL::SSL::SSLContext.new
    ctx.cert = cert
    ctx.key = key
    server = TCPServer.new("127.0.0.1", 0)
    seen = { clear: [], secret: [] }
    secure = lambda do |sock|
      OpenSSL::SSL::SSLSocket.new(sock, ctx).tap { |ssl| ssl.sync_close = true }.accept
    end
    thread = Thread.new do
      sock = server.accept
      place = :clear
      (sock = secure.(sock)) && (place = :secret) if mode == :ssl
      sock.write("220 here\r\n")
      while (line = sock.gets)
        seen[place] << line.chomp
        case line
        when /\AEHLO/ then sock.write("250-here\r\n#{"250-STARTTLS\r\n" if starttls && place == :clear}250 AUTH PLAIN\r\n")
        when /\ASTARTTLS/ then sock.write("220 go\r\n") && (sock = secure.(sock)) && (place = :secret)
        when /\AAUTH/ then sock.write("235 ok\r\n")
        when /\ADATA/
          sock.write("354 go\r\n")
          seen[place] << line.chomp while (line = sock.gets) && line != ".\r\n"
          sock.write("250 ok\r\n")
        when /\AQUIT/ then hangs_up ? break : sock.write("221 bye\r\n")
        else sock.write("250 ok\r\n")
        end
      end
    rescue SystemCallError, OpenSSL::SSL::SSLError, IOError
      nil
    ensure
      sock&.close rescue nil
    end
    yield server.addr[1], seen
  ensure
    thread&.kill
    server&.close
  end

  def driver(port, **options)
    Lyn::Mail::SmtpDriver.new(host: "127.0.0.1", port: port, username: "me", password: "pässword", **options)
  end

  def letter = Lyn::Mail::Message.new(to: ["zoë@example.com"], from: "me@example.com", subject: "Hi", html: "<p>Hi</p>", text: "Hi", headers: {})

  def test_mail_with_tls_from_the_start_and_with_starttls
    %i[ssl starttls].each do |mode|
      smtp_server(mode) do |port, seen|
        assert driver(port, tls: mode, verify: false).deliver(letter), mode
        token = ["\0me\0pässword"].pack("m0")
        assert_includes seen[:secret], "AUTH PLAIN #{token}", mode
        assert(seen[:secret].any? { |l| l.include?("Hi") })
        assert_empty seen[:clear].grep(/AUTH|MAIL|RCPT/), "nothing of it in clear"
      end
    end
  end

  # Some servers hang up without a goodbye. The mail was taken: as an error, the queue would send it again
  def test_a_mail_server_that_hangs_up_after_it_took_the_mail
    [:ssl, nil].each do |mode|
      smtp_server(mode, hangs_up: true) do |port, seen|
        assert driver(port, tls: mode, verify: false, **(mode ? {} : { username: nil })).deliver(letter)
        assert_equal "QUIT", seen.values.flatten.last
      end
    end
  end

  def test_a_password_is_not_sent_to_whoever_answers
    # A certificate nobody trusts, with the checks on (the default)
    %i[ssl starttls].each do |mode|
      smtp_server(mode) do |port, seen|
        assert_raises(OpenSSL::SSL::SSLError, mode) { driver(port, tls: mode).deliver(letter) }
        assert_empty seen[:secret], mode
      end
    end
    # Someone in between who takes STARTTLS out of the greeting
    smtp_server(:starttls, starttls: false) do |port, seen|
      error = assert_raises(Lyn::Error) { driver(port, tls: :starttls, verify: false).deliver(letter) }
      assert_includes error.message, "does not offer STARTTLS"
      assert_empty seen.values.flatten.grep(/AUTH/)
    end
    assert_includes assert_raises(Lyn::Error) { driver(1).deliver(letter) }.message, "SMTP AUTH needs tls"
  end

  # A server that takes the connection and then says nothing: with TLS as without, the wait has an end
  def test_a_mail_server_that_does_not_answer
    server = TCPServer.new("127.0.0.1", 0)
    [{ tls: :ssl }, { username: nil }].each do |options|
      took = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      error = assert_raises(Lyn::Mail::SmtpDriver::SmtpError) { driver(server.addr[1], timeout: 0.3, **options).deliver(letter) }
      assert_equal "SMTP timeout", error.message
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - took, :<, 3
    end
  ensure
    server&.close
  end

  def test_a_mail_api_over_http
    server = TCPServer.new("127.0.0.1", 0)
    seen = []
    thread = Thread.new do
      ["200 OK", "422 No"].each do |status|
        sock = server.accept
        head = +""
        head << sock.gets until head.end_with?("\r\n\r\n")
        seen << [head, sock.read(head[/content-length: (\d+)/i, 1].to_i)]
        sock.write("HTTP/1.1 #{status}\r\ncontent-length: 7\r\nconnection: close\r\n\r\nno such")
        sock.close
      end
    end
    api = Lyn::Mail::HttpApiDriver.new(provider: :resend, api_key: "key1", endpoint: "http://127.0.0.1:#{server.addr[1]}/emails")
    assert api.deliver(letter)
    assert_match(%r{\APOST /emails HTTP/1\.1\r\n}, seen[0][0])
    assert_match(/^authorization: Bearer key1\r$/i, seen[0][0])
    assert_equal [["zoë@example.com"], "Hi"], JSON.parse(seen[0][1]).values_at("to", "subject")
    error = assert_raises(Lyn::Mail::DeliveryError) { api.deliver(letter) }
    assert_equal "resend refused the message (HTTP 422): no such", error.message
  ensure
    thread&.kill
    server&.close
  end

  # --- SQLite ---------------------------------------------------------------------------------------------------------

  # Each in a process of its own: the library is looked for once
  def ruby(code, env = {})
    out, status = Open3.capture2e(env, RbConfig.ruby, "-I#{File.expand_path('../lib', __dir__)}", "-e", "require 'lyn_ruby'\n#{code}", chdir: @dir)
    assert status.success?, out
    out
  end

  def test_a_named_library_that_is_not_there
    out = ruby('Lyn::Db.connect("a.sqlite").then { |db| db.execute("CREATE TABLE t (a)"); p db.query("SELECT COUNT(*) AS n FROM t") }', "LYN_SQLITE_LIB" => "/nowhere/libsqlite3.so")
    assert_equal "[{\"n\" => 0}]\n", out.gsub('"=>', '" => ').lines.last, "the usual names are tried after it"
  end

  def test_no_sqlite_library_at_all_uses_the_program
    out = ruby(<<~RUBY)
      require "fiddle"
      module Fiddle; def self.dlopen(*) = raise(Fiddle::DLError, "none"); end
      db = Lyn::Db.connect("a.sqlite", wal: true)
      db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, a, b)")
      db.execute("INSERT INTO t (a, b) VALUES (?, ?)", [true, false])
      puts JSON.generate([db.query("SELECT * FROM t"), db.query("PRAGMA journal_mode")])
      begin
        db.transaction { db.query("SELECT 1") }
      rescue Lyn::Db::Error => e
        puts e.message
      end
    RUBY
    assert_equal [[{ "id" => 1, "a" => 1, "b" => 0 }], [{ "journal_mode" => "wal" }]], JSON.parse(out.lines[-2])
    assert_includes out.lines.last, "Reads inside Db.transaction are not supported by the sqlite3 CLI driver"
  end

  def test_a_database_that_cannot_be_opened
    Dir.mkdir(File.join(@dir, "folder.sqlite"))
    error = assert_raises(Lyn::Db::Error) { Lyn::Db.connect(File.join(@dir, "folder.sqlite")).query("SELECT 1") }
    assert_match(/SQLite could not open .*folder\.sqlite: unable to open database file/, error.message)
    write("text.sqlite", "this is not a database, it is a text of more than a hundred bytes" * 5)
    error = assert_raises(Lyn::Db::Error) { Lyn::Db.connect(File.join(@dir, "text.sqlite")).query("SELECT * FROM t") }
    assert_match(/not a database/, error.message)
    # In Studio: a message, not a page that stays empty
    status, body = studio(make_app, "db/query", { sql: "SELECT 1 FROM sqlite_master" })
    assert_equal 422, status
    assert_match(/not a database/, body["error"])
  end

  # Several processes that start at once: SQLite doesn't wait for the lock that the switch to WAL needs
  def test_the_switch_to_wal_waits_for_another_process
    %i[sqlite sqlite_cli].each do |driver|
      file = File.join(@dir, "#{driver}.sqlite")
      other = Lyn::Db::SqliteFfi::Database.new(file, busy_timeout_ms: 1000)
      other.run("CREATE TABLE t (n)")
      other.run("BEGIN IMMEDIATE")
      ends = Thread.new { sleep(0.3); other.run("COMMIT") }
      db = Lyn::Db.connect(file, driver: driver, wal: true)
      assert_equal [{ "n" => 0 }], db.query("SELECT COUNT(*) AS n FROM t"), driver
      assert_equal [{ "journal_mode" => "wal" }], db.query("PRAGMA journal_mode"), driver
      ends.join
      other.close
    end
  end

  # A backup put in the place of the database while the app runs: the app went on with the old file, which has no name any more
  def test_a_database_file_that_is_replaced
    backup = Lyn::Db.connect(File.join(@dir, "backup.sqlite"))
    backup.execute("CREATE TABLE t (n)")
    backup.execute("INSERT INTO t (n) VALUES ('from the backup')")
    [true, false].each do |wal|
      file = File.join(@dir, "app-#{wal}.sqlite")
      db = Lyn::Db.connect(file, wal: wal)
      Lyn::Queue.use_database
      Lyn::Queue.dispatch("old")
      Lyn::Permissions.create_role("Old")
      db.execute("CREATE TABLE IF NOT EXISTS t (n)")
      3.times { db.transaction { db.execute("INSERT INTO t (n) VALUES ('old')") } }
      assert_equal wal, File.exist?("#{file}-wal")
      FileUtils.cp(File.join(@dir, "backup.sqlite"), "#{file}.new")
      File.rename("#{file}.new", file)
      sleep(1.05)
      _, said = capture_io { db.transaction { db.execute("INSERT INTO t (n) VALUES ('new')") } }
      assert_match(/app-#{wal}\.sqlite was replaced: opened again/, said)
      assert_equal ["from the backup", "new"], db.query("SELECT n FROM t").map { |row| row["n"] }
      assert_equal [{ "integrity_check" => "ok" }], db.query("PRAGMA integrity_check")
      # Lyn's own tables are made again
      assert_empty Lyn::Queue.all_jobs
      Lyn::Queue.dispatch("new")
      Lyn::Permissions.create_role("New")
      assert_equal [["new"], ["New"]], [Lyn::Queue.all_jobs.map { |job| job["name"] }, Lyn::Permissions.list_roles.map { |role| role["name"] }]
      seen = ruby("puts Lyn::Db.connect('app-#{wal}.sqlite').query('SELECT COUNT(*) AS n FROM t').first['n']")
      assert_equal "2", seen.lines.last.chomp, "another process sees what was written"
    end
  end

  def test_numbers_as_sqlite_keeps_them
    db = Lyn::Db.connect(File.join(@dir, "n.sqlite"))
    db.execute("CREATE TABLE t (n)")
    [2**63 - 1, -(2**63), 2**63, 1.5].each { |n| db.execute("INSERT INTO t (n) VALUES (?)", [n]) }
    assert_equal [2**63 - 1, -(2**63), (2**63).to_f, 1.5], db.query("SELECT n FROM t ORDER BY rowid").map { |r| r["n"] }
    [Float::NAN, Float::INFINITY].each { |n| assert_raises(Lyn::Db::Error) { db.execute("INSERT INTO t (n) VALUES (?)", [n]) } }
    assert_equal 4, db.query("SELECT COUNT(*) AS c FROM t").first["c"]
  end

  # More readers at once than connections are kept
  def test_many_threads_read_at_once
    db = Lyn::Db.connect(File.join(@dir, "p.sqlite"), wal: true)
    db.execute("CREATE TABLE t (n)")
    db.execute("INSERT INTO t (n) VALUES (1)")
    gate = Thread::Queue.new
    threads = Array.new(12) { Thread.new { gate.pop; Array.new(20) { db.query("SELECT n FROM t").first["n"] } } }
    12.times { gate << 1 }
    assert_equal [1], threads.flat_map(&:value).uniq
  end

  # A named connection is opened when it is first asked for, and once
  def test_registered_connections
    opened = 0
    Lyn::Db.register(:reports) { (opened += 1) && Lyn::Db.connect(File.join(@dir, "r.sqlite"), name: :reports) }
    assert_equal [[:reports], 0], [Lyn::Db.connection_names, opened]
    3.times { Lyn::Db.connection(:reports).query("SELECT 1") }
    assert_equal 1, opened
    refute Lyn::Db.connected?
    assert_match(/No Lyn::Db connection registered for :other/, assert_raises(Lyn::Db::Error) { Lyn::Db.connection(:other) }.message)
    assert_equal %w[comments categories addresses keys], %w[comment category address key].map { |w| Lyn::Db.plural(w) }
    assert_equal %w[comment category address key glass], %w[comments categories addresses keys glass].map { |w| Lyn::Db.singular(w) }
  end

  # --- Services ---------------------------------------------------------------------------------------------------------

  def test_a_service_that_does_not_end_when_asked
    split = Lyn::Split.new(@dir, ["stubborn"])
    node = split.nodes.first
    r, w = IO.pipe
    node.pid = Process.spawn(RbConfig.ruby, "-e", "trap('TERM') { }; $stdout.write('ready'); $stdout.flush; sleep", out: w)
    pid = node.pid
    r.read(5)
    split.stop
    assert_nil node.pid
    assert_raises(Errno::ESRCH) { Process.kill(0, pid) }
  end

  # The app was killed and couldn't stop its services: they end themselves
  def test_a_service_ends_when_its_app_is_gone
    out = ruby(<<~RUBY)
      require "lyn/split"
      r, w = IO.pipe
      app = Process.spawn(RbConfig.ruby, "-I\#{$LOAD_PATH.first}", "-e", <<~APP, out: w)
        child = Process.spawn({ "LYN_SPLIT_PARENT" => Process.pid.to_s }, RbConfig.ruby, "-I\#{$LOAD_PATH.first}", "-e", "require 'lyn/split'; Lyn::Split.follow_parent; $stdout.puts(Process.pid); $stdout.flush; sleep 60")
        sleep 60
      APP
      service = r.gets.to_i
      Process.kill("KILL", app)
      Process.wait(app)
      w.close
      r.read # (ends when the service, which holds the other end, has ended)
      puts "ended"
    RUBY
    assert_equal "ended\n", out.lines.last
  end
end
