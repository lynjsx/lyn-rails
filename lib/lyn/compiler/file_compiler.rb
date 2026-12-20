# frozen_string_literal: true

require "digest"
require_relative "analyzer"
require_relative "ruby_emitter"
require_relative "js_emitter"
require_relative "browser_components"

module Lyn
  module Compiler
    class FileCompiler
      CompiledFile = Struct.new(
        :file, :module_name, :ruby_code, :js_code, :component_js,
        :components, :functions, :used_modules, :used_rb, :fingerprint, :line_map,
        :used_components, :browser_components, :debug_parts,
        keyword_init: true
      )

      def self.compile_source(source, file: "<eval>", module_name: nil, debug: false)
        new(source, file: file, module_name: module_name, debug: debug).compile
      end

      def self.compile_file(path, module_name: nil, debug: false)
        compile_source(File.read(path, encoding: "UTF-8"), file: path, module_name: module_name, debug: debug)
      end

      # debug: the dev server's, with source maps for the browser code (CompiledFile#debug_parts)
      def initialize(source, file: "<eval>", module_name: nil, debug: false)
        @debug = debug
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

        compiled = CompiledFile.new(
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
          line_map: rb_res.line_map,
          used_components: js_res.used_components,
          browser_components: js_res.browser_components,
          debug_parts: js_res.debug_parts
        )
        # (tags of other files' components are checked when the project is put together)
        error = BrowserComponents.new([compiled], partial: true).errors.first
        raise error if error
        compiled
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
          js_res = JsEmitter.new(analysis, rb_res.island_plans, debug: @debug).emit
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
          groups = groups.transform_values { |list| list.map { |n| settle(n) }.uniq }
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

      # What one piece of browser code needs (see RbToJs::Needs), without the choices that say nothing about what to
      # send: those that state makes, unless the server decides something and the same condition is asked again
      def settle(needs)
        return merged(needs) unless decides?(needs)
        keys = keys_in(needs).tally.select { |_, n| n > 1 }
        sifted(needs, keys)
      end

      def sifted(needs, keys)
        out = [needs[0].dup, needs[1].dup, []]
        needs[2].each do |test, yes, no|
          test = sifted_test(test, keys)
          yes = sifted(yes, keys)
          no = sifted(no, keys)
          if decides_test?(test) || (keys_in_test(test).any? && [yes, no].any? { |n| n.any?(&:any?) })
            out[2] << [test, yes, no]
          else
            [test_needs(test), yes, no].each { |n| out.each_with_index { |list, i| list.concat(n[i]) } }
          end
        end
        out.each(&:uniq!)
      end

      def sifted_test(test, keys)
        return test unless test.is_a?(Array)
        return [:js, sifted(test[1], keys), *(test[2] if keys[test[2]])] if test[0] == :js
        if test[0] == :reads
          return [:js, sifted(test[1], keys)] if keys_in_test(test[2]).none? { |k| keys[k] }
          return [:reads, sifted(test[1], keys), sifted_test(test[2], keys)]
        end
        test.map { |t| sifted_test(t, keys) }
      end

      def merged(needs)
        needs[2].each_with_object([needs[0].dup, needs[1].dup, []]) do |(test, yes, no), out|
          [test_needs(test), yes, no].each { |n| merged(n).each_with_index { |list, i| out[i].concat(list) } }
        end.each(&:uniq!)
      end

      # What the conditions in a test that state decides need
      def test_needs(test)
        return [[], [], []] unless test.is_a?(Array)
        return test[1] if %i[js reads].include?(test[0])
        test.drop(1).map { |t| test_needs(t) }.reduce([[], [], []]) { |a, b| a.zip(b).map { |x, y| x + y } }
      end

      def decides?(needs)
        needs[2].any? { |test, yes, no| decides_test?(test) || decides?(yes) || decides?(no) }
      end

      def decides_test?(test)
        return true if test.is_a?(Integer)
        return false unless test.is_a?(Array)
        return decides?(test[1]) if %i[js reads].include?(test[0])
        %i[case flag allowed const].include?(test[0]) || test.drop(1).any? { |t| decides_test?(t) }
      end

      def keys_in(needs)
        needs[2].flat_map { |test, yes, no| keys_in_test(test) + keys_in(yes) + keys_in(no) }
      end

      def keys_in_test(test)
        return [] unless test.is_a?(Array)
        return [*test[2], *keys_in(test[1])] if test[0] == :js
        return keys_in_test(test[2]) + keys_in(test[1]) if test[0] == :reads
        test.drop(1).flat_map { |t| keys_in_test(t) }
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
        return names_in(test[1], props, state) if %i[js reads].include?(test[0])
        test.drop(1).each { |t| names_in_test(t, props, state) } if %i[and or not if known].include?(test[0])
      end

      def derive_module_name(file, fp)
        clean = File.basename(file, ".lynr").gsub(/[^A-Za-z0-9]/, "_").split("_").map(&:capitalize).join
        clean = "Page" if clean.empty?
        "Lyn::Compiled::M_#{clean}_#{fp}"
      end
    end
  end
end
