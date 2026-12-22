# frozen_string_literal: true

require "json"
require "cgi"
require "ipaddr"
require "securerandom"
require "uri"
require_relative "admin"
require_relative "auth"
require_relative "db"
require_relative "env"
require_relative "errors"
require_relative "permissions"
require_relative "version"
require_relative "http/response"
require_relative "http/request"
require_relative "cache"

module Lyn
  # Built-in Application Admin Console served at `/_lyn/admin`.
  #
  # Automatically discovers app admin HTTP endpoints (`route`), server functions (RPC),
  # admin-only `.lynr` functions marked with `admin(...)`, and programmatically registered
  # callables (`Lyn::Admin.register`), groups them into top-level tabs, and renders typed
  # interactive views (stats, table, chart, log, detail, form, import, action, custom) plus
  # Granular RBAC Access Control and built-in interactive Documentation.
  class AdminPanel
    PREFIX = "/_lyn/admin"
    HEADER = "x-lyn-admin"
    HOSTS_ENV = "LYN_ADMIN_HOSTS"
    COOKIE_NAME = "_lyn_admin_session"
    MAX_LOGIN_ATTEMPTS = 10
    LOGIN_WINDOW_SECS = 60
    MAX_LOGIN_BUCKETS = 4096
    # Failed logins to one account, from any address: guessing spread over many addresses stops here. Higher than the
    # per-address limit, so a few mistakes by someone else don't lock the account's owner out.
    MAX_ACCOUNT_FAILURES = 30
    ACCOUNT_WINDOW_SECS = 300
    # Roles that are administrators of the whole console
    ADMIN_ROLES = %w[admin super superadmin super_admin owner].freeze
    # The ability that lets someone who isn't one of those manage roles and groups, within their own permissions
    RBAC_ABILITY = "admin.rbac"

    @login_mutex = Mutex.new
    @login_buckets = {}
    @dummy_hash = nil

    class << self
      def env_credentials?
        %w[LYN_ADMIN_PASSWORD_HASH LYN_ADMIN_PASSWORD].any? do |k|
          v = env_str(k)
          !v.nil? && !v.empty?
        end
      end

      def env_str(key)
        v = Lyn::Env.get(key)
        v = ENV[key] if v.nil? || v.to_s.strip.empty?
        s = v.to_s.strip
        s.empty? ? nil : s
      end

      def reset_rate_limits!
        @login_mutex.synchronize { @login_buckets.clear }
      end

      # [allowed, seconds to wait]. Counts the attempt, before the password is checked: requests sent at the same
      # moment can't all slip past the count.
      def check_login_rate_limit(ip)
        count_login("ip:#{Http::Request.network_key(ip)}", MAX_LOGIN_ATTEMPTS, LOGIN_WINDOW_SECS)
      end

      def check_account_rate_limit(identity)
        count_login(account_bucket(identity), MAX_ACCOUNT_FAILURES, ACCOUNT_WINDOW_SECS)
      end

      def clear_login_rate_limit(ip, identity = nil)
        @login_mutex.synchronize do
          @login_buckets.delete("ip:#{Http::Request.network_key(ip)}")
          @login_buckets.delete(account_bucket(identity)) if identity
        end
      end

      def account_bucket(identity)
        "account:#{OpenSSL::Digest::SHA256.hexdigest(identity.to_s.strip.downcase)}"
      end
      private :account_bucket

      def count_login(key, max, window)
        now = Time.now.to_f
        @login_mutex.synchronize do
          if @login_buckets.size >= MAX_LOGIN_BUCKETS
            @login_buckets.delete_if do |k, hits|
              hits.empty? || now - hits.last > (k.start_with?("account:") ? ACCOUNT_WINDOW_SECS : LOGIN_WINDOW_SECS)
            end
            # Nearly all still live (a flood of addresses or names): those with the fewest attempts go, so memory stays
            # bounded and the account under attack keeps its count
            if @login_buckets.size >= MAX_LOGIN_BUCKETS
              @login_buckets.min_by(MAX_LOGIN_BUCKETS / 2) { |_, hits| hits.length }.each { |k, _| @login_buckets.delete(k) }
            end
          end
          bucket = (@login_buckets[key] ||= [])
          bucket.reject! { |t| now - t > window }
          return [false, [1, (window - (now - bucket.first)).ceil].max] if bucket.length >= max
          bucket << now
        end
        # With a shared Lyn::Cache store the limit holds across processes too
        return [false, window] if Lyn::Cache.within_limit?("login:#{key}", max, window) == false
        [true, 0]
      end
      private :count_login

      # Same cost as a real hash, so an unknown account takes as long to refuse as a wrong password
      def dummy_hash
        Lyn::Auth.dummy_password_hash
      end
    end

    attr_reader :prefix, :title

    def initialize(
      project,
      title: "Lyn Admin",
      guard: nil,
      ability: nil,
      authenticate: nil,
      built_in_login: true,
      require_login: nil,
      auto_discover: true,
      include_all: false,
      allow_loopback_dev: false,
      allowed_hosts: [],
      prefix: PREFIX,
      rpc_path: "/_lyn/rpc",
      studio_url: nil
    )
      @project = project
      @title = title.to_s.strip.empty? ? "Lyn Admin" : title.to_s.strip
      @guard = guard
      @ability = ability.nil? || ability.to_s.strip.empty? ? nil : ability.to_s.strip
      @authenticate = authenticate
      @built_in_login = !!built_in_login
      @require_login = require_login.nil? ? nil : !!require_login
      @auto_discover = !!auto_discover
      @include_all = !!include_all
      @allow_loopback_dev = !!allow_loopback_dev
      @allowed_hosts = Array(allowed_hosts).map(&:to_s)
      clean = "/" + prefix.to_s.gsub(%r{\A/+|/+\z}, "")
      @prefix = clean == "/" ? PREFIX : clean
      @rpc_path = rpc_path.to_s
      @studio_url = studio_url
    end

    def handles?(path)
      path == @prefix || path.start_with?("#{@prefix}/")
    end

    def handle(request)
      @project.refresh! if @project.config.hot_reload
      sub = request.path.delete_prefix(@prefix)
      is_api = sub.start_with?("/api/")

      # Always enforce Host allow-list (and, in unauthenticated dev mode, a visitor at this machine)
      if (host_err = host_error(request))
        return with_security_headers(host_err)
      end

      if @allow_loopback_dev && !access_configured? && !request.local_visitor?
        return with_security_headers(not_local(request))
      end

      # Built-in login page and auth endpoints (accessible before admin session exists)
      if sub == "/login"
        unless %w[GET HEAD].include?(request.method)
          return with_security_headers(
            Http::Response.json({ "ok" => false, "error" => "Method Not Allowed" }, status: 405, headers: { "allow" => "GET, HEAD" })
          )
        end
        html = request.method == "HEAD" ? "" : render_login_html(request)
        return with_security_headers(Http::Response.html(html))
      end

      if %w[/api/login /api/logout /api/dev-login].include?(sub)
        if (call_err = require_admin_call(request))
          return with_security_headers(call_err)
        end
        res = case sub
              when "/api/login" then api_login(request)
              when "/api/dev-login" then api_dev_login(request)
              else api_logout(request)
              end
        return with_security_headers(res)
      end

      # Hydrate active user (from admin session cookie, auth_resolver, or middleware)
      active_user = resolve_active_user(request)

      Lyn::Auth.with_user(active_user) do
        if (refused = access_error(request, is_api, active_user))
          return with_security_headers(refused)
        end

        if sub.empty? || sub == "/"
          unless %w[GET HEAD].include?(request.method)
            return with_security_headers(
              Http::Response.json({ "ok" => false, "error" => "Method Not Allowed" }, status: 405, headers: { "allow" => "GET, HEAD" })
            )
          end
          html = request.method == "HEAD" ? "" : render_html
          return with_security_headers(Http::Response.html(html))
        end

        if is_api
          if (call_err = require_admin_call(request))
            return with_security_headers(call_err)
          end
          action = sub.delete_prefix("/api/")
          return with_security_headers(handle_api(action, request, active_user))
        end

        with_security_headers(Http::Response.text("Not Found", status: 404))
      end
    end

    # Discovers all admin HTTP endpoints, public RPCs, admin-only `.lynr` functions, and registered handlers.
    def discover(filter_by_current_user: false, user: nil)
      @project.refresh! if @project.config.hot_reload

      items = []
      handlers = {}
      seen_fn_lower = {}

      # 1. HTTP Endpoints (`route "/..."`)
      @project.endpoint_routes.each do |ep|
        fn = ep.fn_def
        key_lower = fn.name.downcase
        seen_fn_lower[key_lower] = true
        built = inspect_function(fn, kind: "endpoint", mod: ep.mod, endpoint: ep, file: ep.file)
        next unless built
        next if filter_by_current_user && !can_user_access_item?(built[:item], user)

        items << built[:item]
        handlers[built[:item]["id"]] = { mod: ep.mod, fn_def: fn, endpoint: ep, meta: built[:item] }
      end

      # 2. Public Server Functions (RPCs called from browser event handlers)
      @project.compiled_files.each do |file, cf|
        mod = @project.modules[file]
        cf.functions.each do |fn|
          next unless fn.called_from_handlers
          next if seen_fn_lower[fn.name.downcase]

          seen_fn_lower[fn.name.downcase] = true
          built = inspect_function(fn, kind: "rpc", mod: mod, endpoint: nil, file: file)
          next unless built
          next if filter_by_current_user && !can_user_access_item?(built[:item], user)

          items << built[:item]
          handlers[built[:item]["id"]] = { mod: mod, fn_def: fn, endpoint: nil, meta: built[:item] }
        end
      end

      # 3. Admin-only plain `.lynr` functions (not endpoints and not called from browser JSX, explicitly `admin(...)`)
      @project.compiled_files.each do |file, cf|
        mod = @project.modules[file]
        cf.functions.each do |fn|
          next if seen_fn_lower[fn.name.downcase]
          next unless fn.admin

          seen_fn_lower[fn.name.downcase] = true
          built = inspect_function(fn, kind: "admin_rpc", mod: mod, endpoint: nil, file: file)
          next unless built
          next if filter_by_current_user && !can_user_access_item?(built[:item], user)

          items << built[:item]
          handlers[built[:item]["id"]] = { mod: mod, fn_def: fn, endpoint: nil, meta: built[:item] }
        end
      end

      # 4. Programmatically registered handlers via `Lyn::Admin.register(...)`
      Lyn::Admin.registered.each do |reg_id, entry|
        handler = entry[:handler]
        meta = entry[:meta]
        loc = handler.respond_to?(:source_location) ? handler.source_location : nil
        source = loc ? "#{relative_file(loc[0])}:#{loc[1]}" : ""
        item = build_registered_item(
          id: "registered:#{reg_id}",
          fn_name: reg_id,
          handler: handler,
          admin_meta: meta,
          source: source
        )
        next if filter_by_current_user && !can_user_access_item?(item, user)

        items << item
        handlers[item["id"]] = { callable: handler, meta: item }
      end

      # Sort items within groups
      items.sort_by! { |it| [it["order"].to_i, it["title"].downcase, it["id"]] }

      # Aggregate groups with metadata from `Lyn::Admin.group()` and item `groupOrder`
      registered_groups = Lyn::Admin.groups
      group_map = {}
      items.each do |it|
        gkey = it["group"].downcase
        reg = registered_groups[gkey]
        if !group_map.key?(gkey)
          gname = reg ? reg["name"] : it["group"]
          group_map[gkey] = {
            "name" => gname,
            "slug" => slugify(gname),
            "icon" => reg ? reg["icon"] : "",
            "order" => reg ? reg["order"] : (it["groupOrder"] || it["order"]),
            "description" => reg ? reg["description"] : "",
            "count" => 0,
            "types" => {}
          }
        elsif reg.nil? && it["groupOrder"] && it["groupOrder"] < group_map[gkey]["order"]
          group_map[gkey]["order"] = it["groupOrder"]
        end
        group_map[gkey]["count"] += 1
        t = it["type"]
        group_map[gkey]["types"][t] = (group_map[gkey]["types"][t] || 0) + 1
      end

      groups = group_map.values.sort_by { |g| [g["order"].to_i, g["name"].downcase] }

      { groups: groups, items: items, handlers: handlers }
    end

    private

    def inspect_function(fn, kind:, mod:, endpoint:, file:)
      if fn.admin
        adm = fn.admin.meta
        return nil if adm.hidden

        method_str = endpoint ? (endpoint.methods.first || "GET") : "POST"
        id = endpoint ? "endpoint:#{method_str}:#{endpoint.pattern}" : "#{kind}:#{fn.name}"
        source = "#{relative_file(file)}:#{fn.line}"
        return { item: build_fn_item(id, kind, fn, adm, endpoint, source, "attribute") }
      end

      return nil unless @include_all || (@auto_discover && matches_admin_convention?(fn, endpoint, file))

      inferred = infer_admin_meta(fn, endpoint, file)
      method_str = endpoint ? (endpoint.methods.first || "GET") : "POST"
      id = endpoint ? "endpoint:#{method_str}:#{endpoint.pattern}" : "#{kind}:#{fn.name}"
      source = "#{relative_file(file)}:#{fn.line}"
      { item: build_fn_item(id, kind, fn, inferred, endpoint, source, @include_all ? "all" : "convention") }
    end

    def matches_admin_convention?(fn, endpoint, file)
      if endpoint
        p = endpoint.pattern.downcase
        return true if p == "/admin" || p.start_with?("/admin/") || p == "/api/admin" || p.start_with?("/api/admin/") || p.include?("/admin/")
      end
      return true if fn.name.downcase.start_with?("admin_")
      return true if file.to_s.downcase.include?("/admin/")
      if fn.auth && fn.auth.ability && fn.auth.ability.to_s.downcase.include?("admin")
        return true
      end
      false
    end

    def infer_admin_meta(fn, endpoint, file)
      group = "General"
      if endpoint
        segs = endpoint.pattern.split("/").reject { |s| s.empty? || s.start_with?("{", ":") }
        segs.shift while !segs.empty? && %w[api admin].include?(segs.first.downcase)
        group = humanize(segs.first) unless segs.empty?
      else
        dir_seg = File.basename(File.dirname(file.to_s))
        group = humanize(dir_seg) unless %w[ui api actions admin pages .].include?(dir_seg.downcase)
      end

      lower = fn.name.downcase
      method = endpoint ? (endpoint.methods.first || "GET").upcase : "POST"
      has_params = fn.params.any? { |p| !request_param_name?(p.name) }
      has_upload = fn.params.any? { |p| upload_param_name?(p.name) }

      path_lower = endpoint ? endpoint.pattern.downcase : ""
      type = if (has_upload && "#{lower} #{path_lower}".match?(/(import|csv|bulk)/)) || lower.match?(/\A(import_|csv_import|bulk_import)/)
               Lyn::Admin::IMPORT
             elsif lower.match?(/(stats|metrics|kpi|summary|overview|counts)/)
               Lyn::Admin::STATS
             elsif lower.match?(/(audit|log|logs|activity|activities|events|feed|history)/)
               Lyn::Admin::LOG
             elsif lower.match?(/(chart|breakdown|series|trend|distribution)/)
               Lyn::Admin::CHART
             elsif lower.match?(/(health|status|info|config|detail|inspect|get_|show_)/)
               Lyn::Admin::DETAIL
             elsif method == "GET" || lower.match?(/\A(list_|all_|search_|find_|browse_|fetch_)/)
               Lyn::Admin::TABLE
             elsif method == "DELETE" || lower.match?(/\A(delete_|remove_|purge_|prune_|clear_|reset_|flush_|run_|trigger_|dispatch_|revoke_|suspend_|ban_)/)
               Lyn::Admin::ACTION
             else
               has_params ? Lyn::Admin::FORM : Lyn::Admin::ACTION
             end

      danger = method == "DELETE" || lower.match?(/(delete|remove|purge|prune|flush|revoke|reset|drop|destroy|ban|suspend)/)

      Lyn::Admin.new(
        group: group,
        type: type,
        title: humanize(fn.name),
        danger: danger,
        confirm: danger ? "Are you sure you want to run #{humanize(fn.name)}?" : nil
      )
    end

    def build_fn_item(id, kind, fn, admin_meta, endpoint, source, discovery)
      title = admin_meta.title && !admin_meta.title.strip.empty? ? admin_meta.title.strip : humanize(fn.name)
      desc = !admin_meta.description.strip.empty? ? admin_meta.description.strip : fn.doc.to_s
      placeholders = endpoint ? endpoint.param_names : []
      params = extract_fn_params(fn.params, admin_meta.fields, placeholders, endpoint, admin_meta.type)

      auth_ability = admin_meta.ability
      if auth_ability.nil? && fn.auth && fn.auth.ability
        auth_ability = fn.auth.ability.to_s
      end
      if auth_ability.nil? && !Array(fn.permissions).empty?
        first_enforced = fn.permissions.find(&:enforce)
        auth_ability = first_enforced.key if first_enforced
      end

      attrs = []
      attrs << "auth(#{fn.auth.ability.inspect})" if fn.auth
      Array(fn.permissions).each { |p| attrs << "permission(#{p.key.inspect})" }
      attrs << "rate_limit(#{fn.rate_limit.max}/#{fn.rate_limit.per}s)" if fn.rate_limit

      finalize_item(
        id: id,
        kind: kind,
        fn_name: fn.name,
        admin_meta: admin_meta,
        title: title,
        description: desc,
        method_str: endpoint ? (endpoint.methods.first || "GET") : "POST",
        path: endpoint ? endpoint.pattern : nil,
        placeholders: placeholders,
        params: params,
        ability: auth_ability,
        attributes: attrs,
        source: source,
        discovery: discovery
      )
    end

    def build_registered_item(id:, fn_name:, handler:, admin_meta:, source:)
      title = admin_meta.title && !admin_meta.title.strip.empty? ? admin_meta.title.strip : humanize(fn_name)
      desc = admin_meta.description.strip
      params = extract_callable_params(handler, admin_meta.fields, admin_meta.type)

      finalize_item(
        id: id,
        kind: "admin_rpc",
        fn_name: fn_name,
        admin_meta: admin_meta,
        title: title,
        description: desc,
        method_str: "POST",
        path: nil,
        placeholders: [],
        params: params,
        ability: admin_meta.ability,
        attributes: ["Lyn::Admin.register"],
        source: source,
        discovery: "registered"
      )
    end

    def finalize_item(id:, kind:, fn_name:, admin_meta:, title:, description:, method_str:, path:, placeholders:, params:, ability:, attributes:, source:, discovery:)
      has_upload = params.any? { |p| p["input"] == "file" }
      has_required = params.any? { |p| p["required"] && (p["default"].nil? || p["default"] == "") }
      auto_load = admin_meta.auto_load.nil? ? (Lyn::Admin.default_auto_load?(admin_meta.type) && !has_required) : admin_meta.auto_load

      default_submit = case admin_meta.type
                       when Lyn::Admin::TABLE, Lyn::Admin::LOG then "Load"
                       when Lyn::Admin::STATS, Lyn::Admin::CHART, Lyn::Admin::DETAIL then "Fetch"
                       when Lyn::Admin::FORM then "Submit"
                       when Lyn::Admin::ACTION then "Run Action"
                       when Lyn::Admin::IMPORT then "Import CSV"
                       else "Execute"
                       end

      {
        "id" => id,
        "kind" => kind,
        "group" => admin_meta.group,
        "groupSlug" => slugify(admin_meta.group),
        "groupOrder" => admin_meta.group_order,
        "type" => admin_meta.type,
        "title" => title,
        "description" => description,
        "icon" => admin_meta.icon,
        "order" => admin_meta.order,
        "ability" => ability,
        "method" => method_str,
        "path" => path,
        "fn" => fn_name,
        "placeholders" => placeholders,
        "hasUpload" => has_upload,
        "params" => params,
        "columns" => admin_meta.columns,
        "attributes" => attributes,
        "source" => source,
        "confirm" => admin_meta.confirm,
        "danger" => admin_meta.danger,
        "autoLoad" => auto_load,
        "submitLabel" => (admin_meta.submit_label && !admin_meta.submit_label.strip.empty?) ? admin_meta.submit_label.strip : default_submit,
        "discovery" => discovery
      }
    end

    def extract_fn_params(fn_params, field_overrides, placeholders, endpoint, admin_type)
      from_path = placeholders.each_with_object({}) { |n, h| h[n] = true }
      out = []
      fn_params.each do |p|
        next if %i[rest keyrest].include?(p.kind)
        next if request_param_name?(p.name)

        override = field_overrides[p.name] || {}
        optional = %i[opt keyopt].include?(p.kind)
        default_val, ruby_type = parse_default_literal(p.default_code)
        is_upload = upload_param_name?(p.name) || override["type"].to_s.downcase == "file"

        if override["type"]
          input = override["type"].to_s.strip.downcase
        elsif is_upload
          input = "file"
        else
          input = infer_input_type(p.name, ruby_type)
        end

        source = "arg"
        if endpoint
          if from_path[p.name]
            source = "path"
          elsif is_upload
            source = "file"
          elsif !%w[GET DELETE HEAD].include?((endpoint.methods.first || "GET").upcase)
            source = "body"
          else
            source = "query"
          end
        end

        options, input = parse_field_options(override, input)
        ruby_type = "bool" if input == "checkbox" && ruby_type == "any"
        ruby_type = "int" if input == "number" && override["step"].to_s == "1" && ruby_type == "any"

        out << {
          "name" => p.name,
          "label" => override["label"].is_a?(String) ? override["label"] : humanize(p.name),
          "rubyType" => ruby_type,
          "input" => input,
          "source" => source,
          "required" => override.key?("required") ? !!override["required"] : !optional,
          "nullable" => default_val.nil? && optional,
          "default" => override.key?("default") ? override["default"] : default_val,
          "placeholder" => override["placeholder"].is_a?(String) ? override["placeholder"] : "",
          "help" => override["help"].is_a?(String) ? override["help"] : "",
          "options" => options,
          "min" => override["min"],
          "max" => override["max"],
          "step" => override["step"] || (ruby_type == "int" ? "1" : (ruby_type == "float" ? "any" : nil)),
          "rows" => override["rows"] ? override["rows"].to_i : 3
        }
      end
      out
    end

    def extract_callable_params(handler, field_overrides, _admin_type)
      return [] unless handler.respond_to?(:parameters)

      out = []
      handler.parameters.each do |kind, sym_name|
        next if %i[rest keyrest block].include?(kind) || sym_name.nil?
        name = sym_name.to_s
        next if request_param_name?(name)

        override = field_overrides[name] || {}
        optional = %i[opt key keyopt].include?(kind)
        ruby_type = infer_ruby_type_from_override(override)
        is_upload = upload_param_name?(name) || override["type"].to_s.downcase == "file"
        input = override["type"] ? override["type"].to_s.strip.downcase : (is_upload ? "file" : infer_input_type(name, ruby_type))
        options, input = parse_field_options(override, input)

        out << {
          "name" => name,
          "label" => override["label"].is_a?(String) ? override["label"] : humanize(name),
          "rubyType" => ruby_type,
          "input" => input,
          "source" => "arg",
          "required" => override.key?("required") ? !!override["required"] : !optional,
          "nullable" => optional,
          "default" => override.key?("default") ? override["default"] : nil,
          "placeholder" => override["placeholder"].is_a?(String) ? override["placeholder"] : "",
          "help" => override["help"].is_a?(String) ? override["help"] : "",
          "options" => options,
          "min" => override["min"],
          "max" => override["max"],
          "step" => override["step"] || (ruby_type == "int" ? "1" : (ruby_type == "float" ? "any" : nil)),
          "rows" => override["rows"] ? override["rows"].to_i : 3
        }
      end
      out
    end

    def parse_field_options(override, input)
      options = []
      raw_opts = override["options"]
      if raw_opts.is_a?(Array)
        raw_opts.each do |v|
          if v.is_a?(Hash) && (v.key?("value") || v.key?(:value))
            val = v.key?("value") ? v["value"] : v[:value]
            lbl = v.key?("label") ? v["label"] : (v[:label] || val)
            options << { "value" => val.to_s, "label" => lbl.to_s }
          else
            options << { "value" => v.to_s, "label" => v.to_s }
          end
        end
        input = "select" unless override["type"]
      elsif raw_opts.is_a?(Hash)
        raw_opts.each { |k, v| options << { "value" => k.to_s, "label" => v.to_s } }
        input = "select" unless override["type"]
      end
      [options, input]
    end

    def parse_default_literal(code)
      return [nil, "any"] if code.nil? || code.to_s.strip.empty?

      s = code.to_s.strip
      return [true, "bool"] if s == "true"
      return [false, "bool"] if s == "false"
      return [nil, "any"] if s == "nil"
      return [s.to_i, "int"] if s.match?(/\A-?\d+\z/)
      return [s.to_f, "float"] if s.match?(/\A-?\d+\.\d+\z/)
      if (s.start_with?('"') && s.end_with?('"')) || (s.start_with?("'") && s.end_with?("'"))
        return [s[1...-1], "string"]
      end
      return [[], "array"] if s == "[]"
      return [{}, "array"] if s == "{}"

      [nil, "any"]
    end

    def infer_ruby_type_from_override(override)
      d = override["default"]
      return "bool" if d == true || d == false || override["type"].to_s == "checkbox"
      return "int" if d.is_a?(Integer)
      return "float" if d.is_a?(Float)
      return "array" if d.is_a?(Array) || d.is_a?(Hash) || override["type"].to_s == "json"
      return "string" if d.is_a?(String)
      "any"
    end

    # -------------------------------------------------------------------------
    # API Dispatch

    def handle_api(action, request, active_user)
      if (action == "rbac" || action.start_with?("rbac/")) && !rbac_manager?(request, active_user)
        return Http::Response.json(
          { "ok" => false, "error" => "Managing access control needs an admin role or the '#{RBAC_ABILITY}' permission" }, status: 403
        )
      end

      case action
      when "schema" then api_schema(request, active_user)
      when "invoke" then api_invoke(request, active_user)
      when "rbac" then api_rbac_state(request)
      when "rbac/permissions" then api_rbac_permissions(request, active_user)
      when "rbac/roles" then api_rbac_roles(request, active_user)
      when "rbac/groups" then api_rbac_groups(request, active_user)
      when "rbac/inspect" then api_rbac_inspect(request)
      else
        Http::Response.json({ "ok" => false, "error" => "Unknown admin API endpoint" }, status: 404)
      end
    rescue ArgumentError => e
      Http::Response.json({ "ok" => false, "error" => e.message }, status: 422)
    rescue AuthError => e
      Http::Response.json({ "ok" => false, "error" => e.message }, status: e.status)
    rescue StandardError => e
      msg = (@allow_loopback_dev || @project.config.debug?) ? e.message : "Internal Server Error"
      Http::Response.json({ "ok" => false, "error" => msg }, status: 500)
    end

    # -------------------------------------------------------------------------
    # Who may change access control

    # An administrator of the whole console: an admin role, the "admin" ability (a gate, abilities, can?) or every
    # permission ("*"). Signing in to the app is not enough.
    def console_admin?(user)
      return false if user.nil?
      roles = [read_user(user, :role), *Array(read_user(user, :roles))].map { |r| r.to_s.strip.downcase }
      return true if roles.any? { |r| ADMIN_ROLES.include?(r) }
      Lyn::Auth.can?("admin", user)
    end

    def read_user(user, name)
      if user.is_a?(Hash)
        user.key?(name.to_s) ? user[name.to_s] : user[name]
      elsif user.respond_to?(name)
        user.public_send(name)
      end
    end

    # Whether this request may change anything in access control, without limits: a console administrator, someone
    # the app's own authenticator or guard vouches for as such, or the developer on their own machine
    def rbac_superuser?(request, user)
      return true if console_admin?(user) || vouched_session?(request)
      return true if user.nil? && @guard # access_error has already had its yes
      @allow_loopback_dev && @guard.nil? && @ability.nil? && !should_require_login? && request.local_visitor?
    end

    # A session signed in with LYN_ADMIN_PASSWORD, or through authenticate: with no ability: to narrow it down
    def vouched_session?(request)
      sess = admin_session_user(request)
      return false if sess.nil?
      sess["id"] == ENV_ADMIN_ID || (!@authenticate.nil? && @ability.nil?)
    end

    def rbac_manager?(request, user)
      rbac_superuser?(request, user) || (!user.nil? && Lyn::Auth.can?(RBAC_ABILITY, user))
    end

    # Someone with RBAC_ABILITY can hand out only what they hold themselves, and can't touch a role or group that
    # holds more: otherwise "may edit roles" would mean "may become administrator".
    def require_held!(request, user, *permission_lists)
      return if rbac_superuser?(request, user)
      missing = permission_lists.flatten.map(&:to_s).uniq.find do |key|
        !key.match?(/\A[A-Za-z0-9][A-Za-z0-9._:*-]{0,188}\z/) || !Lyn::Auth.can?(key, user)
      end
      raise AuthError.new("You can't manage '#{missing.to_s[0, 100]}': you don't hold it yourself", 403) if missing
    end

    def role_permissions(role_ids)
      wanted = Array(role_ids).map(&:to_i)
      Lyn::Permissions.list_roles.select { |r| wanted.include?(r["id"]) }.flat_map { |r| r["permissions"] }
    end

    def group_permissions(group_id)
      group = Lyn::Permissions.get_user_group(group_id)
      group ? role_permissions(group["roleIds"]) : []
    end

    def api_schema(_request, active_user)
      filter_by_user = !@ability.nil? || !@guard.nil?
      discovered = discover(filter_by_current_user: filter_by_user, user: active_user)
      items = discovered[:items]
      groups = discovered[:groups]

      by_type = Hash.new(0)
      ep_count = 0
      rpc_count = 0
      admin_rpc_count = 0
      items.each do |it|
        by_type[it["type"]] += 1
        case it["kind"]
        when "endpoint" then ep_count += 1
        when "rpc" then rpc_count += 1
        else admin_rpc_count += 1
        end
      end

      user_summary = normalize_user(active_user)
      logged_in = !user_summary.nil?

      perm_objects = Lyn::Permissions.discover_in_project(@project)
      roles_count = Lyn::Permissions.list_roles.length
      groups_count = Lyn::Permissions.list_user_groups.length

      studio_href = @studio_url.respond_to?(:call) ? @studio_url.call : @studio_url
      mode = (@guard || @ability || @authenticate || self.class.env_credentials?) ? "guarded" : "dev-loopback"

      Http::Response.json({
        "ok" => true,
        "title" => @title,
        "prefix" => @prefix,
        "framework" => "lyn-ruby",
        "rubyVersion" => RUBY_VERSION,
        "rpcPath" => @rpc_path,
        "studioUrl" => studio_href,
        "mode" => mode,
        "loggedIn" => logged_in,
        "loginAvailable" => has_auth_backend?,
        "user" => user_summary,
        "rbacSummary" => {
          "permissions" => perm_objects.length,
          "roles" => roles_count,
          "groups" => groups_count
        },
        "counts" => {
          "total" => items.length,
          "groups" => groups.length,
          "endpoints" => ep_count,
          "rpcs" => rpc_count,
          "adminRpcs" => admin_rpc_count,
          "byType" => by_type
        },
        "groups" => groups,
        "items" => items
      })
    end

    def api_invoke(request, active_user)
      unless request.method == "POST"
        return Http::Response.json({ "ok" => false, "error" => "Method Not Allowed" }, status: 405, headers: { "allow" => "POST" })
      end

      payload = request.json
      id = payload.is_a?(Hash) ? payload["id"].to_s.strip : ""
      if id.empty?
        return Http::Response.json({ "ok" => false, "error" => "Specify an admin item id" }, status: 400)
      end
      args = payload["args"].is_a?(Hash) ? payload["args"] : {}

      discovered = discover(filter_by_current_user: false, user: active_user)
      target = discovered[:handlers][id]
      unless target
        return Http::Response.json({ "ok" => false, "error" => "Unknown admin action '#{id}'" }, status: 404)
      end

      meta = target[:meta]
      unless can_user_access_item?(meta, active_user)
        return Http::Response.json({ "ok" => false, "error" => "Forbidden" }, status: 403)
      end

      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      begin
        result = if target[:callable]
                   invoke_registered_callable(target[:callable], args, request)
                 else
                   fn_def = target[:fn_def]
                   registry = @project.server_registry
                   registry.with_middleware(fn_def, request, active_user) do |req, acting|
                     registry.check_guard!(fn_def.name, args, req, acting) unless target[:endpoint]
                     registry.authorize!(fn_def, acting, req)
                     registry.run_where_it_belongs(fn_def, args, acting) { invoke_fn_def(target[:mod], fn_def, args, req) }
                   end
                 end
        ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000.0).round(2)

        if result.is_a?(Http::Response)
          raw = result.body_string
          body_val = begin
                       JSON.parse(raw)
                     rescue JSON::ParserError
                       raw
                     end
          return Http::Response.json(
            { "ok" => result.status < 400, "status" => result.status, "result" => body_val, "durationMs" => ms },
            status: result.status >= 400 ? result.status : 200
          )
        end

        Http::Response.json({ "ok" => true, "status" => 200, "result" => result, "durationMs" => ms })
      rescue ValidationError => e
        ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000.0).round(2)
        Http::Response.json(
          { "ok" => false, "status" => 422, "error" => e.message, "errors" => e.errors, "durationMs" => ms },
          status: 422
        )
      rescue RpcError => e
        ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000.0).round(2)
        body = { "ok" => false, "status" => e.status, "error" => e.message, "durationMs" => ms }
        body["data"] = e.data if e.data
        Http::Response.json(body, status: e.status)
      rescue StandardError => e
        ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000.0).round(2)
        msg = (@allow_loopback_dev || @project.config.debug?) ? e.message : "Internal Server Error"
        Http::Response.json({ "ok" => false, "status" => 500, "error" => msg, "durationMs" => ms }, status: 500)
      end
    end

    def invoke_fn_def(mod, fn_def, args_hash, request)
      str_args = args_hash.transform_keys(&:to_s)
      pos_entries = []
      kw_args = {}
      fn_def.params.each do |p|
        val = if request_param_name?(p.name)
                request
              elsif str_args.key?(p.name)
                str_args[p.name]
              else
                :__missing__
              end
        case p.kind
        when :req
          pos_entries << [p, val == :__missing__ ? nil : val]
        when :opt
          pos_entries << [p, val]
        when :keyreq
          kw_args[p.name.to_sym] = (val == :__missing__ ? nil : val)
        when :keyopt
          kw_args[p.name.to_sym] = val unless val == :__missing__
        end
      end
      last_present = pos_entries.rindex { |(p, v)| p.kind == :req || v != :__missing__ }
      pos_args = if last_present
                   pos_entries[0..last_present].map do |(p, v)|
                     v == :__missing__ ? parse_default_literal(p.default_code).first : v
                   end
                 else
                   []
                 end
      if kw_args.empty?
        mod.public_send(fn_def.name, *pos_args)
      else
        mod.public_send(fn_def.name, *pos_args, **kw_args)
      end
    end

    def invoke_registered_callable(callable, args_hash, request)
      params = callable.respond_to?(:parameters) ? callable.parameters : []
      return callable.call if params.empty?

      str_args = args_hash.transform_keys(&:to_s)
      pos = []
      kw = {}
      params.each do |kind, sym_name|
        next if %i[rest keyrest block].include?(kind) || sym_name.nil?
        name = sym_name.to_s
        val = if request_param_name?(name)
                request
              elsif str_args.key?(name)
                str_args[name]
              else
                :__missing__
              end
        case kind
        when :req
          pos << (val == :__missing__ ? nil : val)
        when :opt
          pos << val unless val == :__missing__
        when :keyreq
          kw[sym_name] = (val == :__missing__ ? nil : val)
        when :key, :keyopt
          kw[sym_name] = val unless val == :__missing__
        end
      end
      kw.empty? ? callable.call(*pos) : callable.call(*pos, **kw)
    end

    # -------------------------------------------------------------------------
    # RBAC API Endpoints

    def api_rbac_state(request)
      unless request.method == "GET"
        return Http::Response.json({ "ok" => false, "error" => "Method Not Allowed" }, status: 405, headers: { "allow" => "GET" })
      end

      storage_mode = Lyn::Permissions.ensure_tables!.to_s
      permissions = Lyn::Permissions.discover_in_project(@project)
      roles = Lyn::Permissions.list_roles
      groups = Lyn::Permissions.list_user_groups
      users = rbac_users

      Http::Response.json({
        "ok" => true,
        "dbAvailable" => true,
        "storageMode" => storage_mode,
        "permissions" => permissions,
        "roles" => roles,
        "groups" => groups,
        "users" => users
      })
    end

    def api_rbac_permissions(request, active_user)
      if request.method == "POST"
        body = request.json
        return Http::Response.json({ "ok" => false, "error" => "JSON payload required" }, status: 400) unless body.is_a?(Hash)

        saved = Lyn::Permissions.save_custom_permission(
          body["key"].to_s,
          label: body["label"].to_s,
          category: body["category"].to_s,
          description: body["description"].to_s
        )
        return Http::Response.json({ "ok" => true, "permission" => saved })
      end

      if request.method == "DELETE"
        body = request.json
        key = body.is_a?(Hash) ? body["key"].to_s : request.query["key"].to_s
        require_held!(request, active_user, key) # it is taken out of every role
        deleted = Lyn::Permissions.delete_custom_permission(key)
        return Http::Response.json({ "ok" => true, "deleted" => deleted })
      end

      Http::Response.json({ "ok" => false, "error" => "Method Not Allowed" }, status: 405, headers: { "allow" => "POST, DELETE" })
    end

    def api_rbac_roles(request, active_user)
      if request.method == "POST"
        body = request.json
        return Http::Response.json({ "ok" => false, "error" => "JSON payload required" }, status: 400) unless body.is_a?(Hash)

        id = body["id"].to_i > 0 ? body["id"].to_i : nil
        name = body["name"].to_s
        slug = body["slug"].is_a?(String) ? body["slug"] : nil
        description = body["description"].to_s
        perms = body["permissions"].is_a?(Array) ? body["permissions"].map(&:to_s) : []

        require_held!(request, active_user, perms, id ? role_permissions([id]) : [])
        role = if id
                 Lyn::Permissions.update_role(id, name: name, description: description, permissions: perms, slug: slug)
               else
                 Lyn::Permissions.create_role(name, slug: slug, description: description, permissions: perms)
               end
        return Http::Response.json({ "ok" => true, "role" => role })
      end

      if request.method == "DELETE"
        body = request.json
        id = body.is_a?(Hash) ? body["id"].to_i : request.query["id"].to_i
        return Http::Response.json({ "ok" => false, "error" => "Role id is required" }, status: 400) if id <= 0
        require_held!(request, active_user, role_permissions([id]))

        return Http::Response.json({ "ok" => true, "deleted" => Lyn::Permissions.delete_role(id) })
      end

      Http::Response.json({ "ok" => false, "error" => "Method Not Allowed" }, status: 405, headers: { "allow" => "POST, DELETE" })
    end

    def api_rbac_groups(request, active_user)
      if request.method == "POST"
        body = request.json
        return Http::Response.json({ "ok" => false, "error" => "JSON payload required" }, status: 400) unless body.is_a?(Hash)

        id = body["id"].to_i > 0 ? body["id"].to_i : nil
        name = body["name"].to_s
        slug = body["slug"].is_a?(String) ? body["slug"] : nil
        description = body["description"].to_s
        role_ids = body["roleIds"].is_a?(Array) ? body["roleIds"].map(&:to_i) : []
        member_ids = body["memberIds"].is_a?(Array) ? body["memberIds"].map(&:to_s) : []

        require_held!(request, active_user, role_permissions(role_ids), id ? group_permissions(id) : [])
        group = if id
                  Lyn::Permissions.update_user_group(id, name: name, description: description, role_ids: role_ids, member_ids: member_ids, slug: slug)
                else
                  Lyn::Permissions.create_user_group(name, slug: slug, description: description, role_ids: role_ids, member_ids: member_ids)
                end
        return Http::Response.json({ "ok" => true, "group" => group })
      end

      if request.method == "DELETE"
        body = request.json
        id = body.is_a?(Hash) ? body["id"].to_i : request.query["id"].to_i
        return Http::Response.json({ "ok" => false, "error" => "User group id is required" }, status: 400) if id <= 0
        require_held!(request, active_user, group_permissions(id))

        return Http::Response.json({ "ok" => true, "deleted" => Lyn::Permissions.delete_user_group(id) })
      end

      Http::Response.json({ "ok" => false, "error" => "Method Not Allowed" }, status: 405, headers: { "allow" => "POST, DELETE" })
    end

    def api_rbac_inspect(request)
      unless request.method == "GET"
        return Http::Response.json({ "ok" => false, "error" => "Method Not Allowed" }, status: 405, headers: { "allow" => "GET" })
      end

      raw_uid = request.query["userId"].to_s.strip
      return Http::Response.json({ "ok" => false, "error" => "Specify userId" }, status: 400) if raw_uid.empty?

      uid = raw_uid.match?(/\A\d+\z/) ? raw_uid.to_i : raw_uid
      info = Lyn::Permissions.inspect_user(uid)
      check_key = request.query["check"].to_s.strip
      unless check_key.empty?
        info["check"] = {
          "key" => check_key,
          "allowed" => Lyn::Permissions.allowed?(check_key, info["user"])
        }
      end
      Http::Response.json({ "ok" => true }.merge(info))
    end

    def rbac_users
      id_col = Lyn::Auth.id_column
      Lyn::Auth.impersonatable_accounts(200).map do |row|
        uid = (row[id_col] || row["id"]).to_s
        {
          "id" => uid,
          "name" => (row["name"] || row["email"] || "##{uid}").to_s,
          "email" => row["email"].to_s,
          "role" => row["role"].to_s
        }
      end
    end

    # -------------------------------------------------------------------------
    # Authentication, Built-in Login & Localhost Quick Admin Sign-In

    def api_login(request)
      unless request.method == "POST"
        return Http::Response.json({ "ok" => false, "error" => "Method Not Allowed" }, status: 405, headers: { "allow" => "POST" })
      end

      allowed, retry_in = self.class.check_login_rate_limit(request.remote_ip)
      unless allowed
        return Http::Response.json(
          { "ok" => false, "error" => "Too many login attempts. Try again in #{retry_in}s." },
          status: 429,
          headers: { "retry-after" => retry_in.to_s }
        )
      end

      payload = request.json
      identity = payload.is_a?(Hash) ? (payload["email"] || payload["username"] || payload["login"]).to_s.strip : ""
      password = payload.is_a?(Hash) ? payload["password"].to_s : ""
      if identity.empty? || password.empty?
        return Http::Response.json({ "ok" => false, "error" => "Email/username and password are required." }, status: 422)
      end

      allowed, retry_in = self.class.check_account_rate_limit(identity)
      unless allowed
        return Http::Response.json(
          { "ok" => false, "error" => "Too many login attempts. Try again in #{retry_in}s." },
          status: 429,
          headers: { "retry-after" => retry_in.to_s }
        )
      end

      user = nil
      if @authenticate
        res = @authenticate.call(identity, password, request)
        if res == true
          user = { "id" => identity, "name" => identity, "email" => identity, "role" => "admin" }
        elsif res.is_a?(Hash) || (res && res != false)
          user = normalize_user(res)
        end
      elsif self.class.env_credentials?
        env_user = self.class.env_str("LYN_ADMIN_EMAIL") || self.class.env_str("LYN_ADMIN_USER") || "admin"
        env_hash = self.class.env_str("LYN_ADMIN_PASSWORD_HASH")
        env_pass = self.class.env_str("LYN_ADMIN_PASSWORD")
        user_ok = Lyn::Auth.secure_compare(env_user.downcase, identity.downcase)
        pass_ok = if env_hash
                    Lyn::Auth.verify_password(password, env_hash)
                  elsif env_pass
                    # digests first: secure_compare of the raw strings would return early on a length mismatch
                    Lyn::Auth.secure_compare(OpenSSL::Digest::SHA256.hexdigest(env_pass),
                                             OpenSSL::Digest::SHA256.hexdigest(password))
                  else
                    false
                  end
        user = { "id" => ENV_ADMIN_ID, "name" => env_user, "email" => env_user, "role" => "admin" } if user_ok && pass_ok
      elsif has_db_users_table?
        user = verify_db_user(identity, password)
      elsif Lyn::Auth.users_provider
        user = verify_provider_user(identity, password)
      else
        return Http::Response.json(
          { "ok" => false, "error" => "No authentication backend configured. Connect a DB with a users table, set LYN_ADMIN_PASSWORD, or pass authenticate: to app.admin()." },
          status: 400
        )
      end

      if user.nil?
        return Http::Response.json({ "ok" => false, "error" => "Invalid email/username or password." }, status: 401)
      end

      if @ability && !Lyn::Auth.can?(@ability, user)
        return Http::Response.json({ "ok" => false, "error" => "Account does not have the required '#{@ability}' permission." }, status: 403)
      end

      # An account of the app's users table is not an administrator for having a password
      if @ability.nil? && @guard.nil? && @authenticate.nil? && user["id"] != ENV_ADMIN_ID && !console_admin?(user)
        return Http::Response.json({ "ok" => false, "error" => "This account is not an administrator." }, status: 403)
      end

      self.class.clear_login_rate_limit(request.remote_ip, identity)
      cookie = build_session_cookie(user, request)
      Http::Response.json({ "ok" => true, "user" => user }, headers: { "set-cookie" => cookie })
    end

    def api_logout(request)
      unless request.method == "POST"
        return Http::Response.json({ "ok" => false, "error" => "Method Not Allowed" }, status: 405, headers: { "allow" => "POST" })
      end

      # The token stops working on the server too, not only in this browser
      tok = request.cookies[COOKIE_NAME].to_s
      Lyn::Auth.revoke_token(tok) unless tok.empty?
      Lyn::Auth.logout
      Http::Response.json({ "ok" => true }, headers: { "set-cookie" => clear_session_cookie(request) })
    end

    def api_dev_login(request)
      unless request.method == "POST"
        return Http::Response.json({ "ok" => false, "error" => "Method Not Allowed" }, status: 405, headers: { "allow" => "POST" })
      end
      unless local_dev_quick_login_allowed?(request)
        return Http::Response.json({ "ok" => false, "error" => "Quick admin picker is only available on localhost in development, while no password, ability, guard or authenticator is configured" }, status: 403)
      end

      payload = request.json
      target_id = payload.is_a?(Hash) ? (payload["id"] || payload["userId"]).to_s.strip : ""
      if target_id.empty?
        return Http::Response.json({ "ok" => false, "error" => "Specify an admin account id" }, status: 422)
      end

      accounts = dev_admin_accounts(request)
      picked = accounts.find { |acc| (acc[Lyn::Auth.id_column] || acc["id"]).to_s == target_id }
      unless picked
        return Http::Response.json({ "ok" => false, "error" => "Admin account not found or does not have an admin role" }, status: 403)
      end

      user = normalize_user(picked)
      cookie = build_session_cookie(user.merge(QUICK_KEY => true), request)
      Http::Response.json({ "ok" => true, "user" => user }, headers: { "set-cookie" => cookie })
    end

    def verify_db_user(identity, password)
      table = Lyn::Auth.table_name
      cols = Lyn::Db.columns(table).map(&:downcase)
      pw_col = cols.include?(Lyn::Auth.password_column.downcase) ? Lyn::Auth.password_column : (cols.include?("password") ? "password" : Lyn::Auth.password_column)

      row = nil
      if cols.include?("email")
        row = Lyn::Db.table(table).where("email", identity.downcase).first
        row ||= Lyn::Db.table(table).where("email", identity).first if identity != identity.downcase
      end
      if row.nil? && cols.include?("username")
        row = Lyn::Db.table(table).where("username", identity).first
      end

      stored = row && row[pw_col]
      if row.nil? || !stored.is_a?(String) || stored.empty?
        Lyn::Auth.verify_password(password, self.class.dummy_hash)
        return nil
      end
      return nil unless Lyn::Auth.verify_password(password, stored)

      # Upgrade a hash made with older (weaker) settings while the password is at hand
      if Lyn::Auth.needs_rehash?(stored) && row.key?(Lyn::Auth.id_column)
        begin
          Lyn::Db.table(table).where(Lyn::Auth.id_column, row[Lyn::Auth.id_column])
                 .update(pw_col => Lyn::Auth.hash_password(password))
        rescue StandardError
          nil
        end
      end

      normalize_user(row)
    end

    def verify_provider_user(identity, password)
      rows = Array(Lyn::Auth.users_provider.call(200))
      row = rows.find do |r|
        next unless r.is_a?(Hash)
        email = (r["email"] || r[:email]).to_s.downcase
        uname = (r["username"] || r[:username]).to_s.downcase
        email == identity.downcase || (!uname.empty? && uname == identity.downcase)
      end
      stored = row && (row[Lyn::Auth.password_column] || row[Lyn::Auth.password_column.to_sym] || row["password_hash"] || row["password"])
      if row.nil? || !stored.is_a?(String) || stored.empty?
        Lyn::Auth.verify_password(password, self.class.dummy_hash)
        return nil
      end
      return nil unless Lyn::Auth.verify_password(password, stored)

      normalize_user(row)
    end

    # Signing in without a password: only for the developer, on the machine the app runs on, and only while nothing
    # else says who may come in. A name that is merely allowed (allowed_hosts:, LYN_ADMIN_HOSTS), such as a tunnel's,
    # isn't this machine's.
    def local_dev_quick_login_allowed?(request)
      quick_login_offered? && request.from_this_machine?
    end

    # The developer, but at a name such as myapp.test: the login page says that the quick sign-in works at localhost
    def developer_at_another_name?(request)
      quick_login_offered? && request.local_visitor? && !request.from_this_machine? && has_auth_backend?
    end

    def quick_login_offered?
      @allow_loopback_dev && !Lyn::Auth.production? && !access_configured?
    end

    # The app chose who may come in: a guard, an ability, an authenticator, or LYN_ADMIN_PASSWORD(_HASH)
    def access_configured?
      own_access_rule? || self.class.env_credentials?
    end

    def own_access_rule?
      !@guard.nil? || !@ability.nil? || !@authenticate.nil?
    end

    def dev_admin_accounts(request)
      return [] unless local_dev_quick_login_allowed?(request)

      Lyn::Auth.impersonatable_accounts(50).select do |acc|
        role = acc["role"].to_s.strip.downcase
        %w[admin super superadmin super_admin owner].include?(role)
      end
    end

    ENV_ADMIN_ID = "env-admin"
    SESSION_PURPOSE = "lyn_admin_session"
    SESSION_TTL = 8 * 3600
    # In every session token: whether it was given without a password. Such a one holds while that is still allowed
    QUICK_KEY = "_quick"

    # A signed token made for the admin session only (an app session or reset token is not one), for 8 hours.
    # Secure on HTTPS and always in production (TLS may end at a proxy this app can't see).
    def build_session_cookie(user, request)
      token = Lyn::Auth.sign_token({ QUICK_KEY => false }.merge(user, "_pwf" => password_fingerprint(user["id"])),
                                   purpose: SESSION_PURPOSE, ttl: SESSION_TTL)
      "#{COOKIE_NAME}=#{token}; Path=/; Max-Age=#{SESSION_TTL}; HttpOnly; SameSite=Lax#{secure_flag(request)}"
    end

    def clear_session_cookie(request)
      "#{COOKIE_NAME}=; Path=/; Max-Age=0; Expires=Thu, 01 Jan 1970 00:00:00 GMT; HttpOnly; SameSite=Lax#{secure_flag(request)}"
    end

    def secure_flag(request)
      request.https? || Lyn::Auth.production? ? "; Secure" : ""
    end

    # The user of a valid admin session cookie. When the account comes from the users table (or users_provider),
    # it is looked up again, so a deleted account loses access and a changed role takes effect at once.
    def session_user(request)
      tok = request.cookies[COOKIE_NAME].to_s
      return nil if tok.empty?

      data = Lyn::Auth.verify_token(tok, purpose: SESSION_PURPOSE)
      return nil unless data.is_a?(Hash)

      data.delete("_exp")
      refresh_session_user(data, here: quick_login_offered? && request.local_visitor?)
    end
    public :session_user
    alias admin_session_user session_user

    # A changed password ends the sessions made with the old one: someone who had it is signed out.
    # One without a password ends when a password is needed, and doesn't count when its cookie comes from elsewhere.
    # Tokens that don't say how they were made are from before 0.10.1, which gave them to a tunnel's visitors too.
    def refresh_session_user(data, here:)
      made_with = data.delete("_pwf").to_s
      quick = data.delete(QUICK_KEY)
      return nil if quick.nil? || (quick && !here)
      return data if @authenticate && data["id"] != ENV_ADMIN_ID
      return nil unless Lyn::Auth.secure_compare(made_with, password_fingerprint(data["id"]))
      return data if data["id"] == ENV_ADMIN_ID

      row = account_row(data["id"])
      return normalize_user(row) if row
      has_db_users_table? || Lyn::Auth.users_provider ? nil : data
    rescue StandardError
      nil
    end

    # The account with this id in the users table, else from users_provider
    def account_row(id)
      if has_db_users_table?
        Lyn::Db.table(Lyn::Auth.table_name).where(Lyn::Auth.id_column, id).first
      elsif Lyn::Auth.users_provider
        Array(Lyn::Auth.users_provider.call(1000)).find do |r|
          r.is_a?(Hash) && (r["id"] || r[:id]).to_s == id.to_s
        end
      end
    end

    # A keyed digest of the account's stored password, for its session token: it changes with the password and tells
    # a reader of the token nothing. "" for an account without a stored password.
    def password_fingerprint(id)
      stored = if id == ENV_ADMIN_ID
                 self.class.env_str("LYN_ADMIN_PASSWORD_HASH") || self.class.env_str("LYN_ADMIN_PASSWORD")
               elsif (row = account_row(id)&.transform_keys(&:to_s))
                 row[Lyn::Auth.password_column] || row["password_hash"] || row["password"]
               end
      return "" if stored.to_s.empty?
      OpenSSL::HMAC.hexdigest("SHA256", Lyn::Auth.secret, "lyn-admin-password:#{stored}")[0, 32]
    end

    def resolve_active_user(request)
      sess = admin_session_user(request)
      return sess if sess

      cfg_user = @project.config.auth_resolver&.call(request)
      return cfg_user unless cfg_user.nil?

      return request.user unless request.user.nil?

      Lyn::Auth.current_user
    end

    def normalize_user(user)
      return nil if user.nil?
      if user.is_a?(Hash)
        u = user.transform_keys(&:to_s)
        {
          "id" => u["id"],
          "name" => u["name"] || u["fullName"] || u["email"],
          "email" => u["email"],
          "role" => u["role"]
        }
      else
        {
          "id" => (user.respond_to?(:id) ? user.id : nil),
          "name" => (user.respond_to?(:name) ? user.name : (user.respond_to?(:email) ? user.email : nil)),
          "email" => (user.respond_to?(:email) ? user.email : nil),
          "role" => (user.respond_to?(:role) ? user.role : nil)
        }
      end
    end

    # -------------------------------------------------------------------------
    # Access Control & Security Guards

    def access_error(request, is_api, active_user)
      if @guard
        unless @guard.call(request) == true
          return is_api ? Http::Response.json({ "ok" => false, "error" => "Forbidden" }, status: 403)
                        : Http::Response.html(render_forbidden_html("Your request was rejected by the configured admin guard."), status: 403)
        end
        return nil
      end

      needs_login = should_require_login?
      admin_sess = admin_session_user(request)

      if @ability
        signed_in = !admin_sess.nil? || !active_user.nil?
        unless signed_in
          if !is_api && !expects_json?(request)
            return @built_in_login ? Http::Response.html(render_login_html(request))
                                   : Http::Response.redirect(Lyn::Auth.login_redirect, allow_external: true)
          end
          return Http::Response.json({ "ok" => false, "error" => "Unauthenticated" }, status: 401)
        end
        unless Lyn::Auth.can?(@ability, active_user)
          return is_api ? Http::Response.json({ "ok" => false, "error" => "Forbidden" }, status: 403)
                        : Http::Response.html(render_forbidden_html("Signed-in account lacks the required '#{@ability}' permission."), status: 403)
        end
        return nil
      end

      if needs_login
        if admin_sess.nil? && active_user.nil?
          if !is_api && !expects_json?(request)
            return @built_in_login ? Http::Response.html(render_login_html(request))
                                   : Http::Response.redirect(Lyn::Auth.login_redirect, allow_external: true)
          end
          return Http::Response.json({ "ok" => false, "error" => "Unauthenticated" }, status: 401)
        end
        # Nothing says which abilities the console needs, so it needs an administrator: a visitor signed in to the
        # app itself (config.auth_resolver, a middleware, the users table) is not one
        unless vouched_session?(request) || console_admin?(active_user)
          return is_api ? Http::Response.json({ "ok" => false, "error" => "Forbidden" }, status: 403)
                        : Http::Response.html(render_forbidden_html("Signed-in account is not an administrator."), status: 403)
        end
        return nil
      end

      if @allow_loopback_dev
        return request.local_visitor? && local_host_name?(request) ? nil : not_local(request)
      end

      Http::Response.json({ "ok" => false, "error" => "Forbidden" }, status: 403)
    end

    def can_user_access_item?(item, user)
      ability = item["ability"]
      return true if ability.nil? || ability.to_s.empty?

      if @ability || @guard || !user.nil?
        return Lyn::Auth.can?(ability, user)
      end

      @allow_loopback_dev
    end

    def should_require_login?
      return @require_login unless @require_login.nil?
      return true if @ability || @authenticate || self.class.env_credentials?

      has_db_users_table?
    end

    def has_auth_backend?
      !@authenticate.nil? || self.class.env_credentials? || has_db_users_table? || !Lyn::Auth.users_provider.nil?
    end

    def has_db_users_table?
      Lyn::Db.connected? && Lyn::Db.table_exists?(Lyn::Auth.table_name)
    rescue StandardError
      false
    end

    # The console is open without a password only at this computer (Http::LocalVisitor)
    def not_local(request)
      Http::Response.json(
        { "ok" => false, "error" => "Lyn Admin is open without a password only to a browser on this machine" \
                                    "#{Http::LocalVisitor.reason(request.headers)}. To use it from elsewhere, set LYN_ADMIN_PASSWORD " \
                                    "or pass ability:, authenticate: or guard: to app.admin()" },
        status: 403
      )
    end

    # Whether Host is a name for this machine (or one the app lists). A page on a domain that resolves to 127.0.0.1
    # (DNS rebinding) reaches this server from the developer's own browser, with its own name as Host.
    def local_host_name?(request)
      return true if request.header("host").to_s.strip.empty?
      name = request.host_name
      name == "localhost" || name.end_with?(".localhost") || valid_ip?(name) || allowed_host_names.include?(name)
    end

    def expects_json?(request)
      request.header("accept").to_s.downcase.include?("application/json")
    end

    def require_admin_call(request)
      unless request.header(HEADER) == "1"
        return Http::Response.json({ "ok" => false, "error" => "Missing X-Lyn-Admin header" }, status: 403)
      end
      site = request.header("sec-fetch-site").to_s.downcase
      if !site.empty? && !%w[same-origin none].include?(site)
        return Http::Response.json({ "ok" => false, "error" => "Cross-site requests to Lyn Admin are not allowed" }, status: 403)
      end
      if request.cross_site?
        return Http::Response.json({ "ok" => false, "error" => "Cross-origin requests to Lyn Admin are not allowed" }, status: 403)
      end
      nil
    end

    def host_error(request)
      allowed = allowed_host_names
      # With an access rule of its own, or a password on a server, the app may be reached by any name. While it is
      # developed a password doesn't change what this check is for: another site's page reaching this machine
      local = !own_access_rule? && (!self.class.env_credentials? || in_development?)
      return nil if !local && allowed.empty?

      raw = request.header("host").to_s.strip
      return nil if raw.empty?

      name = request.host_name
      return nil if !name.empty? && allowed.include?(name)

      return nil if local && !name.empty? && (name == "localhost" || name.end_with?(".localhost") || valid_ip?(name))

      shown = name.empty? ? raw : name
      Http::Response.json(
        { "ok" => false, "error" => "Lyn Admin does not answer to Host '#{shown}'. Add #{HOSTS_ENV}=#{shown} or pass allowed_hosts: to app.admin()." },
        status: 403
      )
    end

    # `lynr serve` (hot reload), as against a server that merely isn't marked as production
    def in_development?
      @allow_loopback_dev && !Lyn::Auth.production? && @project.config.hot_reload
    end

    def allowed_host_names
      all = @allowed_hosts.dup
      env_val = self.class.env_str(HOSTS_ENV)
      all.concat(env_val.split(",")) if env_val
      all.filter_map do |h|
        s = h.to_s.strip.downcase
        next if s.empty?
        s.start_with?("[") && s.include?("]") ? s[1...s.index("]")] : s.split(":", 2).first
      end.uniq
    end

    def valid_ip?(str)
      IPAddr.new(str)
      true
    rescue IPAddr::Error, ArgumentError
      false
    end

    def with_security_headers(res)
      {
        "cache-control" => "no-store",
        "x-content-type-options" => "nosniff",
        "x-frame-options" => "DENY",
        "content-security-policy" => "frame-ancestors 'none'",
        "cross-origin-resource-policy" => "same-origin",
        "referrer-policy" => "no-referrer"
      }.each { |k, v| res[k] = v }
      res
    end

    # -------------------------------------------------------------------------
    # Utility Helpers

    def request_param_name?(name)
      %w[request req].include?(name.to_s.downcase)
    end

    def upload_param_name?(name)
      %w[file upload csv_file].include?(name.to_s.downcase)
    end

    def infer_input_type(name, ruby_type)
      return "checkbox" if ruby_type == "bool"
      return "number" if %w[int float].include?(ruby_type)
      return "json" if ruby_type == "array"

      lower = name.to_s.downcase
      return "password" if lower.match?(/(password|passwd|secret|token)/)
      return "email" if lower.include?("email")
      return "date" if lower.match?(/(^date$|_date$|due_date|start_date|end_date)/)
      return "url" if lower.match?(/(^url$|_url$|website|endpoint|webhook)/)
      return "textarea" if lower.match?(/(body|content|description|notes|bio|message|reason|sql|json|payload|markdown|html)/)

      "text"
    end

    def humanize(text)
      text.to_s.gsub(/([a-z])([A-Z])/, '\1 \2').tr("_.-", " ").strip.split(/\s+/).map(&:capitalize).join(" ")
    end

    def slugify(text)
      slug = text.to_s.gsub(/[^a-zA-Z0-9]+/, "-").gsub(/\A-+|-+\z/, "").downcase
      slug.empty? ? "general" : slug
    end

    def relative_file(file)
      return "" if file.to_s.empty?
      root = @project.config.root.chomp(File::SEPARATOR) + File::SEPARATOR
      file.to_s.start_with?(root) ? file.to_s.delete_prefix(root) : file.to_s
    end

    def esc_html(str)
      CGI.escapeHTML(str.to_s)
    end

    # -------------------------------------------------------------------------
    # HTML Views (Studio-matched, SVG icons only, ZERO emojis / Unicode UI glyphs)

    def render_html
      base_json = JSON.generate(@prefix).gsub("<", "\\u003c")
      title_esc = esc_html(@title)
      prefix_esc = esc_html(@prefix)

      html = <<~'HTML'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>__ADMIN_TITLE__ — Application Admin Console</title>
<script>(()=>{try{const t=localStorage.getItem('lyn_studio_theme')||(matchMedia('(prefers-color-scheme:light)').matches?'light':'dark');document.documentElement.dataset.theme=t;}catch{}})();</script>
<style>
  :root{--bg:#262626;--panel:#303030;--panel2:#3a3a3a;--code-bg:#1c1c1c;--border:#444444;--border-hover:#5c6385;--th-bg:rgba(255,255,255,.04);--text:#e6e6e6;--muted:#a6a6a6;--group:#8c8c8c;--accent:#8892bf;--accent2:#4f5b93;--accent-text:#c8cff0;--accent-soft:rgba(136,146,191,.2);--accent-border:rgba(136,146,191,.45);--btn-text:#ffffff;--link:#99a7e0;--ok:#34d399;--ok-text:#6ee7b7;--warn:#f59e0b;--warn-text:#fcd34d;--err:#f43f5e;--err-text:#fda4af;--info-text:#93c5fd;--teal-text:#c8cff0;--h1-border:#4f5b93;--tb-bg:#4f5b93;--tb-border:#353d66;--tb-active:#353d66;--tb-text:#eef0fa;--tb-pill-bg:rgba(0,0,0,.22);--tb-pill-border:rgba(255,255,255,.22);--side-bg:#222222;--side-border:#383838;--side-text:#cccccc;--side-muted:#8f8f8f;--side-hover:#2e2e2e;--side-active:#3d4775;--side-active-text:#ffffff;--topbar-h:52px;color-scheme:dark}
  :root[data-theme="light"]{--bg:#f2f2f2;--panel:#ffffff;--panel2:#e6e8f2;--code-bg:#f7f7f7;--border:#cccccc;--border-hover:#8892bf;--th-bg:#eceef6;--text:#333333;--muted:#666666;--group:#999999;--accent:#4f5b93;--accent2:#8892bf;--accent-text:#364070;--accent-soft:rgba(79,91,147,.12);--accent-border:rgba(79,91,147,.35);--btn-text:#ffffff;--link:#336699;--ok:#059669;--ok-text:#047857;--warn:#d97706;--warn-text:#b45309;--err:#cc2244;--err-text:#b91c1c;--info-text:#336699;--teal-text:#4f5b93;--h1-border:#c4c9df;--tb-bg:#8892bf;--tb-border:#4f5b93;--tb-active:#4f5b93;--tb-text:#ffffff;--tb-pill-bg:rgba(53,61,102,.32);--tb-pill-border:rgba(255,255,255,.28);--side-bg:#333333;--side-border:#444444;--side-text:#d4d4d4;--side-muted:#999999;--side-hover:#404040;--side-active:#4f5b93;--side-active-text:#ffffff;color-scheme:light}
  *{box-sizing:border-box}
  body{margin:0;background:var(--bg);color:var(--text);font:14px/1.55 "Fira Sans",ui-sans-serif,system-ui,-apple-system,sans-serif;min-height:100vh;display:flex;flex-direction:column;overflow-x:hidden}
  .ico{display:inline-block;vertical-align:middle;flex-shrink:0}
  .topbar{position:sticky;top:0;z-index:30;height:var(--topbar-h);background:var(--tb-bg);border-bottom:4px solid var(--tb-border);display:flex;align-items:stretch;justify-content:space-between;gap:8px;padding:0 14px;color:var(--tb-text);box-shadow:0 2px 6px rgba(0,0,0,.18)}
  .tb-left,.tb-center,.tb-right{display:flex;align-items:center;gap:6px;min-width:0}
  .tb-center{align-items:stretch;gap:0;overflow-x:auto;scrollbar-width:none;flex:1;justify-content:center}
  .tb-center::-webkit-scrollbar{display:none}
  .tb-right{flex-shrink:0}
  .tb-brand{display:flex;align-items:center;gap:7px;font-weight:700;font-size:15px;white-space:nowrap;padding-right:6px;color:#ffffff;letter-spacing:-.01em}
  .php-mark{display:inline-flex;align-items:center;justify-content:center;padding:2px 12px 4px;border-radius:999px;background:#4f5b93;border:2px solid rgba(255,255,255,.8);color:#ffffff;font:italic 800 20px/1.05 ui-sans-serif,system-ui,sans-serif;letter-spacing:-.02em;text-shadow:0 1px 2px rgba(0,0,0,.35)}
  .icon-btn{background:var(--tb-pill-bg);border:1px solid var(--tb-pill-border);color:#ffffff;width:28px;height:28px;padding:0;line-height:1;border-radius:3px;cursor:pointer;display:inline-flex;align-items:center;justify-content:center;flex-shrink:0}
  .icon-btn:hover{background:rgba(0,0,0,.34)}
  .top-nav{background:none;border:none;color:var(--tb-text);padding:0 12px;border-radius:0;cursor:pointer;font:500 13px/1 "Fira Sans",ui-sans-serif,system-ui;white-space:nowrap;display:inline-flex;align-items:center;gap:6px;opacity:.92;transition:background .12s,opacity .12s}
  .top-nav:hover{background:rgba(0,0,0,.14);opacity:1;color:#ffffff}
  .top-nav.active{background:var(--tb-active);color:#ffffff;opacity:1;box-shadow:inset 0 3px 5px rgba(0,0,0,.22)}
  .top-count{font:600 10px/1 ui-monospace,monospace;padding:2px 5px;border-radius:3px;background:rgba(0,0,0,.22);color:rgba(255,255,255,.88)}
  .pill{display:inline-flex;align-items:center;gap:5px;padding:4px 9px;border-radius:3px;font-size:12px;line-height:1;background:var(--panel2);border:1px solid var(--border);color:var(--text);white-space:nowrap;cursor:pointer;text-decoration:none}
  .pill:hover{border-color:var(--border-hover)}
  .topbar .pill{height:28px;padding:0 9px;line-height:1;background:var(--tb-pill-bg);border-color:var(--tb-pill-border);color:#ffffff;font-family:inherit}
  .topbar .pill:hover{background:rgba(0,0,0,.34);border-color:rgba(255,255,255,.45)}
  .shell{display:flex;flex:1;min-height:calc(100vh - var(--topbar-h));min-width:0}
  aside.sidebar{width:248px;background:var(--side-bg);color:var(--side-text);border-right:1px solid var(--side-border);padding:0;display:flex;flex-direction:column;flex-shrink:0;position:sticky;top:var(--topbar-h);height:calc(100vh - var(--topbar-h));overflow:hidden;transition:width .15s ease}
  body.sidebar-collapsed aside.sidebar{width:0;border-right:none}
  .side-main{flex:1 1 auto;min-height:0;overflow-y:auto;padding:14px 10px 10px;display:flex;flex-direction:column;gap:3px}
  .side-docs{flex:0 0 auto;max-height:46%;min-height:0;display:flex;flex-direction:column;border-top:1px solid var(--side-border);background:rgba(0,0,0,.14)}
  .side-docs-head{flex:0 0 auto;display:flex;align-items:center;justify-content:space-between;gap:6px;padding:9px 12px 7px;font-size:11px;font-weight:700;letter-spacing:.06em;text-transform:uppercase;color:var(--side-muted);border-bottom:1px dotted rgba(255,255,255,.12);background:rgba(0,0,0,.18)}
  .side-docs-title{display:inline-flex;align-items:center;gap:6px}
  .side-docs-pill{background:rgba(255,255,255,.1);border:1px solid rgba(255,255,255,.18);color:var(--side-text);font:600 10px/1 "Fira Sans",ui-sans-serif,system-ui;padding:3px 7px;border-radius:3px;cursor:pointer;text-transform:none;letter-spacing:0}
  .side-docs-pill:hover,.side-docs-pill.active{background:var(--side-active);border-color:var(--side-active);color:#ffffff}
  .side-docs-list{flex:1 1 auto;min-height:0;overflow-y:auto;padding:6px 10px 10px;display:flex;flex-direction:column;gap:2px}
  .side-docs-list .nav{padding:6px 10px;font-size:12.5px}
  .side-group{font-size:11px;font-weight:700;letter-spacing:.06em;text-transform:uppercase;color:var(--side-muted);padding:12px 10px 4px;border-bottom:1px dotted rgba(255,255,255,.12);margin-bottom:4px}
  .side-group:first-child{padding-top:2px}
  .nav{background:none;border:none;color:var(--side-text);text-align:left;padding:7px 10px;border-radius:3px;cursor:pointer;font:500 13px/1.3 "Fira Sans",ui-sans-serif,system-ui;display:flex;justify-content:space-between;align-items:center;gap:8px;width:100%}
  .nav:hover{background:var(--side-hover);color:#ffffff}
  .nav.active{background:var(--side-active);color:var(--side-active-text)}
  .nav-label{display:inline-flex;align-items:center;gap:7px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;min-width:0}
  .nav-count{font:600 10px/1 ui-monospace,monospace;padding:2px 6px;border-radius:3px;background:rgba(255,255,255,.1);color:var(--side-text);flex-shrink:0;text-transform:uppercase}
  .nav.active .nav-count{background:rgba(255,255,255,.22);color:#ffffff}
  main{flex:1;padding:20px 24px;overflow-x:hidden;min-width:0;max-width:100%}
  h1{margin:0 0 18px;padding-bottom:8px;border-bottom:1px solid var(--h1-border);font-size:20px;font-weight:600;display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap}
  .h1-title{display:inline-flex;align-items:center;gap:8px;flex-wrap:wrap}
  .grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(175px,1fr));gap:14px;margin-bottom:18px}
  .group-grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(310px,1fr));gap:14px;margin-bottom:20px}
  .stat{background:var(--panel);border:1px solid var(--border);border-top:3px solid var(--accent);border-radius:3px;padding:14px 16px}
  .stat .label{font-size:11px;color:var(--muted);text-transform:uppercase;letter-spacing:.05em}
  .stat .val{font-size:24px;font-weight:700;margin-top:4px;word-break:break-word}
  .card{background:var(--panel);border:1px solid var(--border);border-radius:3px;margin-bottom:18px;overflow:hidden}
  .card.danger-card{border-left:3px solid var(--err)}
  .card-head{display:flex;justify-content:space-between;align-items:center;padding:10px 16px;border-bottom:1px solid var(--border);background:var(--th-bg);font-weight:600;font-size:12px;color:var(--muted);letter-spacing:.03em;gap:10px;flex-wrap:wrap}
  .card-title{color:var(--text);font-size:14px;font-weight:600;text-transform:none;letter-spacing:0;display:inline-flex;align-items:center;gap:8px;flex-wrap:wrap}
  .card-desc{padding:10px 16px 0;font-size:13px;color:var(--muted)}
  .tbl-wrap{overflow-x:auto}
  table{width:100%;border-collapse:collapse;font-size:13px}
  th,td{padding:9px 14px;border-bottom:1px solid var(--border);text-align:left;vertical-align:top}
  th{color:var(--muted);font-weight:600;font-size:12px;background:var(--th-bg);white-space:nowrap}
  th.sortable{cursor:pointer;user-select:none}
  th.sortable:hover{color:var(--text)}
  tr:last-child td{border-bottom:none}
  code,pre{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:12px}
  pre{margin:0;padding:14px;background:var(--code-bg);overflow:auto;max-height:360px;border-radius:3px;border:1px solid var(--border);white-space:pre-wrap;word-break:break-word}
  .badge{display:inline-flex;align-items:center;gap:4px;padding:2px 7px;border-radius:3px;font-size:11px;font-weight:600;font-family:ui-monospace,monospace}
  .b-get{background:rgba(16,185,129,.15);color:var(--ok-text)}
  .b-post{background:rgba(59,130,246,.16);color:var(--info-text)}
  .b-err{background:rgba(244,63,94,.18);color:var(--err-text)}
  .b-warn{background:rgba(245,158,11,.18);color:var(--warn-text)}
  .b-attr{background:var(--accent-soft);color:var(--teal-text)}
  .btn{background:var(--accent);color:var(--btn-text);border:none;padding:7px 13px;border-radius:3px;font:600 12px/1 "Fira Sans",ui-sans-serif,system-ui;cursor:pointer;display:inline-flex;align-items:center;gap:6px}
  .btn:hover{filter:brightness(1.08)}
  .btn:disabled{opacity:.55;cursor:not-allowed}
  .btn.sec{background:var(--panel2);border:1px solid var(--border);color:var(--text)}
  .btn.danger{background:var(--err);color:#fff}
  .btn.sm{padding:5px 9px;font-size:11px}
  .row{display:flex;gap:10px;align-items:center;flex-wrap:wrap}
  input:not([type="checkbox"]):not([type="file"]),textarea,select{background:var(--code-bg);border:1px solid var(--border);color:var(--text);border-radius:3px;padding:7px 10px;font:13px ui-monospace,monospace}
  input[type="file"]{font-size:12px;color:var(--text)}
  textarea{width:100%;min-height:74px;resize:vertical}
  .form-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(220px,1fr));gap:12px;margin-bottom:12px}
  .field{display:flex;flex-direction:column;gap:4px}
  .field.full{grid-column:1 / -1}
  .field label{font-size:12px;font-weight:600;color:var(--text);display:flex;align-items:center;gap:6px}
  .field label .req{color:var(--err-text)}
  .field .help{font-size:11px;color:var(--muted)}
  .field .ferr{font-size:11px;color:var(--err-text)}
  .field.inline-check{flex-direction:row;align-items:center;gap:8px;padding-top:18px}
  .filter-bar{display:flex;gap:8px;align-items:flex-end;flex-wrap:wrap;padding:12px 16px;border-bottom:1px solid var(--border);background:rgba(0,0,0,.06)}
  .filter-bar .field{min-width:150px;flex:1;max-width:260px}
  .pad{padding:16px}
  .muted{color:var(--muted)}
  .status-banner{padding:10px 14px;border-radius:3px;margin-bottom:12px;font-size:13px;display:flex;justify-content:space-between;align-items:center;gap:10px;flex-wrap:wrap}
  .status-banner.ok{background:rgba(16,185,129,.12);border:1px solid rgba(16,185,129,.35);color:var(--ok-text)}
  .status-banner.err{background:rgba(244,63,94,.14);border:1px solid rgba(244,63,94,.4);color:var(--err-text)}
  .confirm-bar{padding:10px 14px;border-radius:3px;margin-top:10px;background:rgba(245,158,11,.14);border:1px solid rgba(245,158,11,.4);color:var(--warn-text);display:flex;justify-content:space-between;align-items:center;gap:10px;flex-wrap:wrap}
  .csv-drop{border:2px dashed var(--border);border-radius:4px;padding:18px 16px;text-align:center;background:var(--code-bg);transition:border-color .15s,background .15s;margin-bottom:12px;cursor:pointer}
  .csv-drop:hover,.csv-drop.dragover{border-color:var(--accent);background:var(--accent-soft)}
  .csv-drop-title{display:inline-flex;align-items:center;gap:8px;font-weight:600;color:var(--text);font-size:13px}
  .csv-drop-sub{font-size:12px;color:var(--muted);margin-top:4px}
  .csv-preview{border:1px solid var(--border);border-radius:3px;margin-bottom:12px;overflow:hidden}
  .csv-preview-head{padding:7px 12px;background:var(--th-bg);border-bottom:1px solid var(--border);font-size:12px;color:var(--muted);display:flex;justify-content:space-between;align-items:center}
  .bar-chart{display:flex;flex-direction:column;gap:10px}
  .bar-row{display:grid;grid-template-columns:160px 1fr 76px;gap:10px;align-items:center;font-size:13px}
  .bar-track{height:14px;background:var(--code-bg);border:1px solid var(--border);border-radius:3px;overflow:hidden}
  .bar-fill{height:100%;background:var(--accent);transition:width .2s ease}
  .bar-val{text-align:right;font-family:ui-monospace,monospace;font-size:12px;color:var(--muted)}
  .icon-grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(136px,1fr));gap:8px}
  .icon-tile{display:flex;align-items:center;gap:8px;padding:8px 10px;background:var(--code-bg);border:1px solid var(--border);border-radius:3px;font:12px ui-monospace,SFMono-Regular,Menlo,monospace;color:var(--text);cursor:pointer;text-align:left;transition:border-color .15s,background .15s}
  .icon-tile:hover{border-color:var(--accent);background:var(--accent-soft)}
  .icon-tile.copied{border-color:var(--ok);color:var(--ok-text)}
  .code-wrap{position:relative;margin-top:8px}
  .copy-btn{position:absolute;top:8px;right:8px}
  .doc-flow{display:flex;align-items:stretch;gap:8px;flex-wrap:wrap;margin:10px 0 14px}
  .doc-step{flex:1;min-width:155px;background:var(--code-bg);border:1px solid var(--border);border-top:2px solid var(--accent);border-radius:3px;padding:10px 12px}
  .doc-step-title{font-weight:700;font-size:12px;color:var(--text);margin-bottom:4px;display:flex;align-items:center;gap:6px}
  .doc-step-body{font-size:12px;color:var(--muted);line-height:1.45}
  .doc-arrow{display:flex;align-items:center;color:var(--muted)}
  .doc-callout{padding:11px 14px;border-radius:3px;border:1px solid var(--border);border-left:3px solid var(--accent);background:var(--code-bg);font-size:13px;margin:12px 0;color:var(--text)}
  .doc-callout.warn{border-left-color:var(--warn);background:rgba(245,158,11,.08)}
  .doc-callout.ok{border-left-color:var(--ok);background:rgba(16,185,129,.08)}
  .doc-sub{margin:16px 0 6px;font-size:14px;font-weight:700;color:var(--text);display:flex;align-items:center;gap:7px}
  .doc-sub:first-child{margin-top:0}
  .doc-pager{display:flex;justify-content:space-between;align-items:center;gap:10px;margin-top:16px;padding-top:14px;border-top:1px solid var(--border);flex-wrap:wrap}
  .doc-grid2{display:grid;grid-template-columns:repeat(auto-fit,minmax(300px,1fr));gap:14px}
  .badge-list{display:flex;flex-wrap:wrap;gap:6px;margin-top:6px}
  .role-pills{display:flex;gap:8px;flex-wrap:wrap;margin-bottom:14px}
  .role-pill{display:inline-flex;align-items:center;gap:7px;padding:7px 12px;border-radius:3px;border:1px solid var(--border);background:var(--panel2);color:var(--text);cursor:pointer;font:600 12px/1 "Fira Sans",ui-sans-serif,system-ui}
  .role-pill:hover{border-color:var(--accent)}
  .role-pill.active{background:var(--accent);border-color:var(--accent);color:#ffffff}
  .perm-cat{border:1px solid var(--border);border-radius:3px;margin-bottom:12px;overflow:hidden}
  .perm-cat-head{display:flex;justify-content:space-between;align-items:center;padding:8px 12px;background:var(--th-bg);border-bottom:1px solid var(--border);font-size:12px;font-weight:700;color:var(--text);gap:8px;flex-wrap:wrap}
  .perm-grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(255px,1fr));gap:8px;padding:10px 12px}
  .perm-check{display:flex;align-items:flex-start;gap:8px;padding:8px 10px;border:1px solid var(--border);border-radius:3px;background:var(--code-bg);cursor:pointer;transition:border-color .12s,background .12s}
  .perm-check:hover{border-color:var(--border-hover)}
  .perm-check.checked{border-color:var(--accent);background:var(--accent-soft)}
  .perm-check input{margin-top:2px;flex-shrink:0}
  .perm-meta{display:flex;flex-direction:column;gap:3px;min-width:0}
  .perm-key{font:600 12px/1.2 ui-monospace,SFMono-Regular,Menlo,monospace;color:var(--text);word-break:break-all}
  .perm-lbl{font-size:12px;color:var(--muted)}
  .perm-srcs{display:flex;flex-wrap:wrap;gap:4px;margin-top:2px}
  .tbl-tools{display:flex;justify-content:space-between;align-items:center;gap:10px;flex-wrap:wrap;padding:10px 16px;border-bottom:1px solid var(--border)}
  .pager{display:flex;justify-content:space-between;align-items:center;padding:10px 16px;border-top:1px solid var(--border);font-size:12px;color:var(--muted);gap:10px;flex-wrap:wrap}
  a{color:var(--link);text-decoration:none}
  a:hover{text-decoration:underline}
  @media (max-width: 960px){.tb-center{display:none}.bar-row{grid-template-columns:110px 1fr 64px}}
</style>
</head>
<body>
<header class="topbar">
  <div class="tb-left">
    <button class="icon-btn" id="toggle-sidebar" title="Toggle sidebar" aria-label="Toggle sidebar">
      <svg class="ico" width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><line x1="3" y1="6" x2="21" y2="6"/><line x1="3" y1="12" x2="21" y2="12"/><line x1="3" y1="18" x2="21" y2="18"/></svg>
    </button>
    <div class="tb-brand"><span class="php-mark">lyn</span> <span id="tb-title">__ADMIN_TITLE__</span></div>
  </div>
  <nav class="tb-center" id="top-tabs" aria-label="Admin groups"></nav>
  <div class="tb-right">
    <button class="pill" id="tb-count" onclick="switchTab('overview', null)" title="Discovered admin items">--</button>
    <button class="pill" id="btn-docs" onclick="switchTab('docs', 'quickstart')" title="Admin Console Documentation">
      <svg class="ico" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M2 3h6a4 4 0 0 1 4 4v14a3 3 0 0 0-3-3H2z"/><path d="M22 3h-6a4 4 0 0 0-4 4v14a3 3 0 0 1 3-3h7z"/></svg>
      <span>Docs</span>
    </button>
    <span class="pill" id="tb-user" title="Active admin session">Local Dev</span>
    <button class="pill" id="btn-logout" style="display:none" title="Sign out of Admin Console">
      <svg class="ico" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M9 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4"/><polyline points="16 17 21 12 16 7"/><line x1="21" y1="12" x2="9" y2="12"/></svg>
      <span>Sign Out</span>
    </button>
    <a class="pill" id="btn-login-link" href="__ADMIN_PREFIX__/login" style="display:none" title="Sign in">
      <svg class="ico" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M15 3h4a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2h-4"/><polyline points="10 17 15 12 10 7"/><line x1="15" y1="12" x2="3" y2="12"/></svg>
      <span>Sign In</span>
    </a>
    <a class="pill" id="tb-studio" href="/_lyn/studio" style="display:none">
      <span>Studio</span>
      <svg class="ico" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6"/><polyline points="15 3 21 3 21 9"/><line x1="10" y1="14" x2="21" y2="3"/></svg>
    </a>
    <button class="icon-btn" id="toggle-theme" title="Switch theme" aria-label="Switch theme"></button>
    <button class="icon-btn" id="btn-refresh" title="Refresh active view" aria-label="Refresh">
      <svg class="ico" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polyline points="23 4 23 10 17 10"/><path d="M20.49 15a9 9 0 1 1-2.12-9.36L23 10"/></svg>
    </button>
    <a class="pill" href="/">
      <span>App</span>
      <svg class="ico" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6"/><polyline points="15 3 21 3 21 9"/><line x1="10" y1="14" x2="21" y2="3"/></svg>
    </a>
  </div>
</header>
<div class="shell">
  <aside class="sidebar" id="sidebar" aria-label="Admin menu"></aside>
  <main id="admin-main"><div class="card"><div class="pad muted">Loading admin console...</div></div></main>
</div>
<script>
const BASE = __BASE_JSON__;
const API = BASE + '/api/';
const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const jsArg = s => esc(JSON.stringify(String(s ?? '')));
const humanize = s => String(s ?? '').replace(/([a-z])([A-Z])/g, '$1 $2').replace(/[_-]+/g, ' ').replace(/\b\w/g, c => c.toUpperCase());

const ICONS = {
  dashboard: '<rect x="3" y="3" width="7" height="9" rx="1"/><rect x="14" y="3" width="7" height="5" rx="1"/><rect x="14" y="12" width="7" height="9" rx="1"/><rect x="3" y="16" width="7" height="5" rx="1"/>',
  users: '<path d="M17 21v-2a4 4 0 0 0-4-4H5a4 4 0 0 0-4 4v2"/><circle cx="9" cy="7" r="4"/><path d="M23 21v-2a4 4 0 0 0-3-3.87"/><path d="M16 3.13a4 4 0 0 1 0 7.75"/>',
  tasks: '<path d="M9 11l3 3L22 4"/><path d="M21 12v7a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h11"/>',
  settings: '<circle cx="12" cy="12" r="3"/><path d="M19.4 15a1.65 1.65 0 0 0 .33 1.82l.06.06a2 2 0 0 1-2.83 2.83l-.06-.06a1.65 1.65 0 0 0-1.82-.33 1.65 1.65 0 0 0-1 1.51V21a2 2 0 0 1-4 0v-.09a1.65 1.65 0 0 0-1-1.51 1.65 1.65 0 0 0-1.82.33l-.06.06a2 2 0 0 1-2.83-2.83l.06-.06a1.65 1.65 0 0 0 .33-1.82 1.65 1.65 0 0 0-1.51-1H3a2 2 0 0 1 0-4h.09a1.65 1.65 0 0 0 1.51-1 1.65 1.65 0 0 0-.33-1.82l-.06-.06a2 2 0 0 1 2.83-2.83l.06.06a1.65 1.65 0 0 0 1.82.33h.01a1.65 1.65 0 0 0 1-1.51V3a2 2 0 0 1 4 0v.09a1.65 1.65 0 0 0 1 1.51h.01a1.65 1.65 0 0 0 1.82-.33l.06-.06a2 2 0 0 1 2.83 2.83l-.06.06a1.65 1.65 0 0 0-.33 1.82v.01a1.65 1.65 0 0 0 1.51 1H21a2 2 0 0 1 0 4h-.09a1.65 1.65 0 0 0-1.51 1z"/>',
  table: '<rect x="3" y="3" width="18" height="18" rx="2"/><line x1="3" y1="9" x2="21" y2="9"/><line x1="3" y1="15" x2="21" y2="15"/><line x1="9" y1="9" x2="9" y2="21"/>',
  stats: '<polyline points="22 12 18 12 15 21 9 3 6 12 2 12"/>',
  chart: '<line x1="18" y1="20" x2="18" y2="10"/><line x1="12" y1="20" x2="12" y2="4"/><line x1="6" y1="20" x2="6" y2="14"/>',
  form: '<path d="M11 4H4a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h14a2 2 0 0 0 2-2v-7"/><path d="M18.5 2.5a2.12 2.12 0 0 1 3 3L12 15l-4 1 1-4 9.5-9.5z"/>',
  action: '<polygon points="13 2 3 14 12 14 11 22 21 10 12 10 13 2"/>',
  log: '<line x1="8" y1="6" x2="21" y2="6"/><line x1="8" y1="12" x2="21" y2="12"/><line x1="8" y1="18" x2="21" y2="18"/><line x1="3" y1="6" x2="3.01" y2="6"/><line x1="3" y1="12" x2="3.01" y2="12"/><line x1="3" y1="18" x2="3.01" y2="18"/>',
  detail: '<circle cx="12" cy="12" r="10"/><line x1="12" y1="16" x2="12" y2="12"/><line x1="12" y1="8" x2="12.01" y2="8"/>',
  import: '<path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="17 8 12 3 7 8"/><line x1="12" y1="3" x2="12" y2="15"/>',
  upload: '<path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="17 8 12 3 7 8"/><line x1="12" y1="3" x2="12" y2="15"/>',
  download: '<path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="7 10 12 15 17 10"/><line x1="12" y1="15" x2="12" y2="3"/>',
  sun: '<circle cx="12" cy="12" r="5"/><line x1="12" y1="1" x2="12" y2="3"/><line x1="12" y1="21" x2="12" y2="23"/><line x1="4.22" y1="4.22" x2="5.64" y2="5.64"/><line x1="18.36" y1="18.36" x2="19.78" y2="19.78"/><line x1="1" y1="12" x2="3" y2="12"/><line x1="21" y1="12" x2="23" y2="12"/><line x1="4.22" y1="19.78" x2="5.64" y2="18.36"/><line x1="18.36" y1="5.64" x2="19.78" y2="4.22"/>',
  moon: '<path d="M21 12.79A9 9 0 1 1 11.21 3 7 7 0 0 0 21 12.79z"/>',
  refresh: '<polyline points="23 4 23 10 17 10"/><path d="M20.49 15a9 9 0 1 1-2.12-9.36L23 10"/>',
  check: '<polyline points="20 6 9 17 4 12"/>',
  alert: '<path d="M10.29 3.86L1.82 18a2 2 0 0 0 1.71 3h16.94a2 2 0 0 0 1.71-3L13.71 3.86a2 2 0 0 0-3.42 0z"/><line x1="12" y1="9" x2="12" y2="13"/><line x1="12" y1="17" x2="12.01" y2="17"/>',
  'arrow-left': '<line x1="19" y1="12" x2="5" y2="12"/><polyline points="12 19 5 12 12 5"/>',
  'arrow-right': '<line x1="5" y1="12" x2="19" y2="12"/><polyline points="12 5 19 12 12 19"/>',
  'chevron-up': '<polyline points="18 15 12 9 6 15"/>',
  'chevron-down': '<polyline points="6 9 12 15 18 9"/>',
  shield: '<path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/>',
  database: '<ellipse cx="12" cy="5" rx="9" ry="3"/><path d="M21 12c0 1.66-4 3-9 3s-9-1.34-9-3"/><path d="M3 5v14c0 1.66 4 3 9 3s9-1.34 9-3V5"/>',
  mail: '<path d="M4 4h16c1.1 0 2 .9 2 2v12c0 1.1-.9 2-2 2H4c-1.1 0-2-.9-2-2V6c0-1.1.9-2 2-2z"/><polyline points="22,6 12,13 2,6"/>',
  key: '<path d="M21 2l-2 2m-7.61 7.61a5.5 5.5 0 1 1-7.778 7.778 5.5 5.5 0 0 1 7.777-7.777zm0 0L15.5 7.5m0 0l3 3L22 7l-3-3m-3.5 3.5L19 4"/>',
  layers: '<polygon points="12 2 2 7 12 12 22 7 12 2"/><polyline points="2 17 12 22 22 17"/><polyline points="2 12 12 17 22 12"/>',
  folder: '<path d="M22 19a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h5l2 3h9a2 2 0 0 1 2 2z"/>',
  terminal: '<polyline points="4 17 10 11 4 5"/><line x1="12" y1="19" x2="20" y2="19"/>',
  spreadsheet: '<path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/><polyline points="14 2 14 8 20 8"/><line x1="8" y1="13" x2="16" y2="13"/><line x1="8" y1="17" x2="16" y2="17"/>',
  book: '<path d="M2 3h6a4 4 0 0 1 4 4v14a3 3 0 0 0-3-3H2z"/><path d="M22 3h-6a4 4 0 0 0-4 4v14a3 3 0 0 1 3-3h7z"/>',
  copy: '<rect x="9" y="9" width="13" height="13" rx="2" ry="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/>',
  custom: '<polygon points="12 2 2 7 12 12 22 7 12 2"/><polyline points="2 17 12 22 22 17"/><polyline points="2 12 12 17 22 12"/>'
};

function svgIcon(name, size = 14) {
  const key = String(name || '').trim().toLowerCase();
  const paths = ICONS[key] || ICONS.layers;
  return `<svg class="ico" width="${size}" height="${size}" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${paths}</svg>`;
}

function groupIcon(g, size = 14) {
  if (g.icon && ICONS[String(g.icon).toLowerCase()]) return svgIcon(g.icon, size);
  const low = String(g.name || '').toLowerCase();
  if (low.includes('dash') || low.includes('over')) return svgIcon('dashboard', size);
  if (low.includes('user') || low.includes('team') || low.includes('member')) return svgIcon('users', size);
  if (low.includes('task') || low.includes('audit') || low.includes('order')) return svgIcon('tasks', size);
  if (low.includes('op') || low.includes('maint') || low.includes('sys') || low.includes('set')) return svgIcon('settings', size);
  if (low.includes('mail') || low.includes('notif')) return svgIcon('mail', size);
  if (low.includes('db') || low.includes('data')) return svgIcon('database', size);
  return svgIcon('folder', size);
}

function itemIcon(it, size = 14) {
  if (it.icon && ICONS[String(it.icon).toLowerCase()]) return svgIcon(it.icon, size);
  return svgIcon(it.type || 'layers', size);
}

async function adminApi(path, opts = {}) {
  const res = await fetch(API + path, {
    ...opts,
    headers: { 'X-Lyn-Admin': '1', ...(opts.body ? {'Content-Type': 'application/json'} : {}), ...(opts.headers || {}) }
  });
  const text = await res.text();
  let data = null;
  try { data = JSON.parse(text); } catch { data = { error: text }; }
  return { status: res.status, ok: res.ok, data };
}

let schema = null;
let activeTab = 'overview';
let activeSub = null;
let overviewQuery = '';
let docsQuery = '';
const groupDocsOpen = {};
const itemState = {};
let rbacData = null;
let rbacLoading = false;
let rbacFlash = null;
let rbacSelectedRoleId = null;
let rbacDraftRoleId = null;
let rbacDraftPerms = new Set();
let rbacPermQuery = '';
let rbacConfirmDelete = null;
let rbacInspectUserId = '';
let rbacInspectCheck = '';
let rbacInspectResult = null;

function stOf(id) {
  if (!itemState[id]) {
    itemState[id] = {
      loading: false, status: null, ok: null, durationMs: null,
      result: undefined, error: null, fieldErrors: {}, rawOpen: false,
      sortCol: null, sortDir: 'asc', search: '', page: 1, perPage: 25,
      confirmPending: false,
      csvMode: 'file', csvFile: null, csvFileName: '', csvText: '', csvPreview: null
    };
  }
  return itemState[id];
}

function syncThemeBtn() {
  const isLight = document.documentElement.dataset.theme === 'light';
  const btn = document.getElementById('toggle-theme');
  if (!btn) return;
  btn.innerHTML = svgIcon(isLight ? 'moon' : 'sun', 14);
  btn.title = isLight ? 'Switch to dark theme' : 'Switch to light theme';
  btn.setAttribute('aria-label', btn.title);
}
document.getElementById('toggle-theme').onclick = () => {
  const next = document.documentElement.dataset.theme === 'light' ? 'dark' : 'light';
  document.documentElement.dataset.theme = next;
  try { localStorage.setItem('lyn_studio_theme', next); } catch {}
  syncThemeBtn();
};
syncThemeBtn();

document.getElementById('toggle-sidebar').onclick = () => {
  document.body.classList.toggle('sidebar-collapsed');
};
document.getElementById('btn-refresh').onclick = () => refreshActive();
document.getElementById('btn-logout').onclick = async () => {
  await adminApi('logout', { method: 'POST' });
  window.location.href = BASE;
};

function typeBadgeClass(t) {
  if (t === 'stats' || t === 'chart') return 'b-get';
  if (t === 'table' || t === 'log' || t === 'detail') return 'b-post';
  if (t === 'action' || t === 'import') return 'b-warn';
  if (t === 'form') return 'b-attr';
  return 'b-attr';
}

function shortType(t) {
  return ({table:'TBL',stats:'KPI',form:'FRM',action:'ACT',log:'LOG',detail:'DTL',chart:'CHT',import:'CSV',custom:'CST'})[t] || t.slice(0,3).toUpperCase();
}

function transportBadge(it) {
  if (it.kind === 'endpoint') {
    const cls = it.method === 'GET' ? 'b-get' : (it.method === 'DELETE' ? 'b-err' : 'b-post');
    return `<span class="badge ${cls}">${esc(it.method)}</span> <code>${esc(it.path)}</code>`;
  }
  if (it.kind === 'rpc') {
    return `<span class="badge b-attr">RPC</span> <code>${esc(it.fn)}()</code>`;
  }
  return `<span class="badge b-warn">ADMIN RPC</span> <code>${esc(it.fn)}()</code>`;
}

function renderTopTabs() {
  const nav = document.getElementById('top-tabs');
  const groups = schema.groups || [];
  let html = `<button class="top-nav ${activeTab === 'overview' ? 'active' : ''}" data-tab="overview" onclick="switchTab('overview', null)">${svgIcon('layers', 14)}<span>Overview</span></button>`;
  for (const g of groups) {
    html += `<button class="top-nav ${activeTab === g.slug ? 'active' : ''}" data-tab="${esc(g.slug)}" onclick="switchTab(${jsArg(g.slug)}, null)">${groupIcon(g, 14)}<span>${esc(g.name)}</span><span class="top-count">${g.count}</span></button>`;
  }
  const rbacSum = schema.rbacSummary || { roles: 0, permissions: 0, groups: 0 };
  html += `<button class="top-nav ${activeTab === 'rbac' ? 'active' : ''}" data-tab="rbac" onclick="switchTab('rbac', 'roles')">${svgIcon('shield', 14)}<span>Access Control</span><span class="top-count">${rbacSum.roles}</span></button>`;
  html += `<button class="top-nav ${activeTab === 'docs' ? 'active' : ''}" data-tab="docs" onclick="switchTab('docs', 'quickstart')">${svgIcon('book', 14)}<span>Docs</span></button>`;
  nav.innerHTML = html;

  document.getElementById('tb-title').textContent = schema.title || 'Lyn Admin';
  document.getElementById('tb-count').textContent = `${schema.counts.total} item${schema.counts.total === 1 ? '' : 's'} / ${schema.counts.groups} tab${schema.counts.groups === 1 ? '' : 's'}`;
  const docsBtn = document.getElementById('btn-docs');
  if (docsBtn) docsBtn.style.background = activeTab === 'docs' ? 'var(--tb-active)' : '';
  const u = schema.user;
  document.getElementById('tb-user').textContent = u ? ((u.name || u.email || ('#' + u.id)) + (u.role ? ` (${u.role})` : '')) : (schema.mode === 'dev-loopback' ? 'Local Dev' : 'Admin');
  document.getElementById('btn-logout').style.display = schema.loggedIn ? 'inline-flex' : 'none';
  document.getElementById('btn-login-link').style.display = (!schema.loggedIn && schema.loginAvailable) ? 'inline-flex' : 'none';
  const studioEl = document.getElementById('tb-studio');
  if (schema.studioUrl) {
    studioEl.href = schema.studioUrl;
    studioEl.style.display = 'inline-flex';
  } else {
    studioEl.style.display = 'none';
  }
}

function syncHash() {
  try {
    const h = activeSub ? `#${encodeURIComponent(activeTab)}/${encodeURIComponent(activeSub)}` : `#${encodeURIComponent(activeTab)}`;
    if (location.hash !== h) history.replaceState(null, '', h);
  } catch {}
}

function switchTab(tab, sub = null) {
  activeTab = tab;
  activeSub = sub;
  syncHash();
  renderTopTabs();
  renderCurrentView();
}
window.switchTab = switchTab;

function openItem(id) {
  const it = (schema.items || []).find(x => x.id === id);
  if (!it) return;
  switchTab(it.groupSlug, 'item:' + it.id);
}
window.openItem = openItem;

function renderCurrentView() {
  if (activeTab === 'overview') {
    renderOverview();
  } else if (activeTab === 'rbac') {
    renderRbac(activeSub || 'roles');
  } else if (activeTab === 'docs') {
    renderDocs(activeSub || 'quickstart');
  } else {
    renderGroup(activeTab);
  }
}

async function refreshActive() {
  if (activeTab === 'overview' || activeTab === 'docs') {
    await boot(false);
    return;
  }
  if (activeTab === 'rbac') {
    await loadRbac(true);
    return;
  }
  const items = visibleGroupItems(activeTab);
  for (const it of items) {
    if (it.autoLoad || stOf(it.id).result !== undefined) {
      executeItem(it.id, true);
    }
  }
}

function renderOverview() {
  const items = schema.items || [];
  const groups = schema.groups || [];
  const byType = schema.counts.byType || {};
  const typeKeys = Object.keys(byType).sort();
  const filterType = activeSub && activeSub.startsWith('type:') ? activeSub.slice(5) : null;

  let side = `
    <div class="side-group">Overview</div>
    <button class="nav ${!filterType ? 'active' : ''}" onclick="switchTab('overview', null)"><span class="nav-label">${svgIcon('layers', 14)}<span>All Groups &amp; Items</span></span><span class="nav-count">${items.length}</span></button>
  `;
  if (groups.length) {
    side += `<div class="side-group">Group Tabs</div>`;
    for (const g of groups) {
      side += `<button class="nav" onclick="switchTab(${jsArg(g.slug)}, null)"><span class="nav-label">${groupIcon(g, 14)}<span>${esc(g.name)}</span></span><span class="nav-count">${g.count}</span></button>`;
    }
  }
  if (typeKeys.length) {
    side += `<div class="side-group">Filter by Type</div>`;
    for (const t of typeKeys) {
      side += `<button class="nav ${filterType === t ? 'active' : ''}" onclick="switchTab('overview', ${jsArg('type:' + t)})"><span class="nav-label">${svgIcon(t, 14)}<span>${esc(humanize(t))}</span></span><span class="nav-count">${byType[t]}</span></button>`;
    }
  }
  renderSidebar(side, null, null);

  if (!items.length) {
    document.getElementById('admin-main').innerHTML = `
      <h1>
        <span class="h1-title">${svgIcon('layers', 18)}<span>${esc(schema.title)}</span> <span class="badge b-attr">0 discovered</span></span>
        <button class="btn sec" onclick="switchTab('docs', 'quickstart')">${svgIcon('book', 13)}<span>Open Admin Docs</span></button>
      </h1>
      <div class="card">
        <div class="card-head"><span>Quickstart — Annotate Endpoints &amp; RPCs with admin(...)</span></div>
        <div class="pad">
          <p class="muted" style="margin-top:0">No admin endpoints or RPCs were discovered yet. Add <code>admin(...)</code> above any <code>route</code> endpoint, RPC server function, or plain <code>.lynr</code> function (or create routes under <code>/api/admin/*</code>):</p>
          ${docCodeBlock(`admin group: "Users", type: Lyn::Admin::TABLE, title: "All Users"
route "/api/admin/users"
def list_admin_users(search = "")
  { "items" => [] }
end

admin group: "Users", type: Lyn::Admin::IMPORT, title: "Import Users CSV", columns: %w[name email role]
route "/api/admin/users/import", method: "POST"
def import_admin_users(file, dry_run = false)
  { "dryRun" => dry_run, "imported" => 0 }
end`)}
        </div>
      </div>`;
    return;
  }

  const q = overviewQuery.trim().toLowerCase();
  const filtered = items.filter(it => {
    if (filterType && it.type !== filterType) return false;
    if (!q) return true;
    return [it.title, it.description, it.group, it.type, it.fn, it.path || ''].join(' ').toLowerCase().includes(q);
  });

  const groupCards = !filterType && !q ? `<div class="group-grid">${groups.map(g => {
    const gItems = items.filter(x => x.groupSlug === g.slug);
    const preview = gItems.slice(0, 4).map(it => `
      <div style="display:flex;justify-content:space-between;align-items:center;gap:8px;padding:4px 0;border-bottom:1px dotted var(--border)">
        <a href="javascript:void(0)" onclick="openItem(${jsArg(it.id)})" style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap">${esc(it.title)}</a>
        <span class="badge ${typeBadgeClass(it.type)}">${esc(it.type)}</span>
      </div>`).join('');
    return `<div class="card" style="margin-bottom:0;display:flex;flex-direction:column">
      <div class="card-head">
        <span class="card-title">${groupIcon(g, 15)}<span>${esc(g.name)}</span></span>
        <span class="badge b-attr">${g.count} item${g.count === 1 ? '' : 's'}</span>
      </div>
      <div class="pad" style="flex:1;display:flex;flex-direction:column;gap:8px">
        ${g.description ? `<div class="muted" style="font-size:12px">${esc(g.description)}</div>` : ''}
        <div>${preview}${gItems.length > 4 ? `<div class="muted" style="font-size:11px;padding-top:5px">+ ${gItems.length - 4} more</div>` : ''}</div>
        <div style="margin-top:auto;padding-top:8px">
          <button class="btn" onclick="switchTab(${jsArg(g.slug)}, null)"><span>Open ${esc(g.name)} Tab</span>${svgIcon('arrow-right', 13)}</button>
        </div>
      </div>
    </div>`;
  }).join('')}</div>` : '';

  const dirRows = filtered.map(it => `<tr>
    <td><strong><a href="javascript:void(0)" onclick="openItem(${jsArg(it.id)})" style="display:inline-flex;align-items:center;gap:6px">${itemIcon(it, 13)}<span>${esc(it.title)}</span></a></strong>${it.description ? `<div class="muted" style="font-size:12px">${esc(it.description)}</div>` : ''}</td>
    <td><button class="btn sec sm" onclick="switchTab(${jsArg(it.groupSlug)}, null)">${esc(it.group)}</button></td>
    <td><span class="badge ${typeBadgeClass(it.type)}">${esc(it.type)}</span></td>
    <td>${transportBadge(it)}</td>
    <td>${it.ability ? `<span class="badge b-warn">${esc(it.ability)}</span>` : '<span class="muted">--</span>'}</td>
    <td style="text-align:right"><button class="btn sm" onclick="openItem(${jsArg(it.id)})">Open</button></td>
  </tr>`).join('') || '<tr><td colspan="6" class="muted">No matching admin endpoints or RPCs.</td></tr>';

  document.getElementById('admin-main').innerHTML = `
    <h1>
      <span class="h1-title">${svgIcon(filterType || 'layers', 18)}<span>${filterType ? esc(humanize(filterType)) + ' Panels' : esc(schema.title) + ' Overview'}</span> <span class="badge b-attr">${esc(schema.framework)} / Ruby ${esc(schema.rubyVersion)}</span></span>
      <div class="row">
        <label for="ov-search" class="muted" style="font-size:12px">Search</label>
        <input id="ov-search" name="ov-search" value="${esc(overviewQuery)}" placeholder="Filter endpoints, RPCs, groups..." style="width:240px" oninput="overviewQuery=this.value;renderOverview()">
        <button class="btn sec" onclick="switchTab('docs', 'quickstart')">${svgIcon('book', 13)}<span>Admin Docs</span></button>
      </div>
    </h1>
    <div class="grid">
      <div class="stat"><div class="label">Admin Items</div><div class="val">${schema.counts.total}</div></div>
      <div class="stat"><div class="label">Group Tabs</div><div class="val">${schema.counts.groups}</div></div>
      <div class="stat"><div class="label">HTTP Endpoints</div><div class="val">${schema.counts.endpoints}</div></div>
      <div class="stat"><div class="label">RPC Functions</div><div class="val">${schema.counts.rpcs + schema.counts.adminRpcs}</div></div>
    </div>
    ${groupCards}
    <div class="card">
      <div class="card-head"><span>Discovered Endpoints &amp; RPCs</span><span>${filtered.length} shown</span></div>
      <div class="tbl-wrap">
        <table>
          <thead><tr><th>Title</th><th>Group</th><th>Type</th><th>Transport</th><th>Gate</th><th></th></tr></thead>
          <tbody>${dirRows}</tbody>
        </table>
      </div>
    </div>`;
  const searchEl = document.getElementById('ov-search');
  if (searchEl && overviewQuery) {
    searchEl.focus();
    searchEl.setSelectionRange(overviewQuery.length, overviewQuery.length);
  }
}
window.renderOverview = renderOverview;

function copyDocCode(btn) {
  const pre = btn.parentElement && btn.parentElement.querySelector('pre');
  if (!pre) return;
  const text = pre.textContent || '';
  if (navigator.clipboard && navigator.clipboard.writeText) {
    navigator.clipboard.writeText(text).then(() => {
      btn.innerHTML = `${svgIcon('check', 12)}<span>Copied</span>`;
      setTimeout(() => { btn.innerHTML = `${svgIcon('copy', 12)}<span>Copy</span>`; }, 1400);
    }).catch(() => {});
  }
}
window.copyDocCode = copyDocCode;

function copyIconName(btn, key) {
  if (navigator.clipboard && navigator.clipboard.writeText) {
    navigator.clipboard.writeText(key).catch(() => {});
  }
  btn.classList.add('copied');
  const label = btn.querySelector('span');
  if (label) {
    label.textContent = key + ' (copied)';
    setTimeout(() => {
      btn.classList.remove('copied');
      label.textContent = key;
    }, 1200);
  }
}
window.copyIconName = copyIconName;

function docCodeBlock(code) {
  return `<div class="code-wrap"><button type="button" class="btn sec sm copy-btn" onclick="copyDocCode(this)">${svgIcon('copy', 12)}<span>Copy</span></button><pre>${esc(code)}</pre></div>`;
}

function discoveryBadge(mode) {
  if (mode === 'attribute') return '<span class="badge b-get">admin(...)</span>';
  if (mode === 'registered') return '<span class="badge b-post">Lyn::Admin.register()</span>';
  if (mode === 'convention') return '<span class="badge b-warn">convention</span>';
  return `<span class="badge b-attr">${esc(mode || 'auto')}</span>`;
}

const DOC_SECTIONS = [
  { id: 'quickstart', label: 'Quickstart & Architecture', icon: 'book', keywords: 'start overview architecture flow pipeline hash url setup hello lynr ruby' },
  { id: 'discovery', label: 'Discovery & Live Inspector', icon: 'layers', keywords: 'discover route rpc admin_rpc register convention infer regex hidden auto_discover include_all inspector' },
  { id: 'attributes', label: 'admin(...) & Ruby API', icon: 'terminal', keywords: 'macro group register app admin options parameters ruby api reference' },
  { id: 'groups', label: 'Groups, Tabs & SVG Icons', icon: 'folder', keywords: 'tabs group order group_order slug icon svg gallery focus raw json refresh' },
  { id: 'types', label: 'Panel Types & Return Shapes', icon: 'table', keywords: 'stats table chart log detail form action import custom json rows badge color status' },
  { id: 'fields', label: 'Forms, Fields & Validation', icon: 'form', keywords: 'form input param select checkbox number date email password textarea json validate 422 errors path query body' },
  { id: 'csv', label: 'CSV Import & Export', icon: 'upload', keywords: 'csv import export upload dropzone paste preview template dry_run UploadedFile multipart bom' },
  { id: 'rbac', label: 'Permissions & RBAC', icon: 'shield', keywords: 'permission object role group user group granular access control isAllowed is_allowed jsx div component matrix wildcard' },
  { id: 'security', label: 'Login, Auth & Troubleshooting', icon: 'key', keywords: 'login logout password auth ability guard production env localhost dev-login csrf headers rate limit troubleshoot faq' }
];

function renderSidebar(mainHtml, activeDocId = null, groupSlug = null, filterDocs = '') {
  const q = String(filterDocs || '').trim().toLowerCase();
  const visibleSections = q
    ? DOC_SECTIONS.filter(s => (s.label + ' ' + s.keywords + ' ' + s.id).toLowerCase().includes(q))
    : DOC_SECTIONS;

  const docsVisible = groupSlug ? !!groupDocsOpen[groupSlug] : false;
  const tabDocsPill = groupSlug
    ? `<button type="button" class="side-docs-pill ${docsVisible ? 'active' : ''}" onclick="toggleGroupDocs(${jsArg(groupSlug)})" title="Toggle contextual docs for this tab">${docsVisible ? 'Hide Tab' : 'Tab Docs'}</button>`
    : '';

  const docsList = visibleSections.length
    ? visibleSections.map(s => `<button class="nav ${activeDocId === s.id ? 'active' : ''}" onclick="switchTab('docs', ${jsArg(s.id)})"><span class="nav-label">${svgIcon(s.icon, 13)}<span>${esc(s.label)}</span></span></button>`).join('')
    : `<div class="muted" style="padding:6px 10px;font-size:12px">No matching docs.</div>`;

  document.getElementById('sidebar').innerHTML = `
    <div class="side-main">${mainHtml}</div>
    <div class="side-docs" aria-label="Documentation">
      <div class="side-docs-head">
        <span class="side-docs-title">${svgIcon('book', 13)}<span>Documentation</span></span>
        ${tabDocsPill}
      </div>
      <div class="side-docs-list">${docsList}</div>
    </div>`;
}

function renderDocs(sec = 'quickstart') {
  const valid = DOC_SECTIONS.some(s => s.id === sec) ? sec : 'quickstart';
  activeSub = valid;
  const q = docsQuery.trim().toLowerCase();
  const visibleSections = q
    ? DOC_SECTIONS.filter(s => (s.label + ' ' + s.keywords + ' ' + s.id).toLowerCase().includes(q))
    : DOC_SECTIONS;

  const items = schema.items || [];
  const groups = schema.groups || [];
  let side = `
    <div class="side-group">Overview</div>
    <button class="nav" onclick="switchTab('overview', null)"><span class="nav-label">${svgIcon('layers', 14)}<span>All Groups &amp; Items</span></span><span class="nav-count">${items.length}</span></button>
  `;
  if (groups.length) {
    side += `<div class="side-group">Group Tabs</div>`;
    for (const g of groups) {
      side += `<button class="nav" onclick="switchTab(${jsArg(g.slug)}, null)"><span class="nav-label">${groupIcon(g, 14)}<span>${esc(g.name)}</span></span><span class="nav-count">${g.count}</span></button>`;
    }
  }
  renderSidebar(side, valid, null, docsQuery);

  const idx = DOC_SECTIONS.findIndex(s => s.id === valid);
  const prevSec = idx > 0 ? DOC_SECTIONS[idx - 1] : null;
  const nextSec = idx >= 0 && idx < DOC_SECTIONS.length - 1 ? DOC_SECTIONS[idx + 1] : null;
  const allItems = schema.items || [];
  const iconKeys = ['dashboard','users','tasks','settings','table','stats','chart','form','action','log','detail','import','upload','download','shield','database','mail','key','layers','folder','terminal','spreadsheet','book'];

  let content = '';
  if (valid === 'quickstart') {
    content = `
      <div class="grid">
        <div class="stat"><div class="label">Discovered Items</div><div class="val">${schema.counts.total}</div></div>
        <div class="stat"><div class="label">HTTP Endpoints</div><div class="val">${schema.counts.endpoints}</div></div>
        <div class="stat"><div class="label">RPC + Admin RPC</div><div class="val">${schema.counts.rpcs + schema.counts.adminRpcs}</div></div>
        <div class="stat"><div class="label">Active Group Tabs</div><div class="val">${schema.counts.groups}</div></div>
        <div class="stat"><div class="label">Security Mode</div><div class="val" style="font-size:16px">${esc(schema.mode)}</div></div>
      </div>

      <div class="card">
        <div class="card-head"><span>How Lyn Admin Works End-to-End</span><span>Zero boilerplate UI</span></div>
        <div class="pad">
          <p class="muted" style="margin-top:0">Lyn Admin inspects your compiled <code>.lynr</code> functions, <code>route</code> endpoints, server RPCs, and <code>Lyn::Admin.register</code> callables via Prism AST and Ruby reflection, builds a typed JSON schema at <code>GET ${esc(schema.prefix)}/api/schema</code>, organizes items into top-level group tabs, and renders native interactive controls for each declared type.</p>
          <div class="doc-flow">
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('terminal', 13)}<span>1. Declare</span></div>
              <div class="doc-step-body">Add <code>admin(...)</code> above any <code>.lynr</code> endpoint/RPC, follow <code>/api/admin/*</code> conventions, or call <code>Lyn::Admin.register</code>.</div>
            </div>
            <div class="doc-arrow">${svgIcon('arrow-right', 15)}</div>
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('layers', 13)}<span>2. Inspect &amp; Group</span></div>
              <div class="doc-step-body">Parameters, default types, Ruby <code>#</code> comments, <code>auth</code> / <code>permission</code> gates, and <code>Lyn::Admin.group</code> metadata are extracted automatically.</div>
            </div>
            <div class="doc-arrow">${svgIcon('arrow-right', 15)}</div>
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('table', 13)}<span>3. Render by Type</span></div>
              <div class="doc-step-body">Each tab renders live KPI cards, searchable tables, charts, forms, CSV importers, logs, detail views, and confirmed actions.</div>
            </div>
            <div class="doc-arrow">${svgIcon('arrow-right', 15)}</div>
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('shield', 13)}<span>4. Invoke Safely</span></div>
              <div class="doc-step-body">Every call enforces signed session auth, <code>X-Lyn-Admin</code> CSRF, per-item abilities, plus the function's own <code>auth</code>, <code>permission</code>, and <code>rate_limit</code>.</div>
            </div>
          </div>
          <div class="doc-callout ok">
            <strong>Available on every tab:</strong> Open any group tab and click <strong>Tab Docs</strong> in its header (or <strong>Documentation</strong> in the pinned bottom sidebar dock) to inspect why each item appeared, copy its <code>Lyn::Admin.group</code> config, or jump straight to the matching guide.
          </div>
        </div>
      </div>

      <div class="card">
        <div class="card-head"><span>60-Second Complete Starter Example</span><span>bootstrap.rb + ui/api/admin.lynr</span></div>
        <div class="pad">
          <div class="doc-sub">${svgIcon('folder', 14)}<span>Step 1 — Configure group tabs &amp; security in bootstrap.rb</span></div>
          ${docCodeBlock(`# bootstrap.rb
Lyn::Admin.group("Dashboard", icon: "dashboard", order: 1, description: "Live health, KPIs, and charts")
Lyn::Admin.group("Users", icon: "users", order: 2, description: "Accounts, roles, and bulk CSV import")
Lyn::Admin.group("Operations", icon: "settings", order: 3, description: "Diagnostics and maintenance jobs")

# In development, lynr serve / hot_reload: true mounts /_lyn/admin automatically.
# In production, call app.admin(ability: "admin", title: "Acme Admin")`)}
          <div class="doc-sub">${svgIcon('terminal', 14)}<span>Step 2 — Annotate endpoints or admin-only functions in any .lynr file</span></div>
          ${docCodeBlock(`# ui/api/admin.lynr

# Fetch workspace KPI counters.
admin group: "Dashboard", type: Lyn::Admin::STATS, title: "Workspace KPIs", order: 1
route "/api/admin/kpis"
def admin_kpis
  {
    "healthy" => true,
    "users" => Db.table("users").count,
    "openOrders" => Db.table("orders").where("status", "open").count
  }
end

admin group: "Users", type: Lyn::Admin::TABLE, title: "All Users", order: 1,
      columns: %w[id name email role],
      fields: { role: { type: "select", options: %w[admin lead member] } }
route "/api/admin/users"
def list_admin_users(role = "", search = "")
  q = Db.table("users")
  q = q.where("role", role) unless role.to_s.empty?
  { "items" => q.get }
end

# Admin-only RPC: no route(), no UI callers -> NEVER exposed on public /_lyn/rpc!
admin group: "Users", type: Lyn::Admin::FORM, title: "Create User", order: 2,
      submit_label: "Create Account",
      fields: { role: { type: "select", options: %w[member lead admin] } }
auth "admin"
def create_admin_user(name, email, role = "member")
  clean = validate(
    { name: name.to_s.strip, email: email.to_s.strip.downcase },
    name: "required|min:2",
    email: "required|email"
  )
  id = Db.table("users").insert(clean.merge("role" => role))
  clean.merge("id" => id, "role" => role)
end`)}
          <div class="doc-sub">${svgIcon('layers', 14)}<span>Deep-Linkable Hash URLs</span></div>
          <p class="muted" style="margin:4px 0 0">Every screen updates the URL hash so views can be bookmarked or shared: <code>${esc(schema.prefix)}#overview</code>, <code>${esc(schema.prefix)}#&lt;group-slug&gt;</code>, <code>${esc(schema.prefix)}#&lt;group-slug&gt;/item:&lt;id&gt;</code> (focused card), <code>${esc(schema.prefix)}#rbac/roles</code>, and <code>${esc(schema.prefix)}#docs/&lt;section&gt;</code>.</p>
        </div>
      </div>`;
  } else if (valid === 'discovery') {
    const liveRows = allItems.map(it => `<tr>
      <td><strong><a href="javascript:void(0)" onclick="openItem(${jsArg(it.id)})" style="display:inline-flex;align-items:center;gap:6px">${itemIcon(it, 13)}<span>${esc(it.title)}</span></a></strong></td>
      <td>${discoveryBadge(it.discovery)}</td>
      <td><button class="btn sec sm" onclick="switchTab(${jsArg(it.groupSlug)}, null)">${esc(it.group)}</button></td>
      <td><span class="badge ${typeBadgeClass(it.type)}">${esc(it.type)}</span></td>
      <td>${it.autoLoad ? '<span class="badge b-get">Yes</span>' : '<span class="badge b-attr">Manual</span>'}</td>
      <td>${transportBadge(it)}</td>
      <td>${it.ability ? `<span class="badge b-warn">${esc(it.ability)}</span>` : '<span class="muted">--</span>'}</td>
      <td><code>${esc(it.source || '--')}</code></td>
    </tr>`).join('') || '<tr><td colspan="8" class="muted">No items currently discovered.</td></tr>';

    content = `
      <div class="card">
        <div class="card-head"><span>Live Discovery Inspector — Why Each Item Appears in This App</span><span>${allItems.length} discovered</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Item</th><th>Discovered Via</th><th>Group Tab</th><th>Type</th><th>Auto-Load</th><th>Transport</th><th>Gate</th><th>Source</th></tr></thead>
          <tbody>${liveRows}</tbody>
        </table></div>
      </div>

      <div class="card">
        <div class="card-head"><span>4 Ways Endpoints &amp; RPCs Enter ${esc(schema.prefix)}</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Source</th><th>Item ID Prefix</th><th>Invocation Transport</th><th>How to Declare</th><th>Publicly Exposed?</th></tr></thead>
          <tbody>
            <tr>
              <td><strong>1. HTTP Endpoints</strong></td>
              <td><code>endpoint:METHOD:/path</code></td>
              <td>Direct HTTP <code>GET</code> / <code>POST</code> / <code>PUT</code> / <code>PATCH</code> / <code>DELETE</code> (or <code>multipart/form-data</code> for uploads)</td>
              <td>Add <code>admin(...)</code> alongside <code>route "/api/..."</code> above any <code>def</code> in a <code>.lynr</code> file.</td>
              <td>At its <code>route</code> URL</td>
            </tr>
            <tr>
              <td><strong>2. Public RPC Functions</strong></td>
              <td><code>rpc:fn_name</code></td>
              <td><code>POST ${esc(schema.rpcPath || '/_lyn/rpc')}</code></td>
              <td>Add <code>admin(...)</code> above any server function called by a browser event handler.</td>
              <td>Via <code>${esc(schema.rpcPath || '/_lyn/rpc')}</code></td>
            </tr>
            <tr>
              <td><strong>3. Admin-Only .lynr Functions</strong></td>
              <td><code>admin_rpc:fn_name</code></td>
              <td><code>POST ${esc(schema.prefix)}/api/invoke</code></td>
              <td>Add <code>admin(...)</code> above a plain <code>.lynr</code> function with <em>no</em> <code>route</code> and <em>no</em> UI callers.</td>
              <td><span class="badge b-get">Admin Only</span> (never on <code>/_lyn/rpc</code>)</td>
            </tr>
            <tr>
              <td><strong>4. Programmatic Callables</strong></td>
              <td><code>registered:id</code></td>
              <td><code>POST ${esc(schema.prefix)}/api/invoke</code></td>
              <td>Call <code>Lyn::Admin.register("id", ...) { ... }</code> in <code>bootstrap.rb</code> or any Ruby service.</td>
              <td><span class="badge b-get">Admin Only</span></td>
            </tr>
          </tbody>
        </table></div>
      </div>

      <div class="card">
        <div class="card-head"><span>Automatic Convention Discovery &amp; Smart Inference</span><span>auto_discover: true</span></div>
        <div class="pad">
          <div class="doc-sub">${svgIcon('layers', 14)}<span>Zero-Config Convention Matching</span></div>
          <p class="muted" style="margin:0 0 8px">Even without an explicit <code>admin(...)</code> declaration, any <code>route</code> endpoint or public RPC is auto-discovered when <strong>any</strong> of these match:</p>
          <ul style="margin:0 0 14px;padding-left:20px;line-height:1.8">
            <li>Route path equals or starts with <code>/admin</code> or <code>/api/admin</code>, or contains <code>/admin/</code></li>
            <li>Function name starts with <code>admin_</code>, or its file lives under an <code>/admin/</code> folder</li>
            <li>Function carries <code>auth "...admin..."</code> (any ability name containing <code>admin</code>)</li>
          </ul>
          <div class="doc-callout">
            <strong>Plain helper safety:</strong> Plain <code>.lynr</code> functions with neither <code>route</code> nor JSX callers are <strong>never</strong> guessed by convention — they only appear when explicitly annotated with <code>admin(...)</code>.
          </div>

          <div class="doc-sub">${svgIcon('terminal', 14)}<span>How Unspecified Metadata Is Inferred</span></div>
          <div class="tbl-wrap" style="border:1px solid var(--border);border-radius:3px;margin:8px 0 14px"><table>
            <thead><tr><th>Property</th><th>Inference Rule When Omitted</th></tr></thead>
            <tbody>
              <tr><td><code>group</code></td><td>First non-placeholder URL segment after skipping leading <code>api</code> / <code>admin</code> (e.g. <code>/api/admin/reports/summary</code> maps to <strong>Reports</strong>); fallback <strong>General</strong>.</td></tr>
              <tr><td><code>type</code></td><td>
                1) File upload param + <code>import|csv|bulk</code> (or <code>import_*</code>) -> <code>import</code><br>
                2) Name matches <code>stats|metrics|kpi|summary|overview|counts</code> -> <code>stats</code><br>
                3) Name matches <code>audit|log|logs|activity|activities|events|feed|history</code> -> <code>log</code><br>
                4) Name matches <code>chart|breakdown|series|trend|distribution</code> -> <code>chart</code><br>
                5) Name matches <code>health|status|info|config|detail|inspect|get_|show_</code> -> <code>detail</code><br>
                6) HTTP <code>GET</code> or <code>list_|all_|search_|find_|browse_|fetch_</code> -> <code>table</code><br>
                7) HTTP <code>DELETE</code> or <code>delete_|remove_|purge_|prune_|clear_|reset_|flush_|run_|trigger_|dispatch_|revoke_|suspend_|ban_</code> -> <code>action</code><br>
                8) Otherwise: <code>form</code> if it accepts parameters, else <code>action</code>.
              </td></tr>
              <tr><td><code>danger</code> &amp; <code>confirm</code></td><td>Auto-enabled for HTTP <code>DELETE</code> or names matching <code>delete|remove|purge|prune|flush|revoke|reset|drop|destroy|ban|suspend</code>, with default prompt <code>"Are you sure you want to run &lt;Title&gt;?"</code>.</td></tr>
              <tr><td><code>title</code></td><td>Humanized Ruby method name (e.g. <code>list_admin_users</code> -> <strong>List Admin Users</strong>).</td></tr>
              <tr><td><code>description</code></td><td>First comment line directly above the method or its annotations (<code># Fetch workspace KPIs.</code>).</td></tr>
              <tr><td><code>auto_load</code></td><td><code>true</code> by default for <code>table</code>, <code>stats</code>, <code>log</code>, <code>detail</code>, and <code>chart</code> <strong>only when the method has no required parameters without defaults</strong>; <code>false</code> for <code>form</code>, <code>action</code>, <code>import</code>, <code>custom</code>.</td></tr>
              <tr><td><code>ability</code></td><td>Falls back to the method's <code>auth "ability"</code> or <code>permission "key"</code> automatically if <code>admin(ability: ...)</code> is omitted.</td></tr>
            </tbody>
          </table></div>

          <div class="doc-sub">${svgIcon('shield', 14)}<span>Controlling Discovery Scope</span></div>
          ${docCodeBlock(`# 1. Exclude a specific /api/admin/* route from /_lyn/admin
admin hidden: true
route "/api/admin/internal-webhook", method: "POST"
def internal_webhook
  { "ok" => true }
end

# 2. Require explicit admin(...) declarations only (disable convention guessing)
app.admin(ability: "admin", auto_discover: false)

# 3. Surface EVERY endpoint and RPC in the entire application
app.admin(ability: "admin", include_all: true)`)}
        </div>
      </div>`;
  } else if (valid === 'attributes') {
    content = `
      <div class="card">
        <div class="card-head"><span>admin(...) Macro Reference</span><span>Lyn::Admin (all 15 keyword options)</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Option</th><th>Type</th><th>Default</th><th>Behavior</th></tr></thead>
          <tbody>
            <tr><td><code>group:</code></td><td><code>String</code></td><td><code>"General"</code></td><td>Top-level tab name. Every distinct group becomes a tab in the topbar.</td></tr>
            <tr><td><code>type:</code></td><td><code>String / Symbol</code></td><td><code>Lyn::Admin::ACTION</code></td><td>Renderer: <code>table</code>, <code>stats</code>, <code>chart</code>, <code>log</code>, <code>detail</code>, <code>form</code>, <code>import</code>, <code>action</code>, or <code>custom</code>.</td></tr>
            <tr><td><code>title:</code></td><td><code>String?</code></td><td><code>nil</code></td><td>Card &amp; sidebar display title. Defaults to humanized method name.</td></tr>
            <tr><td><code>description:</code></td><td><code>String</code></td><td><code>""</code></td><td>Subtitle under the card header. Falls back to the leading Ruby <code>#</code> comment.</td></tr>
            <tr><td><code>icon:</code></td><td><code>String</code></td><td><code>""</code></td><td>Built-in SVG icon key (e.g. <code>"upload"</code>, <code>"users"</code>, <code>"shield"</code>). Defaults to the panel type's icon.</td></tr>
            <tr><td><code>order:</code></td><td><code>Integer</code></td><td><code>100</code></td><td>Sort priority within its group tab (lower numbers appear first; ties sort by title).</td></tr>
            <tr><td><code>group_order:</code></td><td><code>Integer?</code></td><td><code>nil</code></td><td>Optional tab-level sort priority when not explicitly configured via <code>Lyn::Admin.group</code>.</td></tr>
            <tr><td><code>ability:</code></td><td><code>String?</code></td><td><code>nil</code></td><td>Per-item <code>Lyn::Auth.can?(ability)</code> gate. Hides item from schema &amp; blocks direct invoke with HTTP 403. Falls back to <code>auth</code> / <code>permission</code>.</td></tr>
            <tr><td><code>fields:</code></td><td><code>Hash</code></td><td><code>{}</code></td><td>Per-parameter UI overrides keyed by Ruby parameter name (<code>type</code>, <code>label</code>, <code>options</code>, <code>placeholder</code>, <code>help</code>, <code>default</code>, <code>required</code>, <code>min</code>, <code>max</code>, <code>step</code>, <code>rows</code>).</td></tr>
            <tr><td><code>columns:</code></td><td><code>Array&lt;String&gt;</code></td><td><code>[]</code></td><td>Preferred column order for <code>Lyn::Admin::TABLE</code>, and CSV header columns for <code>Lyn::Admin::IMPORT</code>'s <strong>Download Template CSV</strong> button.</td></tr>
            <tr><td><code>confirm:</code></td><td><code>String?</code></td><td><code>nil</code></td><td>Displays an inline amber confirmation bar with this message before invoking.</td></tr>
            <tr><td><code>danger:</code></td><td><code>Boolean</code></td><td><code>false</code></td><td>Styles the submit button red (<code>.btn.danger</code>) for destructive operations.</td></tr>
            <tr><td><code>auto_load:</code></td><td><code>Boolean?</code></td><td><code>nil</code></td><td><code>nil</code> auto-loads read-only types without required args. Set <code>true</code> or <code>false</code> to override explicitly.</td></tr>
            <tr><td><code>submit_label:</code></td><td><code>String?</code></td><td><code>nil</code></td><td>Custom button label (defaults: <code>Load</code>, <code>Fetch</code>, <code>Submit</code>, <code>Run Action</code>, <code>Import CSV</code>, <code>Execute</code>).</td></tr>
            <tr><td><code>hidden:</code></td><td><code>Boolean</code></td><td><code>false</code></td><td>Excludes the endpoint/RPC from <code>/_lyn/admin</code> even when convention discovery or <code>include_all</code> matches.</td></tr>
          </tbody>
        </table></div>
      </div>

      <div class="card">
        <div class="card-head"><span>Programmatic Ruby APIs — Lyn::Admin.group &amp; Lyn::Admin.register</span><span>For bootstrap.rb &amp; plain Ruby services</span></div>
        <div class="pad">
          <p class="muted" style="margin-top:0">Use <code>Lyn::Admin.group</code> to configure tab metadata in one place, and <code>Lyn::Admin.register</code> to expose Ruby blocks, lambdas, or service methods that live outside <code>.lynr</code> files:</p>
          ${docCodeBlock(`# bootstrap.rb
Lyn::Admin.group(
  "Operations",
  icon: "settings",
  order: 40,
  description: "Cache flushing, queue maintenance, and diagnostics"
)

Lyn::Admin.register(
  "flush_app_cache",
  group: "Operations",
  type: Lyn::Admin::ACTION,
  title: "Flush Application Cache",
  description: "Clear cached entries by tag",
  icon: "terminal",
  order: 10,
  ability: "admin",
  fields: {
    tag: { type: "select", options: %w[all routes views queries], default: "all" },
    dry_run: { type: "checkbox", label: "Preview without clearing", default: false }
  },
  confirm: "Flush selected cache entries now?",
  danger: true,
  submit_label: "Flush Cache"
) do |tag: "all", dry_run: false|
  Lyn::Cache.flush unless dry_run
  { "tag" => tag, "dryRun" => dry_run, "ok" => true }
end`)}
        </div>
      </div>

      <div class="card">
        <div class="card-head"><span>Mounting &amp; Configuring app.admin(...)</span><span>All 10 keyword parameters</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Parameter</th><th>Type</th><th>Default</th><th>Description</th></tr></thead>
          <tbody>
            <tr><td><code>guard:</code></td><td><code>Proc(Request) -> Boolean</code></td><td><code>nil</code></td><td>Custom request predicate. Must return strictly <code>true</code>; otherwise returns 403.</td></tr>
            <tr><td><code>ability:</code></td><td><code>String?</code></td><td><code>nil</code></td><td>Requires <code>Lyn::Auth.can?(ability)</code>. Unauthenticated users see the login screen (or redirect if <code>built_in_login: false</code>).</td></tr>
            <tr><td><code>authenticate:</code></td><td><code>Proc(email, pw, req)</code></td><td><code>nil</code></td><td>Custom login verifier returning a user hash, <code>true</code>, or <code>nil</code>/<code>false</code>.</td></tr>
            <tr><td><code>title:</code></td><td><code>String</code></td><td><code>"Lyn Admin"</code></td><td>Console title displayed in the topbar, page <code>&lt;title&gt;</code>, and login card.</td></tr>
            <tr><td><code>built_in_login:</code></td><td><code>Boolean</code></td><td><code>true</code></td><td>Render the built-in Studio-styled login page vs. HTTP 302 redirecting guests to <code>Lyn::Auth.login_redirect</code>.</td></tr>
            <tr><td><code>require_login:</code></td><td><code>Boolean?</code></td><td><code>nil</code></td><td>Force login even in dev loopback mode (<code>true</code>) or let a visitor at this machine browse directly (<code>false</code>).</td></tr>
            <tr><td><code>auto_discover:</code></td><td><code>Boolean</code></td><td><code>true</code></td><td>Enable zero-config discovery for <code>/api/admin*</code>, <code>admin_*</code>, <code>/admin/</code>, and <code>auth "...admin..."</code>.</td></tr>
            <tr><td><code>include_all:</code></td><td><code>Boolean</code></td><td><code>false</code></td><td>Discover every endpoint and public RPC in the project (except those with <code>hidden: true</code>).</td></tr>
            <tr><td><code>allowed_hosts:</code></td><td><code>Array&lt;String&gt;</code></td><td><code>[]</code></td><td>Explicit Host header allow-list (merged with comma-separated <code>LYN_ADMIN_HOSTS</code> env var).</td></tr>
            <tr><td><code>prefix:</code></td><td><code>String</code></td><td><code>"/_lyn/admin"</code></td><td>Custom mount URL prefix (e.g. <code>"/internal/admin"</code>).</td></tr>
          </tbody>
        </table></div>
      </div>`;
  } else if (valid === 'groups') {
    content = `
      <div class="card">
        <div class="card-head"><span>Grouping Items into Tabs &amp; Sort Precedence</span></div>
        <div class="pad">
          <p class="muted" style="margin-top:0">Every distinct <code>group:</code> value becomes a top-level tab in the topbar and a clickable card on the Overview screen. Group names are matched case-insensitively when merging <code>Lyn::Admin.group(...)</code> metadata with item declarations.</p>
          <div class="doc-sub">${svgIcon('layers', 14)}<span>Sorting Rules</span></div>
          <ul style="margin:4px 0 14px;padding-left:20px;line-height:1.8">
            <li><strong>Tab order:</strong> <code>Lyn::Admin.group(..., order: N)</code> wins first; otherwise the lowest <code>group_order</code> among items in that group; otherwise the lowest item <code>order</code>; ties break alphabetically by group name.</li>
            <li><strong>Item order inside a tab:</strong> Ascending <code>order</code> (default <code>100</code>), then alphabetical by <code>title</code>.</li>
            <li><strong>Auto-icon fallback:</strong> When <code>icon:</code> is omitted, group tabs infer an SVG icon from their name: <code>dash</code>/<code>over</code> -> <code>dashboard</code>, <code>user</code>/<code>team</code>/<code>member</code> -> <code>users</code>, <code>task</code>/<code>audit</code>/<code>order</code> -> <code>tasks</code>, <code>op</code>/<code>maint</code>/<code>sys</code>/<code>set</code> -> <code>settings</code>, <code>mail</code>/<code>notif</code> -> <code>mail</code>, <code>db</code>/<code>data</code> -> <code>database</code>, else <code>folder</code>.</li>
          </ul>
          ${docCodeBlock(`# Define tabs cleanly once in bootstrap.rb
Lyn::Admin.group("Dashboard", icon: "dashboard", order: 1, description: "Real-time KPIs and breakdowns")
Lyn::Admin.group("Users & Team", icon: "users", order: 2, description: "Manage accounts, roles, and CSV import")
Lyn::Admin.group("Tasks & Audit", icon: "tasks", order: 3, description: "Directory search and audit stream")
Lyn::Admin.group("Operations", icon: "settings", order: 4, description: "Diagnostics and maintenance commands")`)}
        </div>
      </div>

      <div class="card">
        <div class="card-head"><span>Interactive Built-in SVG Icon Gallery</span><span>${iconKeys.length} icons / click any icon to copy key</span></div>
        <div class="pad">
          <p class="muted" style="margin-top:0">Lyn Admin uses crisp inline SVG icons only (zero emojis). Click any tile below to copy its icon name for <code>Lyn::Admin.group(..., icon: "...")</code> or <code>admin(icon: "...")</code>:</p>
          <div class="icon-grid">${iconKeys.map(k => `<button type="button" class="icon-tile" onclick="copyIconName(this, ${jsArg(k)})" title="Click to copy '${esc(k)}'">${svgIcon(k, 16)}<span>${esc(k)}</span></button>`).join('')}</div>
        </div>
      </div>

      <div class="card">
        <div class="card-head"><span>Tab Ergonomics &amp; Automatic Sibling Refresh</span></div>
        <div class="pad">
          <ul style="margin:0;padding-left:20px;line-height:1.85">
            <li><strong>Automatic sibling refresh:</strong> Whenever a <code>form</code>, <code>action</code>, or <code>import</code> succeeds inside a group tab, every auto-loaded read panel (<code>table</code>, <code>stats</code>, <code>chart</code>, <code>log</code>, <code>detail</code>) in that same group automatically re-fetches so your UI stays immediately in sync.</li>
            <li><strong>Focus mode:</strong> Click <strong>Focus</strong> on any card (or select an item in the left sidebar) to isolate that single endpoint/RPC with a bookmarkable URL hash (<code>#group/item:...</code>).</li>
            <li><strong>Raw JSON inspection:</strong> Every executed panel includes a <strong>Raw JSON</strong> / <strong>View Rendered</strong> toggle plus HTTP status code and latency timing (<code>HTTP 200 / 14.2 ms</code>).</li>
            <li><strong>Contextual Tab Docs:</strong> Click <strong>Tab Docs</strong> in any group tab header (or in the fixed Documentation sidebar dock) to inspect the exact items, configuration, and copyable Ruby boilerplate for that tab.</li>
          </ul>
        </div>
      </div>`;
  } else if (valid === 'types') {
    content = `
      <div class="card">
        <div class="card-head"><span>All 9 Admin Panel Types</span><span>Lyn::Admin constants</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Constant</th><th>Value</th><th>Default Auto-Load</th><th>Rendered UI</th><th>Expected Return Shape</th></tr></thead>
          <tbody>
            <tr><td><code>Lyn::Admin::STATS</code></td><td><code>"stats"</code></td><td><span class="badge b-get">Yes</span></td><td>KPI stat grid + boolean colors + nested sub-tables</td><td>Flat scalar Hash + optional nested Arrays of row Hashes</td></tr>
            <tr><td><code>Lyn::Admin::TABLE</code></td><td><code>"table"</code></td><td><span class="badge b-get">Yes</span></td><td>Searchable, sortable, paginated (25/pg) table + Export/Import CSV</td><td>Array of row Hashes, or wrapper with <code>items</code>/<code>data</code>/<code>rows</code>/etc.</td></tr>
            <tr><td><code>Lyn::Admin::CHART</code></td><td><code>"chart"</code></td><td><span class="badge b-get">Yes</span></td><td>Proportional horizontal bars with share % &amp; optional custom colors</td><td>Array of <code>{label, value, color?}</code> or flat <code>{key => number}</code> Hash</td></tr>
            <tr><td><code>Lyn::Admin::LOG</code></td><td><code>"log"</code></td><td><span class="badge b-get">Yes</span></td><td>Chronological audit stream with live log filter &amp; status badges</td><td>Array of event/log Hashes (same unwrapping as <code>TABLE</code>)</td></tr>
            <tr><td><code>Lyn::Admin::DETAIL</code></td><td><code>"detail"</code></td><td><span class="badge b-get">Yes</span></td><td>Two-column key/value property inspector + nested JSON blocks</td><td>Hash object</td></tr>
            <tr><td><code>Lyn::Admin::FORM</code></td><td><code>"form"</code></td><td><span class="badge b-warn">No</span></td><td>Auto-generated typed form + HTTP 422 inline field errors</td><td>Any JSON Hash/Array (refreshes sibling auto-load panels)</td></tr>
            <tr><td><code>Lyn::Admin::IMPORT</code></td><td><code>"import"</code></td><td><span class="badge b-warn">No</span></td><td>.csv dropzone, Paste CSV, live preview, Download Template, Dry Run</td><td>Summary Hash (rendered as KPI stats + nested error/created tables)</td></tr>
            <tr><td><code>Lyn::Admin::ACTION</code></td><td><code>"action"</code></td><td><span class="badge b-warn">No</span></td><td>Operational trigger + optional <code>danger</code> button &amp; inline <code>confirm</code></td><td>Any JSON summary (refreshes sibling auto-load panels)</td></tr>
            <tr><td><code>Lyn::Admin::CUSTOM</code></td><td><code>"custom"</code></td><td><span class="badge b-warn">No</span></td><td>Smart fallback (table if rows, detail if object, else JSON)</td><td>Any JSON value</td></tr>
          </tbody>
        </table></div>
      </div>

      <div class="doc-grid2">
        <div class="card" style="margin-bottom:0">
          <div class="card-head"><span>Lyn::Admin::STATS Return Shape</span><span class="badge b-get">stats</span></div>
          <div class="pad">
            <p class="muted" style="margin-top:0">Top-level scalar properties render as KPI <code>.stat</code> cards (booleans color green <strong>Yes</strong> / red <strong>No</strong>). Any top-level Array of Hashes automatically renders below as a labeled breakdown table:</p>
            ${docCodeBlock(`{
  "ok" => true,
  "totalUsers" => 48,
  "completionPct" => 84,
  # Optional nested array -> automatic sub-table!
  "columns" => [
    { "name" => "In Progress", "count" => 4, "status" => "warning" },
    { "name" => "Done",        "count" => 19, "status" => "done" }
  ]
}`)}
          </div>
        </div>
        <div class="card" style="margin-bottom:0">
          <div class="card-head"><span>Lyn::Admin::TABLE &amp; LOG Return Shape</span><span class="badge b-post">table / log</span></div>
          <div class="pad">
            <p class="muted" style="margin-top:0">Return either a plain Array of row Hashes OR a Hash wrapping rows under any of these auto-detected keys: <code>items</code>, <code>data</code>, <code>rows</code>, <code>records</code>, <code>entries</code>, <code>logs</code>, <code>events</code>, <code>users</code>, <code>tasks</code>, <code>results</code>:</p>
            ${docCodeBlock(`{
  "total" => 2,
  "items" => [
    { "id" => 1, "name" => "Maya Lin", "role" => "admin", "status" => "active" },
    { "id" => 2, "name" => "Lucas Roy", "role" => "member", "status" => "pending" }
  ]
}`)}
          </div>
        </div>
        <div class="card" style="margin-bottom:0">
          <div class="card-head"><span>Lyn::Admin::CHART Return Shape</span><span class="badge b-get">chart</span></div>
          <div class="pad">
            <p class="muted" style="margin-top:0">Auto-detects label key (<code>label</code>, <code>name</code>, <code>title</code>, <code>category</code>, <code>status</code>, <code>column</code>, <code>role</code>, <code>key</code>), value key (<code>value</code>, <code>count</code>, <code>total</code>, <code>amount</code>, <code>points</code>, <code>score</code>, <code>pct</code>), and optional CSS <code>color</code>:</p>
            ${docCodeBlock(`[
  { "label" => "To Do",       "value" => 12, "color" => "#0ea5e9" },
  { "label" => "In Progress", "value" => 8,  "color" => "#f59e0b" },
  { "label" => "Done",        "value" => 28, "color" => "#10b981" }
]`)}
          </div>
        </div>
        <div class="card" style="margin-bottom:0">
          <div class="card-head"><span>Lyn::Admin::DETAIL &amp; ACTION</span><span class="badge b-warn">detail / action</span></div>
          <div class="pad">
            <p class="muted" style="margin-top:0"><code>DETAIL</code> renders a two-column key/value table with nested hashes formatted as scrollable JSON. <code>ACTION</code> supports <code>danger: true</code> and an inline amber <code>confirm:</code> prompt before firing:</p>
            ${docCodeBlock(`admin group: "Operations",
      type: Lyn::Admin::ACTION,
      title: "Prune Live Events",
      confirm: "Delete expired live() cursor records now?",
      danger: true,
      submit_label: "Prune Events"
def admin_prune_live_events(older_than_seconds = 3600)
  { "ok" => true, "pruned" => 42 }
end`)}
          </div>
        </div>
      </div>

      <div class="card" style="margin-top:14px">
        <div class="card-head"><span>Live Semantic Badge Auto-Coloring</span><span>In Tables, Logs, Stats &amp; Detail cells</span></div>
        <div class="pad">
          <p class="muted" style="margin-top:0">Cell values matching common status or severity keywords are automatically highlighted with semantic badges (booleans render green <code>true</code> / red <code>false</code>):</p>
          <div class="doc-sub" style="font-size:12px">Positive / Healthy (green)</div>
          <div class="badge-list">${['active','completed','ok','done','open','enabled','pass','admin','approved','true'].map(w => `<span class="badge b-get">${w}</span>`).join('')}</div>
          <div class="doc-sub" style="font-size:12px">In-Flight / Caution (amber)</div>
          <div class="badge-list">${['pending','warning','warn','medium','lead','delayed','in progress','draft'].map(w => `<span class="badge b-warn">${w}</span>`).join('')}</div>
          <div class="doc-sub" style="font-size:12px">Error / Destructive / High Priority (red)</div>
          <div class="badge-list">${['failed','error','deleted','blocked','suspended','rejected','critical','high','false'].map(w => `<span class="badge b-err">${w}</span>`).join('')}</div>
        </div>
      </div>`;
  } else if (valid === 'fields') {
    content = `
      <div class="card">
        <div class="card-head"><span>How Ruby Parameters Bind Across Transports</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Parameter Role</th><th>Transport Source</th><th>Example</th></tr></thead>
          <tbody>
            <tr><td>Route placeholder <code>:user_id</code> or <code>{user_id}</code></td><td>URL Path substitution</td><td><code>route "/api/admin/users/:user_id/role", method: "PATCH"</code> -> URL-encoded into path</td></tr>
            <tr><td><code>GET</code> / <code>DELETE</code> endpoint params</td><td>URL Query string</td><td><code>?role=admin&amp;search=maya</code> (empty optional fields omitted)</td></tr>
            <tr><td><code>POST</code> / <code>PUT</code> / <code>PATCH</code> params</td><td>JSON request body</td><td><code>{"name":"Ada","email":"ada@example.com"}</code></td></tr>
            <tr><td><code>file</code> / <code>upload</code> + sibling args</td><td><code>multipart/form-data</code></td><td>Received as <code>Lyn::Http::UploadedFile</code>; sibling <code>bool</code>/<code>int</code>/<code>float</code> defaults auto-coerced</td></tr>
            <tr><td>Public RPC &amp; Admin-Only RPC params</td><td>Named <code>args</code> object</td><td>Sent as JSON <code>{fn/id, args: {...}}</code> to <code>/_lyn/rpc</code> or <code>${esc(schema.prefix)}/api/invoke</code></td></tr>
            <tr><td><code>request</code> / <code>req</code></td><td><em>Server-injected (hidden)</em></td><td>Automatically supplied by Lyn — never rendered as a form input</td></tr>
          </tbody>
        </table></div>
      </div>

      <div class="card">
        <div class="card-head"><span>Automatic Default-Type &amp; Parameter-Name Input Inference</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Ruby Default or Parameter Name Pattern</th><th>Inferred Control</th><th>Notes</th></tr></thead>
          <tbody>
            <tr><td><code>flag = false</code> / <code>true</code></td><td><code>checkbox</code></td><td>Always submitted as boolean (coerced on multipart forms too)</td></tr>
            <tr><td><code>n = 10</code> / <code>x = 1.5</code></td><td><code>number</code></td><td>Auto-sets <code>step="1"</code> for integers, <code>step="any"</code> for floats</td></tr>
            <tr><td><code>payload = []</code> / <code>{}</code></td><td><code>json</code> (<code>&lt;textarea&gt;</code>)</td><td>Validated and parsed with <code>JSON.parse()</code> before sending</td></tr>
            <tr><td><code>file</code> / <code>upload</code> / <code>csv_file</code></td><td><code>file</code> / CSV Dropzone</td><td>Uses interactive CSV Dropzone on <code>Lyn::Admin::IMPORT</code>, standard file input elsewhere</td></tr>
            <tr><td>Name contains <code>password</code>, <code>passwd</code>, <code>secret</code>, <code>token</code></td><td><code>password</code></td><td>Masked input</td></tr>
            <tr><td>Name contains <code>email</code></td><td><code>email</code></td><td>Email input</td></tr>
            <tr><td>Name matches <code>date</code>, <code>*_date</code>, <code>due_date</code>, <code>start_date</code>, <code>end_date</code></td><td><code>date</code></td><td>Native date picker</td></tr>
            <tr><td>Name matches <code>url</code>, <code>*_url</code>, <code>website</code>, <code>endpoint</code>, <code>webhook</code></td><td><code>url</code></td><td>URL input</td></tr>
            <tr><td>Name contains <code>body</code>, <code>content</code>, <code>description</code>, <code>notes</code>, <code>bio</code>, <code>message</code>, <code>reason</code>, <code>sql</code>, <code>json</code>, <code>payload</code>, <code>markdown</code>, <code>html</code></td><td><code>textarea</code></td><td>Full-width multi-line text area</td></tr>
            <tr><td>Anything else</td><td><code>text</code></td><td>Standard single-line text input</td></tr>
          </tbody>
        </table></div>
      </div>

      <div class="card">
        <div class="card-head"><span>Field Override Schema (fields: { ... }) &amp; HTTP 422 Validation</span></div>
        <div class="pad">
          <div class="tbl-wrap" style="border:1px solid var(--border);border-radius:3px;margin-bottom:14px"><table>
            <thead><tr><th>Key</th><th>Type</th><th>Effect</th></tr></thead>
            <tbody>
              <tr><td><code>type</code></td><td><code>String</code></td><td>Force input type: <code>text</code>, <code>email</code>, <code>password</code>, <code>number</code>, <code>date</code>, <code>url</code>, <code>textarea</code>, <code>select</code>, <code>checkbox</code>, <code>json</code>, <code>file</code>.</td></tr>
              <tr><td><code>label</code></td><td><code>String</code></td><td>Custom field label (defaults to humanized parameter name).</td></tr>
              <tr><td><code>options</code></td><td><code>Array / Hash</code></td><td>Turns the field into a <code>&lt;select&gt;</code> automatically. Accepts <code>%w[admin member]</code>, <code>{ "high" => "High" }</code>, or <code>[{ value: "1", label: "One" }]</code>.</td></tr>
              <tr><td><code>placeholder</code> / <code>help</code></td><td><code>String</code></td><td>Input placeholder text and muted caption rendered below the control.</td></tr>
              <tr><td><code>default</code> / <code>required</code></td><td><code>Object</code> / <code>Boolean</code></td><td>Override the Ruby default value or required asterisk flag.</td></tr>
              <tr><td><code>min</code> / <code>max</code> / <code>step</code> / <code>rows</code></td><td><code>Integer/Float/String</code></td><td>HTML numeric bounds/step or <code>&lt;textarea rows&gt;</code> height.</td></tr>
            </tbody>
          </table></div>
          <div class="doc-sub">${svgIcon('check', 14)}<span>Inline HTTP 422 Field Validation</span></div>
          <p class="muted" style="margin:0 0 8px">Admin forms render with <code>novalidate</code> so server-side <code>validate(...)</code> errors (HTTP <code>422</code> with <code>{errors: {field: [...]}}</code>) highlight the exact invalid fields inline without wiping user input:</p>
          ${docCodeBlock(`admin group: "Users",
      type: Lyn::Admin::FORM,
      title: "Update Member Role",
      fields: {
        user_id: { label: "User ID", type: "number", min: 1, help: "Pick an ID from the table above" },
        role:    { options: { admin: "Administrator", lead: "Team Lead", member: "Member" } }
      }
auth "admin"
route "/api/admin/users/:user_id/role", method: "PATCH"
def update_user_role(user_id, role)
  clean = validate(
    { user_id: user_id.to_i, role: role.to_s },
    user_id: "required|int|min:1",
    role: "required|in:admin,lead,member"
  )
  # Update user and return JSON; sibling tables auto-refresh!
  clean.merge("ok" => true)
end`)}
        </div>
      </div>`;
  } else if (valid === 'csv') {
    content = `
      <div class="card">
        <div class="card-head"><span>Built-in CSV Import &amp; Export Workflow</span><span class="badge b-warn">Lyn::Admin::IMPORT</span></div>
        <div class="pad">
          <p class="muted" style="margin-top:0">Declare an endpoint with <code>type: Lyn::Admin::IMPORT</code> and a <code>file</code> parameter to unlock the complete CSV import studio inside any group tab:</p>
          <div class="doc-flow">
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('download', 13)}<span>Download Template</span></div>
              <div class="doc-step-body">Declaring <code>columns: %w[title priority column]</code> automatically enables a <strong>Download Template CSV</strong> button with pre-filled headers.</div>
            </div>
            <div class="doc-arrow">${svgIcon('arrow-right', 15)}</div>
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('upload', 13)}<span>Upload or Paste CSV</span></div>
              <div class="doc-step-body">Users can drag-and-drop a <code>.csv</code> file, browse disk, or switch to <strong>Paste CSV</strong> (converted to a <code>multipart/form-data</code> upload automatically).</div>
            </div>
            <div class="doc-arrow">${svgIcon('arrow-right', 15)}</div>
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('spreadsheet', 13)}<span>Live Preview</span></div>
              <div class="doc-step-body">An RFC-4180 client-side parser previews rows + row/column counts before anything touches the database.</div>
            </div>
            <div class="doc-arrow">${svgIcon('arrow-right', 15)}</div>
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('check', 13)}<span>Dry Run &amp; Sync</span></div>
              <div class="doc-step-body">Supports <code>dry_run = false</code> validation passes, renders summary KPI cards + error tables, and auto-refreshes sibling tables.</div>
            </div>
          </div>
          <div class="doc-callout ok">
            <strong>Automatic Table Pairing:</strong> Whenever a <code>Lyn::Admin::TABLE</code> and a <code>Lyn::Admin::IMPORT</code> share the same <code>group</code>, the table toolbar automatically shows an <strong>Import CSV</strong> jump button right beside <strong>Export CSV</strong>.
          </div>
        </div>
      </div>

      <div class="card">
        <div class="card-head"><span>Production-Ready CSV Import Endpoint Recipe</span><span>POST /api/admin/tasks/import</span></div>
        <div class="pad">
          ${docCodeBlock(`require "csv"

admin group: "Tasks",
      type: Lyn::Admin::IMPORT,
      title: "Import Tasks CSV",
      description: "Bulk import tasks from a .csv file or pasted rows (supports Dry Run)",
      icon: "upload",
      order: 4,
      columns: %w[title priority column],
      submit_label: "Import CSV",
      fields: {
        dry_run: { type: "checkbox", label: "Dry run (validate without saving)", default: false }
      }
route "/api/admin/tasks/import", method: "POST"
def import_admin_tasks(file, dry_run = false)
  raise Lyn::ValidationError.new({ "file" => ["Please upload a CSV file"] }) unless file.is_a?(Lyn::Http::UploadedFile)
  file.validate!(max_bytes: 2 * 1024 * 1024, extensions: %w[csv txt])

  raw = file.bytes.dup.force_encoding("UTF-8").sub(/\\A\\xEF\\xBB\\xBF/, "")
  rows = CSV.parse(raw, headers: true)
  imported = 0
  skipped = 0
  created = []
  errors = []

  rows.each_with_index do |r, idx|
    title = r["title"].to_s.strip
    prio = (r["priority"] || "medium").to_s.strip.downcase
    if title.length < 2 || !%w[low medium high].include?(prio)
      skipped += 1
      errors << { "row" => idx + 2, "title" => title, "reason" => "Invalid title or priority" }
      next
    end
    TaskBoardStore.create(title, prio) unless dry_run
    imported += 1
    created << { "row" => idx + 2, "title" => title, "priority" => prio }
  end

  {
    "dryRun" => dry_run,
    "totalRows" => imported + skipped,
    "imported" => imported,
    "skipped" => skipped,
    "created" => created,
    "errors" => errors
  }
end`)}
        </div>
      </div>`;
  } else if (valid === 'rbac') {
    content = `
      <div class="card">
        <div class="card-head"><span>Granular Access Control — Permission Objects, Roles &amp; User Groups</span><button class="btn sec sm" onclick="switchTab('rbac', 'roles')">${svgIcon('shield', 12)}<span>Open Access Control Tab</span></button></div>
        <div class="pad">
          <p class="muted" style="margin-top:0">Lyn supports fine-grained, zero-boilerplate RBAC where developers declare named <strong>Permission Objects</strong> directly in <code>.lynr</code> components and JSX, while administrators create <strong>Roles</strong>, check granular permissions on each role, and assign Roles to <strong>User Groups</strong> in the <strong>Access Control</strong> tab.</p>
          <div class="doc-flow">
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('key', 13)}<span>1. Permission Objects</span></div>
              <div class="doc-step-body">Auto-discovered from <code>&lt;div permission="key"&gt;</code>, <code>permission "key"</code>, <code>is_allowed("key")</code> / <code>isAllowed("key")</code>, or <code>Lyn::Permissions.define</code>.</div>
            </div>
            <div class="doc-arrow">${svgIcon('arrow-right', 15)}</div>
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('shield', 13)}<span>2. Admin Roles</span></div>
              <div class="doc-step-body">Admins create Roles (e.g. <em>Board Lead</em>, <em>Billing Ops</em>) and check individual Permission Objects or wildcards (<code>tasks.*</code>, <code>*</code>).</div>
            </div>
            <div class="doc-arrow">${svgIcon('arrow-right', 15)}</div>
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('users', 13)}<span>3. User Groups</span></div>
              <div class="doc-step-body">Admins create User Groups (e.g. <em>Engineering</em>), assign one or more Roles to the group, and add Users to the group.</div>
            </div>
            <div class="doc-arrow">${svgIcon('arrow-right', 15)}</div>
            <div class="doc-step">
              <div class="doc-step-title">${svgIcon('check', 13)}<span>4. SSR + Browser Eval</span></div>
              <div class="doc-step-body">Enforced server-side during SSR/endpoints AND hydrated via <code>&lt;meta name="lyn-permissions"&gt;</code> for reactive browser updates.</div>
            </div>
          </div>
        </div>
      </div>

      <div class="card">
        <div class="card-head"><span>4 Ways Developers Define &amp; Enforce Permission Objects</span><span>Auto-discovered into Access Control</span></div>
        <div class="pad">
          <div class="doc-sub">${svgIcon('terminal', 14)}<span>1. JSX Element Tag &amp; Component Tag: &lt;div permission="key"&gt;</span></div>
          <p class="muted" style="margin:0 0 8px">Attach <code>permission="permission_key"</code> to any HTML element or component tag. Unauthorized elements are omitted cleanly from both SSR HTML and reactive browser renders (no <code>permission</code> attribute leaks to the DOM):</p>
          ${docCodeBlock(`# Guard any HTML tag or nested block
<div permission="tasks.delete" class="danger-zone">
  <button onClick={-> { delete_task(task["id"]) }}>Delete Task</button>
</div>

# Guard a component tag directly (stripped automatically; no unknown-prop error!)
<SprintAnalyticsCard permission="analytics.view" project_id={project_id} />

# Supports OR permissions ("a|b") and dynamic expressions
<div permission="tasks.edit|tasks.manage">...</div>`)}

          <div class="doc-sub">${svgIcon('layers', 14)}<span>2. Component / Endpoint Macro: permission "key"</span></div>
          <p class="muted" style="margin:0 0 8px">Attach <code>permission(...)</code> above a component (skips render or returns <code>fallback:</code> when denied), <code>route</code> endpoint, or RPC server function (returns HTTP 401/403):</p>
          ${docCodeBlock(`permission "analytics.view",
           label: "View Sprint Analytics",
           group: "Analytics",
           description: "Access burndown & velocity charts",
           fallback: "<p class='muted'>Analytics locked</p>"
def SprintAnalyticsCard(project_id:)
  <section class="card">...</section>
end`)}

          <div class="doc-sub">${svgIcon('form', 14)}<span>3. Top Component Body &amp; 4. JSX Flow: is_allowed() / isAllowed()</span></div>
          <p class="muted" style="margin:0 0 8px">Call <code>is_allowed("key")</code> or <code>isAllowed("key")</code> anywhere in the top Ruby body of a component, inside JSX <code>{...}</code> expressions (both SSR and reactive JS!), or inside server functions:</p>
          ${docCodeBlock(`def TaskHeader(task:)
  # 3. Top component body
  can_manage = isAllowed("board.manage")
  can_export = is_allowed("tasks.export")

  return (
    <header>
      <h2>{task["title"]}</h2>
      {/* 4. Inline JSX flow (works in SSR and reactive client re-renders) */}
      {isAllowed("tasks.create") && <button onClick={open_create}>New Task</button>}
      {is_allowed("tasks.export") ? <a href="/api/export">Export CSV</a> : <span class="muted">Read-only</span>}
      {can_manage ? <button onClick={open_columns}>Configure Columns</button> : nil}
    </header>
  )
end`)}

          <div class="doc-callout ok">
            <strong>Wildcards &amp; Programmatic API:</strong> Granting <code>*</code> allows every permission; granting <code>tasks.*</code> allows every key under <code>tasks.</code>. Register permissions or seed roles programmatically in <code>bootstrap.rb</code> via <code>Lyn::Permissions.define</code>, <code>Lyn::Permissions.create_role</code>, and <code>Lyn::Permissions.create_user_group</code>.
          </div>
        </div>
      </div>`;
  } else {
    content = `
      <div class="card">
        <div class="card-head"><span>Built-in Admin Routes &amp; Security Endpoints</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Endpoint</th><th>Purpose</th><th>Protection</th></tr></thead>
          <tbody>
            <tr><td><code>GET ${esc(schema.prefix)}</code></td><td>Admin Console SPA (or Login page when unauthenticated)</td><td>Host allow-list + Auth/Guard + <code>no-store</code> + <code>X-Frame-Options: DENY</code></td></tr>
            <tr><td><code>GET ${esc(schema.prefix)}/login</code></td><td>Standalone Studio-styled Sign-In screen (+ Localhost Admin Picker in dev)</td><td>Host allow-list + Loopback check</td></tr>
            <tr><td><code>POST ${esc(schema.prefix)}/api/login</code></td><td>Email/username + password authentication</td><td><code>X-Lyn-Admin: 1</code> + Same-Origin + Rate Limit (<code>10 / 60s</code> per IP) + Signed HttpOnly cookie</td></tr>
            <tr><td><code>POST ${esc(schema.prefix)}/api/dev-login</code></td><td>One-click localhost sign-in for <code>admin</code>-role accounts</td><td><strong>Strictly disabled in production</strong> and once a password, ability, guard or authenticator is configured; only a visitor at this machine, at <code>localhost</code></td></tr>
            <tr><td><code>POST ${esc(schema.prefix)}/api/logout</code></td><td>Clears signed Admin cookie &amp; <code>Lyn::Auth</code> session</td><td><code>X-Lyn-Admin: 1</code> + Same-Origin</td></tr>
            <tr><td><code>GET ${esc(schema.prefix)}/api/schema</code></td><td>Returns groups, items, params, RBAC counts, and session metadata</td><td><code>X-Lyn-Admin: 1</code> + Same-Origin + Auth/Guard + Per-item ability filter</td></tr>
            <tr><td><code>POST ${esc(schema.prefix)}/api/invoke</code></td><td>Invokes admin-only <code>.lynr</code> functions &amp; <code>Lyn::Admin.register</code> callables</td><td><code>X-Lyn-Admin: 1</code> + Same-Origin + Auth/Guard + Per-item ability + target <code>auth</code>/<code>permission</code>/<code>rate_limit</code></td></tr>
            <tr><td><code>GET/POST/DELETE ${esc(schema.prefix)}/api/rbac*</code></td><td>Granular RBAC CRUD (roles, user groups, custom permissions, user access inspector)</td><td><code>X-Lyn-Admin: 1</code> + Same-Origin + Auth/Guard</td></tr>
          </tbody>
        </table></div>
      </div>

      <div class="card">
        <div class="card-head"><span>Credential Priority, Localhost Picker &amp; Production Recipes</span><span>Fail-closed in production</span></div>
        <div class="pad">
          <div class="doc-sub">${svgIcon('key', 14)}<span>Login Verification Order</span></div>
          <ol style="margin:4px 0 14px;padding-left:20px;line-height:1.8">
            <li><strong>Custom <code>authenticate:</code> callback</strong> passed to <code>app.admin(authenticate: -&gt;(email, pw, req) { ... })</code></li>
            <li><strong>Environment credentials</strong>: <code>LYN_ADMIN_PASSWORD_HASH</code> (PBKDF2 via <code>Lyn::Auth.hash_password</code>) or <code>LYN_ADMIN_PASSWORD</code> + optional <code>LYN_ADMIN_EMAIL</code> / <code>LYN_ADMIN_USER</code> (defaults to <code>admin</code>)</li>
            <li><strong>Database <code>users</code> table via <code>Lyn::Auth</code></strong>: queries <code>Lyn::Auth.table_name</code> and verifies against <code>Lyn::Auth.password_column</code> with constant-time dummy-hash protection</li>
          </ol>

          <div class="doc-callout warn">
            <strong>Localhost Dev Quick Admin Sign-In:</strong> At <code>localhost</code>, <code>127.0.0.1</code> or <code>[::1]</code> on the machine the app runs on, when not in production and while no password, ability, guard or authenticator is configured, the login screen lists admin-role accounts (<code>admin</code>, <code>super</code>, <code>superadmin</code>, <code>super_admin</code>, <code>owner</code>) for one-click sign-in. Non-admin roles are excluded and rejected with 403. To show the console to someone through an HTTP tunnel, set <code>LYN_ADMIN_PASSWORD</code> and put the tunnel's name in <code>LYN_ADMIN_HOSTS</code>. Never use a raw TCP forward (<code>ssh -R</code>, <code>ngrok tcp</code>): its visitors can't be told from you.
          </div>

          <div class="doc-sub">${svgIcon('shield', 14)}<span>Production Configuration (4 Supported Patterns)</span></div>
          <p class="muted" style="margin:0 0 8px">When <code>RACK_ENV</code>/<code>RAILS_ENV</code>/<code>APP_ENV</code> is <code>production</code>, calling <code>app.admin()</code> without <code>ability:</code>, <code>guard:</code>, <code>authenticate:</code>, or <code>LYN_ADMIN_PASSWORD*</code> raises <code>Lyn::Error</code> (fail-closed):</p>
          ${docCodeBlock(`# Option 1: Gate with Lyn::Auth ability + built-in login screen (recommended)
app.admin(
  ability: "admin",
  title: "Acme Admin",
  allowed_hosts: ["admin.acme.com"] # or set LYN_ADMIN_HOSTS=admin.acme.com
)

# Option 2: Redirect guests to your app's own /login route instead of built-in login
app.admin(ability: "admin", built_in_login: false)

# Option 3: Custom credential verifier + custom URL prefix
app.admin(
  authenticate: ->(email, pw, _req) { AdminAccount.authenticate(email, pw) },
  prefix: "/internal/admin"
)

# Option 4: Environment-only admin login (no DB users table needed)
# In .env:
#   LYN_ADMIN_EMAIL=ops@acme.com
#   LYN_ADMIN_PASSWORD_HASH='pbkdf2$100000$...' # ruby -rlyn_ruby -e 'puts Lyn::Auth.hash_password("secret")'
app.admin(title: "Ops Console")`)}
        </div>
      </div>

      <div class="card">
        <div class="card-head"><span>Troubleshooting &amp; Common Gotchas</span><span>Quick Diagnostics</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Symptom</th><th>Cause</th><th>Fix</th></tr></thead>
          <tbody>
            <tr><td><strong>Endpoint did not appear in Admin</strong></td><td>Path isn't under <code>/api/admin*</code>, name doesn't start with <code>admin_</code>, or it has no <code>admin(...)</code> macro.</td><td>Add <code>admin group: "...", type: Lyn::Admin::TABLE</code> above <code>def</code>, or check <code>auto_discover</code> / <code>hidden: true</code>.</td></tr>
            <tr><td><strong>Table or Stats card did not auto-load</strong></td><td>One or more Ruby parameters are required with no default value, so Lyn waits for user input first.</td><td>Provide a default (e.g. <code>def list_tasks(status = "")</code>) or set <code>auto_load: true</code> on <code>admin(...)</code>.</td></tr>
            <tr><td><strong>Item visible in dev but missing in production</strong></td><td>Current signed-in user does not satisfy the item's <code>ability</code>, <code>auth</code>, or <code>permission</code> gate.</td><td>Ensure the user passes <code>Lyn::Auth.can?(ability)</code>; per-item gates hide restricted items from <code>/api/schema</code> and block <code>/api/invoke</code> with 403.</td></tr>
            <tr><td><strong>CSV Import button missing on Table toolbar</strong></td><td>No <code>Lyn::Admin::IMPORT</code> item exists in the same <code>group</code> as the <code>Lyn::Admin::TABLE</code>.</td><td>Add a <code>POST</code> endpoint with <code>type: Lyn::Admin::IMPORT</code> in the exact same <code>group:</code> name.</td></tr>
            <tr><td><strong><code>app.admin()</code> raises <code>Lyn::Error</code> in prod</strong></td><td>Fail-closed guard prevents unauthenticated admin consoles in production.</td><td>Pass <code>ability:</code>, <code>authenticate:</code>, or <code>guard:</code>, or set <code>LYN_ADMIN_PASSWORD_HASH</code> in <code>.env</code>.</td></tr>
            <tr><td><strong>403 Untrusted Host on staging/custom domain</strong></td><td>Host header isn't in <code>allowed_hosts</code> or <code>LYN_ADMIN_HOSTS</code>. In development this is checked with <code>LYN_ADMIN_PASSWORD</code> set too.</td><td>Pass <code>allowed_hosts: ["staging.example.com"]</code> or set <code>LYN_ADMIN_HOSTS</code> in <code>.env</code>.</td></tr>
          </tbody>
        </table></div>
      </div>`;
  }

  const pager = `<div class="doc-pager">
    <div>${prevSec ? `<button class="btn sec" onclick="switchTab('docs', ${jsArg(prevSec.id)})">${svgIcon('arrow-left', 13)}<span>Previous: ${esc(prevSec.label)}</span></button>` : ''}</div>
    <div>${nextSec ? `<button class="btn" onclick="switchTab('docs', ${jsArg(nextSec.id)})"><span>Next: ${esc(nextSec.label)}</span>${svgIcon('arrow-right', 13)}</button>` : ''}</div>
  </div>`;

  const matchBar = q
    ? `<div class="doc-callout" style="margin-top:0;display:flex;align-items:center;gap:8px;flex-wrap:wrap"><strong>Matching guides (${visibleSections.length}):</strong>${visibleSections.length ? visibleSections.map(s => `<button class="btn ${valid === s.id ? '' : 'sec'} sm" onclick="switchTab('docs', ${jsArg(s.id)})">${svgIcon(s.icon, 12)}<span>${esc(s.label)}</span></button>`).join('') : '<span class="muted">No sections matched "' + esc(docsQuery) + '".</span>'}</div>`
    : '';

  document.getElementById('admin-main').innerHTML = `
    <h1>
      <span class="h1-title">${svgIcon('book', 18)}<span>Lyn Admin Documentation</span> <span class="badge b-attr">${esc(schema.prefix)} / ${DOC_SECTIONS.length} guides</span></span>
      <div class="row">
        <label for="docs-search" class="muted" style="font-size:12px">Find topic</label>
        <input id="docs-search" name="docs-search" value="${esc(docsQuery)}" placeholder="Search docs (csv, rbac, icons...)" style="width:220px" oninput="docsQuery=this.value;renderDocs(${jsArg(valid)})">
        <button class="btn sec" onclick="switchTab('overview', null)">${svgIcon('arrow-left', 13)}<span>Overview</span></button>
      </div>
    </h1>
    ${matchBar}
    ${content}
    ${pager}`;

  const dsEl = document.getElementById('docs-search');
  if (dsEl && docsQuery) {
    dsEl.focus();
    dsEl.setSelectionRange(docsQuery.length, docsQuery.length);
  }
}
window.renderDocs = renderDocs;

function toggleGroupDocs(slug) {
  groupDocsOpen[slug] = !groupDocsOpen[slug];
  renderGroup(slug);
}
window.toggleGroupDocs = toggleGroupDocs;

function renderGroupDocsCard(group, items) {
  const uniqueTypes = [...new Set(items.map(it => it.type))];
  const typeDocTarget = t => (t === 'import' ? 'csv' : (t === 'form' ? 'fields' : 'types'));
  const rows = items.map(it => `<tr>
    <td><strong><a href="javascript:void(0)" onclick="openItem(${jsArg(it.id)})">${esc(it.title)}</a></strong></td>
    <td>${discoveryBadge(it.discovery)}</td>
    <td><span class="badge ${typeBadgeClass(it.type)}">${esc(it.type)}</span></td>
    <td>${it.autoLoad ? '<span class="badge b-get">Auto</span>' : '<span class="badge b-attr">On submit</span>'}</td>
    <td>${transportBadge(it)}</td>
    <td><code>${esc(it.source || '--')}</code></td>
  </tr>`).join('');

  const groupIconVal = group.icon || 'folder';
  const groupSnippet = `# bootstrap.rb — Tab configuration for "${group.name}"\nLyn::Admin.group(${JSON.stringify(group.name)}, icon: ${JSON.stringify(groupIconVal)}, order: ${Number(group.order ?? 100)}, description: ${JSON.stringify(group.description || '')})\n\n# Add another endpoint or admin-only RPC to this tab:\nadmin group: ${JSON.stringify(group.name)}, type: Lyn::Admin::TABLE, title: "New Panel", order: ${(items.length + 1) * 10}\nroute "/api/admin/${group.slug}/example"\ndef example_${group.slug.replace(/[^a-z0-9]+/g, '_')}\n  { "items" => [] }\nend`;

  return `<div class="card" id="group-docs-${esc(group.slug)}" style="border-top:3px solid var(--accent)">
    <div class="card-head">
      <span class="card-title">${svgIcon('book', 14)}<span>Tab Docs — How "${esc(group.name)}" Appears in ${esc(schema.prefix)}</span></span>
      <div class="row" style="gap:6px">
        <button class="btn sec sm" onclick="switchTab('docs', 'discovery')">${svgIcon('layers', 12)}<span>Discovery Guide</span></button>
        <button class="btn sec sm" onclick="switchTab('docs', 'quickstart')">${svgIcon('book', 12)}<span>Full Admin Docs</span></button>
        <button class="btn sec sm" onclick="toggleGroupDocs(${jsArg(group.slug)})">Hide</button>
      </div>
    </div>
    <div class="pad">
      <p class="muted" style="margin-top:0">This tab collects all <strong>${items.length}</strong> discovered item${items.length === 1 ? '' : 's'} assigned to <code>group: ${esc(JSON.stringify(group.name))}</code> (tab order <code>${esc(group.order)}</code>, icon <code>${esc(groupIconVal)}</code>). Mutations (<code>form</code>, <code>action</code>, <code>import</code>) in this tab automatically refresh sibling auto-loaded panels on success.</p>
      <div class="row" style="gap:6px;margin-bottom:12px">
        <span class="muted" style="font-size:12px">Panel types in this tab:</span>
        ${uniqueTypes.map(t => `<button class="btn sec sm" onclick="switchTab('docs', ${jsArg(typeDocTarget(t))})">${svgIcon(t, 12)}<span>${esc(t.toUpperCase())} docs</span></button>`).join('')}
      </div>
      <div class="tbl-wrap" style="border:1px solid var(--border);border-radius:3px;margin-bottom:12px"><table>
        <thead><tr><th>Panel</th><th>Discovered Via</th><th>Type</th><th>Load</th><th>Transport</th><th>Source</th></tr></thead>
        <tbody>${rows}</tbody>
      </table></div>
      ${docCodeBlock(groupSnippet)}
    </div>
  </div>`;
}

function visibleGroupItems(slug) {
  const all = (schema.items || []).filter(x => x.groupSlug === slug);
  if (activeSub && activeSub.startsWith('item:')) {
    const id = activeSub.slice(5);
    const match = all.find(x => x.id === id);
    return match ? [match] : all;
  }
  return all;
}

function renderGroup(slug) {
  const group = (schema.groups || []).find(g => g.slug === slug);
  if (!group) {
    switchTab('overview', null);
    return;
  }
  const allItems = (schema.items || []).filter(x => x.groupSlug === slug);
  const focusedId = activeSub && activeSub.startsWith('item:') ? activeSub.slice(5) : null;
  const docsVisible = !!groupDocsOpen[slug];

  let side = `
    <div class="side-group">${esc(group.name)}</div>
    <button class="nav ${!focusedId ? 'active' : ''}" onclick="switchTab(${jsArg(slug)}, null)">
      <span class="nav-label">${groupIcon(group, 14)}<span>All in ${esc(group.name)}</span></span>
      <span class="nav-count">${allItems.length}</span>
    </button>
    <div class="side-group">Endpoints &amp; RPCs</div>
  `;
  for (const it of allItems) {
    side += `<button class="nav ${focusedId === it.id ? 'active' : ''}" onclick="switchTab(${jsArg(slug)}, ${jsArg('item:' + it.id)})" title="${esc(it.title)}">
      <span class="nav-label">${itemIcon(it, 13)}<span>${esc(it.title)}</span></span>
      <span class="nav-count">${esc(shortType(it.type))}</span>
    </button>`;
  }
  renderSidebar(side, null, slug);

  const shown = focusedId ? allItems.filter(x => x.id === focusedId) : allItems;
  const headerRight = `
    <button class="btn sec" id="btn-tab-docs" onclick="toggleGroupDocs(${jsArg(slug)})">${svgIcon('book', 13)}<span>${docsVisible ? 'Hide Tab Docs' : 'Tab Docs'}</span></button>
    ${focusedId
      ? `<button class="btn sec" onclick="switchTab(${jsArg(slug)}, null)">${svgIcon('arrow-left', 13)}<span>All in ${esc(group.name)}</span></button>`
      : `<button class="btn sec" onclick="refreshActive()">${svgIcon('refresh', 13)}<span>Refresh Group</span></button>`}`;

  document.getElementById('admin-main').innerHTML = `
    <h1>
      <span class="h1-title">${groupIcon(group, 18)}<span>${esc(group.name)}${focusedId && shown[0] ? ' / ' + esc(shown[0].title) : ''}</span></span>
      <div class="row">${headerRight}</div>
    </h1>
    ${!focusedId && group.description ? `<p class="muted" style="margin:-10px 0 16px">${esc(group.description)}</p>` : ''}
    ${docsVisible ? renderGroupDocsCard(group, shown) : ''}
    <div id="group-cards">${shown.map(it => `<div id="card-wrap-${cssId(it.id)}"></div>`).join('')}</div>`;

  for (const it of shown) {
    renderItemCard(it);
    const st = stOf(it.id);
    if (it.autoLoad && st.result === undefined && !st.loading && st.error === null) {
      executeItem(it.id, false);
    }
  }
}

// --- ACCESS CONTROL (RBAC: PERMISSION OBJECTS, ROLES, USER GROUPS, INSPECTOR) ---
function setRbacFlash(ok, text) {
  rbacFlash = { ok, text };
}

async function loadRbac(force = false) {
  if (rbacData && !force) return;
  rbacLoading = true;
  renderRbacView();
  const res = await adminApi('rbac');
  rbacLoading = false;
  if (!res.ok || !res.data || res.data.ok === false) {
    rbacData = { dbAvailable: false, storageMode: 'memory', permissions: [], roles: [], groups: [], users: [], error: (res.data && res.data.error) || ('HTTP ' + res.status) };
  } else {
    rbacData = res.data;
    if (schema) {
      schema.rbacSummary = {
        permissions: (rbacData.permissions || []).length,
        roles: (rbacData.roles || []).length,
        groups: (rbacData.groups || []).length,
      };
      renderTopTabs();
    }
    if (!rbacSelectedRoleId && (rbacData.roles || []).length) {
      rbacSelectedRoleId = rbacData.roles[0].id;
    } else if (rbacSelectedRoleId && !(rbacData.roles || []).some(r => r.id === rbacSelectedRoleId)) {
      rbacSelectedRoleId = (rbacData.roles || []).length ? rbacData.roles[0].id : null;
    }
    rbacDraftRoleId = null;
    if (!rbacInspectUserId && (rbacData.users || []).length) {
      rbacInspectUserId = String(rbacData.users[0].id);
    }
  }
  renderRbacView();
}

function renderRbac(sub = 'roles') {
  const validSub = ['roles', 'groups', 'permissions', 'inspect'].includes(sub) ? sub : 'roles';
  activeSub = validSub;
  if (!rbacData && !rbacLoading) {
    loadRbac(true);
    return;
  }
  renderRbacView();
}
window.renderRbac = renderRbac;

function rbacSourceLabel(src) {
  if (src.tag) return src.tag;
  if (src.kind === 'jsx_tag') return '<tag permission>';
  if (src.kind === 'jsx_component') return '<Component permission>';
  if (src.kind === 'jsx_flow') return 'JSX flow';
  if (src.kind === 'component_body') return 'component body';
  if (src.kind === 'component_attr') return 'permission()';
  return src.kind || 'defined';
}

function rbacPermMatches(grants, needed) {
  const n = String(needed || '').trim().toLowerCase();
  for (const raw of (grants || [])) {
    const g = String(raw || '').trim().toLowerCase();
    if (!g) continue;
    if (g === '*' || g === n) return true;
    if (g.endsWith('.*') && n.startsWith(g.slice(0, -1))) return true;
    if (g.endsWith(':*') && n.startsWith(g.slice(0, -1))) return true;
  }
  return false;
}

function renderRbacView() {
  const sub = ['roles', 'groups', 'permissions', 'inspect'].includes(activeSub) ? activeSub : 'roles';
  const data = rbacData || { dbAvailable: true, storageMode: 'db', permissions: [], roles: [], groups: [], users: [] };
  const perms = data.permissions || [];
  const roles = data.roles || [];
  const groups = data.groups || [];
  const users = data.users || [];

  const side = `
    <div class="side-group">Access Control</div>
    <button class="nav ${sub === 'roles' ? 'active' : ''}" onclick="switchTab('rbac', 'roles')">
      <span class="nav-label">${svgIcon('shield', 14)}<span>Roles &amp; Permissions</span></span>
      <span class="nav-count">${roles.length}</span>
    </button>
    <button class="nav ${sub === 'groups' ? 'active' : ''}" onclick="switchTab('rbac', 'groups')">
      <span class="nav-label">${svgIcon('users', 14)}<span>User Groups</span></span>
      <span class="nav-count">${groups.length}</span>
    </button>
    <button class="nav ${sub === 'permissions' ? 'active' : ''}" onclick="switchTab('rbac', 'permissions')">
      <span class="nav-label">${svgIcon('key', 14)}<span>Permission Objects</span></span>
      <span class="nav-count">${perms.length}</span>
    </button>
    <button class="nav ${sub === 'inspect' ? 'active' : ''}" onclick="switchTab('rbac', 'inspect')">
      <span class="nav-label">${svgIcon('detail', 14)}<span>Access Inspector</span></span>
    </button>
  `;
  renderSidebar(side, null, null);

  if (rbacLoading && !rbacData) {
    document.getElementById('admin-main').innerHTML = `
      <h1><span class="h1-title">${svgIcon('shield', 18)}<span>Access Control</span></span></h1>
      <div class="card"><div class="pad muted">Loading Permission Objects, Roles, and User Groups...</div></div>`;
    return;
  }

  const flashHtml = rbacFlash
    ? `<div class="status-banner ${rbacFlash.ok ? 'ok' : 'err'}"><span style="display:inline-flex;align-items:center;gap:6px">${svgIcon(rbacFlash.ok ? 'check' : 'alert', 14)}<span>${esc(rbacFlash.text)}</span></span><button class="btn sec sm" onclick="rbacFlash=null;renderRbacView()">Dismiss</button></div>`
    : '';
  const storageNote = data.storageMode === 'memory'
    ? `<div class="doc-callout"><strong>In-memory RBAC mode:</strong> Roles and User Groups are stored in thread-safe memory for this process. Connect SQLite/SQL via <code>Lyn::Db.connect</code> in <code>bootstrap.rb</code> for durable database persistence.</div>`
    : '';

  const statsHtml = `
    <div class="grid">
      <div class="stat"><div class="label">Permission Objects</div><div class="val">${perms.length}</div></div>
      <div class="stat"><div class="label">Roles</div><div class="val">${roles.length}</div></div>
      <div class="stat"><div class="label">User Groups</div><div class="val">${groups.length}</div></div>
      <div class="stat"><div class="label">Users</div><div class="val">${users.length}</div></div>
    </div>`;

  let body = '';
  if (sub === 'roles') {
    const activeRole = roles.find(r => r.id === rbacSelectedRoleId) || roles[0] || null;
    if (activeRole && !rbacLoading) rbacSelectedRoleId = activeRole.id;

    const pq = rbacPermQuery.trim().toLowerCase();
    const filteredPerms = pq
      ? perms.filter(p => [p.key, p.label, p.category, p.description].join(' ').toLowerCase().includes(pq))
      : perms;
    const byCat = {};
    for (const p of filteredPerms) {
      const cat = p.category || 'General';
      if (!byCat[cat]) byCat[cat] = [];
      byCat[cat].push(p);
    }
    const catNames = Object.keys(byCat).sort();

    let editorHtml = '';
    if (activeRole) {
      if (rbacDraftRoleId !== activeRole.id) {
        rbacDraftRoleId = activeRole.id;
        rbacDraftPerms = new Set(activeRole.permissions || []);
      }
      const grantedSet = rbacDraftPerms;
      const hasWildcard = grantedSet.has('*');
      const isConfirming = rbacConfirmDelete === 'role:' + activeRole.id;

      const matrixHtml = catNames.length
        ? catNames.map(cat => {
            const cPerms = byCat[cat];
            return `<div class="perm-cat">
              <div class="perm-cat-head">
                <span>${esc(cat)} <span class="muted">(${cPerms.length})</span></span>
                <div class="row" style="gap:6px">
                  <button type="button" class="btn sec sm" onclick="rbacToggleCategory(${jsArg(cat)}, true)">Select All</button>
                  <button type="button" class="btn sec sm" onclick="rbacToggleCategory(${jsArg(cat)}, false)">Clear</button>
                </div>
              </div>
              <div class="perm-grid">${cPerms.map(p => {
                const checked = grantedSet.has(p.key);
                const srcTags = (p.sources || []).slice(0, 2).map(s => `<span class="badge b-attr">${esc(rbacSourceLabel(s))}</span>`).join('');
                return `<label class="perm-check ${checked ? 'checked' : ''}" data-perm-cat="${esc(cat)}">
                  <input type="checkbox" name="role_perm" value="${esc(p.key)}" ${checked ? 'checked' : ''} onchange="rbacTogglePerm(${jsArg(p.key)}, this.checked, this)">
                  <span class="perm-meta">
                    <span class="perm-key">${esc(p.key)}</span>
                    <span class="perm-lbl">${esc(p.label)}</span>
                    ${srcTags ? `<span class="perm-srcs">${srcTags}</span>` : ''}
                  </span>
                </label>`;
              }).join('')}</div>
            </div>`;
          }).join('')
        : `<div class="muted" style="padding:12px 0">No permission objects match. Add <code>&lt;div permission="key"&gt;</code> or <code>is_allowed("key")</code> in a <code>.lynr</code> component, or define a custom permission object in the Permission Objects tab.</div>`;

      editorHtml = `<div class="card">
        <div class="card-head">
          <span class="card-title">${svgIcon('shield', 14)}<span>Edit Role: ${esc(activeRole.name)}</span> <span class="badge b-attr">${esc(activeRole.slug)}</span></span>
          <span class="muted">${activeRole.permissionCount} permission${activeRole.permissionCount === 1 ? '' : 's'} / ${activeRole.groupCount} user group${activeRole.groupCount === 1 ? '' : 's'}</span>
        </div>
        <div class="pad">
          <form id="rbac-edit-role-form" onsubmit="event.preventDefault();rbacSaveRole(${activeRole.id})">
            <div class="form-grid">
              <div class="field">
                <label for="edit-role-name">Role Name <span class="req">*</span></label>
                <input id="edit-role-name" name="name" value="${esc(activeRole.name)}" required>
              </div>
              <div class="field">
                <label for="edit-role-slug">Slug</label>
                <input id="edit-role-slug" name="slug" value="${esc(activeRole.slug)}">
              </div>
              <div class="field full">
                <label for="edit-role-desc">Description</label>
                <input id="edit-role-desc" name="description" value="${esc(activeRole.description || '')}" placeholder="Describe what this role can do...">
              </div>
            </div>

            <div class="row" style="justify-content:space-between;margin:14px 0 10px">
              <strong style="font-size:13px">Granular Permission Objects</strong>
              <input id="rbac-perm-search" value="${esc(rbacPermQuery)}" placeholder="Filter permission keys..." style="width:220px" oninput="rbacPermQuery=this.value;renderRbacView()">
            </div>

            <label class="perm-check ${hasWildcard ? 'checked' : ''}" style="margin-bottom:12px">
              <input type="checkbox" name="role_perm" value="*" ${hasWildcard ? 'checked' : ''} onchange="rbacTogglePerm('*', this.checked, this)">
              <span class="perm-meta">
                <span class="perm-key">* (Full Wildcard Access)</span>
                <span class="perm-lbl">Grants every current and future Permission Object automatically (recommended for super-admin roles).</span>
              </span>
            </label>

            ${matrixHtml}

            <div class="row" style="justify-content:space-between;margin-top:14px">
              <div class="row">
                <button type="submit" class="btn" ${!data.dbAvailable ? 'disabled' : ''}>${svgIcon('check', 13)}<span>Save Role &amp; Permissions</span></button>
                <button type="button" class="btn sec" onclick="switchTab('rbac', 'groups')">${svgIcon('users', 13)}<span>Assign to User Groups</span></button>
              </div>
              <button type="button" class="btn danger sm" ${!data.dbAvailable ? 'disabled' : ''} onclick="rbacConfirmDelete=${jsArg('role:' + activeRole.id)};renderRbacView()">Delete Role</button>
            </div>
            ${isConfirming ? `<div class="confirm-bar">
              <span style="display:inline-flex;align-items:center;gap:6px">${svgIcon('alert', 14)}<span>Delete role "${esc(activeRole.name)}" and remove it from all user groups?</span></span>
              <div class="row">
                <button type="button" class="btn danger sm" onclick="rbacDeleteRole(${activeRole.id})">Confirm Delete</button>
                <button type="button" class="btn sec sm" onclick="rbacConfirmDelete=null;renderRbacView()">Cancel</button>
              </div>
            </div>` : ''}
          </form>
        </div>
      </div>`;
    }

    body = `
      <div class="card">
        <div class="card-head"><span>Create Role</span><span>Admin-defined granular role</span></div>
        <div class="pad">
          <form id="rbac-create-role-form" onsubmit="event.preventDefault();rbacCreateRole()">
            <div class="form-grid">
              <div class="field">
                <label for="new-role-name">Role Name <span class="req">*</span></label>
                <input id="new-role-name" name="name" placeholder="e.g. Board Auditor" required>
              </div>
              <div class="field">
                <label for="new-role-slug">Slug (optional)</label>
                <input id="new-role-slug" name="slug" placeholder="e.g. board_auditor">
              </div>
              <div class="field">
                <label for="new-role-desc">Description</label>
                <input id="new-role-desc" name="description" placeholder="Read-only analytics &amp; audit export">
              </div>
              <div class="field inline-check">
                <input type="checkbox" id="new-role-wildcard" name="wildcard">
                <label for="new-role-wildcard">Grant Full Access (*)</label>
              </div>
            </div>
            <button type="submit" class="btn" ${!data.dbAvailable ? 'disabled' : ''}>${svgIcon('shield', 13)}<span>Create Role</span></button>
          </form>
        </div>
      </div>

      ${roles.length ? `<div class="role-pills">${roles.map(r => `<button type="button" class="role-pill ${activeRole && activeRole.id === r.id ? 'active' : ''}" onclick="rbacSelectedRoleId=${r.id};rbacConfirmDelete=null;renderRbacView()">${svgIcon('shield', 12)}<span>${esc(r.name)}</span><span class="top-count">${r.permissions.includes('*') ? '*' : r.permissionCount}</span></button>`).join('')}</div>` : '<div class="card"><div class="pad muted">No roles created yet. Create your first role above to configure granular permissions.</div></div>'}
      ${editorHtml}`;
  } else if (sub === 'groups') {
    const groupCards = groups.map(g => {
      const assignedRoles = new Set(g.roleIds || []);
      const memberSet = new Set((g.memberIds || []).map(String));
      const isConfirming = rbacConfirmDelete === 'group:' + g.id;
      const effBadges = (g.effectivePermissions || []).length
        ? (g.effectivePermissions || []).map(k => `<span class="badge b-get">${esc(k)}</span>`).join('')
        : '<span class="muted" style="font-size:12px">No permissions yet — assign at least one role below.</span>';

      return `<div class="card">
        <div class="card-head">
          <span class="card-title">${svgIcon('users', 14)}<span>${esc(g.name)}</span> <span class="badge b-attr">${esc(g.slug)}</span></span>
          <span class="muted">${(g.roles || []).length} role${(g.roles || []).length === 1 ? '' : 's'} / ${g.memberCount} member${g.memberCount === 1 ? '' : 's'}</span>
        </div>
        <div class="pad">
          <form id="rbac-group-form-${g.id}" onsubmit="event.preventDefault();rbacSaveGroup(${g.id})">
            <div class="form-grid">
              <div class="field">
                <label for="grp-name-${g.id}">Group Name <span class="req">*</span></label>
                <input id="grp-name-${g.id}" name="name" value="${esc(g.name)}" required>
              </div>
              <div class="field">
                <label for="grp-desc-${g.id}">Description</label>
                <input id="grp-desc-${g.id}" name="description" value="${esc(g.description || '')}" placeholder="Team or department scope">
              </div>
            </div>

            <div class="doc-sub" style="font-size:12px">${svgIcon('shield', 13)}<span>Assigned Roles (Granular Access Control)</span></div>
            <div class="perm-grid" style="padding:8px 0 12px">${roles.length ? roles.map(r => {
              const checked = assignedRoles.has(r.id);
              return `<label class="perm-check ${checked ? 'checked' : ''}">
                <input type="checkbox" name="group_role" value="${r.id}" ${checked ? 'checked' : ''} onchange="this.closest('.perm-check').classList.toggle('checked', this.checked)">
                <span class="perm-meta">
                  <span class="perm-key">${esc(r.name)} <span class="muted">(${esc(r.slug)})</span></span>
                  <span class="perm-lbl">${r.permissions.includes('*') ? 'Full Access (*)' : r.permissionCount + ' permission object' + (r.permissionCount === 1 ? '' : 's')}</span>
                </span>
              </label>`;
            }).join('') : '<div class="muted">Create roles in Roles &amp; Permissions first.</div>'}</div>

            <div class="doc-sub" style="font-size:12px">${svgIcon('users', 13)}<span>Group Members</span></div>
            <div class="perm-grid" style="padding:8px 0 12px">${users.length ? users.map(u => {
              const checked = memberSet.has(String(u.id));
              return `<label class="perm-check ${checked ? 'checked' : ''}">
                <input type="checkbox" name="group_member" value="${esc(u.id)}" ${checked ? 'checked' : ''} onchange="this.closest('.perm-check').classList.toggle('checked', this.checked)">
                <span class="perm-meta">
                  <span class="perm-key">${esc(u.name)}</span>
                  <span class="perm-lbl">${esc(u.email || ('#' + u.id))}${u.role ? ' / ' + esc(u.role) : ''}</span>
                </span>
              </label>`;
            }).join('') : '<div class="muted">No user accounts found.</div>'}</div>

            <div style="margin-bottom:12px">
              <div class="muted" style="font-size:11px;text-transform:uppercase;letter-spacing:.05em;margin-bottom:4px">Effective Group Permissions</div>
              <div class="badge-list">${effBadges}</div>
            </div>

            <div class="row" style="justify-content:space-between">
              <button type="submit" class="btn" ${!data.dbAvailable ? 'disabled' : ''}>${svgIcon('check', 13)}<span>Save User Group</span></button>
              <button type="button" class="btn danger sm" ${!data.dbAvailable ? 'disabled' : ''} onclick="rbacConfirmDelete=${jsArg('group:' + g.id)};renderRbacView()">Delete Group</button>
            </div>
            ${isConfirming ? `<div class="confirm-bar">
              <span style="display:inline-flex;align-items:center;gap:6px">${svgIcon('alert', 14)}<span>Delete user group "${esc(g.name)}"?</span></span>
              <div class="row">
                <button type="button" class="btn danger sm" onclick="rbacDeleteGroup(${g.id})">Confirm Delete</button>
                <button type="button" class="btn sec sm" onclick="rbacConfirmDelete=null;renderRbacView()">Cancel</button>
              </div>
            </div>` : ''}
          </form>
        </div>
      </div>`;
    }).join('') || '<div class="card"><div class="pad muted">No user groups created yet. Create a user group above and assign roles to it.</div></div>';

    body = `
      <div class="card">
        <div class="card-head"><span>Create User Group</span><span>Assign granular roles to groups of users</span></div>
        <div class="pad">
          <form id="rbac-create-group-form" onsubmit="event.preventDefault();rbacCreateGroup()">
            <div class="form-grid">
              <div class="field">
                <label for="new-grp-name">User Group Name <span class="req">*</span></label>
                <input id="new-grp-name" name="name" placeholder="e.g. Engineering Leads" required>
              </div>
              <div class="field">
                <label for="new-grp-slug">Slug (optional)</label>
                <input id="new-grp-slug" name="slug" placeholder="e.g. engineering_leads">
              </div>
              <div class="field full">
                <label for="new-grp-desc">Description</label>
                <input id="new-grp-desc" name="description" placeholder="Users with sprint management and release permissions">
              </div>
            </div>
            ${roles.length ? `<div style="margin-bottom:10px">
              <div class="muted" style="font-size:12px;margin-bottom:6px">Initial Roles</div>
              <div class="row" style="gap:10px">${roles.map(r => `<label style="display:inline-flex;align-items:center;gap:5px;font-size:12px;cursor:pointer"><input type="checkbox" name="init_role" value="${r.id}"><span>${esc(r.name)}</span></label>`).join('')}</div>
            </div>` : ''}
            <button type="submit" class="btn" ${!data.dbAvailable ? 'disabled' : ''}>${svgIcon('users', 13)}<span>Create User Group</span></button>
          </form>
        </div>
      </div>
      ${groupCards}`;
  } else if (sub === 'permissions') {
    const pq = rbacPermQuery.trim().toLowerCase();
    const filteredPerms = pq
      ? perms.filter(p => [p.key, p.label, p.category, p.description].join(' ').toLowerCase().includes(pq))
      : perms;

    const rows = filteredPerms.map(p => {
      const assignedRoles = roles.filter(r => rbacPermMatches(r.permissions, p.key));
      const srcHtml = (p.sources || []).map(s => {
        const loc = s.file ? `${s.file}${s.line ? ':' + s.line : ''}` : '';
        return `<div style="margin-bottom:3px"><span class="badge b-attr">${esc(rbacSourceLabel(s))}</span>${s.component ? ` <code>${esc(s.component)}</code>` : ''}${loc ? ` <span class="muted" style="font-size:11px">${esc(loc)}</span>` : ''}</div>`;
      }).join('') || '<span class="muted">--</span>';
      const roleBadges = assignedRoles.length
        ? assignedRoles.map(r => `<span class="badge b-get">${esc(r.name)}</span>`).join(' ')
        : '<span class="muted">Unassigned</span>';
      return `<tr>
        <td><code>${esc(p.key)}</code></td>
        <td><span class="badge b-post">${esc(p.category)}</span></td>
        <td><strong>${esc(p.label)}</strong>${p.description ? `<div class="muted" style="font-size:12px">${esc(p.description)}</div>` : ''}</td>
        <td>${srcHtml}</td>
        <td>${roleBadges}</td>
        <td style="text-align:right">${p.isCustom ? `<button class="btn danger sm" onclick="rbacDeletePermission(${jsArg(p.key)})">Remove</button>` : '<span class="muted" style="font-size:11px">Code</span>'}</td>
      </tr>`;
    }).join('') || '<tr><td colspan="6" class="muted">No permission objects discovered yet.</td></tr>';

    body = `
      <div class="card">
        <div class="card-head">
          <span>Discovered &amp; Custom Permission Objects</span>
          <div class="row" style="gap:8px">
            <input id="rbac-perm-search" value="${esc(rbacPermQuery)}" placeholder="Filter keys, labels..." style="width:200px" oninput="rbacPermQuery=this.value;renderRbacView()">
            <span>${filteredPerms.length} shown</span>
          </div>
        </div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Permission Key</th><th>Category</th><th>Label</th><th>Defined In (Components / JSX / Flow)</th><th>Granted By Roles</th><th></th></tr></thead>
          <tbody>${rows}</tbody>
        </table></div>
      </div>

      <div class="card">
        <div class="card-head"><span>Define Custom Permission Object</span><span>Optional manual permission key</span></div>
        <div class="pad">
          <form id="rbac-create-perm-form" onsubmit="event.preventDefault();rbacCreatePermission()">
            <div class="form-grid">
              <div class="field">
                <label for="new-perm-key">Permission Key <span class="req">*</span></label>
                <input id="new-perm-key" name="key" placeholder="e.g. billing.export_invoices" required>
              </div>
              <div class="field">
                <label for="new-perm-label">Label</label>
                <input id="new-perm-label" name="label" placeholder="Export Billing Invoices">
              </div>
              <div class="field">
                <label for="new-perm-cat">Category</label>
                <input id="new-perm-cat" name="category" placeholder="Billing">
              </div>
              <div class="field">
                <label for="new-perm-desc">Description</label>
                <input id="new-perm-desc" name="description" placeholder="Allow downloading invoice CSV reports">
              </div>
            </div>
            <button type="submit" class="btn" ${!data.dbAvailable ? 'disabled' : ''}>${svgIcon('key', 13)}<span>Save Permission Object</span></button>
          </form>
        </div>
      </div>`;
  } else {
    const selUid = rbacInspectUserId || (users[0] ? String(users[0].id) : '');
    const userOptions = users.map(u => `<option value="${esc(u.id)}" ${String(u.id) === String(selUid) ? 'selected' : ''}>${esc(u.name)} (${esc(u.email || '#' + u.id)}${u.role ? ' / ' + esc(u.role) : ''})</option>`).join('');
    let resultHtml = '<div class="muted">Select a user and click Inspect to view their User Groups, Roles, and Effective Permission Objects.</div>';
    if (rbacInspectResult && rbacInspectResult.ok) {
      const ins = rbacInspectResult;
      const checkBanner = ins.check
        ? `<div class="status-banner ${ins.check.allowed ? 'ok' : 'err'}"><span style="display:inline-flex;align-items:center;gap:6px">${svgIcon(ins.check.allowed ? 'check' : 'alert', 14)}<span><code>is_allowed(${esc(JSON.stringify(ins.check.key))})</code>: <strong>${ins.check.allowed ? 'ALLOWED' : 'DENIED'}</strong></span></span></div>`
        : '';
      const groupPills = (ins.groups || []).length
        ? ins.groups.map(g => `<span class="badge b-post">${esc(g.name)}</span>`).join(' ')
        : '<span class="muted">Not assigned to any user group</span>';
      const roleRows = (ins.roles || []).map(r => `<tr>
        <td><strong>${esc(r.name)}</strong> <code>${esc(r.slug)}</code></td>
        <td>${(r.sources || []).map(s => `<span class="badge b-attr">${esc(s)}</span>`).join(' ')}</td>
        <td>${(r.permissions || []).map(k => `<span class="badge b-get">${esc(k)}</span>`).join(' ') || '<span class="muted">None</span>'}</td>
      </tr>`).join('') || '<tr><td colspan="3" class="muted">No effective roles assigned.</td></tr>';
      const permRows = perms.map(p => {
        const ok = rbacPermMatches(ins.permissions, p.key);
        return `<tr>
          <td><code>${esc(p.key)}</code></td>
          <td>${esc(p.label)}</td>
          <td><span class="badge ${ok ? 'b-get' : 'b-err'}">${ok ? 'ALLOWED' : 'DENIED'}</span></td>
        </tr>`;
      }).join('');
      resultHtml = `
        ${checkBanner}
        <div style="margin-bottom:14px">
          <div class="muted" style="font-size:11px;text-transform:uppercase;letter-spacing:.05em;margin-bottom:5px">Member of User Groups</div>
          <div class="badge-list">${groupPills}</div>
        </div>
        <div class="card" style="margin-bottom:14px">
          <div class="card-head"><span>Effective Roles</span><span>${(ins.roles || []).length}</span></div>
          <div class="tbl-wrap"><table>
            <thead><tr><th>Role</th><th>Granted Via</th><th>Permissions</th></tr></thead>
            <tbody>${roleRows}</tbody>
          </table></div>
        </div>
        <div class="card" style="margin-bottom:0">
          <div class="card-head"><span>Permission Objects Evaluation</span><span>${(ins.permissions || []).length} granted keys</span></div>
          <div class="tbl-wrap"><table>
            <thead><tr><th>Permission Key</th><th>Label</th><th>Status</th></tr></thead>
            <tbody>${permRows || '<tr><td colspan="3" class="muted">No permission objects defined.</td></tr>'}</tbody>
          </table></div>
        </div>`;
    }

    body = `
      <div class="card">
        <div class="card-head"><span>Effective Access Inspector</span><span>Live is_allowed() / isAllowed() evaluation</span></div>
        <div class="pad">
          <form onsubmit="event.preventDefault();rbacInspect()" style="margin-bottom:16px">
            <div class="form-grid">
              <div class="field">
                <label for="inspect-user">User Account</label>
                <select id="inspect-user" onchange="rbacInspectUserId=this.value;rbacInspect()">${userOptions || '<option value="">No users</option>'}</select>
              </div>
              <div class="field">
                <label for="inspect-check">Test Permission Key (optional)</label>
                <input id="inspect-check" value="${esc(rbacInspectCheck)}" placeholder="e.g. tasks.delete or tasks.edit|tasks.manage" oninput="rbacInspectCheck=this.value">
              </div>
            </div>
            <button type="submit" class="btn">${svgIcon('detail', 13)}<span>Inspect Effective Permissions</span></button>
          </form>
          ${resultHtml}
        </div>
      </div>`;
  }

  document.getElementById('admin-main').innerHTML = `
    <h1>
      <span class="h1-title">${svgIcon('shield', 18)}<span>Access Control — Roles, User Groups &amp; Permission Objects</span></span>
      <div class="row">
        <button class="btn sec" onclick="switchTab('docs', 'rbac')">${svgIcon('book', 13)}<span>RBAC Docs</span></button>
        <button class="btn sec" onclick="loadRbac(true)">${svgIcon('refresh', 13)}<span>Refresh</span></button>
      </div>
    </h1>
    ${flashHtml}
    ${storageNote}
    ${statsHtml}
    ${body}`;

  const psEl = document.getElementById('rbac-perm-search');
  if (psEl && rbacPermQuery) {
    psEl.focus();
    psEl.setSelectionRange(rbacPermQuery.length, rbacPermQuery.length);
  }
}

function rbacTogglePerm(key, checked, inputEl) {
  if (checked) rbacDraftPerms.add(key);
  else rbacDraftPerms.delete(key);
  if (inputEl && inputEl.closest('.perm-check')) {
    inputEl.closest('.perm-check').classList.toggle('checked', !!checked);
  }
}
window.rbacTogglePerm = rbacTogglePerm;

function rbacToggleCategory(cat, checked) {
  document.querySelectorAll('#rbac-edit-role-form label[data-perm-cat]').forEach(lbl => {
    if (lbl.dataset.permCat === cat) {
      const cb = lbl.querySelector('input[type="checkbox"]');
      if (cb) {
        cb.checked = !!checked;
        if (checked) rbacDraftPerms.add(cb.value);
        else rbacDraftPerms.delete(cb.value);
        lbl.classList.toggle('checked', !!checked);
      }
    }
  });
}
window.rbacToggleCategory = rbacToggleCategory;

async function rbacCreateRole() {
  const form = document.getElementById('rbac-create-role-form');
  if (!form) return;
  const name = form.querySelector('[name="name"]').value.trim();
  const slug = form.querySelector('[name="slug"]').value.trim();
  const description = form.querySelector('[name="description"]').value.trim();
  const wildcard = form.querySelector('[name="wildcard"]').checked;
  const res = await adminApi('rbac/roles', {
    method: 'POST',
    body: JSON.stringify({ name, slug, description, permissions: wildcard ? ['*'] : [] }),
  });
  if (!res.ok || !res.data || res.data.ok === false) {
    setRbacFlash(false, (res.data && res.data.error) || 'Failed to create role');
    renderRbacView();
    return;
  }
  const newId = res.data.role.id;
  setRbacFlash(true, `Created role "${res.data.role.name}" — configure its granular permissions below.`);
  await loadRbac(true);
  rbacSelectedRoleId = newId;
  rbacDraftRoleId = null;
  renderRbacView();
}
window.rbacCreateRole = rbacCreateRole;

async function rbacSaveRole(roleId) {
  const form = document.getElementById('rbac-edit-role-form');
  if (!form) return;
  const name = form.querySelector('[name="name"]').value.trim();
  const slug = form.querySelector('[name="slug"]').value.trim();
  const description = form.querySelector('[name="description"]').value.trim();
  const permissions = Array.from(rbacDraftPerms);
  const res = await adminApi('rbac/roles', {
    method: 'POST',
    body: JSON.stringify({ id: roleId, name, slug, description, permissions }),
  });
  if (!res.ok || !res.data || res.data.ok === false) {
    setRbacFlash(false, (res.data && res.data.error) || 'Failed to save role');
    renderRbacView();
    return;
  }
  setRbacFlash(true, `Saved role "${res.data.role.name}" with ${res.data.role.permissionCount} granular permission(s).`);
  await loadRbac(true);
}
window.rbacSaveRole = rbacSaveRole;

async function rbacDeleteRole(roleId) {
  rbacConfirmDelete = null;
  const res = await adminApi('rbac/roles', { method: 'DELETE', body: JSON.stringify({ id: roleId }) });
  if (!res.ok || !res.data || res.data.ok === false) {
    setRbacFlash(false, (res.data && res.data.error) || 'Failed to delete role');
    renderRbacView();
    return;
  }
  setRbacFlash(true, 'Role deleted.');
  await loadRbac(true);
}
window.rbacDeleteRole = rbacDeleteRole;

async function rbacCreateGroup() {
  const form = document.getElementById('rbac-create-group-form');
  if (!form) return;
  const name = form.querySelector('[name="name"]').value.trim();
  const slug = form.querySelector('[name="slug"]').value.trim();
  const description = form.querySelector('[name="description"]').value.trim();
  const roleIds = Array.from(form.querySelectorAll('input[name="init_role"]:checked')).map(cb => Number(cb.value));
  const res = await adminApi('rbac/groups', {
    method: 'POST',
    body: JSON.stringify({ name, slug, description, roleIds, memberIds: [] }),
  });
  if (!res.ok || !res.data || res.data.ok === false) {
    setRbacFlash(false, (res.data && res.data.error) || 'Failed to create user group');
    renderRbacView();
    return;
  }
  setRbacFlash(true, `Created user group "${res.data.group.name}".`);
  await loadRbac(true);
}
window.rbacCreateGroup = rbacCreateGroup;

async function rbacSaveGroup(groupId) {
  const form = document.getElementById('rbac-group-form-' + groupId);
  if (!form) return;
  const name = form.querySelector('[name="name"]').value.trim();
  const description = form.querySelector('[name="description"]').value.trim();
  const roleIds = Array.from(form.querySelectorAll('input[name="group_role"]:checked')).map(cb => Number(cb.value));
  const memberIds = Array.from(form.querySelectorAll('input[name="group_member"]:checked')).map(cb => cb.value);
  const res = await adminApi('rbac/groups', {
    method: 'POST',
    body: JSON.stringify({ id: groupId, name, description, roleIds, memberIds }),
  });
  if (!res.ok || !res.data || res.data.ok === false) {
    setRbacFlash(false, (res.data && res.data.error) || 'Failed to save user group');
    renderRbacView();
    return;
  }
  setRbacFlash(true, `Saved user group "${res.data.group.name}" (${roleIds.length} role(s), ${memberIds.length} member(s)).`);
  await loadRbac(true);
}
window.rbacSaveGroup = rbacSaveGroup;

async function rbacDeleteGroup(groupId) {
  rbacConfirmDelete = null;
  const res = await adminApi('rbac/groups', { method: 'DELETE', body: JSON.stringify({ id: groupId }) });
  if (!res.ok || !res.data || res.data.ok === false) {
    setRbacFlash(false, (res.data && res.data.error) || 'Failed to delete user group');
    renderRbacView();
    return;
  }
  setRbacFlash(true, 'User group deleted.');
  await loadRbac(true);
}
window.rbacDeleteGroup = rbacDeleteGroup;

async function rbacCreatePermission() {
  const form = document.getElementById('rbac-create-perm-form');
  if (!form) return;
  const key = form.querySelector('[name="key"]').value.trim();
  const label = form.querySelector('[name="label"]').value.trim();
  const category = form.querySelector('[name="category"]').value.trim();
  const description = form.querySelector('[name="description"]').value.trim();
  const res = await adminApi('rbac/permissions', {
    method: 'POST',
    body: JSON.stringify({ key, label, category, description }),
  });
  if (!res.ok || !res.data || res.data.ok === false) {
    setRbacFlash(false, (res.data && res.data.error) || 'Failed to save permission object');
    renderRbacView();
    return;
  }
  setRbacFlash(true, `Saved permission object "${res.data.permission.key}".`);
  await loadRbac(true);
}
window.rbacCreatePermission = rbacCreatePermission;

async function rbacDeletePermission(key) {
  const res = await adminApi('rbac/permissions', { method: 'DELETE', body: JSON.stringify({ key }) });
  if (!res.ok || !res.data || res.data.ok === false) {
    setRbacFlash(false, (res.data && res.data.error) || 'Failed to remove permission object');
    renderRbacView();
    return;
  }
  setRbacFlash(true, `Removed custom permission "${key}".`);
  await loadRbac(true);
}
window.rbacDeletePermission = rbacDeletePermission;

async function rbacInspect() {
  const sel = document.getElementById('inspect-user');
  const chk = document.getElementById('inspect-check');
  const uid = sel ? sel.value : rbacInspectUserId;
  const check = chk ? chk.value.trim() : rbacInspectCheck;
  if (!uid) return;
  rbacInspectUserId = uid;
  rbacInspectCheck = check;
  const qs = 'userId=' + encodeURIComponent(uid) + (check ? '&check=' + encodeURIComponent(check) : '');
  const res = await adminApi('rbac/inspect?' + qs);
  rbacInspectResult = res.data || { ok: false };
  renderRbacView();
}
window.rbacInspect = rbacInspect;

function cssId(id) {
  return String(id).replace(/[^a-zA-Z0-9_-]/g, '_');
}

// --- RFC-4180 CSV PARSER (for live CSV import preview & RPC fallback) ---
function parseCsv(text) {
  const rows = [];
  let row = [], cell = '', inQuotes = false;
  const src = String(text || '').replace(/^\uFEFF/, '');
  for (let i = 0; i < src.length; i++) {
    const ch = src[i];
    if (inQuotes) {
      if (ch === '"' && src[i + 1] === '"') { cell += '"'; i++; }
      else if (ch === '"') { inQuotes = false; }
      else { cell += ch; }
    } else {
      if (ch === '"') { inQuotes = true; }
      else if (ch === ',') { row.push(cell); cell = ''; }
      else if (ch === '\r' && src[i + 1] === '\n') { row.push(cell); rows.push(row); row = []; cell = ''; i++; }
      else if (ch === '\n' || ch === '\r') { row.push(cell); rows.push(row); row = []; cell = ''; }
      else { cell += ch; }
    }
  }
  if (cell !== '' || row.length > 0) {
    row.push(cell);
    if (row.some(c => c.trim() !== '')) rows.push(row);
  }
  if (rows.length === 0) return { headers: [], objects: [], totalRows: 0 };
  const headers = rows[0].map(h => h.trim());
  const objects = rows.slice(1).filter(r => r.some(c => c.trim() !== '')).map(r => {
    const obj = {};
    headers.forEach((h, idx) => { obj[h || ('col_' + idx)] = (r[idx] ?? '').trim(); });
    return obj;
  });
  return { headers, objects, totalRows: objects.length };
}

function renderInputControl(it, p, val, fieldErr) {
  const fid = `f_${cssId(it.id)}_${p.name}`;
  const req = p.required ? '<span class="req">*</span>' : '';
  const help = p.help ? `<div class="help">${esc(p.help)}</div>` : '';
  const errHtml = fieldErr ? `<div class="ferr">${esc(fieldErr)}</div>` : '';

  if (p.input === 'checkbox') {
    const checked = val === true || val === 'true' || val === '1' || val === 1 ? 'checked' : '';
    return `<div class="field inline-check">
      <input type="checkbox" id="${fid}" name="${esc(p.name)}" ${checked}>
      <label for="${fid}">${esc(p.label)}${req}</label>
      ${help}${errHtml}
    </div>`;
  }

  if (p.input === 'select') {
    const opts = (p.options || []).map(o => `<option value="${esc(o.value)}" ${String(val ?? '') === String(o.value) ? 'selected' : ''}>${esc(o.label)}</option>`).join('');
    return `<div class="field">
      <label for="${fid}">${esc(p.label)}${req}</label>
      <select id="${fid}" name="${esc(p.name)}">${!p.required ? '<option value="">-- Any --</option>' : ''}${opts}</select>
      ${help}${errHtml}
    </div>`;
  }

  if (p.input === 'textarea' || p.input === 'json') {
    const textVal = typeof val === 'object' && val !== null ? JSON.stringify(val, null, 2) : String(val ?? '');
    const ph = p.placeholder || (p.input === 'json' ? '[]' : '');
    return `<div class="field full">
      <label for="${fid}">${esc(p.label)}${req} ${p.input === 'json' ? '<span class="badge b-attr">JSON</span>' : ''}</label>
      <textarea id="${fid}" name="${esc(p.name)}" rows="${p.rows || 3}" placeholder="${esc(ph)}">${esc(textVal)}</textarea>
      ${help}${errHtml}
    </div>`;
  }

  if (p.input === 'file') {
    return `<div class="field">
      <label for="${fid}">${esc(p.label)}${req}</label>
      <input type="file" id="${fid}" name="${esc(p.name)}">
      ${help}${errHtml}
    </div>`;
  }

  const extra = [
    p.min !== null && p.min !== undefined ? `min="${esc(p.min)}"` : '',
    p.max !== null && p.max !== undefined ? `max="${esc(p.max)}"` : '',
    p.step !== null && p.step !== undefined ? `step="${esc(p.step)}"` : '',
    p.placeholder ? `placeholder="${esc(p.placeholder)}"` : '',
    p.required ? 'required' : '',
  ].filter(Boolean).join(' ');

  return `<div class="field">
    <label for="${fid}">${esc(p.label)}${req}</label>
    <input type="${esc(p.input)}" id="${fid}" name="${esc(p.name)}" value="${esc(val ?? '')}" ${extra}>
    ${help}${errHtml}
  </div>`;
}

function readFormValues(it) {
  const vals = {};
  const files = {};
  const st = stOf(it.id);

  for (const p of (it.params || [])) {
    if (it.type === 'import' && p.input === 'file') {
      if (st.csvMode === 'paste') {
        if (!st.csvText.trim()) throw new Error('Paste CSV content before importing.');
        files[p.name] = new File([st.csvText], 'import.csv', { type: 'text/csv' });
      } else if (st.csvFile) {
        files[p.name] = st.csvFile;
      } else {
        const el = document.getElementById(`csvf_${cssId(it.id)}`);
        if (el && el.files && el.files[0]) files[p.name] = el.files[0];
        else if (p.required) throw new Error('Select a .csv file or switch to Paste CSV.');
      }
      continue;
    }
    if (it.type === 'import' && !it.hasUpload && (p.rubyType === 'array' || p.name === 'rows' || p.name === 'csv')) {
      const text = st.csvText || '';
      if (!text.trim()) throw new Error('Select a .csv file or paste CSV content first.');
      vals[p.name] = p.rubyType === 'array' ? parseCsv(text).objects : text;
      continue;
    }

    const el = document.getElementById(`f_${cssId(it.id)}_${p.name}`);
    if (!el) {
      if (p.default !== null && p.default !== undefined) vals[p.name] = p.default;
      continue;
    }
    if (p.input === 'file') {
      if (el.files && el.files[0]) files[p.name] = el.files[0];
      continue;
    }
    if (p.input === 'checkbox') {
      vals[p.name] = !!el.checked;
      continue;
    }
    const raw = el.value;
    if (raw === '' && !p.required) {
      if (p.nullable) vals[p.name] = null;
      else if (p.default !== null && p.default !== undefined) vals[p.name] = p.default;
      continue;
    }
    if (p.rubyType === 'int') {
      vals[p.name] = raw === '' ? 0 : parseInt(raw, 10);
    } else if (p.rubyType === 'float') {
      vals[p.name] = raw === '' ? 0 : parseFloat(raw);
    } else if (p.input === 'json' || p.rubyType === 'array') {
      vals[p.name] = raw.trim() === '' ? [] : JSON.parse(raw);
    } else {
      vals[p.name] = raw;
    }
  }
  return { vals, files };
}

function renderImportControls(it, st, curVals) {
  const cid = cssId(it.id);
  const extraParams = (it.params || []).filter(p => !(p.input === 'file' || (!it.hasUpload && (p.rubyType === 'array' || p.name === 'rows' || p.name === 'csv'))));
  const templateBtn = (it.columns && it.columns.length)
    ? `<button type="button" class="btn sec sm" onclick="downloadCsvTemplate(${jsArg(it.id)})">${svgIcon('download', 12)}<span>Download Template CSV</span></button>`
    : '';
  const prev = st.csvPreview;
  let previewHtml = '';
  if (prev && prev.headers.length > 0) {
    const sample = prev.objects.slice(0, 5);
    previewHtml = `<div class="csv-preview">
      <div class="csv-preview-head">
        <span>Preview${st.csvFileName ? ': ' + esc(st.csvFileName) : ''}</span>
        <span class="badge b-get">${prev.totalRows} row${prev.totalRows === 1 ? '' : 's'} / ${prev.headers.length} col${prev.headers.length === 1 ? '' : 's'}</span>
      </div>
      <div class="tbl-wrap"><table>
        <thead><tr>${prev.headers.map(h => `<th>${esc(h)}</th>`).join('')}</tr></thead>
        <tbody>${sample.map(r => `<tr>${prev.headers.map(h => `<td>${esc(r[h] ?? '')}</td>`).join('')}</tr>`).join('') || `<tr><td colspan="${prev.headers.length}" class="muted">Header row only (0 data rows).</td></tr>`}</tbody>
      </table></div>
      ${prev.totalRows > 5 ? `<div style="padding:6px 12px;font-size:11px" class="muted">Showing first 5 of ${prev.totalRows} rows.</div>` : ''}
    </div>`;
  }

  const modeTabs = `<div class="row" style="justify-content:space-between;margin-bottom:10px">
    <div class="row" style="gap:6px">
      <button type="button" class="btn sm ${st.csvMode === 'file' ? '' : 'sec'}" onclick="setCsvMode(${jsArg(it.id)}, 'file')">${svgIcon('upload', 12)}<span>Upload .csv File</span></button>
      <button type="button" class="btn sm ${st.csvMode === 'paste' ? '' : 'sec'}" onclick="setCsvMode(${jsArg(it.id)}, 'paste')">${svgIcon('spreadsheet', 12)}<span>Paste CSV</span></button>
    </div>
    ${templateBtn}
  </div>`;

  const inputArea = st.csvMode === 'paste'
    ? `<div class="field full" style="margin-bottom:12px">
        <label for="csvt_${cid}">CSV Content${it.columns && it.columns.length ? ` <span class="muted" style="font-weight:400">(Columns: <code>${esc(it.columns.join(','))}</code>)</span>` : ''}</label>
        <textarea id="csvt_${cid}" name="csv_text" rows="5" placeholder="${esc((it.columns && it.columns.length ? it.columns.join(',') + '\n' : 'title,priority\n'))}" oninput="onCsvPaste(${jsArg(it.id)}, this.value)">${esc(st.csvText || '')}</textarea>
      </div>`
    : `<div class="csv-drop" id="csvd_${cid}" onclick="document.getElementById(${jsArg('csvf_' + cid)}).click()" ondragover="event.preventDefault();this.classList.add('dragover')" ondragleave="this.classList.remove('dragover')" ondrop="onCsvDrop(event, ${jsArg(it.id)})">
        <input type="file" id="csvf_${cid}" name="csv_file" accept=".csv,text/csv,text/plain" style="display:none" onchange="onCsvFilePick(${jsArg(it.id)}, this.files)">
        <div class="csv-drop-title">${svgIcon('upload', 16)}<span>${st.csvFileName ? esc(st.csvFileName) : 'Drop a .csv file here or click to browse'}</span></div>
        <div class="csv-drop-sub">${it.columns && it.columns.length ? 'Expected columns: ' + esc(it.columns.join(', ')) : 'UTF-8 CSV with header row'}</div>
      </div>`;

  const btnCls = it.danger ? 'btn danger' : 'btn';
  return `<form novalidate class="pad" style="border-bottom:${st.result !== undefined || st.error ? '1px solid var(--border)' : 'none'}" onsubmit="event.preventDefault(); requestExecute(${jsArg(it.id)})">
    ${modeTabs}
    ${inputArea}
    ${previewHtml}
    ${extraParams.length > 0 ? `<div class="form-grid">${extraParams.map(p => renderInputControl(it, p, curVals[p.name], st.fieldErrors[p.name])).join('')}</div>` : ''}
    <div class="row">
      <button type="submit" class="${btnCls}" ${st.loading ? 'disabled' : ''}>${svgIcon('upload', 13)}<span>${st.loading ? 'Importing...' : esc(it.submitLabel)}</span></button>
      ${it.source ? `<span class="muted" style="font-size:11px">Source: <code>${esc(it.source)}</code></span>` : ''}
    </div>
    ${st.confirmPending ? `<div class="confirm-bar">
      <span style="display:inline-flex;align-items:center;gap:6px">${svgIcon('alert', 14)}<span>${esc(it.confirm || 'Confirm executing ' + it.title + '?')}</span></span>
      <div class="row">
        <button type="button" class="btn danger sm" onclick="confirmExecute(${jsArg(it.id)})">Confirm &amp; Run</button>
        <button type="button" class="btn sec sm" onclick="cancelConfirm(${jsArg(it.id)})">Cancel</button>
      </div>
    </div>` : ''}
  </form>`;
}

function setCsvMode(id, mode) {
  const it = (schema.items || []).find(x => x.id === id);
  stOf(id).csvMode = mode;
  if (it) renderItemCard(it);
}
window.setCsvMode = setCsvMode;

function loadCsvFile(id, file) {
  if (!file) return;
  const it = (schema.items || []).find(x => x.id === id);
  const st = stOf(id);
  st.csvFile = file;
  st.csvFileName = file.name;
  const reader = new FileReader();
  reader.onload = () => {
    st.csvText = String(reader.result || '');
    st.csvPreview = parseCsv(st.csvText);
    if (it) renderItemCard(it);
  };
  reader.readAsText(file);
}

function onCsvFilePick(id, files) {
  if (files && files[0]) loadCsvFile(id, files[0]);
}
window.onCsvFilePick = onCsvFilePick;

function onCsvDrop(event, id) {
  event.preventDefault();
  event.currentTarget.classList.remove('dragover');
  if (event.dataTransfer && event.dataTransfer.files && event.dataTransfer.files[0]) {
    loadCsvFile(id, event.dataTransfer.files[0]);
  }
}
window.onCsvDrop = onCsvDrop;

function onCsvPaste(id, text) {
  const it = (schema.items || []).find(x => x.id === id);
  const st = stOf(id);
  st.csvText = text;
  st.csvFile = null;
  st.csvFileName = '';
  st.csvPreview = text.trim() ? parseCsv(text) : null;
  if (it) {
    renderItemCard(it);
    const el = document.getElementById(`csvt_${cssId(id)}`);
    if (el) { el.focus(); el.setSelectionRange(text.length, text.length); }
  }
}
window.onCsvPaste = onCsvPaste;

function downloadCsvTemplate(id) {
  const it = (schema.items || []).find(x => x.id === id);
  if (!it || !it.columns || !it.columns.length) return;
  const content = it.columns.join(',') + '\n';
  const blob = new Blob([content], { type: 'text/csv;charset=utf-8' });
  const a = document.createElement('a');
  a.href = URL.createObjectURL(blob);
  a.download = it.title.toLowerCase().replace(/[^a-z0-9]+/g, '-') + '-template.csv';
  a.click();
  setTimeout(() => URL.revokeObjectURL(a.href), 1000);
}
window.downloadCsvTemplate = downloadCsvTemplate;

function renderItemCard(it) {
  const wrap = document.getElementById(`card-wrap-${cssId(it.id)}`);
  if (!wrap) return;
  const st = stOf(it.id);
  const focused = activeSub === 'item:' + it.id;
  const isReadType = ['table', 'stats', 'log', 'detail', 'chart'].includes(it.type);

  const curVals = {};
  for (const p of (it.params || [])) {
    const el = document.getElementById(`f_${cssId(it.id)}_${p.name}`);
    if (el) {
      curVals[p.name] = p.input === 'checkbox' ? el.checked : el.value;
    } else {
      curVals[p.name] = p.default;
    }
  }

  const latency = st.durationMs !== null ? `<span class="badge ${st.ok ? 'b-get' : 'b-err'}">HTTP ${st.status} / ${st.durationMs} ms</span>` : '';
  const focusBtn = !focused
    ? `<button class="btn sec sm" onclick="switchTab(${jsArg(it.groupSlug)}, ${jsArg('item:' + it.id)})">Focus</button>`
    : '';
  const rawBtn = st.result !== undefined
    ? `<button class="btn sec sm" onclick="toggleRaw(${jsArg(it.id)})">${st.rawOpen ? 'View Rendered' : 'Raw JSON'}</button>`
    : '';
  const reloadBtn = isReadType
    ? `<button class="btn sec sm" onclick="executeItem(${jsArg(it.id)}, true)" ${st.loading ? 'disabled' : ''}>${svgIcon('refresh', 12)}<span>${st.loading ? 'Loading...' : 'Refresh'}</span></button>`
    : '';

  let controlsHtml = '';
  if (it.type === 'import') {
    controlsHtml = renderImportControls(it, st, curVals);
  } else if (isReadType && (it.params || []).length > 0) {
    controlsHtml = `<form novalidate class="filter-bar" onsubmit="event.preventDefault(); executeItem(${jsArg(it.id)}, true)">
      ${it.params.map(p => renderInputControl(it, p, curVals[p.name], st.fieldErrors[p.name])).join('')}
      <button type="submit" class="btn" ${st.loading ? 'disabled' : ''}>${st.loading ? 'Running...' : esc(it.submitLabel)}</button>
    </form>`;
  } else if (!isReadType) {
    const btnCls = it.danger ? 'btn danger' : 'btn';
    controlsHtml = `<form novalidate class="pad" style="border-bottom:${st.result !== undefined || st.error ? '1px solid var(--border)' : 'none'}" onsubmit="event.preventDefault(); requestExecute(${jsArg(it.id)})">
      ${(it.params || []).length > 0 ? `<div class="form-grid">${it.params.map(p => renderInputControl(it, p, curVals[p.name], st.fieldErrors[p.name])).join('')}</div>` : ''}
      <div class="row">
        <button type="submit" class="${btnCls}" ${st.loading ? 'disabled' : ''}>${st.loading ? 'Running...' : esc(it.submitLabel)}</button>
        ${it.source ? `<span class="muted" style="font-size:11px">Source: <code>${esc(it.source)}</code></span>` : ''}
      </div>
      ${st.confirmPending ? `<div class="confirm-bar">
        <span style="display:inline-flex;align-items:center;gap:6px">${svgIcon('alert', 14)}<span>${esc(it.confirm || 'Confirm executing ' + it.title + '?')}</span></span>
        <div class="row">
          <button type="button" class="btn danger sm" onclick="confirmExecute(${jsArg(it.id)})">Confirm &amp; Run</button>
          <button type="button" class="btn sec sm" onclick="cancelConfirm(${jsArg(it.id)})">Cancel</button>
        </div>
      </div>` : ''}
    </form>`;
  }

  let bodyHtml = '';
  if (st.loading && st.result === undefined) {
    bodyHtml = `<div class="pad muted">Loading ${esc(it.title)}...</div>`;
  } else if (st.error) {
    bodyHtml = `<div class="pad"><div class="status-banner err"><span style="display:inline-flex;align-items:center;gap:6px">${svgIcon('alert', 14)}<span>${esc(st.error)}</span></span>${st.status ? `<code>HTTP ${st.status}</code>` : ''}</div></div>`;
  } else if (st.result !== undefined) {
    if (st.rawOpen) {
      bodyHtml = `<div class="pad"><pre>${esc(JSON.stringify(st.result, null, 2))}</pre></div>`;
    } else {
      bodyHtml = renderTypedResult(it, st);
    }
  } else if (isReadType && !it.autoLoad) {
    bodyHtml = `<div class="pad muted">Fill the parameters above and click <strong>${esc(it.submitLabel)}</strong>.</div>`;
  }

  wrap.innerHTML = `<div class="card ${it.danger ? 'danger-card' : ''}">
    <div class="card-head">
      <div class="card-title">
        ${itemIcon(it, 15)}
        <span>${esc(it.title)}</span>
        <span class="badge ${typeBadgeClass(it.type)}">${esc(it.type)}</span>
        ${transportBadge(it)}
        ${it.ability ? `<span class="badge b-warn">auth: ${esc(it.ability)}</span>` : ''}
      </div>
      <div class="row">${latency}${rawBtn}${reloadBtn}${focusBtn}</div>
    </div>
    ${it.description ? `<div class="card-desc">${esc(it.description)}</div>` : ''}
    ${controlsHtml}
    ${bodyHtml}
  </div>`;
}

function requestExecute(id) {
  const it = (schema.items || []).find(x => x.id === id);
  if (!it) return;
  const st = stOf(id);
  if (it.confirm && !st.confirmPending) {
    st.confirmPending = true;
    renderItemCard(it);
    return;
  }
  st.confirmPending = false;
  executeItem(id, true);
}
window.requestExecute = requestExecute;

function confirmExecute(id) {
  const st = stOf(id);
  st.confirmPending = false;
  executeItem(id, true);
}
window.confirmExecute = confirmExecute;

function cancelConfirm(id) {
  const it = (schema.items || []).find(x => x.id === id);
  stOf(id).confirmPending = false;
  if (it) renderItemCard(it);
}
window.cancelConfirm = cancelConfirm;

function toggleRaw(id) {
  const it = (schema.items || []).find(x => x.id === id);
  if (!it) return;
  stOf(id).rawOpen = !stOf(id).rawOpen;
  renderItemCard(it);
}
window.toggleRaw = toggleRaw;

async function executeItem(id, userTriggered) {
  const it = (schema.items || []).find(x => x.id === id);
  if (!it) return;
  const st = stOf(id);

  let vals = {}, files = {};
  try {
    ({ vals, files } = readFormValues(it));
  } catch (e) {
    st.error = 'Invalid input: ' + e.message;
    st.ok = false;
    renderItemCard(it);
    return;
  }

  st.loading = true;
  st.error = null;
  st.fieldErrors = {};
  renderItemCard(it);

  const t0 = performance.now();
  try {
    let status = 200, ok = true, payload = null;
    if (it.kind === 'endpoint') {
      let url = it.path;
      const usedPath = new Set();
      for (const ph of (it.placeholders || [])) {
        usedPath.add(ph);
        const encVal = encodeURIComponent(vals[ph] ?? '');
        url = url.replace('{' + ph + '}', encVal).replace(':' + ph, encVal);
      }
      const rest = {};
      for (const [k, v] of Object.entries(vals)) {
        if (!usedPath.has(k)) rest[k] = v;
      }
      const fetchOpts = { method: it.method, headers: {} };
      if (it.method === 'GET' || it.method === 'DELETE') {
        const qs = new URLSearchParams();
        for (const [k, v] of Object.entries(rest)) {
          if (v !== null && v !== undefined && v !== '') qs.set(k, String(v));
        }
        const qstr = qs.toString();
        if (qstr) url += (url.includes('?') ? '&' : '?') + qstr;
      } else if (it.hasUpload || Object.keys(files).length > 0) {
        const fd = new FormData();
        for (const [k, v] of Object.entries(rest)) {
          if (v !== null && v !== undefined) fd.append(k, typeof v === 'object' ? JSON.stringify(v) : String(v));
        }
        for (const [k, f] of Object.entries(files)) fd.append(k, f);
        fetchOpts.body = fd;
      } else {
        fetchOpts.headers['Content-Type'] = 'application/json';
        fetchOpts.body = JSON.stringify(rest);
      }
      const res = await fetch(url, fetchOpts);
      status = res.status;
      ok = res.ok;
      const text = await res.text();
      try { payload = text ? JSON.parse(text) : null; } catch { payload = text; }
    } else if (it.kind === 'rpc') {
      const res = await fetch(schema.rpcPath || '/_lyn/rpc', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-Lyn-Rpc': '1' },
        body: JSON.stringify({ fn: it.fn, args: vals }),
      });
      status = res.status;
      const data = await res.json();
      ok = res.ok && data.ok !== false;
      payload = ok ? data.result : data;
    } else {
      const res = await adminApi('invoke', {
        method: 'POST',
        body: JSON.stringify({ id: it.id, args: vals }),
      });
      status = res.status;
      ok = res.ok && res.data && res.data.ok !== false;
      payload = ok ? res.data.result : res.data;
    }

    st.durationMs = Number((performance.now() - t0).toFixed(1));
    st.status = status;
    st.ok = ok;
    if (!ok) {
      st.error = (payload && typeof payload === 'object' && payload.error) ? payload.error : `Request failed (HTTP ${status})`;
      const errs = (payload && payload.errors) || (payload && payload.data && payload.data.errors) || {};
      const flat = {};
      for (const [k, v] of Object.entries(errs)) flat[k] = Array.isArray(v) ? v[0] : String(v);
      st.fieldErrors = flat;
      st.result = payload;
    } else {
      st.error = null;
      st.result = payload;
      st.page = 1;
      if (userTriggered && ['form', 'action', 'import'].includes(it.type) && activeTab === it.groupSlug && !activeSub) {
        const siblings = (schema.items || []).filter(x => x.groupSlug === it.groupSlug && x.id !== it.id && x.autoLoad);
        for (const sib of siblings) {
          executeItem(sib.id, false);
        }
      }
    }
  } catch (e) {
    st.durationMs = Number((performance.now() - t0).toFixed(1));
    st.ok = false;
    st.status = 0;
    st.error = e.message;
  } finally {
    st.loading = false;
    renderItemCard(it);
  }
}
window.executeItem = executeItem;

// --- TYPED RESULT RENDERERS ---
function extractRows(data) {
  if (Array.isArray(data)) return data;
  if (data && typeof data === 'object') {
    for (const key of ['items', 'data', 'rows', 'records', 'entries', 'logs', 'events', 'users', 'tasks', 'results']) {
      if (Array.isArray(data[key])) return data[key];
    }
    for (const v of Object.values(data)) {
      if (Array.isArray(v)) return v;
    }
  }
  return null;
}

function formatCell(val) {
  if (val === null || val === undefined) return '<span class="muted">--</span>';
  if (typeof val === 'boolean') return `<span class="badge ${val ? 'b-get' : 'b-err'}">${val ? 'true' : 'false'}</span>`;
  if (typeof val === 'number') return `<code>${esc(val)}</code>`;
  if (typeof val === 'object') {
    const s = JSON.stringify(val);
    return `<code title="${esc(s)}">${esc(s.length > 72 ? s.slice(0, 72) + '...' : s)}</code>`;
  }
  const str = String(val);
  const low = str.toLowerCase();
  if (['active', 'completed', 'ok', 'done', 'open', 'enabled', 'pass', 'admin', 'approved'].includes(low)) {
    return `<span class="badge b-get">${esc(str)}</span>`;
  }
  if (['failed', 'error', 'deleted', 'blocked', 'suspended', 'rejected', 'critical', 'high'].includes(low)) {
    return `<span class="badge b-err">${esc(str)}</span>`;
  }
  if (['pending', 'warning', 'warn', 'medium', 'lead', 'delayed', 'in progress', 'doing', 'draft'].includes(low)) {
    return `<span class="badge b-warn">${esc(str)}</span>`;
  }
  return esc(str);
}

function renderStats(it, data) {
  if (!data || typeof data !== 'object' || Array.isArray(data)) {
    return `<div class="pad"><pre>${esc(JSON.stringify(data, null, 2))}</pre></div>`;
  }
  const scalars = [];
  const nestedArrays = [];
  for (const [k, v] of Object.entries(data)) {
    if (v === null || typeof v !== 'object') {
      scalars.push([k, v]);
    } else if (Array.isArray(v) && v.length > 0 && typeof v[0] === 'object') {
      nestedArrays.push([k, v]);
    }
  }
  let html = `<div class="pad"><div class="grid" style="margin-bottom:${nestedArrays.length ? '16px' : '0'}">${scalars.map(([k, v]) => {
    const valStr = typeof v === 'boolean' ? (v ? 'Yes' : 'No') : String(v ?? '--');
    const col = typeof v === 'boolean' ? (v ? 'color:var(--ok)' : 'color:var(--err)') : '';
    return `<div class="stat"><div class="label">${esc(humanize(k))}</div><div class="val" style="${col}">${esc(valStr)}</div></div>`;
  }).join('')}</div>`;
  for (const [k, rows] of nestedArrays) {
    const cols = Object.keys(rows[0]);
    html += `<div class="card" style="margin-bottom:12px"><div class="card-head"><span>${esc(humanize(k))}</span><span>${rows.length}</span></div>
      <div class="tbl-wrap"><table><thead><tr>${cols.map(c => `<th>${esc(humanize(c))}</th>`).join('')}</tr></thead>
      <tbody>${rows.map(r => `<tr>${cols.map(c => `<td>${formatCell(r[c])}</td>`).join('')}</tr>`).join('')}</tbody></table></div></div>`;
  }
  return html + '</div>';
}

function jumpToGroupImport(groupSlug) {
  const imp = (schema.items || []).find(x => x.groupSlug === groupSlug && x.type === 'import');
  if (!imp) return;
  const el = document.getElementById(`card-wrap-${cssId(imp.id)}`);
  if (el && !activeSub) {
    el.scrollIntoView({ behavior: 'smooth', block: 'start' });
  } else {
    openItem(imp.id);
  }
}
window.jumpToGroupImport = jumpToGroupImport;

function renderTable(it, st, isLog = false) {
  const rows = extractRows(st.result);
  if (!rows) {
    return renderDetail(st.result);
  }
  if (rows.length === 0) {
    return `<div class="pad muted">No records returned (0 rows).</div>`;
  }
  const sample = typeof rows[0] === 'object' && rows[0] !== null ? rows[0] : null;
  if (!sample) {
    return `<div class="tbl-wrap"><table><thead><tr><th>#</th><th>Value</th></tr></thead><tbody>${rows.map((v, i) => `<tr><td>${i + 1}</td><td>${formatCell(v)}</td></tr>`).join('')}</tbody></table></div>`;
  }

  const allCols = Object.keys(sample);
  const cols = (it.columns && it.columns.length)
    ? it.columns.filter(c => allCols.includes(c)).concat(allCols.filter(c => !it.columns.includes(c)))
    : allCols;

  const q = (st.search || '').trim().toLowerCase();
  let filtered = q ? rows.filter(r => cols.some(c => String(r[c] ?? '').toLowerCase().includes(q))) : rows.slice();

  if (st.sortCol) {
    const sc = st.sortCol;
    const dir = st.sortDir === 'desc' ? -1 : 1;
    filtered.sort((a, b) => {
      const av = a[sc], bv = b[sc];
      if (av === bv) return 0;
      if (av === null || av === undefined) return 1;
      if (bv === null || bv === undefined) return -1;
      if (typeof av === 'number' && typeof bv === 'number') return (av - bv) * dir;
      return String(av).localeCompare(String(bv)) * dir;
    });
  }

  const perPage = st.perPage || 25;
  const totalPages = Math.max(1, Math.ceil(filtered.length / perPage));
  const page = Math.min(Math.max(1, st.page || 1), totalPages);
  st.page = page;
  const slice = filtered.slice((page - 1) * perPage, page * perPage);
  const sid = `tbls_${cssId(it.id)}`;
  const hasGroupImport = !isLog && (schema.items || []).some(x => x.groupSlug === it.groupSlug && x.type === 'import');

  return `
    <div class="tbl-tools">
      <div class="row">
        <label for="${sid}" class="muted" style="font-size:12px">${isLog ? 'Filter log' : 'Filter'}</label>
        <input id="${sid}" name="${sid}" value="${esc(st.search || '')}" placeholder="Search ${rows.length} row(s)..." style="width:220px" oninput="tableSearch(${jsArg(it.id)}, this.value)">
        <span class="muted" style="font-size:12px">${filtered.length} of ${rows.length}</span>
      </div>
      <div class="row" style="gap:6px">
        ${hasGroupImport ? `<button class="btn sec sm" onclick="jumpToGroupImport(${jsArg(it.groupSlug)})">${svgIcon('upload', 12)}<span>Import CSV</span></button>` : ''}
        <button class="btn sec sm" onclick="exportCsv(${jsArg(it.id)})">${svgIcon('download', 12)}<span>Export CSV</span></button>
      </div>
    </div>
    <div class="tbl-wrap">
      <table>
        <thead><tr>${cols.map(c => {
          const arrow = st.sortCol === c ? svgIcon(st.sortDir === 'asc' ? 'chevron-up' : 'chevron-down', 12) : '';
          return `<th class="sortable" onclick="tableSort(${jsArg(it.id)}, ${jsArg(c)})"><span>${esc(humanize(c))}</span> ${arrow}</th>`;
        }).join('')}</tr></thead>
        <tbody>${slice.map(r => `<tr>${cols.map(c => `<td>${formatCell(r[c])}</td>`).join('')}</tr>`).join('')}</tbody>
      </table>
    </div>
    ${totalPages > 1 ? `<div class="pager">
      <span>Page ${page} of ${totalPages}</span>
      <div class="row">
        <button class="btn sec sm" ${page <= 1 ? 'disabled' : ''} onclick="tablePage(${jsArg(it.id)}, ${page - 1})">${svgIcon('arrow-left', 12)}<span>Prev</span></button>
        <button class="btn sec sm" ${page >= totalPages ? 'disabled' : ''} onclick="tablePage(${jsArg(it.id)}, ${page + 1})"><span>Next</span>${svgIcon('arrow-right', 12)}</button>
      </div>
    </div>` : ''}`;
}

function tableSearch(id, val) {
  const it = (schema.items || []).find(x => x.id === id);
  const st = stOf(id);
  st.search = val;
  st.page = 1;
  if (it) {
    renderItemCard(it);
    const el = document.getElementById(`tbls_${cssId(id)}`);
    if (el) { el.focus(); el.setSelectionRange(val.length, val.length); }
  }
}
window.tableSearch = tableSearch;

function tableSort(id, col) {
  const it = (schema.items || []).find(x => x.id === id);
  const st = stOf(id);
  if (st.sortCol === col) st.sortDir = st.sortDir === 'asc' ? 'desc' : 'asc';
  else { st.sortCol = col; st.sortDir = 'asc'; }
  if (it) renderItemCard(it);
}
window.tableSort = tableSort;

function tablePage(id, page) {
  const it = (schema.items || []).find(x => x.id === id);
  stOf(id).page = page;
  if (it) renderItemCard(it);
}
window.tablePage = tablePage;

function exportCsv(id) {
  const it = (schema.items || []).find(x => x.id === id);
  const rows = extractRows(stOf(id).result);
  if (!rows || !rows.length || typeof rows[0] !== 'object') return;
  const cols = Object.keys(rows[0]);
  // A cell that starts with = + - @ (or a tab or CR) is a formula to Excel and Sheets, run when the file is opened:
  // a leading ' makes it text. Plain numbers (-5, +3.2e4) stay numbers.
  const csvCell = v => {
    const s = String(v ?? '');
    return /^[\s]*[=+\-@]|^[\t\r]/.test(s) && !/^[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?$/.test(s) ? "'" + s : s;
  };
  const escCsv = v => '"' + csvCell(v).replace(/"/g, '""') + '"';
  const lines = [cols.map(escCsv).join(','), ...rows.map(r => cols.map(c => escCsv(typeof r[c] === 'object' && r[c] !== null ? JSON.stringify(r[c]) : r[c])).join(','))];
  const blob = new Blob([lines.join('\n')], { type: 'text/csv;charset=utf-8' });
  const a = document.createElement('a');
  a.href = URL.createObjectURL(blob);
  a.download = (it ? it.title.toLowerCase().replace(/[^a-z0-9]+/g, '-') : 'export') + '.csv';
  a.click();
  setTimeout(() => URL.revokeObjectURL(a.href), 1000);
}
window.exportCsv = exportCsv;

function renderChart(data) {
  let series = [];
  const rows = extractRows(data);
  if (rows && rows.length && typeof rows[0] === 'object') {
    const keys = Object.keys(rows[0]);
    const labelKey = keys.find(k => ['label', 'name', 'title', 'category', 'status', 'column', 'role', 'key'].includes(k.toLowerCase())) || keys[0];
    const valKey = keys.find(k => ['value', 'count', 'total', 'amount', 'points', 'score', 'pct'].includes(k.toLowerCase())) || keys.find(k => typeof rows[0][k] === 'number');
    if (valKey) {
      series = rows.map(r => ({ label: String(r[labelKey] ?? ''), value: Number(r[valKey] ?? 0), color: r.color || null }));
    }
  } else if (data && typeof data === 'object' && !Array.isArray(data)) {
    for (const [k, v] of Object.entries(data)) {
      if (typeof v === 'number') series.push({ label: humanize(k), value: v, color: null });
    }
  }
  if (!series.length) return renderDetail(data);
  const max = Math.max(1, ...series.map(s => Math.abs(s.value)));
  const total = series.reduce((a, s) => a + Math.max(0, s.value), 0);
  return `<div class="pad"><div class="bar-chart">${series.map(s => {
    const pct = Math.max(0, Math.min(100, (Math.abs(s.value) / max) * 100));
    const share = total > 0 ? ` (${Math.round((Math.max(0, s.value) / total) * 100)}%)` : '';
    const bg = s.color ? `background:${esc(s.color)}` : '';
    return `<div class="bar-row">
      <div style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap" title="${esc(s.label)}">${esc(s.label)}</div>
      <div class="bar-track"><div class="bar-fill" style="width:${pct}%;${bg}"></div></div>
      <div class="bar-val">${esc(s.value)}${share}</div>
    </div>`;
  }).join('')}</div></div>`;
}

function renderDetail(data) {
  if (data === null || data === undefined || typeof data !== 'object') {
    return `<div class="pad"><pre>${esc(String(data ?? 'null'))}</pre></div>`;
  }
  if (Array.isArray(data)) {
    return `<div class="pad"><pre>${esc(JSON.stringify(data, null, 2))}</pre></div>`;
  }
  const entries = Object.entries(data);
  if (!entries.length) return `<div class="pad muted">Empty object ({})</div>`;
  return `<div class="tbl-wrap"><table><tbody>${entries.map(([k, v]) => {
    const valHtml = (v !== null && typeof v === 'object')
      ? `<pre style="max-height:180px">${esc(JSON.stringify(v, null, 2))}</pre>`
      : formatCell(v);
    return `<tr><th style="width:220px">${esc(humanize(k))}</th><td>${valHtml}</td></tr>`;
  }).join('')}</tbody></table></div>`;
}

function renderTypedResult(it, st) {
  if (it.type === 'stats') return renderStats(it, st.result);
  if (it.type === 'table') return renderTable(it, st, false);
  if (it.type === 'log') return renderTable(it, st, true);
  if (it.type === 'chart') return renderChart(st.result);
  if (it.type === 'detail') return renderDetail(st.result);
  if (it.type === 'import') {
    const banner = `<div class="status-banner ok"><span style="display:inline-flex;align-items:center;gap:6px">${svgIcon('check', 14)}<span>${esc(it.title)} completed</span></span><code>HTTP ${st.status} / ${st.durationMs} ms</code></div>`;
    return `<div class="pad" style="padding-bottom:0">${banner}</div>${renderStats(it, st.result)}`;
  }

  const banner = `<div class="status-banner ok"><span style="display:inline-flex;align-items:center;gap:6px">${svgIcon('check', 14)}<span>${esc(it.title)} succeeded</span></span><code>HTTP ${st.status} / ${st.durationMs} ms</code></div>`;
  const rows = extractRows(st.result);
  const inner = rows ? renderTable(it, st, false)
    : (st.result !== null && typeof st.result === 'object' ? renderDetail(st.result) : `<pre>${esc(JSON.stringify(st.result, null, 2))}</pre>`);
  return `<div class="pad">${banner}</div>${inner}`;
}

async function boot(readHash = true) {
  const res = await adminApi('schema');
  if (!res.ok || !res.data || res.data.ok === false) {
    document.getElementById('admin-main').innerHTML = `<div class="card danger-card"><div class="pad" style="color:var(--err-text)">Failed to load Admin schema: ${esc((res.data && res.data.error) || ('HTTP ' + res.status))}</div></div>`;
    return;
  }
  schema = res.data;
  if (readHash && location.hash.length > 1) {
    const parts = location.hash.slice(1).split('/');
    const tab = decodeURIComponent(parts[0] || 'overview');
    const sub = parts[1] ? decodeURIComponent(parts.slice(1).join('/')) : null;
    if (tab === 'overview' || tab === 'rbac' || tab === 'docs' || (schema.groups || []).some(g => g.slug === tab)) {
      activeTab = tab;
      activeSub = sub;
    }
  }
  renderTopTabs();
  renderCurrentView();
}

boot(true);
</script>
</body>
</html>
HTML

      html.gsub("__BASE_JSON__", base_json)
          .gsub("__ADMIN_TITLE__", title_esc)
          .gsub("__ADMIN_PREFIX__", prefix_esc)
    end

    def render_login_html(request = nil)
      base_json = JSON.generate(@prefix).gsub("<", "\\u003c")
      title_esc = esc_html(@title)
      prefix_esc = esc_html(@prefix)
      studio_href = @studio_url.respond_to?(:call) ? @studio_url.call : @studio_url
      ext_svg = '<svg class="ico" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6"/><polyline points="15 3 21 3 21 9"/><line x1="10" y1="14" x2="21" y2="3"/></svg>'
      studio_link = if studio_href.is_a?(String) && !studio_href.empty?
                      %(<a class="pill" href="#{esc_html(studio_href)}"><span>Studio</span>#{ext_svg}</a>)
                    else
                      ""
                    end

      dev_accounts = request ? dev_admin_accounts(request) : []
      dev_picker_html = ""
      unless dev_accounts.empty?
        shield_svg = '<svg class="ico" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/></svg>'
        rows = dev_accounts.map do |acc|
          aid = esc_html(acc[Lyn::Auth.id_column] || acc["id"])
          aname = esc_html(acc["name"] || acc["email"] || "##{aid}")
          aemail = esc_html(acc["email"].to_s)
          arole = esc_html(acc["role"] || "admin")
          %(<button type="button" class="dev-acc" data-dev-id="#{aid}">) +
            %(<span class="dev-acc-info"><strong>#{aname}</strong>) +
            (aemail.empty? ? "" : %(<span class="dev-acc-mail">#{aemail}</span>)) +
            %(</span><span class="dev-acc-right"><span class="badge-admin">#{arole}</span><span class="dev-go">Sign In</span></span></button>)
        end.join
        dev_picker_html = %(<div class="dev-box"><div class="dev-head">#{shield_svg}<span>Localhost Dev — Quick Admin Sign-In</span></div><div class="dev-list">#{rows}</div></div>)
      end
      if request && developer_at_another_name?(request)
        dev_picker_html = %(<div class="dev-box"><p class="sub" style="margin:0">Quick sign-in without a password works only at ) +
                          %(<code>localhost</code>: open this page there, on the port <code>lynr serve</code> shows.</p></div>)
      end

      html = <<~'HTML'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Sign In — __ADMIN_TITLE__</title>
<script>(()=>{try{const t=localStorage.getItem('lyn_studio_theme')||(matchMedia('(prefers-color-scheme:light)').matches?'light':'dark');document.documentElement.dataset.theme=t;}catch{}})();</script>
<style>
  :root{--bg:#262626;--panel:#303030;--panel2:#3a3a3a;--code-bg:#1c1c1c;--border:#444444;--border-hover:#5c6385;--th-bg:rgba(255,255,255,.04);--text:#e6e6e6;--muted:#a6a6a6;--accent:#8892bf;--accent2:#4f5b93;--btn-text:#ffffff;--link:#99a7e0;--err:#f43f5e;--err-text:#fda4af;--tb-bg:#4f5b93;--tb-border:#353d66;--tb-text:#eef0fa;--tb-pill-bg:rgba(0,0,0,.22);--tb-pill-border:rgba(255,255,255,.22);--topbar-h:52px;color-scheme:dark}
  :root[data-theme="light"]{--bg:#f2f2f2;--panel:#ffffff;--panel2:#e6e8f2;--code-bg:#f7f7f7;--border:#cccccc;--border-hover:#8892bf;--th-bg:#eceef6;--text:#333333;--muted:#666666;--accent:#4f5b93;--accent2:#8892bf;--btn-text:#ffffff;--link:#336699;--err:#cc2244;--err-text:#b91c1c;--tb-bg:#8892bf;--tb-border:#4f5b93;--tb-text:#ffffff;--tb-pill-bg:rgba(53,61,102,.32);--tb-pill-border:rgba(255,255,255,.28);color-scheme:light}
  *{box-sizing:border-box}
  body{margin:0;background:var(--bg);color:var(--text);font:14px/1.55 "Fira Sans",ui-sans-serif,system-ui,-apple-system,sans-serif;min-height:100vh;display:flex;flex-direction:column}
  .ico{display:inline-block;vertical-align:middle;flex-shrink:0}
  .topbar{height:var(--topbar-h);background:var(--tb-bg);border-bottom:4px solid var(--tb-border);display:flex;align-items:center;justify-content:space-between;padding:0 14px;color:var(--tb-text);box-shadow:0 2px 6px rgba(0,0,0,.18)}
  .tb-left,.tb-right{display:flex;align-items:center;gap:8px}
  .tb-brand{display:flex;align-items:center;gap:7px;font-weight:700;font-size:15px;color:#ffffff}
  .php-mark{display:inline-flex;align-items:center;justify-content:center;padding:2px 12px 4px;border-radius:999px;background:#4f5b93;border:2px solid rgba(255,255,255,.8);color:#ffffff;font:italic 800 20px/1.05 ui-sans-serif,system-ui,sans-serif;letter-spacing:-.02em;text-shadow:0 1px 2px rgba(0,0,0,.35)}
  .icon-btn,.pill{height:28px;border-radius:3px;cursor:pointer;display:inline-flex;align-items:center;justify-content:center;gap:5px;background:var(--tb-pill-bg);border:1px solid var(--tb-pill-border);color:#ffffff;text-decoration:none;font-size:12px}
  .icon-btn{width:28px;padding:0}
  .pill{padding:0 10px}
  .icon-btn:hover,.pill:hover{background:rgba(0,0,0,.34)}
  .wrap{flex:1;display:flex;align-items:center;justify-content:center;padding:28px 16px}
  .card{width:100%;max-width:420px;background:var(--panel);border:1px solid var(--border);border-top:3px solid var(--accent);border-radius:3px;box-shadow:0 10px 28px rgba(0,0,0,.22);overflow:hidden}
  .card-head{padding:12px 18px;border-bottom:1px solid var(--border);background:var(--th-bg);display:flex;justify-content:space-between;align-items:center;font-size:12px;font-weight:700;letter-spacing:.05em;text-transform:uppercase;color:var(--muted)}
  .card-head-left{display:inline-flex;align-items:center;gap:6px}
  .pad{padding:20px 22px 22px}
  h1{margin:0 0 6px;font-size:19px;font-weight:600}
  .sub{margin:0 0 18px;font-size:13px;color:var(--muted)}
  .field{display:flex;flex-direction:column;gap:5px;margin-bottom:14px}
  label{font-size:12px;font-weight:600;color:var(--text)}
  .pw-wrap{position:relative;display:flex}
  input{width:100%;background:var(--code-bg);border:1px solid var(--border);color:var(--text);border-radius:3px;padding:9px 11px;font:13px ui-monospace,SFMono-Regular,Menlo,monospace}
  input:focus{outline:none;border-color:var(--accent)}
  .pw-toggle{position:absolute;right:6px;top:50%;transform:translateY(-50%);background:none;border:none;color:var(--muted);cursor:pointer;display:inline-flex;align-items:center;padding:4px 6px}
  .pw-toggle:hover{color:var(--text)}
  .btn{width:100%;background:var(--accent);color:var(--btn-text);border:none;padding:10px 14px;border-radius:3px;font:600 13px/1 "Fira Sans",ui-sans-serif,system-ui;cursor:pointer;margin-top:4px;display:inline-flex;align-items:center;justify-content:center;gap:7px}
  .btn:hover{filter:brightness(1.08)}
  .btn:disabled{opacity:.55;cursor:not-allowed}
  .err{display:none;padding:10px 12px;border-radius:3px;margin-bottom:14px;background:rgba(244,63,94,.14);border:1px solid rgba(244,63,94,.4);color:var(--err-text);font-size:13px}
  .err.show{display:block}
  .foot{margin-top:16px;padding-top:12px;border-top:1px solid var(--border);display:flex;justify-content:space-between;align-items:center;font-size:12px;color:var(--muted)}
  .dev-box{margin-top:16px;padding-top:14px;border-top:1px solid var(--border)}
  .dev-head{display:flex;align-items:center;gap:6px;font-size:11px;font-weight:700;text-transform:uppercase;letter-spacing:.05em;color:var(--muted);margin-bottom:8px}
  .dev-list{display:flex;flex-direction:column;gap:6px}
  .dev-acc{width:100%;display:flex;align-items:center;justify-content:space-between;gap:10px;padding:9px 11px;background:var(--code-bg);border:1px solid var(--border);border-radius:3px;color:var(--text);cursor:pointer;text-align:left;font:inherit}
  .dev-acc:hover{border-color:var(--accent);background:var(--panel2)}
  .dev-acc-info{display:flex;flex-direction:column;min-width:0}
  .dev-acc-info strong{font-size:13px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
  .dev-acc-mail{font:11px ui-monospace,SFMono-Regular,Menlo,monospace;color:var(--muted)}
  .dev-acc-right{display:inline-flex;align-items:center;gap:8px;flex-shrink:0}
  .badge-admin{padding:2px 6px;border-radius:3px;font:600 10px/1 ui-monospace,monospace;background:rgba(16,185,129,.15);color:#6ee7b7;text-transform:uppercase}
  :root[data-theme="light"] .badge-admin{color:#047857}
  .dev-go{font-size:12px;font-weight:600;color:var(--link)}
  a{color:var(--link);text-decoration:none;display:inline-flex;align-items:center;gap:4px}
  a:hover{text-decoration:underline}
</style>
</head>
<body>
<header class="topbar">
  <div class="tb-left">
    <div class="tb-brand"><span class="php-mark">lyn</span> __ADMIN_TITLE__</div>
  </div>
  <div class="tb-right">
    __STUDIO_LINK__
    <button class="icon-btn" id="toggle-theme" title="Switch theme" aria-label="Switch theme"></button>
    <a class="pill" href="/">
      <span>App</span>
      <svg class="ico" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6"/><polyline points="15 3 21 3 21 9"/><line x1="10" y1="14" x2="21" y2="3"/></svg>
    </a>
  </div>
</header>
<main class="wrap">
  <div class="card">
    <div class="card-head">
      <span class="card-head-left">
        <svg class="ico" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3" y="11" width="18" height="11" rx="2" ry="2"/><path d="M7 11V7a5 5 0 0 1 10 0v4"/></svg>
        <span>Admin Authentication</span>
      </span>
      <span>__ADMIN_PREFIX__</span>
    </div>
    <div class="pad">
      <h1>Sign in to __ADMIN_TITLE__</h1>
      <p class="sub">Enter your administrator credentials to access grouped endpoints and RPC actions.</p>
      <div id="login-error" class="err" role="alert"></div>
      <form id="admin-login-form" autocomplete="on">
        <div class="field">
          <label for="admin-email">Email or Username</label>
          <input id="admin-email" name="email" type="text" autocomplete="username" placeholder="admin@example.com" required autofocus>
        </div>
        <div class="field">
          <label for="admin-password">Password</label>
          <div class="pw-wrap">
            <input id="admin-password" name="password" type="password" autocomplete="current-password" placeholder="Password" required style="padding-right:38px">
            <button type="button" class="pw-toggle" id="pw-toggle" aria-label="Show password"></button>
          </div>
        </div>
        <button type="submit" class="btn" id="login-submit">
          <svg class="ico" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M15 3h4a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2h-4"/><polyline points="10 17 15 12 10 7"/><line x1="15" y1="12" x2="3" y2="12"/></svg>
          <span id="login-submit-text">Sign In</span>
        </button>
      </form>
      __DEV_PICKER__
      <div class="foot">
        <span>Protected by Lyn Admin</span>
        <a href="/">
          <svg class="ico" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><line x1="19" y1="12" x2="5" y2="12"/><polyline points="12 19 5 12 12 5"/></svg>
          <span>Back to App</span>
        </a>
      </div>
    </div>
  </div>
</main>
<script>
const BASE = __BASE_JSON__;
const SUN_SVG = '<svg class="ico" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="5"/><line x1="12" y1="1" x2="12" y2="3"/><line x1="12" y1="21" x2="12" y2="23"/><line x1="4.22" y1="4.22" x2="5.64" y2="5.64"/><line x1="18.36" y1="18.36" x2="19.78" y2="19.78"/><line x1="1" y1="12" x2="3" y2="12"/><line x1="21" y1="12" x2="23" y2="12"/><line x1="4.22" y1="19.78" x2="5.64" y2="18.36"/><line x1="18.36" y1="5.64" x2="19.78" y2="4.22"/></svg>';
const MOON_SVG = '<svg class="ico" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M21 12.79A9 9 0 1 1 11.21 3 7 7 0 0 0 21 12.79z"/></svg>';
const EYE_SVG = '<svg class="ico" width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M1 12s4-8 11-8 11 8 11 8-4 8-11 8-11-8-11-8z"/><circle cx="12" cy="12" r="3"/></svg>';
const EYEOFF_SVG = '<svg class="ico" width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M17.94 17.94A10.07 10.07 0 0 1 12 20c-7 0-11-8-11-8a18.45 18.45 0 0 1 5.06-5.94M9.9 4.24A9.12 9.12 0 0 1 12 4c7 0 11 8 11 8a18.5 18.5 0 0 1-2.16 3.19m-6.72-1.07a3 3 0 1 1-4.24-4.24"/><line x1="1" y1="1" x2="23" y2="23"/></svg>';

function syncThemeBtn() {
  const isLight = document.documentElement.dataset.theme === 'light';
  const btn = document.getElementById('toggle-theme');
  btn.innerHTML = isLight ? MOON_SVG : SUN_SVG;
  btn.title = isLight ? 'Switch to dark theme' : 'Switch to light theme';
}
document.getElementById('toggle-theme').onclick = () => {
  const next = document.documentElement.dataset.theme === 'light' ? 'dark' : 'light';
  document.documentElement.dataset.theme = next;
  try { localStorage.setItem('lyn_studio_theme', next); } catch {}
  syncThemeBtn();
};
syncThemeBtn();

const pwToggle = document.getElementById('pw-toggle');
pwToggle.innerHTML = EYE_SVG;
pwToggle.onclick = () => {
  const pw = document.getElementById('admin-password');
  const show = pw.type === 'password';
  pw.type = show ? 'text' : 'password';
  pwToggle.innerHTML = show ? EYEOFF_SVG : EYE_SVG;
  pwToggle.setAttribute('aria-label', show ? 'Hide password' : 'Show password');
};

document.getElementById('admin-login-form').onsubmit = async (e) => {
  e.preventDefault();
  const errEl = document.getElementById('login-error');
  const submitBtn = document.getElementById('login-submit');
  const submitText = document.getElementById('login-submit-text');
  errEl.classList.remove('show');
  submitBtn.disabled = true;
  submitText.textContent = 'Signing in...';
  try {
    const email = document.getElementById('admin-email').value.trim();
    const password = document.getElementById('admin-password').value;
    const res = await fetch(BASE + '/api/login', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-Lyn-Admin': '1' },
      body: JSON.stringify({ email, password })
    });
    const data = await res.json().catch(() => ({}));
    if (!res.ok || data.ok === false) {
      errEl.textContent = data.error || ('Sign-in failed (HTTP ' + res.status + ')');
      errEl.classList.add('show');
      return;
    }
    window.location.href = BASE;
  } catch (err) {
    errEl.textContent = err.message || 'Network error while signing in.';
    errEl.classList.add('show');
  } finally {
    submitBtn.disabled = false;
    submitText.textContent = 'Sign In';
  }
};

document.querySelectorAll('[data-dev-id]').forEach(btn => {
  btn.onclick = async () => {
    const errEl = document.getElementById('login-error');
    errEl.classList.remove('show');
    btn.disabled = true;
    try {
      const res = await fetch(BASE + '/api/dev-login', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-Lyn-Admin': '1' },
        body: JSON.stringify({ id: btn.dataset.devId })
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok || data.ok === false) {
        errEl.textContent = data.error || ('Quick sign-in failed (HTTP ' + res.status + ')');
        errEl.classList.add('show');
        return;
      }
      window.location.href = BASE;
    } catch (err) {
      errEl.textContent = err.message || 'Network error while signing in.';
      errEl.classList.add('show');
    } finally {
      btn.disabled = false;
    }
  };
});
</script>
</body>
</html>
HTML

      html.gsub("__BASE_JSON__", base_json)
          .gsub("__ADMIN_TITLE__", title_esc)
          .gsub("__ADMIN_PREFIX__", prefix_esc)
          .gsub("__STUDIO_LINK__", studio_link)
          .gsub("__DEV_PICKER__", dev_picker_html)
    end

    def render_forbidden_html(reason)
      base_json = JSON.generate(@prefix).gsub("<", "\\u003c")
      title_esc = esc_html(@title)
      reason_esc = esc_html(reason)
      <<~HTML
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Access Denied — #{title_esc}</title>
<script>(()=>{try{const t=localStorage.getItem('lyn_studio_theme')||(matchMedia('(prefers-color-scheme:light)').matches?'light':'dark');document.documentElement.dataset.theme=t;}catch{}})();</script>
<style>
  :root{--bg:#262626;--panel:#303030;--border:#444444;--text:#e6e6e6;--muted:#a6a6a6;--err:#f43f5e;--accent:#8892bf;color-scheme:dark}
  :root[data-theme="light"]{--bg:#f2f2f2;--panel:#ffffff;--border:#cccccc;--text:#333333;--muted:#666666;--err:#cc2244;--accent:#4f5b93;color-scheme:light}
  body{margin:0;background:var(--bg);color:var(--text);font:14px/1.55 "Fira Sans",ui-sans-serif,system-ui,sans-serif;min-height:100vh;display:flex;align-items:center;justify-content:center;padding:20px}
  .card{max-width:440px;width:100%;background:var(--panel);border:1px solid var(--border);border-top:3px solid var(--err);border-radius:3px;padding:22px}
  h1{margin:0 0 8px;font-size:19px;display:flex;align-items:center;gap:8px}
  p{margin:0 0 18px;color:var(--muted)}
  .row{display:flex;gap:10px;flex-wrap:wrap}
  .btn{background:var(--accent);color:#fff;border:none;padding:8px 14px;border-radius:3px;font:600 13px/1 inherit;cursor:pointer;text-decoration:none;display:inline-flex;align-items:center;gap:6px}
  .btn.sec{background:transparent;border:1px solid var(--border);color:var(--text)}
</style>
</head>
<body>
  <div class="card">
    <h1>
      <svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/><line x1="12" y1="8" x2="12" y2="12"/><line x1="12" y1="16" x2="12.01" y2="16"/></svg>
      <span>403 — Access Denied</span>
    </h1>
    <p>#{reason_esc}</p>
    <div class="row">
      <button class="btn" id="switch-account">Sign Out &amp; Switch Account</button>
      <a class="btn sec" href="/">Back to App</a>
    </div>
  </div>
<script>
document.getElementById('switch-account').onclick = async () => {
  await fetch(#{base_json} + '/api/logout', { method: 'POST', headers: { 'X-Lyn-Admin': '1' } });
  window.location.href = #{base_json};
};
</script>
</body>
</html>
      HTML
    end
  end
end
