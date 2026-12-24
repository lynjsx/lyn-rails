# frozen_string_literal: true

require "prism"
require_relative "../errors"
require_relative "../admin"
require_relative "../permissions"
require_relative "jsx_ast"
require_relative "jsx_parser"
require_relative "rb_to_js"
require_relative "flow"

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

      ParamDef = Struct.new(:name, :kind, :default_code, :line, keyword_init: true)
      # kind: :req, :opt, :keyreq, :keyopt, :rest, :keyrest

      StateVar = Struct.new(:name, :init_node, :init_code, :line, keyword_init: true)
      ContextVar = Struct.new(:name, :key_code, :default_code, :key_node, :default_node, :line, keyword_init: true)
      LiveVar = Struct.new(:name, :channel_code, :init_code, :auto_expr_node, :line, keyword_init: true)
      CallSpec = Struct.new(
        :vars, :target_node, :target_code, :options, :is_callback, :line,
        keyword_init: true
      )
      # The variables `call()` gives, in order (`data, status, error, loading, run, progress, error_data, code = call(...)`)
      CALL_SLOTS = %i[data status error loading run progress error_data code].freeze
      # The reactive ones (all but run), with the name call.js gives each (its `vars` keys)
      CALL_STATE_SLOTS = {
        data: "data", status: "status", error: "error", loading: "loading", progress: "progress",
        error_data: "errorData", code: "code"
      }.freeze

      RouteAnnotation = Struct.new(:path, :methods, keyword_init: true)
      AuthAnnotation = Struct.new(:ability, keyword_init: true)
      RateLimitAnnotation = Struct.new(:max, :per, keyword_init: true)
      PermissionAnnotation = Struct.new(:key, :label, :group, :description, :fallback, :enforce, :line, keyword_init: true)
      AdminAnnotation = Struct.new(:meta, :line, keyword_init: true)
      MiddlewareAnnotation = Struct.new(:names, keyword_init: true)

      ServiceAnnotation = Struct.new(:name, keyword_init: true)

      ComponentDef = Struct.new(
        :name, :params, :prism_node, :line, :col,
        :state_vars, :context_vars, :live_vars, :call_specs,
        :flow, :uses_page_path,
        :is_interactive, :uses_blocks, :uses_server, :uses_nav,
        :route, :auth, :rate_limit, :permissions, :admin, :middleware,
        keyword_init: true
      )

      FunctionDef = Struct.new(
        :name, :params, :prism_node, :line, :col,
        :route, :auth, :rate_limit, :permissions, :admin, :doc, :middleware, :service,
        :called_from_handlers, :can_run_in_browser, :browser_reason,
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

      # Ruby's syntax error in a {...} of the markup, at its line: the compiled file has the expression as it is
      # written, so it wouldn't load (and the browser's copy of it can't be made)
      def check_markup_syntax
        check = lambda do |code, line, col, code_line|
          res = Prism.parse(code.to_s)
          next unless res.failure?
          err = res.errors.first
          raise CompileError.new(err.message, file: @file, line: (code_line || line) + err.location.start_line - 1, col: col)
        end
        walk = lambda do |node|
          case node
          when JsxAst::ExprNode
            check.call(node.code, node.line, node.col, node.code_line)
          when JsxAst::ElementNode, JsxAst::ComponentNode
            node.attrs.each { |a| check.call(a.value, a.line, a.col, a.code_line) if a.kind == :expr }
          end
          (node.respond_to?(:children) && node.children || []).each { |c| walk.call(c) }
        end
        @jsx_nodes.each { |n| walk.call(n) }
      end

      # Where to show an operator with nothing after it (`total = 1 +` and then `end`): Prism names the token that can't
      # follow it, at the start of a later line (or, before Prism 1.0, the end of the operator's line); the place to fix
      # is the operator
      def dangling_operator_at(src, message, line, col)
        return [line, col] unless message.include?("expected an expression after the operator")
        lines = src.split("\n", -1)
        target = line
        if lines[line - 1].to_s[0, col].to_s.strip.empty?
          target -= 1
          target -= 1 while target >= 1 && lines[target - 1].to_s.match?(/\A\s*(#.*)?\z/)
          return [line, col] if target < 1
        end
        code = lines[target - 1].to_s.rstrip
        code = code.sub(/\s+#[^"'`]*\z/, "") unless code.match?(%r{[-+*/%&|^<>=!~,.]\z|\b(and|or|not)\z})
        return [line, col] if target == line && col < code.length
        [target, [code.length - 1, 0].max]
      end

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
          line, col = dangling_operator_at(parsed_jsx.ruby_source, err.message, loc.start_line, loc.start_column)
          raise CompileError.new(err.message, file: @file, line: line, col: col + 1)
        end

        @ruby_src = parsed_jsx.ruby_source
        @jsx_nodes = parsed_jsx.nodes
        check_markup_syntax
        @components = []
        @functions = []
        @top_level_stmts = []
        @module_name = nil

        body = prism_res.value.statements&.body || []
        body, @private_names = apply_visibility(namespace_body(body))
        @def_names = body.grep(Prism::DefNode).map { |d| d.name.to_s }
        misplaced_directive_error!(body)
        pending_route = nil
        pending_auth = nil
        pending_rate = nil
        pending_permissions = []
        pending_admin = nil
        pending_middleware = []
        pending_service = nil
        first_ann_line = nil

        waiting = {} # directive name => its statement, until the def they belong to
        body.each do |stmt|
          # Check top-level route/auth/rate_limit/permission/admin DSL declarations above `def`
          if (ann = extract_annotation(stmt))
            if waiting.key?(stmt.name) && %i[auth rate_limit admin service].include?(stmt.name)
              # Only the last one counted: `auth` under `auth "admin"` let every signed-in user in
              directive_error!(stmt, "a second #{stmt.name} for the same def: keep one of them")
            end
            waiting[stmt.name] = stmt
            first_ann_line ||= stmt.location.start_line
            case ann
            when RouteAnnotation then pending_route = ann
            when AuthAnnotation then pending_auth = ann
            when RateLimitAnnotation then pending_rate = ann
            when PermissionAnnotation then pending_permissions << ann
            when AdminAnnotation then pending_admin = ann
            when MiddlewareAnnotation then pending_middleware.concat(ann.names)
            when ServiceAnnotation then pending_service = ann.name
            end
            next
          end

          if stmt.is_a?(Prism::DefNode)
            if name_of_component?(stmt) && waiting.key?(:admin)
              directive_error!(waiting[:admin], "admin is for functions and does not protect #{stmt.name}: use auth")
            end
            if pending_service && (name_of_component?(stmt) || pending_route)
              directive_error!(waiting[:service], "service is for server functions the browser or another node calls, not for " \
                                                  "#{pending_route ? "endpoints" : "components"}: #{stmt.name}")
            end
            waiting = {}
            name = stmt.name.to_s
            params = extract_params(stmt.parameters)
            loc = stmt.location
            doc_line = first_ann_line || loc.start_line
            if name[0] =~ /[A-Z]/
              comp = analyze_component(stmt, name, params, pending_route, pending_auth, pending_rate, pending_permissions, pending_admin)
              comp.middleware = pending_middleware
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
                middleware: pending_middleware,
                service: pending_service,
                called_from_handlers: false,
                can_run_in_browser: false
              )
              @functions << fn
            end
            pending_route = pending_auth = pending_rate = pending_admin = pending_service = first_ann_line = nil
            pending_permissions = []
            pending_middleware = []
          else
            detached_directive_error!(waiting)
            @top_level_stmts << stmt
          end
        end
        detached_directive_error!(waiting)

        fn_by_name = @functions.each_with_object({}) { |f, h| h[f.name] = f }
        @functions.each do |fn|
          # With a guard it stays on the server: in the browser the guard doesn't run, and anyone can read the code
          fn.browser_reason = if fn.route || fn.auth || fn.admin || fn.rate_limit || !Array(fn.permissions).empty? ||
                                 !Array(fn.middleware).empty?
                                "it has a guard (route, auth, admin, rate_limit, permission or middleware), which runs only on the server"
                              elsif fn.service
                                "it belongs to the #{fn.service} service"
                              else
                                browser_obstacle(fn.prism_node, fn_by_name)
                              end
          fn.can_run_in_browser = fn.browser_reason.nil?
        end

        # Mark lowercase functions invoked from component event handlers or call() callbacks as server RPCs
        @components.each do |comp|
          mark_handler_server_calls(comp, fn_by_name)
        end
        @functions.each { |fn| private_call_error!(fn) }
        @functions.each { |fn| unreachable_guard_error!(fn) }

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

      # `module Shop::Ui::Pages ... end` around the whole file is its namespace: what stands in it is read as if it stood
      # at the top. Defs are still found by name. `module Money` (one name) stays what it is in Ruby, a module of helpers.
      def namespace_body(body)
        spaces = body.select { |s| s.is_a?(Prism::ModuleNode) && s.constant_path.is_a?(Prism::ConstantPathNode) }
        return body if spaces.empty?

        space = spaces.first
        name = space.constant_path.slice
        if spaces[1]
          directive_error!(spaces[1], "module #{name} must hold the whole file: a file has one such module, so put #{spaces[1].constant_path.slice} into a file of its own")
        elsif body.size > 1
          outside = body.find { |stmt| !stmt.equal?(space) }
          code = slice_node(outside).lines.first.strip
          place = body.first.equal?(space) ? "above the module's last end" : "below the line module #{name}"
          directive_error!(outside, "module #{name} must hold the whole file: move #{code} #{place}")
        end
        directive_error!(space, "Lyn:: is for the framework: give the module your own name") if name.match?(/\A(::)?Lyn::/)
        space.body&.body || []
      end

      def slice_node(node)
        return "" unless node
        @ruby_src.byteslice(node.location.start_offset, node.location.length)
      end

      def name_of_component?(def_node)
        def_node.name.to_s.match?(/\A[A-Z]/)
      end

      # A directive that can't do what it says is an error. Dropping it, as before, left the function or page it was
      # meant to protect open to everyone, with nothing to show for it.
      def directive_error!(stmt, message)
        raise CompileError.new(message, file: @file, line: stmt.location.start_line, col: stmt.location.start_column + 1)
      end

      def detached_directive_error!(waiting)
        return if waiting.empty?
        name, stmt = waiting.first
        directive_error!(stmt, "#{name} must stand directly above the def it is for")
      end

      DIRECTIVES = %w[route auth rate_limit permission admin middleware service].freeze

      # A directive where Ruby doesn't read it as one, or under a name that is only nearly one: the app would start, or say
      # nothing in `lynr check`, and the function wouldn't have its guard
      def misplaced_directive_error!(body)
        # (a module that is mixed in can have methods of any name)
        mixes_in = body.any? { |stmt| stmt.is_a?(Prism::CallNode) && stmt.receiver.nil? && %i[include extend].include?(stmt.name) }
        body.each_with_index do |stmt, i|
          if stmt.is_a?(Prism::DefNode)
            lost_directives(stmt.body, false) { |lost| directive_error!(lost, "#{lost.name} stands above the def it is for, not inside it") }
          elsif stmt.is_a?(Prism::CallNode)
            directive_error!(stmt, "#{stmt.name} takes no receiver here: write #{stmt.name} alone") if stmt.receiver.is_a?(Prism::SelfNode) && directive?(stmt)
            following = body[i + 1..].find { |one| !(one.is_a?(Prism::CallNode) && one.receiver.nil? && DIRECTIVES.include?(one.name.to_s)) }
            meant = meant_directive(stmt) if following.is_a?(Prism::DefNode) && !mixes_in
            directive_error!(stmt, "there is no directive #{stmt.name}: did you mean #{meant}?") if meant
          else
            lost_directives(stmt, true) { |lost| directive_error!(lost, "#{lost.name} stands alone above the def it is for, without a condition") }
          end
        end
      end

      def directive?(node) = DIRECTIVES.include?(node.name.to_s) && !@def_names.include?(node.name.to_s)

      # The statements in node (those of its conditions and blocks too, not other defs) that can only be directives: their
      # value isn't used, and what they are given is written out
      def lost_directives(node, all, &found)
        case node
        when Prism::StatementsNode
          node.body.each_with_index do |stmt, i|
            next lost_directives(stmt, all, &found) unless stmt.is_a?(Prism::CallNode)
            next unless stmt.receiver.nil? && stmt.block.nil? && directive?(stmt)
            given = stmt.arguments&.arguments || []
            literal = given.all? { |a| literal_name(a) || a.is_a?(Prism::KeywordHashNode) }
            # (a bare name can be a method of the app's own, and the last statement is what a function returns)
            found.call(stmt) if all || (literal && (given.any? || (stmt.name == :auth && i < node.body.length - 1)))
          end
        when Prism::IfNode, Prism::UnlessNode, Prism::ElseNode, Prism::BeginNode
          node.compact_child_nodes.each { |child| lost_directives(child, all, &found) }
        end
      end

      # The directive that a name is a slip of (atuh, Auth, permision, rate_limits), if it is one
      def meant_directive(call)
        name = call.name.to_s
        return if !call.receiver.nil? || call.block || DIRECTIVES.include?(name) || @def_names.include?(name)
        return if Object.private_method_defined?(name) || Module.method_defined?(name) || Module.private_method_defined?(name)
        DIRECTIVES.find { |one| name.downcase.delete("_") == one.delete("_") || slip?(name.downcase, one) }
      end

      # One letter more, less, another, or two changed places; two of these in a long name
      def slip?(name, word)
        rows = [(0..word.length).to_a]
        name.each_char.with_index(1) do |a, i|
          rows << word.each_char.with_index(1).inject([i]) do |row, (b, j)|
            least = [rows[-1][j] + 1, row[-1] + 1, rows[-1][j - 1] + (a == b ? 0 : 1)].min
            least = [least, rows[-2][j - 2] + 1].min if i > 1 && j > 1 && a == word[j - 2] && name[i - 2] == b
            row << least
          end
        end
        rows[-1][-1] <= (word.length > 6 ? 2 : 1)
      end

      # `private` (alone, with names, or before a def) marks functions only this file's server code calls. The compiled
      # module's methods are module methods, which Ruby's own `private` leaves public, so it is settled here: the
      # statements without those lines, and { name => true } of the private ones.
      def apply_visibility(body)
        names = {}
        hidden = false
        out = []
        body.each do |stmt|
          mode = stmt.name if stmt.is_a?(Prism::CallNode) && stmt.receiver.nil? && %i[private public].include?(stmt.name)
          if mode.nil?
            names[stmt.name.to_s] = hidden if stmt.is_a?(Prism::DefNode)
            out << stmt
            next
          end
          args = stmt.arguments&.arguments || []
          hidden = mode == :private if args.empty?
          args.flat_map { |a| a.is_a?(Prism::ArrayNode) ? a.elements : [a] }.each do |a|
            if a.is_a?(Prism::DefNode)
              names[a.name.to_s] = mode == :private
              out << a
            elsif (name = literal_name(a))
              names[name] = mode == :private
            else
              directive_error!(stmt, "#{mode} takes function names written out: #{mode} :helper")
            end
          end
        end
        [out, names.select { |_, v| v }]
      end

      # A private function that browser code calls would answer anyone at /_lyn/rpc
      def private_call_error!(fn)
        return unless @private_names[fn.name] && (fn.called_from_handlers || fn.route)
        how = fn.route ? "is an endpoint" : "is called from an event handler, call() or live()"
        directive_error!(fn.prism_node, "#{fn.name} is private, but it #{how}, which lets anyone call it: " \
                                        "remove private, or call it from a function that isn't")
      end

      # Guards check calls from outside: the browser, HTTP, the Admin Console. Above a function only this app's own Ruby
      # calls (a page while it renders, another function) a guard never ran, and whoever could reach that caller got in.
      def unreachable_guard_error!(fn)
        return if fn.route || fn.admin || fn.called_from_handlers
        guard = if fn.auth then "auth"
                elsif fn.rate_limit then "rate_limit"
                elsif Array(fn.permissions).any?(&:enforce) then "permission"
                elsif !Array(fn.middleware).empty? then "middleware"
                end
        return unless guard
        directive_error!(fn.prism_node, "#{guard} above #{fn.name} never runs: #{fn.name} is not an endpoint, an admin function or " \
                                        "called from an event handler, call() or live(). Guard the page or function that calls it")
      end

      # [positional arguments, { keyword => value node }] of a directive; anything else is an error
      def directive_args(stmt, keywords)
        directive_error!(stmt, "#{stmt.name} doesn't take a block") if stmt.block
        nodes = stmt.arguments&.arguments || []
        kw_nodes, positional = nodes.partition { |a| a.is_a?(Prism::KeywordHashNode) }
        kw = {}
        kw_nodes.flat_map(&:elements).each do |el|
          name = el.key.unescaped if el.is_a?(Prism::AssocNode) && (el.key.is_a?(Prism::SymbolNode) || el.key.is_a?(Prism::StringNode))
          unless name && keywords.include?(name)
            directive_error!(stmt, "#{stmt.name} has no option '#{name || slice_node(el)}' (it has: #{keywords.join(', ')})") unless keywords.empty?
            directive_error!(stmt, "#{stmt.name} takes no options")
          end
          kw[name] = el.value
        end
        [positional, kw]
      end

      # The text of a "string" or :symbol; nil for any other code, or when it is blank
      def literal_name(node)
        return nil unless node.is_a?(Prism::StringNode) || node.is_a?(Prism::SymbolNode)
        text = node.unescaped.to_s.strip
        text.empty? ? nil : text
      end

      def literal_flag!(stmt, name, node)
        return if node.nil? || node.is_a?(Prism::TrueNode) || node.is_a?(Prism::FalseNode)
        directive_error!(stmt, "#{stmt.name} #{name}: must be true or false, written out")
      end

      HTTP_METHODS = %w[GET POST PUT PATCH DELETE HEAD OPTIONS ANY].freeze

      ADMIN_OPTIONS = %w[group type title description icon order group_order groupOrder ability fields columns confirm
                         danger auto_load autoLoad submit_label submitLabel hidden].freeze

      def extract_annotation(stmt)
        return nil unless stmt.is_a?(Prism::CallNode) && stmt.receiver.nil?

        case stmt.name
        when :middleware
          args, = directive_args(stmt, [])
          names = args.map do |a|
            if a.is_a?(Prism::ConstantReadNode) || a.is_a?(Prism::ConstantPathNode)
              slice_node(a)
            else
              literal_name(a) || directive_error!(stmt, "middleware takes names or classes written out: middleware :verified, AuditLog")
            end
          end
          directive_error!(stmt, "middleware needs at least one name: middleware :verified") if names.empty?
          MiddlewareAnnotation.new(names: names)
        when :service
          args, = directive_args(stmt, [])
          name = literal_name(args.first)
          unless args.length == 1 && name&.match?(/\A[a-zA-Z][a-zA-Z0-9_-]*\z/)
            directive_error!(stmt, "service takes one name written out, of letters, digits, - and _: service \"billing\"")
          end
          ServiceAnnotation.new(name: name)
        when :route
          args, kw = directive_args(stmt, %w[method methods])
          unless args.length == 1 && args.first.is_a?(Prism::StringNode)
            directive_error!(stmt, "route takes one path written out: route \"/orders\", method: \"POST\"")
          end
          # (What it couldn't read became a GET: a function that changes something, open to every link)
          methods = kw.empty? ? ["GET"] : kw.values.flat_map { |node| extract_string_list(node) }.map { |one| one.to_s.upcase }
          unless kw.length < 2 && methods.any? && (methods - HTTP_METHODS).empty?
            directive_error!(stmt, "route method: takes HTTP methods written out (#{HTTP_METHODS.join(", ")})")
          end
          RouteAnnotation.new(path: args.first.unescaped, methods: methods)
        when :auth
          args, = directive_args(stmt, [])
          ability = literal_name(args.first)
          if args.length > 1 || (args.any? && ability.nil?)
            # (It let any signed-in user in: the ability it couldn't read was left out)
            directive_error!(stmt, "auth takes nothing, or one ability written out: auth \"admin\"")
          end
          AuthAnnotation.new(ability: ability)
        when :rate_limit
          max = 60
          per = 60
          args, kw = directive_args(stmt, %w[max per decay_seconds])
          values = kw.transform_values { |v| v.is_a?(Prism::IntegerNode) ? v.value : nil }
          unless args.empty? && values.values.none?(&:nil?) && values.all? { |k, v| v >= (k == "max" ? 0 : 1) }
            directive_error!(stmt, "rate_limit takes plain numbers: rate_limit max: 5, per: 60")
          end
          max = values["max"] if values["max"]
          per = values["per"] || values["decay_seconds"] || per
          RateLimitAnnotation.new(max: max, per: per)
        when :permission
          args = stmt.arguments&.arguments || []
          names, kw = directive_args(stmt, %w[label group category description fallback enforce])
          key = literal_name(names.first)
          directive_error!(stmt, "permission() needs a key") if names.empty?
          if key.nil? && (names.first.is_a?(Prism::StringNode) || names.first.is_a?(Prism::SymbolNode))
            directive_error!(stmt, "permission() key cannot be empty")
          end
          directive_error!(stmt, "permission takes one key written out: permission \"tasks.edit\"") if key.nil? || names.length > 1
          literal_flag!(stmt, "enforce", kw["enforce"])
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
          _, kw = directive_args(stmt, ADMIN_OPTIONS)
          if kw["ability"] && !kw["ability"].is_a?(Prism::NilNode) && literal_name(kw["ability"]).nil?
            directive_error!(stmt, "admin ability: must be written out: ability: \"users.manage\"")
          end
          literal_flag!(stmt, "hidden", kw["hidden"])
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
          [nil]
        end
      end

      def extract_params(params_node)
        return [] unless params_node
        out = []
        params_node.requireds.each do |p|
          out << ParamDef.new(name: p.name.to_s, kind: :req) if p.respond_to?(:name)
        end
        params_node.optionals.each do |p|
          out << ParamDef.new(name: p.name.to_s, kind: :opt, default_code: slice_node(p.value), line: p.location.start_line)
        end
        if params_node.rest.is_a?(Prism::RestParameterNode) && params_node.rest.name
          out << ParamDef.new(name: params_node.rest.name.to_s, kind: :rest)
        end
        params_node.keywords.each do |p|
          case p
          when Prism::RequiredKeywordParameterNode
            out << ParamDef.new(name: p.name.to_s, kind: :keyreq)
          when Prism::OptionalKeywordParameterNode
            out << ParamDef.new(name: p.name.to_s, kind: :keyopt, default_code: slice_node(p.value), line: p.location.start_line)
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

        if def_node.body.is_a?(Prism::BeginNode) && def_node.body.begin_keyword_loc.nil?
          raise CompileError.new("The component #{name} can't have a rescue or ensure of its own: put the code that may fail in " \
                                 "begin ... rescue ... end, or in a server function", file: @file, line: def_node.location.start_line, col: def_node.location.start_column + 1)
        end
        stmts = def_node.body.is_a?(Prism::StatementsNode) ? def_node.body.body : []

        stmts.each do |stmt|
          # 1. `data, status, error, loading, run, progress, error_data, code = call(...)`
          if stmt.is_a?(Prism::MultiWriteNode) && call_invocation?(stmt.value)
            call_specs << extract_call_spec(stmt)
            next
          end

          # 2. Single assignment: `x = state(...)`, `x = context(...)`, `x = live(...)`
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
                next
              end
            end
          end
        end

        # 3. Every other statement: locals computed from state, handlers kept in locals, Page.* effects, and what the
        # component returns, also when if/else decides them
        flow = Flow.new(def_node: def_node, params: params, jsx_nodes: @jsx_nodes, file: @file,
                        functions: @def_names).run

        uses_page_path = contains_page_path?(def_node)
        has_events = component_has_events?(def_node)
        uses_nav = uses_page_path || contains_navigate?(def_node)

        is_interactive = !state_vars.empty? || !context_vars.empty? || !live_vars.empty? ||
                         !call_specs.empty? || has_events || uses_page_path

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
          flow: flow,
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
        slots = CALL_SLOTS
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

      # Constants browser code can name: JSON (generate/parse), browser objects, and the types and errors a
      # rescue, is_a? or case/when can test. Any other constant is the server's.
      BROWSER_CONSTANTS = (%w[
        JSON Math Permissions Lyn String Symbol Integer Float Numeric Array Hash NilClass TrueClass FalseClass Proc
        Object StandardError Exception RuntimeError ArgumentError TypeError NoMethodError NameError KeyError
        IndexError RangeError ZeroDivisionError FloatDomainError RpcError ValidationError AuthError
      ] + RbToJs::BROWSER_GLOBALS).freeze

      # Why a helper can't be sent to the browser, or nil when it can (the browser compiler still has to translate
      # it: see JsEmitter#settle_browser_fns)
      def browser_obstacle(def_node, fn_by_name)
        reason = nil
        walk_prism(def_node.body) do |n|
          next if reason
          case n
          when Prism::ConstantReadNode, Prism::ConstantPathNode
            cname = slice_node(n).delete_prefix("::").split("::").first
            if SERVER_ONLY_CONSTANTS.include?(cname) || !BROWSER_CONSTANTS.include?(cname)
              reason = "it uses #{slice_node(n)}, which only the server has"
            end
          when Prism::GlobalVariableReadNode, Prism::GlobalVariableWriteNode
            reason = "it uses the global #{n.name}"
          when Prism::InstanceVariableReadNode, Prism::InstanceVariableWriteNode
            reason = "it uses #{n.name}, which only the server has"
          when Prism::CallNode
            if n.receiver.nil?
              m = n.name.to_s
              unless BROWSER_SAFE_METHODS.include?(m) || fn_by_name.key?(m) || BROWSER_KERNEL.include?(m) ||
                     RbToJs::BROWSER_GLOBALS.include?(m)
                reason = "it calls #{m}, which the browser doesn't have"
              end
            end
          end
        end
        reason
      end

      # Receiverless calls of Ruby's own the browser compiler translates
      BROWSER_KERNEL = %w[p puts print pp raise fail lambda proc loop Integer Float String Array].freeze

      def mark_handler_server_calls(comp, fn_by_name)
        # 1. Local handlers
        comp.flow.handlers.each { |node| scan_calls_for_server(node, fn_by_name, comp) }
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
