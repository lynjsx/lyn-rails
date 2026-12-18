# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require_relative "compiler/file_compiler"

module Lyn
  # What `lynr build` writes and a production start reads: every .lynr file, compiled. A file that changed since is
  # compiled at the start, as without a build, so an old build never runs old code.
  module Build
    FILE = "build.bin"
    PLAIN = [NilClass, TrueClass, FalseClass, Integer, Float, String, Symbol].freeze

    class << self
      def path(config)
        File.join(config.cache_path, FILE)
      end

      def write(config, compiled_files)
        units = compiled_files.to_h { |cf| [cf.file, [Digest::SHA256.file(cf.file).hexdigest, plain(cf)]] }
        FileUtils.mkdir_p(config.cache_path)
        target = path(config)
        File.binwrite("#{target}.#{Process.pid}", "#{JSON.generate(header(config))}\n".b + Marshal.dump(units))
        File.rename("#{target}.#{Process.pid}", target)
        target
      end

      # { file => [SHA-256 of its source, compiled file] }: empty without a build, or with one of another Lyn, another
      # Ruby or another folder (the compiled code names its files)
      def read(config)
        File.open(path(config), "rb") do |io|
          return {} unless io.gets.to_s.strip == JSON.generate(header(config)).b
          Marshal.load(io)
        end
      rescue SystemCallError, TypeError, ArgumentError, EOFError
        {}
      end

      private

      def header(config)
        compiler = Dir.glob(File.join(__dir__, "compiler", "*.rb")).sort.map { |f| Digest::SHA256.file(f).hexdigest }
        { "lyn" => Lyn::VERSION, "ruby" => RUBY_VERSION, "compiler" => Digest::SHA256.hexdigest(compiler.join)[0, 16], "root" => config.root }
      end

      # A copy without what only the compiler needs: the parsed code
      def plain(value)
        case value
        when *PLAIN, Lyn::Admin then value
        when Array then value.map { |v| plain(v) }
        when Hash then value.to_h { |k, v| [plain(k), plain(v)] }
        when Struct then value.class.new(**value.to_h.transform_values { |v| plain(v) })
        end
      end
    end
  end
end
