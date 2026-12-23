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
    # [:allowed, permission], [:const, true or false], [:not, c], [:and, c, ...], [:or, c, ...], [:if, c, yes, no], or
    # [:js, needs, key] for one the browser evaluates; those with the same key have the same answer. [:reads, needs, c]:
    # one the browser evaluates with these needs, made of the conditions of c. [:known, key, c]: the browser asks for
    # the answer by that key when the server has it, as it doesn't get what it takes to evaluate c.
    class IslandData
      # needs: [{ part of the page => [needs, ...] }, props and state that depend on it]. parts: those rendered.
      def initialize(ifs, needs, parts)
        @ifs = ifs
        @known = {}
        @props = {}
        @state = {}
        groups, @some_props, @some_state = needs
        ["base", *parts].uniq.each { |part| groups[part]&.each { |n| add(n) } }
      end

      # The answers of [:known, ...] conditions, by key
      attr_reader :known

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

      # held: the answers to the browser's conditions on the ways that lead here, each { key => true or false }
      def add(needs, held = [{}])
        props, state, choices = needs
        props.each { |n| @props[n] = true }
        state.each { |n| @state[n] = true }
        choices.each do |test, yes, no|
          can = outcomes(test)
          add_test(test) if open?(can)
          to_yes, to_no = can.include?(true) && can.include?(false) ? sides(test, yes, no, held) : [held, held]
          add(yes, to_yes) if can.include?(true) && to_yes.any?
          add(no, to_no) if can.include?(false) && to_no.any?
        end
      end

      # The ways to each side of a choice: after `open && !admin`, a guest who isn't there has open false
      def sides(test, yes, no, held)
        asked = keys_of(test)
        after = [yes, no].map { |n| keys_in(n) }
        return [held, held] if asked.empty? || (held == [{}] && (asked & after.flatten).empty? && asked.uniq.length == asked.length)
        ways = few(held.flat_map { |h| ways(test, h) })
        [true, false].zip(after).map do |want, keys|
          ways.filter_map { |result, h| h.slice(*keys) if result == want }.uniq
        end
      rescue TooMany
        [[{}], [{}]]
      end

      # (with more ways than this, what led here is forgotten: the page may get more than it can show, never less)
      TooMany = Class.new(StandardError)
      MAX_WAYS = 500

      def few(ways) = ways.length > MAX_WAYS ? raise(TooMany) : ways

      # Each way a condition can come out: [result, the answers it takes]
      def ways(test, held)
        return outcomes(test).map { |o| [o, held] } if keys_of(test).empty?
        case test[0]
        when :js
          return [[held[test[2]], held]] if held.key?(test[2])
          [true, false].map { |answer| [answer, held.merge(test[2] => answer)] }
        when :not then ways(test[1], held).map { |o, h| [o == :failed ? o : !o, h] }
        when :known, :reads then ways(test[2], held)
        when :if
          few(ways(test[1], held).flat_map { |o, h| o == :failed ? [[o, h]] : ways(test[o ? 2 : 3], h) }.uniq)
        else
          ends = test[0] == :or
          out = []
          left = test.drop(1).reduce([held]) do |going, t|
            on, done = few(going.flat_map { |h| ways(t, h) }.uniq).partition { |o, _| o == !ends }
            out.concat(done)
            on.map(&:last)
          end
          out + left.map { |h| [!ends, h] }
        end
      end

      # The keys of the browser's conditions in a test, and in what may be needed
      def keys_of(test)
        return [] unless test.is_a?(Array)
        return test.length > 2 ? [test[2]] : [] if test[0] == :js
        return keys_of(test[2]) if test[0] == :reads
        test.drop(1).flat_map { |t| keys_of(t) }
      end

      def keys_in(needs)
        (@keys ||= {}.compare_by_identity)[needs] ||= needs[2].flat_map { |test, yes, no| keys_of(test) + keys_in(yes) + keys_in(no) }.uniq
      end

      # What a condition can come out as for this visitor, whatever the state: true, false, and :failed when the server
      # has no answer to a part, as that raised. Nothing is sent for what only such a part leads to.
      def outcomes(test)
        return [@ifs.fetch(test, :failed)] unless test.is_a?(Array)
        case test[0]
        when :const then [test[1]]
        when :case then [@ifs.key?(test[1]) ? @ifs[test[1]] == test[2] : :failed]
        when :flag then [@ifs[test[1]] == true]
        when :allowed then [::Lyn::Permissions.allowed?(test[1]) ? true : false]
        when :not then outcomes(test[1]).map { |o| o == :failed ? o : !o }
        when :and, :or then joined(test.drop(1), test[0] == :or)
        when :if
          asked = outcomes(test[1])
          out = asked - [true, false]
          out |= outcomes(test[2]) if asked.include?(true)
          out |= outcomes(test[3]) if asked.include?(false)
          out
        when :known
          outcomes(test[2]).tap { |can| @known[test[1]] = can.first unless open?(can) || can == [:failed] }
        else [true, false]
        end
      end

      # Of c && c ... (ends: ||), in order: a part counts when those before it let the condition get to it
      def joined(tests, ends)
        out = []
        tests.each do |t|
          can = outcomes(t)
          out |= can - [!ends]
          return out unless can.include?(!ends)
        end
        out | [!ends]
      end

      # Whether the browser has to evaluate it
      def open?(can) = can.length > 1

      # What the browser reads to evaluate a condition: the parts of it that this visitor's state decides
      def add_test(test)
        return unless test.is_a?(Array)
        case test[0]
        when :js, :reads then add(test[1])
        when :and, :or, :not then test.drop(1).each { |t| add_test(t) if open?(outcomes(t)) }
        when :known then add_test(test[2])
        when :if
          can = outcomes(test[1])
          add_test(test[1]) if open?(can)
          add_test(test[2]) if can.include?(true) && open?(outcomes(test[2]))
          add_test(test[3]) if can.include?(false) && open?(outcomes(test[3]))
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
          Thread.current[:lyn_live_cursor] = nil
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
          props = props.merge("__if" => data ? ifs.merge(data.known) : ifs) if ifs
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
