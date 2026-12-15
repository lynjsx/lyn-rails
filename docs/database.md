# Database, Query Builder, Models & Migrations

`Lyn::Db` ships a **zero-gem-dependency SQLite3 database layer** with a fluent Query Builder, lightweight `Model` base class (with automatic `live()` notifications), and SQL `Migrator` — plus pluggable native adapters for **ActiveRecord**, **SQLite3**, **PostgreSQL (`pg`)**, and **MySQL (`mysql2`)**.

## Lazy Registration vs Eager Connection

Always prefer `Lyn::Db.register` so requests that never hit the database pay **zero** connection or SQLite PRAGMA overhead, and keep `wal: true` opt-in (or set once during migration):

```ruby
# bootstrap.rb
Lyn::Db.register do
  Lyn::Db.connect(Lyn::Env.get("DB_PATH", "storage/app.sqlite3"), wal: true)
end

# Or inside Ruby on Rails — plug directly into ActiveRecord's connection pool!
Lyn::Db.register do
  Lyn::Db.connect(native: ActiveRecord::Base.connection)
end
```

### Multiple Named Connections

```ruby
Lyn::Db.connect("storage/main.sqlite3", name: :default)
Lyn::Db.connect("storage/analytics.sqlite3", name: :analytics)

events = Lyn::Db.table("page_views", connection: :analytics).limit(50).get
```

## Fluent Query Builder

```ruby
# Insert (returns new integer row id on SQLite)
id = Lyn::Db.table("tasks").insert(title: "Ship v0.2", col: "todo", priority: "high")

# Query with chained clauses
high = Lyn::Db.table("tasks")
  .select("id", "title", "col")
  .where("priority", "high")
  .where("col", "IN", ["todo", "doing"])
  .order_by("id", :desc)
  .limit(20)
  .offset(0)
  .get

first_task = Lyn::Db.table("tasks").where("id", id).first
total      = Lyn::Db.table("tasks").where("col", "done").count
has_open   = Lyn::Db.table("tasks").where("col", "!=", "done").exists?

# Update & Delete
Lyn::Db.table("tasks").where("id", id).update(col: "done")
Lyn::Db.table("tasks").where("id", id).delete
```

## Lightweight Models with Automatic `live()` Sync

Subclass `Lyn::Db::Model` and declare `live_channel` so every `.create`, `.update_by_id`, or `.destroy` broadcasts straight to browser `live()` subscribers:

```ruby
class Task < Lyn::Db::Model
  table_name "tasks"
  live_channel "tasks"
end

task = Task.create(title: "Build ORM", col: "todo", priority: "high")
Task.update_by_id(task["id"], col: "done")
Task.destroy(task["id"])
```

## Schema Migrations (`Lyn::Db::Migrator`)

Track applied migrations automatically in `_lyn_migrations`:

```ruby
migrator = Lyn::Db::Migrator.new
migrator.run([
  ["001_create_tasks", <<~SQL],
    CREATE TABLE tasks (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      title TEXT NOT NULL,
      col TEXT NOT NULL DEFAULT 'todo',
      priority TEXT NOT NULL DEFAULT 'medium'
    );
  SQL
  ["002_add_assignee", "ALTER TABLE tasks ADD COLUMN assignee TEXT DEFAULT 'Team';"]
])
```
