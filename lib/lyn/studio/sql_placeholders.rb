# frozen_string_literal: true

require "strscan"

module Lyn
  class Studio
    # Which columns each ? of a statement belongs to: the one it is stored in, or those named in the same expression
    # (LOWER(token) = ?). The profiler hides the values of the sensitive ones. It reads the words, not the grammar; where
    # it can't tell the column, it says UNKNOWN, and a text there is treated as if it could be a secret.
    class SqlPlaceholders
      UNKNOWN = "?"
      LONGEST = 200_000 # characters: a request must not wait for its profile

      SKIP = %r{\s+|--[^\n]*|/\*.*?(?:\*/|\z)}m
      # Whether \' ends a text depends on the database
      TEXTS = [/'(?:[^']|'')*'/m, /'(?:[^'\\]|\\.|'')*'/m].freeze
      DOLLARS = /\$(\w*)\$.*?\$\1\$/m
      QUOTED = /"(?:[^"]|"")*"|`(?:[^`]|``)*`|\[[^\]?:',]+\]/
      WORD = /[[:alpha:]_][[:word:]$#]*/
      # Words that end an expression, and those that are no column
      ENDS = %w[AND OR WHERE SET ON HAVING SELECT FROM LIMIT OFFSET FETCH BY RETURNING UNION UPDATE USING VALUES JOIN].to_h { |w| [w, true] }.freeze
      OTHERS = %w[LIKE ILIKE IN BETWEEN IS REGEXP RLIKE GLOB MATCH NOT NULL ALL ANY SOME DISTINCT AS TRUE FALSE DEFAULT ESCAPE COLLATE CASE WHEN THEN ELSE END
                  DELETE INTO ORDER GROUP ASC DESC EXISTS].to_h { |w| [w, true] }.freeze
      BEFORE_TABLE = %w[OR REPLACE IGNORE ROLLBACK ABORT FAIL LOW_PRIORITY HIGH_PRIORITY DELAYED INTO].freeze

      # An open bracket. names and marks: of the expression that is being read; listed: of those before it in a list
      # (a, b); row: the columns its values go to, one after the other
      Bracket = Struct.new(:names, :marks, :listed, :row, :item, :between)

      # [[column, ...], ...] for the `count` placeholders of sql
      def self.columns(sql, count)
        TEXTS.each do |text|
          found = sql.length <= LONGEST && new(sql, text).columns
          return found if found && found.length == count
        end
        Array.new(count) { [UNKNOWN] }
      end

      def initialize(sql, text)
        @tokens = tokens(StringScanner.new(sql), text)
        @found = []
        @open = [bracket]
        @insert = nil # the columns of the INSERT whose values come
        @rows = nil # how many brackets are open where its rows are
      end

      def columns
        return nil unless @tokens # (a text that doesn't end)
        @at = -1
        while (token = @tokens[@at += 1])
          case token[0]
          when :mark then mark
          when :name then name(token[1])
          when :word then word(token[1])
          else sign(token[1])
          end
        end
        close until @open.empty?
        @found
      end

      private

      def tokens(scan, text)
        out = []
        until scan.eos?
          return nil if scan.check(/'/) && !scan.check(text)
          next if scan.skip(SKIP) || scan.skip(text) || scan.skip(DOLLARS)
          out << if (name = scan.scan(QUOTED)) then [:name, name[1..-2]]
                 elsif (word = scan.scan(WORD)) then [:word, word]
                 elsif scan.skip("?") then [:mark]
                 else [:sign, scan.scan(/\d[\w.]*|./m)]
                 end
        end
        out
      end

      def bracket(row = nil) = Bracket.new([], [], [[], []], row, 0, false)

      def mark
        @found << @open.filter_map { |one| one.row && (one.row[one.item] || UNKNOWN) }.uniq
        @open.last.marks << (@found.length - 1)
      end

      def name(text)
        # (the table in table.column isn't one, and neither is a function's name)
        @open.last.names << text unless [".", "("].include?(sign_at(@at + 1))
      end

      def word(text)
        upper = text.upcase
        top = @open.last
        return insert if upper == "INSERT" || (upper == "REPLACE" && sign_at(@at + 1) != "(")
        if %w[VALUES VALUE].include?(upper) && (sign_at(@at + 1) == "(" || word_at(@at + 1) == "ROW")
          end_expression
          @rows = @open.length
        elsif upper == "SELECT" && @insert && @rows.nil?
          end_expression
          top.row = @insert
          @insert = nil
        elsif upper == "AND" && top.between
          top.between = false # BETWEEN ? AND ?
        elsif ENDS[upper]
          end_expression
          top.row = nil
          @rows = @insert = nil if @rows == @open.length
        elsif OTHERS[upper]
          top.between = true if upper == "BETWEEN"
        else
          name(text)
        end
      end

      def sign(text)
        case text
        when "(" then @open << bracket(@rows == @open.length ? @insert || [] : nil)
        when ")" then close if @open.length > 1
        when ","
          top = @open.last
          list = [top.listed[0] + top.names, top.listed[1] + top.marks] unless top.row
          end_expression
          top.listed = list if list
          top.item += 1
        when ";"
          end_expression
          @rows = @insert = nil
        end
      end

      def end_expression
        top = @open.last
        top.marks.each { |at| @found[at] |= top.names }
        top.marks = []
        top.names = []
        top.listed = [[], []]
        top.between = false
      end

      # What is compared with a whole bracket belongs to what is in it, and the other way round: token IN (?, ?)
      def close
        inner = @open.last
        names = inner.listed[0] + inner.names
        marks = inner.listed[1] + inner.marks
        end_expression
        @open.pop
        return if @open.empty?
        @open.last.names += names
        @open.last.marks += marks
      end

      # INSERT [OR ...|IGNORE] INTO table [AS alias] [(columns)]
      def insert
        end_expression
        @rows = nil
        @insert = []
        at = @at + 1
        unless sign_at(at) == "(" # (MERGE: INSERT (columns) VALUES (...))
          at += 1 while BEFORE_TABLE.include?(word_at(at))
          at += 1
          at += 2 while sign_at(at) == "."
          at += 2 if word_at(at) == "AS"
        end
        if sign_at(at) == "(" && !%w[SELECT WITH VALUES].include?(word_at(at + 1))
          at += 1
          while (token = @tokens[at]) && token[1] != ")"
            @insert << token[1] if %i[name word].include?(token[0])
            at += 1
          end
          at += 1
        end
        @at = at - 1
      end

      def sign_at(at) = @tokens[at]&.first == :sign ? @tokens[at][1] : nil
      def word_at(at) = @tokens[at]&.first == :word ? @tokens[at][1].upcase : nil
    end
  end
end
