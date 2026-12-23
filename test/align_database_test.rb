# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require_relative "../lib/lyn_ruby"

# The query builder, schema builder, Ruby migrations and model relations, on both SQLite drivers, and the SQL they write
# for PostgreSQL and MySQL.
class AlignDatabaseTest < Minitest::Test
  class User < Lyn::Db::Model
    fillable :name, :email
    has_many :posts
  end

  class Comment < Lyn::Db::Model
    belongs_to :author, class_name: "User", foreign_key: "user_id"
  end

  class Tag < Lyn::Db::Model
  end

  class Post < Lyn::Db::Model
    fillable :title, :user_id, :views
    live_channel "posts"
    soft_deletes
    timestamps
    belongs_to :user
    has_many :comments
    has_one :latest, class_name: "Comment"
    has_many :tags, through: "post_tags"
  end

  DRIVERS = %i[sqlite sqlite_cli].freeze

  def setup
    @dir = Dir.mktmpdir("lyn-db")
    Lyn::Db.reset!
    Lyn::Runtime::LiveHub.reset!
  end

  def teardown
    Lyn::Db.reset!
    FileUtils.rm_rf(@dir)
  end

  def on_each_driver
    DRIVERS.each do |driver|
      next if driver == :sqlite && !Lyn::Db::SqliteFfi.available?
      db = Lyn::Db.connect(File.join(@dir, "#{driver}.sqlite3"), driver: driver, foreign_keys: true)
      schema = Lyn::Db::Schema.new(db)
      schema.create("users") do |t|
        t.id
        t.string("name", 80)
        t.string("email").unique.nullable
        t.string("password_hash").default("")
      end
      schema.create("posts") do |t|
        t.id
        t.foreign_id("user_id").constrained.cascade_on_delete
        t.string("title", 140)
        t.integer("views").default(0)
        t.timestamps
        t.soft_deletes
        t.index("user_id", "views")
      end
      schema.create("comments") do |t|
        t.id
        t.foreign_id("post_id").constrained
        t.foreign_id("user_id").constrained
        t.text("body")
      end
      schema.create("tags") { |t| t.id; t.string("label").unique }
      schema.create("post_tags") { |t| t.foreign_id("post_id"); t.foreign_id("tag_id"); t.unique("post_id", "tag_id") }
      ada = db.table("users").insert("name" => "Ada", "email" => "ada@x.io", "password_hash" => "s3cret")
      ben = db.table("users").insert("name" => "Ben", "email" => "ben@x.io")
      [["One", ada, 5], ["Two", ada, 20], ["Three", ben, 7]].each do |title, uid, views|
        db.table("posts").insert("title" => title, "user_id" => uid, "views" => views)
      end
      db.table("comments").insert("post_id" => 1, "user_id" => ben, "body" => "hi")
      db.table("comments").insert("post_id" => 1, "user_id" => ada, "body" => "hello")
      yield db, schema, driver
    end
  end

  def test_joins_groups_aggregates_and_pluck
    on_each_driver do |db|
      rows = db.table("posts").join("users", "users.id", "=", "posts.user_id")
               .select("posts.title", "users.name AS author").where("users.name", "Ada").order_by("posts.id").get
      assert_equal [{ "title" => "One", "author" => "Ada" }, { "title" => "Two", "author" => "Ada" }], rows

      db.table("users").insert("name" => "Cleo")
      none = db.table("users").left_join("posts", "posts.user_id", "=", "users.id").where_null("posts.id").pluck("users.name")
      assert_equal ["Cleo"], none

      totals = db.table("posts").select("user_id", "COUNT(*) AS n", "SUM(views) AS total").group_by("user_id").order_by("user_id")
      assert_equal [{ "user_id" => 1, "n" => 2, "total" => 25 }, { "user_id" => 2, "n" => 1, "total" => 7 }], totals.get
      assert_equal 2, totals.count, "the number of groups"
      assert_equal [1], totals.dup.having("COUNT(*)", ">", 1).get.map { |r| r["user_id"] }
      assert_equal 1, totals.dup.having("total", ">=", 10).count

      posts = db.table("posts")
      assert_equal [32, 5, 20, 3], [posts.sum("views"), posts.min("views"), posts.max("views"), posts.count]
      assert_in_delta 10.666, posts.avg("views"), 0.001
      assert_equal 0, db.table("posts").where("id", 99).sum("views")
      assert_equal %w[One Two Three], posts.order_by("id").pluck("title")
      assert_equal({ 1 => "Ada", 2 => "Ben", 3 => "Cleo" }, db.table("users").pluck("name", key: "id"))
      assert_equal %w[Two Three], db.table("posts").order_by("id").offset(1).pluck("title"), "offset without a limit"
    end
  end

  def test_or_groups_null_checks_and_lists
    on_each_driver do |db|
      titles = ->(q) { q.order_by("id").pluck("title") }
      assert_equal %w[One Three], titles.(db.table("posts").where("title", "One").or_where("views", 7))
      assert_equal %w[One], titles.(db.table("posts").where("user_id", 1).where { |q| q.where("title", "One").or_where("views", 7) })
      assert_equal %w[One Three], titles.(db.table("posts").where("title" => "One", "views" => 5).or_where("title" => %w[Three]))
      assert_equal %w[Two], titles.(db.table("posts").where_not_in("title", %w[One Three]))
      assert_equal %w[One Two Three], titles.(db.table("posts").where_not_in("title", []))
      assert_empty titles.(db.table("posts").where_in("title", []))
      assert_equal 3, db.table("posts").where_null("deleted_at").count
      assert_equal 0, db.table("posts").where_not_null("deleted_at").count
      assert_equal 3, db.table("posts").where("views", 1).or_where_null("deleted_at").count
      assert_equal 2, db.table("posts").where("title", "not like", "T%").or_where("title", "Two").count
    end
  end

  def test_names_and_operators_cannot_carry_sql
    on_each_driver do |db|
      q = db.table("posts")
      sql, = q.dup.select('title" FROM users; --', "users.password_hash; DROP TABLE posts", "EVIL(x) AS y").to_sql
      assert_equal 'SELECT "titleFROMusers", "users"."password_hashDROPTABLEposts", "EVILx" AS "y" FROM "posts"', sql
      assert_raises(Lyn::Db::Error) { q.dup.join("users", "users.id", "= 1 OR 1 =", "posts.id") }
      assert_raises(Lyn::Db::Error) { q.dup.join("users", "users.id", "=", "posts.id", type: "CROSS JOIN x --") }
      assert_raises(Lyn::Db::Error) { q.dup.having("COUNT(*)", "> 0 OR", 1) }
      assert_raises(Lyn::Db::Error) { q.dup.sum("views) FROM users --") }
      sql, = q.dup.order_by("id; DROP TABLE posts", "desc; DROP").to_sql
      assert_equal 'SELECT * FROM "posts" ORDER BY "idDROPTABLEposts" ASC', sql
    end
  end

  def test_update_and_delete_refuse_what_they_would_leave_out
    on_each_driver do |db|
      assert_raises(Lyn::Db::Error) { db.table("posts").order_by("id").limit(1).delete }
      assert_raises(Lyn::Db::Error) { db.table("posts").having("views", ">", 1).delete }
      assert_raises(Lyn::Db::Error) { db.table("posts").join("users", "users.id", "=", "posts.user_id").where("users.name", "Ada").update("views" => 0) }
      assert_equal 3, db.table("posts").count
      db.table("posts").where("title", "One").or_where("title", "Two").update("views" => 1)
      assert_equal [1, 1, 7], db.table("posts").order_by("id").pluck("views")
    end
  end

  def test_upsert_and_insert_ids
    on_each_driver do |db|
      assert_equal 2, db.table("tags").upsert([{ "id" => 1, "label" => "ruby" }, { "id" => 2, "label" => "lyn" }], unique_by: "id")
      db.table("tags").upsert({ label: "Ruby", id: 1 }, unique_by: :id)
      assert_equal %w[Ruby lyn], db.table("tags").order_by("id").pluck("label")
      db.table("tags").upsert({ "id" => 9, "label" => "lyn" }, unique_by: "label", update: [])
      assert_equal 2, db.table("tags").count
      assert_raises(Lyn::Db::Error) { db.table("tags").upsert({ "label" => "x" }, unique_by: "id") }
      id = db.table("tags").insert("label" => "new")
      assert_equal ["new"], db.table("tags").where("id", id).pluck("label")
    end
  end

  def test_lock_for_update
    on_each_driver do |db, _schema, driver|
      assert_raises(Lyn::Db::Error) { db.table("posts").lock_for_update }
      next if driver == :sqlite_cli # no reads inside its transactions
      assert_equal 5, db.transaction { db.table("posts").where("id", 1).lock_for_update.first["views"] }
    end
  end

  # A connection that only writes down what it is asked, for the SQL of databases that aren't here
  class FakeNative
    attr_reader :log

    def initialize(name)
      @name = name
      @log = []
    end

    def adapter_name = @name
    def quote_column_name(name) = @name == "PostgreSQL" ? %("#{name}") : "`#{name}`"
    def quote(val) = val.is_a?(Integer) ? val.to_s : "'#{val}'"
    def transaction(requires_new: false) = yield

    def exec_query(sql)
      @log << sql
      []
    end

    def insert(sql)
      @log << sql
      41
    end
  end

  def test_sql_for_postgresql_and_mysql_through_activerecord_connections
    pg = FakeNative.new("PostgreSQL")
    my = FakeNative.new("Mysql2")
    { pg => :postgres, my => :mysql }.each do |native, dialect|
      db = Lyn::Db.connect(native: native)
      assert_equal dialect, db.dialect
      assert_equal 41, db.table("tags").insert("label" => "x"), "the adapter reads the new id back"
      db.table("tags").upsert({ "id" => 1, "label" => "y" }, unique_by: "id")
      db.transaction { db.table("tags").where("id", 1).lock_for_update.get }
      db.table("tags").offset(5).get
      Lyn::Db::Schema.new(db).create("notes") do |t|
        t.id
        t.foreign_id("category_id").constrained.null_on_delete.nullable
        t.string("title", 140).default("it's")
        t.boolean("done").default(false)
        t.json("meta").nullable
        t.datetime("at").default(:now).index
      end
    end
    assert_equal [
      %(INSERT INTO "tags" ("label") VALUES ('x')),
      %(INSERT INTO "tags" ("id", "label") VALUES (1, 'y') ON CONFLICT ("id") DO UPDATE SET "label" = excluded."label"),
      %(SELECT * FROM "tags" WHERE "id" = 1 FOR UPDATE),
      %(SELECT * FROM "tags" OFFSET 5),
      <<~SQL.chomp,
        CREATE TABLE "notes" (
          "id" BIGSERIAL PRIMARY KEY,
          "category_id" BIGINT NULL,
          "title" VARCHAR(140) NOT NULL DEFAULT 'it''s',
          "done" BOOLEAN NOT NULL DEFAULT FALSE,
          "meta" JSONB NULL,
          "at" TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
          FOREIGN KEY ("category_id") REFERENCES "categories" ("id") ON DELETE SET NULL
        )
      SQL
      %(CREATE INDEX "notes_at_index" ON "notes" ("at"))
    ], pg.log
    assert_includes my.log[1], "ON DUPLICATE KEY UPDATE `label` = VALUES(`label`)"
    assert_equal "SELECT * FROM `tags` LIMIT 18446744073709551615 OFFSET 5", my.log[3]
    assert_includes my.log[4], "`id` BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY"
    assert_includes my.log[4], "`done` TINYINT(1) NOT NULL DEFAULT 0"
  end

  # --- Schema builder and Ruby migrations ---------------------------------------------------------------------------------

  def test_schema_changes_and_foreign_keys
    on_each_driver do |db, schema|
      assert schema.table?("posts")
      assert_raises(Lyn::Db::Error, "REFERENCES is checked with foreign_keys: true") do
        db.table("posts").insert("title" => "x", "user_id" => 999)
      end
      db.table("comments").delete
      db.table("users").where("id", 1).delete
      assert_equal ["Three"], db.table("posts").pluck("title"), "ON DELETE CASCADE"
      schema.table("tags") do |t|
        t.string("slug").nullable.unique
        t.timestamps
      end
      assert schema.column?("tags", "slug")
      db.table("tags").insert("label" => "a", "slug" => "a")
      assert_raises(Lyn::Db::Error) { db.table("tags").insert("label" => "b", "slug" => "a") }
      schema.table("tags") { |t| t.drop_column("created_at") }
      refute schema.column?("tags", "created_at")
      schema.rename("tags", "labels")
      schema.drop_if_exists("nothing")
      schema.drop("labels")
      refute schema.table?("labels")
    end
  end

  def test_ruby_and_sql_migration_files_run_in_name_order_and_roll_back
    dir = File.join(@dir, "migrations")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "20260101000000_create_notes.rb"), <<~'RUBY')
      Lyn::Db.migration do
        up do |schema, db|
          schema.create("notes") { |t| t.id; t.string("title", 140) }
          db.table("notes").insert("title" => "first")
        end
        down { |schema| schema.drop("notes") }
      end
    RUBY
    File.write(File.join(dir, "20260102000000_add_color.sql"), "ALTER TABLE notes ADD COLUMN color TEXT;\n-- down\nALTER TABLE notes DROP COLUMN color;\n")
    DRIVERS.each do |driver|
      db = Lyn::Db.connect(File.join(@dir, "m-#{driver}.sqlite3"), driver: driver)
      m = Lyn::Db::Migrator.new(db)
      assert_equal %w[20260101000000_create_notes 20260102000000_add_color], m.run_dir(dir)
      assert_equal [{ "id" => 1, "title" => "first", "color" => nil }], db.table("notes").get
      assert_empty m.run_dir(dir)
      assert_equal %w[20260102000000_add_color 20260101000000_create_notes], m.rollback(dir)
      refute db.table_exists?("notes")
    end
    File.write(File.join(dir, "20260103000000_broken.rb"), "puts 1 if false\n")
    e = assert_raises(Lyn::Db::Error) { Lyn::Db::Migrator.new.run_dir(dir) }
    assert_match(/broken\.rb must be: Lyn::Db\.migration/, e.message)
  end

  # --- Models -------------------------------------------------------------------------------------------------------------

  def test_relations_are_loaded_with_one_query_each_and_without_hidden_columns
    on_each_driver do |db|
      db.table("tags").upsert([{ "id" => 1, "label" => "ruby" }, { "id" => 2, "label" => "lyn" }], unique_by: "id")
      db.table("post_tags").upsert([{ "post_id" => 1, "tag_id" => 1 }, { "post_id" => 1, "tag_id" => 2 }, { "post_id" => 3, "tag_id" => 2 }],
                                   unique_by: %w[post_id tag_id])
      queries = 0
      original = db.method(:query)
      db.define_singleton_method(:query) { |*args| queries += 1; original.call(*args) }
      posts = Post.with(:user, "comments.author", :latest, :tags).order_by("id").get
      assert_equal 6, queries, "posts, users, comments, authors, latest, tags"
      db.singleton_class.remove_method(:query)

      assert_equal %w[Ada Ada Ben], posts.map { |p| p["user"]["name"] }
      refute posts[0]["user"].key?("password_hash")
      assert_equal [%w[hi Ben], %w[hello Ada]], posts[0]["comments"].map { |c| [c["body"], c["author"]["name"]] }
      refute posts[0]["comments"][1]["author"].key?("password_hash")
      assert_equal "hi", posts[0]["latest"]["body"]
      assert_equal [[], nil], [posts[1]["comments"], posts[1]["latest"]]
      assert_equal [%w[ruby lyn], [], %w[lyn]], posts.map { |p| p["tags"].map { |t| t["label"] } }
      refute posts[0]["tags"][0].key?("lyn_pivot_key")

      assert_equal 2, Post.related(posts[0], :comments).count
      assert_equal "Ada", Post.related(posts[0], :user).first["name"]
      assert_equal %w[lyn ruby], Post.related(posts[0], :tags).order_by("label").pluck("tags.label")
      e = assert_raises(Lyn::Db::Error) { Post.with(:nope).get }
      assert_match(/no relation nope \(it has: user, comments, latest, tags\)/, e.message)
      assert_raises(Lyn::Db::Error) { Post.query.select("title").with(:user).get }
    end
  end

  def test_hidden_columns_stay_hidden_under_another_name
    on_each_driver do |_db|
      assert_raises(Lyn::Db::Error) { User.query.pluck("password_hash") }
      assert_raises(Lyn::Db::Error) { User.query.pluck("name", key: "users.password_hash") }
      row = User.query.select("name", "password_hash AS x", "users.password_hash AS y", "MAX(password_hash) AS z").first
      assert_equal({ "name" => "Ada" }, row)
    end
  end

  def test_soft_deletes
    on_each_driver do |_db|
      Post.destroy(1)
      assert_nil Post.find(1)
      assert_equal 2, Post.query.count
      assert_equal %w[Three Two], Post.where("title", "One").or_where("title", "Two").or_where("title", "Three").order_by("title").pluck("title")
      Post.where("title", "One").or_where("views", 20).update("views" => 21)
      assert_equal 5, Post.with_trashed.where("id", 1).first["views"], "an OR doesn't reach a deleted row"
      assert_equal ["One"], Post.only_trashed.pluck("title")
      assert_equal %w[Two], User.with(:posts).where("id", 1).first["posts"].map { |p| p["title"] }
      joined = Post.query.join("users", "users.id", "=", "posts.user_id").select("posts.title").order_by("posts.id").get
      assert_equal %w[Two Three], joined.map { |r| r["title"] }
      assert_equal "One", Post.restore(1)["title"]
      Post.force_delete(3)
      assert_equal 2, Post.with_trashed.count
    end
  end

  def test_edit_writes_only_what_changed
    on_each_driver do |db|
      writes = []
      original = db.method(:execute)
      db.define_singleton_method(:execute) { |sql, params = []| writes << [sql, params]; original.call(sql, params) }
      events = -> { Lyn::Live.recent_events(limit: 50).length }
      before = events.call
      assert_equal "One", Post.edit(1) { |p| p["title"] = p["title"].strip }["title"]
      assert_empty writes
      assert_equal before, events.call
      row = Post.edit(1) { |p| p["title"] << "!"; p["deleted_at"] = "2020-01-01" }
      assert_equal "One!", row["title"]
      assert_match(/SET "updated_at" = \?, "title" = \? WHERE/, writes[0][0], "deleted_at isn't fillable")
      assert_match(/\A\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\z/, row["updated_at"])
      assert_equal before + 1, events.call
      assert_nil(Post.edit(99) { flunk })
      assert_equal({ "a" => [1, 2] }, Post.changes({ "a" => 1, b: 2 }, { a: 2, "b" => 2 }))
    end
  end
end
