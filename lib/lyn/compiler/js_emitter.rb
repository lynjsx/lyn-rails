# frozen_string_literal: true

require "prism"
require "json"
require_relative "rb_to_js"

module Lyn
  module Compiler
    # Emits minimal, tree-shaken JavaScript for interactive components in a .lynr file.
    # Static components emit 0 bytes of JavaScript!
    class JsEmitter
      EmitResult = Struct.new(:js_code, :used_modules, :used_rb, :component_js, :client_props, keyword_init: true)

      def initialize(analysis, island_plans)
        @analysis = analysis
        @island_plans = island_plans
        @used_modules = {}
        @used_rb = {}
        @component_js = {}
        @client_props = {}
        @current_props = nil
      end

      def emit
        server_fns = {}
        @analysis.functions.each do |fn|
          server_fns[fn.name] = true if fn.called_from_handlers
        end
        browser_fns, @unavailable_fns = settle_browser_fns
        component_names = @analysis.components.each_with_object({}) { |c, h| h[c.name] = true }

        parts = []

        @island_plans.each do |comp_name, plan|
          @current_props = (@client_props[comp_name] ||= {})
          js = emit_island(plan, server_fns, browser_fns, component_names)
          @component_js[comp_name] = js
          parts << js
        end
        @current_props = nil
        parts = emit_used_helpers(parts, browser_fns) + parts

        EmitResult.new(
          js_code: parts.join("\n"),
          used_modules: @used_modules.keys,
          used_rb: @used_rb.keys,
          component_js: @component_js,
          client_props: @client_props.transform_values(&:keys)
        )
      end

      private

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
          file: @analysis.file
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

        derived_vars = {}
        comp.derived_vars.each { |d| derived_vars[d.name] = d.expr_node }

        prop_vars = {}
        comp.params.each { |p| prop_vars[p.name] = true }

        local_handlers = {}
        comp.local_handlers.each { |lh| local_handlers[lh.name] = lh.lambda_node }

        call_runners = {}
        comp.call_specs.each_with_index do |cs, idx|
          call_runners[cs.vars[:run]] = idx if cs.vars[:run]
        end

        make_trans = lambda do |markup = true|
          RbToJs.new(
            jsx_nodes: @analysis.jsx_nodes,
            state_vars: state_vars,
            derived_vars: derived_vars,
            prop_vars: prop_vars,
            local_handlers: local_handlers,
            call_runners: call_runners,
            server_fns: server_fns,
            browser_fns: browser_fns,
            component_names: component_names,
            unavailable_fns: @unavailable_fns,
            file: @analysis.file,
            markup: markup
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
            t = make_trans.call(false)
            parsed = Prism.parse(ev[:code])
            stmt = parsed.value.statements&.body&.first
            res = t.with_base(ev[:base]) { t.emit_handler_fn(stmt, default_param: ev[:event] == "mount" ? "el" : "e") }
            merge_usage(t)
            "{ el: #{ev[:el]}, event: #{JSON.generate(ev[:event])}, fn: #{res[:code]} }"
          end
          def_fields << "events: [#{ev_entries.join(', ')}]"
        end

        # 5. Text bindings
        unless plan.texts.empty?
          txt_entries = plan.texts.map do |tb|
            t = make_trans.call
            parsed = Prism.parse(tb[:code])
            expr_js = t.with_base(tb[:base]) { t.emit_text(parsed.value) }
            merge_usage(t)
            "#{JSON.generate(tb[:slot].to_s)}: (s, p) => (#{expr_js})"
          end
          def_fields << "texts: { #{txt_entries.join(', ')} }"
        end

        # 6. Attribute bindings
        unless plan.attrs.empty?
          attr_entries = plan.attrs.map do |ab|
            t = make_trans.call
            parsed = Prism.parse(ab[:code])
            expr_js = t.with_base(ab[:base]) { t.emit_expr(parsed.value) }
            merge_usage(t)
            "{ el: #{ab[:el]}, attr: #{JSON.generate(ab[:attr])}, fn: (s, p) => (#{expr_js}) }"
          end
          def_fields << "attrs: [#{attr_entries.join(', ')}]"
        end

        # 7. Dynamic JSX blocks (conditionals, lists, reactive child components)
        unless plan.blocks.empty?
          @used_modules["blocks"] = true
          blk_entries = plan.blocks.map do |bb|
            t = make_trans.call
            parsed = Prism.parse(bb[:code])
            expr_js = t.with_base(bb[:base]) { t.emit_text(parsed.value) }
            merge_usage(t)
            "#{JSON.generate(bb[:slot].to_s)}: (s, p) => (#{expr_js})"
          end
          def_fields << "blocks: { #{blk_entries.join(', ')} }"
        end

        # 8. Reactive Page.* bindings
        unless comp.page_bindings.empty?
          page_entries = comp.page_bindings.map do |pb|
            t = make_trans.call
            expr_js = t.emit_expr(pb.expr_node)
            merge_usage(t)
            "{ kind: #{JSON.generate(pb.kind)}, fn: (s, p) => (#{expr_js}) }"
          end
          def_fields << "page: [#{page_entries.join(', ')}]"
        end

        # 9. Navigation subscription (`Page.path`)
        if comp.uses_page_path
          @used_modules["nav"] = true
          def_fields << "nav: true"
        end

        @used_modules["server"] = true if comp.uses_server
        @used_modules["nav"] = true if comp.uses_nav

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
          body_stmts = cb.is_a?(Prism::LambdaNode) && cb.body.is_a?(Prism::StatementsNode) ? cb.body.body : []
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

      def merge_usage(trans)
        trans.used_props.each_key { |k| @current_props[k] = true } if @current_props
        trans.used_rb.each_key { |k| @used_rb[k] = true }
        trans.used_modules.each_key { |k| @used_modules[k] = true }
      end
    end
  end
end
