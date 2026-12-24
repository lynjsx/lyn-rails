# frozen_string_literal: true

require_relative "support/parity_app"
require_relative "../lib/lyn/cli"

# The commands around the queue, the schedule and the generators, and `lynr serve` as a service of a split app
class CommandLineTest < Minitest::Test
  include ParityApp

  def setup
    super
    Lyn::Schedule.reset!
  end

  def teardown
    Lyn::Schedule.reset!
    super
  end

  # [exit status, stdout, stderr]
  def lynr(*argv)
    status = nil
    out, err = capture_io { status = Lyn::Cli.run(argv) }
    [status, out, err]
  end

  def app_with(boot)
    write("lyn.json", JSON.generate("sources" => ["ui"], "pages" => "ui/pages", "bootstrap" => "app/boot.rb"))
    write("ui/pages/index.lynr", INDEX)
    write("app/boot.rb", boot)
    @dir
  end

  def test_the_queue_from_the_command_line
    app_with(<<~RUBY)
      Lyn::Queue.use_directory(File.expand_path("../storage/queue", __dir__))
      Lyn::Queue.define("mail", max_attempts: 1) { |payload, _job| raise "no server for \#{payload['to']}" unless payload["to"] == "ok" }
    RUBY
    assert_equal [0, "queued: 0  running: 0  completed: 0  failed: 0\n", ""], lynr("queue:status", @dir)
    assert_equal [0, "No failed jobs.\n", ""], lynr("queue:failed", @dir)
    assert_equal 1, lynr("queue:retry").first
    assert_includes lynr("queue:retry", "--all", @dir).last, "Usage: lynr queue:retry", "nothing to retry"

    ids = %w[ok zoë@example.com bob].map { |to| Lyn::Queue.dispatch("mail", { "to" => to }) }
    assert_equal [0, "Processed 3 job(s).\n"], lynr("queue:work", @dir, "--once").first(2)
    assert_equal "queued: 0  running: 0  completed: 1  failed: 2\n", lynr("queue:status", @dir)[1]
    failed = lynr("queue:failed", @dir)[1]
    assert_equal 2, failed.lines.length
    assert_match(%r{\A?#{ids[1]}  mail  attempts 1/1  .*no server for zoë@example.com}, failed)

    # One, one that didn't fail, one nobody knows, then all that are left
    assert_equal [0, "Queued again: #{ids[1]}\n", ""], lynr("queue:retry", ids[1], @dir)
    assert_equal [0, "Not a failed job: #{ids[1]}\n", ""], lynr("queue:retry", ids[1], @dir), "the second time it is not failed any more"
    assert_equal "Not a failed job: ../../etc\n", lynr("queue:retry", "../../etc", @dir)[1]
    real = Lyn::Queue.method(:retry)
    begin
      Lyn::Queue.define_singleton_method(:retry) { |_id| raise "the disk is full" }
      assert_equal [1, "", "Couldn't put back #{ids[2]}: the disk is full\n"], lynr("queue:retry", "--all", @dir)
    ensure
      Lyn::Queue.define_singleton_method(:retry, real)
    end
    assert_equal "Queued again: #{ids[2]}\n", lynr("queue:retry", "--all", @dir)[1]
    assert_equal "queued: 2  running: 0  completed: 1  failed: 0\n", lynr("queue:status", @dir)[1]
  end

  def test_the_schedule_from_the_command_line
    app_with("")
    assert_equal [0, "No scheduled tasks.\n", ""], lynr("schedule:list", @dir)
    Lyn::Schedule.cron("nightly report", "30 2 * * *", timezone: "+09:00", without_overlapping: true) { nil }
    Lyn::Schedule.cron("never", "0 0 30 2 *") { nil }
    list = lynr("schedule:list", @dir)[1].lines
    # (in the task's own time zone, which is named after it)
    assert_match(/\Anightly report {11}30 2 \* \* \* {6} next \d{4}-\d\d-\d\d 02:30  \(tz \+09:00, no overlap\)$/, list[0])
    assert_match(/\Anever .* next -$/, list[1], "the 30th of February doesn't come")

    # schedule:work runs what is due once a minute, until it is stopped
    ran = []
    Lyn::Schedule.every_minute("beat") { ran << Time.now.to_i / 60 }
    looks = 0
    Lyn::Schedule.work(sleep_fn: ->(seconds) { looks += 1 if seconds.between?(0, 60.05) }, stop: -> { looks == 3 })
    assert_equal ran.uniq, ran, "once in each minute"
    refute_empty ran
    work = Lyn::Schedule.method(:work)
    Lyn::Schedule.define_singleton_method(:work) { |**| ran << :worked }
    status, out, = lynr("schedule:work", @dir)
    assert_equal [0, :worked], [status, ran.last]
    assert_includes out, "scheduler started: 3 task(s)"
  ensure
    Lyn::Schedule.define_singleton_method(:work, work) if work
  end

  def test_migrations_made_by_hand
    make_app({}, { "database" => "database/app.sqlite" })
    assert_equal 1, lynr("make:migration").first
    assert_equal 1, lynr("make:migration", " -- !! ").first
    assert_equal 0, lynr("make:migration", "Create Posts", @dir, "--sql").first
    assert_equal 0, lynr("make:migration", "add colour", @dir, "--sql").first
    files = Dir[File.join(@dir, "database/migrations/*")].sort_by { |f| File.basename(f).sub(/\A\d+_/, "") }
    assert_equal %w[add_colour.sql create_posts.sql], files.map { |f| File.basename(f).sub(/\A\d{14}_/, "") }
    assert_includes File.read(files[0]), "-- down"
    # What it wrote runs both ways
    assert_equal 0, lynr("migrate", @dir).first
    assert_equal %w[id created_at], Lyn::Db.columns("posts")
    2.times { assert_equal 0, lynr("migrate:rollback", @dir).first }
    refute Lyn::Db.table_exists?("posts")
  end

  def test_crud_needs_a_database
    make_app
    status, _out, err = lynr("make:crud", "Post", @dir)
    assert_equal 1, status
    assert_includes err, "set \"database\" in lyn.json"
    assert_empty Dir[File.join(@dir, "ui/pages/post*")] + Dir[File.join(@dir, "database/**/*")], "nothing is written"
    status, _out, err = lynr("make:crud", "Post", @dir, "--colour=red")
    assert_equal 1, status
    assert_includes err, "Unknown option --colour"
  end

  # A service of a split app takes calls from its mesh only: without a secret to check them with it doesn't run in
  # production, and says so in development
  def test_a_service_without_a_secret
    make_app
    started = []
    real = Lyn::Http::DevServer.instance_method(:start)
    Lyn::Http::DevServer.define_method(:start) { started << @app.project.config.require_service_signature }
    assert_equal 0, (dev = lynr("serve", @dir, "--split=billing", "--port=0")).first
    assert_includes dev.last, "accepts unsigned RPC (dev only)"
    ENV["APP_ENV"] = "production"
    ENV["LYN_APP_SECRET"] = "0123456789abcdef0123456789abcdef"
    status, _out, err = lynr("serve", @dir, "--split=billing", "--port=0")
    assert_equal 1, status
    assert_includes err, "refusing to start service node 'billing' in production without LYN_SERVICE_SECRET"
    ENV["LYN_SERVICE_SECRET"] = "s" * 32
    assert_equal 0, lynr("serve", @dir, "--split=billing", "--port=0").first
    assert_equal [false, true], started, "with a secret, every call has to be signed"
  ensure
    Lyn::Http::DevServer.define_method(:start, real) if real
  end

  # --split: the services that have an address already are not started, and one that can't start stops the command
  def test_serve_split_with_services_that_are_elsewhere_or_broken
    write("ui/api/bills.lynr", "service \"billing\"\ndef pay(id)\n  { \"id\" => id }\nend\n")
    app_with("Lyn::Service.register(\"billing\", \"http://127.0.0.1:9\")\n")
    real = Lyn::Http::DevServer.instance_method(:start)
    Lyn::Http::DevServer.define_method(:start) { nil }
    status, out, = lynr("serve", @dir, "--split", "--port=0")
    assert_equal 0, status
    assert_match(%r{Service billing +-> http://127.0.0.1:9 \(from app/boot.rb, not started\)}, out)

    Lyn::Service.reset!
    outer = @dir
    @dir = File.join(outer, "broken")
    write("ui/api/bills.lynr", "service \"billing\"\ndef pay(id)\n  { \"id\" => id }\nend\n")
    app_with("abort \"no database here\" if ENV[\"LYN_SPLIT_ROLE\"] == \"billing\"\n")
    status = nil
    _out, err = capture_subprocess_io { status = Lyn::Cli.run(["serve", @dir, "--split", "--port=0"]) }
    assert_equal 1, status
    assert_includes err, "no database here"
    assert_includes err, "The billing service stopped while starting"
  ensure
    @dir = outer if outer
    Lyn::Http::DevServer.define_method(:start, real) if real
    Lyn::Service.reset!
  end
end
