# frozen_string_literal: true

module Lyn
  module Db
    # The schema builder: tables written once, in Ruby, for SQLite, PostgreSQL and MySQL/MariaDB.
    #
    #   schema.create("notes") do |t|
    #     t.id
    #     t.foreign_id("user_id").constrained.cascade_on_delete
    #     t.string("title", 140)
    #     t.boolean("done").default(false)
    #     t.timestamps
    #   end
    class Schema
      attr_reader :db

      def initialize(conn = Db.connection)
        @db = conn
      end

      def create(table)
        t = Blueprint.new(@db, table)
        yield t
        parts = t.columns.map(&:to_sql) + t.columns.select(&:reference).map { |c| "FOREIGN KEY (#{@db.quote_ident(c.name)}) #{c.references_sql}" }
        @db.execute("CREATE TABLE #{@db.quote_ident(table)} (\n  #{parts.join(",\n  ")}\n)")
        t.index_statements.each { |sql| @db.execute(sql) }
        true
      end

      # Adds and drops columns and indexes of a table that exists
      def table(table)
        t = Blueprint.new(@db, table, altering: true)
        yield t
        name = @db.quote_ident(table)
        t.columns.each do |c|
          # (SQLite can't add a UNIQUE column: a unique index does the same)
          t.unique(c.name) if c.take_unique!
          ref = c.reference ? " #{c.references_sql}" : ""
          @db.execute("ALTER TABLE #{name} ADD COLUMN #{c.to_sql}#{ref}")
        end
        t.index_statements.each { |sql| @db.execute(sql) }
        t.dropped.each { |c| @db.execute("ALTER TABLE #{name} DROP COLUMN #{@db.quote_ident(c)}") }
        true
      end

      def drop(table)
        @db.execute("DROP TABLE #{@db.quote_ident(table)}")
      end

      def drop_if_exists(table)
        @db.execute("DROP TABLE IF EXISTS #{@db.quote_ident(table)}")
      end

      def rename(from, to)
        @db.execute("ALTER TABLE #{@db.quote_ident(from)} RENAME TO #{@db.quote_ident(to)}")
      end

      def table?(name)
        @db.table_exists?(name)
      end

      def column?(table, column)
        @db.columns(table).include?(column.to_s)
      end

      # SQL of your own, for what the builder has no word for
      def raw(sql, params = [])
        @db.execute(sql, params)
      end

      # What a schema.create / schema.table block describes
      class Blueprint
        attr_reader :columns, :dropped

        def initialize(conn, table, altering: false)
          @conn = conn
          @altering = altering
          @table = table.to_s
          @columns = []
          @indexes = []
          @dropped = []
        end

        def id(name = "id")
          add(:id, name)
        end

        def string(name, length = 255)
          add(:string, name, length.to_i)
        end

        def decimal(name, precision = 10, scale = 2)
          add(:decimal, name, precision.to_i, scale.to_i)
        end

        %i[text integer big_integer float boolean date datetime json foreign_id].each do |kind|
          define_method(kind) { |name| add(kind, name) }
        end
        alias timestamp datetime

        # created_at and updated_at; created_at is set by the database when a row doesn't
        def timestamps
          created = datetime("created_at")
          # (SQLite can't add a column whose default is the current time to a table that exists)
          @altering && @conn.dialect == :sqlite ? created.nullable : created.default(:now)
          datetime("updated_at").nullable
          self
        end

        # deleted_at, for a model with `soft_deletes`
        def soft_deletes
          datetime("deleted_at").nullable
        end

        def index(*cols)
          @indexes << [cols.flatten.map(&:to_s), false]
          self
        end

        def unique(*cols)
          @indexes << [cols.flatten.map(&:to_s), true]
          self
        end

        def drop_column(*names)
          @dropped.concat(names.flatten.map(&:to_s))
          self
        end

        def index_statements
          all = @indexes + @columns.select(&:indexed).map { |c| [[c.name], false] }
          all.map do |cols, uniq|
            name = @conn.quote_ident("#{@table}_#{cols.join('_')}_#{uniq ? 'unique' : 'index'}")
            "CREATE #{uniq ? 'UNIQUE ' : ''}INDEX #{name} ON #{@conn.quote_ident(@table)} " \
              "(#{cols.map { |c| @conn.quote_ident(c) }.join(', ')})"
          end
        end

        private

        def add(kind, name, *args)
          @columns << Column.new(@conn, kind, name.to_s, args)
          @columns.last
        end
      end

      # One column: its type, and the modifiers chained after it
      class Column
        TYPES = {
          id: { sqlite: "INTEGER PRIMARY KEY AUTOINCREMENT", postgres: "BIGSERIAL PRIMARY KEY",
                mysql: "BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY" },
          string: { all: "VARCHAR(%d)" },
          text: { all: "TEXT" },
          integer: { mysql: "INT", all: "INTEGER" },
          big_integer: { sqlite: "INTEGER", all: "BIGINT" },
          foreign_id: { sqlite: "INTEGER", mysql: "BIGINT UNSIGNED", all: "BIGINT" },
          float: { sqlite: "REAL", mysql: "DOUBLE", all: "DOUBLE PRECISION" },
          decimal: { sqlite: "NUMERIC(%d,%d)", all: "DECIMAL(%d,%d)" },
          boolean: { mysql: "TINYINT(1)", all: "BOOLEAN" },
          date: { all: "DATE" },
          datetime: { postgres: "TIMESTAMP", all: "DATETIME" },
          json: { sqlite: "TEXT", postgres: "JSONB", all: "JSON" }
        }.freeze
        ON_DELETE = ["CASCADE", "SET NULL", "RESTRICT", "NO ACTION"].freeze

        attr_reader :name, :kind, :reference, :indexed

        def initialize(conn, kind, name, args)
          @conn = conn
          @kind = kind
          @name = name
          @args = args
        end

        def nullable(on = true)
          @nullable = on
          self
        end

        # A value, or :now (the time the row is written)
        def default(value)
          @default = [value]
          self
        end

        def unique
          @unique = true
          self
        end

        def index
          @indexed = true
          self
        end

        def references(table, column = "id")
          @reference = [table.to_s, column.to_s]
          self
        end

        # foreign_id("user_id").constrained: references users (id), the table named from the column
        def constrained(table = nil, column = "id")
          references(table || Db.plural(@name.delete_suffix("_id")), column)
        end

        def on_delete(what)
          action = what.to_s.upcase.tr("_", " ")
          raise Error, "on_delete takes #{ON_DELETE.join(', ')}, not #{what.inspect}" unless ON_DELETE.include?(action)
          @on_delete = action
          self
        end

        def cascade_on_delete
          on_delete("CASCADE")
        end

        def null_on_delete
          on_delete("SET NULL")
        end

        def take_unique!
          was = @unique
          @unique = false
          was
        end

        def to_sql
          types = TYPES.fetch(@kind)
          sql = +"#{@conn.quote_ident(@name)} #{format(types[@conn.dialect] || types[:all], *@args)}"
          return sql if @kind == :id
          sql << (@nullable ? " NULL" : " NOT NULL")
          sql << " DEFAULT #{literal(@default.first)}" if @default
          sql << " UNIQUE" if @unique
          sql
        end

        def references_sql
          table, column = @reference
          sql = "REFERENCES #{@conn.quote_ident(table)} (#{@conn.quote_ident(column)})"
          @on_delete ? "#{sql} ON DELETE #{@on_delete}" : sql
        end

        private

        def literal(value)
          case value
          when nil then "NULL"
          when :now then "CURRENT_TIMESTAMP"
          when true, false
            return value ? "TRUE" : "FALSE" if @conn.dialect == :postgres
            value ? "1" : "0"
          when Integer, Float then value.to_s
          else
            text = value.to_s
            raise Error, "Cannot use a string containing a NUL byte as a default" if text.include?("\0")
            text = text.gsub("\\") { "\\\\" } if @conn.dialect == :mysql
            "'#{text.gsub("'", "''")}'"
          end
        end
      end
    end

    # A migration file's steps: Lyn::Db.migration { up { |schema, db| ... }; down { |schema, db| ... } }
    class Migration
      def initialize(&block)
        instance_eval(&block)
      end

      # Sets the step when given a block, else returns it
      def up(&block)
        block ? @up = block : @up
      end

      def down(&block)
        block ? @down = block : @down
      end
    end
  end
end
