# frozen_string_literal: true

require "json"
require "securerandom"
require "fileutils"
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
        @mutex = Mutex.new
        load_persisted! if @storage_dir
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
          "error" => rec["error"],
          "result" => rec["result"]
        }
      end

      def work_next(now: Time.now.to_f)
        rec = nil
        @mutex.synchronize do
          id = @order.find do |jid|
            j = @jobs[jid]
            j && j["status"] == "queued" && j["available_at"] <= now
          end
          return nil unless id
          rec = @jobs[id]
          rec["status"] = "running"
          rec["attempts"] += 1
          persist!(rec)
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
        @mutex.synchronize do
          rec["error"] = err_msg
          if rec["attempts"] < rec["max_attempts"]
            rec["status"] = "queued"
            rec["available_at"] = Time.now.to_f + (2**rec["attempts"])
            rec["message"] = "Retry #{rec['attempts']}/#{rec['max_attempts']}: #{err_msg}"
          else
            rec["status"] = "failed"
            rec["message"] = "Failed: #{err_msg}"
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

      def persist!(rec)
        return unless @storage_dir
        File.open(File.join(@storage_dir, "#{rec['id']}.json"), File::WRONLY | File::CREAT | File::TRUNC, 0o600) do |f|
          f.write(JSON.generate(rec))
        end
      end

      def load_persisted!
        Dir.glob(File.join(@storage_dir, "job_*.json")).sort.each do |f|
          rec = JSON.parse(File.read(f, encoding: "UTF-8"))
          @jobs[rec["id"]] = rec
          @order << rec["id"]
        rescue StandardError
          nil
        end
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
