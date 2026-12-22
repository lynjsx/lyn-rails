# frozen_string_literal: true

require "prism"
require_relative "compiler/analyzer"
require_relative "http/param_types"

module Lyn
  class Project
    # The component graph Lyn Studio draws: every component with its props, the components it renders (and the props
    # it passes them), the pages and the layouts around them, and the contexts each component reads or writes: shared
    # browser state (context("key", default)) and the request's values on the server (Lyn::Runtime::ContextStore).
    #
    # Every .lynr file is read again with the compiler's own Analyzer (Prism and the JSX parser), so a file that doesn't
    # compile is listed in problems and the rest is still drawn. Pages and layouts are found the way the router finds
    # them (route above a def, or pages/ with Layout.lynr per folder).
    def graph
      files = discover_files
      analysed = {}
      problems = []
      files.each do |file|
        analysed[file] = Compiler::Analyzer.new(File.read(file, encoding: "UTF-8"), file: file).analyze
      rescue CompileError => e
        problems << { "file" => graph_display(file), "line" => e.line.to_i, "message" => e.raw_message }
      rescue SystemCallError, ArgumentError, EncodingError => e
        problems << { "file" => graph_display(file), "line" => 0, "message" => e.message }
      end

      # A component's id is its name (tags find components by name), or file:Name for a name declared in more than one
      # file (the Layout of each pages/ folder)
      declared = Hash.new(0)
      analysed.each_value { |a| a.components.map(&:name).uniq.each { |n| declared[n] += 1 } }
      id_of = ->(file, name) { declared[name] > 1 ? "#{graph_display(file)}:#{name}" : name }
      # As the renderer finds a tag: in the same file first, then by name in the project (the last file read wins)
      by_name = {}
      analysed.each { |file, a| a.components.each { |c| by_name[c.name] = id_of.call(file, c.name) } }

      pages_dir = @config.pages_path
      layouts_by_dir = {}
      analysed.each do |file, a|
        next unless pages_dir && file.start_with?(pages_dir + File::SEPARATOR)
        layouts_by_dir[File.dirname(file)] = id_of.call(file, "Layout") if a.components.any? { |c| c.name == "Layout" }
      end

      contexts = {}
      use_context = lambda do |kind, key, who, access, default = nil|
        id = "#{kind}:#{key}"
        ctx = (contexts[id] ||= { "id" => id, "key" => key, "kind" => kind, "default" => nil, "readers" => [], "writers" => [] })
        ctx["default"] ||= default
        list = ctx[access == "write" ? "writers" : "readers"]
        list << who unless list.include?(who)
      end

      components = []
      analysed.each do |file, a|
        in_pages = pages_dir && file.start_with?(pages_dir + File::SEPARATOR)
        own = a.components.to_h { |c| [c.name, id_of.call(file, c.name)] }

        # Request values on the server: plain functions read and set them too
        a.functions.each do |fn|
          graph_server_context(fn.prism_node, a.jsx_nodes).each { |key, access| use_context.call("server", key, fn.name, access) }
        end

        a.components.each do |comp|
          id = own[comp.name]
          kind = "component"
          route = nil
          layouts = []
          if in_pages && comp.name == "Layout"
            kind = "layout"
          elsif in_pages && comp.name == "NotFound"
            kind = "page"
            route = "/*"
          elsif (route = comp.route&.path || (in_pages && derive_page_pattern(file, pages_dir, comp)) || nil)
            kind = "page"
          end
          layouts = collect_layouts_for(file, pages_dir, layouts_by_dir) if kind == "page" && in_pages

          renders = []
          graph_tags(graph_jsx_ids(comp.prism_node), a.jsx_nodes) do |tag|
            # (key and permission are the renderer's, not props: see RubyEmitter#build_component_call_ruby)
            props = tag.attrs.map(&:name) - %w[key permission]
            props << "children" unless tag.children.empty?
            short = tag.name.split("::").last
            renders << { "component" => own[tag.name] || own[short] || by_name[tag.name] || by_name[short],
                         "tag" => tag.name, "props" => props.uniq, "line" => tag.line }
          end

          uses = []
          comp.context_vars.each do |cv|
            key = graph_literal(cv.key_node) || cv.key_code
            access = graph_writes?(comp.prism_node, a.jsx_nodes, cv.name, cv.line) ? "write" : "read"
            use_context.call("client", key, id, "read", cv.default_node ? cv.default_code : nil)
            use_context.call("client", key, id, "write") if access == "write"
            uses << { "id" => "client:#{key}", "key" => key, "kind" => "client", "access" => access, "variable" => cv.name }
          end
          graph_server_context(comp.prism_node, a.jsx_nodes).each do |key, access|
            use_context.call("server", key, id, access)
            uses << { "id" => "server:#{key}", "key" => key, "kind" => "server", "access" => access }
          end

          components << {
            "id" => id,
            "name" => comp.name,
            "file" => graph_display(file),
            "line" => comp.line,
            "kind" => kind,
            "route" => route,
            "layouts" => layouts,
            "props" => comp.params.map { |p| graph_prop(p) },
            "renders" => renders,
            "contexts" => uses
          }
        end
      end

      # What the bootstrap sets for every request (ContextStore.define / set)
      bp = @config.bootstrap_path
      if bp && File.file?(bp)
        result = Prism.parse(File.read(bp, encoding: "UTF-8"))
        graph_server_context(result.value, []).each { |key, access| use_context.call("server", key, graph_display(bp), access) }
      end

      components.sort_by! { |c| [c["file"], c["line"]] }
      { "components" => components, "contexts" => contexts.keys.sort.map { |k| contexts[k] }, "problems" => problems }
    end

    private

    def graph_display(file)
      root = @config.root.chomp(File::SEPARATOR) + File::SEPARATOR
      file.to_s.start_with?(root) ? file.to_s.delete_prefix(root) : file.to_s
    end

    # A prop as Studio shows it. Ruby has no types; a page's `id: Integer` (a type in place of a default) is its type
    def graph_prop(param)
      default = param.default_code
      if default && Http::ParamTypes.required_marker?(default)
        return { "name" => param.name, "type" => default.strip, "required" => true, "default" => nil }
      end
      { "name" => param.name, "type" => "", "required" => %i[req keyreq].include?(param.kind), "default" => default }
    end

    # The ids of the JSX trees (__lyn_jsx__(n)) in a piece of Ruby
    def graph_jsx_ids(node)
      ids = []
      graph_walk(node) do |n|
        next unless n.is_a?(Prism::CallNode) && n.receiver.nil? && n.name == :__lyn_jsx__
        arg = n.arguments&.arguments&.first
        ids << arg.value if arg.is_a?(Prism::IntegerNode)
      end
      ids
    end

    # Yields every component tag in the trees, nested ones (in {...} and in attribute values) included
    def graph_tags(ids, jsx_nodes, &block)
      ids.each { |id| graph_tag_walk(jsx_nodes[id], jsx_nodes, &block) }
    end

    def graph_tag_walk(node, jsx_nodes, &block)
      case node
      when Compiler::JsxAst::ComponentNode, Compiler::JsxAst::ElementNode
        yield node if node.is_a?(Compiler::JsxAst::ComponentNode)
        node.attrs.each { |attr| graph_tags(graph_jsx_ids(graph_parse(attr.value)), jsx_nodes, &block) if attr.kind == :expr }
        node.children.each { |c| graph_tag_walk(c, jsx_nodes, &block) }
      when Compiler::JsxAst::FragmentNode
        node.children.each { |c| graph_tag_walk(c, jsx_nodes, &block) }
      when Compiler::JsxAst::ExprNode
        graph_tags(graph_jsx_ids(graph_parse(node.code)), jsx_nodes, &block)
      end
    end

    # Every piece of Ruby of a def: its body and the code in its markup ({...} and attribute values, handlers included)
    def graph_code(def_node, jsx_nodes)
      out = [def_node]
      seen = {}
      todo = graph_jsx_ids(def_node)
      until todo.empty?
        id = todo.shift
        next if seen[id] || jsx_nodes[id].nil?
        seen[id] = true
        graph_code_walk(jsx_nodes[id]) do |code|
          tree = graph_parse(code)
          out << tree
          todo.concat(graph_jsx_ids(tree))
        end
      end
      out
    end

    def graph_code_walk(node, &block)
      case node
      when Compiler::JsxAst::ComponentNode, Compiler::JsxAst::ElementNode
        node.attrs.each { |attr| yield attr.value if attr.kind == :expr }
        node.children.each { |c| graph_code_walk(c, &block) }
      when Compiler::JsxAst::FragmentNode
        node.children.each { |c| graph_code_walk(c, &block) }
      when Compiler::JsxAst::ExprNode
        yield node.code
      end
    end

    WRITE_NODES = [
      Prism::LocalVariableWriteNode, Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode,
      Prism::LocalVariableAndWriteNode, Prism::LocalVariableTargetNode
    ].freeze
    private_constant :WRITE_NODES

    # Whether the component assigns to the context variable anywhere but where it declares it (a handler's
    # `cart = cart + [sku]`): the only way a context changes
    def graph_writes?(def_node, jsx_nodes, name, declared_line)
      graph_code(def_node, jsx_nodes).each_with_index.any? do |tree, i|
        found = false
        graph_walk(tree) do |n|
          next unless WRITE_NODES.any? { |k| n.is_a?(k) } && n.name.to_s == name
          next if i.zero? && n.is_a?(Prism::LocalVariableWriteNode) && n.location.start_line == declared_line &&
                  n.value.is_a?(Prism::CallNode) && n.value.name == :context
          found = true
        end
        found
      end
    end

    SERVER_CONTEXT_CALLS = { read: "read", set: "write", define: "write" }.freeze
    private_constant :SERVER_CONTEXT_CALLS

    # [[key, "read" | "write"]] for each ContextStore.read / set / define with a literal key
    def graph_server_context(node, jsx_nodes)
      trees = node.is_a?(Prism::DefNode) ? graph_code(node, jsx_nodes) : [node]
      out = []
      trees.each do |tree|
        graph_walk(tree) do |n|
          next unless n.is_a?(Prism::CallNode) && (access = SERVER_CONTEXT_CALLS[n.name])
          recv = n.receiver
          next unless recv.is_a?(Prism::ConstantReadNode) || recv.is_a?(Prism::ConstantPathNode)
          next unless recv.slice.split("::").last == "ContextStore"
          key = graph_literal(n.arguments&.arguments&.first)
          out << [key, access] if key
        end
      end
      out.uniq
    end

    def graph_literal(node)
      node.unescaped.to_s if node.is_a?(Prism::StringNode) || node.is_a?(Prism::SymbolNode)
    end

    def graph_parse(code)
      Prism.parse(code.to_s).value
    end

    def graph_walk(node, &block)
      return unless node
      yield node
      node.compact_child_nodes.each { |child| graph_walk(child, &block) }
    end
  end
end
