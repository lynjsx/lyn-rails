# frozen_string_literal: true

require "prism"
require_relative "../errors"

module Lyn
  module Compiler
    # Follows the statements of a component's body, so that what they compute can be computed again in the browser.
    #
    # An if/else chain (if, elsif, unless, postfix if, case/when, `cond and return x`) is folded into a tree of
    # conditions. A local assigned in its branches becomes a Value with that tree; what the component returns becomes
    # a tree of its returns (#root); so does each Page.title / Page.head / Page.redirect (#page_values).
    #
    # A condition that reads no state is decided by the server, and the browser only gets its result (an Atom). Data
    # that only the ruled-out side needs is left out of the page (see RbToJs::Needs). `admin && open` is taken apart,
    # so the part that reads no state is decided by the server there too.
    #
    # What can't be followed is kept as Unknown: a compile error when browser code reads it.
    class Flow
      # A local (or a Page.* effect) at one point of the body. dep: it depends on state, so the browser computes it.
      # folded: it comes out of an if. param: a prop (or one assigned again, whose new value the server sends).
      # after: the statement that gave it this value (nil: not a statement of its own).
      Value = Struct.new(:name, :tree, :dep, :folded, :param, :after, keyword_init: true)

      # What a Value is: code, a prop as given, `x op= code`, a choice between two Values (nil: not set), or nothing
      # that can be followed
      Leaf = Struct.new(:node, :stmt)
      Given = Struct.new(:name)
      Op = Struct.new(:kind, :before, :node, :stmt)
      Cond = Struct.new(:test, :yes, :no, :stmt)
      Unknown = Struct.new(:message, :node)
      # Leave the page's title (or head) as the server made it: decided by the server, and not by state
      NONE = Object.new.freeze

      # A statement (or a condition) with what holds where it stands. env: the locals, by name. reach: which of the
      # server's decisions lead here. hoists: the statements where the server may take another way (or return), and
      # so decides the conditions after them as well. always: it runs on every render.
      Stmt = Struct.new(:node, :env, :reach, :hoists, :always, :group, keyword_init: true)

      # One way out of the component. node: the returned expression (nil: nothing). ret: the ReturnNode, nil for an
      # implicit last expression. region: the part of the page the browser renders, when state decides what is returned.
      Return = Struct.new(:node, :ret, :stmt, :index, :region, :flag, keyword_init: true)
      Branch = Struct.new(:test, :yes, :no, :stmt) # of #root: yes and no are Branch, Return or :fall
      Region = Struct.new(:tree, :line, :index)

      # Conditions
      All = Struct.new(:ops)
      Any = Struct.new(:ops)
      Not = Struct.new(:op)
      Js = Struct.new(:node, :subject)      # read by the browser; with a subject, node is a WhenNode of its case
      Decided = Struct.new(:atom, :index)   # by the server; index: which `when` of a case
      In = Struct.new(:op, :stmt)           # op, a condition kept in a local, as it stands at stmt
      Flag = Struct.new(:name)              # set by the server when it left through a return that isn't in #root

      # A condition the server decides. owner: the markup node whose code it is in (nil: the body itself).
      # inplace: the condition in the body is replaced by its decided value.
      Atom = Struct.new(:node, :owner, :stmt, :reach, :points, :kind, :inplace, :seq, :id, keyword_init: true)

      Ctx = Struct.new(:guard, :late, :late_points, :reach, :points, :tail, :nested, :returned, keyword_init: true) do
        def with(**changes)
          dup.tap { |c| changes.each { |k, v| c[k] = v } }
        end

        def state?
          guard || late
        end
      end
      Out = Struct.new(:env, :rets, :late, :late_points, :reach)

      MUTATORS = %w[
        << []= push append prepend unshift insert concat pop shift delete delete_at delete_if clear replace update
        store fill keep_if
      ].to_h { |m| [m, true] }.freeze
      DECLARES = %i[state context live call].freeze

      attr_reader :root, :returns, :stmts, :page_values, :states, :last_env, :handlers, :regions
      # What the JavaScript turned out to need of the server's code (see FileCompiler): :markup, the assignments whose
      # markup the browser renders; :title, whether a title may go back to the one before the component's; :plain, the
      # props that code of an if/else reads, so they have to be plain data
      attr_accessor :found

      def initialize(def_node:, params:, jsx_nodes:, file:, functions: [])
        @def_node = def_node
        @params = params
        @jsx_nodes = jsx_nodes
        @file = file
        @functions = functions
        @states = {}
        @state_lines = {}
        @stmts = {}.compare_by_identity
        @returns = []
        @regions = []
        @page_values = []
        @page_keys = {}
        @handlers = []
        @atoms = {}
        @used = {}.compare_by_identity
        @seq = 0
        @next_id = 0
        @last_env = {}
        @late_at = nil
        @found = { markup: {}.compare_by_identity, title: false, plain: [] }
      end

      def run
        body = @def_node.body
        stmts = body.is_a?(Prism::StatementsNode) ? body.body : [body].compact
        env = {}
        @params.each { |p| env[p.name] = Value.new(name: p.name, tree: Given.new(p.name), dep: false, param: true) }
        ctx = Ctx.new(guard: false, late: false, late_points: [], reach: true, points: [], tail: true, nested: false, returned: false)
        out = walk(stmts, env, ctx)
        @root = out.rets
        if out.env
          @fall = add_return(nil, nil, Stmt.new(node: nil, env: out.env, reach: out.reach, hoists: []))
          @root = graft(@root, @fall)
        end
        # A local read after the body ran (by a handler) has the value it got last
        @returns.each { |r| @last_env = r.stmt.env.merge(@last_env) { |_, _, last| last } }
        find_regions(@root)
        find_page_values
        self
      end

      # Whether the component's end can be reached without a return
      def falls_through
        @fall
      end

      # --- What code reads --------------------------------------------------------------------------------------------

      # Whether node reads state, or a local that depends on it (markup in it not counted: it updates on its own)
      def reads_state?(node, env)
        found = false
        each_in_scope(node, lambdas: true) do |n, depth|
          case n
          when Prism::LocalVariableReadNode
            found ||= n.depth >= depth && state_name?(n.name.to_s, env) # (not a block's parameter in node)
          when Prism::CallNode
            found ||= page_call?(n) && n.name == :path
          end
        end
        found
      end

      def state_name?(name, env)
        @states.key?(name) || !!env[name]&.dep
      end

      # Whether value can hold markup, which is shown in a block and not in a text node
      def markup?(value, seen = {}.compare_by_identity)
        return false if value.nil? || value.equal?(NONE) || seen[value]
        seen[value] = true
        case (tree = value.tree)
        when Leaf then node_markup?(tree.node, tree.stmt.env, seen)
        when Op then markup?(tree.before, seen) || node_markup?(tree.node, tree.stmt.env, seen)
        when Cond then markup?(tree.yes, seen) || markup?(tree.no, seen)
        else false
        end
      end

      def node_markup?(node, env, seen = {}.compare_by_identity)
        found = false
        walk_all(node) do |n|
          next if found
          if jsx_call?(n)
            found = true
          elsif n.is_a?(Prism::LocalVariableReadNode) || bare_name?(n)
            found = markup?(env[n.name.to_s], seen)
          end
        end
        found
      end

      def handler?(value)
        case (tree = value&.tree)
        when Leaf then lambda_node?(tree.node)
        when Cond
          sides = [tree.yes, tree.no].compact
          !sides.empty? && sides.all? { |v| handler?(v) }
        else false
        end
      end

      def lambda_node?(node)
        node.is_a?(Prism::LambdaNode) || (node.is_a?(Prism::CallNode) && node.receiver.nil? && node.name == :lambda && !node.block.nil?)
      end

      # --- Conditions ------------------------------------------------------------------------------------------------

      # node (a condition) as a tree of All, Any, Not, Js and Decided. blocked: names that are the browser's own there
      # (a block's parameters). block: inside a block, which runs many times, only what stays the same is decided once.
      # early: the server decides it before the statement, as node is only a part of an expression in it.
      def test_of(node, stmt, owner: nil, blocked: {}, block: false, reach: stmt.reach, inplace: true, early: false)
        inner = unwrap(node)
        if decidable?(inner, stmt.env, owner: owner, blocked: blocked, block: block)
          return Decided.new(atom(inner, stmt, owner, reach, inplace: inplace, early: early), nil)
        end
        more = { owner: owner, blocked: blocked, block: block, inplace: inplace, early: early }
        case inner
        when Prism::AndNode, Prism::OrNode
          both = inner.is_a?(Prism::AndNode)
          left = test_of(inner.left, stmt, reach: reach, **more)
          right = test_of(inner.right, stmt, reach: both_of(reach, can_be(left, both)), **more)
          kind = both ? All : Any
          ops = [left, right].flat_map { |t| t.is_a?(kind) ? t.ops : [t] }
          return kind.new(ops)
        when Prism::CallNode
          if inner.name == :! && inner.receiver && inner.arguments.nil?
            return Not.new(test_of(inner.receiver, stmt, reach: reach, **more))
          end
        end
        kept_test(inner, stmt.env, blocked) || Js.new(inner, nil)
      end

      # show = open && admin; if show ... : the condition in the local, when the server decides a part of it
      def kept_test(node, env, blocked)
        return nil unless node.is_a?(Prism::LocalVariableReadNode) || bare_name?(node)
        name = node.name.to_s
        return nil if blocked.key?(name) || !env[name]&.dep
        test = value_test(env[name], 4)
        test if test && partly_decided?(test)
      end

      def value_test(value, depth)
        return nil if depth.zero? || !value.is_a?(Value)
        case (tree = value.tree)
        when Leaf
          return nil if tree.node.nil? || lambda_node?(tree.node) || node_markup?(tree.node, {})
          # (inplace: false: the local keeps the value itself, not true or false)
          In.new(test_of(tree.node, tree.stmt, reach: tree.stmt.reach, inplace: false, early: true), tree.stmt)
        when Cond
          yes = value_test(tree.yes, depth - 1)
          no = value_test(tree.no, depth - 1)
          return nil unless (yes || tree.yes.nil?) && (no || tree.no.nil?)
          chosen = In.new(tree.test, tree.stmt)
          Any.new([(All.new([chosen, yes]) if yes), (All.new([Not.new(chosen), no]) if no)].compact)
        end
      end

      # The conditions of a case/when, one for each `when`: [test, WhenNode]
      def case_tests(node, stmt, owner: nil, blocked: {}, block: false, reach: stmt.reach, inplace: true, early: false)
        more = { owner: owner, blocked: blocked, block: block, inplace: inplace, early: early }
        if node.predicate.nil?
          return node.conditions.map do |w|
            tests = w.conditions.map do |c|
              t = test_of(c, stmt, reach: reach, **more)
              reach = both_of(reach, can_be(t, false))
              t
            end
            [tests.length == 1 ? tests.first : Any.new(tests), w]
          end
        end
        parts = [node.predicate, *node.conditions.flat_map(&:conditions)]
        if parts.all? { |p| decidable?(p, stmt.env, owner: owner, blocked: blocked, block: block) }
          a = atom(node, stmt, owner, reach, kind: :case, inplace: inplace, early: early)
          return node.conditions.each_with_index.map { |w, i| [Decided.new(a, i), w] }
        end
        node.conditions.map { |w| [Js.new(w, node.predicate), w] }
      end

      def decided?(test)
        case test
        when Decided, Flag then true
        when All, Any then test.ops.all? { |t| decided?(t) }
        when Not, In then decided?(test.op)
        else false
        end
      end

      # Whether the server decides any part of it
      def partly_decided?(test)
        case test
        when Decided, Flag then true
        when All, Any then test.ops.any? { |t| partly_decided?(t) }
        when Not, In then partly_decided?(test.op)
        else false
        end
      end

      # Which of the server's decisions let test be `want` (true: always possible; see Stmt#reach)
      def can_be(test, want)
        case test
        when Decided then [:is, test, want]
        when Not then can_be(test.op, !want)
        when In then can_be(test.op, want)
        when All, Any
          parts = test.ops.map { |t| can_be(t, want) }
          parts.reduce { |a, b| test.is_a?(All) == want ? both_of(a, b) : either_of(a, b) }
        else true
        end
      end

      def both_of(a, b)
        return b if a == true
        return a if b == true
        return false if a == false || b == false
        [:and, a, b]
      end

      def either_of(a, b)
        return b if a == false
        return a if b == false
        return true if a == true || b == true
        [:or, a, b]
      end

      # Marks a condition as one the browser gets: from then on it has a number, and the server's code stores it
      def use(atom)
        return atom.id if @used[atom]
        @used[atom] = true
        atom.id ||= (@next_id += 1)
        atoms_in(atom.reach).each { |a| use(a) }
        atom.id
      end

      def used_atoms
        @used.keys.sort_by(&:seq)
      end

      def forget_used!
        @used.clear
        @snapshots_used = {}
      end

      # The name under which the server sends a prop the body assigned again (title ||= "Untitled"), as it is then
      def snapshot(value)
        @snapshots ||= {}.compare_by_identity
        key = @snapshots[value] ||= "#{value.name}$#{@snapshots.length + 1}"
        (@snapshots_used ||= {})[key] = value
        key
      end

      # { statement => [[key, name], ...] }: what to send after each statement
      def snapshots
        (@snapshots_used || {}).each_with_object({}.compare_by_identity) { |(key, v), h| (h[v.after] ||= []) << [key, v.name] }
      end

      # An assignment to one of the component's locals inside an expression
      def assignment_in(node, depth = 0)
        return nil if node.nil? || lambda_node?(node) || node.is_a?(Prism::DefNode)
        return nil if node.is_a?(Prism::StatementsNode) && node.body.length > 1 # (a function of its own in the browser)
        return node if node.class.name.match?(/LocalVariable(Write|OperatorWrite|AndWrite|OrWrite|Target)Node\z/) && node.depth == depth
        inner = node.is_a?(Prism::BlockNode) ? depth + 1 : depth
        node.compact_child_nodes.each do |c|
          found = assignment_in(c, inner)
          return found if found
        end
        nil
      end

      # The conditions to decide before the statement (a node) runs: the browser may need them though the server goes
      # another way, or returns, before it gets to them
      def atoms_before(point)
        out = used_atoms.select { |a| a.points.any? { |p| p.equal?(point) } }
        queue = out.dup
        while (a = queue.shift)
          atoms_in(a.reach).each do |r|
            next if out.any? { |o| o.equal?(r) } || (r.owner.nil? && r.node.location.start_offset < point.location.start_offset)
            out << r
            queue << r
          end
        end
        out.sort_by(&:seq)
      end

      def atoms_in(reach)
        return [] unless reach.is_a?(Array)
        return [reach[1].atom] if reach[0] == :is
        atoms_in(reach[1]) + atoms_in(reach[2])
      end

      def error!(node, message)
        loc = node.location
        raise CompileError.new(message, file: @file, line: loc.start_line, col: loc.start_column + 1)
      end

      # The else of a case or unless, and what follows an if (Prism renamed them: see RbToJs)
      def self.else_of(node)
        node.respond_to?(:else_clause) ? node.else_clause : node.consequent
      end

      def self.next_of(node)
        node.respond_to?(:subsequent) ? node.subsequent : node.consequent
      end

      def unwrap(node)
        while node.is_a?(Prism::ParenthesesNode) && node.body.is_a?(Prism::StatementsNode) && node.body.body.length == 1
          node = node.body.body.first
        end
        node
      end

      def jsx_call?(node)
        node.is_a?(Prism::CallNode) && node.receiver.nil? && node.name == :__lyn_jsx__
      end

      private

      # --- Statements ------------------------------------------------------------------------------------------------

      def walk(stmts, env, ctx)
        rets = :fall
        stmts.each_with_index do |node, i|
          out = statement(node, env, ctx.with(tail: ctx.tail && i == stmts.length - 1), node)
          rets = graft(rets, out.rets)
          ctx = ctx.with(late: out.late, late_points: out.late_points, reach: out.reach, returned: ctx.returned || out.rets != :fall)
          return Out.new(nil, rets, ctx.late, ctx.late_points, ctx.reach) if out.env.nil?
          env = out.env
        end
        Out.new(env, rets, ctx.late, ctx.late_points, ctx.reach)
      end

      def statement(node, env, ctx, anchor)
        case node
        when Prism::ReturnNode
          args = node.arguments&.arguments || []
          returned(args.length > 1 ? node.arguments : args.first, node, env, ctx, anchor)
        when Prism::IfNode
          return last_value(node, env, ctx, anchor) if ctx.tail && node.if_keyword_loc.nil?
          branches(node, node.predicate, env, ctx, anchor, yes: node.statements, no: Flow.next_of(node))
        when Prism::UnlessNode
          branches(node, node.predicate, env, ctx, anchor, yes: node.statements, no: Flow.else_of(node), negate: true)
        when Prism::CaseNode
          case_branches(node, env, ctx, anchor)
        when Prism::AndNode, Prism::OrNode
          return last_value(node, env, ctx, anchor) if ctx.tail && find_returns(node).empty?
          branches(node, node.left, env, ctx.with(tail: false), anchor, yes: node.right, no: nil, negate: node.is_a?(Prism::OrNode))
        when Prism::ParenthesesNode, Prism::BeginNode
          plain = node.is_a?(Prism::ParenthesesNode) || (node.rescue_clause.nil? && node.ensure_clause.nil? && node.else_clause.nil?)
          return other(node, env, ctx, anchor) unless plain
          return last_value(node, env, ctx, anchor) if ctx.tail && node.is_a?(Prism::ParenthesesNode)
          inner = node.is_a?(Prism::BeginNode) ? node.statements : node.body
          walk(inner.is_a?(Prism::StatementsNode) ? inner.body : [inner].compact, env, ctx)
        else
          simple(node, env, ctx, anchor)
        end
      end

      def simple(node, env, ctx, anchor)
        stmt = here(node, env, ctx)
        case node
        when Prism::LocalVariableWriteNode
          return last_value(node, env, ctx, anchor) if ctx.tail && !declares(node.value)
          env = write(node, env, ctx, stmt)
        when Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode, Prism::LocalVariableAndWriteNode
          return last_value(node, env, ctx, anchor) if ctx.tail
          env = write_op(node, env, ctx, stmt)
        when Prism::MultiWriteNode
          env = write_many(node, env, ctx, stmt)
          return last_value(node, env, ctx, anchor) if ctx.tail && env.equal?(stmt.env)
        when Prism::CallNode
          if page_effect?(node)
            env = page_effect(node, env, ctx, stmt)
            return last_value(node, env, ctx, anchor) if ctx.tail
          else
            return last_value(node, env, ctx, anchor) if ctx.tail && find_returns(node).empty?
            return other(node, env, ctx, anchor)
          end
        else
          return other(node, env, ctx, anchor)
        end
        Out.new(env, :fall, ctx.late, ctx.late_points, ctx.reach)
      end

      def here(node, env, ctx)
        points = (ctx.points + ctx.late_points).uniq(&:object_id)
        stmt = Stmt.new(node: node, env: env, reach: ctx.reach, hoists: points, always: !ctx.nested && !ctx.returned)
        @stmts[node] = stmt
        stmt
      end

      # The last expression of the body (or of a branch of its last if) is what the component returns
      def last_value(node, env, ctx, anchor)
        env = effects(node, env, ctx, nil) unless page_effect?(node)
        returned(node, nil, env, ctx, anchor)
      end

      def returned(node, ret, env, ctx, _anchor)
        stmt = here(ret || node, env, ctx)
        Out.new(nil, add_return(node, ret, stmt), ctx.late, ctx.late_points, false)
      end

      def add_return(node, ret, stmt)
        r = Return.new(node: node, ret: ret, stmt: stmt, index: @returns.length)
        stmt.group = "r#{r.index}"
        @returns << r
        r
      end

      # if / unless / `left and right`: yes runs when the condition holds (or doesn't: negate), no otherwise
      def branches(node, predicate, env, ctx, anchor, yes:, no:, negate: false)
        before = env
        env = condition_effects(predicate, env, ctx)
        # (`if (user = find(id))`: the condition itself is read with the locals before it)
        stmt = condition(anchor, before, ctx)
        test = test_of(predicate, stmt)
        test = Not.new(test) if negate
        wait_for(stmt, test, anchor)
        inner = inside(ctx, test, anchor)
        a = walk(body_of(yes), env, inner.with(reach: both_of(ctx.reach, can_be(test, true))))
        other_ctx = inner.with(reach: both_of(ctx.reach, can_be(test, false)))
        b = no.is_a?(Prism::IfNode) ? statement(no, env, other_ctx, anchor) : walk(body_of(no), env, other_ctx)
        join(test, a, b, env, ctx, stmt, anchor)
      end

      def condition_effects(predicate, env, ctx)
        inner = unwrap(predicate)
        return effects(predicate, env, ctx) unless inner.is_a?(Prism::LocalVariableWriteNode) && inner.depth.zero?
        write(inner, env, ctx, condition(inner, env, ctx), after: nil)
      end

      def case_branches(node, env, ctx, anchor)
        env = condition_effects(node.predicate, env, ctx) if node.predicate
        node.conditions.each { |w| w.conditions.each { |c| env = effects(c, env, ctx) } }
        stmt = condition(anchor, env, ctx)
        tests = case_tests(node, stmt)
        tests.each { |t, _| wait_for(stmt, t, anchor) }
        step = lambda do |list, c|
          next walk(body_of(Flow.else_of(node)), env, c) if list.empty?
          test, when_node = list.first
          inner = inside(c, test, anchor)
          a = walk(body_of(when_node.statements), env, inner.with(reach: both_of(c.reach, can_be(test, true))))
          b = step.call(list.drop(1), inner.with(reach: both_of(c.reach, can_be(test, false))))
          join(test, a, b, env, c, stmt, anchor)
        end
        step.call(tests, ctx)
      end

      # The place of a condition: where the statement it belongs to (anchor) starts
      def condition(anchor, env, ctx)
        points = (ctx.points + ctx.late_points).uniq(&:object_id)
        Stmt.new(node: anchor, env: env, reach: ctx.reach, hoists: points, always: !ctx.nested && !ctx.returned)
      end

      # Where a part of the condition reads state, the parts after it may not run on the server
      def wait_for(stmt, test, anchor)
        return if decided?(test) || stmt.hoists.any? { |p| p.equal?(anchor) }
        stmt.hoists += [anchor]
        each_atom(test) { |a| a.points = stmt.hoists }
      end

      def each_atom(test, &block)
        case test
        when Decided then block.call(test.atom)
        when Not then each_atom(test.op, &block)
        when All, Any then test.ops.each { |t| each_atom(t, &block) }
        end
      end

      def inside(ctx, test, anchor)
        return ctx.with(nested: true) if decided?(test)
        ctx.with(nested: true, guard: true, points: (ctx.points + [anchor]).uniq(&:object_id))
      end

      def join(test, yes, no, env, ctx, stmt, anchor)
        rets = yes.rets == :fall && no.rets == :fall ? :fall : Branch.new(test, yes.rets, no.rets, stmt)
        late = ctx.late || yes.late || no.late
        points = (ctx.late_points + yes.late_points + no.late_points).uniq(&:object_id)
        if rets != :fall && !decided?(test)
          late = true
          points = (points + [anchor]).uniq(&:object_id)
        end
        @late_at ||= anchor if late
        reach = if yes.env && no.env && yes.rets == :fall && no.rets == :fall
                  ctx.reach
                else
                  either_of(yes.env ? yes.reach : false, no.env ? no.reach : false)
                end
        out = if yes.env.nil? then no.env
              elsif no.env.nil? then yes.env
              else merge(test, yes.env, no.env, env, stmt)
              end
        Out.new(out, rets, late, points, reach)
      end

      def merge(test, yes, no, before, stmt)
        out = before.dup
        (yes.keys | no.keys).each do |name|
          a = yes[name]
          b = no[name]
          next out[name] = a if a.equal?(b)
          dep = !decided?(test) || !!a&.dep || !!b&.dep
          out[name] = remember(Value.new(name: name, tree: Cond.new(test, a, b, stmt), dep: dep, folded: true,
                                         param: !!before[name]&.param, after: stmt.node))
        end
        out
      end

      def body_of(node)
        node = node.statements if node.is_a?(Prism::ElseNode)
        case node
        when nil then []
        when Prism::StatementsNode then node.body
        else [node]
        end
      end

      # --- Assignments -----------------------------------------------------------------------------------------------

      def remember(value)
        @last_env = @last_env.merge(value.name => value)
        value
      end

      def set(env, name, tree, dep, ctx, after)
        env.merge(name => remember(Value.new(name: name, tree: tree, dep: dep, folded: ctx.state?, param: !!env[name]&.param, after: after)))
      end

      def declares(value)
        return nil unless value.is_a?(Prism::CallNode) && value.receiver.nil? && DECLARES.include?(value.name)
        @functions.include?(value.name.to_s) ? nil : value.name
      end

      def write(node, env, ctx, stmt, after: stmt.node)
        name = node.name.to_s
        value = node.value
        if (kind = declares(value)) && kind != :call
          return declare(node, [name], kind, env, ctx)
        end
        if value.is_a?(Prism::LocalVariableWriteNode) && value.depth.zero? # a = b = ...
          env = write(value, env, ctx, stmt, after: after)
          value = value.value while value.is_a?(Prism::LocalVariableWriteNode)
        else
          env = effects(value, env, ctx, after)
        end
        fixed_state!(node, name)
        if lambda_node?(value)
          @handlers << value
          return set(env, name, Leaf.new(value, stmt), ctx.state?, ctx, after)
        end
        set(env, name, Leaf.new(value, stmt), ctx.state? || reads_state?(value, stmt.env), ctx, after)
      end

      def write_op(node, env, ctx, stmt)
        name = node.name.to_s
        fixed_state!(node, name)
        env = effects(node.value, env, ctx, node)
        kind = case node
               when Prism::LocalVariableOrWriteNode then "||"
               when Prism::LocalVariableAndWriteNode then "&&"
               else (node.respond_to?(:binary_operator) ? node.binary_operator : node.operator).to_s
               end
        before = env[name]
        dep = ctx.state? || !!before&.dep || reads_state?(node.value, stmt.env)
        set(env, name, Op.new(kind, before, node.value, stmt), dep, ctx, node)
      end

      # a, b = x, y assigns each; any other multiple assignment (a, *rest = list) isn't followed
      def write_many(node, env, ctx, stmt)
        if node.value.is_a?(Prism::CallNode) && declares(node.value) == :call
          names = node.lefts.grep(Prism::LocalVariableTargetNode).map { |t| t.name.to_s }
          return declare(node, names, :call, env, ctx)
        end
        values = node.value.is_a?(Prism::ArrayNode) ? node.value.elements : []
        plain = node.rest.nil? && node.rights.empty? && node.lefts.all?(Prism::LocalVariableTargetNode) &&
                values.length == node.lefts.length && values.none?(Prism::SplatNode)
        return effects(node, env, ctx, node) unless plain
        out = env
        node.lefts.zip(values) do |target, value|
          name = target.name.to_s
          fixed_state!(target, name)
          out = effects(value, out, ctx, node)
          out = set(out, name, Leaf.new(value, stmt), ctx.state? || reads_state?(value, env), ctx, node)
        end
        out
      end

      def declare(node, names, kind, env, ctx)
        if ctx.nested
          error!(node, "#{kind}() can only be used at the top level of a component, not inside if, case, a loop or a block")
        end
        if ctx.late
          error!(node, "#{kind}() after a return that depends on state (line #{@late_at.location.start_line}): the browser " \
                       "has no value for it when it switches to what is returned here. Declare it before that line")
        end
        names.each { |n| @states[n] = true }
        env.reject { |k, _| names.include?(k) }
      end

      def fixed_state!(node, name)
        return unless @states[name]
        error!(node, "#{name} is state, which only event handlers change (onClick={-> { #{name} = ... }}): the component's " \
                     "body runs on the server. Compute the value before state(...), or assign another local")
      end

      # What an expression changes besides its value: locals assigned in it (in a loop, a block, a condition), and
      # lists and hashes changed in place. Their values can't be followed.
      def effects(node, env, ctx, after = nil)
        return env if node.nil?
        changes = {}
        each_in_scope(node, lambdas: false) do |n, depth|
          if page_effect?(n) && (ctx.state? || reads_by_name?(n.arguments, env) || chosen_by_state?(node, n, env))
            error!(n, "Page.#{n.name} here depends on state, and the browser can't follow it inside a loop, a block, case/in, " \
                      "begin/rescue or an expression: call it on a line of its own, in the component's body or in if/else")
          end
          case n
          when Prism::LocalVariableWriteNode, Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode,
               Prism::LocalVariableAndWriteNode, Prism::LocalVariableTargetNode
            next unless n.depth == depth
            name = n.name.to_s
            if n.is_a?(Prism::LocalVariableWriteNode) && declares(n.value)
              error!(n, "#{n.value.name}() can only be used at the top level of a component, not inside if, case, a loop or a block")
            end
            fixed_state!(n, name)
            changes[name] ||= [n, "assigned inside an expression, a loop, a block or a begin/rescue"]
          when Prism::CallNode
            next unless n.receiver && (MUTATORS[n.name.to_s] || n.name.to_s.match?(/(?<![!=<>])=\z|[a-z]!\z/))
            name = changed_name(n.receiver, depth)
            changes[name] ||= [n, "changed in place (#{n.name})"] if name
          else
            next unless n.respond_to?(:receiver) && n.receiver && n.class.name.match?(/(Index|Call)(Operator|Or|And)WriteNode\z|IndexTargetNode\z/)
            name = changed_name(n.receiver, depth)
            changes[name] ||= [n, "changed in place"] if name
          end
        end
        return env if changes.empty?
        changes.reject! { |name, _| @states[name] } # (state's own list: the page gets it as it is after the body ran)
        changes.keys.each { |name| same_object(name, env).each { |other| changes[other] ||= changes[name] } }
        3.times do # (in a loop, one may depend on state through another)
          changes.each do |name, (at, how)|
            before = env[name]
            dep = ctx.state? || !!before&.dep || reads_by_name?(at, env) || chosen_by_state?(node, at, env)
            next if before&.tree.is_a?(Unknown) && before.after.equal?(after) && before.dep == dep
            message = "#{name} is #{how}, which the browser can't follow when state changes: give it its value with = " \
                      "(in if/else when it depends on a condition), in one expression"
            value = Value.new(name: name, tree: Unknown.new(message, at), dep: dep, folded: true, param: !!before&.param, after: after)
            env = env.merge(name => remember(value))
          end
        end
        env
      end

      # The local whose list or hash `items[0]["tags"] << x` changes
      def changed_name(node, depth)
        node = node.receiver while node.is_a?(Prism::CallNode) && node.receiver && node.name == :[]
        node.name.to_s if node.is_a?(Prism::LocalVariableReadNode) && node.depth == depth
      end

      # Other names for the same list: rows = items
      def same_object(name, env)
        alias_of = ->(v) { v && v.tree.is_a?(Leaf) && v.tree.node.is_a?(Prism::LocalVariableReadNode) ? v.tree.node.name.to_s : nil }
        out = env.select { |_, v| alias_of.call(v) == name }.keys
        out << alias_of.call(env[name]) if alias_of.call(env[name])
        out
      end

      # --- Page.title, Page.head and Page.redirect -----------------------------------------------------------------

      def page_call?(node)
        node.is_a?(Prism::CallNode) && node.receiver.is_a?(Prism::ConstantReadNode) && node.receiver.name == :Page
      end

      def page_effect?(node)
        page_call?(node) && %i[title head redirect].include?(node.name) && !node.arguments.nil?
      end

      # The last title given counts; each Page.head and Page.redirect is an effect of its own
      def page_effect(node, env, ctx, stmt)
        arg = node.arguments.arguments.first
        key = node.name == :title ? "\0title" : "\0#{node.name}@#{node.location.start_offset}"
        @page_keys[key] ||= node
        env.merge(key => Value.new(name: key, tree: Leaf.new(arg, stmt), dep: ctx.state? || reads_state?(arg, env), folded: ctx.state?, after: node))
      end

      def find_page_values
        @page_keys.each do |key, node|
          value = page_value(@root, key)
          @returns.select(&:flag).each do |r|
            value = pick(Flag.new(r.flag), decided_effect(r.stmt.env[key]), value, r.stmt)
          end
          next unless value.is_a?(Value) && value.dep
          @page_values << [node.name.to_s, value, node]
        end
      end

      def page_value(tree, key, by_server: true, done: {})
        case tree
        when Branch
          by_server &&= decided?(tree.test)
          done[[tree.object_id, by_server]] ||=
            pick(tree.test, page_value(tree.yes, key, by_server: by_server, done: done),
                 page_value(tree.no, key, by_server: by_server, done: done), tree.stmt)
        when Return
          value = tree.stmt.env[key]
          by_server ? decided_effect(value) : value
        end
      end

      # What the server decided for good needs no code in the browser
      def decided_effect(value)
        return NONE if value.nil? || !value.dep
        tree = value.tree
        return value unless tree.is_a?(Cond) && decided?(tree.test)
        pick(tree.test, decided_effect(tree.yes), decided_effect(tree.no), tree.stmt)
      end

      def pick(test, yes, no, stmt)
        return yes if yes.equal?(no)
        dep = !decided?(test) || [yes, no].any? { |v| v.is_a?(Value) && v.dep }
        Value.new(name: "\0page", tree: Cond.new(test, yes, no, stmt), dep: dep, folded: true)
      end

      # --- Statements that aren't followed: loops, begin/rescue, case/in, calls with a block ----------------------

      def other(node, env, ctx, _anchor)
        stmt = here(node, env, ctx)
        out = effects(node, env, ctx, node)
        ways = find_returns(node).map { |r| [r.arguments&.arguments&.first, r] }
        ways += last_values(node).map { |v| [v, nil] } if ctx.tail
        ways.each do |value, ret|
          if ctx.state? || chosen_by_state?(node, ret || value, out) || (value && reads_state?(value, out))
            error!(ret || value, "what this component returns depends on state, so the browser renders it, but this " \
                                 "#{ret ? 'return' : 'value'} is inside a loop, a block, case/in or begin/rescue, which it can't " \
                                 "follow. Choose what to return with if/else or case/when")
          end
          s = Stmt.new(node: ret || value, env: out, reach: stmt.reach, hoists: [], always: false)
          @stmts[s.node] = s
          add_return(value, ret, s).flag = "x#{@returns.length}"
        end
        Out.new(out, :fall, ctx.late, ctx.late_points, ctx.reach)
      end

      # Whether a condition, or a list looped over, between node and inner (inside it) reads state
      def chosen_by_state?(node, inner, env)
        return false if node.equal?(inner)
        child = node.compact_child_nodes.find { |c| contains?(c, inner) }
        return false unless child
        before = case node
                 when Prism::AndNode, Prism::OrNode then child.equal?(node.right) ? [node.left] : []
                 when Prism::IfNode, Prism::UnlessNode, Prism::WhileNode, Prism::UntilNode
                   child.equal?(node.predicate) ? [] : [node.predicate]
                 when Prism::ForNode then [node.collection]
                 when Prism::CaseNode, Prism::CaseMatchNode
                   [node.predicate, *node.conditions.flat_map { |c| c.respond_to?(:conditions) ? c.conditions : [] }]
                 when Prism::CallNode then child.equal?(node.block) ? [node.receiver, node.arguments] : []
                 else []
                 end
        before.compact.any? { |c| reads_by_name?(c, env) } || chosen_by_state?(child, inner, env)
      end

      def reads_by_name?(node, env)
        found = false
        walk_all(node) { |n| found ||= (n.is_a?(Prism::LocalVariableReadNode) && state_name?(n.name.to_s, env)) || (page_call?(n) && n.name == :path) }
        found
      end

      def contains?(node, inner)
        found = false
        walk_all(node) { |n| found ||= n.equal?(inner) }
        found
      end

      # return statements in node that leave the component: not those of a lambda
      def find_returns(node)
        out = []
        each_in_scope(node, lambdas: false) { |n, _| out << n if n.is_a?(Prism::ReturnNode) }
        out
      end

      # The expressions whose value the component returns when node is its last statement
      def last_values(node)
        case node
        when nil, Prism::ReturnNode, Prism::WhileNode, Prism::UntilNode, Prism::ForNode then []
        when Prism::StatementsNode then last_values(node.body.last)
        when Prism::ElseNode then last_values(node.statements)
        when Prism::BeginNode
          out = last_values(node.else_clause || node.statements)
          rescued = node.rescue_clause
          while rescued
            out += last_values(rescued.statements)
            rescued = Flow.next_of(rescued)
          end
          out
        when Prism::IfNode
          node.if_keyword_loc.nil? ? [node] : last_values(node.statements) + last_values(Flow.next_of(node))
        when Prism::UnlessNode then last_values(node.statements) + last_values(Flow.else_of(node))
        when Prism::CaseNode, Prism::CaseMatchNode
          node.conditions.flat_map { |c| last_values(c.statements) } + last_values(Flow.else_of(node))
        else [node]
        end
      end

      # --- Returns ---------------------------------------------------------------------------------------------------

      # tree with rest where it runs on
      def graft(tree, rest, done = {}.compare_by_identity)
        case tree
        when :fall then rest
        when Branch
          done[tree] ||= begin
            yes = graft(tree.yes, rest, done)
            no = graft(tree.no, rest, done)
            yes.equal?(tree.yes) && no.equal?(tree.no) ? tree : Branch.new(tree.test, yes, no, tree.stmt)
          end
        else tree
        end
      end

      # The parts of #root that state decides: each is one block the browser renders. What only the server's
      # conditions decide stays as the server rendered it, with its bindings.
      def find_regions(tree)
        return unless state_decides?(tree)
        if tree.is_a?(Branch) && decided?(tree.test) && (ways(tree.yes) & ways(tree.no)).empty?
          find_regions(tree.yes)
          find_regions(tree.no)
          return
        end
        region = Region.new(tree, tree.stmt.node.location.start_line, @regions.length)
        @regions << region
        ways(tree).each { |i| @returns[i].region = region }
      end

      def state_decides?(tree)
        @state_decides ||= {}.compare_by_identity
        return @state_decides[tree] if @state_decides.key?(tree)
        @state_decides[tree] = if tree.is_a?(Branch)
                                 !decided?(tree.test) || state_decides?(tree.yes) || state_decides?(tree.no)
                               else
                                 !tree.node.nil? && reads_state?(tree.node, tree.stmt.env)
                               end
      end

      def ways(tree)
        @ways ||= {}.compare_by_identity
        @ways[tree] ||= tree.is_a?(Branch) ? (ways(tree.yes) | ways(tree.no)) : [tree.index]
      end

      # --- Conditions the server decides -----------------------------------------------------------------------------

      def atom(node, stmt, owner, reach, kind: :if, inplace: true, early: false)
        key = [owner.object_id, node.location.start_offset, node.location.end_offset, kind]
        points = early ? (stmt.hoists + [stmt.node]).compact.uniq(&:object_id) : stmt.hoists
        @atoms[key] ||= Atom.new(node: node, owner: owner, stmt: stmt, reach: reach, points: points, kind: kind,
                                 inplace: inplace, seq: (@seq += 1))
      end

      def decidable?(node, env, owner:, blocked:, block:)
        ok = true
        each_in_scope(node, lambdas: true) do |n, depth|
          next unless ok
          case n
          when Prism::LocalVariableReadNode
            next if n.depth < depth # (the parameter of a block in the condition)
            name = n.name.to_s
            ok = false if state_name?(name, env) || blocked.key?(name)
            ok = false if owner && !env.key?(name)
          when Prism::LocalVariableWriteNode, Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode,
               Prism::LocalVariableAndWriteNode, Prism::LocalVariableTargetNode
            ok = false if owner || (block && n.depth >= depth)
          when Prism::CallNode
            if jsx_call?(n) || (page_call?(n) && n.name == :path)
              ok = false
            elsif bare_name?(n) && (state_name?(n.name.to_s, env) || blocked.key?(n.name.to_s))
              ok = false
            elsif block && n.receiver.nil? && !env.key?(n.name.to_s) && !%i[is_allowed isAllowed].include?(n.name)
              ok = false
            end
          when Prism::ConstantReadNode, Prism::ConstantPathNode
            ok = false if block
          when Prism::ReturnNode, Prism::NextNode, Prism::BreakNode
            ok = false
          else
            ok = false if n.class.name.end_with?("ItLocalVariableReadNode", "NumberedReferenceReadNode") && depth.zero?
          end
        end
        ok
      end

      # A name Prism reads as a call, in markup code parsed on its own: {label}
      def bare_name?(node)
        node.is_a?(Prism::CallNode) && node.receiver.nil? && node.arguments.nil? && node.block.nil? && node.opening_loc.nil?
      end

      # --- Walking the code --------------------------------------------------------------------------------------------

      # Each node of the component's own scope, with how many blocks it is in (a local of the component read there has
      # that depth). lambdas: whether to go into lambdas, which run later.
      def each_in_scope(node, depth = 0, lambdas:, &block)
        return if node.nil? || node.is_a?(Prism::DefNode)
        return if !lambdas && (lambda_node?(node) || (node.is_a?(Prism::CallNode) && node.receiver.nil? && node.name == :proc && node.block))
        block.call(node, depth)
        inner = node.is_a?(Prism::BlockNode) || node.is_a?(Prism::LambdaNode) ? depth + 1 : depth
        node.compact_child_nodes.each { |c| each_in_scope(c, inner, lambdas: lambdas, &block) }
      end

      def walk_all(node, &block)
        return unless node
        block.call(node)
        node.compact_child_nodes.each { |c| walk_all(c, &block) }
      end
    end
  end
end
