# frozen_string_literal: true

module Lyn
  module Db
    # The query builder: Lyn::Db.table("posts").where("status", "published").order_by("id", :desc).get
    # Values are always bound; names are letters, digits and _ only, with a table before a dot ("posts.title").
    class Query
      MISSING = Object.new.freeze
      OPERATORS = ["=", "!=", "<>", "<", "<=", ">", ">=", "LIKE", "NOT LIKE", "IN", "NOT IN"].freeze
      COMPARISONS = %w[= != <> < <= > >=].freeze
      AGGREGATE = /\A\s*(COUNT|SUM|AVG|MIN|MAX)\s*\(\s*(\*|[\w.]+)\s*\)\s*\z/i

      # model: the Model class whose rows these are (its relations, for #with, and its soft-delete column)
      def initialize(conn, table, model: nil)
        @conn = conn
        @table = table
        @model = model
        @cols = ["*"]
        @joins = []
        @wheres = [] # [[:and | :or, sql], ...]
        @params = []
        @groups = []
        @havings = []
        @having_params = []
        @orders = []
        @limit_val = nil
        @offset_val = nil
        @eager = []
        @trashed = :without
      end

      def initialize_copy(other)
        super
        %i[@cols @joins @wheres @params @groups @havings @having_params @orders @eager].each do |iv|
          instance_variable_set(iv, instance_variable_get(iv).dup)
        end
      end

      # Columns: "title", "posts.title", "posts.*", "users.name AS author", "COUNT(*) AS n", "SUM(total) AS total"
      def select(*cols)
        @cols = cols.flatten.map(&:to_s)
        self
      end

      # where("status", "draft"), where("views", ">", 10), where("status" => "draft", "author" => "ada"), or a group
      # in parentheses: where { |q| q.where("a", 1).or_where("b", 2) }
      def where(col = MISSING, op_or_val = MISSING, val = MISSING, &group)
        add_where(:and, col, op_or_val, val, &group)
      end

      # The same forms, joined to what is before it with OR
      def or_where(col = MISSING, op_or_val = MISSING, val = MISSING, &group)
        add_where(:or, col, op_or_val, val, &group)
      end

      def where_in(col, values)
        where(col, "IN", values.to_a)
      end

      def where_not_in(col, values)
        where(col, "NOT IN", values.to_a)
      end

      def where_null(col)
        push_where(:and, "#{ident(col)} IS NULL")
      end

      def where_not_null(col)
        push_where(:and, "#{ident(col)} IS NOT NULL")
      end

      def or_where_null(col)
        push_where(:or, "#{ident(col)} IS NULL")
      end

      def or_where_not_null(col)
        push_where(:or, "#{ident(col)} IS NOT NULL")
      end

      # join("users", "users.id", "=", "posts.user_id")
      def join(table, left, op, right, type: "INNER")
        operator = op.to_s.strip
        raise Error, "Unsupported join operator #{op.to_s[0, 20].inspect}" unless COMPARISONS.include?(operator)
        kind = type.to_s.upcase
        raise Error, "Unsupported join type #{type.to_s[0, 20].inspect}" unless %w[INNER LEFT].include?(kind)
        @joins << "#{kind} JOIN #{@conn.quote_ident(table)} ON #{ident(left)} #{operator} #{ident(right)}"
        self
      end

      def left_join(table, left, op, right)
        join(table, left, op, right, type: "LEFT")
      end

      def group_by(*cols)
        @groups.concat(cols.flatten.map { |c| ident(c) })
        self
      end

      # having("COUNT(*)", ">", 2), or the alias of a selected aggregate: having("total", ">=", 100)
      def having(expr, op, val)
        operator = op.to_s.strip
        raise Error, "Unsupported having operator #{op.to_s[0, 20].inspect}" unless COMPARISONS.include?(operator)
        @havings << "#{expression(expr)} #{operator} ?"
        @having_params << val
        self
      end

      def order_by(col, dir = :asc)
        d = dir.to_s.upcase == "DESC" ? "DESC" : "ASC"
        @orders << "#{expression(col)} #{d}"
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

      # Keeps the rows it reads from changing until the surrounding transaction ends (SELECT ... FOR UPDATE).
      # SQLite needs nothing: Db.transaction already holds its one write lock there.
      def lock_for_update
        unless @conn.in_transaction?
          raise Error, "lock_for_update only holds inside Lyn::Db.connection.transaction { ... }"
        end
        @lock = @conn.dialect != :sqlite
        self
      end

      # Leaves these columns out of the rows get/first return (Model.query sets the model's hidden columns)
      def hide(*cols)
        @hidden = cols.flatten.map { |c| c.to_s.downcase }
        self
      end

      # A model's query also loads these relations, with one query each: Post.query.with(:user, "comments.author")
      def with(*relations)
        raise Error, "with needs a model's query (Post.query.with(:user)), not a table's" unless @model
        @eager.concat(relations.flatten.map(&:to_s))
        self
      end

      # For a model with soft_deletes: its deleted rows too, or only those
      def with_trashed
        @trashed = :with
        self
      end

      def only_trashed
        @trashed = :only
        self
      end

      def get
        rows = @conn.query(build_select_sql, all_params)
        @model.load_relations(rows, @eager) unless @eager.empty? || rows.empty?
        hide = hidden_names
        return rows if hide.empty?
        rows.map { |row| row.reject { |k, _| hide.include?(k.to_s.downcase) } }
      end

      def first
        dup.limit(1).get.first
      end

      # The values of one column; with key:, a hash of that column => value
      def pluck(col, key: nil)
        names = [col, key].compact.map { |c| c.to_s.split(".").last }
        names.each { |n| raise Error, "#{n} is a hidden column of #{@model || @table}" if Array(@hidden).include?(n.downcase) }
        q = dup
        q.select(*["#{col} AS lyn_value", ("#{key} AS lyn_key" if key)].compact)
        q.instance_variable_set(:@eager, [])
        rows = q.get
        key ? rows.to_h { |r| [r["lyn_key"], r["lyn_value"]] } : rows.map { |r| r["lyn_value"] }
      end

      # The number of matching rows; with group_by, the number of groups
      def count
        sql = if @groups.empty?
                "SELECT COUNT(*) AS cnt#{from_sql}"
              else
                "SELECT COUNT(*) AS cnt FROM (SELECT #{@havings.empty? ? '1 AS x' : select_list}#{from_sql}) lyn_groups"
              end
        row = @conn.query_one(sql, all_params)
        row ? row["cnt"].to_i : 0
      end

      def sum(col)
        aggregate("SUM", col) || 0
      end

      def avg(col)
        aggregate("AVG", col)
      end

      def min(col)
        aggregate("MIN", col)
      end

      def max(col)
        aggregate("MAX", col)
      end

      def exists?
        count > 0
      end

      # The new row's id (true when the database doesn't give one: a table without one, some native drivers, and
      # inside a transaction of the sqlite3 CLI driver)
      def insert(attrs)
        if attrs.empty?
          values = @conn.dialect == :mysql ? "() VALUES ()" : "DEFAULT VALUES"
          return @conn.insert("INSERT INTO #{@conn.quote_ident(@table)} #{values}", [])
        end
        cols = attrs.keys.map { |k| @conn.quote_ident(k) }.join(", ")
        qs = Array.new(attrs.size, "?").join(", ")
        @conn.insert("INSERT INTO #{@conn.quote_ident(@table)} (#{cols}) VALUES (#{qs})", attrs.values)
      end

      # Inserts a row (or several), or updates the one that has the same unique_by columns, in one statement. The
      # table needs a unique index on those columns. update: the columns to change (default: all the others).
      #   Db.table("settings").upsert({ "key" => "theme", "value" => "dark" }, unique_by: "key")
      def upsert(rows, unique_by:, update: nil)
        rows = [rows] if rows.is_a?(Hash)
        rows = rows.map { |r| r.transform_keys(&:to_s) }
        return 0 if rows.empty?
        keys = rows.first.keys
        raise Error, "upsert needs the same columns in every row" unless rows.all? { |r| r.keys.sort == keys.sort }
        unique = Array(unique_by).map(&:to_s)
        raise Error, "upsert needs the unique_by columns in every row" unless !unique.empty? && (unique - keys).empty?
        changed = (update.nil? ? keys - unique : Array(update).map(&:to_s)).map { |c| @conn.quote_ident(c) }
        one = "(#{Array.new(keys.length, '?').join(', ')})"
        sql = +"INSERT INTO #{@conn.quote_ident(@table)} (#{keys.map { |k| @conn.quote_ident(k) }.join(', ')}) " \
               "VALUES #{Array.new(rows.length, one).join(', ')}"
        uniq_sql = unique.map { |c| @conn.quote_ident(c) }
        sql << if @conn.dialect == :mysql
                 sets = changed.empty? ? ["#{uniq_sql.first} = #{uniq_sql.first}"] : changed.map { |c| "#{c} = VALUES(#{c})" }
                 " ON DUPLICATE KEY UPDATE #{sets.join(', ')}"
               elsif changed.empty?
                 " ON CONFLICT (#{uniq_sql.join(', ')}) DO NOTHING"
               else
                 " ON CONFLICT (#{uniq_sql.join(', ')}) DO UPDATE SET #{changed.map { |c| "#{c} = excluded.#{c}" }.join(', ')}"
               end
        @conn.execute(sql, rows.flat_map { |r| keys.map { |k| r[k] } })
        rows.length
      end

      def update(attrs)
        only_wheres!("update")
        return true if attrs.empty?
        @conn.execute(*update_sql(attrs))
      end

      def delete
        only_wheres!("delete")
        @conn.execute(*delete_sql)
      end

      # update and delete that return how many rows they changed (0 also when a trigger left the row out), or nil when the
      # connection can't say
      def update_count(attrs)
        only_wheres!("update_count")
        return nil if attrs.empty?
        @conn.change(*update_sql(attrs))
      end

      def delete_count
        only_wheres!("delete_count")
        @conn.change(*delete_sql)
      end

      # [sql, params] of the SELECT, to look at
      def to_sql
        [build_select_sql, all_params]
      end

      protected

      attr_reader :params

      def update_sql(attrs)
        sets = attrs.keys.map { |k| "#{@conn.quote_ident(k)} = ?" }.join(", ")
        ["UPDATE #{@conn.quote_ident(@table)} SET #{sets}#{where_sql}", attrs.values + @params]
      end

      def delete_sql
        ["DELETE FROM #{@conn.quote_ident(@table)}#{where_sql}", @params]
      end

      # The conditions without WHERE (nil when there are none), without the soft-delete scope
      def conditions
        return nil if @wheres.empty?
        @wheres.each_with_index.map { |(conj, sql), i| i.zero? ? sql : "#{conj == :or ? 'OR' : 'AND'} #{sql}" }.join(" ")
      end

      private

      def push_where(conj, sql, *values)
        @wheres << [conj, sql]
        @params.concat(values)
        self
      end

      def add_where(conj, col, op_or_val, val, &group)
        if group
          raise ArgumentError, "where takes a column or a block, not both" unless col.equal?(MISSING)
          inner = Query.new(@conn, @table)
          group.call(inner)
          sql = inner.conditions
          return sql ? push_where(conj, "(#{sql})", *inner.params) : self
        end
        if col.is_a?(Hash) && op_or_val.equal?(MISSING)
          return self if col.empty?
          return add_where(conj, MISSING, MISSING, MISSING) { |q| col.each { |k, v| v.is_a?(Array) ? q.where_in(k, v) : q.where(k, v) } }
        end
        raise ArgumentError, "where needs a column and a value" if col.equal?(MISSING) || op_or_val.equal?(MISSING)
        name = ident(col)
        if val.equal?(MISSING)
          return op_or_val.nil? ? push_where(conj, "#{name} IS NULL") : push_where(conj, "#{name} = ?", op_or_val)
        end
        op = op_or_val.to_s.strip.upcase.squeeze(" ")
        # An operator outside the list is a mistake (or input reaching the query), not "="
        raise Error, "Unsupported where operator #{op_or_val.to_s[0, 20].inspect}" unless OPERATORS.include?(op)
        if val.nil? && %w[= != <>].include?(op)
          push_where(conj, "#{name} #{op == '=' ? 'IS NULL' : 'IS NOT NULL'}")
        elsif ["IN", "NOT IN"].include?(op)
          values = val.is_a?(Array) ? val : [val]
          return push_where(conj, op == "IN" ? "1 = 0" : "1 = 1") if values.empty?
          push_where(conj, "#{name} #{op} (#{Array.new(values.length, '?').join(', ')})", *values)
        else
          push_where(conj, "#{name} #{op} ?", val)
        end
      end

      # A column name, with its table when it has one: "title", "posts.title", "posts.*"
      def ident(name)
        name.to_s.split(".").map { |part| part.strip == "*" ? "*" : @conn.quote_ident(part) }.join(".")
      end

      # A column, or COUNT(*) / SUM(col) / AVG / MIN / MAX
      def expression(expr)
        m = AGGREGATE.match(expr.to_s)
        m ? "#{m[1].upcase}(#{m[2] == '*' ? '*' : ident(m[2])})" : ident(expr)
      end

      def select_list
        @cols.map do |c|
          expr, name = c.split(/\s+AS\s+/i, 2)
          name ? "#{expression(expr)} AS #{@conn.quote_ident(name)}" : expression(c)
        end.join(", ")
      end

      # The hidden columns, and the names this query gives them (SELECT password_hash AS x)
      def hidden_names
        return [] if @hidden.nil? || @hidden.empty?
        @hidden + @cols.filter_map do |c|
          expr, name = c.split(/\s+AS\s+/i, 2)
          source = (AGGREGATE.match(expr.to_s) || [nil, nil, expr])[2].to_s.split(".").last.to_s.gsub(/[^A-Za-z0-9_]/, "").downcase
          name.gsub(/[^A-Za-z0-9_]/, "").downcase if name && @hidden.include?(source)
        end
      end

      def where_sql
        own = conditions
        col = @model&.soft_delete_column
        scope = if col && @trashed != :with
                  name = @joins.empty? ? @conn.quote_ident(col) : ident("#{@table}.#{col}")
                  "#{name} IS #{@trashed == :only ? 'NOT ' : ''}NULL"
                end
        # In parentheses: `a OR b AND deleted_at IS NULL` would let deleted rows through
        own = "(#{own})" if own && scope && @wheres.any? { |conj, _| conj == :or }
        both = [own, scope].compact
        both.empty? ? "" : " WHERE #{both.join(' AND ')}"
      end

      def from_sql
        sql = +" FROM #{@conn.quote_ident(@table)}"
        @joins.each { |j| sql << " #{j}" }
        sql << where_sql
        sql << " GROUP BY #{@groups.join(', ')}" unless @groups.empty?
        sql << " HAVING #{@havings.join(' AND ')}" unless @havings.empty?
        sql
      end

      def all_params
        @params + @having_params
      end

      def build_select_sql
        sql = +"SELECT #{select_list}#{from_sql}"
        sql << " ORDER BY #{@orders.join(', ')}" unless @orders.empty?
        # SQLite and MySQL take OFFSET only after a LIMIT: one that keeps every row
        limit = @limit_val
        limit ||= { sqlite: -1, mysql: 18_446_744_073_709_551_615 }[@conn.dialect] if @offset_val
        sql << " LIMIT #{limit}" if limit
        sql << " OFFSET #{@offset_val}" if @offset_val
        sql << " FOR UPDATE" if @lock
        sql
      end

      def aggregate(function, col)
        q = dup.select("#{function}(#{col}) AS lyn_agg")
        raise Error, "#{function.downcase} needs a column name" unless AGGREGATE.match?("#{function}(#{col})")
        %i[@orders @eager].each { |iv| q.instance_variable_set(iv, []) }
        %i[@limit_val @offset_val @hidden].each { |iv| q.instance_variable_set(iv, nil) }
        row = q.get.first
        row && row["lyn_agg"]
      end

      # A join, group, limit or offset would be left out of an UPDATE or DELETE, which then changes too many rows
      def only_wheres!(what)
        extra = { "join" => @joins, "group_by" => @groups, "having" => @havings, "limit" => [@limit_val].compact, "offset" => [@offset_val].compact }
        name, = extra.find { |_, v| !v.empty? }
        raise Error, "#{what} can't follow #{name}: pick the rows with where (for example by id)" if name
      end
    end
  end
end
