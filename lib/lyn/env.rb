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
        # Read as bytes: one value in another encoding must not keep the app from starting, and Windows editors put a
        # byte order mark before the first name
        File.binread(path).delete_prefix("\xEF\xBB\xBF".b).each_line do |raw|
          line = raw.strip
          next if line.empty? || line.start_with?("#")
          line = line.sub(/\Aexport\s+/, "")
          next unless line.include?("=")

          key, val = line.split("=", 2)
          key = key.strip
          next if key.empty?

          val = val.strip
          if (val.start_with?('"') && val.end_with?('"')) || (val.start_with?("'") && val.end_with?("'"))
            quote = val[0]
            val = val[1..-2]
            val = val.gsub('\n', "\n").gsub('\r', "\r").gsub('\t', "\t").gsub('\"', '"') if quote == '"'
          else
            val = val.sub(/\s+#.*\z/, "").strip
          end

          key = key.force_encoding(Encoding::UTF_8)
          val = val.force_encoding(Encoding::UTF_8)
          loaded[key] = val
          @loaded[key] = val
          ENV[key] = val if overwrite || !ENV.key?(key)
        end
        loaded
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
        val.nil? || val.empty? ? default : val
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
    end
  end
end
