# frozen_string_literal: true

require "json"
require_relative "raw_html"

module Lyn
  module Runtime
    # Tracks rendered islands during an HTTP request and resolves cross-file child components.
    class ComponentContext
      class << self
        def reset!(resolver: nil)
          Thread.current[:lyn_island_seq] = 0
          Thread.current[:lyn_islands] = []
          Thread.current[:lyn_component_resolver] = resolver
        end

        def next_island_id
          seq = (Thread.current[:lyn_island_seq] || 0) + 1
          Thread.current[:lyn_island_seq] = seq
          "i#{seq}"
        end

        def islands
          Thread.current[:lyn_islands] ||= []
        end

        def json_safe?(val)
          case val
          when nil, true, false, Integer, Float, String, Symbol
            true
          when Array
            val.all? { |v| json_safe?(v) }
          when Hash
            val.all? { |k, v| (k.is_a?(String) || k.is_a?(Symbol)) && json_safe?(v) }
          else
            false
          end
        end

        def record_island(id:, component:, file:, state:, props:, live:)
          islands << {
            id: id,
            component: component,
            file: file,
            state: state,
            props: props,
            live: live
          }
        end

        def wrap_island(html, id:, component:, state:, props:, live:, has_root_tag:)
          body = html.to_s
          unless has_root_tag
            body = "<div data-pe-id=\"#{RawHtml.escape(id)}\" data-pe-comp=\"#{RawHtml.escape(component)}\">#{body}</div>"
          end
          payload = { "state" => state, "props" => props }
          payload["live"] = live if live && !live.empty?
          json = script_json(payload)
          RawHtml.new("#{body}<script type=\"application/json\" data-pe-state=\"#{RawHtml.escape(id)}\">#{json}</script>")
        end

        # JSON for inside <script>: < > & and the JS line separators as \u escapes, so no value can close the
        # script (</script>, </SCRIPT >) or open an HTML comment (<!--) that swallows what follows
        def script_json(value)
          json = begin
            JSON.generate(value)
          rescue JSON::GeneratorError, EncodingError
            # A string that isn't valid UTF-8 (bytes from a file, a legacy DB column) would make the whole page
            # a 500: its bad bytes become U+FFFD instead
            JSON.generate(scrub_utf8(value))
          end
          json.gsub(/[<>&\u2028\u2029]/) { |c| format("\\u%04x", c.ord) }
        end

        def scrub_utf8(value)
          case value
          when String
            str = value.dup.force_encoding(Encoding::UTF_8)
            str.valid_encoding? ? str : str.scrub("\uFFFD")
          when Symbol then scrub_utf8(value.to_s)
          when Array then value.map { |v| scrub_utf8(v) }
          when Hash then value.each_with_object({}) { |(k, v), h| h[scrub_utf8(k)] = scrub_utf8(v) }
          else value
          end
        end

        def call_component(name, current_mod, kwargs)
          # 1. Same module first
          if current_mod.respond_to?(name)
            return invoke_with_kwargs(current_mod, name, kwargs)
          end
          # 2. Project-wide resolver (cross-file `<Badge />` or `<Components::Badge />`)
          resolver = Thread.current[:lyn_component_resolver]
          if resolver
            mod, method_name = resolver.call(name)
            return invoke_with_kwargs(mod, method_name, kwargs) if mod
          end
          raise Lyn::Error, "Unknown Lyn component <#{name}>"
        end

        private

        def invoke_with_kwargs(mod, name, kwargs)
          sym_kwargs = kwargs.transform_keys(&:to_sym)
          if sym_kwargs.empty?
            mod.public_send(name)
          else
            mod.public_send(name, **sym_kwargs)
          end
        end
      end
    end
  end
end
