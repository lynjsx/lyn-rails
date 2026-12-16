# frozen_string_literal: true

module Lyn
  # Zero-dependency 5-field Cron Task Scheduler (`lynr schedule:run`).
  module Schedule
    Task = Struct.new(:name, :expression, :block, keyword_init: true)

    class << self
      def tasks
        @tasks ||= []
      end

      def cron(name, expression, &block)
        tasks << Task.new(name: name.to_s, expression: expression.to_s, block: block)
      end

      def every_minute(name, &block) = cron(name, "* * * * *", &block)
      def every_five_minutes(name, &block) = cron(name, "*/5 * * * *", &block)
      def hourly(name, minute: 0, &block) = cron(name, "#{minute.to_i} * * * *", &block)

      def daily_at(name, hhmm = "00:00", &block)
        h, m = hhmm.to_s.split(":", 2).map(&:to_i)
        cron(name, "#{m} #{h} * * *", &block)
      end

      def weekly(name, day: 0, hhmm: "00:00", &block)
        h, m = hhmm.to_s.split(":", 2).map(&:to_i)
        cron(name, "#{m} #{h} * * #{day.to_i}", &block)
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
        tasks.select { |t| matches?(t.expression, time) }
      end

      def run_due!(time = Time.now)
        ran = []
        due_tasks(time).each do |t|
          t.block.call(time)
          ran << t.name
        end
        ran
      end

      def reset!
        @tasks = []
      end

      private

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
