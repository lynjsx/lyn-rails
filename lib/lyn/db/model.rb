# frozen_string_literal: true

module Lyn
  module Db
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

        # Relations, loaded with .with(...) into the rows, or for one row with .related(row, :name):
        #   belongs_to :user                        # posts.user_id -> users.id
        #   has_many :comments                      # comments.post_id -> posts.id
        #   has_one :cover, class_name: "Image", foreign_key: "owner_id"
        #   has_many :tags, through: "post_tags"    # post_tags.post_id / post_tags.tag_id
        def belongs_to(name, class_name: nil, foreign_key: nil)
          relations[name.to_s] = { type: :belongs_to, class_name: class_name, foreign_key: (foreign_key || "#{name}_id").to_s }
        end

        def has_one(name, class_name: nil, foreign_key: nil)
          relations[name.to_s] = { type: :has_one, class_name: class_name, foreign_key: foreign_key&.to_s }
        end

        # related_key: with through, the pivot table's column for the other side (default: tag_id for :tags)
        def has_many(name, class_name: nil, foreign_key: nil, through: nil, related_key: nil)
          relations[name.to_s] = { type: :has_many, class_name: class_name, foreign_key: foreign_key&.to_s,
                                   through: through&.to_s, related_key: related_key&.to_s }
        end

        def relations
          @relations ||= {}
        end

        # destroy marks the row (deleted_at) instead of deleting it, and queries leave marked rows out:
        # with_trashed / only_trashed read them, restore(id) brings one back, force_delete(id) deletes it.
        def soft_deletes(column = "deleted_at")
          @soft_delete_column = normalize_column(column)
        end

        def soft_delete_column
          @soft_delete_column
        end

        # create sets created_at and updated_at, update_by_id and edit set updated_at (UTC)
        def timestamps(on = true)
          @timestamps = on
        end

        def query
          Query.new(Db.connection, table_name, model: self).hide(hidden)
        end

        def with(*names)
          query.with(*names)
        end

        def with_trashed
          query.with_trashed
        end

        def only_trashed
          query.only_trashed
        end

        # A query for the rows related to one row: Post.related(post, :comments).order_by("id").get
        def related(row, name)
          rel = relation!(name)
          target = relation_class(rel, name)
          key = rel[:type] == :belongs_to ? row_key(row, rel[:foreign_key], name) : row_key(row, "id", name)
          return target.where("id", key) if rel[:type] == :belongs_to
          return pivot_query(rel, name, target, [key]) if rel[:through]
          target.where(rel[:foreign_key] || own_key, key)
        end

        # Puts the named relations into rows (hashes): what .with(...) does, with one query per relation. "comments.author"
        # also loads the author of each comment.
        def load_relations(rows, names)
          names.map { |n| n.to_s.split(".", 2) }.group_by(&:first).each do |name, paths|
            rel = relation!(name)
            target = relation_class(rel, name)
            nested = paths.filter_map { |_, rest| rest }
            local = rel[:type] == :belongs_to ? rel[:foreign_key] : "id"
            keys = rows.filter_map { |row| row_key(row, local, name) }.uniq
            foreign = rel[:type] == :belongs_to ? "id" : (rel[:foreign_key] || own_key)
            foreign = "lyn_pivot_key" if rel[:through]
            found = keys.each_slice(500).flat_map do |slice|
              q = rel[:through] ? pivot_query(rel, name, target, slice) : target.query.where_in(foreign, slice)
              nested.empty? ? q.get : q.with(*nested).get
            end
            by_key = found.group_by { |r| r[foreign].to_s }
            found.each { |r| r.delete("lyn_pivot_key") } if rel[:through]
            rows.each do |row|
              matches = row[local].nil? ? [] : by_key.fetch(row[local].to_s, [])
              row[name] = rel[:type] == :has_many ? matches : matches.first
            end
          end
          rows
        end

        def all
          query.get
        end

        def find(id)
          query.where("id", id).first
        end

        # The forms Query#where takes
        def where(*args, &group)
          query.where(*args, &group)
        end

        # The created row, or the attributes given when the new id isn't known: on a native connection that can't say,
        # and inside a sqlite3 CLI Db.transaction (its writes run at COMMIT, so the row can't be read back yet). nil when
        # SQLite says that no row was inserted (a trigger left it out)
        def create(attrs)
          attrs = mass_assignable(attrs)
          attrs = { "created_at" => now, "updated_at" => now }.merge(attrs) if @timestamps
          id = query.insert(attrs)
          return nil if id == false
          id = nil if id == true
          broadcast(:create, id)
          id ? find(id) : to_public(attrs)
        end

        # The updated row; nil inside a sqlite3 CLI Db.transaction, where it can't be read back before COMMIT
        def update_by_id(id, attrs)
          attrs = mass_assignable(attrs)
          attrs = { "updated_at" => now }.merge(attrs) if @timestamps && !attrs.empty?
          query.where("id", id).update(attrs)
          broadcast(:update, id)
          conn = Db.connection
          conn.driver == :sqlite_cli && conn.in_transaction? ? nil : find(id)
        end

        # Changes a row in the block and writes only the columns that are different afterwards: nothing is written (and
        # no live notification sent) when none is. Returns the row, or nil when there is none with that id.
        #   Post.edit(id) { |post| post["title"] = post["title"].strip }
        def edit(id)
          before = find(id)
          return nil unless before
          after = before.transform_values { |v| v.dup }
          yield after
          changed = changes(before, after).transform_values(&:last)
          changed.empty? ? before : update_by_id(id, changed)
        end

        # { column => [before, after] } of the columns two versions of a row differ in
        def changes(before, after)
          old = before.transform_keys(&:to_s)
          after.transform_keys(&:to_s).each_with_object({}) { |(k, v), out| out[k] = [old[k], v] unless old[k] == v }
        end

        def destroy(id)
          row = query.where("id", id)
          @soft_delete_column ? row.update(@soft_delete_column => now) : row.delete
          broadcast(:delete, id)
          true
        end

        def restore(id)
          raise Error, "#{name} has no soft_deletes" unless @soft_delete_column
          query.only_trashed.where("id", id).update(@soft_delete_column => nil)
          broadcast(:restore, id)
          find(id)
        end

        def force_delete(id)
          query.with_trashed.where("id", id).delete
          broadcast(:delete, id)
          true
        end

        private

        def now
          Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
        end

        def relation!(name)
          relations[name.to_s] || raise(Error, "#{self.name} has no relation #{name} (it has: #{relations.keys.join(', ')})")
        end

        # The model of a relation: class_name, else the name's singular in CamelCase, looked up next to this model first
        def relation_class(rel, name)
          return rel[:class_name] if rel[:class_name].is_a?(Class)
          word = rel[:type] == :has_many ? Db.singular(name.to_s) : name.to_s
          wanted = (rel[:class_name] || word.split("_").map(&:capitalize).join).to_s
          scopes = self.name.to_s.split("::")[0...-1]
          loop do
            full = [*scopes, wanted].join("::")
            return Object.const_get(full) if Object.const_defined?(full)
            break if scopes.empty?
            scopes.pop
          end
          raise Error, "The relation #{name} of #{self.name} needs the model #{wanted}: define it, or pass class_name:"
        end

        # "BlogPost" => "blog_post_id"
        def own_key
          "#{name.to_s.split('::').last.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase}_id"
        end

        def row_key(row, column, relation)
          value = row.fetch(column) { row.fetch(column.to_sym, Query::MISSING) }
          raise Error, "with(#{relation}) needs the column #{column}: add it to select" if value.equal?(Query::MISSING)
          value
        end

        def pivot_query(rel, name, target, keys)
          pivot = rel[:through]
          own = "#{pivot}.#{rel[:foreign_key] || own_key}"
          other = "#{pivot}.#{rel[:related_key] || "#{Db.singular(name.to_s)}_id"}"
          target.query.select("#{target.table_name}.*", "#{own} AS lyn_pivot_key")
                .join(pivot, other, "=", "#{target.table_name}.id").where_in(own, keys)
        end

        # Sent once the write's transaction has committed, and not at all if it rolls back (Connection#after_commit)
        def broadcast(action, id)
          return unless @live_channel
          channel = @live_channel
          payload = { action: action.to_s, id: id }
          conn = Db.connection
          conn.after_commit { Runtime::LiveHub.written(channel, payload, conn) }
        end
      end
    end
  end
end
