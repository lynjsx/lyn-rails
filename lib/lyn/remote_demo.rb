# frozen_string_literal: true

require "json"
require "rbconfig"
require "tmpdir"
require "fileutils"
require_relative "errors"

module Lyn
  # Shows a component of someone's GitHub repository with its demo, for Studio's Online Component Explorer.
  #
  # That is other people's code, so it never runs in the app's process. It is compiled and rendered by a Ruby process of
  # its own (remote_demo_child.rb): with a few environment variables instead of the app's (no .env values), in a
  # temporary folder that is deleted afterwards, with a time and an output limit, and with every process it started
  # killed at the end. The page is served with Content-Security-Policy: sandbox, so its scripts run in an origin of
  # their own and can't call Studio or the app.
  #
  # It isn't a virtual machine: the process runs as you and could read your files or use the network. Studio asks before
  # it opens a repository that isn't Lyn's own.
  class RemoteDemo
    class Error < Lyn::Error; end

    TIME_LIMIT = 20 # seconds
    MAX_OUTPUT = 2 * 1024 * 1024
    MAX_FILE = 20 * 1024 * 1024
    # Everything of the environment that the process gets
    ENV_KEYS = %w[PATH LANG LC_ALL LC_CTYPE LD_LIBRARY_PATH].freeze
    LIB_DIR = File.expand_path("..", __dir__)
    CHILD = File.join(__dir__, "remote_demo_child.rb")
    HEADERS = {
      "content-security-policy" => "sandbox allow-scripts; frame-ancestors 'self'",
      "x-frame-options" => "SAMEORIGIN"
    }.freeze

    @locks = {}
    @locks_guard = Mutex.new

    class << self
      # The demo's page. name: the component's; component, demo: their .lynr sources. One run at a time of each demo
      # (key says which it is).
      def page(name:, component:, demo:, key: [name, component, demo].hash, time_limit: TIME_LIMIT, max_output: MAX_OUTPUT)
        lock_for(key).synchronize do
          new(time_limit: time_limit, max_output: max_output).run(name, component, demo)
        end
      ensure
        release(key)
      end

      # { key => [mutex, how many hold or wait for it] }, so that a finished demo leaves nothing behind
      def lock_for(key)
        @locks_guard.synchronize do
          entry = (@locks[key] ||= [Mutex.new, 0])
          entry[1] += 1
          entry[0]
        end
      end

      def release(key)
        @locks_guard.synchronize do
          entry = @locks[key]
          @locks.delete(key) if entry && (entry[1] -= 1) <= 0
        end
      end
    end

    def initialize(time_limit:, max_output:)
      @time_limit = time_limit
      @max_output = max_output
    end

    def run(name, component, demo)
      Dir.mktmpdir("lyn-demo-") do |dir|
        dir = File.realpath(dir)
        write_project(dir, name, component, demo)
        answer = ask(dir)
        raise Error, answer["error"].to_s if answer["error"]
        answer["html"].to_s
      end
    end

    private

    def write_project(dir, name, component, demo)
      %w[components pages].each { |sub| FileUtils.mkdir_p(File.join(dir, sub)) }
      File.write(File.join(dir, "lyn.json"), JSON.generate({ "sources" => %w[components pages], "pages" => "pages",
                                                             "navigation" => "mpa", "cache" => ".cache" }))
      File.binwrite(File.join(dir, "components", "#{name}.lynr"), component)
      File.binwrite(File.join(dir, "pages", "demo.lynr"), demo)
    end

    # Runs the process and returns what it wrote: one line of JSON, {"html": ...} or {"error": ...}
    def ask(dir)
      log = File.join(dir, "log.txt")
      reader, writer = IO.pipe
      pid = Process.spawn(environment(dir), RbConfig.ruby, "-I", LIB_DIR, CHILD, dir,
                          unsetenv_others: true, pgroup: true, close_others: true, chdir: dir, umask: 0o077,
                          in: File::NULL, out: writer, err: [log, "w"],
                          rlimit_cpu: @time_limit.ceil, rlimit_fsize: MAX_FILE, rlimit_core: 0)
      writer.close
      line, why = read_line(reader)
      raise Error, why if why
      parse(line) || raise(Error, stopped_message(log))
    ensure
      stop(pid) if pid
      [reader, writer].each { |io| io&.close }
    end

    def environment(dir)
      ENV.to_h.slice(*ENV_KEYS).merge("HOME" => dir, "TMPDIR" => dir)
    end

    # The first line, however long the process (or one it left running with its output open) goes on. [line, why not]
    def read_line(reader)
      deadline = now + @time_limit
      out = +"".b
      loop do
        left = deadline - now
        return [nil, "The demo took longer than #{@time_limit} seconds and was stopped."] if left <= 0 || !reader.wait_readable(left)
        chunk = reader.read_nonblock(65_536, exception: false)
        next if chunk == :wait_readable
        return [out, nil] if chunk.nil?
        out << chunk
        return [nil, "The demo's page is larger than #{@max_output / 1024} KB and was stopped."] if out.bytesize > @max_output
        return [out, nil] if out.end_with?("\n")
      end
    end

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def parse(line)
      data = JSON.parse(line.to_s.dup.force_encoding(Encoding::UTF_8))
      data if data.is_a?(Hash)
    rescue JSON::ParserError
      nil
    end

    def stopped_message(log)
      said = File.binread(log, 2000).to_s.dup.force_encoding(Encoding::UTF_8).scrub.strip
      "The demo stopped before it was rendered.#{" It said: #{said}" unless said.empty?}"
    end

    # The whole group, before the process is waited for: until then its number can't be another process's
    def stop(pid)
      Process.kill(:KILL, -pid)
    rescue Errno::ESRCH, Errno::EPERM
      nil # (nothing left to kill)
    ensure
      Process.wait(pid)
    end
  end
end
