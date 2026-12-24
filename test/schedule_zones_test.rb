# frozen_string_literal: true

require_relative "support/parity_app"
require_relative "../lib/lyn/cli"

# Scheduled tasks in a time zone of their own: a UTC offset, UTC, or a zone with daylight saving
class ScheduleZonesTest < Minitest::Test
  include ParityApp

  # Paris in 2026, with the two methods Ruby asks of a time zone (as TZInfo::Timezone has them)
  class Paris
    SUMMER = (Time.utc(2026, 3, 29, 1).to_i...Time.utc(2026, 10, 25, 1).to_i)

    def name = "Europe/Paris"
    def offset(at) = SUMMER.cover?(at) ? 7200 : 3600
    def utc_to_local(time) = time + offset(time.to_i)

    def local_to_utc(time)
      time - (SUMMER.cover?(time.to_i - 7200) ? 7200 : 3600)
    end
  end

  # What ActiveSupport adds to Time, as far as the schedule uses it
  module ZonedTime
    Zoned = Struct.new(:at, :time_zone) do
      def local = Time.at(at).utc + time_zone.offset(at)
      def to_i = at
      def min = local.min
      def hour = local.hour
      def day = local.day
      def month = local.month
      def wday = local.wday
      def strftime(format) = local.strftime(format)
    end

    ActiveZone = Struct.new(:zone) do
      def offset(at) = zone.offset(at)
      def at(time) = Struct.new(:utc_offset).new(zone.offset(time))
    end
  end

  def setup
    super
    Lyn::Schedule.reset!
  end

  def teardown
    Lyn::Schedule.reset!
    super
  end

  def next_of(expression, zone, from)
    Lyn::Schedule.reset!
    Lyn::Schedule.cron("t", expression, timezone: zone) { nil }
    Lyn::Schedule.next_runs(Lyn::Schedule.tasks.first, from: from).first
  end

  def runs_between(expression, zone, from, to)
    Lyn::Schedule.reset!
    ran = []
    Lyn::Schedule.cron("t", expression, timezone: zone) { |at| ran << at.to_i }
    (from.to_i..to.to_i).step(60) { |at| Lyn::Schedule.run_due!(Time.at(at)) }
    ran.map { |at| Time.at(at).utc.strftime("%d %H:%M") }
  end

  def test_the_next_run_is_in_the_tasks_zone
    winter = Time.utc(2026, 1, 10, 12)
    summer = Time.utc(2026, 7, 10, 12)
    { ["UTC", winter] => "11 09:00 0", ["+09:00", winter] => "11 09:00 32400", [Paris.new, winter] => "11 09:00 3600",
      [Paris.new, summer] => "11 09:00 7200" }.each do |(zone, from), expected|
      at = next_of("0 9 * * *", zone, from)
      assert_equal expected, "#{at.strftime('%d %H:%M')} #{at.utc_offset}", zone.inspect
    end
    assert_nil next_of("0 9 31 2 *", Paris.new, winter), "the 31st of February"
  end

  # 29 March: 02:00 is 03:00. 25 October: 03:00 is 02:00 again.
  def test_the_nights_the_clocks_change
    spring = [Time.utc(2026, 3, 28, 22), Time.utc(2026, 3, 29, 4)]
    autumn = [Time.utc(2026, 10, 24, 22), Time.utc(2026, 10, 25, 4)]
    assert_equal ["29 01:00"], runs_between("30 2 * * *", Paris.new, *spring), "02:30 doesn't exist: it runs when the clocks go forward"
    assert_equal ["25 00:30"], runs_between("30 2 * * *", Paris.new, *autumn), "02:30 comes twice: it runs the first time"
    assert_equal 6, runs_between("0 */1 * * *", Paris.new, autumn[0], autumn[0] + 5 * 3600).length, "an hourly task runs every hour"
  end

  def test_active_support_zones
    zone = ZonedTime::ActiveZone.new(Paris.new)
    Time.define_method(:in_time_zone) { |tz| ZonedTime::Zoned.new(to_i, tz) }
    assert_equal "11 09:00", next_of("0 9 * * *", zone, Time.utc(2026, 7, 10, 12)).strftime("%d %H:%M")
    assert_equal ["29 01:00"], runs_between("30 2 * * *", zone, Time.utc(2026, 3, 28, 22), Time.utc(2026, 3, 29, 4))
  ensure
    Time.remove_method(:in_time_zone)
  end

  def test_names_need_tzinfo
    had = Object.const_defined?(:TZInfo)
    skip "TZInfo is loaded" if had
    ran = false
    _, err = capture_io { Lyn::Schedule.cron("t", "* * * * *", timezone: "Europe/Paris") { ran = true } }
    problem = 'Timezone "Europe/Paris": use an offset ("+09:00") or load the tzinfo gem for zone names'
    assert_includes err, "t will not run: #{problem}"
    assert_equal problem, Lyn::Schedule.problem_of(Lyn::Schedule.tasks.first)
    capture_io { Lyn::Schedule.run_due!(Time.now) }
    refute ran
    Lyn::Schedule.reset!

    Object.const_set(:TZInfo, Module.new.tap { |m| m.const_set(:Timezone, Class.new { def self.get(name) = name == "Europe/Paris" ? Paris.new : raise(ArgumentError, "no zone #{name}") }) })
    make_app
    Lyn::Schedule.cron("morning", "0 9 * * *", timezone: "Europe/Paris") { nil }
    out, = capture_io { assert_equal 0, Lyn::Cli.run(["schedule:list", @dir]) }
    assert_match(/\Amorning .* next \d{4}-\d\d-\d\d 09:00  \(tz Europe\/Paris\)$/, out)
  ensure
    Object.send(:remove_const, :TZInfo) if !had && Object.const_defined?(:TZInfo)
  end
end
