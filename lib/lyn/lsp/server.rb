# frozen_string_literal: true

require "json"
require_relative "../compiler/analyzer"
require_relative "../compiler/file_compiler"
require_relative "ruby_check"

module Lyn
  module Lsp
    # Built-in Language Server Protocol (LSP 3.17) server over stdio (`lynr lsp`)
    # providing live .lynr diagnostics, document symbols, completions, and hover for
    # Neovim, Zed, Helix, RubyMine, and VS Code.
    class Server
      COMPLETIONS = [
        { label: "state", kind: 3, detail: "state(initial)", documentation: "Declare reactive island state variable" },
        { label: "context", kind: 3, detail: "context(:key, default)", documentation: "Share reactive state across islands" },
        { label: "live", kind: 3, detail: "live(channel, initial)", documentation: "Subscribe to realtime LiveHub updates" },
        { label: "call", kind: 3, detail: "data, status, error, loading, run, progress, error_data, code = call(url)", documentation: "Reactive external HTTP / upload / async wrapper (zero async/await)" },
        { label: "navigate", kind: 3, detail: "navigate(url, shallow: false)", documentation: "SPA or shallow URL navigation" },
        { label: "Page.title", kind: 2, detail: "Page.title(str)", documentation: "Set SSR + reactive document.title" },
        { label: "Page.head", kind: 2, detail: "Page.head(html)", documentation: "Set SSR + reactive <head> tags" },
        { label: "Page.path", kind: 2, detail: "Page.path", documentation: "Reactive current pathname" },
        { label: "Page.redirect", kind: 2, detail: "Page.redirect(url)", documentation: "Server or reactive client redirect" },
        { label: "z_index", kind: 3, detail: "z_index(:modal)", documentation: "Semantic z-index layer value" },
        { label: "z_index_next", kind: 3, detail: "z_index_next(:modal)", documentation: "Allocate next stacking layer value" },
        { label: "z_index_release", kind: 3, detail: "z_index_release(:modal, val)", documentation: "Release allocated z-index value" },
        { label: "validate", kind: 3, detail: "validate(data, rules)", documentation: "Validate params and return clean hash (HTTP 422 on error)" },
        { label: "route", kind: 14, detail: 'route "/path", method: "GET"', documentation: "Attach explicit HTTP route to a component or endpoint" },
        { label: "auth", kind: 14, detail: "auth :ability", documentation: "Require authentication / ability on endpoint or server RPC" },
        { label: "admin", kind: 14, detail: 'admin group: "Users", type: Lyn::Admin::TABLE', documentation: "Expose endpoint or RPC in the built-in /_lyn/admin console" },
        { label: "permission", kind: 14, detail: 'permission "tasks.delete", label: "Delete Tasks"', documentation: "Declare and enforce a granular Permission Object on a component, endpoint, or RPC" },
        { label: "is_allowed", kind: 3, detail: 'is_allowed("tasks.create")', documentation: "Check if the current user holds the granular Permission Object (SSR & browser JS)" },
        { label: "isAllowed", kind: 3, detail: 'isAllowed("tasks.create")', documentation: "CamelCase alias for is_allowed(): checks granular Permission Object (SSR & browser JS)" }
      ].freeze

      def initialize(input: $stdin, output: $stdout)
        @input = input
        @output = output
        @documents = {}
        @shutdown = false
      end

      def run
        @input.binmode
        @output.binmode
        while (msg = read_message)
          resp = handle_message(msg)
          write_message(resp) if resp
          break if msg["method"] == "exit"
        end
      end

      def handle_message(msg)
        method = msg["method"]
        id = msg["id"]
        params = msg["params"] || {}

        case method
        when "initialize"
          {
            "jsonrpc" => "2.0",
            "id" => id,
            "result" => {
              "capabilities" => {
                "textDocumentSync" => 1,
                "documentSymbolProvider" => true,
                "hoverProvider" => true,
                "completionProvider" => { "triggerCharacters" => [".", "<", "{"] }
              },
              "serverInfo" => { "name" => "lynr-lsp", "version" => Lyn::VERSION }
            }
          }
        when "initialized"
          nil
        when "shutdown"
          @shutdown = true
          { "jsonrpc" => "2.0", "id" => id, "result" => nil }
        when "textDocument/didOpen"
          td = params["textDocument"] || {}
          uri = td["uri"].to_s
          @documents[uri] = td["text"].to_s
          publish_diagnostics(uri, @documents[uri])
          nil
        when "textDocument/didChange"
          uri = params.dig("textDocument", "uri").to_s
          changes = params["contentChanges"] || []
          @documents[uri] = changes.last["text"].to_s unless changes.empty?
          publish_diagnostics(uri, @documents[uri])
          nil
        when "textDocument/didClose"
          uri = params.dig("textDocument", "uri").to_s
          @documents.delete(uri)
          # (what the editor shows for a closed file goes away with it)
          write_message("jsonrpc" => "2.0", "method" => "textDocument/publishDiagnostics", "params" => { "uri" => uri, "diagnostics" => [] })
          nil
        when "textDocument/documentSymbol"
          uri = params.dig("textDocument", "uri").to_s
          { "jsonrpc" => "2.0", "id" => id, "result" => document_symbols(uri) }
        when "textDocument/completion"
          { "jsonrpc" => "2.0", "id" => id, "result" => COMPLETIONS }
        when "textDocument/hover"
          uri = params.dig("textDocument", "uri").to_s
          pos = params["position"] || {}
          { "jsonrpc" => "2.0", "id" => id, "result" => hover_at(uri, pos["line"].to_i, pos["character"].to_i) }
        else
          id ? { "jsonrpc" => "2.0", "id" => id, "result" => nil } : nil
        end
      end

      def analyze_diagnostics(uri, text)
        file = uri.sub(/\Afile:\/\//, "")
        # All of it (the browser's code has errors of its own), then what Ruby says about the module it compiles to
        compiled = Compiler::FileCompiler.compile_source(text, file: file)
        begin
          RubyCheck.diagnostics(compiled, text)
        rescue StandardError, ScriptError => e
          log_once(:ruby, "lynr lsp: the Ruby check failed on #{file}: #{e.class}: #{e.message}")
          []
        end
      rescue CompileError => e
        line = [e.line - 1, 0].max
        col = [e.col - 1, 0].max
        [
          {
            "range" => {
              "start" => { "line" => line, "character" => col },
              "end" => { "line" => line, "character" => col + 1 }
            },
            "severity" => 1,
            "source" => "lyn-ruby",
            "message" => e.raw_message
          }
        ]
      rescue StandardError, ScriptError => e # a bug in the compiler mustn't stop the server
        log_once(:compile, "lynr lsp: the compiler failed on #{file}: #{e.class}: #{e.message}")
        []
      end
      
      def log_once(key, message)
        @logged ||= {}
        return if @logged[key]
        @logged[key] = true
        $stderr.puts(message)
      end

      def document_symbols(uri)
        text = @documents[uri].to_s
        analysis = Compiler::Analyzer.new(text, file: uri).analyze
        syms = []
        analysis.components.each do |c|
          ln = [c.line - 1, 0].max
          syms << {
            "name" => c.name,
            "detail" => c.is_interactive ? "Lyn Component (interactive)" : "Lyn Component (static, 0 JS)",
            "kind" => 5,
            "range" => { "start" => { "line" => ln, "character" => 0 }, "end" => { "line" => ln, "character" => c.name.length + 4 } },
            "selectionRange" => { "start" => { "line" => ln, "character" => 4 }, "end" => { "line" => ln, "character" => c.name.length + 4 } }
          }
        end
        analysis.functions.each do |f|
          ln = [f.line - 1, 0].max
          detail = if f.route
                     "Endpoint #{f.route.methods.join('|')} #{f.route.path}"
                   elsif f.called_from_handlers
                     "Server Function (RPC)"
                   elsif f.can_run_in_browser
                     "Helper (compiled to JS)"
                   else
                     "Server Helper"
                   end
          syms << {
            "name" => f.name,
            "detail" => detail,
            "kind" => 12,
            "range" => { "start" => { "line" => ln, "character" => 0 }, "end" => { "line" => ln, "character" => f.name.length + 4 } },
            "selectionRange" => { "start" => { "line" => ln, "character" => 4 }, "end" => { "line" => ln, "character" => f.name.length + 4 } }
          }
        end
        syms
      rescue CompileError
        []
      end

      def hover_at(uri, line, col)
        text = @documents[uri].to_s
        ln = text.lines[line].to_s
        return nil if ln.empty?
        # Extract word under cursor
        left = ln[0...col].to_s[/[A-Za-z0-9_.?!]+\z/] || ""
        right = ln[col..].to_s[/\A[A-Za-z0-9_?!]+/] || ""
        word = left + right
        return nil if word.empty?

        hit = COMPLETIONS.find { |c| c[:label] == word }
        if hit
          return {
            "contents" => {
              "kind" => "markdown",
              "value" => "```ruby\n#{hit[:detail]}\n```\n\n#{hit[:documentation]}"
            }
          }
        end
        nil
      end

      private

      def publish_diagnostics(uri, text)
        write_message(
          "jsonrpc" => "2.0",
          "method" => "textDocument/publishDiagnostics",
          "params" => { "uri" => uri, "diagnostics" => analyze_diagnostics(uri, text) }
        )
      end

      def read_message
        content_length = nil
        while (line = @input.gets)
          break if line == "\r\n" || line == "\n"
          if line =~ /\AContent-Length:\s*(\d+)/i
            content_length = Regexp.last_match(1).to_i
          end
        end
        return nil unless content_length
        body = @input.read(content_length)
        return nil unless body
        JSON.parse(body)
      rescue JSON::ParserError
        nil
      end

      def write_message(obj)
        payload = JSON.generate(obj)
        @output.write("Content-Length: #{payload.bytesize}\r\n\r\n#{payload}")
        @output.flush
      end
    end
  end
end
