# frozen_string_literal: true

module Lyn
  # Marks an HTTP endpoint (`route`), server function (RPC), or plain `.lynr` function for discovery
  # by the built-in `/_lyn/admin` console, with grouping and typed UI rendering.
  #
  #     admin group: "Users", type: Lyn::Admin::TABLE, title: "All Users"
  #     route "/api/admin/users"
  #     def list_admin_users(search = "")
  #       ...
  #     end
  #
  # Programmatic registration (for callables outside `.lynr` files) and group metadata:
  #
  #     Lyn::Admin.group("Users", icon: "users", order: 10, description: "Manage accounts and roles")
  #     Lyn::Admin.register("flush_cache", group: "System", type: Lyn::Admin::ACTION, danger: true) do
  #       Lyn::Cache.flush
  #     end
  class Admin
    TABLE  = "table"
    STATS  = "stats"
    FORM   = "form"
    ACTION = "action"
    LOG    = "log"
    DETAIL = "detail"
    CHART  = "chart"
    IMPORT = "import"
    CUSTOM = "custom"

    TYPES = [
      TABLE,
      STATS,
      FORM,
      ACTION,
      LOG,
      DETAIL,
      CHART,
      IMPORT,
      CUSTOM
    ].freeze

    attr_reader :group, :type, :title, :description, :icon, :order, :group_order,
                :ability, :fields, :columns, :confirm, :danger, :auto_load,
                :submit_label, :hidden

    def initialize(
      group: "General",
      type: ACTION,
      title: nil,
      description: "",
      icon: "",
      order: 100,
      group_order: nil,
      ability: nil,
      fields: {},
      columns: [],
      confirm: nil,
      danger: false,
      auto_load: nil,
      submit_label: nil,
      hidden: false
    )
      clean_group = group.to_s.strip
      @group = clean_group.empty? ? "General" : clean_group

      norm_type = type.to_s.strip.downcase
      unless TYPES.include?(norm_type)
        raise ArgumentError, "Invalid admin type '#{type}'. Expected one of: #{TYPES.join(', ')}"
      end
      @type = norm_type

      @title = title.nil? ? nil : title.to_s
      @description = description.to_s
      @icon = icon.to_s
      @order = order.to_i
      @group_order = group_order.nil? ? nil : group_order.to_i
      @ability = ability.nil? || ability.to_s.strip.empty? ? nil : ability.to_s.strip
      @fields = fields.is_a?(Hash) ? normalize_fields(fields) : {}
      @columns = Array(columns).map(&:to_s)
      @confirm = confirm.nil? || confirm.to_s.strip.empty? ? nil : confirm.to_s
      @danger = !!danger
      @auto_load = auto_load.nil? ? nil : !!auto_load
      @submit_label = submit_label.nil? ? nil : submit_label.to_s
      @hidden = !!hidden
    end

    @mutex = Mutex.new
    @groups = {}
    @registered = {}

    class << self
      # Configures display metadata (icon, tab order, description) for a group tab in `/_lyn/admin`.
      def group(name, icon: "", order: 100, description: "")
        clean = name.to_s.strip
        raise ArgumentError, "Admin group name cannot be empty" if clean.empty?

        @mutex.synchronize do
          @groups[clean.downcase] = {
            "name" => clean,
            "icon" => icon.to_s,
            "order" => order.to_i,
            "description" => description.to_s
          }
        end
      end

      # Programmatically registers any Ruby callable or block as an admin item in `/_lyn/admin`.
      def register(
        id,
        handler = nil,
        group: "General",
        type: ACTION,
        title: nil,
        description: "",
        icon: "",
        order: 100,
        group_order: nil,
        ability: nil,
        fields: {},
        columns: [],
        confirm: nil,
        danger: false,
        auto_load: nil,
        submit_label: nil,
        &block
      )
        clean_id = id.to_s.strip
        raise ArgumentError, "Admin item id cannot be empty" if clean_id.empty?

        fn = handler || block
        raise ArgumentError, "Admin.register requires a callable handler or block" unless fn.respond_to?(:call)

        meta = new(
          group: group,
          type: type,
          title: title,
          description: description,
          icon: icon,
          order: order,
          group_order: group_order,
          ability: ability,
          fields: fields,
          columns: columns,
          confirm: confirm,
          danger: danger,
          auto_load: auto_load,
          submit_label: submit_label
        )

        @mutex.synchronize do
          @registered[clean_id] = {
            id: clean_id,
            handler: fn,
            meta: meta
          }
        end
      end

      def groups
        @mutex.synchronize { @groups.transform_values(&:dup) }
      end

      def registered
        @mutex.synchronize { @registered.dup }
      end

      def reset!
        @mutex.synchronize do
          @groups = {}
          @registered = {}
        end
      end
      alias reset reset!

      # Whether a given renderer type auto-loads by default when it has no required inputs.
      def default_auto_load?(type)
        [TABLE, STATS, LOG, DETAIL, CHART].include?(type.to_s.downcase)
      end
    end

    private

    def normalize_fields(raw)
      raw.each_with_object({}) do |(k, v), out|
        out[k.to_s] = v.is_a?(Hash) ? v.transform_keys(&:to_s) : {}
      end
    end
  end
end
