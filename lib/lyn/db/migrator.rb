# frozen_string_literal: true

require "time"

module Lyn
  module Db
    # Schema migrator tracked in `_lyn_migrations`: a list of [name, sql], or a folder of files in name order:
    # 20261218120000_create_posts.rb (Lyn::Db.migration { up { |schema, db| ... }; down { |schema, db| ... } }), or
    # .sql, whose part after a line "-- down" undoes it.
    class Migrator
      DOWN = /^--\s*down\s*$/i

      def initialize(conn = Db.connection)
        @conn = conn
      end

      # migrations: [[name, step], ...], a step being SQL or a callable given (schema, connection)
      def run(migrations)
        ensure_table!
        applied = applied_names
        batch = next_batch
        ran = []
        migrations.each do |name, up|
          next if applied.include?(name.to_s)
          # The migration and its record together: one that fails partway leaves neither
          @conn.transaction do
            step(up)
            @conn.execute("INSERT INTO _lyn_migrations (name, applied_at, batch) VALUES (?, ?, ?);",
                          [name.to_s, Time.now.utc.iso8601, batch])
          end
          ran << name.to_s
        end
        ran
      end

      # The migrations of a folder, in file-name order: [[name, up, down]] (SQL text, or blocks for .rb files)
      def self.files(dir)
        Dir.glob(File.join(dir.to_s, "*.{sql,rb}")).sort_by { |f| File.basename(f) }.map do |f|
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
        run(self.class.files(dir).map { |name, up, _down| [name, up] })
      end

      # Undoes the last batch (or `steps` batches) with the files' down parts; returns the names undone
      def rollback(dir, steps: 1)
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
              step(down)
              @conn.execute("DELETE FROM _lyn_migrations WHERE name = ?", [name])
            end
            undone << name
          end
        end
        undone
      end

      # [[name, applied_at or nil, batch or nil]] for every file, then applied migrations without a file
      def status(dir)
        ensure_table!
        rows = @conn.query("SELECT name, applied_at, batch FROM _lyn_migrations").to_h { |r| [r["name"], r] }
        list = self.class.files(dir).map { |name, _up, _down| [name, rows[name]&.fetch("applied_at"), rows.delete(name)&.fetch("batch")] }
        list + rows.values.map { |r| [r["name"], r["applied_at"], r["batch"]] }
      end

      private

      def step(work)
        work.respond_to?(:call) ? work.call(Schema.new(@conn), @conn) : @conn.execute(work)
      end

      def ensure_table!
        # (VARCHAR: MySQL can't index a TEXT key)
        @conn.execute("CREATE TABLE IF NOT EXISTS _lyn_migrations (name VARCHAR(255) PRIMARY KEY, applied_at TEXT NOT NULL, batch INTEGER NOT NULL DEFAULT 1);")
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
