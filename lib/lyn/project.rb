# frozen_string_literal: true

require "fileutils"
require "digest"
require "uri"
require_relative "config"
require_relative "errors"
require_relative "source_map"
require_relative "compiler/file_compiler"
require_relative "runtime/component_context"
require_relative "runtime/server_registry"
require_relative "runtime/browser_runtime"
require_relative "runtime/page"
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

    def initialize(config = Config.new)
      @config = config.is_a?(Config) ? config : Config.load_file(config)
      @compiled_files = {}
      @modules = {}
      @mtimes = {}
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
      refresh!
    end

    def version_token
      Digest::SHA1.hexdigest(@mtimes.sort.map { |k, v| "#{k}:#{v}" }.join("|"))[0, 12]
    end

    def refresh!(force: false)
      @mutex.synchronize do
        load_bootstrap!
        files = discover_files
        changed = force || files.sort != @mtimes.keys.sort || files.any? { |f| File.mtime(f).to_f != @mtimes[f] }
        return false unless changed

        # Recompile only changed files
        new_mtimes = {}
        files.each do |file|
          mt = File.mtime(file).to_f
          new_mtimes[file] = mt
          if force || @mtimes[file] != mt || !@compiled_files.key?(file)
            cf = Compiler::FileCompiler.compile_file(file)
            @compiled_files[file] = cf
            @modules[file] = load_compiled_module(cf)
          end
        end
        (@compiled_files.keys - files).each do |removed|
          @compiled_files.delete(removed)
          @modules.delete(removed)
        end
        @mtimes = new_mtimes
        rebuild_tables!
        true
      end
    end

    def check!
      errors = []
      discover_files.each do |file|
        begin
          Compiler::FileCompiler.compile_file(file)
        rescue CompileError => e
          errors << e
        end
      end
      errors
    end

    def write_cache!
      cache_dir = @config.cache_path
      FileUtils.mkdir_p(File.join(cache_dir, "compiled"))
      @compiled_files.each_value do |cf|
        base = "#{File.basename(cf.file, '.lynr')}.#{cf.fingerprint}"
        File.write(File.join(cache_dir, "compiled", "#{base}.rb"), cf.ruby_code)
        File.write(File.join(cache_dir, "compiled", "#{base}.js"), cf.js_code) unless cf.js_code.strip.empty?
      end
      @compiled_files.size
    end

    def clear_cache!
      FileUtils.rm_rf(@config.cache_path)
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
    def render_page_route(route, params: {}, request_path: "/", csrf_token: nil)
      Runtime::Page.reset!(path: request_path)
      Runtime::ZIndex.reset!
      Runtime::ContextStore.reset!
      Runtime::ComponentContext.reset!(resolver: method(:resolve_component))

      kwargs = build_route_kwargs(route.comp_def, params)
      content = if kwargs.empty?
                  route.mod.public_send(route.comp_def.name)
                else
                  route.mod.public_send(route.comp_def.name, **kwargs)
                end

      # Wrap inside nested Layout.lynr components (innermost -> outermost)
      route.layouts.reverse_each do |layout_mod, layout_name|
        content = layout_mod.public_send(layout_name, children: content)
      end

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
        hot: @config.hot_reload
      )

      html = wrap_document(content.to_s, page_snap, scripts, csrf_token: csrf_token)
      { html: html, status: page_snap[:status], islands: islands }
    rescue StandardError => e
      raise SourceMap.remap!(e)
    end

    def match_page(path)
      clean = normalize_path(path)
      @page_routes.each do |r|
        if (m = r.regex.match(clean))
          params = {}
          r.param_names.each_with_index { |name, i| params[name] = URI.decode_www_form_component(m[i + 1]) }
          return [r, params]
        end
      end
      nil
    end

    def match_endpoint(method, path)
      clean = normalize_path(path)
      up_method = method.to_s.upcase
      @endpoint_routes.each do |r|
        next unless r.methods.include?(up_method) || r.methods.include?("ANY")
        if (m = r.regex.match(clean))
          params = {}
          r.param_names.each_with_index { |name, i| params[name] = URI.decode_www_form_component(m[i + 1]) }
          return [r, params]
        end
      end
      nil
    end

    def resolve_component(name)
      clean = name.to_s.split("::").last
      entry = @components[name.to_s] || @components[clean]
      entry ? [entry[:mod], entry[:name]] : nil
    end

    private

    def load_bootstrap!
      return if @bootstrap_loaded
      @bootstrap_loaded = true
      bp = @config.bootstrap_path
      require bp if bp && File.file?(bp)
    end

    def discover_files
      found = []
      @config.source_paths.each do |dir|
        next unless Dir.exist?(dir)
        Dir.glob(File.join(dir, "**", "*.lynr")).sort.each { |f| found << File.expand_path(f) }
      end
      found.uniq
    end

    def load_compiled_module(cf)
      # Define module freshly in Ruby
      short = cf.module_name.sub(/\ALyn::Compiled::/, "")
      Lyn::Compiled.send(:remove_const, short) if Lyn::Compiled.const_defined?(short, false)
      Object.class_eval(cf.ruby_code, cf.file, 1)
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

      # First pass: index components, layouts, endpoints, and server functions
      @compiled_files.each do |file, cf|
        mod = @modules[file]

        cf.components.each do |comp|
          @components[comp.name] = { mod: mod, name: comp.name, file: file, def: comp }
          if pages_dir && file.start_with?(pages_dir + File::SEPARATOR) && comp.name == "Layout"
            layouts_by_dir[File.dirname(file)] = [mod, comp.name]
          end
        end

        cf.functions.each do |fn|
          if fn.called_from_handlers
            @server_registry.register(fn.name, mod, fn)
          end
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
      rel = file.delete_prefix(pages_dir + File::SEPARATOR).delete_suffix(".lynr")
      segs = rel.split(File::SEPARATOR).map { |s| s.gsub(/([A-Z]+)([A-Z][a-z])/, '\1-\2').gsub(/([a-z\d])([A-Z])/, '\1-\2').tr("_", "-").downcase }
      # Only the component matching the file's basename (or Index) gets the file-based route
      base_camel = File.basename(file, ".lynr").split(/[_-]/).map(&:capitalize).join
      return nil unless comp.name.downcase == base_camel.downcase

      segs.pop if segs.last == "index"
      base = "/" + segs.join("/")
      comp.params.each do |p|
        next if p.name == "children" || p.kind == :rest || p.kind == :keyrest || p.kind == :opt || p.kind == :keyopt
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

    def normalize_path(path)
      p = path.to_s.split("?", 2).first.to_s
      p = "/#{p}" unless p.start_with?("/")
      p = p.chomp("/") if p.length > 1
      p
    end

    def build_route_kwargs(comp_def, params)
      kwargs = {}
      comp_def.params.each do |p|
        next unless params.key?(p.name)
        kwargs[p.name.to_sym] = params[p.name]
      end
      kwargs
    end

    def wrap_document(body_html, page_snap, scripts, csrf_token: nil)
      # Text with bytes that aren't UTF-8 (a file, a legacy column) is shown with U+FFFD rather than a 500
      body_html = body_html.dup.force_encoding(Encoding::UTF_8).scrub("\uFFFD") unless body_html.valid_encoding? && body_html.encoding == Encoding::UTF_8
      return body_html if body_html.lstrip.downcase.start_with?("<!doctype", "<html")

      title = Runtime::RawHtml.escape(page_snap[:title] || "Lyn Rails")
      head_tags = page_snap[:head].join("\n")
      csrf_meta = csrf_token ? %(<meta name="csrf-token" content="#{Runtime::RawHtml.escape(csrf_token)}">) : ""
      rpc_meta = @config.rpc_path != "/_lyn/rpc" ? %(<meta name="lyn-rpc" content="#{Runtime::RawHtml.escape(@config.rpc_path)}">) : ""
      nav_meta = @config.navigation == "spa" ? '<meta name="lyn-navigation" content="spa">' : ""
      perms_meta = if defined?(Lyn::Permissions) && Lyn::Permissions.active?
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
