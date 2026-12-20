# frozen_string_literal: true

require "prism"
require "json"
require_relative "../errors"
require_relative "jsx_ast"
require_relative "flow"
require_relative "../runtime/raw_html"

module Lyn
  module Compiler
    # Transpiles Ruby Prism AST nodes (expressions, event handlers, pure helpers, reactive JSX blocks)
    # into minimal, readable JavaScript that runs on Lyn's modular browser runtime.
    #
    # Key guarantees:
    # - Zero async/await in .lynr: calls to server functions automatically emit `await __lyn.callServer(...)`
    #   and set `needs_async = true` on the enclosing handler!
    # - Idiomatic Ruby methods (`.upcase`, `.strip`, `.map`, `.select`, `.sum`, etc.) emit `__pe.rb.<fn>(...)`
    #   and record each helper in `used_rb` for per-page tree-shaking.
    # - Ruby it can't translate is a compile error (Lyn::CompileError, with the file and line), never JavaScript
    #   that fails in the browser: `lynr check`, `lynr compile` and `lynr serve` all report it.
    class RbToJs
      include JsxAst

      METHOD_MAP = {
        "upcase" => "upcase",
        "downcase" => "downcase",
        "capitalize" => "capitalize",
        "strip" => "strip",
        "trim" => "strip",
        "lstrip" => "lstrip",
        "rstrip" => "rstrip",
        "chomp" => "chomp",
        "ljust" => "ljust",
        "rjust" => "rjust",
        "center" => "center",
        "length" => "length",
        "size" => "length",
        "bytesize" => "bytesize",
        "empty?" => "empty",
        "blank?" => "blank",
        "present?" => "present",
        "nil?" => "nil",
        "include?" => "include",
        "key?" => "include",
        "has_key?" => "include",
        "member?" => "include",
        "start_with?" => "start_with",
        "end_with?" => "end_with",
        "match?" => "match_p",
        "split" => "split",
        "join" => "join",
        "gsub" => "gsub",
        "sub" => "sub",
        "scan" => "scan",
        "chars" => "chars",
        "lines" => "lines",
        "reverse" => "reverse",
        "slice" => "slice",
        "index" => "index",
        "to_i" => "to_i",
        "to_f" => "to_f",
        "to_s" => "to_s",
        "to_a" => "to_a",
        "to_h" => "to_h",
        "inspect" => "inspect",
        "dup" => "dup",
        "clone" => "dup",
        "abs" => "abs",
        "round" => "round",
        "floor" => "floor",
        "ceil" => "ceil",
        "clamp" => "clamp",
        "between?" => "between",
        "even?" => "even",
        "odd?" => "odd",
        "zero?" => "zero",
        "positive?" => "positive",
        "negative?" => "negative",
        "map" => "map",
        "collect" => "map",
        "flat_map" => "flat_map",
        "filter_map" => "filter_map",
        "each" => "each",
        "each_pair" => "each",
        "each_with_index" => "each_with_index",
        "each_with_object" => "each_with_object",
        "times" => "times",
        "upto" => "upto",
        "downto" => "downto",
        "inject" => "inject",
        "reduce" => "inject",
        "select" => "select",
        "filter" => "select",
        "reject" => "reject",
        "partition" => "partition",
        "find" => "find",
        "detect" => "find",
        "find_index" => "find_index",
        "take_while" => "take_while",
        "drop_while" => "drop_while",
        "any?" => "any",
        "all?" => "all",
        "none?" => "none",
        "count" => "count",
        "tally" => "tally",
        "sum" => "sum",
        "min" => "min",
        "max" => "max",
        "min_by" => "min_by",
        "max_by" => "max_by",
        "uniq" => "uniq",
        "compact" => "compact",
        "flatten" => "flatten",
        "sort" => "sort",
        "sort_by" => "sort_by",
        "group_by" => "group_by",
        "each_slice" => "each_slice",
        "zip" => "zip",
        "first" => "first",
        "last" => "last",
        "take" => "take",
        "drop" => "drop",
        "concat" => "concat",
        "keys" => "keys",
        "values" => "values",
        "merge" => "merge",
        "fetch" => "fetch",
        "dig" => "dig",
        "delete" => "delete"
      }.freeze

      # Ruby methods the browser doesn't have, with what to write instead (an error names them; JavaScript would
      # fail at runtime, or not even parse)
      UNSUPPORTED_METHODS = {
        "tr" => "gsub", "squeeze" => "gsub", "delete_prefix" => "sub(/^.../, \"\")",
        "delete_suffix" => "sub(/...$/, \"\")", "sample" => "a value computed on the server",
        "shuffle" => "a value computed on the server", "cycle" => "a loop", "step" => "a while loop",
        "each_cons" => "each_with_index", "strftime" => "a string formatted on the server",
        "send" => "a direct call", "public_send" => "a direct call", "method" => "a lambda",
        "instance_variable_get" => "state", "define_method" => "a lambda", "eval" => "Ruby code written out",
        "freeze" => nil
      }.freeze

      FREE_RB_FUNCS = {
        "format" => "format",
        "sprintf" => "format",
        "z_index" => "z_index",
        "z_index_next" => "z_index_next",
        "z_index_release" => "z_index_release",
        "is_allowed" => "is_allowed",
        "isAllowed" => "is_allowed"
      }.freeze

      # Kernel conversions: Integer("12") (raises on "12x"), Float("1.5"), String(x), Array(x)
      CASTS = { "Integer" => "int_cast", "Float" => "float_cast", "String" => "to_s", "Array" => "to_a" }.freeze

      BINARY_OPS = {
        "+" => "+", "-" => "-", "*" => "*", "/" => "/", "%" => "%", "**" => "**",
        "==" => "===", "!=" => "!==", "<" => "<", "<=" => "<=", ">" => ">", ">=" => ">="
      }.freeze

      # `open & admin`, whose operands Ruby's true and false allow too
      BOOLEAN_HINTS = { "&" => ": use && for true and false", "|" => ": use || for true and false" }.freeze

      # Browser globals passed through verbatim
      BROWSER_GLOBALS = %w[
        window document navigator location history localStorage sessionStorage
        console Math JSON Date Array Object Number String Boolean RegExp Promise
        URL URLSearchParams FormData File Blob Headers Request Response Event CustomEvent
        setTimeout clearTimeout setInterval clearInterval requestAnimationFrame
        fetch alert confirm prompt encodeURIComponent decodeURIComponent parseInt parseFloat
      ].freeze

      # Browser globals that are objects, not functions: `document` alone is the document, not document()
      BROWSER_OBJECTS = %w[window document navigator location history localStorage sessionStorage console Math JSON].freeze

      # What the browser's classes have of their own. Ruby's File.size and Date.today aren't there, though File and Date
      # are: a local of the body whose code goes to the browser (see #in_code_of) may only use these.
      BROWSER_STATICS = {
        "Date" => %w[now parse UTC], "Array" => %w[isArray from of], "JSON" => %w[parse stringify generate],
        "Object" => %w[keys values entries assign fromEntries freeze is hasOwn],
        "Number" => %w[isInteger isFinite isNaN isSafeInteger parseFloat parseInt], "Boolean" => [],
        "String" => %w[fromCharCode fromCodePoint raw], "RegExp" => %w[escape],
        "Promise" => %w[all allSettled race any resolve reject], "URL" => %w[createObjectURL revokeObjectURL canParse parse],
        "Response" => %w[error json redirect], "File" => [], "Blob" => [], "FormData" => [], "Headers" => [],
        "Request" => [], "Event" => [], "CustomEvent" => [], "URLSearchParams" => []
      }.freeze

      # Classes a `rescue` can name in the browser, and what they catch there. A server function call that fails
      # raises Lyn::RpcError (status, data). `raise` and the Ruby helpers name their error's class (err.rbClass); an
      # error JavaScript raises itself (nil.upcase: a TypeError) is a NoMethodError.
      RESCUE_CLASSES = {
        "StandardError" => "true", "Exception" => "true", "Lyn::Error" => "true",
        "RuntimeError" => "(%s.rbClass === 'RuntimeError')",
        "Lyn::RpcError" => "%s.name === 'LynServerError'", "RpcError" => "%s.name === 'LynServerError'",
        "Lyn::ValidationError" => "(%s.name === 'LynServerError' && %s.status === 422)",
        "ValidationError" => "(%s.name === 'LynServerError' && %s.status === 422)",
        "Lyn::AuthError" => "(%s.name === 'LynServerError' && (%s.status === 401 || %s.status === 403))",
        "AuthError" => "(%s.name === 'LynServerError' && (%s.status === 401 || %s.status === 403))",
        "TypeError" => "(%s.rbClass === 'TypeError')",
        "NoMethodError" => "(%s.rbClass === 'NoMethodError' || (%s instanceof TypeError && !%s.rbClass))",
        "NameError" => "(%s.rbClass === 'NameError' || %s instanceof ReferenceError)",
        "JSON::ParserError" => "(%s instanceof SyntaxError)",
        "ArgumentError" => "(%s.rbClass === 'ArgumentError')", "KeyError" => "(%s.rbClass === 'KeyError')",
        "IndexError" => "(%s.rbClass === 'IndexError' || %s.rbClass === 'KeyError')",
        "RangeError" => "(%s.rbClass === 'RangeError' || %s.rbClass === 'FloatDomainError')",
        "FloatDomainError" => "(%s.rbClass === 'FloatDomainError')",
        "ZeroDivisionError" => "(%s.rbClass === 'ZeroDivisionError')"
      }.freeze

      # Literals that are never an array or a hash: `x == 1` can stay JS's ===, while `a == b` compares contents
      SCALAR_LITERALS = [
        Prism::IntegerNode, Prism::FloatNode, Prism::StringNode, Prism::SymbolNode, Prism::InterpolatedStringNode,
        Prism::NilNode, Prism::TrueNode, Prism::FalseNode
      ].freeze

      # A key JS files among an object's integer keys, ahead of the others ('0', '10'; not '01' or '-1')
      JS_INDEX_KEY = /\A(?:0|[1-9]\d*)\z/

      # Ruby constants the browser has too
      CONSTANT_PATHS = {
        "Math::PI" => "Math.PI", "Math::E" => "Math.E", "Float::INFINITY" => "Infinity", "Float::NAN" => "NaN",
        "Float::EPSILON" => "Number.EPSILON", "Float::MAX" => "Number.MAX_VALUE", "Float::MIN" => "2.2250738585072014e-308"
      }.freeze

      # Methods JavaScript's strings, arrays and objects have under the Ruby name: called as they are on browser values
      JS_MEMBER_NAMES = %w[length slice split join map concat reverse filter find sort keys values delete].freeze

      # JSON.<these>(...) in browser code: see emit_json_call
      JSON_METHODS = %w[generate dump pretty_generate stringify parse].freeze

      # Words JavaScript reserves, and the names the generated code uses itself (s: the state, p: the props, e and
      # el: the handler's event or element). A Ruby local with one of these names is written $name: `$` can't start
      # a Ruby local, so no other name becomes it. So are names starting with __, which the generated code uses.
      JS_RESERVED = %w[
        break case catch class const continue debugger default delete do else enum export extends false finally for
        function if implements import in instanceof interface let new null package private protected public return
        static super switch this throw true try typeof var void while with yield await arguments eval undefined NaN
        Infinity async of
      ].to_h { |w| [w, true] }.freeze
      RUNTIME_NAMES = %w[s p e el].to_h { |w| [w, true] }.freeze

      # Loops a statement can be, with a block: list.each { |x| ... } becomes a for loop, where next and break work
      LOOP_METHODS = %w[each each_pair each_with_index times upto downto].freeze

      # The helper behind list.map.with_index { |x, i| ... } (and after each, select, reject, flat_map)
      WITH_INDEX_KINDS = %w[map collect each select filter reject flat_map].freeze

      # What some browser code reads of the data the server has: props and state (names), and for each choice in it
      # [condition, what one side needs, what the other needs]. The server sends what the sides that can be shown need
      # (see Runtime::IslandData, which says how a condition is written there).
      class Needs
        attr_reader :props, :state, :choices

        def initialize
          @props = {}
          @state = {}
          @choices = []
        end

        def empty?
          @props.empty? && @state.empty? && @choices.empty?
        end

        def to_a
          [@props.keys, @state.keys, @choices]
        end
      end

      # Needs (as Needs#to_a) that count only when test holds
      def self.needs_if(test, needs)
        [[], [], [[test, needs, [[], [], []]]]]
      end

      NOTHING = [[], [], []].freeze

      # How many values and returns one piece of browser code may be made of (each `if` can repeat what it changes)
      MAX_PARTS = 400
      MAX_TESTS = 2000

      attr_reader :used_rb, :used_modules, :needs_async, :used_props, :plain_props, :needs, :browser_markup, :used_components

      # unavailable_fns: { name => why } for this file's methods the browser can't run (they stay on the server)
      # markup: the code is reactive markup (or a derived local, a Page binding), which can't wait for a server call
      # file, base_line: where the code is, for compile errors (base_line: the file line of the code's first line)
      def initialize(
        jsx_nodes: [],
        state_vars: {},
        derived_vars: {},
        prop_vars: {},
        local_handlers: {},
        call_runners: {},
        server_fns: {},
        browser_fns: {},
        component_names: {},
        locals: {},
        unavailable_fns: {},
        file: "<eval>",
        base_line: 1,
        markup: false,
        flow: nil,
        stmt: nil,
        later: nil,
        marks: false
      )
        @marks = marks                  # whether statements that run on an event are marked with their line (DebugCode)
        @on_event = false
        @jsx_nodes = jsx_nodes
        @state_vars = state_vars        # { name => true }
        @derived_vars = derived_vars    # { name => prism_node }
        @prop_vars = prop_vars          # { name => true }
        @plain_props = {} # (those read by code an if/else made the browser's)
        @used_props = {}                # props the browser code reads: only these are shipped to the page
        @local_handlers = local_handlers # { name => lambda_node }
        @call_runners = call_runners    # { var_name => call_index }
        @server_fns = server_fns        # { fn_name => true }
        @browser_fns = browser_fns      # { fn_name => true }
        @component_names = component_names # { CompName => its key in __pe.cmp }: this file's (others: their name)
        @unavailable_fns = unavailable_fns
        @locals = locals.dup            # lexical locals inside lambdas/blocks/try
        @used_rb = {}
        @used_modules = {}
        @used_components = {}           # { CompName => its first tag } in markup the browser renders
        @needs_async = false
        @file = file
        @base_line = base_line
        @markup = markup
        @server_code = false
        @frames = []                    # :fn (handler, lambda, helper), :block, :loop, :iife: where next/break/return go
        @tmp = 0
        @rescue_vars = []
        @recv_override = {}
        @flow = flow                    # the component's body (Flow), and the statement this code is in: its locals
        @stmt = stmt
        @env = stmt ? stmt.env : (later || {})
        @later = later || @env          # the locals as a handler sees them, which runs later
        @reach = stmt ? stmt.reach : true
        @owner = nil                    # the markup node whose code this is (false: none of the source's)
        @chosen = false                 # in a value an if/else chooses
        @folded = false                 # in code an if/else made the browser's
        @needs = Needs.new
        @parts = 0
        @tests = 0
        @codes = 0
        @browser_markup = {}.compare_by_identity # the assignments whose markup the browser renders
      end

      # The code of a node parsed from text whose first line is line `line` of the file
      def with_base(line)
        saved = @base_line
        @base_line = line || 1
        yield
      ensure
        @base_line = saved
      end

      # The code of a markup node (an expression, an attribute), parsed from text that starts on line `line`
      def with_code(owner, line)
        saved = @owner
        @owner = owner
        with_base(line) { yield }
      ensure
        @owner = saved
      end

      # The render function of a component without state, for markup the browser renders (see
      # JsEmitter#emit_browser_component): its props are locals, a missing one gets its default as in Ruby.
      def emit_component_render(comp)
        bad = comp.params.find { |p| %i[rest keyrest].include?(p.kind) }
        unsupported!(comp.prism_node, "the parameter *#{bad.name} isn't supported here") if bad
        @server_code = true
        params = comp.prism_node.parameters
        defaults = [*params&.optionals, *params&.keywords].each_with_object({}) do |p, all|
          all[p.name.to_s] = p.value if p.respond_to?(:value)
        end
        names = comp.params.map(&:name)
        names << "children" unless names.include?("children")
        names.each { |n| @locals[n] = true }
        head = names.map do |n|
          prop = "p[#{JSON.generate(n)}]"
          default = defaults[n]
          "let #{jsid(n)} = #{default ? "#{prop} === undefined ? #{emit_expr(default)} : #{prop}" : "#{prop} ?? null"};"
        end
        body = comp.prism_node.body
        stmts = body.is_a?(Prism::StatementsNode) ? body.body : []
        "(s, p) => { #{head.join(' ')} #{in_frame(:fn) { emit_body(stmts, return_last: true) }} }"
      end

      # What the component returns, where state decides it (a Flow::Region)
      def emit_region(tree)
        use_rb("text")
        "__pe.rb.text(#{emit_returned(tree)})"
      end

      # A Page.title, Page.head or Page.redirect effect: what it is set to, or null to leave it
      def emit_page_value(value, kind)
        # (a title state takes away gives its place back to the one before this component's)
        emit_choice_value(value, kind == "title" ? "(p.__title ?? null)" : "null")
      end

      def emit_expr(node)
        return "null" unless node
        return @recv_override[node.object_id] if @recv_override.key?(node.object_id)

        case node
        when Prism::ProgramNode
          emit_expr(node.statements)
        when Prism::StatementsNode
          body = node.body
          return "null" if body.empty?
          return emit_expr(body.first) if body.length == 1
          iife { emit_body(body, return_last: true) }
        when Prism::ParenthesesNode
          node.body ? "(#{emit_expr(node.body)})" : "null"
        when Prism::IntegerNode
          node.value.to_s
        when Prism::FloatNode
          float_js(node.value)
        when Prism::StringNode
          JSON.generate(node.unescaped)
        when Prism::SymbolNode
          JSON.generate(node.unescaped)
        when Prism::InterpolatedStringNode, Prism::InterpolatedSymbolNode
          emit_interpolated_string(node)
        when Prism::RegularExpressionNode
          regex_js(node)
        when Prism::InterpolatedRegularExpressionNode
          emit_interpolated_regex(node)
        when Prism::TrueNode
          "true"
        when Prism::FalseNode
          "false"
        when Prism::NilNode
          "null"
        when Prism::ArrayNode
          "[#{emit_args(node.elements)}]"
        when Prism::HashNode, Prism::KeywordHashNode
          emit_hash(node)
        when Prism::RangeNode
          use_rb("range")
          "__pe.rb.range(#{emit_expr(node.left)}, #{emit_expr(node.right)}, #{node.exclude_end?})"
        when Prism::LocalVariableReadNode
          emit_var_read(node.name.to_s)
        when Prism::LocalVariableWriteNode
          emit_var_write(node.name.to_s, node.value)
        when Prism::LocalVariableOperatorWriteNode
          emit_var_op_write(node.name.to_s, prism_op_write_operator(node).to_s, node.value)
        when Prism::LocalVariableOrWriteNode
          v = emit_var_ref(node.name.to_s)
          "(#{v} = __pe.rb.truthy(#{v}) ? #{v} : #{emit_expr(node.value)})".tap { use_rb("truthy") }
        when Prism::LocalVariableAndWriteNode
          v = emit_var_ref(node.name.to_s)
          "(#{v} = __pe.rb.truthy(#{v}) ? #{emit_expr(node.value)} : #{v})".tap { use_rb("truthy") }
        when Prism::AndNode
          if (test = server_test(node.left, inplace: false))
            return emit_choice(test, -> { emit_expr(node.right) }, -> { emit_falsy(node.left) })
          end
          use_rb("truthy")
          l = emit_expr(node.left)
          r = emit_sides(node.left, -> { emit_expr(node.right) }, nil).first
          "((__t) => __pe.rb.truthy(__t) ? (#{r}) : __t)(#{l})"
        when Prism::OrNode
          if (test = server_test(node.left, inplace: false))
            return emit_choice(test, -> { emit_expr(node.left) }, -> { emit_expr(node.right) })
          end
          use_rb("truthy")
          l = emit_expr(node.left)
          r = emit_sides(node.left, nil, -> { emit_expr(node.right) }).last
          "((__t) => __pe.rb.truthy(__t) ? __t : (#{r}))(#{l})"
        when Prism::IfNode
          emit_if_expr(node)
        when Prism::UnlessNode
          if (test = server_test(node.predicate))
            return emit_choice(test, -> { emit_expr(prism_else(node)&.statements) }, -> { emit_expr(node.statements) })
          end
          use_rb("truthy")
          pred = emit_expr(node.predicate)
          cons, alt = emit_sides(node.predicate, -> { node.statements ? emit_expr(node.statements) : "null" },
                                 -> { prism_else(node)&.statements ? emit_expr(prism_else(node).statements) : "null" }, negate: true)
          "(!__pe.rb.truthy(#{pred}) ? (#{cons}) : (#{alt}))"
        when Prism::CaseNode
          emit_case_expr(node)
        when Prism::LambdaNode
          emit_lambda(node)
        when Prism::ConstantReadNode
          cname = node.name.to_s
          # (a component's body was written for the server: File there is Ruby's, not the browser's)
          unsupported!(node, "#{cname} is the server's") if @server_code && Analyzer::SERVER_ONLY_CONSTANTS.include?(cname)
          return cname if BROWSER_GLOBALS.include?(cname)
          unsupported!(node, "the constant #{cname} isn't available in the browser: use a literal value, a state " \
                             "variable, or a pure helper method that returns it")
        when Prism::ConstantPathNode
          path = node.slice.to_s.delete_prefix("::")
          return CONSTANT_PATHS[path] if CONSTANT_PATHS.key?(path)
          unsupported!(node, "the constant #{path} isn't available in the browser: use a literal value, a state " \
                             "variable, or a pure helper method that returns it")
        when Prism::CallNode
          emit_call(node)
        when Prism::BeginNode
          iife { emit_begin_stmt(node, as_return: true) }
        when Prism::RescueModifierNode
          iife do
            err = fresh("__err")
            "try { return #{emit_expr(node.expression)}; } catch (#{err}) { return #{emit_expr(node.rescue_expression)}; }"
          end
        when Prism::ReturnNode
          unsupported!(node, "return can't be used inside an expression here") unless @frames.empty?
          val = node.arguments&.arguments&.first
          val ? emit_expr(val) : "null"
        when Prism::WhileNode, Prism::UntilNode, Prism::ForNode, Prism::MultiWriteNode
          iife { emit_statement(node, as_return: true) }
        when Prism::IndexOperatorWriteNode, Prism::IndexOrWriteNode, Prism::IndexAndWriteNode
          emit_index_op_write(node)
        when Prism::ImplicitNode
          emit_expr(node.value)
        when ->(n) { kind_of_node(n) == "ItLocalVariableReadNode" }
          emit_var_read("it", node)
        when Prism::SplatNode
          unsupported!(node, "a splat (*list) only works in an array or in the arguments of a call")
        when Prism::NextNode, Prism::BreakNode
          unsupported!(node, "#{node.is_a?(Prism::NextNode) ? 'next' : 'break'} can only be a statement of its own in the browser")
        else
          unsupported!(node, "#{describe(node)} can't be translated to JavaScript")
        end
      end

      def emit_statements(stmts, return_last: false)
        return "" if stmts.empty?
        out = []
        stmts.each_with_index do |stmt, idx|
          is_last = idx == stmts.length - 1
          js = emit_statement(stmt, as_return: return_last && is_last)
          out << (@on_event ? "#{DebugCode.mark(@base_line + stmt.location.start_line - 1)}#{js}" : js)
        end
        out.join(" ")
      end

      # The statements of a function (a handler, a lambda, a helper, a block), with its locals declared first: Ruby
      # locals live in the whole method or block, not in the `if` they are first set in
      def emit_body(stmts, params: [], return_last: false)
        params.each { |pn| @locals[pn] = true }
        names = hoisted_locals(stmts).reject { |n| @locals[n] || @state_vars[n] }
        names.each { |n| @locals[n] = true }
        decl = names.empty? ? "" : "let #{names.map { |n| "#{jsid(n)} = null" }.join(', ')}; "
        "#{decl}#{emit_statements(stmts, return_last: return_last)}#{DebugCode.done if @on_event}"
      end

      # Code that runs on an event, or is called then: its statements are marked when debugging
      def on_event
        saved = @on_event
        @on_event = @marks
        yield
      ensure
        @on_event = saved
      end

      # A function's body (a helper, a call() callback) in a scope of its own: { params, body }
      def emit_function_body(stmts, params: [])
        stmts.each { |s| check_computed!(s, @locals.merge(params.to_h { |n| [n, true] })) }
        saved = @locals.dup
        in_frame(:fn) { on_event { emit_body(stmts, params: params, return_last: true) } }
      ensure
        @locals = saved
      end

      # Markup's value as the server renders it: numbers as Ruby writes them (1.0, 1.0e+20), a hash inspected
      def emit_text(node)
        use_rb("text")
        "__pe.rb.text(#{emit_expr(node)})"
      end

      # A pure helper method (def name(params) ... end) as a JavaScript function
      def emit_function(def_node)
        saved = @locals.dup
        prev_async = @needs_async
        @needs_async = false
        names, prologue, js = function_params(def_node.parameters)
        body = def_node.body
        stmts = body.is_a?(Prism::StatementsNode) ? body.body : (body ? [body] : [])
        code = in_frame(:fn) { prologue + on_event { emit_body(stmts, params: names, return_last: true) } }
        if @needs_async
          unsupported!(def_node, "#{def_node.name} calls the server, so it can't run in the browser")
        end
        "function(#{js.join(', ')}) { #{code} }"
      ensure
        @needs_async = prev_async
        @locals = saved
      end

      def emit_statement(node, as_return: false)
        case node
        when Prism::ReturnNode
          val = node.arguments&.arguments&.first
          jump = jump_target
          unsupported!(node, "return inside a block (do ... end or { ... }) leaves the whole method in Ruby, which " \
                             "the browser can't do: use next, or a loop") if jump == :block
          unsupported!(node, "return can't be used here") if jump == :iife || jump.nil?
          val ? "return #{emit_expr(val)};" : "return null;"
        when Prism::NextNode
          val = node.arguments&.arguments&.first
          case jump_target
          when :loop
            "continue;"
          when :block, :fn
            val ? "return #{emit_expr(val)};" : "return null;"
          else
            unsupported!(node, "next can only be used in a loop or a block")
          end
        when Prism::BreakNode
          unsupported!(node, "break with a value isn't supported in the browser") if node.arguments
          case jump_target
          when :loop then "break;"
          when :block
            unsupported!(node, "break inside a block isn't supported in the browser: use a while loop, an each loop " \
                               "written as a statement, find, or take_while")
          else
            unsupported!(node, "break can only be used in a loop")
          end
        when Prism::IfNode
          emit_if_stmt(node, as_return: as_return)
        when Prism::UnlessNode
          emit_if_either(
            node.predicate,
            lambda {
              node.statements ? emit_statements(node.statements.body, return_last: as_return) : (as_return ? "return null;" : "")
            },
            lambda {
              if prism_else(node)&.statements
                " else { #{emit_statements(prism_else(node).statements.body, return_last: as_return)} }"
              elsif as_return
                " else { return null; }"
              else
                ""
              end
            },
            negate: true
          )
        when Prism::CaseNode
          emit_case_stmt(node, as_return: as_return)
        when Prism::BeginNode
          emit_begin_stmt(node, as_return: as_return)
        when Prism::WhileNode, Prism::UntilNode
          emit_while(node, as_return: as_return)
        when Prism::ForNode
          emit_for(node, as_return: as_return)
        when Prism::MultiWriteNode
          emit_multi_write(node, as_return: as_return)
        when Prism::LocalVariableWriteNode
          name = node.name.to_s
          if @state_vars[name] && !@locals[name]
            stmt = "#{state_ref(name)} = #{emit_expr(node.value)};"
            as_return ? "return (#{stmt.chomp(';')});" : stmt
          elsif @locals[name]
            stmt = "#{jsid(name)} = #{emit_expr(node.value)};"
            as_return ? "return (#{stmt.chomp(';')});" : stmt
          else
            @locals[name] = true
            val = emit_expr(node.value)
            as_return ? "let #{jsid(name)} = #{val}; return #{jsid(name)};" : "let #{jsid(name)} = #{val};"
          end
        when Prism::LocalVariableOperatorWriteNode
          expr = emit_var_op_write(node.name.to_s, prism_op_write_operator(node).to_s, node.value)
          as_return ? "return #{expr};" : "#{expr};"
        when Prism::CallNode
          if loop_call?(node)
            emit_each_loop(node, as_return: as_return)
          elsif node.receiver.nil? && node.name == :loop && node.block.is_a?(Prism::BlockNode)
            body = in_frame(:loop) { emit_block_body_stmts(node.block) }
            "while (true) { #{body} }#{as_return ? ' return null;' : ''}"
          else
            expr = emit_expr(node)
            as_return ? "return #{expr};" : "#{expr};"
          end
        else
          expr = emit_expr(node)
          as_return ? "return #{expr};" : "#{expr};"
        end
      end

      def bare_ident_name(node)
        return node.name.to_s if node.is_a?(Prism::LocalVariableReadNode)
        if node.is_a?(Prism::CallNode) && node.receiver.nil? && node.arguments.nil? && node.block.nil? && !node.opening_loc
          return node.name.to_s
        end
        nil
      end

      # { name => true } of a block's or lambda's parameters and its own locals (|a, (b, c); d|)
      def parameter_names(node, out = {})
        return out unless node.is_a?(Prism::Node)
        out[node.name.to_s] = true if node.class.name.match?(/Parameter(Target)?Node\z|BlockLocalVariableNode\z/) && node.respond_to?(:name) && node.name
        node.compact_child_nodes.each { |c| parameter_names(c, out) }
        out
      end

      # An event handler (or other code that runs later) can't change a local the component's body computes, though it was
      # declared with state(): the body would compute it again on the next change
      def check_computed!(node, own = @locals)
        return if @flow.nil? || @flow.computed.empty?
        case node
        when Prism::BlockNode, Prism::LambdaNode
          own = own.merge(parameter_names(node.parameters))
        when Prism::CallNode, Prism::IndexOperatorWriteNode, Prism::IndexOrWriteNode, Prism::IndexAndWriteNode, Prism::IndexTargetNode
          if !node.is_a?(Prism::CallNode) || (node.receiver && (Flow::MUTATORS[node.name.to_s] || node.name.to_s.match?(/[a-z]!\z/)))
            list = node.receiver
            list = list.receiver while list.is_a?(Prism::CallNode) && list.receiver && list.name == :[]
            changed = list && bare_ident_name(list)
          end
        else
          changed = node.name.to_s if node.class.name.match?(/LocalVariable(Write|OperatorWrite|OrWrite|AndWrite|Target)Node\z/)
        end
        if changed && @flow.computed[changed] && !own[changed]
          Flow.computed_and_changed!(changed, node, file: @file, base_line: @base_line)
        end
        node.compact_child_nodes.each { |c| check_computed!(c, own) }
      end

      def emit_handler_fn(node, default_param: "e")
        check_computed!(node) if node
        # Returns `{ code: "(s, p, e) => ...", async: bool }`
        prev_async = @needs_async
        prev_markup = @markup
        @needs_async = false
        @markup = false

        if (bname = bare_ident_name(node))
          if @call_runners.key?(bname)
            @used_modules["call"] = true
            @needs_async = prev_async
            @markup = prev_markup
            return { code: "(s, p, #{default_param}) => s.__call(#{@call_runners[bname]})", async: false }
          elsif local_handler?(bname)
            @needs_async = prev_async
            @markup = prev_markup
            return emit_local_handler(bname, default_param)
          end
        end

        lambda_params = nil
        body_stmts = nil
        if node.is_a?(Prism::LambdaNode)
          lambda_params = node.parameters
          body_stmts = body_statements(node.body)
        elsif node.is_a?(Prism::CallNode) && node.receiver.nil? && %i[lambda proc].include?(node.name) && node.block
          lambda_params = node.block.parameters
          body_stmts = body_statements(node.block.body)
        end

        saved_locals = @locals.dup
        code = if body_stmts
                 names, prologue, js_params = function_params(lambda_params)
                 param_list = js_params.empty? ? default_event_param(default_param, body_stmts) : js_params.join(", ")
                 body_js = in_frame(:fn) { prologue + on_event { emit_body(body_stmts, params: names, return_last: default_param == "el") } }
                 prefix = @needs_async ? "async " : ""
                 "#{prefix}(s, p, #{param_list}) => { #{body_js} }"
               else
                 param = default_event_param(default_param)
                 body_js = in_frame(:fn) { on_event { emit_body([node], return_last: default_param == "el") } }
                 prefix = @needs_async ? "async " : ""
                 "#{prefix}(s, p, #{param}) => { #{body_js} }"
               end
        @locals = saved_locals

        was_async = @needs_async
        @needs_async = prev_async || was_async
        @markup = prev_markup
        { code: code, async: was_async }
      end

      def emit_jsx_vnode(jnode)
        @used_modules["blocks"] = true
        case jnode
        when TextNode
          JSON.generate(jnode.text)
        when ExprNode
          res = Prism.parse(jnode.code)
          use_rb("text")
          with_code(jnode, jnode.code_line || jnode.line) { "__pe.rb.text(#{emit_expr(res.value)})" }
        when FragmentNode
          kids = jnode.children.map { |c| emit_jsx_vnode(c) }
          "__pe.frag(#{kids.join(', ')})"
        when ElementNode
          perm_attr = jnode.attrs.find { |a| a.name == "permission" }
          return emit_gated(jnode, perm_attr.value) if perm_attr&.kind == :string && !@gated.equal?(jnode)
          attrs_pairs = jnode.attrs.filter_map do |a|
            next if a.name == "permission"
            # onclick={expr} / srcdoc={expr}: data never becomes script or a document (see RawHtml.script_attr?)
            next if a.kind == :expr && a.name !~ /\Aon[A-Z]/ && ::Lyn::Runtime::RawHtml.script_attr?(a.name)
            key_js = JSON.generate(a.name)
            val_js = if a.name =~ /\Aon[A-Z]/
                       if a.kind == :expr
                         res = Prism.parse(a.value)
                         stmt = res.value.statements&.body&.first
                         with_code(a, a.code_line || a.line) { emit_inline_vnode_handler(stmt, a.name == "onMount" ? "el" : "e") }
                       else
                         "null"
                       end
                     elsif a.kind == :string
                       JSON.generate(a.value)
                     elsif a.kind == :bool
                       "true"
                     else
                       res = Prism.parse(a.value)
                       with_code(a, a.code_line || a.line) { emit_expr(res.value) }
                     end
            "#{key_js}: #{val_js}"
          end
          attrs_js = attrs_pairs.empty? ? "null" : "{ #{attrs_pairs.join(', ')} }"
          kids = jnode.children.map { |c| emit_jsx_vnode(c) }
          args = [JSON.generate(jnode.tag), attrs_js, *kids]
          h_js = "__pe.h(#{args.join(', ')})"
          if perm_attr
            use_rb("is_allowed")
            perm_js = emit_permission_attr_js(perm_attr)
            "(__pe.rb.is_allowed(#{perm_js}) ? #{h_js} : null)"
          else
            h_js
          end
        when ComponentNode
          # A component in markup the browser renders: __pe.c calls the render function that comes with the page
          # (see Compiler::BrowserComponents)
          @used_modules["components"] = true
          @used_components[jnode.name] ||= jnode
          perm_attr = jnode.attrs.find { |a| a.name == "permission" }
          return emit_gated(jnode, perm_attr.value) if perm_attr&.kind == :string && !@gated.equal?(jnode)
          key_js = nil
          props_pairs = jnode.attrs.filter_map do |a|
            next if a.name == "permission"
            k = JSON.generate(a.name)
            v = case a.kind
                when :string then JSON.generate(a.value)
                when :bool then "true"
                when :expr
                  res = Prism.parse(a.value)
                  with_code(a, a.code_line || a.line) do
                    if a.name =~ /\Aon[A-Z]/
                      stmt = res.value.statements&.body&.first
                      emit_inline_vnode_handler(stmt, "e")
                    else
                      emit_expr(res.value)
                    end
                  end
                end
            if a.name == "key"
              key_js = v
              next
            end
            "#{k}: #{v}"
          end
          comp_args = ["__pe.cmp[#{JSON.generate(@component_names[jnode.name] || jnode.name)}]", props_pairs.empty? ? "{}" : "{ #{props_pairs.join(', ')} }"]
          comp_args << "__pe.frag(#{jnode.children.map { |c| emit_jsx_vnode(c) }.join(', ')})" unless jnode.children.empty?
          comp_js = "__pe.c(#{comp_args.join(', ')})"
          # The key of a list's row goes to the element the component returns
          comp_js = "((v, k) => { if (v.length === 1 && k !== null) v[0].key ??= k; return v; })(#{comp_js}, #{key_js})" if key_js
          if perm_attr
            use_rb("is_allowed")
            perm_js = emit_permission_attr_js(perm_attr)
            "(__pe.rb.is_allowed(#{perm_js}) ? #{comp_js} : null)"
          else
            comp_js
          end
        else
          "null"
        end
      end

      def emit_derived_preamble
        return "" if @derived_vars.empty?
        # Derived vars are evaluated lazily when referenced, or emitted inline in order
        ""
      end

      private

      # Prism renamed these accessors in 1.x (Ruby 3.4+). Ruby 3.3, the oldest Ruby the gem supports, ships
      # Prism 0.19, which has only the old names: `operator` and `consequent`.
      def prism_op_write_operator(node)
        node.respond_to?(:binary_operator) ? node.binary_operator : node.operator
      end

      # The `else` of a case or unless (CaseNode / UnlessNode#else_clause, formerly #consequent)
      def prism_else(node)
        node.respond_to?(:else_clause) ? node.else_clause : node.consequent
      end

      # What follows an if: an elsif (IfNode) or an else (ElseNode) (IfNode#subsequent, formerly #consequent)
      def prism_subsequent(node)
        node.respond_to?(:subsequent) ? node.subsequent : node.consequent
      end

      # The next rescue clause of a begin (RescueNode#subsequent, formerly #consequent)
      def prism_next_rescue(node)
        node.respond_to?(:subsequent) ? node.subsequent : node.consequent
      end

      # A node's class without Prism:: ("CallNode"): also for node types the oldest Prism doesn't have
      def kind_of_node(node)
        node.class.name.to_s.split("::").last
      end

      def describe(node)
        src = node.respond_to?(:slice) ? node.slice.to_s : ""
        src = "#{src[0, 60]}..." if src.length > 60
        label = kind_of_node(node).delete_suffix("Node").gsub(/([a-z])([A-Z])/, '\1 \2').downcase
        src.empty? ? label : "`#{src.lines.first.to_s.strip}` (#{label})"
      end

      # A compile error at node: the file and line it is on
      def unsupported!(node, message)
        loc = node.respond_to?(:location) ? node.location : nil
        line = loc ? @base_line + loc.start_line - 1 : @base_line
        col = loc ? loc.start_column + 1 : 1
        raise CompileError.new("#{message} (in browser code)", file: @file, line: line, col: col)
      end

      # A JavaScript name for a Ruby local: reserved words and the generated code's own names get a $
      public def jsid(name)
        name = name.to_s
        return "$#{name}" if JS_RESERVED[name] || RUNTIME_NAMES[name] || name.start_with?("__")
        name
      end

      def fresh(prefix)
        @tmp += 1
        "#{prefix}#{@tmp}"
      end

      def in_frame(kind)
        saved = @env
        @env = @later if kind == :fn # it runs later, when the locals have their last values
        @frames.push(kind)
        yield
      ensure
        @frames.pop
        @env = saved
      end

      # Where next, break and return go: the innermost loop, block, function or expression
      def jump_target
        @frames.last
      end

      # An expression made of statements: an arrow function called on the spot (awaited if it waits for the server)
      def iife
        prev = @needs_async
        @needs_async = false
        body = in_frame(:iife) { yield }
        was = @needs_async
        @needs_async = prev || was
        was ? "(await (async () => { #{body} })())" : "(() => { #{body} })()"
      end

      # The locals a function body sets, Ruby's way: in the body itself and its ifs, loops and begins, but not in the
      # blocks and lambdas in it, which have scopes of their own (Prism says which: a local of this scope has depth 0)
      def hoisted_locals(stmts)
        names = []
        walk = lambda do |n|
          next unless n.is_a?(Prism::Node)
          case n
          when Prism::BlockNode, Prism::LambdaNode, Prism::DefNode
            next
          when Prism::LocalVariableWriteNode, Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode,
               Prism::LocalVariableAndWriteNode, Prism::LocalVariableTargetNode
            names << n.name.to_s if !n.respond_to?(:depth) || n.depth.zero?
          end
          n.compact_child_nodes.each { |c| walk.call(c) }
        end
        Array(stmts).each { |s| walk.call(s) }
        names.uniq
      end

      def prop_read(name)
        if @folded || @chosen
          if name == "children"
            raise CompileError.new("children is markup the server rendered, and the browser renders what an if/else chooses by " \
                                   "state: it can't put children there. Keep them on the page in an element with hidden={...}",
                                   file: @file, line: @base_line)
          end
          @plain_props[name] = true
        end
        @used_props[name] = true
        @needs.props[name] = true
        "p.#{name}"
      end

      def state_ref(name)
        @needs.state[name] = true
        "s.#{name}"
      end

      # --- The component's locals, and what its ifs decide (see Flow) ----------------------------------------------

      # Whether browser code can have this local: it depends on state, is a prop, or (in code an if/else made the
      # browser's, where the server's own markup was enough before) it can be computed there
      def readable?(value)
        value.is_a?(Flow::Value) && (value.dep || value.param || @folded)
      end

      def emit_local(value, node)
        return emit_value(value) if value.dep
        if value.param
          return prop_read(value.name) if value.tree.is_a?(Flow::Given)
          return emit_snapshot(value, node)
        end
        begin
          saved = [@needs, @used_props.dup]
          @needs = Needs.new
          js = emit_value(value)
          added = @needs
          @needs = saved[0]
          add_needs(added)
          js
        rescue CompileError => e
          @needs, @used_props = saved
          why = e.raw_message.delete_suffix(" (in browser code)")
          unsupported!(node || value.after || @stmt&.node, "#{value.name} can't be computed in the browser (line #{e.line}: #{why}), and " \
                                                "what depends on state here is rendered there. Make #{value.name} state(...) or a prop")
        end
      end

      # A prop the body assigned again: the server sends what it is from there on
      def emit_snapshot(value, node)
        return prop_read(@flow.snapshot(value)) if value.after
        unsupported!(node || value.after || @stmt&.node, "#{value.name} is a prop assigned inside an expression: assign it in a statement of its own")
      end

      def emit_value(value)
        tree = value.tree
        one_more_part!(tree)
        case tree
        when Flow::Given then prop_read(tree.name)
        when Flow::Leaf
          @browser_markup[tree.stmt.node] = true
          in_code_of(tree.stmt, folded: value.folded) { "(#{emit_leaf(tree.node)})" }
        when Flow::Op
          kept = @flow.value_test(tree.before) if %w[&& ||].include?(tree.kind)
          return emit_kept(value, kept) if kept && @flow.partly_decided?(kept)
          before = emit_side(tree.before)
          js, needs = with_needs { in_code_of(tree.stmt, folded: value.folded) { emit_op(tree, before) } }
          if kept.nil? || needs.empty?
            add_needs(needs)
          else
            @needs.choices << [state_code(kept, tree.stmt), *[needs, Needs.new].rotate(tree.kind == "&&" ? 0 : 1).map(&:to_a)]
          end
          js
        when Flow::Cond
          emit_choice_value(value, "null")
        else
          raise CompileError.new(tree.message, file: @file, line: tree.node.location.start_line, col: tree.node.location.start_column + 1)
        end
      end

      def emit_leaf(node)
        if (write = @flow.assignment_in(node))
          unsupported!(write, "an assignment inside an expression can't be followed when state changes: assign it in a " \
                              "statement of its own")
        end
        emit_expr(node)
      end

      # show &&= secret, where the server decides whether show can be true: else the page gets no secret
      def emit_kept(value, test)
        tree = value.tree
        both = tree.kind == "&&"
        added = lambda do
          way = @flow.both_of(tree.stmt.reach, @flow.can_be(test, both))
          in_code_of(tree.stmt, folded: value.folded, reach: way) { "(#{emit_leaf(tree.node)})" }
        end
        before = -> { emit_side(tree.before) }
        emit_choice(test, both ? added : before, both ? before : added)
      end

      # The value `node && ...` has when node isn't true: false or nil
      def emit_falsy(node)
        env = @env.reject { |k, _| @locals.key?(k) }
        (@flow.kinds(node, env) & %i[false nil]) == [:false] ? "false" : "null"
      end

      def emit_op(tree, before)
        val = emit_leaf(tree.node)
        case tree.kind
        when "||", "&&"
          use_rb("truthy")
          "((__t) => __pe.rb.truthy(__t) ? #{tree.kind == '||' ? "__t : (#{val})" : "(#{val}) : __t"})(#{before})"
        else binary_js(tree.kind, before, val, nil, tree.node, tree.node)
        end
      end

      # One side of a choice: a Value, nil (not assigned there) or Flow::NONE
      def emit_side(value, empty = "null")
        return "null" if value.equal?(Flow::NONE)
        return empty if value.nil?
        return emit_choice_value(value, empty) if value.tree.is_a?(Flow::Cond)
        return emit_value(value) unless value.param && !value.dep && value.after && !value.tree.is_a?(Flow::Given)
        prop_read(@flow.snapshot(value))
      end

      def emit_choice_value(value, empty)
        cond = value.tree
        return emit_side(value, empty) unless cond.is_a?(Flow::Cond)
        one_more_part!(cond)
        saved = @chosen
        @chosen = true
        emit_choice(cond.test, -> { emit_side(cond.yes, empty) }, -> { emit_side(cond.no, empty) }, cond.stmt)
      ensure
        @chosen = saved if cond.is_a?(Flow::Cond)
      end

      def emit_returned(tree)
        one_more_part!(tree)
        if tree.is_a?(Flow::Branch)
          return emit_choice(tree.test, -> { emit_returned(tree.yes) }, -> { emit_returned(tree.no) }, tree.stmt)
        end
        saved = @later
        @later = tree.stmt.env
        in_code_of(tree.stmt, folded: true) { tree.node ? emit_leaf(tree.node) : "null" }
      ensure
        @later = saved if saved
      end

      def one_more_part!(tree)
        @parts += 1
        too_many!(tree.respond_to?(:stmt) ? tree.stmt : nil) if @parts > MAX_PARTS
      end

      def too_many!(stmt)
        at = stmt&.node
        raise CompileError.new("too many ifs one after the other depend on state here for the browser to follow: compute the " \
                               "value in a pure helper method, or split the component", file: @file,
                                                                                        line: at ? at.location.start_line : @base_line)
      end

      # Code of the component's body, where stmt is: its locals, none of the browser's
      def in_code_of(stmt, folded: @folded, reach: stmt.reach)
        saved = [@locals, @env, @stmt, @reach, @owner, @frames, @folded, @recv_override]
        @locals = {}
        @env = stmt.env
        @stmt = stmt
        @reach = reach
        @owner = nil
        @frames = []
        @folded ||= folded
        @recv_override = {}
        with_base(1) { yield }
      ensure
        @locals, @env, @stmt, @reach, @owner, @frames, @folded, @recv_override = saved
      end

      # The condition of an if in browser code, when the server decides it or a part of it (else nil)
      def server_test(node, inplace: true)
        return nil unless can_decide?
        test = condition(node, inplace)
        @flow.partly_decided?(test) ? test : nil
      end

      def condition(node, inplace)
        @flow.test_of(node, @stmt, owner: @owner, blocked: @locals, block: repeats?, reach: @reach, inplace: inplace, early: true)
      end

      # The code of both sides of a condition that state decides alone, whose own code is written elsewhere. What each
      # side needs is kept apart: `n > 0 && !admin ? "no" : (n > 0 ? secret : "")` shows a guest no secret.
      # (negate: the first side is the one for when it isn't true.)
      def emit_sides(node, yes, no, negate: false)
        yes_js, yes_needs = with_needs { yes&.call }
        no_js, no_needs = with_needs { no&.call }
        if !can_decide? || (yes_needs.empty? && no_needs.empty?)
          add_needs(yes_needs)
          add_needs(no_needs)
        else
          code = state_code(condition(node, false), nil)
          @needs.choices << [negate ? [:not, code] : code, yes_needs.to_a, no_needs.to_a]
        end
        [yes_js, no_js]
      end

      # A condition state decides, as the server's code for it (see #emit_test), without what it needs itself: which
      # conditions on state it is made of, so that asking one of them again has the same answer
      def state_code(test, stmt)
        return [:js, NOTHING] if (@codes += 1) > MAX_TESTS
        case test
        when Flow::Const then [:const, test.value]
        when Flow::In then state_code(test.op, test.stmt)
        when Flow::Not then [:not, state_code(test.op, stmt)]
        when Flow::All, Flow::Any then [test.is_a?(Flow::All) ? :and : :or, *test.ops.map { |t| state_code(t, stmt) }]
        when Flow::If then [:if, *[test.test, test.yes, test.no].map { |t| state_code(t, stmt) }]
        when Flow::Held then [:js, NOTHING, @flow.key(test.value.object_id, nil, test.pred)]
        when Flow::Js
          return [:js, NOTHING] unless stmt || can_decide?
          inner = @flow.whole { taken_apart(test, stmt) }
          return state_code(inner, stmt) unless inner.is_a?(Flow::Js)
          env, blocked = stmt ? [stmt.env, {}] : [@env, @locals]
          [:js, NOTHING, (@flow.key_of(inner.node, env, blocked, inner.pred) unless inner.subject)].compact
        else [:js, NOTHING] # (one the server decides has no part in what state does)
        end
      end

      def taken_apart(test, stmt)
        ask = lambda do |node, pred|
          next @flow.test_of(node, stmt, inplace: false, pred: pred) if stmt
          @flow.test_of(node, @stmt, owner: @owner, blocked: @locals, block: repeats?, reach: @reach, inplace: false, pred: pred)
        end
        return ask.call(test.node, test.pred) unless test.subject
        return test unless test.node.conditions.all? { |c| @flow.literal?(c) }
        @flow.any(test.node.conditions.map { |c| ask.call(test.subject, @flow.equal_to(c, nil)) })
      end

      # (not in a handler, which runs later, nor in code the body doesn't have)
      def can_decide?
        @flow && @stmt&.node && @owner != false && !@frames.include?(:fn)
      end

      def repeats?
        @frames.include?(:block) || @frames.include?(:loop)
      end

      # test ? yes : no, where each side's needs count only when it can be shown. stmt: where the test is in the
      # component's body (nil: in this code)
      def emit_choice(test, yes, no, stmt = nil)
        js, code = emit_test(test, stmt)
        reach = @reach
        yes_js, yes_needs = with_needs { @reach = @flow.both_of(reach, @flow.can_be(test, true)); yes.call }
        no_js, no_needs = with_needs { @reach = @flow.both_of(reach, @flow.can_be(test, false)); no.call }
        @needs.choices << [code, yes_needs.to_a, no_needs.to_a]
        "(#{js} ? (#{yes_js}) : (#{no_js}))"
      ensure
        @reach = reach unless reach.nil?
      end

      def emit_if_either(predicate, yes, no, negate: false)
        test = server_test(predicate)
        unless test
          use_rb("truthy")
          pred = emit_expr(predicate)
          first, second = emit_sides(predicate, yes, no, negate: negate)
          return "if (#{negate ? '!' : ''}__pe.rb.truthy(#{pred})) { #{first} }#{second}"
        end
        js, code = emit_test(test, nil)
        reach = @reach
        yes_js, yes_needs = with_needs { @reach = @flow.both_of(reach, @flow.can_be(test, !negate)); yes.call }
        no_js, no_needs = with_needs { @reach = @flow.both_of(reach, @flow.can_be(test, negate)); no.call }
        @needs.choices << [code, *(negate ? [no_needs, yes_needs] : [yes_needs, no_needs]).map(&:to_a)]
        "if (#{negate ? "!(#{js})" : js}) { #{yes_js} }#{no_js}"
      ensure
        @reach = reach unless reach.nil?
      end

      def with_needs
        saved = @needs
        @needs = Needs.new
        [yield, @needs]
      ensure
        @needs = saved
      end

      def add_needs(more)
        @needs.props.merge!(more.props)
        @needs.state.merge!(more.state)
        @needs.choices.concat(more.choices)
      end

      # A condition as JavaScript, and as the server's code for what to send (see Runtime::IslandData). The parts the
      # server decided come first: what the others read isn't in the page when it doesn't matter.
      def emit_test(test, stmt)
        one_more_test!(stmt)
        js, code = emit_test_parts(test, stmt)
        return [js, code] unless @flow.settled_late?(test)
        id = @flow.known_id
        ["(p.__if.#{id} ?? #{js})", [:known, id, code]]
      end

      def emit_test_parts(test, stmt)
        case test
        when Flow::Const
          [test.value.to_s, [:const, test.value]]
        when Flow::Decided
          id = @flow.use(test.atom)
          return ["(p.__if[#{id}] === #{test.index})", [:case, id, test.index]] if test.index
          [live_permission(test.atom) || "p.__if[#{id}]", id]
        when Flow::In
          emit_test(test.op, test.stmt)
        when Flow::Flag
          ["p.__if.#{test.name}", [:flag, test.name]]
        when Flow::Not
          js, code = emit_test(test.op, stmt)
          ["!(#{js})", [:not, code]]
        when Flow::All, Flow::Any
          parts = test.ops.map { |t| emit_test(t, stmt) }
          first = test.ops.each_index.sort_by { |i| [@flow.decided?(test.ops[i]) ? 0 : (@flow.partly_decided?(test.ops[i]) ? 1 : 2), i] }
          all = test.is_a?(Flow::All)
          ["(#{first.map { |i| parts[i].first }.join(all ? ' && ' : ' || ')})", [all ? :and : :or, *parts.map(&:last)]]
        when Flow::If
          parts = [test.test, test.yes, test.no].map { |t| emit_test(t, stmt) }
          ["(#{parts[0][0]} ? #{parts[1][0]} : #{parts[2][0]})", [:if, *parts.map(&:last)]]
        else
          js, needs = with_needs do
            if test.is_a?(Flow::Held) then in_folded_code { emit_answer(emit_value(test.value), test.pred) }
            elsif stmt then in_code_of(stmt, folded: true) { emit_js_test(test, stmt) }
            else emit_js_test(test)
            end
          end
          code = state_code(test, stmt)
          [js, code[0] == :js ? [:js, needs.to_a, *code[2]] : [:reads, needs.to_a, code]]
        end
      end

      def in_folded_code
        saved = @folded
        @folded = true
        yield
      ensure
        @folded = saved
      end

      # Whether a value (JavaScript) is truthy, or the answer to pred about it
      def emit_answer(code, pred)
        if pred && %i[== !=].include?(pred.name)
          value = pred.args.first
          return "((#{code}) #{BINARY_OPS[pred.name.to_s]} (#{value.is_a?(Float) ? float_js(value) : JSON.generate(value)}))"
        end
        use_rb("truthy")
        return "__pe.rb.truthy(#{code})" if pred.nil?
        saved = @recv_override
        @recv_override = saved.merge(pred.hole.object_id => code)
        "__pe.rb.truthy(#{with_base(pred.line) { emit_expr(pred.call) }})"
      ensure
        @recv_override = saved if saved
      end

      def one_more_test!(stmt)
        @tests += 1
        too_many!(stmt) if @tests > MAX_TESTS
      end

      # {is_allowed("key") ? ... : ...} in markup asks the page's permissions, which a navigation can change. The
      # server's answer still decides which data is sent.
      def live_permission(atom)
        node = atom.node
        return nil unless atom.owner && node.is_a?(Prism::CallNode) && node.receiver.nil? && %i[is_allowed isAllowed].include?(node.name)
        key = node.arguments&.arguments
        return nil unless key&.length == 1 && key.first.is_a?(Prism::StringNode)
        use_rb("is_allowed")
        "__pe.rb.is_allowed(#{JSON.generate(key.first.unescaped)})"
      end

      def emit_js_test(test, stmt = nil)
        if test.subject
          v = fresh("__v")
          tests = test.node.conditions.map { |c| when_test(c, v) }
          return "((#{v}) => (#{tests.join(' || ')}))(#{emit_expr(test.subject)})"
        end
        node = test.node
        node = node.value while node.is_a?(Prism::LocalVariableWriteNode) && @owner.nil? && @locals.empty?
        @browser_markup[stmt.node] = true if stmt&.node && @flow.node_markup?(node, {})
        emit_answer(@locals.empty? && @owner.nil? ? emit_leaf(node) : emit_expr(node), test.pred)
      end

      def local_handler?(name)
        return false if @locals[name]
        @env.key?(name) ? @flow.handler?(@env[name]) : @local_handlers.key?(name)
      end

      # A lambda kept in a local (save = -> { ... }), also one chosen by an if: { code: "(s, p, e) => ...", async: }
      def emit_local_handler(name, default_param)
        value = @env[name]
        return with_base(1) { emit_handler_fn(@local_handlers[name], default_param: default_param) } unless value
        async = false
        code = emit_handler_value(value, default_param) { async = true }
        { code: code, async: async }
      end

      def emit_handler_value(value, default_param, &on_async)
        return "null" if value.nil?
        tree = value.tree
        if tree.is_a?(Flow::Leaf)
          return in_code_of(tree.stmt) do
            res = emit_handler_fn(tree.node, default_param: default_param)
            on_async.call if res[:async]
            res[:code]
          end
        end
        choice = emit_choice(tree.test, -> { emit_handler_value(tree.yes, default_param, &on_async) },
                             -> { emit_handler_value(tree.no, default_param, &on_async) }, tree.stmt)
        "(s, p, ...__a) => { const __h = #{choice}; return __h ? __h(s, p, ...__a) : null; }"
      end

      def use_rb(name)
        @used_rb[name] = true
      end

      def float_js(value)
        return "Infinity" if value == Float::INFINITY
        return "-Infinity" if value == -Float::INFINITY
        return "NaN" if value.nan?
        value.to_s
      end

      # Markup with permission="...": what it needs is only sent to who may see it
      def emit_gated(jnode, perm)
        saved = @gated
        @gated = jnode
        js, needs = with_needs { emit_jsx_vnode(jnode) }
        @needs.choices << [[:allowed, perm], needs.to_a, [[], [], []]] unless needs.empty?
        js
      ensure
        @gated = saved
      end

      def emit_permission_attr_js(attr)
        case attr.kind
        when :string then JSON.generate(attr.value)
        when :expr then with_code(attr, attr.code_line || attr.line) { emit_expr(Prism.parse(attr.value).value) }
        else '""'
        end
      end

      def emit_inline_vnode_handler(node, default_param)
        prev_async = @needs_async
        prev_markup = @markup
        @needs_async = false
        @markup = false

        if (bname = bare_ident_name(node))
          if @call_runners.key?(bname)
            @used_modules["call"] = true
            @needs_async = prev_async
            @markup = prev_markup
            return "(s, p, #{default_param}) => s.__call(#{@call_runners[bname]})"
          elsif local_handler?(bname)
            @needs_async = prev_async
            @markup = prev_markup
            return emit_local_handler(bname, default_param)[:code]
          end
        end

        lambda_params = nil
        stmts = nil
        if node.is_a?(Prism::LambdaNode)
          lambda_params = node.parameters
          stmts = body_statements(node.body)
        elsif node.is_a?(Prism::CallNode) && node.receiver.nil? && %i[lambda proc].include?(node.name) && node.block
          lambda_params = node.block.parameters
          stmts = body_statements(node.block.body)
        end

        saved = @locals.dup
        code = if stmts
                 names, prologue, js_params = function_params(lambda_params)
                 p_list = js_params.empty? ? default_event_param(default_param, stmts) : js_params.join(", ")
                 body = in_frame(:fn) { prologue + on_event { emit_body(stmts, params: names, return_last: default_param == "el") } }
                 prefix = @needs_async ? "async " : ""
                 "#{prefix}(s, p, #{p_list}) => { #{body} }"
               else
                 param = default_event_param(default_param)
                 body = in_frame(:fn) { on_event { emit_body([node], return_last: default_param == "el") } }
                 prefix = @needs_async ? "async " : ""
                 "#{prefix}(s, p, #{param}) => { #{body} }"
               end
        @locals = saved

        @needs_async = prev_async
        @markup = prev_markup
        code
      end

      # The handler's own event (e) or element (el, in onMount), when it doesn't name its parameter: `e` and `el` in
      # its body are that, unless the code around has a local of that name (a list's |e|), which they are, as in Ruby
      # A body that assigns its own local of that name (`e = 0`) keeps it as a local too.
      def default_event_param(name, body = nil)
        return "__ev" if @locals[name] || @state_vars[name] || @prop_vars[name]
        return "__ev" if body && Array(body).any? { |n| assigns_local?(n, name) }
        @locals[name] = true
        jsid(name)
      end

      def assigns_local?(node, name)
        return false unless node.respond_to?(:compact_child_nodes)
        return false if node.is_a?(Prism::DefNode)
        if node.respond_to?(:name) && node.name.to_s == name &&
           node.class.name.to_s.match?(/LocalVariable(Write|OperatorWrite|AndWrite|OrWrite|Target)Node\z/)
          return true
        end
        node.compact_child_nodes.any? { |c| assigns_local?(c, name) }
      end

      def emit_var_ref(name)
        return jsid(name) if @locals[name]
        return state_ref(name) if @state_vars[name]
        return prop_read(name) if @prop_vars[name]
        @locals[name] = true
        jsid(name)
      end

      def emit_var_read(name, node = nil)
        return jsid(name) if @locals[name]
        return state_ref(name) if @state_vars[name]
        if (value = @env[name]) && readable?(value)
          return emit_local(value, node)
        end
        if @derived_vars.key?(name)
          return with_base(1) { "(#{emit_expr(@derived_vars[name])})" }
        end
        return prop_read(name) if @prop_vars[name]
        if @call_runners.key?(name)
          @used_modules["call"] = true
          return "(...__a) => s.__call(#{@call_runners[name]}, ...__a)"
        end
        return name if BROWSER_OBJECTS.include?(name)
        unknown_name!(node, name)
      end

      def unknown_name!(node, name)
        if @unavailable_fns.key?(name)
          unsupported!(node, "#{name}() can't run in the browser (#{@unavailable_fns[name]}), and this code runs there")
        elsif @server_fns[name]
          unsupported!(node, "#{name}() is a server function: markup that updates in the browser can't wait for " \
                             "it. Call it from an event handler and keep the result in state, or use call()")
        end
        unsupported!(node, "#{name} isn't available in the browser: it isn't state, a prop, a block or lambda " \
                           "parameter, a local of this code, or a pure helper of this file. Make it state(...), " \
                           "or compute it where it is used (a server function must be in the same file as the handler " \
                           "that calls it)")
      end

      def emit_var_write(name, val_node)
        val = emit_expr(val_node)
        if @state_vars[name] && !@locals[name]
          "(#{state_ref(name)} = #{val})"
        else
          @locals[name] = true
          "(#{jsid(name)} = #{val})"
        end
      end

      def emit_var_op_write(name, op, val_node)
        ref = emit_var_ref(name)
        val = emit_expr(val_node)
        if op == "+"
          # `count += 1` and `str += "a"`: JS's += does both; `list += [x]` (an array) needs Ruby's +
          return "(#{ref} += #{val})" if plain_operand?(val_node)
          use_rb("plus")
          "(#{ref} = __pe.rb.plus(#{ref}, #{val}))"
        elsif op == "-" && !plain_operand?(val_node)
          use_rb("minus")
          "(#{ref} = __pe.rb.minus(#{ref}, #{val}))"
        elsif op == "%"
          use_rb("mod")
          "(#{ref} = __pe.rb.mod(#{ref}, #{val}))"
        elsif op == "*" && !numeric_literal?(val_node)
          use_rb("mul")
          "(#{ref} = __pe.rb.mul(#{ref}, #{val}))"
        elsif op == "<<"
          use_rb("push")
          "(#{ref} = __pe.rb.push(#{ref}, #{val}))"
        elsif %w[- * /].include?(op)
          "(#{ref} #{op}= #{val})"
        elsif op == "**"
          "(#{ref} = (#{ref} ** #{val}))"
        else
          unsupported!(val_node, "the operator #{op}= isn't supported in the browser")
        end
      end

      # h[k] += 1, h[k] ||= [], h[k] &&= x
      def emit_index_op_write(node)
        args = node.arguments&.arguments || []
        unsupported!(node, "only h[key] op= value is supported in the browser") unless args.length == 1
        o = fresh("__o")
        k = fresh("__k")
        cur = "__pe.rb.at(#{o}, #{k})"
        use_rb("at")
        use_rb("aset")
        val = emit_expr(node.value)
        newval = case node
                 when Prism::IndexOrWriteNode
                   use_rb("truthy")
                   return "((#{o}, #{k}) => { const __c = #{cur}; return __pe.rb.truthy(__c) ? __c : __pe.rb.aset(#{o}, #{k}, #{val}); })(#{emit_expr(node.receiver)}, #{emit_expr(args.first)})"
                 when Prism::IndexAndWriteNode
                   use_rb("truthy")
                   return "((#{o}, #{k}) => { const __c = #{cur}; return __pe.rb.truthy(__c) ? __pe.rb.aset(#{o}, #{k}, #{val}) : __c; })(#{emit_expr(node.receiver)}, #{emit_expr(args.first)})"
                 else
                   binary_js(prism_op_write_operator(node).to_s, cur, val, nil, node.value, node)
                 end
        "((#{o}, #{k}) => __pe.rb.aset(#{o}, #{k}, #{newval}))(#{emit_expr(node.receiver)}, #{emit_expr(args.first)})"
      end

      def emit_interpolated_string(node)
        parts = node.parts.map do |part|
          case part
          when Prism::StringNode
            JSON.generate(part.unescaped)
          when Prism::EmbeddedStatementsNode
            use_rb("str")
            "__pe.rb.str(#{part.statements ? emit_expr(part.statements) : 'null'})"
          else
            unsupported!(part, "#{describe(part)} can't be interpolated in the browser")
          end
        end
        return '""' if parts.empty?
        "(#{parts.join(' + ')})"
      end

      # Arguments or array elements: *list spreads
      def emit_args(nodes)
        nodes.map do |el|
          if el.is_a?(Prism::SplatNode)
            "...#{emit_expr(el.expression)}"
          elsif el.is_a?(Prism::BlockArgumentNode)
            unsupported!(el, "&block here isn't supported in the browser")
          else
            emit_expr(el)
          end
        end.join(", ")
      end

      # A hash literal. A Ruby hash keeps its keys in the order written, but a JS object literal lists integer-like
      # keys first ({ "b" => 1, "10" => 2 } would loop as 10, b), and a {...spread} copies keys in that JS order. So
      # a literal stays a JS object literal only when its keys are written out and JS keeps their order (most
      # literals); one with keys out of JS's order, computed keys or **splats is built by __pe.rb.hash in order.
      def emit_hash(node)
        keys = node.elements.map { |el| el.is_a?(Prism::AssocNode) ? literal_key(el.key) : nil }
        if keys.all? && js_keeps_order?(keys)
          pairs = node.elements.each_with_index.map { |el, i| "#{JSON.generate(keys[i])}: #{emit_expr(el.value)}" }
          return "({ #{pairs.join(', ')} })"
        end

        use_rb("hash")
        parts = []
        node.elements.each do |el|
          if el.is_a?(Prism::AssocSplatNode)
            parts << emit_expr(el.value)
          else
            pair = "[#{emit_hash_key(el.key)}, #{emit_expr(el.value)}]"
            if parts.last.is_a?(Array) then parts.last << pair else parts << [pair] end
          end
        end
        "__pe.rb.hash(#{parts.map { |p| p.is_a?(Array) ? "[#{p.join(', ')}]" : p }.join(', ')})"
      end

      # The key a literal hash key is in the browser (a string, as JSON makes it), or nil for a computed one
      def literal_key(key)
        case key
        when Prism::SymbolNode, Prism::StringNode then key.unescaped
        when Prism::IntegerNode then key.value.to_s
        end
      end

      def emit_hash_key(key)
        k = literal_key(key)
        k ? JSON.generate(k) : emit_expr(key)
      end

      # Whether a JS object literal with these keys lists them as written: its integer-like keys come first in
      # ascending order, and a key given twice keeps its first place (as in Ruby). '__proto__' would set the
      # object's prototype in a literal, so it is never written as one.
      def js_keeps_order?(keys)
        return false if keys.include?("__proto__")
        written = keys.uniq
        index = written.select { |k| k.match?(JS_INDEX_KEY) && k.to_i < 4_294_967_295 }
        written == index.sort_by(&:to_i) + (written - index)
      end

      def emit_if_expr(node)
        if (test = server_test(node.predicate))
          rest = prism_subsequent(node)
          rest = rest.statements if rest.is_a?(Prism::ElseNode)
          return emit_choice(test, -> { emit_expr(node.statements) }, -> { emit_expr(rest) })
        end
        use_rb("truthy")
        pred = emit_expr(node.predicate)
        rest = lambda do
          case prism_subsequent(node)
          when Prism::IfNode
            emit_if_expr(prism_subsequent(node))
          when Prism::ElseNode
            prism_subsequent(node).statements ? emit_expr(prism_subsequent(node).statements) : "null"
          else
            "null"
          end
        end
        cons, alt = emit_sides(node.predicate, -> { node.statements ? emit_expr(node.statements) : "null" }, rest)
        "(__pe.rb.truthy(#{pred}) ? (#{cons}) : (#{alt}))"
      end

      def emit_if_stmt(node, as_return: false)
        emit_if_either(
          node.predicate,
          lambda {
            if node.statements
              emit_statements(node.statements.body, return_last: as_return)
            else
              as_return ? "return null;" : ""
            end
          },
          lambda {
            case prism_subsequent(node)
            when Prism::IfNode
              " else #{emit_if_stmt(prism_subsequent(node), as_return: as_return)}"
            when Prism::ElseNode
              els = prism_subsequent(node)
              stmts = if els.statements
                        emit_statements(els.statements.body, return_last: as_return)
                      else
                        as_return ? "return null;" : ""
                      end
              " else { #{stmts} }"
            else
              as_return ? " else { return null; }" : ""
            end
          }
        )
      end

      # A `when` value against the case's subject in v: Ruby's === (a range covers it, a regex matches it, a class
      # is its type), else ==
      def when_test(cond, v)
        case cond
        when Prism::RangeNode
          lo = cond.left ? "#{v} >= #{emit_expr(cond.left)}" : "true"
          hi = cond.right ? "#{v} #{cond.exclude_end? ? '<' : '<='} #{emit_expr(cond.right)}" : "true"
          "(typeof #{v} === typeof #{emit_expr(cond.left || cond.right)} && #{lo} && #{hi})"
        when Prism::RegularExpressionNode, Prism::InterpolatedRegularExpressionNode
          "(typeof #{v} === 'string' && #{emit_expr(cond)}.test(#{v}))"
        when Prism::ConstantReadNode, Prism::ConstantPathNode
          type_test(cond, v)
        when Prism::SplatNode
          use_rb("include")
          "__pe.rb.include(#{emit_expr(cond.expression)}, #{v})"
        else
          if scalar_literal?(cond)
            "(#{v} === (#{emit_expr(cond)}))"
          else
            use_rb("eq")
            "__pe.rb.eq(#{v}, #{emit_expr(cond)})"
          end
        end
      end

      # x.is_a?(String), when Integer: the class's test in JavaScript
      def type_test(const_node, v)
        name = const_node.slice.to_s.delete_prefix("::")
        case name
        when "String", "Symbol" then "(typeof #{v} === 'string')"
        when "Integer" then "Number.isInteger(#{v})"
        when "Float" then "(typeof #{v} === 'number' && !Number.isInteger(#{v}))"
        when "Numeric" then "(typeof #{v} === 'number')"
        when "Array" then "Array.isArray(#{v})"
        when "Hash" then "(#{v} !== null && typeof #{v} === 'object' && !Array.isArray(#{v}))"
        when "NilClass" then "(#{v} === null || #{v} === undefined)"
        when "TrueClass" then "(#{v} === true)"
        when "FalseClass" then "(#{v} === false)"
        when "Proc" then "(typeof #{v} === 'function')"
        when "Object", "BasicObject" then "true"
        else
          unsupported!(const_node, "#{name} isn't a type the browser knows: use String, Symbol, Integer, Float, " \
                                   "Numeric, Array, Hash, NilClass, TrueClass or FalseClass")
        end
      end

      def emit_case_expr(node)
        case_in!(node)
        if (tests = server_case(node))
          step = lambda do |list|
            next emit_expr(prism_else(node)&.statements) if list.empty?
            test, when_node = list.first
            emit_choice(test, -> { emit_expr(when_node.statements) }, -> { step.call(list.drop(1)) })
          end
          return step.call(tests)
        end
        iife { emit_case_stmt(node, as_return: true) }
      end

      # The conditions of a case the server decides, or a part of them (else nil)
      def server_case(node)
        return nil unless can_decide?
        tests = @flow.case_tests(node, @stmt, owner: @owner, blocked: @locals, block: repeats?, reach: @reach, early: true)
        tests.any? { |t, _| @flow.partly_decided?(t) } ? tests : nil
      end

      def emit_case_stmt(node, as_return: false)
        case_in!(node)
        if (tests = server_case(node))
          empty = as_return ? "return null;" : ""
          step = lambda do |list|
            next emit_branch_body(prism_else(node)&.statements, as_return, empty) if list.empty?
            test, when_node = list.first
            js, code = emit_test(test, nil)
            yes_js, yes = with_needs { emit_branch_body(when_node.statements, as_return, empty) }
            no_js, no = with_needs { step.call(list.drop(1)) }
            @needs.choices << [code, yes.to_a, no.to_a]
            "if (#{js}) { #{yes_js} } else { #{no_js} }"
          end
          return step.call(tests)
        end
        v = node.predicate ? fresh("__v") : nil
        needs = []
        branches = node.conditions.map do |when_node|
          conds = when_node.conditions.map do |c|
            if v
              when_test(c, v)
            else
              use_rb("truthy")
              "__pe.rb.truthy(#{emit_expr(c)})"
            end
          end
          body, body_needs = with_needs { emit_branch_body(when_node.statements, as_return, as_return ? "return null;" : "") }
          needs << [can_decide? ? when_code(when_node, node.predicate) : [:js, NOTHING], body_needs]
          "if (#{conds.join(' || ')}) { #{body} }"
        end
        els = prism_else(node)
        tail, rest = with_needs do
          if els&.statements
            " else { #{emit_statements(els.statements.body, return_last: as_return)} }"
          elsif as_return
            " else { return null; }"
          else
            ""
          end
        end
        needs.reverse_each { |code, body| rest = Needs.new.tap { |n| n.choices << [code, body.to_a, rest.to_a] } }
        add_needs(rest)
        chain = branches.empty? ? tail.sub(/\A else /, "") : branches.join(" else ") + tail
        v ? "{ const #{v} = #{emit_expr(node.predicate)}; #{chain} }" : "{ #{chain} }"
      end

      def when_code(when_node, subject)
        return state_code(Flow::Js.new(when_node, subject), nil) if subject
        asked = when_node.conditions.map { |c| state_code(condition(c, false), nil) }
        asked.length == 1 ? asked.first : [:or, *asked]
      end

      def emit_branch_body(statements, as_return, empty)
        statements ? emit_statements(statements.body, return_last: as_return) : empty
      end

      def case_in!(node)
        return unless kind_of_node(node) == "CaseMatchNode"
        unsupported!(node, "case ... in (pattern matching) isn't supported in the browser: use case ... when")
      end

      def emit_while(node, as_return: false)
        use_rb("truthy")
        pred = emit_expr(node.predicate)
        test = node.is_a?(Prism::UntilNode) ? "!__pe.rb.truthy(#{pred})" : "__pe.rb.truthy(#{pred})"
        body = in_frame(:loop) { node.statements ? emit_statements(node.statements.body) : "" }
        begin_modifier = node.respond_to?(:begin_modifier?) && node.begin_modifier?
        loop_js = begin_modifier ? "do { #{body} } while (#{test});" : "while (#{test}) { #{body} }"
        as_return ? "#{loop_js} return null;" : loop_js
      end

      # for x in list / for k, v in hash: the variables are the method's own, as in Ruby
      def emit_for(node, as_return: false)
        use_rb("iter")
        coll = fresh("__c")
        target = assign_target(node.index)
        body = in_frame(:loop) { node.statements ? emit_statements(node.statements.body) : "" }
        loop_js = "const #{coll} = #{emit_expr(node.collection)}; for (#{target} of __pe.rb.iter(#{coll})) { #{body} }"
        "{ #{loop_js}#{as_return ? " return #{coll};" : ''} }"
      end

      # A target of an assignment, a for loop or a destructuring: a local (declared already), state, or [a, b]
      def assign_target(node)
        case node
        when Prism::LocalVariableTargetNode
          name = node.name.to_s
          if @state_vars[name] && !@locals[name]
            state_ref(name)
          else
            @locals[name] = true
            jsid(name)
          end
        when Prism::MultiTargetNode
          parts = multi_parts(node).map do |t|
            if t.is_a?(Prism::SplatNode)
              t.expression ? "...#{assign_target(t.expression)}" : "...#{fresh('__rest')}"
            else
              "#{assign_target(t)} = null"
            end
          end
          "[#{parts.join(', ')}]"
        when Prism::SplatNode
          node.expression ? "...#{assign_target(node.expression)}" : "...#{fresh('__rest')}"
        else
          unsupported!(node, "#{describe(node)} can't be assigned to in the browser")
        end
      end

      # A multiple assignment's or a nested target's parts in order (lefts, *rest, rights)
      def multi_parts(node)
        return node.targets if node.respond_to?(:targets) && !node.respond_to?(:lefts)
        parts = node.lefts.dup
        rest = node.rest
        parts << rest if rest && !kind_of_node(rest).start_with?("ImplicitRest")
        parts.concat(node.rights) if node.respond_to?(:rights)
        parts
      end

      # a, b = b, a (a swap: every value is read first), a, *rest = list, (x, y), z = ..., a[0], a[1] = ...
      def emit_multi_write(node, as_return: false)
        value = node.value
        rhs = if value.is_a?(Prism::ArrayNode) && value.opening_loc.nil?
                "[#{emit_args(value.elements)}]"
              else
                use_rb("to_ary")
                "__pe.rb.to_ary(#{emit_expr(value)})"
              end
        tmp = fresh("__m")
        "{ const #{tmp} = #{rhs}; #{destructure(node, tmp)}#{as_return ? " return #{tmp};" : ''} }"
      end

      # Statements that set each target of a multiple assignment from the list in `list` (Ruby's rules: missing
      # values are nil, *rest takes what the others leave)
      def destructure(node, list)
        lefts = node.respond_to?(:lefts) ? node.lefts : node.targets
        rest = node.respond_to?(:rest) ? node.rest : nil
        rest = nil if rest && kind_of_node(rest).start_with?("ImplicitRest")
        rights = node.respond_to?(:rights) ? node.rights : []
        out = []
        lefts.each_with_index { |t, i| out << assign_value(t, "(#{list}[#{i}] === undefined ? null : #{list}[#{i}])") }
        start = lefts.length
        tail_at = "Math.max(#{start}, #{list}.length - #{rights.length})"
        if rest.is_a?(Prism::SplatNode) && rest.expression
          out << assign_value(rest.expression, "#{list}.slice(#{start}, #{tail_at})")
        end
        rights.each_with_index do |t, j|
          out << assign_value(t, "(#{list}[#{tail_at} + #{j}] === undefined ? null : #{list}[#{tail_at} + #{j}])")
        end
        out.join(" ")
      end

      def assign_value(target, value_js)
        case target
        when Prism::LocalVariableTargetNode
          "#{assign_target(target)} = #{value_js};"
        when Prism::MultiTargetNode
          use_rb("to_ary")
          inner = fresh("__m")
          "{ const #{inner} = __pe.rb.to_ary(#{value_js}); #{destructure(target, inner)} }"
        else
          kind = kind_of_node(target)
          if kind == "IndexTargetNode"
            args = target.arguments&.arguments || []
            unsupported!(target, "x[a, b] = ... isn't supported in the browser") unless args.length == 1
            use_rb("aset")
            "__pe.rb.aset(#{emit_expr(target.receiver)}, #{emit_expr(args.first)}, #{value_js});"
          elsif kind == "CallTargetNode"
            "#{emit_expr(target.receiver)}.#{target.name.to_s.chomp('=')} = #{value_js};"
          else
            unsupported!(target, "#{describe(target)} can't be assigned to in the browser")
          end
        end
      end

      def emit_begin_stmt(node, as_return: false)
        try_body = node.statements ? emit_statements(node.statements.body, return_last: as_return && !node.else_clause) : ""
        if node.else_clause
          # begin ... rescue ... else ... end: the else runs when nothing was raised
          ok = fresh("__ok")
          else_body = node.else_clause.statements ? emit_statements(node.else_clause.statements.body, return_last: as_return) : ""
          try_body = "#{try_body} #{ok} = true;"
          inner = emit_begin_rescue(node, try_body, as_return)
          return "{ let #{ok} = false; #{inner} if (#{ok}) { #{else_body} } }"
        end
        emit_begin_rescue(node, try_body, as_return)
      end

      def emit_begin_rescue(node, try_body, as_return)
        catch_part = ""
        if (rc = node.rescue_clause)
          err = fresh("__err")
          clauses = []
          while rc
            clauses << rc
            rc = prism_next_rescue(rc)
          end
          chain = clauses.map do |clause|
            test = rescue_test(clause, err)
            saved = @locals.dup
            bind = ""
            if clause.reference.is_a?(Prism::LocalVariableTargetNode)
              name = clause.reference.name.to_s
              @locals[name] = true
              bind = "#{jsid(name)} = #{err}; "
            elsif clause.reference
              unsupported!(clause.reference, "rescue => can only name a local variable in the browser")
            end
            @rescue_vars.push(err)
            body = clause.statements ? emit_statements(clause.statements.body, return_last: as_return) : (as_return ? "return null;" : "")
            @rescue_vars.pop
            @locals = saved.merge(@locals.select { |k, _| saved.key?(k) || clause.reference&.name.to_s == k })
            "if (#{test}) { #{bind}#{body} }"
          end
          catch_part = " catch (#{err}) { #{chain.join(' else ')} else { throw #{err}; } }"
        end
        ensure_part = ""
        if (ec = node.ensure_clause)
          ec_body = ec.statements ? emit_statements(ec.statements.body) : ""
          ensure_part = " finally { #{ec_body} }"
        end
        return "{ #{try_body} #{ensure_part.sub(/\A finally /, '')} }" if catch_part.empty? && ensure_part.empty?
        "try { #{try_body} }#{catch_part}#{ensure_part}"
      end

      # What a rescue clause catches, as a test of the caught error
      def rescue_test(clause, err)
        exceptions = clause.exceptions || []
        return "true" if exceptions.empty?
        tests = exceptions.map do |ex|
          name = ex.respond_to?(:slice) ? ex.slice.to_s.delete_prefix("::") : ""
          unless ex.is_a?(Prism::ConstantReadNode) || ex.is_a?(Prism::ConstantPathNode)
            unsupported!(ex, "rescue takes error classes in the browser, not #{describe(ex)}")
          end
          # Another class (one of the app's own) catches what browser code raised as it: raise MyError, "..."
          template = RESCUE_CLASSES[name] || "(%s.rbClass === #{JSON.generate(name.split('::').last)})"
          template.gsub("%s", err)
        end
        tests.include?("true") ? "true" : "(#{tests.join(' || ')})"
      end

      # A lambda's, block's or method's statements. A `do ... rescue/ensure ... end` body (no begin) is a BeginNode:
      # it is one statement, which emit_body turns into try/catch, never an empty body.
      def body_statements(body)
        case body
        when Prism::StatementsNode then body.body
        when nil then []
        else [body]
        end
      end

      public :body_statements

      def emit_lambda(node)
        check_computed!(node)
        saved = @locals.dup
        names, prologue, js_params = function_params(node.parameters)
        stmts = body_statements(node.body)
        prev_async = @needs_async
        prev_markup = @markup
        @needs_async = false
        @markup = false
        body = in_frame(:fn) { prologue + on_event { emit_body(stmts, params: names, return_last: true) } }
        was_async = @needs_async
        @needs_async = prev_async
        @markup = prev_markup
        @locals = saved
        "#{was_async ? 'async ' : ''}(#{js_params.join(', ')}) => { #{body} }"
      end

      # A lambda's or a method's parameters: [names, prologue]. Required and optional ones (a default fills in a
      # missing argument) and *rest; keyword parameters aren't supported in the browser.
      def function_params(params_node)
        inner = params_node.respond_to?(:parameters) ? params_node.parameters : params_node
        return [[], "", []] unless inner
        names = []
        js = []
        prologue = +""
        inner.requireds.each do |p|
          unsupported!(p, "a destructuring parameter isn't supported here in the browser") unless p.respond_to?(:name)
          names << p.name.to_s
          js << jsid(p.name)
          @locals[p.name.to_s] = true
        end
        inner.optionals.each do |p|
          names << p.name.to_s
          js << jsid(p.name)
          @locals[p.name.to_s] = true
          prologue << "if (#{jsid(p.name)} === undefined) #{jsid(p.name)} = #{emit_expr(p.value)}; "
        end
        if inner.rest.respond_to?(:name) && inner.rest.name
          names << inner.rest.name.to_s
          js << "...#{jsid(inner.rest.name)}"
        end
        unless Array(inner.keywords).empty? && inner.keyword_rest.nil? && (!inner.respond_to?(:posts) || inner.posts.empty?)
          unsupported!(inner, "keyword and trailing parameters aren't supported in the browser")
        end
        [names, prologue, js]
      end

      # A block's parameters, Ruby's way: { code: arrow params, bind: statements that set them, names: [locals] }.
      # One parameter gets the first value yielded; two or more (or |(a, b)|) take one yielded array apart.
      def block_params(params_node)
        inner = params_node.respond_to?(:parameters) ? params_node.parameters : params_node
        kind = params_node ? kind_of_node(params_node) : nil
        if kind == "NumberedParametersNode"
          names = (1..params_node.maximum).map { |i| "_#{i}" }
          return block_bind(names.map { |n| [n, nil] }, names, multi: names.length > 1)
        end
        if kind == "ItParametersNode"
          @locals["it"] = true
          return { params: "it", bind: "", names: ["it"] }
        end
        return { params: "", bind: "", names: [] } unless inner

        unless Array(inner.keywords).empty? && inner.keyword_rest.nil? && inner.block.nil?
          unsupported!(inner, "keyword and &block parameters of a block aren't supported in the browser")
        end
        entries = []
        names = []
        inner.requireds.each do |p|
          if kind_of_node(p) == "MultiTargetNode"
            entries << [p, nil]
            collect_target_names(p, names)
          else
            entries << [p.name.to_s, nil]
            names << p.name.to_s
          end
        end
        inner.optionals.each do |p|
          entries << [p.name.to_s, p.value]
          names << p.name.to_s
        end
        rest = inner.rest
        has_rest = rest && kind_of_node(rest) == "RestParameterNode"
        if has_rest
          entries << ["...#{rest.name || fresh('__rest')}", nil]
          names << rest.name.to_s if rest.name
        end
        inner.posts.each do |p|
          entries << [p.respond_to?(:name) ? p.name.to_s : p, nil]
          names << p.name.to_s if p.respond_to?(:name)
        end
        # Block-local variables: |x; tmp|
        if params_node.respond_to?(:locals)
          Array(params_node.locals).each { |l| names << l.name.to_s }
        end
        multi = entries.length > 1 || has_rest || (rest && kind_of_node(rest) == "ImplicitRestNode") ||
                (entries.length == 1 && entries.first.first.is_a?(Prism::Node))
        block_bind(entries, names, multi: multi)
      end

      def collect_target_names(node, names)
        multi_parts(node).each do |t|
          case t
          when Prism::MultiTargetNode then collect_target_names(t, names)
          when Prism::SplatNode then names << t.expression.name.to_s if t.expression.respond_to?(:name)
          else names << t.name.to_s if t.respond_to?(:name)
          end
        end
      end

      # The pattern a destructuring parameter (|(a, b)|) is in JavaScript
      def param_pattern(node)
        parts = multi_parts(node).map do |t|
          case t
          when Prism::MultiTargetNode then "#{param_pattern(t)} = []"
          when Prism::SplatNode then t.expression ? "...#{jsid(t.expression.name)}" : "...#{fresh('__rest')}"
          else "#{jsid(t.name)} = null"
          end
        end
        "[#{parts.join(', ')}]"
      end

      def block_bind(entries, names, multi:)
        names.each { |n| @locals[n] = true }
        defaults = entries.filter_map { |name, default| "if (#{jsid(name)} === null) #{jsid(name)} = #{emit_expr(default)}; " if default }.join
        if !multi && entries.length == 1 && !entries.first.first.is_a?(Prism::Node)
          return { params: jsid(entries.first.first), bind: defaults.sub("=== null", "=== undefined"), names: names }
        end
        return { params: "", bind: "", names: names } if entries.empty?
        use_rb("yargs")
        pattern = entries.map do |name, _|
          if name.is_a?(Prism::Node)
            "#{param_pattern(name)} = []"
          elsif name.start_with?("...")
            "...#{jsid(name.delete_prefix('...'))}"
          else
            "#{jsid(name)} = null"
          end
        end
        { params: "...__y", bind: "let [#{pattern.join(', ')}] = __pe.rb.yargs(__y); #{defaults}", names: names }
      end

      # A block passed to a helper, as an arrow function. It can't wait for a server call (a JS callback isn't
      # awaited), and break can't leave the helper.
      def emit_block_as_arrow(block_node)
        saved = @locals.dup
        prev_async = @needs_async
        @needs_async = false
        bp = block_params(block_node.parameters)
        stmts = body_statements(block_node.body)
        js = in_frame(:block) do
          concise = stmts.length == 1 && bp[:bind].empty? && expression_node?(stmts.first) && hoisted_locals(stmts).empty?
          if concise
            "(#{bp[:params]}) => (#{emit_expr(stmts.first)})"
          else
            "(#{bp[:params]}) => { #{bp[:bind]}#{emit_body(stmts, params: bp[:names], return_last: true)} }"
          end
        end
        if @needs_async
          unsupported!(block_node, "a server function or call() can't be awaited inside a block in the browser: " \
                                   "call it once with the whole list, or use a while loop")
        end
        @needs_async = prev_async
        @locals = saved
        js
      end

      # A block's statements as the body of a loop: its parameters bound from __y (the values yielded)
      def emit_block_body_stmts(block_node, yielded = nil)
        bp = block_params(block_node&.parameters)
        stmts = body_statements(block_node.body)
        bind = if bp[:params] == "...__y"
                 bp[:bind]
               elsif bp[:params].empty?
                 ""
               else
                 "let #{bp[:params]} = #{yielded}[0]; #{bp[:bind]}"
               end
        bind = bind.sub("= __pe.rb.yargs(__y)", "= __pe.rb.yargs(#{yielded})") if yielded
        "#{bind}#{emit_body(stmts, params: bp[:names])}"
      end

      def expression_node?(node)
        !(node.is_a?(Prism::ReturnNode) || node.is_a?(Prism::NextNode) || node.is_a?(Prism::BreakNode) ||
          node.is_a?(Prism::LocalVariableWriteNode) || node.is_a?(Prism::WhileNode) || node.is_a?(Prism::UntilNode) ||
          node.is_a?(Prism::ForNode) || node.is_a?(Prism::MultiWriteNode) || node.is_a?(Prism::IfNode) ||
          node.is_a?(Prism::UnlessNode) || node.is_a?(Prism::CaseNode) || node.is_a?(Prism::BeginNode) ||
          (node.is_a?(Prism::CallNode) && (loop_call?(node) || (node.receiver.nil? && node.name == :loop))))
      end

      def loop_call?(node)
        node.is_a?(Prism::CallNode) && node.receiver && LOOP_METHODS.include?(node.name.to_s) &&
          node.block.is_a?(Prism::BlockNode) && !dom_receiver?(node.receiver)
      end

      # list.each { |x| ... } (and each_pair, each_with_index, times, upto, downto) as a statement: a for loop, so
      # next and break work as in Ruby
      def emit_each_loop(node, as_return: false)
        m = node.name.to_s
        args = node.arguments&.arguments || []
        coll = fresh("__c")
        y = fresh("__y")
        use_rb("iter")
        recv = emit_expr(node.receiver)
        source = case m
                 when "each", "each_pair"
                   "__pe.rb.iter(#{coll}).map((v) => [v])"
                 when "each_with_index"
                   "__pe.rb.iter(#{coll}).map((v, i) => [v, i])"
                 when "times"
                   use_rb("range")
                   "__pe.rb.range(0, #{coll}, true).map((i) => [i])"
                 when "upto"
                   use_rb("range")
                   "__pe.rb.range(#{coll}, #{emit_expr(args.first)}, false).map((i) => [i])"
                 when "downto"
                   use_rb("range")
                   "__pe.rb.range(#{emit_expr(args.first)}, #{coll}, false).reverse().map((i) => [i])"
                 end
        body = in_frame(:loop) do
          saved = @locals.dup
          js = emit_block_body_stmts(node.block, y)
          @locals = saved.merge(@locals.reject { |k, _| !saved.key?(k) && !hoisted_outside?(k) })
          js
        end
        "{ const #{coll} = #{recv}; for (const #{y} of #{source}) { #{body} }#{as_return ? " return #{coll};" : ''} }"
      end

      def hoisted_outside?(_name)
        false
      end

      def emit_call(node)
        m = node.name.to_s
        args = node.arguments&.arguments || []

        # 0. Embedded JSX placeholder `__lyn_jsx__(id)`
        if node.receiver.nil? && m == "__lyn_jsx__"
          id = args.first.value
          return emit_jsx_vnode(@jsx_nodes[id])
        end

        # x&.y: nil stays nil
        if node.respond_to?(:safe_navigation?) && node.safe_navigation? && node.receiver &&
           !@recv_override.key?(node.receiver.object_id)
          t = fresh("__sn")
          recv_js = emit_expr(node.receiver)
          @recv_override[node.receiver.object_id] = t
          begin
            inner = emit_call(node)
          ensure
            @recv_override.delete(node.receiver.object_id)
          end
          return "((#{t}) => #{t} === null || #{t} === undefined ? null : #{inner})(#{recv_js})"
        end

        # 1. Unary operators `!`, `-@`, `+@`
        if node.receiver && args.empty?
          if m == "!"
            use_rb("truthy")
            return "(!__pe.rb.truthy(#{emit_expr(node.receiver)}))"
          elsif m == "-@"
            return "(-(#{emit_expr(node.receiver)}))"
          elsif m == "+@"
            return "(+(#{emit_expr(node.receiver)}))"
          elsif m == "~"
            unsupported!(node, "the ~ operator isn't supported in the browser")
          end
        end

        # 2. Index access `arr[i]`, `str[a, n]`, `str[a..b]` and index assign `arr[i] = v`
        # (own keys only, through rb.at / rb.aset: h["__proto__"] must not reach Object.prototype)
        if node.receiver && m == "[]"
          recv = emit_expr(node.receiver)
          if args.length == 1 && args.first.is_a?(Prism::RangeNode)
            r = args.first
            use_rb("slice_range")
            return "__pe.rb.slice_range(#{recv}, #{emit_expr(r.left)}, #{emit_expr(r.right)}, #{r.exclude_end?})"
          end
          if args.length == 2
            use_rb("slice")
            return "__pe.rb.slice(#{recv}, #{emit_expr(args[0])}, #{emit_expr(args[1])})"
          end
          unsupported!(node, "x[...] takes one index (or a start and a length) in the browser") unless args.length == 1
          use_rb("at")
          return "__pe.rb.at(#{recv}, #{emit_expr(args.first)})"
        end
        if node.receiver && m == "[]="
          unsupported!(node, "x[a, b] = v isn't supported in the browser") unless args.length == 2
          recv = emit_expr(node.receiver)
          use_rb("aset")
          return "__pe.rb.aset(#{recv}, #{emit_expr(args[0])}, #{emit_expr(args[1])})"
        end

        # 3. Binary operators
        if node.receiver && args.length == 1 && (BINARY_OPS.key?(m) || %w[<=> << =~ !~].include?(m))
          if m == "<<" && (ref = assignable_ref(node.receiver))
            use_rb("push")
            return "(#{ref} = __pe.rb.push(#{ref}, #{emit_expr(args.first)}))"
          end
          l = emit_expr(node.receiver)
          r = emit_expr(args.first)
          return binary_js(m, l, r, node.receiver, args.first, node)
        end
        if node.receiver && args.length == 1 && %w[& | ^ >> === eql? equal?].include?(m)
          unsupported!(node, "the #{m} operator isn't supported in the browser#{BOOLEAN_HINTS[m]}")
        end

        # 4. Page.* reactive helpers
        if node.receiver.is_a?(Prism::ConstantReadNode) && node.receiver.name == :Page
          case m
          when "path"
            @used_modules["nav"] = true
            return "location.pathname"
          when "title"
            return "(document.title = #{emit_expr(args.first)})" if args.first
            return "document.title"
          when "head"
            return "__lyn.head(#{emit_expr(args.first)})"
          when "redirect"
            return "__lyn.navigate(#{emit_expr(args.first)}, { replace: true })"
          end
          unsupported!(node, "Page.#{m} isn't available in the browser")
        end

        # 4b. Permissions.allowed?("key") / Lyn::Permissions.allowed?("key")
        if (m == "allowed?" || m == "allowed") && permissions_receiver?(node.receiver)
          use_rb("is_allowed")
          arg_js = args.first ? emit_expr(args.first) : '""'
          return "__pe.rb.is_allowed(#{arg_js})"
        end

        # 4c. JSON in and out keeps each hash's key order, which JSON.parse and JSON.stringify lose for integer-like
        # keys ("10", "2"): JSON.generate / JSON.stringify become __pe.php.json and JSON.parse __pe.php.parseJson
        if json_receiver?(node.receiver) && (json = emit_json_call(m, args))
          return json
        end

        # 5. `navigate(url, shallow: ..., replace: ..., reload: ..., title: ...)`
        if node.receiver.nil? && m == "navigate"
          @used_modules["nav"] = true
          url_js = args.first ? emit_expr(args.first) : '""'
          opts = args.find { |a| a.is_a?(Prism::KeywordHashNode) }
          opts_js = opts ? emit_hash(opts) : "{}"
          return "__lyn.navigate(#{url_js}, #{opts_js})"
        end

        # 6. Receiverless calls: call() runner, local handler, server function, browser helper, or free stdlib
        return emit_receiverless_call(node, m, args) if node.receiver.nil?

        # 7. Calling `.call(...)` / `.(...)` on a call() runner, a local handler, or a lambda
        if m == "call"
          vname = bare_ident_name(node.receiver)
          if vname && @call_runners.key?(vname)
            no_server_in_markup!(node, vname)
            @used_modules["call"] = true
            @needs_async = true
            js_args = args.map { |a| emit_expr(a) }
            return "await s.__call(#{[@call_runners[vname], *js_args].join(', ')})"
          elsif vname && local_handler?(vname)
            res = emit_local_handler(vname, "e")
            js_args = args.map { |a| emit_expr(a) }
            call_args = ["s", "p", *js_args].join(", ")
            return res[:async] ? "await (#{res[:code]})(#{call_args})" : "(#{res[:code]})(#{call_args})"
          elsif !dom_receiver?(node.receiver)
            return "(#{emit_expr(node.receiver)})(#{emit_args(args)})"
          end
        end

        # 8. `ClassName.new(...)` -> `new ClassName(...)` for browser classes (URLSearchParams, FormData, Date, etc.)
        if m == "new" && node.receiver.is_a?(Prism::ConstantReadNode) && BROWSER_GLOBALS.include?(node.receiver.name.to_s)
          return "new #{node.receiver.name}(#{emit_args(args)})"
        end
        if node.receiver.is_a?(Prism::ConstantReadNode) || node.receiver.is_a?(Prism::ConstantPathNode)
          cname = node.receiver.slice.to_s
          unless BROWSER_GLOBALS.include?(cname) && !(@folded && BROWSER_STATICS[cname]&.none?(m))
            unsupported!(node, "#{cname}.#{m} isn't available in the browser: compute it on the server, or use a " \
                               "browser object (Math, Date, JSON, ...)")
          end
        end

        # 9. list.map.with_index(1) { |x, i| ... }, list.each.with_index { ... }
        if m == "with_index" || (m == "each_with_index" && node.receiver.is_a?(Prism::CallNode) &&
                                  WITH_INDEX_KINDS.include?(node.receiver.name.to_s) && node.receiver.block.nil? &&
                                  node.receiver.receiver)
          inner = node.receiver
          if inner.is_a?(Prism::CallNode) && WITH_INDEX_KINDS.include?(inner.name.to_s) && inner.block.nil? && inner.receiver &&
             (inner.arguments.nil? || inner.arguments.arguments.empty?)
            use_rb("with_index")
            fn = node.block.is_a?(Prism::BlockNode) ? emit_block_as_arrow(node.block) : "undefined"
            off = m == "with_index" && args.first ? emit_expr(args.first) : "0"
            return "__pe.rb.with_index(#{JSON.generate(inner.name.to_s)}, #{emit_expr(inner.receiver)}, #{off}, #{fn})"
          end
          unsupported!(node, "with_index only follows map, each, select, reject or flat_map in the browser")
        end

        # 10. Ruby stdlib method mapped to `__pe.rb.<helper>(recv, ...)`. On a value read from the browser
        # (e.target.value.strip, e.key.downcase) too, unless JavaScript has a method of that name (split, slice,
        # length), or it is a browser object's own (Math.round, document.title)
        if METHOD_MAP.key?(m) && (!dom_receiver?(node.receiver) || (!JS_MEMBER_NAMES.include?(m) && !browser_object?(node.receiver)))
          return emit_mapped_call(node, m, args)
        end

        # 10b. Type checks and identities
        if %w[is_a? kind_of? instance_of?].include?(m) && args.length == 1 && !dom_receiver?(node.receiver)
          t = fresh("__x")
          return "((#{t}) => #{type_test(args.first, t)})(#{emit_expr(node.receiver)})"
        end
        if %w[to_sym freeze itself].include?(m) && args.empty? && !dom_receiver?(node.receiver)
          return emit_expr(node.receiver)
        end

        if m.end_with?("?", "!")
          unsupported!(node, "the method #{m} isn't available in the browser (see docs/browser-stdlib.md for the " \
                             "methods that are)")
        end
        unless dom_receiver?(node.receiver)
          if UNSUPPORTED_METHODS.key?(m)
            hint = UNSUPPORTED_METHODS[m]
            unsupported!(node, "the method #{m} isn't available in the browser#{hint ? ": use #{hint} instead" : ''}")
          end
          if node.block.is_a?(Prism::BlockNode)
            unsupported!(node, "the method #{m} with a block isn't available in the browser (see docs/browser-stdlib.md)")
          end
        end

        # 11. Property assignment on DOM object `el.value = ...`
        if m.end_with?("=") && args.length == 1
          prop = m.chomp("=")
          return "(#{emit_expr(node.receiver)}.#{prop} = #{emit_expr(args.first)})"
        end

        # 12. DOM property read vs JS method call (`e.target.value` vs `e.preventDefault()`)
        recv_js = emit_expr(node.receiver)
        if args.empty? && !node.opening_loc && node.block.nil?
          "#{recv_js}.#{m}"
        else
          js_args = [emit_args(args)].reject(&:empty?)
          js_args << emit_block_as_arrow(node.block) if node.block.is_a?(Prism::BlockNode)
          "#{recv_js}.#{m}(#{js_args.join(', ')})"
        end
      end

      def emit_mapped_call(node, m, args)
        helper = METHOD_MAP[m]
        if LOOP_METHODS.include?(m) && node.block.is_a?(Prism::BlockNode) && node.block.body &&
           contains_jsx?(node.block.body) && %w[each each_pair each_with_index].include?(m)
          unsupported!(node, ".#{m} { ... } gives back the list itself, so the markup in its block is never shown: " \
                             "use .#{m == 'each_with_index' ? 'each_with_index.map { |x, i| ... }' : 'map { ... }'}" \
                             "#{m == 'each_with_index' ? ' or .map.with_index { |x, i| ... }' : ''}")
        end
        use_rb(helper)
        recv_js = emit_expr(node.receiver)
        js_args = args.map { |a| a.is_a?(Prism::SymbolNode) && %w[inject reduce].include?(m) ? JSON.generate(a.unescaped) : nil }
        js_args = args.each_with_index.map { |a, i| js_args[i] || emit_expr(a) }
        if node.block.is_a?(Prism::BlockNode)
          js_args << emit_block_as_arrow(node.block)
        elsif node.block.is_a?(Prism::BlockArgumentNode)
          expr = node.block.expression
          if expr.is_a?(Prism::SymbolNode)
            # `items.map(&:upcase)`!
            sym_m = expr.unescaped
            if METHOD_MAP.key?(sym_m)
              use_rb(METHOD_MAP[sym_m])
              js_args << "(__x) => __pe.rb.#{METHOD_MAP[sym_m]}(__x)"
            elsif %w[+ - * /].include?(sym_m) && %w[inject reduce].include?(m)
              js_args << JSON.generate(sym_m)
            else
              js_args << "(__x) => __x[#{JSON.generate(sym_m)}]"
            end
          elsif expr
            js_args << emit_expr(expr)
          end
        end
        "__pe.rb.#{helper}(#{[recv_js, *js_args].join(', ')})"
      end

      def contains_jsx?(node)
        found = false
        walk = lambda do |n|
          next if found || !n.is_a?(Prism::Node)
          if n.is_a?(Prism::CallNode) && n.receiver.nil? && n.name == :__lyn_jsx__
            found = true
            next
          end
          n.compact_child_nodes.each { |c| walk.call(c) }
        end
        walk.call(node)
        found
      end

      def emit_receiverless_call(node, m, args)
        if @call_runners.key?(m)
          no_server_in_markup!(node, m)
          @used_modules["call"] = true
          @needs_async = true
          js_args = args.map { |a| emit_expr(a) }
          return "await s.__call(#{[@call_runners[m], *js_args].join(', ')})"
        end

        if local_handler?(m)
          # Inline call to another local handler (preserving all arguments)
          res = emit_local_handler(m, "e")
          js_args = args.map { |a| emit_expr(a) }
          call_args = ["s", "p", *js_args].join(", ")
          return res[:async] ? "await (#{res[:code]})(#{call_args})" : "(#{res[:code]})(#{call_args})"
        end

        # Bare identifier without parens could be a local / state / prop read that Prism parsed as CallNode
        if args.empty? && !node.opening_loc && node.block.nil? &&
           (@state_vars[m] || @prop_vars[m] || @derived_vars.key?(m) || @locals[m] || readable?(@env[m]))
          return emit_var_read(m, node)
        end

        if @server_fns[m]
          no_server_in_markup!(node, m)
          @used_modules["server"] = true
          @needs_async = true
          return "await __lyn.callServer(#{JSON.generate(m)}, [#{emit_args(args)}])"
        end

        if @browser_fns[m]
          return "__pe.fn.#{m}(#{emit_args(args)})"
        end

        if FREE_RB_FUNCS.key?(m)
          helper = FREE_RB_FUNCS[m]
          use_rb(helper)
          return "__pe.rb.#{helper}(#{emit_args(args)})"
        end

        if CASTS.key?(m) && !args.empty?
          helper = CASTS[m]
          use_rb(helper)
          opts = args[1].is_a?(Prism::KeywordHashNode) ? ", #{emit_hash(args[1])}" : ""
          return "__pe.rb.#{helper}(#{emit_expr(args.first)}#{opts})"
        end

        if BROWSER_OBJECTS.include?(m) && args.empty? && !node.opening_loc
          return m
        end

        if BROWSER_GLOBALS.include?(m)
          return "#{m}(#{emit_args(args)})"
        end

        if %w[puts p print pp].include?(m)
          return "console.log(#{emit_args(args)})"
        end

        if %w[lambda proc].include?(m) && node.block.is_a?(Prism::BlockNode)
          return emit_block_lambda(node.block)
        end

        if m == "loop" && node.block.is_a?(Prism::BlockNode)
          return iife { emit_statement(node, as_return: true) }
        end

        if m == "raise" || m == "fail"
          return "(() => { throw #{raise_value(args)}; })()"
        end

        unknown_name!(node, m)
      end

      # raise "message", raise SomeError, "message", raise SomeError.new("message"), raise (again, in a rescue)
      def raise_value(args)
        return @rescue_vars.last if args.empty? && !@rescue_vars.empty?
        first = args.first
        cls = "RuntimeError"
        msg = nil
        if first.is_a?(Prism::ConstantReadNode) || first.is_a?(Prism::ConstantPathNode)
          cls = first.slice.to_s.delete_prefix("::")
          msg = args[1] ? str_js(args[1]) : JSON.generate(cls)
        elsif first.is_a?(Prism::CallNode) && first.name == :new &&
              (first.receiver.is_a?(Prism::ConstantReadNode) || first.receiver.is_a?(Prism::ConstantPathNode))
          cls = first.receiver.slice.to_s.delete_prefix("::")
          inner = first.arguments&.arguments&.first
          msg = inner ? str_js(inner) : JSON.generate(cls)
        elsif first
          msg = str_js(first)
        else
          msg = JSON.generate("unhandled exception")
        end
        if cls.start_with?("Lyn::") || %w[RpcError ValidationError AuthError].include?(cls)
          unsupported!(first, "#{cls} is the server's: raise it in a server function, not in the browser")
        end
        "Object.assign(new Error(#{msg}), { rbClass: #{JSON.generate(cls.split('::').last)} })"
      end

      def str_js(node)
        use_rb("str")
        "__pe.rb.str(#{emit_expr(node)})"
      end

      # lambda { |x| ... } / proc { |x| ... } in an expression: an arrow function
      def emit_block_lambda(block_node)
        saved = @locals.dup
        prev_async = @needs_async
        prev_markup = @markup
        @needs_async = false
        @markup = false
        bp = block_params(block_node.parameters)
        stmts = body_statements(block_node.body)
        body = in_frame(:fn) { "#{bp[:bind]}#{emit_body(stmts, params: bp[:names], return_last: true)}" }
        was = @needs_async
        @needs_async = prev_async
        @markup = prev_markup
        @locals = saved
        "#{was ? 'async ' : ''}(#{bp[:params]}) => { #{body} }"
      end

      # Markup is rendered again on every change, and can't wait for the server
      def no_server_in_markup!(node, name)
        return unless @markup
        unsupported!(node, "#{name}() calls the server: markup that updates in the browser can't wait for it. Call " \
                           "it from an event handler and keep the result in state, or use call()")
      end

      # The variable a `<<` can write back to (a string is a new value in JavaScript)
      def assignable_ref(node)
        name = bare_ident_name(node)
        return nil unless name
        return jsid(name) if @locals[name]
        return state_ref(name) if @state_vars[name]
        nil
      end

      def plain_operand?(node)
        numeric_literal?(node) || node.is_a?(Prism::StringNode) || node.is_a?(Prism::InterpolatedStringNode)
      end

      def numeric_literal?(node)
        node.is_a?(Prism::IntegerNode) || node.is_a?(Prism::FloatNode) ||
          (node.is_a?(Prism::CallNode) && node.name == :-@ && numeric_literal?(node.receiver))
      end

      def binary_js(m, l, r, lnode, rnode, node)
        case m
        when "+"
          # Ruby's + joins arrays ([1] + [2]); JavaScript's would make a string of them
          return "((#{l}) + (#{r}))" if (lnode && plain_operand?(lnode)) || (rnode && plain_operand?(rnode))
          use_rb("plus")
          "__pe.rb.plus(#{l}, #{r})"
        when "-"
          return "((#{l}) - (#{r}))" if (lnode && numeric_literal?(lnode)) || (rnode && numeric_literal?(rnode))
          use_rb("minus")
          "__pe.rb.minus(#{l}, #{r})"
        when "*"
          # "-" * 3 repeats a string, [0] * 3 a list
          return "((#{l}) * (#{r}))" if lnode && numeric_literal?(lnode)
          use_rb("mul")
          "__pe.rb.mul(#{l}, #{r})"
        when "==", "!="
          # Ruby compares arrays and hashes by their contents ([1] == [1]); against a literal number, string or nil,
          # JS's === says the same
          if lnode && rnode && (scalar_literal?(lnode) || scalar_literal?(rnode))
            return "((#{l}) #{BINARY_OPS[m]} (#{r}))"
          end
          use_rb("eq")
          m == "==" ? "__pe.rb.eq(#{l}, #{r})" : "(!__pe.rb.eq(#{l}, #{r}))"
        when "%"
          # Ruby's % takes the divisor's sign (-7 % 3 is 2), and formats when the left side is a string
          use_rb("mod")
          "__pe.rb.mod(#{l}, #{r})"
        when "<=>"
          use_rb("cmp")
          "__pe.rb.cmp(#{l}, #{r})"
        when "<<"
          use_rb("push")
          "__pe.rb.push(#{l}, #{r})"
        when "=~"
          use_rb("match_at")
          "__pe.rb.match_at(#{l}, #{r})"
        when "!~"
          use_rb("match_p")
          "(!__pe.rb.match_p(#{l}, #{r}))"
        when "<", "<=", ">", ">="
          # Strings compare by code point in Ruby; against a number literal JS's operator says the same
          return "((#{l}) #{BINARY_OPS[m]} (#{r}))" if (lnode && numeric_literal?(lnode)) || (rnode && numeric_literal?(rnode))
          helper = { "<" => "lt", "<=" => "le", ">" => "gt", ">=" => "ge" }[m]
          use_rb(helper)
          "__pe.rb.#{helper}(#{l}, #{r})"
        when "**", "/"
          "((#{l}) #{BINARY_OPS[m]} (#{r}))"
        else
          unsupported!(node, "the #{m} operator isn't supported in the browser#{BOOLEAN_HINTS[m]}")
        end
      end

      def permissions_receiver?(node)
        return true if node.is_a?(Prism::ConstantReadNode) && node.name == :Permissions
        # ConstantPathNode#name is Prism 1.x; Prism 0.19 (Ruby 3.3) has only #child, a ConstantReadNode
        if node.is_a?(Prism::ConstantPathNode) &&
           (node.respond_to?(:name) ? node.name : node.child.name) == :Permissions
          parent = node.parent
          return parent.nil? || (parent.is_a?(Prism::ConstantReadNode) && parent.name == :Lyn)
        end
        false
      end

      def scalar_literal?(node)
        SCALAR_LITERALS.any? { |klass| node.is_a?(klass) }
      end

      def json_receiver?(node)
        return true if node.is_a?(Prism::ConstantReadNode) && node.name == :JSON
        node.is_a?(Prism::ConstantPathNode) && node.parent.nil? &&
          (node.respond_to?(:name) ? node.name : node.child.name) == :JSON
      end

      def emit_json_call(m, args)
        value = args.first ? emit_expr(args.first) : "null"
        case m
        when "generate", "dump" then "__pe.php.json(#{value})"
        when "pretty_generate" then "__pe.php.json(#{value}, 2)"
        when "stringify"
          # JSON.stringify(value, replacer, space); __pe.php.json takes (value, space, replacer)
          return "__pe.php.json(#{value})" if args.length < 2
          "__pe.php.json(#{value}, #{args[2] ? emit_expr(args[2]) : 'undefined'}, #{emit_expr(args[1])})"
        when "parse"
          # JSON.parse(text, symbolize_names: true): a symbol is a string in the browser
          return nil if args.length > 1 && !args[1].is_a?(Prism::KeywordHashNode)
          "__pe.php.parseJson(#{value})"
        end
      end

      # A browser object itself (Math, document, window), not a value read from one
      def browser_object?(node)
        return BROWSER_GLOBALS.include?(node.name.to_s) if node.is_a?(Prism::ConstantReadNode)
        node.is_a?(Prism::CallNode) && node.receiver.nil? && BROWSER_GLOBALS.include?(node.name.to_s)
      end

      def dom_receiver?(node)
        return false unless node
        case node
        when Prism::LocalVariableReadNode
          %w[e ev event el elem target doc win].include?(node.name.to_s)
        when Prism::ConstantReadNode
          BROWSER_GLOBALS.include?(node.name.to_s)
        when Prism::CallNode
          return true if node.receiver.nil? && BROWSER_GLOBALS.include?(node.name.to_s)
          return false if json_receiver?(node.receiver) && JSON_METHODS.include?(node.name.to_s) # data, not the browser's
          dom_receiver?(node.receiver)
        else
          false
        end
      end

      # A Ruby regex as a JavaScript one. Ruby's ^ and $ match at every line, as JavaScript's do with the m flag; \A,
      # \z and \Z are the string's start and end, and \h a hex digit. Ruby's /m (a dot matches a newline) is JS's s.
      def regex_js(node)
        "/#{translate_regex(node.unescaped, node)}/#{regex_flags(node)}"
      end

      def emit_interpolated_regex(node)
        parts = node.parts.map do |part|
          case part
          when Prism::StringNode then JSON.generate(translate_regex(part.unescaped, part))
          when Prism::EmbeddedStatementsNode
            use_rb("str")
            "__pe.rb.str(#{part.statements ? emit_expr(part.statements) : 'null'})"
          else unsupported!(part, "#{describe(part)} can't be interpolated in the browser")
          end
        end
        "new RegExp(#{parts.join(' + ')}, #{JSON.generate(regex_flags(node))})"
      end

      def translate_regex(src, node)
        if src.match?(/\(\?[imx-]+[:)]|\(\?>|\(\?\(|\\[GKRX]|[*+?}]\+|\\[pP]\{/)
          unsupported!(node, "this regular expression uses Ruby syntax JavaScript doesn't have (inline options, " \
                             "atomic groups, possessive quantifiers, \\G, \\K, \\R, \\X or \\p{...})")
        end
        out = +""
        i = 0
        in_class = false
        while i < src.length
          c = src[i]
          if c == "\\" && i + 1 < src.length
            n = src[i + 1]
            out << case n
                   when "A" then in_class ? "\\A" : "(?<![\\s\\S])"
                   when "z" then in_class ? "\\z" : "(?![\\s\\S])"
                   when "Z" then in_class ? "\\Z" : "(?=\\n?(?![\\s\\S]))"
                   when "h" then in_class ? "0-9a-fA-F" : "[0-9a-fA-F]"
                   when "H" then in_class ? "\\H" : "[^0-9a-fA-F]"
                   when "/" then "\\/"
                   else "\\#{n}"
                   end
            i += 2
            next
          end
          if c == "[" && !in_class
            in_class = true
          elsif c == "]" && in_class
            in_class = false
          elsif c == "/" && !in_class
            out << "\\/"
            i += 1
            next
          elsif c == "\n"
            out << "\\n"
            i += 1
            next
          end
          out << c
          i += 1
        end
        out
      end

      def regex_flags(node)
        f = +""
        f << "i" if node.ignore_case?
        f << "m"
        f << "s" if node.multi_line?
        if node.respond_to?(:extended?) && node.extended?
          unsupported!(node, "the x flag (extended regular expressions) isn't supported in the browser")
        end
        f
      end
    end
  end
end
