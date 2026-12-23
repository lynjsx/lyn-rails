# frozen_string_literal: true

require_relative "support/parity_app"
require_relative "../lib/lyn/cli"

# lyn.json as people write it (docs/project-structure.md), `lynr new`, `lynr serve` and the generators on folders and
# files that are there already.
class ProjectFilesTest < Minitest::Test
  include ParityApp

  def load(json)
    write("lyn.json", json.is_a?(String) ? json : JSON.generate(json))
    cfg = nil
    out, err = capture_io { cfg = Lyn::Config.load_file(@dir) }
    assert_empty out
    [cfg, err]
  end

  def cli(*args)
    code = nil
    out, err = capture_io { code = Lyn::Cli.run(args) }
    [code, out, err]
  end

  def files(dir)
    Dir.glob("**/*", File::FNM_DOTMATCH, base: dir).select { |f| File.file?(File.join(dir, f)) }.to_h { |f| [f, File.binread(File.join(dir, f))] }
  end

  # --- lyn.json -----------------------------------------------------------------------------------------------------------

  def test_one_wrong_key_is_named_and_the_others_count
    wrong = {
      "name" => [7, ["a"], "", " "], "pages" => [true, 1, ["ui"], "", { "a" => 1 }, "a\0b"], "components" => [1, ["x"], false],
      "public" => [["public"], ""], "cache" => [3], "navigation" => [1, ["spa"], true], "database" => [{ "path" => "x" }, false],
      "migrations" => [["db"], 1], "port" => ["abc", 0, 65_536, -1, 80.5, "8080x", true, [8080], ""]
    }
    good = { "name" => "Shop", "sources" => ["ui"], "pages" => "ui/pages", "components" => "ui/parts", "public" => "static", "cache" => ".c",
             "navigation" => "mpa", "database" => "data/a.sqlite", "migrations" => "data/m", "port" => 9001 }
    read = lambda do |cfg|
      { "name" => cfg.name, "sources" => cfg.sources, "pages" => cfg.pages_dir, "components" => cfg.components_dir, "public" => cfg.public_dir,
        "cache" => cfg.cache_dir, "navigation" => cfg.navigation, "database" => cfg.database, "migrations" => cfg.migrations_dir, "port" => cfg.port }
    end
    defaults = read.call(Lyn::Config.new)
    cfg, err = load(good)
    assert_equal [good, "", []], [read.call(cfg), err, cfg.problems]
    wrong.each do |key, values|
      values.each do |value|
        cfg, err = load(good.merge(key => value))
        assert_equal good.merge(key => defaults[key]), read.call(cfg), "#{key}: #{value.inspect}"
        assert_equal 1, cfg.problems.length
        assert_includes cfg.problems.first, "\"#{key}\" is "
        assert_match(/\A\[lyn-ruby\] .*lyn\.json: "#{key}" is .*\(the default is used\)\n\z/, err) if value == values.first
      end
    end
    cfg, = load(good.merge("port" => "x", "name" => 1))
    assert_equal 2, cfg.problems.length
  end

  def test_a_problem_is_said_once
    cfg, first = load("port" => "abc")
    _, second = load("port" => "abc")
    assert_equal [1, ""], [first.lines.length, second]
    assert_equal 8080, cfg.serve_port
    FileUtils.mkdir_p(File.join(@dir, "db/migrations"))
    _, err = capture_io { 3.times { Lyn::Config.load_file(@dir).migrations_path } }
    assert_equal 1, err.lines.grep(/the migrations folder is now/).length
  end

  def test_what_must_not_start_the_app
    { "{" => "not valid JSON", "" => "not valid JSON", "{\"a\":1,}" => "not valid JSON", "[]" => "must be a JSON object", "null" => "must be a JSON object", '"x"' => "must be a JSON object",
      '{"sources":"ui"}' => '"sources" is a list', '{"sources":[1]}' => '"sources"', '{"sources":[""]}' => '"sources"', '{"sources":7}' => '"sources"',
      '{"bootstrap":["app/boot.rb"]}' => '"bootstrap" is the path', '{"bootstrap":" "}' => '"bootstrap"',
      '{"middleware":{"a":1}}' => '"middleware"', '{"middleware":[1]}' => '"middleware"' }.each do |json, message|
      e = assert_raises(Lyn::ConfigError, json) { load(json) }
      assert_includes e.message, message
      assert_includes e.message, "lyn.json"
    end
    assert_equal [1, true], cli("check", @dir).then { |code, _, err| [code, err.start_with?("[lyn-ruby] ") && err.lines.length == 1] }

    write("lyn.json", '{"bootstrap":"app/boot.rb"}')
    write("ui/pages/index.lynr", INDEX)
    e = assert_raises(Lyn::ConfigError) { Lyn::Http::App.from_config(@dir) }
    assert_match(%r{app/boot\.rb \(lyn\.json "bootstrap"\) does not exist}, e.message)
    write("app/boot.rb", "BOOTED_#{@dir[/\w+\z/].upcase.tr('-', '_')} = true\n")
    assert_equal 200, Lyn::Http::App.from_config(@dir).handle(request("GET", "/")).status
  end

  def test_forms_that_count_as_right
    cfg, err = load("\uFEFF{\r\n  \"name\": \"Caf\u00e9 \u{1F600} </script>\",\r\n  \"port\": \"9002\",\r\n  \"pages\": false,\r\n  \"future\": {\"a\": 1}\r\n}\r\n")
    assert_equal ["Caf\u00e9 \u{1F600} </script>", 9002, false, "", []], [cfg.name, cfg.serve_port, cfg.pages_dir, err, cfg.problems]
    assert_nil cfg.pages_path
    cfg, err = load("sources" => { "ui" => "App\\Ui", "lib" => nil }, "middleware" => "log", "name" => nil, "port" => nil)
    assert_equal [%w[ui lib], ["log"], nil, 8080, ""], [cfg.sources, cfg.middleware, cfg.name, cfg.serve_port, err]
    outside = File.join(@dir, "else where")
    cfg, = load("sources" => [File.join(@dir, "my ui")], "cache" => outside)
    assert_equal [[File.join(@dir, "my ui")], outside], [cfg.source_paths, cfg.cache_path], "absolute paths, and spaces"
    cfg, err = load({})
    assert_equal [["ui"], "ui/pages", ""], [cfg.sources, cfg.pages_dir, err]
  end

  # The old migrations folder and the new one, both with migrations
  def test_old_and_new_migrations_folders
    write("db/migrations/1_old.sql", "SELECT 1;")
    cfg, = load({})
    _, err = capture_io { assert_equal File.join(@dir, "db/migrations"), cfg.migrations_path }
    assert_includes err, "is now database/migrations"
    write("database/migrations/2_new.sql", "SELECT 1;")
    _, err = capture_io { assert_equal File.join(@dir, "database/migrations"), cfg.migrations_path }
    assert_includes err, "the ones still in db/migrations are not"
    cfg, = load("migrations" => "db/migrations")
    assert_silent { assert_equal File.join(@dir, "db/migrations"), cfg.migrations_path }
  end

  def test_check_cache_build_and_studio_tell_of_a_wrong_key
    write("lyn.json", '{"port":"abc","name":"Shop"}')
    write("ui/pages/index.lynr", INDEX)
    code, _, err = cli("check", @dir)
    assert_equal 1, code
    assert_includes err, "lyn.json:1:1: \"port\" is a port number (1-65535)"
    code, out, = cli("check", @dir, "--format=json")
    assert_equal [1, ["\"port\" is a port number (1-65535)"]], [code, JSON.parse(out)["errors"].map { |e| e["message"] }]
    assert_equal [1, 1], [cli("cache", @dir).first, cli("build", @dir).first]
    app = Lyn::Http::App.from_config(@dir, hot: true)
    status, data = studio(app, "diagnostics")
    assert_equal [200, ["lyn.json"]], [status, data["problems"].map { |p| p["file"] }]
    write("lyn.json", '{"port":8081,"name":"Shop"}')
    assert_equal [0, 0, 0], [cli("check", @dir), cli("cache", @dir), cli("build", @dir)].map(&:first)
  end

  # --- lynr new ---------------------------------------------------------------------------------------------------------

  def test_new_twice_changes_nothing
    %w[minimal api saas].each do |preset|
      app = File.join(@dir, "my shop #{preset}")
      code, out, err = cli("new", app, "--preset=#{preset}")
      assert_equal [0, ""], [code, err], out
      before = files(app)
      assert_equal %w[name sources pages components extension public cache navigation bootstrap database migrations port], JSON.parse(before["lyn.json"]).keys
      assert_equal ["My Shop #{preset.capitalize}", ["ui"]], JSON.parse(before["lyn.json"]).values_at("name", "sources")
      assert_equal 0o600, File.stat(File.join(app, ".env")).mode & 0o777
      sleep 1.1 if preset == "saas" # (a migration's file name has the second in it)
      code, _, err = cli("new", app, "--preset=#{preset}")
      assert_equal 0, code
      assert_includes err, "Kept the existing"
      assert_equal before, files(app), preset
      assert_equal 0, cli("check", app).first, "#{preset} checks clean"
    end
  end

  def test_new_in_an_older_app_keeps_its_bootstrap
    write("lyn.json", '{"sources":["ui"],"bootstrap":"bootstrap.rb"}')
    write("bootstrap.rb", "# mine\n")
    write(".env", "MINE=1\n")
    File.chmod(0o644, File.join(@dir, ".env"))
    code, _, err = cli("new", @dir, "--preset=saas")
    assert_equal 0, code
    assert_includes err, "Kept the app's own bootstrap, bootstrap.rb"
    refute File.exist?(File.join(@dir, "app/boot.rb"))
    assert_equal ["# mine\n", "MINE=1\n", 0o644], [read("bootstrap.rb"), read(".env"), File.stat(File.join(@dir, ".env")).mode & 0o777]
  end

  def test_new_where_it_cannot
    file = write("notes.txt", "mine")
    code, _, err = cli("new", file)
    assert_equal [1, "#{file} is a file: name a new folder, or the folder of an app\n", "mine"], [code, err, read("notes.txt")]
    code, _, err = cli("new", File.join(file, "app"))
    assert_equal [1, 1], [code, err.lines.length], err
    unless Process.uid.zero?
      FileUtils.mkdir_p(File.join(@dir, "locked"))
      File.chmod(0o500, File.join(@dir, "locked"))
      code, _, err = cli("new", File.join(@dir, "locked/app"))
      assert_equal [1, 1], [code, err.lines.length], err
      assert_includes err, "Can't write the app"
    end
    assert_equal 1, cli("new").first
    assert_equal 1, cli("new", File.join(@dir, "x"), "--preset=big").first
    assert_equal 0, cli("new", "--api", File.join(@dir, "flag")).first, "a preset as a flag, before the folder"
    assert File.file?(File.join(@dir, "flag/ui/api/health.lynr"))
  end

  # --- lynr serve ---------------------------------------------------------------------------------------------------------

  def test_serve_with_the_port_in_use
    make_app
    taken = TCPServer.new("127.0.0.1", 0)
    port = taken.addr[1]
    out, err, status = run_lynr("serve", @dir, "--port=#{port}")
    assert_equal [1, ""], [status.exitstatus, out]
    assert_match(/\A\[lyn-ruby\] Port #{port} on 127\.0\.0\.1 is in use by another program.*--port=#{port + 1}.*\n\z/, err)
    %w[abc -1 70000 80x].each do |bad|
      _, err, status = run_lynr("serve", @dir, "--port=#{bad}")
      assert_equal [1, 1], [status.exitstatus, err.lines.length], err
    end
    _, err, status = run_lynr("serve", @dir, "--host=203.0.113.7", "--port=0")
    assert_equal [1, 1], [status.exitstatus, err.lines.length], err
    assert_includes err, "Can't listen on 203.0.113.7:0"
  ensure
    taken&.close
  end

  def test_serve_with_a_file_that_does_not_compile
    make_app
    write("ui/pages/index.lynr", "def Index\n  <p>\nend\n")
    _, err, status = run_lynr("serve", @dir, "--port=0")
    assert_equal [1, 1], [status.exitstatus, err.lines.length], err
    assert_includes err, "ui/pages/index.lynr:2:3: Unclosed JSX tag <p>"
  end

  # The bootstrap that fails is run again, never left out: it holds the app's sign-in rules
  def test_a_bootstrap_that_fails_once
    write("lyn.json", '{"bootstrap":"app/boot.rb"}')
    write("ui/pages/index.lynr", INDEX)
    write("app/boot.rb", "$parity_boots = $parity_boots.to_i + 1\nraise 'no database yet' if $parity_boots == 1\n")
    project = Lyn::Project.new(Lyn::Config.load_file(@dir), load: false)
    assert_raises(RuntimeError) { project.refresh! }
    project.refresh!
    assert_equal 2, $parity_boots
  end

  # --- Generators ---------------------------------------------------------------------------------------------------------

  def test_make_writes_lowercase_folders_and_right_names
    make_app
    assert_equal 0, cli("make:page", "Admin/UserReports", @dir).first
    assert_equal 0, cli("make:component", "PriceTag", @dir).first
    assert_equal 0, cli("make:model", "Category", @dir).first
    assert_equal %w[ui/components/price_tag.lynr ui/pages/admin/user_reports.lynr ui/pages/index.lynr],
                 Dir.glob("ui/**/*.lynr", base: @dir).sort
    assert_includes read("app/models/category.rb"), 'table_name "categories"'
    app = Lyn::Http::App.from_config(@dir)
    assert_equal 200, app.handle(request("GET", "/admin/user-reports")).status

    code, out, err = cli("make:page", "Admin/UserReports", @dir)
    assert_equal [1, ""], [code, out], "a page that is there is kept, and not said to be created"
    assert_includes err, "Kept the existing"
    ["../../Escape", ".hidden/Page", "a/../../Up"].each { |name| assert_equal 1, cli("make:page", name, @dir).first, name }
    assert_equal %w[Category], Dir.glob("app/models/*", base: @dir).map { |f| File.read(File.join(@dir, f))[/class (\w+)/, 1] }
    refute File.exist?(File.join(@dir, "ui/escape.lynr"))
  end

  def test_make_writes_where_lyn_json_says
    make_app({ "web/pages/index.lynr" => INDEX, "ui/pages/index.lynr" => nil }, { "sources" => ["web"], "pages" => "web/pages", "components" => "web/parts", "migrations" => "sql" })
    assert_equal [0, 0, 0, 0], [["make:page", "Faq", @dir], ["make:component", "Badge", @dir], ["ui:add", "Pagination", @dir], ["make:migration", "create_posts", @dir]].map { |a| cli(*a).first }
    assert_equal ["web/pages/faq.lynr", "web/pages/index.lynr", "web/parts/Pagination.lynr", "web/parts/badge.lynr"], Dir.glob("web/**/*.lynr", base: @dir).sort
    assert_equal 1, Dir.glob("sql/*_create_posts.rb", base: @dir).length
    assert_equal %w[lyn.json sql web], Dir.children(@dir).reject { |f| f.start_with?(".") }.sort
  end
end
