# frozen_string_literal: true

require "prism"
require "json"
require_relative "jsx_ast"
require_relative "flow"
require_relative "../runtime/raw_html"

module Lyn
  module Compiler
    # Compiles a FileAnalysis into fast, standalone Ruby SSR code plus island binding descriptors
    # (which JsEmitter uses to emit matching browser hydration bindings).
    class RubyEmitter
      include JsxAst

      # Shared binding plan for one interactive component so SSR markers & JS selectors match 1:1.
      IslandPlan = Struct.new(
        :component, :events, :texts, :attrs, :blocks, :needs_groups,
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
        out << "# Compiled by lyn-ruby from #{@analysis.file}\n\n"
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
        source, body_line = function_body(node)
        body_code = source ? replace_jsx_in_ruby(source, nil) : "nil"
        [
          "  #{line_mark(node.location.start_line)}",
          "  def self.#{fn.name}(#{sig})",
          "    #{line_mark(body_line)}",
          indent(body_code, 4).chomp,
          "  #{line_mark(node.location.end_line, fixed: true)}",
          "  end",
          ""
        ].join("\n")
      end

      # [source, first line] of a method's body. With a rescue or ensure of its own (def ... rescue ... end) Prism's
      # body node spans the whole def, so its clauses are put in a begin ... end here.
      def function_body(node)
        body = node.body
        return [nil, node.location.start_line] unless body
        return [slice_node(body), body.location.start_line] unless body.is_a?(Prism::BeginNode) && body.begin_keyword_loc.nil?
        first = body.statements || body.rescue_clause || body.ensure_clause
        from = first.location.start_offset
        ["begin; #{@ruby_src.byteslice(from, body.end_keyword_loc.start_offset - from).rstrip}\nend", first.location.start_line]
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
            needs_groups: {}
          )
          @island_plans[comp.name] = plan
          @el_counter = 0
          @text_counter = 0
          @block_counter = 0
        end
        @comp = comp
        @flow = comp.flow
        @plan = plan
        @stmt = nil
        @region_slots = {}.compare_by_identity
        plan_markup
        @edits = body_edits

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
          # (before the component reads anything: a change that comes meanwhile is still told to the page)
          compiled_lines << (comp.live_vars.any? ? "__lyn_live = {}; ::Lyn::Runtime::LiveHub.page_cursor" : "__lyn_live = {}")
          compiled_lines << "__lyn_props = {}"
          comp.params.each do |p|
            next if p.kind == :rest || p.kind == :keyrest
            # Only props the browser code reads go to the page (LYN_CLIENT_PROPS, filled in by FileCompiler from
            # the JS emitter): a prop used only for SSR (a user record with its password hash) stays on the server
            compiled_lines << "__lyn_props[#{p.name.inspect}] = #{p.name} if " \
                              "LYN_CLIENT_PROPS.fetch(#{comp.name.inspect}, []).include?(#{p.name.inspect}) && " \
                              "::Lyn::Runtime::ComponentContext.json_safe?(#{p.name})"
          end
          compiled_lines << "__lyn_if = {}" if decides?
          compiled_lines << "__lyn_on = {}" if @groups_on.any?
          compiled_lines << "__lyn_title = ::Lyn::Page.title" if @flow.found[:title]
        end

        body_stmts.each do |stmt|
          first = decide_before(stmt, "\n")
          compiled_lines << "#{line_mark(stmt.location.start_line, fixed: true)}\n#{first}" if first
          compiled_lines << line_mark(stmt.location.start_line)
          compiled_lines << emit_component_stmt(stmt, comp)
        end
        if (fall = @flow.falls_through)
          compiled_lines << line_mark(comp.prism_node.location.end_line, fixed: true)
          compiled_lines << "return #{finish_open(fall)}nil#{finish_close(fall)}"
        end

        body_str = compiled_lines.join("\n")
        [
          "  #{line_mark(comp.prism_node.location.start_line)}",
          "  def self.#{comp.name}(#{full_sig})",
          indent(body_str, 4).chomp,
          "  #{line_mark(comp.prism_node.location.end_line, fixed: true)}",
          "  end",
          ""
        ].join("\n")
      end

      def emit_component_stmt(stmt, comp)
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

        # 3. Any other statement: its returns render the island, and its conditions keep what the server decided
        body_code(stmt)
      end

      # --- The component's body (see Flow) -----------------------------------------------------------------------------

      # Text to put into a statement: before and after a piece of it ([from, to]), or in its place. Of two on the same
      # piece, the one with the lower level is outside.
      Edit = Struct.new(:from, :to, :level, :before, :after, :instead, keyword_init: true)

      def decides?
        !@flow.used_atoms.empty? || @flow.returns.any?(&:flag)
      end

      # Which statement each piece of markup is in, and where it is rendered again: in the browser (:browser), or as
      # the server wrote it, with markers for what changes (:server; :root, when it is the component's own element)
      def plan_markup
        @markup_places = {}
        @groups_on = {}.compare_by_identity
        returns = @flow.returns.select(&:stmt).to_h { |r| [r.stmt.node.object_id, r] }
        @flow.stmts.values.sort_by { |s| -s.node.location.length }.each do |stmt|
          ret = returns[stmt.node.object_id]
          ids = jsx_ids(stmt.node)
          next if ids.empty?
          if ret
            place = ret.region ? :browser : :root
          elsif @flow.found[:markup][stmt.node]
            place = :browser
          else
            place = :server
            if stmt.always
              stmt.group = "base"
            else
              # (in a branch: its data is sent when the branch ran)
              stmt.group = "w#{stmt.node.location.start_offset}"
              @groups_on[stmt.node] = stmt.group if @plan
            end
          end
          ids.each { |id| @markup_places[id] = [stmt, place] }
        end
      end

      def jsx_ids(node)
        ids = []
        walk_prism(node) { |n| ids << n.arguments.arguments.first.value if @flow.jsx_call?(n) }
        ids
      end

      def body_edits
        edits = []
        @flow.returns.each do |r|
          next if r.stmt.node.nil?
          loc = (r.node || r.ret).location
          edits << if r.node.nil?
                     Edit.new(from: loc.start_offset, to: loc.end_offset, level: 1, instead: "return #{finish_open(r)}nil#{finish_close(r)}")
                   else
                     list = r.node.is_a?(Prism::ArgumentsNode)
                     Edit.new(from: loc.start_offset, to: loc.end_offset, level: 1,
                              before: "#{'return ' unless r.ret}#{finish_open(r)}#{'[' if list}", after: "#{']' if list}#{finish_close(r)}")
                   end
        end
        return edits unless @plan
        edits.concat(atom_edits(nil))
        top = @comp.prism_node.body.is_a?(Prism::StatementsNode) ? @comp.prism_node.body.body : []
        snapshots = @flow.snapshots
        decided_after = @flow.atoms_after
        points = {}.compare_by_identity
        @flow.used_atoms.each { |a| a.points.each { |pt| points[pt] = true } }
        [*points.keys, *snapshots.keys, *decided_after.keys, *@groups_on.keys].uniq(&:object_id).each do |node|
          first = decide_before(node, "; ") unless top.any? { |t| t.equal?(node) }
          later = (snapshots[node] || []).map do |key, name|
            "__lyn_props[#{key.inspect}] = #{name} if ::Lyn::Runtime::ComponentContext.json_safe?(#{name})"
          end
          (decided_after[node] || []).each { |a| later << "begin; __lyn_if[#{a.id}] = #{atom_value(a)}; rescue ::StandardError; end" }
          later << "__lyn_on[#{@groups_on[node].inspect}] = true" if @groups_on[node]
          next if first.nil? && later.empty?
          edits << Edit.new(from: node.location.start_offset, to: node.location.end_offset, level: 0,
                            before: "(#{"#{first}; " if first}", after: "#{later.map { |l| "; #{l}" }.join})")
        end
        edits
      end

      # The conditions the server decides in the body, or in the code of a markup node (owner): evaluated once, and kept
      # for the browser in __lyn_if
      def atom_edits(owner)
        @flow.used_atoms.select { |a| a.inplace && a.owner.equal?(owner) }.flat_map do |a|
          loc = a.node.location
          if a.kind == :if
            next [Edit.new(from: loc.start_offset, to: loc.end_offset, level: 2,
                           before: "(__lyn_if.key?(#{a.id}) ? __lyn_if[#{a.id}] : (__lyn_if[#{a.id}] = (", after: ") ? true : false))")]
          end
          at = a.node.predicate.location
          chosen = "(__lyn_if.key?(#{a.id}) ? __lyn_if[#{a.id}] : (__lyn_if[#{a.id}] = #{atom_value(a)}))"
          [Edit.new(from: at.start_offset, to: at.end_offset, level: 2, instead: chosen)] +
            a.node.conditions.each_with_index.map do |w, i|
              from = w.conditions.first.location.start_offset
              to = w.conditions.last.location.end_offset
              lines = source_of(a.owner).byteslice(from, to - from).count("\n")
              Edit.new(from: from, to: to, level: 2, instead: "#{i}#{"\n" * lines}")
            end
        end
      end

      def source_of(owner)
        case owner
        when nil then @ruby_src
        when ExprNode then owner.code
        else owner.value
        end
      end

      # A condition's code: true or false, or for a case the number of its `when`
      def atom_value(atom)
        src = source_of(atom.owner)
        slice = ->(n) { src.byteslice(n.location.start_offset, n.location.length) }
        unless atom.kind == :case
          code = atom.name || slice.call(atom.node)
          code = atom.pred.ruby(code) if atom.pred
          return "((#{code}) ? true : false)"
        end
        whens = atom.node.conditions.each_with_index.map { |w, i| "when #{w.conditions.map(&slice).join(', ')} then #{i}" }
        "(case (#{slice.call(atom.node.predicate)}) #{whens.join(' ')} else #{whens.length} end)"
      end

      # Decides the conditions the browser may need though the server doesn't get to them (see Flow#atoms_before). One
      # that fails there would have failed only on the way the server doesn't take: it counts as false.
      def decide_before(node, separator)
        return nil unless @plan
        lines = @flow.atoms_before(node).filter_map do |a|
          reach = reach_code(a.reach)
          next if reach == "false"
          "begin; __lyn_if[#{a.id}] = #{atom_value(a)} if !__lyn_if.key?(#{a.id})#{" && #{reach}" unless reach == 'true'}; rescue ::StandardError; end"
        end
        lines.empty? ? nil : lines.join(separator)
      end

      def reach_code(reach)
        return reach.to_s unless reach.is_a?(Array)
        return "(#{reach.drop(1).map { |r| reach_code(r) }.join(reach[0] == :and ? ' && ' : ' || ')})" unless reach[0] == :is
        id = reach[1].atom.id
        index = reach[1].index
        wanted = index.nil? ? "__lyn_if[#{id}] == #{reach[2]}" : "__lyn_if[#{id}] #{reach[2] ? '==' : '!='} #{index}"
        reach[2] ? "(#{wanted})" : "(__lyn_if.key?(#{id}) && #{wanted})"
      end

      # Code around what a return gives back: it becomes the component's HTML, with the island's data
      def finish_open(_ret)
        @plan ? "::Lyn::Runtime::ComponentContext.finish_island((" : "::Lyn::Runtime::RawHtml.wrap(("
      end

      def finish_close(ret)
        return "))" unless @plan
        args = [
          "id: __lyn_island_id", "component: #{@comp.name.inspect}", "file: #{@analysis.file.inspect}",
          "state: __lyn_state", "props: __lyn_props", "live: __lyn_live"
        ]
        args << "slot: #{region_slot(ret.region)}" if ret.region
        args << "group: #{(ret.region ? "b#{ret.region.index}" : ret.stmt.group).inspect}"
        args << "ifs: #{ret.flag ? "__lyn_if.merge(#{ret.flag.inspect} => true)" : '__lyn_if'}" if decides?
        args << "on: __lyn_on" if @groups_on.any?
        args << "title: __lyn_title" if @flow.found[:title]
        args << "keep: true" unless @flow.page_values.empty?
        args << "plain: #{@flow.found[:plain].inspect}" unless @flow.found[:plain].empty?
        "), #{args.join(', ')}, needs: LYN_CLIENT_NEEDS[#{@comp.name.inspect}])"
      end

      # The block of what state decides the component returns: the browser renders it
      def region_slot(region)
        @region_slots[region] ||= begin
          slot = next_block_id
          @plan.blocks << { slot: slot, region: region, line: region.line, group: "b#{region.index}" }
          @comp.uses_blocks = true
          slot
        end
      end

      # A statement's code with its edits, and its markup rendered
      def body_code(node)
        from = node.location.start_offset
        to = max_end_offset(node)
        replace_jsx_in_ruby(apply_edits(@ruby_src, from, to, @edits), :body)
      end

      def apply_edits(src, from, to, edits)
        mine = edits.select { |e| e.from >= from && e.to <= to }
        whole = mine.select(&:instead)
        mine = mine.reject { |e| whole.any? { |w| !w.equal?(e) && e.level >= w.level && e.from >= w.from && e.to <= w.to && !(e.instead && e.from == w.from && e.to == w.to) } }
        out = +""
        at = from
        # At one offset: what ends there, inside first, then what starts there, outside first
        points = mine.flat_map { |e| e.instead ? [[e.from, 1, e]] : [[e.from, 1, e], [e.to, 0, e]] }
        points.sort_by! { |pos, side, e| [pos, side, side == 1 ? [e.level, -(e.to - e.from)] : [-e.level, e.to - e.from]] }
        points.each do |pos, side, e|
          next if pos < at # (inside a replaced piece)
          out << src.byteslice(at, pos - at)
          at = pos
          out << (e.instead || (side == 1 ? e.before : e.after)).to_s.b.force_encoding(src.encoding)
          at = e.to if e.instead
        end
        out << src.byteslice(at, to - at)
      end

      # The code of a markup node (an expression, an attribute), with the conditions in it the server decides
      def markup_code(owner)
        code = source_of(owner)
        return code unless @plan
        edits = atom_edits(owner)
        edits.empty? ? code : apply_edits(code, 0, code.bytesize, edits)
      end

      # The Ruby of a markup node, for the middle of a line: a comment at its end (`{total # of all rows` and the } on the
      # next line) gets the end of its line, or it would take the generated code after it; one alone is nil
      def markup_ruby(owner)
        ruby = replace_jsx_in_ruby(markup_code(owner), nil)
        source = source_of(owner)
        return ruby unless source.include?("#")
        parsed = Prism.parse(source)
        return ruby unless parsed.comments.any? { |c| c.location.end_offset >= source.rstrip.bytesize }
        "#{'nil ' if parsed.value.statements.body.empty?}#{ruby}\n"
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
          html = plan == :body ? emit_body_markup(jnode, id) : emit_jsx_ruby(jnode, plan, is_root: is_root)
          "(#{head}#{html}#{tail})"
        end
      end

      def emit_body_markup(jnode, id)
        @stmt, place = @markup_places[id]
        emit_jsx_ruby(jnode, place == :browser || place.nil? ? nil : @plan, is_root: place == :root)
      ensure
        @stmt = nil
      end

      # What every binding of the plan says about where its code is
      def binding_at(owner)
        { stmt: @stmt, group: @stmt&.group || "base", owner: owner, gates: (@gates || []).dup }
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
        if plan && perm_attr&.kind == :string && !Array(@gates).include?(perm_attr.value)
          # What the element's bindings need is only sent to who may see it
          saved = @gates
          @gates = [*saved, perm_attr.value]
          begin
            return emit_element_ruby(el, plan, is_root: is_root)
          ensure
            @gates = saved
          end
        end
        if perm_attr && !is_root && plan && perm_attr.kind == :expr && expr_reactive?(perm_attr.value)
          slot = next_block_id
          j_id = @jsx_nodes.length
          @jsx_nodes << el
          plan.blocks << { slot: slot, code: "__lyn_jsx__(#{j_id})", line: el.line, **binding_at(false) }
          plan.component.uses_blocks = true
          ssr_el = emit_element_ruby(el, nil, is_root: false)
          return "::Lyn::Runtime::RawHtml.new(\"<!--pe:b:#{slot}-->\" + (#{ssr_el}).to_s + \"<!--/pe:b:#{slot}-->\")"
        end

        tag = el.tag
        is_void = VOID_TAGS.include?(tag.downcase)
        el_id = nil
        attr_parts = []
        raw_html_expr = nil
        value_ruby = nil # of <textarea value> and <select value>, whose content it is

        if is_root && plan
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
            plan.events << { el: el_id, event: ev_name, code: attr.value, line: attr.line, base: attr.code_line || attr.line, **binding_at(attr) }
            next
          end

          # Trusted HTML: `html={expr}`
          if attr.name == "html"
            if plan && expr_reactive?(attr.value)
              el_id ||= next_el_id
              plan.attrs << { el: el_id, attr: "html", code: attr.value, line: attr.line, base: attr.code_line || attr.line, **binding_at(attr) }
            end
            raw_html_expr = attr.kind == :string ? JSON.generate(attr.value) : "(#{pad(attr.code_line || attr.line)}#{markup_ruby(attr)})"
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
            if html_name == "value" && %w[textarea select].include?(tag.downcase)
              value_ruby = JSON.generate(attr.value)
              next
            end
            attr_parts << JSON.generate(" #{html_name}=\"#{escape_attr(attr.value)}\"")
          when :expr
            if plan && expr_reactive?(attr.value)
              el_id ||= next_el_id
              plan.attrs << { el: el_id, attr: attr.name, code: attr.value, line: attr.line, base: attr.code_line || attr.line, **binding_at(attr) }
            end
            ruby_val = markup_ruby(attr)
            if html_name == "value" && %w[textarea select].include?(tag.downcase)
              value_ruby = "(#{pad(attr.code_line || attr.line)}#{ruby_val})"
              next
            end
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
                  elsif value_ruby && tag.casecmp?("textarea")
                    "::Lyn::Runtime::RawHtml.new(#{open_tag} + ::Lyn::Runtime::RawHtml.textarea_text(#{value_ruby}) + \"</#{tag}>\")"
                  else
                    child_exprs = el.children.map { |c| emit_jsx_ruby(c, plan, is_root: false) }
                    if value_ruby
                      # (the value first: it is written before the options)
                      "::Lyn::Runtime::RawHtml.new(#{open_tag} + ::Lyn::Runtime::RawHtml.select_options(#{value_ruby}, " \
                        "::Lyn::Runtime::RawHtml.join([#{child_exprs.join(', ')}]).to_s) + \"</#{tag}>\")"
                    elsif child_exprs.empty?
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
        when :expr then "(#{pad(attr.code_line || attr.line)}#{markup_ruby(attr)})"
        else '""'
        end
      end

      def emit_jsx_expr_ruby(expr_node, plan)
        code = expr_node.code
        has_jsx = plan && (code.include?("__lyn_jsx__(") || @flow.node_markup?(Prism.parse(code).value, @stmt&.env || {}))
        reactive = plan && expr_reactive?(code)

        if reactive && has_jsx
          # Dynamic block: conditional or list returning JSX!
          slot = next_block_id
          plan.blocks << { slot: slot, code: code, line: expr_node.line, base: expr_node.code_line || expr_node.line, **binding_at(expr_node) }
          plan.component.uses_blocks = true
          ssr_expr = markup_ruby(expr_node)
          "::Lyn::Runtime::RawHtml.new(\"<!--pe:b:#{slot}-->\" + ::Lyn::Runtime::RawHtml.render_value(#{pad(expr_node.code_line || expr_node.line)}#{ssr_expr}) + \"<!--/pe:b:#{slot}-->\")"
        elsif reactive
          # Reactive text slot! The closing marker keeps the slot its own text node: static text after it would
          # otherwise merge into it in the browser's DOM and be overwritten by the first update.
          slot = next_text_id
          plan.texts << { slot: slot, code: code, line: expr_node.line, base: expr_node.code_line || expr_node.line, **binding_at(expr_node) }
          ssr_expr = markup_ruby(expr_node)
          "::Lyn::Runtime::RawHtml.new(\"<!--pe:t:#{slot}-->\" + ::Lyn::Runtime::RawHtml.render_value(#{pad(expr_node.code_line || expr_node.line)}#{ssr_expr}) + \"<!--/pe:t:#{slot}-->\")"
        else
          ssr_expr = markup_ruby(expr_node)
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
          plan.blocks << { slot: slot, code: "__lyn_jsx__(#{j_id})", line: comp_node.line, **binding_at(false) }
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
                     when :expr then "(#{pad(a.code_line || a.line)}#{markup_ruby(a)})"
                     end
          kw_parts << "#{a.name}: #{val_ruby}"
        end
        unless comp_node.children.empty?
          kids = comp_node.children.map { |c| emit_jsx_ruby(c, nil, is_root: false) }
          kw_parts << "children: ::Lyn::Runtime::RawHtml.join([#{kids.join(', ')}])"
        end
        "::Lyn::Runtime::ComponentContext.call_component(#{comp_node.name.inspect}, self, { #{kw_parts.join(', ')} })"
      end

      def expr_reactive?(code)
        env = @stmt&.env || {}
        return true if code.include?("Page.path")

        res = Prism.parse(code)
        found = false
        walk_prism(res.value) do |n|
          if n.is_a?(Prism::CallNode) && n.receiver.nil? && n.name == :__lyn_jsx__
            arg = n.arguments&.arguments&.first
            if arg.is_a?(Prism::IntegerNode) && jsx_reactive_or_interactive?(@jsx_nodes[arg.value])
              found = true
            end
          elsif n.is_a?(Prism::LocalVariableReadNode) && @flow&.state_name?(n.name.to_s, env)
            found = true
          elsif n.is_a?(Prism::CallNode) && n.receiver.nil? && n.arguments.nil? && @flow&.state_name?(n.name.to_s, env)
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
        # (a bare word may be a prop or a variable of the component: a value, nothing to ask the server for again)
        variable = stmt.is_a?(Prism::CallNode) && stmt.variable_call? && @comp.prism_node.locals.include?(stmt.name)
        if stmt.is_a?(Prism::CallNode) && stmt.receiver.nil? && !variable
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
          when :opt then "#{pad(p.line)}#{p.name} = #{p.default_code}"
          when :rest then "*#{p.name}"
          when :keyreq then "#{p.name}:"
          when :keyopt then "#{pad(p.line)}#{p.name}: #{p.default_code}"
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
