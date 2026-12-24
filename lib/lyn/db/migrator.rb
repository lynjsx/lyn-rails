# frozen_string_literal: true

require "time"
require "monitor"

module Lyn
  module Db
    # Schema migrator tracked in `_lyn_migrations`: a list of [name, sql], or a folder of files in name order:
    # 20261218120000_create_posts.rb (Lyn::Db.migration { up { |schema, db| ... }; down { |schema, db| ... } }), or
    # .sql, whose part after a line "-- down" undoes it.
    class Migrator
      DOWN = /^--\s*down\s*$/i
      TABLE = "_lyn_migrations"
      # One run at a time in this process (Studio's button clicked twice); between processes, #applied? decides
      LOCK = Monitor.new

      def initialize(conn = Db.connection)
        @conn = conn
      end

      STAMP = "%Y_%m_%d_%H%M%S"

      class << self
        # An app may migrate in its bootstrap when it is served, not in a command: what the bootstrap would run waits
        # while the block runs. what: :folder (run_dir) or :all (run too)
        def hold(what)
          before = @held
          @held = what
          yield
        ensure
          @held = before
        end

        def held?(*what)
          what.include?(@held)
        end

        # What the name of a new file in `dir` begins with: the time, in UTC. Migrations run in the order of their names,
        # so it is always later than that of the newest one there: of two in one second, the later one gets the next.
        def new_stamp(dir, now = Time.now)
          stamp = now.getutc.strftime(STAMP)
          newest = Dir.glob("*.{rb,sql}", base: dir.to_s).filter_map { |f| f[/\A\d[\d_]*(?=_)/] }.max
          newest && newest >= stamp ? next_stamp(newest) : stamp
        end

        # The stamp of a second later
        def next_stamp(stamp)
          digits = stamp.delete("_")
          (Time.strptime("#{digits} UTC", "%Y%m%d%H%M%S %Z") + 1).utc.strftime(STAMP)
        rescue ArgumentError # (no time: 2026_99_99_000000)
          (digits.to_i + 1).to_s.rjust(14, "0").sub(/\A(\d{4})(\d\d)(\d\d)(\d{6})\z/, '\1_\2_\3_\4')
        end
      end

      # migrations: [[name, step], ...], a step being SQL or a callable given (schema, connection)
      def run(migrations, dir: nil)
        return [] if self.class.held?(:all)
        LOCK.synchronize do
          ensure_table!
          applied = applied_names
          batch = next_batch
          migrations.filter_map do |name, up|
            next if applied.include?(name.to_s)
            # The migration and its record together: one that fails partway leaves neither
            @conn.transaction do
              next if applied?(name) # by another process, while this one waited for the database
              naming(name, dir) { step(up) }
              @conn.execute("INSERT INTO #{TABLE} (name, applied_at, batch) VALUES (?, ?, ?);",
                            [name.to_s, Time.now.utc.iso8601, batch])
              name.to_s
            end
          end
        end
      end

      # The migrations of a folder, in file-name order: [[name, up, down]] (SQL text, or blocks for .rb files)
      def self.files(dir)
        Dir.glob("*.{sql,rb}", base: dir.to_s).sort.map { |f| File.join(dir.to_s, f) }.map do |f|
          name = File.basename(f, File.extname(f))
          if f.end_with?(".rb")
            m = load_ruby(f)
            [name, m.up, m.down]
          else
            up, down = File.read(f, encoding: "UTF-8").split(DOWN, 2)
            [name, up.to_s.strip, down.to_s.strip]
          end
        end
      end

      def self.load_ruby(file)
        Thread.current[:lyn_db_migration] = nil
        load File.expand_path(file)
        m = Thread.current[:lyn_db_migration]
        raise Error, "#{file} must be: Lyn::Db.migration { up { |schema, db| ... }; down { |schema, db| ... } }" unless m&.up
        m
      ensure
        Thread.current[:lyn_db_migration] = nil
      end
      private_class_method :load_ruby

      def run_dir(dir)
        return [] if self.class.held?(:all, :folder)
        run(self.class.files(dir).map { |name, up, _down| [name, up] }, dir: dir)
      end

      # Undoes the last batch (or `steps` batches) with the files' down parts; returns the names undone
      def rollback(dir, steps: 1)
        LOCK.synchronize { rollback_batches(dir, steps) }
      end

      # [[name, applied_at or nil, batch or nil]] for every file, then applied migrations without a file. Only reads:
      # a database without the table has applied none.
      def status(dir)
        rows = recorded.to_h { |r| [r["name"], r] }
        list = self.class.files(dir).map { |name, _up, _down| [name, rows[name]&.fetch("applied_at"), rows.delete(name)&.fetch("batch", 1)] }
        list + rows.values.map { |r| [r["name"], r["applied_at"], r["batch"] || 1] }
      end

      private

      def rollback_batches(dir, steps)
        ensure_table!
        downs = self.class.files(dir).to_h { |name, _up, down| [name, down] }
        batches = @conn.query("SELECT DISTINCT batch FROM _lyn_migrations ORDER BY batch DESC").map { |r| r["batch"].to_i }
        undone = []
        batches.first(steps.to_i).each do |b|
          @conn.query("SELECT name FROM _lyn_migrations WHERE batch = ? ORDER BY name DESC", [b]).each do |r|
            name = r["name"]
            down = downs[name]
            raise Error, "Migration #{name} has no down part (or its file is gone): can't roll it back" if down.nil? || down == ""
            @conn.transaction do
              naming(name, dir) { step(down) }
              @conn.execute("DELETE FROM _lyn_migrations WHERE name = ?", [name])
            end
            undone << name
          end
        end
        undone
      end

      def recorded
        @conn.table_exists?(TABLE) ? @conn.query("SELECT * FROM #{TABLE} ORDER BY name") : []
      end

      # (The sqlite3 command-line driver can't read inside a transaction: there the table's primary key refuses a
      # migration that was applied meanwhile, and nothing of it stays)
      def applied?(name)
        return false if @conn.driver == :sqlite_cli
        !@conn.query("SELECT name FROM #{TABLE} WHERE name = ?", [name.to_s]).empty?
      end

      def step(work)
        work.respond_to?(:call) ? work.call(Schema.new(@conn), @conn) : @conn.execute(work)
      end

      # An error in a migration says which file it is in: the database only knows the statement
      def naming(name, dir)
        yield
      rescue StandardError => e
        file = dir && %w[sql rb].map { |ext| File.join(dir.to_s, "#{name}.#{ext}") }.find { |f| File.file?(f) }
        reason = e.message.to_s
        reason = "#{e.class}: #{reason}" unless e.is_a?(Error) || e.instance_of?(RuntimeError)
        raise Error, "Migration #{file ? File.basename(file) : name} failed: #{reason}"
      end

      def ensure_table!
        # (VARCHAR: MySQL can't index a TEXT key)
        @conn.make_table(TABLE) do
          @conn.execute("CREATE TABLE IF NOT EXISTS #{TABLE} (name VARCHAR(255) PRIMARY KEY, applied_at TEXT NOT NULL, batch INTEGER NOT NULL DEFAULT 1);")
        end
        # Tables made before batches existed
        @conn.execute("ALTER TABLE _lyn_migrations ADD COLUMN batch INTEGER NOT NULL DEFAULT 1;") unless @conn.columns("_lyn_migrations").include?("batch")
      end

      def applied_names
        @conn.query("SELECT name FROM _lyn_migrations;").map { |r| r["name"] }
      end

      def next_batch
        @conn.query_one("SELECT MAX(batch) AS b FROM _lyn_migrations")&.fetch("b", nil).to_i + 1
      end
    end
  end
end
