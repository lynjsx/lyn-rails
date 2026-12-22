# frozen_string_literal: true

require "prism"

module Lyn
  module Lsp
    # What Ruby itself says about a .lynr file once Lyn has compiled it, for `lynr lsp`: the syntax errors Ruby finds
    # in the compiled module (Prism, then RubyVM::InstructionSequence.compile for what only the compiler rejects, such
    # as an `Invalid break`), and the warnings `ruby -wc` prints. Nothing is run. Each one is at the .lynr line the code
    # came from (CompiledFile#line_map); what is in code Lyn writes itself (a nil line) isn't reported.
    #
    # Ruby can't know statically that a bare name is undefined (it may be a method), so names aren't checked here.
    module RubyCheck
      WARNING_RE = /\A.*?:(\d+): warning: (.*)\z/m
      UNUSED_RE = /\Aassigned but unused variable - (\w+)\z/
      INDENT_RE = /\Amismatched indentations at '(\w+)' with '(\w+)' at (\d+)\z/

      # Collects the warnings Ruby gives while a module is compiled in this thread (and passes the others on)
      module WarningSink
        def warn(message, category: nil, **kwargs)
          sink = Thread.current[:__lyn_lsp_warnings]
          if sink
            sink << message.to_s
            return nil
          end
          kwargs[:category] = category if category
          super(message, **kwargs)
        end
      end
      Warning.singleton_class.prepend(WarningSink)

      module_function

      # LSP diagnostics for a compiled file: errors (severity 1) and warnings (2)
      def diagnostics(compiled, source)
        code = compiled.ruby_code
        map = compiled.line_map || []
        src_lines = source.to_s.split("\n", -1)
        gen_lines = code.split("\n", -1)
        out = []

        parsed = Prism.parse(code)
        warnings = []
        begin
          compile_with_warnings(code, compiled.file.to_s, warnings)
        rescue SyntaxError => e
          # Ruby's compiler decides that there is an error; Prism says where each one is (Ruby 3.3's parser isn't
          # Prism: there its message is read)
          found = parsed.errors.map do |err|
            at(err.location.start_line, err.location.start_column, err.location.slice, err.message, 1, map, gen_lines, src_lines)
          end
          if parsed.errors.empty?
            found = compile_errors(e.message).map { |line, message| at(line, nil, nil, message, 1, map, gen_lines, src_lines) }
          end
          return dedupe(found.compact)
        end

        # ruby -w also prints Prism's own warnings (such as mismatched indentations): those the parser marks for -w
        (parsed.errors.empty? ? parsed.warnings : []).each do |w|
          next unless w.respond_to?(:level)
          warnings << [w.location.start_line, w.message]
        end
        warnings.each do |line, message|
          next if lyn_own_warning?(line, message, map, src_lines)
          # (the line it names is the .lynr file's)
          message = message.sub(/ at (\d+)\z/) { " at #{map[Regexp.last_match(1).to_i - 1]}" } if message.match?(INDENT_RE)
          diag = at(line, nil, message[UNUSED_RE, 1], message, 2, map, gen_lines, src_lines)
          out << diag if diag
        end
        dedupe(out)
      end

      def compile_with_warnings(code, file, warnings)
        sink = []
        old_verbose = $VERBOSE
        Thread.current[:__lyn_lsp_warnings] = sink
        $VERBOSE = true
        RubyVM::InstructionSequence.compile(code, file, file, 1)
      ensure
        $VERBOSE = old_verbose
        Thread.current[:__lyn_lsp_warnings] = nil
        sink&.each do |msg|
          m = WARNING_RE.match(msg.chomp)
          warnings << [m[1].to_i, m[2]] if m
        end
      end

      # [[line, message]] of a SyntaxError's message: Prism's (`> 12 | code` then `   | ^~~ message`), or the older
      # parser's (`file:12: message`)
      def compile_errors(message)
        found = []
        current = nil
        message.each_line do |l|
          if (m = l.match(/\A>\s*(\d+)\s*\|/))
            current = m[1].to_i
          elsif current && (m = l.match(/\A\s*\|\s*\^~*\s+(.+?)\s*\z/))
            found << [current, m[1].strip]
          end
        end
        return found unless found.empty?
        message.each_line do |l|
          m = l.match(/\A.*?:(\d+): (?!warning:)(.+?)\s*\z/)
          found << [m[1].to_i, m[2].strip] if m && !m[2].strip.empty?
        end
        found = found.reject { |_, msg| msg.match?(/\Asyntax errors? found\z|compile error/) } if found.length > 1
        found.first(1)
      end

      # Warnings that are about the code Lyn wrote, not the user's: a variable that only markup or the browser's code
      # reads (the compiled Ruby has no use of it), or an `end` that Lyn indented differently
      def lyn_own_warning?(line, message, map, src_lines)
        return true if message.include?("__lyn")
        if (name = message[UNUSED_RE, 1])
          src = map[line - 1]
          # (the slots of call() are positional: one that isn't used still has to be named)
          return true if src && src_lines[src - 1].to_s.match?(/,.*=\s*call\s*\(/)
          return src_lines.join("\n").scan(/(?<![\w@$])#{Regexp.escape(name)}(?![\w?!])/).length > 1
        end
        if (m = INDENT_RE.match(message))
          a = map[line - 1]
          b = map[m[3].to_i - 1]
          return true if a.nil? || b.nil?
          # Ruby warns when both keywords begin their lines: in the .lynr file (a {...} of the markup is put on lines
          # of its own when compiled)
          ca = leading_keyword(src_lines[a - 1], m[1])
          cb = leading_keyword(src_lines[b - 1], m[2])
          return ca.nil? || cb.nil? || ca == cb
        end
        false
      end

      # The column of `keyword` when it is the first word of the line
      def leading_keyword(text, keyword)
        m = text.to_s.match(/\A([ \t]*)#{Regexp.escape(keyword)}\b/)
        m && m[1].length
      end

      def indent(text)
        text.to_s[/\A[ \t]*/].length
      end

      # The diagnostic at the .lynr line that generated line `gen_line` came from; nil for Lyn's own code
      def at(gen_line, gen_col, token, message, severity, map, gen_lines, src_lines)
        src_line = map[gen_line - 1]
        return nil if src_line.nil?
        text = src_lines[src_line - 1].to_s
        token = token.to_s.lines.first.to_s.strip
        col = nil
        if !token.empty?
          found = []
          text.scan(/#{Regexp.escape(token)}/) { found << Regexp.last_match.begin(0) }
          if found.any?
            near = gen_col ? gen_col - indent(gen_lines[gen_line - 1]) + indent(text) : 0
            col = found.min_by { |c| (c - near).abs }
          end
        end
        col ||= indent(text)
        last = col + (token.empty? ? [text.rstrip.length - col, 1].max : token.length)
        {
          "range" => {
            "start" => { "line" => src_line - 1, "character" => utf16(text, col) },
            "end" => { "line" => src_line - 1, "character" => utf16(text, last) }
          },
          "severity" => severity,
          "source" => "ruby",
          "message" => message
        }
      end

      # The column of character `col` of `text` as LSP counts it: in UTF-16 units, two for a character past U+FFFF
      def utf16(text, col)
        head = text[0, col].to_s
        head.encode("UTF-16LE").bytesize / 2 + [col - head.length, 0].max
      rescue EncodingError
        col
      end

      def dedupe(diags)
        diags.uniq { |d| [d["range"]["start"]["line"], d["message"]] }
      end
    end
  end
end
