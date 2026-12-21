# frozen_string_literal: true

module Lyn
  class Studio
    # Keeps Lyn Studio's SQL runner read-only unless "Allow write queries" is on: one statement that starts as a read,
    # no word or function that writes, locks or opens files, and a read-only connection or transaction.
    #
    # Databases disagree about where comments and quotes end, and a write hides wherever this module and the server
    # disagree, so spellings that could be read two ways are refused instead of guessed. (lyn-php: Lyn\Dev\SqlGuard)
    module SqlGuard
      WORDS = %w[INSERT UPDATE DELETE MERGE UPSERT CREATE DROP ALTER TRUNCATE RENAME ATTACH DETACH VACUUM REINDEX
                 ANALYZE ANALYSE GRANT REVOKE INTO COPY CALL EXEC EXECUTE DO LOCK UNLOCK SET RESET LOAD HANDLER PREPARE
                 DEALLOCATE LISTEN NOTIFY CHECKPOINT CLUSTER BEGIN COMMIT ROLLBACK SAVEPOINT RELEASE OUTFILE DUMPFILE
                 UESCAPE SHUTDOWN KILL DBCC BACKUP RESTORE DENY RECONFIGURE WAITFOR WRITETEXT UPDATETEXT BULK].to_h { |w| [w, true] }.freeze

      # Functions that read or write the server's files, change something, wait, or run SQL given as text
      FUNCTIONS = /\A(?:LOAD_EXTENSION|LOAD_FILE|READFILE|WRITEFILE|EDIT|FTS3_TOKENIZER|LO_.*|LOWRITE|LOREAD|NEXTVAL|SETVAL|LASTVAL|SET_CONFIG|SLEEP|BENCHMARK|XP_.*|SP_.*|OPENROWSET|OPENQUERY|OPENDATASOURCE|DBLINK.*|QUERY_TO_XML.*|CURSOR_TO_XML.*|TABLE_TO_XML.*|SCHEMA_TO_XML.*|DATABASE_TO_XML.*|GET_LOCK|RELEASE_LOCK|RELEASE_ALL_LOCKS|MASTER_.*_WAIT|SOURCE_POS_WAIT|SYS_EXEC|SYS_EVAL|PG_(?:READ_|LS_|FILE_|SLEEP|ADVISORY_|TRY_ADVISORY_|LOGICAL_|REPLICATION_|CREATE_|DROP_|COPY_|BACKUP_|START_BACKUP|STOP_BACKUP|STAT_RESET|STAT_FILE|WAL_REPLAY_|LOG_|TERMINATE_|CANCEL_|RELOAD_CONF|ROTATE_LOGFILE|SWITCH_WAL|PROMOTE|NOTIFY|EXPORT_SNAPSHOT).*)\z/m

      # These take a table's or an index's name in parentheses; for the others, parentheses set the value
      PRAGMAS_OF_A_TABLE = %w[table_info table_xinfo index_list index_info index_xinfo foreign_key_list foreign_key_check
                              integrity_check quick_check].freeze
      PRAGMAS = (%w[database_list collation_list compile_options function_list module_list pragma_list table_list
                    user_version schema_version application_id page_count page_size freelist_count encoding journal_mode
                    foreign_keys data_version auto_vacuum cache_size synchronous busy_timeout query_only] +
                 PRAGMAS_OF_A_TABLE).freeze

      READS = %w[SELECT WITH VALUES EXPLAIN SHOW DESCRIBE DESC].freeze

      module_function

      # The driver name the checks use for a Lyn::Db connection: "sqlite", "mysql" or "pgsql"
      def driver_of(conn)
        { mysql: "mysql", postgres: "pgsql" }.fetch(conn.dialect, "sqlite")
      end

      # Why sql can't run as a read on a driver ("sqlite", "mysql", "pgsql") database, or nil when it can
      def problem(sql, driver)
        tokens = tokens(sql.to_s.b, driver)
        return tokens if tokens.is_a?(String)
        tokens.pop while !tokens.empty? && tokens.last[1] == ";"
        return "only one statement at a time" if tokens.any? { |t| t[1] == ";" }
        first = !tokens.empty? && tokens[0][0] == :word ? tokens[0][1].upcase : ""
        return pragma_problem(tokens[1..]) if first == "PRAGMA"
        return "a read starts with SELECT, WITH, VALUES, EXPLAIN, SHOW, DESCRIBE or PRAGMA" unless READS.include?(first)

        tokens.each_with_index do |(kind, text), i|
          upper = (kind == :name ? text[1...-1].to_s.strip : text).upcase
          if kind == :word && i.positive? && (first != "SHOW" || upper == "INTO") # (SHOW CREATE TABLE is a read)
            # Servers read 1.0INTO as 1.0 INTO
            digit = upper.match?(/\A\d/)
            at = 0
            loop do
              rest = upper[at..]
              return "#{rest} is not for reading" if WORDS[rest]
              at += 1
              break unless digit && at < upper.length
            end
          end
          if (kind == :word || kind == :name) && tokens[i + 1]&.[](1) == "(" && FUNCTIONS.match?(upper)
            return "#{upper}() does more than read the database"
          end
        end
        nil
      end

      def pragma_problem(tokens)
        tokens = tokens[2..] || [] if tokens[1]&.[](1) == "." # main.
        name = tokens[0] ? tokens[0][1].downcase : ""
        return "PRAGMA #{name} is not one of those that only read" unless tokens[0]&.[](0) == :word && PRAGMAS.include?(name)
        rest = tokens[1..] || []
        of_table = rest.length == 3 && rest[0][1] == "(" && rest[1][0] != :mark && rest[2][1] == ")" &&
                   PRAGMAS_OF_A_TABLE.include?(name)
        rest.empty? || of_table ? nil : "PRAGMA #{name} would set a value"
      end

      SPACE = " \t\n\r\f\v"

      # sql (binary) as words, quoted names, strings and other marks, without comments; or why it can't be told for sure
      def tokens(sql, driver)
        return "it contains a NUL byte" if sql.include?("\0")
        out = []
        i = 0
        n = sql.bytesize
        while i < n
          char = sql[i]
          two = sql[i, 2]
          if SPACE.include?(char)
            i += 1
          elsif two == "--"
            if driver == "mysql" && !" \t\r\n".include?(sql[i + 2] || "\n")
              return "a -- comment needs a space after the dashes (MySQL reads --1 as arithmetic)"
            end
            stop = sql.index("\n", i) || n
            line = sql[i...stop]
            return "a comment contains a carriage return" if line.sub(/\r+\z/, "").include?("\r")
            i = stop
          elsif two == "/*"
            stop = sql.index("*/", i + 2)
            comment = stop ? sql[(i + 2)..stop] : ""
            if stop.nil? || comment.include?("/*") || comment.match?(/\A(?:!|\+|M!)/)
              return "a comment is nested, not closed, or one that the server runs (/*! */)"
            end
            i = stop + 2
          elsif char == "#" && driver == "mysql"
            return "it has a # comment; use -- instead"
          elsif char == "$" && driver == "pgsql" && sql.match?(/\G\$(?:[A-Za-z_\x80-\xff][\w\x80-\xff]*)?\$/n, i)
            return "it has a dollar-quoted string"
          elsif char == "'" || char == '"' || (char == "`" && driver != "pgsql") || (char == "[" && driver != "pgsql" && driver != "mysql")
            close = char == "[" ? "]" : char
            stop = i
            loop do
              stop = sql.index(close, stop + 1)
              return "a quote is not closed" if stop.nil?
              doubled = sql[stop + 1] == close && (close != "]" || driver == "sqlsrv")
              stop += 1 if doubled
              break unless doubled
            end
            text = sql[i..stop]
            return "a backslash inside quotes can be read two ways" if driver != "sqlite" && char != "[" && text.include?("\\")
            out << [char == "'" ? :string : :name, text]
            i = stop + 1
          elsif (m = sql.match(/\G[\w\x80-\xff][\w$\x80-\xff]*/n, i))
            word = m[0]
            if word.match?(/[\xC2\xE1-\xE3]/n) && word.dup.force_encoding(Encoding::UTF_8).then { |u| u.valid_encoding? ? u.match?(/[\p{Z}\u0085]/) : true }
              return "it has a space outside quotes that is not an ordinary one"
            end
            return "it has a dollar-quoted string" if driver == "pgsql" && word.match?(/\A\d/) && word.include?("$")
            out << [:word, word.dup.force_encoding(Encoding::UTF_8)]
            i += word.bytesize
          else
            out << [:mark, char]
            i += 1
          end
        end
        out
      end
    end
  end
end
