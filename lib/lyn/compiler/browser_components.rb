# frozen_string_literal: true

require "json"
require_relative "../errors"

module Lyn
  module Compiler
    # The components whose tags are in markup the browser renders (a list, a condition on state, a prop that reads state):
    # finds the code JsEmitter made of each, in this file or another one, for the scripts of a page, and says which tags
    # can't be there.
    class BrowserComponents
      # partial: these aren't all the files, so a component that isn't in them is no error
      def initialize(compiled_files, partial: false)
        @files = compiled_files
        @partial = partial
      end

      # A CompileError for each tag the browser can't render, at its line
      def errors
        @files.flat_map do |cf|
          (cf.used_components || {}).filter_map do |name, (line, col)|
            why = obstacle(cf, name, {})
            next unless why
            CompileError.new("<#{name}> is in markup the browser renders again when state changes (a list, a condition, or a prop " \
                             "that reads state), and #{why}. Write its markup here, or keep <#{name}> where it always is, with " \
                             "props that don't change", file: cf.file, line: line, col: col)
          end
        end
      end

      # What the browser code of these files needs besides: { js: [scripts], modules: [...], rb: [...] }. A component with
      # a permission the visitor doesn't have (allowed says so) comes without its code: it shows nothing.
      def for_files(files, allowed: ->(_permission) { true })
        out = { js: [], modules: [], rb: [] }
        @allowed = allowed
        sent = {}
        files.each { |cf| (cf.used_components || {}).each_key { |name| collect(cf, name, sent, out) } }
        out.transform_values(&:uniq)
      end

      private

      def collect(cf, name, sent, out)
        owner, unit = find(cf, name)
        return if unit.nil? || unit["js"].nil?
        alias_js = "__pe.cmp[#{JSON.generate(name)}] = __pe.cmp[#{JSON.generate(unit['key'])}];" unless owner.equal?(cf)
        return out[:js] << alias_js if sent[unit["key"]] && alias_js
        return if sent[unit["key"]]
        sent[unit["key"]] = true
        unless unit["permissions"].all?(&@allowed)
          out[:js] << "(__pe.cmp ??= {})[#{JSON.generate(unit['key'])}] = { name: #{JSON.generate(unit_name(name))}, render: () => null };"
          out[:js] << alias_js if alias_js
          return
        end
        out[:js] << unit["js"]
        out[:js] << alias_js if alias_js
        out[:modules].concat(unit["modules"])
        out[:rb].concat(unit["rb"])
        unit["uses"].each_key { |child| collect(owner, child, sent, out) }
      end

      def obstacle(cf, name, seen)
        owner, unit = find(cf, name)
        return @partial ? nil : "there is no component of that name" if unit.nil?
        return unit["why"] if unit["why"]
        return nil if seen[unit]
        seen[unit] = true
        unit["uses"].each_key do |child|
          why = obstacle(owner, child, seen)
          return "it shows <#{child}>: #{why}" if why
        end
        nil
      end

      # As the server finds it: in the same file first, then by its name in the project (see Project#resolve_component)
      def find(cf, name)
        own = cf.browser_components&.[](name)
        return [cf, own] if own
        @index ||= @files.each_with_object({}) { |f, all| (f.browser_components || {}).each { |n, unit| all[n] = [f, unit] } }
        @index[name] || @index[unit_name(name)]
      end

      def unit_name(name)
        name.split("::").last
      end
    end
  end
end
