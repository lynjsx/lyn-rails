# frozen_string_literal: true

# Counts the lines of lib/ that a process runs, and leaves the counts in a file of its own when the process ends.
# `rake coverage` puts this file in RUBYOPT, so that the programs the tests start (lynr serve, queue:work, ...) count
# too. Only for development and CI: nothing in lib/ knows about it.
if ENV["LYN_COVERAGE_DIR"]
  require "coverage"
  Coverage.start(lines: true)
  at_exit do
    lib = File.expand_path("../../lib", __dir__) + "/"
    counted = Coverage.result(stop: false, clear: false).select { |file, _| file.start_with?(lib) }
    unless counted.empty?
      name = "#{Process.pid}-#{Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)}"
      # (renamed when complete: a process stopped while it writes must not leave half a file)
      File.binwrite(File.join(ENV["LYN_COVERAGE_DIR"], "#{name}.part"), Marshal.dump(counted.transform_values { |c| c[:lines] }))
      File.rename(File.join(ENV["LYN_COVERAGE_DIR"], "#{name}.part"), File.join(ENV["LYN_COVERAGE_DIR"], "#{name}.lines"))
    end
  end
end
