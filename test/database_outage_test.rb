# frozen_string_literal: true

require_relative "support/parity_app"

# An app whose database stops answering, comes back, or refuses a migration.
class DatabaseOutageTest < Minitest::Test
  include ParityApp

  PAGE = <<~LYNR
    def Index
      <main>{Lyn::Auth.can?("posts.edit") ? "may edit" : "reads"} <p>hello {Lyn::Auth.current_user ? "somebody" : "visitor"}</p></main>
    end
  LYNR
  READS = "def Notes\n  <p>{Db.table(\"notes\").count}</p>\nend\n"

  def database!(path)
    Lyn::Db.reset!
    Lyn::Db.register { Lyn::Db::Connection.new(driver: :sqlite, path: path) }
  end

  # The session names a user of a table that can't be read: that visitor is a guest for now, and no page fails for it
  def test_pages_with_a_session_while_the_database_is_down
    ENV["LYN_APP_SECRET"] = "outage-test-secret-0123456789abcdef"
    users_table!
    app = make_app({ "ui/pages/index.lynr" => PAGE, "ui/pages/notes.lynr" => READS }, { "database" => "app.sqlite3" })
    cookie = "#{Lyn::Auth.session_cookie_name}=#{Lyn::Auth.encode_session({ '_uid' => 1 })}"
    ask = -> { app.handle(request("GET", "/", headers: { "Cookie" => cookie })) }
    assert_match(/hello somebody/, ask.call.body_string.gsub(/<!--.*?-->/, ""))

    database!(@dir) # (a folder can't be opened as a database)
    2.times do
      res = ask.call
      assert_equal 200, res.status, res.body_string
      assert_match(/hello visitor/, res.body_string.gsub(/<!--.*?-->/, ""))
      refute_includes res.body_string, "may edit"
    end
    _out, = capture_io { assert_equal 500, app.handle(request("GET", "/notes")).status }
    status, overview = studio(app, "overview")
    assert_equal [200, false], [status, overview["dbConnected"]], overview.inspect
    assert_equal 200, studio(app, "profiler").first
    assert_equal "sqlite", overview["dbDriver"], "from the settings"
    assert_equal 0, overview["tablesCount"]
    [["db/tables", nil], ["db/rows?table=users", nil], ["migrations", nil], ["db/query", { "sql" => "SELECT 1" }], ["migrations/run", {}],
     ["migrations/rollback", {}]].each do |action, body|
      status, answer = studio(app, action, body)
      assert_equal 500, status, "#{action}: #{answer.inspect}"
      refute_empty answer["error"]
    end

    # It is back: the next request finds it
    database!(File.join(@dir, "storage-test.sqlite3"))
    assert_match(/hello somebody/, ask.call.body_string.gsub(/<!--.*?-->/, ""))
  end

  # Guests without a permission, and no word about it in the log: the developer looks for the mistake in the roles
  def test_the_log_says_once_why_nobody_has_permissions
    ENV["LYN_APP_SECRET"] = "outage-test-secret-0123456789abcdef"
    app = make_app({ "ui/pages/index.lynr" => PAGE })
    cookie = "#{Lyn::Auth.session_cookie_name}=#{Lyn::Auth.encode_session({ '_uid' => 1 })}"
    Lyn::Db.reset!
    Lyn::Db.register { raise Lyn::Db::Error, "no route to postgres://app:S3cr/et@1@db" }
    _out, err = capture_io { 3.times { assert_equal 200, app.handle(request("GET", "/", headers: { "Cookie" => cookie })).status } }
    assert_equal ["[Lyn::Db] The database doesn't answer, so for now visitors aren't signed in or have no permissions: no route to postgres://••••••••@db"], err.lines(chomp: true)
  end

  # Who signs in while the accounts can't be looked up would keep today's account for as long as the session lasts
  def test_no_session_is_made_while_the_accounts_cannot_be_read
    ENV["LYN_APP_SECRET"] = "outage-test-secret-0123456789abcdef"
    users_table!
    user = Lyn::Db.table("users").first
    assert_equal({ "_uid" => user["id"] }, Lyn::Auth.send(:session_payload, user))
    database!(@dir)
    assert_raises(Lyn::Db::Error) { Lyn::Auth.issue_token(user) }
  end

  # users_provider lists the rows of the users table (those that aren't blocked, say): signing in never held
  def test_signing_in_with_a_provider_that_reads_the_users_table
    ENV["LYN_APP_SECRET"] = "outage-test-secret-0123456789abcdef"
    users_table!
    Lyn::Auth.configure(users_provider: ->(limit) { Lyn::Db.table("users").limit(limit).get })
    user = Lyn::Db.table("users").first
    token = Lyn::Auth.issue_token(user)
    found = Lyn::Auth.user_from_request(request("GET", "/", headers: { "Authorization" => "Bearer #{token}" }))
    assert_equal user["id"], found && found["id"]
  end

  # The console's own rule asks the database, or has a mistake: nobody gets in, and the page says why
  def test_a_console_rule_that_fails
    app = make_app
    Lyn::Auth.define_gate("shaky") { |_user| raise "no answer" }
    { ->(_req) { Lyn::Db.connection.query("SELECT 1").any? } => [503, /accounts can't be read/], ->(_req) { raise "a mistake" } => [403, /What decides who may use this console failed/] }.each do |guard, (status, reason)|
      database!(@dir)
      app.admin(guard: guard)
      { "/_lyn/admin" => 403, "/_lyn/admin/api/schema" => status }.each do |path, expected|
        res = nil
        _out, err = capture_io { res = app.handle(request("GET", path, headers: { "X-Lyn-Admin" => "1" })) }
        assert_equal expected, res.status, path
        assert_match(reason, res.body_string.gsub("&#39;", "'"))
        assert_match(/unable to open|a mistake/, err)
        refute_match(/unable to open|a mistake/, res.body_string)
      end
    end
    # One item whose gate can't answer is left out; the others are there
    Lyn::Db.reset!
    app = make_app({ "ui/pages/jobs.lynr" => "admin group: \"Jobs\", ability: \"shaky\"\ndef shaky_job\n  1\nend\nadmin group: \"Jobs\"\ndef good_job\n  1\nend\ndef Jobs\n  <p>x</p>\nend\n" })
    app.admin(guard: ->(_req) { true })
    call = ->(path, body = nil) { app.handle(request(body ? "POST" : "GET", path, headers: { "X-Lyn-Admin" => "1", "Content-Type" => "application/json" }, body: body.to_s)) }
    names = nil
    capture_io { names = call.("/_lyn/admin/api/schema").then { |r| assert_equal(200, r.status) && r.body_string.scan(/(?:shaky|good)_job/).uniq } }
    assert_equal ["good_job"], names
  end

  # A connection that couldn't be opened is tried again, by the same process
  def test_a_failed_connection_is_tried_again
    good = false
    file = File.join(@dir, "late.sqlite3")
    Lyn::Db.register { good ? Lyn::Db::Connection.new(driver: :sqlite, path: file) : raise(Lyn::Db::Error, "no answer") }
    app = make_app
    assert_equal false, studio(app, "overview")[1]["dbConnected"]
    good = true
    assert_equal true, studio(app, "overview")[1]["dbConnected"]
  end

  # Lyn's own tables are looked for again when the file was replaced
  def test_a_database_that_was_replaced_gets_lyns_tables_again
    make_app
    2.times do |i|
      database!(File.join(@dir, "fresh-#{i}.sqlite3"))
      Lyn::Queue.use_database
      Lyn::Queue.dispatch("reports.build", { "n" => i })
      Lyn::Live.use_database
      Lyn::Live.notify("orders", { "n" => i })
      Lyn::Permissions.create_role("Editor", permissions: ["posts.edit"])
      assert_includes Lyn::Db.connection.tables, "_lyn_jobs"
      assert_includes Lyn::Db.connection.tables, "_lyn_live_events"
      assert_equal 1, Lyn::Queue.all_jobs.size
      assert_equal 1, Lyn::Permissions.list_roles.count { |r| r["name"] == "Editor" }
    end
  ensure
    Lyn::Live.reset!
  end

  def test_a_failed_migration_names_its_file
    database!(File.join(@dir, "m.sqlite3"))
    app = make_app({}, { "database" => "m.sqlite3" })
    write("database/migrations/001_ok.sql", "CREATE TABLE ok (id INTEGER);\n-- down\nDROP TABLE nothing_here;")
    write("database/migrations/002_wrong.sql", "CREATE TABEL wrong (id INTEGER);")
    error = assert_raises(Lyn::Db::Error) { Lyn::Db::Migrator.new.run_dir(File.join(@dir, "database/migrations")) }
    assert_match(/\AMigration 002_wrong\.sql failed: .*syntax error/, error.message)
    assert_includes Lyn::Db.connection.tables, "ok", "those before it stay"
    status, body = studio(app, "migrations/run", {})
    assert_equal 422, status
    assert_match(/002_wrong\.sql/, body["error"])

    File.delete(File.join(@dir, "database/migrations/002_wrong.sql"))
    write("database/migrations/003_code.rb", "Lyn::Db.migration { up { |schema, _db| schema.no_such_step } }")
    _, err, status = run_lynr("migrate", env: { "DATABASE_URL" => nil })
    refute_predicate status, :success?
    error = assert_raises(Lyn::Db::Error) { Lyn::Db::Migrator.new.run_dir(File.join(@dir, "database/migrations")) }
    assert_match(/\AMigration 003_code\.rb failed: NoMethodError: .*no_such_step/, error.message)
    assert_match(/\A\[lyn-ruby\] Migration 003_code\.rb failed: NoMethodError: [^\n]*\n\z/, err, "one line, no stack")
    error = assert_raises(Lyn::Db::Error) { Lyn::Db::Migrator.new.rollback(File.join(@dir, "database/migrations")) }
    assert_match(/\AMigration 001_ok\.sql failed: .*nothing_here/, error.message)
    error = assert_raises(Lyn::Db::Error) { Lyn::Db::Migrator.new.run([["by_hand", "SELEKT 1"]]) }
    assert_match(/\AMigration by_hand failed: /, error.message)
  end
end
