# frozen_string_literal: true

require "json"
require "securerandom"
require "fileutils"
require "openssl"
require "monitor"
require_relative "config"
require_relative "runtime/live_hub"

module Lyn
  # Durable zero-dependency Job Queue with retries, dead-letter tracking, unique keys, priorities, leases, owners,
  # and realtime UI progress streaming (`job.progress(pct, msg)` -> `live("job:#{id}", job_progress(id))`).
  #
  # Where jobs live:
  #   Lyn::Queue.use_database          # a table on Lyn::Db (works across processes: web + `lynr queue:work`)
  #   Lyn::Queue.use_directory("tmp/jobs") # one JSON file per job (across processes on one machine)
  #   (neither)                        # this process's memory
  module Queue
    DEFAULT_LEASE_SECONDS = 300

    class JobContext
      attr_reader :id, :name, :payload, :attempts, :owner

      def initialize(queue, record)
        @queue = queue
        @id = record["id"]
        @name = record["name"]
        @payload = record["payload"]
        @attempts = record["attempts"]
        @owner = record["owner"]
      end

      # Reports progress (0-100) to the page following the job, and renews the job's lease. Returns the job's
      # progress (what job_progress(id) answers), so a job that ends with it still has a plain result.
      def progress(percent, message = nil, extra = nil)
        pct = [[percent.to_i, 0].max, 100].min
        @queue.update_progress(@id, percent: pct, message: message, status: pct >= 100 ? "completed" : "running", extra: extra)
        @queue.progress(@id)
      end

      # A job that runs longer than its lease without reporting progress calls this, or another worker takes it
      def extend_lease
        @queue.extend_lease(@id)
      end
    end

    # What every store shares: handlers, running a job, retries, progress and owners. A store implements
    # save(rec), load(id), records, claim_next(now) and find_unique(name, key).
    class BaseManager
      def initialize
        @handlers = {}
        @mutex = Monitor.new
      end

      # For Lyn Studio: memory and a folder are always there
      def connected? = true
      def initialized? = true

      # lease_seconds: how long a worker holds a job before another may take it (a worker that died). Progress
      # reports and JobContext#extend_lease renew it.
      def define(name, max_attempts: 3, lease_seconds: DEFAULT_LEASE_SECONDS, &handler)
        @handlers[name.to_s] = { handler: handler, max_attempts: max_attempts, lease_seconds: lease_seconds }
      end

      # unique_key: while a job with this key is queued or running, dispatching again returns its id.
      # priority: higher runs first. owner: the user the job belongs to (job_guard, owner?).
      def dispatch(name, payload = {}, delay: 0, max_attempts: nil, unique_key: nil, priority: 0, owner: nil)
        spec = @handlers[name.to_s]
        JSON.generate(payload) # a payload that can't be stored fails here, not in the worker
        now = Time.now.to_f
        rec = {
          "id" => "job_#{SecureRandom.hex(6)}",
          "name" => name.to_s,
          "payload" => payload,
          "status" => "queued",
          "percent" => 0,
          "message" => "Queued",
          "attempts" => 0,
          "max_attempts" => max_attempts || spec&.dig(:max_attempts) || 3,
          "priority" => priority.to_i,
          "unique_key" => unique_key.nil? || unique_key.to_s.empty? ? nil : unique_key.to_s,
          "owner" => owner.nil? || owner.to_s.empty? ? nil : owner.to_s,
          "available_at" => now + delay.to_f,
          "lease_until" => nil,
          "created_at" => now,
          "error" => nil,
          "result" => nil
        }
        existing = nil
        @mutex.synchronize do
          with_store_lock do
            existing = rec["unique_key"] && find_unique(rec["name"], rec["unique_key"])
            save(rec, new: true) unless existing
          end
        end
        return existing["id"] if existing
        publish_progress(rec)
        rec["id"]
      end

      def update_progress(id, percent:, message: nil, status: nil, extra: nil)
        rec = nil
        @mutex.synchronize do
          rec = load(id.to_s)
          return nil unless rec
          rec["percent"] = percent
          rec["message"] = message if message
          rec["status"] = status if status
          rec["extra"] = extra if extra
          rec["lease_until"] = Time.now.to_f + lease_for(rec) if rec["status"] == "running"
          save(rec)
        end
        publish_progress(rec)
        rec
      end

      def extend_lease(id)
        @mutex.synchronize do
          rec = load(id.to_s)
          return false unless rec && rec["status"] == "running"
          rec["lease_until"] = Time.now.to_f + lease_for(rec)
          save(rec)
          true
        end
      end

      # What pages can read of a job that failed, in development too: what went wrong (paths, host names, SQL) is in Lyn
      # Studio, failed_jobs and the worker's log. An error that is meant for visitors (Lyn::RpcError) is told.
      FAILED = "The job failed"

      # The job's progress as the store has it now: also what a worker in another process wrote
      def progress(id)
        rec = @mutex.synchronize { load(id.to_s) }
        return nil unless rec
        {
          "id" => rec["id"],
          "name" => rec["name"],
          "status" => rec["status"],
          "percent" => rec["percent"],
          "message" => rec["error"] && !rec["told"] ? FAILED : rec["message"], # (a job of an earlier version)
          "attempts" => rec["attempts"],
          "error" => rec["error"] && (rec["told"] || FAILED),
          "result" => rec["result"]
        }
      end

      def owner_of(id)
        @mutex.synchronize { load(id.to_s) }&.fetch("owner", nil)
      end

      # Whether user_id is the owner the job was dispatched with. A job without an owner belongs to nobody.
      def owner?(id, user_id)
        return false if user_id.nil? || user_id.to_s.empty?
        owner = owner_of(id)
        !owner.nil? && OpenSSL.fixed_length_secure_compare(OpenSSL::Digest::SHA256.digest(owner), OpenSSL::Digest::SHA256.digest(user_id.to_s))
      end

      # A guard for job progress channels that lets only the job's owner subscribe:
      #   Lyn::Live.channel("job:*", &Lyn::Queue.job_guard)
      # user_key: the field (or method) of the signed-in user holding the id compared with the owner.
      def job_guard(user_key = "id")
        manager = self
        lambda do |user, channel = ""|
          id = channel.to_s.delete_prefix("job:")
          next false if user.nil? || id.empty?
          uid = if user.is_a?(Hash)
                  user[user_key.to_s] || user[user_key.to_sym]
                elsif user.respond_to?(user_key)
                  user.public_send(user_key)
                end
          manager.owner?(id, uid)
        end
      end

      def work_next(now: Time.now.to_f)
        rec = nil
        expired = nil
        @mutex.synchronize do
          with_store_lock do
            rec = claim_next(now)
            return nil unless rec
            if rec["status"] == "running" && rec["attempts"] >= rec["max_attempts"]
              # Its worker died (the lease ran out) on the last attempt
              expired = rec
            else
              rec["status"] = "running"
              rec["reserved_at"] = now
              rec["worker"] = "process #{Process.pid}"
              rec["attempts"] += 1
              rec["lease_until"] = now + lease_for(rec)
              save(rec)
            end
          end
        end
        return fail_job(expired, "The worker running the job stopped before it finished (lease expired)") if expired

        publish_progress(rec)
        spec = @handlers[rec["name"]] || Queue.builtins[rec["name"]]
        return fail_job(rec, "No job handler defined for '#{rec['name']}'") unless spec
        return fail_job(rec, "Its payload can't be read") unless rec.key?("payload")

        begin
          res = json_safe(spec[:handler].call(rec["payload"], JobContext.new(self, rec)))
        rescue StandardError, ScriptError, SystemStackError, NoMemoryError => e # (one bad job doesn't end the worker)
          return fail_job(rec, e.message.to_s.empty? ? e.class.name : e.message, e.class.name, told: e.is_a?(RpcError) ? e.message : nil)
        end
        complete_job(rec, res)
      end

      # The worker: runs jobs as they come, until stopped (`lynr queue:work`). It goes on when the store can't be asked (the
      # database is away for a while), and says so once.
      def work(stop: -> { false }, pause: 0.5)
        down = nil
        until stop.call
          begin
            job = work_next
            warn "[Lyn::Queue] The jobs can be read again" if down
            down = nil
            sleep(job ? pause / 10.0 : pause)
          rescue StandardError => e
            warn "[Lyn::Queue] The jobs can't be read: #{e.message.lines.first.to_s.strip}" unless down == e.class
            down = e.class
            sleep(pause * 2)
          end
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
        all = @mutex.synchronize { records }
        {
          "queued" => all.count { |j| j["status"] == "queued" },
          "running" => all.count { |j| j["status"] == "running" },
          "completed" => all.count { |j| j["status"] == "completed" },
          "failed" => all.count { |j| j["status"] == "failed" },
          "recent" => all.last(25).reverse
        }
      end

      def failed_jobs
        @mutex.synchronize { records.select { |j| j["status"] == "failed" } }
      end

      # Puts a failed job back in the queue with fresh attempts. Returns its id, or nil when it isn't a failed job.
      def retry(id)
        rec = nil
        @mutex.synchronize do
          rec = load(id.to_s)
          return nil unless rec && rec["status"] == "failed"
          rec.merge!("status" => "queued", "attempts" => 0, "available_at" => Time.now.to_f, "message" => "Queued",
                     "error" => nil, "lease_until" => nil)
          save(rec)
        end
        publish_progress(rec)
        rec["id"]
      end

      # Puts every failed job back in the queue; returns how many
      def retry_all
        ids = failed_jobs.map { |j| j["id"] }
        ids.count { |id| self.retry(id) }
      end

      # Removes a failed job for good. true when there was one
      def forget(id)
        @mutex.synchronize do
          rec = load(id.to_s)
          return false unless rec && rec["status"] == "failed"
          with_store_lock { delete(rec["id"]) }
          true
        end
      end

      # Removes every failed job; returns how many
      def flush_failed
        failed_jobs.count { |j| forget(j["id"]) }
      end

      # Every job, oldest first (completed ones too)
      def all_jobs
        @mutex.synchronize { records }
      end

      private

      def lease_for(rec)
        ((@handlers[rec["name"]] || Queue.builtins[rec["name"]])&.dig(:lease_seconds) || DEFAULT_LEASE_SECONDS).to_f
      end

      # What a job returns is stored with it as JSON: a value that isn't (an object, a record containing itself)
      # is dropped rather than leave the job stuck as running
      def json_safe(value)
        JSON.parse(JSON.generate([value]))[0]
      rescue StandardError, JSON::NestingError, SystemStackError
        nil
      end

      # Seconds a worker tries to write down that a job is done
      STORE_SECONDS = 30

      # The job has run: a store that can't be written for a moment must not make it run again
      def complete_job(rec, result)
        until_stored do
          # Progress reports went through the store: start from what it has now
          rec = load(rec["id"]) || rec
          rec["status"] = "completed"
          rec["percent"] = 100
          rec["message"] = "Completed" if [nil, "Queued"].include?(rec["message"])
          rec["result"] = result
          rec["error"] = nil
          rec["lease_until"] = nil
          save(rec)
        end
        publish_progress(rec)
        rec
      end

      def until_stored
        ends = Process.clock_gettime(Process::CLOCK_MONOTONIC) + STORE_SECONDS
        wait = 0.1
        begin
          @mutex.synchronize { yield }
        rescue StandardError => e
          raise if Process.clock_gettime(Process::CLOCK_MONOTONIC) + wait > ends
          warn "[Lyn::Queue] A job's end couldn't be stored, trying again: #{e.message.lines.first.to_s.strip}" if wait == 0.1
          sleep(wait)
          wait = [wait * 2, 5].min
          retry
        end
      end

      # told: what the job says to visitors itself
      def fail_job(rec, err_msg, error_class = nil, told: nil)
        shown = told || FAILED
        until_stored do
          rec = load(rec["id"]) || rec
          rec["error"] = err_msg
          rec["error_class"] = error_class
          rec["told"] = shown
          rec["lease_until"] = nil
          if rec["attempts"] < rec["max_attempts"]
            rec["status"] = "queued"
            rec["available_at"] = Time.now.to_f + (2**rec["attempts"])
            rec["message"] = "Retry #{rec['attempts']}/#{rec['max_attempts']}: #{shown}"
          else
            rec["status"] = "failed"
            rec["message"] = shown
          end
          save(rec)
        end
        what = [error_class, err_msg].compact.join(": ")
        warn "[Lyn::Queue] #{rec['name']} (#{rec['id']}) failed, attempt #{rec['attempts']} of #{rec['max_attempts']}: #{Config.log_message(what)}"
        publish_progress(rec)
        rec
      end

      def publish_progress(rec)
        Runtime::LiveHub.notify("job:#{rec['id']}", progress(rec["id"]))
        Runtime::LiveHub.notify("jobs", { id: rec["id"], name: rec["name"], status: rec["status"], percent: rec["percent"] })
      rescue StandardError => e # (the job goes on: pages see its state at their next look)
        warn "[Lyn::Queue] The progress of #{rec['id']} wasn't sent: #{e.message.lines.first.to_s.strip}"
      end

      def with_store_lock
        yield
      end

      # The next job to run: queued and due, or running with an expired lease (its worker died); the highest
      # priority first, then the one due first.
      def pick(candidates, now)
        candidates.select { |j| claimable?(j, now) }
                  .min_by { |j| [-j["priority"].to_i, j["available_at"].to_f, j["created_at"].to_f] }
      end

      def claimable?(job, now)
        return false unless job
        (job["status"] == "queued" && job["available_at"].to_f <= now) ||
          (job["status"] == "running" && job["lease_until"] && job["lease_until"].to_f <= now)
      end

      def unfinished_with_key(candidates, name, key)
        candidates.find { |j| j["name"] == name && j["unique_key"] == key && %w[queued running].include?(j["status"]) }
      end
    end

    # In memory, or one JSON file per job in storage_dir (shared by the processes on one machine)
    class Manager < BaseManager
      def initialize(storage_dir: nil)
        super()
        @storage_dir = storage_dir
        FileUtils.mkdir_p(@storage_dir, mode: 0o700) if @storage_dir # job payloads: the owner's only
        @jobs = {}
        @order = []
        @stamps = {}
        sync_from_disk!
      end

      private

      def save(rec, new: false)
        rec["updated_at"] = Time.now.to_f
        @jobs[rec["id"]] = rec
        @order << rec["id"] if new
        persist!(rec)
      end

      def load(id)
        read_job!(id) if @storage_dir
        @jobs[id]
      end

      def records
        sync_from_disk!
        @order.filter_map { |id| @jobs[id] }
      end

      def delete(id)
        @jobs.delete(id)
        @order.delete(id)
        @stamps.delete(id)
        File.delete(File.join(@storage_dir, "#{id}.json")) if @storage_dir && JOB_ID.match?(id) && File.exist?(File.join(@storage_dir, "#{id}.json"))
      end

      def claim_next(now)
        rec = pick(@order.map { |id| @jobs[id] }, now)
        rec = pick(@order.map { |id| @jobs[id] }, now) if rec.nil? && sync_from_disk!
        return nil unless rec
        # As its file says now: another process may have taken it since
        read_job!(rec["id"]) if @storage_dir
        rec = @jobs[rec["id"]]
        claimable?(rec, now) ? rec : nil
      end

      def find_unique(name, key)
        sync_from_disk!
        unfinished_with_key(@order.map { |id| @jobs[id] }, name, key)
      end

      JOB_ID = /\Ajob_[0-9a-f]{12}\z/

      # Written next to it, then renamed: another process never reads half a job
      def persist!(rec)
        return unless @storage_dir
        path = File.join(@storage_dir, "#{rec['id']}.json")
        tmp = "#{path}.#{Process.pid}.tmp"
        begin
          File.open(tmp, File::WRONLY | File::CREAT | File::TRUNC, 0o600) { |f| f.write(JSON.generate(rec)) }
          File.rename(tmp, path)
        ensure
          File.unlink(tmp) if File.exist?(tmp)
        end
        @stamps[rec["id"]] = stamp(path)
      end

      def stamp(path)
        st = File.stat(path)
        [st.ino, st.mtime.to_r, st.size]
      rescue SystemCallError
        nil
      end

      # Taking a job is one step for all processes that share the folder: only one of them gets it
      def with_store_lock
        return yield unless @storage_dir
        File.open(File.join(@storage_dir, ".lock"), File::RDWR | File::CREAT, 0o600) do |f|
          f.flock(File::LOCK_EX)
          yield
        end
      end

      # Reads the jobs other processes added or changed. false when the folder is as it was at the last look
      def sync_from_disk!
        return false unless @storage_dir
        changed = File.stat(@storage_dir).mtime.to_r
        return false if changed == @dir_seen
        # A folder changed within the last second may change again within the same clock tick: look again next time
        @dir_seen = Time.now.to_r - changed > 1 ? changed : nil
        Dir.glob("job_*.json", base: @storage_dir).sort.each { |f| read_job!(File.basename(f, ".json")) }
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

    # Jobs in a table (_lyn_jobs) on a Lyn::Db connection: the web process and `lynr queue:work` share them, and
    # job_progress(id) reads what the worker wrote. With Lyn::Live.use_database the live events reach the page too.
    class DatabaseManager < BaseManager
      TABLE = "_lyn_jobs"

      def initialize(connection: :default)
        super()
        @connection = connection
        @ensured = nil # the connection whose table is there
      end

      # Whether the store can be asked, and whether anything was ever put in it (reading makes no table)
      def connected?
        Lyn::Db.connected?(@connection)
      end

      def initialized?
        connected? && conn.table_exists?(TABLE)
      end

      private

      def conn
        Lyn::Db.connection(@connection)
      end

      # (an earlier table on PostgreSQL has its times as REAL, which rounds them to two minutes)
      def ensure_table!
        conn = self.conn
        return if conn.equal?(@ensured)
        conn.table_there?(TABLE) ? widen_times(conn) : conn.make_table(TABLE) { columns_sql(conn.dialect).each { |sql| conn.execute(sql) } }
        @ensured = conn unless conn.in_transaction? # (made in a transaction, it may be gone again)
      end

      def columns_sql(dialect)
        key = dialect == :mysql ? "VARCHAR(191)" : "TEXT" # (MySQL can't index a TEXT)
        time = dialect == :sqlite ? "REAL" : "DOUBLE PRECISION"
        ["CREATE TABLE IF NOT EXISTS #{TABLE} (id #{key} PRIMARY KEY, name TEXT NOT NULL, status #{key} NOT NULL, priority INTEGER NOT NULL DEFAULT 0, " \
         "available_at #{time} NOT NULL, lease_until #{time}, unique_key TEXT, owner TEXT, created_at #{time} NOT NULL, " \
         "claim TEXT, record #{dialect == :mysql ? 'LONGTEXT' : 'TEXT'} NOT NULL)",
         "CREATE INDEX #{'IF NOT EXISTS ' unless dialect == :mysql}#{TABLE}_due ON #{TABLE} (status, priority, available_at)"]
      end

      def widen_times(conn)
        return unless conn.dialect == :postgres && conn.column_details(TABLE).any? { |c| c["name"] == "available_at" && c["type"] == "real" }
        conn.execute("ALTER TABLE #{TABLE} #{%w[available_at lease_until created_at].map { |c| "ALTER COLUMN #{c} TYPE DOUBLE PRECISION" }.join(', ')}")
      rescue StandardError => e
        warn "[Lyn::Queue] The times in #{TABLE} are rounded, and couldn't be made exact: #{e.message.lines.first.to_s.strip}"
      end

      def columns_of(rec)
        {
          "name" => rec["name"], "status" => rec["status"], "priority" => rec["priority"].to_i,
          "available_at" => rec["available_at"].to_f, "lease_until" => rec["lease_until"],
          "unique_key" => rec["unique_key"], "owner" => rec["owner"], "created_at" => rec["created_at"].to_f,
          "record" => JSON.generate(rec)
        }
      end

      def save(rec, new: false)
        ensure_table!
        rec["updated_at"] = Time.now.to_f
        if new
          conn.table(TABLE).insert(columns_of(rec).merge("id" => rec["id"]))
        else
          conn.table(TABLE).where("id", rec["id"]).update(columns_of(rec))
        end
      end

      def decode(row)
        row && JSON.parse(row["record"].to_s)
      rescue JSON::ParserError
        nil
      end

      def load(id)
        ensure_table!
        decode(conn.table(TABLE).select("record").where("id", id).first)
      end

      def records
        ensure_table!
        conn.table(TABLE).select("record").order_by("created_at").get.filter_map { |r| decode(r) }
      end

      def delete(id)
        ensure_table!
        conn.table(TABLE).where("id", id).delete
      end

      def find_unique(name, key)
        ensure_table!
        rows = conn.table(TABLE).select("record").where("name", name).where("unique_key", key)
                   .where("status", "IN", %w[queued running]).get
        rows.filter_map { |r| decode(r) }.first
      end

      # Claimed with a conditional UPDATE carrying a fresh token, then read back: of two workers that picked the
      # same row, only the one whose token is there has it. Works on every driver (no affected-row count needed).
      def claim_next(now)
        ensure_table!
        sql = "SELECT id, name, record, claim FROM #{TABLE} WHERE (status = 'queued' AND available_at <= ?) OR " \
              "(status = 'running' AND lease_until IS NOT NULL AND lease_until <= ?) " \
              "ORDER BY priority DESC, available_at ASC, created_at ASC LIMIT 1"
        row = conn.query_one(sql, [now, now]) or return nil
        rec = decode(row)
        # A record that can't be read isn't run with nothing, and doesn't stand in the way of the jobs behind it
        rec = { "id" => row["id"], "name" => row["name"], "attempts" => 0, "max_attempts" => 1, "created_at" => now, "available_at" => now } unless rec.is_a?(Hash) && rec["id"] == row["id"]
        token = SecureRandom.hex(8)
        # Every claim writes a new token, so a second worker holding the same old row matches nothing
        conn.execute("UPDATE #{TABLE} SET claim = ? WHERE id = ? AND COALESCE(claim, '') = ?",
                     [token, rec["id"], row["claim"].to_s])
        mine = conn.query_one("SELECT claim, record FROM #{TABLE} WHERE id = ?", [rec["id"]])
        return nil unless mine && mine["claim"] == token
        decoded = decode(mine)
        decoded.is_a?(Hash) && decoded["id"] == row["id"] ? decoded : rec
      end
    end

    class << self
      def manager
        @manager ||= Manager.new
      end

      # Jobs Lyn itself defines (queued mail): every manager runs them, without a define
      def builtin(name, max_attempts: 3, lease_seconds: DEFAULT_LEASE_SECONDS, &handler)
        builtins[name.to_s] = { handler: handler, max_attempts: max_attempts, lease_seconds: lease_seconds }
      end

      def builtins
        @builtins ||= {}
      end

      def use_directory(dir)
        @manager = Manager.new(storage_dir: dir)
      end

      # Jobs in the _lyn_jobs table of a Lyn::Db connection, shared by every process that connects to it
      def use_database(connection: :default)
        @manager = DatabaseManager.new(connection: connection)
      end

      def define(name, **opts, &block) = manager.define(name, **opts, &block)
      def dispatch(name, payload = {}, **opts) = manager.dispatch(name, payload, **opts)
      def progress(id) = manager.progress(id)
      def work_next(**opts) = manager.work_next(**opts)
      def work_all(**opts) = manager.work_all(**opts)
      def work(**opts) = manager.work(**opts)
      def stats = manager.stats
      def failed_jobs = manager.failed_jobs
      def retry(id) = manager.retry(id)
      def retry_all = manager.retry_all
      def forget(id) = manager.forget(id)
      def flush_failed = manager.flush_failed
      def all_jobs = manager.all_jobs

      # Job ids are "job_" and 12 hex digits; Lyn Studio's page sends them as numbers (48 bits fit a JS number)
      def numeric_id(id)
        id.to_s.match?(/\Ajob_[0-9a-f]{12}\z/) ? id.to_s.delete_prefix("job_").to_i(16) : nil
      end

      def job_id(number)
        n = number.is_a?(Integer) ? number : (number.to_s[/\A\d{1,15}\z/]&.to_i if number.is_a?(String))
        n && n.positive? && n < 2**48 ? format("job_%012x", n) : nil
      end
      def owner_of(id) = manager.owner_of(id)
      def owner?(id, user_id) = manager.owner?(id, user_id)
      # Asks whichever store is in use when the guard runs (use_database may come after the channel is declared)
      def job_guard(user_key = "id")
        ->(user, channel = "") { manager.job_guard(user_key).call(user, channel) }
      end
      def reset! = (@manager = Manager.new)
    end
  end
end
