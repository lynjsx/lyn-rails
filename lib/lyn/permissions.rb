# frozen_string_literal: true

require "json"
require "monitor"
require "time"
require_relative "auth"
require_relative "db"

module Lyn
  # Value object representing a Permission declaration (`permission "key", ...`).
  class Permission
    attr_reader :key, :label, :group, :description, :fallback, :enforce

    def initialize(key, label: "", group: "", category: "", description: "", fallback: "", enforce: true)
      clean = key.to_s.strip
      raise ArgumentError, "Permission key cannot be empty" if clean.empty?

      @key = clean
      @label = label.to_s.strip
      @group = (group.to_s.strip.empty? ? category.to_s.strip : group.to_s.strip)
      @description = description.to_s.strip
      @fallback = fallback.to_s
      @enforce = !!enforce
    end
  end

  # Granular RBAC & Permission Objects Engine for lyn-ruby.
  #
  # Developers declare Permission Objects anywhere in their app:
  #   1. JSX element tag:        `<div permission="tasks.delete">...</div>`
  #   2. JSX component tag:      `<BillingPanel permission="billing.view" />`
  #   3. Component/route macro:  `permission "analytics.view", label: "View Analytics", group: "Analytics"`
  #   4. Body or JSX flow:       `is_allowed("tasks.create")` / `isAllowed("tasks.create")`
  #   5. Programmatic registry:  `Lyn::Permissions.define("reports.export", ...)`
  #
  # Admins create Roles with granular Permission Object checkboxes, create User Groups, assign Roles
  # to User Groups, and add Users to User Groups directly from `/_lyn/admin` (or via this Ruby API).
  # Persists to SQLite/SQL via `Lyn::Db` when connected, with a clean thread-safe in-memory fallback.
  module Permissions
    TABLE_PERMISSIONS = "lyn_permission_objects"
    TABLE_ROLES = "lyn_roles"
    TABLE_ROLE_PERMISSIONS = "lyn_role_permissions"
    TABLE_GROUPS = "lyn_user_groups"
    TABLE_GROUP_MEMBERS = "lyn_user_group_members"
    TABLE_GROUP_ROLES = "lyn_group_roles"
    TABLE_USER_ROLES = "lyn_user_roles"

    @mutex = Mutex.new
    MEMORY = Monitor.new
    @defined = {}
    @resolver = nil
    @cache = {}
    @tables_ensured = false
    @mem = nil

    class << self
      # Programmatically registers a named Permission Object for discovery in `/_lyn/admin`.
      def define(key, label: "", category: "", group: "", description: "")
        clean = normalize_key(key)
        raise ArgumentError, "Permission key cannot be empty" if clean.empty?

        cat_in = category.to_s.strip.empty? ? group.to_s.strip : category.to_s.strip
        @mutex.synchronize do
          @defined[clean] = {
            "key" => clean,
            "label" => label.to_s.strip.empty? ? humanize_key(clean) : label.to_s.strip,
            "category" => cat_in.empty? ? category_of(clean) : cat_in,
            "description" => description.to_s.strip
          }
        end
      end

      def defined
        @mutex.synchronize { @defined.transform_values(&:dup) }
      end

      # Sets a custom effective-permission resolver: `resolve_using { |user| ["tasks.edit", ...] }`
      def resolve_using(resolver = nil, &block)
        @mutex.synchronize do
          @resolver = resolver || block
          @cache = {}
        end
      end

      # Grants an explicit list of permission keys (useful for unit tests or scripts), to this thread only and, during
      # a request, until that request ends. It held for the whole process before: granting one visitor something in a
      # middleware granted it to everyone. For a rule that applies to all requests, use resolve_using.
      # Pass `nil` to restore normal DB / in-memory RBAC / resolver evaluation.
      def grant(permissions)
        Thread.current[:lyn_granted_permissions] = permissions.nil? ? nil : normalize_list(Array(permissions)).freeze
        clear_cache!
      end

      def granted_override
        Thread.current[:lyn_granted_permissions]
      end

      def granted_override?
        !granted_override.nil?
      end

      # Clears per-request effective permission caches.
      def clear_cache!
        @mutex.synchronize { @cache = {} }
      end

      # Resets all static permission state and in-memory RBAC tables (for tests).
      def reset!
        @mutex.synchronize do
          @defined = {}
          @resolver = nil
          Thread.current[:lyn_granted_permissions] = nil
          @cache = {}
          @tables_ensured = false
          @mem = nil
        end
      end

      # Returns true if the active (or specified) user holds `permission`.
      # Supports OR expressions (`"tasks.edit|tasks.manage"` or `"a,b"`) and wildcards (`"*"`, `"tasks.*"`, `"billing:*"`).
      def allowed?(permission, user = :__current__)
        wanted = split_keys(permission.to_s)
        return false if wanted.empty?

        effective = effective_permissions(user)
        return false if effective.empty?

        wanted.any? do |needle|
          effective.any? { |grant_key| matches?(grant_key, needle) }
        end
      end
      alias allowed allowed?

      # Returns true if the active (or specified) user holds ALL specified permissions.
      def allowed_all?(permissions, user = :__current__)
        list = Array(permissions)
        return false if list.empty?

        list.all? { |p| allowed?(p.to_s, user) }
      end

      # Returns the sorted list of effective permission keys granted to `user` (defaults to `Lyn::Auth.current_user`).
      def effective_permissions(user = :__current__)
        override = granted_override
        resolver = @mutex.synchronize { @resolver }
        return override.dup if override && (user == :__current__ || user.nil?)

        target = user == :__current__ ? Lyn::Auth.current_user : user
        if resolver
          return normalize_list(Array(resolver.call(target)))
        end
        return override.dup if override
        return [] if target.nil?

        cache_key = user_cache_key(target)
        if cache_key
          cached = @mutex.synchronize { @cache[cache_key] }
          return cached.dup if cached
        end

        perms = []
        direct_perms = read_user_attr(target, :permissions)
        if direct_perms.is_a?(Array)
          direct_perms.each do |p|
            k = normalize_key(p)
            perms << k unless k.empty?
          end
        end

        if use_db?
          if has_tables?
            role_ids = db_user_role_ids(target)
            unless role_ids.empty?
              rows = Lyn::Db.table(TABLE_ROLE_PERMISSIONS).where("role_id", "IN", role_ids).get
              rows.each do |row|
                k = normalize_key(row["permission_key"])
                perms << k unless k.empty?
              end
            end
          end
        else
          @mutex.synchronize do
            if @mem
              role_ids = mem_user_role_ids(target)
              role_ids.each do |rid|
                (@mem[:role_permissions][rid] || []).each do |k|
                  perms << k unless k.empty?
                end
              end
            end
          end
        end

        result = normalize_list(perms)
        @mutex.synchronize { @cache[cache_key] = result } if cache_key
        result.dup
      end

      # True if RBAC tables, in-memory roles/groups, programmatic grants, defines, or resolvers are active.
      def active?
        @mutex.synchronize do
          return true if @resolver || granted_override? || !@defined.empty?
          if @mem && (!@mem[:roles].empty? || !@mem[:groups].empty? || !@mem[:permissions].empty?)
            return true
          end
        end
        use_db? && has_tables?
      end

      def db_available?
        defined?(Lyn::Db) && Lyn::Db.connected?
      end

      def has_tables?
        return false unless db_available?

        Lyn::Db.table_exists?(TABLE_ROLES) && Lyn::Db.table_exists?(TABLE_ROLE_PERMISSIONS)
      rescue StandardError
        false
      end

      # Creates the 7 RBAC tables cleanly on the active DB connection (idempotent), or initializes
      # the thread-safe in-memory RBAC store when no DB connection is configured.
      def ensure_tables!
        unless use_db?
          @mutex.synchronize { init_mem_store! }
          return :memory
        end

        return :db if @mutex.synchronize { @tables_ensured } && has_tables?

        conn = Lyn::Db.connection
        conn.execute(<<~SQL)
          CREATE TABLE IF NOT EXISTS #{TABLE_PERMISSIONS} (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            perm_key TEXT NOT NULL UNIQUE,
            label TEXT NOT NULL DEFAULT '',
            category TEXT NOT NULL DEFAULT 'General',
            description TEXT,
            is_custom INTEGER NOT NULL DEFAULT 1,
            created_at TEXT,
            updated_at TEXT
          );
        SQL

        conn.execute(<<~SQL)
          CREATE TABLE IF NOT EXISTS #{TABLE_ROLES} (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            slug TEXT NOT NULL UNIQUE,
            name TEXT NOT NULL,
            description TEXT,
            is_system INTEGER NOT NULL DEFAULT 0,
            created_at TEXT,
            updated_at TEXT
          );
        SQL

        conn.execute(<<~SQL)
          CREATE TABLE IF NOT EXISTS #{TABLE_ROLE_PERMISSIONS} (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            role_id INTEGER NOT NULL,
            permission_key TEXT NOT NULL,
            UNIQUE(role_id, permission_key)
          );
        SQL

        conn.execute(<<~SQL)
          CREATE TABLE IF NOT EXISTS #{TABLE_GROUPS} (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            slug TEXT NOT NULL UNIQUE,
            name TEXT NOT NULL,
            description TEXT,
            created_at TEXT,
            updated_at TEXT
          );
        SQL

        conn.execute(<<~SQL)
          CREATE TABLE IF NOT EXISTS #{TABLE_GROUP_MEMBERS} (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            group_id INTEGER NOT NULL,
            user_id TEXT NOT NULL,
            UNIQUE(group_id, user_id)
          );
        SQL

        conn.execute(<<~SQL)
          CREATE TABLE IF NOT EXISTS #{TABLE_GROUP_ROLES} (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            group_id INTEGER NOT NULL,
            role_id INTEGER NOT NULL,
            UNIQUE(group_id, role_id)
          );
        SQL

        conn.execute(<<~SQL)
          CREATE TABLE IF NOT EXISTS #{TABLE_USER_ROLES} (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            user_id TEXT NOT NULL,
            role_id INTEGER NOT NULL,
            UNIQUE(user_id, role_id)
          );
        SQL

        @mutex.synchronize { @tables_ensured = true }
        :db
      end

      # -----------------------------------------------------------------------
      # Static Discovery of Permission Objects Across a Lyn Project

      # Scans all `.lynr` files, `permission(...)` annotations, programmatic `Permissions.define()`
      # calls, and DB/in-memory custom permission objects to return the full catalog.
      def discover_in_project(project)
        catalog = {}

        add = lambda do |raw_key, source, label: "", category: "", description: "", is_custom: false|
          split_keys(raw_key.to_s).each do |single|
            if !catalog.key?(single)
              catalog[single] = {
                "key" => single,
                "label" => label.to_s.strip.empty? ? humanize_key(single) : label.to_s.strip,
                "category" => category.to_s.strip.empty? ? category_of(single) : category.to_s.strip,
                "description" => description.to_s.strip,
                "isCustom" => !!is_custom,
                "sources" => []
              }
            else
              cur = catalog[single]
              if !label.to_s.strip.empty? && cur["label"] == humanize_key(single)
                cur["label"] = label.to_s.strip
              end
              if !category.to_s.strip.empty? && cur["category"] == category_of(single)
                cur["category"] = category.to_s.strip
              end
              if !description.to_s.strip.empty? && cur["description"].empty?
                cur["description"] = description.to_s.strip
              end
              cur["isCustom"] = true if is_custom
            end

            sig = JSON.generate(source)
            unless catalog[single]["sources"].any? { |ex| JSON.generate(ex) == sig }
              catalog[single]["sources"] << source
            end
          end
        end

        root_prefix = project.config.root.chomp(File::SEPARATOR) + File::SEPARATOR
        rel_of = ->(abs) { abs.to_s.start_with?(root_prefix) ? abs.to_s.delete_prefix(root_prefix) : abs.to_s }

        # 1. Scan every `.lynr` source file for JSX `permission="..."`, `is_allowed(...)`, `isAllowed(...)`, `Permissions.allowed?(...)`
        files = project.compiled_files.keys.dup
        project.config.source_paths.each do |dir|
          next unless Dir.exist?(dir)
          Dir.glob("**/*.lynr", base: dir).sort.each { |f| files << File.expand_path(File.join(dir, f)) }
        end

        files.uniq.each do |abs_path|
          next unless File.file?(abs_path)
          code = File.read(abs_path, encoding: "UTF-8").scrub
          next if code.empty?

          rel = rel_of.call(abs_path)
          def_map = map_def_line_ranges(code)

          # 1a. JSX tag/component attribute: `<div permission="key">` or `<MyComp permission="key" />`
          code.scan(/<([A-Za-z][A-Za-z0-9_.:-]*)\b[^>]*?\bpermission\s*=\s*(?:"([^"]+)"|'([^']+)')/m) do
            m = Regexp.last_match
            offset = m.begin(0)
            line = code[0, offset].count("\n") + 1
            next if comment_line_at?(code, offset)

            tag = m[1]
            val = m[2] || m[3] || ""
            is_comp = !tag.empty? && tag[0] =~ /[A-Z]/
            enclosing = enclosing_def_at_line(def_map, line)
            add.call(
              val,
              {
                "kind" => is_comp ? "jsx_component" : "jsx_tag",
                "tag" => "<#{tag} permission>",
                "component" => enclosing,
                "file" => rel,
                "line" => line
              }
            )
          end

          # 1b. `is_allowed("key")` / `isAllowed("key")` / `Permissions.allowed?("key")`
          code.scan(/(?:\b(?:is_allowed|isAllowed)|(?:Lyn::)?Permissions\.allowed\??)\s*\(\s*(?:'([^']+)'|"([^"]+)")/) do
            m = Regexp.last_match
            offset = m.begin(0)
            line = code[0, offset].count("\n") + 1
            next if comment_line_at?(code, offset)

            full = m[0]
            val = m[1] || m[2] || ""
            enclosing = enclosing_def_at_line(def_map, line)
            kind = inside_jsx_return?(code, offset) ? "jsx_flow" : "component_body"
            tag = if full.include?("is_allowed")
                    "is_allowed()"
                  elsif full.include?("Permissions.")
                    "Permissions.allowed?()"
                  else
                    "isAllowed()"
                  end
            add.call(
              val,
              {
                "kind" => kind,
                "tag" => tag,
                "component" => enclosing,
                "file" => rel,
                "line" => line
              }
            )
          end
        end

        # 2. Compiled `permission(...)` annotations on components and functions
        project.compiled_files.each do |file, cf|
          rel = rel_of.call(file)
          cf.components.each do |comp|
            Array(comp.permissions).each do |p|
              add.call(
                p.key,
                {
                  "kind" => "component_attr",
                  "tag" => "permission()",
                  "component" => comp.name,
                  "file" => rel,
                  "line" => p.line || comp.line
                },
                label: p.label,
                category: p.group,
                description: p.description
              )
            end
          end

          cf.functions.each do |fn|
            Array(fn.permissions).each do |p|
              add.call(
                p.key,
                {
                  "kind" => "function_attr",
                  "tag" => "permission()",
                  "component" => fn.name,
                  "file" => rel,
                  "line" => p.line || fn.line
                },
                label: p.label,
                category: p.group,
                description: p.description
              )
            end
          end
        end

        # 3. Programmatic `Lyn::Permissions.define(...)`
        defined.each_value do |d|
          add.call(
            d["key"],
            { "kind" => "defined", "tag" => "Permissions.define()" },
            label: d["label"],
            category: d["category"],
            description: d["description"]
          )
        end

        # 4. Stored custom permission objects (DB or in-memory)
        list_custom_permissions.each do |row|
          k = normalize_key(row["perm_key"] || row["key"])
          next if k.empty?
          add.call(
            k,
            { "kind" => "custom", "tag" => "Admin Custom" },
            label: row["label"].to_s,
            category: row["category"].to_s,
            description: row["description"].to_s,
            is_custom: row["is_custom"].nil? ? true : (row["is_custom"] != 0 && row["is_custom"] != false)
          )
        end

        catalog.values.sort_by { |a| [a["category"].downcase, a["key"].downcase] }
      end

      # -----------------------------------------------------------------------
      # Admin CRUD: Permission Objects, Roles, User Groups, Members, Inspector

      def save_custom_permission(key, label: "", category: "", description: "")
        ensure_tables!
        clean = normalize_key(key)
        unless !clean.empty? && clean.match?(/\A[a-z0-9][a-z0-9._:*-]{0,188}\z/)
          raise ArgumentError, "Invalid permission key '#{key}'. Use lowercase letters, numbers, dots, colons, underscores, or hyphens (e.g. 'tasks.delete')."
        end

        final_label = label.to_s.strip.empty? ? humanize_key(clean) : label.to_s.strip
        final_cat = category.to_s.strip.empty? ? category_of(clean) : category.to_s.strip
        final_desc = description.to_s.strip
        now = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")

        if use_db?
          existing = Lyn::Db.table(TABLE_PERMISSIONS).where("perm_key", clean).first
          if existing
            Lyn::Db.table(TABLE_PERMISSIONS).where("id", existing["id"].to_i).update(
              "label" => final_label,
              "category" => final_cat,
              "description" => final_desc,
              "updated_at" => now
            )
          else
            Lyn::Db.table(TABLE_PERMISSIONS).insert(
              "perm_key" => clean,
              "label" => final_label,
              "category" => final_cat,
              "description" => final_desc,
              "is_custom" => 1,
              "created_at" => now
            )
          end
        else
          @mutex.synchronize do
            init_mem_store!
            @mem[:permissions][clean] = {
              "perm_key" => clean,
              "label" => final_label,
              "category" => final_cat,
              "description" => final_desc,
              "is_custom" => true
            }
          end
        end

        {
          "key" => clean,
          "label" => final_label,
          "category" => final_cat,
          "description" => final_desc,
          "isCustom" => true
        }
      end

      def delete_custom_permission(key)
        clean = normalize_key(key)
        return false if clean.empty?

        together do
          deleted = false
          if use_db?
            existing = Lyn::Db.table(TABLE_PERMISSIONS).where("perm_key", clean).first
            if existing
              Lyn::Db.table(TABLE_PERMISSIONS).where("perm_key", clean).delete
              deleted = true
            end
            Lyn::Db.table(TABLE_ROLE_PERMISSIONS).where("permission_key", clean).delete
          else
            @mutex.synchronize do
              init_mem_store!
              deleted = !@mem[:permissions].delete(clean).nil?
              @mem[:role_permissions].each_value { |arr| arr.delete(clean) }
            end
          end
          deleted
        end
      end

      # Runs the block's checks and changes as one: in a transaction, or one after the other in this process when the
      # roles are in its memory. (The sqlite3 command-line tool can't read inside a transaction: there it's the latter)
      def together(&block)
        ensure_tables!
        return MEMORY.synchronize(&block) unless use_db? && Lyn::Db.connection.driver != :sqlite_cli
        Lyn::Db.connection.transaction(&block)
      ensure
        clear_cache! # (another thread may have read the old rows meanwhile)
      end

      # The ids of roles that exist, each once; ArgumentError for the first that doesn't. A role that isn't there must not
      # be given out: whoever gets its id later would hand it to these people
      def require_roles(ids)
        wanted = Array(ids).reject { |id| id.to_s.strip.empty? }.map { |id| Integer(id.to_s, 10, exception: false) || raise(ArgumentError, "Role ##{id} not found.") }.uniq
        found = use_db? ? existing_ids(TABLE_ROLES, wanted) : @mutex.synchronize { @mem ? @mem[:roles].keys : [] }
        unknown = (wanted - found).first
        raise ArgumentError, "Role ##{unknown} not found." if unknown
        wanted
      end

      # ArgumentError when there is no such user group
      def require_user_group(id)
        there = use_db? ? existing_ids(TABLE_GROUPS, [id]).any? : @mutex.synchronize { @mem ? @mem[:groups].key?(id) : false }
        raise ArgumentError, "User group ##{id} not found." unless there
      end

      def list_roles
        if use_db?
          return [] unless has_tables?

          roles = Lyn::Db.table(TABLE_ROLES).order_by("name", :asc).get
          rp_rows = Lyn::Db.table(TABLE_ROLE_PERMISSIONS).get
          gr_rows = Lyn::Db.table_exists?(TABLE_GROUP_ROLES) ? Lyn::Db.table(TABLE_GROUP_ROLES).get : []
          known = existing_ids(TABLE_GROUPS, gr_rows.map { |gr| gr["group_id"].to_i })

          perms_by_role = Hash.new { |h, k| h[k] = [] }
          rp_rows.each { |rp| perms_by_role[rp["role_id"].to_i] << rp["permission_key"].to_s }

          groups_by_role = Hash.new { |h, k| h[k] = [] }
          gr_rows.each { |gr| groups_by_role[gr["role_id"].to_i] << gr["group_id"].to_i }

          roles.map do |r|
            rid = r["id"].to_i
            perms = normalize_list(perms_by_role[rid])
            gids = groups_by_role[rid].uniq & known
            {
              "id" => rid,
              "slug" => r["slug"].to_s,
              "name" => r["name"].to_s,
              "description" => r["description"].to_s,
              "isSystem" => r["is_system"].to_i == 1 || r["is_system"] == true,
              "permissions" => perms,
              "permissionCount" => perms.length,
              "groupIds" => gids,
              "groupCount" => gids.length
            }
          end
        else
          @mutex.synchronize do
            return [] unless @mem

            groups_by_role = Hash.new { |h, k| h[k] = [] }
            @mem[:group_roles].each do |gid, rids|
              rids.each { |rid| groups_by_role[rid] << gid }
            end

            @mem[:roles].values.sort_by { |r| r["name"].downcase }.map do |r|
              rid = r["id"]
              perms = normalize_list(@mem[:role_permissions][rid] || [])
              gids = groups_by_role[rid].uniq
              {
                "id" => rid,
                "slug" => r["slug"],
                "name" => r["name"],
                "description" => r["description"].to_s,
                "isSystem" => !!r["is_system"],
                "permissions" => perms,
                "permissionCount" => perms.length,
                "groupIds" => gids,
                "groupCount" => gids.length
              }
            end
          end
        end
      end

      def get_role(id)
        target_id = id.to_i
        list_roles.find { |r| r["id"] == target_id }
      end

      def create_role(name, slug: nil, description: "", permissions: [], is_system: false)
        clean_name = name.to_s.strip
        raise ArgumentError, "Role name is required." if clean_name.empty?

        raw_slug = slug && !slug.to_s.strip.empty? ? slug.to_s : clean_name
        clean_slug = slugify(raw_slug)
        now = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
        id = nil

        together do
          if use_db?
            if Lyn::Db.table(TABLE_ROLES).where("slug", clean_slug).first
              raise ArgumentError, "Role slug '#{clean_slug}' already exists."
            end
            id = Lyn::Db.table(TABLE_ROLES).insert(
              "slug" => clean_slug,
              "name" => clean_name,
              "description" => description.to_s.strip,
              "is_system" => is_system ? 1 : 0,
              "created_at" => now
            )
            unless id.is_a?(Integer)
              row = Lyn::Db.table(TABLE_ROLES).where("slug", clean_slug).first
              id = row["id"].to_i
            end
            # A row that names this id is older than the role: whoever it is for wasn't given this role
            [TABLE_ROLE_PERMISSIONS, TABLE_GROUP_ROLES, TABLE_USER_ROLES].each { |table| Lyn::Db.table(table).where("role_id", id).delete }
          else
            @mutex.synchronize do
              init_mem_store!
              if @mem[:roles].values.any? { |r| r["slug"] == clean_slug }
                raise ArgumentError, "Role slug '#{clean_slug}' already exists."
              end
              id = (@mem[:role_seq] += 1)
              @mem[:roles][id] = {
                "id" => id,
                "slug" => clean_slug,
                "name" => clean_name,
                "description" => description.to_s.strip,
                "is_system" => !!is_system
              }
              @mem[:role_permissions][id] = []
            end
          end

          set_role_permissions(id, permissions) unless Array(permissions).empty?
          get_role(id)
        end
      end

      def update_role(id, name: nil, description: nil, permissions: nil, slug: nil)
        rid = id.to_i
        clean_name = name.to_s.strip
        raise ArgumentError, "Role name is required." if clean_name.empty?

        now = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")

        together do
          if use_db?
            existing = Lyn::Db.table(TABLE_ROLES).where("id", rid).first
            raise ArgumentError, "Role ##{rid} not found." unless existing

            upd = {
              "name" => clean_name,
              "description" => description.nil? ? existing["description"].to_s : description.to_s.strip,
              "updated_at" => now
            }
            if slug && !slug.to_s.strip.empty?
              clean_slug = slugify(slug)
              clash = Lyn::Db.table(TABLE_ROLES).where("slug", clean_slug).first
              if clash && clash["id"].to_i != rid
                raise ArgumentError, "Role slug '#{clean_slug}' is already in use."
              end
              upd["slug"] = clean_slug
            end
            Lyn::Db.table(TABLE_ROLES).where("id", rid).update(upd)
          else
            @mutex.synchronize do
              init_mem_store!
              existing = @mem[:roles][rid]
              raise ArgumentError, "Role ##{rid} not found." unless existing

              if slug && !slug.to_s.strip.empty?
                clean_slug = slugify(slug)
                if @mem[:roles].values.any? { |r| r["slug"] == clean_slug && r["id"] != rid }
                  raise ArgumentError, "Role slug '#{clean_slug}' is already in use."
                end
                existing["slug"] = clean_slug
              end
              existing["name"] = clean_name
              existing["description"] = description.to_s.strip unless description.nil?
            end
          end

          set_role_permissions(rid, permissions) unless permissions.nil?
          get_role(rid)
        end
      end

      def set_role_permissions(role_id, permission_keys)
        rid = role_id.to_i
        clean = normalize_list(Array(permission_keys))

        together do
          require_roles([rid])
          if use_db?
            Lyn::Db.table(TABLE_ROLE_PERMISSIONS).where("role_id", rid).delete
            clean.each do |k|
              Lyn::Db.table(TABLE_ROLE_PERMISSIONS).insert("role_id" => rid, "permission_key" => k)
            end
          else
            @mutex.synchronize do
              init_mem_store!
              @mem[:role_permissions][rid] = clean.dup
            end
          end
          clean
        end
      end

      def delete_role(id)
        rid = id.to_i
        together do
          deleted = false

          if use_db?
            existing = Lyn::Db.table(TABLE_ROLES).where("id", rid).first
            Lyn::Db.table(TABLE_ROLE_PERMISSIONS).where("role_id", rid).delete
            Lyn::Db.table(TABLE_GROUP_ROLES).where("role_id", rid).delete if Lyn::Db.table_exists?(TABLE_GROUP_ROLES)
            Lyn::Db.table(TABLE_USER_ROLES).where("role_id", rid).delete if Lyn::Db.table_exists?(TABLE_USER_ROLES)
            if existing
              Lyn::Db.table(TABLE_ROLES).where("id", rid).delete
              deleted = true
            end
          else
            @mutex.synchronize do
              init_mem_store!
              deleted = !@mem[:roles].delete(rid).nil?
              @mem[:role_permissions].delete(rid)
              @mem[:group_roles].each_value { |arr| arr.delete(rid) }
              @mem[:user_roles].each_value { |arr| arr.delete(rid) }
            end
          end
          deleted
        end
      end

      def list_user_groups
        roles_by_id = list_roles.each_with_object({}) { |r, h| h[r["id"]] = r }

        if use_db?
          return [] unless Lyn::Db.table_exists?(TABLE_GROUPS)

          groups = Lyn::Db.table(TABLE_GROUPS).order_by("name", :asc).get
          gr_rows = Lyn::Db.table_exists?(TABLE_GROUP_ROLES) ? Lyn::Db.table(TABLE_GROUP_ROLES).get : []
          gm_rows = Lyn::Db.table_exists?(TABLE_GROUP_MEMBERS) ? Lyn::Db.table(TABLE_GROUP_MEMBERS).get : []

          rids_by_group = Hash.new { |h, k| h[k] = [] }
          gr_rows.each { |gr| rids_by_group[gr["group_id"].to_i] << gr["role_id"].to_i }

          mids_by_group = Hash.new { |h, k| h[k] = [] }
          gm_rows.each { |gm| mids_by_group[gm["group_id"].to_i] << gm["user_id"].to_s }

          groups.map do |g|
            gid = g["id"].to_i
            build_group_payload(g, rids_by_group[gid].uniq, mids_by_group[gid].uniq, roles_by_id)
          end
        else
          @mutex.synchronize do
            return [] unless @mem

            @mem[:groups].values.sort_by { |g| g["name"].downcase }.map do |g|
              gid = g["id"]
              rids = (@mem[:group_roles][gid] || []).uniq
              mids = (@mem[:group_members][gid] || []).uniq
              build_group_payload(g, rids, mids, roles_by_id)
            end
          end
        end
      end

      def get_user_group(id)
        target_id = id.to_i
        list_user_groups.find { |g| g["id"] == target_id }
      end

      def create_user_group(name, slug: nil, description: "", role_ids: [], member_ids: [])
        clean_name = name.to_s.strip
        raise ArgumentError, "User group name is required." if clean_name.empty?

        raw_slug = slug && !slug.to_s.strip.empty? ? slug.to_s : clean_name
        clean_slug = slugify(raw_slug)
        now = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
        id = nil

        together do
          role_ids = require_roles(role_ids) # (before anything is changed)
          if use_db?
            if Lyn::Db.table(TABLE_GROUPS).where("slug", clean_slug).first
              raise ArgumentError, "User group slug '#{clean_slug}' already exists."
            end
            id = Lyn::Db.table(TABLE_GROUPS).insert(
              "slug" => clean_slug,
              "name" => clean_name,
              "description" => description.to_s.strip,
              "created_at" => now
            )
            unless id.is_a?(Integer)
              row = Lyn::Db.table(TABLE_GROUPS).where("slug", clean_slug).first
              id = row["id"].to_i
            end
          else
            @mutex.synchronize do
              init_mem_store!
              if @mem[:groups].values.any? { |g| g["slug"] == clean_slug }
                raise ArgumentError, "User group slug '#{clean_slug}' already exists."
              end
              id = (@mem[:group_seq] += 1)
              @mem[:groups][id] = {
                "id" => id,
                "slug" => clean_slug,
                "name" => clean_name,
                "description" => description.to_s.strip
              }
              @mem[:group_roles][id] = []
              @mem[:group_members][id] = []
            end
          end

          set_group_roles(id, role_ids) # (also none: rows that name this id are older than the group)
          set_group_members(id, member_ids)
          get_user_group(id)
        end
      end

      def update_user_group(id, name: nil, description: nil, role_ids: nil, member_ids: nil, slug: nil)
        gid = id.to_i
        clean_name = name.to_s.strip
        raise ArgumentError, "User group name is required." if clean_name.empty?

        now = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")

        together do
          role_ids = require_roles(role_ids) unless role_ids.nil? # (before anything is changed)
          if use_db?
            existing = Lyn::Db.table(TABLE_GROUPS).where("id", gid).first
            raise ArgumentError, "User group ##{gid} not found." unless existing

            upd = {
              "name" => clean_name,
              "description" => description.nil? ? existing["description"].to_s : description.to_s.strip,
              "updated_at" => now
            }
            if slug && !slug.to_s.strip.empty?
              clean_slug = slugify(slug)
              clash = Lyn::Db.table(TABLE_GROUPS).where("slug", clean_slug).first
              if clash && clash["id"].to_i != gid
                raise ArgumentError, "User group slug '#{clean_slug}' is already in use."
              end
              upd["slug"] = clean_slug
            end
            Lyn::Db.table(TABLE_GROUPS).where("id", gid).update(upd)
          else
            @mutex.synchronize do
              init_mem_store!
              existing = @mem[:groups][gid]
              raise ArgumentError, "User group ##{gid} not found." unless existing

              if slug && !slug.to_s.strip.empty?
                clean_slug = slugify(slug)
                if @mem[:groups].values.any? { |g| g["slug"] == clean_slug && g["id"] != gid }
                  raise ArgumentError, "User group slug '#{clean_slug}' is already in use."
                end
                existing["slug"] = clean_slug
              end
              existing["name"] = clean_name
              existing["description"] = description.to_s.strip unless description.nil?
            end
          end

          set_group_roles(gid, role_ids) unless role_ids.nil?
          set_group_members(gid, member_ids) unless member_ids.nil?
          get_user_group(gid)
        end
      end

      def set_group_roles(group_id, role_ids)
        gid = group_id.to_i
        together do
          require_user_group(gid)
          clean = require_roles(role_ids)

          if use_db?
            Lyn::Db.table(TABLE_GROUP_ROLES).where("group_id", gid).delete
            clean.each { |rid| Lyn::Db.table(TABLE_GROUP_ROLES).insert("group_id" => gid, "role_id" => rid) }
          else
            @mutex.synchronize do
              init_mem_store!
              @mem[:group_roles][gid] = clean.dup
            end
          end
          clean
        end
      end

      def set_group_members(group_id, member_ids)
        gid = group_id.to_i
        clean = Array(member_ids).map { |v| v.to_s.strip }.reject(&:empty?).uniq

        together do
          require_user_group(gid)
          if use_db?
            Lyn::Db.table(TABLE_GROUP_MEMBERS).where("group_id", gid).delete
            clean.each { |uid| Lyn::Db.table(TABLE_GROUP_MEMBERS).insert("group_id" => gid, "user_id" => uid) }
          else
            @mutex.synchronize do
              init_mem_store!
              @mem[:group_members][gid] = clean.dup
            end
          end
          clean
        end
      end

      def delete_user_group(id)
        gid = id.to_i
        together do
          deleted = false

          if use_db?
            existing = Lyn::Db.table(TABLE_GROUPS).where("id", gid).first
            Lyn::Db.table(TABLE_GROUP_ROLES).where("group_id", gid).delete if Lyn::Db.table_exists?(TABLE_GROUP_ROLES)
            Lyn::Db.table(TABLE_GROUP_MEMBERS).where("group_id", gid).delete if Lyn::Db.table_exists?(TABLE_GROUP_MEMBERS)
            if existing
              Lyn::Db.table(TABLE_GROUPS).where("id", gid).delete
              deleted = true
            end
          else
            @mutex.synchronize do
              init_mem_store!
              deleted = !@mem[:groups].delete(gid).nil?
              @mem[:group_roles].delete(gid)
              @mem[:group_members].delete(gid)
            end
          end
          deleted
        end
      end

      def set_user_roles(user_id, role_ids)
        uid = user_id.to_s.strip
        together do
          clean = require_roles(role_ids)

          if use_db?
            Lyn::Db.table(TABLE_USER_ROLES).where("user_id", uid).delete
            clean.each { |rid| Lyn::Db.table(TABLE_USER_ROLES).insert("user_id" => uid, "role_id" => rid) }
          else
            @mutex.synchronize do
              init_mem_store!
              @mem[:user_roles][uid] = clean.dup
            end
          end
          clean
        end
      end

      # Inspects a user's User Groups, effective Roles (with source), and Effective Permissions.
      def inspect_user(user_or_id)
        id_col = Lyn::Auth.id_column
        user_id = if user_or_id.is_a?(Hash)
                    user_or_id[id_col] || user_or_id[id_col.to_sym] || user_or_id["id"] || user_or_id[:id]
                  else
                    user_or_id
                  end
        uid_str = user_id.to_s
        user = user_or_id.is_a?(Hash) ? user_or_id.transform_keys(&:to_s) : nil

        if db_available? && Lyn::Db.table_exists?(Lyn::Auth.table_name)
          row = Lyn::Db.table(Lyn::Auth.table_name).where(id_col, user_id).first
          if row
            clean = row.dup
            clean.delete(Lyn::Auth.password_column)
            clean.delete("password")
            clean.delete("password_hash")
            user = clean
          end
        end

        if user.nil?
          matched = Lyn::Auth.impersonatable_accounts(200).find { |u| u[id_col].to_s == uid_str || u["id"].to_s == uid_str }
          user = matched.dup if matched
        end
        user ||= { id_col => user_id }

        all_roles = list_roles.each_with_object({}) { |r, h| h[r["id"]] = r }
        groups = []
        role_sources = Hash.new { |h, k| h[k] = [] }

        list_user_groups.each do |g|
          next unless g["memberIds"].include?(uid_str)
          groups << { "id" => g["id"], "slug" => g["slug"], "name" => g["name"] }
          g["roleIds"].each { |rid| role_sources[rid] << "group: #{g['name']}" }
        end

        # Direct user_roles rows
        direct_user_role_ids(uid_str).each do |rid|
          role_sources[rid] << "direct assignment"
        end

        # Match user['role'] slug to lyn_roles.slug
        direct_slug = user["role"].to_s.strip.downcase
        unless direct_slug.empty?
          norm_slug = slugify(direct_slug)
          all_roles.each do |rid, r|
            r_slug = r["slug"].downcase
            role_sources[rid] << "user.role (#{direct_slug})" if r_slug == direct_slug || r_slug == norm_slug
          end
        end

        effective_roles = role_sources.filter_map do |rid, sources|
          r = all_roles[rid]
          next unless r
          {
            "id" => rid,
            "slug" => r["slug"],
            "name" => r["name"],
            "sources" => sources.uniq,
            "permissions" => r["permissions"]
          }
        end

        {
          "user" => user,
          "groups" => groups,
          "roles" => effective_roles,
          "permissions" => effective_permissions(user)
        }
      end

      # -----------------------------------------------------------------------
      # Pattern Matching & Normalization Helpers

      def matches?(granted, needed)
        g = normalize_key(granted)
        n = normalize_key(needed)
        return false if g.empty? || n.empty?
        return true if g == "*" || g == n
        return n.start_with?(g[0...-1]) if g.end_with?(".*", ":*")

        false
      end
      alias matches matches?

      def split_keys(raw)
        raw.to_s.split(/[|,]+/).map { |p| normalize_key(p) }.reject(&:empty?).uniq
      end

      def normalize_key(key)
        key.to_s.strip.downcase
      end

      def category_of(key)
        return "System" if key == "*"
        [".", ":"].each do |sep|
          idx = key.index(sep)
          return humanize_word(key[0, idx]) if idx && idx > 0
        end
        "General"
      end

      def humanize_key(key)
        return "Full Access (All Permissions)" if key == "*"
        key.split(/[.:]+/).map { |part| humanize_word(part) }.join(" — ")
      end

      private

      def use_db?
        db_available?
      end

      def init_mem_store!
        @mem ||= {
          role_seq: 0,
          group_seq: 0,
          permissions: {},
          roles: {},
          role_permissions: {},
          groups: {},
          group_roles: {},
          group_members: {},
          user_roles: {}
        }
      end

      def list_custom_permissions
        if use_db?
          return [] unless Lyn::Db.table_exists?(TABLE_PERMISSIONS)
          Lyn::Db.table(TABLE_PERMISSIONS).order_by("perm_key", :asc).get
        else
          @mutex.synchronize do
            return [] unless @mem
            @mem[:permissions].values.sort_by { |r| r["perm_key"] }
          end
        end
      end

      def build_group_payload(g, rids, mids, roles_by_id)
        role_objs = []
        eff_perms = []
        rids.each do |rid|
          r = roles_by_id[rid]
          next unless r
          role_objs << {
            "id" => r["id"],
            "slug" => r["slug"],
            "name" => r["name"],
            "permissionCount" => r["permissionCount"]
          }
          eff_perms.concat(r["permissions"])
        end
        {
          "id" => g["id"].to_i,
          "slug" => g["slug"].to_s,
          "name" => g["name"].to_s,
          "description" => g["description"].to_s,
          "roleIds" => rids & roles_by_id.keys,
          "roles" => role_objs,
          "memberIds" => mids,
          "memberCount" => mids.length,
          "effectivePermissions" => normalize_list(eff_perms)
        }
      end

      def direct_user_role_ids(uid_str)
        if use_db?
          return [] unless Lyn::Db.table_exists?(TABLE_USER_ROLES)
          Lyn::Db.table(TABLE_USER_ROLES).where("user_id", uid_str).get.map { |r| r["role_id"].to_i }
        else
          @mutex.synchronize { @mem ? (@mem[:user_roles][uid_str] || []).dup : [] }
        end
      end

      def db_user_role_ids(user)
        role_ids = []
        uid = extract_user_id(user)
        role_slug = read_user_attr(user, :role).to_s.strip.downcase

        if uid && !uid.to_s.empty?
          uid_str = uid.to_s
          if [TABLE_GROUPS, TABLE_GROUP_MEMBERS, TABLE_GROUP_ROLES].all? { |table| Lyn::Db.table_exists?(table) }
            gids = existing_ids(TABLE_GROUPS, Lyn::Db.table(TABLE_GROUP_MEMBERS).where("user_id", uid_str).get.map { |r| r["group_id"].to_i })
            unless gids.empty?
              Lyn::Db.table(TABLE_GROUP_ROLES).where("group_id", "IN", gids).get.each do |gr|
                role_ids << gr["role_id"].to_i
              end
            end
          end
          if Lyn::Db.table_exists?(TABLE_USER_ROLES)
            Lyn::Db.table(TABLE_USER_ROLES).where("user_id", uid_str).get.each do |ur|
              role_ids << ur["role_id"].to_i
            end
          end
          role_ids = existing_ids(TABLE_ROLES, role_ids)
        end

        unless role_slug.empty?
          norm_slug = slugify(role_slug)
          row = Lyn::Db.table(TABLE_ROLES).where("slug", role_slug).first
          row ||= Lyn::Db.table(TABLE_ROLES).where("slug", norm_slug).first if norm_slug != role_slug
          role_ids << row["id"].to_i if row
        end

        role_ids.uniq
      end

      # Those of the ids that a table has: a row can name a role or a group that is gone
      def existing_ids(table, ids)
        ids.empty? ? [] : Lyn::Db.table(table).where("id", "IN", ids.uniq).get.map { |row| row["id"].to_i }
      end

      def mem_user_role_ids(user)
        role_ids = []
        uid = extract_user_id(user)
        role_slug = read_user_attr(user, :role).to_s.strip.downcase

        if uid && !uid.to_s.empty?
          uid_str = uid.to_s
          @mem[:group_members].each do |gid, mids|
            role_ids.concat(@mem[:group_roles][gid] || []) if mids.include?(uid_str)
          end
          role_ids.concat(@mem[:user_roles][uid_str] || [])
        end

        unless role_slug.empty?
          norm_slug = slugify(role_slug)
          hit = @mem[:roles].values.find { |r| r["slug"].downcase == role_slug || r["slug"].downcase == norm_slug }
          role_ids << hit["id"] if hit
        end

        role_ids.uniq
      end

      def extract_user_id(user)
        id_col = Lyn::Auth.id_column
        read_user_attr(user, id_col) || read_user_attr(user, :id) || read_user_attr(user, :sub)
      end

      def read_user_attr(user, name)
        if user.is_a?(Hash)
          user.key?(name.to_s) ? user[name.to_s] : user[name.to_sym]
        elsif user.respond_to?(name)
          user.public_send(name)
        end
      end

      def user_cache_key(user)
        uid = extract_user_id(user)
        role = read_user_attr(user, :role).to_s
        return nil if uid.nil? || uid.to_s.empty?
        # The permissions on the user object are part of the result, so they are part of the key: the same id with other
        # permissions (two tables' users, a narrowed token) must not get this one's
        direct = read_user_attr(user, :permissions)
        direct = direct.is_a?(Array) ? direct.map(&:to_s).sort : []
        ["u", uid.to_s, role, direct]
      end

      def normalize_list(list)
        list.filter_map do |item|
          next unless item.is_a?(String) || item.is_a?(Symbol)
          k = normalize_key(item)
          k.empty? ? nil : k
        end.uniq.sort
      end

      def humanize_word(word)
        word.to_s.gsub(/([a-z])([A-Z])/, '\1 \2').tr("_-", " ").strip.split(/\s+/).map(&:capitalize).join(" ")
      end

      def slugify(text)
        slug = text.to_s.gsub(/[^a-zA-Z0-9]+/, "_").gsub(/\A_+|_+\z/, "").downcase
        slug.empty? ? "custom" : slug
      end

      def map_def_line_ranges(code)
        out = []
        code.scan(/^[ \t]*def\s+([A-Za-z_][A-Za-z0-9_]*)/) do
          m = Regexp.last_match
          line = code[0, m.begin(0)].count("\n") + 1
          out << { name: m[1], line: line }
        end
        out
      end

      def enclosing_def_at_line(def_map, line)
        current = ""
        def_map.each do |fn|
          break if fn[:line] > line
          current = fn[:name]
        end
        current
      end

      def comment_line_at?(code, offset)
        line_start = code.rindex("\n", offset)
        prefix = line_start ? code[(line_start + 1)...offset] : code[0...offset]
        prefix.lstrip.start_with?("#")
      end

      def inside_jsx_return?(code, offset)
        prefix = code[0, offset]
        last_return = prefix.rindex("return")
        if last_return
          after = prefix[last_return..]
          return true if after.match?(/return\s*\(?\s*</m)
        end
        # Also detect implicit JSX return inside a `def` without explicit `return`
        last_tag = prefix.rindex(/<[A-Za-z][^>]*>/)
        last_def = prefix.rindex(/^[ \t]*def\s+[A-Z]/)
        !!(last_tag && last_def && last_tag > last_def)
      end
    end
  end
end
