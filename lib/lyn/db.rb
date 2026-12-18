# frozen_string_literal: true

require "json"
require "time"
require "open3"
require "fileutils"
require_relative "runtime/live_hub"
require_relative "db/sqlite_ffi"

module Lyn
  # Zero-dependency SQLite3 database layer (in process through libsqlite3 + Fiddle, or the sqlite3 command-line
  # tool where Fiddle can't load) + pluggable ActiveRecord/PG/MySQL adapter,
  # fluent Query Builder, lightweight Model base class with automatic LiveHub notify,
  # and schema Migrator.
  #
  # Designed with lazy registration (`Db.register`) and opt-in WAL mode (`wal: true`)
  # so requests pay zero PRAGMA overhead unless a query actually runs.
  module Db
    class Error < StandardError; end

    class Connection
      attr_reader :driver, :path, :native

      # driver: :sqlite (in process, libsqlite3 through Fiddle), :sqlite_cli (the sqlite3 tool, a process per
      # statement) or :native (an ActiveRecord or other connection object). :sqlite falls back to :sqlite_cli when
      # Fiddle or libsqlite3 is missing.
      def initialize(driver: :sqlite, path: ":memory:", wal: false, native: nil)
        driver = :sqlite_cli if driver == :sqlite && !SqliteFfi.available?
        @driver = native ? :native : driver
        @path = path.to_s
        @wal = wal
        @native = native
        @wal_applied = false
        if %i[sqlite sqlite_cli].include?(@driver) && @path != ":memory:" && !File.directory?(File.dirname(@path))
          FileUtils.mkdir_p(File.dirname(@path))
        end
        @ffi = SqliteFfi::Database.new(@path, busy_timeout_ms: BUSY_TIMEOUT_MS) if @driver == :sqlite
      end

      # The id of the row the last INSERT made on this connection (in-process SQLite driver only)
      def last_insert_id
        @ffi ? ffi_db.last_insert_rowid : nil
      end

      # Holds the in-process connection for the block, so no other thread's statement runs in between
      def connection_lock(&block)
        @ffi ? ffi_db.lock.synchronize(&block) : yield
      end

      def execute(sql, params = [])
        if @native
          return exec_native(sql, params, rows: false)
        end
        if @ffi
          run_ffi(sql, params)
          return true
        end
        if tx.buffer
          tx.buffer << interpolate(sql, params).sub(/;\s*\z/, "")
          return true
        end
        ensure_wal!
        run_sqlite_cli(interpolate(sql, params), json: false, shown: sql)
        true
      end

      def query(sql, params = [])
        if @native
          return exec_native(sql, params, rows: true)
        end
        return run_ffi(sql, params) if @ffi
        if tx.buffer
          raise Error, "Reads inside Db.transaction are not supported by the sqlite3 CLI driver: each query is its " \
                       "own process, so it could not see the transaction's writes. Read before or after the block."
        end
        ensure_wal!
        raw = run_sqlite_cli(interpolate(sql, params), json: true, shown: sql)
        return [] if raw.strip.empty?
        JSON.parse(raw)
      end

      def query_one(sql, params = [])
        query(sql, params).first
      end

      # How many #transaction blocks are open on this connection: 0 outside one, 2 inside a nested one.
      def transaction_level
        tx.depth
      end

      # Whether a transaction is open: one begun by #transaction, or one begun on the native connection directly
      # (ActiveRecord::Base.transaction, SQLite3::Database#transaction). Lyn's own depth is checked first: a
      # driver's "in transaction" flag can miss a transaction it didn't begin itself (Lyn PHP's pdo_sqlite missed
      # its BEGIN IMMEDIATE), and the sqlite3 CLI driver has no open connection to ask.
      def in_transaction?
        transaction_level > 0 || native_transaction_open?
      end

      # Runs the block once the #transaction it is called in has committed, or now when none is open. A rollback
      # drops it: of the whole transaction, or of the nested #transaction it was registered in. Use it for what
      # must only happen if the data is really there: live notifications, emails, cache invalidation.
      #
      # In a transaction begun on the native connection directly, ActiveRecord 7.2+ runs the block after that
      # transaction's COMMIT (and drops it on rollback); other adapters can't be followed, so the block is held
      # until the transaction has ended, however it ended (#flush_deferred), and then runs.
      def after_commit(&callback)
        raise ArgumentError, "after_commit needs a block" unless callback
        flush_deferred
        level = transaction_level
        if level > 0
          (tx.callbacks[level] ||= []) << callback
        elsif native_transaction_open?
          defer_until_native_commit(callback)
        else
          callback.call
        end
        nil
      end

      # Runs the after_commit blocks that were held for a transaction begun on the native connection directly,
      # once no transaction is open. Lyn calls this on its next after_commit and after each #transaction; call it
      # yourself in a long-running process that writes in such transactions and then sits idle.
      def flush_deferred
        return if @deferred.nil? || @deferred.empty? || in_transaction?
        pending = @deferred
        @deferred = []
        run_callbacks(pending)
      end

      # Native connections use their own transaction (a savepoint, when nested, on adapters that take
      # `requires_new:`). The sqlite3 CLI runs each statement as its own process, so here the writes in the block
      # are collected and run as one BEGIN IMMEDIATE ... COMMIT script that stops at the first error (-bail): all
      # of them happen or none do. If the block raises, nothing is written; if a nested block raises (and the
      # outer one rescues it), only that block's writes are dropped, as with a savepoint.
      def transaction(&block)
        depth = transaction_level
        open_tx.depth = depth + 1
        committed = false
        begin
          result, committed = if @native && @native.respond_to?(:transaction)
                                native_transaction(depth > 0, &block)
                              elsif @ffi
                                ffi_transaction(depth, &block)
                              else
                                cli_transaction(&block)
                              end
        ensure
          tx.depth = depth
          callbacks = tx.callbacks.delete(depth + 1) || []
        end
        if !committed
          # Rolled back (ActiveRecord::Rollback, which the adapter swallows): what was to run after it won't
        elsif depth > 0
          # A nested transaction ended: its callbacks now wait for the transaction around it
          (tx.callbacks[depth] ||= []).concat(callbacks) unless callbacks.empty?
        elsif native_transaction_open?
          # Our outermost block joined a transaction begun on the native connection: there is no COMMIT yet
          callbacks.each { |cb| defer_until_native_commit(cb) }
        else
          run_callbacks(callbacks)
          flush_deferred
        end
        result
      ensure
        release_tx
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
          str = val.is_a?(String) ? val : val.to_s
          # The sqlite3 CLI prints values as C strings: a NUL would cut the value short when it is read back
          raise Error, "Cannot bind a string containing a NUL byte" if str.include?("\0")
          # A hex literal, never a quoted one: the sqlite3 CLI reads its input line by line, drops a \r before a
          # newline and treats some lines specially, so text spliced in between quotes is at its mercy. Hex digits
          # can't end the literal, start a dot-command or be rewritten. Binary (non-UTF-8) strings stay blobs.
          if str.encoding == Encoding::BINARY && !str.ascii_only?
            "X'#{str.unpack1('H*')}'"
          else
            "CAST(X'#{str.encode(Encoding::UTF_8).unpack1('H*')}' AS TEXT)"
          end
        end
      end

      private

      # One thread's open transaction on this connection: how deep it is nested, the writes the sqlite3 CLI driver
      # has collected (nil outside a transaction) and the after_commit blocks of each level.
      TxState = Struct.new(:depth, :buffer, :callbacks, :db)

      # Kept per thread. One Connection serves every request thread: were it kept on the connection, a write from
      # another request during this one's transaction would join it, and be lost if this one rolled back.
      def tx
        states = Thread.current[:lyn_db_tx]
        (states && states[self]) || NO_TX
      end

      NO_TX = TxState.new(0, nil, {}.freeze, nil).freeze

      def open_tx
        states = (Thread.current[:lyn_db_tx] ||= {}.compare_by_identity)
        states[self] ||= TxState.new(0, nil, {}, nil)
      end

      # Forgets the state once no transaction is open, so a thread doesn't keep dropped connections alive
      def release_tx
        states = Thread.current[:lyn_db_tx]
        state = states && states[self]
        states.delete(self) if state && state.depth.zero? && state.callbacks.empty?
      end

      # [result, committed]. ActiveRecord swallows ActiveRecord::Rollback and returns nil, so "committed" means the
      # block ran to its end; an exception from the block propagates as usual.
      def native_transaction(nested, &block)
        completed = false
        run = proc do |*args|
          value = block.call(*args)
          completed = true
          value
        end
        result = if nested && native_accepts?(:transaction, :requires_new)
                   @native.transaction(requires_new: true, &run)
                 else
                   @native.transaction(&run)
                 end
        [result, completed]
      end

      # BEGIN IMMEDIATE ... COMMIT, a SAVEPOINT when nested. The outermost block runs on a connection of its own,
      # taken from a small pool for the block's thread: another thread's statements go on the shared connection, so
      # they neither join this transaction nor are rolled back with it (a write waits for COMMIT, as SQLite writes
      # do; reads go on). An in-memory database can't be shared between connections: there the block holds the one
      # connection, and other threads wait for it.
      def ffi_transaction(depth)
        if depth.zero?
          db = checkout_ffi
          open_tx.db = db
        end
        db = tx.db
        db.lock.synchronize do
          sp = "lyn_sp_#{depth}"
          run_ffi(depth.zero? ? "BEGIN IMMEDIATE" : "SAVEPOINT #{sp}")
          begin
            result = yield self
          rescue Exception # rubocop:disable Lint/RescueException -- re-raised after the rollback
            if depth.zero?
              run_ffi("ROLLBACK") if db.in_transaction?
            else
              run_ffi("ROLLBACK TO #{sp}")
              run_ffi("RELEASE #{sp}")
            end
            raise
          end
          run_ffi(depth.zero? ? "COMMIT" : "RELEASE #{sp}")
          [result, true]
        end
      ensure
        if depth.zero? && tx.db
          checkin_ffi(tx.db)
          tx.db = nil unless tx.equal?(NO_TX)
        end
      end

      # The connection this thread's statements go to: its transaction's, or the shared one
      def ffi_db
        tx.db || @ffi
      end

      def checkout_ffi
        return @ffi if @path == ":memory:" || @path.empty? || @path.start_with?("file::memory:")
        @pool_lock ||= Mutex.new
        @pool_lock.synchronize { (@pool ||= []).pop } ||
          SqliteFfi::Database.new(@path, busy_timeout_ms: BUSY_TIMEOUT_MS).tap { |d| apply_wal(d) }
      end

      def checkin_ffi(db)
        return if db.equal?(@ffi)
        @pool_lock.synchronize do
          if @pool.length < 4
            @pool << db
          else
            db.close
          end
        end
      end

      # shown: as for run_sqlite_cli, the SQL with ? for the values
      def run_ffi(sql, params = [], shown: sql)
        ensure_wal!
        ffi_db.run(sql, params)
      rescue Error => e
        raise Error, "SQLite error: #{e.message.lines.first.to_s.strip} (SQL: #{shown})"
      end

      def apply_wal(db)
        db.run("PRAGMA journal_mode = WAL;") if @wal && @path != ":memory:"
      end

      def cli_transaction
        if tx.buffer
          # Nested: part of the outer script. If it raises, its own writes go, like a rolled-back savepoint
          mark = tx.buffer.length
          begin
            return [yield(self), true]
          rescue Exception # rubocop:disable Lint/RescueException -- re-raised: any exit by exception drops the writes
            tx.buffer.slice!(mark..)
            raise
          end
        end
        tx.buffer = []
        begin
          result = yield self
          stmts = tx.buffer
          tx.buffer = nil
          unless stmts.empty?
            ensure_wal!
            run_sqlite_cli("BEGIN IMMEDIATE;\n#{stmts.map { |st| "#{st};" }.join("\n")}\nCOMMIT;", json: false, bail: true,
                           shown: "a transaction of #{stmts.length} statement(s)")
          end
          [result, true]
        ensure
          tx.buffer = nil
        end
      end

      def native_accepts?(meth, keyword)
        @native.method(meth).parameters.any? { |type, name| (type == :key || type == :keyreq) && name == keyword || type == :keyrest }
      rescue NameError
        false
      end

      # A transaction the application opened on the native connection itself. For ActiveRecord, only a joinable
      # one counts: the transaction transactional tests wrap each test in isn't, and never commits.
      def native_transaction_open?
        return false unless @native
        if @native.respond_to?(:transaction_open?)
          return false unless @native.transaction_open?
          tx = @native.respond_to?(:current_transaction) ? @native.current_transaction : nil
          !tx.respond_to?(:joinable?) || tx.joinable?
        elsif @native.respond_to?(:transaction_active?)
          !!@native.transaction_active? # sqlite3 gem
        else
          false
        end
      rescue StandardError
        false
      end

      def defer_until_native_commit(callback)
        tx = @native.respond_to?(:current_transaction) ? @native.current_transaction : nil
        user_tx = tx.respond_to?(:user_transaction) ? tx.user_transaction : nil
        if user_tx.respond_to?(:after_commit)
          user_tx.after_commit(&callback) # ActiveRecord 7.2+: after the real COMMIT, dropped on rollback
        else
          (@deferred ||= []) << callback
        end
      end

      # In order; if one raises the others still run, and the first error is raised (the data is committed).
      def run_callbacks(callbacks)
        first = nil
        callbacks.each do |cb|
          cb.call
        rescue StandardError => e
          first ||= e
        end
        raise first if first
      end

      def ensure_wal!
        return unless @wal && !@wal_applied && @path != ":memory:"
        @wal_applied = true
        if @ffi
          apply_wal(@ffi)
        else
          run_sqlite_cli("PRAGMA journal_mode = WAL;", json: false)
        end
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

      # Milliseconds a write waits for another process's write to finish, rather than fail with "database is locked"
      BUSY_TIMEOUT_MS = 5000

      # shown: the SQL as the error message may show it, with ? for the values. An error ends up in logs, a failed
      # job's record or an error tracker, where a password hash or a token from the statement has no place.
      def self.cli_safe_mode?
        return @cli_safe_mode if defined?(@cli_safe_mode)
        @cli_safe_mode = begin
          _out, _err, status = Open3.capture3("sqlite3", "-safe", ":memory:", stdin_data: "SELECT 1;\n")
          status.success?
        rescue SystemCallError
          false
        end
      end

      def run_sqlite_cli(sql, json:, bail: false, shown: sql)
        args = ["sqlite3", "-cmd", ".timeout #{BUSY_TIMEOUT_MS}"]
        # -safe (sqlite3 3.37+) turns off .shell, .system, .load and the other dot-commands that reach outside
        args << "-safe" if Connection.cli_safe_mode?
        args << "-bail" if bail
        args << "-json" if json
        # A file name that starts with "-" would be read as an option
        args << (@path.start_with?("-") ? "./#{@path}" : @path)
        begin
          stdout, stderr, status = Open3.capture3(*args, stdin_data: "#{sql}\n")
        rescue SystemCallError => e
          # Missing from PATH, or not executable: say which program, and what to do, not only "ENOENT"
          raise Error, "Could not start the sqlite3 command-line tool (#{e.message}): install sqlite3, or connect " \
                       "a native adapter (Lyn::Db.connect(native: ActiveRecord::Base.connection))"
        end
        # Only the first line of sqlite3's message: the ones after it quote the statement, values and all
        raise Error, "SQLite error: #{stderr.strip.lines.first.to_s.strip} (SQL: #{shown})" unless status.success?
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

      # Leaves these columns out of the rows get/first return (Model.query sets the model's hidden columns)
      def hide(*cols)
        @hidden = cols.flatten.map { |c| c.to_s.downcase }
        self
      end

      def get
        rows = @conn.query(build_select_sql, @params)
        return rows if @hidden.nil? || @hidden.empty?
        rows.map { |row| row.reject { |k, _| @hidden.include?(k.to_s.downcase) } }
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
        if @conn.driver == :sqlite
          @conn.connection_lock do
            @conn.execute(sql, vals)
            return @conn.last_insert_id
          end
        end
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

        # Columns left out of every row the model returns (all, find, where(...).get, create, update_by_id).
        # Password columns are always left out: password, password_hash and Lyn::Auth.password_column.
        #   hidden :api_token, :two_factor_secret
        # To read one (to check a password), go around the model: Lyn::Db.table("users").where("email", e).first
        def hidden(*cols)
          @hidden = cols.flatten.map { |c| normalize_column(c) } unless cols.empty?
          (Array(@hidden) + ["password", "password_hash", (defined?(Lyn::Auth) ? Lyn::Auth.password_column.downcase : nil)]).compact.uniq
        end

        # Drops the hidden columns from a row (a hash): for rows read another way
        def to_public(row)
          return row unless row.is_a?(Hash)
          hide = hidden
          row.reject { |k, _| hide.include?(k.to_s.downcase) }
        end

        def query
          Db.table(table_name).hide(hidden)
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

        # The created row, or the attributes given when the new id isn't known: on a native connection, and inside
        # a sqlite3 CLI Db.transaction (its writes run at COMMIT, so the row can't be read back yet)
        def create(attrs)
          attrs = mass_assignable(attrs)
          id = query.insert(attrs)
          id = nil unless id.is_a?(Integer)
          broadcast(:create, id)
          id ? find(id) : to_public(attrs)
        end

        # The updated row; nil inside a sqlite3 CLI Db.transaction, where it can't be read back before COMMIT
        def update_by_id(id, attrs)
          attrs = mass_assignable(attrs)
          query.where("id", id).update(attrs)
          broadcast(:update, id)
          conn = Db.connection
          conn.driver == :sqlite_cli && conn.in_transaction? ? nil : find(id)
        end

        def destroy(id)
          query.where("id", id).delete
          broadcast(:delete, id)
          true
        end

        private

        # Sent once the write's transaction has committed, and not at all if it rolls back (Connection#after_commit)
        def broadcast(action, id)
          return unless @live_channel
          channel = @live_channel
          payload = { action: action.to_s, id: id }
          Db.connection.after_commit { Runtime::LiveHub.notify(channel, payload) }
        end
      end
    end

    # SQL schema migrator tracked in `_lyn_migrations`: a list of [name, sql], or a folder of files
    # (db/migrations/20261218120000_create_posts.sql) whose part after a line "-- down" undoes it.
    class Migrator
      DOWN = /^--\s*down\s*$/i

      def initialize(conn = Db.connection)
        @conn = conn
      end

      def run(migrations)
        ensure_table!
        applied = applied_names
        batch = next_batch
        ran = []
        migrations.each do |name, sql|
          next if applied.include?(name.to_s)
          # The migration and its record together: one that fails partway leaves neither
          @conn.transaction do
            @conn.execute(sql)
            @conn.execute("INSERT INTO _lyn_migrations (name, applied_at, batch) VALUES (?, ?, ?);",
                          [name.to_s, Time.now.utc.iso8601, batch])
          end
          ran << name.to_s
        end
        ran
      end

      # The migrations of a folder, in file-name order: [[name, up_sql, down_sql]]
      def self.files(dir)
        Dir.glob(File.join(dir.to_s, "*.sql")).sort.map do |f|
          up, down = File.read(f, encoding: "UTF-8").split(DOWN, 2)
          [File.basename(f, ".sql"), up.to_s.strip, down.to_s.strip]
        end
      end

      def run_dir(dir)
        run(self.class.files(dir).map { |name, up, _down| [name, up] })
      end

      # Undoes the last batch (or `steps` batches) with the files' "-- down" parts; returns the names undone
      def rollback(dir, steps: 1)
        ensure_table!
        downs = self.class.files(dir).to_h { |name, _up, down| [name, down] }
        batches = @conn.query("SELECT DISTINCT batch FROM _lyn_migrations ORDER BY batch DESC").map { |r| r["batch"].to_i }
        undone = []
        batches.first(steps.to_i).each do |b|
          @conn.query("SELECT name FROM _lyn_migrations WHERE batch = ? ORDER BY name DESC", [b]).each do |r|
            name = r["name"]
            down = downs[name]
            raise Error, "Migration #{name} has no \"-- down\" part (or its file is gone): can't roll it back" if down.to_s.empty?
            @conn.transaction do
              @conn.execute(down)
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

      def ensure_table!
        @conn.execute("CREATE TABLE IF NOT EXISTS _lyn_migrations (name TEXT PRIMARY KEY, applied_at TEXT NOT NULL, batch INTEGER NOT NULL DEFAULT 1);")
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

    class << self
      # Register a lazy connection factory (zero overhead on requests that don't query the DB)
      def register(name = :default, &factory)
        @factories ||= {}
        @connections ||= {}
        @factories[name.to_sym] = factory
        @connections.delete(name.to_sym)
      end

      # driver: :sqlite (default: in process, falling back to :sqlite_cli when Fiddle/libsqlite3 is missing) or
      # :sqlite_cli. A native connection object (ActiveRecord::Base.connection) makes it :native.
      def connect(path = ":memory:", name: :default, wal: false, native: nil, driver: :sqlite)
        @connections ||= {}
        driver = :native if native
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
