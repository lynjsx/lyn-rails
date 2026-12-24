# frozen_string_literal: true

require "socket"
require_relative "studio/activity_store"

module Lyn
  # Zero-dependency 5-field Cron Task Scheduler (`lynr schedule:run`).
  module Schedule
    # timezone: a UTC offset ("+09:00") or a timezone object (TZInfo, ActiveSupport); a name ("Asia/Tokyo") needs
    # TZInfo loaded. without_overlapping: skip a run while the previous one (in any process sharing Lyn::Cache)
    # is still going; the lock expires after lock_minutes.
    # mistake: why its time or timezone can't be read, or nil (see Schedule.problem_of)
    Task = Struct.new(:name, :expression, :block, :timezone, :without_overlapping, :lock_minutes, :mistake, keyword_init: true)

    class << self
      def tasks
        @tasks ||= []
      end

      # An expression, a time or a timezone that can't be read doesn't keep the app from starting: that task doesn't run,
      # and says why here, at each run of the scheduler, in `lynr schedule:list` and in Lyn Studio.
      def cron(name, expression, timezone: nil, without_overlapping: false, lock_minutes: 1440, mistake: nil, &block)
        zone, bad_zone = zone_for(timezone)
        task = Task.new(name: name.to_s, expression: expression.to_s, block: block, timezone: zone, without_overlapping: without_overlapping,
                        lock_minutes: lock_minutes, mistake: mistake || bad_zone)
        why = problem_of(task)
        warn "[Lyn::Schedule] #{name} will not run: #{why}" if why
        tasks << task
      end

      def every_minute(name, **opts, &block) = cron(name, "* * * * *", **opts, &block)
      def every_five_minutes(name, **opts, &block) = cron(name, "*/5 * * * *", **opts, &block)
      def hourly(name, minute: 0, **opts, &block) = cron(name, "#{minute} * * * *", **opts, &block)
      def daily_at(name, hhmm = "00:00", **opts, &block) = at(name, hhmm, "* * *", opts, &block)
      def weekly(name, day: 0, hhmm: "00:00", **opts, &block) = at(name, hhmm, "* * #{day}", opts, &block)

      # A task that dispatches a queue job (the worker runs it, with retries)
      def job(name, expression, job_name, payload = {}, **opts)
        cron(name, expression, **opts) { Lyn::Queue.dispatch(job_name, payload) }
      end

      # The task's next run times after `from` (within four years: 29 February), for schedule:list and Lyn Studio. Asked
      # of matches?, minute by minute, so it is what the scheduler does; a day that can't match is skipped whole.
      def next_runs(task, from: Time.now, count: 1)
        fields = task.expression.to_s.strip.split(/\s+/)
        return [] if problem_of(task)
        out = []
        t = from.to_i / 60 * 60 + 60
        ends = t + FOUR_YEARS
        while t <= ends && out.length < count
          local = in_zone(Time.at(t), task.timezone)
          due = matches?(task.expression, local) # (also of a day that the clocks skipped: Samoa had no 30 December 2011)
          out << local if due
          if due || day_matches?(fields, local)
            t += 60
          else
            t = next_day(t, task.timezone)
          end
        end
        out
      end

      FOUR_YEARS = 4 * 366 * 86_400

      # Why the scheduler can't read an expression, or nil. (What it can't read matches no minute.)
      def problem(expression)
        fields = expression.to_s.strip.split(/\s+/)
        return "Invalid cron expression \"#{expression}\": it has #{fields.length} fields, not 5" unless fields.length == 5
        bad = fields.each_with_index.flat_map { |field, i| field.split(",", -1).reject { |part| values_of(part, FIELDS[i]) } }.first
        bad && "Invalid cron expression \"#{expression}\": \"#{bad}\" isn't *, a number, a range (1-5) or a step (*/5) that this field can have"
      end

      # Why it can't be told when a task runs, or nil: its expression, its time of the day or its timezone can't be read
      def problem_of(task)
        return task.mistake || problem(task.expression) if task.mistake || problem(task.expression)
        in_zone(Time.now, task.timezone)
        nil
      rescue StandardError => e
        "The timezone can't be read: #{e.message}"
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
        return false if problem(expression) # (one part that can't be read: nothing of it runs, as the log and Studio say)
        fixed_time = !fields[0].start_with?("*") && !fields[1].start_with?("*")
        if wall_clock_matches?(fields, time)
          # The second pass through a repeated hour: a fixed-time entry already ran in the first one
          return !(fixed_time && in_repeated_hour?(time))
        end
        fixed_time && matches_skipped_time?(fields, time)
      end

      def due_tasks(time = Time.now)
        tasks.select { |t| problem_of(t).nil? && due?(t, time) }
      end

      # Runs every due task; one that raises is reported (warn) and the others still run, and so is one whose time can't be
      # read. Returns the names run.
      def run_due!(time = Time.now)
        tasks.dup.filter_map do |t|
          if (why = problem_of(t))
            warn "[Lyn::Schedule] #{t.name} failed: #{why}"
            next
          end
          t.name if due?(t, time) && run_now(t, time)["status"] == "ran"
        rescue StandardError => e
          warn "[Lyn::Schedule] #{t.name} failed: #{e.class}: #{e.message}"
          nil
        end
      end

      # Runs one task, due or not, with its lock against overlapping. Returns {"status" => "ran", "failed" or "skipped"
      # (the previous run is still going), "durationMs", "error"}. Lyn Studio is told, in development.
      def run_now(task, time = Time.now)
        begin
          if task.without_overlapping && !Lyn::Cache.add(lock_of(task), holder(Process.pid), ttl: task.lock_minutes.to_i * 60)
            return { "status" => "skipped", "durationMs" => nil, "error" => nil }
          end
        rescue StandardError => e # (the cache is down: whether it is still running isn't known, and the other tasks go on)
          warn "[Lyn::Schedule] #{task.name} did not run: no lock against overlapping: #{e.class}: #{e.message}"
          return { "status" => "failed", "durationMs" => nil, "error" => "No lock against overlapping: #{e.message}" }
        end
        begin
          store = Lyn::Studio::ActivityStore.keeping
          keys = store ? Lyn::Studio::ActivityStore.task_keys(tasks) : []
          key = keys[tasks.index { |t| t.equal?(task) } || keys.length]
          run = key && store.run_started(key)
          began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          status = "failed"
          begin
            task.block.call(problem_of(task) ? time : in_zone(time, task.timezone))
            status = "ran"
          rescue StandardError, ScriptError, SystemStackError, NoMemoryError => e # (one bad task doesn't end the scheduler)
            error = e.message.to_s.empty? ? e.class.name : e.message
            warn "[Lyn::Schedule] #{task.name} failed: #{e.class}: #{e.message}"
          end
          ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - began) * 1000).round(2)
          # (before it shows as ended: who sees that may start it again)
          give_back_lock(task, Process.pid)
          given_back = true
          store&.run_ended(run, status, ms, error, keys)
          { "status" => status, "durationMs" => ms, "error" => error }
        ensure
          give_back_lock(task, Process.pid) unless given_back
        end
      end

      # Gives back the lock that process `pid` has of a task. (One that expired meanwhile may be another process's now)
      def give_back_lock(task, pid)
        return unless task.without_overlapping
        Lyn::Cache.forget(lock_of(task)) if Lyn::Cache.get(lock_of(task)) == holder(pid)
      rescue StandardError => e
        warn "[Lyn::Schedule] #{task.name}: the lock against overlapping stays until it expires: #{e.class}: #{e.message}"
      end

      def reset!
        @tasks = []
      end

      private

      def lock_of(task) = "lyn:schedule:lock:#{task.name}"

      # (with the machine's name: in containers every scheduler is process 1)
      def holder(pid) = "#{Socket.gethostname}:#{pid}"

      def due?(task, time) = matches?(task.expression, in_zone(time, task.timezone))

      # A task at a time of the day ("9:30", "18:05")
      def at(name, hhmm, days, opts, &block)
        if (m = hhmm.to_s.strip.match(/\A(\d{1,2}):(\d{2})\z/)) && m[1].to_i < 24 && m[2].to_i < 60
          return cron(name, "#{m[2].to_i} #{m[1].to_i} #{days}", **opts, &block)
        end
        cron(name, "#{hhmm} #{days}", mistake: "#{hhmm.to_s.inspect} isn't a time of the day (HH:MM, 00:00 to 23:59)", **opts, &block)
      end

      # [the timezone, why it can't be read or nil]
      def zone_for(tz)
        return [tz, nil] if !tz.is_a?(String) || tz.casecmp?("UTC")
        if tz.match?(/\A[+-]\d{2}:\d{2}\z/)
          Time.now.getlocal(tz)
          return [tz, nil]
        end
        return [::TZInfo::Timezone.get(tz), nil] if defined?(::TZInfo::Timezone)
        [tz, "Timezone #{tz.inspect}: use an offset (\"+09:00\") or load the tzinfo gem for zone names"]
      rescue StandardError => e
        [tz, "Timezone #{tz.inspect} can't be read: #{e.message}"]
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
        fields.each_with_index.all? { |expr, i| field_matches?(expr, values[i], i) }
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

      # What each field can be: minute, hour, day, month, weekday (7 is Sunday too)
      FIELDS = [0..59, 0..23, 1..31, 1..12, 0..7].freeze
      private_constant :FIELDS

      # Whether the task can run on this day at all
      def day_matches?(fields, time)
        [[2, time.day], [3, time.month], [4, time.wday]].all? { |i, value| field_matches?(fields[i], value, i) }
      end

      # The first minute of the day after the one that t (Unix seconds) is in
      def next_day(t, zone)
        local = in_zone(Time.at(t), zone)
        ahead = t + 86_400 - (local.hour * 3600) - (local.min * 60)
        # The clocks change on the way (that day has 23 or 25 hours, or no midnight): minute by minute
        in_zone(Time.at(ahead), zone).utc_offset == local.utc_offset ? ahead : t + 60
      end

      def field_matches?(expr, value, index)
        expr.split(",", -1).any? do |part|
          values = values_of(part, FIELDS[index])
          values && (values.include?(value) || (index == 4 && value.zero? && values.include?(7)))
        end
      end

      # The values one part of a field stands for, or nil when it can't be read: *, */5, 7, 1-5, 1-30/5
      def values_of(part, all)
        from, to, step = part.match(%r{\A(?:\*|(\d{1,2})(?:-(\d{1,2}))?)(?:/(\d{1,2}))?\z})&.captures
        return nil if from.nil? && !part.start_with?("*")
        return nil if from && !to && step # (5/15: other readers of cron don't agree on it)
        first = from ? from.to_i : all.first
        last = to ? to.to_i : (from ? first : all.last)
        step = (step || 1).to_i
        return nil if step.zero? || first > last || !all.cover?(first) || !all.cover?(last)
        # (steps of * count from 0, as they always have here: */5 in the day field is the 5th, the 10th, ...)
        from ? (first..last).step(step).to_a : (all.first..all.last).select { |n| (n % step).zero? }
      end
    end
  end
end
