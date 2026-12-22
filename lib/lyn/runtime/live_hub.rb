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

      # Events in a table (_lyn_live_events) on a Lyn::Db connection, so every process that connects to it shares
      # them: a job run by `lynr queue:work`, a console, a second web process all reach the browsers of this one.
      #   Lyn::Live.use_database               # in app/boot.rb, after Lyn::Db.connect
      class DatabaseTransport
        TABLE = "_lyn_live_events"

        attr_reader :poll_interval

        def initialize(connection: :default, retention_seconds: 3600, poll_interval: nil)
          @connection = connection
          @retention = retention_seconds
          @poll_interval = poll_interval
          @ensured = nil # the connection whose table is there
          @last_prune = 0
          @lock = Mutex.new
        end

        def conn
          Lyn::Db.connection(@connection)
        end

        def publish(channel, payload, ts)
          ensure_table!
          encoded = payload.nil? ? nil : JSON.generate(payload)
          id = conn.table(TABLE).insert("channel" => channel, "event" => "change", "payload" => encoded, "created_at" => ts)
          id = latest_cursor unless id.is_a?(Integer) # a native connection doesn't say the new id
          prune!(ts) if @retention.positive? && ts - @last_prune >= 60
          id
        end

        def latest_cursor
          ensure_table!
          conn.query_one("SELECT MAX(id) AS m FROM #{TABLE}")&.fetch("m", nil).to_i
        end

        def since(channels, after, limit: 200)
          return [] if channels.empty?
          ensure_table!
          conn.table(TABLE).where("id", ">", after.to_i).where("channel", "IN", channels).order_by("id").limit(limit).get
              .map { |r| row_event(r) }
        end

        def recent(limit)
          ensure_table!
          conn.table(TABLE).order_by("id", :desc).limit(limit).get.map { |r| row_event(r) }
        end

        # For Lyn Studio: the newest events with their payloads as the table has them (JSON text), and the channels of the
        # newest `scan` ones, latest event first. Makes no table.
        def kept(limit, scan)
          return { "events" => [], "channels" => [] } unless conn.table_exists?(TABLE)
          rows = conn.table(TABLE).order_by("id", :desc).limit(limit).get
          channels = conn.query("SELECT channel FROM (SELECT id, channel FROM #{TABLE} ORDER BY id DESC LIMIT #{scan.to_i}) AS newest " \
                                "GROUP BY channel ORDER BY MAX(id) DESC").map { |r| r["channel"].to_s }
          { "channels" => channels, "events" => rows.map { |r| { "id" => r["id"].to_i, "channel" => r["channel"].to_s, "ts" => r["created_at"].to_i,
                                                                 "payload" => r["payload"].to_s.empty? ? "null" : r["payload"].to_s } } }
        end

        # Whether other processes read and write the same events: not in a database that is this process's memory
        def shared?
          !conn.in_memory?
        end

        def prune!(now = Time.now.to_i)
          @last_prune = now
          conn.table(TABLE).where("created_at", "<=", now - @retention).delete
        end

        private

        def row_event(row)
          payload = row["payload"].nil? || row["payload"] == "" ? nil : (JSON.parse(row["payload"]) rescue nil) # rubocop:disable Style/RescueModifier
          { "id" => row["id"].to_i, "channel" => row["channel"].to_s, "payload" => payload, "ts" => row["created_at"].to_i }
        end

        def ensure_table!
          conn = self.conn
          return if conn.equal?(@ensured)
          @lock.synchronize do
            return if conn.equal?(@ensured)
            conn.execute("CREATE TABLE IF NOT EXISTS #{TABLE} (id INTEGER PRIMARY KEY AUTOINCREMENT, channel TEXT NOT NULL, " \
                         "event TEXT NOT NULL DEFAULT 'change', payload TEXT, created_at INTEGER NOT NULL)")
            conn.execute("CREATE INDEX IF NOT EXISTS #{TABLE}_channel ON #{TABLE} (channel, id)")
            @ensured = conn
          end
        end
      end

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
            @sse_channels = {}.compare_by_identity
            @transport = nil
          end
        end

        # Where events go: nil (this process's memory) or a transport with publish/latest_cursor/since/recent,
        # such as DatabaseTransport. Every process of the app must use the same one.
        def use_transport(transport)
          mutex.synchronize { @transport = transport }
        end

        def transport
          @transport
        end

        def use_database(connection: :default, retention_seconds: 3600)
          use_transport(DatabaseTransport.new(connection: connection, retention_seconds: retention_seconds))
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
            return invoke_guard(guard, user, ch) if pattern?(pattern) && fits?(pattern, ch)
          end
          false
        end

        # Whether a name stands for many channels ("orders:*")
        def pattern?(name)
          name.include?("*")
        end

        # Whether a channel is the one, or one of those, that a registered name means
        def fits?(name, channel)
          return true if name == channel
          pattern?(name) && Regexp.new("\\A#{Regexp.escape(name).gsub('\\*', '[^:]+')}\\z").match?(channel)
        end

        # Whether the app registered this channel, or a pattern it matches: without one no page can follow it
        def registered?(channel)
          channel_patterns.any? { |name| fits?(name, channel.to_s) }
        end

        def notify(channel_name, payload = nil)
          ev = nil
          queues = nil
          if (t = @transport)
            ts = Time.now.to_i
            id = t.publish(channel_name.to_s, payload, ts)
            ev = Event.new(id: id, channel: channel_name.to_s, payload: payload, ts: ts)
            queues = mutex.synchronize { (@sse_queues || []).dup }
          end
          ev || mutex.synchronize do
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
          return @transport.latest_cursor if @transport
          mutex.synchronize { @cursor || 0 }
        end

        def channel_patterns
          mutex.synchronize { (@guards || {}).keys }
        end

        def recent_events(limit: 50)
          return @transport.recent(limit) if @transport
          mutex.synchronize do
            (@events || []).last(limit).reverse.map do |e|
              { "id" => e.id, "channel" => e.channel, "payload" => e.payload, "ts" => e.ts }
            end
          end
        end

        # For Lyn Studio: what the transport keeps, and the channels of the newest `scan` events. {"events" => [{"id",
        # "channel", "payload" (JSON text), "ts"}], "channels"}; nil when the transport can't list its events
        def kept(limit, scan)
          t = @transport
          return t.kept(limit, scan) if t.respond_to?(:kept)
          return nil if t && !t.respond_to?(:recent)
          all = t ? t.recent(limit) : mutex.synchronize { (@events || []).last(scan).reverse }.map { |e| { "id" => e.id, "channel" => e.channel, "payload" => e.payload, "ts" => e.ts } }
          { "channels" => all.map { |e| e["channel"] }.uniq,
            "events" => all.first(limit).map { |e| e.merge("payload" => Http::Response.generate_json(e["payload"])) } }
        end

        # { channel => how many open streams of this process follow it }
        def subscribers
          mutex.synchronize { (@sse_channels || {}).values.flatten.tally }
        end

        def events_since(since_id, channels:, user: nil)
          allowed = channels.select { |c| authorized?(c, user: user) }
          allowed_set = allowed.each_with_object({}) { |c, h| h[c] = true }
          if @transport
            matched = @transport.since(allowed, since_id)
            cur = [since_id.to_i, *matched.map { |e| e["id"] }].max
            etag = Digest::SHA1.hexdigest("#{cur}:#{allowed.sort.join(',')}")[0, 16]
            return { "cursor" => cur, "etag" => etag, "events" => matched }
          end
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

        # channels: those the stream follows, for Lyn Studio's count
        def register_sse_queue(queue, channels: [])
          mutex.synchronize do
            @sse_queues ||= []
            @sse_queues << queue
            (@sse_channels ||= {}.compare_by_identity)[queue] = channels.dup
          end
        end

        def unregister_sse_queue(queue)
          mutex.synchronize do
            @sse_queues&.delete(queue)
            @sse_channels&.delete(queue)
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
