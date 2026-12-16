# frozen_string_literal: true

require "json"
require "time"
require "open3"
require "fileutils"
require_relative "runtime/live_hub"

module Lyn
  # Zero-dependency SQLite3 database layer + pluggable ActiveRecord/PG/MySQL adapter,
  # fluent Query Builder, lightweight Model base class with automatic LiveHub notify,
  # and schema Migrator.
  #
  # Designed with lazy registration (`Db.register`) and opt-in WAL mode (`wal: true`)
  # so requests pay zero PRAGMA overhead unless a query actually runs.
  module Db
    class Error < StandardError; end

    class Connection
      attr_reader :driver, :path, :native

      def initialize(driver: :sqlite_cli, path: ":memory:", wal: false, native: nil)
        @driver = driver
        @path = path.to_s
        @wal = wal
        @native = native
        @wal_applied = false
        FileUtils.mkdir_p(File.dirname(@path)) if @driver == :sqlite_cli && @path != ":memory:" && !File.directory?(File.dirname(@path))
      end

      def execute(sql, params = [])
        if @native
          return exec_native(sql, params, rows: false)
        end
        if @tx_buffer
          @tx_buffer << interpolate(sql, params).sub(/;\s*\z/, "")
          return true
        end
        ensure_wal!
        run_sqlite_cli(interpolate(sql, params), json: false)
        true
      end

      def query(sql, params = [])
        if @native
          return exec_native(sql, params, rows: true)
        end
        if @tx_buffer
          raise Error, "Reads inside Db.transaction are not supported by the sqlite3 CLI driver: each query is its " \
                       "own process, so it could not see the transaction's writes. Read before or after the block."
        end
        ensure_wal!
        raw = run_sqlite_cli(interpolate(sql, params), json: true)
        return [] if raw.strip.empty?
        JSON.parse(raw)
      end

      def query_one(sql, params = [])
        query(sql, params).first
      end

      def in_transaction?
        !@tx_buffer.nil?
      end

      # Native connections use their own transaction. The sqlite3 CLI runs each statement as its own process, so
      # here the writes in the block are collected and run as one BEGIN IMMEDIATE ... COMMIT script that stops at
      # the first error (-bail): all of them happen or none do. If the block raises, nothing is written.
      def transaction(&block)
        if @native && @native.respond_to?(:transaction)
          return @native.transaction(&block)
        end
        return yield(self) if @tx_buffer # nested: part of the outer transaction
        @tx_buffer = []
        begin
          result = yield self
          stmts = @tx_buffer
          @tx_buffer = nil
          unless stmts.empty?
            ensure_wal!
            run_sqlite_cli("BEGIN IMMEDIATE;\n#{stmts.map { |st| "#{st};" }.join("\n")}\nCOMMIT;", json: false, bail: true)
          end
          result
        ensure
          @tx_buffer = nil
        end
      end

      def table(name)
        Query.new(self, name.to_s)
      end

      def table_exists?(name)
        t = name.to_s
        return !!@native.table_exists?(t) if @native && @native.respond_to?(:table_exists?)
        !query("SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?;", [t]).empty?
      rescue StandardError
        false
      end

      def columns(name)
        t = name.to_s
        return @native.columns(t).map(&:name) if @native && @native.respond_to?(:columns)
        query("PRAGMA table_info(#{quote_ident(t)});").map { |r| r["name"].to_s }
      rescue StandardError
        []
      end

      def quote_ident(name)
        clean = name.to_s.gsub(/[^A-Za-z0-9_]/, "")
        # The adapter's own quoting: MySQL reads "name" as a string, not a column
        return @native.quote_column_name(clean) if @native.respond_to?(:quote_column_name)
        %("#{clean}")
      end

      # A value as an SQL literal. On a native connection that can quote (every ActiveRecord adapter), the
      # adapter does it: doubling quotes is not enough on MySQL/MariaDB, where \' is an escape and
      # "\' OR 1=1 -- " would end the string early.
      def quote_val(val)
        if val.is_a?(Float) && !val.finite?
          raise Error, "Cannot bind #{val} as an SQL value"
        end
        if @native.respond_to?(:quote)
          return @native.quote(val.is_a?(Symbol) ? val.to_s : val)
        end
        case val
        when nil then "NULL"
        when true then "1"
        when false then "0"
        when Integer, Float then val.to_s
        else
          str = val.to_s
          # The sqlite3 CLI reads SQL as C strings: a NUL would cut the statement short
          raise Error, "Cannot bind a string containing a NUL byte" if str.include?("\0")
          "'#{str.gsub("'", "''")}'"
        end
      end

      private

      def ensure_wal!
        return unless @wal && !@wal_applied && @path != ":memory:"
        @wal_applied = true
        run_sqlite_cli("PRAGMA journal_mode = WAL;", json: false)
      end

      def interpolate(sql, params)
        return sql if params.nil? || params.empty?
        idx = 0
        sql.gsub("?") do
          raise Error, "Not enough bind parameters for SQL: #{sql}" if idx >= params.length
          v = quote_val(params[idx])
          idx += 1
          v
        end
      end

      def run_sqlite_cli(sql, json:, bail: false)
        args = ["sqlite3"]
        args << "-bail" if bail
        args << "-json" if json
        args << @path
        stdout, stderr, status = Open3.capture3(*args, stdin_data: "#{sql}\n")
        raise Error, "SQLite error: #{stderr.strip} (SQL: #{sql})" unless status.success?
        stdout
      end

      def exec_native(sql, params, rows:)
        if @native.respond_to?(:exec_query)
          # ActiveRecord connection adapter
          res = @native.exec_query(interpolate(sql, params))
          return rows ? res.to_a : true
        elsif @native.respond_to?(:execute)
          out = params.empty? ? @native.execute(sql) : @native.execute(sql, params)
          return rows ? Array(out) : true
        end
        raise Error, "Unsupported native DB adapter: #{@native.class}"
      end
    end

    class Query
      def initialize(conn, table)
        @conn = conn
        @table = table
        @cols = ["*"]
        @wheres = []
        @params = []
        @orders = []
        @limit_val = nil
        @offset_val = nil
      end

      def select(*cols)
        @cols = cols.flatten.map(&:to_s)
        self
      end

      OPERATORS = %w[= != <> < <= > >= LIKE IN].freeze

      def where(col, op_or_val, val = :__missing__)
        if val == :__missing__
          if op_or_val.nil?
            @wheres << "#{@conn.quote_ident(col)} IS NULL"
          else
            @wheres << "#{@conn.quote_ident(col)} = ?"
            @params << op_or_val
          end
        else
          allowed_op = op_or_val.to_s.strip.upcase
          # An operator outside the list is a mistake (or input reaching the query), not "="
          raise Error, "Unsupported where operator #{op_or_val.to_s[0, 20].inspect}" unless OPERATORS.include?(allowed_op)
          if val.nil? && %w[= != <>].include?(allowed_op)
            @wheres << "#{@conn.quote_ident(col)} #{allowed_op == '=' ? 'IS NULL' : 'IS NOT NULL'}"
          elsif allowed_op == "IN" && val.is_a?(Array)
            if val.empty?
              @wheres << "1 = 0"
            else
              placeholders = val.map { "?" }.join(", ")
              @wheres << "#{@conn.quote_ident(col)} IN (#{placeholders})"
              @params.concat(val)
            end
          else
            @wheres << "#{@conn.quote_ident(col)} #{allowed_op} ?"
            @params << val
          end
        end
        self
      end

      def order_by(col, dir = :asc)
        d = dir.to_s.upcase == "DESC" ? "DESC" : "ASC"
        @orders << "#{@conn.quote_ident(col)} #{d}"
        self
      end

      def limit(n)
        @limit_val = n.to_i
        self
      end

      def offset(n)
        @offset_val = n.to_i
        self
      end

      def get
        @conn.query(build_select_sql, @params)
      end

      def first
        limit(1).get.first
      end

      def count
        sql = +"SELECT COUNT(*) AS cnt FROM #{@conn.quote_ident(@table)}"
        sql << " WHERE #{@wheres.join(' AND ')}" unless @wheres.empty?
        row = @conn.query_one(sql, @params)
        row ? row["cnt"].to_i : 0
      end

      def exists?
        count > 0
      end

      def insert(attrs)
        cols = attrs.keys.map { |k| @conn.quote_ident(k) }.join(", ")
        vals = attrs.values
        qs = vals.map { "?" }.join(", ")
        sql = "INSERT INTO #{@conn.quote_ident(@table)} (#{cols}) VALUES (#{qs});"
        if @conn.driver == :sqlite_cli && !@conn.in_transaction?
          row = @conn.query_one("#{sql} SELECT last_insert_rowid() AS id;", vals)
          return row ? row["id"].to_i : nil
        end
        @conn.execute(sql, vals)
        true
      end

      def update(attrs)
        sets = attrs.keys.map { |k| "#{@conn.quote_ident(k)} = ?" }.join(", ")
        sql = +"UPDATE #{@conn.quote_ident(@table)} SET #{sets}"
        sql << " WHERE #{@wheres.join(' AND ')}" unless @wheres.empty?
        @conn.execute(sql, attrs.values + @params)
      end

      def delete
        sql = +"DELETE FROM #{@conn.quote_ident(@table)}"
        sql << " WHERE #{@wheres.join(' AND ')}" unless @wheres.empty?
        @conn.execute(sql, @params)
      end

      private

      def build_select_sql
        select_list = @cols.map { |c| c == "*" ? "*" : @conn.quote_ident(c) }.join(", ")
        sql = +"SELECT #{select_list} FROM #{@conn.quote_ident(@table)}"
        sql << " WHERE #{@wheres.join(' AND ')}" unless @wheres.empty?
        sql << " ORDER BY #{@orders.join(', ')}" unless @orders.empty?
        sql << " LIMIT #{@limit_val}" if @limit_val
        sql << " OFFSET #{@offset_val}" if @offset_val
        sql
      end
    end

    # Lightweight ActiveRecord-style Model with automatic LiveHub broadcasts on mutations.
    class Model
      class << self
        def table_name(name = nil)
          @table_name = name.to_s if name
          @table_name ||= "#{self.name.split('::').last.downcase}s"
        end

        def live_channel(channel = nil)
          @live_channel = channel.to_s if channel
          @live_channel
        end

        # Mass assignment (create / update_by_id) is closed until the model says which columns callers may set:
        #   fillable :title, :body      # only these
        #   guarded :role, :is_admin    # all but these
        #   guarded                     # (no names) every column
        # Names are compared as the SQL reads them and case-folded, so " role" or "ROLE" is still the guarded role.
        def fillable(*cols)
          @fillable = cols.flatten.map { |c| normalize_column(c) } unless cols.empty?
          @fillable
        end

        def guarded(*cols)
          @guarded = cols.flatten.map { |c| normalize_column(c) }
          @guarded
        end

        def mass_assignable(attrs)
          attrs.to_h.each_with_object({}) do |(k, v), out|
            name = normalize_column(k)
            if !@fillable.nil?
              allowed = @fillable.include?(name)
            elsif !@guarded.nil?
              allowed = !@guarded.include?(name)
            else
              raise Error, "#{self.name} blocks mass assignment of '#{k}': declare `fillable :col, ...` " \
                           "(or `guarded` to accept every column)"
            end
            out[k.to_s.gsub(/[^A-Za-z0-9_]/, "")] = v if allowed
          end
        end

        # As quote_ident reads a column name (only letters, digits and _), case-folded: " role", "ROLE" and
        # "ro-le" all name the column role
        def normalize_column(col)
          col.to_s.gsub(/[^A-Za-z0-9_]/, "").downcase
        end
        private :normalize_column

        def query
          Db.table(table_name)
        end

        def all
          query.get
        end

        def find(id)
          query.where("id", id).first
        end

        def where(col, op_or_val, val = :__missing__)
          query.where(col, op_or_val, val)
        end

        def create(attrs)
          attrs = mass_assignable(attrs)
          id = query.insert(attrs)
          broadcast(:create, id)
          id ? find(id) : attrs
        end

        def update_by_id(id, attrs)
          attrs = mass_assignable(attrs)
          query.where("id", id).update(attrs)
          broadcast(:update, id)
          find(id)
        end

        def destroy(id)
          query.where("id", id).delete
          broadcast(:delete, id)
          true
        end

        private

        def broadcast(action, id)
          return unless @live_channel
          Runtime::LiveHub.notify(@live_channel, { action: action.to_s, id: id })
        end
      end
    end

    # Forward-only SQL schema migrator tracked in `_lyn_migrations`.
    class Migrator
      def initialize(conn = Db.connection)
        @conn = conn
      end

      def run(migrations)
        @conn.execute("CREATE TABLE IF NOT EXISTS _lyn_migrations (name TEXT PRIMARY KEY, applied_at TEXT NOT NULL);")
        applied = @conn.query("SELECT name FROM _lyn_migrations;").map { |r| r["name"] }
        ran = []
        migrations.each do |name, sql|
          next if applied.include?(name.to_s)
          # The migration and its record together: one that fails partway leaves neither
          @conn.transaction do
            @conn.execute(sql)
            @conn.execute("INSERT INTO _lyn_migrations (name, applied_at) VALUES (?, ?);", [name.to_s, Time.now.utc.iso8601])
          end
          ran << name.to_s
        end
        ran
      end
    end

    class << self
      # Register a lazy connection factory (zero overhead on requests that don't query the DB)
      def register(name = :default, &factory)
        @factories ||= {}
        @connections ||= {}
        @factories[name.to_sym] = factory
        @connections.delete(name.to_sym)
      end

      def connect(path = ":memory:", name: :default, wal: false, native: nil)
        @connections ||= {}
        driver = native ? :native : :sqlite_cli
        @connections[name.to_sym] = Connection.new(driver: driver, path: path, wal: wal, native: native)
      end

      def connection(name = :default)
        @connections ||= {}
        key = name.to_sym
        return @connections[key] if @connections[key]
        if @factories && @factories[key]
          return @connections[key] = @factories[key].call
        end
        raise Error, "No Lyn::Db connection registered for :#{key}"
      end

      def connected?(name = :default)
        key = name.to_sym
        !!((@connections && @connections[key]) || (@factories && @factories[key]))
      end
      alias has_connection? connected?

      def table_exists?(table_name, connection: :default)
        return false unless connected?(connection)
        self.connection(connection).table_exists?(table_name)
      rescue StandardError
        false
      end

      def columns(table_name, connection: :default)
        return [] unless connected?(connection)
        self.connection(connection).columns(table_name)
      rescue StandardError
        []
      end

      def table(table_name, connection: :default)
        self.connection(connection).table(table_name)
      end

      def reset!
        @factories = {}
        @connections = {}
      end
    end
  end
end
