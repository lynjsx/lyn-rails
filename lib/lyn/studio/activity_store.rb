# frozen_string_literal: true

require "digest"
require "json"
require "securerandom"
require "socket"
require_relative "../config"
require_relative "mask"
require_relative "private_dir"

module Lyn
  class Studio
    # What Lyn Studio keeps itself so that its Activity pages have something to show: the last mails, and the last run
    # of each scheduled task. In files in the cache folder (.lyn-cache/studio), because mail is mostly sent by
    # `lynr queue:work` and tasks run in `lynr schedule:work`, which are other processes than the server.
    #
    # Mails hold sign-in and reset links and people's addresses, so nothing is kept unless all of this is so:
    #
    # - it isn't production;
    # - on.json says so, for this machine and a time that isn't over. The server writes it when it starts, and each
    #   request that Studio answers makes it last 24 hours from then. A process without APP_ENV can't tell where it is,
    #   and a folder copied to a server would go on collecting mail there;
    # - the process is a web server or one of the `lynr` commands (keep_in), not a test run.
    #
    # Keeping never changes what the app does: every failure here is silent, and no lock is waited for longer than
    # half a second. (lyn-php: Lyn\Dev\ActivityStore)
    class ActivityStore
      SECONDS = 86_400
      LOCK_WAIT = 0.5
      MAILS = 50
      MAIL_BYTES = 8 * 1024 * 1024
      BODY_BYTES = 256 * 1024
      CHARACTERS = 1000
      ITEMS = 100
      DIED = "The task's process ended before it finished"

      text = ->(v) { v.is_a?(String) }
      text_or_nil = ->(v) { v.nil? || v.is_a?(String) }
      list = ->(v) { v.is_a?(Array) }
      # What a kept mail must have to be shown
      MAIL = {
        "sentAt" => ->(v) { v.is_a?(Integer) }, "from" => text_or_nil, "replyTo" => text_or_nil, "to" => list, "cc" => list, "bcc" => list,
        "recipients" => ->(v) { v.is_a?(Integer) }, "subject" => text, "transport" => text, "status" => text, "error" => text_or_nil,
        "text" => text_or_nil, "html" => text_or_nil, "cut" => ->(v) { [true, false].include?(v) }, "headers" => list, "attachments" => list
      }.freeze

      # A run that goes on: the file whose lock says so
      Run = Struct.new(:lock, :file, :task, :at)

      class << self
        # From now on this process keeps mails and runs in cache_dir, as long as keeping finds that it may
        def keep_in(cache_dir)
          @keep_in = cache_dir && new(cache_dir)
        end

        # The store of this process, or nil when it keeps nothing (which includes: any more)
        def keeping
          store = @keep_in
          return nil if store.nil? || Config.production? || test_run?
          on = store.on
          return nil unless on && on["machine"] == Socket.gethostname
          if on["until"] <= Time.now.to_i
            store.clear_mails # (nobody looks at them any more)
            return nil
          end
          store if PrivateDir.private?(store.dir)
        rescue StandardError
          nil
        end

        # For a request that a web server hands to the app: that process keeps, also the ones of a server with several.
        # Puma, Unicorn, WEBrick, Passenger and Thin say who they are (SERVER_SOFTWARE); the env of a test doesn't.
        def served(config, env)
          return if @keep_in || env["SERVER_SOFTWARE"].to_s.empty? || !config.studio_enabled?
          keep_in(config.cache_path).start
        end

        # The environment of tests, also when they start a server (system tests)
        def test_run?
          Config::STAGE_KEYS.any? { |key| %w[test testing].include?(ENV[key].to_s.strip.downcase) }
        end

        # Why a task failed, for Studio: its message without secrets, or that it has none
        def reason(error)
          shown = Mask.message(error.to_s)
          shown.strip.empty? ? "The task failed" : shown
        end

        # A key for each task that stays the same when another one is added or moved: its name, and which one of that name
        def task_keys(tasks)
          seen = Hash.new(0)
          tasks.map { |task| Digest::SHA1.hexdigest("#{task.name}\n#{seen[task.name] += 1}") }
        end
      end

      attr_reader :dir

      def initialize(cache_dir)
        @dir = File.join(cache_dir.to_s, "studio")
      end

      # What a server with Studio does when it starts
      def start
        renew
        prune_mails
        TaskRuns.sweep
        self
      rescue StandardError
        self
      end

      # {"machine", "until"}, or nil
      def on
        data = json("on.json")
        data if data && data["until"].is_a?(Integer)
      end

      # Says that Studio is in use here, for the next 24 hours
      def renew
        return if Config.production?
        ends = Time.now.to_i + SECONDS
        was = on
        return if was && was["machine"] == Socket.gethostname && (was["until"] - ends).abs < 60 # (a page makes several requests)
        write("on.json", { "machine" => Socket.gethostname, "until" => ends }) if PrivateDir.ensure(@dir)
      rescue StandardError
        nil
      end

      # --- Mails --------------------------------------------------------------------------------------------------------

      # Keeps a message (Lyn::Mail::Message) the mailer handed to its driver. status: sent, logged or failed. built: the
      # headers of the message as it was built, where the driver builds one
      def add_mail(message, transport:, status:, at:, error: nil, built: nil)
        return unless PrivateDir.ensure(@dir) && PrivateDir.ensure(File.join(@dir, "mail"))
        headers = (message.headers || {}).to_a
        reply_to = headers.reverse.find { |name, _| name.to_s.casecmp?("reply-to") }&.last
        shown = (headers + (built || [])).reject { |name, _| %w[from to cc bcc subject reply-to].include?(name.to_s.downcase) }
        text, text_cut = Text.start(message.text, BODY_BYTES)
        html, html_cut = Text.start(message.html, BODY_BYTES)
        to = Array(message.to)
        cc, bcc = %w[cc bcc].map { |kind| copies(headers, kind) } # (a message has them as headers only)
        some = ->(addresses) { addresses.first(ITEMS).map { |address| short(address) } }
        write("mail/#{stamp(at)}.json", {
                "sentAt" => at.to_i, "from" => message.from.to_s.empty? ? nil : short(message.from), "replyTo" => reply_to && short(reply_to),
                "to" => some.(to), "cc" => some.(cc), "bcc" => some.(bcc), "recipients" => to.length + cc.length + bcc.length,
                "subject" => short(message.subject), "transport" => short(transport), "status" => status,
                "error" => error && Mask.message(error), "text" => text.empty? ? nil : text, "html" => html.empty? ? nil : html,
                "cut" => text_cut || html_cut,
                "headers" => shown.first(ITEMS).map { |name, value| { "name" => short(name), "value" => short(value) } }, "attachments" => []
              })
        prune_mails
      rescue StandardError, NoMemoryError
        nil # (the mail is on its way all the same)
      end

      # { id => mail }, newest first, after those that are too old are gone
      def mails
        prune_mails.each_with_object({}) do |name, out|
          mail = json("mail/#{name}")
          # (another version's, or half a file: passed over)
          out[name.delete_suffix(".json")] = mail if mail && MAIL.all? { |key, right| mail.key?(key) && right.call(mail[key]) }
        end
      end

      def clear_mails
        (names("mail", ".json") + names("mail", ".tmp")).each { |name| delete("mail/#{name}") }
      end

      # The names of the mails' files that stay, newest first
      def prune_mails
        names("mail", ".tmp").each do |name|
          delete("mail/#{name}") if File.mtime(File.join(@dir, "mail", name)).to_i < Time.now.to_i - 60 # (of a process that died)
        rescue SystemCallError
          nil
        end
        oldest = stamp(Time.now - SECONDS, "")
        bytes = 0
        keep = []
        names("mail", ".json").reverse_each do |name|
          bytes += File.size?(File.join(@dir, "mail", name)).to_i
          keep.length < MAILS && bytes <= MAIL_BYTES && name >= oldest ? keep << name : delete("mail/#{name}")
        end
        keep
      end

      # --- Runs of scheduled tasks ---------------------------------------------------------------------------------------

      # Notes that a task starts. The answer goes to run_ended; it holds a lock that the system gives back when this
      # process dies, so a run that never ends isn't taken for one that goes on.
      def run_started(task)
        return nil unless PrivateDir.ensure(@dir) && PrivateDir.ensure(File.join(@dir, "runs"))
        at = stamp(Time.now)
        file = File.join(@dir, "runs", "#{at}-#{task}.run")
        lock = File.open(file, File::WRONLY | File::CREAT | File::EXCL, 0o600)
        lock.flock(File::LOCK_EX)
        lock.write("1") # (empty: not locked yet)
        lock.flush
        Run.new(lock, file, task, at)
      rescue StandardError
        nil
      end

      # Notes how a run ended. status: ran or failed; tasks: the keys of all tasks there are, others are forgotten
      def run_ended(run, status, duration_ms, error, tasks)
        return if run.nil?
        remember({ run.task => { "at" => run.at, "status" => status, "durationMs" => duration_ms.to_f.round(2),
                                 "error" => status == "ran" ? nil : self.class.reason(error) } }, tasks)
      rescue StandardError
        nil
      ensure
        if run
          File.delete(run.file) rescue nil
          run.lock.flock(File::LOCK_UN) rescue nil # (a process that the task left running may have the file open too)
          run.lock.close rescue nil
        end
      end

      # { key of a task => {running:, last: {startedAt, status, durationMs, error} or nil} }
      def runs
        going, dead, = marks
        out = newest(last_runs, dead).to_h do |task, run|
          [task, { running: false, last: { "startedAt" => run["at"][0, 16].to_i / 1_000_000, "status" => run["status"],
                                           "durationMs" => run["durationMs"], "error" => run["error"] } }]
        end
        going.each { |task| out[task] = { running: true, last: out.dig(task, :last) } }
        out
      end

      private

      # The addresses of a header with several: "Ann, B." <ann@example.com>, bob@example.com
      def copies(headers, kind)
        headers.select { |name, _| name.to_s.casecmp?(kind) }.flat_map { |_, value| Array(value) }
               .flat_map { |value| Text.start(value, BODY_BYTES)[0].scan(/(?:"(?:\\.|[^"\\])*+"|[^,"])++/m) }.map(&:strip).reject(&:empty?)
      end

      def short(text)
        Text.cut(Text.start(text, 4 * CHARACTERS)[0], CHARACTERS) # (4 bytes at most for each)
      end

      def remember(runs, tasks)
        File.open(File.join(@dir, "schedule.lock"), File::WRONLY | File::CREAT, 0o600) do |lock|
          begun = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          until lock.flock(File::LOCK_EX | File::LOCK_NB)
            # (enough on a busy computer; the task isn't held up for longer)
            return if Process.clock_gettime(Process::CLOCK_MONOTONIC) - begun >= LOCK_WAIT
            sleep 0.005
          end
          _, dead, files = marks
          write("schedule.json", newest(newest(last_runs, dead), runs).slice(*tasks))
          files.each { |name| delete("runs/#{name}") }
        end
      end

      # { key => {"at", "status", "durationMs", "error"} }; what can't be read isn't there
      def last_runs
        (json("schedule.json") || {}).select do |_, run|
          run.is_a?(Hash) && run["at"].is_a?(String) && run["at"].match?(/\A\d{16}-/) && %w[ran failed].include?(run["status"]) &&
            (run["durationMs"].nil? || run["durationMs"].is_a?(Numeric)) && (run["error"].nil? || run["error"].is_a?(String))
        end
      end

      # The runs that have a file: [the tasks whose process still holds it, { task => its last run } of those whose
      # process is gone, the names of the files of those]
      def marks
        going = []
        dead = {}
        files = []
        names("runs", ".run").each do |name|
          at, task = name.match(/\A(\d{16}-[0-9a-f]{8})-([0-9a-f]{40})\.run\z/)&.captures
          next unless at
          File.open(File.join(@dir, "runs", name), "r") do |f|
            if !f.flock(File::LOCK_SH | File::LOCK_NB)
              going << task
            elsif f.size.positive? && File.exist?(f.path) # (not one that is about to be locked, or that ended just now)
              dead[task] = { "at" => at, "status" => "failed", "durationMs" => nil, "error" => DIED }
              files << name
            end
          end
        rescue SystemCallError
          next
        end
        [going, dead, files]
      end

      # Of each task the run that started last
      def newest(runs, others)
        runs.merge(others) { |_, a, b| b["at"] > a["at"] ? b : a }
      end

      # A name that sorts by time: 16 digits of microseconds, and something that no other has
      def stamp(at, random = SecureRandom.hex(4))
        format("%016d-%s", (at.to_r * 1_000_000).to_i, random)
      end

      # The names of the store's files in a folder, oldest first. ("cache" can be a folder where the app has a studio/ too)
      def names(folder, ending)
        Dir.children(File.join(@dir, folder)).select { |name| name.end_with?(ending) && name.match?(/\A\d{16}-|\.tmp\z/) }.sort
      rescue SystemCallError
        []
      end

      def delete(name)
        File.delete(File.join(@dir, name))
      rescue SystemCallError
        nil
      end

      def json(name)
        data = JSON.parse(File.read(File.join(@dir, name), encoding: "UTF-8"))
        data if data.is_a?(Hash)
      rescue SystemCallError, JSON::ParserError, EncodingError
        nil
      end

      # Under another name first, so that nobody reads half of it; only this user can read it from its first byte
      def write(name, data)
        path = File.join(@dir, name)
        new = File.join(File.dirname(path), "#{SecureRandom.hex(6)}.tmp")
        File.open(new, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |f| f.write(JSON.generate(data)) }
        File.rename(new, path)
      rescue StandardError
        File.delete(new) rescue nil
        raise
      end
    end
  end
end
