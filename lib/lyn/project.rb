# frozen_string_literal: true

require "fileutils"
require "digest"
require "uri"
require_relative "config"
require_relative "errors"
require_relative "source_map"
require_relative "compiler/file_compiler"
require_relative "build"
require_relative "cache_folder"
require_relative "runtime/component_context"
require_relative "runtime/server_registry"
require_relative "runtime/browser_runtime"
require_relative "runtime/page"
require_relative "http/param_types"
require_relative "runtime/z_index"
require_relative "runtime/context_store"

module Lyn
  module Compiled; end

  # Manages a Lyn project: discovers .lynr files, compiles and caches them into .lyn-cache,
  # builds file-based Page & JSON endpoint routes, registers server RPCs, and renders components/pages.
  class Project
    PageRoute = Struct.new(:pattern, :regex, :param_names, :file, :mod, :comp_def, :layouts, keyword_init: true)
    EndpointRoute = Struct.new(:pattern, :regex, :param_names, :methods, :file, :mod, :fn_def, keyword_init: true)

    attr_reader :config, :compiled_files, :modules, :page_routes, :endpoint_routes,
                :server_registry, :components, :not_found_route

    def self.from_config(path = Dir.pwd)
      new(Config.load_file(path))
    end

    # load: false leaves the bootstrap and the compiled code unread (lynr build)
    def initialize(config = Config.new, load: true)
      @config = config.is_a?(Config) ? config : Config.load_file(config)
      @compiled_files = {}
      @modules = {}
      @mtimes = {}
      @file_stats = {}
      @components = {}
      @page_routes = []
      @endpoint_routes = []
      @not_found_route = nil
      @server_registry = Runtime::ServerRegistry.new
      @server_registry.config = @config
      @server_registry.guard = @config.rpc_guard
      @server_registry.auth_resolver = @config.auth_resolver
      @bootstrap_loaded = false
      @mutex = Mutex.new
      @from_build = 0
      Config.built = !Config.serving && !@config.hot_reload && File.file?(Build.path(@config))
      refresh! if load
    end

    # Runs the bootstrap file only: what a command needs that works on the database
    def boot!
      load_bootstrap!
    end

    # The .lynr files of the source folders, also those that don't compile
    def source_files
      discover_files
    end

    # How many files the last start took from `lynr build`
    attr_reader :from_build

    # The file a Layout component (of page_routes' layouts) is in
    def layout_file(comp)
      (@layout_files || {})[comp]
    end

    # The last refresh that compiled something: {"durationMs", "compiledFiles", "totalFiles", "time", "timestamp"}
    # (Lyn Studio's overview), or nil
    attr_reader :last_compile

    def version_token
      Digest::SHA1.hexdigest(@mtimes.sort.map { |k, v| "#{k}:#{v}" }.join("|"))[0, 12]
    end

    # Stat-only fingerprint of project code and public CSS for dev HMR (`/_lyn/hmr`).
    # Never compiles `.lynr` files, so compile/syntax errors still yield a new `code` hash
    # and trigger `hmr.js` to fetch the page and display the live error overlay.
    def hmr_fingerprint
      root = @config.root.chomp(File::SEPARATOR)
      root_prefix = root + File::SEPARATOR

      code_files = []
      @config.source_paths.each do |dir|
        code_files.concat(SourceFile.in(dir))
      end

      lyn_json = File.join(root, "lyn.json")
      code_files << lyn_json if File.file?(lyn_json)

      bp = @config.bootstrap_path
      code_files << bp if bp && File.file?(bp)
      default_bp = File.join(root, "bootstrap.rb")
      code_files << default_bp if File.file?(default_bp)

      rb_dirs = (@config.source_paths + %w[ui app lib].map { |d| File.expand_path(d, root) }).uniq
      rb_dirs.each do |dir|
        next unless Dir.exist?(dir)
        Dir.glob("**/*.rb", base: dir).each { |f| code_files << File.expand_path(File.join(dir, f)) }
      end

      css_files = []
      pub = @config.public_path
      if Dir.exist?(pub)
        Dir.glob("**/*.css", base: pub).each { |f| css_files << File.expand_path(File.join(pub, f)) }
      end

      code_hash = fingerprint_files(code_files, root_prefix)
      css_hash = fingerprint_files(css_files, root_prefix)
      { "code" => code_hash, "css" => css_hash, "version" => code_hash }
    end

    def refresh!(force: false)
      @mutex.synchronize do
        load_bootstrap!
        files = discover_files
        changed = force || files.sort != @file_stats.keys.sort || files.any? { |f| file_stamp(f) != @file_stats[f] }
        return false unless changed

        # Stage recompilation so a compile/syntax error never poisons @mtimes/@file_stats or active tables
        new_compiled = @compiled_files.dup
        new_modules = @modules.dup
        new_mtimes = {}
        new_stats = {}
        replaced_const_names = []
        built = @config.hot_reload || @compiled_files.any? ? {} : Build.read(@config)
        @from_build = 0
        t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        compiled_count = 0

        files.each do |file|
          stamp = file_stamp(file)
          mt = stamp ? stamp[0] + (stamp[1] / 1_000_000_000.0) : File.mtime(file).to_f
          new_mtimes[file] = mt
          new_stats[file] = stamp
          if force || @file_stats[file] != stamp || !@compiled_files.key?(file)
            old_cf = @compiled_files[file]
            digest, cf = built[file]
            if digest && digest == Digest::SHA256.file(file).hexdigest
              @from_build += 1
            else
              cf = compile(file)
            end
            compiled_count += 1
            mod = load_compiled_module(cf)
            new_compiled[file] = cf
            new_modules[file] = mod
            if old_cf && old_cf.module_name != cf.module_name
              replaced_const_names << old_cf.module_name
            end
          end
        end

        (new_compiled.keys - files).each do |removed|
          old_cf = new_compiled.delete(removed)
          new_modules.delete(removed)
          replaced_const_names << old_cf.module_name if old_cf
        end

        if (err = new_compiled.values.filter_map { |cf| misplaced_guard(cf) }.first)
          raise err
        end
        if (err = same_component_error(new_compiled.values) || same_name_error(new_compiled.values))
          raise err
        end
        if (err = Compiler::BrowserComponents.new(new_compiled.values).errors.first)
          raise err
        end

        @compiled_files = new_compiled
        @modules = new_modules
        @mtimes = new_mtimes
        @file_stats = new_stats
        prune_unused_modules(replaced_const_names)
        rebuild_tables!
        now = Time.now
        @last_compile = { "durationMs" => ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000).round(2),
                          "compiledFiles" => compiled_count, "totalFiles" => files.length,
                          "time" => now.strftime("%H:%M:%S"), "timestamp" => now.to_f }
        true
      end
    end

    def check!
      compile_all.first
    end

    # Compiles every file and writes the build that a production start reads. Returns [errors, files]; nothing is
    # written when there are errors.
    def build!
      errors, compiled = compile_all
      Build.write(@config, compiled) if errors.empty?
      [errors, compiled]
    end

    # [errors, compiled files]
    def compile_all
      errors = []
      compiled = []
      discover_files.each do |file|
        begin
          compiled << Compiler::FileCompiler.compile_file(file)
          err = misplaced_guard(compiled.last)
          errors << err if err
        rescue CompileError => e
          errors << e
        end
      end
      err = same_component_error(compiled) || same_name_error(compiled)
      errors << err if err
      # (not with a file missing: its components would be reported as unknown)
      errors.concat(Compiler::BrowserComponents.new(compiled).errors) if errors.empty?
      [errors, compiled]
    end
    private :compile_all

    def write_cache!
      cache_dir = @config.cache_path
      FileUtils.mkdir_p(File.join(cache_dir, "compiled"))
      # (nothing stays of files that changed, moved or are gone)
      Dir.children(File.join(cache_dir, "compiled")).grep(CacheFolder::COMPILED).each { |old| FileUtils.rm_f(File.join(cache_dir, "compiled", old)) }
      @compiled_files.each_value do |cf|
        base = "#{SourceFile.name(cf.file)}.#{cf.fingerprint}"
        File.write(File.join(cache_dir, "compiled", "#{base}.rb"), cf.ruby_code)
        File.write(File.join(cache_dir, "compiled", "#{base}.js"), cf.js_code) unless cf.js_code.strip.empty?
      end
      @compiled_files.size
    end

    # What `lynr clear` does. Raises ConfigError, and deletes nothing, when the cache folder holds something of the app;
    # Error when something in it can't be deleted.
    def clear_cache!
      CacheFolder.clear(@config)
    end

    # Renders a single named component (used by Rails `<%= lyn("Counter", initial: 3) %>` and standalone).
    def render_component(name, props = {})
      refresh! if @config.hot_reload
      mod, comp_name = resolve_component(name.to_s)
      raise Error, "Unknown Lyn component '#{name}'" unless mod

      sym_props = props.transform_keys(&:to_sym)
      if sym_props.empty?
        mod.public_send(comp_name)
      else
        mod.public_send(comp_name, **sym_props)
      end
    rescue StandardError => e
      # Errors leave Lyn here when Rails renders a component (lyn() / render_lyn): give them .lynr line numbers
      raise SourceMap.remap!(e)
    end

    # Renders a full component/page with request lifecycle & script assembly.
    def render_page_route(route, params: {}, request_path: "/", csrf_token: nil, query: {})
      Runtime::Page.reset!(path: request_path, query: query)
      Runtime::Page.fallback_title(@config.title)
      Runtime::ZIndex.reset!
      Runtime::ContextStore.reset!
      Runtime::ComponentContext.reset!(resolver: method(:resolve_component))

      kwargs = build_route_kwargs(route.comp_def, params, query)
      content = if kwargs.empty?
                  route.mod.public_send(route.comp_def.name)
                else
                  route.mod.public_send(route.comp_def.name, **kwargs)
                end

      # Wrap inside nested Layout.lynr components (innermost -> outermost). With SPA navigation, each layout's children
      # sit in a <lyn-slot> named after that layout, and the whole body in the slot "": nav.js swaps in what is inside
      # the deepest layout both pages share (or the whole body when they share none), so that layout's islands keep
      # their state
      spa = @config.navigation == "spa"
      keys = route.layouts.map { |_mod, name, comp| layout_key(comp, name) }
      route.layouts.zip(keys).reverse_each do |(layout_mod, layout_name, _def), key|
        content = layout_mod.public_send(layout_name, children: spa ? slot(key, content) : content)
      end
      content = slot("", content) if spa && !document?(content.to_s)

      page_snap = Runtime::Page.snapshot
      if page_snap[:redirect]
        return { redirect: page_snap[:redirect], status: page_snap[:status] }
      end

      islands = Runtime::ComponentContext.islands
      scripts = Runtime::BrowserRuntime.scripts_for(
        compiled_files: @compiled_files.values,
        islands: islands,
        assets_path: @config.assets_path,
        spa: @config.navigation == "spa",
        hot: @config.hot_reload && !Lyn::Config.production?
      )

      html = wrap_document(content.to_s, page_snap, scripts, csrf_token: csrf_token, layouts: keys)
      { html: html, status: page_snap[:status], islands: islands }
    rescue StandardError => e
      raise SourceMap.remap!(e)
    end

    def match_page(path)
      clean = normalize_path(path)
      @page_routes.each do |r|
        if (m = r.regex.match(clean))
          params = decode_route_params(r.param_names, m)
          return [r, params] if params && typed_path_params_fit?(r.comp_def, params)
        end
      end
      nil
    end

    # Whether each path parameter is of its parameter's type (/users/abc is no match for id: Integer)
    def typed_path_params_fit?(comp_def, params)
      comp_def.params.all? do |p|
        type = Http::ParamTypes.type_of(p.default_code)
        !params.key?(p.name) || type.nil? || !Http::ParamTypes.coerce(params[p.name], type).equal?(Http::ParamTypes::INVALID)
      end
    end

    def match_endpoint(method, path)
      clean = normalize_path(path)
      up_method = method.to_s.upcase
      @endpoint_routes.each do |r|
        next unless r.methods.include?(up_method) || r.methods.include?("ANY")
        if (m = r.regex.match(clean))
          params = decode_route_params(r.param_names, m)
          return [r, params] if params
        end
      end
      nil
    end

    # The route's parameters, or nil (no match, so a 404) when one isn't %-encoded UTF-8 text ("/user/%zz", "/user/%ff",
    # "/user/%00"): those raised, so anyone could fill the error log with 500s
    def decode_route_params(names, match)
      names.each_with_index.to_h do |name, i|
        value = URI.decode_www_form_component(match[i + 1])
        return nil if !value.valid_encoding? || value.include?("\0")
        [name, value]
      end
    rescue ArgumentError
      nil
    end
    private :decode_route_params

    def resolve_component(name)
      clean = name.to_s.split("::").last
      entry = @components[name.to_s] || @components[clean]
      entry ? [entry[:mod], entry[:name]] : nil
    end

    private

    def load_bootstrap!
      return if @bootstrap_loaded
      bp = @config.bootstrap_path
      # Without it the app would run without its sign-in and access rules
      raise ConfigError, "The bootstrap file #{bp} (lyn.json \"bootstrap\") does not exist" if bp && !File.file?(bp)
      require bp if bp
      @bootstrap_loaded = true
      connect_default_database!
    end

    # lyn.json "database": the SQLite file the app uses when its bootstrap connects no database, opened on the first
    # query
    def connect_default_database!
      path = @config.database_path
      return unless path && defined?(Lyn::Db) && !Lyn::Db.connected?
      Lyn::Db.register(:default) { Lyn::Db::Connection.new(path: path, wal: true, foreign_keys: true) }
    end

    def compile(file)
      Compiler::FileCompiler.compile_file(file)
    end

    def discover_files
      @config.source_paths.flat_map { |dir| SourceFile.in(dir) }.uniq
    end

    HMR_SKIP_SEGMENTS = %w[node_modules vendor .git .lyn-cache tmp].freeze

    def file_stamp(path)
      st = File.stat(path)
      [st.mtime.tv_sec, st.mtime.tv_nsec, st.size]
    rescue SystemCallError
      nil
    end

    def fingerprint_files(paths, root_prefix)
      entries = []
      paths.uniq.sort.each do |path|
        rel = path.start_with?(root_prefix) ? path.delete_prefix(root_prefix) : path
        next if rel.split(File::SEPARATOR).any? { |seg| HMR_SKIP_SEGMENTS.include?(seg) }
        begin
          st = File.stat(path)
          next unless st.file?
          entries << "#{rel}:#{st.mtime.to_f}:#{st.mtime.nsec}:#{st.size}"
        rescue SystemCallError
          next
        end
      end
      Digest::SHA1.hexdigest(entries.join("\n"))
    end

    def prune_unused_modules(candidate_names)
      return if candidate_names.empty?
      active = @compiled_files.values.each_with_object({}) { |cf, h| h[cf.module_name] = true }
      candidate_names.uniq.each do |mod_name|
        next if active[mod_name]
        short = mod_name.sub(/\ALyn::Compiled::/, "")
        Lyn::Compiled.send(:remove_const, short) if Lyn::Compiled.const_defined?(short, false)
      end
    end

    def load_compiled_module(cf)
      # Define module freshly in Ruby
      short = cf.module_name.sub(/\ALyn::Compiled::/, "")
      Lyn::Compiled.send(:remove_const, short) if Lyn::Compiled.const_defined?(short, false)
      begin
        Object.class_eval(cf.ruby_code, cf.file, 1)
      rescue SyntaxError => e
        # (what only Ruby's compiler finds, such as a pattern that isn't one; it names lines of the compiled code)
        line, message = SourceMap.syntax_errors(e.message).first
        raise CompileError.new(message || e.message, file: cf.file, line: (line && cf.line_map && cf.line_map[line - 1]) || 1, col: 1)
      end
      SourceMap.register(cf.module_name, cf.file, cf.line_map) if cf.line_map
      Lyn::Compiled.const_get(short)
    end

    def rebuild_tables!
      @components = {}
      @page_routes = []
      @endpoint_routes = []
      @not_found_route = nil
      @server_registry = Runtime::ServerRegistry.new
      @server_registry.config = @config
      @server_registry.guard = @config.rpc_guard
      @server_registry.auth_resolver = @config.auth_resolver

      pages_dir = @config.pages_path
      layouts_by_dir = {}
      @layout_files = {}.compare_by_identity

      # First pass: index components, layouts, endpoints, and server functions
      @compiled_files.each do |file, cf|
        mod = @modules[file]

        cf.components.each do |comp|
          # (a small component beside another one, for its own file, doesn't take the place of one with a file of its own)
          own = own_component?(cf, comp)
          @components[comp.name] = { mod: mod, name: comp.name, file: file, def: comp, own: own } if own || !@components.dig(comp.name, :own)
          if pages_dir && file.start_with?(pages_dir + File::SEPARATOR) && comp.name == "Layout"
            layouts_by_dir[File.dirname(file)] = [mod, comp.name, comp]
            @layout_files[comp] = file
          end
        end

        cf.functions.each do |fn|
          if fn.called_from_handlers
            @server_registry.register(fn.name, mod, fn)
          end
          @server_registry.register_service(fn.name, mod, fn) if fn.service
          if fn.route
            regex, pnames = compile_route_pattern(fn.route.path)
            @endpoint_routes << EndpointRoute.new(
              pattern: fn.route.path,
              regex: regex,
              param_names: pnames,
              methods: fn.route.methods,
              file: file,
              mod: mod,
              fn_def: fn
            )
          end
        end
      end

      # Second pass: build page routes from `pages/` directory and explicit `route` annotations
      @compiled_files.each do |file, cf|
        mod = @modules[file]
        in_pages = pages_dir && file.start_with?(pages_dir + File::SEPARATOR)

        cf.components.each do |comp|
          next if comp.name == "Layout"

          if in_pages && comp.name == "NotFound"
            layouts = collect_layouts_for(file, pages_dir, layouts_by_dir)
            @not_found_route = PageRoute.new(
              pattern: "/*", regex: /\A.*\z/, param_names: [],
              file: file, mod: mod, comp_def: comp, layouts: layouts
            )
            next
          end

          pattern = if comp.route
                      comp.route.path
                    elsif in_pages
                      derive_page_pattern(file, pages_dir, comp)
                    end
          next unless pattern

          regex, pnames = compile_route_pattern(pattern)
          layouts = in_pages ? collect_layouts_for(file, pages_dir, layouts_by_dir) : []
          @page_routes << PageRoute.new(
            pattern: pattern,
            regex: regex,
            param_names: pnames,
            file: file,
            mod: mod,
            comp_def: comp,
            layouts: layouts
          )
        end
      end

      # Static routes before parameterized routes
      @page_routes.sort_by! { |r| [r.param_names.length, -r.pattern.length] }
      @endpoint_routes.sort_by! { |r| [r.param_names.length, -r.pattern.length] }
    end

    # A file's own component: the one it is named after, or the only one in it
    def own_component?(cf, comp)
      cf.components.length == 1 || SourceFile.component(cf.file).casecmp?(comp.name)
    end

    # A component is used by its name alone, whatever file it is in, so of two files for one name nobody could say which one
    # shows. (Pages are found by their address: users/index and posts/index both have an Index. A small component that
    # only its own file uses may have the name of another file's.) A CompileError that names both files, or nil.
    def same_component_error(compiled_files)
      dir = @config.pages_path
      seen = {}
      compiled_files.sort_by(&:file).each do |cf|
        in_pages = dir && cf.file.start_with?(dir + File::SEPARATOR)
        cf.components.each do |comp|
          keys = [[SourceFile.stem(cf.file), comp.name]] # (card.lynr and card.lrb)
          keys << [File.dirname(cf.file), comp.name] if in_pages && %w[Layout NotFound].include?(comp.name)
          keys << [nil, comp.name] if !in_pages && own_component?(cf, comp)
          other = keys.filter_map { |key| seen[key] }.find { |file, _| file != cf.file }
          if other
            what = in_pages && comp.name == "Layout" ? "the layout of this folder" : in_pages && comp.name == "NotFound" ? "the 404 page of this folder" : comp.name
            return CompileError.new("#{what} is also in #{other[0]}:#{other[1]}: keep one of the two files, or give one component another name",
                                    file: cf.file, line: comp.line, col: comp.col)
          end
          keys.each { |key| seen[key] = [cf.file, comp.line] }
        end
      end
      nil
    end

    # The browser names a server function by its name alone, whatever file it is in. Of two with one name, the file read
    # last took the calls of both, with its guards (or without any): a CompileError that names the two places, or nil.
    def same_name_error(compiled_files)
      seen = {}
      compiled_files.sort_by(&:file).each do |cf|
        cf.functions.each do |fn|
          next unless fn.called_from_handlers || fn.service
          other_file, other_fn = seen[fn.name]
          if other_file && other_file != cf.file
            return CompileError.new("#{fn.name}() is also a server function in #{other_file}:#{other_fn.line}. The browser " \
                                    "and the other nodes call server functions by name, so one would answer for the other, with its own " \
                                    "guards: give one of them another name", file: cf.file, line: fn.line, col: fn.col)
          end
          seen[fn.name] = [cf.file, fn]
        end
      end
      nil
    end

    # rate_limit and middleware run around a request, so they are for pages, endpoints and server functions (middleware
    # also for layouts). Above a component that is only part of a page they did nothing: a CompileError that says so,
    # or nil.
    def misplaced_guard(compiled)
      dir = @config.pages_path
      in_pages = dir && compiled.file.start_with?(dir + File::SEPARATOR)
      compiled.components.each do |c|
        guard = if c.rate_limit then "rate_limit"
                elsif !Array(c.middleware).empty? then "middleware"
                end
        next if guard.nil? || c.route
        frame = in_pages && %w[Layout NotFound].include?(c.name)
        next if frame && guard == "middleware"
        next if !frame && in_pages && derive_page_pattern(compiled.file, dir, c)
        return CompileError.new("#{guard} above #{c.name} does nothing, as #{c.name} is not a page: put it above the page, " \
                                "endpoint or server function", file: compiled.file, line: c.line, col: c.col)
      end
      nil
    end

    def collect_layouts_for(file, pages_dir, layouts_by_dir)
      list = []
      dir = File.dirname(file)
      loop do
        list.unshift(layouts_by_dir[dir]) if layouts_by_dir.key?(dir)
        break if dir == pages_dir || File.dirname(dir) == dir
        dir = File.dirname(dir)
      end
      list
    end

    def derive_page_pattern(file, pages_dir, comp)
      rel = SourceFile.stem(file.delete_prefix(pages_dir + File::SEPARATOR))
      segs = rel.split(File::SEPARATOR).map { |s| s.gsub(/([A-Z]+)([A-Z][a-z])/, '\1-\2').gsub(/([a-z\d])([A-Z])/, '\1-\2').tr("_", "-").downcase }
      # Only the component matching the file's basename (or Index) gets the file-based route
      base_camel = SourceFile.component(file)
      return nil unless comp.name.downcase == base_camel.downcase

      segs.pop if segs.last == "index"
      base = "/" + segs.join("/")
      comp.params.each do |p|
        next if p.name == "children" || p.kind == :rest || p.kind == :keyrest || p.kind == :opt
        # An optional keyword comes from the query string, unless its default is a type (id: Integer): then it is
        # a typed path segment
        next if p.kind == :keyopt && !Http::ParamTypes.required_marker?(p.default_code)
        base = base == "/" ? "/:#{p.name}" : "#{base}/:#{p.name}"
      end
      base
    end

    def compile_route_pattern(pattern)
      clean = normalize_path(pattern)
      pnames = []
      regex_str = clean.split("/", -1).map do |seg|
        if seg =~ /\A\{([A-Za-z_][A-Za-z0-9_]*)\}\z/ || seg =~ /\A:([A-Za-z_][A-Za-z0-9_]*)\z/
          pnames << Regexp.last_match(1)
          "([^/]+)"
        else
          Regexp.escape(seg)
        end
      end.join("/")
      [Regexp.new("\\A#{regex_str}\\z"), pnames]
    end

    # A route's pattern as an address, whichever way it was written: a leading / and {name} for each parameter
    def self.address(pattern)
      "/#{pattern.to_s.delete_prefix('/')}".gsub(%r{(?<=/):([A-Za-z_][A-Za-z0-9_]*)(?=/|\z)}, '{\1}')
    end

    def normalize_path(path)
      p = path.to_s.split("?", 2).first.to_s
      p = "/#{p}" unless p.start_with?("/")
      p = p.chomp("/") if p.length > 1
      p
    end

    # Path parameters first, then the query string for the page's other keyword parameters (?tab=), each
    # converted to its parameter's type (Http::ParamTypes). Raises RpcError 400 for a query value of the wrong type
    # or a missing required one.
    def build_route_kwargs(comp_def, params, query = {})
      kwargs = {}
      comp_def.params.each do |p|
        next unless %i[keyreq keyopt].include?(p.kind) && p.name != "children"
        type = Http::ParamTypes.type_of(p.default_code)
        raw = if params.key?(p.name)
                params[p.name]
              elsif query.key?(p.name) && !query[p.name].is_a?(Array) && !query[p.name].is_a?(Hash)
                query[p.name]
              else
                :__missing__
              end
        if raw == :__missing__
          if p.kind == :keyreq || Http::ParamTypes.required_marker?(p.default_code)
            raise RpcError.new("Missing parameter '#{p.name}'", 400)
          end
          next
        end
        val = Http::ParamTypes.coerce(raw, type)
        if val.equal?(Http::ParamTypes::INVALID)
          raise RpcError.new("Invalid parameter '#{p.name}': expected #{Http::ParamTypes.describe(type)}", 400)
        end
        kwargs[p.name.to_sym] = val
      end
      kwargs
    end

    # A layout's name in <lyn-slot data-pe-slot> and <meta name="lyn-layouts">: its file, relative to the pages
    # directory and without its extension, and the component ("layout:Layout", "admin/layout:Layout")
    def layout_key(comp, name)
      rel = SourceFile.stem(@layout_files[comp].to_s.delete_prefix(@config.pages_path.to_s + File::SEPARATOR))
      "#{rel.tr(File::SEPARATOR, '/')}:#{name}"
    end

    def slot(key, content)
      Runtime::RawHtml.new(%(<lyn-slot data-pe-slot="#{Runtime::RawHtml.escape(key)}">#{content}</lyn-slot>))
    end

    def document?(html)
      html.lstrip.downcase.start_with?("<!doctype", "<html")
    end

    def wrap_document(body_html, page_snap, scripts, csrf_token: nil, layouts: [])
      # Text with bytes that aren't UTF-8 (a file, a legacy column) is shown with U+FFFD rather than a 500
      body_html = body_html.dup.force_encoding(Encoding::UTF_8).scrub("\uFFFD") unless body_html.valid_encoding? && body_html.encoding == Encoding::UTF_8
      return body_html if document?(body_html)

      title = Runtime::RawHtml.escape(page_snap[:title] || @config.title)
      head_tags = page_snap[:head].join("\n")
      csrf_meta = csrf_token ? %(<meta name="csrf-token" content="#{Runtime::RawHtml.escape(csrf_token)}">) : ""
      rpc_meta = @config.rpc_path != "/_lyn/rpc" ? %(<meta name="lyn-rpc" content="#{Runtime::RawHtml.escape(@config.rpc_path)}">) : ""
      # SPA navigation swaps the next page in place when it has the same runtime (lyn-version), inside the deepest
      # layout both pages share (lyn-layouts); a <lyn-slot> takes no box of its own
      nav_meta = if @config.navigation == "spa"
                   [
                     '<meta name="lyn-navigation" content="spa">',
                     %(<meta name="lyn-layouts" content="#{Runtime::RawHtml.escape(layouts.join(','))}">),
                     %(<meta name="lyn-version" content="#{Runtime::BrowserRuntime.version}">),
                     "<style>lyn-slot{display:contents}</style>"
                   ].join("\n")
                 else
                   ""
                 end
      hmr_meta = (@config.hot_reload && !Lyn::Config.production?) ? '<meta name="lyn-hmr" content="/_lyn/hmr">' : ""
      # Only for a page whose browser code asks (is_allowed(), permission="" in what changes): making the list takes the
      # database, which other pages don't open
      perms_meta = if scripts.include?("rb.is_allowed(") && Lyn::Permissions.active?
                     perms_json = JSON.generate(Lyn::Permissions.effective_permissions)
                     %(<meta name="lyn-permissions" content="#{Runtime::RawHtml.escape(perms_json)}">)
                   else
                     ""
                   end

      <<~HTML
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>#{title}</title>
        #{nav_meta}
        #{hmr_meta}
        #{csrf_meta}
        #{rpc_meta}
        #{perms_meta}
        #{head_tags}
        </head>
        <body>
        #{body_html}
        #{scripts}
        </body>
        </html>
      HTML
    end
  end
end

require_relative "project_graph"
