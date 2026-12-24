# frozen_string_literal: true

module Lyn
  # Zero-dependency `.env` loader and typed environment helpers.
  module Env
    MASK = "\u2022" * 8

    # The values read from .env files by load, for Studio's .env view (the process environment is not in here)
    @loaded = {}

    class << self
      def load(path = ".env", overwrite: false)
        return {} unless path && File.file?(path)

        loaded = {}
        text(path).each_line do |raw|
          line = raw.strip
          next if line.empty? || line.start_with?("#")
          line = line.sub(/\Aexport\s+/, "")
          next unless line.include?("=")

          key, val = line.split("=", 2)
          key = key.strip
          next if key.empty?

          val = val.strip
          if (quoted = val.match(/\A(["'])(.*)\1(?:\s+#.*|\s*)\z/)) && val.length > 1
            quote = quoted[1]
            # ("a" # not "b": the comment has quotes of its own)
            val = val[/\A"((?:[^"\\]|\\.)*)"\s*(?:#.*)?\z/, 1] || val[/\A'([^']*)'\s*(?:#.*)?\z/, 1] || quoted[2]
            val = val.gsub('\n', "\n").gsub('\r', "\r").gsub('\t', "\t").gsub('\"', '"') if quote == '"'
          else
            val = val.sub(/\s+#.*\z/, "").strip
          end

          loaded[key] = val
          @loaded[key] = val
          ENV[key] = val if overwrite || !ENV.key?(key)
        end
        loaded
      end

      # Whether a .env file couldn't be read: the app doesn't know then where it runs, so it counts as production
      def unreadable?
        !!@unreadable
      end

      # A value loaded from a .env file by load (not the process environment), or nil.
      def loaded(key)
        key.nil? ? nil : @loaded[key.to_s]
      end

      # The keys loaded from .env files by load, sorted.
      def loaded_keys
        @loaded.keys.sort
      end

      # Forgets what load read (for tests); ENV is left as it is.
      def reset_loaded!
        @loaded = {}
        @unreadable = nil
        nil
      end

      # Hides the middle of a value, keeping a few characters at each end so two values can be told apart: under
      # 8 characters it is hidden whole, 8-15 keep 2 at each end, 16 or more keep 4. By character, so a multibyte
      # character is never cut in half.
      def mask_middle(value)
        s = value.to_s.dup.force_encoding(Encoding::UTF_8).scrub
        return MASK.dup if s.length < 8
        keep = s.length >= 16 ? 4 : 2
        "#{s[0, keep]}#{MASK}#{s[-keep..]}"
      end

      def get(key, default = nil)
        val = ENV[key.to_s]
        return default if val.nil? || val.empty?
        # (Ruby gives bytes where no locale is set, and they couldn't be put into a page)
        val.encoding == Encoding::BINARY && !val.ascii_only? ? val.dup.force_encoding(Encoding::UTF_8) : val
      end

      def int(key, default = 0)
        val = get(key)
        val.nil? ? default.to_i : val.to_i
      end

      def bool(key, default = false)
        val = get(key)
        return default if val.nil?
        %w[1 true yes on].include?(val.downcase)
      end

      def require!(key)
        val = get(key)
        raise KeyError, "Required environment variable #{key} is missing" if val.nil?
        val
      end

      private

      # The file's text in UTF-8. Windows editors put a byte order mark before the first name, or save UTF-16. A line in
      # another encoding is read as Latin-1, whole: it must not keep the app from starting, nor lose a letter of a password
      def text(path)
        bytes = File.binread(path)
        @unreadable = nil if @unreadable == path
        wide = { "\xFF\xFE".b => Encoding::UTF_16LE, "\xFE\xFF".b => Encoding::UTF_16BE }[bytes.byteslice(0, 2)]
        return bytes.byteslice(2..).force_encoding(wide).encode(Encoding::UTF_8, invalid: :replace, undef: :replace) if wide
        bytes.delete_prefix("\xEF\xBB\xBF".b).each_line.map do |line|
          line.force_encoding(Encoding::UTF_8).valid_encoding? ? line : line.force_encoding(Encoding::ISO_8859_1).encode(Encoding::UTF_8)
        end.join
      rescue SystemCallError
        @unreadable = path
        raise
      end
    end
  end
end
