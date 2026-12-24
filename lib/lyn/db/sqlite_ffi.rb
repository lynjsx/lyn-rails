# frozen_string_literal: true

require "monitor"

module Lyn
  module Db
    # SQLite in the Ruby process, through the system's libsqlite3 and Fiddle (Ruby's own FFI): one open connection,
    # parameters bound with sqlite3_bind_* (never spliced into the SQL), real transactions and savepoints, reads
    # inside a transaction. No gem: Fiddle ships with Ruby (a default gem up to 3.4, a bundled gem from 3.5; a
    # Bundler app on 3.5+ adds `gem "fiddle"` to its Gemfile). When Fiddle or libsqlite3 can't be loaded, Lyn uses
    # the sqlite3 command-line tool instead (SqliteFfi.available? says which).
    module SqliteFfi
      OK = 0
      ROW = 100
      DONE = 101
      INTEGER = 1
      FLOAT = 2
      TEXT = 3
      BLOB = 4
      NULL = 5
      OPEN_READWRITE = 0x2
      OPEN_CREATE = 0x4
      OPEN_URI = 0x40
      OPEN_FULLMUTEX = 0x10000
      TRANSIENT = -1 # SQLITE_TRANSIENT: SQLite copies the bound bytes before the call returns
      INT64_RANGE = (-(2**63)..(2**63 - 1)).freeze

      LIBRARIES = %w[
        libsqlite3.dylib /usr/lib/libsqlite3.dylib /opt/homebrew/opt/sqlite/lib/libsqlite3.dylib
        libsqlite3.so.0 libsqlite3.so sqlite3.dll winsqlite3.dll
      ].freeze

      class << self
        # Whether the in-process driver can be used here: Fiddle loads and a libsqlite3 is found
        # (LYN_SQLITE_LIB names one explicitly; LYN_SQLITE_DRIVER=cli turns this driver off).
        def available?
          return false if ENV["LYN_SQLITE_DRIVER"].to_s.downcase == "cli"
          !!api
        end

        def api
          return @api if defined?(@api)
          @api = load_api
        end

        # The statements with a time limit that run now: { database => what stops its statement }
        LIMITED = {}.compare_by_identity
        LIMITED_LOCK = Mutex.new
        private_constant :LIMITED, :LIMITED_LOCK

        def stop_at_exit(database, &stop)
          LIMITED_LOCK.synchronize do
            @stops_at_exit ||= at_exit { LIMITED_LOCK.synchronize { LIMITED.each_value(&:call) } } && true
            LIMITED[database] = stop
          end
        end

        def ended(database)
          LIMITED_LOCK.synchronize { LIMITED.delete(database) }
        end

        private

        # (Ruby 4 has it as a gem: under Bundler, where the Gemfile doesn't name it, it warns before it fails. Without it
        # the sqlite3 tool does the work, so there is nothing to warn of)
        def require_fiddle
          verbose = $VERBOSE
          $VERBOSE = nil
          require "fiddle"
        ensure
          $VERBOSE = verbose
        end

        def load_api
          require_fiddle
          handle = nil
          [ENV["LYN_SQLITE_LIB"], *LIBRARIES].compact.reject(&:empty?).each do |name|
            handle = Fiddle.dlopen(name)
            break
          rescue Fiddle::DLError
            next
          end
          return nil unless handle
          p = Fiddle::TYPE_VOIDP
          i = Fiddle::TYPE_INT
          ll = Fiddle::TYPE_LONG_LONG
          d = Fiddle::TYPE_DOUBLE
          fn = ->(name, args, ret) { Fiddle::Function.new(handle[name], args, ret) }
          {
            open: fn.("sqlite3_open_v2", [p, p, i, p], i),
            close: fn.("sqlite3_close_v2", [p], i),
            errmsg: fn.("sqlite3_errmsg", [p], p),
            busy_timeout: fn.("sqlite3_busy_timeout", [p, i], i),
            prepare: fn.("sqlite3_prepare_v2", [p, p, i, p, p], i),
            finalize: fn.("sqlite3_finalize", [p], i),
            step: fn.("sqlite3_step", [p], i),
            bind_count: fn.("sqlite3_bind_parameter_count", [p], i),
            bind_null: fn.("sqlite3_bind_null", [p, i], i),
            bind_int64: fn.("sqlite3_bind_int64", [p, i, ll], i),
            bind_double: fn.("sqlite3_bind_double", [p, i, d], i),
            bind_text: fn.("sqlite3_bind_text", [p, i, p, i, p], i),
            bind_blob: fn.("sqlite3_bind_blob", [p, i, p, i, p], i),
            column_count: fn.("sqlite3_column_count", [p], i),
            column_name: fn.("sqlite3_column_name", [p, i], p),
            column_type: fn.("sqlite3_column_type", [p, i], i),
            column_int64: fn.("sqlite3_column_int64", [p, i], ll),
            column_double: fn.("sqlite3_column_double", [p, i], d),
            column_text: fn.("sqlite3_column_text", [p, i], p),
            column_blob: fn.("sqlite3_column_blob", [p, i], p),
            column_bytes: fn.("sqlite3_column_bytes", [p, i], i),
            last_insert_rowid: fn.("sqlite3_last_insert_rowid", [p], ll),
            total_changes: fn.("sqlite3_total_changes", [p], i),
            autocommit: fn.("sqlite3_get_autocommit", [p], i),
            interrupt: fn.("sqlite3_interrupt", [p], Fiddle::TYPE_VOID)
          }.freeze
        rescue LoadError, Fiddle::DLError, NameError
          nil
        end
      end

      # One libsqlite3 connection. Every call holds a reentrant lock, and Connection#transaction holds it for the
      # whole block, so another thread's statement can neither interleave with nor join an open transaction.
      class Database
        attr_reader :lock
        # Which file it has open (Connection#file_id)
        attr_accessor :file_id

        # on_open: statements each new connection starts with (its PRAGMAs)
        def initialize(path, busy_timeout_ms:, on_open: [])
          @on_open = on_open
          @api = SqliteFfi.api or raise Error, "libsqlite3 could not be loaded"
          @path = path
          @busy_timeout_ms = busy_timeout_ms
          @lock = Monitor.new
          open!
        end

        # Runs every statement in sql (separated by ;), binding params to the ? placeholders in order across them.
        # Returns the rows of the last statement that returned columns; with keep, [the first keep of them, how many]
        def run(sql, params = [], keep: nil)
          @lock.synchronize do
            reopen_after_fork!
            params = Array(params)
            rows = []
            count = 0
            used = 0
            bytes = sql.to_s.encode(Encoding::UTF_8).b
            raise Error, "Cannot run SQL containing a NUL byte" if bytes.include?("\0")
            offset = 0
            while offset < bytes.bytesize
              rest = bytes.byteslice(offset..)
              buf = Fiddle::Pointer[rest]
              stmt_out = Fiddle::Pointer.malloc(Fiddle::SIZEOF_VOIDP, Fiddle::RUBY_FREE)
              tail_out = Fiddle::Pointer.malloc(Fiddle::SIZEOF_VOIDP, Fiddle::RUBY_FREE)
              check!(@api[:prepare].call(@db, buf, rest.bytesize, stmt_out, tail_out))
              consumed = tail_out.ptr.null? ? rest.bytesize : tail_out.ptr.to_i - buf.to_i
              offset += consumed.positive? ? consumed : rest.bytesize
              stmt = stmt_out.ptr
              next if stmt.null? # only whitespace or a comment
              begin
                n = @api[:bind_count].call(stmt)
                raise Error, "Not enough bind parameters for SQL: #{sql}" if used + n > params.length
                n.times { |k| bind(stmt, k + 1, params[used + k]) }
                used += n
                result, seen = step_all(stmt, keep)
                rows, count = result, seen if result
              ensure
                @api[:finalize].call(stmt)
              end
            end
            raise Error, "Too many bind parameters for SQL: #{sql}" if used < params.length
            keep ? [rows, count] : rows
          end
        end

        # Stops the statements the block runs after `seconds`, or when the program is told to end: Ruby waits for the
        # threads that are in a call to SQLite
        def within(seconds)
          late = false
          handle = @db
          SqliteFfi.stop_at_exit(self) { @api[:interrupt].call(handle) }
          timer = Thread.new do
            sleep(seconds)
            late = true
            @api[:interrupt].call(handle)
          end
          yield
        rescue Error
          raise unless late
          raise Error, "it took longer than #{seconds} seconds and was stopped"
        ensure
          timer&.kill&.join
          SqliteFfi.ended(self)
        end

        def last_insert_rowid
          @lock.synchronize { @api[:last_insert_rowid].call(@db) }
        end

        # How many rows were inserted, changed or deleted on this connection so far
        def total_changes
          @lock.synchronize { @db ? @api[:total_changes].call(@db) : 0 }
        end

        def in_transaction?
          @lock.synchronize { @db && @api[:autocommit].call(@db).zero? }
        end

        def close
          @lock.synchronize do
            # Or the finalizer closes the same address again, which may be another connection's by then
            ObjectSpace.undefine_finalizer(self)
            @api[:close].call(@db) if @db && !@db.null?
            @db = nil
          end
        end

        private

        def open!
          out = Fiddle::Pointer.malloc(Fiddle::SIZEOF_VOIDP, Fiddle::RUBY_FREE)
          rc = @api[:open].call(@path.b + "\0", out, OPEN_READWRITE | OPEN_CREATE | OPEN_FULLMUTEX, nil)
          @db = out.ptr
          if rc != OK
            msg = @db.null? ? "out of memory" : @api[:errmsg].call(@db).to_s
            @api[:close].call(@db) unless @db.null?
            @db = nil
            raise Error, "SQLite could not open #{@path}: #{msg}"
          end
          @api[:busy_timeout].call(@db, @busy_timeout_ms)
          @pid = Process.pid
          ObjectSpace.define_finalizer(self, self.class.closer(@api[:close], @db, @pid))
          @on_open.each { |sql| run(sql) }
        end

        # Built outside the instance, so the finalizer doesn't keep the object it finalizes alive. Only the process
        # that opened the connection closes it: a forked child that exits must not touch its parent's handle.
        def self.closer(close_fn, db, pid)
          proc { close_fn.call(db) if Process.pid == pid }
        end

        # A forked child (a preforking server, a worker) gets its own connection: sharing the parent's corrupts it
        def reopen_after_fork!
          return if @pid == Process.pid && @db
          ObjectSpace.undefine_finalizer(self)
          @db = nil
          open!
        end

        def bind(stmt, idx, val)
          rc = case val
               when nil then @api[:bind_null].call(stmt, idx)
               when true then @api[:bind_int64].call(stmt, idx, 1)
               when false then @api[:bind_int64].call(stmt, idx, 0)
               when Integer
                 if INT64_RANGE.cover?(val)
                   @api[:bind_int64].call(stmt, idx, val)
                 else
                   @api[:bind_double].call(stmt, idx, val.to_f)
                 end
               when Float
                 raise Error, "Cannot bind #{val} as an SQL value" unless val.finite?
                 @api[:bind_double].call(stmt, idx, val)
               else
                 str = val.is_a?(Symbol) ? val.to_s : (val.is_a?(String) ? val : val.to_s)
                 if str.encoding == Encoding::BINARY && !str.ascii_only?
                   bytes = str.dup
                   @api[:bind_blob].call(stmt, idx, Fiddle::Pointer[bytes], bytes.bytesize, TRANSIENT)
                 else
                   bytes = str.encode(Encoding::UTF_8).b
                   @api[:bind_text].call(stmt, idx, Fiddle::Pointer[bytes], bytes.bytesize, TRANSIENT)
                 end
               end
          check!(rc)
        end

        # nil for a statement without columns (an INSERT), else its rows as hashes (keep: only the first ones) and
        # how many there were
        def step_all(stmt, keep = nil)
          ncols = @api[:column_count].call(stmt)
          names = Array.new(ncols) { |c| @api[:column_name].call(stmt, c).to_s.force_encoding(Encoding::UTF_8) }
          rows = []
          count = 0
          loop do
            rc = @api[:step].call(stmt)
            break if rc == DONE
            check!(rc) unless rc == ROW
            next if ncols.zero?
            count += 1
            next if keep && count > keep
            row = {}
            ncols.times { |c| row[names[c]] = column(stmt, c) }
            rows << row
          end
          ncols.zero? ? nil : [rows, count]
        end

        def column(stmt, c)
          case @api[:column_type].call(stmt, c)
          when INTEGER then @api[:column_int64].call(stmt, c)
          when FLOAT then @api[:column_double].call(stmt, c)
          when NULL then nil
          when BLOB
            ptr = @api[:column_blob].call(stmt, c)
            len = @api[:column_bytes].call(stmt, c)
            ptr.null? ? "".b : ptr.to_s(len)
          else
            ptr = @api[:column_text].call(stmt, c)
            len = @api[:column_bytes].call(stmt, c)
            ptr.null? ? +"" : ptr.to_s(len).force_encoding(Encoding::UTF_8)
          end
        end

        def check!(rc)
          return if rc == OK || rc == ROW || rc == DONE
          raise Error, @api[:errmsg].call(@db).to_s
        end
      end
    end
  end
end
