# frozen_string_literal: true

module Lyn
  # Zero-dependency `.env` loader and typed environment helpers.
  module Env
    class << self
      def load(path = ".env", overwrite: false)
        return {} unless path && File.file?(path)

        loaded = {}
        File.readlines(path, encoding: "UTF-8").each do |raw|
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

          loaded[key] = val
          ENV[key] = val if overwrite || !ENV.key?(key)
        end
        loaded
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
