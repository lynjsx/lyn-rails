# frozen_string_literal: true

require_relative "support/parity_app"

# The Studio, the Admin Console and the project files at their edges, with `lynr serve` as people run it: production,
# folders with spaces, files written on Windows, an app without the usual parts, bodies that are too large
class EdgeCasesTest < Minitest::Test
  include ParityApp

  STUDIO = { "X-Lyn-Studio" => "1", "Content-Type" => "application/json" }.freeze
  ADMIN = { "X-Lyn-Admin" => "1", "Content-Type" => "application/json" }.freeze
  BOOM = "route \"/api/boom\"\ndef boom\n  raise \"a secret detail\"\nend\n"

  # However production is said: an option, the environment, or only the .env that the bootstrap loads
  def test_production_has_no_studio_no_console_and_no_details
    _out, err, status = run_lynr("new", "my shop é")
    assert status.success?, err
    dir = File.join(@dir, "my shop é")
    write("ui/api/boom.lynr", BOOM, dir: dir)
    says_so = File.join(dir, ".env")
    development = File.read(says_so)
    { "--prod" => [["--prod"], {}, development],
      "APP_ENV" => [[], { "APP_ENV" => "production" }, development],
      ".env" => [[], {}, development.sub("APP_ENV=local", "APP_ENV=production")],
      ".env with --no-hot" => [["--no-hot"], {}, development.sub("APP_ENV=local", "APP_ENV=production")] }.each do |how, (options, env, file)|
      File.write(says_so, file)
      serve(dir, *options, env: env) do |call, log|
        assert_equal "200", call.("/").code, how
        ["/_lyn/studio", "/_lyn/studio/api/overview", "/_lyn/studio/api/ui/remote/demo", "/_lyn/admin", "/_lyn/admin/login", "/_lyn/admin/api/schema", "/_lyn/hmr"].each do |path|
          assert_equal "404", call.(path, STUDIO.merge(ADMIN)).code, "#{how}: #{path}"
        end
        assert_equal "404", call.("/_lyn/admin/api/dev-login", ADMIN, "{}").code, how
        boom = call.("/api/boom")
        assert_equal ["500", { "ok" => false, "error" => "Internal Server Error" }], [boom.code, JSON.parse(boom.body)], how
        refute_match(/hmr\.js|lyn-hmr/, call.("/").body, how)
        assert_includes log.call, "hot reload: off", how
        refute_match(/Lyn (Studio|Admin) UI/, log.call, how)
      end
    end
  end

  # The console in production is there when the app asks for it, and closed until someone signs in
  def test_the_console_in_production_with_a_password
    make_app
    ENV["APP_ENV"] = "production"
    ENV["LYN_APP_SECRET"] = "0123456789abcdef0123456789abcdef"
    app = Lyn::Http::App.from_config(@dir, hot: :development)
    refute app.admin_enabled?
    assert_raises(Lyn::Error) { app.admin }
    ENV["LYN_ADMIN_PASSWORD"] = "s3cret-pass"
    app.admin
    assert_equal 200, admin(app, "GET", "/login").status
    assert_equal 401, admin(app, "GET", "/api/schema").status
    assert_equal 403, admin(app, "POST", "/api/dev-login", { id: "1" }).status
    cookie = cookie_of(admin(app, "POST", "/api/login", { email: "admin", password: "s3cret-pass" }))
    assert_equal 200, admin(app, "GET", "/api/schema", cookie: cookie).status
  end

  # Pages that end the program or throw are errors like others; and a stop doesn't wait for an endless statement of Studio
  def test_the_server_survives_pages_that_exit_and_stops_when_told
    write("ui/pages/exits.lynr", "def Exits\n  exit 3\n  <p>x</p>\nend\n")
    write("ui/pages/throws.lynr", "def Throws\n  throw :x\n  <p>x</p>\nend\n")
    write("ui/pages/index.lynr", "def Index\n  <p>here</p>\nend\n")
    write("lyn.json", JSON.generate("pages" => "ui/pages", "database" => "a.sqlite"))
    serve(".") do |call, _log, _port, pid|
      assert_equal %w[500 500 200], %w[/exits /throws /].map { |path| call.(path).code }
      endless = "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT max(x) AS n FROM c"
      ["CREATE TABLE z AS #{endless}", endless].each { |sql| Thread.new { call.("/_lyn/studio/api/db/query", STUDIO, JSON.generate(sql: sql, allowWrite: true)) rescue nil } }
      sleep 0.7
      assert_equal "200", call.("/").code, "others are served meanwhile"
      Process.kill(:TERM, pid)
      Timeout.timeout(15) { Process.wait(pid) }
    rescue Timeout::Error
      Process.kill(:KILL, pid)
      raise
    end
  end

  # A service, a container or cron often has no locale: Ruby takes files, folders and settings for US-ASCII then
  def test_without_a_locale
    env = { "LC_ALL" => "C", "LANG" => "C", "APP_NAME" => "Café" }
    out, err, status = run_lynr("new", "café", env: env)
    assert status.success?, out + err
    write("café/ui/pages/index.lynr", "def Index\n  Page.title(\"Menü\")\n  return <p>é {Lyn::Env.get(\"APP_NAME\")} {Lyn::Db.connection.query(\"SELECT 'ü' AS u\").first[\"u\"]}</p>\nend\n")
    %w[ffi cli].each do |driver|
      serve("café", env: env.merge("LYN_SQLITE_DRIVER" => driver)) do |call, log|
        page = call.("/")
        assert_equal "200", page.code, log.call
        assert_includes page.body.dup.force_encoding(Encoding::UTF_8), "<p>é Café ü</p>", driver
        assert_equal "200", call.("/_lyn/studio/api/ui/catalog", STUDIO).code
      end
    end
  end

  # Development, in a folder whose name has a space and an accent: every page of the Studio finds its files
  def test_a_folder_with_a_space_and_an_accent
    out, _err, status = run_lynr("new", "my shop é", "--preset=saas")
    assert status.success?
    assert_includes out, "lynr migrate 'my shop é' && lynr serve 'my shop é'"
    dir = File.join(@dir, "my shop é")
    out, err, status = run_lynr("migrate", "my shop é")
    assert status.success?, out + err
    serve("my shop é") do |call, log|
      assert_equal "200", call.("/").code, log.call
      get = ->(action) { call.("/_lyn/studio/api/#{action}", STUDIO).then { |r| assert_equal("200", r.code, action) && JSON.parse(r.body) } }
      assert_includes get.("routes")["pages"].map { |p| p["path"] }, "/about"
      assert_includes get.("ui/catalog")["files"], "ui/pages/about.lynr"
      assert_equal ["sqlite", true], get.("db/tables").values_at("driver", "connected")
      assert_equal [], get.("diagnostics")["problems"]
      %w[overview graph services middlewares impersonation migrations queue cache profiler ui/catalog].each { |action| get.(action) }
      made = call.("/_lyn/studio/api/ui/crud", STUDIO, JSON.generate(model: "Order", fields: "title:string, total:float"))
      assert_equal "200", made.code, made.body
      assert_equal "200", call.("/orders").code.sub("302", "200"), "the new page is there without a restart"
      assert_path_exists File.join(dir, "ui/pages/orders.lynr")
    end
  end

  # Windows line endings and a byte order mark, in every file of a project
  def test_files_written_on_windows
    crlf = ->(text) { "\uFEFF#{text.gsub("\n", "\r\n")}" }
    write(".env", crlf.("# settings\nAPP_NAME=\"Sh\u00f6p\"\nMAIL_TOKEN=abcdefghijklmnop # a note\nLATIN=").b + "caf\xE9\r\n".b)
    write("app/boot.rb", crlf.("Lyn::Env.load(File.expand_path(\"../.env\", __dir__))\n"))
    write("ui/pages/index.lynr", crlf.("def rename(name)\n  { \"name\" => name }\nend\n\ndef Index\n  n = state(0)\n  <main>\n    <h1>Hello</h1>\n    <button onClick={-> { n += 1; rename(\"x\") }}>{n}</button>\n  </main>\nend\n"))
    write("database/migrations/001_create_posts.rb", crlf.("Lyn::Db.migration do\n  up { |schema| schema.create(\"posts\") { |t| t.id; t.string(\"title\") } }\n  down { |schema| schema.drop(\"posts\") }\nend\n"))
    write("database/migrations/002_seed.sql", "INSERT INTO posts (title) VALUES ('one\r\ntwo');\r\n-- down\r\nDELETE FROM posts;\r\n")
    write("lyn.json", crlf.(JSON.pretty_generate("name" => "Win", "pages" => "ui/pages", "bootstrap" => "app/boot.rb", "database" => "database/app.sqlite")))
    app = Lyn::Http::App.from_config(@dir, hot: true)
    assert_equal ["Sh\u00f6p", "abcdefghijklmnop", "caf\u00e9"], %w[APP_NAME MAIL_TOKEN LATIN].map { |k| ENV[k] }
    page = app.handle(request("GET", "/"))
    assert_equal 200, page.status, page.body_string
    assert_includes page.body_string, "<h1>Hello</h1>"
    assert_equal [200, []], studio(app, "diagnostics").then { |s, b| [s, b["problems"]] }
    status, body = studio(app, "migrations/run", {})
    assert_equal [200, 2], [status, body["migrations"].count { |m| m["status"] == "ran" }], body.inspect
    assert_equal ["one\r\ntwo"], Lyn::Db.table("posts").get.map { |r| r["title"] }
    assert_equal 200, studio(app, "migrations/rollback", {}).first
    env = studio(app, "overview")
    assert_equal 200, env.first, "a value that is no text doesn't take the overview away"
    assert_equal [200, { "k\r\ney" => 1 }], app.handle(request("POST", "/_lyn/rpc", headers: { "X-Lyn-Rpc" => "1", "Content-Type" => "application/json" }, body: "{\r\n\"fn\":\"rename\",\r\n\"args\":[{\"k\\r\\ney\":1}]\r\n}\r\n")).then { |r| [r.status, (parse(r)["result"] || parse(r)["data"])["name"]] }
  end

  # Nothing but one file: no lyn.json, no .env, no database, no jobs, no cache, no components, no public folder
  def test_an_app_with_nothing_but_a_page
    write("ui/pages/index.lynr", INDEX)
    app = Lyn::Http::App.from_config(@dir, hot: true)
    assert_equal 200, app.handle(request("GET", "/")).status
    views = %w[overview routes graph services middlewares impersonation db/tables migrations queue cache profiler ui/catalog diagnostics].to_h { |a| [a, studio(app, a)] }
    views.each { |action, (status, _)| assert_equal 200, status, action }
    assert_equal [false, []], views["db/tables"][1].values_at("connected", "tables")
    assert_equal [false, []], views["migrations"][1].values_at("connected", "migrations")
    assert_equal [], views["impersonation"][1]["accounts"]
    %w[db/query migrations/run migrations/rollback].each { |action| assert_equal 400, studio(app, action, { sql: "SELECT 1" }).first, action }
    assert_equal 200, admin(app, "GET", "/api/schema").status
    assert_equal ["ui/pages/index.lynr", ".lyn-cache/studio/on.json"].sort, Dir.glob("**/*", File::FNM_DOTMATCH, base: @dir).select { |f| File.file?(File.join(@dir, f)) }.sort, "looking creates nothing but the note that Studio is in use"
  end

  # "pages": false, or no page in the folder, or no folder at all
  def test_an_app_without_pages
    write("ui/api/ping.lynr", "route \"/api/ping\"\ndef ping\n  { \"pong\" => true }\nend\n")
    [{ "pages" => false }, { "pages" => "ui/pages" }, { "pages" => "nowhere/at all" }].each do |config|
      write("lyn.json", JSON.generate({ "sources" => ["ui"], "database" => "database/#{config['pages'].inspect.hash}.sqlite" }.merge(config)))
      app = Lyn::Http::App.from_config(@dir, hot: true)
      assert_equal [200, 404], [app.handle(request("GET", "/api/ping")).status, app.handle(request("GET", "/")).status], config
      status, routes = studio(app, "routes")
      assert_equal [200, [], ["/api/ping"]], [status, routes["pages"], routes["endpoints"].map { |e| e["path"] }], config
      %w[overview graph middlewares diagnostics].each { |a| assert_equal 200, studio(app, a).first, "#{config} #{a}" }
      assert_equal 200, admin(app, "GET", "/api/schema").status
      status, body = studio(app, "ui/crud", { model: "Note", fields: "title:string" })
      if config["pages"] == false
        assert_equal [422, true], [status, body["error"].to_s.include?("pages")], body.inspect
        assert_empty Dir.glob("**/note*", base: @dir)
      else
        assert_equal 200, status, body.inspect
        assert_equal ["#{config['pages']}/notes.lynr"], Dir.glob("**/notes.lynr", base: @dir)
      end
      FileUtils.rm_rf([File.join(@dir, "ui/pages"), File.join(@dir, "nowhere"), File.join(@dir, "app"), File.join(@dir, "database")])
      reset_lyn!
    end
  end

  # More than is read: refused before anything of it is run or kept
  def test_bodies_that_are_too_large
    app = make_app
    users_table!
    ENV["LYN_ADMIN_PASSWORD"] = "s3cret-pass"
    app = Lyn::Http::App.from_config(@dir, hot: true)
    big = "x" * (app.project.config.max_json_bytes + 1)
    %w[db/query cache/forget env/reveal ui/install ui/crud impersonation/start].each do |action|
      status, body = studio(app, action, JSON.generate(sql: big, key: big, bundle: big, model: big, id: big))
      assert_equal 413, status, action
      assert_kind_of String, body["error"]
    end
    assert_equal 413, admin(app, "POST", "/api/login", JSON.generate(email: "admin", password: big)).status
    cookie = cookie_of(admin(app, "POST", "/api/login", { email: "admin", password: "s3cret-pass" }))
    ["/api/invoke", "/api/rbac/roles"].each { |path| assert_equal 413, admin(app, "POST", path, JSON.generate(id: big, name: big), cookie: cookie).status, path }
    assert_equal 2, Lyn::Db.table("users").count
    # Over the wire, by its length alone
    serve(@dir) do |call|
      res = call.("/_lyn/studio/api/db/query", STUDIO, "{\"sql\":\"#{'x' * (11 * 1024 * 1024)}\"}") rescue nil # (it may hang up while we still send)
      assert_equal "413", res.code if res
      assert_equal "200", call.("/").code
    end
  end

  # Another program changed or removed what the page shows: say so, and go on
  def test_things_that_went_away_meanwhile
    app = make_app({ "ui/components/card.lynr" => "def Card\n  <b>x</b>\nend\n" })
    Lyn::Db.connect(File.join(@dir, "x.sqlite"))
    assert_equal 404, studio(app, "db/rows?table=gone").first
    assert_equal 404, studio(app, "queue/retry", { id: 99 }).first
    FileUtils.rm(File.join(@dir, "ui/components/card.lynr"))
    assert_equal 404, studio(app, "ui/export", { file: "ui/components/card.lynr" }).first
    assert_equal 200, studio(app, "routes").first
    FileUtils.rm_rf(File.join(@dir, "ui"))
    assert_equal [200, []], studio(app, "routes").then { |s, b| [s, b["pages"]] }
  end
end
