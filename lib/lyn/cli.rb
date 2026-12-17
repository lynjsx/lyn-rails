# frozen_string_literal: true

require "json"
require "fileutils"
require_relative "../lyn_rails"
require_relative "lsp/server"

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
      when "schedule:run" then cmd_schedule_run
      when "lsp" then cmd_lsp
      when "version", "-v", "--version"
        puts "lyn-rails #{Lyn::VERSION} (Ruby #{RUBY_VERSION})"
        0
      else
        print_help
        cmd == "help" || cmd == "-h" || cmd == "--help" ? 0 : 1
      end
    end

    private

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
          elsif args[i + 1] && !args[i + 1].start_with?("--")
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

    def cmd_new
      pos, _opts = parse_opts(@argv)
      dir = pos.first
      unless dir
        warn "Usage: lynr new <directory>"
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
                <strong>lyn-rails</strong>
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
          Page.title("Welcome to lyn-rails")
          count = state(0)
          name = state("Rails Dev")
          reply = state("")

          return (
            <section class="card">
              <h1>Welcome to lyn-rails</h1>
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
          Page.title("About — lyn-rails")
          return (
            <section class="card">
              <h1>Zero-JS Static Page</h1>
              <p>This page has no state or handlers, so it ships 0 bytes of component JavaScript.</p>
            </section>
          )
        end
      LYNR

      puts "Created lyn-rails app in #{target}"
      puts "Run: lynr serve #{dir}"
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
      pos, opts = parse_opts(@argv)
      target = pos.first || Dir.pwd
      host = opts["host"] || "127.0.0.1"
      port = (opts["port"] || "8080").to_i
      # Hot reload (and with it Studio and error details) is a development feature: off in production unless
      # --hot asks for it, and even then Studio and error details stay off (Config#debug?, #studio_enabled?)
      hot = opts["hot"] ? true : (!opts["no-hot"] && !Config.production?)
      split_role = opts["split"] || opts["only"]

      app = Http::App.from_config(target, hot: hot)
      if split_role
        ENV["LYN_SPLIT_ROLE"] = split_role.to_s
        puts "Lyn split service role: #{split_role}"
        # A service node takes only signed calls from its mesh, once there is a secret to check them with
        if split_role.to_s != "ui"
          if !app.project.config.service_secret.to_s.empty?
            app.project.config.require_service_signature = true
            puts "RPC requires a valid X-Lyn-Service-Sig (LYN_SERVICE_SECRET)"
          elsif Config.production?
            warn "[lyn-rails] refusing to start service node '#{split_role}' in production without LYN_SERVICE_SECRET"
            return 1
          else
            warn "[lyn-rails] LYN_SERVICE_SECRET is not set: this service node accepts unsigned RPC (dev only)"
          end
        end
      end
      Http::DevServer.new(app, host: host, port: port).start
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
      puts "Lyn Rails queue worker started (Ctrl+C to stop)..."
      loop do
        job = Queue.work_next
        sleep(job ? 0.05 : 0.5)
      end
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
        lyn-rails #{Lyn::VERSION} — JSX-in-Ruby (.lynr) reactive components for Rails & standalone Rack

        Usage:
          lynr new <dir>                         Scaffold a new lyn-rails project
          lynr serve [target] [--port 8080] [--split=api|ui]  Start dev server with hot reload
          lynr check [target] [--format=text]    Static-check all .lynr files (text|json|github)
          lynr list [target] [--json]            List pages, endpoints, components, and server RPCs
          lynr compile <file.lynr>               Inspect compiled Ruby & JS for a single .lynr file
          lynr cache [target] / clear [target]   Precompile or clear .lyn-cache
          lynr queue:work [target] [--once]      Run durable background job queue worker
          lynr schedule:run [target]             Execute due cron scheduled tasks
          lynr lsp                               Start stdio Language Server Protocol (LSP 3.17) server
      HELP
    end
  end
end
