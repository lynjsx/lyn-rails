# frozen_string_literal: true

require "prism"
require_relative "../errors"
require_relative "../admin"
require_relative "../permissions"
require_relative "jsx_ast"
require_relative "jsx_parser"

module Lyn
  module Compiler
    # Uses Ruby's built-in Prism parser to analyze a parsed .lynr file:
    # - Distinguishes Components (Capitalized `def`) vs plain Ruby helpers/Server Functions (lowercase `def`)
    # - Extracts `route`, `auth`, `rate_limit` declarations directly above methods
    # - Extracts reactive `state()`, `context()`, `live()`, `call()`, derived locals, local handlers,
    #   and reactive `Page.title/head/meta/redirect/path`
    # - Marks lowercase functions called inside event handlers / `call()` callbacks as Server RPCs
    class Analyzer
      include JsxAst

      ParamDef = Struct.new(:name, :kind, :default_code, keyword_init: true)
      # kind: :req, :opt, :keyreq, :keyopt, :rest, :keyrest

      StateVar = Struct.new(:name, :init_node, :init_code, :line, keyword_init: true)
      ContextVar = Struct.new(:name, :key_code, :default_code, :key_node, :default_node, :line, keyword_init: true)
      LiveVar = Struct.new(:name, :channel_code, :init_code, :auto_expr_node, :line, keyword_init: true)
      CallSpec = Struct.new(
        :vars, :target_node, :target_code, :options, :is_callback, :line,
        keyword_init: true
      )
      DerivedVar = Struct.new(:name, :expr_node, :expr_code, :line, keyword_init: true)
      LocalHandler = Struct.new(:name, :lambda_node, :line, keyword_init: true)
      PageBinding = Struct.new(:kind, :expr_node, :expr_code, :line, keyword_init: true)

      RouteAnnotation = Struct.new(:path, :methods, keyword_init: true)
      AuthAnnotation = Struct.new(:ability, keyword_init: true)
      RateLimitAnnotation = Struct.new(:max, :per, keyword_init: true)
      PermissionAnnotation = Struct.new(:key, :label, :group, :description, :fallback, :enforce, :line, keyword_init: true)
      AdminAnnotation = Struct.new(:meta, :line, keyword_init: true)

      ComponentDef = Struct.new(
        :name, :params, :prism_node, :line, :col,
        :state_vars, :context_vars, :live_vars, :call_specs,
        :derived_vars, :local_handlers, :page_bindings, :uses_page_path,
        :is_interactive, :uses_blocks, :uses_server, :uses_nav,
        :route, :auth, :rate_limit, :permissions, :admin,
        keyword_init: true
      )

      FunctionDef = Struct.new(
        :name, :params, :prism_node, :line, :col,
        :route, :auth, :rate_limit, :permissions, :admin, :doc,
        :called_from_handlers, :can_run_in_browser,
        keyword_init: true
      )

      FileAnalysis = Struct.new(
        :file, :raw_source, :ruby_source, :jsx_nodes, :prism_result,
        :components, :functions, :top_level_code, :top_level_nodes, :module_name,
        keyword_init: true
      )

      SERVER_ONLY_CONSTANTS = %w[
        File Dir IO Kernel Process ENV Time Date DateTime ActiveRecord Rails
        Net OpenSSL Digest Socket DB Db Queue Mailer Storage OAuth Schedule
      ].freeze

      BROWSER_SAFE_METHODS = %w[
        upcase downcase capitalize strip lstrip rstrip chomp length size count
        empty? blank? present? nil? include? start_with? end_with? split join
        gsub sub chars lines reverse slice index to_i to_f to_s abs round floor
        ceil clamp between? even? odd? zero? positive? negative? map collect
        each_with_index select filter reject find detect any? all? none? sum
        min max uniq compact flatten sort sort_by group_by first last take drop
        concat keys values merge fetch dig format sprintf range
        z_index z_index_next z_index_release navigate is_allowed isAllowed
        + - * / % ** == != === < <= > >= <=> [] []= ! ~
      ].freeze

      def initialize(source, file: "<eval>")
        @raw = source.to_s
        @file = file
      end

      def analyze
        parsed_jsx = JsxParser.new(@raw, file: @file).parse
        prism_res = Prism.parse(parsed_jsx.ruby_source)

        if prism_res.failure?
          err = prism_res.errors.first
          loc = err.location
          raise CompileError.new(
            err.message,
            file: @file,
            line: loc.start_line,
            col: loc.start_column + 1
          )
        end

        @ruby_src = parsed_jsx.ruby_source
        @jsx_nodes = parsed_jsx.nodes
        @components = []
        @functions = []
        @top_level_stmts = []
        @module_name = nil

        body = prism_res.value.statements&.body || []
        pending_route = nil
        pending_auth = nil
        pending_rate = nil
        pending_permissions = []
        pending_admin = nil
        first_ann_line = nil

        body.each do |stmt|
          # Check top-level route/auth/rate_limit/permission/admin DSL declarations above `def`
          if (ann = extract_annotation(stmt))
            first_ann_line ||= stmt.location.start_line
            case ann
            when RouteAnnotation then pending_route = ann
            when AuthAnnotation then pending_auth = ann
            when RateLimitAnnotation then pending_rate = ann
            when PermissionAnnotation then pending_permissions << ann
            when AdminAnnotation then pending_admin = ann
            end
            next
          end

          if stmt.is_a?(Prism::DefNode)
            name = stmt.name.to_s
            params = extract_params(stmt.parameters)
            loc = stmt.location
            doc_line = first_ann_line || loc.start_line
            if name[0] =~ /[A-Z]/
              comp = analyze_component(stmt, name, params, pending_route, pending_auth, pending_rate, pending_permissions, pending_admin)
              @components << comp
            else
              fn = FunctionDef.new(
                name: name,
                params: params,
                prism_node: stmt,
                line: loc.start_line,
                col: loc.start_column + 1,
                route: pending_route,
                auth: pending_auth,
                rate_limit: pending_rate,
                permissions: pending_permissions,
                admin: pending_admin,
                doc: extract_doc_comment(doc_line),
                called_from_handlers: false,
                can_run_in_browser: false
              )
              @functions << fn
            end
            pending_route = pending_auth = pending_rate = pending_admin = first_ann_line = nil
            pending_permissions = []
          else
            pending_route = pending_auth = pending_rate = pending_admin = first_ann_line = nil
            pending_permissions = []
            @top_level_stmts << stmt
          end
        end

        fn_by_name = @functions.each_with_object({}) { |f, h| h[f.name] = f }
        @functions.each do |fn|
          fn.can_run_in_browser = fn.route.nil? && fn.auth.nil? && fn.admin.nil? &&
                                  Array(fn.permissions).empty? && pure_browser_function?(fn.prism_node, fn_by_name)
        end

        # Mark lowercase functions invoked from component event handlers or call() callbacks as server RPCs
        @components.each do |comp|
          mark_handler_server_calls(comp, fn_by_name)
        end

        FileAnalysis.new(
          file: @file,
          raw_source: @raw,
          ruby_source: @ruby_src,
          jsx_nodes: @jsx_nodes,
          prism_result: prism_res,
          components: @components,
          functions: @functions,
          top_level_code: @top_level_stmts.map { |s| slice_node(s) }.join("\n"),
          top_level_nodes: @top_level_stmts.dup,
          module_name: @module_name
        )
      end

      private

      def slice_node(node)
        return "" unless node
        @ruby_src.byteslice(node.location.start_offset, node.location.length)
      end

      def extract_annotation(stmt)
        return nil unless stmt.is_a?(Prism::CallNode) && stmt.receiver.nil?

        case stmt.name
        when :route
          args = stmt.arguments&.arguments || []
          return nil if args.empty?
          path_node = args.first
          return nil unless path_node.is_a?(Prism::StringNode)
          methods = ["GET"]
          if (kw = args.find { |a| a.is_a?(Prism::KeywordHashNode) })
            kw.elements.each do |el|
              next unless el.is_a?(Prism::AssocNode)
              k = el.key.is_a?(Prism::SymbolNode) ? el.key.unescaped : nil
              if k == "method" || k == "methods"
                methods = extract_string_list(el.value).map(&:upcase)
              end
            end
          end
          RouteAnnotation.new(path: path_node.unescaped, methods: methods)
        when :auth
          args = stmt.arguments&.arguments || []
          ability = nil
          if args.first.is_a?(Prism::StringNode) || args.first.is_a?(Prism::SymbolNode)
            ability = args.first.unescaped
          end
          AuthAnnotation.new(ability: ability)
        when :rate_limit
          max = 60
          per = 60
          args = stmt.arguments&.arguments || []
          if (kw = args.find { |a| a.is_a?(Prism::KeywordHashNode) })
            kw.elements.each do |el|
              next unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
              k = el.key.unescaped
              v = el.value.is_a?(Prism::IntegerNode) ? el.value.value : nil
              max = v if k == "max" && v
              per = v if (k == "per" || k == "decay_seconds") && v
            end
          end
          RateLimitAnnotation.new(max: max, per: per)
        when :permission
          args = stmt.arguments&.arguments || []
          return nil if args.empty?
          key_node = args.first
          return nil unless key_node.is_a?(Prism::StringNode) || key_node.is_a?(Prism::SymbolNode)
          key = key_node.unescaped.to_s.strip
          if key.empty?
            raise CompileError.new("permission() key cannot be empty", file: @file, line: stmt.location.start_line, col: stmt.location.start_column + 1)
          end
          kw_map = extract_keyword_literals(args)
          group_val = kw_map["group"] || kw_map["category"] || ""
          PermissionAnnotation.new(
            key: key,
            label: kw_map["label"].to_s,
            group: group_val.to_s,
            description: kw_map["description"].to_s,
            fallback: kw_map["fallback"].to_s,
            enforce: kw_map.key?("enforce") ? !!kw_map["enforce"] : true,
            line: stmt.location.start_line
          )
        when :admin
          args = stmt.arguments&.arguments || []
          kw_map = extract_keyword_literals(args)
          pos_group = if args.first.is_a?(Prism::StringNode) || args.first.is_a?(Prism::SymbolNode)
                        args.first.unescaped.to_s
                      end
          begin
            meta = Lyn::Admin.new(
              group: kw_map["group"] || pos_group || "General",
              type: kw_map["type"] || Lyn::Admin::ACTION,
              title: kw_map["title"],
              description: kw_map["description"].to_s,
              icon: kw_map["icon"].to_s,
              order: kw_map.key?("order") ? kw_map["order"].to_i : 100,
              group_order: kw_map["group_order"] || kw_map["groupOrder"],
              ability: kw_map["ability"],
              fields: kw_map["fields"].is_a?(Hash) ? kw_map["fields"] : {},
              columns: kw_map["columns"].is_a?(Array) ? kw_map["columns"] : [],
              confirm: kw_map["confirm"],
              danger: !!kw_map["danger"],
              auto_load: kw_map.key?("auto_load") ? kw_map["auto_load"] : kw_map["autoLoad"],
              submit_label: kw_map["submit_label"] || kw_map["submitLabel"],
              hidden: !!kw_map["hidden"]
            )
          rescue ArgumentError => e
            raise CompileError.new(e.message, file: @file, line: stmt.location.start_line, col: stmt.location.start_column + 1)
          end
          AdminAnnotation.new(meta: meta, line: stmt.location.start_line)
        end
      end

      def extract_keyword_literals(args)
        out = {}
        kw = args.find { |a| a.is_a?(Prism::KeywordHashNode) }
        return out unless kw
        kw.elements.each do |el|
          next unless el.is_a?(Prism::AssocNode)
          key = case el.key
                when Prism::SymbolNode, Prism::StringNode then el.key.unescaped
                else nil
                end
          out[key] = extract_literal(el.value) if key
        end
        out
      end

      def extract_literal(node)
        case node
        when Prism::StringNode, Prism::SymbolNode
          node.unescaped
        when Prism::IntegerNode
          node.value
        when Prism::FloatNode
          node.value
        when Prism::TrueNode
          true
        when Prism::FalseNode
          false
        when Prism::NilNode
          nil
        when Prism::ArrayNode
          node.elements.map { |e| extract_literal(e) }
        when Prism::HashNode, Prism::KeywordHashNode
          node.elements.each_with_object({}) do |el, h|
            next unless el.is_a?(Prism::AssocNode)
            k = extract_literal(el.key)
            h[k.to_s] = extract_literal(el.value) unless k.nil?
          end
        when Prism::CallNode
          if node.name == :-@ && node.receiver.is_a?(Prism::IntegerNode)
            -node.receiver.value
          elsif node.name == :-@ && node.receiver.is_a?(Prism::FloatNode)
            -node.receiver.value
          end
        when Prism::ConstantPathNode
          path = slice_node(node).sub(/\A::/, "")
          if path =~ /\A(?:Lyn::)?Admin::([A-Z_]+)\z/
            cname = Regexp.last_match(1)
            Lyn::Admin.const_get(cname) if Lyn::Admin.const_defined?(cname, false)
          end
        end
      end

      def extract_doc_comment(target_line)
        lines = @raw.lines(chomp: true)
        idx = target_line - 2
        comments = []
        while idx >= 0
          stripped = lines[idx].to_s.strip
          if stripped.start_with?("#")
            text = stripped.sub(/\A#+\s?/, "").strip
            comments.unshift(text) unless text.empty? || text.start_with?("frozen_string_literal:")
            idx -= 1
          elsif stripped.empty?
            break if !comments.empty?
            idx -= 1
          else
            break
          end
        end
        comments.first.to_s
      end

      def extract_string_list(node)
        case node
        when Prism::StringNode, Prism::SymbolNode
          [node.unescaped]
        when Prism::ArrayNode
          node.elements.flat_map { |e| extract_string_list(e) }
        else
          ["GET"]
        end
      end

      def extract_params(params_node)
        return [] unless params_node
        out = []
        params_node.requireds.each do |p|
          out << ParamDef.new(name: p.name.to_s, kind: :req) if p.respond_to?(:name)
        end
        params_node.optionals.each do |p|
          out << ParamDef.new(name: p.name.to_s, kind: :opt, default_code: slice_node(p.value))
        end
        if params_node.rest.is_a?(Prism::RestParameterNode) && params_node.rest.name
          out << ParamDef.new(name: params_node.rest.name.to_s, kind: :rest)
        end
        params_node.keywords.each do |p|
          case p
          when Prism::RequiredKeywordParameterNode
            out << ParamDef.new(name: p.name.to_s, kind: :keyreq)
          when Prism::OptionalKeywordParameterNode
            out << ParamDef.new(name: p.name.to_s, kind: :keyopt, default_code: slice_node(p.value))
          end
        end
        if params_node.keyword_rest.is_a?(Prism::KeywordRestParameterNode) && params_node.keyword_rest.name
          out << ParamDef.new(name: params_node.keyword_rest.name.to_s, kind: :keyrest)
        end
        out
      end

      def analyze_component(def_node, name, params, route, auth, rate_limit, permissions = [], admin = nil)
        state_vars = []
        context_vars = []
        live_vars = []
        call_specs = []
        derived_vars = []
        local_handlers = []
        page_bindings = []
        uses_page_path = false
        uses_nav = false
        reactive_names = {}

        stmts = def_node.body.is_a?(Prism::StatementsNode) ? def_node.body.body : []

        stmts.each do |stmt|
          # 1. `data, status, error, loading, run, progress = call(...)`
          if stmt.is_a?(Prism::MultiWriteNode) && call_invocation?(stmt.value)
            spec = extract_call_spec(stmt)
            call_specs << spec
            spec.vars.each_value { |v| reactive_names[v] = true if v }
            next
          end

          # 2. Single assignment: `x = state(...)`, `x = context(...)`, `x = live(...)`, `h = -> { ... }`, `d = expr`
          if stmt.is_a?(Prism::LocalVariableWriteNode)
            vname = stmt.name.to_s
            val = stmt.value
            if val.is_a?(Prism::CallNode) && val.receiver.nil?
              case val.name
              when :state
                args = val.arguments&.arguments || []
                init_node = args.first
                init_code = init_node ? slice_node(init_node) : "nil"
                state_vars << StateVar.new(name: vname, init_node: init_node, init_code: init_code, line: stmt.location.start_line)
                reactive_names[vname] = true
                next
              when :context
                args = val.arguments&.arguments || []
                raise CompileError.new("context() requires a key name", file: @file, line: stmt.location.start_line, col: stmt.location.start_column + 1) if args.empty?
                key_node = args[0]
                def_node_arg = args[1]
                context_vars << ContextVar.new(
                  name: vname,
                  key_code: slice_node(key_node),
                  default_code: def_node_arg ? slice_node(def_node_arg) : "nil",
                  key_node: key_node,
                  default_node: def_node_arg,
                  line: stmt.location.start_line
                )
                reactive_names[vname] = true
                next
              when :live
                args = val.arguments&.arguments || []
                raise CompileError.new("live() requires at least 1 argument", file: @file, line: stmt.location.start_line, col: stmt.location.start_column + 1) if args.empty?
                if args.length >= 2
                  live_vars << LiveVar.new(
                    name: vname,
                    channel_code: slice_node(args[0]),
                    init_code: slice_node(args[1]),
                    auto_expr_node: nil,
                    line: stmt.location.start_line
                  )
                else
                  live_vars << LiveVar.new(
                    name: vname,
                    channel_code: nil,
                    init_code: slice_node(args[0]),
                    auto_expr_node: args[0],
                    line: stmt.location.start_line
                  )
                end
                reactive_names[vname] = true
                next
              end
            end

            # Local handler lambda: `inc = -> { count += 1 }`
            if val.is_a?(Prism::LambdaNode) || (val.is_a?(Prism::CallNode) && val.receiver.nil? && val.name == :lambda && val.block)
              local_handlers << LocalHandler.new(name: vname, lambda_node: val, line: stmt.location.start_line)
              next
            end

            # Derived local reading any reactive variable or Page.path
            if reads_any_var?(val, reactive_names) || contains_page_path?(val)
              derived_vars << DerivedVar.new(name: vname, expr_node: val, expr_code: slice_node(val), line: stmt.location.start_line)
              reactive_names[vname] = true
              next
            end
          end

          # 3. Top-level reactive `Page.title(...)`, `Page.head(...)`, `Page.redirect(...)`
          if stmt.is_a?(Prism::CallNode) && page_call?(stmt)
            kind = stmt.name.to_s
            arg = stmt.arguments&.arguments&.first
            if arg && %w[title head redirect].include?(kind) && (reads_any_var?(arg, reactive_names) || contains_page_path?(arg))
              page_bindings << PageBinding.new(kind: kind, expr_node: arg, expr_code: slice_node(arg), line: stmt.location.start_line)
            end
          end
        end

        uses_page_path = contains_page_path?(def_node)
        has_events = component_has_events?(def_node)
        uses_nav = uses_page_path || contains_navigate?(def_node)

        is_interactive = !state_vars.empty? || !context_vars.empty? || !live_vars.empty? ||
                         !call_specs.empty? || !page_bindings.empty? || has_events || uses_page_path

        ComponentDef.new(
          name: name,
          params: params,
          prism_node: def_node,
          line: def_node.location.start_line,
          col: def_node.location.start_column + 1,
          state_vars: state_vars,
          context_vars: context_vars,
          live_vars: live_vars,
          call_specs: call_specs,
          derived_vars: derived_vars,
          local_handlers: local_handlers,
          page_bindings: page_bindings,
          uses_page_path: uses_page_path,
          is_interactive: is_interactive,
          uses_blocks: false,
          uses_server: false,
          uses_nav: uses_nav,
          route: route,
          auth: auth,
          rate_limit: rate_limit,
          permissions: permissions,
          admin: admin
        )
      end

      def call_invocation?(node)
        node.is_a?(Prism::CallNode) && node.receiver.nil? && node.name == :call
      end

      def extract_call_spec(multi_write)
        slots = %i[data status error loading run progress]
        vars = {}
        multi_write.lefts.each_with_index do |target, idx|
          break if idx >= slots.length
          if target.is_a?(Prism::LocalVariableTargetNode)
            vname = target.name.to_s
            vars[slots[idx]] = vname unless vname.start_with?("_")
          end
        end

        call_node = multi_write.value
        args = call_node.arguments&.arguments || []
        target_node = args.first
        raise CompileError.new("call() requires a URL or lambda target", file: @file, line: multi_write.location.start_line, col: multi_write.location.start_column + 1) unless target_node

        options = {}
        if (kw = args.find { |a| a.is_a?(Prism::KeywordHashNode) })
          kw.elements.each do |el|
            next unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
            options[el.key.unescaped] = { node: el.value, code: slice_node(el.value) }
          end
        end

        is_cb = target_node.is_a?(Prism::LambdaNode) ||
                (target_node.is_a?(Prism::CallNode) && target_node.receiver.nil? && target_node.name == :lambda)

        CallSpec.new(
          vars: vars,
          target_node: target_node,
          target_code: slice_node(target_node),
          options: options,
          is_callback: is_cb,
          line: multi_write.location.start_line
        )
      end

      def page_call?(node)
        node.is_a?(Prism::CallNode) &&
          node.receiver.is_a?(Prism::ConstantReadNode) &&
          node.receiver.name == :Page
      end

      def contains_page_path?(root)
        found = false
        walk_prism(root) do |n|
          if page_call?(n) && n.name == :path
            found = true
          end
        end
        found
      end

      def contains_navigate?(root)
        found = false
        walk_prism(root) do |n|
          if n.is_a?(Prism::CallNode) && n.receiver.nil? && n.name == :navigate
            found = true
          end
        end
        found
      end

      def reads_any_var?(root, var_set)
        return false if var_set.empty?
        found = false
        walk_prism(root) do |n|
          if n.is_a?(Prism::LocalVariableReadNode) && var_set[n.name.to_s]
            found = true
          end
        end
        found
      end

      def component_has_events?(def_node)
        jsx_ids = collect_jsx_ids(def_node)
        jsx_ids.any? { |id| jsx_has_events?(@jsx_nodes[id]) }
      end

      def jsx_has_events?(node)
        case node
        when ElementNode, ComponentNode
          return true if node.attrs.any? { |a| a.name =~ /\Aon[A-Z]/ }
          node.children.any? { |c| jsx_has_events?(c) }
        when FragmentNode
          node.children.any? { |c| jsx_has_events?(c) }
        when ExprNode
          res = Prism.parse(node.code)
          collect_jsx_ids(res.value).any? { |id| jsx_has_events?(@jsx_nodes[id]) }
        else
          false
        end
      end

      def collect_jsx_ids(prism_node)
        ids = []
        walk_prism(prism_node) do |n|
          if n.is_a?(Prism::CallNode) && n.receiver.nil? && n.name == :__lyn_jsx__
            arg = n.arguments&.arguments&.first
            ids << arg.value if arg.is_a?(Prism::IntegerNode)
          end
        end
        ids
      end

      def pure_browser_function?(def_node, fn_by_name)
        safe = true
        walk_prism(def_node.body) do |n|
          case n
          when Prism::ConstantReadNode, Prism::ConstantPathNode
            cname = slice_node(n).split("::").first
            safe = false if SERVER_ONLY_CONSTANTS.include?(cname) || cname =~ /\A[A-Z]/
          when Prism::GlobalVariableReadNode, Prism::GlobalVariableWriteNode,
               Prism::InstanceVariableReadNode, Prism::InstanceVariableWriteNode
            safe = false
          when Prism::CallNode
            if n.receiver.nil?
              m = n.name.to_s
              unless BROWSER_SAFE_METHODS.include?(m) || fn_by_name.key?(m) || %w[p puts raise].include?(m)
                safe = false
              end
            end
          end
        end
        safe
      end

      def mark_handler_server_calls(comp, fn_by_name)
        # 1. Local handlers
        comp.local_handlers.each do |lh|
          scan_calls_for_server(lh.lambda_node, fn_by_name, comp)
        end
        # 2. call() callback targets
        comp.call_specs.each do |cs|
          scan_calls_for_server(cs.target_node, fn_by_name, comp) if cs.is_callback
        end
        # 3. live() initializers (so live.js can refresh via /_lyn/rpc on push events)
        comp.live_vars.each do |lv|
          res = Prism.parse(lv.init_code)
          scan_calls_for_server(res.value, fn_by_name, comp)
        end
        # 4. Event attributes in JSX
        collect_jsx_ids(comp.prism_node).each do |id|
          walk_jsx(@jsx_nodes[id]) do |jnode|
            next unless jnode.is_a?(ElementNode) || jnode.is_a?(ComponentNode)
            jnode.attrs.each do |attr|
              next unless attr.name =~ /\Aon[A-Z]/ && attr.kind == :expr
              res = Prism.parse(attr.value)
              scan_calls_for_server(res.value, fn_by_name, comp)
            end
          end
        end
      end

      def scan_calls_for_server(prism_node, fn_by_name, comp)
        walk_prism(prism_node) do |n|
          next unless n.is_a?(Prism::CallNode) && n.receiver.nil?
          fname = n.name.to_s
          if (fn = fn_by_name[fname])
            fn.called_from_handlers = true
            comp.uses_server = true
          end
        end
      end

      def walk_jsx(node, &block)
        yield node
        case node
        when ElementNode, ComponentNode
          node.children.each { |c| walk_jsx(c, &block) }
        when FragmentNode
          node.children.each { |c| walk_jsx(c, &block) }
        when ExprNode
          res = Prism.parse(node.code)
          collect_jsx_ids(res.value).each { |id| walk_jsx(@jsx_nodes[id], &block) }
        end
      end

      def walk_prism(node, &block)
        return unless node
        yield node
        node.compact_child_nodes.each { |child| walk_prism(child, &block) }
      end
    end
  end
end
