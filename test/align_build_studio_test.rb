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
    # (the rest of the page has a CSRF token, and the scripts of hot reload, where the code has source maps)
    parts = [plain, built].zip(answers).map { |pr, a| [a[0][%r{<lyn-slot.*</lyn-slot>}m], pr.compiled_files.values.map(&:js_code).join] }
    assert_includes answers[1][0], parts[1][1]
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
    pid = Process.spawn({ "LYN_APP_SECRET" => "s" * 40 }, RbConfig.ruby, exe, "serve", "--prod", @dir, "--port=4778", out: log, err: log)
    deadline = Time.now + 20
    res = begin
      Net::HTTP.get_response(URI("http://127.0.0.1:4778/"))
    rescue SystemCallError
      raise File.read(log) if Time.now > deadline
      sleep 0.05
      retry
    end
    assert_includes res.body, "served"
    assert_equal "404", Net::HTTP.get_response(URI("http://127.0.0.1:4778/_lyn/studio")).code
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
    assert_equal({ "connections" => [], "migrations" => [] }, JSON.parse(studio("GET", "database").body_string))
    db = Lyn::Db.connect(File.join(@dir, "app.sqlite3"))
    db.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, password_hash TEXT, photo BLOB)")
    60.times { |i| db.table("users").insert("name" => i.zero? ? "x" * 400 : "<b>U#{i}</b>", "password_hash" => "hash#{i}") }
    refute_includes db.tables, "_lyn_migrations", "looking creates no table"
    FileUtils.mkdir_p(File.join(@dir, "db/migrations"))
    File.write(File.join(@dir, "db/migrations/001_tags.rb"), "Lyn::Db.migration do\n  up { |s| s.create(\"tags\") { |t| t.id } }\nend\n")

    data = JSON.parse(studio("GET", "database").body_string)
    users = data["connections"][0]["tables"].find { |t| t["name"] == "users" }
    assert_equal [60, %w[id name password_hash photo]], users.values_at("rows", "columns")
    assert_equal [["001_tags", nil]], data["migrations"].map { |m| m.values_at("name", "ranAt") }

    assert_equal 403, studio("POST", "database/migrate").status
    ran = studio("POST", "database/migrate", headers: { "X-Lyn-Studio" => "1" })
    assert_equal({ "ok" => true, "ran" => ["001_tags"] }, JSON.parse(ran.body_string))
    assert db.table_exists?("tags")

    res = studio("GET", "database/table?connection=default&table=users&page=2")
    data = JSON.parse(res.body_string)
    assert_equal [2, 2, 10], [data["page"], data["pages"], data["rows"].length]
    assert_equal ["1", "#{'x' * 300}…", "••••••••", nil], data["rows"].last
    refute_includes res.body_string, "hash1"
    ["table=nope", "table=users%22%3BDROP", "connection=x&table=users"].each do |query|
      assert_equal 404, studio("GET", "database/table?connection=default&#{query}").status
    end
  end

  # The tab itself, in Node, with the page's own script
  def test_the_database_tabs_script_runs
    page("index", "def Index\n  return <p></p>\nend\n")
    html = Lyn::Http::App.new(project.tap { |pr| pr.config.studio = true })
                         .handle(Lyn::Http::Request.build(method: "GET", path: "/_lyn/studio", headers: { "Host" => "localhost" }, remote_addr: "127.0.0.1")).body_string
    script = html.scan(%r{<script[^>]*>(.*?)</script>}m).flatten.max_by(&:length)
    harness = <<~'JS'
      const els = {}; const el = id => els[id] ||= { innerHTML: '', textContent: '', dataset: {}, style: {}, classList: { toggle() {}, add() {}, remove() {} }, setAttribute() {}, addEventListener() {} };
      globalThis.window = globalThis;
      globalThis.localStorage = { getItem: () => null, setItem() {} };
      globalThis.document = { getElementById: el, querySelectorAll: () => [], querySelector: () => el('q'), addEventListener() {}, documentElement: { dataset: {} }, body: el('body') };
      globalThis.setInterval = () => 0;
      const replies = { 'database/table': { ok: true, columns: ['id', 'name'], rows: [['1', '<b>x</b>'], ['2', null]], page: 1, pages: 2 },
        'database': { connections: [{ name: 'default', dialect: 'sqlite', tables: [{ name: 'users', rows: 2, columns: ['id', 'name'] }] }], migrations: [{ name: '001_tags', ranAt: null }] } };
      globalThis.fetch = async url => ({ json: async () => Object.entries(replies).find(([k]) => url.includes('/api/' + k))?.[1] || {} });
    JS
    check = <<~'JS'
      ;(async () => {
        await renderDatabase(null);
        const list = els['studio-main'].innerHTML;
        await renderDatabase({ connection: 'default', table: 'users', page: 1 });
        console.log(JSON.stringify([list.includes('users'), list.includes('Run 1 pending'), els['studio-main'].innerHTML.includes('&lt;b&gt;x'), els['studio-main'].innerHTML.includes('<b>x')]));
        process.exit(0);
      })();
    JS
    file = File.join(@dir, "studio.cjs")
    File.write(file, "#{harness}\n#{script}\n#{check}")
    out, err, = Open3.capture3("node", file)
    assert_equal "[true,true,true,false]", out.lines.last.to_s.strip, err
  end
end
