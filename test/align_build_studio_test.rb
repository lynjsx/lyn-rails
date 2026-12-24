# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "open3"
require_relative "../lib/lyn_ruby"
require_relative "../lib/lyn/cli"

# `lynr build` and the production start that reads it, and Studio's Database tab.
class AlignBuildStudioTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("lyn-build")
    @env = ENV.to_h
    %w[LYN_ENV APP_ENV RACK_ENV RAILS_ENV].each { |k| ENV.delete(k) }
    Lyn::Db.reset!
    FileUtils.mkdir_p(File.join(@dir, "ui/pages"))
    File.write(File.join(@dir, "lyn.json"), JSON.generate("sources" => ["ui"], "pages" => "ui/pages"))
  end

  def teardown
    ENV.replace(@env)
    Lyn::Db.reset!
    FileUtils.rm_rf(@dir)
  end

  def page(name, code)
    File.write(File.join(@dir, "ui/pages/#{name}.lynr"), code)
  end

  def cli(*args)
    code = nil
    out, err = capture_io { code = Lyn::Cli.run(args) }
    [code, out, err]
  end

  INDEX = <<~'LYNR'
    # Says hello
    auth "greet"
    permission "greet.say", label: "Say hello"
    rate_limit max: 5, per: 60
    def greet(name, times: 2)
      File.exist?("x")
      raise "broken" if name == "crash"
      "hi #{name} " * times
    end
    admin group: "Ops", title: "Ping", confirm: "Sure?"
    def ping(count: 3)
      count
    end
    def Index(tab: "all", page: 1)
      Page.title("Build")
      n = state(1)
      out = state("")
      return <main><p>{tab} {page}</p>{n > 1 ? <b>many</b> : <i>one</i>}<button onClick={-> { n += 1; out = greet("x") }}>{out}</button></main>
    end
  LYNR

  def project(hot: false)
    cfg = Lyn::Config.load_file(@dir)
    cfg.hot_reload = hot
    cfg.error_logger = nil
    Lyn::Project.new(cfg)
  end

  def test_a_start_from_the_build_is_the_same_app
    page("index", INDEX)
    page("u.[id]", "def U(id: 0)\n  return <p>user {id}</p>\nend\n")
    File.write(File.join(@dir, "lyn.json"), JSON.generate("sources" => ["ui"], "pages" => "ui/pages", "bootstrap" => "boot.rb"))
    File.write(File.join(@dir, "boot.rb"), "raise 'the build must not need the secrets of the app'")
    code, out, err = cli("build", @dir)
    assert_equal [0, ""], [code, err]
    assert_match(/Built 2 files/, out)
    File.write(File.join(@dir, "lyn.json"), JSON.generate("sources" => ["ui"], "pages" => "ui/pages"))

    plain = project(hot: true)
    assert_equal 0, plain.from_build
    built = project
    assert_equal 2, built.from_build
    answers = [plain, built].map do |pr|
      t = Lyn::Testing::AppTester.new(Lyn::Http::App.new(pr))
      refused = t.rpc("greet", ["a"]).status
      t.acting_as({ "id" => 1, "abilities" => ["*"], "permissions" => ["*"] })
      line = begin
        pr.modules.values.first.greet("crash")
      rescue StandardError => e
        Lyn::SourceMap.remap!(e).backtrace.first[/lynr:\d+/]
      end
      fns = pr.compiled_files.values.flat_map(&:functions)
      [t.get("/?tab=x&page=3").body.sub(/nonce="[^"]*"/, ""), t.get("/u/5").body.length, refused, t.rpc("greet", ["a", { "times" => 1 }]).status, line,
       fns.map { |f| [f.name, f.doc, f.auth&.ability, f.rate_limit&.max, f.permissions.map(&:key), f.admin&.meta&.title, f.params.map(&:default_code)] }]
    end
    assert_equal 401, answers[0][2]
    assert_match(/lynr:7/, answers[0][4])
    # (the rest of the page has a CSRF token, and the scripts of hot reload)
    parts = answers.map { |a| [a[0][%r{<lyn-slot.*</lyn-slot>}m], a[0][/__lyn\.guard\("Index".*/]] }
    assert_includes parts[0][0], "x 3"
    assert_includes parts[0][1], "greet"
    assert parts[0] == parts[1], "the page is the same from the build"
    assert_equal answers[0].drop(1), answers[1].drop(1)
  end

  def test_a_changed_file_is_never_run_from_an_old_build
    page("index", "def Index\n  return <p>old</p>\nend\n")
    page("about", "def About\n  return <p>about</p>\nend\n")
    cli("build", @dir)
    page("index", "def Index\n  return <p>new</p>\nend\n")
    pr = project
    assert_equal 1, pr.from_build
    assert_includes Lyn::Testing::AppTester.new(Lyn::Http::App.new(pr)).get("/").body, "new"
    moved = "#{@dir}-moved"
    FileUtils.cp_r(@dir, moved)
    assert_equal 0, Lyn::Project.new(Lyn::Config.load_file(moved).tap { |c| c.hot_reload = false }).from_build
    File.write(File.join(@dir, ".lyn-cache/build.bin"), "junk")
    assert_equal 0, project.from_build
  ensure
    FileUtils.rm_rf(moved) if moved
  end

  def test_a_build_with_errors_names_them_all_and_writes_nothing
    page("index", "def Index\n  return <p>\nend\n")
    page("about", "def About\n  return <p><b></p>\nend\n")
    code, _, err = cli("build", @dir)
    assert_equal 1, code
    assert_match(/index\.lynr:\d+:\d+: /, err)
    assert_match(/about\.lynr:\d+:\d+: /, err)
    refute File.exist?(File.join(@dir, ".lyn-cache/build.bin"))
  end

  def test_serve_prod
    page("index", "def Index\n  return <p>served</p>\nend\n")
    cli("build", @dir)
    exe = File.expand_path("../exe/lynr", __dir__)
    log = File.join(@dir, "log")
    port = TCPServer.open("127.0.0.1", 0) { |s| s.addr[1] }
    pid = Process.spawn({ "LYN_APP_SECRET" => "s" * 40 }, RbConfig.ruby, exe, "serve", "--prod", @dir, "--port=#{port}", out: log, err: log)
    deadline = Time.now + 20
    res = begin
      Net::HTTP.get_response(URI("http://127.0.0.1:#{port}/"))
    rescue SystemCallError
      raise File.read(log) if Time.now > deadline
      sleep 0.05
      retry
    end
    assert_includes res.body, "served"
    assert_equal "404", Net::HTTP.get_response(URI("http://127.0.0.1:#{port}/_lyn/studio")).code
    assert_match(/production: 1 of 1 files from lynr build/, File.read(log))
  ensure
    if pid
      Process.kill("TERM", pid)
      Process.wait(pid)
    end
  end

  def studio(method, path, headers: {})
    @app ||= Lyn::Http::App.new(project.tap { |pr| pr.config.studio = true })
    @app.handle(Lyn::Http::Request.build(method: method, path: "/_lyn/studio/api/#{path}", headers: { "Host" => "localhost" }.merge(headers), remote_addr: "127.0.0.1"))
  end

  def test_studio_shows_the_database_and_runs_migrations
    page("index", "def Index\n  return <p></p>\nend\n")
    assert_equal({ "connected" => false, "tables" => [] }, JSON.parse(studio("GET", "db/tables").body_string))
    assert_equal({ "connected" => false, "migrations" => [] }, JSON.parse(studio("GET", "migrations").body_string))
    db = Lyn::Db.connect(File.join(@dir, "app.sqlite3"))
    db.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, password_hash TEXT, photo BLOB)")
    60.times { |i| db.table("users").insert("name" => "<b>U#{i}</b>", "password_hash" => "hash#{i}") }
    # An app made before the standard layout: db/migrations still works (with a notice naming database/migrations)
    FileUtils.mkdir_p(File.join(@dir, "db/migrations"))
    File.write(File.join(@dir, "db/migrations/001_tags.rb"), "Lyn::Db.migration do\n  up { |s| s.create(\"tags\") { |t| t.id } }\n  down { |s| s.drop(\"tags\") }\nend\n")

    tables = JSON.parse(studio("GET", "db/tables").body_string)
    assert_equal [true, "sqlite"], tables.values_at("connected", "driver")
    users = tables["tables"].find { |t| t["name"] == "users" }
    assert_equal [60, %w[id name password_hash photo]], [users["rows"], users["columns"].map { |c| c["name"] }]

    migs = nil
    _out, err = capture_io { migs = JSON.parse(studio("GET", "migrations").body_string) }
    assert_match(/database\/migrations/, err) unless err.empty?
    assert_equal "db/migrations", migs["directory"]
    assert_equal [{ "migration" => "001_tags", "status" => "pending", "batch" => nil, "ran_at" => nil }], migs["migrations"]

    assert_equal 405, studio("GET", "migrations/run", headers: { "X-Lyn-Studio" => "1" }).status
    assert_equal 403, studio("POST", "migrations/run").status
    ran = JSON.parse(studio("POST", "migrations/run", headers: { "X-Lyn-Studio" => "1" }).body_string)
    assert_equal [true, ["001_tags"]], ran.values_at("ok", "applied")
    assert_equal "ran", ran["migrations"][0]["status"]
    assert db.table_exists?("tags")
    back = JSON.parse(studio("POST", "migrations/rollback", headers: { "X-Lyn-Studio" => "1" }).body_string)
    assert_equal [true, ["001_tags"]], back.values_at("ok", "rolledBack")
    refute db.table_exists?("tags")

    res = studio("GET", "db/rows?table=users&page=2&perPage=50")
    data = JSON.parse(res.body_string)
    assert_equal [60, 2, 50, 2, 10], [data["total"], data["page"], data["perPage"], data["lastPage"], data["items"].length]
    assert_equal({ "id" => 1, "name" => "<b>U0</b>", "password_hash" => "••••••••", "photo" => nil }, data["items"].last)
    assert_equal %w[id name password_hash photo], data["columns"].map { |c| c["name"] }
    refute_includes res.body_string, "hash1"
    assert_equal 100, JSON.parse(studio("GET", "db/rows?table=users&perPage=500").body_string)["perPage"]
    ["table=nope", "table=users%22%3BDROP", ""].each do |query|
      assert_equal 404, studio("GET", "db/rows?#{query}").status
    end
  end

  # The page's inline scripts parse (the page is lyn-php's; this checks it arrives whole)
  def test_the_studio_page_script_parses
    skip "node not found" unless system("node", "--version", out: File::NULL, err: File::NULL)
    page("index", "def Index\n  return <p></p>\nend\n")
    html = Lyn::Http::App.new(project.tap { |pr| pr.config.studio = true })
                         .handle(Lyn::Http::Request.build(method: "GET", path: "/_lyn/studio", headers: { "Host" => "localhost" }, remote_addr: "127.0.0.1")).body_string
    scripts = html.scan(%r{<script[^>]*>(.*?)</script>}m).flatten
    refute_empty scripts
    scripts.each_with_index do |js, i|
      file = File.join(@dir, "studio-#{i}.js")
      File.write(file, js)
      out, status = Open3.capture2e("node", "--check", file)
      assert status.success?, out
    end
  end
end
