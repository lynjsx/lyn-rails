# frozen_string_literal: true

require "prism"
require "json"
require_relative "../errors"
require_relative "jsx_ast"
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
        "length" => "length",
        "size" => "length",
        "empty?" => "empty",
        "blank?" => "blank",
        "present?" => "present",
        "nil?" => "nil",
        "include?" => "include",
        "start_with?" => "start_with",
        "end_with?" => "end_with",
        "split" => "split",
        "join" => "join",
        "gsub" => "gsub",
        "sub" => "sub",
        "chars" => "chars",
        "lines" => "lines",
        "reverse" => "reverse",
        "slice" => "slice",
        "index" => "index",
        "to_i" => "to_i",
        "to_f" => "to_f",
        "to_s" => "to_s",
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
        "each_with_index" => "each_with_index",
        "select" => "select",
        "filter" => "select",
        "reject" => "reject",
        "find" => "find",
        "detect" => "find",
        "any?" => "any",
        "all?" => "all",
        "none?" => "none",
        "count" => "count",
        "sum" => "sum",
        "min" => "min",
        "max" => "max",
        "uniq" => "uniq",
        "compact" => "compact",
        "flatten" => "flatten",
        "sort" => "sort",
        "sort_by" => "sort_by",
        "group_by" => "group_by",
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

      FREE_RB_FUNCS = {
        "format" => "format",
        "sprintf" => "format",
        "z_index" => "z_index",
        "z_index_next" => "z_index_next",
        "z_index_release" => "z_index_release",
        "is_allowed" => "is_allowed",
        "isAllowed" => "is_allowed"
      }.freeze

      BINARY_OPS = {
        "+" => "+", "-" => "-", "*" => "*", "/" => "/", "%" => "%", "**" => "**",
        "==" => "===", "!=" => "!==", "<" => "<", "<=" => "<=", ">" => ">", ">=" => ">="
      }.freeze

      # Browser globals passed through verbatim
      BROWSER_GLOBALS = %w[
        window document navigator location history localStorage sessionStorage
        console Math JSON Date Array Object Number String Boolean RegExp Promise
        URL URLSearchParams FormData File Blob Headers Request Response Event CustomEvent
        setTimeout clearTimeout setInterval clearInterval requestAnimationFrame
        fetch alert confirm prompt encodeURIComponent decodeURIComponent parseInt parseFloat
      ].freeze

      # Literals that are never an array or a hash: `x == 1` can stay JS's ===, while `a == b` compares contents
      SCALAR_LITERALS = [
        Prism::IntegerNode, Prism::FloatNode, Prism::StringNode, Prism::SymbolNode, Prism::InterpolatedStringNode,
        Prism::NilNode, Prism::TrueNode, Prism::FalseNode
      ].freeze

      # A key JS files among an object's integer keys, ahead of the others ('0', '10'; not '01' or '-1')
      JS_INDEX_KEY = /\A(?:0|[1-9]\d*)\z/

      # JSON.<these>(...) in browser code: see emit_json_call
      JSON_METHODS = %w[generate dump pretty_generate stringify parse].freeze

      RESERVED_LOOP_NAMES = %w[s p e].freeze
      RESERVED_HANDLER_NAMES = %w[s p].freeze

      attr_reader :used_rb, :used_modules, :needs_async, :used_props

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
        locals: {}
      )
        @jsx_nodes = jsx_nodes
        @state_vars = state_vars        # { name => true }
        @derived_vars = derived_vars    # { name => prism_node }
        @prop_vars = prop_vars          # { name => true }
        @used_props = {}                # props the browser code reads: only these are shipped to the page
        @local_handlers = local_handlers # { name => lambda_node }
        @call_runners = call_runners    # { var_name => call_index }
        @server_fns = server_fns        # { fn_name => true }
        @browser_fns = browser_fns      # { fn_name => true }
        @component_names = component_names # { CompName => true }
        @locals = locals.dup            # lexical locals inside lambdas/blocks/try
        @local_aliases = {}             # aliases for loop/handler params colliding with (s, p, e)
        @used_rb = {}
        @used_modules = {}
        @needs_async = false
      end

      def emit_expr(node)
        return "null" unless node

        case node
        when Prism::ProgramNode
          emit_expr(node.statements)
        when Prism::StatementsNode
          body = node.body
          return "null" if body.empty?
          return emit_expr(body.first) if body.length == 1
          "(() => { #{emit_statements(body, return_last: true)} })()"
        when Prism::ParenthesesNode
          node.body ? "(#{emit_expr(node.body)})" : "null"
        when Prism::IntegerNode
          node.value.to_s
        when Prism::FloatNode
          node.value.to_s
        when Prism::StringNode
          JSON.generate(node.unescaped)
        when Prism::SymbolNode
          JSON.generate(node.unescaped)
        when Prism::InterpolatedStringNode
          emit_interpolated_string(node)
        when Prism::RegularExpressionNode
          "/#{node.unescaped}/#{regex_flags(node)}"
        when Prism::TrueNode
          "true"
        when Prism::FalseNode
          "false"
        when Prism::NilNode
          "null"
        when Prism::ArrayNode
          items = node.elements.map do |el|
            if el.is_a?(Prism::SplatNode)
              "...#{emit_expr(el.expression)}"
            else
              emit_expr(el)
            end
          end
          "[#{items.join(', ')}]"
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
        when Prism::AndNode
          use_rb("truthy")
          l = emit_expr(node.left)
          r = emit_expr(node.right)
          "(__pe.rb.truthy(#{l}) ? (#{r}) : (#{l}))"
        when Prism::OrNode
          use_rb("truthy")
          l = emit_expr(node.left)
          r = emit_expr(node.right)
          "((__t) => __pe.rb.truthy(__t) ? __t : (#{r}))(#{l})"
        when Prism::IfNode
          emit_if_expr(node)
        when Prism::UnlessNode
          use_rb("truthy")
          pred = emit_expr(node.predicate)
          cons = node.statements ? emit_expr(node.statements) : "null"
          alt = prism_else(node)&.statements ? emit_expr(prism_else(node).statements) : "null"
          "(!__pe.rb.truthy(#{pred}) ? (#{cons}) : (#{alt}))"
        when Prism::CaseNode
          emit_case_expr(node)
        when Prism::LambdaNode
          emit_lambda(node)
        when Prism::ConstantReadNode
          cname = node.name.to_s
          BROWSER_GLOBALS.include?(cname) ? cname : JSON.generate(cname)
        when Prism::CallNode
          emit_call(node)
        when Prism::BeginNode
          emit_begin_expr(node)
        when Prism::ReturnNode
          val = node.arguments&.arguments&.first
          val ? emit_expr(val) : "null"
        else
          "null"
        end
      end

      def emit_statements(stmts, return_last: false)
        return "" if stmts.empty?
        out = []
        stmts.each_with_index do |stmt, idx|
          is_last = idx == stmts.length - 1
          out << emit_statement(stmt, as_return: return_last && is_last)
        end
        out.join(" ")
      end

      def emit_statement(node, as_return: false)
        case node
        when Prism::ReturnNode
          val = node.arguments&.arguments&.first
          val ? "return #{emit_expr(val)};" : "return;"
        when Prism::IfNode
          return "return #{emit_if_expr(node)};" if as_return
          emit_if_stmt(node)
        when Prism::UnlessNode
          return "return #{emit_expr(node)};" if as_return
          use_rb("truthy")
          pred = emit_expr(node.predicate)
          body = node.statements ? emit_statements(node.statements.body) : ""
          els = prism_else(node)&.statements ? " else { #{emit_statements(prism_else(node).statements.body)} }" : ""
          "if (!__pe.rb.truthy(#{pred})) { #{body} }#{els}"
        when Prism::BeginNode
          emit_begin_stmt(node, as_return: as_return)
        when Prism::LocalVariableWriteNode
          name = node.name.to_s
          if @state_vars[name]
            stmt = "s.#{name} = #{emit_expr(node.value)};"
            as_return ? "return (#{stmt.chomp(';')});" : stmt
          elsif @locals[name]
            stmt = "#{name} = #{emit_expr(node.value)};"
            as_return ? "return (#{stmt.chomp(';')});" : stmt
          else
            @locals[name] = true
            val = emit_expr(node.value)
            as_return ? "let #{name} = #{val}; return #{name};" : "let #{name} = #{val};"
          end
        when Prism::LocalVariableOperatorWriteNode
          expr = emit_var_op_write(node.name.to_s, prism_op_write_operator(node).to_s, node.value)
          as_return ? "return #{expr};" : "#{expr};"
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

      def emit_handler_fn(node, default_param: "e")
        # Returns `{ code: "(s, p, e) => ...", async: bool }`
        prev_async = @needs_async
        @needs_async = false

        if (bname = bare_ident_name(node))
          if @call_runners.key?(bname)
            @used_modules["call"] = true
            @needs_async = prev_async
            return { code: "(s, p, #{default_param}) => s.__call(#{@call_runners[bname]})", async: false }
          elsif (lh = @local_handlers[bname])
            @needs_async = prev_async
            return emit_handler_fn(lh, default_param: default_param)
          end
        end

        code = case node
               when Prism::LambdaNode
                 params = extract_block_params(node.parameters)
                 saved_locals = @locals.dup
                 saved_aliases = @local_aliases.dup
                 js_params = params.map do |pn|
                   @locals[pn] = true
                   if RESERVED_HANDLER_NAMES.include?(pn)
                     @local_aliases[pn] = "__hp_#{pn}"
                   else
                     @local_aliases.delete(pn)
                     pn
                   end
                 end
                 param_list = js_params.empty? ? default_param : js_params.join(", ")
                 body_stmts = node.body.is_a?(Prism::StatementsNode) ? node.body.body : []
                 # Support returning cleanup function in onMount!
                 body_js = emit_statements(body_stmts, return_last: default_param == "el")
                 @locals = saved_locals
                 @local_aliases = saved_aliases
                 prefix = @needs_async ? "async " : ""
                 "#{prefix}(s, p, #{param_list}) => { #{body_js} }"
               when Prism::CallNode
                 if node.receiver.nil? && node.name == :lambda && node.block
                   params = extract_block_params(node.block.parameters)
                   saved_locals = @locals.dup
                   saved_aliases = @local_aliases.dup
                   js_params = params.map do |pn|
                     @locals[pn] = true
                     if RESERVED_HANDLER_NAMES.include?(pn)
                       @local_aliases[pn] = "__hp_#{pn}"
                     else
                       @local_aliases.delete(pn)
                       pn
                     end
                   end
                   param_list = js_params.empty? ? default_param : js_params.join(", ")
                   body_stmts = node.block.body.is_a?(Prism::StatementsNode) ? node.block.body.body : []
                   body_js = emit_statements(body_stmts, return_last: default_param == "el")
                   @locals = saved_locals
                   @local_aliases = saved_aliases
                   prefix = @needs_async ? "async " : ""
                   "#{prefix}(s, p, #{param_list}) => { #{body_js} }"
                 else
                   body_js = emit_statement(node, as_return: default_param == "el")
                   prefix = @needs_async ? "async " : ""
                   "#{prefix}(s, p, #{default_param}) => { #{body_js} }"
                 end
               else
                 body_js = emit_statement(node, as_return: default_param == "el")
                 prefix = @needs_async ? "async " : ""
                 "#{prefix}(s, p, #{default_param}) => { #{body_js} }"
               end

        was_async = @needs_async
        @needs_async = prev_async || was_async
        { code: code, async: was_async }
      end

      def emit_jsx_vnode(jnode)
        @used_modules["blocks"] = true
        case jnode
        when TextNode
          JSON.generate(jnode.text)
        when ExprNode
          res = Prism.parse(jnode.code)
          emit_expr(res.value)
        when FragmentNode
          kids = jnode.children.map { |c| emit_jsx_vnode(c) }
          "__pe.frag(#{kids.join(', ')})"
        when ElementNode
          perm_attr = jnode.attrs.find { |a| a.name == "permission" }
          attrs_pairs = jnode.attrs.filter_map do |a|
            next if a.name == "permission"
            # onclick={expr} / srcdoc={expr}: data never becomes script or a document (see RawHtml.script_attr?)
            next if a.kind == :expr && a.name !~ /\Aon[A-Z]/ && ::Lyn::Runtime::RawHtml.script_attr?(a.name)
            key_js = JSON.generate(a.name)
            val_js = if a.name =~ /\Aon[A-Z]/
                       if a.kind == :expr
                         res = Prism.parse(a.value)
                         stmt = res.value.statements&.body&.first
                         emit_inline_vnode_handler(stmt, a.name == "onMount" ? "el" : "e")
                       else
                         "null"
                       end
                     elsif a.kind == :string
                       JSON.generate(a.value)
                     elsif a.kind == :bool
                       "true"
                     else
                       res = Prism.parse(a.value)
                       emit_expr(res.value)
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
          # Child component rendered dynamically inside a block/list
          @used_modules["components"] = true
          perm_attr = jnode.attrs.find { |a| a.name == "permission" }
          props_pairs = jnode.attrs.filter_map do |a|
            next if a.name == "permission"
            k = JSON.generate(a.name)
            v = case a.kind
                when :string then JSON.generate(a.value)
                when :bool then "true"
                when :expr
                  res = Prism.parse(a.value)
                  if a.name =~ /\Aon[A-Z]/
                    stmt = res.value.statements&.body&.first
                    emit_inline_vnode_handler(stmt, "e")
                  else
                    emit_expr(res.value)
                  end
                end
            "#{k}: #{v}"
          end
          if !jnode.children.empty?
            kids = jnode.children.map { |c| emit_jsx_vnode(c) }
            props_pairs << "\"children\": __pe.frag(#{kids.join(', ')})"
          end
          comp_js = "__pe.comp(#{JSON.generate(jnode.name)}, { #{props_pairs.join(', ')} })"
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

      def prop_read(name)
        @used_props[name] = true
        "p.#{name}"
      end

      def use_rb(name)
        @used_rb[name] = true
      end

      def emit_permission_attr_js(attr)
        case attr.kind
        when :string then JSON.generate(attr.value)
        when :expr then emit_expr(Prism.parse(attr.value).value)
        else '""'
        end
      end

      def emit_inline_vnode_handler(node, default_param)
        prev_async = @needs_async
        @needs_async = false

        if (bname = bare_ident_name(node))
          if @call_runners.key?(bname)
            @used_modules["call"] = true
            @needs_async = prev_async
            return "(s, p, #{default_param}) => s.__call(#{@call_runners[bname]})"
          elsif (lh = @local_handlers[bname])
            @needs_async = prev_async
            return emit_inline_vnode_handler(lh, default_param)
          end
        end

        code = case node
               when Prism::LambdaNode
                 params = extract_block_params(node.parameters)
                 p_name = params.first || default_param
                 saved = @locals.dup
                 params.each { |pn| @locals[pn] = true }
                 stmts = node.body.is_a?(Prism::StatementsNode) ? node.body.body : []
                 body = emit_statements(stmts, return_last: default_param == "el")
                 @locals = saved
                 prefix = @needs_async ? "async " : ""
                 "#{prefix}(s, p, #{p_name}) => { #{body} }"
               when Prism::CallNode
                 if node.receiver.nil? && node.name == :lambda && node.block
                   params = extract_block_params(node.block.parameters)
                   p_name = params.first || default_param
                   saved = @locals.dup
                   params.each { |pn| @locals[pn] = true }
                   body_stmts = node.block.body.is_a?(Prism::StatementsNode) ? node.block.body.body : []
                   body = emit_statements(body_stmts, return_last: default_param == "el")
                   @locals = saved
                   prefix = @needs_async ? "async " : ""
                   "#{prefix}(s, p, #{p_name}) => { #{body} }"
                 else
                   body = emit_statement(node, as_return: default_param == "el")
                   prefix = @needs_async ? "async " : ""
                   "#{prefix}(s, p, #{default_param}) => { #{body} }"
                 end
               else
                 body = emit_statement(node, as_return: default_param == "el")
                 prefix = @needs_async ? "async " : ""
                 "#{prefix}(s, p, #{default_param}) => { #{body} }"
               end

        @needs_async = prev_async
        code
      end

      def emit_var_ref(name)
        return name if @locals[name]
        return "s.#{name}" if @state_vars[name]
        return prop_read(name) if @prop_vars[name]
        name
      end

      def emit_var_read(name)
        return @local_aliases[name] if @local_aliases.key?(name)
        return name if @locals[name]
        return "s.#{name}" if @state_vars[name]
        if @derived_vars.key?(name)
          return "(#{emit_expr(@derived_vars[name])})"
        end
        return prop_read(name) if @prop_vars[name]
        if @call_runners.key?(name)
          @used_modules["call"] = true
          return "(...__a) => s.__call(#{@call_runners[name]}, ...__a)"
        end
        name
      end

      def emit_var_write(name, val_node)
        val = emit_expr(val_node)
        if @state_vars[name]
          "(s.#{name} = #{val})"
        else
          @locals[name] = true
          "(#{name} = #{val})"
        end
      end

      def emit_var_op_write(name, op, val_node)
        ref = emit_var_ref(name)
        val = emit_expr(val_node)
        if op == "+"
          # In Ruby, `count += 1` or `str += "a"` — JS `+=` handles both numbers & strings!
          "(#{ref} += #{val})"
        elsif op == "%"
          use_rb("mod")
          "(#{ref} = __pe.rb.mod(#{ref}, #{val}))"
        elsif %w[- * /].include?(op)
          "(#{ref} #{op}= #{val})"
        else
          "(#{ref} = (#{ref} #{op} #{val}))"
        end
      end

      def emit_interpolated_string(node)
        parts = node.parts.map do |part|
          case part
          when Prism::StringNode
            JSON.generate(part.unescaped)
          when Prism::EmbeddedStatementsNode
            use_rb("str")
            "__pe.rb.str(#{emit_expr(part.statements)})"
          else
            JSON.generate("")
          end
        end
        return '""' if parts.empty?
        "(#{parts.join(' + ')})"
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
        use_rb("truthy")
        pred = emit_expr(node.predicate)
        cons = node.statements ? emit_expr(node.statements) : "null"
        alt = case prism_subsequent(node)
              when Prism::IfNode
                emit_if_expr(prism_subsequent(node))
              when Prism::ElseNode
                prism_subsequent(node).statements ? emit_expr(prism_subsequent(node).statements) : "null"
              else
                "null"
              end
        "(__pe.rb.truthy(#{pred}) ? (#{cons}) : (#{alt}))"
      end

      def emit_if_stmt(node)
        use_rb("truthy")
        pred = emit_expr(node.predicate)
        body = node.statements ? emit_statements(node.statements.body) : ""
        tail = case prism_subsequent(node)
               when Prism::IfNode
                 " else #{emit_if_stmt(prism_subsequent(node))}"
               when Prism::ElseNode
                 stmts = prism_subsequent(node).statements ? emit_statements(prism_subsequent(node).statements.body) : ""
                 " else { #{stmts} }"
               else
                 ""
               end
        "if (__pe.rb.truthy(#{pred})) { #{body} }#{tail}"
      end

      def emit_case_expr(node)
        subj = node.predicate ? emit_expr(node.predicate) : nil
        branches = node.conditions.map do |when_node|
          conds = when_node.conditions.map do |c|
            subj ? "(__v === (#{emit_expr(c)}))" : "__pe.rb.truthy(#{emit_expr(c)})"
          end
          use_rb("truthy") unless subj
          body = when_node.statements ? emit_expr(when_node.statements) : "null"
          "if (#{conds.join(' || ')}) return (#{body});"
        end
        els = prism_else(node)&.statements ? "return (#{emit_expr(prism_else(node).statements)});" : "return null;"
        if subj
          "((__v) => { #{branches.join(' ')} #{els} })(#{subj})"
        else
          "(() => { #{branches.join(' ')} #{els} })()"
        end
      end

      def emit_begin_stmt(node, as_return: false)
        try_body = node.statements ? emit_statements(node.statements.body, return_last: as_return) : ""
        catch_part = ""
        if (rc = node.rescue_clause)
          err_var = rc.reference.is_a?(Prism::LocalVariableTargetNode) ? rc.reference.name.to_s : "__err"
          saved = @locals.dup
          @locals[err_var] = true
          rc_body = rc.statements ? emit_statements(rc.statements.body, return_last: as_return) : ""
          @locals = saved
          catch_part = " catch (#{err_var}) { #{rc_body} }"
        end
        ensure_part = ""
        if (ec = node.ensure_clause)
          ec_body = ec.statements ? emit_statements(ec.statements.body) : ""
          ensure_part = " finally { #{ec_body} }"
        end
        "try { #{try_body} }#{catch_part}#{ensure_part}"
      end

      def emit_begin_expr(node)
        "(() => { #{emit_begin_stmt(node, as_return: true)} })()"
      end

      def emit_lambda(node)
        params = extract_block_params(node.parameters)
        saved = @locals.dup
        params.each { |pn| @locals[pn] = true }
        stmts = node.body.is_a?(Prism::StatementsNode) ? node.body.body : []
        prev_async = @needs_async
        @needs_async = false
        body = emit_statements(stmts, return_last: true)
        was_async = @needs_async
        @needs_async = prev_async
        @locals = saved
        "#{was_async ? 'async ' : ''}(#{params.join(', ')}) => { #{body} }"
      end

      def emit_call(node)
        m = node.name.to_s
        args = node.arguments&.arguments || []

        # 0. Embedded JSX placeholder `__lyn_jsx__(id)`
        if node.receiver.nil? && m == "__lyn_jsx__"
          id = args.first.value
          return emit_jsx_vnode(@jsx_nodes[id])
        end

        # 1. Unary operators `!`, `-@`, `+@`, `~`
        if node.receiver && args.empty?
          if m == "!"
            use_rb("truthy")
            return "(!__pe.rb.truthy(#{emit_expr(node.receiver)}))"
          elsif m == "-@"
            return "(-(#{emit_expr(node.receiver)}))"
          elsif m == "+@"
            return "(+(#{emit_expr(node.receiver)}))"
          end
        end

        # 2. Index access `arr[i]` and index assign `arr[i] = v`
        # (own keys only, through rb.at / rb.aset: h["__proto__"] must not reach Object.prototype)
        if node.receiver && m == "[]"
          recv = emit_expr(node.receiver)
          idx = emit_expr(args.first)
          use_rb("at")
          return "__pe.rb.at(#{recv}, #{idx})"
        end
        if node.receiver && m == "[]=" && args.length == 2
          recv = emit_expr(node.receiver)
          use_rb("aset")
          return "__pe.rb.aset(#{recv}, #{emit_expr(args[0])}, #{emit_expr(args[1])})"
        end

        # 3. Binary operators
        if node.receiver && BINARY_OPS.key?(m) && args.length == 1
          l = emit_expr(node.receiver)
          r = emit_expr(args.first)
          if m == "+"
            # Handle Ruby array concat `[1] + [2]` or numeric/string `+` cleanly
            return "(Array.isArray(#{l}) && Array.isArray(#{r}) ? (#{l}).concat(#{r}) : ((#{l}) + (#{r})))"
          end
          # Ruby compares arrays and hashes by their contents ([1] == [1]); against a literal number, string or nil,
          # JS's === says the same
          if (m == "==" || m == "!=") && !scalar_literal?(node.receiver) && !scalar_literal?(args.first)
            use_rb("eq")
            return m == "==" ? "__pe.rb.eq(#{l}, #{r})" : "(!__pe.rb.eq(#{l}, #{r}))"
          end
          # Ruby's % takes the divisor's sign (-7 % 3 is 2), and formats when the left side is a string
          if m == "%"
            use_rb("mod")
            return "__pe.rb.mod(#{l}, #{r})"
          end
          return "((#{l}) #{BINARY_OPS[m]} (#{r}))"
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
        if node.receiver.nil?
          if @call_runners.key?(m)
            @used_modules["call"] = true
            @needs_async = true
            js_args = args.map { |a| emit_expr(a) }
            return "await s.__call(#{[@call_runners[m], *js_args].join(', ')})"
          end

          if @local_handlers.key?(m)
            # Inline call to another local handler (preserving all arguments)
            lh = @local_handlers[m]
            res = emit_handler_fn(lh)
            js_args = args.map { |a| emit_expr(a) }
            call_args = ["s", "p", *js_args].join(", ")
            return res[:async] ? "await (#{res[:code]})(#{call_args})" : "(#{res[:code]})(#{call_args})"
          end

          if @server_fns[m]
            @used_modules["server"] = true
            @needs_async = true
            js_args = args.map { |a| emit_expr(a) }
            return "await __lyn.callServer(#{JSON.generate(m)}, [#{js_args.join(', ')}])"
          end

          if @browser_fns[m]
            js_args = args.map { |a| emit_expr(a) }
            return "__pe.fn.#{m}(#{js_args.join(', ')})"
          end

          if FREE_RB_FUNCS.key?(m)
            helper = FREE_RB_FUNCS[m]
            use_rb(helper)
            js_args = args.map { |a| emit_expr(a) }
            return "__pe.rb.#{helper}(#{js_args.join(', ')})"
          end

          if BROWSER_GLOBALS.include?(m)
            js_args = args.map { |a| emit_expr(a) }
            return "#{m}(#{js_args.join(', ')})"
          end

          if m == "raise"
            msg = args.first ? emit_expr(args.first) : '"Error"'
            return "(() => { throw new Error(#{msg}); })()"
          end

          # Bare identifier without parens could be a local / state / prop read that Prism parsed as CallNode
          if args.empty? && !node.opening_loc
            return emit_var_read(m) if @state_vars[m] || @prop_vars[m] || @derived_vars.key?(m) || @locals[m]
          end

          js_args = args.map { |a| emit_expr(a) }
          return "#{m}(#{js_args.join(', ')})"
        end

        # 7. Calling `.call(...)` on a call() runner or local handler variable
        if m == "call" && (vname = bare_ident_name(node.receiver))
          if @call_runners.key?(vname)
            @used_modules["call"] = true
            @needs_async = true
            js_args = args.map { |a| emit_expr(a) }
            return "await s.__call(#{[@call_runners[vname], *js_args].join(', ')})"
          elsif @local_handlers.key?(vname)
            lh = @local_handlers[vname]
            res = emit_handler_fn(lh)
            js_args = args.map { |a| emit_expr(a) }
            call_args = ["s", "p", *js_args].join(", ")
            return res[:async] ? "await (#{res[:code]})(#{call_args})" : "(#{res[:code]})(#{call_args})"
          end
        end

        # 8. `ClassName.new(...)` -> `new ClassName(...)` for browser classes (URLSearchParams, FormData, Date, etc.)
        if m == "new" && node.receiver.is_a?(Prism::ConstantReadNode) && BROWSER_GLOBALS.include?(node.receiver.name.to_s)
          js_args = args.map { |a| emit_expr(a) }
          return "new #{node.receiver.name}(#{js_args.join(', ')})"
        end

        # 9. Ruby stdlib method mapped to `__pe.rb.<helper>(recv, ...)`
        if METHOD_MAP.key?(m) && !dom_receiver?(node.receiver)
          helper = METHOD_MAP[m]
          use_rb(helper)
          recv_js = emit_expr(node.receiver)
          js_args = args.map { |a| emit_expr(a) }
          if node.block.is_a?(Prism::BlockNode)
            js_args << emit_block_as_arrow(node.block)
          elsif node.block.is_a?(Prism::BlockArgumentNode) && node.block.expression.is_a?(Prism::SymbolNode)
            # `items.map(&:upcase)`!
            sym_m = node.block.expression.unescaped
            if METHOD_MAP.key?(sym_m)
              use_rb(METHOD_MAP[sym_m])
              js_args << "(__x) => __pe.rb.#{METHOD_MAP[sym_m]}(__x)"
            else
              js_args << "(__x) => __x[#{JSON.generate(sym_m)}]"
            end
          end
          return "__pe.rb.#{helper}(#{[recv_js, *js_args].join(', ')})"
        end

        # 10. Property assignment on DOM object `el.value = ...`
        if m.end_with?("=") && args.length == 1
          prop = m.chomp("=")
          return "(#{emit_expr(node.receiver)}.#{prop} = #{emit_expr(args.first)})"
        end

        # 11. DOM property read vs JS method call (`e.target.value` vs `e.preventDefault()`)
        recv_js = emit_expr(node.receiver)
        if args.empty? && !node.opening_loc && node.block.nil?
          "#{recv_js}.#{m}"
        else
          js_args = args.map { |a| emit_expr(a) }
          js_args << emit_block_as_arrow(node.block) if node.block.is_a?(Prism::BlockNode)
          "#{recv_js}.#{m}(#{js_args.join(', ')})"
        end
      end

      def emit_block_as_arrow(block_node)
        params = extract_block_params(block_node.parameters)
        saved = @locals.dup
        saved_aliases = @local_aliases.dup
        js_params = params.map do |pn|
          @locals[pn] = true
          if RESERVED_LOOP_NAMES.include?(pn)
            @local_aliases[pn] = "__lv_#{pn}"
          else
            @local_aliases.delete(pn)
            pn
          end
        end
        stmts = block_node.body.is_a?(Prism::StatementsNode) ? block_node.body.body : []
        if stmts.length == 1 && !stmts.first.is_a?(Prism::ReturnNode) && !stmts.first.is_a?(Prism::LocalVariableWriteNode)
          expr = emit_expr(stmts.first)
          @locals = saved
          @local_aliases = saved_aliases
          "(#{js_params.join(', ')}) => (#{expr})"
        else
          body = emit_statements(stmts, return_last: true)
          @locals = saved
          @local_aliases = saved_aliases
          "(#{js_params.join(', ')}) => { #{body} }"
        end
      end

      def extract_block_params(params_node)
        return [] unless params_node
        inner = params_node.respond_to?(:parameters) ? params_node.parameters : params_node
        return [] unless inner
        out = []
        inner.requireds.each { |p| out << p.name.to_s if p.respond_to?(:name) } if inner.respond_to?(:requireds)
        inner.optionals.each { |p| out << p.name.to_s if p.respond_to?(:name) } if inner.respond_to?(:optionals)
        out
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

      def regex_flags(node)
        f = +""
        f << "i" if node.ignore_case?
        f << "m" if node.multi_line?
        f
      end
    end
  end
end
