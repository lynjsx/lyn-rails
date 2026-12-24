# frozen_string_literal: true

require "json"
require "time"
require "open3"
require "fileutils"
require_relative "runtime/live_hub"
require_relative "db/sqlite_ffi"
require_relative "db/query"
require_relative "db/model"
require_relative "db/schema"
require_relative "db/migrator"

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

    # Of a machine that has neither the library nor the tool
    SQLITE_HINT = "sudo apt install sqlite3 (Ubuntu, Debian) or brew install sqlite (macOS)"

    class Connection
      attr_reader :driver, :path, :native

      # driver: :sqlite (in process, libsqlite3 through Fiddle), :sqlite_cli (the sqlite3 tool, a process per
      # statement) or :native (an ActiveRecord or other connection object). :sqlite falls back to :sqlite_cli when
      # Fiddle or libsqlite3 is missing.
      #
      # foreign_keys: SQLite checks REFERENCES (and runs ON DELETE CASCADE) only on a connection that asks for it.
      def initialize(driver: :sqlite, path: ":memory:", wal: false, native: nil, foreign_keys: false)
        driver = :sqlite_cli if driver == :sqlite && !SqliteFfi.available?
        @driver = native ? :native : driver
        @path = path.to_s
        @wal = wal
        @native = native
        @wal_applied = false
        @foreign_keys = foreign_keys
        if %i[sqlite sqlite_cli].include?(@driver) && @path != ":memory:" && !File.directory?(File.dirname(@path))
          FileUtils.mkdir_p(File.dirname(@path))
        end
        # (absolute: the app may change its folder)
        @file = File.absolute_path(@path) unless @native || in_memory?
        return unless @driver == :sqlite
        @ffi = open_ffi
        @file_id = @ffi.file_id
      end

      # :sqlite, :mysql (MariaDB too) or :postgres: whose SQL the query and schema builders write
      def dialect
        @dialect ||= begin
          name = if @native.respond_to?(:adapter_name) then @native.adapter_name
                 elsif @native.respond_to?(:dialect) then @native.dialect
                 else @native.class.name
                 end
          case name.to_s
          when /mysql|maria|trilogy/i then :mysql
          when /postg|\Apg\b/i then :postgres
          else :sqlite
          end
        end
      end

      # Whether the database is this process's memory (SQLite's :memory:), which no other process sees
      def in_memory?
        @native.nil? && (@path == ":memory:" || @path.empty? || @path.start_with?("file::memory:"))
      end

      # Runs an INSERT and returns the new row's id, or true when there is no telling (the table has no id of its
      # own, the native connection can't say, or the write waits for a sqlite3 CLI transaction's COMMIT). false when SQLite
      # says that no row was inserted (INSERT OR IGNORE, a trigger that leaves it out)
      def insert(sql, params = [])
        if @ffi
          return connection_lock do
            follow_file! # (before the count: a file opened again begins at 0)
            before = ffi_db.total_changes
            execute(sql, params)
            ffi_db.total_changes == before ? false : last_insert_id
          end
        end
        if @driver == :sqlite_cli && !in_transaction?
          row = query_one("#{sql}; SELECT last_insert_rowid() AS id, total_changes() AS n;", params)
          return true unless row
          return row["n"].to_i.zero? ? false : row["id"].to_i
        end
        id = if @native.respond_to?(:exec_query) && @native.respond_to?(:insert)
               @native.insert(interpolate(sql, params)) # ActiveRecord: the adapter reads the id back
             else
               execute(sql, params)
               @native.last_insert_row_id if @native.respond_to?(:last_insert_row_id) # sqlite3 gem
             end
        return true if id.nil? || id == 0 || id == ""
        id.to_s.match?(/\A\d+\z/) ? id.to_i : id
      end

      # Runs an UPDATE or DELETE and returns how many rows it changed, or nil when the connection can't say (the write
      # waits for a sqlite3 CLI transaction's COMMIT, or the native connection has no exec_update and no changes)
      def change(sql, params = [])
        if @ffi
          return connection_lock do
            execute(sql, params)
            ffi_db.run("SELECT changes() AS n").first["n"]
          end
        end
        if @driver == :sqlite_cli && !in_transaction?
          return query_one("#{sql}; SELECT changes() AS n;", params).to_h["n"]
        end
        return @native.exec_update(interpolate(sql, params)) if @native.respond_to?(:exec_update)
        execute(sql, params)
        @native.changes if @native.respond_to?(:changes) # (sqlite3 gem)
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
        if @native || @ffi
          @native ? exec_native(sql, params, rows: false) : run_ffi(sql, params)
          follow_statement(sql) if BEGINS_OR_ENDS.match?(sql)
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

      # Lyn Studio's SQL runner: runs one statement Studio::SqlGuard took for a read so that the database refuses any
      # write (SQLite's query_only; a read-only transaction that is rolled back on MySQL and PostgreSQL).
      # [the first `keep` rows, how many there are]. SQLite in this process and PostgreSQL stop after `seconds`.
      def read_only_query(sql, keep: 200, seconds: 30)
        if @ffi
          return with_runner_connection(sql) do |db|
            db.run("PRAGMA query_only = ON")
            begin
              db.within(seconds) { db.run(sql, [], keep: keep) }
            ensure
              db.run("PRAGMA query_only = OFF")
            end
          end
        end
        rows = read_only_rows(sql, seconds)
        [rows.first(keep), rows.length]
      end

      def read_only_rows(sql, seconds)
        if @driver == :sqlite_cli
          raw = run_sqlite_cli("PRAGMA query_only = ON;\n#{sql}", json: true)
          return raw.strip.empty? ? [] : JSON.parse(raw)
        end
        rollback = defined?(::ActiveRecord::Rollback) ? ::ActiveRecord::Rollback : nil
        case dialect
        when :sqlite
          execute("PRAGMA query_only = ON")
          begin
            query(sql)
          ensure
            execute("PRAGMA query_only = OFF")
          end
        else
          raise Error, "Read-only queries need an ActiveRecord connection on #{dialect}" unless rollback && @native.respond_to?(:transaction)
          rows = nil
          execute("SET TRANSACTION READ ONLY") if dialect == :mysql # (the next transaction)
          @native.transaction(requires_new: true) do
            if dialect == :postgres
              execute("SET TRANSACTION READ ONLY")
              execute("SET LOCAL statement_timeout = #{(seconds * 1000).to_i}")
            end
            rows = query(sql)
            raise rollback
          end
          rows
        end
      end
      private :read_only_rows

      # Lyn Studio's SQL runner with "Allow write queries": runs sql as it is. The rows it changed, or nil when the
      # connection can't say. A transaction it leaves open is rolled back, and is an error.
      def write_statement(sql, seconds: 120)
        if @ffi
          return with_runner_connection(sql) do |db|
            open_before = db.in_transaction?
            before = db.run("SELECT total_changes() AS n").first["n"]
            begin
              db.within(seconds) { db.run(sql) }
              raise Error, "it began a transaction and didn't end it, so nothing was changed. Send COMMIT along" if db.in_transaction? && !open_before
            ensure
              db.run("ROLLBACK") if db.in_transaction? && !open_before
            end
            db.run("SELECT total_changes() AS n").first["n"] - before
          end
        end
        if @driver == :sqlite_cli
          raw = run_sqlite_cli("#{sql.sub(/;\s*\z/, '')};\nSELECT changes() AS n;", json: true)
          return raw[/\[\{"n":(\d+)\}\]\s*\z/, 1]&.to_i
        end
        return postgres_write(sql, seconds) if dialect == :postgres
        native_write(sql)
      end

      def native_write(sql)
        return @native.exec_update(sql) if @native.respond_to?(:exec_update)
        execute(sql)
        nil
      end
      private :native_write

      # On the app's own connection, so its time limit is put back, and no transaction stays open that the app's next
      # writes would be part of
      def postgres_write(sql, seconds)
        within = postgres_transaction?
        limit = query_one("SHOW statement_timeout").fetch("statement_timeout")
        execute("SET statement_timeout = #{(seconds * 1000).to_i}")
        begin
          affected = native_write(sql)
          raise Error, "it began a transaction and didn't end it, so nothing was changed. Send COMMIT along" if !within && postgres_transaction?
          affected
        ensure
          execute("ROLLBACK") if !within && postgres_transaction?
          execute("SET statement_timeout = #{quote_val(limit)}") unless within && postgres_transaction_failed?
        end
      end
      private :postgres_write

      # (within a transaction now() is when that began)
      def postgres_transaction?
        query_one("SELECT now() <> statement_timestamp() AS open")["open"].to_s.start_with?("t")
      rescue StandardError
        true # (one that failed refuses to answer)
      end
      private :postgres_transaction?

      def postgres_transaction_failed?
        query("SELECT 1") && false
      rescue StandardError
        true
      end
      private :postgres_transaction_failed?

      # How many #transaction blocks are open on this connection: 0 outside one, 2 inside a nested one.
      def transaction_level
        tx.depth
      end

      # Whether a transaction is open: one begun by #transaction, one begun on the native connection directly
      # (ActiveRecord::Base.transaction, SQLite3::Database#transaction), or one begun with execute("BEGIN"). Lyn's own depth is checked first: a
      # driver's "in transaction" flag can miss a transaction it didn't begin itself (Lyn PHP's pdo_sqlite missed
      # its BEGIN IMMEDIATE), and the sqlite3 CLI driver has no open connection to ask.
      def in_transaction?
        transaction_level > 0 || native_transaction_open? || statement_transaction_open?
      end

      # Runs the block once the #transaction it is called in has committed, or now when none is open. A rollback
      # drops it: of the whole transaction, or of the nested #transaction it was registered in. Use it for what
      # must only happen if the data is really there: live notifications, emails, cache invalidation.
      #
      # In a transaction begun on the native connection directly, ActiveRecord 7.2+ runs the block after that
      # transaction's COMMIT (and drops it on rollback); other adapters can't be followed, so the block is held
      # until the transaction has ended, however it ended (#flush_deferred), and then runs. After execute("BEGIN") the
      # block waits for execute("COMMIT"), and execute("ROLLBACK") drops it.
      def after_commit(&callback)
        raise ArgumentError, "after_commit needs a block" unless callback
        flush_deferred
        register_callback(callback)
        nil
      end

      # As #after_commit, for a live event that is stored on this connection (LiveHub::Held)
      def hold_event(held)
        flush_deferred
        register_callback(held)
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
          # Rolled back (by an error, or by ActiveRecord::Rollback, which the adapter swallows): what was to run after
          # it won't, only the live events of writes made elsewhere are still sent
          pass_on(callbacks.select { |cb| kept?(cb) }, depth) unless committed
        end
        pass_on(callbacks, depth) if committed
        flush_deferred if depth.zero?
        result
      ensure
        release_tx
      end

      def table(name)
        Query.new(self, name.to_s)
      end

      def table_exists?(name)
        table_there?(name)
      rescue StandardError
        false
      end

      # As table_exists?, but a database that can't answer is an error, not "no"
      def table_there?(name)
        t = name.to_s
        return !!@native.table_exists?(t) if @native.respond_to?(:table_exists?)
        !query("SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?;", [t]).empty?
      end

      # Makes one of Lyn's own tables when it isn't there: the block runs its CREATE statements. It looks first, since
      # PostgreSQL refuses CREATE TABLE IF NOT EXISTS to a user without the right to create, also when the table is
      # there, and lets CREATE INDEX IF NOT EXISTS wait for every open transaction that wrote to the table.
      def make_table(name)
        return if table_there?(name)
        yield
      rescue StandardError
        raise unless table_exists?(name) # another process was quicker
      end

      # The tables' names, in order
      def tables
        return @native.tables.map(&:to_s).sort if @native.respond_to?(:tables)
        query("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' ORDER BY name;").map { |r| r["name"] }
      end

      def columns(name)
        t = name.to_s
        return @native.columns(t).map(&:name) if @native && @native.respond_to?(:columns)
        query("PRAGMA table_info(#{quote_name(t)});").map { |r| r["name"].to_s }
      rescue StandardError
        []
      end

      # The columns as the database describes them: {name, type, nullable, default, pk}. An error is raised, not hidden: a
      # table that can't be read isn't one without columns
      def column_details(name)
        t = name.to_s
        if @native && @native.respond_to?(:columns)
          keys = @native.respond_to?(:primary_keys) ? Array(@native.primary_keys(t)).map(&:to_s) : []
          return @native.columns(t).map do |c|
            { "name" => c.name.to_s, "type" => (c.respond_to?(:sql_type) ? c.sql_type : c.type).to_s, "nullable" => c.null != false,
              "default" => c.default&.to_s, "pk" => keys.include?(c.name.to_s) }
          end
        end
        query("PRAGMA table_info(#{quote_name(t)});").map do |r|
          { "name" => r["name"].to_s, "type" => r["type"].to_s, "nullable" => r["notnull"].to_i.zero?, "default" => r["dflt_value"]&.to_s,
            "pk" => r["pk"].to_i.positive? }
        end
      end

      # A table's or column's name exactly as the database has it (order-items, a name with quotes or spaces), quoted.
      # quote_ident is for names that come from code or a request: it drops everything but letters, digits and _.
      def quote_name(name)
        text = name.to_s
        raise Error, "A name can't hold a NUL byte" if text.include?("\0")
        return @native.quote_column_name(text) if @native.respond_to?(:quote_column_name)
        %("#{text.gsub('"', '""')}")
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
          raise Error, "The transaction around this one was undone already" if depth.positive? && !db.in_transaction?
          sp = "lyn_sp_#{depth}"
          run_ffi(depth.zero? ? "BEGIN IMMEDIATE" : "SAVEPOINT #{sp}")
          begin
            result = yield self
          rescue Exception # rubocop:disable Lint/RescueException -- re-raised after the rollback
            undo_ffi(db, depth.zero? ? nil : sp)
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

      # A rollback that fails too (the disk is full, SQLite undid the transaction by itself) never hides the error that
      # led to it
      def undo_ffi(db, savepoint)
        return unless db.in_transaction?
        return run_ffi("ROLLBACK") unless savepoint
        run_ffi("ROLLBACK TO #{savepoint}")
        run_ffi("RELEASE #{savepoint}")
      rescue Error => e
        warn "[Lyn::Db] The rollback failed: #{e.message}"
      end

      # The connection this thread's statements go to: its transaction's, or the shared one
      def ffi_db
        tx.db || @ffi
      end

      def checkout_ffi
        return @ffi if in_memory?
        follow_file!
        @pool_lock ||= Mutex.new
        @pool_lock.synchronize { (@pool ||= []).pop } ||
          open_ffi.tap { |d| apply_wal(d) }
      end

      # A database file that somebody replaced (a backup put in its place) is opened again. This connection would go on
      # with the old one, which has no name any more: what it writes is lost when the app is restarted. Looked at once a
      # second, and never within a transaction; true when it was looked at now.
      def follow_file!
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return if @file.nil? || tx.db || now < @look_at.to_f
        @look_at = now + 1
        there = file_id(@file)
        return true if there.nil? || there == @file_id
        @ffi.lock.synchronize do
          next if file_id(@file) == @file_id || @ffi.in_transaction? # (another thread was here first)
          @pool_lock&.synchronize { @pool&.each(&:close)&.clear }
          @ffi.close # (the next statement opens it)
          # What the old file's writes have left. SQLite finds it by its name and would apply it to the new file. One that
          # isn't the old file's belongs to a process that has opened the new one already
          if @wal_id && file_id("#{@file}-wal") == @wal_id
            %w[-wal -shm].each { |ending| File.delete("#{@file}#{ending}") rescue nil }
          end
          @file_id = file_id(@file)
          @wal_applied = false
          warn "[Lyn::Db] #{File.basename(@file)} was replaced: opened again"
        end
        true
      end

      def file_id(path)
        stat = File.stat(path)
        [stat.dev, stat.ino]
      rescue SystemCallError
        nil
      end

      def open_ffi
        on_open = @foreign_keys ? ["PRAGMA foreign_keys = ON"] : []
        SqliteFfi::Database.new(@file || @path, busy_timeout_ms: BUSY_TIMEOUT_MS, on_open: on_open).tap { |db| db.file_id = file_id(@file) if @file }
      end

      # The connection Studio's SQL runner uses: one of its own, closed afterwards, so that nothing a statement leaves
      # behind (a PRAGMA, an open transaction) or takes long to do reaches the app's. An in-memory database has only
      # the one connection.
      def with_runner_connection(sql)
        follow_file!
        ensure_wal!
        db = in_memory? ? @ffi : open_ffi
        db.lock.synchronize { yield db }
      rescue Error => e
        raise Error, "SQLite error: #{e.message.lines.first.to_s.strip} (SQL: #{sql})"
      ensure
        db.close if db && !db.equal?(@ffi)
      end

      def checkin_ffi(db)
        return if db.equal?(@ffi)
        @pool_lock.synchronize do
          if @pool.length < 4 && db.file_id == @file_id # (not one of a file that was replaced meanwhile)
            @pool << db
          else
            db.close
          end
        end
      end

      # shown: as for run_sqlite_cli, the SQL with ? for the values
      def run_ffi(sql, params = [], shown: sql)
        looked = follow_file!
        ensure_wal!
        ffi_db.run(sql, params).tap { @wal_id = file_id("#{@file}-wal") if looked }
      rescue Error => e
        raise Error, "SQLite error: #{e.message.lines.first.to_s.strip} (SQL: #{shown})"
      end

      def apply_wal(db)
        switch_to_wal { |sql| db.run(sql) } if @wal && @path != ":memory:"
      end

      # SQLite doesn't wait for this lock as it does for the others (BUSY_TIMEOUT_MS): when several processes of an app
      # start at once, all but one were told "database is locked"
      def switch_to_wal
        gives_up = Process.clock_gettime(Process::CLOCK_MONOTONIC) + (BUSY_TIMEOUT_MS / 1000.0)
        begin
          yield "PRAGMA journal_mode = WAL;"
        rescue Error => e
          raise unless e.message.include?("database is locked") && Process.clock_gettime(Process::CLOCK_MONOTONIC) < gives_up
          sleep(0.02)
          retry
        end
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

      # Whether execute("BEGIN") began a transaction that is still open. SQLite says it itself (its connection may also
      # belong to another thread's #transaction, which isn't this one's); of other databases Lyn follows the statements.
      def statement_transaction_open?
        return false if tx.db
        @ffi ? @ffi.in_transaction? : @begun == true
      end

      BEGINS_OR_ENDS = /\A\s*(?:BEGIN|START|COMMIT|END|ROLLBACK)\b/i
      private_constant :BEGINS_OR_ENDS

      def follow_statement(sql)
        case sql
        when /\A\s*(?:BEGIN|START\s+TRANSACTION)\b[^;]*;?\s*\z/i then @begun = true
        when /\A\s*ROLLBACK\b(?!.*\bTO\b)/i
          @begun = false
          @deferred = @deferred&.select { |cb| kept?(cb) }
          flush_deferred
        when /\A\s*(?:COMMIT|END)\b/i
          @begun = false
          flush_deferred
        end
      end

      def register_callback(callback)
        level = transaction_level
        if level > 0
          list = (tx.callbacks[level] ||= [])
          list << callback
          # (looked at now and then: an import of a million rows needn't keep a million events)
          tx.callbacks[level] = fewer_events(list) if list.length >= 2048 && (list.length & (list.length - 1)).zero?
        elsif native_transaction_open?
          defer_until_native_commit(callback)
        elsif statement_transaction_open?
          (@deferred ||= []) << callback
        else
          callback.call
        end
      end

      # What a transaction leaves to run: after a nested one ended it waits for the transaction around it, also for one
      # begun on the native connection that our outermost block joined (there is no COMMIT yet)
      def pass_on(callbacks, depth)
        return if callbacks.empty?
        if depth > 0
          (tx.callbacks[depth] ||= []).concat(callbacks)
        elsif native_transaction_open?
          callbacks.each { |cb| defer_until_native_commit(cb) }
        else
          run_callbacks(callbacks)
        end
      end

      # A live event of a write that a rollback here doesn't undo
      def kept?(callback)
        callback.is_a?(Runtime::LiveHub::Held) && callback.keep
      end

      # The first 1,000 live events, then the last of each channel
      def fewer_events(callbacks)
        events, others = callbacks.partition { |cb| cb.is_a?(Runtime::LiveHub::Held) }
        return callbacks if events.length <= Runtime::LiveHub::MAX_EVENTS
        first = events.first(Runtime::LiveHub::MAX_EVENTS)
        others + first + events.drop(first.length).to_h { |held| [held.event.channel, held] }.values
      end

      def defer_until_native_commit(callback)
        tx = @native.respond_to?(:current_transaction) ? @native.current_transaction : nil
        user_tx = tx.respond_to?(:user_transaction) ? tx.user_transaction : nil
        return (@deferred ||= []) << callback unless user_tx.respond_to?(:after_commit)
        # ActiveRecord 7.2+: after the real COMMIT, dropped on rollback
        waiting = (@waiting ||= {}.compare_by_identity)
        unless waiting[user_tx]
          waiting[user_tx] = []
          user_tx.after_commit { run_callbacks(waiting.delete(user_tx) || []) }
          user_tx.after_rollback { run_callbacks((waiting.delete(user_tx) || []).select { |cb| kept?(cb) }) } if user_tx.respond_to?(:after_rollback)
        end
        waiting[user_tx] << callback
      end

      # In order, the live events in one step; if one raises the others still run, and the first error is raised (the
      # data is committed).
      def run_callbacks(callbacks)
        first = nil
        events, others = fewer_events(callbacks).partition { |cb| cb.is_a?(Runtime::LiveHub::Held) }
        Runtime::LiveHub.release(events)
        others.each do |cb|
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
          switch_to_wal { |sql| run_sqlite_cli(sql, json: false) }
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
        args.push("-cmd", "PRAGMA foreign_keys = ON;") if @foreign_keys
        args << "-bail" if bail
        args << "-json" if json
        # A file name that starts with "-" would be read as an option
        args << (@path.start_with?("-") ? "./#{@path}" : @path)
        begin
          stdout, stderr, status = Open3.capture3(*args, stdin_data: "#{sql}\n")
          # (whatever the locale is: a server is often started without one)
          stdout.force_encoding(Encoding::UTF_8)
          stderr = stderr.force_encoding(Encoding::UTF_8).scrub
        rescue SystemCallError => e
          # Missing from PATH, or not executable: say which program, and what to do, not only "ENOENT"
          raise Error, "Could not start the sqlite3 command-line tool (#{e.message}). Install it: #{Db::SQLITE_HINT}"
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

    # Records what each statement took while this thread has a :lyn_sql_log (Lyn Studio's profiler): up to 100 of
    # {"connection", "sql", "bindings", "rows", "durationMs", "time"}
    module QueryLog
      MAX = 100

      def execute(sql, params = [])
        QueryLog.timed(self, sql, params) { super }
      end

      def query(sql, params = [])
        QueryLog.timed(self, sql, params) { super }
      end

      def insert(sql, params = [])
        QueryLog.timed(self, sql, params) { super }
      end

      def change(sql, params = [])
        QueryLog.timed(self, sql, params) { super }
      end

      def self.timed(conn, sql, params)
        log = Thread.current[:lyn_sql_log]
        return yield if log.nil? || Thread.current[:lyn_sql_timing]
        Thread.current[:lyn_sql_timing] = true
        t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        at = Time.now.to_f
        result = nil
        begin
          result = yield
        ensure
          Thread.current[:lyn_sql_timing] = false
          if log.length < MAX
            log << { "connection" => Db.name_of(conn), "sql" => sql.to_s, "bindings" => Array(params).map { |v| v.is_a?(String) && v.bytesize > 200 ? "#{v.byteslice(0, 200)}…" : v },
                     "rows" => result.is_a?(Array) ? result.length : 0,
                     "durationMs" => ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000).round(3), "time" => at.round(3) }
          end
        end
        result
      end
    end
    Connection.prepend(QueryLog)

    class << self
      # The name a connection was registered under
      def name_of(conn)
        (@connections || {}).key(conn).to_s
      end

      # Register a lazy connection factory (zero overhead on requests that don't query the DB)
      def register(name = :default, &factory)
        @factories ||= {}
        @connections ||= {}
        @factories[name.to_sym] = factory
        @connections.delete(name.to_sym)
      end

      # driver: :sqlite (default: in process, falling back to :sqlite_cli when Fiddle/libsqlite3 is missing) or
      # :sqlite_cli. A native connection object (ActiveRecord::Base.connection) makes it :native.
      def connect(path = ":memory:", name: :default, wal: false, native: nil, driver: :sqlite, foreign_keys: false)
        @connections ||= {}
        driver = :native if native
        @connections[name.to_sym] = Connection.new(driver: driver, path: path, wal: wal, native: native,
                                                      foreign_keys: foreign_keys)
      end

      # A migration file's content: Lyn::Db.migration { up { |schema, db| ... }; down { |schema, db| ... } }
      def migration(&block)
        Thread.current[:lyn_db_migration] = Migration.new(&block)
      end

      # "comment" => "comments", "category" => "categories", "address" => "addresses"
      def plural(word)
        case word
        when /[^aeiou]y\z/i then "#{word[0...-1]}ies"
        when /(?:s|x|z|ch|sh)\z/i then "#{word}es"
        else "#{word}s"
        end
      end

      def singular(word)
        case word
        when /ies\z/i then "#{word[0...-3]}y"
        when /(?:ss|x|z|ch|sh)es\z/i then word[0...-2]
        when /ss\z/i then word
        else word.delete_suffix("s")
        end
      end

      # Runs the block with a connection in the default one's place, for what this thread does in it: a migration that
      # names no connection goes where Lyn Studio was told to run it.
      def standing_in(conn)
        before = Fiber[:lyn_db_default]
        Fiber[:lyn_db_default] = conn
        yield
      ensure
        Fiber[:lyn_db_default] = before
      end

      def connection(name = :default)
        @connections ||= {}
        key = name.to_sym
        return Fiber[:lyn_db_default] if key == :default && Fiber[:lyn_db_default]
        return @connections[key] if @connections[key]
        if @factories && @factories[key]
          return @connections[key] = @factories[key].call
        end
        raise Error, "No Lyn::Db connection registered for :#{key}"
      end

      # {name => its connection, or nil when it wasn't opened yet (Db.register)}, the default one first
      def registered
        names = connection_names
        names = [:default, *(names - [:default])] if names.include?(:default)
        names.to_h { |name| [name, (@connections || {})[name]] }
      end

      # Every connection registered: [:default, :analytics]
      def connection_names
        (@connections || {}).keys | (@factories || {}).keys
      end

      # Whether this machine has SQLite: its library, or the sqlite3 command-line tool
      def sqlite?
        SqliteFfi.available? || ENV["PATH"].to_s.split(File::PATH_SEPARATOR).any? { |dir| File.executable?(File.join(dir, "sqlite3")) }
      end

      def connected?(name = :default)
        key = name.to_sym
        return true if key == :default && Fiber[:lyn_db_default]
        !!((@connections && @connections[key]) || (@factories && @factories[key]))
      end
      alias has_connection? connected?

      # Says in the log, once a minute, why visitors are guests or have no permissions while the database doesn't answer
      def out_of_reach(error)
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return if @told_at && now - @told_at < 60
        @told_at = now
        warn "[Lyn::Db] The database doesn't answer, so for now visitors aren't signed in or have no permissions: #{Studio::Mask.message(error.message)}"
      end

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
        @told_at = nil
      end
    end
  end
end
