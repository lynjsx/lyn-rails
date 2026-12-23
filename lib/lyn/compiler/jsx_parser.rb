# frozen_string_literal: true

require_relative "../errors"
require_relative "jsx_ast"

module Lyn
  module Compiler
    # Parses inline JSX inside Ruby (.lynr) files and replaces each JSX expression with a
    # line-preserving `__lyn_jsx__(id)` placeholder so Ruby's built-in Prism parser can parse
    # the entire file into an exact Ruby AST with original line numbers intact.
    class JsxParser
      include JsxAst

      ParseResult = Struct.new(:ruby_source, :nodes, keyword_init: true)

      JSX_COMMENT = %r{\A\{\s*(?:/\*.*?\*/\s*|(?:#[^\n]*\n\s*)+)\}}m
      EXPR_KEYWORDS = %w[
        return if elsif unless else when then while until case in do
        begin rescue ensure and or not yield defined?
      ].freeze

      attr_reader :file

      def initialize(source, file: "<eval>")
        @src = source.to_s
        @len = @src.length
        @file = file
        @pos = 0
        @line = 1
        @col = 1
        @nodes = []
      end

      def parse
        out = scan_ruby(stop_on_rbrace: false)
        ParseResult.new(ruby_source: out, nodes: @nodes)
      end

      private

      def eof?
        @pos >= @len
      end

      def peek(offset = 0)
        @src[@pos + offset]
      end

      def slice(len)
        @src[@pos, len]
      end

      def advance(n = 1)
        str = @src[@pos, n]
        n.times do
          ch = @src[@pos]
          break unless ch

          @pos += 1
          if ch == "\n"
            @line += 1
            @col = 1
          else
            @col += 1
          end
        end
        str
      end

      def error!(msg, line: @line, col: @col)
        raise CompileError.new(msg, file: @file, line: line, col: col)
      end

      def scan_ruby(stop_on_rbrace: false)
        out = +""
        expect_expr = true
        brace_depth = 0
        after_block_open = false

        until eof?
          ch = peek

          # Track closing brace when scanning inside JSX `{ ... }`
          if stop_on_rbrace && ch == "}" && brace_depth == 0
            break
          end

          # Whitespace
          if ch == " " || ch == "\t" || ch == "\r"
            out << advance
            next
          end

          if ch == "\n"
            out << advance
            expect_expr = true
            after_block_open = false
            next
          end

          # Comments
          if ch == "#"
            out << scan_comment
            next
          end

          # Block params `|a, b|` immediately after `{` or `do`
          if after_block_open && ch == "|"
            out << scan_block_params
            expect_expr = true
            after_block_open = false
            next
          end
          after_block_open = false

          # Single-quoted strings
          if ch == "'"
            out << scan_single_string
            expect_expr = false
            next
          end

          # Double-quoted strings (with #{...} interpolation)
          if ch == '"'
            out << scan_double_string
            expect_expr = false
            next
          end

          # Backtick command literal
          if ch == "`"
            out << scan_delimited("`", "`", interpolate: true)
            expect_expr = false
            next
          end

          # Heredocs: <<EOF, <<-EOF, <<~EOF, <<'EOF', <<"EOF"
          if ch == "<" && peek(1) == "<" && expect_expr && (m = @src[@pos..].match(/\A<<([-~]?)(['"`]?)([A-Za-z_][A-Za-z0-9_]*)\2/))
            out << scan_heredoc(m)
            expect_expr = false
            next
          end

          # Regex literals when in expression position
          if ch == "/" && expect_expr && peek(1) != "=" && peek(1) != " "
            out << scan_regex
            expect_expr = false
            next
          end

          # Percent literals (%w[], %i[], %q{}, %Q{}, %r//, %s{})
          if ch == "%" && expect_expr && (m = @src[@pos..].match(/\A%([qQwWiIrxs]?)(.)/))
            delim = m[2]
            if delim =~ /[^A-Za-z0-9_\s]/
              out << scan_percent_literal(m[1], delim)
              expect_expr = false
              next
            end
          end

          # JSX start: `<Tag` or `<>` in expression position
          if ch == "<" && expect_expr && jsx_start?
            start_line = @line
            node = parse_jsx_node
            end_line = @line
            id = @nodes.length
            @nodes << node
            newlines = "\n" * [end_line - start_line, 0].max
            out << "(__lyn_jsx__(#{id})#{newlines})"
            expect_expr = false
            next
          end

          # Symbols `:foo`, `:"foo"`, `:'foo'`
          if ch == ":" && peek(1) != ":" && expect_expr
            if peek(1) == '"'
              out << advance
              out << scan_double_string
              expect_expr = false
              next
            elsif peek(1) == "'"
              out << advance
              out << scan_single_string
              expect_expr = false
              next
            elsif peek(1) =~ /[A-Za-z_]/
              out << advance
              out << scan_ident
              expect_expr = false
              next
            end
          end

          # Numbers
          if ch =~ /[0-9]/
            m = @src[@pos..].match(/\A(?:0[xX][0-9a-fA-F_]+|0[bB][01_]+|0[oO][0-7_]+|\d[\d_]*(?:\.\d[\d_]*)?(?:[eE][+-]?\d[\d_]*)?)/)
            out << advance(m[0].length)
            expect_expr = false
            next
          end

          # Instance / class / global variables
          if ch == "@" || ch == "$"
            m = @src[@pos..].match(/\A(?:@@?|[$])[A-Za-z0-9_]+/)
            if m
              out << advance(m[0].length)
              expect_expr = false
              next
            end
          end

          # Identifiers & keywords
          if ch =~ /[A-Za-z_]/
            ident = scan_ident
            out << ident
            if ident == "do"
              expect_expr = true
              after_block_open = true
            elsif EXPR_KEYWORDS.include?(ident)
              expect_expr = true
            else
              # Check if keyword arg label `foo:` (not `::`)
              if peek == ":" && peek(1) != ":"
                out << advance
                expect_expr = true
              else
                expect_expr = false
              end
            end
            next
          end

          # Punctuation & operators
          if ch == "{"
            brace_depth += 1
            out << advance
            expect_expr = true
            after_block_open = true
            next
          end

          if ch == "}"
            brace_depth -= 1 if brace_depth > 0
            out << advance
            expect_expr = false
            next
          end

          if ch == "(" || ch == "["
            out << advance
            expect_expr = true
            next
          end

          if ch == ")" || ch == "]"
            out << advance
            expect_expr = false
            next
          end

          # Multi-char operators
          if (op = @src[@pos..].match(/\A(?:<=>|===|!==|\.\.\.|\.\.|=>|->|&&|\|\||==|!=|<=|>=|=~|!~|<<|>>|\+=|-=|\*=|\/=|%=|\|\|=|&&=|::)/))
            tok = advance(op[0].length)
            out << tok
            expect_expr = (tok != "::")
            next
          end

          # Single-char operators / punctuation
          tok = advance
          out << tok
          expect_expr = %w[= , ? : ; + - * / % ! ~ < > & | ^].include?(tok)
        end

        out
      end

      def scan_comment
        buf = +""
        buf << advance until eof? || peek == "\n"
        buf
      end

      def scan_ident
        m = @src[@pos..].match(/\A[A-Za-z_][A-Za-z0-9_]*[?!]?/)
        advance(m[0].length)
      end

      def scan_block_params
        buf = +""
        buf << advance # opening |
        depth = 0
        until eof?
          c = peek
          if c == "("
            depth += 1
          elsif c == ")"
            depth -= 1 if depth > 0
          elsif c == "|" && depth == 0
            buf << advance
            break
          end
          buf << advance
        end
        buf
      end

      def scan_single_string
        buf = +""
        buf << advance # '
        until eof?
          c = peek
          if c == "\\" && !eof?
            buf << advance(2)
          elsif c == "'"
            buf << advance
            break
          else
            buf << advance
          end
        end
        buf
      end

      def scan_double_string
        scan_delimited('"', '"', interpolate: true)
      end

      def scan_regex
        buf = scan_delimited("/", "/", interpolate: true)
        buf << advance while !eof? && peek =~ /[imxo]/
        buf
      end

      def scan_percent_literal(kind, delim)
        pairs = { "(" => ")", "[" => "]", "{" => "}", "<" => ">" }
        close = pairs[delim] || delim
        interpolate = kind == "" || kind == "Q" || kind == "W" || kind == "I" || kind == "r" || kind == "x"
        buf = +""
        buf << advance(1 + kind.length) # % + kind
        buf << scan_delimited(delim, close, interpolate: interpolate, nested: pairs.key?(delim))
        buf << advance while kind == "r" && !eof? && peek =~ /[imxo]/
        buf
      end

      def scan_delimited(open_ch, close_ch, interpolate: false, nested: false)
        buf = +""
        buf << advance # open_ch
        depth = 0
        until eof?
          c = peek
          if c == "\\"
            buf << advance([2, @len - @pos].min)
            next
          end
          if interpolate && c == "#" && peek(1) == "{"
            buf << advance(2)
            buf << scan_ruby(stop_on_rbrace: true)
            buf << advance if peek == "}"
            next
          end
          if nested && c == open_ch
            depth += 1
            buf << advance
            next
          end
          if c == close_ch
            if nested && depth > 0
              depth -= 1
              buf << advance
              next
            end
            buf << advance
            break
          end
          buf << advance
        end
        buf
      end

      def scan_heredoc(match)
        indent = match[1]
        term = match[3]
        buf = +""
        # Advance to end of the header line first
        buf << advance until eof? || peek == "\n"
        buf << advance if peek == "\n"
        until eof?
          line_start = @pos
          line = +""
          line << advance until eof? || peek == "\n"
          line << advance if peek == "\n"
          buf << line
          stripped = indent.empty? ? line.chomp : line.strip
          break if stripped == term
          break if @pos == line_start
        end
        buf
      end

      def jsx_start?
        return false unless peek == "<"
        nxt = peek(1)
        return true if nxt == ">" # Fragment <>
        return false unless nxt && nxt =~ /[A-Za-z]/

        # Ensure it's not a weird operator and looks like `<Tag...`
        !!(@src[@pos..].match(/\A<[A-Za-z][A-Za-z0-9_:-]*(?:::[A-Z][A-Za-z0-9_]*)*(?=[\s\/>])/))
      end

      def parse_jsx_node
        start_line = @line
        start_col = @col
        advance # '<'

        # Fragment: <> ... </>
        if peek == ">"
          advance # '>'
          children = parse_jsx_children(nil, start_line, start_col)
          return FragmentNode.new(children: children, line: start_line, col: start_col)
        end

        tag = parse_jsx_tag_name
        attrs = parse_jsx_attrs

        skip_ws

        self_closing = false
        if peek == "/" && peek(1) == ">"
          advance(2)
          self_closing = true
        elsif peek == ">"
          advance
        else
          error!("Expected '>' or '/>' to close <#{tag}>", line: @line, col: @col)
        end

        is_component = (tag[0] =~ /[A-Z]/) != nil
        is_void = !is_component && VOID_TAGS.include?(tag.downcase)

        children = if self_closing || is_void
                     []
                   else
                     parse_jsx_children(tag, start_line, start_col)
                   end

        # Enforce Lyn safety rule: html={...} cannot also have children
        if attrs.any? { |a| a.name == "html" } && !children.empty?
          error!("<#{tag} html={...}> cannot have children", line: start_line, col: start_col)
        end

        if is_component
          ComponentNode.new(name: tag, attrs: attrs, children: children, line: start_line, col: start_col)
        else
          ElementNode.new(tag: tag, attrs: attrs, children: children, line: start_line, col: start_col)
        end
      end

      def parse_jsx_tag_name
        m = @src[@pos..].match(/\A[A-Za-z][A-Za-z0-9_:-]*(?:::[A-Z][A-Za-z0-9_]*)*/)
        error!("Invalid JSX tag name") unless m
        advance(m[0].length)
      end

      def parse_jsx_attrs
        attrs = []
        loop do
          skip_ws
          break if eof? || peek == ">" || (peek == "/" && peek(1) == ">")

          aline = @line
          acol = @col
          m = @src[@pos..].match(/\A[A-Za-z_:][A-Za-z0-9_.:-]*/)
          error!("Unexpected token '#{peek}' in JSX attributes", line: aline, col: acol) unless m
          name = advance(m[0].length)
          skip_ws

          if peek == "="
            advance # '='
            skip_ws
            if peek == '"' || peek == "'"
              quote = advance
              val = +""
              until eof? || peek == quote
                if peek == "\\" && peek(1) == quote
                  advance
                  val << advance
                else
                  val << advance
                end
              end
              error!("Unterminated attribute string for #{name}", line: aline, col: acol) if eof?
              advance # closing quote
              attrs << AttrNode.new(name: name, kind: :string, value: val, line: aline, col: acol)
            elsif peek == "{"
              brace_line = @line
              advance # '{'
              code = scan_ruby(stop_on_rbrace: true)
              error!("Unterminated '{' in attribute #{name}", line: aline, col: acol) unless peek == "}"
              advance # '}'
              attrs << AttrNode.new(name: name, kind: :expr, value: code.strip, line: aline, col: acol,
                                    code_line: brace_line + code[/\A\s*/].count("\n"))
            else
              error!("Attribute #{name}= expects a string or {expression}", line: @line, col: @col)
            end
          else
            attrs << AttrNode.new(name: name, kind: :bool, value: true, line: aline, col: acol)
          end
        end
        attrs
      end

      def parse_jsx_children(open_tag, open_line, open_col)
        children = []
        until eof?
          # Closing tag `</tag>` or `</>`
          if peek == "<" && peek(1) == "/"
            cline = @line
            ccol = @col
            advance(2)
            if open_tag.nil?
              skip_ws
              error!("Expected '</>' to close fragment opened at line #{open_line}", line: cline, col: ccol) unless peek == ">"
              advance
              return normalize_text_children(children)
            else
              close_name = parse_jsx_tag_name
              skip_ws
              error!("Expected '>' in closing tag </#{close_name}>", line: @line, col: @col) unless peek == ">"
              advance
              if close_name != open_tag
                error!("Mismatched closing tag </#{close_name}>; expected </#{open_tag}> (opened at line #{open_line})", line: cline, col: ccol)
              end
              return normalize_text_children(children)
            end
          end

          # HTML comment <!-- ... -->
          if slice(4) == "<!--"
            advance(4)
            advance until eof? || slice(3) == "-->"
            error!("Unterminated HTML comment", line: open_line, col: open_col) if eof?
            advance(3)
            next
          end

          # Nested JSX element / fragment
          if peek == "<"
            children << parse_jsx_node
            next
          end

          # {/* a comment, whatever is in it */}, or braces with nothing but Ruby comments
          if peek == "{" && (comment = @src[@pos..][JSX_COMMENT])
            advance(comment.length)
            next
          end

          # Ruby expression `{ ... }`
          if peek == "{"
            eline = @line
            ecol = @col
            brace_line = @line
            advance # '{'
            code = scan_ruby(stop_on_rbrace: true)
            error!("Unterminated '{' in JSX expression", line: eline, col: ecol) unless peek == "}"
            advance # '}'
            stripped = code.strip
            unless stripped.empty?
              children << ExprNode.new(code: stripped, line: eline, col: ecol,
                                       code_line: brace_line + code[/\A\s*/].count("\n"))
            end
            next
          end

          # Raw text until `<` or `{`
          tline = @line
          tcol = @col
          buf = +""
          buf << advance until eof? || peek == "<" || peek == "{"
          children << TextNode.new(text: buf, line: tline, col: tcol) unless buf.empty?
        end

        label = open_tag ? "<#{open_tag}>" : "<>"
        error!("Unclosed JSX tag #{label} opened at line #{open_line}", line: open_line, col: open_col)
      end

      def normalize_text_children(children)
        out = []
        children.each_with_index do |child, idx|
          unless child.is_a?(TextNode)
            out << child
            next
          end

          text = child.text
          if text.include?("\n")
            lines = text.split("\n", -1)
            cleaned = lines.each_with_index.map do |ln, i|
              if i == 0
                ln.rstrip
              elsif i == lines.length - 1
                ln.lstrip
              else
                ln.strip
              end
            end.reject(&:empty?).join(" ")
            # Keep a single boundary space if text had leading/trailing inline spacing next to siblings
            lead_space = text.start_with?(" ", "\t") && idx > 0
            trail_space = text.end_with?(" ", "\t") && idx < children.length - 1
            cleaned = "#{" " if lead_space}#{cleaned}#{" " if trail_space}" unless cleaned.empty?
            out << TextNode.new(text: cleaned, line: child.line, col: child.col) unless cleaned.empty?
          else
            out << child unless text.empty?
          end
        end
        out
      end

      def skip_ws
        advance while !eof? && (peek == " " || peek == "\t" || peek == "\r" || peek == "\n")
      end
    end
  end
end
