# frozen_string_literal: true

module Lyn
  # Maps compiled Ruby lines back to the .lynr lines they came from, so backtraces point at the code you wrote.
  #
  # Compiled modules are loaded under their .lynr file's path, so their frames already name the right file; the
  # line is the compiled one. Lyn rewrites backtraces where errors leave it (HTTP app, component rendering, the
  # dev server). For an error you catch yourself, call Lyn::SourceMap.remap!(error) before reporting it:
  #
  #   rescue => e
  #     Sentry.capture_exception(Lyn::SourceMap.remap!(e))
  module SourceMap
    # path.lynr:LINE, then ":in 'Lyn::Compiled::M_Name_fingerprint.method'" (or older Rubies' `method')
    FRAME_RE = /\A(.+?\.(?:lynr|lrb)):(\d+)(:.*)?\z/m
    MODULE_RE = /Lyn::Compiled::(M_\w+)/

    @maps = {}      # "Lyn::Compiled::M_x" => [file, line_map]
    @latest = {}    # file => "Lyn::Compiled::M_x" (the module last loaded from it)
    @mutex = Mutex.new

    class << self
      # Records the line map of a compiled module (Project does this as it loads each .lynr file).
      def register(module_name, file, line_map)
        @mutex.synchronize do
          previous = @latest[file]
          @maps.delete(previous) if previous && previous != module_name
          @maps[module_name] = [file, line_map]
          @latest[file] = module_name
        end
      end

      def reset!
        @mutex.synchronize do
          @maps = {}
          @latest = {}
        end
      end

      # The .lynr line of compiled line `line` in `file` (module_name picks the right version after a hot reload).
      def source_line(file, line, module_name = nil)
        entry = @mutex.synchronize do
          @maps[module_name] || ((name = @latest[file]) && @maps[name])
        end
        return nil unless entry && entry[0] == file
        entry[1][line.to_i - 1]
      end

      # One backtrace line with its .lynr line number mapped (other lines unchanged).
      def remap_frame(frame)
        m = FRAME_RE.match(frame.to_s)
        return frame unless m
        mod = m[3].to_s[MODULE_RE] ? "Lyn::Compiled::#{m[3][MODULE_RE, 1]}" : nil
        src = source_line(m[1], m[2], mod)
        src ? "#{m[1]}:#{src}#{m[3]}" : frame
      end

      # [[line, message]] of a SyntaxError's message: Prism's (`> 12 | code` then `   | ^~~ message`), or the older
      # parser's (`file:12: message`)
      def syntax_errors(message)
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

      # The method a backtrace frame is in, in either Ruby's format: "drift.lynr:2:in 'Object#first_fn'" (3.4+,
      # with the owner) and "drift.lynr:2:in `first_fn'" (before 3.4), "block in" / "rescue in" prefixes
      # dropped. nil for a frame with no label.
      def frame_method(frame)
        label = frame.to_s[/:in [`'](.*)'\z/m, 1]
        return nil if label.nil? || label.empty?
        label = label.sub(/\A(?:(?:block|rescue|ensure)(?: \(\d+ levels\))? in )+/, "")
        label.split(/[.#]/).last
      end

      # Maps a backtrace that has not been mapped yet (prefer remap!, which never maps twice).
      def remap_backtrace(backtrace)
        backtrace&.map { |f| remap_frame(f) }
      end

      # Rewrites error's backtrace (and its causes') in place; safe to call more than once. Returns error.
      def remap!(error)
        seen = {}
        err = error
        while err && !seen[err.object_id]
          seen[err.object_id] = true
          unless err.instance_variable_defined?(:@__lyn_remapped)
            bt = err.backtrace
            err.set_backtrace(remap_backtrace(bt)) if bt
            err.instance_variable_set(:@__lyn_remapped, true) unless err.frozen?
          end
          err = err.cause
        end
        error
      rescue StandardError
        error
      end

      # The frames worth showing a developer: .lynr and app code first, without lyn-ruby' and Ruby's internals.
      def app_frames(error, limit: 10)
        bt = remap!(error).backtrace || []
        return [] if error.is_a?(CompileError) # (its message names the file and the line: the rest is the compiler's)
        own = bt.reject { |f| f.start_with?("<internal:", *internal_dirs) }
        (own.empty? ? bt : own).first(limit)
      end

      # lyn-ruby' own lib/, Ruby's standard library and installed gems
      def internal_dirs
        @internal_dirs ||= begin
          dirs = [File.expand_path("..", __dir__), RbConfig::CONFIG["rubylibdir"], RbConfig::CONFIG["rubyarchdir"]]
          dirs.concat(Gem.path.map { |p| File.join(p, "gems") }) if defined?(Gem)
          dirs.compact.uniq.map { |d| d.end_with?("/") ? d : "#{d}/" }.freeze
        end
      end
    end
  end
end
