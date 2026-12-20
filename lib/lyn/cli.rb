# frozen_string_literal: true

require "json"
require "fileutils"
require_relative "../lyn_ruby"
require_relative "lsp/server"
require_relative "scaffold"
require_relative "split"

module Lyn
  class Cli
    def self.run(argv = ARGV)
      new(argv).run
    end

    def initialize(argv)
      @argv = argv.dup
    end

    def run
      cmd = @argv.shift || "help"
      case cmd
      when "new" then cmd_new
      when "serve" then cmd_serve
      when "check" then cmd_check
      when "list" then cmd_list
      when "compile" then cmd_compile
      when "cache" then cmd_cache
      when "clear" then cmd_clear
      when "queue:work" then cmd_queue_work
      when "queue:status" then cmd_queue_status
      when "queue:failed" then cmd_queue_failed
      when "queue:retry" then cmd_queue_retry
      when "schedule:run" then cmd_schedule_run
      when "schedule:work" then cmd_schedule_work
      when "schedule:list" then cmd_schedule_list
      when "migrate" then cmd_migrate
      when "migrate:rollback" then cmd_migrate_rollback
      when "migrate:status" then cmd_migrate_status
      when "make:migration" then cmd_make_migration
      when "make:page", "make:component", "make:model" then cmd_make(cmd.split(":", 2).last)
      when "build" then cmd_build
      when "split:plan" then cmd_split_plan
      when "make:crud" then cmd_make_crud
      when "ui:list" then cmd_ui_list
      when "ui:add" then cmd_ui_add
      when "lsp" then cmd_lsp
      when "version", "-v", "--version"
        puts "lyn-ruby #{Lyn::VERSION} (Ruby #{RUBY_VERSION})"
        0
      else
        print_help
        cmd == "help" || cmd == "-h" || cmd == "--help" ? 0 : 1
      end
    end

    private

    # Options without a value: `queue:work --once my_app` is --once, then the folder my_app
    FLAGS = %w[once all json hot no-hot prod sql force public reuse].freeze

    def parse_opts(args)
      opts = {}
      pos = []
      i = 0
      while i < args.length
        a = args[i]
        if a.start_with?("--")
          if a.include?("=")
            k, v = a.delete_prefix("--").split("=", 2)
            opts[k] = v
          elsif !FLAGS.include?(a.delete_prefix("--")) && args[i + 1] && !args[i + 1].start_with?("--")
            opts[a.delete_prefix("--")] = args[i + 1]
            i += 1
          else
            opts[a.delete_prefix("--")] = true
          end
        else
          pos << a
        end
        i += 1
      end
      [pos, opts]
    end

    PRESETS = %w[minimal api saas].freeze

    def cmd_new
      pos, opts = parse_opts(@argv)
      dir = pos.first
      unless dir
        warn "Usage: lynr new <directory> [--preset=minimal|api|saas]"
        return 1
      end
      preset = (opts["preset"] || PRESETS.find { |p| opts[p] } || "minimal").to_s
      unknown = opts.keys - ["preset", *PRESETS]
      unless PRESETS.include?(preset) && unknown.empty?
        warn "Unknown #{unknown.empty? ? "preset '#{preset}'" : "option --#{unknown.first}"}: presets are #{PRESETS.join(', ')}"
        return 1
      end

      target = File.expand_path(dir)
      FileUtils.mkdir_p(File.join(target, "ui/pages"))
      FileUtils.mkdir_p(File.join(target, "public"))

      write_new(File.join(target, "lyn.json"), JSON.pretty_generate(
        sources: ["ui"],
        pages: "ui/pages",
        cache: ".lyn-cache",
        navigation: "spa",
        public: "public"
      ) + "\n")

      write_new(File.join(target, "public/style.css"), <<~CSS)
        body { font-family: system-ui, -apple-system, sans-serif; margin: 0; background: #0f172a; color: #e2e8f0; }
        header { background: #1e293b; border-bottom: 1px solid #334155; padding: 14px 24px; display: flex; gap: 16px; align-items: center; }
        header a { color: #93c5fd; text-decoration: none; font-weight: 600; }
        main { max-width: 820px; margin: 32px auto; padding: 0 20px; }
        .card { background: #1e293b; border: 1px solid #334155; border-radius: 10px; padding: 24px; }
        button { background: #dc2626; color: white; border: none; border-radius: 6px; padding: 8px 14px; font-weight: 600; cursor: pointer; }
        input { background: #0f172a; border: 1px solid #475569; color: #f8fafc; padding: 8px 12px; border-radius: 6px; }
      CSS

      write_new(File.join(target, "ui/pages/layout.lynr"), <<~'LYNR')
        def Layout(children:)
          Page.head('<link rel="stylesheet" href="/style.css">')
          return (
            <div>
              <header>
                <strong>lyn-ruby</strong>
                <a href="/">Home</a>
                <a href="/about">About</a>
              </header>
              <main>{children}</main>
            </div>
          )
        end
      LYNR

      write_new(File.join(target, "ui/pages/index.lynr"), <<~'LYNR')
        def greet_server(name)
          clean = name.to_s.strip
          clean = "Rubyist" if clean.empty?
          "Hello #{clean} from Ruby #{RUBY_VERSION} at #{Time.now.strftime('%H:%M:%S')}!"
        end

        def Index
          Page.title("Welcome to lyn-ruby")
          count = state(0)
          name = state("Rails Dev")
          reply = state("")

          return (
            <section class="card">
              <h1>Welcome to lyn-ruby</h1>
              <p>Clicked <strong>{count}</strong> times.</p>
              <button onClick={-> { count += 1 }}>Increment</button>
              <hr />
              <div style="display:flex;gap:8px;margin-top:12px">
                <input value={name} onInput={->(e) { name = e.target.value }} />
                <button onClick={-> { reply = greet_server(name) }}>Call Ruby Server</button>
              </div>
              {reply != "" ? <p>{reply}</p> : nil}
            </section>
          )
        end
      LYNR

      write_new(File.join(target, "ui/pages/about.lynr"), <<~'LYNR')
        def About
          Page.title("About — lyn-ruby")
          return (
            <section class="card">
              <h1>Zero-JS Static Page</h1>
              <p>This page has no state or handlers, so it ships 0 bytes of component JavaScript.</p>
            </section>
          )
        end
      LYNR

      write_vscode(target)
      write_preset(target, preset)
      puts "Created lyn-ruby app in #{target} (preset: #{preset})"
      puts "Run: #{preset == 'saas' ? "lynr migrate #{dir} && " : ''}lynr serve #{dir}"
      0
    end

    # How VS Code starts the dev server and stops at breakpoints in .lynr files (docs/cli.md, "Debug in VS Code")
    def write_vscode(target)
      FileUtils.mkdir_p(File.join(target, ".vscode"))
      VSCODE.each { |name, data| write_new(File.join(target, ".vscode", name), "#{JSON.pretty_generate(data)}\n") }
    end

    browser = { "type" => "chrome", "request" => "launch", "webRoot" => "${workspaceFolder}", "skipFiles" => ["**/_lyn/**"] }
    VSCODE = {
      "launch.json" => {
        "version" => "0.2.0",
        "configurations" => [
          { "name" => "Lyn: browser only", **browser, "url" => "http://127.0.0.1:8080", "preLaunchTask" => "lynr serve" },
          { "name" => "Lyn: server only", "type" => "rdbg", "request" => "launch", "cwd" => "${workspaceFolder}",
            "command" => "lynr", "script" => "serve", "args" => ["--port", "8090"], "waitLaunchTime" => 20_000 },
          { "name" => "Lyn: browser at 8090", **browser, "url" => "http://127.0.0.1:8090", "preLaunchTask" => "wait for port 8090",
            "presentation" => { "hidden" => true } }
        ],
        "compounds" => [
          { "name" => "Lyn: full stack (server + browser)", "configurations" => ["Lyn: server only", "Lyn: browser at 8090"],
            "stopAll" => true }
        ]
      },
      "tasks.json" => {
        "version" => "2.0.0",
        "tasks" => [
          { "label" => "lynr serve", "type" => "shell", "command" => "lynr serve --reuse",
            "options" => { "cwd" => "${workspaceFolder}" }, "isBackground" => true,
            "problemMatcher" => {
              "owner" => "lyn",
              "pattern" => { "regexp" => "^(__lyn_none__)(\\d+)(.*)$", "file" => 1, "line" => 2, "message" => 3 },
              "background" => { "activeOnStart" => true, "beginsPattern" => "^__lyn_none__$",
                                "endsPattern" => "(Listening|Already listening) on http" }
            } },
          { "label" => "wait for port 8090", "type" => "process", "command" => "ruby",
            "args" => ["-rsocket", "-e", "150.times { (TCPSocket.new('127.0.0.1', 8090).close; exit) rescue sleep(0.2) }; abort('nothing answers on port 8090')"],
            "presentation" => { "reveal" => "silent" }, "problemMatcher" => [] }
        ]
      },
      "settings.json" => { "debug.allowBreakpointsEverywhere" => true }
    }.freeze
    private_constant :VSCODE

    def write_preset(target, preset)
      return if preset == "minimal"
      if preset == "api"
        write_new(File.join(target, "ui/api.lynr"), <<~'LYNR')
          route "/api/health", method: "GET"
          def health
            { "ok" => true, "time" => Time.now.utc.iso8601 }
          end

          route "/api/echo/:id", method: "GET"
          def echo(id: Integer, q: "")
            { "id" => id, "q" => q }
          end
        LYNR
        return
      end
      # saas: a database, migrations, sign-up / sign-in / sign-out and a page only signed-in users see
      FileUtils.mkdir_p(File.join(target, "db/migrations"))
      FileUtils.mkdir_p(File.join(target, "ui/pages/auth"))
      json = JSON.parse(File.read(File.join(target, "lyn.json")))
      json["bootstrap"] = "bootstrap.rb"
      File.write(File.join(target, "lyn.json"), JSON.pretty_generate(json) + "\n")
      write_new(File.join(target, "bootstrap.rb"), <<~'RUBY')
        # Runs once per process (lynr serve, lynr migrate, lynr queue:work)
        Lyn::Env.load(File.join(__dir__, ".env")) if File.exist?(File.join(__dir__, ".env"))
        Lyn::Db.connect(File.expand_path("storage/app.sqlite3", __dir__), wal: true, foreign_keys: true)
        Lyn::Queue.use_database
        Lyn::Live.use_database
      RUBY
      write_new(File.join(target, "db/migrations/#{Time.now.utc.strftime('%Y%m%d%H%M%S')}_create_users.rb"), <<~'RUBY')
        Lyn::Db.migration do
          up do |schema|
            schema.create("users") do |t|
              t.id
              t.string("email").unique
              t.string("password_hash")
              t.string("role", 40).default("member")
              t.timestamps
            end
          end

          down { |schema| schema.drop("users") }
        end
      RUBY
      write_new(File.join(target, "ui/api_auth.lynr"), <<~'LYNR')
        rate_limit max: 5, per: 60
        route "/signup", method: "POST"
        def signup(email, password)
          clean = validate({ "email" => email, "password" => password }, { "email" => "required|email|max:254", "password" => "required|min:8|max:200" })
          Db.table("users").insert("email" => clean["email"].downcase, "password_hash" => Lyn::Auth.hash_password(clean["password"]))
          Lyn::Auth.attempt(email: clean["email"].downcase, password: clean["password"])
          Lyn::Http::Response.redirect("/dashboard")
        end

        rate_limit max: 5, per: 60
        route "/login", method: "POST"
        def login(email, password)
          return Lyn::Http::Response.redirect("/auth/login?error=1") unless Lyn::Auth.attempt(email: email.to_s.downcase, password: password.to_s)
          Lyn::Http::Response.redirect("/dashboard")
        end

        route "/logout", method: "POST"
        def logout
          Lyn::Auth.logout
          Lyn::Http::Response.redirect("/")
        end
      LYNR
      write_new(File.join(target, "ui/pages/auth/login.lynr"), <<~'LYNR')
        def Login(error: false)
          Page.title("Sign in")
          return (
            <form method="post" action="/login" class="card">
              <h1>Sign in</h1>
              {error ? <p>Wrong email or password.</p> : nil}
              <input name="email" type="email" placeholder="Email" />
              <input name="password" type="password" placeholder="Password" />
              <button type="submit">Sign in</button>
              <p><a href="/auth/signup">Create an account</a></p>
            </form>
          )
        end
      LYNR
      write_new(File.join(target, "ui/pages/auth/signup.lynr"), <<~'LYNR')
        def Signup
          Page.title("Create an account")
          return (
            <form method="post" action="/signup" class="card">
              <h1>Create an account</h1>
              <input name="email" type="email" placeholder="Email" />
              <input name="password" type="password" placeholder="Password (8+ characters)" />
              <button type="submit">Sign up</button>
            </form>
          )
        end
      LYNR
      write_new(File.join(target, "ui/pages/dashboard.lynr"), <<~'LYNR')
        auth
        def Dashboard
          Page.title("Dashboard")
          return (
            <section class="card">
              <h1>Hello {Lyn::Auth.current_user["email"]}</h1>
              <form method="post" action="/logout"><button type="submit">Sign out</button></form>
            </section>
          )
        end
      LYNR
    end

    def migrations_dir(target)
      Config.load_file(target).migrations_path
    end

    def cmd_migrate
      pos, _opts = parse_opts(@argv)
      target = pos.first || Dir.pwd
      Project.from_config(target)
      ran = Db::Migrator.new.run_dir(migrations_dir(target))
      puts ran.empty? ? "Nothing to migrate." : ran.map { |n| "Migrated: #{n}" }
      0
    end

    def cmd_migrate_rollback
      pos, opts = parse_opts(@argv)
      target = pos.first || Dir.pwd
      Project.from_config(target)
      undone = Db::Migrator.new.rollback(migrations_dir(target), steps: (opts["steps"] || 1).to_i)
      puts undone.empty? ? "Nothing to roll back." : undone.map { |n| "Rolled back: #{n}" }
      0
    end

    def cmd_migrate_status
      pos, _opts = parse_opts(@argv)
      target = pos.first || Dir.pwd
      Project.from_config(target)
      Db::Migrator.new.status(migrations_dir(target)).each do |name, at, batch|
        puts format("%-8s %-45s %s", at ? "ran" : "pending", name, at ? "batch #{batch}, #{at}" : "")
      end
      0
    end

    def cmd_make_migration
      pos, opts = parse_opts(@argv)
      name = pos.first.to_s.strip.downcase.gsub(/[^a-z0-9]+/, "_").gsub(/\A_|_\z/, "")
      if name.empty?
        warn "Usage: lynr make:migration <name> [target] [--sql]"
        return 1
      end
      dir = migrations_dir(pos[1] || Dir.pwd)
      FileUtils.mkdir_p(dir)
      path = File.join(dir, "#{Time.now.utc.strftime('%Y%m%d%H%M%S')}_#{name}.#{opts['sql'] ? 'sql' : 'rb'}")
      table = name[/\Acreate_(\w+)\z/, 1]
      body = if !opts["sql"]
               ruby_migration(table)
             elsif table
               "CREATE TABLE #{table} (\n  id INTEGER PRIMARY KEY AUTOINCREMENT,\n  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP\n);\n-- down\nDROP TABLE #{table};\n"
             else
               "-- SQL that makes the change\n\n-- down\n-- SQL that undoes it\n"
             end
      write_new(path, body)
      puts "Created #{path}"
      0
    end

    def ruby_migration(table, columns = [])
      unless table
        return "Lyn::Db.migration do\n  up do |schema|\n    # schema.table(\"posts\") { |t| t.string(\"color\").nullable }\n  end\n\n" \
               "  down do |schema|\n    # schema.table(\"posts\") { |t| t.drop_column(\"color\") }\n  end\nend\n"
      end
      lines = ["t.id", *columns, "t.timestamps"].map { |l| "      #{l}\n" }.join
      "Lyn::Db.migration do\n  up do |schema|\n    schema.create(\"#{table}\") do |t|\n#{lines}    end\n  end\n\n" \
        "  down { |schema| schema.drop(\"#{table}\") }\nend\n"
    end

    def cmd_make(kind)
      pos, _opts = parse_opts(@argv)
      raw = pos.first.to_s
      name = raw.split(%r{[/_\-\s]+}).last.to_s.sub(/\A./, &:upcase).gsub(/[^A-Za-z0-9]/, "")
      unless name.match?(/\A[A-Z][A-Za-z0-9]*\z/)
        warn "Usage: lynr make:#{kind} <Name> [target]"
        return 1
      end
      root = File.expand_path(pos[1] || Dir.pwd)
      cfg = Config.load_file(root)
      snake = name.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
      path, body = case kind
                   when "page"
                     dir = File.join(cfg.pages_path || File.join(root, "ui/pages"), *raw.split("/")[0...-1])
                     [File.join(dir, "#{snake}.lynr"), "def #{name}\n  Page.title(\"#{name}\")\n  return <section><h1>#{name}</h1></section>\nend\n"]
                   when "component"
                     [File.join(root, cfg.sources.first.to_s, "components", "#{snake}.lynr"),
                      "def #{name}(children: nil)\n  return <div class=\"#{snake.tr('_', '-')}\">{children}</div>\nend\n"]
                   when "model"
                     [File.join(root, "app/models/#{snake}.rb"),
                      "class #{name} < Lyn::Db::Model\n  table_name \"#{snake}s\"\n  fillable # :title, :body\n  hidden # :secret_token\nend\n"]
                   end
      FileUtils.mkdir_p(File.dirname(path))
      write_new(path, body)
      puts "Created #{path}"
      puts "Require it from bootstrap.rb: require_relative \"app/models/#{snake}\"" if kind == "model"
      0
    end

    CRUD_USAGE = "Usage: lynr make:crud <Model> [target] [--fields=title:string,price:float:nullable,status:enum(open|closed)] " \
                 "[--ability=NAME | --public] [--force]"

    # Reads the table (or makes it, from --fields), and writes ui/pages/<table>.lynr behind sign-in
    def cmd_make_crud
      pos, opts = parse_opts(@argv)
      unknown = opts.keys - %w[fields ability public force]
      if pos.empty? || unknown.any? || (opts["ability"] && opts["public"]) || opts["ability"] == true
        warn "Unknown option --#{unknown.first}" if unknown.any?
        warn CRUD_USAGE
        return 1
      end
      target = pos[1] || Dir.pwd
      crud = Scaffold.names(pos[0])
      fields = opts["fields"] ? Scaffold.parse_fields(opts["fields"]) : nil
      project = Project.from_config(target)
      unless Db.connected?
        warn "make:crud needs a database: connect one in bootstrap.rb, e.g. Lyn::Db.connect(File.expand_path(\"storage/app.sqlite3\", __dir__))"
        return 1
      end
      pages = project.config.pages_path
      raise Scaffold::Error, "This app has no pages folder (\"pages\" in lyn.json)" unless pages
      path = File.join(pages, crud.file)
      raise Scaffold::Error, "#{path} exists already: pass --force to replace it" if File.exist?(path) && !opts["force"]
      taken = project.compiled_files.reject { |file, _| file == path }.values.flat_map(&:functions).select(&:called_from_handlers).map(&:name)
      clash = [crud.list_fn, crud.save_fn, crud.delete_fn] & taken
      raise Scaffold::Error, "#{clash.first}() is a server function of another page already: rename it first" if clash.any?

      left_out = []
      new_table = !Db.table_exists?(crud.table)
      if new_table
        raise Scaffold::Error, "There is no table #{crud.table}: say what it holds with --fields=title:string,done:boolean" unless fields
      elsif fields
        missing = fields.map(&:name) - Db.columns(crud.table)
        raise Scaffold::Error, "The table #{crud.table} has no column #{missing.first}" if missing.any?
      else
        fields, left_out = Scaffold.read_fields(Db.connection, crud.table)
      end
      raise Scaffold::Error, "#{crud.table} has no columns to show: name them with --fields" if fields.empty?
      crud.fields = fields

      guard = opts["public"] ? "" : opts["ability"] ? "auth #{opts['ability'].dump}" : "auth"
      code = Scaffold.page(crud, guard: guard)
      Compiler::FileCompiler.compile_source(code, file: path) # never leave a page that doesn't compile

      if new_table
        dir = project.config.migrations_path
        FileUtils.mkdir_p(dir)
        file = File.join(dir, "#{Time.now.utc.strftime('%Y%m%d%H%M%S')}_create_#{crud.table}.rb")
        write_new(file, ruby_migration(crud.table, Scaffold.migration_columns(fields)))
        name = File.basename(file, ".rb")
        _, up, = Db::Migrator.files(dir).find { |n, _, _| n == name }
        Db::Migrator.new.run([[name, up]])
        puts "Created #{file}, and the table #{crud.table}"
      end
      FileUtils.mkdir_p(pages)
      File.write(path, code)
      puts "Created #{path}: open #{crud.route}"
      puts "Left out (name them in --fields if the page may show and change them): #{left_out.join(', ')}" if left_out.any?
      puts opts["public"] ? "Anyone can open it and change the rows." : "It asks for sign-in (#{guard}). Without sign-in in the app yet: lynr new --preset=saas shows one."
      0
    rescue Scaffold::Error => e
      warn e.message
      1
    end

    UI_KIT = File.expand_path("ui_kit", __dir__)

    def ui_kit
      Dir.glob(File.join(UI_KIT, "*.lynr")).sort.to_h { |file| [File.basename(file, ".lynr"), file] }
    end

    def cmd_ui_list
      ui_kit.each { |name, file| puts "#{name.ljust(14)}#{File.foreach(file).first.delete_prefix('#').strip}" }
      0
    end

    # Copies a component of the kit into the app, where it is the app's own file
    def cmd_ui_add
      pos, opts = parse_opts(@argv)
      name, file = ui_kit.find { |n, _| n.casecmp?(pos[0].to_s) }
      unless name
        warn "Usage: lynr ui:add <#{ui_kit.keys.join('|')}> [target] [--force]"
        return 1
      end
      folder = File.join(Config.load_file(pos[1] || Dir.pwd).source_paths.first, "components")
      path = File.join(folder, "#{name}.lynr")
      if File.exist?(path) && !opts["force"]
        warn "#{path} exists already: pass --force to replace it"
        return 1
      end
      FileUtils.mkdir_p(folder)
      FileUtils.cp(file, path)
      puts "Created #{path}: use it as <#{name} ... /> on any page"
      0
    end

    # Writes a file of the new project, unless there is one already: `lynr new .` in an existing app must not replace
    # its pages with the sample ones
    def write_new(path, content)
      File.open(path, File::WRONLY | File::CREAT | File::EXCL) { |f| f.write(content) }
    rescue Errno::EEXIST
      warn "Kept the existing #{path}"
    end

    def cmd_serve
      # --split alone starts every service; --split=NAME makes this process one
      at = @argv.index("--split")
      all_services = at && (@argv[at + 1].nil? || @argv[at + 1].start_with?("--") || File.directory?(@argv[at + 1]))
      @argv.delete_at(at) if all_services
      pos, opts = parse_opts(@argv)
      ENV["LYN_ENV"] = "production" if opts["prod"]
      target = pos.first || Dir.pwd
      host = opts["host"] || "127.0.0.1"
      port = (opts["port"] || "8080").to_i
      # Hot reload (and with it Studio and error details) is a development feature: off in production unless
      # --hot asks for it, and even then Studio and error details stay off (Config#debug?, #studio_enabled?)
      hot = opts["hot"] ? true : (!opts["no-hot"] && !Config.production?)
      split_role = opts["split"] || opts["only"]

      ENV["LYN_SPLIT_ROLE"] = split_role.to_s if split_role
      # Before anything starts: a server that says it runs has to have the port
      if Http::DevServer.taken?(host, port)
        if opts["reuse"] && hot && Http::DevServer.serves?(host, port, Config.load_file(target))
          puts "[lyn-ruby] Already listening on http://#{host}:#{port}: this project's dev server"
          return 0
        end
        warn "[lyn-ruby] #{host}:#{port} is already in use by another #{opts['reuse'] ? 'server' : 'program'}: " \
             "stop it, or choose another port with --port"
        return 1
      end
      app = Http::App.from_config(target, hot: hot)
      if split_role
        Split.follow_parent
        puts "Lyn split service role: #{split_role}"
        # A service node takes only signed calls from its mesh, once there is a secret to check them with
        if split_role.to_s != "ui"
          if !app.project.config.service_secret.to_s.empty?
            app.project.config.require_service_signature = true
            puts "RPC requires a valid X-Lyn-Service-Sig (LYN_SERVICE_SECRET)"
          elsif Config.production?
            warn "[lyn-ruby] refusing to start service node '#{split_role}' in production without LYN_SERVICE_SECRET"
            return 1
          else
            warn "[lyn-ruby] LYN_SERVICE_SECRET is not set: this service node accepts unsigned RPC (dev only)"
          end
        end
      end
      if Config.production?
        built = app.project.from_build
        all = app.project.compiled_files.length
        puts "[lyn-ruby] production: #{built} of #{all} files from lynr build#{built < all ? ', the others compiled now' : ''}"
      end
      split = start_services(app.project, target, opts, hot) if all_services
      Http::DevServer.new(app, host: host, port: port).start
      0
    rescue Errno::EADDRINUSE, Errno::EACCES, Errno::EADDRNOTAVAIL => e
      warn "[lyn-ruby] can't listen on #{host}:#{port} (#{e.message}): choose another port with --port"
      1
    rescue Split::Error => e
      warn "[lyn-ruby] #{e.message}"
      1
    ensure
      split&.stop
    end

    # A process for each service of the app that bootstrap.rb gives no address
    def start_services(project, target, opts, hot)
      known, missing = project.server_registry.services.keys.sort.partition { |name| Service.registry.key?(name) }
      known.each { |name| puts "Service #{name.ljust(12)} -> #{Service.registry[name][:urls].join(', ')} (from bootstrap.rb, not started)" }
      if missing.empty?
        puts "--split: no function says service \"name\", so there is nothing to start" if known.empty?
        return nil
      end
      split = Split.new(target, missing, replicas: [opts["replicas"].to_i, 1].max, port: opts["split-port"]&.to_i,
                                         args: hot ? ["--hot"] : ["--no-hot"]).start
      split.nodes.group_by(&:service).each { |name, nodes| puts "Service #{name.ljust(12)} -> #{nodes.map(&:url).join(', ')}" }
      split
    end

    # Compiles every file for a production start, without running bootstrap.rb: a build machine has no secrets
    def cmd_build
      pos, = parse_opts(@argv)
      project = Project.new(Config.load_file(pos.first || Dir.pwd), load: false)
      errors, compiled = project.build!
      errors.each { |e| warn "#{e.file}:#{e.line}:#{e.col}: #{e.raw_message}" }
      if errors.any?
        warn "Not built: #{errors.length} error(s)"
        return 1
      end
      puts "Built #{compiled.length} files into #{Build.path(project.config)}"
      puts "Start it with: lynr serve --prod"
      0
    end

    def cmd_split_plan
      pos, opts = parse_opts(@argv)
      services = Project.from_config(pos.first || Dir.pwd).server_registry.services.sort.to_h
      if opts["json"]
        puts JSON.pretty_generate("services" => services.transform_values { |fns| fns.map(&:name) })
        return 0
      end
      puts "No function says service \"name\": everything runs in one process." if services.empty?
      services.each do |name, fns|
        at = Service.registry.key?(name) ? "  (#{Service.registry[name][:urls].join(', ')})" : ""
        puts "#{name}#{at}"
        fns.each { |fn| puts "  #{fn.name.ljust(28)} #{fn.called_from_handlers ? 'browser and other nodes' : 'other nodes only'}" }
      end
      0
    end

    def cmd_queue_work
      pos, opts = parse_opts(@argv)
      target = pos.first || Dir.pwd
      Project.from_config(target)
      if opts["once"]
        ran = Queue.work_all
        puts "Processed #{ran.length} job(s)."
        return 0
      end
      puts "Lyn Ruby queue worker started (Ctrl+C to stop)..."
      loop do
        job = Queue.work_next
        sleep(job ? 0.05 : 0.5)
      end
    end

    def cmd_queue_status
      pos, _opts = parse_opts(@argv)
      Project.from_config(pos.first || Dir.pwd)
      st = Queue.stats
      puts %w[queued running completed failed].map { |k| "#{k}: #{st[k]}" }.join("  ")
      0
    end

    def cmd_queue_failed
      pos, _opts = parse_opts(@argv)
      Project.from_config(pos.first || Dir.pwd)
      failed = Queue.failed_jobs
      puts "No failed jobs." if failed.empty?
      failed.each { |j| puts "#{j['id']}  #{j['name']}  attempts #{j['attempts']}/#{j['max_attempts']}  #{j['error']}" }
      0
    end

    def cmd_queue_retry
      pos, opts = parse_opts(@argv)
      id = pos.shift
      Project.from_config(pos.first || Dir.pwd)
      ids = opts["all"] ? Queue.failed_jobs.map { |j| j["id"] } : [id].compact
      if ids.empty?
        warn "Usage: lynr queue:retry <job_id> [target] | --all"
        return 1
      end
      ids.each { |i| puts Queue.retry(i) ? "Queued again: #{i}" : "Not a failed job: #{i}" }
      0
    end

    def cmd_schedule_work
      pos, _opts = parse_opts(@argv)
      Project.from_config(pos.first || Dir.pwd)
      puts "Lyn Ruby scheduler started: #{Schedule.tasks.length} task(s), checked every minute (Ctrl+C to stop)..."
      Schedule.work
      0
    end

    def cmd_schedule_list
      pos, _opts = parse_opts(@argv)
      Project.from_config(pos.first || Dir.pwd)
      puts "No scheduled tasks." if Schedule.tasks.empty?
      Schedule.tasks.each do |t|
        nxt = Schedule.next_runs(t).first
        flags = [t.timezone && "tz #{t.timezone.respond_to?(:name) ? t.timezone.name : t.timezone}",
                 t.without_overlapping && "no overlap"].compact.join(", ")
        puts format("%-24s %-16s next %s%s", t.name, t.expression, nxt ? nxt.strftime("%Y-%m-%d %H:%M") : "-",
                    flags.empty? ? "" : "  (#{flags})")
      end
      0
    end

    def cmd_schedule_run
      pos, _opts = parse_opts(@argv)
      target = pos.first || Dir.pwd
      Project.from_config(target)
      ran = Schedule.run_due!
      puts ran.empty? ? "No scheduled tasks due." : "Ran scheduled task(s): #{ran.join(', ')}"
      0
    end

    def cmd_check
      pos, opts = parse_opts(@argv)
      target = pos.first || Dir.pwd
      fmt = opts["format"] || "text"
      cfg = Config.load_file(target)
      project = Project.new(cfg)
      errors = project.check!

      if errors.empty?
        comp_count = project.components.size
        rpc_count = project.server_registry.names.size
        ep_count = project.endpoint_routes.size
        file_count = project.compiled_files.size
        if fmt == "json"
          puts JSON.generate(ok: true, files: file_count, components: comp_count, rpcs: rpc_count, endpoints: ep_count, errors: [])
        else
          puts "No problems in #{file_count} files (#{comp_count} components, #{rpc_count} server functions, #{ep_count} endpoints)."
        end
        return 0
      end

      if fmt == "json"
        puts JSON.generate(ok: false, errors: errors.map { |e| { file: e.file, line: e.line, col: e.col, message: e.raw_message } })
      elsif fmt == "github"
        errors.each { |e| puts github_annotation(e) }
      else
        errors.each { |e| warn e.message }
      end
      1
    rescue CompileError => e
      if fmt == "json"
        puts JSON.generate(ok: false, errors: [{ file: e.file, line: e.line, col: e.col, message: e.raw_message }])
      elsif fmt == "github"
        puts github_annotation(e)
      else
        warn e.message
      end
      1
    end

    # A GitHub Actions annotation. Line breaks are escaped as the runner expects: a compile error quotes the source, and
    # a line of it starting with "::" would be read as another workflow command
    def github_annotation(err)
      esc = ->(text) { text.to_s.gsub("%", "%25").gsub("\r", "%0D").gsub("\n", "%0A") }
      file = esc.call(err.file).gsub(":", "%3A").gsub(",", "%2C")
      "::error file=#{file},line=#{err.line},col=#{err.col}::#{esc.call(err.raw_message)}"
    end

    def cmd_list
      pos, opts = parse_opts(@argv)
      target = pos.first || Dir.pwd
      project = Project.from_config(target)

      if opts["json"]
        puts JSON.pretty_generate(
          pages: project.page_routes.map { |r| { path: r.pattern, component: r.comp_def.name, file: r.file } },
          endpoints: project.endpoint_routes.map { |r| { methods: r.methods, path: r.pattern, fn: r.fn_def.name, file: r.file } },
          rpcs: project.server_registry.names,
          components: project.components.keys
        )
        return 0
      end

      puts "Pages:"
      project.page_routes.each { |r| puts "  GET #{r.pattern.ljust(24)} -> #{r.comp_def.name} (#{r.file})" }
      puts "Endpoints:"
      project.endpoint_routes.each { |r| puts "  #{r.methods.join('|').ljust(6)} #{r.pattern.ljust(21)} -> #{r.fn_def.name} (#{r.file})" }
      puts "Server Functions (RPC): #{project.server_registry.names.join(', ')}"
      puts "Components: #{project.components.keys.join(', ')}"
      0
    end

    def cmd_compile
      pos, _opts = parse_opts(@argv)
      file = pos.first
      unless file && File.file?(file)
        warn "Usage: lynr compile <file.lynr>"
        return 1
      end
      cf = Compiler::FileCompiler.compile_file(file)
      puts "=== RUBY (#{cf.module_name}) ==="
      puts cf.ruby_code
      puts "=== JS (modules: #{cf.used_modules.join(', ')}; rb: #{cf.used_rb.join(', ')}) ==="
      puts cf.js_code.empty? ? "(0 bytes — static component)" : cf.js_code
      0
    end

    def cmd_cache
      pos, _opts = parse_opts(@argv)
      target = pos.first || Dir.pwd
      project = Project.from_config(target)
      count = project.write_cache!
      puts "Compiled #{count} files into #{project.config.cache_path}"
      0
    end

    def cmd_clear
      pos, _opts = parse_opts(@argv)
      target = pos.first || Dir.pwd
      project = Project.from_config(target)
      project.clear_cache!
      puts "Cleared #{project.config.cache_path}"
      0
    end

    def cmd_lsp
      Lsp::Server.new.run
      0
    end

    def print_help
      puts <<~HELP
        lyn-ruby #{Lyn::VERSION} — JSX-in-Ruby (.lynr) reactive components for Rails & standalone Rack

        Usage:
          lynr new <dir> [--preset=minimal|api|saas]  Scaffold a new lyn-ruby project
          lynr serve [target] [--port 8080]      Start dev server with hot reload
          lynr serve [target] --reuse            The same; exits with 0 when this project's dev server already has the port
          lynr build [target]                    Compile every file for production
          lynr serve [target] --prod [--host 0.0.0.0]  Production: from the build, no hot reload, Studio or error details
          lynr serve [target] --split [--replicas=N] [--split-port=N]  The app, and a process for each of its services
          lynr serve [target] --split=billing    Run as one service: takes only signed calls from the other nodes
          lynr split:plan [target] [--json]      The app's services and their functions
          lynr check [target] [--format=text]    Static-check all .lynr files (text|json|github)
          lynr list [target] [--json]            List pages, endpoints, components, and server RPCs
          lynr compile <file.lynr>               Inspect compiled Ruby & JS for a single .lynr file
          lynr cache [target] / clear [target]   Precompile or clear .lyn-cache
          lynr queue:work [target] [--once]      Run durable background job queue worker
          lynr queue:status|failed [target]      Job counts / failed jobs
          lynr queue:retry <id>|--all [target]   Put failed jobs back in the queue
          lynr schedule:run [target]             Execute due cron scheduled tasks (once, from cron)
          lynr schedule:work [target]            Run due tasks every minute (a long-running process)
          lynr schedule:list [target]            Scheduled tasks and their next run
          lynr migrate [target]                  Run pending db/migrations/*.rb and *.sql
          lynr migrate:rollback [target] [--steps N]  Undo the last batch (their down steps)
          lynr migrate:status [target]           Ran and pending migrations
          lynr make:migration <name> [target] [--sql]  New timestamped migration (Ruby, or SQL)
          lynr make:page|component|model <Name> [target]  New page / component / model file
          lynr make:crud <Model> [target] [--fields=title:string,done:boolean] [--ability=NAME | --public] [--force]
                                                 A page to list, edit and delete a table's rows, behind sign-in
          lynr ui:list                           The components of the UI kit
          lynr ui:add <Component> [target] [--force]  Copy one into ui/components
          lynr lsp                               Start stdio Language Server Protocol (LSP 3.17) server
      HELP
    end
  end
end
