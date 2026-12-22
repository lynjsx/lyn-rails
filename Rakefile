# frozen_string_literal: true

require "open3"
require "rake/testtask"

Rake::TestTask.new(:test) do |t|
  t.libs << "test"
  t.libs << "lib"
  t.test_files = FileList["test/**/*_test.rb"]
  t.warning = false
end

desc "Runs the tests, each file in a process of its own (JOBS=4 at a time), and checks how much of lib/ they run"
task :coverage do
  require "tmpdir"
  require "etc"
  require_relative "test/coverage/report"
  Dir.mktmpdir("lyn-coverage") do |dumps|
    env = { "LYN_COVERAGE_DIR" => dumps, "RUBYOPT" => [ENV["RUBYOPT"], "-r#{File.expand_path('test/coverage/start.rb', __dir__)}"].compact.join(" ") }
    files = FileList["test/**/*_test.rb"].to_a
    failed = []
    lock = Mutex.new
    Array.new([ENV.fetch("JOBS", [Etc.nprocessors, 4].min).to_i, 1].max) do
      Thread.new do
        while (file = lock.synchronize { files.shift })
          out, status = Open3.capture2e(env, RbConfig.ruby, "-Ilib", "-Itest", file)
          lock.synchronize do
            puts "#{status.success? ? 'ok  ' : 'FAIL'} #{file} (#{out[/^\d+ runs, .*/] || 'no result'})"
            failed << file unless status.success?
            puts out unless status.success?
          end
        end
      end
    end.each(&:join)
    report = CoverageReport.new(__dir__, dumps)
    report.print_table(show: ENV["SHOW"].to_s.split(","))
    abort "Failed: #{failed.join(', ')}" if failed.any?
    abort report.problems.join("\n") if report.problems.any?
  end
end

task default: :test
