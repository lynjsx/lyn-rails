# frozen_string_literal: true

require_relative "support/parity_app"

# card.lynr and card.lrb are the same kind of file: read, found, reloaded and generated alike.
class SourceExtensionTest < Minitest::Test
  include ParityApp

  Source = Lyn::SourceFile
  CARD = "def Card(title: \"x\")\n  <b class=\"card\">{title}</b>\nend\n"
  LAYOUT = "def Layout(children:)\n  <main class=\"%s\">{children}</main>\nend\n"

  def text_of(app, path, **opts)
    res = app.handle(request("GET", path, **opts))
    [res.status, res.body_string]
  end

  def problems(app) = app.project.check!.map(&:message)

  def test_names
    { "a/Card.lynr" => "Card", "card.lrb" => "card", "a.b.lrb" => "a.b" }.each { |path, name| assert_equal [true, name], [Source.source?(path), Source.name(path)] }
    ["card.lrb.txt", ".lrb", ".lynr", "card.lrb~", "card.LRB", "card.rb", "lrb", "card.lyn"].each do |path|
      refute Source.source?(path), path
      assert_equal File.basename(path), Source.name(path)
    end
    assert_equal "users/show", Source.stem("users/show.lrb")
    assert_equal "show", Source.stem("show.lynr")
    assert_equal %w[VirtualList VirtualList Card], %w[virtual_list.lynr ui/VirtualList.lrb card.lrb].map { |f| Source.component(f) }
  end

  def test_both_extensions_side_by_side
    app = make_app({
      "ui/pages/index.lynr" => "def Index\n  <p><Card title=\"home\" /></p>\nend\n",
      "ui/pages/layout.lrb" => format(LAYOUT, "outer"),
      "ui/pages/about.lrb" => "def About(tab: \"one\")\n  n = 1\n  bump = -> { n += 1 }\n  <p><Badge /> {tab} <button onClick={bump}>{n}</button></p>\nend\n",
      "ui/pages/admin/layout.lynr" => format(LAYOUT, "inner"),
      "ui/pages/admin/users.lrb" => "def Users(id: Integer)\n  <p>user {id}</p>\nend\n",
      "ui/pages/not_found.lrb" => "def NotFound\n  <p>nothing here</p>\nend\n",
      "ui/components/card.lrb" => CARD,
      "ui/components/badge.lynr" => "def Badge\n  <i><Card title=\"badge\" /></i>\nend\n",
      "ui/api/ping.lrb" => "route \"/api/ping\"\ndef ping\n  { pong: true }\nend\n",
      "ui/components/.lrb" => "nonsense <", "ui/components/card.lrb.txt" => "nonsense <", "ui/components/card.lrb~" => "nonsense <"
    })
    assert_equal [], problems(app)
    assert_match(%r{<b class="card">home</b>}, text_of(app, "/")[1])
    status, about = text_of(app, "/about?tab=two")
    assert_equal 200, status
    assert_match(/badge.*two/m, about)
    assert_includes about, 'class="outer"'
    _, user = text_of(app, "/admin/users/7")
    assert_match(/class="outer".*class="inner".*user/m, user)
    assert_includes user, 'content="layout:Layout,admin/layout:Layout"'
    assert_equal [404, true], text_of(app, "/nope").then { |s, b| [s, b.include?("nothing here")] }
    assert_equal [200, { "pong" => true }], app.handle(request("GET", "/api/ping")).then { |r| [r.status, parse(r)] }
    files = studio(app, "ui/catalog")[1]["files"]
    assert_includes files, "ui/pages/about.lrb"
    assert_includes files, "ui/components/badge.lynr"
    assert_equal 200, studio(app, "ui/export", { "file" => "ui/components/card.lrb" })[0]
    out, _, status = run_lynr("check", "--format=json")
    assert_equal [true, 9], [status.success?, JSON.parse(out)["files"]]
  end

  def test_a_renamed_file_keeps_its_address_and_leaves_nothing_behind
    app = make_app({ "ui/pages/about.lynr" => "def About\n  <p>about</p>\nend\n" })
    assert_equal 200, text_of(app, "/about")[0]
    app.project.write_cache!
    before = app.project.hmr_fingerprint["code"]
    File.rename(File.join(@dir, "ui/pages/about.lynr"), File.join(@dir, "ui/pages/about.lrb"))
    refute_equal before, app.project.hmr_fingerprint["code"], "the page reloads"
    assert_equal 200, text_of(app, "/about")[0]
    assert_equal [File.join(@dir, "ui/pages/about.lrb")], app.project.compiled_files.keys.grep(/about/)
    app.project.write_cache!
    assert_equal 2, Dir.children(File.join(@dir, ".lyn-cache/compiled")).size, "index and about, once each"
    before = app.project.hmr_fingerprint["code"]
    write("ui/pages/about.lrb", "def About\n  <p>about us</p>\nend\n")
    refute_equal before, app.project.hmr_fingerprint["code"]
    assert_includes text_of(app, "/about")[1], "about us"
  end

  def test_an_error_names_the_real_file_and_line
    app = make_app({ "ui/pages/index.lrb" => "def Index\n  <div>\n    <p>one</p>\n    {raise \"oops\"}\n  </div>\nend\n", "ui/pages/index.lynr" => nil,
                     "ui/pages/other.lynr" => "def Other\n  <p>x</p>\nend\n" })
    _, = capture_io { @page = text_of(app, "/")[1] }
    assert_match(%r{ui/pages/index\.lrb:4}, @page)
    write("ui/pages/index.lrb", "def Index\n  <div>\n    <p>one</b>\n  </div>\nend\n")
    _, = capture_io { @page = text_of(app, "/")[1] }
    assert_match(%r{ui/pages/index\.lrb:3}, @page)
  end

  def test_one_component_in_two_files_is_an_error_that_names_both
    app = make_app({ "ui/components/card.lynr" => CARD })
    write("ui/components/card.lrb", CARD)
    assert_match(%r{: Card is also in \S+/ui/components/card\.lrb:1: keep one}, problems(app).first)
    assert_equal File.join(@dir, "ui/components/card.lynr"), app.project.check!.first.file
    status, page = nil
    capture_io { status, page = text_of(app, "/") }
    assert_equal 500, status
    assert_match(/card\.lrb/, page)
    assert_match(/card\.lynr/, page)

    { ["ui/components/card.lrb", "ui/widgets/card.lrb"] => CARD, ["ui/components/tile.lynr", "ui/components/card.lynr"] => CARD,
      ["ui/pages/layout.lynr", "ui/pages/frame.lrb"] => format(LAYOUT, "a"),
      ["ui/pages/not_found.lynr", "ui/pages/missing.lrb"] => "def NotFound\n  <p>no</p>\nend\n",
      ["ui/pages/about.lynr", "ui/pages/about.lrb"] => "def About\n  <p>no</p>\nend\n" }.each do |files, source|
      FileUtils.rm_rf(File.join(@dir, "ui"))
      app = make_app
      files.each { |f| write(f, source) }
      found = problems(app)
      assert_equal 1, found.size, "#{files}: #{found}"
      assert_match(/ is also in /, found.first)
    end
  end

  def test_what_may_have_one_name
    app = make_app({
      "ui/pages/users/index.lynr" => "def Index\n  <p>users <Row /></p>\nend\n\ndef Row\n  <i>user row</i>\nend\n",
      "ui/pages/posts/index.lrb" => "def Index\n  <p>posts <Row /></p>\nend\n\ndef Row\n  <i>post row</i>\nend\n",
      "ui/pages/index.lynr" => "def Index\n  <Card />\nend\n",
      "ui/components/card.lynr" => "def Card\n  <b>the card</b>\nend\n",
      "ui/components/zebra.lynr" => "def Zebra\n  <Card />\nend\n\ndef Card\n  <b>its own</b>\nend\n"
    })
    assert_equal [], problems(app)
    assert_includes text_of(app, "/users")[1], "user row"
    assert_includes text_of(app, "/posts")[1], "post row"
    assert_includes text_of(app, "/")[1], "the card", "the file that is named after it, not another one's helper"
  end

  # Two files with the same text are two modules: an error in the first names its own line
  def test_files_with_the_same_text
    source = "def Index\n  <p>\n    {raise \"oops\"}\n  </p>\nend\n"
    app = make_app({ "ui/pages/index.lynr" => source, "ui/pages/more/index.lynr" => source })
    { "/" => "ui/pages/index.lynr:3", "/more" => "ui/pages/more/index.lynr:3" }.each do |path, place|
      capture_io { @page = text_of(app, path)[1] }
      assert_includes @page, place
    end
    assert_equal 2, app.project.compiled_files.values.map(&:module_name).uniq.size
  end

  def test_generators_write_the_projects_extension
    out, err, status = run_lynr("new", "shop", "--ext=lrb", "--preset=saas")
    assert status.success?, err
    shop = File.join(@dir, "shop")
    assert_equal "lrb", JSON.parse(read("shop/lyn.json"))["extension"]
    assert_equal %w[name sources pages components extension public], JSON.parse(read("shop/lyn.json")).keys.first(6)
    assert_empty Dir.glob("**/*.lynr", base: shop)
    refute_empty Dir.glob("ui/pages/**/*.lrb", base: shop)
    { ["make:page", "Team"] => "ui/pages/team.lrb", ["make:component", "PriceTag"] => "ui/components/price_tag.lrb",
      ["ui:add", "DataTable"] => "ui/components/DataTable.lrb", ["make:crud", "Task", "--fields=title:string", "--virtual"] => "ui/pages/tasks.lrb" }.each do |args, file|
      out, err, status = run_lynr(args[0], args[1], ".", *args[2..], dir: shop)
      assert status.success?, "#{args}: #{err}"
      assert_path_exists File.join(shop, file), out
    end
    assert_path_exists File.join(shop, "ui/components/virtual_list.lrb")
    assert_empty Dir.glob("**/*.lynr", base: shop)
    out, err, status = run_lynr("check", dir: shop)
    assert status.success?, out + err

    # A second look at each: refused, whichever extension is there, and replaced with --force
    File.write(File.join(shop, "lyn.json"), read("shop/lyn.json").sub('"lrb"', '"lynr"'))
    [["make:page", "Team"], ["make:component", "PriceTag"], ["ui:add", "DataTable"], ["ui:add", "VirtualList"], ["make:crud", "Task"]].each do |args|
      _, err, status = run_lynr(*args, dir: shop)
      refute status.success?, args.inspect
      assert_match(/\.lrb/, err)
    end
    [["ui:add", "DataTable"], ["ui:add", "VirtualList"], ["make:crud", "Task"]].each do |args|
      _, err, status = run_lynr(args[0], args[1], ".", "--force", dir: shop)
      assert status.success?, "#{args}: #{err}"
    end
    run_lynr("new", ".", dir: shop)
    assert_empty Dir.glob("**/*.lynr", base: shop), "never a second file beside the first"
    assert run_lynr("check", dir: shop)[2].success?
  end

  def test_new_refuses_another_extension_before_it_writes
    %w[rb LRB .txt lyn].each do |ext|
      _, err, status = run_lynr("new", "shop", "--ext=#{ext}")
      refute status.success?
      assert_match(/--ext is lynr or lrb/, err)
      refute_path_exists File.join(@dir, "shop")
    end
    assert run_lynr("new", "shop", "--ext=.lynr")[2].success?
    assert_equal "lynr", JSON.parse(read("shop/lyn.json"))["extension"]
  end

  def test_the_key_in_lyn_json
    assert_equal ".lynr", studio(make_app, "overview")[1]["framework"]["fileExt"]
    app = make_app({}, { "extension" => "lrb" })
    assert_equal ".lrb", studio(app, "overview")[1]["framework"]["fileExt"]
    assert_equal ".lrb", parse(admin(app, "GET", "/api/schema"))["framework"]["fileExt"]
    ["rb", "", 5, ".lrb"].each do |wrong|
      write("lyn.json", JSON.generate({ "extension" => wrong }))
      config = nil
      capture_io { config = Lyn::Config.load_file(@dir) }
      assert_equal "lynr", config.extension
      assert_equal ['"extension" is "lynr" or "lrb"'], config.problems
    end
  end

  def test_studios_generators_and_components_from_a_repository
    app = make_app({}, { "extension" => "lrb", "database" => "app.sqlite3" })
    status, added = studio(app, "ui/add", { "name" => "Pagination" })
    assert_equal [200, "ui/components/Pagination.lrb"], [status, added["path"]]
    assert_equal 422, studio(app, "ui/add", { "name" => "Pagination" })[0]
    status, made = studio(app, "ui/crud", { "model" => "notes", "fields" => "title:string" })
    assert_equal [200, "ui/pages/notes.lrb"], [status, made["path"]], made.inspect
    bundle = JSON.generate({ "schema" => "lyn-ui/v1", "name" => "Card", "source" => CARD })
    assert_equal "ui/components/Card.lrb", studio(app, "ui/install", { "bundle" => bundle })[1]["path"]

    commit = "a" * 40
    Lyn::UiRemote.fetcher = lambda do |url|
      body = if url.include?("/commits/") then JSON.generate({ "sha" => commit })
             elsif url.end_with?("registry.json") then JSON.generate({ "components" => [{ "file" => "components/Tile/component/Tile.lrb" }, { "file" => "components/Pin/component/Pin.lynr" }, { "file" => "x/Bad.rb" }] })
             else "def #{File.basename(url).split('.').first}\n  <i>t</i>\nend\n"
             end
      { status: 200, body: body }
    end
    items = studio(app, "ui/remote?refresh=1")[1]["items"]
    assert_equal [["Tile", false], ["Pin", false]], items.map { |i| i.values_at("name", "installed") }
    %w[Tile/component/Tile.lrb Pin/component/Pin.lynr].each do |file|
      status, done = studio(app, "ui/remote/install", { "file" => "components/#{file}", "commit" => commit })
      assert_equal 200, status, done.inspect
      assert_equal "ui/components/#{file[/\A\w+/]}.lrb", done["path"], "the project's extension counts"
    end
    assert_equal [true, true], studio(app, "ui/remote?refresh=1")[1]["items"].map { |i| i["installed"] }
  end

  def test_a_build_with_both
    make_app({ "ui/pages/about.lrb" => "def About\n  <p>about</p>\nend\n" })
    out, err, status = run_lynr("build")
    assert status.success?, out + err
    app = Lyn::Http::App.from_config(@dir, hot: false)
    assert_equal 200, text_of(app, "/about")[0]
    assert_equal 2, app.project.from_build
  end

  def test_a_database_written_as_other_ports_write_it
    { "app.sqlite" => "app.sqlite", "sqlite:app.sqlite" => "app.sqlite", "sqlite:db/x.sqlite" => "db/x.sqlite" }.each do |written, file|
      make_app({}, { "database" => written })
      assert_equal File.join(@dir, file), Lyn::Config.load_file(@dir).database_path
    end
    { "sqlite:///tmp/x.sqlite" => "/tmp/x.sqlite", "sqlite:/tmp/x.sqlite" => "/tmp/x.sqlite" }.each do |written, file|
      make_app({}, { "database" => written })
      assert_equal file, Lyn::Config.load_file(@dir).database_path
    end
  end
end
