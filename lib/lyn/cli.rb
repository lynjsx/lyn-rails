# frozen_string_literal: true

require "json"
require "fileutils"
require_relative "../lyn_ruby"
require_relative "lsp/server"
require_relative "scaffold"
require_relative "starters"
require_relative "split"

module Lyn
  class Cli
    def self.run(argv = ARGV)
      new(argv).run
    end

    def initialize(argv)
      @argv = argv.dup
    end

    # A command line that can't be run: its message is all there is to say
    class Refused < StandardError; end

    # Every command: what follows it, its options (:flag, :value, or :maybe for one that may have a value), and what it does.
    # An option that isn't here is refused, and so is an argument too many. [folder] is the app's.
    COMMANDS = {
      "new" => ["<folder>", { "preset" => :value, "ext" => :value, **Starters::PRESETS.to_h { |name| [name, :flag] } },
                "Make an app in a new or empty folder. The starters: sign-up and a dashboard (default),\none page (minimal), JSON endpoints (api), projects and settings (saas)"],
      "serve" => ["[folder]", { "port" => :value, "host" => :value, "hot" => :flag, "no-hot" => :flag, "prod" => :flag, "split" => :maybe,
                                "only" => :value, "replicas" => :value, "split-port" => :value },
                  "Run the app for developing: hot reload, Lyn Studio and Lyn Admin. --prod: as on a server.\n--split: with a process for each service; --split=NAME: be that service"],
      "check" => ["[folder]", { "format" => :value }, "Look for mistakes in every source file and in lyn.json (--format=text|json|github)"],
      "build" => ["[folder]", {}, "Compile every file for production"],
      "clear" => ["[folder]", {}, "Empty the cache"],
      "cache" => ["[folder]", {}, "Write the compiled files into the cache, to look at"],
      "list" => ["[folder]", { "json" => :flag }, "List pages, endpoints, server functions and components"],
      "compile" => ["<file.lynr>", {}, "Show the Ruby and the JavaScript of one file"],
      "migrate" => ["[folder]", {}, "Run the migrations that didn't run yet"],
      "migrate:rollback" => ["[folder]", { "steps" => :value }, "Undo the last batch (or the last N: --steps=N)"],
      "migrate:status" => ["[folder]", {}, "List the migrations and when they ran"],
      "make:page" => ["<name> [folder]", {}, "Write a page: admin/reports is ui/pages/admin/reports.lynr"],
      "make:component" => ["<Name> [folder]", {}, "Write a component"],
      "make:model" => ["<Name> [folder]", {}, "Write a model"],
      "make:migration" => ["<name> [folder]", { "sql" => :flag }, "Write a migration in database/migrations"],
      "make:crud" => ["<Name> [folder]", { "fields" => :value, "public" => :flag, "auth" => :flag, "ability" => :value, "virtual" => :flag, "force" => :flag },
                      "Write a page that edits a table, and the table when there is none:\n--fields=name:string,price:float. It asks for a sign-in unless --public is given"],
      "ui:list" => ["", {}, "List the components of the UI kit"],
      "ui:add" => ["<Name> [folder]", { "all" => :flag, "force" => :flag }, "Copy one of them (or --all) into ui/components"],
      "schedule:list" => ["[folder]", {}, "List the scheduled tasks and when they run next"],
      "schedule:run" => ["[folder]", { "studio" => :value }, "Run the tasks that are due (from cron, every minute)"],
      "schedule:work" => ["[folder]", {}, "Keep running, and run them every minute"],
      "queue:work" => ["[folder]", { "once" => :flag }, "Run the jobs of the queue (--once: those there are)"],
      "queue:failed" => ["[folder]", {}, "List the jobs that failed"],
      "queue:retry" => ["<id> [folder]", { "all" => :flag }, "Queue a failed job again (or --all)"],
      "queue:status" => ["[folder]", {}, "Count the jobs"],
      "split:plan" => ["[folder]", { "json" => :flag }, "List the app's services and their functions"],
      "lsp" => ["", { "stdio" => :flag }, "The language server that editors start"],
      "version" => ["", {}, "The version of Lyn and of Ruby"],
      "help" => ["[command]", {}, "This list, or one command of it"]
    }.freeze
    ALIASES = { "-h" => "help", "--help" => "help", "-v" => "version", "--version" => "version" }.freeze

    def run
      said = (@argv.shift || "help").to_s
      cmd = ALIASES.fetch(said, said)
      raise Refused, "There is no command #{shown(said)}: see lynr help" unless COMMANDS.key?(cmd)
      return print_help(cmd) if cmd != "help" && (@argv & %w[-h --help]).any?
      @parsed = arguments(cmd, @argv)
      # (what a bootstrap would migrate waits: it does that when the app is served)
      Db::Migrator.hold(cmd == "clear" ? :folder : nil) do
        cmd.start_with?("make:") && %w[page component model].include?(cmd[5..]) ? cmd_make(cmd[5..]) : send("cmd_#{cmd.tr(':', '_')}")
      end
    rescue Refused, Scaffold::Error => e
      warn e.message
      1
    rescue ConfigError, CompileError => e
      warn "[lyn-ruby] #{e.message}"
      1
    rescue Db::Error => e
      warn "[lyn-ruby] #{Config.log_message(e.message)}"
      1
    end

    private

    # [the arguments, { option => value }] of a command line. The folder is in the arguments as the app's own, whichever
    # folder below it was meant.
    def arguments(cmd, args)
      takes, options, = COMMANDS.fetch(cmd)
      pos = []
      opts = {}
      rest = args.dup
      while (arg = rest.shift)
        next pos << arg unless arg.start_with?("-") && arg != "-"
        name, value = arg.delete_prefix("--").split("=", 2)
        kind = options[name] if arg.start_with?("--")
        unless kind
          names = options.keys.reject { |o| o == "studio" }.map { |o| "--#{o}" }
          raise Refused, "lynr #{cmd} has no option #{shown(arg.split('=', 2).first)}#{names.any? ? ". It has #{names.join(', ')}" : ''}: see lynr help #{cmd}"
        end
        raise Refused, "--#{name} takes no value" if kind == :flag && value
        if value.nil? && kind != :flag && rest.first && !rest.first.start_with?("--") && !(kind == :maybe && File.directory?(rest.first))
          value = rest.shift
        end
        raise Refused, "--#{name} needs a value: --#{name}=..." if kind == :value && value.nil?
        opts[name] = value || true
      end
      takes = takes.sub(/\A<\w+> /, "") if opts["all"] # (instead of a name)
      needed, most = takes.count("<"), takes.count("<") + takes.count("[")
      raise Refused, usage(cmd) if pos.length < needed
      raise Refused, "#{shown(pos[most])} is one argument too many. #{usage(cmd)}" if pos.length > most
      pos[needed] = app_folder(pos[needed]) if takes.include?("[folder]")
      [pos, opts]
    end

    def parse_opts(_args)
      @parsed
    end

    def usage(cmd)
      takes, options, = COMMANDS.fetch(cmd)
      shown = options.reject { |name, _| name == "studio" }.map { |name, kind| "[--#{name}#{{ value: '=...', maybe: '[=...]' }[kind]}]" }
      "Usage: #{['lynr', cmd, takes, *shown].reject(&:empty?).join(' ')}"
    end

    # A text from the command line as a message may hold it
    def shown(text)
      text.match?(%r{\A[\w.:/=\[\]+~-]{1,200}\z}) ? text : "'#{Config.log_safe(text)[0, 200]}'"
    end

    # The folder of the app that a command is for. Without one nothing is made: there is only something to say.
    def app_folder(given)
      given = File.dirname(given) if given && File.file?(given) && File.basename(given) == "lyn.json"
      raise Refused, "There is no folder #{shown(given)}" if given && !File.directory?(given)
      root = Config.find_root(given || Dir.pwd)
      return root if root
      raise Refused, "There is no lyn.json in #{File.expand_path(given || Dir.pwd)} or above: #{command} new my-app makes an app"
    end

    # The app, for a command
    def project_of(target, held = :folder)
      Db::Migrator.hold(held) { Project.from_config(target) }
    end

    # How a printed command names this program: lynr when that is what the shell finds by it, else its path
    def command(folder = Dir.pwd)
      if ENV["BUNDLE_GEMFILE"].to_s != "" && defined?(::Bundler)
        above = File.join(File.dirname(File.expand_path(ENV["BUNDLE_GEMFILE"])), "")
        return "#{"BUNDLE_GEMFILE=#{quoted(ENV['BUNDLE_GEMFILE'])} " unless File.join(folder, '').start_with?(above)}bundle exec lynr"
      end
      return "lynr" unless File.basename($PROGRAM_NAME) == "lynr" && File.executable?($PROGRAM_NAME)
      found = ENV["PATH"].to_s.split(File::PATH_SEPARATOR).map { |dir| File.join(dir, "lynr") }.find { |file| File.file?(file) && File.executable?(file) }
      found && File.realpath(found) == File.realpath($PROGRAM_NAME) ? "lynr" : quoted(File.expand_path($PROGRAM_NAME))
    end

    # A text as the shell takes it
    def quoted(text)
      text.match?(%r{\A[\w./~+][\w./~+-]*\z}) ? text : "'#{text.gsub("'", %q('\\\\''))}'"
    end

    def cmd_version
      puts "lyn-ruby #{Lyn::VERSION} (Ruby #{RUBY_VERSION})"
      0
    end

    def cmd_help
      print_help(@parsed.first.first)
    end

    def cmd_new
      (dir,), opts = @parsed
      asked = [*Starters::PRESETS.select { |name| opts[name] }, *opts["preset"]].uniq
      raise Refused, "One starter at a time: #{asked.join(' or ')}" if asked.length > 1
      preset = asked.first || "default"
      raise Refused, "Unknown preset '#{Config.log_safe(preset)}': presets are #{Starters::PRESETS.join(', ')}" unless Starters::PRESETS.include?(preset)
      ext = (opts["ext"] || SourceFile::EXTENSIONS.first).delete_prefix(".")
      raise Refused, "Unknown extension '#{Config.log_safe(ext)}': --ext is #{SourceFile::EXTENSIONS.join(' or ')}" unless SourceFile::EXTENSIONS.include?(ext)
      target = File.expand_path(dir)
      raise Refused, "#{target} is a file: name a new folder" if File.exist?(target) && !File.directory?(target)
      held = File.directory?(target) ? (Dir.children(target) - %w[.git .DS_Store]).min : nil
      raise Refused, "#{shown(dir)} holds files already (#{held}): lynr new needs a new or empty folder" if held

      name = Starters.app_name(target)
      files = Starters.files(preset, stamp: Db::Migrator.new_stamp(target), name: name, extension: ext)
      files.each do |file, content|
        path = File.join(target, file)
        FileUtils.mkdir_p(File.dirname(path))
        # (.env has a key: nobody else reads it, at no moment)
        File.open(path, File::WRONLY | File::CREAT | File::EXCL, file == ".env" ? 0o600 : 0o666) { |f| f.write(content) }
      end
      lynr = command(target)
      migrates = files.keys.any? { |file| file.match?(%r{\Adatabase/migrations/.+\.rb\z}) }
      puts "Created the app #{name} in #{target} (preset: #{preset})", "", "Next steps:"
      puts "  cd #{quoted(dir.start_with?('-') ? "./#{dir}" : dir)}" unless target == Dir.pwd
      puts "  #{lynr} migrate" if migrates
      puts "  #{lynr} serve", "  Open http://127.0.0.1:8080#{'/api/health' if preset == 'api'}"
      puts "  Lyn Studio, for developing: http://127.0.0.1:8080/_lyn/studio"
      puts "", "Before that: the app's database needs SQLite. Install it: #{Db::SQLITE_HINT}" if migrates && !Db.sqlite?
      0
    rescue SystemCallError => e
      raise Refused, "Can't write the app in #{target}: #{e.message}"
    end

    # [a migrator, the migrations folder] of an app, connected the way it connects: by its bootstrap or lyn.json. Its pages
    # aren't read: they may need what these migrations make.
    def migrator_of(target)
      project = Project.new(Config.load_file(target), load: false)
      begin
        Db::Migrator.hold(:all) { project.boot! }
      rescue ConfigError
        raise
      rescue StandardError
        # (the bootstrap may read a table that these migrations make: with a database the command can go on)
        raise unless Db.connected?
      end
      need_database
      [Db::Migrator.new, project.config.migrations_path]
    end

    def need_database
      return if Db.connected?
      raise Refused, "No database: set \"database\" in lyn.json (\"database/app.sqlite\"), or connect one in the bootstrap, " \
                     "e.g. Lyn::Db.connect(File.expand_path(\"../database/app.sqlite\", __dir__))"
    end

    def cmd_migrate
      migrator, dir = migrator_of(@parsed.first.first)
      ran = migrator.run_dir(dir)
      puts ran.empty? ? "Nothing to migrate." : ran.map { |n| "Migrated: #{n}" }
      0
    end

    def cmd_migrate_rollback
      (target,), opts = @parsed
      steps = opts.fetch("steps", "1")
      raise Refused, "--steps is a number from 1, not #{shown(steps)}" unless steps.match?(/\A[1-9]\d{0,5}\z/)
      migrator, dir = migrator_of(target)
      undone = migrator.rollback(dir, steps: steps.to_i)
      puts undone.empty? ? "Nothing to roll back." : undone.map { |n| "Rolled back: #{n}" }
      0
    end

    def cmd_migrate_status
      migrator, dir = migrator_of(@parsed.first.first)
      list = migrator.status(dir)
      puts "No migrations in #{dir}." if list.empty?
      list.each do |name, at, batch|
        puts format("%-8s %-45s %s", at ? "ran" : "pending", name, at ? "batch #{batch}, #{at}" : "").rstrip
      end
      0
    end

    def cmd_make_migration
      pos, opts = parse_opts(@argv)
      name = pos.first.to_s.strip.downcase.gsub(/[^a-z0-9]+/, "_").gsub(/\A_|_\z/, "")
      raise Refused, "A migration's name is letters, digits and _: create_posts" if name.empty?
      dir = Config.load_file(pos[1]).migrations_path
      FileUtils.mkdir_p(dir)
      path = File.join(dir, "#{Db::Migrator.new_stamp(dir)}_#{name}.#{opts['sql'] ? 'sql' : 'rb'}")
      table = name[/\Acreate_(\w+)\z/, 1]
      body = if !opts["sql"]
               table ? Scaffold.migration_code(table) : CHANGE
             elsif table
               "CREATE TABLE #{table} (\n  id INTEGER PRIMARY KEY AUTOINCREMENT,\n  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP\n);\n-- down\nDROP TABLE #{table};\n"
             else
               "-- SQL that makes the change\n\n-- down\n-- SQL that undoes it\n"
             end
      created(path, body)
    end

    # A migration that changes something, to fill in
    CHANGE = "Lyn::Db.migration do\n  up do |schema|\n    # schema.table(\"posts\") { |t| t.string(\"color\").nullable }\n  end\n\n" \
             "  down do |schema|\n    # schema.table(\"posts\") { |t| t.drop_column(\"color\") }\n  end\nend\n"

    def cmd_make(kind)
      pos, _opts = parse_opts(@argv)
      raw = pos.first.to_s
      name = raw.split(%r{[/_\-\s]+}).last.to_s.sub(/\A./, &:upcase).gsub(/[^A-Za-z0-9]/, "")
      unless name.match?(/\A[A-Z][A-Za-z0-9]*\z/)
        raise Refused, usage("make:#{kind}")
      end
      root = pos[1]
      cfg = Config.load_file(root)
      snake = name.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
      folders = raw.split("/")[0...-1].reject(&:empty?)
      if folders.any? { |f| f.start_with?(".") }
        warn "Name a page inside the pages folder: #{raw}"
        return 1
      end
      # Folders are lowercase like the files in them ("Admin/Users" is admin/users.lynr): the URL comes from the path
      folders = folders.map { |f| f.match?(/\A[A-Za-z0-9_-]+\z/) ? f.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase : f }
      path, body = case kind
                   when "page"
                     dir = File.join(cfg.pages_path || File.join(root, "ui/pages"), *folders)
                     [SourceFile.target(dir, snake, cfg.extension), "def #{name}\n  Page.title(\"#{name}\")\n  return <section><h1>#{name}</h1></section>\nend\n"]
                   when "component"
                     [SourceFile.target(cfg.components_path, snake, cfg.extension),
                      "def #{name}(children: nil)\n  return <div class=\"#{snake.tr('_', '-')}\">{children}</div>\nend\n"]
                   when "model"
                     [File.join(root, "app/models/#{snake}.rb"),
                      "class #{name} < Lyn::Db::Model\n  table_name \"#{Db.plural(snake)}\"\n  fillable # :title, :body\n  hidden # :secret_token\nend\n"]
                   end
      FileUtils.mkdir_p(File.dirname(path))
      code = created(path, body)
      puts "Require it from app/boot.rb: require_relative \"models/#{snake}\"" if kind == "model" && code.zero?
      code
    end

    # Reads the table (or makes it, from --fields), and writes ui/pages/<table>.lynr behind sign-in
    def cmd_make_crud
      (model, target), opts = @parsed
      raise Refused, "--public and --auth (or --ability) exclude each other" if opts["public"] && (opts["auth"] || opts["ability"])
      project = project_of(target, :all)
      need_database
      guard = "" if opts["public"]
      guard = "auth #{opts['ability'].dump}" if opts["ability"]
      res = Scaffold.generate(project, model, fields: opts["fields"], guard: guard, force: !!opts["force"], virtual: !!opts["virtual"])
      puts "Created #{res[:migration]}, and the table #{res[:table]}" if res[:migration]
      puts "Created #{res[:path]}"
      if res[:left_out].any?
        puts "Left out (name them in --fields if the page may show and change them): #{res[:left_out].join(', ')}"
      end
      here = "http://127.0.0.1:#{project.config.serve_port}"
      # (from another folder the steps name the app's)
      app = " #{quoted(target)}" if target && Config.find_root(Dir.pwd) != project.config.root
      puts "", "Next steps:"
      puts "  #{command} migrate#{app}" if Db::Migrator.new.status(project.config.migrations_path).any? { |_, at, _| at.nil? }
      puts "  #{command} serve#{app}", "  Open #{here}#{res[:route]}", "", who_may_open(project, res, here)
      0
    end

    # Who may open the page that was made, and how one gets in
    def who_may_open(project, res, here)
      return "Everybody may open the page and change its rows (--public)." if res[:guard].empty?
      ability = res[:guard][/\Aauth (".*")\z/, 1]&.undump
      who = case ability
            when nil then "Whoever is signed in may open the page and change its rows"
            when "admin" then "Only an account with the role admin may open the page"
            else "Only an account with the permission #{ability}, or with the role admin, may open the page"
            end
      pages = project.page_routes.map(&:pattern)
      login = project.config.sign_in_path(pages)
      unless login
        return "#{who}, and this app has no sign-in: there is no page at #{Auth.login_redirect}. Add one (docs/auth-and-middleware.md, or see " \
               "what lynr new makes), or run this again with --public --force."
      end
      up = (%w[/register /signup /auth/register /auth/signup] & pages).first
      way = up ? "sign up at #{here}#{up}" : "sign in at #{here}#{login}"
      return "#{who}: #{way}." unless ability
      table = Auth.table_name
      if Db.table_exists?(table) && (%w[role email] - Db.columns(table)).any?
        return "#{who}: #{way}, and give your account the permission #{ability} at #{here}/_lyn/admin#rbac."
      end
      sql = "UPDATE #{table} SET role = 'admin' WHERE email = 'you@example.com'"
      conn = Db.connection
      file = conn.path unless conn.native || conn.path == ":memory:"
      file = file.delete_prefix(File.join(Dir.pwd, "")) if file
      "#{who}: #{way}, then give your account the role:\n  #{file ? "sqlite3 #{quoted(file)} \"#{sql}\"" : "#{sql};   (in the app's database)"}"
    end

    UI_KIT = File.expand_path("ui_kit", __dir__)

    def ui_kit
      SourceFile.in(UI_KIT).to_h { |file| [SourceFile.name(file), file] }
    end

    def cmd_ui_list
      ui_kit.each { |name, file| puts "#{name.ljust(14)}#{File.foreach(file, encoding: "UTF-8").first.delete_prefix('#').strip}" }
      0
    end

    # Copies a component of the kit (or all) into the app, where it is the app's own file
    def cmd_ui_add
      pos, opts = @parsed
      kit = ui_kit.keys
      names = opts["all"] ? kit : [kit.find { |n| n.casecmp?(pos[0]) } || raise(Refused, "The kit has no #{shown(pos[0])}: it has #{kit.join(', ')}")]
      cfg = Config.load_file(pos.last)
      names.each do |name|
        path = SourceFile.target(cfg.components_path, name, cfg.extension)
        next puts("Kept #{path}, which is there already") if opts["all"] && !opts["force"] && File.exist?(path)
        path = UiKit.add(name, cfg.components_path, overwrite: !!opts["force"], extension: cfg.extension)
        puts "Created #{path}: use it as <#{name} ... /> on any page"
      end
      0
    rescue UiKit::Error => e
      raise Refused, e.message.sub("(pass force to overwrite)", "(pass --force to replace it)")
    end

    # Writes a new file: 0, or 1 when there is one already
    def created(path, content)
      File.open(path, File::WRONLY | File::CREAT | File::EXCL) { |f| f.write(content) }
      puts "Created #{path}"
      0
    rescue Errno::EEXIST
      warn "Kept the existing #{path}"
      1
    end

    def cmd_serve
      pos, opts = parse_opts(@argv)
      # --split alone starts every service; --split=NAME makes this process one
      all_services = opts.delete("split") if opts["split"] == true
      if (opts["replicas"] || opts["split-port"]) && !all_services
        raise Refused, "--replicas and --split-port go with --split"
      end
      if !File.file?(File.join(pos.first, "lyn.json")) && Config.rails?(pos.first)
        raise Refused, "This is a Rails app, which serves its Lyn pages itself: bin/rails server"
      end
      $stdout.sync = true # (in a log file or a journal too, the address is there when the server is)
      ENV["LYN_ENV"] = "production" if opts["prod"]
      target = pos.first || Dir.pwd
      Config.serving = !opts["prod"] # (one develops here, also after a build)
      host = opts["host"] || "127.0.0.1"
      port = (opts["port"] || Config.load_file(target).serve_port).to_s
      unless port.match?(/\A\d{1,5}\z/) && port.to_i <= 65_535
        warn "[lyn-ruby] --port is a number from 1 to 65535 (0: any free port), not #{port}"
        return 1
      end
      # Hot reload (and with it Studio and error details) is a development feature: off in production unless
      # --hot asks for it, and even then Studio and error details stay off (Config#debug?, #studio_enabled?)
      hot = opts["hot"] ? true : (!opts["no-hot"] && :development)
      split_role = opts["split"] || opts["only"]

      ENV["LYN_SPLIT_ROLE"] = split_role.to_s if split_role
      app = Http::App.from_config(target, hot: hot)
      hot = app.project.config.hot_reload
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
      keep_activity(app.project)&.start if app.project.config.studio_enabled?
      Http::DevServer.new(app, host: host, port: port.to_i).start
      0
    rescue Http::DevServer::CannotListen => e
      warn "[lyn-ruby] #{e.message}"
      1
    rescue Split::Error => e
      warn "[lyn-ruby] #{e.message}"
      1
    ensure
      Config.serving = false
      split&.stop
    end

    # A process for each service of the app that the bootstrap gives no address
    def start_services(project, target, opts, hot)
      known, missing = project.server_registry.services.keys.sort.partition { |name| Service.registry.key?(name) }
      known.each { |name| puts "Service #{name.ljust(12)} -> #{Service.registry[name][:urls].join(', ')} (from #{project.config.bootstrap || 'the environment'}, not started)" }
      if missing.empty?
        puts "--split: no function says service \"name\", so there is nothing to start" if known.empty?
        return nil
      end
      split = Split.new(target, missing, replicas: [opts["replicas"].to_i, 1].max, port: opts["split-port"]&.to_i,
                                         args: hot ? ["--hot"] : ["--no-hot"]).start
      split.nodes.group_by(&:service).each { |name, nodes| puts "Service #{name.ljust(12)} -> #{nodes.map(&:url).join(', ')}" }
      split
    end

    # Compiles every file for a production start, without running the bootstrap: a build machine has no secrets
    def cmd_build
      pos, = parse_opts(@argv)
      project = Project.new(Config.load_file(pos.first || Dir.pwd), load: false)
      errors, compiled = project.build!
      errors = config_errors(project.config) + errors
      errors.each { |e| warn "#{e.file}:#{e.line}:#{e.col}: #{e.raw_message}" }
      if errors.any?
        warn "Not built: #{errors.length} error(s)"
        return 1
      end
      puts "Built #{compiled.length} files into #{Build.path(project.config)}"
      puts "Start it with: #{command} serve --prod", "Under another server (a config.ru) it runs in production too, unless LYN_ENV or APP_ENV says otherwise."
      0
    end

    def cmd_split_plan
      pos, opts = parse_opts(@argv)
      services = project_of(pos.first).server_registry.services.sort.to_h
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

    # This process's mails and scheduled runs are for Lyn Studio's Activity pages, in development (Studio::ActivityStore)
    def keep_activity(project)
      Studio::ActivityStore.keep_in(project.config.cache_path)
    end

    def cmd_queue_work
      pos, opts = parse_opts(@argv)
      target = pos.first || Dir.pwd
      keep_activity(project_of(target))
      if opts["once"]
        ran = Queue.work_all
        puts "Processed #{ran.length} job(s)."
        return 0
      end
      puts "Lyn Ruby queue worker started (Ctrl+C to stop)..."
      Queue.work
    end

    def cmd_queue_status
      pos, _opts = parse_opts(@argv)
      project_of(pos.first)
      st = Queue.stats
      puts %w[queued running completed failed].map { |k| "#{k}: #{st[k]}" }.join("  ")
      0
    end

    def cmd_queue_failed
      pos, _opts = parse_opts(@argv)
      project_of(pos.first)
      failed = Queue.failed_jobs
      puts "No failed jobs." if failed.empty?
      failed.each { |j| puts "#{j['id']}  #{j['name']}  attempts #{j['attempts']}/#{j['max_attempts']}  #{j['error']}" }
      0
    end

    def cmd_queue_retry
      pos, opts = parse_opts(@argv)
      id = pos.shift unless opts["all"]
      project_of(pos.first)
      ids = opts["all"] ? Queue.failed_jobs.map { |j| j["id"] } : [id].compact
      if ids.empty?
        puts "No failed jobs."
        return 0
      end
      ids.count do |i|
        puts Queue.retry(i) ? "Queued again: #{i}" : "Not a failed job: #{i}"
      rescue StandardError => e # (the others are still put back)
        warn "Couldn't put back #{i}: #{e.message.lines.first.to_s.strip}"
        true
      end.zero? ? 0 : 1
    end

    def cmd_schedule_work
      pos, _opts = parse_opts(@argv)
      keep_activity(project_of(pos.first))
      puts "Lyn Ruby scheduler started: #{Schedule.tasks.length} task(s), checked every minute (Ctrl+C to stop)..."
      Schedule.work
      0
    end

    def cmd_schedule_list
      pos, _opts = parse_opts(@argv)
      project_of(pos.first)
      puts "No scheduled tasks." if Schedule.tasks.empty?
      Schedule.tasks.each do |t|
        why = Schedule.problem_of(t)
        nxt = Schedule.next_runs(t).first
        flags = [t.timezone && "tz #{t.timezone.respond_to?(:name) ? t.timezone.name : t.timezone}",
                 t.without_overlapping && "no overlap"].select(&:itself).join(", ")
        puts format("%-24s %-16s %s%s", t.name, t.expression, why ? "never: #{why}" : "next #{nxt ? nxt.strftime('%Y-%m-%d %H:%M') : '-'}",
                    flags.empty? ? "" : "  (#{flags})")
      end
      0
    end

    # --studio=FILE is Studio's Run now: one task, its id and its result in the file
    def cmd_schedule_run
      pos, opts = parse_opts(@argv)
      target = pos.first || Dir.pwd
      project = project_of(target)
      keep_activity(project)
      if opts["studio"].is_a?(String)
        Studio::TaskRuns.child(project, opts["studio"])
        return 0
      end
      ran = Schedule.run_due!
      puts ran.empty? ? "No scheduled tasks due." : "Ran scheduled task(s): #{ran.join(', ')}"
      0
    end

    def cmd_check
      pos, opts = parse_opts(@argv)
      target = pos.first || Dir.pwd
      fmt = opts["format"] || "text"
      raise Refused, "--format is text, json or github, not #{shown(fmt)}" unless %w[text json github].include?(fmt)
      cfg = Config.load_file(target)
      # (a Rails app without a lyn.json: its code runs only inside Rails, so the files are compiled and not run)
      rails = Config.rails?(target) && !File.file?(File.join(target, "lyn.json"))
      project = Db::Migrator.hold(:folder) { Project.new(cfg, load: !rails) }
      errors = config_errors(cfg) + project.check!
      if rails && errors.empty?
        count = project.source_files.length
        puts fmt == "json" ? JSON.generate(ok: true, files: count, errors: []) : "No problems in #{count} files of this Rails app (#{cfg.sources.join(', ')})."
        return 0
      end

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
      project = project_of(target)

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
      raise Refused, "There is no file #{shown(file)}" unless File.file?(file)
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
      project = project_of(target)
      count = project.write_cache!
      puts "Compiled #{count} files into #{project.config.cache_path}"
      project.config.problems.empty? ? 0 : 1 # (Config has said what is wrong in lyn.json)
    end

    # What is wrong in lyn.json, as an error of that file
    def config_errors(cfg)
      cfg.problems.map { |text| CompileError.new(text, file: File.join(cfg.root, "lyn.json")) }
    end

    def cmd_clear
      pos, _opts = parse_opts(@argv)
      target = pos.first || Dir.pwd
      project = Project.from_config(target)
      begin
        project.clear_cache!
      rescue Error => e
        warn "[lyn-ruby] #{e.message}"
        return 1
      end
      path = project.config.cache_path
      puts "Cleared #{path}#{" (files that aren't Lyn's stay)" if File.directory?(path) && !File.symlink?(path)}"
      0
    end

    def cmd_lsp
      Lsp::Server.new.run
      0
    end

    def print_help(cmd = nil)
      if cmd
        cmd = ALIASES.fetch(cmd, cmd)
        raise Refused, "There is no command #{shown(cmd)}: see lynr help" unless COMMANDS.key?(cmd)
        puts usage(cmd), "", COMMANDS[cmd].last
        return 0
      end
      puts "lyn-ruby #{Lyn::VERSION}: JSX in Ruby (.lynr and .lrb files), on its own or in a Rails app", "", "Usage:"
      COMMANDS.each do |name, (takes, _options, what)|
        first, *more = what.lines(chomp: true)
        puts format("  lynr %-32s %s", "#{name} #{takes}", first), *more.map { |line| " " * 40 + line }
      end
      puts "", "The options of a command: lynr help <command>. [folder] is the app's: without it, the one you are in."
      0
    end
  end
end
