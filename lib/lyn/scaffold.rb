# frozen_string_literal: true

require "fileutils"
require_relative "ui_registry"

module Lyn
  # `lynr make:crud Task`: writes a page that lists, searches, sorts, pages, creates, edits and deletes the rows of a
  # table, behind sign-in. Every name that goes into the code is checked to be a plain identifier, and labels are
  # written as Ruby string literals, so a table or a --fields list can't put code in the page.
  module Scaffold
    class Error < Lyn::Error; end

    TYPES = %w[string text integer float boolean email date datetime enum].freeze
    ALIASES = { "int" => "integer", "bool" => "boolean", "number" => "float", "decimal" => "float" }.freeze
    NAME = /\A[a-z_][a-z0-9_]*\z/
    COLUMN = /\A[A-Za-z_][A-Za-z0-9_]*\z/ # a column of a table that is there: fullName too
    # The longest name of a table or column (databases allow fewer), and the most fields that --fields can list
    MAX_NAME = 128
    MAX_FIELDS = 200
    AUTOMATIC = %w[id created_at updated_at deleted_at].freeze
    # What decides who may do what. A page made from a table leaves these columns out, as it does secrets (the names Lyn
    # Studio hides) and what a model calls hidden. --fields can name them.
    RIGHTS = /\Aroles?(?:_ids?)?\z|\A(?:is_)?(?:admin|staff|superuser)\z|permissions?\z/

    # exact: a decimal number, which goes to the database as it was typed. (A NOT NULL column with a default is required
    # too: a field left empty would be a NULL)
    Field = Struct.new(:name, :type, :required, :options, :exact, keyword_init: true) do
      def label
        name.gsub(/([a-z\d])([A-Z])/, '\1_\2').split("_").reject(&:empty?).map(&:capitalize).join(" ")
      end
    end

    # id: how a new row gets its id (see id_of). left_out: the table's columns that the page leaves out, needed: those of
    # them that a new row can't do without
    # file: the page's name in the pages folder, without its extension
    Crud = Struct.new(:model, :table, :id, :fields, :component, :title, :noun, :list_fn, :save_fn, :delete_fn, :file, :route, :left_out, :needed, keyword_init: true)

    class << self
      # "title:string,price:float:nullable,status:enum(open|closed)" => [Field, ...]
      def parse_fields(spec)
        fields = spec.to_s.split(",").map(&:strip).reject(&:empty?).map do |part|
          name, type, flag, extra = part.split(":").map(&:strip)
          type = "string" if type.nil? || type.empty?
          raise Error, "Field '#{part}' has too many parts: name:type or name:type:nullable" if extra
          raise Error, "Field name '#{name}' must be lowercase letters, digits and _" unless name.to_s.match?(NAME)
          raise Error, "'#{name}' is set by Lyn: leave it out" if AUTOMATIC.include?(name)
          raise Error, "Unknown option '#{flag}' of #{name}: only nullable" unless flag.nil? || flag == "nullable"
          options = nil
          if (m = type.match(/\Aenum\((.*)\)\z/))
            options = m[1].split("|").map(&:strip)
            unless options.any? && options.all? { |o| o.match?(/\A[\p{L}\p{N} _.-]+\z/) }
              raise Error, "enum options are letters, digits, spaces, _ . and -, separated by |: status:enum(open|closed)"
            end
            type = "enum"
          end
          type = ALIASES.fetch(type, type)
          raise Error, "Unknown type '#{type}' of #{name}: #{TYPES.join(', ')}" unless TYPES.include?(type)
          raise Error, "#{name} needs its options: #{name}:enum(open|closed)" if type == "enum" && options.nil?
          Field.new(name: name, type: type, required: flag.nil? && type != "boolean", options: options)
        end
        long = fields.map(&:name).find { |n| n.length > MAX_NAME }
        raise Error, "A field name of #{long.length} characters: #{MAX_NAME} is the most" if long
        raise Error, "A page for #{fields.length} fields: #{MAX_FIELDS} is the most" if fields.length > MAX_FIELDS
        twice = fields.map(&:name).tally.find { |_, n| n > 1 }
        raise Error, "Field #{twice.first} is listed twice" if twice
        fields
      end

      # [fields, names left out, those of them that a new row needs] of a table's columns
      def read_fields(conn, table, hidden: [])
        infos = column_infos(conn, table).reject { |c| AUTOMATIC.include?(c[:name]) }
        kept, left = infos.partition { |c| c[:name].match?(COLUMN) && !private_column?(c[:name], hidden) && !c[:sql].match?(/blob|binary|bytea/i) }
        fields = kept.map { |c| Field.new(name: c[:name], type: type_of(c[:sql], c[:name]), required: c[:not_null] && type_of(c[:sql], c[:name]) != "boolean", exact: c[:sql].match?(/dec|numeric/i)) }
        [fields, left.map { |c| c[:name] }, left.select { |c| c[:required] }.map { |c| c[:name] }]
      end

      def private_column?(name, hidden = [])
        hidden.include?(name.downcase) || Studio::Mask.secret_column?(name) || snake(name).match?(RIGHTS)
      end

      # The comment of a page that says what it leaves out. (A column's name can hold anything: only what is safe in a
      # comment is written.)
      def left_out_note(crud)
        return "" if Array(crud.left_out).empty?
        safe = ->(names) { names.map { |n| n.match?(COLUMN) ? n : n.dump }.join(", ") }
        note = "# Left out, as they hold secrets, rights or no text: #{safe.call(crud.left_out)}.\n"
        note += "# A new row needs a value for #{safe.call(crud.needed)}: set it in #{crud.save_fn}().\n" if Array(crud.needed).any?
        note
      end

      # Writes the page (and, for a new table, its migration, run now): what lynr make:crud and Studio's CRUD generator
      # do. model: a model's name (Task, BlogPost), or the name of a table that is there, which is used as it is.
      # table_names: a lowercase name is a table's also when there is none yet (Studio's form). fields: the --fields
      # text or nil (then the table's columns). guard: "auth" (who is signed in), auth "ability", "" (everybody), or nil: who
      # is signed in, and for the table of the accounts, admins. accounts_open: false keeps that table for them with "" and
      # "auth" too. virtual: a page that shows every
      # row in a VirtualList (10,000+ rows) and adds new ones, instead of pages of 15 with edit and delete. Nothing is
      # left behind when a step fails. Returns {path:, component:, table:, route:, mode:, migration:, left_out:, guard:}.
      def generate(project, model, **options)
        LOCK.synchronize { write_crud(project, model.to_s.strip, **options) } # (of two at once, one says that the page exists)
      end

      LOCK = Mutex.new
      private_constant :LOCK

      def migration_code(table, columns = [])
        lines = ["t.id", *columns, "t.timestamps"].map { |l| "      #{l}\n" }.join
        "Lyn::Db.migration do\n  up do |schema|\n    schema.create(\"#{table}\") do |t|\n#{lines}    end\n  end\n\n" \
          "  down { |schema| schema.drop(\"#{table}\") }\nend\n"
      end

      # The VirtualList page: every row (up to 10,000) in a list that renders only the rows in view, and a form that adds one
      def virtual_page(crud, guard:)
        subs = {
          "TITLE" => crud.title, "TABLE" => crud.table, "MODEL" => crud.model, "NOUN" => crud.noun, "COMPONENT" => crud.component,
          "LIST" => crud.list_fn, "SAVE" => crud.save_fn, "ROUTE" => crud.route,
          "GUARD" => guard.empty? ? "" : "#{guard}\n",
          "COLUMNS" => ["\"id\"", *crud.fields.map { |f| f.name.dump }].join(", "),
          "LIST_COLUMNS" => [%({ "key" => "id", "label" => "#" }), *crud.fields.map { |f| %({ "key" => #{f.name.dump}, "label" => #{f.label.dump} }) }].join(", "),
          "RULES" => crud.fields.map { |f| "    #{f.name.dump} => #{rule(f).dump}" }.join(",\n"),
          "LABELS" => crud.fields.map { |f| "#{f.name.dump} => #{f.label.dump}" }.join(", "),
          "ROW" => crud.fields.map { |f| "    #{f.name.dump} => #{stored(f)}" }.join(",\n"),
          "BLANK" => crud.fields.map { |f| "#{f.name.dump} => #{f.type == 'boolean' ? 'false' : f.type == 'enum' && f.required ? f.options.first.dump : '""'}" }.join(", "),
          "INPUTS" => crud.fields.map { |f| input(f) }.join("\n"),
          "INSERT" => insert_code(crud, "  "), "LEFT_OUT" => left_out_note(crud)
        }
        VIRTUAL_TEMPLATE.gsub(/__([A-Z_]+?)__/) { subs.fetch(Regexp.last_match(1)) }
      end

      # What the page, its functions and its file are called. one, many: snake_case names of a row and of all of them
      def names(one, many, table)
        Crud.new(model: camel(one), table: table, component: camel(many), title: many.tr("_", " ").capitalize, noun: one.tr("_", " "),
                 list_fn: "list_#{many}", save_fn: "save_#{one}", delete_fn: "delete_#{one}", file: many,
                 route: "/#{many.tr('_', '-')}")
      end

      # Lines for a schema.create block
      def migration_columns(fields)
        fields.map do |f|
          kind = { "email" => "string", "enum" => "string" }.fetch(f.type, f.type)
          line = %(t.#{kind}("#{f.name}"))
          line += ".default(false)" if f.type == "boolean"
          line += ".nullable" if !f.required && f.type != "boolean"
          line
        end
      end

      # The page's code. guard: the lines above each function ("auth", auth "ability", or nothing)
      def page(crud, guard:)
        text = crud.fields.select { |f| %w[string text email enum].include?(f.type) }
        columns = crud.fields.map { |f| f.name.dump }
        subs = {
          "TITLE" => crud.title, "TABLE" => crud.table, "MODEL" => crud.model, "NOUN" => crud.noun, "COMPONENT" => crud.component,
          "LIST" => crud.list_fn, "SAVE" => crud.save_fn, "DELETE" => crud.delete_fn,
          "GUARD" => guard.empty? ? "" : "#{guard}\n",
          "COLUMNS" => ["\"id\"", *columns].join(", "),
          "SEARCH" => search_code(text),
          "SEARCH_BOX" => text.empty? ? "" : SEARCH_BOX,
          "RULES" => crud.fields.map { |f| "    #{f.name.dump} => #{rule(f).dump}" }.join(",\n"),
          "LABELS" => crud.fields.map { |f| "#{f.name.dump} => #{f.label.dump}" }.join(", "),
          "ROW" => crud.fields.map { |f| "    #{f.name.dump} => #{stored(f)}" }.join(",\n"),
          "BLANK" => crud.fields.map { |f| "#{f.name.dump} => #{f.type == 'boolean' ? 'false' : f.type == 'enum' && f.required ? f.options.first.dump : '""'}" }.join(", "),
          "INPUTS" => crud.fields.map { |f| input(f) }.join("\n"),
          "HEADERS" => crud.fields.map { |f| header(f) }.join("\n"),
          "CELLS" => crud.fields.map { |f| cell(f) }.join("\n"),
          "SPAN" => (crud.fields.length + 1).to_s,
          "INSERT" => insert_code(crud, "    "), "LEFT_OUT" => left_out_note(crud),
          **(%i[text default].include?(crud.id) ? { "ID" => "id.to_s", "HAS_ID" => 'id.to_s != ""', "NONE" => '""', "EDITING" => 'editing != ""' }
                                                : { "ID" => "id", "HAS_ID" => "id != 0", "NONE" => "0", "EDITING" => "editing != 0" }),
          "WHOLE_ID" => %i[text default].include?(crud.id) ? "" : WHOLE_ID.gsub("NOUN", crud.noun)
        }
        TEMPLATE.gsub(/__([A-Z_]+?)__/) { subs.fetch(Regexp.last_match(1)) }
      end

      private

      def write_crud(project, model, fields: nil, guard: nil, accounts_open: true, force: false, virtual: false, table_names: false)
        # (the name is in the page dozens of times)
        raise Error, "A model or table name of #{model.length} characters: #{MAX_NAME} is the most" if model.length > MAX_NAME
        fields = fields.to_s.strip.empty? ? nil : parse_fields(fields)
        connected = Db.connected?
        crud = crud_of(model, connected ? Db.connection.tables.map(&:to_s) : [], table_names)
        raise Error, "Connect a database first (\"database\" in lyn.json, or Lyn::Db.connect in the bootstrap)" unless connected
        pages = project.config.pages_path
        raise Error, "This app has no pages folder (\"pages\" in lyn.json)" unless pages
        crud = own_name(crud, project, pages)
        accounts = ["users", Auth.table_name.downcase].include?(crud.table.downcase)
        guard = 'auth "admin"' if accounts && (guard.nil? || (!accounts_open && ["", "auth"].include?(guard)))
        guard ||= "auth"
        path = page_file(project, pages, crud)
        raise Error, "#{path} exists already: pass --force to replace it" if File.exist?(path) && !force
        raise Error, "#{path} is a symbolic link; not writing through it" if File.symlink?(path)
        taken = project.compiled_files.reject { |file, _| file == path }.values.flat_map(&:functions)
                       .select(&:called_from_handlers).map(&:name)
        clash = [crud.list_fn, crud.save_fn, crud.delete_fn] & taken
        raise Error, "#{clash.first}() is a server function of another page already: rename it first" if clash.any?

        crud.id = Db.table_exists?(crud.table) ? id_of(crud.table) : :auto
        crud.fields, crud.left_out, crud.needed = fields_of(crud.table, fields, hidden_of(model), project.config.migrations_path)
        code = virtual ? virtual_page(crud, guard: guard) : page(crud, guard: guard)
        Compiler::FileCompiler.compile_source(code, file: path) # never leave a page that doesn't compile
        before = File.file?(path) ? File.binread(path) : nil
        made = []
        begin
          UiKit.write_new(path, code, force)
          made << path unless before
          if virtual && (kit = virtual_list(project))
            made << kit
          end
          made << (migration = create_table(project, crud.table, crud.fields)) unless Db.table_exists?(crud.table)
        rescue StandardError, ScriptError => e
          made.compact.each { |file| FileUtils.rm_f(file) }
          File.binwrite(path, before) if before
          raise e if e.is_a?(Error)
          raise Error, e.message
        end
        { path: path, component: crud.component, table: crud.table, route: crud.route,
          mode: virtual ? "VirtualList" : "Paginated table", migration: migration, left_out: crud.left_out, guard: guard }
      end

      def crud_of(text, tables, table_names)
        if tables.include?(text)
          many = snake(text)
          raise Error, "make:crud can't name a page after the table '#{text}'" unless many.match?(NAME)
          # (Lyn::Db.table leaves other characters out of a name, and would read another table)
          raise Error, "Lyn::Db.table can't name the table '#{text}': letters, digits and _ only" unless text.match?(/\A[A-Za-z0-9_]+\z/)
          return names(Db.singular(many), many, text)
        end
        if text.match?(/\A[A-Z][A-Za-z0-9]*\z/)
          one = snake(text)
          many = Db.plural(one)
          return names(one, many, model_table(text) || [many, one, text].find { |t| tables.include?(t) } || many)
        end
        unless table_names && text.match?(/\A[a-z][a-z0-9_]*\z/)
          raise Error, "Model name '#{text}' must be CamelCase letters and digits, e.g. Task or BlogPost" \
                       "#{', or the name of a table' if table_names || tables.any?}"
        end
        names(Db.singular(text), text, text)
      end

      # The table a model class of the app says it has
      def model_table(name)
        model_class(name)&.table_name&.to_s
      end

      # The columns that a model class of the app never gives away
      def hidden_of(name)
        Array(model_class(name)&.hidden).map { |c| c.to_s.downcase }
      end

      def model_class(name)
        return nil unless name.match?(/\A[A-Z][A-Za-z0-9]*\z/) && Object.const_defined?(name)
        model = Object.const_get(name)
        model if model.is_a?(Class) && model < Db::Model
      end

      # A page of its own when the usual name is a component of another file (or one with a meaning, such as Layout)
      def own_name(crud, project, pages)
        other = project.components[crud.component]
        return crud unless RESERVED.include?(crud.component) || (other && other[:file] != page_file(project, pages, crud))
        many = crud.file
        crud.component = "#{crud.component}Page"
        crud.file = "#{many}_page"
        crud.route = "/#{many.tr('_', '-')}-page"
        crud
      end

      def page_file(project, pages, crud)
        SourceFile.target(pages, crud.file, project.config.extension)
      end

      RESERVED = %w[Layout NotFound Index].freeze
      private_constant :RESERVED

      # The lines that insert a row, for each way it gets an id
      def insert_code(crud, indent)
        insert = %(Db.table("#{crud.table}").insert)
        refused = %( or raise Lyn::RpcError.new("The database didn't take the #{crud.noun}", 422))
        lines = case crud.id
                when :auto then ["#{insert}(row)#{refused}"]
                when :default then ["#{insert}(row)#{refused}", "true"]
                when :number
                  ["# (the table doesn't number its rows by itself)", %(new_id = Db.table("#{crud.table}").max("id").to_i + 1),
                   %(#{insert}({ "id" => new_id }.merge(row))#{refused}), "new_id"]
                else
                  ["# (its ids are text: write your own form of them here)", "new_id = SecureRandom.uuid",
                   %(#{insert}({ "id" => new_id }.merge(row))#{refused}), "new_id"]
                end
        lines.map { |line| "#{indent}#{line}" }.join("\n")
      end

      # How a new row of the table gets its id: :auto (the database numbers the rows), :number (whole numbers that
      # nobody counts), :default (text, with a default of the column's own) or :text
      def id_of(table)
        conn = Db.connection
        id = column_infos(conn, table).find { |c| c[:name] == "id" }
        raise Error, "The table #{table} has no id column: the page shows, changes and deletes rows by it" unless id
        key = conn.column_details(table).select { |c| c["pk"] }.map { |c| c["name"] }
        raise Error, "Rows of #{table} can have the same id (its key is #{key.join(', ')}): the page changes and deletes rows by it" if key.length > 1 && key.include?("id")
        case id[:sql]
        when /blob|binary|bytea/i then nil
        when /int|serial/i then return id[:default] || numbers_rows?(conn, table, id, key) ? :auto : :number
        when /char|text|clob|string|uuid/i then return id[:default] ? :default : :text
        end
        raise Error, "The id of #{table} is neither a whole number nor text (#{id[:sql].empty? ? 'it has no type' : id[:sql]}): the page needs one of them"
      end

      # SQLite does it only for a column that is exactly INTEGER PRIMARY KEY, in a table that isn't WITHOUT ROWID
      def numbers_rows?(conn, table, id, key)
        return true unless conn.dialect == :sqlite
        made = conn.query("SELECT sql FROM sqlite_master WHERE type = 'table' AND lower(name) = lower(?)", [table]).first
        id[:sql].casecmp?("INTEGER") && key == ["id"] && !made.to_h["sql"].to_s[/\)[^)]*\z/].to_s.match?(/\bWITHOUT\s+ROWID\b/i)
      end

      # [fields, columns left out, those a new row needs]
      def fields_of(table, fields, hidden, migrations)
        unless Db.table_exists?(table)
          if (waiting = migration_of(table, migrations))
            raise Error, "#{waiting} makes the table #{table}, and hasn't run yet: run it first (lynr migrate)"
          end
          raise Error, "There is no table #{table}: say what it holds with --fields (Studio: Fields), e.g. title:string,done:boolean" unless fields
          return [fields, [], []]
        end
        left_out = needed = []
        if fields
          missing = fields.map(&:name) - Db.columns(table)
          raise Error, "The table #{table} has no column #{missing.first}" if missing.any?
        else
          fields, left_out, needed = read_fields(Db.connection, table, hidden: hidden)
        end
        raise Error, "#{table} has no columns to show: name them with --fields" if fields.empty?
        [fields, left_out, needed]
      end

      # The migration that would make a table, when there is one
      def migration_of(table, folder)
        making = /\bcreate(?:_table)?\b[\s("':]*#{Regexp.escape(table)}\b|\bcreate\s+table\s+(?:if\s+not\s+exists\s+)?["`\[]?#{Regexp.escape(table)}\b/i
        Dir.glob("*.{rb,sql}", base: folder).sort.find { |file| making.match?(Studio::Text.utf8(File.binread(File.join(folder, file)))) }
      end

      # The kit's VirtualList, copied into the app unless it has one: the file written, or nil
      def virtual_list(project)
        kit = SourceFile.target(project.config.components_path, "virtual_list", project.config.extension)
        return nil if File.exist?(kit) || project.components.key?("VirtualList")
        UiKit.write_new(kit, File.read(File.join(UiKit::DIR, "VirtualList.lynr"), encoding: "UTF-8"), false)
        kit
      end

      # Writes the migration that creates the table and runs it: its path
      def create_table(project, table, fields)
        dir = project.config.migrations_path
        FileUtils.mkdir_p(dir)
        file = File.join(dir, "#{Db::Migrator.new_stamp(dir)}_create_#{table}.rb")
        File.open(file, File::WRONLY | File::CREAT | File::EXCL) { |f| f.write(migration_code(table, migration_columns(fields))) }
        name = File.basename(file, ".rb")
        _, up, = Db::Migrator.files(dir).find { |n, _, _| n == name }
        Db::Migrator.new.run([[name, up]], dir: dir)
        file
      rescue StandardError, ScriptError
        FileUtils.rm_f(file) if name
        raise
      end

      def snake(text)
        text.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
      end

      def camel(text)
        text.split("_").map(&:capitalize).join
      end

      # [{ name:, sql: type, required:, default: }], for SQLite and ActiveRecord connections. default: whether it has one
      def column_infos(conn, table)
        if conn.native.respond_to?(:columns)
          return conn.native.columns(table).map do |c|
            default = !c.default.nil? || !!(c.respond_to?(:default_function) && c.default_function)
            { name: c.name.to_s, sql: c.type.to_s, not_null: !c.null, required: !c.null && !default, default: default }
          end
        end
        conn.query("PRAGMA table_info(#{conn.quote_name(table)})").map do |c|
          { name: c["name"].to_s, sql: c["type"].to_s, not_null: c["notnull"].to_i == 1, required: c["notnull"].to_i == 1 && c["dflt_value"].nil?,
            default: !c["dflt_value"].nil? }
        end
      end

      def type_of(sql, name)
        case sql.downcase
        when /bool|tinyint\(1\)/ then "boolean"
        when /int/ then "integer"
        when /real|floa|doub|dec|numeric/ then "float"
        when /datetime|timestamp/ then "datetime"
        when /date/ then "date"
        when /text|clob/ then name.match?(/desc|note|body|content|bio|summary|comment|message|detail/) ? "text" : "string"
        else name == "email" ? "email" : "string"
        end
      end

      def rule(field)
        rules = [field.required ? "required" : "nullable"]
        rules << { "integer" => "integer", "float" => "numeric", "email" => "email", "boolean" => "boolean" }[field.type]
        rules << "min:-9223372036854775808" << "max:9223372036854775807" if field.type == "integer" # (a database stores no larger ones)
        rules << "in:#{field.options.join(',')}" if field.options && field.required
        rules << { "string" => "max:255", "email" => "max:255", "text" => "max:20000" }[field.type]
        rules.compact.join("|")
      end

      # How the checked value is written to the table
      def stored(field)
        value = "clean[#{field.name.dump}]"
        case field.type
        when "boolean" then "[true, 1, \"1\", \"true\"].include?(#{value})"
        when "integer" then field.required ? "#{value}.to_i" : "#{value}.to_s.empty? ? nil : #{value}.to_i"
        when "float"
          return field.required ? "#{value}.to_s.strip" : "#{value}.to_s.strip.empty? ? nil : #{value}.to_s.strip" if field.exact
          field.required ? "#{value}.to_f" : "#{value}.to_s.empty? ? nil : #{value}.to_f"
        when "string", "text" # (the spaces around it are the writer's)
          field.required ? "#{value}.to_s" : "#{value}.to_s.strip.empty? ? nil : #{value}.to_s"
        else field.required ? "#{value}.to_s.strip" : "#{value}.to_s.strip.empty? ? nil : #{value}.to_s.strip"
        end
      end

      def search_code(fields)
        return "" if fields.empty?
        tests = fields.each_with_index.map { |f, i| "q.#{i.zero? ? 'where' : 'or_where'}(#{f.name.dump}, \"LIKE\", like)" }
        <<~RUBY.gsub(/^/, "  ")
          like = "%\#{search.to_s.strip}%"
          unless like == "%%"
            rows = rows.where do |q|
          #{tests.map { |t| "    #{t}" }.join("\n")}
            end
          end
        RUBY
      end

      def input(field)
        key = field.name.dump
        set = ->(event, value) { "on#{event}={->(e) { draft = draft.merge({ #{key} => #{value} }) }}" }
        control = case field.type
                  when "boolean"
                    %(<input type="checkbox" name=#{key} checked={draft[#{key}]} #{set.call('Change', 'e.target.checked')} />)
                  when "text"
                    %(<textarea name=#{key} rows="4" value={draft[#{key}]} #{set.call('Input', 'e.target.value')}></textarea>)
                  when "enum"
                    options = field.options.map { |o| "<option value=#{o.dump}>#{o}</option>" }
                    options.unshift('<option value="">-</option>') unless field.required
                    %(<select name=#{key} value={draft[#{key}]} #{set.call('Change', 'e.target.value')}>#{options.join}</select>)
                  else
                    type = { "integer" => "number", "float" => "number", "email" => "email", "date" => "date", "datetime" => "datetime-local" }.fetch(field.type, "text")
                    step = field.type == "float" ? ' step="any"' : ""
                    %(<input type="#{type}"#{step} name=#{key} value={draft[#{key}]} #{set.call('Input', 'e.target.value')} />)
                  end
        "            <label>#{field.label}#{field.required ? ' *' : ''} #{control}</label>"
      end

      def header(field)
        %(              <th><button class="sort" onClick={-> { dir = sort == #{field.name.dump} && dir == "asc" ? "desc" : "asc"; sort = #{field.name.dump}; reload.call(1) }}>) +
          %(#{field.label}{sort == #{field.name.dump} ? (dir == "asc" ? " \\u25B2" : " \\u25BC") : ""}</button></th>)
      end

      def cell(field)
        value = "row[#{field.name.dump}]"
        field.type == "boolean" ? %(                <td>{#{value} && #{value} != 0 ? "Yes" : "No"}</td>) : "                <td>{#{value}}</td>"
      end
    end

    # Of an id that comes from the browser: text when it is a large one, and never "12abc" or 1.5 for another row's
    WHOLE_ID = <<-'RUBY'
  id = Integer(id.to_s, 10, exception: false)
  raise Lyn::RpcError.new("This NOUN isn't there any more", 404) unless id && id.abs < 2**63
    RUBY

    SEARCH_BOX = %(\n            <input type="search" placeholder="Search" value={search} onInput={->(e) { search = e.target.value; reload.call(1) }} />)

    VIRTUAL_TEMPLATE = <<~'LYNR'
      # __TITLE__: every row of the __TABLE__ table in a VirtualList (only the rows in view are in the page), and a form
      # that adds one. Written by `lynr make:crud __MODEL__ --virtual`. It is your file now: change it as you like.
      __LEFT_OUT__
      # The rows, newest first (up to 10,000). Only the page below reads them, so its guard is theirs
      def __LIST__
        rows = Db.table("__TABLE__").select(__COLUMNS__).order_by("id", :desc).limit(10_000).get
        # (a browser rounds whole numbers from 2 ** 53 on: they are sent as text)
        rows.map { |row| row.transform_values { |value| value.is_a?(Integer) && value.abs >= 2**53 ? value.to_s : value } }
      end

      # Server function: checks the form, then inserts a row. Only the columns named here are written.
      __GUARD__rate_limit max: 60, per: 60
      def __SAVE__(input)
        clean = validate(input, {
      __RULES__
        })
        row = {
      __ROW__
        }
      __INSERT__
      end

      __GUARD__def __COMPONENT__
        Page.title("__TITLE__")
        rows = __LIST__()
        blank = state({ __BLANK__ })
        draft = state(nil)
        problems = state([])

        save = ->(e) do
          e.preventDefault()
          problems = []
          __SAVE__(draft)
          draft = nil
          navigate("__ROUTE__")
        rescue Lyn::RpcError => err
          labels = { __LABELS__ }
          errors = err.data ? err.data["errors"] : nil
          problems = errors ? errors.keys.map { |k| "#{labels[k]} #{errors[k].join(", ")}" } : [err.message]
        end

        return (
          <section style="max-width:1040px;margin:24px auto;padding:20px;font:14px/1.5 system-ui,sans-serif">
            <header style="display:flex;gap:10px;align-items:center;margin-bottom:14px">
              <h1 style="margin:0 auto 0 0;font-size:20px">__TITLE__</h1>
              <button onClick={-> { problems = []; draft = blank }}>New __NOUN__</button>
            </header>
            {draft ? (
              <form onSubmit={save} style="display:grid;gap:10px;padding:14px;margin-bottom:14px;background:#f8fafc;border-radius:8px">
                {problems.map { |p| <p key={p} style="color:#b91c1c;margin:0">{p}</p> }}
      __INPUTS__
                <div>
                  <button type="submit">Save</button>
                  <button type="button" onClick={-> { draft = nil }}>Cancel</button>
                </div>
              </form>
            ) : nil}
            <VirtualList rows={rows} columns={[__LIST_COLUMNS__]} height={520} />
          </section>
        )
      end
    LYNR

    TEMPLATE = <<~'LYNR'
      # __TITLE__: list, create, edit and delete the rows of the __TABLE__ table.
      # Written by `lynr make:crud __MODEL__`. It is your file now: change it as you like.
      __LEFT_OUT__
      # Server function: one page of rows. Its arguments come from the browser, so sort is checked against the columns.
      __GUARD__def __LIST__(search = "", sort = "id", dir = "desc", page = 1)
        per_page = 15
        rows = Db.table("__TABLE__")
        # Only someone's own rows? rows = rows.where("user_id", Lyn::Auth.current_user["id"]), and the same in the functions below
      __SEARCH__  total = rows.count
        pages = [(total + per_page - 1) / per_page, 1].max
        page = [[page.to_i, 1].max, pages].min
        columns = [__COLUMNS__]
        sort = "id" unless columns.include?(sort)
        items = rows.select(*columns).order_by(sort, dir == "asc" ? :asc : :desc).limit(per_page).offset((page - 1) * per_page).get
        # (a browser rounds whole numbers from 2 ** 53 on: they are sent as text)
        items = items.map { |row| row.transform_values { |value| value.is_a?(Integer) && value.abs >= 2**53 ? value.to_s : value } }
        { "items" => items, "total" => total, "page" => page, "pages" => pages }
      end

      # Server function: checks the form, then inserts a row (no id) or updates one. Only the columns named here are written.
      __GUARD__rate_limit max: 60, per: 60
      def __SAVE__(id, input)
      __WHOLE_ID__        clean = validate(input, {
      __RULES__
        })
        row = {
      __ROW__
        }
        saved = if __HAS_ID__
          rows = Db.table("__TABLE__").where("id", __ID__)
          raise Lyn::RpcError.new("This __NOUN__ isn't there any more", 404) if rows.count.zero?
          raise Lyn::RpcError.new("The database didn't change the __NOUN__", 422) if rows.update_count(row) == 0
          __ID__
        else
      __INSERT__
        end
        saved.is_a?(Integer) && saved.abs >= 2**53 ? saved.to_s : saved
      end

      __GUARD__rate_limit max: 60, per: 60
      def __DELETE__(id)
      __WHOLE_ID__  rows = Db.table("__TABLE__").where("id", __ID__)
        raise Lyn::RpcError.new("This __NOUN__ isn't there any more", 404) if rows.count.zero?
        raise Lyn::RpcError.new("The database didn't delete the __NOUN__", 422) if rows.delete_count == 0
        true
      end

      __GUARD__def __COMPONENT__
        Page.title("__TITLE__")
        first = __LIST__()
        items = state(first["items"])
        total = state(first["total"])
        page = state(first["page"])
        pages = state(first["pages"])
        search = state("")
        sort = state("id")
        dir = state("desc")
        blank = state({ __BLANK__ })
        draft = state(nil)      # the form's values, nil while it is closed
        editing = state(__NONE__)      # the id of the row being edited, __NONE__ for a new one
        problems = state([])
        confirming = state(__NONE__)   # the row whose Delete was clicked once

        reload = ->(to) do
          found = __LIST__(search, sort, dir, to)
          items = found["items"]
          total = found["total"]
          page = found["page"]
          pages = found["pages"]
        end

        save = ->(e) do
          e.preventDefault()
          problems = []
          __SAVE__(editing, draft)
          draft = nil
          reload.call(page)
        rescue Lyn::RpcError => err
          labels = { __LABELS__ }
          errors = err.data ? err.data["errors"] : nil
          problems = errors ? errors.keys.map { |k| "#{labels[k]} #{errors[k].join(", ")}" } : [err.message]
        end

        return (
          <section class="crud">
            <style>{"
              .crud { max-width: 1040px; margin: 24px auto; padding: 20px; background: #fff; color: #0f172a; border: 1px solid #e2e8f0; border-radius: 10px; font: 14px/1.5 system-ui, sans-serif }
              .crud header { display: flex; gap: 10px; align-items: center; background: none; border: 0; padding: 0; margin-bottom: 14px }
              .crud h1 { margin: 0 auto 0 0; font-size: 20px }
              .crud table { width: 100%; border-collapse: collapse }
              .crud th, .crud td { padding: 8px 10px; text-align: left; border-bottom: 1px solid #e2e8f0 }
              .crud button { font: inherit; padding: 6px 12px; border: 1px solid #cbd5e1; border-radius: 6px; background: #fff; color: #0f172a; cursor: pointer }
              .crud button.main { background: #059669; border-color: #059669; color: #fff }
              .crud button.sort { border: 0; padding: 0; background: none; font-weight: 600 }
              .crud input, .crud select, .crud textarea { font: inherit; padding: 6px 8px; border: 1px solid #cbd5e1; border-radius: 6px; background: #fff; color: #0f172a }
              .crud form { display: grid; gap: 10px; padding: 14px; margin-bottom: 14px; background: #f8fafc; border-radius: 8px }
              .crud label { display: grid; gap: 4px; justify-items: start }
              .crud .problem { color: #b91c1c; margin: 0 }
              .crud footer { display: flex; gap: 10px; align-items: center; margin-top: 12px }
            "}</style>
            <header>
              <h1>__TITLE__</h1>__SEARCH_BOX__
              <button class="main" onClick={-> { editing = __NONE__; problems = []; draft = blank }}>New __NOUN__</button>
            </header>

            {draft ? (
              <form onSubmit={save}>
                <strong>{__EDITING__ ? "Edit __NOUN__ #" + editing.to_s : "New __NOUN__"}</strong>
                {problems.map { |p| <p class="problem" key={p}>{p}</p> }}
      __INPUTS__
                <div>
                  <button class="main" type="submit">Save</button>
                  <button type="button" onClick={-> { draft = nil }}>Cancel</button>
                </div>
              </form>
            ) : nil}

            <table>
              <thead>
                <tr>
      __HEADERS__
                  <th></th>
                </tr>
              </thead>
              <tbody>
                {items.empty? ? <tr><td colspan="__SPAN__">Nothing here yet.</td></tr> : items.map { |row|
                  <tr key={row["id"]}>
      __CELLS__
                    <td>
                      <button onClick={-> { editing = row["id"]; problems = []; draft = blank.merge(row) }}>Edit</button>
                      <button onClick={-> {
                        if confirming == row["id"]
                          confirming = __NONE__
                          __DELETE__(row["id"])
                          reload.call(page)
                        else
                          confirming = row["id"]
                        end
                      }}>{confirming == row["id"] ? "Really delete?" : "Delete"}</button>
                    </td>
                  </tr>
                }}
              </tbody>
            </table>
            <footer>
              <span>{total} in all, page {page} of {pages}</span>
              <button disabled={page <= 1} onClick={-> { reload.call(page - 1) }}>Previous</button>
              <button disabled={page >= pages} onClick={-> { reload.call(page + 1) }}>Next</button>
            </footer>
          </section>
        )
      end
    LYNR
  end
end
