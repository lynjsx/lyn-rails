# frozen_string_literal: true

require "coverage"

# Adds up the counts of every process and compares them with the minimums below. `rake coverage` prints the table;
# SHOW=lib/lyn/cli.rb lists that file's lines that no test runs.
class CoverageReport
  # Just under what the suite covers (Ruby 4.0 on Linux, as CI runs it): a change that brings lines without tests fails.
  # Raise them when the numbers go up; don't lower them to get a change in.
  LIBRARY_MINIMUM = 97.7
  FILE_MINIMUM = 96.0
  # The files the file minimum is for: the Studio, the Admin Console, the project's configuration and what they run on
  FILES = %w[
    admin_panel auth auth/oauth cache cli compiler/analyzer compiler/file_compiler compiler/ruby_emitter config db db/migrator db/model db/sqlite_ffi env errors
    http/app http/dev_server http/json_body http/local_visitor http/request http/response lsp/ruby_check lsp/server mail middleware permissions port_info project project_graph queue
    rails/controller_concern rails/railtie remote_demo remote_demo_child remote_demo_filter runtime/component_context runtime/helpers runtime/live_hub
    runtime/page runtime/raw_html runtime/server_registry scaffold schedule source_file source_map split storage studio studio/activity_store studio/mask studio/private_dir studio/profiler studio/sql_guard studio/sql_placeholders studio/task_runs starters ui_registry
  ].map { |name| "lib/lyn/#{name}.rb" }.freeze

  Row = Struct.new(:file, :lines) do
    def total = lines.count { |n| !n.nil? }
    def covered = lines.count { |n| n&.positive? }
    def percent = total.zero? ? 100.0 : 100.0 * covered / total
    def missed = lines.each_index.select { |i| lines[i]&.zero? }.map { |i| i + 1 }
  end

  def initialize(root, dumps)
    @root = root
    @lines = {}
    Dir[File.join(dumps, "*.lines")].each do |dump|
      Marshal.load(File.binread(dump)).each { |file, counts| add(file, counts) } # rubocop:disable Security/MarshalLoad
    end
    # A file that no test loads counts with all its lines
    Dir[File.join(root, "lib/**/*.rb")].each { |file| @lines[file] ||= Coverage.line_stub(file) }
  end

  def add(file, counts)
    sum = (@lines[file] ||= Array.new(counts.length))
    counts.each_with_index { |n, i| sum[i] = sum[i].to_i + n unless n.nil? }
  end

  def rows
    @lines.map { |file, lines| Row.new(file.delete_prefix("#{@root}/"), lines) }.sort_by(&:file)
  end

  def print_table(show: [])
    rows.each { |r| puts format("%7.2f%%  %5d of %-5d  %s%s", r.percent, r.covered, r.total, r.file, FILES.include?(r.file) ? "  *" : "") }
    rows.each { |r| puts "#{r.file}: #{r.missed.join(' ')}" if show.include?(r.file) }
    puts format("%7.2f%%  %5d of %-5d  the library (at least %.2f%%); files marked * at least %.2f%% each", library.percent, library.covered, library.total, LIBRARY_MINIMUM, FILE_MINIMUM)
  end

  def library = Row.new("lib", rows.flat_map(&:lines))

  # What is under its minimum, one line each
  def problems
    low = rows.select { |r| FILES.include?(r.file) && r.percent < FILE_MINIMUM }
              .map { |r| format("%s: %.2f%% of its lines run in the tests, %.2f%% needed (without tests: %s)", r.file, r.percent, FILE_MINIMUM, r.missed.join(" ")) }
    low << format("the library: %.2f%%, %.2f%% needed", library.percent, LIBRARY_MINIMUM) if library.percent < LIBRARY_MINIMUM
    (FILES - rows.map(&:file)).each { |f| low << "#{f} doesn't exist: update FILES in #{__FILE__}" }
    low
  end
end
