# frozen_string_literal: true

require_relative "support/parity_app"
require_relative "../lib/lyn/cli"

# `lynr clear` never deletes the app or somebody else's files, whatever folder lyn.json's "cache" names. The app is a
# throwaway one in @dir/outer/app; @dir is a new folder in the temp folder (ParityApp).
class ClearTest < Minitest::Test
  include ParityApp

  TASK = "0123456789" * 4

  def setup
    super
    raise "#{@dir.inspect} isn't in the temp folder" unless @dir.start_with?("#{File.realpath(Dir.tmpdir)}/")
    @app = File.join(@dir, "outer/app")
    @box = @dir
    { "ui/pages/index.lynr" => INDEX, "ui/components/b.lynr" => "def B\n  <b>b</b>\nend\n", "public/style.css" => "p {}", "data/app.sqlite" => "",
      "database/migrations/.gitkeep" => "", "app/boot.rb" => "", "storage/up.txt" => "an upload", ".git/HEAD" => "ref", ".env" => "",
      "studio/mail/welcome.json" => "{}", "compiled/mine.rb" => "mine", "compiled/mine.js" => "mine" }.each { |name, text| write(name, text, dir: @app) }
    write("outside/precious.txt", "precious")
    cache(nil)
  end

  def cache(folder, database: "data/app.sqlite")
    write("lyn.json", JSON.generate({ "sources" => ["ui"], "database" => database, "cache" => folder }.compact), dir: @app)
  end

  # Everything in the box, with what is in the files
  def all
    Dir.glob("**/*", File::FNM_DOTMATCH, base: @box).reject { |f| f == "." || f.end_with?("/.") }.sort.to_h do |f|
      path = File.join(@box, f)
      [f, File.symlink?(path) ? "-> #{File.readlink(path)}" : File.directory?(path) ? "folder" : File.binread(path)]
    end
  end

  def clear
    code = nil
    out, err = capture_io { code = Lyn::Cli.run(["clear", @app]) }
    assert_equal [code.zero?, code.zero?], [err.empty?, !out.empty?], "errors go to stderr: #{out}#{err}"
    [code, (out + err).strip]
  end

  # Lyn's files, as `lynr build`, `lynr cache`, Studio and the store of online components leave them
  def fill
    capture_io { assert_equal [0, 0], [Lyn::Cli.run(["build", @app]), Lyn::Cli.run(["cache", @app])] }
    path = Lyn::Config.load_file(@app).cache_path
    Lyn::Config.built = false # Studio is used with `lynr serve`, which is development, after a build too
    store = Lyn::Studio::ActivityStore.new(path)
    store.renew
    store.add_mail(Lyn::Mail::Message.new(to: "a@example.com", subject: "Hi", text: "x"), transport: "log", status: "logged", at: Time.now)
    store.run_ended(store.run_started(TASK), "ran", 1, nil, [TASK])
    refute_nil store.run_started(TASK)
    write("remote-ui-#{'a' * 64}.json", "{}", dir: path)
    %w[build.bin compiled studio/on.json studio/mail studio/runs studio/schedule.json].each { |f| assert_path_exists File.join(path, f) }
  end

  def refused(folder, holds)
    cache(folder)
    before = all
    assert_equal [1, "[lyn-ruby] lyn.json's \"cache\" is #{folder}, which holds #{holds}: nothing was deleted"], clear
    assert_equal before, all
    assert_raises(Lyn::ConfigError) { Lyn::Project.from_config(@app).clear_cache! }
    assert_equal before, all, "clear_cache! refuses #{folder} too"
  end

  def test_a_folder_with_something_of_the_app_is_refused
    [".", "./", "..", "../..", "ui/..", @app].each { |folder| refused(folder, "the app itself") }
    { "ui" => "ui", "ui/pages/.." => "ui", "public" => "public", "data" => "data/app.sqlite", "data/app.sqlite" => "data/app.sqlite",
      "database" => "database/migrations", "database/migrations" => "database/migrations", "app" => "app", "storage" => "storage",
      ".git" => ".git", "lyn.json" => "lyn.json" }.each { |folder, held| refused(folder, "the app's #{held}") }
    refused("UI", "the app's ui") if File.exist?(File.join(@app, "UI")) # (upper and lower case are the same here)
    File.symlink(@app, File.join(@box, "outer/link"))
    refused("../link", "the app itself")
    File.symlink(File.join(@app, "ui"), File.join(@app, "sources"))
    refused("sources", "the app's ui")
  end

  def test_a_database_in_lyn_cache_is_the_apps
    write(".lyn-cache/other.txt", "x", dir: @app)
    cache(nil, database: ".lyn-cache/app.sqlite") # (it doesn't exist yet)
    before = all
    assert_equal [1, "[lyn-ruby] lyn.json's \"cache\" is .lyn-cache, which holds the app's .lyn-cache/app.sqlite: nothing was deleted"], clear
    assert_equal before, all
  end

  def test_of_another_folder_only_lyns_files_go
    ["tmp/lyn", "../shared", "storage/cache", "ui/cache"].each do |folder|
      cache(folder)
      before = all
      fill
      path = File.expand_path(folder, @app)
      assert_equal [0, "Cleared #{path}"], clear
      assert_equal before, all.except(*(["outer/app/tmp"] - before.keys))
      ["README.txt", "Budget/2026.txt", "studio/plan.json", "studio/mail/letter.json", "compiled/a.rb", "build.txt"].each { |f| write(f, "theirs", dir: path) }
      before = all
      fill
      assert_equal [0, "Cleared #{path} (files that aren't Lyn's stay)"], clear
      assert_equal before, all
    end
  end

  def test_lyn_cache_goes_whole_and_the_app_still_runs
    before = all
    assert_equal [0, "Cleared #{@app}/.lyn-cache"], clear
    assert_equal before, all
    fill
    write(".lyn-cache/store/x.json", "{}", dir: @app)
    assert_equal 0, clear[0]
    assert_equal before, all
    assert_includes Lyn::Project.from_config(@app).render_component("Index").to_s, "Home"
  end

  def test_links_are_not_followed
    write("outside/mail/1700000000000000-0a1b2c3d.json", "theirs")
    [".lyn-cache", "tmp/lyn"].each do |folder|
      cache(folder)
      dir = File.join(@app, folder)
      FileUtils.mkdir_p(File.join(dir, "sub"))
      { "sub/link" => "outside", "studio" => "outside", "nowhere" => "nothing" }.each { |name, to| File.symlink(File.join(@box, to), File.join(dir, name)) }
      assert_equal 0, clear[0]
      assert_equal %w[precious theirs], [read("outside/precious.txt"), read("outside/mail/1700000000000000-0a1b2c3d.json")]
    end
    refute File.exist?(File.join(@app, ".lyn-cache"))
  end

  def test_a_cache_folder_that_is_a_link_stays
    cache("tmp")
    %w[outside outside/.lyn-cache].each do |real|
      FileUtils.mkdir_p(File.join(@box, real))
      File.symlink(File.join(@box, real), File.join(@app, "tmp"))
      before = all
      fill
      assert_equal 0, clear[0]
      assert_equal before, all
      File.delete(File.join(@app, "tmp"))
    end
  end

  def test_what_cannot_be_deleted_is_named
    cache("notes.txt")
    write("notes.txt", "mine", dir: @app)
    assert_equal [1, "[lyn-ruby] lyn.json's \"cache\" is notes.txt, which isn't a folder: nothing was deleted"], clear
    assert_equal "mine", read("notes.txt", dir: @app)
    skip "root writes anywhere" if Process.euid.zero?
    cache(nil)
    locked = File.dirname(write(".lyn-cache/locked/a.txt", "a", dir: @app))
    write(".lyn-cache/free.txt", "b", dir: @app)
    File.chmod(0o500, locked)
    assert_equal [1, "[lyn-ruby] Couldn't delete #{locked}/a.txt"], clear
    refute File.exist?(File.join(@app, ".lyn-cache/free.txt"))
  ensure
    File.chmod(0o700, locked) if locked
  end

  # Studio empties its list of mails, and `lynr cache` the folder of compiled files: with "cache": "." the app may have both
  def test_nothing_else_deletes_the_apps_files
    cache(".")
    before = all
    fill
    fill
    Lyn::Studio::ActivityStore.new(@app).clear_mails
    after = all
    before.each { |f, text| assert_equal text, after[f], f }
    assert_equal ["welcome.json"], Dir.children(File.join(@app, "studio/mail"))
  end
end
