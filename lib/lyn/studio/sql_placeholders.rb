# frozen_string_literal: true

require "strscan"

module Lyn
  class Studio
    # Tells which columns the placeholders of a statement belong to: those a value is stored in or compared with. The
    # profiler hides the values of sensitive ones. It reads the statement's words, not its grammar: a value belongs to every
    # column of its expression, on both sides of the = (COALESCE(token, '') = ?), and to all those of a comparison of
    # several ((token, id) = (?, ?)). Where it can't tell, it says UNKNOWN, and a text there is treated as one that could be
    # a secret. (lyn-php: Lyn\Dev\SqlPlaceholders)
    class SqlPlaceholders
      # A column whose name the statement doesn't tell, as in INSERT INTO users VALUES (?, ?)
      UNKNOWN = "?"
      LONGEST = 200_000 # characters: a request must not wait for its profile
      DEEPEST = 500 # brackets in brackets
      LONGEST_NAME = 200 # a longer text isn't looked at for the name of a secret
      MOST = 50 # an expression with more columns than this has UNKNOWN for the rest

      SKIP = %r{\s++|--[^\n]*+|/\*(?:[^*]++|\*(?!/))*+(?:\*/|\z)}m
      # Whether \' ends a text depends on the server (it doesn't in MySQL)
      TEXTS = [/'(?:[^']++|'')*+'/m, /'(?:[^'\\]++|\\.|'')*+'/m].freeze
      DOLLARS = /\$(?:[A-Za-z_]\w*+)?\$/
      QUOTED = /"(?:[^"]++|"")*+"|`(?:[^`]++|``)*+`/m
      NAME_ENDS = /[\]?:',]/ # where [a name] ends, or turns out to be none
      WORD = /[[:alpha:]_][[:word:]$#]*+/
      NAMED = /:[A-Za-z_]\w*+/
      MARK = /\?(?!\?)\d*+/
      REST = /\d[\w.]*+|::|\?\?|./m

      # Words that aren't columns. Those with a value begin another expression: :any anywhere; :query only as a part of a
      # query, not in EXTRACT(YEAR FROM token); :tables as that, and what follows is where the rows come from.
      WORDS = {
        any: %w[AND OR WHERE ON HAVING SELECT LIMIT OFFSET FETCH ORDER GROUP PARTITION RETURNING UNION INTERSECT EXCEPT MINUS UPDATE DELETE VALUES
                WHEN THEN ELSE],
        query: %w[SET WINDOW], tables: %w[FROM JOIN USING WITH],
        none: %w[LIKE ILIKE IN BETWEEN IS REGEXP RLIKE GLOB MATCH SIMILAR NOT NULL ALL ANY SOME DISTINCT AS TO BINARY TRUE FALSE DEFAULT ESCAPE COLLATE
                 BY FOR ASC DESC ARRAY ROW RECURSIVE END]
      }.flat_map { |does, words| words.map { |word| [word, does] } }.to_h.freeze
      # The words between INSERT and the table
      BEFORE_TABLE = %w[OR REPLACE IGNORE ROLLBACK ABORT FAIL LOW_PRIORITY HIGH_PRIORITY DELAYED INTO].freeze
      QUERIES = %w[SELECT WITH UPDATE DELETE VALUES].freeze
      TOGETHER = %w[UNION INTERSECT EXCEPT MINUS].freeze

      # An open bracket. is: what opened it ("(", "[", "CASE", "VALUES"); inside: the expression it is a part of; source: when
      # it is one of a query's tables, the word before them; query: whether it is a query, whose commas end an expression;
      # given: the columns whose values it stands for; into: the columns that the SELECT in it is stored in; list and item:
      # those of a row's values (or their place in @later) and which comes now; kept: the expression that the WHENs of
      # CASE a WHEN ... are compared with.
      # Of the expression that is read now: names, places, at (its number if it has one), between (the next AND is
      # BETWEEN's), gives (its columns are among given), tables as source, fresh (a SELECT can follow).
      Open = Struct.new(:is, :number, :inside, :source, :query, :given, :into, :list, :item, :kept, :names, :places, :at, :between, :gives, :tables, :fresh, keyword_init: true)

      # names: its columns, and which bracket in it they are from (0: none, they are its own; -1: several). sees: what it
      # takes over from the expression around it, :all or the columns from other :brackets only.
      Expression = Struct.new(:names, :inside, :bracket, :sees)

      class TooMuch < StandardError; end
      private_constant :Open, :Expression, :TooMuch

      class << self
        # [[column, ...], ...] for the `count` values of sql's placeholders. A statement that has another number of them
        # was misread, or is wrong, and then nothing is said about any of them.
        def columns(sql, count)
          found = all(sql, count)
          found.any?(&:first) ? Array.new(count) { [UNKNOWN] } : found.map(&:last)
        end

        # [[name, [column, ...]], ...] of all placeholders, in order: the name of :token, nil for a ?. count: how many ?
        # have a value, if that is known
        def all(sql, count = nil)
          return unknown(count) if sql.length > LONGEST
          readings = []
          TEXTS.each do |text|
            begin
              found = new(sql, text).read
            rescue TooMuch
              break
            end
            readings << found if found && (count.nil? || count == found.count { |name, _| name.nil? })
            break unless sql.include?("\\'")
          end
          return unknown(count) if readings.empty?
          readings.length > 1 && readings[0] != readings[1] ? either(*readings) : readings[0]
        end

        # (the keys of a request go by the same names)
        def sensitive?(name) = RequestProfiler.sensitive?(name)

        private

        def unknown(count) = Array.new(count.to_i) { [nil, [UNKNOWN]] }

        # Two readings in one: the columns that a value has in either
        def either(one, other)
          marks, named = one.partition { |name, _| name.nil? }
          others, more = other.partition { |name, _| name.nil? }
          named + more + marks.each_with_index.map { |(_, columns), i| [nil, columns | (others[i]&.last || [UNKNOWN])] }
        end
      end

      def initialize(sql, text)
        @sql = sql
        @text = text
        @name_ends = 0 # the next NAME_ENDS, found once for all the [ before it
        @types = [] # what each token is, and in @texts what it says (@upper: in capitals)
        @texts = []
        @upper = []
        @names = [] # of each placeholder
        @numbers = {} # which value each ? stands for, from 1: SQLite's ?2 is the second, a ? the one after the highest
        @highest = 0
        @numbered = false
        @places = [] # the expression each placeholder is in
        @expressions = []
        @alike = {} # the expressions that are alike: a statement may have 65,535 placeholders
        @open = []
        @brackets = 0
        # Whether something is where it can't be: a bracket or CASE that ends without a beginning or the other way round, or
        # a query's word in a CASE
        @broken = false
        @later = [] # the columns that are told after the rows: (VALUES (?, ?)) AS source (id, token)
        @aliases = {} # the columns that another name stands for: SELECT token AS t
      end

      def read
        return nil unless tokens
        push("")
        i = -1
        i = token(i) while (i += 1) < @types.length
        return nil if @broken || @open.length > 1
        end_of_expression
        result
      end

      private

      # false for a text that doesn't end
      def tokens
        scan = StringScanner.new(@sql)
        until scan.eos?
          next if scan.skip(SKIP)
          type, text = next_token(scan)
          return false if type.nil?
          @types << type
          @texts << text
          @upper << (type == :word ? text.upcase : text)
        end
        true
      end

      def next_token(scan)
        if (found = scan.scan(@text)) then [:text, found]
        elsif (tag = scan.scan(DOLLARS)) # $$ a text $$, $x$ a text $x$
          at = @sql.byteindex(tag, scan.pos) or return nil
          scan.pos = at + tag.bytesize
          [:text, ""]
        elsif (found = scan.scan(QUOTED) || bracketed(scan)) then [:quoted, unquoted(found)]
        elsif scan.check(/['"`]/) then nil
        elsif (found = scan.scan(WORD)) then [:word, found]
        elsif (found = scan.scan(NAMED)) then [:named, found]
        elsif (found = scan.scan(MARK)) then [:mark, found]
        else [:rest, scan.scan(REST)]
        end
      end

      # [a name] of at most 512 characters
      def bracketed(scan)
        from = scan.pos
        return if scan.peek(1) != "["
        @name_ends = (found = scan.exist?(NAME_ENDS)) ? from + found - 1 : @sql.bytesize if from >= @name_ends
        return if @sql.getbyte(@name_ends) != 93 || @name_ends > from + 2050 # "]"
        name = @sql.byteslice(from..@name_ends)
        return unless name.length.between?(3, 514)
        scan.pos = @name_ends + 1
        name
      end

      def unquoted(name)
        quote = name[0]
        quote == "[" ? name[1..-2] : name[1..-2].gsub(quote * 2, quote)
      end

      # Reads token i and returns the last one that was read with it
      def token(i)
        text = @texts[i]
        top = @open.last
        case @types[i]
        when :named, :mark
          top.places << @names.length
          number(text) if @types[i] == :mark
          @names << (@types[i] == :named ? text[1..] : nil)
        when :quoted then return word(i, nil)
        when :word then return word(i, @upper[i])
        when :text
          # The key of a secret in JSON: data->>'token' = ?, json_set(data, '$.token', ?)
          add(top.names, text, 0) if text.length <= LONGEST_NAME && self.class.sensitive?(text)
        else sign(i, text, top)
        end
        i
      end

      def number(text)
        number = text == "?" ? @highest + 1 : text[1..].to_i
        @numbers[@names.length] = number
        @numbered ||= text != "?"
        @highest = [@highest, number].max
      end

      def sign(i, text, top)
        if text == "(" || text == "[" then push(text)
        elsif text == ")" || (text == "]" && top.is == "[")
          @broken ||= @open.length == 1
          pop
        elsif text == "," && top.query
          end_of_expression
          top.item += 1
        elsif text == ";"
          @broken ||= @open.length > 1
          clause("")
          top.into = nil
        elsif text == "*" && [".", ",", "SELECT", "DISTINCT", "ALL"].any? { |before| is?(i - 1, before) }
          add(top.names, UNKNOWN, 0) # (SELECT * FROM t) = ?
          top.list = [] if top.list # SELECT u.*, ?: how many columns come before it isn't known
        end
      end

      # word: in capitals, or nil for a quoted name
      def word(i, word)
        top = @open.last
        does = word && WORDS[word]
        return insert(i) if word == "INSERT" || word == "REPLACE"
        return values(i) if word == "VALUES" && (is?(i + 1, "(") || is?(i + 1, "ROW"))
        if word == "CASE"
          push("CASE")
          # CASE a WHEN ...: what a is compared with is one expression with it
          @open.last.kept = is?(i + 1, "WHEN") ? nil : []
        elsif word == "END" && top.is == "CASE" then pop
        elsif does.nil? || does == :none then column(i, word, does, top)
        elsif word == "AND" && top.between then top.between = false # BETWEEN ? AND ?
        elsif top.is == "CASE" && %w[WHEN THEN ELSE].include?(word) then of_case(word)
        elsif word == "AND" || word == "OR" then end_of_expression
        elsif begins?(i, word, does, top) then clause(word)
        end
        i
      end

      # Whether a query's word is one here
      def begins?(i, word, does, top)
        return true if word == "WITH" && top.fresh
        (does == :any || top.query) && !(%w[FROM ON].include?(word) && is?(i - 1, "DISTINCT")) &&
          (word != "WITH" || (top.names.empty? && top.places.empty?))
      end

      def column(i, word, does, top)
        top.between ||= word == "BETWEEN"
        add(top.names, UNKNOWN, 0) if word == "TABLE" && is?(i - 1, "(") # (TABLE t) = ?
        return if does
        name = @texts[i]
        # (a name before a bracket is a function's, one before a dot a table's, one after :: a type's)
        if !is?(i + 1, "(") && !is?(i + 1, ".") && !is?(i - 1, "::")
          if top.query && top.tables.nil? && !top.names.empty? && is?(i - 1, "AS")
            stands_for = @aliases[name.upcase] ||= {}
            top.names.each_key { |one| add(stands_for, one, 0) }
          end
          add(top.names, name, 0)
          top.fresh = false
        elsif is?(i + 1, "(") && self.class.sensitive?(name)
          add(top.names, name, 0) # set_password(?, ?)
        end
      end

      # What begins with one of a query's words
      def clause(word)
        end_of_expression
        top = @open.last
        @broken ||= top.is == "CASE"
        top.query ||= QUERIES.include?(word)
        top.gives = word == "SELECT" || word == "VALUES" || !top.query
        top.list = word == "SELECT" ? top.into : nil
        top.item = 0
        top.tables = WORDS[word] == :tables ? word : nil
        top.fresh = TOGETHER.include?(word)
      end

      # CASE [a] WHEN ... THEN ... ELSE ...: its value is one after THEN or ELSE, the others are only looked at
      def of_case(word)
        top = @open.last
        kept = top.kept
        if kept.nil? then end_of_expression
        elsif word == "WHEN" && !kept.empty?
          end_of_expression
          top.names, top.places, top.at = kept
          top.kept = []
        elsif word != "WHEN" && !top.gives
          top.kept = [top.names, top.places, top.at]
          top.names = {}
          top.places = []
          top.at = nil
        elsif word != "WHEN" then end_of_expression
        end
        top.gives = word != "WHEN"
      end

      def add(names, name, bracket)
        name = UNKNOWN if !names.key?(name) && names.length >= MOST
        names[name] = !names.key?(name) || names[name] == bracket ? bracket : -1
      end

      # list: the columns of a row's values, as rows has them
      def push(is, list = nil)
        raise TooMuch if @open.length > DEEPEST
        inside = source = into = nil
        if (top = @open.last)
          inside = top.at ||= (@expressions << nil).length - 1
          source = top.tables || (top.query && list.nil? ? nil : top.source)
          into = top.into if is == "(" && top.fresh
        end
        @open << Open.new(is: is, number: @brackets += 1, inside: inside, source: source, query: is == "" || !list.nil?, given: {}, into: into, list: list,
                          item: 0, kept: nil, names: {}, places: [], at: nil, between: false, gives: %w[( \[].include?(is), tables: nil, fresh: is == "(")
      end

      def pop
        return if @open.length <= 1
        end_of_expression
        closed = @open.last
        if closed.kept && !closed.kept.empty?
          closed.names, closed.places, closed.at = closed.kept
          closed.gives = false
          end_of_expression
        end
        @open.pop
        closed.given.each_key { |name| add(@open.last.names, name, closed.number) } # LOWER(token) = ?
        @open.last.fresh = false
      end

      def end_of_expression
        top = @open.last
        top.names.each_key { |name| add(top.given, name, 0) } if top.gives
        place_expression(top) if top.at || !top.places.empty?
        top.names = {}
        top.places = []
        top.at = nil
        top.between = top.fresh = false
      end

      def place_expression(top)
        names = top.names
        names[UNKNOWN] = 0 if top.tables && top.at # FROM unnest(?, ?) AS new (id, t)
        # A value of a query that is one of the tables of another: where that puts it isn't followed. MERGE's USING calls its
        # values what the table does
        value = top.source && top.query && (top.list || top.gives)
        names = { UNKNOWN => 0 }.merge(names) if value && (top.source != "USING" || (names.empty? && top.list.nil?))
        if top.list
          column = top.list.is_a?(Integer) ? "\0#{top.list} #{top.item}" : top.list[top.item] || UNKNOWN
          names = { column => 0 }.merge(names)
          names[column] = 0
        end
        inside = top.source && top.query && !value ? nil : top.inside
        expression = Expression.new(names, inside, top.given.empty? && top.is != "CASE" ? 0 : top.number, value ? :brackets : :all)
        if top.at
          @expressions[top.at] = expression
        else
          top.at = @alike[[inside, expression.bracket, expression.sees, names.keys]] ||= (@expressions << expression).length - 1
        end
        top.places.each { |place| @places[place] = top.at }
      end

      def result
        around = []
        alike = {}
        columns = @expressions.each_with_index.map do |expression, at|
          around[at] = if expression.inside.nil? then {}
                       else # (what a bracket is in has a lower number, so it is known by now)
                         outer = @expressions[expression.inside].names
                         bracket = outer.value?(expression.bracket) ? expression.bracket : 0
                         alike[[expression.inside, bracket, expression.sees]] ||= around_of(around[expression.inside], outer, bracket, expression.sees)
                       end
          told((around[at].keys + expression.names.keys).uniq)
        end
        return by_number(columns) if @numbered
        @names.each_with_index.map { |name, place| [name, columns[@places[place]]] }
      end

      # The same with SQLite's numbers: the named ones first, then one for each number, which can stand in several places
      def by_number(columns)
        raise TooMuch if @highest > LONGEST
        named = []
        numbered = {}
        @names.each_with_index do |name, place|
          of_place = columns[@places[place]]
          next named << [name, of_place] if name
          into = numbered[@numbers[place]] ||= {} # (a number may stand in thousands of places)
          of_place.each { |column| into[column] = true }
        end
        named + (1..@highest).map { |number| [nil, numbered[number]&.keys || [UNKNOWN]] }
      end

      # The columns that an expression has from those around it: without what they have from its own bracket. In
      # (a = ? OR token = ?) the first value isn't the token.
      def around_of(around, names, bracket, sees)
        out = around.dup
        names.each { |name, from| add(out, name, 0) if (bracket.zero? || from != bracket) && (sees == :all || from != 0) }
        out
      end

      # The names as texts, those that came after the rows in their place, and what other names stand for
      def told(names)
        told = {}
        names.each do |name|
          name = @later[$1.to_i][$2.to_i] || UNKNOWN if name =~ /\A\0(\d+) (\d+)\z/
          told[name] = 0
        end
        return told.keys if @aliases.empty?
        all = told.keys
        at = -1
        while (name = all[at += 1])
          (@aliases[name.upcase] || {}).each_key do |one|
            next if told.key?(one)
            before = told.length
            add(told, one, 0)
            return told.keys if told.key?(UNKNOWN) && told.length >= MOST # (full: any more would say the same)
            all << told.keys.last if told.length > before
          end
        end
        told.keys
      end

      # INSERT [OR ...|IGNORE] INTO table [AS alias] [(columns)], then VALUES (...), (...), or SELECT ..., or SET column = ...
      def insert(at)
        i = at + 1
        if is?(i, "(")
          # Either MERGE's INSERT (columns) VALUES (...), or the function INSERT(...) or REPLACE(...)
          columns, i = names(i) || [[], i]
          return is?(i, "VALUES") ? rows(i + 1, columns) : at
        end
        i += 1 while @types[i] == :word && BEFORE_TABLE.include?(@upper[i])
        i += 1
        i += 2 while is?(i, ".") # schema.table
        i += 2 if is?(i, "AS")
        columns, i = names(i) || [[], i]
        top = @open.last
        top.query = true
        top.source = top.inside = nil # (WITH x AS (INSERT ...): the values are stored, whatever x is used for)
        # What may come first: OUTPUT (SQL Server), OVERRIDING ... VALUE (PostgreSQL)
        i += 1 while @types[i] && !is?(i + 1, "(") && %w[VALUES SELECT SET WITH (].none? { |one| is?(i, one) }
        return rows(i + 1, columns) if is?(i, "VALUES") || is?(i, "VALUE") # (MySQL has both)
        clause("")
        top.fresh = true
        top.into = columns
        i - 1
      end

      # Rows of values from token i on. columns: their columns, or the place in @later where these will be. The last token
      def rows(i, columns)
        clause("VALUES")
        depth = @open.length
        loop do
          i += 1 if is?(i, "ROW")
          return i - 1 unless is?(i, "(")
          push("VALUES", columns)
          i += 1
          while @types[i] && !(is?(i, ")") && @open.length == depth + 1)
            i = token(i) + 1
          end
          @broken ||= @types[i].nil?
          pop
          return i unless is?(i + 1, ",")
          i += 2
        end
      end

      # VALUES that aren't an INSERT's: (VALUES (?, ?)) AS source (id, token), and MySQL's VALUES(column)
      def values(i)
        return i if is?(i + 3, ")") && !%i[mark named].include?(@types[i + 2])
        top = @open.last
        return rows(i + 1, top.into) if top.into
        number = @later.length
        @later << []
        last = rows(i + 1, number)
        at = last + 1
        if is?(at, ")")
          at += is?(at + 1, "AS") ? 3 : 2
          if (found = names(at))
            @later[number], after = found
            pop
            return after - 1
          end
        end
        last
      end

      # [the names in the bracket at i, what comes after it]; nil when it isn't a list of names
      def names(i)
        return nil unless is?(i, "(")
        names = []
        item = 0
        i += 1
        while @types[i] && !is?(i, ")")
          if %i[word quoted].include?(@types[i]) && names[item].nil? then names[item] = @texts[i]
          elsif is?(i, ",") then item += 1
          else return nil
          end
          i += 1
        end
        [names, i + 1]
      end

      # Whether token i is this word or sign (not in quotes)
      def is?(i, text)
        i >= 0 && @upper[i] == text && @types[i] != :quoted && @types[i] != :text
      end
    end
  end
end
