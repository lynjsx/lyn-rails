# frozen_string_literal: true

require "prism"
require "json"
require_relative "jsx_ast"
require_relative "../runtime/raw_html"

module Lyn
  module Compiler
    # Compiles a FileAnalysis into fast, standalone Ruby SSR code plus island binding descriptors
    # (which JsEmitter uses to emit matching browser hydration bindings).
    class RubyEmitter
      include JsxAst

      # Shared binding plan for one interactive component so SSR markers & JS selectors match 1:1.
      IslandPlan = Struct.new(
        :component, :events, :texts, :attrs, :blocks, :used_props, :has_root_tag,
        keyword_init: true
      )

      # line_map[i] = the .lynr line that compiled Ruby line i + 1 came from (nil: generated scaffolding)
      EmitResult = Struct.new(:ruby_code, :island_plans, :line_map, keyword_init: true)

      # Source-line bookkeeping (see #finalize). A marker line "# @lyn:N" says the next compiled line is .lynr line
      # N and the lines after it follow one for one; "# @lyn:N=" says every line until the next marker is generated
      # code standing for line N. A sentinel PAD_OPEN N PAD_CLOSE inside a line says "the code after this point is on
      # line N": where the compiled code is behind, finalize breaks the line there. Sentinels are only placed right
      # after "(" or before ")", where a line break is valid Ruby.
      MARK_RE = /\A\s*# @lyn:(\d+)(=?)\z/
      PAD_OPEN = "\u0001"
      PAD_CLOSE = "\u0002"
      PAD_SPLIT_RE = /(\u0001\d+\u0002)/
      PAD_WHOLE_RE = /\A\u0001(\d+)\u0002\z/

      def initialize(analysis, module_const:)
        @analysis = analysis
        @module_const = module_const
        @jsx_nodes = analysis.jsx_nodes
        @ruby_src = analysis.ruby_source
        @island_plans = {}
      end

      def emit
        out = +"# frozen_string_literal: true\n"
        out << "# Compiled by lyn-rails from #{@analysis.file}\n\n"
        out << "module #{@module_const}\n"
        out << "  extend ::Lyn::Runtime::Helpers\n\n"

        Array(@analysis.top_level_nodes).each do |node|
          out << indent("#{line_mark(node.location.start_line)}\n#{slice_node(node)}", 2) << "\n"
        end
        out << "\n" unless Array(@analysis.top_level_nodes).empty?

        @analysis.functions.each do |fn|
          out << emit_function(fn) << "\n"
        end

        @analysis.components.each do |comp|
          out << emit_component(comp) << "\n"
        end

        out << "end\n"
        code, line_map = finalize(out)
        EmitResult.new(ruby_code: code, island_plans: @island_plans, line_map: line_map)
      end

      private

      def line_mark(line, fixed: false)
        "# @lyn:#{line}#{fixed ? '=' : ''}"
      end

      def pad(line)
        line ? "#{PAD_OPEN}#{line}#{PAD_CLOSE}" : ""
      end

      # Resolves markers and sentinels: returns the clean Ruby and, for each of its lines, the .lynr line it came from.
      # Breaking a line at a sentinel when the compiled code is behind the source keeps most code on its true line
      # (a JSX block, which compiles to one long line, gets its expressions back on the lines they were written on);
      # the map covers the rest (generated setup lines, which put the compiled code ahead).
      def finalize(code)
        out = []
        map = []
        cur = nil
        fixed = false
        code.each_line(chomp: true) do |line|
          if (m = MARK_RE.match(line))
            cur = m[1].to_i
            fixed = m[2] == "="
            next
          end
          buf = +""
          line.split(PAD_SPLIT_RE).each do |seg|
            pm = PAD_WHOLE_RE.match(seg)
            unless pm
              buf << seg
              next
            end
            target = pm[1].to_i
            next if fixed || cur.nil? || target <= cur
            (target - cur).times do
              out << buf
              map << cur
              buf = +""
              cur += 1
            end
          end
          out << buf
          map << cur
          cur += 1 if cur && !fixed
        end
        ["#{out.join("\n")}\n", map]
      end

      def slice_node(node)
        return "" unless node
        start_off = node.location.start_offset
        end_off = max_end_offset(node)
        @ruby_src.byteslice(start_off, end_off - start_off)
      end

      def max_end_offset(node)
        best = node.location.end_offset
        walk_prism(node) do |n|
          best = n.location.end_offset if n.location.end_offset > best
          if n.respond_to?(:closing_loc) && n.closing_loc && n.closing_loc.end_offset > best
            best = n.closing_loc.end_offset
          end
        end
        best
      end

      def emit_function(fn)
        node = fn.prism_node
        sig = format_params(fn.params)
        body_code = node.body ? replace_jsx_in_ruby(slice_node(node.body), nil) : "nil"
        body_line = node.body ? node.body.location.start_line : node.location.start_line
        [
          "  #{line_mark(node.location.start_line, fixed: true)}",
          "  def self.#{fn.name}(#{sig})",
          "    #{line_mark(body_line)}",
          indent(body_code, 4).chomp,
          "  #{line_mark(node.location.end_line, fixed: true)}",
          "  end",
          ""
        ].join("\n")
      end

      def emit_component(comp)
        plan = nil
        if comp.is_interactive
          plan = IslandPlan.new(
            component: comp,
            events: [],
            texts: [],
            attrs: [],
            blocks: [],
            used_props: {},
            has_root_tag: false
          )
          @island_plans[comp.name] = plan
          @el_counter = 0
          @text_counter = 0
          @block_counter = 0
          @reactive_names = build_reactive_set(comp)
        else
          @reactive_names = {}
        end

        sig = format_params(comp.params)
        # Accept optional `children: nil` if not already declared
        has_children_param = comp.params.any? { |p| p.name == "children" || p.kind == :keyrest }
        full_sig = if has_children_param
                     sig
                   elsif sig.empty?
                     "children: nil"
                   else
                     "#{sig}, children: nil"
                   end

        body_stmts = comp.prism_node.body.is_a?(Prism::StatementsNode) ? comp.prism_node.body.body : []
        compiled_lines = [line_mark(comp.prism_node.location.start_line, fixed: true)]

        # `auth` above a component that isn't a page itself (a panel on a public page, a Layout, a component rendered
        # from a Rails view) hides it, as permission does; for a page the request was refused before this
        if comp.auth
          compiled_lines << "return ::Lyn::Runtime::RawHtml.new(\"\") unless ::Lyn::Auth.passes?(#{comp.auth.ability ? JSON.generate(comp.auth.ability) : 'nil'})"
        end
        Array(comp.permissions).each do |perm|
          next unless perm.enforce
          fb = JSON.generate(perm.fallback.to_s)
          compiled_lines << "return ::Lyn::Runtime::RawHtml.new(#{fb}) unless ::Lyn::Permissions.allowed?(#{JSON.generate(perm.key)})"
        end

        if comp.is_interactive
          compiled_lines << "__lyn_island_id = ::Lyn::Runtime::ComponentContext.next_island_id"
          compiled_lines << "__lyn_state = {}"
          compiled_lines << "__lyn_live = {}"
          compiled_lines << "__lyn_props = {}"
          comp.params.each do |p|
            next if p.kind == :rest || p.kind == :keyrest
            # Only props the browser code reads go to the page (LYN_CLIENT_PROPS, filled in by FileCompiler from
            # the JS emitter): a prop used only for SSR (a user record with its password hash) stays on the server
            compiled_lines << "__lyn_props[#{p.name.inspect}] = #{p.name} if " \
                              "LYN_CLIENT_PROPS.fetch(#{comp.name.inspect}, []).include?(#{p.name.inspect}) && " \
                              "::Lyn::Runtime::ComponentContext.json_safe?(#{p.name})"
          end
        end

        body_stmts.each_with_index do |stmt, idx|
          is_last = idx == body_stmts.length - 1
          compiled_lines << line_mark(stmt.location.start_line)
          compiled_lines << emit_component_stmt(stmt, comp, plan, is_return_expr: is_last)
        end

        body_str = compiled_lines.join("\n")
        [
          "  #{line_mark(comp.prism_node.location.start_line, fixed: true)}",
          "  def self.#{comp.name}(#{full_sig})",
          indent(body_str, 4).chomp,
          "  #{line_mark(comp.prism_node.location.end_line, fixed: true)}",
          "  end",
          ""
        ].join("\n")
      end

      def emit_component_stmt(stmt, comp, plan, is_return_expr: false)
        # 1. `data, status, error, loading, run, progress, error_data, code = call(...)`
        if comp.is_interactive && stmt.is_a?(Prism::MultiWriteNode) &&
           stmt.value.is_a?(Prism::CallNode) && stmt.value.receiver.nil? && stmt.value.name == :call
          spec = comp.call_specs.find { |cs| cs.line == stmt.location.start_line }
          if spec
            init_code = spec.options["initial"] ? spec.options["initial"][:code] : "nil"
            lines = []
            lines << "__lyn_call_init = (#{init_code})"
            lines << "#{spec.vars[:data]} = __lyn_call_init" if spec.vars[:data]
            lines << "__lyn_state[#{spec.vars[:data].inspect}] = __lyn_call_init" if spec.vars[:data]
            if spec.vars[:status]
              lines << "#{spec.vars[:status]} = 'idle'"
              lines << "__lyn_state[#{spec.vars[:status].inspect}] = 'idle'"
            end
            if spec.vars[:error]
              lines << "#{spec.vars[:error]} = nil"
              lines << "__lyn_state[#{spec.vars[:error].inspect}] = nil"
            end
            if spec.vars[:loading]
              lines << "#{spec.vars[:loading]} = false"
              lines << "__lyn_state[#{spec.vars[:loading].inspect}] = false"
            end
            if spec.vars[:run]
              lines << "#{spec.vars[:run]} = ::Lyn::Runtime::Handler::NOOP"
            end
            if spec.vars[:progress]
              lines << "#{spec.vars[:progress]} = 0"
              lines << "__lyn_state[#{spec.vars[:progress].inspect}] = 0"
            end
            if spec.vars[:error_data]
              lines << "#{spec.vars[:error_data]} = nil"
              lines << "__lyn_state[#{spec.vars[:error_data].inspect}] = nil"
            end
            if spec.vars[:code]
              lines << "#{spec.vars[:code]} = 0"
              lines << "__lyn_state[#{spec.vars[:code].inspect}] = 0"
            end
            return "#{line_mark(stmt.location.start_line, fixed: true)}\n#{lines.join("\n")}"
          end
        end

        # 2. `x = state(...)`, `x = context(...)`, `x = live(...)`
        if comp.is_interactive && stmt.is_a?(Prism::LocalVariableWriteNode)
          vname = stmt.name.to_s
          val = stmt.value
          if val.is_a?(Prism::CallNode) && val.receiver.nil?
            case val.name
            when :state
              sv = comp.state_vars.find { |s| s.name == vname }
              return "#{line_mark(stmt.location.start_line, fixed: true)}\n" \
                     "#{vname} = (#{sv.init_code})\n__lyn_state[#{vname.inspect}] = #{vname}"
            when :context
              cv = comp.context_vars.find { |c| c.name == vname }
              return "#{line_mark(stmt.location.start_line, fixed: true)}\n" \
                     "#{vname} = ::Lyn::Runtime::ContextStore.read(#{cv.key_code}, #{cv.default_code})\n" \
                     "__lyn_state[#{vname.inspect}] = ::Lyn::Runtime::ContextStore.client_value(#{cv.key_code}, #{vname})"
            when :live
              lv = comp.live_vars.find { |l| l.name == vname }
              if lv.channel_code
                rpc_name, rpc_args = extract_live_rpc(lv.init_code)
                return <<~RUBY.chomp
                  #{line_mark(stmt.location.start_line, fixed: true)}
                  #{vname} = (#{lv.init_code})
                  __lyn_state[#{vname.inspect}] = #{vname}
                  __lyn_live[#{vname.inspect}] = ::Lyn::Runtime::LiveHub.subscription_meta(#{lv.channel_code}, rpc: #{rpc_name.inspect}, args: #{rpc_args})
                RUBY
              else
                rpc_name, rpc_args = extract_live_rpc(lv.init_code)
                return <<~RUBY.chomp
                  #{line_mark(stmt.location.start_line, fixed: true)}
                  #{vname}, __lyn_auto_ch = ::Lyn::Runtime::LiveHub.track_channels { #{lv.init_code} }
                  __lyn_state[#{vname.inspect}] = #{vname}
                  __lyn_live[#{vname.inspect}] = ::Lyn::Runtime::LiveHub.subscription_meta(__lyn_auto_ch, rpc: #{rpc_name.inspect}, args: #{rpc_args})
                RUBY
              end
            end
          end
        end

        # 3. `return <jsx>` or implicit final `<jsx>`
        if stmt.is_a?(Prism::ReturnNode)
          arg = stmt.arguments&.arguments&.first
          if arg
            rendered = compile_ruby_expr_with_jsx(arg, comp, plan, is_root: true)
            return wrap_island_return(rendered, comp, plan, stmt.location.start_line)
          end
          return "return ::Lyn::Runtime::RawHtml.new('')"
        end

        if is_return_expr
          rendered = compile_ruby_expr_with_jsx(stmt, comp, plan, is_root: true)
          return wrap_island_return(rendered, comp, plan, stmt.location.start_line)
        end

        replace_jsx_in_ruby(slice_node(stmt), plan, is_root: false)
      end

      def wrap_island_return(rendered_expr, comp, plan, line)
        if comp.is_interactive
          <<~RUBY.chomp
            __lyn_html = (#{rendered_expr})
            #{line_mark(line, fixed: true)}
            ::Lyn::Runtime::ComponentContext.record_island(
              id: __lyn_island_id,
              component: #{comp.name.inspect},
              file: #{@analysis.file.inspect},
              state: __lyn_state,
              props: __lyn_props,
              live: __lyn_live
            )
            return ::Lyn::Runtime::ComponentContext.wrap_island(
              __lyn_html,
              id: __lyn_island_id,
              component: #{comp.name.inspect},
              state: __lyn_state,
              props: __lyn_props,
              live: __lyn_live,
              has_root_tag: #{plan.has_root_tag}
            )
          RUBY
        else
          "return ::Lyn::Runtime::RawHtml.wrap(#{rendered_expr})"
        end
      end

      def compile_ruby_expr_with_jsx(node, comp, plan, is_root: false)
        # Unwrap parentheses `return (<div />)`
        inner = node
        while inner.is_a?(Prism::ParenthesesNode) && inner.body.is_a?(Prism::StatementsNode) && inner.body.body.length == 1
          inner = inner.body.body.first
        end

        if inner.is_a?(Prism::CallNode) && inner.receiver.nil? && inner.name == :__lyn_jsx__
          id = inner.arguments.arguments.first.value
          return emit_jsx_ruby(@jsx_nodes[id], plan, is_root: is_root)
        end

        replace_jsx_in_ruby(slice_node(node), plan, is_root: is_root)
      end

      # The placeholder spans the JSX's lines ("(__lyn_jsx__(3)\n\n)"); the compiled JSX is padded back to its end
      # line so the code after it stays on its own line
      def replace_jsx_in_ruby(code, plan, is_root: false)
        code.gsub(/\(__lyn_jsx__\((\d+)\)(\s*)\)/) do
          id = Regexp.last_match(1).to_i
          newlines = Regexp.last_match(2).count("\n")
          jnode = @jsx_nodes[id]
          start = jnode.respond_to?(:line) && jnode.line ? jnode.line : nil
          head = start ? pad(start) : ""
          tail = start ? pad(start + newlines) : "\n" * newlines
          "(#{head}#{emit_jsx_ruby(jnode, plan, is_root: is_root)}#{tail})"
        end
      end

      def emit_jsx_ruby(jnode, plan, is_root: false)
        case jnode
        when TextNode
          "::Lyn::Runtime::RawHtml.new(#{JSON.generate(escape_static_text(jnode.text))})"
        when ExprNode
          emit_jsx_expr_ruby(jnode, plan)
        when FragmentNode
          parts = jnode.children.map { |c| emit_jsx_ruby(c, plan, is_root: false) }
          "::Lyn::Runtime::RawHtml.join([#{parts.join(', ')}])"
        when ComponentNode
          emit_component_tag_ruby(jnode, plan)
        when ElementNode
          emit_element_ruby(jnode, plan, is_root: is_root)
        else
          "::Lyn::Runtime::RawHtml.new('')"
        end
      end

      def emit_element_ruby(el, plan, is_root: false)
        perm_attr = el.attrs.find { |a| a.name == "permission" }
        if perm_attr && !is_root && plan && perm_attr.kind == :expr && expr_reactive?(perm_attr.value)
          slot = next_block_id
          j_id = @jsx_nodes.length
          @jsx_nodes << el
          plan.blocks << { slot: slot, code: "__lyn_jsx__(#{j_id})", line: el.line }
          plan.component.uses_blocks = true
          ssr_el = emit_element_ruby(el, nil, is_root: false)
          return "::Lyn::Runtime::RawHtml.new(\"<!--pe:b:#{slot}-->\" + (#{ssr_el}).to_s + \"<!--/pe:b:#{slot}-->\")"
        end

        tag = el.tag
        is_void = VOID_TAGS.include?(tag.downcase)
        el_id = nil
        attr_parts = []
        raw_html_expr = nil

        if is_root && plan
          plan.has_root_tag = true
          attr_parts << %(" data-pe-id=\\"" + __lyn_island_id + "\\" data-pe-comp=\\"" + #{plan.component.name.inspect} + "\\"")
        end

        el.attrs.each do |attr|
          # Permission guard attribute is stripped so it NEVER leaks into DOM HTML
          next if attr.name == "permission"

          # Event handlers (`onClick`, `onInput`, `onSubmit`, `onMount`, `onDragStart`, `onDrop`, etc.)
          if attr.name =~ /\Aon([A-Z].*)\z/
            next unless plan
            el_id ||= next_el_id
            ev_name = normalize_event_name(Regexp.last_match(1))
            plan.events << { el: el_id, event: ev_name, code: attr.value, line: attr.line, base: attr.code_line || attr.line }
            next
          end

          # Trusted HTML: `html={expr}`
          if attr.name == "html"
            if plan && expr_reactive?(attr.value)
              el_id ||= next_el_id
              plan.attrs << { el: el_id, attr: "html", code: attr.value, line: attr.line, base: attr.code_line || attr.line }
            end
            raw_html_expr = attr.kind == :string ? JSON.generate(attr.value) : "(#{pad(attr.code_line || attr.line)}#{replace_jsx_in_ruby(attr.value, nil)})"
            next
          end

          # Skip JSX-only `key={...}` in HTML output
          next if attr.name == "key"

          html_name = attr.name == "className" ? "class" : (attr.name == "htmlFor" ? "for" : attr.name)

          # onclick={expr} / srcdoc={expr} would make data into script or a document: never bound, here or in the
          # browser (event handlers are onClick={-> { ... }})
          next if attr.kind == :expr && ::Lyn::Runtime::RawHtml.script_attr?(html_name)

          case attr.kind
          when :bool
            attr_parts << JSON.generate(" #{html_name}")
          when :string
            attr_parts << JSON.generate(" #{html_name}=\"#{escape_attr(attr.value)}\"")
          when :expr
            if plan && expr_reactive?(attr.value)
              el_id ||= next_el_id
              plan.attrs << { el: el_id, attr: attr.name, code: attr.value, line: attr.line, base: attr.code_line || attr.line }
            end
            ruby_val = replace_jsx_in_ruby(attr.value, nil)
            attr_parts << "::Lyn::Runtime::RawHtml.attr(#{html_name.inspect}, (#{pad(attr.code_line || attr.line)}#{ruby_val}))"
          end
        end

        if el_id
          attr_parts << JSON.generate(" data-pe-e=\"#{el_id}\"")
        end
        # html={...} content is marked, so the browser runtime never takes island markers inside it (which came
        # with that HTML, not from Lyn) for real ones
        attr_parts << JSON.generate(" data-pe-html") if raw_html_expr

        open_tag = +"\"<#{tag}\""
        attr_parts.each { |ap| open_tag << " + (#{ap})" }
        open_tag << ' + ">"'

        el_expr = if is_void
                    "::Lyn::Runtime::RawHtml.new(#{open_tag})"
                  elsif raw_html_expr
                    "::Lyn::Runtime::RawHtml.new(#{open_tag} + (#{raw_html_expr}).to_s + \"</#{tag}>\")"
                  else
                    child_exprs = el.children.map { |c| emit_jsx_ruby(c, plan, is_root: false) }
                    if child_exprs.empty?
                      "::Lyn::Runtime::RawHtml.new(#{open_tag} + \"</#{tag}>\")"
                    else
                      "::Lyn::Runtime::RawHtml.new(#{open_tag} + ::Lyn::Runtime::RawHtml.join([#{child_exprs.join(', ')}]).to_s + \"</#{tag}>\")"
                    end
                  end

        if perm_attr
          perm_ruby = permission_attr_ruby(perm_attr)
          "(::Lyn::Permissions.allowed?(#{perm_ruby}) ? (#{el_expr}) : ::Lyn::Runtime::RawHtml.new(''))"
        else
          el_expr
        end
      end

      def permission_attr_ruby(attr)
        case attr.kind
        when :string then JSON.generate(attr.value)
        when :expr then "(#{pad(attr.code_line || attr.line)}#{replace_jsx_in_ruby(attr.value, nil)})"
        else '""'
        end
      end

      def emit_jsx_expr_ruby(expr_node, plan)
        code = expr_node.code
        has_jsx = code.include?("__lyn_jsx__(")
        reactive = plan && expr_reactive?(code)

        if reactive && has_jsx
          # Dynamic block: conditional or list returning JSX!
          slot = next_block_id
          plan.blocks << { slot: slot, code: code, line: expr_node.line, base: expr_node.code_line || expr_node.line }
          plan.component.uses_blocks = true
          ssr_expr = replace_jsx_in_ruby(code, nil)
          "::Lyn::Runtime::RawHtml.new(\"<!--pe:b:#{slot}-->\" + ::Lyn::Runtime::RawHtml.render_value(#{pad(expr_node.code_line || expr_node.line)}#{ssr_expr}) + \"<!--/pe:b:#{slot}-->\")"
        elsif reactive
          # Reactive text slot! The closing marker keeps the slot its own text node: static text after it would
          # otherwise merge into it in the browser's DOM and be overwritten by the first update.
          slot = next_text_id
          plan.texts << { slot: slot, code: code, line: expr_node.line, base: expr_node.code_line || expr_node.line }
          ssr_expr = replace_jsx_in_ruby(code, nil)
          "::Lyn::Runtime::RawHtml.new(\"<!--pe:t:#{slot}-->\" + ::Lyn::Runtime::RawHtml.render_value(#{pad(expr_node.code_line || expr_node.line)}#{ssr_expr}) + \"<!--/pe:t:#{slot}-->\")"
        else
          ssr_expr = replace_jsx_in_ruby(code, nil)
          "::Lyn::Runtime::RawHtml.new(::Lyn::Runtime::RawHtml.render_value(#{pad(expr_node.code_line || expr_node.line)}#{ssr_expr}))"
        end
      end

      def emit_component_tag_ruby(comp_node, plan)
        # If inside an interactive parent and any prop reads reactive state, emit as a reactive block!
        reactive_props = plan && comp_node.attrs.any? { |a| a.kind == :expr && expr_reactive?(a.value) }
        perm_attr = comp_node.attrs.find { |a| a.name == "permission" }
        call_ruby = build_component_call_ruby(comp_node)
        if perm_attr
          perm_ruby = permission_attr_ruby(perm_attr)
          call_ruby = "(::Lyn::Permissions.allowed?(#{perm_ruby}) ? (#{call_ruby}) : ::Lyn::Runtime::RawHtml.new(''))"
        end

        if reactive_props
          slot = next_block_id
          # Synthesize a JSX node lookup so JsEmitter renders it via __pe.comp(...)
          j_id = @jsx_nodes.length
          @jsx_nodes << comp_node
          plan.blocks << { slot: slot, code: "__lyn_jsx__(#{j_id})", line: comp_node.line }
          plan.component.uses_blocks = true
          "::Lyn::Runtime::RawHtml.new(\"<!--pe:b:#{slot}-->\" + (#{call_ruby}).to_s + \"<!--/pe:b:#{slot}-->\")"
        else
          call_ruby
        end
      end

      def build_component_call_ruby(comp_node)
        kw_parts = []
        comp_node.attrs.each do |a|
          next if a.name == "key" || a.name == "permission"
          val_ruby = case a.kind
                     when :string then JSON.generate(a.value)
                     when :bool then "true"
                     when :expr then "(#{pad(a.code_line || a.line)}#{replace_jsx_in_ruby(a.value, nil)})"
                     end
          kw_parts << "#{a.name}: #{val_ruby}"
        end
        unless comp_node.children.empty?
          kids = comp_node.children.map { |c| emit_jsx_ruby(c, nil, is_root: false) }
          kw_parts << "children: ::Lyn::Runtime::RawHtml.join([#{kids.join(', ')}])"
        end
        "::Lyn::Runtime::ComponentContext.call_component(#{comp_node.name.inspect}, self, { #{kw_parts.join(', ')} })"
      end

      def build_reactive_set(comp)
        set = {}
        comp.state_vars.each { |s| set[s.name] = true }
        comp.context_vars.each { |c| set[c.name] = true }
        comp.live_vars.each { |l| set[l.name] = true }
        comp.call_specs.each { |cs| cs.vars.each_value { |v| set[v] = true if v } }
        comp.derived_vars.each { |d| set[d.name] = true }
        set
      end

      def expr_reactive?(code)
        return false if @reactive_names.empty? && !code.include?("Page.path") && !code.include?("__lyn_jsx__(")
        return true if code.include?("Page.path")

        res = Prism.parse(code)
        found = false
        walk_prism(res.value) do |n|
          if n.is_a?(Prism::CallNode) && n.receiver.nil? && n.name == :__lyn_jsx__
            arg = n.arguments&.arguments&.first
            if arg.is_a?(Prism::IntegerNode) && jsx_reactive_or_interactive?(@jsx_nodes[arg.value])
              found = true
            end
          elsif n.is_a?(Prism::LocalVariableReadNode) && @reactive_names[n.name.to_s]
            found = true
          elsif n.is_a?(Prism::CallNode) && n.receiver.nil? && n.arguments.nil? && @reactive_names[n.name.to_s]
            found = true
          end
        end
        found
      end

      def jsx_reactive_or_interactive?(jnode)
        case jnode
        when ElementNode, ComponentNode
          return true if jnode.attrs.any? { |a| a.name =~ /\Aon[A-Z]/ || (a.kind == :expr && expr_reactive?(a.value)) }
          jnode.children.any? { |c| jsx_reactive_or_interactive?(c) }
        when FragmentNode
          jnode.children.any? { |c| jsx_reactive_or_interactive?(c) }
        when ExprNode
          expr_reactive?(jnode.code)
        else
          false
        end
      end

      def extract_live_rpc(init_code)
        res = Prism.parse(init_code)
        stmt = res.value.statements&.body&.first
        if stmt.is_a?(Prism::CallNode) && stmt.receiver.nil?
          args = stmt.arguments&.arguments || []
          args_code = "[#{args.map { |a| init_code.byteslice(a.location.start_offset, a.location.length) }.join(', ')}]"
          return [stmt.name.to_s, args_code]
        end
        [nil, "[]"]
      end

      def normalize_event_name(raw)
        lower = raw.downcase
        return "dblclick" if lower == "doubleclick"
        lower
      end

      def next_el_id
        id = @el_counter
        @el_counter += 1
        id
      end

      def next_text_id
        id = @text_counter
        @text_counter += 1
        id
      end

      def next_block_id
        id = @block_counter
        @block_counter += 1
        id
      end

      def format_params(params)
        params.map do |p|
          case p.kind
          when :req then p.name
          when :opt then "#{p.name} = #{p.default_code}"
          when :rest then "*#{p.name}"
          when :keyreq then "#{p.name}:"
          when :keyopt then "#{p.name}: #{p.default_code}"
          when :keyrest then "**#{p.name}"
          end
        end.join(", ")
      end

      def escape_static_text(s)
        s.gsub(/&(?!#?[A-Za-z0-9]+;)/, "&amp;").gsub("<", "&lt;").gsub(">", "&gt;")
      end

      def escape_attr(s)
        s.gsub("&", "&amp;").gsub('"', "&quot;").gsub("<", "&lt;").gsub(">", "&gt;")
      end

      def indent(str, spaces)
        pad = " " * spaces
        str.lines.map { |l| l.strip.empty? ? "\n" : "#{pad}#{l}" }.join
      end

      def walk_prism(node, &block)
        return unless node
        yield node
        node.compact_child_nodes.each { |child| walk_prism(child, &block) }
      end
    end
  end
end
