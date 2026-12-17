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
        rb_res, js_res = emit(analysis)

        client_props = (js_res.client_props || {}).transform_values(&:freeze)
        ruby_code = "#{rb_res.ruby_code.rstrip}\n\n#{@module_name}::LYN_CLIENT_PROPS = #{client_props.inspect}.freeze; " \
                    "#{@module_name}::LYN_CLIENT_NEEDS = #{client_needs(analysis, js_res).inspect}.freeze\n"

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

      # The server's code and the browser's. Each says something about the other: the server writes markers only where
      # the browser keeps its markup, and stores the conditions the browser's code turns out to need. So both are made
      # again until the first stays the same (once, for a component without such conditions).
      def emit(analysis)
        flows = analysis.components.map(&:flow)
        markup = analysis.jsx_nodes
        seen = nil
        loop do
          analysis.jsx_nodes = markup.dup # (the emitters add nodes of their own)
          rb_res = RubyEmitter.new(analysis, module_const: @module_name).emit
          js_res = JsEmitter.new(analysis, rb_res.island_plans).emit
          found = flows.map { |f| [f.found[:markup].keys.map(&:object_id).sort, f.found[:title], f.found[:plain], f.used_atoms.map(&:id), f.snapshots.values] }
          return [rb_res, js_res] if found == seen || (seen.nil? && found.all? { |f| f.none? { |x| x.is_a?(Array) ? x.any? : x } })
          seen = found
        end
      end

      # { component => [what each part of its browser code needs, the props and state sent only then] }: left out where
      # every part is always there
      def client_needs(analysis, js_res)
        analysis.components.each_with_object({}) do |comp, out|
          groups = (js_res.client_needs || {})[comp.name]
          next if groups.nil?
          # (the only return there is, is always rendered)
          only = groups.keys - ["base"] if comp.flow.returns.length == 1
          groups = groups.each_with_object({}) { |(k, list), all| (all[only&.include?(k) && k.start_with?("r", "b") ? "base" : k] ||= []).concat(list) }
          groups = groups.transform_values(&:uniq)
          always = groups.fetch("base", []).each_with_object([{}, {}]) do |(p, s, _), (props, state)|
            p.each { |n| props[n] = true }
            s.each { |n| state[n] = true }
          end
          props = {}
          state = {}
          groups.each_value { |list| list.each { |n| names_in(n, props, state) } }
          # (a context is the whole page's: other components may read it)
          comp.context_vars.each { |c| state.delete(c.name) }
          props = props.keys - always[0].keys
          state = state.keys - always[1].keys
          out[comp.name] = [groups, props, state] unless props.empty? && state.empty?
        end
      end

      def names_in(needs, props, state)
        needs[0].each { |n| props[n] = true }
        needs[1].each { |n| state[n] = true }
        needs[2].each do |test, yes, no|
          names_in_test(test, props, state)
          names_in(yes, props, state)
          names_in(no, props, state)
        end
      end

      def names_in_test(test, props, state)
        return unless test.is_a?(Array)
        return names_in(test[1], props, state) if test[0] == :js
        test.drop(1).each { |t| names_in_test(t, props, state) } if %i[and or not].include?(test[0])
      end

      def derive_module_name(file, fp)
        clean = File.basename(file, ".lynr").gsub(/[^A-Za-z0-9]/, "_").split("_").map(&:capitalize).join
        clean = "Page" if clean.empty?
        "Lyn::Compiled::M_#{clean}_#{fp}"
      end
    end
  end
end
