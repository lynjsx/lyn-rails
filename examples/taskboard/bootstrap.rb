# frozen_string_literal: true

require "csv"
require "time"

module TaskBoardStore
  @mutex = Mutex.new
  @seq = 4
  @tasks = [
    { "id" => 1, "title" => "Build Prism JSX compiler for .lynr", "column" => "done", "priority" => "high", "attachments" => [] },
    { "id" => 2, "title" => "Wire Railtie, ViewHelpers & LiveModel", "column" => "doing", "priority" => "high", "attachments" => [] },
    { "id" => 3, "title" => "Drag cards across columns with zero custom JS", "column" => "todo", "priority" => "medium", "attachments" => [] },
    { "id" => 4, "title" => "Test multipart uploads with live progress bar", "column" => "todo", "priority" => "low", "attachments" => [] }
  ]
  @audit = [
    { "time" => Time.now.utc.iso8601, "level" => "info", "message" => "TaskBoard initialized with 4 starter tasks" }
  ]

  class << self
    def all
      @mutex.synchronize { @tasks.map(&:dup) }
    end

    def create(title, priority = "medium", column = "todo")
      @mutex.synchronize do
        @seq += 1
        item = { "id" => @seq, "title" => title, "column" => column, "priority" => priority, "attachments" => [] }
        @tasks << item
        record_audit_unlocked("info", "Created task ##{@seq}: #{title} (#{priority}/#{column})")
        Lyn::Live.notify("tasks", { "action" => "create", "id" => @seq })
        @tasks.map(&:dup)
      end
    end

    def move(id, column)
      @mutex.synchronize do
        item = @tasks.find { |t| t["id"] == id.to_i }
        if item
          item["column"] = column
          record_audit_unlocked("info", "Moved task ##{id.to_i} to #{column}")
        end
        Lyn::Live.notify("tasks", { "action" => "move", "id" => id.to_i, "column" => column })
        @tasks.map(&:dup)
      end
    end

    def delete(id)
      @mutex.synchronize do
        @tasks.reject! { |t| t["id"] == id.to_i }
        record_audit_unlocked("warn", "Deleted task ##{id.to_i}")
        Lyn::Live.notify("tasks", { "action" => "delete", "id" => id.to_i })
        @tasks.map(&:dup)
      end
    end

    def attach(id, meta)
      @mutex.synchronize do
        item = @tasks.find { |t| t["id"] == id.to_i }
        item["attachments"] << meta if item
        record_audit_unlocked("info", "Attached #{meta['filename']} to task ##{id.to_i}")
        Lyn::Live.notify("tasks", { "action" => "attach", "id" => id.to_i })
        item&.dup
      end
    end

    def clear_done!
      @mutex.synchronize do
        before = @tasks.length
        @tasks.reject! { |t| t["column"] == "done" }
        removed = before - @tasks.length
        record_audit_unlocked("warn", "Cleared #{removed} completed task(s)")
        Lyn::Live.notify("tasks", { "action" => "clear_done", "removed" => removed }) if removed > 0
        { "removed" => removed, "remaining" => @tasks.length }
      end
    end

    def import_csv(raw_csv, dry_run: false)
      text = raw_csv.to_s.sub(/\A\uFEFF/, "")
      rows = CSV.parse(text, headers: true)
      imported = []
      errors = []

      rows.each_with_index do |row, idx|
        line_no = idx + 2
        h = {}
        row.to_h.each { |k, v| h[k.to_s.strip.downcase] = v.to_s.strip }
        title = h["title"].to_s
        priority = h["priority"].to_s.empty? ? "medium" : h["priority"].downcase
        column = h["column"].to_s.empty? ? "todo" : h["column"].downcase

        if title.length < 2 || title.length > 120
          errors << { "row" => line_no, "error" => "title must be 2..120 characters" }
          next
        end
        unless %w[low medium high].include?(priority)
          errors << { "row" => line_no, "error" => "invalid priority '#{priority}' (expected low, medium, high)" }
          next
        end
        unless %w[todo doing done].include?(column)
          errors << { "row" => line_no, "error" => "invalid column '#{column}' (expected todo, doing, done)" }
          next
        end

        if dry_run
          imported << { "title" => title, "priority" => priority, "column" => column }
        else
          create(title, priority, column)
          imported << { "title" => title, "priority" => priority, "column" => column }
        end
      end

      record_audit_unlocked(
        "info",
        "CSV import (#{dry_run ? 'dry run' : 'committed'}): #{imported.length} ok, #{errors.length} error(s)"
      ) unless rows.empty?

      {
        "dry_run" => dry_run,
        "total_rows" => rows.length,
        "imported" => imported.length,
        "errors_count" => errors.length,
        "errors" => errors,
        "preview" => imported.first(25)
      }
    end

    def stats
      items = all
      {
        "total_tasks" => items.length,
        "todo" => items.count { |t| t["column"] == "todo" },
        "in_progress" => items.count { |t| t["column"] == "doing" },
        "completed" => items.count { |t| t["column"] == "done" },
        "high_priority" => items.count { |t| t["priority"] == "high" }
      }
    end

    def breakdown
      items = all
      [
        { "label" => "To Do", "value" => items.count { |t| t["column"] == "todo" } },
        { "label" => "In Progress", "value" => items.count { |t| t["column"] == "doing" } },
        { "label" => "Done", "value" => items.count { |t| t["column"] == "done" } }
      ]
    end

    def audit_log
      @mutex.synchronize { @audit.reverse.map(&:dup) }
    end

    private

    def record_audit_unlocked(level, message)
      @audit << { "time" => Time.now.utc.iso8601, "level" => level, "message" => message }
      @audit.shift if @audit.length > 200
    end
  end
end

module TaskBoardUsers
  @users = [
    {
      "id" => 1,
      "name" => "Ada Admin",
      "email" => "admin@taskboard.local",
      "role" => "admin",
      "password_hash" => Lyn::Auth.hash_password("admin123")
    },
    {
      "id" => 2,
      "name" => "Liam Lead",
      "email" => "lead@taskboard.local",
      "role" => "lead",
      "password_hash" => Lyn::Auth.hash_password("lead123")
    },
    {
      "id" => 3,
      "name" => "Vera Viewer",
      "email" => "viewer@taskboard.local",
      "role" => "viewer",
      "password_hash" => Lyn::Auth.hash_password("viewer123")
    }
  ]

  class << self
    def all
      @users.map(&:dup)
    end

    def public_directory
      @users.map { |u| { "id" => u["id"], "name" => u["name"], "email" => u["email"], "role" => u["role"] } }
    end
  end
end

module TaskBoardSetup
  def self.configure!
    Lyn::Live.channel("tasks") { |_user| true }

    Lyn::Auth.configure(users_provider: -> { TaskBoardUsers.all })

    Lyn::Admin.group("Overview", icon: "chart", order: 1, description: "Real-time board metrics and progress breakdown.")
    Lyn::Admin.group("Tasks", icon: "tasks", order: 2, description: "Browse, create, bulk-import CSV, and clean up board tasks.")
    Lyn::Admin.group("Users & Team", icon: "users", order: 3, description: "Team members and account directory.")
    Lyn::Admin.group("Operations", icon: "wrench", order: 4, description: "Audit log, system health, and board diagnostics.")

    Lyn::Admin.register(
      "clear_done_tasks",
      title: "Clear Completed Tasks",
      group: "Tasks",
      type: Lyn::Admin::ACTION,
      danger: true,
      confirm: "Permanently remove all tasks in the Done column?",
      description: "Deletes every card currently in the Done column and broadcasts a live board update."
    ) { TaskBoardStore.clear_done! }

    Lyn::Admin.register(
      "board_diagnostics",
      title: "Board Diagnostics",
      group: "Operations",
      type: Lyn::Admin::DETAIL,
      auto_load: true,
      description: "Runtime version, active live channels, and task store metrics."
    ) do
      {
        "framework" => "lyn-rails",
        "ruby_version" => RUBY_VERSION,
        "live_cursor" => Lyn::Live.cursor,
        "task_count" => TaskBoardStore.all.length,
        "team_members" => TaskBoardUsers.all.length
      }
    end

    Lyn::Permissions.define("tasks.create", label: "Create Tasks", category: "Tasks", description: "Create new cards on the TaskBoard.")
    Lyn::Permissions.define("tasks.delete", label: "Delete Tasks", category: "Tasks", description: "Remove cards or run bulk cleanup.")
    Lyn::Permissions.define("tasks.export", label: "Export & Import Tasks", category: "Tasks", description: "Export CSV tables and bulk import tasks.")
    Lyn::Permissions.define("board.manage", label: "Manage Board", category: "Board", description: "Access elevated board management controls.")
    Lyn::Permissions.define("analytics.view", label: "View Board Analytics", category: "Analytics", description: "View board KPI summary chips and metrics.")
    Lyn::Permissions.define("ops.audit", label: "View Audit Log", category: "Operations", description: "Inspect operational audit trail entries.")

    existing_roles = Lyn::Permissions.list_roles.each_with_object({}) { |r, h| h[r["slug"]] = r }
    admin_role = existing_roles["admin"] || Lyn::Permissions.create_role(
      "Administrator",
      slug: "admin",
      description: "Full wildcard access to every TaskBoard permission and Admin Console control.",
      permissions: ["*"],
      is_system: true
    )
    lead_role = existing_roles["lead"] || Lyn::Permissions.create_role(
      "Board Lead",
      slug: "lead",
      description: "Manage tasks, bulk delete, CSV export/import, and board analytics.",
      permissions: %w[tasks.create tasks.delete tasks.export board.manage analytics.view]
    )
    viewer_role = existing_roles["viewer"] || Lyn::Permissions.create_role(
      "Viewer",
      slug: "viewer",
      description: "Read-only analytics access on the board.",
      permissions: %w[analytics.view]
    )

    existing_groups = Lyn::Permissions.list_user_groups.each_with_object({}) { |g, h| h[g["slug"]] = g }
    unless existing_groups["core_admins"]
      Lyn::Permissions.create_user_group(
        "Core Admins",
        slug: "core_admins",
        description: "Platform administrators with unrestricted access.",
        role_ids: [admin_role["id"]],
        member_ids: [1]
      )
    end
    unless existing_groups["engineering_leads"]
      Lyn::Permissions.create_user_group(
        "Engineering Leads",
        slug: "engineering_leads",
        description: "Team leads managing daily board tasks and releases.",
        role_ids: [lead_role["id"]],
        member_ids: [2]
      )
    end
    unless existing_groups["board_viewers"]
      Lyn::Permissions.create_user_group(
        "Board Viewers",
        slug: "board_viewers",
        description: "Stakeholders with read-only board analytics visibility.",
        role_ids: [viewer_role["id"]],
        member_ids: [3]
      )
    end
  end
end

TaskBoardSetup.configure!
