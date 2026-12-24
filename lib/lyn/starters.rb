# frozen_string_literal: true

require "json"
require "securerandom"
require_relative "source_file"
require_relative "scaffold"

module Lyn
  # What `lynr new` writes: an app in the layout every Lyn port uses (docs/project-structure.md). The starters:
  #
  #   default  a first page, sign-up, sign-in and a dashboard
  #   minimal  a first page
  #   api      JSON endpoints and no pages
  #   saas     the default one, with projects that belong to who made them, and settings
  module Starters
    PRESETS = %w[default minimal api saas].freeze

    TABLES = {
      "users" => ['t.string("name", 100)', 't.string("email").unique', 't.string("password_hash")', 't.string("role", 40).default("member")'],
      "projects" => ['t.integer("user_id").index', 't.string("name", 100)', 't.string("plan", 20)'],
      "items" => ['t.string("title")']
    }.freeze

    module_function

    # The app's name from its folder: my-shop is "My Shop"
    def app_name(folder)
      words = File.basename(folder).dup.force_encoding(Encoding::UTF_8).scrub("").split(/[^\p{L}\p{M}\p{N}]+/).reject(&:empty?)
      words.empty? ? "My App" : words.map { |w| w[0].upcase + w[1..] }.join(" ")
    end

    # The files of a new app, { path => content }. stamp: what the name of its first migration begins with; extension: of
    # its source files.
    def files(preset, stamp:, name: "My App", extension: SourceFile::EXTENSIONS.first)
      signs_in = %w[default saas].include?(preset)
      files = {
        "lyn.json" => lyn_json(name, extension),
        # Sessions and signed links use APP_KEY: without one, each start would sign everyone out
        ".env" => <<~ENV,
          # local, development and test are for developing. On a server: production
          APP_ENV=local
          APP_NAME="#{name}"
          # Signs sessions and tokens: keep it secret, and give each server its own (LYN_APP_SECRET wins over it)
          APP_KEY=#{SecureRandom.hex(32)}
          # The SQLite file (lyn.json "database"); app/boot.rb may connect another database
          DB_DATABASE=database/app.sqlite
        ENV
        ".gitignore" => ".env\n.lyn-cache/\ndatabase/*.sqlite*\nstorage/\ndist/\nbuild/\n/tmp/\n/log/\n.bundle/\n/vendor/bundle/\n",
        "app/boot.rb" => signs_in ? BOOT : BOOT_PLAIN,
        "public/style.css" => STYLE
      }
      tables = { "default" => %w[users], "saas" => %w[users projects], "api" => %w[items] }.fetch(preset, [])
      files["database/migrations/.gitkeep"] = "" if tables.empty?
      tables.each do |table|
        files["database/migrations/#{stamp}_create_#{table}.rb"] = Scaffold.migration_code(table, TABLES.fetch(table))
        stamp = Db::Migrator.next_stamp(stamp)
      end
      return files.merge("ui/api/endpoints.#{extension}" => API, "ui/pages/.gitkeep" => "", "ui/components/.gitkeep" => "") if preset == "api"

      links = { "/" => "Home", "/about" => "About" }
      links["/dashboard"] = "Dashboard" if signs_in
      links.merge!("/projects" => "Projects", "/settings" => "Settings") if preset == "saas"
      texts = {
        "NAME" => name,
        "LINKS" => links.map { |to, text| %(        <a href="#{to}">#{text}</a>\n) }.join,
        "SIGN_IN" => signs_in ? %(      <p><a href="/register">Sign up</a> or <a href="/login">sign in</a></p>\n) : ""
      }
      pages = { "ui/pages/layout" => LAYOUT, "ui/pages/index" => INDEX, "ui/pages/about" => ABOUT, "ui/components/counter" => COUNTER }
      if signs_in
        pages.merge!("ui/api/auth" => preset == "saas" ? AUTH + MOVED : AUTH, "ui/pages/login" => LOGIN, "ui/pages/register" => REGISTER,
                     "ui/pages/dashboard" => DASHBOARD)
      end
      pages.merge!("ui/pages/projects" => PROJECTS, "ui/pages/settings" => SETTINGS) if preset == "saas"
      files.merge(pages.to_h { |path, code| ["#{path}.#{extension}", code.gsub(/__(NAME|LINKS|SIGN_IN)__\n?/) { |m| texts.fetch(Regexp.last_match(1)) + (Regexp.last_match(1) == "NAME" ? m[/\n\z/].to_s : "") }] })
    end

    def lyn_json(name, extension)
      "#{JSON.pretty_generate(
        'name' => name, 'sources' => ['ui'], 'pages' => 'ui/pages', 'components' => 'ui/components', 'extension' => extension,
        'public' => 'public', 'cache' => '.lyn-cache', 'navigation' => 'spa', 'bootstrap' => 'app/boot.rb',
        'database' => 'database/app.sqlite', 'migrations' => 'database/migrations', 'port' => 8080
      )}\n"
    end

    STYLE = <<~CSS
      body { font-family: system-ui, -apple-system, sans-serif; margin: 0; background: #0f172a; color: #e2e8f0; }
      header { background: #1e293b; border-bottom: 1px solid #334155; padding: 14px 24px; display: flex; gap: 16px; align-items: center; }
      a { color: #93c5fd; }
      header a { text-decoration: none; font-weight: 600; }
      main { max-width: 820px; margin: 32px auto; padding: 0 20px; }
      .card { background: #1e293b; border: 1px solid #334155; border-radius: 10px; padding: 24px; }
      .error { color: #fca5a5; }
      label { display: block; margin: 12px 0; }
      label input, label select { display: block; width: 100%; box-sizing: border-box; margin-top: 4px; }
      button { background: #dc2626; color: white; border: none; border-radius: 6px; padding: 8px 14px; font-weight: 600; cursor: pointer; }
      input, select { background: #0f172a; border: 1px solid #475569; color: #f8fafc; padding: 8px 12px; border-radius: 6px; font: inherit; }
    CSS

    BOOT = <<~'RUBY'
      # Runs once per process (lynr serve, lynr migrate, lynr queue:work), before the pages: .env, the database, sign-in.
      root = File.expand_path("..", __dir__)
      Lyn::Env.load(File.join(root, ".env"))
      # The database: DB_DATABASE in .env (lyn.json "database" is used when this file connects none)
      Lyn::Db.connect(File.expand_path(Lyn::Env.get("DB_DATABASE", "database/app.sqlite"), root), wal: true, foreign_keys: true)
      Lyn::Queue.use_database
      Lyn::Live.use_database
    RUBY

    # minimal and api: no database code (lyn.json "database" gives the app one, opened when it is first asked)
    BOOT_PLAIN = <<~'RUBY'
      # Runs once per process (lynr serve, lynr migrate, lynr queue:work), before the pages: .env, the database, auth.
      # Without a Lyn::Db.connect here, lyn.json "database" (database/app.sqlite) is the database.
      Lyn::Env.load(File.expand_path("../.env", __dir__))
    RUBY

    LAYOUT = <<~'LYNR'
      # Around every page. It stays while the page inside it changes.
      def Layout(children:)
        Page.head('<link rel="stylesheet" href="/style.css">')
        return (
          <div>
            <header>
              <strong>__NAME__</strong>
      __LINKS__
            </header>
            <main>{children}</main>
          </div>
        )
      end
    LYNR

    COUNTER = <<~'LYNR'
      # A component: use it as <Counter /> on any page (start: the first value)
      def Counter(start: 0)
        count = state(start)
        return <button onClick={-> { count += 1 }}>Clicked {count} times</button>
      end
    LYNR

    INDEX = <<~'LYNR'
      # Runs on the server: the browser calls it like any method
      def greet_server(name)
        clean = name.to_s.strip
        clean = "Rubyist" if clean.empty?
        "Hello #{clean} from Ruby #{RUBY_VERSION} at #{Time.now.strftime('%H:%M:%S')}!"
      end

      def Index
        name = state("Ruby Dev")
        reply = state("")

        return (
          <section class="card">
            <h1>__NAME__</h1>
            <Counter />
            <hr />
            <div style="display:flex;gap:8px;margin-top:12px">
              <input value={name} onInput={->(e) { name = e.target.value }} />
              <button onClick={-> { reply = greet_server(name) }}>Call Ruby Server</button>
            </div>
            {reply != "" ? <p>{reply}</p> : nil}
      __SIGN_IN__
          </section>
        )
      end
    LYNR

    ABOUT = <<~'LYNR'
      def About
        Page.title("About")
        return (
          <section class="card">
            <h1>Zero-JS Static Page</h1>
            <p>This page has no state or handlers, so it ships 0 bytes of component JavaScript.</p>
          </section>
        )
      end
    LYNR

    API = <<~'LYNR'
      # JSON endpoints: curl http://127.0.0.1:8080/api/items
      # Anybody can call them: `auth` above one asks for a sign-in (docs/auth-and-middleware.md has tokens for API clients).

      route "/api/health", method: "GET"
      def health
        { "ok" => true, "time" => Time.now.utc.iso8601 }
      end

      route "/api/echo/:id", method: "GET"
      def echo(id: Integer, q: "")
        { "id" => id, "q" => q }
      end

      route "/api/items", method: "GET"
      def items
        { "items" => Db.table("items").select("id", "title").order_by("id", :desc).limit(100).get }
      end

      rate_limit max: 60, per: 60
      route "/api/items", method: "POST"
      def add_item(title: "")
        clean = validate({ "title" => title }, { "title" => "required|min:2|max:200" })
        id = Db.table("items").insert("title" => clean["title"])
        Lyn::Http::Response.json({ "id" => id, "title" => clean["title"] }, status: 201)
      end

      rate_limit max: 60, per: 60
      route "/api/items/:id", method: "DELETE"
      def delete_item(id: Integer)
        { "deleted" => Db.table("items").where("id", id).delete_count }
      end
    LYNR

    AUTH = <<~'LYNR'
      # Sign-up, sign-in and sign-out: what the forms of ui/pages/register and ui/pages/login send.

      rate_limit max: 10, per: 60
      route "/register", method: "POST"
      def register(name: "", email: "", password: "")
        begin
          clean = validate({ "name" => name.to_s.strip, "email" => email.to_s.strip.downcase, "password" => password.to_s },
                           { "name" => "required|max:100", "email" => "required|email|max:254", "password" => "required|min:8|max:200" })
        rescue Lyn::ValidationError
          return Lyn::Http::Response.redirect("/register?error=invalid")
        end
        # Hashed before anything is looked up: the answer takes as long for an address that has an account
        password_hash = Lyn::Auth.hash_password(clean["password"])
        return Lyn::Http::Response.redirect("/register?error=taken") if Db.table("users").where("email", clean["email"]).first
        begin
          Db.table("users").insert("name" => clean["name"], "email" => clean["email"], "password_hash" => password_hash)
        rescue Lyn::Db::Error
          raise unless Db.table("users").where("email", clean["email"]).first
          return Lyn::Http::Response.redirect("/register?error=taken") # (somebody else, at the same moment)
        end
        Lyn::Auth.login(Db.table("users").where("email", clean["email"]).first)
        Lyn::Http::Response.redirect("/dashboard")
      end

      # attempt takes as long for an unknown address as for a wrong password
      rate_limit max: 10, per: 60
      route "/login", method: "POST"
      def login(email: "", password: "")
        return Lyn::Http::Response.redirect("/login?error=1") unless Lyn::Auth.attempt(email: email.to_s.strip.downcase, password: password.to_s)
        Lyn::Http::Response.redirect("/dashboard")
      end

      route "/logout", method: "POST"
      def logout
        Lyn::Auth.logout
        Lyn::Http::Response.redirect("/")
      end
    LYNR

    # Where these pages were in an app that lyn-ruby 0.12 made with --preset=saas
    MOVED = <<~'LYNR'

      route "/auth/login", method: "GET"
      def old_login
        Lyn::Http::Response.redirect("/login")
      end

      route "/auth/signup", method: "GET"
      def old_signup
        Lyn::Http::Response.redirect("/register")
      end
    LYNR

    REGISTER = <<~'LYNR'
      def Register(error: "")
        Page.title("Sign up")
        return (
          <section class="card">
            <h1>Sign up</h1>
            {error == "invalid" ? <p class="error" role="alert">Please give your name, an e-mail address, and a password of 8 characters or more.</p> : nil}
            {error == "taken" ? <p class="error" role="alert">There is an account with this e-mail address already.</p> : nil}
            <form method="post" action="/register">
              <label>Name <input name="name" required maxlength="100" autocomplete="name" /></label>
              <label>E-mail <input name="email" type="email" required autocomplete="email" /></label>
              <label>Password, 8 characters or more <input name="password" type="password" required minlength="8" autocomplete="new-password" /></label>
              <button type="submit">Sign up</button>
            </form>
            <p>You have an account? <a href="/login">Sign in</a></p>
          </section>
        )
      end
    LYNR

    LOGIN = <<~'LYNR'
      def Login(error: "")
        Page.title("Sign in")
        return (
          <section class="card">
            <h1>Sign in</h1>
            {error != "" ? <p class="error" role="alert">Wrong e-mail address or password.</p> : nil}
            <form method="post" action="/login">
              <label>E-mail <input name="email" type="email" required autocomplete="email" /></label>
              <label>Password <input name="password" type="password" required autocomplete="current-password" /></label>
              <button type="submit">Sign in</button>
            </form>
            <p>New here? <a href="/register">Sign up</a></p>
          </section>
        )
      end
    LYNR

    DASHBOARD = <<~'LYNR'
      # For who is signed in: anybody else is sent to /login
      auth
      def Dashboard
        user = Lyn::Auth.current_user
        Page.title("Dashboard")
        return (
          <section class="card">
            <h1>Hello, {user["name"]}</h1>
            <p>You are signed in as {user["email"]}, with the role {user["role"]}.</p>
            <form method="post" action="/logout"><button type="submit">Sign out</button></form>
          </section>
        )
      end
    LYNR

    PROJECTS = <<~'LYNR'
      # Projects, each of the person who made it. `auth` is above the page and above each method that the browser can call,
      # and every query asks for this person's rows only.
      def my_projects
        Db.table("projects").select("id", "name", "plan").where("user_id", Lyn::Auth.current_user["id"]).order_by("id", :desc).get
      end

      auth
      rate_limit max: 60, per: 60
      def add_project(name, plan)
        clean = validate({ "name" => name.to_s.strip, "plan" => plan }, { "name" => "required|max:100", "plan" => "required|in:free,pro" })
        Db.table("projects").insert("name" => clean["name"], "plan" => clean["plan"], "user_id" => Lyn::Auth.current_user["id"])
        my_projects
      end

      auth
      rate_limit max: 60, per: 60
      def delete_project(id)
        Db.table("projects").where("id", id.to_i).where("user_id", Lyn::Auth.current_user["id"]).delete
        my_projects
      end

      auth
      def Projects
        Page.title("Projects")
        projects = state(my_projects)
        name = state("")
        plan = state("free")
        error = state("")

        add = -> do
          error = ""
          projects = add_project(name, plan)
          name = ""
        rescue Lyn::RpcError => err
          error = err.data ? "Give the project a name, up to 100 characters." : err.message
        end

        return (
          <section class="card">
            <h1>Your projects</h1>
            {error != "" ? <p class="error" role="alert">{error}</p> : nil}
            <label>Name <input value={name} maxlength="100" onInput={->(e) { name = e.target.value }} /></label>
            <label>Plan <select value={plan} onChange={->(e) { plan = e.target.value }}>
              <option value="free">Free</option>
              <option value="pro">Pro</option>
            </select></label>
            <button onClick={add}>Add project</button>
            <ul>
              {projects.map { |project|
                <li key={project["id"]}>{project["name"]} ({project["plan"]}) <button onClick={-> { projects = delete_project(project["id"]) }}>Delete</button></li>
              }}
            </ul>
          </section>
        )
      end
    LYNR

    SETTINGS = <<~'LYNR'
      auth
      rate_limit max: 20, per: 60
      def save_name(name)
        clean = validate({ "name" => name.to_s.strip }, { "name" => "required|max:100" })
        Db.table("users").where("id", Lyn::Auth.current_user["id"]).update("name" => clean["name"])
        clean["name"]
      end

      auth
      def Settings
        Page.title("Settings")
        name = state(Lyn::Auth.current_user["name"])
        said = state("")

        save = -> do
          name = save_name(name)
          said = "Saved."
        rescue Lyn::RpcError => err
          said = err.data ? "Please give a name, up to 100 characters." : err.message
        end

        return (
          <section class="card">
            <h1>Settings</h1>
            <label>Your name <input value={name} maxlength="100" onInput={->(e) { name = e.target.value }} /></label>
            <button onClick={save}>Save</button>
            <p role="status">{said}</p>
          </section>
        )
      end
    LYNR
  end
end
