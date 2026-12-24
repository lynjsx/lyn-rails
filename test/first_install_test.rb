# frozen_string_literal: true

require_relative "support/parity_app"
require_relative "../lib/lyn/cli"
require "shellwords"

# The first hour with Lyn, as the README, the guides and the printed next steps say it: `lynr new` with each starter,
# signing up, a page of `lynr make:crud`, migrations, and what refuses to run
class FirstInstallTest < Minitest::Test
  include ParityApp

  REPO = File.expand_path("..", __dir__)
  KEYS = %w[APP_KEY APP_NAME DB_DATABASE BUNDLE_GEMFILE LYN_SQLITE_DRIVER].freeze

  def setup
    super
    KEYS.each { |key| ENV.delete(key) }
    @back = Dir.pwd
    Dir.chdir(@dir)
  end

  def teardown
    Dir.chdir(@back)
    super
  end

  # In this process: what it printed, and that it ended with `code`
  def lynr(*args, code: 0)
    got = nil
    out, err = capture_io { got = Lyn::Cli.run(args) }
    assert_equal code, got, "#{args.join(' ')}: #{out}#{err}"
    out + err
  end

  # As a person's shell runs it, in a process of its own
  def shell(script, dir: @dir, code: 0, **env)
    out, status = Open3.capture2e({ **KEYS.to_h { |key| [key, nil] }, **env.transform_keys(&:to_s) }, "sh", "-ec", script, chdir: dir)
    assert_equal code, status.exitstatus, out
    out
  end

  def command(line) = "#{RbConfig.ruby.shellescape} #{LYNR.shellescape} #{line}"

  # An app with its migrations run, in this process: its folder
  def new_app(name = "my-app", *options)
    reset_lyn!
    KEYS.each { |key| ENV.delete(key) }
    lynr("new", name, *options)
    lynr("migrate", name) unless options.include?("--minimal")
    File.join(@dir, name)
  end

  def client(root, hot: true)
    Lyn::Testing::AppTester.new(Lyn::Http::App.from_config(root, hot: hot))
  end

  # A visitor with cookies
  class Visitor
    def initialize(app)
      @app = app
      @cookies = {}
    end

    def ask(method, path, body = "", type = "application/x-www-form-urlencoded", more = {})
      headers = { "Host" => ParityApp::HOST, "Content-Type" => type, "Cookie" => @cookies.map { |k, v| "#{k}=#{v}" }.join("; ") }.merge(more)
      res = @app.handle(Lyn::Http::Request.build(method: method, path: path, headers: headers, body: body, remote_addr: "127.0.0.1"))
      Array(res.headers["set-cookie"]).flat_map { |line| line.split("\n") }.each do |line|
        name, value = line[/\A[^;]*/].split("=", 2)
        value.empty? ? @cookies.delete(name) : @cookies[name] = value
      end
      res
    end

    def at(method, path, fields = {})
      res = ask(method, path, URI.encode_www_form(fields))
      [res.status, res.headers["location"]].compact.join(" ")
    end

    def page(path) = ask("GET", path).body_string

    def rpc(function, *args)
      res = ask("POST", "/_lyn/rpc", JSON.generate("fn" => function, "args" => args), "application/json", { "X-Lyn-Rpc" => "1" })
      [res.status, JSON.parse(res.body_string)["result"]]
    end

    def sign_up(name, email)
      at("POST", "/register", name: name, email: email, password: "correct horse")
    end
  end

  def visitor(tester) = Visitor.new(tester.app)

  def tree(root) = Dir.glob("**/*", File::FNM_DOTMATCH, base: root).reject { |f| File.basename(f) == "." }.sort

  # --- new ---------------------------------------------------------------------------------------------------------

  def test_the_printed_steps_run_as_they_are
    Lyn::Starters::PRESETS.each do |preset|
      name = "my #{preset}'s app"
      steps = shell(command("new #{name.shellescape} --#{preset}")).split("Next steps:\n").last.lines.filter_map { |line| line[/\A  (.*)/, 1] }
      assert_equal "cd 'my #{preset}'\\''s app'", steps.first
      assert_equal preset != "minimal", steps[1].end_with?(" migrate"), preset
      assert_equal LYNR, steps[1].split.first, "the program by its path, when the shell has another lynr or none"
      before = steps.take_while { |step| !step.end_with?(" serve") }
      assert_match(%r{\AOpen http://127\.0\.0\.1:8080}, steps[before.length + 1])
      assert_match(%r{\ALyn Studio.*/_lyn/studio\z}, steps[before.length + 2])
      shell([*before, "#{LYNR} check"].join("\n"))
      serve(name) { |call, log| assert_equal "200", call.(preset == "api" ? "/api/items" : "/").code, log.call }
    end
  end

  def test_the_name_of_the_command
    bin = File.join(@dir, "bin")
    home = File.join(@dir, "home")
    FileUtils.mkdir_p([bin, home])
    File.symlink(LYNR, File.join(bin, "lynr"))
    path = [bin, File.dirname(RbConfig.ruby), ENV["PATH"]].join(File::PATH_SEPARATOR)
    assert_includes shell("lynr new one --minimal", PATH: path, HOME: home), "\n  lynr serve\n"
    write("other/lynr", "#!/bin/sh\nexit 3\n")
    File.chmod(0o755, "other/lynr")
    assert_includes shell("#{bin}/lynr new two --minimal", PATH: "#{@dir}/other:#{path}", HOME: home), "\n  #{bin}/lynr serve\n"
    assert_empty Dir.children(home), "nothing in the home folder"
    # With Bundler
    cli = Lyn::Cli.new([])
    ENV["BUNDLE_GEMFILE"] = File.join(@dir, "Gemfile")
    bundler = defined?(::Bundler) ? nil : Object.const_set(:Bundler, Module.new)
    assert_equal "bundle exec lynr", cli.send(:command, File.join(@dir, "app"))
    assert_equal "BUNDLE_GEMFILE=#{@dir}/Gemfile bundle exec lynr", cli.send(:command, "/elsewhere")
  ensure
    Object.send(:remove_const, :Bundler) if bundler
  end

  def test_a_folder_with_files_is_refused
    write("site/notes.txt", "mine")
    assert_includes lynr("new", "site", code: 1), "site holds files already (notes.txt)"
    assert_equal %w[notes.txt], tree("site")
    FileUtils.mkdir_p(%w[empty repo/.git])
    refute_includes shell("cd empty && #{command('new . --minimal')}"), "  cd"
    lynr("new", "repo", "--minimal")
    assert_includes lynr("new", "x", "--preset=nope", code: 1), "Unknown preset 'nope': presets are default, minimal, api, saas"
    assert_includes lynr("new", "x", "--api", "--saas", code: 1), "One starter at a time: api or saas"
    refute_path_exists "x"
    assert_includes lynr("new", "-x", code: 1), "has no option -x"
    assert_equal ["Café Olé", "My App", "My Shop 2"], ["/tmp/café-olé", "/tmp/--", "my_shop.2"].map { |folder| Lyn::Starters.app_name(folder) }
  end

  def test_env_is_private_and_git_leaves_out_what_is_made
    before = File.umask(0)
    root = new_app
    assert_equal 0o600, File.stat("#{root}/.env").mode & 0o777
    File.umask(before)
    lynr("build", root)
    lynr("cache", root)
    write("my-app/dist/x", "")
    write("my-app/build/x", "")
    out = shell("git init -q . && git status --porcelain -uall", dir: root)
    refute_match(%r{\.env|\.lyn-cache|sqlite|dist/|build/}, out)
    assert_includes out, "ui/pages/index.lynr"
  ensure
    File.umask(before)
  end

  def test_a_machine_without_sqlite
    Dir.mkdir("none")
    ENV["PATH"] = File.join(@dir, "none")
    ENV["LYN_SQLITE_DRIVER"] = "cli"
    assert_includes lynr("new", "bare"), "Before that: the app's database needs SQLite. Install it: sudo apt install sqlite3 (Ubuntu, Debian) or brew install sqlite (macOS)"
    said = lynr("migrate", "bare", code: 1)
    assert_match(/\A\[lyn-ruby\] Could not start the sqlite3 command-line tool .*Install it: sudo apt install sqlite3.*\n\z/, said, "in one line")
    refute_includes lynr("new", "bare2", "--minimal"), "SQLite"
  end

  # --- the starters --------------------------------------------------------------------------------------------------

  def test_signing_up_in_and_out
    %w[default saas].each do |preset|
      t = client(new_app(preset, "--#{preset}"))
      ada = visitor(t)
      %w[/ /about /register /login].each { |path| assert_equal "200", ada.at("GET", path), path }
      assert_equal "302 /login?next=%2Fdashboard", ada.at("GET", "/dashboard")
      form = { name: "Ada", email: " Ada@Example.com ", password: "correct horse" }
      assert_equal "302 /register?error=invalid", ada.at("POST", "/register", form.merge(password: "short"))
      assert_equal "302 /register?error=invalid", ada.at("POST", "/register", form.merge(name: " "))
      assert_includes ada.page("/register?error=invalid"), "8 characters or more."
      assert_equal "302 /dashboard", ada.at("POST", "/register", form)
      assert_includes ada.page("/dashboard"), "You are signed in as ada@example.com, with the role member."
      row = Lyn::Db.table("users").first
      assert_equal %w[Ada member], row.values_at("name", "role")
      assert_match(/\Apbkdf2/, row["password_hash"])
      assert_equal "302 /register?error=taken", visitor(t).at("POST", "/register", form)
      assert_includes ada.page("/register?error=taken"), "There is an account"
      assert_equal "302 /", ada.at("POST", "/logout")
      assert_equal "302 /login?next=%2Fdashboard", ada.at("GET", "/dashboard")
      assert_equal "302 /login?error=1", ada.at("POST", "/login", email: "ada@example.com", password: "wrong")
      assert_equal "302 /login?error=1", ada.at("POST", "/login", email: "nobody@example.com", password: "wrong")
      assert_includes ada.page("/login?error=1"), "Wrong e-mail address or password."
      assert_equal "302 /dashboard", ada.at("POST", "/login", email: "ADA@example.com", password: "correct horse")
      assert_equal "429", Array.new(12) { visitor(t).at("POST", "/login", email: "ada@example.com", password: "x") }.last
      moved = %w[/auth/login /auth/signup].map { |path| ada.at("GET", path) }
      assert_equal preset == "saas" ? ["302 /login", "302 /register"] : %w[404 404], moved
    end
  end

  # Two requests for one address at the same moment: the table's unique index refuses the second
  def test_an_address_that_is_taken_meanwhile
    app = client(new_app)
    visitor(app).sign_up("Ada", "ada@example.com")
    first = Lyn::Db::Query.instance_method(:first)
    asked = 0
    Lyn::Db::Query.define_method(:first) { (asked += 1) == 1 ? nil : first.bind_call(self) }
    assert_equal "302 /register?error=taken", visitor(app).sign_up("Eve", "ada@example.com")
    assert_equal 1, Lyn::Db.table("users").count
  ensure
    Lyn::Db::Query.define_method(:first, first) if first
  end

  def test_the_answer_takes_as_long_without_an_account
    client(new_app)
    Lyn::Db.table("users").insert("name" => "Bo", "email" => "bo@example.com", "password_hash" => Lyn::Auth.hash_password("correct horse"))
    now = -> { Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) } # (a busy machine doesn't count)
    took = lambda do |email|
      Array.new(3) do
        from = now.call
        Lyn::Auth.attempt(email: email, password: "x")
        now.call - from
      end.min
    end
    took.("nobody@example.com")
    ratio = took.("nobody@example.com") / took.("bo@example.com")
    assert_includes 0.5..2, ratio
  end

  def test_projects_belong_to_who_made_them
    t = client(new_app("shop", "--saas"))
    ada, bob, nobody = Array.new(3) { visitor(t) }
    %w[/projects /settings /dashboard].each { |path| assert_equal "302 /login?next=#{CGI.escape(path)}", nobody.at("GET", path) }
    [["add_project", "x", "free"], ["delete_project", 1], ["save_name", "x"]].each { |call| assert_equal 401, nobody.rpc(*call).first, call.first }
    refute_equal 200, nobody.rpc("my_projects").first, "not to be called from a browser"
    ada.sign_up("Ada", "ada@example.com")
    bob.sign_up("Bob", "bob@example.com")
    assert_equal [200, [{ "id" => 1, "name" => "Moon", "plan" => "pro" }]], ada.rpc("add_project", "Moon", "pro")
    assert_equal [422, 422], [ada.rpc("add_project", " ", "pro").first, ada.rpc("add_project", "x", "gold").first]
    assert_equal [200, []], bob.rpc("delete_project", 1)
    refute_includes bob.page("/projects"), "Moon"
    assert_includes ada.page("/projects"), "Moon"
    assert_equal [200, "Ada L."], ada.rpc("save_name", " Ada L. ")
    assert_equal ["Ada L.", "Bob"], Lyn::Db.table("users").order_by("id").get.map { |row| row["name"] }
  end

  def test_the_starters_in_a_browser
    b = client(new_app("shop", "--saas")).browser("/register")
    b.fill('input[name="name"]', "Ada").fill('input[name="email"]', "ada@example.com").fill('input[name="password"]', "correct horse")
    b.click("button", text: "Sign up").assert_path("/dashboard").assert_see("Hello, Ada")
    b.visit("/projects").fill("input", "Moon").select("select", "pro").click("button", text: "Add project").assert_text("li", "Moon (pro)")
    b.click("button", text: "Delete").assert_dont_see("Moon (pro)")
    b.fill("input", " ").click("button", text: "Add project").assert_see("Give the project a name")
    b.visit("/settings").fill("input", "Ada L.").click("button", text: "Save").assert_see("Saved.")
    b.visit("/dashboard").assert_see("Hello, Ada L.").assert_no_errors
    b.visit("/").click("button", text: "Clicked 0 times").assert_see("Clicked 1 times").click("button", text: "Call Ruby Server")
    b.assert_see("Hello Ruby Dev from Ruby").assert_no_errors
  ensure
    b&.close
  end

  def test_the_json_starter
    root = new_app("my-api", "--api")
    assert_empty Dir.glob("#{root}/ui/pages/*")
    t = client(root)
    assert_equal true, t.get("/api/health").assert_ok.json["ok"]
    assert_equal({ "id" => 7, "q" => "x" }, t.get("/api/echo/7?q=x").json)
    assert_equal({ "id" => 1, "title" => "Moon" }, t.post_json("/api/items", { "title" => "Moon" }).assert_status(201).json)
    t.post_json("/api/items", { "title" => "x" }).assert_status(422)
    assert_equal({ "items" => [{ "id" => 1, "title" => "Moon" }] }, t.get("/api/items").json)
    assert_equal({ "deleted" => 1 }, t.delete_json("/api/items/1").json)
  end

  def test_titles
    root = new_app("my-shop", "--minimal")
    write("my-shop/ui/pages/plain.lynr", "def Plain\n  return <p>x</p>\nend\n")
    t = client(root)
    { "/" => "My Shop", "/plain" => "My Shop", "/about" => "About" }.each { |path, title| t.get(path).assert_see("<title>#{title}</title>") }
    write("my-shop/lyn.json", "{}")
    assert_equal "My Shop", Lyn::Config.load_file(root).title, ".env's APP_NAME"
    ENV.delete("APP_NAME")
    assert_equal ["my-shop", "Lyn Ruby"], [Lyn::Config.load_file(root).title, Lyn::Config.new(root: "/").title]
  end

  # The page that README.md begins with, pasted into a new app after the commands above it
  def test_the_first_page_of_the_readme
    text = File.read(File.join(REPO, "README.md"), encoding: "UTF-8")
    code = ->(name) { text[/```ruby\n# #{Regexp.escape(name)}\n(.*?)```/m, 1] || flunk("README.md has a #{name}") }
    ["lynr new my-app", "cd my-app", "lynr migrate", "lynr serve", "lynr make:migration create_notes"].each { |step| assert_match(/^#{step}$/, text) }
    %w[default minimal].each do |preset|
      root = new_app(preset, "--#{preset}")
      lynr("make:migration", "create_notes", root)
      File.write(Dir.glob("#{root}/database/migrations/*_create_notes.rb").first, code.("database/migrations/..._create_notes.rb"))
      lynr("migrate", root)
      File.write("#{root}/ui/pages/index.lynr", code.("ui/pages/index.lynr"))
      assert_includes lynr("check", root), "No problems"
      v = visitor(client(root))
      assert_equal "200", v.at("GET", "/"), preset
      assert_equal [200, 422], [v.rpc("save_note", "Milk").first, v.rpc("save_note", "x").first]
      assert_match(/<li[^>]*>Milk/, v.page("/"))
      assert_includes v.page("/"), "<title>Notes (1)</title>"
    end
  end

  # Every page of the guide, in the app that its first commands make
  def test_the_pages_of_the_guide
    text = File.read(File.join(REPO, "docs/getting-started.md"), encoding: "UTF-8")
    root = new_app
    pages = text.scan(%r{^```ruby\n# (ui/pages/\S+\.lynr)\n(.*?)^```}m).to_h
    pages.each { |file, page| write("my-app/#{file}", page) }
    assert_includes lynr("check", root), "No problems"
    v = visitor(client(root))
    { "/hello" => "Hello, Lyn!", "/clicks" => "Click counter", "/greeting" => "Say hello to the server", "/users/7" => "User number 7", "/" => "My App" }.each do |path, words|
      assert_includes v.page(path), words
    end
    assert_includes v.rpc("make_greeting", "Ana").last, "Hello, Ana!"
    assert_equal "404", v.at("GET", "/does-not-exist")
    assert_includes v.page("/does-not-exist"), "We could not find that page"
    said = lynr("new", "other")
    assert_includes text, said.lines.last(7).join.gsub("cd other", "cd my-app"), "what new prints is what the guide shows"
  end

  # --- make:crud -----------------------------------------------------------------------------------------------------

  def test_the_page_works_and_says_who_may_open_it
    root = new_app
    Dir.chdir(root)
    said = lynr("make:crud", "Product", "--fields=name:string,price:float")
    assert_match(/Created \S+_create_products\.rb, and the table products/, said)
    assert_includes said, "Open http://127.0.0.1:8080/products"
    assert_includes said, "Whoever is signed in may open the page and change its rows: sign up at http://127.0.0.1:8080/register."
    refute_match(/ migrate$/, said)
    lynr("make:crud", "Product", "--auth", "--force")
    ada = visitor(client(root))
    assert_equal "302 /login?next=%2Fproducts", ada.at("GET", "/products")
    assert_equal 401, ada.rpc("save_product", 0, { "name" => "Tea", "price" => "3.5" }).first
    ada.sign_up("Ada", "ada@example.com")
    assert_equal [200, 1], ada.rpc("save_product", 0, { "name" => "Tea", "price" => "3.5" })
    assert_includes ada.page("/products"), "Tea"
    assert_includes lynr("make:crud", "Product", "--public", "--force"), "Everybody may open the page and change its rows (--public)."
    client(root).get("/products").assert_ok
  end

  def test_migrations_that_wait_are_named
    lynr("new", "shop")
    assert_match(%r{Next steps:\n  \S+ migrate \S+/shop\n  \S+ serve \S+/shop\n}, lynr("make:crud", "Product", "shop", "--fields=name:string"))
    assert_includes lynr("make:crud", "User", "shop", code: 1), "_create_users.rb makes the table users, and hasn't run yet: run it first (lynr migrate)"
    assert_includes lynr("migrate", "shop"), "create_users"
  end

  def test_the_accounts_are_for_admins
    root = new_app
    Dir.chdir(root)
    said = lynr("make:crud", "User")
    assert_includes said, "Only an account with the role admin may open the page: sign up at http://127.0.0.1:8080/register"
    ada = visitor(client(root))
    assert_equal "302 /login?next=%2Fusers", ada.at("GET", "/users")
    ada.sign_up("Ada", "ada@example.com")
    assert_equal ["403", 403], [ada.at("GET", "/users"), ada.rpc("list_users").first]
    shell(said[/give your account the role:\n  (.*)/, 1].sub("you@example.com", "ada@example.com"), dir: root)
    page = ada.page("/users")
    assert_includes page, "ada@example.com"
    refute_includes page, "pbkdf2"
    assert_includes lynr("make:crud", "User", "--public", "--force"), "Everybody"
  end

  def test_an_ability_and_apps_without_a_sign_in
    root = new_app
    assert_includes lynr("make:crud", "Tag", root, "--fields=name:string", "--ability=tags"), "the permission tags, or with the role admin"
    assert_includes lynr("make:crud", "Tag", root, "--auth", "--public", code: 1), "exclude each other"
    # Another users table, and a sign-in without a sign-up
    Lyn::Db.connection.execute("ALTER TABLE users RENAME COLUMN role TO job")
    File.delete("#{root}/ui/pages/register.lynr")
    assert_includes lynr("make:crud", "Tag", root, "--ability=tags", "--force"), "sign in at http://127.0.0.1:8080/login, and give your account the permission tags at"
    # Another database
    project = Lyn::Project.from_config(root)
    Lyn::Db.connect(":memory:")
    assert_includes Lyn::Cli.new([]).send(:who_may_open, project, { guard: 'auth "admin"' }, "http://x"), "(in the app's database)"
    bare = new_app("bare", "--minimal")
    said = lynr("make:crud", "Tag", bare, "--fields=name:string")
    assert_includes said, "this app has no sign-in: there is no page at /login"
    assert_includes said, "--public --force"
  end

  def test_wrong_fields_write_nothing
    root = new_app
    before = tree(root)
    [["--fields=price:money"], ["--fields=name:string:maybe"], ["--fields=name:string", "--fast"], ["--fields=name:string", "extra"], []].each do |args|
      lynr("make:crud", "Thing", root, *args, code: 1)
    end
    assert_equal before, tree(root)
  end

  def test_studio_keeps_the_accounts_for_admins
    app = client(new_app).app
    [[{ model: "users", auth: false }, "Paginated table, for admins"], [{ model: "Tag", fields: "name:string", auth: true }, "Paginated table, for signed-in people; database/migrations/"],
     [{ model: "Tag", auth: false, force: true, virtual: true }, "VirtualList, open to everybody"]].each do |given, mode|
      status, out = studio(app, "ui/crud", given)
      assert_equal [200, %w[component mode ok path route table]], [status, out.keys.sort], out
      assert out["mode"].start_with?(mode), out["mode"]
    end
  end

  # --- migrations ----------------------------------------------------------------------------------------------------

  def test_migrations_run_in_the_order_they_were_made
    root = new_app("shop", "--minimal")
    %w[create_notes add_color_to_notes a_third].each { |name| lynr("make:migration", name, root) }
    made = Lyn::Db::Migrator.files("#{root}/database/migrations").map(&:first)
    assert_equal %w[create_notes add_color_to_notes a_third], made.map { |name| name[18..] }
    assert_match(/\A\d{4}_\d\d_\d\d_\d{6}_create_notes\z/, made.first)
    now = Time.new(2026, 12, 31, 23, 59, 59, "+00:00")
    stamps = [[], ["2026_12_31_235959_x.rb"], ["20260101000000_old.sql"], ["2030_01_01_000000_later.rb", "0001_first.sql"], ["2026_99_99_000000_no_time.rb"], ["notes.txt"]].map do |files|
      dir = Dir.mktmpdir(nil, @dir)
      files.each { |file| File.write(File.join(dir, file), "") }
      Lyn::Db::Migrator.new_stamp(dir, now.getlocal("+08:00"))
    end
    assert_equal %w[2026_12_31_235959 2027_01_01_000000 2026_12_31_235959 2030_01_01_000001 2026_99_99_000001 2026_12_31_235959], stamps
  end

  # An app whose bootstrap migrates does that when it is served, not in a command
  def test_the_commands_do_what_they_say
    root = new_app("shop", "--minimal")
    lynr("make:migration", "create_notes", root)
    write("shop/app/boot.rb", <<~RUBY)
      Lyn::Db.connect(File.expand_path("../database/app.sqlite", __dir__))
      Lyn::Db::Migrator.new.run([["by_hand", "CREATE TABLE by_hand (id INTEGER)"]])
      Lyn::Db::Migrator.new.run_dir(File.expand_path("../database/migrations", __dir__))
      Lyn::Db.table("notes").count
    RUBY
    run = ->(line) { shell(command(line), dir: root) }
    assert_match(/^pending  \S+_create_notes$/, run.("migrate:status"))
    assert_match(/\AMigrated: \S+_create_notes\n\z/, run.("migrate"))
    assert_match(/\ARolled back: \S+_create_notes\n\z/, run.("migrate:rollback"))
    assert_match(/^pending /, run.("migrate:status"))
    assert_equal "Nothing to roll back.\n", run.("migrate:rollback")
    serve("shop") { |call, log| assert_equal "200", call.("/").code, log.call }
    assert_match(/^ran +by_hand/, run.("migrate:status"))
    assert_includes lynr("migrate:rollback", root, "--steps=x", code: 1), "--steps is a number from 1, not x"
  end

  def test_commands_without_a_database
    write("bare/lyn.json", "{}")
    %w[migrate migrate:status migrate:rollback].each { |name| assert_includes lynr(name, "bare", code: 1), "No database: set \"database\" in lyn.json" }
    assert_includes lynr("make:crud", "Tag", "bare", "--fields=a:string", code: 1), "No database"
    write("wrong/lyn.json", '{"bootstrap": "boot.rb"}')
    assert_includes lynr("migrate", "wrong", code: 1), "does not exist"
    write("wrong/boot.rb", "raise 'no such setting'\n")
    assert_equal "no such setting", assert_raises(RuntimeError) { Lyn::Cli.run(["migrate", "wrong"]) }.message
    lynr("new", "empty", "--minimal")
    assert_equal "No migrations in #{@dir}/empty/database/migrations.\n", lynr("migrate:status", "empty")
  end

  # --- commands ------------------------------------------------------------------------------------------------------

  def test_a_folder_without_an_app
    Dir.mkdir("empty")
    ["check", "serve", "build", "cache", "clear", "list", "migrate", "migrate:status", "migrate:rollback", "make:page x", "make:component X", "make:model X",
     "make:migration x", "make:crud X --fields=a:string", "ui:add DataTable", "ui:add --all", "schedule:list", "schedule:run", "queue:work --once",
     "queue:failed", "queue:retry --all", "split:plan"].each do |line|
      assert_equal "There is no lyn.json in #{@dir}/empty or above: lynr new my-app makes an app\n", Dir.chdir("empty") { lynr(*line.split, code: 1) }
      assert_empty Dir.children("empty"), line
    end
    assert_equal "There is no folder nowhere\n", lynr("check", "nowhere", code: 1)
    # From a folder below the app's, by its lyn.json, and an app that has none
    lynr("new", "app", "--minimal")
    assert_includes Dir.chdir("app/ui/pages") { lynr("check") }, "No problems in 4 files"
    assert_includes lynr("check", "app/lyn.json"), "No problems in 4 files"
    write("old/ui/pages/index.lynr", INDEX)
    assert_includes lynr("check", "old"), "No problems in 1 files"
  end

  def test_a_rails_app
    write("shop/config/application.rb", "raise 'only inside Rails'\n")
    write("shop/app/views/lyn/pages/index.lynr", "Rails.application\n#{INDEX}")
    write("shop/app/components/badge.lynr", "def Badge\n  return <b>x</b>\nend\n")
    assert_equal "No problems in 2 files of this Rails app (app/views/lyn, app/components).\n", lynr("check", "shop")
    assert_equal({ "ok" => true, "files" => 2, "errors" => [] }, JSON.parse(lynr("check", "shop", "--format=json")))
    write("shop/app/components/badge.lynr", "def Badge\n  return <b>x</i>\nend\n")
    assert_includes lynr("check", "shop", code: 1), "app/components/badge.lynr:2:"
    assert_equal "This is a Rails app, which serves its Lyn pages itself: bin/rails server\n", lynr("serve", "shop", code: 1)
  end

  def test_unknown_commands_and_options
    lynr("new", "app", "--minimal")
    before = tree("app")
    serve = "It has --port, --host, --hot, --no-hot, --prod, --split, --only, --replicas, --split-port: see lynr help serve"
    { %w[migrat] => "There is no command migrat: see lynr help",
      ["a b"] => "There is no command 'a b': see lynr help",
      %w[help migrat] => "There is no command migrat: see lynr help",
      %w[serve app --prot=1] => "lynr serve has no option --prot. #{serve}",
      %w[serve app -p] => "lynr serve has no option -p. #{serve}",
      %w[clear app --all] => "lynr clear has no option --all: see lynr help clear",
      %w[schedule:run app --x] => "lynr schedule:run has no option --x: see lynr help schedule:run",
      %w[serve app --port] => "--port needs a value: --port=...",
      %w[serve app --replicas=2] => "--replicas and --split-port go with --split",
      %w[list app --json=1] => "--json takes no value",
      %w[check a b] => "b is one argument too many. Usage: lynr check [folder] [--format=...]",
      %w[check app --format=xml] => "--format is text, json or github, not xml",
      %w[compile nothing.lynr] => "There is no file nothing.lynr",
      %w[make:page] => "Usage: lynr make:page <name> [folder]",
      %w[make:migration ! app] => "A migration's name is letters, digits and _: create_posts",
      %w[ui:add Nope app] => "The kit has no Nope: it has DataTable, Pagination, VirtualList" }.each do |args, said|
      assert_equal "#{said}\n", lynr(*args, code: 1)
    end
    assert_equal before, tree("app")
  end

  def test_help
    all = lynr("help")
    Lyn::Cli::COMMANDS.each_key { |name| assert_match(/^  lynr #{Regexp.escape(name)} /, all) }
    assert_equal all, lynr
    assert_includes lynr("help", "make:crud"), "Usage: lynr make:crud <Name> [folder] [--fields=...] [--public] [--auth]"
    assert_equal lynr("help", "serve"), lynr("serve", "--help")
    assert_includes lynr("serve", "-h"), "[--split[=...]]"
    refute_includes lynr("help", "schedule:run"), "studio"
    assert_equal lynr("version"), lynr("--version")
  end

  def test_lists_that_are_empty_and_the_whole_kit
    lynr("new", "app", "--minimal")
    assert_equal ["No scheduled tasks.\n", "No failed jobs.\n", "No failed jobs.\n"], [lynr("schedule:list", "app"), lynr("queue:failed", "app"), lynr("queue:retry", "--all", "app")]
    assert_equal 3, lynr("ui:add", "--all", "app").scan(/^Created /).length
    assert_equal 3, lynr("ui:add", "--all", "app").scan(/^Kept .*, which is there already$/).length
    assert_equal 3, lynr("ui:add", "--all", "app", "--force").scan(/^Created /).length
    assert_includes lynr("ui:add", "DataTable", "app", code: 1), "--force"
    assert_includes lynr("check", "app"), "No problems in 7 files"
  end

  # --- running -------------------------------------------------------------------------------------------------------

  def test_a_built_app_runs_in_production
    root = new_app("app", "--minimal")
    File.delete("#{root}/.env")
    env = %w[APP_ENV LYN_ENV RACK_ENV RAILS_ENV].to_h { |key| [key.to_sym, nil] }
    stage = lambda do |**more|
      shell(%(#{RbConfig.ruby.shellescape} -r#{REPO}/lib/lyn_ruby -e 'Lyn::Http::App.from_config("app"); print Lyn::Config.production?'), **env, **more)
    end
    assert_equal "false", stage.call
    assert_includes lynr("build", root), "it runs in production too, unless LYN_ENV or APP_ENV says otherwise"
    said = stage.call
    assert_equal ["true", 2], [said[/\w+\z/], said.lines.length], said
    assert_includes said, "[lyn-ruby] APP_KEY is not set (nor LYN_APP_SECRET): in production nobody can sign in without one."
    assert_equal "true", stage.call(APP_KEY: "x" * 40)
    assert_equal "false", stage.call(APP_ENV: "development")
    assert_equal "true", stage.call(RACK_ENV: "development", APP_KEY: "x" * 40), "what Puma says by itself is no word"
    # Where one develops, it is developed: also after a build
    serve("app", env: env.transform_keys(&:to_s)) { |call, log| assert_equal "200", call.("/_lyn/studio").code, log.call }
    # Moved with its build
    File.rename("app", "moved")
    write("moved/ui/pages/index.lynr", "def Index\n  <p>moved</p>\nend\n")
    client(File.join(@dir, "moved"), hot: false).get("/").assert_see("<p>moved</p>")
  end

  # A mistake in a page is a line in the log, with its file and line, and not Lyn's own stack
  def test_a_mistake_in_a_page_is_one_line
    root = new_app("app", "--minimal")
    serve("app") do |call, log|
      assert_equal "200", call.("/").code
      write("app/ui/pages/index.lynr", "def Index\n  return <p>x</b>\nend\n")
      assert_equal "500", call.("/").code
      assert_match(%r{^\[lyn-ruby\] GET /: Lyn::CompileError: #{Regexp.escape(root)}/ui/pages/index\.lynr:2:\d+: }, log.call)
      refute_match(%r{lib/lyn/}, log.call)
    end
  end
end
