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
      If = Struct.new(:test, :yes, :no)       # test ? yes : no, each a condition
      Const = Struct.new(:value)              # true or false, whatever the state and the visitor
      Js = Struct.new(:node, :subject, :pred) # read by the browser; with a subject, node is a WhenNode of its case
      Held = Struct.new(:value, :pred)        # a local's Value, read by the browser as a whole
      Decided = Struct.new(:atom, :index)   # by the server; index: which `when` of a case
      In = Struct.new(:op, :stmt)           # op, a condition kept in a local, as it stands at stmt
      Flag = Struct.new(:name)              # set by the server when it left through a return that isn't in #root

      # A condition the server decides. owner: the markup node whose code it is in (nil: the body itself).
      # inplace: the condition in the body is replaced by its decided value. kind: :if, :case, or what a local (name)
      # is: :after the statement node, or :param, a prop as given. pred: what is asked about the value.
      Atom = Struct.new(:node, :owner, :stmt, :reach, :points, :kind, :inplace, :seq, :id, :name, :pred, keyword_init: true)

      # A question about a value other than whether it is truthy: `x == "edit"`, `x > 3`, `x.nil?`. call: the code; hole:
      # the node in it that stands for the value; args: the literals it is compared with.
      Pred = Struct.new(:call, :hole, :owner, :name, :args) do
        def key
          [owner.object_id, call.location.start_offset, call.location.end_offset, hole.location.start_offset]
        end

        # The line of the file its code starts on, for what is wrong in it
        def line
          owner && ((owner.respond_to?(:code_line) && owner.code_line) || owner.line)
        end

        # The answer for a value known now: true, false, or nil when only the server can tell
        def of(value)
          if %i[present? blank?].include?(name) # (Rails's)
            blank = value.nil? || value == false || (value.is_a?(String) && value.strip.empty?)
            return name == :blank? ? blank : !blank
          end
          return nil unless value.respond_to?(name)
          value.public_send(name, *args) ? true : false
        rescue StandardError
          nil
        end

        # ... and for any value that is neither true, false nor nil
        def of_others
          return false if name == :nil?
          literal = args.first
          name == :!= if %i[== !=].include?(name) && [true, false, nil].include?(literal)
        end

        # As Ruby code, for the code of a value
        def ruby(code)
          "(#{code}).#{name}(#{args.map(&:inspect).join(', ')})"
        end
      end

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

      # What can be asked about a value (see Pred) without running code of the app's, and answers true or false
      QUESTIONS = %i[
        == != < <= > >= nil? empty? any? none? zero? positive? negative? even? odd? present? blank? include? member? key?
        has_key? start_with? end_with? between?
      ].to_h { |m| [m, true] }.freeze
      KINDS = %i[true false nil other].freeze

      attr_reader :root, :returns, :stmts, :page_values, :states, :last_env, :handlers, :regions, :computed
      # What the JavaScript turned out to need of the server's code (see FileCompiler): :markup, the assignments whose
      # markup the browser renders; :title, whether a title may go back to the one before the component's; :plain, the
      # props that code of an if/else reads, so they have to be plain data
      attr_accessor :found

      def initialize(def_node:, params:, jsx_nodes:, file:, functions: [], computed: {})
        @def_node = def_node
        @params = params
        @jsx_nodes = jsx_nodes
        @file = file
        @functions = functions
        @computed = computed # { name => true }: locals declared with state() that the body assigns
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
        @value_tests = {}
        @value_kinds = {}.compare_by_identity
        @can_be = {}.compare_by_identity
        @decided = {}.compare_by_identity
        @reads_state = {}.compare_by_identity
        @partly = {}.compare_by_identity
        @known = 0
        @keys = {}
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

      # node (a condition) as a tree of All, Any, Not, If, Js and Decided. blocked: names that are the browser's own there
      # (a block's parameters). block: inside a block, which runs many times, only what stays the same is decided once.
      # early: the server decides it before the statement, as node is only a part of an expression in it. pred: the
      # condition is not node itself, but this question about its value.
      def test_of(node, stmt, owner: nil, blocked: {}, block: false, reach: stmt.reach, inplace: true, early: false, pred: nil)
        inner = unwrap(node)
        known = constant(inner, pred)
        return Const.new(known) unless known.nil?
        inplace &&= pred.nil?
        steps = inner.is_a?(Prism::StatementsNode) && inner.body.length != 1
        if !steps && decidable?(inner, stmt.env, owner: owner, blocked: blocked, block: block)
          return Decided.new(atom(inner, stmt, owner, reach, inplace: inplace, early: early, pred: pred), nil)
        end
        more = { owner: owner, blocked: blocked, block: block, inplace: inplace, early: early }
        case inner
        when Prism::AndNode, Prism::OrNode
          both = inner.is_a?(Prism::AndNode)
          left = test_of(inner.left, stmt, reach: reach, **more)
          after = both_of(reach, can_be(left, both))
          right = test_of(inner.right, stmt, reach: after, pred: pred, **more)
          return both ? all([left, right]) : any([left, right]) if pred.nil?
          # (the left side's own value counts when it ends the expression)
          rest = both_of(reach, can_be(left, !both))
          left_value = given(inner.left, stmt.env.reject { |k, _| blocked.key?(k) }, pred, !both) || test_of(inner.left, stmt, reach: rest, pred: pred, **more)
          test = both ? choice(left, right, left_value) : choice(left, left_value, right)
          return test if follow?(test)
        when Prism::CallNode
          test = call_test(inner, stmt, reach, pred, more)
          return test if test
        when Prism::IfNode, Prism::UnlessNode, Prism::CaseNode
          test = chosen_test(inner, stmt, reach, pred, more)
          return test if follow?(test)
        when Prism::StatementsNode
          test = steps_test(inner, stmt, reach, pred, more)
          return test if test && follow?(test)
        when Prism::LocalVariableWriteNode
          if inner.depth.zero? && owner.nil? # if (show = open && admin)
            test = test_of(inner.value, stmt, reach: reach, pred: pred, **more, inplace: false)
            return test if follow?(test)
          end
        end
        kept = kept_test(inner, stmt.env, blocked, pred)
        return kept if kept
        if pred && (kinds(inner, stmt.env.reject { |k, _| blocked.key?(k) }) - %i[true false]).empty? # (n > 0) == true
          test = answered(pred, Js.new(inner))
          return test if test
        end
        Js.new(inner, nil, pred)
      end

      # Whether to take a condition apart: when the server decides a part of it, or to tell what it depends on (#whole)
      def follow?(test)
        @whole || partly_decided?(test)
      end

      def whole
        saved = @whole
        @whole = true
        yield
      ensure
        @whole = saved
      end

      # !x, and a question about the value of another expression: x == "edit", x.nil?
      def call_test(node, stmt, reach, pred, more)
        if node.name == :! && node.receiver && node.arguments.nil?
          test = test_of(node.receiver, stmt, reach: reach, **more)
          return negate(test) if pred.nil?
          return follow?(test) ? answered(pred, negate(test)) : nil
        end
        if %i[all? any? none?].include?(node.name) && node.receiver && node.arguments.nil? && node.block.nil? && # [open, admin].all?
           (list = unwrap(node.receiver)).is_a?(Prism::ArrayNode) && list.elements.none?(Prism::SplatNode)
          tests = list.elements.map { |e| test_of(e, stmt, reach: reach, **more) }
          test = node.name == :all? ? all(tests) : any(tests)
          return follow?(test) ? answered(pred, node.name == :none? ? negate(test) : test) : nil
        end
        test = element_test(node, stmt, pred, more)
        return test if test && follow?(test)
        return nil unless (asked = question(node, more[:owner]))
        test = test_of(asked.hole, stmt, reach: reach, pred: asked, **more)
        answered(pred, test) if follow?(test)
      end

      # can["see"], where the body has can = { "see" => open && admin }, or can = open ? user : nil
      def element_test(node, stmt, pred, more)
        key = node.arguments&.arguments&.first
        return nil unless node.name == :[] && node.receiver && node.arguments&.arguments&.length == 1 && literal?(key)
        list = unwrap(node.receiver)
        return nil unless list.is_a?(Prism::LocalVariableReadNode) || bare_name?(list)
        name = list.name.to_s
        return nil if more[:blocked].key?(name) || !stmt.env[name]&.dep
        test = element_of(stmt.env[name], literal(key), pred)
        test || (value_test(stmt.env[name], Pred.new(node, list, more[:owner], :[], [literal(key)])) if pred.nil?)
      end

      def element_of(value, key, pred)
        case (tree = value&.tree)
        when Cond
          yes = element_of(tree.yes, key, pred)
          no = element_of(tree.no, key, pred)
          choice(within(tree.test, tree.stmt), yes, no) if yes && no
        when Leaf
          hash = unwrap(tree.node)
          return nil unless hash.is_a?(Prism::HashNode) && hash.elements.all? { |e| e.is_a?(Prism::AssocNode) && literal?(e.key) }
          found = hash.elements.reverse.find { |e| literal(e.key) == key }
          return missing(pred) if found.nil?
          code = found.value.is_a?(Prism::ImplicitNode) ? found.value.value : found.value
          within(test_of(code, tree.stmt, inplace: false, early: true, pred: pred), tree.stmt)
        end
      end

      # The question a call asks about one value (nil: it isn't one)
      def question(node, owner)
        return nil unless QUESTIONS[node.name] && node.receiver && node.block.nil? && !node.safe_navigation?
        args = node.arguments&.arguments || []
        hole = node.receiver
        if %i[== !=].include?(node.name) && args.length == 1 && literal?(hole) # nil == x
          hole, args = args.first, [hole]
        end
        Pred.new(node, hole, owner, node.name, args.map { |a| literal(a) }) if args.all? { |a| literal?(a) } && !literal?(hole)
      end

      def equal_to(literal_node, owner)
        Pred.new(literal_node, literal_node, owner, :==, [literal(literal_node)])
      end

      # A question about a condition, which is true or false
      def answered(pred, test)
        return test if pred.nil?
        case [pred.of(true), pred.of(false)]
        when [true, false] then test
        when [false, true] then negate(test)
        when [true, true], [false, false] then Const.new(pred.of(true))
        end
      end

      # if, unless and case as a value: cond ? a : b
      def chosen_test(node, stmt, reach, pred, more)
        asked = more.merge(inplace: true) # (of what it asks, only the answer counts)
        side = lambda do |code, way|
          code = code.statements if code.is_a?(Prism::ElseNode)
          next missing(pred) if code.nil?
          test_of(code, stmt, reach: way, pred: pred, **more)
        end
        if node.is_a?(Prism::CaseNode)
          list = case_tests(node, stmt, reach: reach, **asked)
          step = lambda do |i, way|
            next side.call(Flow.else_of(node), way) if i == list.length
            test, when_node = list[i]
            choice(test, side.call(when_node.statements, both_of(way, can_be(test, true))), step.call(i + 1, both_of(way, can_be(test, false))))
          end
          return step.call(0, reach)
        end
        test = test_of(node.predicate, stmt, reach: reach, **asked)
        test = negate(test) if node.is_a?(Prism::UnlessNode)
        no = node.is_a?(Prism::UnlessNode) ? Flow.else_of(node) : Flow.next_of(node)
        yes_test = side.call(node.statements, both_of(reach, can_be(test, true)))
        choice(test, yes_test, side.call(no, both_of(reach, can_be(test, false))))
      end

      # A branch of several statements, `x = n + 1` and the like before its value: the value reads those as locals
      def steps_test(node, stmt, reach, pred, more)
        *steps, last = node.body
        return nil if more[:block] || last.nil?
        env = stmt.env
        steps.each do |s|
          return nil unless s.is_a?(Prism::LocalVariableWriteNode) && s.depth.zero? && !declares(s.value) && assignment_in(s.value).nil?
          here = Stmt.new(**stmt.to_h, env: env, reach: reach)
          # (dep: the server has no such local before the statement, so it can't decide what reads it by its name)
          env = env.merge(s.name.to_s => Value.new(name: s.name.to_s, tree: Leaf.new(s.value, here), dep: true, folded: true))
        end
        here = Stmt.new(**stmt.to_h, env: env, reach: reach)
        within(test_of(last, here, reach: reach, pred: pred, **more), here)
      end

      # show = open && admin; if show ... : the condition in the local, when the server decides a part of it
      def kept_test(node, env, blocked, pred = nil)
        return nil unless node.is_a?(Prism::LocalVariableReadNode) || bare_name?(node)
        name = node.name.to_s
        return nil if blocked.key?(name) || !env[name]&.dep
        test = value_test(env[name], pred)
        test if follow?(test)
      end

      # Whether a local's value is truthy (or the answer to pred about it), as a condition on what it was computed from
      def value_test(value, pred = nil)
        return missing(pred) if value.nil?
        @value_tests[[value.object_id, pred&.key, @whole]] ||= follow_value(value, pred)
      end

      def follow_value(value, pred)
        tree = value.tree
        known = constant(unwrap(tree.node), pred) if tree.is_a?(Leaf) && tree.node
        return Const.new(known) unless known.nil?
        unless value.dep
          # (what no state decided the server has computed itself, where it assigned it)
          return Decided.new(name_atom(value, :after, value.after, pred), nil) if value.after
          return Decided.new(name_atom(value, :param, @def_node, pred), nil) if tree.is_a?(Given)
        end
        case tree
        when Leaf
          # (inplace: false: the local keeps the value itself, not true or false)
          return Held.new(value, pred) if tree.node.nil? || lambda_node?(tree.node)
          within(test_of(tree.node, tree.stmt, reach: tree.stmt.reach, inplace: false, early: true, pred: pred), tree.stmt)
        when Cond
          choice(within(tree.test, tree.stmt), value_test(tree.yes, pred), value_test(tree.no, pred))
        when Op
          return Held.new(value, pred) unless %w[&& ||].include?(tree.kind)
          both = tree.kind == "&&"
          before = value_test(tree.before)
          reach = both_of(tree.stmt.reach, can_be(before, both))
          after = within(test_of(tree.node, tree.stmt, reach: reach, inplace: false, early: true, pred: pred), tree.stmt)
          return both ? all([before, after]) : any([before, after]) if pred.nil?
          kept = answer_for(value_kinds(tree.before), pred, !both) || value_test(tree.before, pred)
          both ? choice(before, after, kept) : choice(before, kept, after)
        else Held.new(value, pred)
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
            [tests.length == 1 ? tests.first : any(tests), w]
          end
        end
        parts = [node.predicate, *node.conditions.flat_map(&:conditions)]
        if parts.all? { |p| decidable?(p, stmt.env, owner: owner, blocked: blocked, block: block) }
          a = atom(node, stmt, owner, reach, kind: :case, inplace: inplace, early: early)
          return node.conditions.each_with_index.map { |w, i| [Decided.new(a, i), w] }
        end
        node.conditions.map do |w|
          # (when "edit" asks whether the value is "edit")
          if w.conditions.all? { |c| literal?(c) }
            test = any(w.conditions.map { |c| test_of(node.predicate, stmt, reach: reach, pred: equal_to(c, owner), **more) })
            next [test, w] if follow?(test)
          end
          [Js.new(w, node.predicate), w]
        end
      end

      # --- Building conditions, without the parts that don't matter ---

      def all(tests) = joined(All, tests, false)
      def any(tests) = joined(Any, tests, true)

      def joined(kind, tests, ends)
        tests = tests.flat_map { |t| t.is_a?(kind) ? t.ops : [t] }.reject { |t| t.is_a?(Const) && t.value != ends }
        at = tests.index { |t| t.is_a?(Const) }
        return Const.new(ends) if at
        return Const.new(!ends) if tests.empty?
        tests.length == 1 ? tests.first : kind.new(tests)
      end

      def negate(test)
        case test
        when Const then Const.new(!test.value)
        when Not then test.op
        else Not.new(test)
        end
      end

      def choice(test, yes, no)
        return test.value ? yes : no if test.is_a?(Const)
        return yes if yes.equal?(no) || (yes.is_a?(Const) && no.is_a?(Const) && yes.value == no.value)
        return yes.value ? any([test, no]) : all([negate(test), no]) if yes.is_a?(Const)
        return no.value ? any([negate(test), yes]) : all([test, yes]) if no.is_a?(Const)
        If.new(test, yes, no)
      end

      def within(test, stmt)
        test.is_a?(Const) || test.is_a?(In) ? test : In.new(test, stmt)
      end

      # What a local or a branch without a value is: nil
      def missing(pred)
        Const.new(pred ? pred.of(nil) == true : false)
      end

      # The answer for code whose value is known as it stands (else nil)
      def constant(node, pred)
        return (pred ? pred.of(literal(node)) : !!literal(node)) if literal?(node)
        return nil unless jsx_call?(node) || lambda_node?(node) || node.is_a?(Prism::ArrayNode) || node.is_a?(Prism::HashNode)
        pred ? pred.of_others : true
      end

      def literal?(node)
        case node
        when Prism::TrueNode, Prism::FalseNode, Prism::NilNode, Prism::IntegerNode, Prism::FloatNode, Prism::SymbolNode, Prism::StringNode then true
        else false
        end
      end

      def literal(node)
        case node
        when Prism::TrueNode then true
        when Prism::FalseNode then false
        when Prism::NilNode then nil
        when Prism::SymbolNode then node.unescaped.to_sym
        when Prism::StringNode then node.unescaped
        else node.value
        end
      end

      # The answer to pred about node's value, when it is known to be truthy (or falsy)
      def given(node, env, pred, truthy)
        answer_for(kinds(node, env), pred, truthy)
      end

      def answer_for(kinds, pred, truthy)
        answers = (kinds & (truthy ? %i[true other] : %i[false nil])).map do |k|
          case k
          when :true then pred.of(true)
          when :false then pred.of(false)
          when :nil then pred.of(nil)
          else pred.of_others
          end
        end
        Const.new(answers.first) if answers.uniq.length == 1 && !answers.first.nil?
      end

      # Which of KINDS the value of node can be
      def kinds(node, env)
        node = unwrap(node)
        return [{ true => :true, false => :false, nil => :nil }.fetch(literal(node), :other)] if literal?(node)
        case node
        when Prism::AndNode then (kinds(node.left, env) & %i[false nil]) | kinds(node.right, env)
        when Prism::OrNode then (kinds(node.left, env) & %i[true other]) | kinds(node.right, env)
        when Prism::IfNode
          rest = Flow.next_of(node)
          branch_kinds(node.statements, env) | (rest.is_a?(Prism::IfNode) ? kinds(rest, env) : branch_kinds(rest, env))
        when Prism::UnlessNode then branch_kinds(node.statements, env) | branch_kinds(Flow.else_of(node), env)
        when Prism::CallNode
          return %i[true false] if node.name == :! || (QUESTIONS[node.name] && node.receiver && !node.safe_navigation?)
          bare_name?(node) && env[node.name.to_s] ? value_kinds(env[node.name.to_s]) : KINDS
        when Prism::LocalVariableReadNode then env[node.name.to_s] ? value_kinds(env[node.name.to_s]) : KINDS
        else KINDS
        end
      end

      def branch_kinds(node, env)
        list = body_of(node)
        return %i[nil] if list.empty?
        list.length == 1 ? kinds(list.first, env) : KINDS
      end

      def value_kinds(value)
        return %i[nil] if value.nil?
        @value_kinds[value] ||=
          case (tree = value.tree)
          when Leaf then tree.node ? kinds(tree.node, tree.stmt.env) : KINDS
          when Cond then value_kinds(tree.yes) | value_kinds(tree.no)
          when Op
            case tree.kind
            when "&&" then (value_kinds(tree.before) & %i[false nil]) | kinds(tree.node, tree.stmt.env)
            when "||" then (value_kinds(tree.before) & %i[true other]) | kinds(tree.node, tree.stmt.env)
            else KINDS
            end
          else KINDS
          end
      end

      # --- What is known about a condition ---

      # (An if on state is the browser's, also where its condition turns out to have one answer.)
      def decided?(test)
        return false if @reads_state[test]
        return true if test.is_a?(Decided) || test.is_a?(Flag) || test.is_a?(Const)
        @decided.fetch(test) { @decided[test] = !parts_of(test).empty? && parts_of(test).all? { |t| decided?(t) } }
      end

      # Whether the server decides any part of it
      def partly_decided?(test)
        return true if test.is_a?(Decided) || test.is_a?(Flag) || test.is_a?(Const)
        @partly.fetch(test) { @partly[test] = parts_of(test).any? { |t| partly_decided?(t) } }
      end

      # Whether its JavaScript could come to a part that state decides though the server's parts settle the whole: then
      # what that part reads isn't in the page, and the server sends the answer instead (see RbToJs#emit_test)
      def settled_late?(test)
        case test
        when All, Any then test.ops.count { |t| partly_decided?(t) && !decided?(t) } > 1
        when If then !decided?(test.test) && partly_decided?(test.yes) && partly_decided?(test.no)
        else false
        end
      end

      def known_id
        "k#{@known += 1}"
      end

      # A number for a condition the browser evaluates: the same for the same question about the same values, which has
      # one answer at a time (nil: not known to be the same). blocked: names of the code around it.
      def key_of(node, env, blocked, pred = nil)
        node = unwrap(node)
        names = names_read(node, env, blocked)
        return nil if names.nil?
        code = node.slice.match?(/["'\n]/) ? node.slice : node.slice.delete(" ")
        key(code, names, pred)
      end

      def key(code, names, pred)
        @keys[[code, names, pred&.name, pred&.args]] ||= @keys.length + 1
      end

      # The values the code of a condition reads, or nil when it may read something else, or change something
      def names_read(node, env, blocked)
        names = {}
        ok = true
        walk_all(node) do |n|
          case n
          when Prism::ConstantReadNode, Prism::ConstantPathNode then ok = false
          when Prism::LocalVariableReadNode, Prism::CallNode
            if n.is_a?(Prism::LocalVariableReadNode) || bare_name?(n)
              name = n.name.to_s
              ok = false if blocked.key?(name) || !(@states.key?(name) || env[name])
              names[name] = @states.key?(name) ? 0 : env[name].object_id
            elsif n.receiver.nil? || MUTATORS[n.name.to_s] || n.name.to_s.end_with?("!", "=") && !%i[! == != <= >=].include?(n.name)
              ok = false
            end
          else
            ok = false if n.class.name.match?(/Write|TargetNode|ItLocalVariable/)
          end
        end
        names if ok
      end

      def parts_of(test)
        case test
        when All, Any then test.ops
        when Not, In then [test.op]
        when If then [test.test, test.yes, test.no]
        else []
        end
      end

      # Which of the server's decisions let test be `want` (true: always possible; see Stmt#reach)
      def can_be(test, want)
        known = (@can_be[test] ||= {})
        return known[want] if known.key?(want)
        known[want] =
          case test
          when Const then test.value == want
          when Decided then [:is, test, want]
          when Not then can_be(test.op, !want)
          when In then can_be(test.op, want)
          when If
            either_of(both_of(can_be(test.test, true), can_be(test.yes, want)), both_of(can_be(test.test, false), can_be(test.no, want)))
          when All, Any
            parts = test.ops.map { |t| can_be(t, want) }
            parts.reduce { |a, b| test.is_a?(All) == want ? both_of(a, b) : either_of(a, b) }
          else true
          end
      end

      def both_of(a, b) = combined(:and, a, b, false)
      def either_of(a, b) = combined(:or, a, b, true)

      # a and b (or: a or b), with each decision once. ends: the side that settles it alone.
      def combined(kind, a, b, ends)
        return ends if a == ends || b == ends
        return b if a == !ends || a.equal?(b)
        return a if b == !ends
        parts = [a, b].flat_map { |r| r[0] == kind ? r.drop(1) : [r] }.uniq { |r| r[0] == :is ? [r[1].atom.object_id, r[1].index, r[2]] : r.object_id }
        parts.length == 1 ? parts.first : [kind, *parts]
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
        @known = 0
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
            next if r.kind == :after || out.any? { |o| o.equal?(r) } || (r.owner.nil? && r.node.location.start_offset < point.location.start_offset)
            out << r
            queue << r
          end
        end
        out.sort_by(&:seq)
      end

      # { statement => atoms decided right after it, about the local it gave a value }
      def atoms_after
        used_atoms.select { |a| a.kind == :after }.group_by(&:node).compare_by_identity
      end

      def atoms_in(reach)
        return [] unless reach.is_a?(Array)
        return [reach[1].atom] if reach[0] == :is
        reach.drop(1).flat_map { |r| atoms_in(r) }.uniq(&:object_id)
      end

      def error!(node, message)
        loc = node.location
        raise CompileError.new(message, file: @file, line: loc.start_line, col: loc.start_column + 1)
      end

      def self.computed_and_changed!(name, node, file:, base_line: 1)
        loc = node.location
        raise CompileError.new("state variable \"#{name}\" is computed in the component body and also changed in an event handler. " \
                               "Change it in one place: compute it in the body, or let handlers change it and compute a second " \
                               "variable from it", file: file, line: base_line + loc.start_line - 1, col: loc.start_column + 1)
      end

      # The else of a case or unless, and what follows an if (Prism renamed them: see RbToJs)
      def self.else_of(node)
        node.respond_to?(:else_clause) ? node.else_clause : node.consequent
      end

      def self.next_of(node)
        node.respond_to?(:subsequent) ? node.subsequent : node.consequent
      end

      # The expression in (parentheses), or in begin ... end, or the only one of a branch
      def unwrap(node)
        loop do
          inner = case node
                  when Prism::ParenthesesNode then node.body
                  when Prism::BeginNode
                    node.statements if node.rescue_clause.nil? && node.ensure_clause.nil? && node.else_clause.nil?
                  when Prism::StatementsNode then node.body.first if node.body.length == 1
                  end
          return node if inner.nil?
          node = inner
        end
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
        test = negate(test) if negate
        @reads_state[test] = true if reads_state?(predicate, before)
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
        tests.each { |t, w| @reads_state[t] = true if [node.predicate, *w.conditions].compact.any? { |c| reads_state?(c, env) } }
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
        when Decided then block.call(test.atom) unless test.atom.name
        when In then nil # (decided where that statement is)
        else parts_of(test).each { |t| each_atom(t, &block) }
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

      def atom(node, stmt, owner, reach, kind: :if, inplace: true, early: false, pred: nil)
        key = [owner.object_id, node.location.start_offset, node.location.end_offset, kind, pred&.key]
        # (one that isn't replaced where it stands is decided before the statement)
        points = early || !inplace ? (stmt.hoists + [stmt.node]).compact.uniq(&:object_id) : stmt.hoists
        @atoms[key] ||= Atom.new(node: node, owner: owner, stmt: stmt, reach: reach, points: points, kind: kind,
                                 inplace: inplace, seq: (@seq += 1), pred: pred)
      end

      # What a local is right after the statement that gave it its value, or a prop before the body runs
      def name_atom(value, kind, node, pred)
        points = kind == :param ? body_of(@def_node.body).first(1) : []
        @atoms[[kind, value.object_id, pred&.key]] ||=
          Atom.new(node: node, owner: nil, stmt: nil, reach: true, points: points, kind: kind, inplace: false,
                   seq: (@seq += 1), name: value.name, pred: pred)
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
