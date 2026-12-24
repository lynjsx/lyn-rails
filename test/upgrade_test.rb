# frozen_string_literal: true

require_relative "support/parity_app"

# An app of the last release with ITS database (accounts, roles, groups, jobs, live events and a session, all made by
# v0.11.2 itself; the saas preset with a job and a channel): it starts, migrates, knows who is signed in and works on.
# test/released/v0.11.2: that app, database.sql (the sqlite3 tool's .dump), a session's cookie, and two jobs as files.
class UpgradeTest < Minitest::Test
  include ParityApp

  OLD = File.expand_path("released/v0.11.2", __dir__)
  ENVIRONMENT = { "LYN_APP_SECRET" => "upgrade-fixture-0123456789abcdef0123456789abcdef" }.freeze
  SESSION = File.read(File.join(OLD, "session.txt")).strip

  def setup
    super
    @app_dir = File.join(@dir, "app")
    FileUtils.cp_r(File.join(OLD, "app"), @app_dir)
    FileUtils.mkdir_p(File.join(@app_dir, "storage"))
    db = Lyn::Db::Connection.new(path: File.join(@app_dir, "storage/app.sqlite3"))
    # (each statement ends at the end of a line)
    File.read(File.join(OLD, "database.sql")).split(/;\n/).each { |sql| db.execute(sql) unless sql.strip.empty? || sql.start_with?("PRAGMA", "BEGIN", "COMMIT") }
    ENV.update(ENVIRONMENT)
  end

  def start(**options) = Lyn::Http::App.from_config(@app_dir, hot: false, **options)
  def table(name) = Lyn::Db.table(name).get
  def ask(app, path, cookie: SESSION) = app.handle(request("GET", path, headers: { "Cookie" => cookie }))

  def test_it_starts_and_everybody_is_who_they_were
    app = start
    assert_includes ask(app, "/dashboard").body_string, "ada@example.com"
    signed_in = app.handle(request("POST", "/login", headers: { "Content-Type" => "application/json", "Origin" => "http://#{HOST}" },
                                                     body: JSON.generate("email" => "bob@example.com", "password" => "correct-horse-2")))
    assert_equal [302, "/dashboard"], [signed_in.status, signed_in.headers["location"]], "with the password of then"

    people = [1, 2].map { |id| Lyn::Db.table("users").where("id", id).first }
    rights = people.map { |user| %w[orders.view orders.edit everything.x].select { |right| Lyn::Permissions.allowed?(right, user) } }
    assert_equal [["orders.view"], ["orders.edit"]], rights
    assert_equal %w[editor viewer], Lyn::Permissions.list_roles.map { |role| role["slug"] }
    assert_equal ["Staff"], Lyn::Permissions.inspect_user(2)["groups"].map { |group| group["name"] }
    # The role that was deleted then had the id 1, the newest has 3: neither is given again
    Lyn::Permissions.delete_role(3)
    assert_equal 4, Lyn::Permissions.create_role("Next", permissions: ["all.*"])["id"]
    refute Lyn::Permissions.allowed?("all.x", people[0])
  end

  def test_the_worker_goes_on_with_the_jobs
    start
    assert_equal({ "queued" => 2, "running" => 1, "completed" => 1, "failed" => 1 }, Lyn::Queue.stats.slice("queued", "running", "completed", "failed"))
    assert_equal ["No paper for 3"], Lyn::Queue.failed_jobs.map { |job| job["error"] }
    assert_equal 3, Lyn::Queue.work_all.length, "the two that wait, and the one whose worker was killed"
    assert_equal [1, 4, 5, 6], table("sent").map { |row| row["order_id"] }.sort
    assert Lyn::Queue.retry("job_1933be4d2ee2")
    Lyn::Queue.work_all
    assert_equal ["job_1933be4d2ee2"], Lyn::Queue.failed_jobs.map { |job| job["id"] }

    folder = File.join(@dir, "jobs")
    FileUtils.cp_r(File.join(OLD, "jobs"), folder)
    Lyn::Queue.use_directory(folder)
    Lyn::Queue.define("invoice") { |payload| Lyn::Db.table("sent").insert("order_id" => payload["order"]) }
    assert_equal ["No paper"], Lyn::Queue.failed_jobs.map { |job| job["error"] }
    assert_equal 1, Lyn::Queue.work_all.length
    assert_includes table("sent").map { |row| row["order_id"] }, 7
  end

  def test_live_events_go_on
    app = start
    cursor = Lyn::Live.cursor
    assert_operator cursor, :>=, 23
    Lyn::Live.notify("orders", { "n" => 3 })
    # A page that was open during the upgrade asks on from the old number
    [cursor, 23].each { |since| assert_includes Lyn::Live.events_since(since, channels: ["orders"])["events"].map { |event| event["payload"] }, { "n" => 3 } }
    assert_equal 200, ask(app, "/dashboard").status
  end

  def test_the_command_line
    out, err, status = run_lynr("migrate", @app_dir, env: ENVIRONMENT)
    assert status.success?, err
    assert_includes out, "Nothing to migrate"
    write("app/db/migrations/20270101000000_add_notes.sql", "ALTER TABLE users ADD COLUMN notes TEXT;\n-- down\nALTER TABLE users DROP COLUMN notes;\n")
    out, err, status = run_lynr("migrate", @app_dir, env: ENVIRONMENT)
    assert status.success?, err
    assert_includes out, "Migrated: 20270101000000_add_notes"
    out, err, status = run_lynr("check", @app_dir, env: ENVIRONMENT)
    assert status.success?, out + err
    out, err, status = run_lynr("queue:work", @app_dir, "--once", env: ENVIRONMENT)
    assert status.success?, out + err
    out, err, status = run_lynr("migrate:rollback", @app_dir, env: ENVIRONMENT)
    assert status.success?, out + err

    serve(@app_dir, env: ENVIRONMENT) do |call|
      assert_includes call.("/dashboard", { "Cookie" => SESSION }).body, "ada@example.com"
      %w[overview migrations queue live db/tables].each do |action|
        assert_equal "200", call.("/_lyn/studio/api/#{action}", { "X-Lyn-Studio" => "1" }).code, action
      end
    end
  end
end
