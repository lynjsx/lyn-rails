# frozen_string_literal: true

require "digest"
require_relative "analyzer"
require_relative "ruby_emitter"
require_relative "js_emitter"

module Lyn
  module Compiler
    class FileCompiler
      CompiledFile = Struct.new(
        :file, :module_name, :ruby_code, :js_code, :component_js,
        :components, :functions, :used_modules, :used_rb, :fingerprint, :line_map,
        keyword_init: true
      )

      def self.compile_source(source, file: "<eval>", module_name: nil)
        new(source, file: file, module_name: module_name).compile
      end

      def self.compile_file(path, module_name: nil)
        compile_source(File.read(path, encoding: "UTF-8"), file: path, module_name: module_name)
      end

      def initialize(source, file: "<eval>", module_name: nil)
        @source = source.to_s
        @file = file
        @fingerprint = Digest::SHA256.hexdigest(@source)[0, 12]
        @module_name = module_name || derive_module_name(file, @fingerprint)
      end

      def compile
        analysis = Analyzer.new(@source, file: @file).analyze
        rb_res = RubyEmitter.new(analysis, module_const: @module_name).emit
        js_res = JsEmitter.new(analysis, rb_res.island_plans).emit

        client_props = (js_res.client_props || {}).transform_values(&:freeze)
        ruby_code = "#{rb_res.ruby_code.rstrip}\n\n#{@module_name}::LYN_CLIENT_PROPS = #{client_props.inspect}.freeze\n"

        CompiledFile.new(
          file: @file,
          module_name: @module_name,
          ruby_code: ruby_code,
          js_code: js_res.js_code,
          component_js: js_res.component_js,
          components: analysis.components,
          functions: analysis.functions,
          used_modules: js_res.used_modules,
          used_rb: js_res.used_rb,
          fingerprint: @fingerprint,
          line_map: rb_res.line_map
        )
      end

      private

      def derive_module_name(file, fp)
        clean = File.basename(file, ".lynr").gsub(/[^A-Za-z0-9]/, "_").split("_").map(&:capitalize).join
        clean = "Page" if clean.empty?
        "Lyn::Compiled::M_#{clean}_#{fp}"
      end
    end
  end
end
