# frozen_string_literal: true

require "json"
require "prism"

module Lyn
  module Compiler
    # What the dev server adds for debuggers. A production page has none of it.
    #
    # Browser: RbToJs marks the statements of handlers (and of the functions they call) with their .lynr line.
    # browser() gives each marked statement a line of its own and adds an inline source map, so a breakpoint in the
    # .lynr file stops in the code that runs on the click, and not when the page loads. The map names the file and
    # doesn't hold its text: that has server code in it.
    #
    # Server: under Ruby's debugger (rdbg), ruby() lays the compiled Ruby out again so that each statement is on the
    # line of the .lynr file it came from.
    module DebugCode
      MARK = /\x01(\d*)\x02/
      BASE64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

      module_function

      # The mark before a statement from this line
      def mark(line) = "\x01#{line}\x02"

      # The mark after the last statement: what follows isn't from a line anyone would stop on
      def done = "\x01\x02"

      def strip(code) = code.gsub(MARK, "")

      # Marked code, ready to run: name is what the debugger lists the script as
      def browser(code, file, name)
        lines = [+""]
        from = [nil]
        parts = code.split(/(\x01\d*\x02)/)
        parts.each do |part|
          if (m = MARK.match(part))
            lines << +"" unless lines.last.empty?
            from[lines.length - 1] = m[1].empty? ? nil : m[1].to_i
          else
            part.split("\n", -1).each_with_index do |text, i|
              lines << +"" if i > 0
              lines.last << text
            end
          end
        end
        last = 0
        mappings = lines.each_index.map do |i|
          next "A" unless from[i] # (a place of its own with no source: the line before it would count for it too)
          segment = "AA#{vlq(from[i] - 1 - last)}A"
          last = from[i] - 1
          segment
        end
        map = { version: 3, sources: [file_url(file)], names: [], mappings: mappings.join(";") }
        "#{lines.join("\n")}\n//# sourceURL=#{name}\n" \
          "//# sourceMappingURL=data:application/json;charset=utf-8;base64,#{[JSON.generate(map)].pack('m0')}"
      end

      def vlq(number)
        n = number.negative? ? (-number << 1) | 1 : number << 1
        out = +""
        loop do
          digit = n & 31
          n >>= 5
          out << BASE64[n.positive? ? digit | 32 : digit]
          return out if n.zero?
        end
      end

      def file_url(path)
        path = path.tr("\\", "/")
        path = "/#{path}" if path.match?(%r{\A[A-Za-z]:/})
        "file://#{path.b.gsub(%r{[^A-Za-z0-9/._~:-]}n) { |c| format('%%%02X', c.ord) }}"
      end

      # [[code, first line]] to evaluate one after the other in place of ruby_code, each statement on the line of the
      # .lynr file it came from. line_map[i] is the line that line i + 1 of ruby_code came from.
      def ruby(ruby_code, line_map)
        lines = ruby_code.lines(chomp: true)
        top = Prism.parse(ruby_code).value.statements.body
        mod = top.find { |n| n.is_a?(Prism::ModuleNode) }
        return nil unless mod&.body.is_a?(Prism::StatementsNode)
        # (constants are looked up where Project#load_compiled_module evaluates ruby_code: Page is Lyn::Page there)
        head = "# frozen_string_literal: true\nmodule ::Lyn; class Project; class ::Object; module #{mod.constant_path.slice}; "
        chunks = mod.body.body.map do |node|
          range = (node.location.start_line - 1)..(node.location.end_line - 1)
          from = range.filter_map { |i| line_map[i] }.min || 1
          text = lines[range].join("\n")
          placed = on_source_lines(lines[range], line_map[range], from)
          placed = text unless same_code?(text, placed)
          ["#{head}#{placed}\nend; end; end; end\n", from - 1]
        end
        chunks + top.reject { |n| n.equal?(mod) }.map { |n| [n.slice, 1] }
      end

      # Evaluates a piece that ruby() made. Code from an eval has no file of its own for the debugger, which then loses its
      # breakpoints there when the file is compiled again: this says which file it is.
      def load(code, file, line)
        iseq = RubyVM::InstructionSequence.compile(code, file, file, line)
        ::DEBUGGER__::ThreadClient.current.on_load(iseq, nil)
        iseq.eval
      rescue NameError, ArgumentError # (another version of the debugger)
        raise if iseq.nil?
        Object.class_eval(code, file, line)
      end

      def on_source_lines(lines, map, from)
        out = [+""]
        lines.each_with_index do |line, i|
          to = map[i]
          behind = to ? to - (from + out.length - 1) : 0
          if behind.positive?
            behind.times { out << +"" }
          elsif i.positive? && !line.strip.empty? && !out.last.empty?
            out.last << "; "
          end
          out.last << (out.last.empty? ? line : line.strip)
        end
        out.join("\n")
      end

      # Whether two pieces of Ruby are the same program: only their line breaks differ
      def same_code?(one, other)
        a = Prism.parse(one)
        b = Prism.parse(other)
        a.success? && b.success? && same_node?(a.value, b.value)
      end

      def same_node?(a, b)
        return a.length == b.length && a.zip(b).all? { |x, y| same_node?(x, y) } if a.is_a?(Array) && b.is_a?(Array)
        return a == b unless a.is_a?(Prism::Node) && b.is_a?(Prism::Node)
        return false unless a.instance_of?(b.class)
        keys = b.deconstruct_keys(nil)
        a.deconstruct_keys(nil).all? { |k, v| v.is_a?(Prism::Location) || %i[node_id location].include?(k) || k.end_with?("_loc") || same_node?(v, keys[k]) }
      end
    end
  end
end
