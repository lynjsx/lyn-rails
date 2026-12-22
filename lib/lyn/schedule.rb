# frozen_string_literal: true

module Lyn
  # Zero-dependency 5-field Cron Task Scheduler (`lynr schedule:run`).
  module Schedule
    # timezone: a UTC offset ("+09:00") or a timezone object (TZInfo, ActiveSupport); a name ("Asia/Tokyo") needs
    # TZInfo loaded. without_overlapping: skip a run while the previous one (in any process sharing Lyn::Cache)
    # is still going; the lock expires after lock_minutes.
    Task = Struct.new(:name, :expression, :block, :timezone, :without_overlapping, :lock_minutes, keyword_init: true)

    class << self
      def tasks
        @tasks ||= []
      end

      def cron(name, expression, timezone: nil, without_overlapping: false, lock_minutes: 1440, &block)
        raise ArgumentError, "#{name}: not a 5-field cron expression" unless expression.to_s.strip.split(/\s+/).length == 5
        tasks << Task.new(name: name.to_s, expression: expression.to_s, block: block, timezone: zone_for(timezone),
                          without_overlapping: without_overlapping, lock_minutes: lock_minutes)
      end

      def every_minute(name, **opts, &block) = cron(name, "* * * * *", **opts, &block)
      def every_five_minutes(name, **opts, &block) = cron(name, "*/5 * * * *", **opts, &block)
      def hourly(name, minute: 0, **opts, &block) = cron(name, "#{minute.to_i} * * * *", **opts, &block)

      def daily_at(name, hhmm = "00:00", **opts, &block)
        h, m = hhmm.to_s.split(":", 2).map(&:to_i)
        cron(name, "#{m} #{h} * * *", **opts, &block)
      end

      def weekly(name, day: 0, hhmm: "00:00", **opts, &block)
        h, m = hhmm.to_s.split(":", 2).map(&:to_i)
        cron(name, "#{m} #{h} * * #{day.to_i}", **opts, &block)
      end

      # A task that dispatches a queue job (the worker runs it, with retries)
      def job(name, expression, job_name, payload = {}, **opts)
        cron(name, expression, **opts) { Lyn::Queue.dispatch(job_name, payload) }
      end

      # The task's next run times after `from` (within 8 days), for schedule:list
      def next_runs(task, from: Time.now, count: 1)
        t = Time.at((from.to_i / 60 + 1) * 60)
        out = []
        (8 * 24 * 60).times do
          local = in_zone(t, task.timezone)
          out << local if matches?(task.expression, local)
          break if out.length >= count
          t += 60
        end
        out
      end

      # Runs due tasks every minute until stopped (lynr schedule:work)
      def work(sleep_fn: ->(s) { sleep(s) }, stop: -> { false })
        last = nil
        until stop.call
          now = Time.now
          minute = now.to_i / 60
          run_due!(now) unless minute == last
          last = minute
          sleep_fn.call(60 - (Time.now.to_i % 60) + 0.05)
        end
      end

      # True if the expression is due in the minute containing `time`, read as wall-clock time in `time`'s own
      # zone: the process's local zone (TZ) for a local Time, the zone of an ActiveSupport::TimeWithZone or of a
      # Time made with `in:` a timezone object, none for a UTC or fixed-offset Time.
      #
      # Daylight saving follows Vixie cron, and only affects fixed-time entries (minute and hour both not
      # starting with `*`): when clocks go back, the repeated hour doesn't run them a second time; when clocks go
      # forward, entries whose time fell in the skipped hour run in the first minute after the change. Entries
      # whose minute or hour starts with `*` (every few minutes, hourly) follow the real clock, so they run in
      # both copies of a repeated hour and not at all in a skipped one.
      def matches?(expression, time = Time.now)
        fields = expression.to_s.strip.split(/\s+/)
        return false unless fields.length == 5
        fixed_time = !fields[0].start_with?("*") && !fields[1].start_with?("*")
        if wall_clock_matches?(fields, time)
          # The second pass through a repeated hour: a fixed-time entry already ran in the first one
          return !(fixed_time && in_repeated_hour?(time))
        end
        fixed_time && matches_skipped_time?(fields, time)
      end

      def due_tasks(time = Time.now)
        tasks.select { |t| matches?(t.expression, in_zone(time, t.timezone)) }
      end

      # Runs every due task; one that raises is reported (warn) and the others still run. Returns the names run.
      def run_due!(time = Time.now)
        ran = []
        due_tasks(time).each do |t|
          lock = "lyn:schedule:lock:#{t.name}"
          if t.without_overlapping && !Lyn::Cache.add(lock, Process.pid, ttl: t.lock_minutes.to_i * 60)
            next
          end
          begin
            t.block.call(in_zone(time, t.timezone))
            ran << t.name
          rescue StandardError => e
            warn "[Lyn::Schedule] #{t.name} failed: #{e.class}: #{e.message}"
          ensure
            Lyn::Cache.forget(lock) if t.without_overlapping
          end
        end
        ran
      end

      def reset!
        @tasks = []
      end

      private

      def zone_for(tz)
        return nil if tz.nil?
        return tz unless tz.is_a?(String)
        return tz if tz.match?(/\A[+-]\d{2}:\d{2}\z/) || tz.casecmp?("UTC")
        return ::TZInfo::Timezone.get(tz) if defined?(::TZInfo::Timezone)
        raise ArgumentError, "timezone #{tz.inspect}: use an offset (\"+09:00\") or load the tzinfo gem for zone names"
      end

      def in_zone(time, tz)
        return time if tz.nil?
        return time.getutc if tz.is_a?(String) && tz.casecmp?("UTC")
        return time.getlocal(tz) if tz.is_a?(String)
        return time.in_time_zone(tz) if time.respond_to?(:in_time_zone) && !tz.respond_to?(:utc_to_local)
        Time.at(time.to_i, in: tz)
      end

      def wall_clock_matches?(fields, time)
        values = [time.min, time.hour, time.day, time.month, time.wday]
        fields.each_with_index.all? { |expr, i| field_matches?(expr, values[i]) }
      end

      # The clocks went back within the last 3 hours and `time` is in the stretch they repeat, i.e. the same
      # wall-clock time already happened once with the earlier offset.
      def in_repeated_hour?(time)
        ts = time.to_i
        at, delta, = transition_before(time)
        !at.nil? && delta.negative? && ts >= at && ts < at - delta
      end

      # In the first minute after the clocks went forward, true if the entry's time fell in the wall-clock
      # minutes that were skipped, so it runs late rather than not at all that day.
      def matches_skipped_time?(fields, time)
        ts = time.to_i
        at, delta, offset_before = transition_before(time)
        return false if at.nil? || delta <= 0 || ts < at || ts >= at + 60
        # The skipped wall-clock minutes, read as the UTC fields of (instant + old offset)
        (at + offset_before).step(at + offset_before + delta - 1, 60).any? do |wall|
          wall_clock_matches?(fields, Time.at(wall).utc)
        end
      end

      # The offset change of `time`'s zone in the 3 hours up to `time` (the window Vixie cron uses), as
      # [first instant with the new offset, change in seconds, offset before], or nil. Offsets at instants are
      # compared, rather than a list of transitions read: that needs no tz database API, and Lyn PHP found its
      # transition list empty for future years with "slim" system tzdata. Two changes within 3 hours don't happen.
      def transition_before(time)
        ts = time.to_i
        lo = ts - 10_800
        before = offset_at(time, lo)
        after = offset_at(time, ts)
        return nil if before.nil? || before == after # UTC, fixed offsets, and no change in the window
        hi = ts
        while hi - lo > 1
          mid = (lo + hi) / 2
          if offset_at(time, mid) == before
            lo = mid
          else
            hi = mid
          end
        end
        [hi, after - before, before]
      end

      # The UTC offset of `time`'s zone at the instant `ts`, or nil for a time with no zone that can change
      def offset_at(time, ts)
        if time.respond_to?(:time_zone) && time.time_zone.respond_to?(:at)
          time.time_zone.at(ts).utc_offset # ActiveSupport::TimeWithZone
        elsif !time.is_a?(Time) || time.utc? || time.zone.nil?
          nil # UTC, or a fixed offset ("+02:00")
        elsif time.zone.is_a?(String)
          Time.at(ts).utc_offset # a local Time: the process's zone (TZ)
        else
          Time.at(ts, in: time.zone).utc_offset # a timezone object (TZInfo)
        end
      end

      def field_matches?(expr, value)
        expr.split(",").any? do |part|
          if part == "*"
            true
          elsif part.start_with?("*/")
            step = part[2..].to_i
            step > 0 && (value % step).zero?
          elsif part.include?("-")
            a, b = part.split("-", 2).map(&:to_i)
            value >= a && value <= b
          else
            part.to_i == value
          end
        end
      end
    end
  end
end
