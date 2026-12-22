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
  # its own (remote_demo_child.rb) that gets:
  #
  # - a few environment variables instead of the app's (no .env values), and an empty folder that is deleted afterwards;
  # - no files but Ruby's and Lyn's own, no way to write one, no network, no other programs or processes. Ruby can't take
  #   these from its own code (any list of forbidden methods has a way around it), so the operating system does: macOS's
  #   sandbox (SANDBOX), Linux's system call filter (RemoteDemoFilter). Where there is neither, demos aren't run;
  # - a limit on its time, output and memory. It is killed when it goes over one.
  #
  # The page is served with Content-Security-Policy: sandbox, so its scripts run in an origin of their own and can't call
  # Studio or the app. It is not a virtual machine, so Studio asks before it opens a repository that isn't Lyn's own.
  class RemoteDemo
    class Error < Lyn::Error; end

    TIME_LIMIT = 10 # seconds
    MAX_OUTPUT = 2 * 1024 * 1024
    MAX_MEMORY = 1024 * 1024 * 1024
    # Everything of the environment that the process gets
    ENV_KEYS = %w[LANG LC_ALL LC_CTYPE LD_LIBRARY_PATH TZ].freeze
    LIB_DIR = File.expand_path("..", __dir__)
    CHILD = File.join(__dir__, "remote_demo_child.rb")
    SANDBOX = "/usr/bin/sandbox-exec"
    HEADERS = {
      "content-security-policy" => "sandbox allow-scripts; frame-ancestors 'self'; form-action 'none'; base-uri 'none'",
      "x-frame-options" => "SAMEORIGIN", "referrer-policy" => "no-referrer", "x-content-type-options" => "nosniff",
      "cache-control" => "no-store"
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

      # What keeps a demo in on this system: :sandbox (macOS), :filter (Linux), or nil
      def kept_in_by(platform = RUBY_PLATFORM, sandbox = SANDBOX)
        case platform
        when /darwin/ then :sandbox if File.executable?(sandbox)
        when /linux/ then :filter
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
      by = self.class.kept_in_by
      unless by
        raise Error, "Demos aren't run on this system: only on macOS and Linux can Lyn keep somebody else's code away from your files " \
                     "and network. Its source is in the Code tab."
      end
      Dir.mktmpdir("lyn-demo-") do |dir|
        dir = File.realpath(dir)
        write_project(dir, name, component, demo)
        answer = ask(dir, by)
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

    # Runs the process and returns what it wrote: one line of JSON, {"html": ...} or {"error": ...}. Everything it says
    # comes through pipes: in place of a file the demo could put a link, or a pipe that is never at its end
    def ask(dir, by)
      out, out_writer = IO.pipe
      err, err_writer = IO.pipe
      command = [RbConfig.ruby, "--disable-gems", "-I", LIB_DIR, CHILD, dir, by.to_s]
      command = [SANDBOX, "-p", sandbox_profile(dir), *command] if by == :sandbox
      limits = { rlimit_cpu: @time_limit.ceil, rlimit_fsize: 0, rlimit_core: 0 }
      limits[:rlimit_as] = MAX_MEMORY if by == :filter # (macOS doesn't keep to it: see too_big?)
      pid = Process.spawn(environment(dir), *command, unsetenv_others: true, pgroup: true, close_others: true, chdir: dir,
                                                      umask: 0o077, in: File::NULL, out: out_writer, err: err_writer, **limits)
      [out_writer, err_writer].each(&:close)
      said, why = listen(pid, out, err)
      raise Error, why if why
      parse(said[out]) || raise(Error, stopped_message(said[err]))
    ensure
      stop(pid) if pid
      [out, out_writer, err, err_writer].each { |io| io&.close }
    end

    # LANG and the like, and where it is. (TZ: without one the C library would look at /etc/localtime again and again)
    def environment(dir)
      zone = File.exist?("/etc/localtime") ? { "TZ" => ":/etc/localtime" } : {}
      zone.merge(ENV.to_h.slice(*ENV_KEYS)).merge("HOME" => dir, "TMPDIR" => dir)
    end

    # macOS: what the process may do, everything else is refused. It reads Ruby's folders, the libraries it uses, Lyn's own
    # code and the demo's folder, and writes nothing
    def sandbox_profile(dir)
      config = RbConfig::CONFIG
      ruby = File.realpath(RbConfig.ruby)
      brew = %w[/opt/homebrew /usr/local /opt/local].flat_map { |top| %w[Cellar opt lib libexec share].map { |sub| "#{top}/#{sub}" } }
      folders = [*config.values_at("prefix", "rubylibprefix", "libdir"), *brew, "/nix/store", "/System/Library", "/System/Volumes/Preboot/Cryptexes",
                 "/usr/lib", "/usr/share", "/private/var/db/timezone", LIB_DIR, File.expand_path("../runtime/dist", LIB_DIR), dir]
      folders = folders.compact.select { |f| File.directory?(f) && f != "/" }.flat_map { |f| [f, File.realpath(f)] }.uniq
      files = %w[/dev/null /dev/random /dev/urandom /private/etc/localtime /private/etc/hosts /private/etc/resolv.conf /private/var/run/resolv.conf] +
              Dir.glob("/{opt/homebrew,usr/local}/etc/openssl*/openssl.cnf") + [ruby]
      above = (folders + files).flat_map { |f| parents(f) }.uniq + %w[/etc /tmp /var]
      <<~PROFILE
        (version 1)
        (deny default)
        (allow process-exec* (literal #{quoted(ruby)}) (literal #{quoted(RbConfig.ruby)}))
        (allow signal (target self))
        (allow sysctl-read)
        (allow file-read-metadata #{above.map { |f| "(literal #{quoted(f)})" }.join(' ')})
        (allow file-read* (literal "/") #{files.map { |f| "(literal #{quoted(f)})" }.join(' ')} #{folders.map { |f| "(subpath #{quoted(f)})" }.join(' ')})
        (allow file-write-data (literal "/dev/null"))
      PROFILE
    end

    def parents(path)
      out = []
      out << path while (path = File.dirname(path)) != "/"
      out
    end

    def quoted(path)
      "\"#{path.gsub(/["\\]/) { |c| "\\#{c}" }}\""
    end

    # What the process says until its answer has its line end, or its output ends: [{ pipe => bytes }, why it was stopped]
    def listen(pid, out, err)
      deadline = now + @time_limit
      said = { out => +"".b, err => +"".b }
      open = [out, err]
      until open.empty? || said[out].end_with?("\n")
        left = deadline - now
        return [said, "The demo took longer than #{@time_limit} seconds and was stopped."] if left <= 0
        return [said, "The demo used more than #{MAX_MEMORY / 1024 / 1024} MB of memory and was stopped."] if too_big?(pid)
        ready, = IO.select(open, nil, nil, [left, 0.25].min)
        (ready || []).each do |io|
          chunk = io.read_nonblock(65_536, exception: false)
          chunk.nil? ? open.delete(io) : (said[io] << chunk unless chunk == :wait_readable)
        end
        return [said, "The demo's page is larger than #{@max_output / 1024} KB and was stopped."] if said.values.sum(&:bytesize) > @max_output
      end
      [said, nil]
    end

    # macOS has no limit on memory that it keeps to: asked four times a second
    def too_big?(pid, platform = RUBY_PLATFORM)
      return false unless platform.include?("darwin") && now - @asked.to_f > 0.25
      @asked = now
      IO.popen(["/bin/ps", "-o", "rss=", "-p", pid.to_s], err: File::NULL, &:read).to_i * 1024 > MAX_MEMORY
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

    def stopped_message(said)
      said = said.byteslice(0, 2000).force_encoding(Encoding::UTF_8).scrub.strip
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
