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

      def matches?(expression, time = Time.now)
        fields = expression.to_s.strip.split(/\s+/)
        return false unless fields.length == 5
        values = [time.min, time.hour, time.day, time.month, time.wday]
        fields.each_with_index.all? { |expr, i| field_matches?(expr, values[i]) }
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
