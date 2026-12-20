# frozen_string_literal: true

require "prism"
require "json"
require "digest"
require_relative "rb_to_js"
require_relative "debug_code"

module Lyn
  module Compiler
    # Emits minimal, tree-shaken JavaScript for interactive components in a .lynr file.
    # Static components emit 0 bytes of JavaScript!
    class JsEmitter
      # client_needs: { component => what each part of its browser code needs (see RubyEmitter#client_needs) }
      EmitResult = Struct.new(:js_code, :used_modules, :used_rb, :component_js, :client_props, :client_needs, :used_components,
                              :browser_components, :debug_parts, keyword_init: true)

      # debug: also give the code with its source map (debug_parts: [[name, code], ...], one for each script)
      def initialize(analysis, island_plans, debug: false)
        @debug = debug
        @analysis = analysis
        @island_plans = island_plans
        @used_modules = {}
        @used_rb = {}
        @component_js = {}
        @client_props = {}
        @client_needs = {}
        @used_components = {}
        @current_props = nil
      end

      def emit
        server_fns = {}
        @analysis.functions.each do |fn|
          server_fns[fn.name] = true if fn.called_from_handlers
        end
        browser_fns, @unavailable_fns = settle_browser_fns
        # (two files of a page can each have a component of the same name)
        mark = Digest::SHA256.hexdigest(@analysis.raw_source)[0, 8]
        component_names = @analysis.components.to_h { |c| [c.name, "#{c.name}@#{mark}"] }

        parts = []

        @island_plans.each do |comp_name, plan|
          @current_props = (@client_props[comp_name] ||= {})
          js = emit_island(plan, server_fns, browser_fns, component_names)
          @client_needs[comp_name] = @groups
          @component_js[comp_name] = js
          parts << js
        end
        @current_props = nil
        helpers = emit_used_helpers(parts, browser_fns)
        parts = helpers + parts
        if @debug
          names = helpers.map { |js| js[/\A__pe\.fn\.(\w+)/, 1] } + @island_plans.keys
          debug_parts = names.zip(parts)
          parts = parts.map { |js| DebugCode.strip(js) }
          @component_js.transform_values! { |js| DebugCode.strip(js) }
        end
        used_components = places(@used_components)
        browser_components = @analysis.components.to_h { |c| [c.name, emit_browser_component(c, server_fns, browser_fns, component_names)] }

        EmitResult.new(
          js_code: parts.join("\n"),
          used_modules: @used_modules.keys,
          used_rb: @used_rb.keys,
          component_js: @component_js,
          client_props: @client_props.transform_values(&:keys),
          client_needs: @client_needs,
          used_components: used_components,
          browser_components: browser_components,
          debug_parts: debug_parts
        )
      end

      private

      # What a page needs to render comp in the browser, when markup there has its tag: { "js" => its render function
      # (__pe.cmp[key]) and the helpers that calls, "key", "permissions", "modules", "rb", "uses" => the components in its own markup }, or { "why" => why the
      # browser can't have it }. A page gets it only when some markup on it uses it (see BrowserComponents).
      def emit_browser_component(comp, server_fns, browser_fns, component_names)
        why = server_side_reason(comp)
        return { "why" => why } if why
        saved = [@used_modules, @used_rb, @used_components]
        @used_modules = {}
        @used_rb = {}
        @used_components = {}
        begin
          trans = RbToJs.new(jsx_nodes: @analysis.jsx_nodes, server_fns: server_fns, browser_fns: browser_fns,
                             component_names: component_names, unavailable_fns: @unavailable_fns, file: @analysis.file, markup: true)
          render = trans.emit_component_render(comp)
          merge_usage(trans)
          key = component_names[comp.name]
          js = [*emit_used_helpers([render], browser_fns), "(__pe.cmp ??= {})[#{JSON.generate(key)}] = " \
                                                           "{ name: #{JSON.generate(comp.name)}, render: #{render} };"].join("\n")
          js = DebugCode.strip(js) if @debug
          # Its helpers get names of their own: the file that uses it can have others with the same names
          js = js.gsub(/__pe\.fn\.([A-Za-z_][A-Za-z0-9_]*)/) { "__pe.fn.#{key.tr('@', '$')}$#{Regexp.last_match(1)}" }
          { "js" => js, "key" => key, "permissions" => Array(comp.permissions).select(&:enforce).map(&:key),
            "modules" => @used_modules.keys, "rb" => @used_rb.keys, "uses" => places(@used_components) }
        rescue CompileError => e
          { "why" => "its code can't run there: #{e.raw_message.delete_suffix(' (in browser code)')}, at #{e.file}:#{e.line}" }
        rescue JSON::GeneratorError
          { "why" => "its code can't run there: it has text that isn't UTF-8" }
        ensure
          @used_modules, @used_rb, @used_components = saved
        end
      end

      def server_side_reason(comp)
        if comp.auth
          "it has auth above it, which runs on the server"
        elsif Array(comp.permissions).any? { |perm| perm.enforce && !perm.fallback.to_s.empty? }
          "its permission has a fallback, which only the server renders"
        elsif !(comp.state_vars + comp.context_vars + comp.live_vars + comp.call_specs).empty?
          "it has state of its own"
        elsif comp.is_interactive
          "it has event handlers of its own, or reads Page.path"
        end
      end

      def places(used)
        used.transform_values { |tag| [tag.line || 1, tag.col || 1] }
      end

      # The pure Ruby helpers the components' browser code calls, compiled to JS (__pe.fn.<name>), with the ones those
      # call in turn. The rest stay on the server: a helper only server code uses (how a price or a signature is made,
      # with a key in it) was sent to every visitor before, for being simple enough to run in a browser.
      def emit_used_helpers(scripts, browser_fns)
        by_name = @analysis.functions.select { |fn| browser_fns[fn.name] }.to_h { |fn| [fn.name, fn] }
        emitted = {}
        queue = scripts.dup
        while (js = queue.shift)
          js.scan(/__pe\.fn\.([A-Za-z_][A-Za-z0-9_]*)/) do |(name)|
            next if emitted.key?(name) || !by_name.key?(name)
            queue << (emitted[name] = emit_browser_helper(by_name[name], browser_fns))
          end
        end
        by_name.keys.filter_map { |name| emitted[name] }
      end

      # The helpers the browser can have: { name => true }, and why each other one can't run there ({ name => why }).
      # A helper the analyzer passed can still use Ruby the browser compiler doesn't translate, or call a helper that
      # can't run there: those stay on the server, and browser code that calls one is a compile error saying why.
      def settle_browser_fns
        unavailable = {}
        browser_fns = {}
        @analysis.functions.each do |fn|
          if fn.called_from_handlers
            unavailable[fn.name] = "it is a server function: event handlers call it on the server"
          elsif fn.can_run_in_browser
            browser_fns[fn.name] = true
          else
            unavailable[fn.name] = fn.browser_reason || "it uses code only the server has"
          end
        end
        by_name = @analysis.functions.to_h { |fn| [fn.name, fn] }
        loop do
          failed = browser_fns.keys.filter_map do |name|
            emit_browser_helper(by_name[name], browser_fns, unavailable, merge: false)
            nil
          rescue CompileError => e
            [name, "#{e.raw_message.delete_suffix(' (in browser code)')}, at line #{e.line}"]
          end
          break if failed.empty?
          failed.each do |name, why|
            browser_fns.delete(name)
            unavailable[name] = why
          end
        end
        [browser_fns, unavailable]
      end

      def emit_browser_helper(fn, browser_fns, unavailable = @unavailable_fns, merge: true)
        trans = RbToJs.new(
          jsx_nodes: @analysis.jsx_nodes,
          browser_fns: browser_fns,
          unavailable_fns: unavailable,
          file: @analysis.file,
          marks: @debug
        )
        code = trans.emit_function(fn.prism_node)
        merge_usage(trans) if merge
        "__pe.fn.#{fn.name} = #{code};"
      end

      def emit_island(plan, server_fns, browser_fns, component_names)
        comp = plan.component

        state_vars = {}
        comp.state_vars.each { |s| state_vars[s.name] = true }
        comp.context_vars.each { |c| state_vars[c.name] = true }
        comp.live_vars.each { |l| state_vars[l.name] = true }
        comp.call_specs.each do |cs|
          Analyzer::CALL_STATE_SLOTS.each_key do |slot|
            state_vars[cs.vars[slot]] = true if cs.vars[slot]
          end
        end

        flow = comp.flow
        flow.forget_used!
        markup_found = {}.compare_by_identity
        @plain_props = {}
        @groups = {} # { part of the page => RbToJs::Needs }
        prop_vars = {}
        comp.params.each { |p| prop_vars[p.name] = true }

        call_runners = {}
        comp.call_specs.each_with_index do |cs, idx|
          call_runners[cs.vars[:run]] = idx if cs.vars[:run]
        end

        # stmt: the statement the code is in, with the locals there. Without one, it runs later and sees the last ones.
        make_trans = lambda do |markup = true, stmt: nil|
          RbToJs.new(
            jsx_nodes: @analysis.jsx_nodes,
            state_vars: state_vars,
            prop_vars: prop_vars,
            call_runners: call_runners,
            server_fns: server_fns,
            browser_fns: browser_fns,
            component_names: component_names,
            unavailable_fns: @unavailable_fns,
            file: @analysis.file,
            markup: markup,
            flow: flow,
            stmt: stmt,
            marks: @debug,
            later: stmt&.group.to_s.start_with?("r") ? stmt.env : flow.last_env
          )
        end

        def_fields = []

        # 1. Context bindings
        unless comp.context_vars.empty?
          @used_modules["context"] = true
          ctx_entries = comp.context_vars.map do |cv|
            t = make_trans.call
            k_js = t.emit_expr(cv.key_node)
            merge_usage(t)
            "#{JSON.generate(cv.name)}: #{k_js}"
          end
          def_fields << "context: { #{ctx_entries.join(', ')} }"
        end

        # 2. Live subscriptions
        @used_modules["live"] = true unless comp.live_vars.empty?

        # 3. Reactive call() specs
        unless comp.call_specs.empty?
          @used_modules["call"] = true
          call_entries = comp.call_specs.map { |cs| emit_call_spec_js(cs, make_trans) }
          def_fields << "calls: [#{call_entries.join(', ')}]"
        end

        # 4. Event listeners (including onMount)
        unless plan.events.empty?
          ev_entries = plan.events.map do |ev|
            t = make_trans.call(false, stmt: ev[:stmt])
            parsed = Prism.parse(ev[:code])
            stmt = parsed.value.statements&.body&.first
            res = t.with_code(ev[:owner], ev[:base]) { t.emit_handler_fn(stmt, default_param: ev[:event] == "mount" ? "el" : "e") }
            merge_usage(t, ev[:group], markup_found, ev[:gates])
            "{ el: #{ev[:el]}, event: #{JSON.generate(ev[:event])}, fn: #{res[:code]} }"
          end
          def_fields << "events: [#{ev_entries.join(', ')}]"
        end

        # 5. Text bindings
        unless plan.texts.empty?
          txt_entries = plan.texts.map do |tb|
            t = make_trans.call(stmt: tb[:stmt])
            parsed = Prism.parse(tb[:code])
            expr_js = t.with_code(tb[:owner], tb[:base]) { t.emit_text(parsed.value) }
            merge_usage(t, tb[:group], markup_found, tb[:gates])
            "#{JSON.generate(tb[:slot].to_s)}: (s, p) => (#{expr_js})"
          end
          def_fields << "texts: { #{txt_entries.join(', ')} }"
        end

        # 6. Attribute bindings
        unless plan.attrs.empty?
          attr_entries = plan.attrs.map do |ab|
            t = make_trans.call(stmt: ab[:stmt])
            parsed = Prism.parse(ab[:code])
            expr_js = t.with_code(ab[:owner], ab[:base]) { t.emit_expr(parsed.value) }
            merge_usage(t, ab[:group], markup_found, ab[:gates])
            "{ el: #{ab[:el]}, attr: #{JSON.generate(ab[:attr])}, fn: (s, p) => (#{expr_js}) }"
          end
          def_fields << "attrs: [#{attr_entries.join(', ')}]"
        end

        # 7. Dynamic JSX blocks (conditionals, lists, reactive child components)
        unless plan.blocks.empty?
          @used_modules["blocks"] = true
          blk_entries = plan.blocks.map do |bb|
            t = make_trans.call(stmt: bb[:stmt])
            expr_js = if bb[:region]
                        t.emit_region(bb[:region].tree)
                      else
                        t.with_code(bb[:owner], bb[:base]) { t.emit_text(Prism.parse(bb[:code]).value) }
                      end
            merge_usage(t, bb[:group], markup_found, bb[:gates])
            "#{JSON.generate(bb[:slot].to_s)}: (s, p) => (#{expr_js})"
          end
          def_fields << "blocks: { #{blk_entries.join(', ')} }"
        end

        # 8. Reactive Page.* bindings
        page_entries = flow.page_values.map do |kind, value, _node|
          t = make_trans.call
          expr_js = t.emit_page_value(value, kind)
          merge_usage(t, "base", markup_found)
          "{ kind: #{JSON.generate(kind)}, fn: (s, p) => (#{expr_js}) }"
        end
        def_fields << "page: [#{page_entries.join(', ')}]" unless page_entries.empty?

        # 9. Navigation subscription (`Page.path`)
        if comp.uses_page_path
          @used_modules["nav"] = true
          def_fields << "nav: true"
        end

        @used_modules["server"] = true if comp.uses_server
        @used_modules["nav"] = true if comp.uses_nav

        flow.found = { markup: markup_found, title: page_entries.any? { |js| js.include?("p.__title") }, plain: @plain_props.keys.sort }

        # In lyn.guard(): code that throws while this component registers is reported with its name, and the
        # components after it in the page's script still register
        name = JSON.generate(comp.name)
        "__lyn.guard(#{name}, () => { __lyn.register(#{name}, { #{def_fields.join(', ')} }); });"
      end

      def emit_call_spec_js(cs, make_trans)
        vars_hash = {}
        Analyzer::CALL_STATE_SLOTS.each do |slot, js_name|
          vars_hash[js_name] = cs.vars[slot] if cs.vars[slot]
        end

        fields = ["vars: #{JSON.generate(vars_hash)}"]

        if cs.is_callback
          t = make_trans.call(false)
          cb = cs.target_node
          params = if cb.is_a?(Prism::LambdaNode) && cb.parameters.respond_to?(:parameters)
                     cb.parameters.parameters.requireds.map(&:name).map(&:to_s)
                   else
                     []
                   end
          arg_list = ["s", "p", *params.map { |n| t.jsid(n) }].join(", ")
          body_stmts = cb.is_a?(Prism::LambdaNode) ? t.body_statements(cb.body) : []
          body_js = t.emit_function_body(body_stmts, params: params)
          merge_usage(t)
          fields << "fn: async (#{arg_list}) => { #{body_js} }"

          default_lazy = !params.empty?
          if cs.options["lazy"]
            tl = make_trans.call
            fields << "lazy: (s, p) => (#{tl.emit_expr(cs.options['lazy'][:node])})"
            merge_usage(tl)
          else
            fields << "lazy: #{default_lazy}"
          end
        else
          tu = make_trans.call
          fields << "url: (s, p) => (#{tu.emit_expr(cs.target_node)})"
          merge_usage(tu)

          method_val = "GET"
          if cs.options["method"]
            tm = make_trans.call
            fields << "method: (s, p) => (#{tm.emit_expr(cs.options['method'][:node])})"
            merge_usage(tm)
            if cs.options["method"][:node].is_a?(Prism::StringNode)
              method_val = cs.options["method"][:node].unescaped.upcase
            end
          end

          %w[headers body credentials].each do |opt|
            next unless cs.options[opt]
            to = make_trans.call
            fields << "#{opt}: (s, p) => (#{to.emit_expr(cs.options[opt][:node])})"
            merge_usage(to)
          end

          if cs.options["lazy"]
            tl = make_trans.call
            fields << "lazy: (s, p) => (#{tl.emit_expr(cs.options['lazy'][:node])})"
            merge_usage(tl)
          else
            fields << "lazy: #{method_val != 'GET'}"
          end
        end

        "{ #{fields.join(', ')} }"
      end

      # group: the part of the page the code is for ("base": the component itself); gates: the permissions of the
      # elements it is in
      def merge_usage(trans, group = "base", markup = nil, gates = nil)
        if @current_props
          trans.used_props.each_key { |k| @current_props[k] = true }
          @plain_props&.merge!(trans.plain_props)
          needs = (@groups[group || "base"] ||= [])
          needs << Array(gates).reverse.reduce(trans.needs.to_a) { |n, perm| RbToJs.needs_if([:allowed, perm], n) } unless trans.needs.empty?
        end
        markup&.merge!(trans.browser_markup)
        trans.used_rb.each_key { |k| @used_rb[k] = true }
        trans.used_modules.each_key { |k| @used_modules[k] = true }
        @used_components.merge!(trans.used_components) { |_, first, _| first }
      end
    end
  end
end
