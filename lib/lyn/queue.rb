# frozen_string_literal: true

require "json"
require "securerandom"
require "fileutils"
require_relative "config"
require_relative "runtime/live_hub"

module Lyn
  # Durable zero-dependency Job Queue with retries, dead-letter tracking,
  # and realtime UI progress streaming (`job.progress(pct, msg)` -> `live("job:#{id}", job_progress(id))`).
  module Queue
    class JobContext
      attr_reader :id, :name, :payload, :attempts

      def initialize(queue, record)
        @queue = queue
        @id = record["id"]
        @name = record["name"]
        @payload = record["payload"]
        @attempts = record["attempts"]
      end

      def progress(percent, message = nil, extra = nil)
        pct = [[percent.to_i, 0].max, 100].min
        @queue.update_progress(@id, percent: pct, message: message, status: pct >= 100 ? "completed" : "running", extra: extra)
      end
    end

    class Manager
      def initialize(storage_dir: nil)
        @storage_dir = storage_dir
        FileUtils.mkdir_p(@storage_dir, mode: 0o700) if @storage_dir # job payloads: the owner's only
        @handlers = {}
        @jobs = {}
        @order = []
        @stamps = {}
        @mutex = Mutex.new
        sync_from_disk!
      end

      def define(name, max_attempts: 3, &handler)
        @handlers[name.to_s] = { handler: handler, max_attempts: max_attempts }
      end

      def dispatch(name, payload = {}, delay: 0, max_attempts: nil)
        spec = @handlers[name.to_s]
        id = "job_#{SecureRandom.hex(6)}"
        now = Time.now.to_f
        rec = {
          "id" => id,
          "name" => name.to_s,
          "payload" => payload,
          "status" => "queued",
          "percent" => 0,
          "message" => "Queued",
          "attempts" => 0,
          "max_attempts" => max_attempts || spec&.dig(:max_attempts) || 3,
          "available_at" => now + delay.to_f,
          "created_at" => now,
          "error" => nil,
          "result" => nil
        }
        @mutex.synchronize do
          @jobs[id] = rec
          @order << id
          persist!(rec)
        end
        publish_progress(rec)
        id
      end

      def update_progress(id, percent:, message: nil, status: nil, extra: nil)
        rec = nil
        @mutex.synchronize do
          rec = @jobs[id.to_s]
          return nil unless rec
          rec["percent"] = percent
          rec["message"] = message if message
          rec["status"] = status if status
          rec["extra"] = extra if extra
          persist!(rec)
        end
        publish_progress(rec)
        rec
      end

      def progress(id)
        rec = @mutex.synchronize { @jobs[id.to_s]&.dup }
        return nil unless rec
        {
          "id" => rec["id"],
          "name" => rec["name"],
          "status" => rec["status"],
          "percent" => rec["percent"],
          "message" => rec["message"],
          "attempts" => rec["attempts"],
          "error" => rec["error"] && (Lyn::Config.production? ? "Job failed" : rec["error"]),
          "result" => rec["result"]
        }
      end

      def work_next(now: Time.now.to_f)
        rec = nil
        @mutex.synchronize do
          with_dir_lock do
            rec = next_due(now)
            if rec.nil? && sync_from_disk!
              rec = next_due(now)
            end
            return nil unless rec
            rec["status"] = "running"
            rec["attempts"] += 1
            persist!(rec)
          end
        end

        publish_progress(rec)
        spec = @handlers[rec["name"]]
        unless spec
          return fail_job(rec, "No job handler defined for '#{rec['name']}'")
        end

        begin
          ctx = JobContext.new(self, rec)
          res = spec[:handler].call(rec["payload"], ctx)
          @mutex.synchronize do
            rec["status"] = "completed"
            rec["percent"] = 100
            rec["message"] = "Completed" if rec["message"] == "Queued"
            rec["result"] = res
            rec["error"] = nil
            persist!(rec)
          end
          publish_progress(rec)
          rec
        rescue StandardError => e
          fail_job(rec, e.message)
        end
      end

      def work_all(now: Time.now.to_f)
        ran = []
        while (j = work_next(now: now))
          ran << j
        end
        ran
      end

      def stats
        @mutex.synchronize do
          all = @jobs.values
          {
            "queued" => all.count { |j| j["status"] == "queued" },
            "running" => all.count { |j| j["status"] == "running" },
            "completed" => all.count { |j| j["status"] == "completed" },
            "failed" => all.count { |j| j["status"] == "failed" },
            "recent" => all.last(25).reverse
          }
        end
      end

      def failed_jobs
        @mutex.synchronize { @jobs.values.select { |j| j["status"] == "failed" } }
      end

      private

      def fail_job(rec, err_msg)
        # The message goes to browsers that follow the job (progress, live events). In production what went wrong (paths,
        # host names, SQL) stays on the server, in failed_jobs and the job's file
        shown = Lyn::Config.production? ? "the job raised an error" : err_msg
        @mutex.synchronize do
          rec["error"] = err_msg
          if rec["attempts"] < rec["max_attempts"]
            rec["status"] = "queued"
            rec["available_at"] = Time.now.to_f + (2**rec["attempts"])
            rec["message"] = "Retry #{rec['attempts']}/#{rec['max_attempts']}: #{shown}"
          else
            rec["status"] = "failed"
            rec["message"] = "Failed: #{shown}"
          end
          persist!(rec)
        end
        publish_progress(rec)
        rec
      end

      def publish_progress(rec)
        Runtime::LiveHub.notify("job:#{rec['id']}", progress(rec["id"]))
        Runtime::LiveHub.notify("jobs", { id: rec["id"], name: rec["name"], status: rec["status"], percent: rec["percent"] })
      end

      JOB_ID = /\Ajob_[0-9a-f]{12}\z/

      # Written next to it, then renamed: another process never reads half a job
      def persist!(rec)
        return unless @storage_dir
        path = File.join(@storage_dir, "#{rec['id']}.json")
        tmp = "#{path}.#{Process.pid}.tmp"
        File.open(tmp, File::WRONLY | File::CREAT | File::TRUNC, 0o600) { |f| f.write(JSON.generate(rec)) }
        File.rename(tmp, path)
        @stamps[rec["id"]] = stamp(path)
      end

      def stamp(path)
        st = File.stat(path)
        [st.ino, st.mtime.to_r, st.size]
      rescue SystemCallError
        nil
      end

      # Taking a job is one step for all processes that share the folder: only one of them gets it
      def with_dir_lock
        return yield unless @storage_dir
        File.open(File.join(@storage_dir, ".lock"), File::RDWR | File::CREAT, 0o600) do |f|
          f.flock(File::LOCK_EX)
          yield
        end
      end

      # The first job that is queued and due, as its file says now: another process may have taken it since
      def next_due(now)
        @order.each do |id|
          next unless due?(@jobs[id], now)
          read_job!(id) if @storage_dir
          return @jobs[id] if due?(@jobs[id], now)
        end
        nil
      end

      def due?(job, now)
        job && job["status"] == "queued" && job["available_at"] <= now
      end

      # Reads the jobs other processes added or changed. false when the folder is as it was at the last look
      def sync_from_disk!
        return false unless @storage_dir
        changed = File.stat(@storage_dir).mtime.to_r
        return false if changed == @dir_seen
        # A folder changed within the last second may change again within the same clock tick: look again next time
        @dir_seen = Time.now.to_r - changed > 1 ? changed : nil
        Dir.glob(File.join(@storage_dir, "job_*.json")).sort.each { |f| read_job!(File.basename(f, ".json")) }
        true
      end

      def read_job!(id)
        return unless JOB_ID.match?(id)
        path = File.join(@storage_dir, "#{id}.json")
        seen = stamp(path)
        return if seen.nil? || seen == @stamps[id]
        rec = JSON.parse(File.read(path, encoding: "UTF-8"))
        return unless rec.is_a?(Hash) && rec["id"] == id
        @order << id unless @jobs.key?(id)
        @jobs[id] = rec
        @stamps[id] = seen
      rescue StandardError
        nil
      end
    end

    class << self
      def manager
        @manager ||= Manager.new
      end

      def use_directory(dir)
        @manager = Manager.new(storage_dir: dir)
      end

      def define(name, **opts, &block) = manager.define(name, **opts, &block)
      def dispatch(name, payload = {}, **opts) = manager.dispatch(name, payload, **opts)
      def progress(id) = manager.progress(id)
      def work_next(**opts) = manager.work_next(**opts)
      def work_all(**opts) = manager.work_all(**opts)
      def stats = manager.stats
      def failed_jobs = manager.failed_jobs
      def reset! = (@manager = Manager.new)
    end
  end
end
