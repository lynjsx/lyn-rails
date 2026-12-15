# frozen_string_literal: true

module TaskBoardStore
  @mutex = Mutex.new
  @seq = 4
  @tasks = [
    { "id" => 1, "title" => "Build Prism JSX compiler for .lynr", "column" => "done", "priority" => "high", "attachments" => [] },
    { "id" => 2, "title" => "Wire Railtie, ViewHelpers & LiveModel", "column" => "doing", "priority" => "high", "attachments" => [] },
    { "id" => 3, "title" => "Drag cards across columns with zero custom JS", "column" => "todo", "priority" => "medium", "attachments" => [] },
    { "id" => 4, "title" => "Test multipart uploads with live progress bar", "column" => "todo", "priority" => "low", "attachments" => [] }
  ]

  class << self
    def all
      @mutex.synchronize { @tasks.map(&:dup) }
    end

    def create(title, priority = "medium")
      @mutex.synchronize do
        @seq += 1
        item = { "id" => @seq, "title" => title, "column" => "todo", "priority" => priority, "attachments" => [] }
        @tasks << item
        Lyn::Live.notify("tasks", { "action" => "create", "id" => @seq })
        @tasks.map(&:dup)
      end
    end

    def move(id, column)
      @mutex.synchronize do
        item = @tasks.find { |t| t["id"] == id.to_i }
        item["column"] = column if item
        Lyn::Live.notify("tasks", { "action" => "move", "id" => id.to_i, "column" => column })
        @tasks.map(&:dup)
      end
    end

    def delete(id)
      @mutex.synchronize do
        @tasks.reject! { |t| t["id"] == id.to_i }
        Lyn::Live.notify("tasks", { "action" => "delete", "id" => id.to_i })
        @tasks.map(&:dup)
      end
    end

    def attach(id, meta)
      @mutex.synchronize do
        item = @tasks.find { |t| t["id"] == id.to_i }
        item["attachments"] << meta if item
        Lyn::Live.notify("tasks", { "action" => "attach", "id" => id.to_i })
        item&.dup
      end
    end
  end
end

Lyn::Live.channel("tasks") { |_user| true }
