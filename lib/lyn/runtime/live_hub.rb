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

        # Whether an event has to wait: in the middle of a transaction it would be undone with it, and pages could see a
        # later event first and never ask for this one
        def held?
          conn.in_transaction?
        end

        def hold(held)
          conn.hold_event(held)
        end

        # The new event's id: the last one's + 1, and never below the clock in milliseconds. So a new or restored database
        # doesn't begin at 1 again, below what open pages have seen. PostgreSQL and MySQL count by themselves, from the
        # clock on when the table was made.
        def publish(channel, payload, ts)
          encoded = payload.nil? ? nil : JSON.generate(payload)
          id = with_table { store(channel, encoded, ts) }
          id = latest_cursor unless id.is_a?(Integer) # a native connection doesn't say the new id
          prune_now_and_then(ts)
          id
        end

        # Several events in one step, after the transaction they come from: their ids
        def publish_all(events)
          return events.map { |e| publish(e.channel, e.payload, e.ts) } if events.length < 2 || conn.driver == :sqlite_cli
          texts = events.map { |e| e.payload.nil? ? nil : JSON.generate(e.payload) }
          ids = with_table { conn.transaction { events.zip(texts).map { |e, text| store(e.channel, text, e.ts) } } }
          prune_now_and_then(events.last.ts)
          ids
        end

        def latest_cursor
          return 0 unless there?
          conn.query_one("SELECT MAX(id) AS m FROM #{TABLE}")&.fetch("m", nil).to_i
        end

        # The events after an id, all channels in one step. Of more than `limit` the first ones, then each channel's newest
        def since(channels, after, limit: MAX_EVENTS)
          return [] if channels.empty? || !there?
          rows = conn.table(TABLE).where("id", ">", after.to_i).where("channel", "IN", channels).order_by("id").limit(limit).get
          rows += newest(channels, rows.last["id"].to_i) if rows.length >= limit
          rows.map { |r| row_event(r) }
        end

        def recent(limit)
          return [] unless there?
          conn.table(TABLE).order_by("id", :desc).limit(limit).get.map { |r| row_event(r) }
        end

        # For Lyn Studio: the newest events with their payloads as the table has them (JSON text), and the channels of the
        # newest `scan` ones, latest event first. Makes no table.
        def kept(limit, scan)
          return { "events" => [], "channels" => [] } unless there?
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

        # Removes the events from before the retention time. Each channel's newest stays for a day of such times, for the
        # pages that slept in the meantime.
        def prune!(now = Time.now.to_i)
          @last_prune = now
          conn.execute("DELETE FROM #{TABLE} WHERE created_at <= ? AND (created_at <= ? OR id NOT IN (SELECT id FROM " \
                       "(SELECT MAX(id) AS id FROM #{TABLE} GROUP BY channel) AS newest))", [now - @retention, now - (@retention * 24)])
        end

        private

        # (the event is stored by now: this never fails its sender)
        def prune_now_and_then(now)
          prune!(now) if @retention.positive? && now - @last_prune >= 60
        rescue StandardError => e
          warn "[Lyn::Live] Old events weren't removed: #{e.message.lines.first.to_s.strip}"
        end

        def store(channel, encoded, ts)
          values = [channel, encoded, ts]
          case conn.dialect
          when :postgres
            conn.query_one("INSERT INTO #{TABLE} (channel, event, payload, created_at) VALUES (?, 'change', ?, ?) RETURNING id", values)["id"].to_i
          when :mysql
            conn.insert("INSERT INTO #{TABLE} (channel, event, payload, created_at) VALUES (?, 'change', ?, ?)", values)
          else
            conn.insert("INSERT INTO #{TABLE} (id, channel, event, payload, created_at) VALUES (MAX(?, (SELECT COALESCE(MAX(seq), 0) + 1 " \
                        "FROM sqlite_sequence WHERE name = '#{TABLE}')), ?, 'change', ?, ?)", [LiveHub.clock, *values])
          end
        end

        # The table is made when it isn't there, also when it is gone again (the database file was replaced)
        def with_table
          ensure_table!
          yield
        rescue StandardError
          raise if conn.table_there?(TABLE)
          @ensured = nil
          ensure_table!
          yield
        end

        def newest(channels, after)
          marks = Array.new(channels.length, "?").join(", ")
          conn.query("SELECT * FROM #{TABLE} WHERE id IN (SELECT MAX(id) FROM #{TABLE} WHERE id > ? AND channel IN (#{marks}) GROUP BY channel) " \
                     "ORDER BY id", [after, *channels])
        end

        # Reading makes no table. (Asked each time until it is there: another process may make it.)
        def there?
          conn = self.conn
          return true if conn.equal?(@ensured)
          return false unless conn.table_there?(TABLE)
          @ensured = conn unless conn.in_transaction? # (made in a transaction, it may be gone again)
          true
        end

        def row_event(row)
          payload = row["payload"].nil? || row["payload"] == "" ? nil : (JSON.parse(row["payload"]) rescue nil) # rubocop:disable Style/RescueModifier
          { "id" => row["id"].to_i, "channel" => row["channel"].to_s, "payload" => payload, "ts" => row["created_at"].to_i }
        end

        def ensure_table!
          return if there?
          @lock.synchronize do
            conn.make_table(TABLE) { columns_sql.each { |sql| conn.execute(sql) } }
          end
        end

        def columns_sql
          first = LiveHub.clock
          index = "CREATE INDEX IF NOT EXISTS #{TABLE}_channel ON #{TABLE} (channel, id)"
          case conn.dialect
          when :postgres
            ["CREATE TABLE #{TABLE} (id BIGINT GENERATED BY DEFAULT AS IDENTITY (START WITH #{first}) PRIMARY KEY, channel TEXT NOT NULL, " \
             "event TEXT NOT NULL DEFAULT 'change', payload TEXT, created_at BIGINT NOT NULL)", index]
          when :mysql
            ["CREATE TABLE #{TABLE} (id BIGINT NOT NULL AUTO_INCREMENT PRIMARY KEY, channel VARCHAR(191) NOT NULL, " \
             "event VARCHAR(32) NOT NULL DEFAULT 'change', payload MEDIUMTEXT, created_at BIGINT NOT NULL, " \
             "KEY #{TABLE}_channel (channel, id)) AUTO_INCREMENT = #{first}"]
          else
            ["CREATE TABLE IF NOT EXISTS #{TABLE} (id INTEGER PRIMARY KEY AUTOINCREMENT, channel TEXT NOT NULL, " \
             "event TEXT NOT NULL DEFAULT 'change', payload TEXT, created_at INTEGER NOT NULL)", index]
          end
        end
      end

      # An event that waits for the end of a transaction. keep: its write was made elsewhere, so it is sent also when this
      # transaction is undone
      Held = Struct.new(:transport, :event, :keep) do
        def call
          LiveHub.release([self])
        end
      end

      # How many channels of this process's memory keep their newest event
      MAX_CHANNELS = 5000

      class << self
        def mutex
          @mutex ||= Mutex.new
        end

        def reset!
          mutex.synchronize do
            @guards = {}
            @events = []
            @newest = {}
            # From the clock, so that a page of the process before this one isn't ahead of the new numbers
            @cursor = @forgotten = clock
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

        # The clock in milliseconds: no event has a lower id
        def clock
          Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond)
        end

        # Stores an event and tells the streams of this process. In a transaction on the database that keeps the events, it
        # is stored after the COMMIT (its id is nil until then), and not at all after a rollback.
        def notify(channel_name, payload = nil)
          t = @transport
          ev = Event.new(id: nil, channel: channel_name.to_s, payload: payload, ts: Time.now.to_i)
          if t.respond_to?(:held?) && t.held?
            JSON.generate(payload) # (what can't be stored is an error here, not after the COMMIT)
            t.hold(Held.new(t, ev, false))
            return ev
          end
          t ? ev.id = t.publish(ev.channel, payload, ev.ts) : remember(ev)
          tell(ev)
          ev
        end

        # The event of a write on `conn` that is committed: a failure to store it doesn't fail the write
        def written(channel, payload, conn)
          t = @transport
          held = Held.new(t, Event.new(id: nil, channel: channel.to_s, payload: payload, ts: Time.now.to_i), true)
          return t.hold(held) if t.respond_to?(:held?) && t.held? && !t.conn.equal?(conn)
          release([held])
        end

        # Stores events whose transaction has ended. The data is written: what fails here goes to the log, and the streams of
        # this process are told all the same.
        def release(held)
          held.group_by(&:transport).each do |t, list|
            events = list.map(&:event)
            begin
              if t.nil? then events.each { |ev| remember(ev) }
              else
                ids = t.respond_to?(:publish_all) ? t.publish_all(events) : events.map { |ev| t.publish(ev.channel, ev.payload, ev.ts) }
                events.zip(ids) { |ev, id| ev.id = id }
              end
            rescue StandardError => e
              warn "[Lyn::Live] #{events.length} live event(s) weren't stored (#{events.first.channel}): #{e.message.lines.first.to_s.strip}"
            end
            events.each { |ev| tell(ev) }
          end
        end

        def cursor
          return @transport.latest_cursor if @transport
          mutex.synchronize { @cursor ||= @forgotten = clock }
        end

        # The id a page starts from: asked once, before the page's first live value is read, and used for all of them. A page
        # is shown although the events can't be reached: it starts at 0 then.
        def page_cursor
          Thread.current[:lyn_live_cursor] ||= begin
            cursor
          rescue StandardError => e
            now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            warn "[Lyn::Live] The live events can't be read: #{e.message.lines.first.to_s.strip}" if @warned_at.nil? || now - @warned_at >= 60
            @warned_at = now if @warned_at.nil? || now - @warned_at >= 60
            0
          end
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

        # The events of these channels after an id. Each channel's newest event is kept in memory; one that a page asks for
        # with an id from before what this process knows (it was restarted) comes with payload nil: "it changed, ask again".
        def events_since(since_id, channels:, user: nil)
          allowed = channels.select { |c| authorized?(c, user: user) }
          after = since_id.to_i
          if (t = @transport)
            events = t.since(allowed, after)
            cur = [after, *events.map { |e| e["id"] }].max
          else
            cur, events = mutex.synchronize { remembered(allowed, after) }
          end
          etag = Digest::SHA1.hexdigest("#{cur}:#{allowed.sort.join(',')}")[0, 16]
          { "cursor" => cur, "etag" => etag, "events" => events }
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
            "cursor" => page_cursor
          }
        end

        private

        # An event in this process's memory, with its id: the last 1,000, and each channel's newest
        def remember(event)
          mutex.synchronize do
            @events ||= []
            @newest ||= {}
            now = clock
            @forgotten ||= now
            event.id = @cursor = [(@cursor || 0) + 1, now].max
            @events << event
            @events.shift if @events.length > MAX_EVENTS
            @newest.delete(event.channel)
            @newest[event.channel] = event
            @forgotten = @newest.shift.last.id if @newest.length > MAX_CHANNELS
          end
        end

        # [the last id, the events after an id]
        def remembered(channels, after)
          @cursor ||= @forgotten = clock
          names = channels.to_h { |c| [c, true] }
          events = (@events || []).select { |e| e.id > after && names[e.channel] }
          seen = events.to_h { |e| [e.channel, true] }
          channels.uniq.each do |name|
            next if seen[name]
            newest = @newest&.[](name)
            events << newest if newest && newest.id > after
            events << Event.new(id: @cursor, channel: name, payload: nil, ts: Time.now.to_i) if newest.nil? && after.positive? && after < @forgotten
          end
          [@cursor, events.sort_by(&:id).map { |e| { "id" => e.id, "channel" => e.channel, "payload" => e.payload, "ts" => e.ts } }]
        end

        # Wakes the open streams of this process
        def tell(event)
          mutex.synchronize { (@sse_queues || []).dup }.each do |q|
            # A client that doesn't read its stream must not make its queue grow without end
            if q.length >= MAX_EVENTS
              unregister_sse_queue(q)
              q.clear
              q.close
              next
            end
            q.push(event)
          rescue StandardError
            nil
          end
        end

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
