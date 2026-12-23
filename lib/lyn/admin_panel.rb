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
require_relative "port_info"
require_relative "version"
require_relative "studio/mask"
require_relative "http/response"
require_relative "http/request"
require_relative "http/json_body"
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
    GUARD_HEADERS = %w[Host Origin Sec-Fetch-Site].freeze
    private_constant :GUARD_HEADERS
    MAX_LOGIN_ATTEMPTS = 10
    LOGIN_WINDOW_SECS = 60
    MAX_LOGIN_BUCKETS = 4096
    # Sign-in attempts to one account, from any address: guessing spread over many addresses stops here. An address
    # that has signed in to the account in the last KNOWN_ADDRESS_SECS isn't held up by it, so others can't lock the
    # account's owner out.
    MAX_ACCOUNT_FAILURES = 20
    ACCOUNT_WINDOW_SECS = 300
    KNOWN_ADDRESS_SECS = 30 * 86_400
    MAX_KNOWN_ADDRESSES = 4096
    # Roles that are administrators of the whole console
    ADMIN_ROLES = %w[admin super superadmin super_admin owner].freeze
    # The ability that lets someone who isn't one of those manage roles and groups, within their own permissions
    RBAC_ABILITY = "admin.rbac"

    @login_mutex = Mutex.new
    @login_buckets = {}
    @known_addresses = {}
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
        @login_mutex.synchronize do
          @login_buckets.clear
          @known_addresses.clear
        end
      end

      # [allowed, seconds to wait]. Counts the attempt, before the password is checked: requests sent at the same
      # moment can't all slip past the count.
      def check_login_rate_limit(ip)
        count_login("ip:#{Http::Request.network_key(ip)}", MAX_LOGIN_ATTEMPTS, LOGIN_WINDOW_SECS)
      end

      # ip: the address trying; one that has signed in to this account lately is not counted
      def check_account_rate_limit(identity, ip = nil)
        return [true, 0] if ip && known_address?(identity, ip)
        count_login(account_bucket(identity), MAX_ACCOUNT_FAILURES, ACCOUNT_WINDOW_SECS)
      end

      # Remembers that this address signed in to this account (for KNOWN_ADDRESS_SECS)
      def remember_address(identity, ip)
        key = known_key(identity, ip)
        now = Time.now.to_f
        @login_mutex.synchronize do
          @known_addresses.delete(key)
          if @known_addresses.size >= MAX_KNOWN_ADDRESSES
            @known_addresses.delete_if { |_, t| now - t > KNOWN_ADDRESS_SECS }
            # Still full: the oldest go (a hash keeps insertion order)
            @known_addresses.shift while @known_addresses.size >= MAX_KNOWN_ADDRESSES
          end
          @known_addresses[key] = now
        end
      end

      def known_address?(identity, ip)
        key = known_key(identity, ip)
        @login_mutex.synchronize do
          t = @known_addresses[key]
          !t.nil? && Time.now.to_f - t <= KNOWN_ADDRESS_SECS
        end
      end

      def known_key(identity, ip)
        "#{account_bucket(identity)}:#{Http::Request.network_key(ip)}"
      end
      private :known_key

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
      title: nil,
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
      @title = title.to_s.strip.empty? ? default_title : title.to_s.strip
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
      @prefix = clean == "/" || Http::Response.address(clean).nil? ? PREFIX : clean
      @rpc_path = rpc_path.to_s
      @studio_url = studio_url
    end

    # "<name> Admin" when lyn.json has a name, else "Lyn Admin"
    def default_title
      name = @project.config.respond_to?(:name) ? @project.config.name.to_s.strip : ""
      name.empty? ? "Lyn Admin" : "#{name} Admin"
    rescue StandardError
      "Lyn Admin"
    end
    private :default_title

    def handles?(path)
      path == @prefix || path.start_with?("#{@prefix}/")
    end

    def handle(request)
      @project.refresh! if @project.config.hot_reload
      sub = request.path.delete_prefix(@prefix)
      is_api = sub.start_with?("/api/")

      if (name = GUARD_HEADERS.find { |header| request.unreadable_header?(header) })
        return with_security_headers(Http::Response.json({ "ok" => false, "error" => "The #{name} header isn't readable text" }, status: 403))
      end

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
        res = begin
          case sub
          when "/api/login" then api_login(request)
          when "/api/dev-login" then api_dev_login(request)
          else api_logout(request)
          end
        rescue RpcError => e # a field of the wrong type
          Http::Response.json({ "ok" => false, "error" => Studio::Mask.message(e.message) }, status: e.status)
        end
        return with_security_headers(res)
      end

      # Hydrate active user (from admin session cookie, auth_resolver, or middleware)
      active_user = begin
        resolve_active_user(request)
      rescue StandardError => e
        # Not known who it is: nobody gets in, unless a guard or require_login: false decides, or the console has a
        # sign-in of its own (which then asks)
        return with_security_headers(accounts_unreachable(e, request, is_api)) unless @guard || @require_login == false || @authenticate || self.class.env_credentials?
        log_error(e, request)
        nil
      end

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

      attrs = describe_attributes(fn)

      finalize_item(
        id: id,
        kind: kind,
        fn_name: fn.name,
        admin_meta: admin_meta,
        title: title,
        description: desc,
        method_str: endpoint ? (endpoint.methods.first || "GET") : "POST",
        path: endpoint ? Project.address(endpoint.pattern) : nil,
        placeholders: placeholders,
        params: params,
        ability: auth_ability,
        attributes: attrs,
        source: source,
        discovery: discovery
      )
    end

    # The function's declarations as display strings, written as in a .lynr file
    def describe_attributes(fn)
      attrs = []
      if fn.auth
        attrs << (fn.auth.ability.nil? || fn.auth.ability.to_s.empty? ? "auth" : "auth #{fn.auth.ability.to_s.dump}")
      end
      attrs << "rate_limit max: #{fn.rate_limit.max}, per: #{fn.rate_limit.per}" if fn.rate_limit
      names = Array(fn.middleware).map { |m| m.to_s.match?(/\A[A-Z]/) ? m.to_s : ":#{m}" }
      attrs << "middleware #{names.join(', ')}" unless names.empty?
      if fn.admin && !fn.admin.meta.hidden
        attrs << "admin group: #{fn.admin.meta.group.dump}, type: #{fn.admin.meta.type.dump}"
      end
      Array(fn.permissions).each { |p| attrs << "permission #{p.key.to_s.dump}" }
      attrs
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
      # (never one that does something: Refresh would do it again)
      auto_load = Lyn::Admin.default_auto_load?(admin_meta.type) && (admin_meta.auto_load.nil? ? !has_required : admin_meta.auto_load)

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
          "valueType" => value_type(ruby_type),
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
          "valueType" => value_type(ruby_type),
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

    # The page converts form values by it: one of int float bool string array mixed
    def value_type(ruby_type)
      %w[int float bool string array].include?(ruby_type) ? ruby_type : "mixed"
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
      when "docs" then api_docs(request)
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
      Http::Response.json({ "ok" => false, "error" => Studio::Mask.message(e.message) }, status: 422)
    rescue AuthError, RpcError => e
      Http::Response.json({ "ok" => false, "error" => Studio::Mask.message(e.message) }, status: e.status)
    rescue StandardError => e
      log_error(e, request)
      msg = tells_errors?(request) ? Studio::Mask.message(e.message) : "Internal Server Error"
      Http::Response.json({ "ok" => false, "error" => msg }, status: 500)
    end

    # Whether an answer may say what failed: in development, to a visitor at this computer (as Http::App#tells_errors?)
    def tells_errors?(request)
      (@allow_loopback_dev || @project.config.debug?) && request.local_visitor?
    end

    def log_error(error, request)
      @project.config.error_logger&.call(error, request)
    rescue StandardError
      nil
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
      @allow_loopback_dev && !own_access_rule? && !should_require_login? && request.local_visitor?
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

      mode = access_configured? ? "guarded" : "dev-loopback"

      Http::Response.json({
        "ok" => true,
        "title" => @title,
        "prefix" => @prefix,
        "rpcPath" => @rpc_path,
        "studioUrl" => studio_href,
        "mode" => mode,
        "loggedIn" => logged_in,
        "loginAvailable" => has_auth_backend?,
        "user" => user_summary,
        "framework" => Lyn::PortInfo.framework(@project.config.extension),
        "features" => Lyn::PortInfo::ADMIN_FEATURES,
        "text" => Lyn::PortInfo.admin_text,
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

    # The Docs tab: sections of HTML with the tokens the page fills in (lib/lyn/admin-docs.json)
    def api_docs(request)
      unless %w[GET HEAD].include?(request.method)
        return Http::Response.json({ "ok" => false, "error" => "Method Not Allowed" }, status: 405, headers: { "allow" => "GET" })
      end
      Http::Response.json({ "ok" => true }.merge(Lyn::PortInfo.admin_docs))
    end

    def api_invoke(request, active_user)
      unless request.method == "POST"
        return Http::Response.json({ "ok" => false, "error" => "Method Not Allowed" }, status: 405, headers: { "allow" => "POST" })
      end

      body = Http::JsonBody.of(request, required: true)
      id = body.text("id")
      if id.empty?
        return Http::Response.json({ "ok" => false, "error" => "Specify an admin item id" }, status: 400)
      end
      args = body["args"] || {}
      raise RpcError.new("\"args\" must be an object", 422) unless args.is_a?(Hash)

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
          { "ok" => false, "status" => 422, "error" => Studio::Mask.message(e.message), "errors" => e.errors, "durationMs" => ms },
          status: 422
        )
      rescue RpcError => e
        ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000.0).round(2)
        body = { "ok" => false, "status" => e.status, "error" => Studio::Mask.message(e.message), "durationMs" => ms }
        body["data"] = e.data if e.data
        Http::Response.json(body, status: e.status)
      rescue StandardError => e
        ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000.0).round(2)
        log_error(e, request)
        msg = tells_errors?(request) ? Studio::Mask.message(e.message) : "Internal Server Error"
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
      skipped = nil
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
          # (a block's defaults can't be read: a gap before a value that was sent can't be filled in)
          skipped = name if val == :__missing__
          next if val == :__missing__
          raise RpcError.new("Send \"#{skipped}\" too: it comes before \"#{name}\"", 422) if skipped
          pos << val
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
      return method_not_allowed("GET") unless request.method == "GET"

      database_answers!
      Http::Response.json({
        "ok" => true,
        # Without a database what is saved lives in this process only: the page says so and saves nothing
        "dbAvailable" => Lyn::Permissions.db_available?,
        "permissions" => Lyn::Permissions.discover_in_project(@project),
        "roles" => Lyn::Permissions.list_roles,
        "groups" => Lyn::Permissions.list_user_groups,
        "users" => rbac_users
      })
    end

    # Raises what is wrong with the database: one that can't be asked isn't one without roles or accounts
    def database_answers!
      Lyn::Db.connection.query("SELECT 1 AS ok") if Lyn::Permissions.db_available?
    end

    def api_rbac_permissions(request, active_user)
      case request.method
      when "POST"
        body = Http::JsonBody.of(request, required: true)
        key = body.text("key")
        require_held!(request, active_user, key) unless key.empty?
        saved = Lyn::Permissions.save_custom_permission(
          key,
          label: body.text("label"),
          category: body.text("category"),
          description: body.text("description")
        )
        Http::Response.json({ "ok" => true, "permission" => saved })
      when "DELETE"
        key = deleted_fields(request, "key").text("key")
        return Http::Response.json({ "ok" => false, "error" => "Permission key is required" }, status: 400) if key.empty?

        require_held!(request, active_user, key) # it is taken out of every role
        Http::Response.json({ "ok" => true, "deleted" => Lyn::Permissions.delete_custom_permission(key) })
      else
        method_not_allowed("POST, DELETE")
      end
    end

    def api_rbac_roles(request, active_user)
      case request.method
      when "POST"
        body = Http::JsonBody.of(request, required: true)
        id = body.row_id
        fields = { slug: body.key?("slug") ? body.text("slug") : nil, description: body.text("description"), permissions: body.texts("permissions") }

        role = Lyn::Permissions.together do
          require_held!(request, active_user, fields[:permissions], id ? role_permissions([id]) : [])
          id ? Lyn::Permissions.update_role(id, name: body.text("name"), **fields) : Lyn::Permissions.create_role(body.text("name"), **fields)
        end
        Http::Response.json({ "ok" => true, "role" => Lyn::Permissions.get_role(role["id"]) })
      when "DELETE"
        id = deleted_fields(request, "id").row_id
        return Http::Response.json({ "ok" => false, "error" => "Role id is required" }, status: 400) if id.nil?

        require_held!(request, active_user, role_permissions([id]))
        Http::Response.json({ "ok" => true, "deleted" => Lyn::Permissions.delete_role(id) })
      else
        method_not_allowed("POST, DELETE")
      end
    end

    def api_rbac_groups(request, active_user)
      case request.method
      when "POST"
        body = Http::JsonBody.of(request, required: true)
        id = body.row_id
        fields = {
          slug: body.key?("slug") ? body.text("slug") : nil,
          description: body.text("description"),
          role_ids: body.row_ids("roleIds"),
          member_ids: body.texts("memberIds")
        }

        # A role that does not exist yet must not be given out: whoever created it later would hand it to these members
        group = Lyn::Permissions.together do
          Lyn::Permissions.require_roles(fields[:role_ids])
          require_held!(request, active_user, role_permissions(fields[:role_ids]), id ? group_permissions(id) : [])
          id ? Lyn::Permissions.update_user_group(id, name: body.text("name"), **fields) : Lyn::Permissions.create_user_group(body.text("name"), **fields)
        end
        Http::Response.json({ "ok" => true, "group" => Lyn::Permissions.get_user_group(group["id"]) })
      when "DELETE"
        id = deleted_fields(request, "id").row_id
        return Http::Response.json({ "ok" => false, "error" => "User group id is required" }, status: 400) if id.nil?

        require_held!(request, active_user, group_permissions(id))
        Http::Response.json({ "ok" => true, "deleted" => Lyn::Permissions.delete_user_group(id) })
      else
        method_not_allowed("POST, DELETE")
      end
    end

    def api_rbac_inspect(request)
      return method_not_allowed("GET") unless request.method == "GET"

      uid = request.query["userId"].to_s.strip
      return Http::Response.json({ "ok" => false, "error" => "Specify userId" }, status: 400) if uid.empty?

      database_answers!
      account = Lyn::Auth.account(id: uid)
      return Http::Response.json({ "ok" => false, "error" => "No account with the id #{uid[0, 100]}" }, status: 404) if account.nil?

      info = Lyn::Permissions.inspect_user(account)
      check_key = request.query["check"].to_s.strip
      unless check_key.empty?
        info["check"] = { "key" => check_key, "allowed" => Lyn::Permissions.allowed?(check_key, info["user"]) }
      end
      # Only what the list of users shows: the row can hold more than its password that is nobody's business here
      # (two-factor secrets, reset tokens)
      info["user"] = rbac_user(info["user"])
      Http::Response.json({ "ok" => true }.merge(info))
    end

    # What to delete: the body's fields or, without a body, the query's
    def deleted_fields(request, name)
      return Http::JsonBody.of(request) unless request.raw_body.b.strip.empty?
      Http::JsonBody.new({ name => request.query[name] })
    end

    def method_not_allowed(allowed)
      Http::Response.json({ "ok" => false, "error" => "Method Not Allowed" }, status: 405, headers: { "allow" => allowed })
    end

    def rbac_users
      Lyn::Auth.impersonatable_accounts(200).map { |row| rbac_user(row) }
    end

    def rbac_user(row)
      uid = (row[Lyn::Auth.id_column.to_s] || row["id"]).to_s
      {
        "id" => uid,
        "name" => (row["name"] || row["email"] || "##{uid}").to_s,
        "email" => row["email"].to_s,
        "role" => row["role"].to_s
      }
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

      unless @authenticate || self.class.env_credentials?
        begin
          users_table_there?
        rescue StandardError => e
          return accounts_unreachable(e, request, true)
        end
      end

      body = Http::JsonBody.of(request)
      identity = body.text(%w[email username login].find { |name| body.key?(name) } || "email")
      password = body["password"].to_s if body["password"].nil? || body["password"].is_a?(String) || body["password"].is_a?(Integer)
      raise RpcError.new("\"password\" must be text", 422) if password.nil?
      if identity.empty? || password.empty?
        return Http::Response.json({ "ok" => false, "error" => "Email/username and password are required." }, status: 422)
      end

      allowed, retry_in = self.class.check_account_rate_limit(identity, request.remote_ip)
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
      elsif Lyn::Auth.lists_users?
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
      self.class.remember_address(identity, request.remote_ip)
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

      body = Http::JsonBody.of(request)
      target_id = (body.id("id") || body.id("userId")).to_s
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
      rows = Lyn::Auth.provided_users(Lyn::Auth::EVERYONE)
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
      quick_login_offered? && request.local_visitor? && !request.from_this_machine? && has_db_users_table?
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

      Lyn::Auth.impersonatable_accounts(50, roles: %w[admin super superadmin super_admin owner])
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
    # Tokens that don't say how they were made are from before 0.11.1, which gave them to a tunnel's visitors too.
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
      elsif Lyn::Auth.lists_users?
        Lyn::Auth.provided_users(Lyn::Auth::EVERYONE).find do |r|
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
      access_refusal(request, is_api, active_user)
    rescue Db::Error => e
      accounts_unreachable(e, request, is_api)
    rescue RpcError, AuthError
      raise
    rescue StandardError => e # a guard or gate of the app's own that fails lets nobody in
      log_error(e, request)
      reason = "What decides who may use this console failed. The server's terminal or log has the reason."
      return Http::Response.json({ "ok" => false, "error" => reason }, status: 403) if is_api
      Http::Response.html(render_forbidden_html(reason), status: 403)
    end

    def access_refusal(request, is_api, active_user)
      if @guard
        unless @guard.call(request) == true
          return is_api ? Http::Response.json({ "ok" => false, "error" => "Forbidden" }, status: 403)
                        : Http::Response.html(render_forbidden_html("Your request was rejected by the configured admin guard."), status: 403)
        end
        return nil
      end

      # Without an answer nobody gets in, the developer included: "no accounts" would open the console
      needs_login = begin
        should_require_login?
      rescue StandardError => e
        return accounts_unreachable(e, request, is_api)
      end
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
    rescue StandardError => e # (its gate can't answer: this one is left out, the others are listed)
      log_error(e, Thread.current[:lyn_http_request])
      false
    end

    def should_require_login?
      return @require_login unless @require_login.nil?
      return true if @ability || @authenticate || self.class.env_credentials?

      users_table_there?
    end

    # Whether the app has accounts can't be told until its database answers
    def accounts_unreachable(error, request, is_api)
      log_error(error, request)
      reason = "The accounts can't be read (often because the database can't be reached), so Lyn can't check who may use this console. The server's terminal or log has the reason."
      return Http::Response.json({ "ok" => false, "error" => reason }, status: 503) if is_api
      Http::Response.html(render_forbidden_html(reason), status: 403)
    end

    def has_auth_backend?
      !@authenticate.nil? || self.class.env_credentials? || has_db_users_table? || Lyn::Auth.lists_users?
    end

    def has_db_users_table?
      users_table_there?
    rescue StandardError
      false
    end

    # As above, but a database that can't answer is an error, not "no"
    def users_table_there?
      Lyn::Db.connected? && Lyn::Db.connection.table_there?(Lyn::Auth.table_name)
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

    # -------------------------------------------------------------------------
    # Pages: the shared files in lib/lyn/ui (the same in every Lyn port), with their placeholders filled in one pass.
    # See lyn-php's docs/studio-api.md.

    def page_vars
      {
        "__BASE_JSON__" => Lyn::PortInfo.script_json(@prefix),
        "__ADMIN_TITLE__" => Lyn::PortInfo.html_escape(@title),
        "__ADMIN_PREFIX__" => Lyn::PortInfo.html_escape(@prefix)
      }
    end

    def render_page(file, extra = {})
      Lyn::PortInfo.fill(Lyn::PortInfo.ui_file(file), page_vars.merge(extra))
    end

    def render_html
      render_page("admin.html")
    end

    def studio_href
      Http::Response.address(@studio_url.respond_to?(:call) ? @studio_url.call : @studio_url)
    end

    def render_login_html(request = nil)
      accounts = (request ? dev_admin_accounts(request) : []).map do |acc|
        row = acc.transform_keys(&:to_s)
        id = row.key?(Lyn::Auth.id_column.to_s) ? row[Lyn::Auth.id_column.to_s] : row["id"]
        {
          "id" => id.to_s,
          "name" => row["name"].nil? ? nil : row["name"].to_s,
          "email" => row["email"].nil? ? nil : row["email"].to_s,
          "role" => row["role"].nil? ? nil : row["role"].to_s
        }
      end
      login = {
        "studioUrl" => studio_href,
        "devAccounts" => accounts
      }
      login["openAtLocalhost"] = true if request && developer_at_another_name?(request)
      render_page("admin-login.html", "__LOGIN_JSON__" => Lyn::PortInfo.script_json(login))
    end

    def render_forbidden_html(reason)
      render_page("admin-forbidden.html", "__REASON__" => Lyn::PortInfo.html_escape(reason))
    end
  end
end
