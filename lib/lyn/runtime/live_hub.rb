# frozen_string_literal: true

require "digest"
require "json"

module Lyn
  module Runtime
    # Realtime `live()` subscription hub supporting:
    # - Deny-by-default channel authorization (`LiveHub.channel("orders", &guard)`)
    # - Automatic table/model channel tracking during SSR (`LiveHub.track_channels { ... }`)
    # - Monotonic cursor log + ETag 304 for fast multiplexed polling
    # - Native Server-Sent Events (SSE) stream (`GET /_lyn/live?stream=1`)
    class LiveHub
      Event = Struct.new(:id, :channel, :payload, :ts, keyword_init: true)

      MAX_EVENTS = 1000

      class << self
        def mutex
          @mutex ||= Mutex.new
        end

        def reset!
          mutex.synchronize do
            @guards = {}
            @events = []
            @cursor = 0
            @sse_queues = []
          end
        end

        def channel(pattern, &guard)
          mutex.synchronize do
            @guards ||= {}
            @guards[pattern.to_s] = guard || ->(_user, _ch) { true }
          end
        end

        def authorized?(channel_name, user: nil)
          ch = channel_name.to_s
          guards = mutex.synchronize { (@guards || {}).dup }
          # Exact match first, then wildcard patterns like "orders:*"
          if guards.key?(ch)
            return invoke_guard(guards[ch], user, ch)
          end
          guards.each do |pattern, guard|
            next unless pattern.include?("*")
            regex = Regexp.new("\\A#{Regexp.escape(pattern).gsub('\\*', '[^:]+')}\\z")
            return invoke_guard(guard, user, ch) if regex.match?(ch)
          end
          false
        end

        def notify(channel_name, payload = nil)
          ev = nil
          queues = nil
          mutex.synchronize do
            @events ||= []
            @cursor = (@cursor || 0) + 1
            ev = Event.new(id: @cursor, channel: channel_name.to_s, payload: payload, ts: Time.now.to_i)
            @events << ev
            @events.shift while @events.length > MAX_EVENTS
            queues = (@sse_queues || []).dup
          end
          queues.each do |q|
            begin
              # A client that doesn't read its stream must not make its queue grow without end
              if q.length >= MAX_EVENTS
                unregister_sse_queue(q)
                q.clear
                q.close
                next
              end
              q.push(ev)
            rescue StandardError
              nil
            end
          end
          ev
        end

        def cursor
          mutex.synchronize { @cursor || 0 }
        end

        def channel_patterns
          mutex.synchronize { (@guards || {}).keys }
        end

        def recent_events(limit: 50)
          mutex.synchronize do
            (@events || []).last(limit).reverse.map do |e|
              { "id" => e.id, "channel" => e.channel, "payload" => e.payload, "ts" => e.ts }
            end
          end
        end

        def events_since(since_id, channels:, user: nil)
          allowed = channels.select { |c| authorized?(c, user: user) }
          allowed_set = allowed.each_with_object({}) { |c, h| h[c] = true }
          mutex.synchronize do
            @events ||= []
            cur = @cursor || 0
            matched = @events.select { |e| e.id > since_id.to_i && allowed_set[e.channel] }
            etag = Digest::SHA1.hexdigest("#{cur}:#{allowed.sort.join(',')}")[0, 16]
            {
              "cursor" => cur,
              "etag" => etag,
              "events" => matched.map { |e| { "id" => e.id, "channel" => e.channel, "payload" => e.payload, "ts" => e.ts } }
            }
          end
        end

        def register_sse_queue(queue)
          mutex.synchronize do
            @sse_queues ||= []
            @sse_queues << queue
          end
        end

        def unregister_sse_queue(queue)
          mutex.synchronize do
            @sse_queues&.delete(queue)
          end
        end

        def record_read(channel_name)
          list = Thread.current[:lyn_live_reads]
          list << channel_name.to_s if list && !list.include?(channel_name.to_s)
        end

        def track_channels
          prev = Thread.current[:lyn_live_reads]
          tracked = []
          Thread.current[:lyn_live_reads] = tracked
          result = yield
          [result, tracked.empty? ? ["default"] : tracked]
        ensure
          Thread.current[:lyn_live_reads] = prev
        end

        def subscription_meta(channels, rpc: nil, args: [])
          list = Array(channels).map(&:to_s).uniq
          {
            "channels" => list,
            "rpc" => rpc,
            "args" => Array(args),
            "cursor" => cursor
          }
        end

        private

        def invoke_guard(guard, user, ch)
          arity = guard.arity
          if arity == 0
            !!guard.call
          elsif arity == 1
            !!guard.call(user)
          else
            !!guard.call(user, ch)
          end
        end
      end
    end
  end

  Live = Runtime::LiveHub
end
