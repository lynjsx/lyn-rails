# frozen_string_literal: true

require "digest"
require "json"
require "rbconfig"
require "securerandom"
require_relative "../schedule"
require_relative "activity_store"

module Lyn
  class Studio
    # Lyn Studio's Schedules page: the scheduled tasks with what is known of their runs, and Run now.
    #
    # Run now starts `lynr schedule:run` for one task, a process of its own: the task runs as it does from the scheduler
    # (nobody is signed in, there is no request), one that calls exit or crashes doesn't take the server along, and a
    # long one goes on when Studio has stopped waiting. (lyn-php: Lyn\Dev\TaskRuns)
    class TaskRuns
      # Seconds Studio waits for the end; a server with one thread answers nobody else in that time
      WAIT = 30
      WAIT_ALONE = 3
      LYNR = File.expand_path("../../../exe/lynr", __dir__)
      STILL_RUNNING = "Not run: it is still running"

      class << self
        # What schedules/run takes: the task's position and name, so that the id of a task that was moved or renamed since
        # finds nothing rather than another one
        def id(index, task)
          "#{index}:#{Text.utf8(task.name)}"
        end

        def find(id)
          Schedule.tasks.each_with_index.find { |task, index| self.id(index, task) == id }&.first
        end

        def list(store)
          tasks = Schedule.tasks.dup
          runs = store.runs
          keys = ActivityStore.task_keys(tasks)
          tasks.each_with_index.map do |task, index|
            problem = Schedule.problem_of(task)
            run = runs[keys[index]]
            { "id" => id(index, task), "name" => Text.utf8(task.name), "description" => nil, "expression" => Text.utf8(task.expression),
              "timezone" => zone_name(task.timezone), "problem" => problem && Mask.message(problem),
              "nextRun" => problem ? nil : Schedule.next_runs(task).first&.to_i,
              "running" => run ? run[:running] : false, "lastRun" => run && run[:last] }
          end
        end

        # The zone a task's expression is read in; nil: this computer's, which has no name here
        def zone_name(zone)
          return zone.casecmp?("UTC") ? "UTC" : zone if zone.is_a?(String)
          return %i[identifier name].find { |m| zone.respond_to?(m) }&.then { |m| zone.public_send(m).to_s } if zone
          name = ENV["TZ"].to_s.delete_prefix(":")
          name.empty? ? nil : Text.utf8(name)
        end

        # What the process of run does, after the app's bootstrap has registered the tasks
        def child(project, file)
          request = JSON.parse(File.read(file, encoding: "UTF-8")) rescue nil
          id = request.is_a?(Hash) ? request["id"].to_s : ""
          task = find(id)
          if task.nil?
            return answer(file, failed("`lynr schedule:run` doesn't know this task: register it in the file that \"bootstrap\" in lyn.json names"))
          end
          # One Run now of a task at a time, also of a task that may overlap: a second click is a mistake
          name = Digest::SHA1.hexdigest("#{project.config.root}\n#{id}")
          File.open(File.join(PrivateDir.temp("task-runs"), "#{name}.lock"), File::WRONLY | File::CREAT, 0o600) do |lock|
            next answer(file, skipped) unless lock.flock(File::LOCK_EX | File::LOCK_NB)
            result = Schedule.run_now(task)
            lock.flock(File::LOCK_UN) # (a process that the task left running may have the file open too)
            case result["status"]
            when "ran" then answer(file, result)
            when "failed" then answer(file, result.merge("error" => ActivityStore.reason(result["error"])))
            else answer(file, skipped)
            end
          end
        end

        def failed(error)
          { "status" => "failed", "durationMs" => nil, "error" => error }
        end

        # Removes the request files of servers that died before they could. (An hour old: another container may share the
        # folder, and its processes can't be seen from here)
        def sweep(dir = PrivateDir.temp("task-runs"))
          Dir.children(dir).each do |name|
            pid = name[/\A(\d+)-\h{24}\.json\z/, 1] || (name.match?(/\A\h{24}\.json\z/) && "0") or next
            file = File.join(dir, name)
            File.delete(file) if File.mtime(file) < Time.now - 3600 && !alive?(pid.to_i)
          rescue SystemCallError
            nil
          end
        rescue SystemCallError, Lyn::Error
          nil
        end

        private

        def alive?(pid)
          pid.positive? && Process.kill(0, pid) == 1
        rescue Errno::EPERM
          true
        rescue SystemCallError
          false
        end

        def skipped
          { "status" => "skipped", "durationMs" => nil, "error" => STILL_RUNNING }
        end

        # (not made again when a server that has ended since took its folder along)
        def answer(file, result)
          File.open(file, File::WRONLY | File::TRUNC) { |f| f.write(JSON.generate(result)) }
        rescue SystemCallError
          nil
        end
      end

      def initialize(wait: WAIT, wait_alone: WAIT_ALONE)
        @wait = wait
        @wait_alone = wait_alone
      end

      # Runs the task and waits for its end, but not for ever. alone: whether the server answers one request at a time.
      # Returns {"ok", "status" => "ran", "failed", "skipped" or "running", "durationMs", "error"}
      def run(project, id, alone: false)
        config = File.join(project.config.root, "lyn.json")
        unless File.file?(config)
          return result_of(self.class.failed("Studio runs a task as `lynr schedule:run` does, and that needs a lyn.json: there is none in #{project.config.root}"))
        end
        # The id goes in a file and the result comes back in it: a name can have characters that a command line can't
        self.class.sweep
        file = File.join(PrivateDir.temp("task-runs"), "#{Process.pid}-#{SecureRandom.hex(12)}.json")
        File.open(file, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |f| f.write(JSON.generate({ "id" => id })) }
        waiter = waiting_for(start(config, file), self.class.find(id))
        waiter.join(alone ? @wait_alone : @wait)
        said = JSON.parse(File.read(file, encoding: "UTF-8")) rescue nil
        return result_of(said) if said.is_a?(Hash) && said["status"]
        if waiter.alive?
          # (it may not even have read the file yet: an app can take longer to start than a server with one thread waits)
          left = file
          file = nil
          Thread.new { waiter.join and File.delete(left) rescue nil }
          return { "ok" => true, "status" => "running", "durationMs" => nil, "error" => nil }
        end
        ended = waiter.value
        why = ended.signaled? ? "signal #{ended.termsig}" : "exit code #{ended.exitstatus}"
        result_of(self.class.failed("The task ended its process (#{why})"))
      rescue SystemCallError, Lyn::Error => e
        result_of(self.class.failed("The task didn't run: #{Mask.message(e.message)}"))
      ensure
        (File.delete(file) rescue nil) if file # (the task may have deleted it)
      end

      private

      # A thread that ends when the process does. A process that crashed still has the task's lock against overlapping, and
      # the scheduler would skip the task until that expires
      def waiting_for(pid, task)
        Thread.new do
          ended = Process.wait2(pid).last
          Schedule.give_back_lock(task, pid) if task
          ended
        end
      end

      # What the task prints is for the server's log. close_others: the task's process must not hold the server's sockets,
      # or a restarted server would find its port taken
      def start(config, file)
        Process.spawn(RbConfig.ruby, LYNR, "schedule:run", config, "--studio=#{file}",
                      in: File::NULL, out: :err, err: :err, close_others: true)
      end

      def result_of(said)
        { "ok" => said["status"] == "ran", "status" => said["status"], "durationMs" => said["durationMs"], "error" => said["error"] }
      end
    end
  end
end
