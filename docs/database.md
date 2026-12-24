# Database, Query Builder, Models & Migrations

`Lyn::Db` is the database layer that ships with lyn-ruby. It gives you:

- a **SQLite driver** that needs no gems (libsqlite3 in process through Fiddle, or the `sqlite3` program),
- a **query builder** that writes safe SQL for you (`Lyn::Db.table("posts").where(...).get`),
- a small **`Model` base class** that can tell open browser pages when data changes (`live_channel`),
- a **migrator** that creates and changes tables in order, once each,
- a way to plug in an existing **ActiveRecord** connection (and through it PostgreSQL or MySQL).

This page starts with an empty app and builds a small blog. You create a table, read and write rows,
wrap them in a model, show a paginated list, search it safely, and keep a list live in every open
browser tab. If a word is new to you, the [concepts](concepts.md) page has a glossary.

> **Who this is for:** you know basic Ruby, HTML and a little SQL (`SELECT`, `INSERT`, `WHERE`).
> You don't need to know Rails or ActiveRecord.

## Before you start: the built-in SQLite drivers

```ruby
db = Lyn::Db.connect("database/app.sqlite")             # :sqlite, in process (libsqlite3 through Fiddle)
db.driver                                                # => :sqlite
Lyn::Db.connect("database/app.sqlite", driver: :sqlite_cli) # the sqlite3 program, a process per query
```

The default driver opens libsqlite3 inside Ruby with Fiddle (no gem): values are bound with `sqlite3_bind_*`,
transactions are real, and a query costs microseconds. If Fiddle or libsqlite3 can't be loaded it falls back to the
`sqlite3` program, which gets values as hex literals (`CAST(X'..' AS TEXT)`), so no value can end its literal.

| Driver | Needs | Transactions | `":memory:"` |
| --- | --- | --- | --- |
| `:sqlite` | Fiddle (in Ruby; on Ruby 3.5+ under Bundler add `gem "fiddle"`) and libsqlite3 | `BEGIN IMMEDIATE` / savepoints, reads inside work | one database, kept |
| `:sqlite_cli` | the `sqlite3` program on `PATH` | writes collected, run as one script; reads inside raise | empty for each query |

```ruby
Lyn::Db::SqliteFfi.available?   # => true when the in-process driver can be used
ENV["LYN_SQLITE_LIB"] = "/opt/homebrew/opt/sqlite/lib/libsqlite3.dylib" # pick a libsqlite3
ENV["LYN_SQLITE_DRIVER"] = "cli" # force the sqlite3 program
```

Rows always come back as Ruby hashes with **string keys**: `post["title"]`, not `post[:title]`. A write waits up
to 5 seconds for another one to finish, then fails with `database is locked`.

## Lazy Registration vs Eager Connection

You tell Lyn where the database is in `app/boot.rb`, a Ruby file that runs once when the app starts.
`lynr new` writes that file and names it in `lyn.json`. (An app made before that adds the `"bootstrap"` line itself.)

An app with one SQLite database needs no code for it: `"database"` in `lyn.json` is the database Lyn uses when
`app/boot.rb` connects none, and it is opened on the first query:

```json
{
  "sources": ["ui"],
  "pages": "ui/pages",
  "cache": ".lyn-cache",
  "navigation": "spa",
  "public": "public",
  "bootstrap": "app/boot.rb",
  "database": "database/app.sqlite"
}
```

Register the connection in `app/boot.rb` when you want options for it (such as `wal: true`), another path, or
MySQL or PostgreSQL:

```ruby
# app/boot.rb
Lyn::Db.register do
  Lyn::Db.connect(File.expand_path("../database/app.sqlite", __dir__), wal: true)
end
```

What this does:

- `Lyn::Db.register { ... }` stores the block but **doesn't run it yet**. The block runs the first time
  some code needs the database, so requests that never touch the database pay nothing. This is called
  *lazy* registration.
- `Lyn::Db.connect(path)` on its own would connect right away (*eager*). Inside `register` it runs only
  when needed.
- `File.expand_path("../database/app.sqlite", __dir__)` builds a path relative to `app/boot.rb`, not
  relative to the folder you started the server from. A plain `"database/app.sqlite"` works only if you
  always start the server from the app folder.
- The `database/` folder is created for you if it doesn't exist.
- `wal: true` turns on SQLite's *write-ahead log* (WAL) mode once, before the first query. In WAL mode,
  pages can keep reading while another request writes. SQLite then keeps two extra files next to the
  database (`app.sqlite-wal` and `app.sqlite-shm`). If you back up by copying files, copy all three.
- To put a backup in the place of a SQLite database, stop the app first, or rename the copy over the file
  (`mv copy.sqlite app.sqlite`; don't copy into it, and don't bring a `-wal` file along). A running app sees within a second that
  the file is another one, opens it, and says so in the log. Lyn's own tables are made again when they aren't in the copy.

Prefer `Lyn::Db.register` so requests that never hit the database pay **zero** connection or SQLite
PRAGMA overhead, and keep `wal: true` opt-in.

You can read the path from an environment variable (see [getting started](getting-started.md) for `.env`):

```ruby
# app/boot.rb
Lyn::Env.load(File.expand_path("../.env", __dir__))

Lyn::Db.register do
  Lyn::Db.connect(File.expand_path(Lyn::Env.get("DB_PATH", "database/app.sqlite"), File.expand_path("..", __dir__)), wal: true)
end
```

> `lynr check` and `lynr serve` both load `app/boot.rb`. Any environment variable it requires
> (`Lyn::Env.require!`) must be set when you run them, in CI too.

### Multiple Named Connections

An app can talk to more than one database. Give each connection a name, and pass the same name to
`connect` inside the block:

```ruby
# app/boot.rb
Lyn::Db.register do
  Lyn::Db.connect(File.expand_path("../database/main.sqlite", __dir__))
end

Lyn::Db.register(:analytics) do
  Lyn::Db.connect(File.expand_path("../database/analytics.sqlite", __dir__), name: :analytics)
end
```

Pick the connection with `connection:`:

```ruby
events = Lyn::Db.table("page_views", connection: :analytics).limit(50).get
```

> **Watch out:** `connect` saves the connection under `name:`, which defaults to `:default`. If the
> `:analytics` block calls `Lyn::Db.connect(path)` without `name: :analytics`, it also replaces your
> `:default` connection, and later queries go to the wrong file.

### Using ActiveRecord or another native driver

Inside a Rails app you already have a database connection. Hand it to Lyn with `native:`:

```ruby
# config/initializers/lyn.rb
Lyn::Db.register do
  Lyn::Db.connect(native: ActiveRecord::Base.connection)
end
```

`Lyn::Db.table(...)` then runs through ActiveRecord, so it works with whatever database Rails uses
(SQLite, PostgreSQL, MySQL/MariaDB). Values are quoted by ActiveRecord's own adapter, which knows the
rules of each database.

`native:` accepts:

- an **ActiveRecord connection adapter** (anything with `exec_query`), or
- an object with **`execute(sql, params)`** that returns rows as hashes, for example
  `SQLite3::Database.new(path, results_as_hash: true)` from the `sqlite3` gem. The query builder writes
  `?` placeholders, so the driver must understand `?`.

A raw `PG::Connection` or `Mysql2::Client` doesn't have that `execute` method. Use them through
ActiveRecord.

Differences on a native connection:

- `insert` returns the new id on ActiveRecord connections and the `sqlite3` gem, and `true` on a driver that
  can't say (there `Model.create` returns the attributes it was given).
- In a Rails app, keep using your ActiveRecord models. See [Rails integration](rails-integration.md) for
  `Lyn::Rails::LiveModel`, which sends live updates from ActiveRecord.
- `transaction { }` uses the native driver's transaction (ActiveRecord's, for an adapter).
- The block passed to `register` runs once, so every request shares the connection object it returned.

## Schema Migrations

```bash
lynr make:migration create_posts      # database/migrations/2026_12_18_101530_create_posts.rb
lynr migrate                          # run the ones this database hasn't had, as one batch
lynr migrate:status
lynr migrate:rollback --steps 1       # undo the last batch
```

```ruby
# database/migrations/2026_12_18_101530_create_posts.rb
Lyn::Db.migration do
  up do |schema, db|
    schema.create("users") do |t|
      t.id
      t.string("name", 80)
      t.string("email").unique.nullable
      t.string("avatar_key").nullable
    end
    schema.create("posts") do |t|
      t.id
      t.string("title", 140)
      t.text("body").default("")
      t.string("status", 20).default("draft")
      t.string("author", 80).default("anonymous")
      t.timestamps                                            # created_at, updated_at
      t.index("author", "status")
    end
    schema.create("comments") do |t|
      t.id
      t.foreign_id("post_id").constrained.cascade_on_delete   # references posts (id)
      t.text("body")
    end
  end

  down { |schema| %w[comments posts users].each { |name| schema.drop(name) } }
end
```

```ruby
# Columns: string(name, length) text integer big_integer float decimal(name, 10, 2) boolean date datetime json foreign_id
# Modifiers: .nullable .default(value) .default(:now) .unique .index .references("users", "id") .on_delete("set null")
schema.table("posts") { |t| t.string("color").nullable; t.drop_column("author") }
schema.rename("posts", "articles")
schema.drop_if_exists("articles")
schema.table?("posts")             # => true
schema.column?("posts", "title")   # => true
schema.raw("CREATE VIEW recent AS SELECT * FROM posts ORDER BY id DESC LIMIT 10")
```

The builder writes the SQL of the connection's database (SQLite, PostgreSQL, MySQL/MariaDB). A migration and its
record commit together; never edit one that already ran somewhere, add a new one.

```sql
-- database/migrations/2026_12_18_101600_add_author.sql: plain SQL works too (lynr make:migration add_author --sql)
ALTER TABLE posts ADD COLUMN author TEXT NOT NULL DEFAULT 'anonymous';
-- down
ALTER TABLE posts DROP COLUMN author;
```

```ruby
# From Ruby: a folder, or a list of [name, SQL or callable]
Lyn::Db::Migrator.new.run_dir("database/migrations")                          # => ["2026_12_18_101530_create_posts", ...]
Lyn::Db::Migrator.new(Lyn::Db.connection(:analytics)).run([["001_hits", "CREATE TABLE hits (url TEXT);"]])
```

SQLite checks `REFERENCES` only on a connection that asks for it:
`Lyn::Db.connect("database/app.sqlite", foreign_keys: true)`.

## Fluent Query Builder

A **query builder** is a set of Ruby methods that write SQL for you. You chain calls like
`.where(...).order_by(...).limit(...)`, and `.get` runs the query.

Why not write SQL strings yourself? Because of **SQL injection**. If you paste user input into SQL, a
user can type SQL instead of a value:

```ruby
# DON'T: someone searching for  x' OR '1'='1  gets every row
Lyn::Db.connection.query("SELECT * FROM posts WHERE title = '#{params["title"]}'")
```

The query builder never pastes your values into the SQL you write. It writes a `?` *placeholder* for each
value and keeps the values in a separate list. These are called **bound parameters**. When the query
runs, each value is quoted safely, so it can only ever be a value, never SQL. The same input through
the builder:

```ruby
Lyn::Db.table("posts").where("title", "x' OR '1'='1").get
# => []   (no post has that exact title)
```

Column and table names are cleaned too (anything other than letters, digits and `_` is removed), and
`order_by` only accepts `:asc` or `:desc`.

### Insert, read, update, delete

Save this as a script in your app and run it after the migrations (`ruby script/try_db.rb`):

```ruby
# script/try_db.rb
require "lyn_ruby"
require_relative "../app/boot"

posts = Lyn::Db.table("posts")

# INSERT: returns the new row's id (on the built-in SQLite driver)
id = posts.insert(title: "Hello Lyn", body: "My first post", status: "published", author: "ada")
p id

Lyn::Db.table("posts").insert(title: "Draft ideas", author: "ada")
Lyn::Db.table("posts").insert(title: "Caching 101", body: "Remember things", status: "published", author: "grace")

# SELECT one row
p Lyn::Db.table("posts").where("id", id).first

# SELECT many rows, only some columns
p Lyn::Db.table("posts")
    .select("id", "title")
    .where("status", "published")
    .order_by("id", :desc)
    .get

# COUNT and EXISTS
p Lyn::Db.table("posts").count
p Lyn::Db.table("posts").where("status", "draft").count
p Lyn::Db.table("posts").where("author", "linus").exists?

# UPDATE
Lyn::Db.table("posts").where("title", "Draft ideas").update(status: "published", title: "Ideas, finished")
p Lyn::Db.table("posts").where("status", "published").count

# DELETE
Lyn::Db.table("posts").where("title", "Ideas, finished").delete
p Lyn::Db.table("posts").count

# Nothing found => nil
p Lyn::Db.table("posts").where("id", 999).first
```

Output on a fresh database:

```text
1
{"id" => 1, "title" => "Hello Lyn", "body" => "My first post", "status" => "published", "created_at" => "2026-12-16 04:32:12", "author" => "ada"}
[{"id" => 3, "title" => "Caching 101"}, {"id" => 1, "title" => "Hello Lyn"}]
3
1
false
3
2
nil
```

Notice:

- Columns you leave out get their `DEFAULT` from the migration (`status` became `"draft"`, `created_at`
  was filled in).
- `first` returns one hash or `nil`. `get` always returns an array, maybe empty.
- Start each question with a new `Lyn::Db.table(...)`. A query object keeps its `where`s, so reusing
  `posts` for a second question would mix the conditions together.
- `update` and `delete` without a `where` change **every row** in the table.

### What the builder sends

This chain:

```ruby
Lyn::Db.table("posts")
  .select("id", "title")
  .where("status", "published")
  .where("author", "IN", ["ada", "grace"])
  .order_by("id", :desc)
  .limit(10)
  .offset(0)
  .get
```

becomes this SQL, with the values `["published", "ada", "grace"]` bound to the `?`s:

```sql
SELECT "id", "title" FROM "posts" WHERE "status" = ? AND "author" IN (?, ?) ORDER BY "id" DESC LIMIT 10 OFFSET 0
```

The in-process driver binds each value to its `?`; the `sqlite3` program gets it as a hex literal; a native
connection's adapter quotes it. Either way, a value can't change the shape of the query.

### Query builder reference

| Method | What it does |
| --- | --- |
| `Lyn::Db.table(name, connection: :default)` | Start a query on a table. |
| `.select("col", ...)` | Pick columns. Default is `*` (all). Also `"posts.*"`, `"users.name AS author"`, `"COUNT(*) AS n"`. |
| `.where(col, value)` | `col = value`. Several `where`s are joined with `AND`. |
| `.where(col, op, value)` | `op` is one of `=`, `!=`, `<>`, `<`, `<=`, `>`, `>=`, `LIKE`, `NOT LIKE`, `IN`, `NOT IN` (any case). `IN` takes an array. |
| `.where("a" => 1, "b" => [2, 3])` | Several conditions at once. |
| `.where { \|q\| ... }` / `.or_where(...)` | A group in parentheses / a condition joined with `OR`. |
| `.where_in` / `.where_not_in` / `.where_null` / `.where_not_null` | Lists and `NULL` (also `.or_where_null`). |
| `.join(table, left, op, right)` / `.left_join(...)` | Rows of another table. |
| `.group_by(col)` / `.having("COUNT(*)", ">", 1)` | Groups, and a condition on them. |
| `.order_by(col, :asc / :desc)` | Sort. Call it again to add a second sort column. |
| `.limit(n)` / `.offset(n)` | Take `n` rows / skip `n` rows. |
| `.get` | Run the query, return an array of hashes. |
| `.first` | Run with `LIMIT 1`, return a hash or `nil`. |
| `.count` | Return the number of matching rows (an Integer). |
| `.exists?` | `true` if `count > 0`. |
| `.sum(col)` / `.avg` / `.min` / `.max` | One number over the matching rows. |
| `.pluck(col)` / `.pluck(col, key: "id")` | The values of one column / a hash of id => value. |
| `.insert(hash)` | Insert one row. Returns the new id, or `true` when the database doesn't give one. `false` when SQLite left the row out (a trigger with `RAISE(IGNORE)`). |
| `.upsert(rows, unique_by:, update:)` | Insert, or update the rows whose `unique_by` columns are taken. |
| `.update(hash)` / `.delete` | Change / delete the matching rows. After a `join`, `group_by`, `having`, `limit` or `offset` they raise. |
| `.update_count(hash)` / `.delete_count` | The same, and return how many rows changed: 0 also when a trigger left the row out, `nil` when the connection can't say. |
| `.lock_for_update` | In a transaction: nobody else changes these rows until it ends. |
| `.to_sql` | `[sql, params]`, to look at. |

```ruby
# Drafts by Ada or Ben, newest first, with the author's name
Lyn::Db.table("posts")
  .join("users", "users.id", "=", "posts.user_id")
  .select("posts.id", "posts.title", "users.name AS author")
  .where("posts.status", "draft")
  .where { |q| q.where("users.name", "Ada").or_where("users.name", "Ben") }
  .order_by("posts.id", :desc)
  .get

# Posts per status, only where there are more than 10
Lyn::Db.table("posts").select("status", "COUNT(*) AS n").group_by("status").having("COUNT(*)", ">", 10).get

Lyn::Db.table("users").pluck("name", key: "id")   # => {1 => "Ada", 2 => "Ben"}

# One row per key, also when two requests write it at once ("key" has a unique index)
Lyn::Db.table("settings").upsert({ "key" => "theme", "value" => "dark" }, unique_by: "key")

db = Lyn::Db.connection
db.transaction do
  account = db.table("accounts").where("id", 7).lock_for_update.first
  db.table("accounts").where("id", 7).update("balance" => account["balance"] - 100)
end
```

- `where("avatar_key", nil)` (or `where("avatar_key", "=", nil)`) writes `"avatar_key" IS NULL`;
  `where("avatar_key", "!=", nil)` writes `IS NOT NULL`.
- An operator that isn't in the list above raises `Lyn::Db::Error`.

For anything else, write the SQL yourself, still with `?` placeholders.

### Raw SQL and transactions

`Lyn::Db.connection` (or `Lyn::Db.connection(:analytics)`) gives you the connection object:

```ruby
# script/try_raw.rb
require "lyn_ruby"
require_relative "../app/boot"

db = Lyn::Db.connection

p db.query("SELECT author, COUNT(*) AS n FROM posts GROUP BY author ORDER BY author")
p db.query_one("SELECT title FROM posts WHERE id = ?", [1])

Lyn::Db.table("users").insert(name: "Ada")
p Lyn::Db.table("users").where("avatar_key", nil).count
p db.query("SELECT COUNT(*) AS n FROM users WHERE avatar_key IS NULL")

p db.execute("UPDATE posts SET status = ? WHERE author = ?", ["archived", "grace"])
p Lyn::Db.table("posts").where("title", "x' OR '1'='1").get

begin
  db.query("SELECT * FROM nope")
rescue Lyn::Db::Error => e
  puts e.message
end
```

Output, run after `script/try_db.rb`:

```text
[{"author" => "ada", "n" => 1}, {"author" => "grace", "n" => 1}]
{"title" => "Hello Lyn"}
0
[{"n" => 1}]
true
[]
SQLite error: no such table: nope (SQL: SELECT * FROM nope)
```

- `query(sql, params)` returns an array of hashes. `query_one` returns the first hash or `nil`.
  `execute` returns `true` and is for statements that don't return rows.
- Each `?` takes the next value from the array. Too few values raises `Lyn::Db::Error`.
- `where("avatar_key", nil)` and the hand-written `IS NULL` query find the same user.
- On the built-in SQLite driver, a NUL byte inside a string, or `Float::NAN`/`Float::INFINITY`, raises
  `Lyn::Db::Error` instead of being sent.
- SQL errors raise `Lyn::Db::Error` with SQLite's message and the SQL.

```ruby
db.transaction do
  id = db.table("posts").insert("title" => "Draft")   # the new id, also inside the transaction
  db.query_one("SELECT title FROM posts WHERE id = ?", [id]) # reads see the transaction's writes
  db.transaction { db.execute("DELETE FROM posts"); raise "undo" } rescue nil # a savepoint: only this is undone
end
```

On the in-process driver (and native ones) this is a real transaction; if the block raises, nothing is written.
On `:sqlite_cli` the writes are collected and run as one `BEGIN IMMEDIATE ... COMMIT` script, a read inside raises
and `insert` returns `true` instead of the id.

A transaction belongs to the thread that opened it. Writes made by other threads meanwhile (other requests, or a thread
started inside the block) are not part of it.

Transactions nest. A nested `db.transaction` is a savepoint on native drivers that take `requires_new:`
(ActiveRecord); on the built-in driver, a nested block that raises drops only its own writes when the outer block
rescues the error. `db.transaction_level` is 0 outside a transaction and 2 inside a nested one, and
`db.in_transaction?` is also true inside a transaction begun on the native connection directly
(`ActiveRecord::Base.transaction`).

`db.after_commit { ... }` runs its block once the transaction it is called in has committed, and drops it if that
transaction (or the nested one it was called in) rolls back. Outside a transaction it runs at once. Model live
notifications are sent this way. Inside a transaction begun on an ActiveRecord connection directly, ActiveRecord
7.2+ runs the block after its COMMIT; other drivers can't say when such a transaction commits, so the block waits
until it has ended (either way) and runs on the next `after_commit`, or when you call `db.flush_deferred`.

## Lightweight Models with Automatic `live()` Sync

A **model** is a Ruby class that stands for one table. It's where you put the code that belongs to that
data: how to create it, which checks to run, which queries you use often. Subclass `Lyn::Db::Model`:

```ruby
# app/models/post.rb
class Post < Lyn::Db::Model
  table_name "posts"
  live_channel "posts"
  # Columns create / update_by_id may set. Without fillable (or guarded) they raise: mass assignment is closed
  # by default, so a form field named "role" can't write a column you didn't mean to expose.
  fillable :title, :body, :author, :status

  PER_PAGE = 10

  # Validate, then insert. Raises Lyn::ValidationError (HTTP 422) on bad input.
  def self.publish!(title:, body:, author:)
    errors = {}
    errors["title"] = ["is required"] if title.to_s.strip.empty?
    errors["title"] = ["must be at most 120 characters"] if title.to_s.length > 120
    raise Lyn::ValidationError.new(errors) unless errors.empty?

    create(title: title.strip, body: body.to_s, author: author.to_s, status: "published")
  end

  # "Has many" by hand: all posts written by one author
  def self.by_author(author)
    where("author", author).order_by("id", :desc).get
  end

  def self.published_page(page)
    page = [page.to_i, 1].max
    where("status", "published")
      .order_by("id", :desc)
      .limit(PER_PAGE)
      .offset((page - 1) * PER_PAGE)
      .get
  end

  def self.published_count
    where("status", "published").count
  end
end
```

```ruby
# app/models/user.rb
class User < Lyn::Db::Model
  fillable :name, :email, :avatar_key
end
```

Load the models from `app/boot.rb` so pages and endpoints can use them:

```ruby
# app/boot.rb
Lyn::Db.register do
  Lyn::Db.connect(File.expand_path("../database/app.sqlite", __dir__), wal: true)
end

require_relative "models/post"
require_relative "models/user"
```

### What a model gives you

Every method is a **class method**, and every row is a plain hash. There are no `post.title` objects.

| Method | What it does |
| --- | --- |
| `table_name "posts"` | Set the table. Without it: the lowercased class name plus `s`. `User` → `users`, but `BlogPost` → `blogposts`. |
| `fillable :a, :b` / `guarded :role` / `guarded` | Columns `create` and `update_by_id` may set: only these / all but these / all. With neither, they raise `Lyn::Db::Error`. Names are compared case-folded, as SQL reads them (`" ROLE"` is `role`). |
| `live_channel "posts"` | After `create`, `update_by_id` and `destroy`, notify this live channel (inside a transaction: once it commits). |
| `hidden :api_token` | Columns left out of every row the model returns. `password`, `password_hash` and `Lyn::Auth.password_column` are always left out; read them with `Lyn::Db.table("users")`. |
| `Post.query` | A fresh query builder for the table (its rows without the hidden columns). |
| `Post.all` | Every row. There's no limit, so be careful on big tables. |
| `Post.find(id)` | One row by `id`, or `nil`. |
| `Post.where(...)` | Same as `Post.query.where(...)`. Finish with `.get`, `.first`, `.count`, ... |
| `Post.create(hash)` | Insert, then return the new row as read back from the database (the hash given, inside a built-in-driver transaction or on a native driver, where the new id isn't known). |
| `Post.update_by_id(id, hash)` | Update one row, return it fresh (or `nil` if it doesn't exist, or inside a built-in-driver transaction). |
| `Post.destroy(id)` | Delete one row, return `true`. |

There are no built-in validations or callbacks. You add them as plain class methods, the
way `publish!` and `by_author` do above. Raising `Lyn::ValidationError.new({ "field" => ["message"] })`
raises the same error as the built-in `validate()` helper (see [endpoints](endpoints.md)). Lyn turns
it into an HTTP 422 response.

Try it:

```ruby
# script/try_model.rb
require "lyn_ruby"
require_relative "../app/boot"

post = Post.publish!(title: "  Models are handy  ", body: "Less typing", author: "ada")
p post

p Post.find(post["id"])["title"]
p Post.update_by_id(post["id"], title: "Models are very handy")["title"]
p Post.by_author("ada").map { |row| row["title"] }
p Post.where("author", "grace").count
p Post.destroy(post["id"])
p Post.find(post["id"])

begin
  Post.publish!(title: "   ", body: "", author: "ada")
rescue Lyn::ValidationError => e
  p e.errors
end

# The live events the model sent (newest first)
p Lyn::Live.recent_events(limit: 3).map { |event| [event["channel"], event["payload"]] }
```

```text
{"id" => 4, "title" => "Models are handy", "body" => "Less typing", "status" => "published", "created_at" => "2026-12-16 04:35:09", "author" => "ada"}
"Models are handy"
"Models are very handy"
["Models are very handy", "Hello Lyn"]
1
true
nil
{"title" => ["is required"]}
[["posts", {action: "delete", id: 4}], ["posts", {action: "update", id: 4}], ["posts", {action: "create", id: 4}]]
```

### Relations, soft deletes, edits

```ruby
class Post < Lyn::Db::Model
  fillable :title, :body, :user_id
  belongs_to :user                                                # posts.user_id -> users.id
  has_many :comments                                              # comments.post_id -> posts.id
  has_one :cover, class_name: "Image", foreign_key: "owner_id"    # images.owner_id -> posts.id
  has_many :tags, through: "post_tags"                            # post_tags.post_id, post_tags.tag_id
  timestamps                                                      # writes created_at, updated_at
  soft_deletes                                                    # destroy sets deleted_at
end

posts = Post.with(:user, "comments.author", :tags).order_by("id", :desc).limit(20).get # one query per relation
posts[0]["user"]["name"]
posts[0]["comments"].map { |c| c["author"]["name"] }
Post.related(posts[0], :comments).where("approved", 1).count                           # a query for one row
```

Related rows are hashes inside the row, without their model's hidden columns. A relation the model doesn't have raises.

```ruby
Post.destroy(7)                      # deleted_at is set; find, all, where and relations leave it out
Post.only_trashed.get                # with_trashed: these too
Post.restore(7)
Post.force_delete(7)                 # really gone

Post.edit(7) { |post| post["title"] = params["title"].strip }  # writes only the columns that changed, if any
Post.changes(before, after)          # => {"title" => ["Old", "New"]}
```

### Live notifications

Because `Post` declares `live_channel "posts"`, every `create`, `update_by_id` and `destroy` sends a
small event on the `posts` channel. The last line of the output above shows them.

Pages that subscribed with `live("posts", ...)` fetch their data again when such an event arrives. The
[live list example](#use-case-a-live-updating-list) below shows the whole flow. Only these model
methods send events. A write through `Lyn::Db.table("posts")` or raw SQL doesn't.

## Use case: a paginated list of posts

First, some rows to page through:

```ruby
# database/seed.rb
require "lyn_ruby"
require_relative "../app/boot"

authors = ["ada", "grace", "linus"]
25.times do |i|
  Lyn::Db.table("posts").insert(
    title:  "Post number #{i + 1}",
    body:   "Body of post #{i + 1}",
    status: "published",
    author: authors[i % 3]
  )
end
puts "posts: #{Lyn::Db.table('posts').count}"
```

```text
$ ruby database/seed.rb
posts: 25
```

**Pagination** means showing a long list one page at a time: page 1 is rows 1–10, page 2 is rows
11–20, and so on. `limit(10)` takes 10 rows, and `offset((page - 1) * 10)` skips the earlier pages.
That's what `Post.published_page` does. The page component:

```ruby
# ui/pages/posts.lynr
def PostList(page:)
  page = [page.to_i, 1].max
  posts = Post.published_page(page)
  total_pages = (Post.published_count + Post::PER_PAGE - 1) / Post::PER_PAGE

  return (
    <section class="card">
      <h1>Posts</h1>
      <ul>
        {posts.map { |post|
          <li key={post["id"]}>
            <a href={"/posts/#{post["id"]}"}>{post["title"]}</a> by {post["author"]}
          </li>
        }}
      </ul>
      <nav>
        {page > 1 ? <a href={"/posts/page/#{page - 1}"}>Newer</a> : nil}
        <span> Page {page} of {total_pages} </span>
        {page < total_pages ? <a href={"/posts/page/#{page + 1}"}>Older</a> : nil}
      </nav>
    </section>
  )
end

def Posts
  Page.title("Posts")
  return <PostList page={1} />
end

route "/posts/page/:page"
def PostsPage(page:)
  Page.title("Posts, page #{page}")
  return <PostList page={page} />
end
```

How it works:

- `Posts` matches the file name, so it answers `/posts`. `PostsPage` answers `/posts/page/2`,
  `/posts/page/3`, ... through its `route` line.
- The `:page` part of the URL arrives as a string (`"3"`). `PostList` turns it into a number with
  `to_i` and never goes below 1, so `/posts/page/abc` shows page 1.
- `(count + 10 - 1) / 10` is integer division rounded up: 25 posts make 3 pages.
- The queries run while the page renders on the server. There is no state and no event handler, so the
  page ships no component JavaScript.

With the 25 seeded posts, `/posts/page/3` renders (inside your layout):

```html
<section class="card"><h1>Posts</h1><ul><li><a href="/posts/5">Post number 5</a> by grace</li><li><a href="/posts/4">Post number 4</a> by ada</li><li><a href="/posts/3">Post number 3</a> by linus</li><li><a href="/posts/2">Post number 2</a> by grace</li><li><a href="/posts/1">Post number 1</a> by ada</li></ul><nav><a href="/posts/page/2">Newer</a><span> Page 3 of 3 </span></nav></section>
```

The post links go to a `/posts/:id` page. The [cache guide](cache.md#use-case-a-page-view-counter)
builds that page with a view counter, and also caches this list.

## Use case: search with LIKE, safely

`LIKE` matches text patterns: `%` means "any characters" and `_` means "any one character". So
`title LIKE '%ruby%'` finds titles that contain "ruby". In SQLite, `LIKE` ignores upper and lower case
for English letters.

The quick version is safe from SQL injection, because the search text is a bound value:

```ruby
Lyn::Db.table("posts").where("title", "LIKE", "%#{term}%").get
```

But a user who types `%` or `_` changes the *pattern*: searching for `_` matches every title. To match
those characters literally, put a backslash before them and tell SQLite that backslash is the escape
character. The builder has no `ESCAPE` option, so this uses raw SQL, still with a `?`:

```ruby
# ui/pages/search.lynr
def search_posts(term)
  term = term.to_s.strip
  return [] if term.length < 2

  # Escape the LIKE wildcards % and _ so they match literally
  escaped = term.gsub(/[\\%_]/) { |ch| "\\#{ch}" }
  Db.connection.query(
    "SELECT id, title FROM posts WHERE title LIKE ? ESCAPE '\\' ORDER BY id DESC LIMIT 20",
    ["%#{escaped}%"]
  )
end

def Search
  Page.title("Search posts")
  term = state("")
  results = state([])
  searched = state(false)

  run_search = ->(e) do
    e.preventDefault()
    results = search_posts(term)
    searched = true
  end

  return (
    <section class="card">
      <form onSubmit={run_search}>
        <input value={term} onInput={->(e) { term = e.target.value }} placeholder="Search titles..." />
        <button type="submit">Search</button>
      </form>
      {searched && results.empty? ? <p>No posts match.</p> : nil}
      <ul>
        {results.map { |post| <li key={post["id"]}><a href={"/posts/#{post["id"]}"}>{post["title"]}</a></li> }}
      </ul>
    </section>
  )
end
```

How it works:

- Inside `.lynr` files, `Db`, `Cache` and `Storage` are short for `Lyn::Db`, `Lyn::Cache` and
  `Lyn::Storage`.
- `search_posts` is called from an event handler, so Lyn turns it into a server function. The browser
  sends the search term to the server, Ruby runs the query, and the rows come back into `results` (see
  [components](components.md)). Anyone who can load the page can call a server function, so only return
  columns that are fine to show.
- `LIMIT 20` keeps a short search from returning the whole table, and `term.length < 2` skips one-letter
  searches.

What the server function returned, with the 25 seeded posts plus two posts titled "100% Ruby" and
"snake_case names":

| Search | Result |
| --- | --- |
| `number 2` | `[{"id":25,"title":"Post number 25"}, ..., {"id":20,"title":"Post number 20"}, {"id":2,"title":"Post number 2"}]` |
| `0%` | `[{"id":27,"title":"100% Ruby"}]` (the `%` is matched literally) |
| `e_c` | `[{"id":28,"title":"snake_case names"}]` (the `_` is matched literally) |
| `x' OR 1=1 --` | `[]` (just text, no injection) |
| `a` | `[]` (too short) |

## Use case: a live-updating list

Goal: a "latest posts" list that updates in every open browser tab when anyone publishes a post.

Three pieces work together:

1. The model has `live_channel "posts"`, so `Post.create` (and `publish!`, which calls it) notifies the
   `posts` channel.
2. `app/boot.rb` allows browsers to listen on that channel. **Channels are denied until you allow
   them**, so without this line the list never updates:

   ```ruby
   # app/boot.rb (add at the end)
   Lyn::Live.channel("posts") { |_user| true }
   ```

   The block decides who may listen. Return `false` for users who shouldn't (see [live](live.md)).
3. The page subscribes with `live("posts", ...)`:

```ruby
# ui/pages/feed.lynr
def latest_posts
  Post.where("status", "published").order_by("id", :desc).limit(5).get
end

def add_post(title)
  Post.publish!(title: title.to_s, body: "", author: "guest")
  latest_posts
end

def Feed
  Page.title("Live feed")
  posts = live("posts", latest_posts())
  draft = state("")
  error = state("")

  submit = ->(e) do
    e.preventDefault()
    error = ""
    begin
      posts = add_post(draft)
      draft = ""
    rescue => ex
      error = ex.message
    end
  end

  return (
    <section class="card">
      <form onSubmit={submit}>
        <input value={draft} onInput={->(e) { draft = e.target.value }} placeholder="New post title" />
        <button type="submit">Publish</button>
      </form>
      {error != "" ? <p class="err">{error}</p> : nil}
      <ul>
        {posts.map { |post| <li key={post["id"]}>{post["title"]}</li> }}
      </ul>
    </section>
  )
end
```

What happens:

- On the server, `live("posts", latest_posts())` runs `latest_posts` and renders the five newest posts.
- In the browser, the page listens on the `posts` channel. When an event arrives, it calls
  `latest_posts` again and redraws the list.
- Publishing calls `add_post` on the server. `Post.publish!` inserts the row, and the model notifies
  `posts`. This tab gets the fresh list straight back (`posts = add_post(draft)`). Other tabs get it
  through the channel.
- Submitting an empty title raises `Lyn::ValidationError`. The server answers HTTP 422, and the
  `rescue` shows the error message ("Validation failed") under the form.

Use the explicit channel name with `Lyn::Db::Model`. The one-argument form, `live(latest_posts())`,
finds channels for ActiveRecord models only, so it wouldn't pick up `posts` here.

What travels over the wire, as seen with `Lyn::Testing::AppTester`
(see [testing](studio-lsp-testing.md)):

```text
POST /_lyn/rpc  {"fn":"add_post","args":["Fresh from the feed"]}
=> 200 {"ok":true,"result":[{"id":29,"title":"Fresh from the feed","body":"","status":"published",...}, ...]}

GET /_lyn/live?channels=posts&since=0
=> 200 {"cursor":1797395274210,"etag":"e10f3b19ae0312f6","events":[{"id":1797395274210,"channel":"posts","payload":{"action":"create","id":29},"ts":1797395274}]}

GET /_lyn/live?channels=secret&since=0          (a channel nobody allowed)
=> 200 {"cursor":1797395274210,"etag":"cab9f3c712d04de8","events":[]}

POST /_lyn/rpc  {"fn":"add_post","args":[""]}
=> 422 {"ok":false,"error":"Validation failed","data":{"errors":{"title":["is required"]}}}
```

Live events are kept in the memory of the server process. If you run several server processes, a post
created in one process only reaches browsers connected to that same process.

## Common mistakes

- **Pasting values into SQL.** `"... WHERE title = '#{title}'"` lets users run their own SQL. Always use
  the builder or a `?` placeholder with a values array, even for values you "know" are safe.
- **Using `:memory:` or no path.** In process it lasts as long as the process; on `:sqlite_cli` each query gets
  a new empty database. Pass a file path.
- **A relative database path.** `"database/app.sqlite"` depends on where you start the server. Use
  `File.expand_path("../database/app.sqlite", __dir__)` in `app/boot.rb`.
- **Symbol keys.** Rows have string keys: `post["title"]`. `post[:title]` is `nil`.
- **Editing an old migration.** It won't run again. Add a new one.
- **`where(col, nil)`** never matches. Use raw SQL with `IS NULL`.
- **`update` or `delete` without `where`** changes every row.
- **Writing with `Lyn::Db.table` and expecting live updates.** Only `Model.create`, `update_by_id` and
  `destroy` notify the live channel. If you write another way, notify yourself:
  `Lyn::Live.notify("posts", { "action" => "create", "id" => id })`.
- **Forgetting `Lyn::Live.channel("posts")`.** Live channels are denied by default. The page renders
  but never updates.
- **Forgetting `name:` in a named `register` block.** It replaces the `:default` connection.

## Next steps

- [Cache](cache.md): cache the posts query, clear it when a post is saved, and count page views.
- [Uploads & storage](uploads-and-storage.md): let users upload an avatar and keep its key in `users.avatar_key`.
- [Endpoints](endpoints.md): JSON APIs, `validate()` and the `route` annotation.
- [Live](live.md): channel rules, polling and Server-Sent Events.
- [Rails integration](rails-integration.md): ActiveRecord models with `Lyn::Rails::LiveModel`.
- [Concepts](concepts.md): the glossary.
