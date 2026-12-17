# frozen_string_literal: true

require "json"
require_relative "raw_html"
require_relative "page"
require_relative "../http/response"

module Lyn
  module Runtime
    # The data a component's browser code gets. What only markup needs that can't be shown is left out: the server
    # decides the conditions that read no state, so `if admin ... secret` doesn't send the secret to anyone else.
    #
    # The compiler writes what code needs as [props, state, choices], each choice [condition, what it needs when true,
    # when false]. A condition is the number of one the server decided, [:case, number, index], [:flag, name],
    # [:allowed, permission], [:not, c], [:and, c, ...], [:or, c, ...], or [:js, needs] for one the browser evaluates.
    class IslandData
      # needs: [{ part of the page => [needs, ...] }, props and state that depend on it]. parts: those rendered.
      def initialize(ifs, needs, parts)
        @ifs = ifs
        @props = {}
        @state = {}
        groups, @some_props, @some_state = needs
        ["base", *parts].uniq.each { |part| groups[part]&.each { |n| add(n) } }
      end

      def needs_prop?(name) = !@some_props.include?(name) || @props.key?(name)

      def pick(props, state, live)
        unsent = @some_state.reject { |n| @state[n] }
        [
          props.select { |k, _| needs_prop?(k) },
          state.reject { |k, _| unsent.include?(k) },
          live.reject { |k, _| unsent.include?(k) }
        ]
      end

      private

      def add(needs)
        props, state, choices = needs
        props.each { |n| @props[n] = true }
        state.each { |n| @state[n] = true }
        choices.each do |test, yes, no|
          result = decided(test)
          next if result == :failed
          add_test(test) if result.nil?
          add(yes) unless result == false
          add(no) unless result == true
        end
      end

      # true, false, or nil when state decides. :failed when the server has no answer, as the condition raised: then
      # neither side's data is sent.
      def decided(test)
        return @ifs.fetch(test, :failed) unless test.is_a?(Array)
        case test[0]
        when :case then @ifs.key?(test[1]) ? @ifs[test[1]] == test[2] : :failed
        when :flag then @ifs[test[1]] == true
        when :allowed then ::Lyn::Permissions.allowed?(test[1])
        when :not
          result = decided(test[1])
          [true, false].include?(result) ? !result : result
        when :and, :or
          ends = test[0] == :or
          results = test.drop(1).map { |t| decided(t) }
          return ends if results.include?(ends)
          return :failed if results.include?(:failed)
          results.include?(nil) ? nil : !ends
        end
      end

      def add_test(test)
        return unless test.is_a?(Array)
        case test[0]
        when :js then add(test[1])
        when :and, :or, :not then test.drop(1).each { |t| add_test(t) if decided(t).nil? }
        end
      end
    end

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

        def wrap_island(html, id:, component:, state:, props:, live:, has_root_tag:, contents: false)
          body = html.to_s
          unless has_root_tag
            body = "<div data-pe-id=\"#{RawHtml.escape(id)}\" data-pe-comp=\"#{RawHtml.escape(component)}\"#{' style="display:contents"' if contents}>#{body}</div>"
          end
          payload = { "state" => state, "props" => props }
          payload["live"] = live if live && !live.empty?
          json = script_json(payload)
          RawHtml.new("#{body}<script type=\"application/json\" data-pe-state=\"#{RawHtml.escape(id)}\">#{json}</script>")
        end

        # What a component returns becomes its island. slot: state decides what is returned, so the browser renders it,
        # between the markers of block `slot`. group, ifs, on, needs: which data the page gets (see IslandData). title:
        # the page's title before the component's. keep: an island also when it shows nothing (it may set the title).
        # plain: props the browser computes an if/else with, which must be data JSON can carry.
        def finish_island(html, id:, component:, file:, state:, props:, live:, slot: nil, group: "base", needs: nil,
                          ifs: nil, on: nil, title: false, keep: false, plain: nil)
          body = RawHtml.wrap(html).to_s
          return RawHtml.new("") if body.empty? && slot.nil? && !keep

          data = IslandData.new(ifs || {}, needs, [group, *(on || {}).keys]) if needs
          missing = plain&.find { |name| !props.key?(name) && (data.nil? || data.needs_prop?(name)) }
          if missing
            raise ::Lyn::Error, "<#{component}>: the browser needs the prop #{missing.sub(/\$.*/, '')} for what an if on state chooses, and it isn't " \
                                "plain data. Pass a Hash, an Array, a String or a number instead (#{file})"
          end
          props, state, live = data.pick(props, state, live) if data
          props = props.merge("__if" => ifs) if ifs
          if title != false && Page.title != title && (before = title || Page.fallback_title)
            props = props.merge("__title" => before)
          end
          rooted = body.start_with?("<") && body[0, body.index(">") || 0].include?(" data-pe-id=\"#{id}\"")
          body = "<!--pe:b:#{slot}-->#{body}<!--/pe:b:#{slot}-->" if slot
          record_island(id: id, component: component, file: file, state: state, props: props, live: live)
          wrap_island(body, id: id, component: component, state: state, props: props, live: live,
                            has_root_tag: slot.nil? && rooted, contents: !slot.nil?)
        end

        # JSON for inside <script>: < > & and the JS line separators as \u escapes, so no value can close the
        # script (</script>, </SCRIPT >) or open an HTML comment (<!--) that swallows what follows
        def script_json(value)
          # A string that isn't valid UTF-8 (bytes from a file, a legacy DB column) or a NaN would make the whole page
          # a 500: bad bytes become U+FFFD instead, and NaN and Infinity null
          json = Lyn::Http::Response.generate_json(value)
          json.gsub(/[<>&\u2028\u2029]/) { |c| format("\\u%04x", c.ord) }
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
