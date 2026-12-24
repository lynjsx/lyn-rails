# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require_relative "../lib/lyn_ruby"

# `middleware :name` above a page, layout, endpoint or server function, global names in lyn.json, and which functions
# answer at /_lyn/rpc.
class AlignMiddlewareTest < Minitest::Test
  Res = Lyn::Http::Response

  def setup
    @dir = Dir.mktmpdir("lyn-mw")
    Lyn::Middleware.reset!
    @seen = []
    seen = @seen
    Lyn::Middleware.define(:note) { |req, nxt| seen << "note"; nxt.call(req) }
    Lyn::Middleware.define(:member) do |req, nxt|
      seen << "member"
      req.header("x-member") == "1" ? nxt.call(req) : Res.json({ "error" => "Members only" }, status: 402)
    end
  end

  def teardown
    Lyn::Middleware.reset!
    FileUtils.rm_rf(@dir)
  end

  class NotCallable; end

  def test_a_class_that_is_no_middleware
    e = assert_raises(Lyn::Error) { Lyn::Middleware.run([NotCallable.name], Lyn::Http::Request.build(path: "/")) { flunk } }
    assert_match(/NotCallable has no call\(req, next_fn\)/, e.message)
  end

  # A server function's caller gets the text of a refusal, but not a whole error page
  def test_what_a_refused_call_says
    registry = Lyn::Runtime::ServerRegistry.allocate
    { Res.text("Members only", status: 402) => "Members only", Res.html("<h1>No</h1>", status: 403) => "", Res.text("x" * 500, status: 403) => "x" * 200,
      Res.json({ "error" => "Later" }, status: 429) => "Later", Res.json([1], status: 400) => "[1]" }.each do |response, text|
      assert_equal text, registry.send(:refusal_text, response)
    end
  end

  def project(files, config = {})
    files.each do |rel, code|
      path = File.join(@dir, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, code)
    end
    File.write(File.join(@dir, "lyn.json"), JSON.generate({ "sources" => ["ui"], "pages" => "ui/pages" }.merge(config)))
    Lyn::Http::App.from_config(@dir)
  end

  def get(app, path, headers = {})
    app.handle(Lyn::Http::Request.build(method: "GET", path: path, headers: headers, remote_addr: "203.0.113.9"))
  end

  def rpc(app, fn, args = [], headers = {})
    app.handle(Lyn::Http::Request.build(
      method: "POST", path: "/_lyn/rpc", body: JSON.generate("fn" => fn, "args" => args), remote_addr: "203.0.113.9",
      headers: { "Content-Type" => "application/json", "X-Lyn-Rpc" => "1" }.merge(headers)
    ))
  end

  PAGE = "def %s\n  return <p>%s body</p>\nend\n"

  def test_layout_middleware_covers_every_page_below_it_and_runs_before_the_page_s_own
    app = project(
      "ui/pages/index.lynr" => format(PAGE, "Index", "home"),
      "ui/pages/area/layout.lynr" => "middleware :member\ndef Layout(children:)\n  return <main>{children}</main>\nend\n",
      "ui/pages/area/index.lynr" => "middleware :note\n" + format(PAGE, "Index", "area"),
      "ui/pages/area/deep/more.lynr" => format(PAGE, "More", "deep"),
      "ui/pages/area/not_found.lynr" => format(PAGE, "NotFound", "lost")
    )
    assert_equal 200, get(app, "/").status
    assert_empty @seen
    %w[/area /area/deep/more /area/nothing].each do |path|
      @seen.clear
      res = get(app, path)
      assert_equal [402, ["member"]], [res.status, @seen], path
      refute_includes res.body_string, "body"
    end
    @seen.clear
    res = get(app, "/area", "X-Member" => "1")
    assert_equal 200, res.status
    assert_includes res.body_string, "area body"
    assert_equal %w[member note], @seen
    head = app.handle(Lyn::Http::Request.build(method: "HEAD", path: "/area", remote_addr: "203.0.113.9"))
    assert_equal 402, head.status
    assert_equal 404, get(app, "/area/nothing", "X-Member" => "1").status
  end

  FN = <<~'LYNR'
    middleware :note, :member
    def secret_total(n)
      "total #{n * 2}"
    end

    middleware :member
    route "/api/report", method: "GET"
    def report
      { "ok" => "report" }
    end

    def Index
      out = state("")
      return <button onClick={-> { out = secret_total(4) }}>{out}</button>
    end
  LYNR

  def test_function_and_endpoint_middleware
    app = project("ui/pages/index.lynr" => FN)
    res = rpc(app, "secret_total", [4])
    assert_equal 402, res.status
    assert_equal "Members only", JSON.parse(res.body_string)["error"]
    assert_equal %w[note member], @seen
    assert_equal "total 8", JSON.parse(rpc(app, "secret_total", [4], "X-Member" => "1").body_string)["result"]
    assert_equal 402, get(app, "/api/report").status
    assert_equal({ "ok" => "report" }, JSON.parse(get(app, "/api/report", "X-Member" => "1").body_string))

    @seen.clear
    batch = { "batch" => [{ "fn" => "secret_total", "args" => [1] }, { "fn" => "secret_total", "args" => [2] }] }
    res = app.handle(Lyn::Http::Request.build(method: "POST", path: "/_lyn/rpc", body: JSON.generate(batch),
                                              headers: { "Content-Type" => "application/json", "X-Lyn-Rpc" => "1" }))
    assert_equal 402, res.status, "each call of a batch passes the middleware"
  end

  def test_a_middleware_that_signs_the_user_in_counts_for_auth
    Lyn::Middleware.define(:token) { |req, nxt| req.user = { "id" => 7 } if req.header("x-token") == "t"; nxt.call(req) }
    app = project("ui/pages/index.lynr" => <<~'LYNR')
      middleware :token
      auth
      def whoami
        Lyn::Auth.current_user["id"]
      end

      middleware :token
      auth
      def Index
        out = state(0)
        return <button onClick={-> { out = whoami() }}>id {Lyn::Auth.current_user["id"]}</button>
      end
    LYNR
    assert_equal 401, rpc(app, "whoami").status
    assert_equal 7, JSON.parse(rpc(app, "whoami", [], "X-Token" => "t").body_string)["result"]
    assert_equal 401, get(app, "/").status
    assert_includes get(app, "/", "X-Token" => "t").body_string, "id "
    assert_equal 401, rpc(app, "whoami").status, "the user of one request isn't the next one's"
  end

  def test_a_name_nobody_defined_fails_closed
    app = project(
      "ui/pages/index.lynr" => "middleware :verifed\n" + format(PAGE, "Index", "home"),
      "ui/pages/fn.lynr" => FN.sub("def Index", "def Fn").sub(":note, :member", ":missing").sub("middleware :member", "middleware NoSuchClass")
    )
    app.project.config.error_logger = nil
    [get(app, "/"), rpc(app, "secret_total", [4]), get(app, "/api/report")].each do |res|
      assert_equal 500, res.status
      refute_match(/home body|total 8|report/, res.body_string)
    end

    global = project({ "ui/pages/index.lynr" => format(PAGE, "Index", "home") }, "middleware" => ["nobody"])
    global.project.config.error_logger = nil
    res = get(global, "/")
    assert_equal 500, res.status
    refute_includes res.body_string, "home body"
  end

  def test_global_middleware_from_lyn_json_wraps_everything
    app = project({ "ui/pages/index.lynr" => FN }, "middleware" => %w[note member])
    assert_equal 402, get(app, "/").status
    assert_equal 402, rpc(app, "secret_total", [1]).status
    @seen.clear
    assert_equal 200, get(app, "/", "X-Member" => "1").status
    assert_equal %w[note member], @seen
  end

  class Stamp
    def call(req, nxt)
      res = nxt.call(req)
      res["x-stamp"] = "yes"
      res
    end
  end

  def test_a_class_is_a_middleware_and_a_raised_rpc_error_is_the_answer
    Lyn::Middleware.define("closed") { |_req, _nxt| raise Lyn::RpcError.new("Closed today", 503) }
    app = project(
      "ui/pages/index.lynr" => "middleware AlignMiddlewareTest::Stamp\n" + format(PAGE, "Index", "home"),
      "ui/pages/shop.lynr" => "middleware \"closed\"\n" + format(PAGE, "Shop", "shop")
    )
    assert_equal "yes", get(app, "/").headers["x-stamp"]
    res = get(app, "/shop")
    assert_equal 503, res.status
    assert_includes res.body_string, "Closed today"
  end

  def compile(code, path: "x.lynr")
    Lyn::Compiler::FileCompiler.compile_source(code, file: path)
  end

  def test_middleware_that_could_never_run_is_a_compile_error
    e = assert_raises(Lyn::CompileError) { compile("middleware :member\ndef helper\n  File.read(\"x\")\nend\n") }
    assert_match(/middleware above helper never runs/, e.message)
    e = assert_raises(Lyn::CompileError) { compile("middleware\ndef Index\n  <p>x</p>\nend\n") }
    assert_match(/needs at least one name/, e.message)
    assert_raises(Lyn::CompileError) { compile("middleware pick_one()\ndef Index\n  <p>x</p>\nend\n") }
    e = assert_raises(Lyn::CompileError) do
      project("ui/parts/card.lynr" => "middleware :member\n" + format(PAGE, "Card", "card"))
    end
    assert_match(/middleware above Card does nothing/, e.message)
  end

  def test_admin_console_calls_pass_the_function_s_middleware
    app = project("ui/admin.lynr" => <<~'LYNR')
      middleware :member
      admin group: "Ops", title: "Purge"
      def purge
        "purged #{File.basename("x")}"
      end
    LYNR
    registry = app.project.server_registry
    cf = app.project.compiled_files.values.first
    fn = cf.functions.first
    req = Lyn::Http::Request.build(method: "POST", path: "/_lyn/admin/api/invoke")
    e = assert_raises(Lyn::RpcError) { registry.with_middleware(fn, req, nil) { flunk } }
    assert_equal 402, e.status
    app.admin(guard: ->(_r) { true }, require_login: false)
    post = lambda do |headers|
      app.handle(Lyn::Http::Request.build(
        method: "POST", path: "/_lyn/admin/api/invoke", remote_addr: "127.0.0.1",
        headers: { "Content-Type" => "application/json", "Host" => "localhost", "X-Lyn-Admin" => "1" }.merge(headers),
        body: JSON.generate("id" => @item_id, "args" => {})
      ))
    end
    @item_id = app.admin_panel.send(:discover, filter_by_current_user: false, user: nil)[:handlers].keys.first
    refute_nil @item_id
    assert_equal 402, post.call({}).status
    assert_includes post.call("X-Member" => "1").body_string, "purged"
  end

  # --- Which functions answer at /_lyn/rpc ------------------------------------------------------------------------------

  def test_rpc_answers_only_for_functions_browser_code_calls
    app = project("ui/pages/index.lynr" => <<~'LYNR', "ui/lib.lynr" => "def elsewhere\n  File.basename(\"x\")\nend\n")
      def by_handler
        "handler #{File.basename("x")}"
      end

      def by_call
        "call #{File.basename("x")}"
      end

      def by_live
        "live #{File.basename("x")}"
      end

      def while_rendering
        "render #{File.basename("x")}"
      end

      def helper_of_handler
        "helper #{File.basename("x")}"
      end

      route "/api/only", method: "POST"
      def endpoint_only
        "endpoint"
      end

      admin group: "Ops", title: "Wipe"
      def admin_only
        "wiped #{File.basename("x")}"
      end

      def Index
        out = state("")
        news = live("news", by_live())
        data, = call(-> { by_call() })
        return <div onClick={-> { out = by_handler() }}>{while_rendering()} {out} {news} {data}</div>
      end

      private

      def hidden_helper
        "private #{File.basename("x")}"
      end
    LYNR
    %w[by_handler by_call by_live].each { |fn| assert_equal 200, rpc(app, fn).status, fn }
    (%w[while_rendering helper_of_handler endpoint_only admin_only hidden_helper elsewhere Index never_defined] +
     %w[instance_eval send by_live= __lyn_jsx__]).each do |fn|
      res = rpc(app, fn)
      assert_equal 404, res.status, fn
      assert_match(/Unknown server function/, res.body_string)
    end
  end

  def test_a_private_function_called_from_the_browser_is_a_compile_error
    fn = "def total\n  File.size(\"x\")\nend\n"
    page = "def Index\n  n = state(0)\n  return <button onClick={-> { n = total() }}>{n}</button>\nend\n"
    ["#{page}private\n#{fn}", "#{page}#{fn}private :total\n", "#{page}private #{fn}"].each do |code|
      e = assert_raises(Lyn::CompileError, code) { compile(code) }
      assert_match(/total is private/, e.message)
    end
    compile("private\n#{fn}public\n#{page.sub('total()', '1')}") # private and not called: fine
  end

  def test_two_files_with_a_server_function_of_one_name_are_refused
    page = lambda do |comp, body|
      "def save\n  #{body}\nend\ndef #{comp}\n  n = state(0)\n  return <button onClick={-> { n = save() }}>{n}</button>\nend\n"
    end
    files = { "ui/pages/a.lynr" => "auth\n" + page.call("A", "File.size(\"a\")"), "ui/pages/b.lynr" => page.call("B", "File.size(\"b\")") }
    e = assert_raises(Lyn::CompileError) { project(files) }
    assert_match(%r{save\(\) is also a server function in .*ui/pages/a\.lynr:2}, e.message)
    # Not called from the browser: each file has its own
    project("ui/pages/b.lynr" => "def save\n  File.basename(\"b\")\nend\ndef B\n  return <p>{save()}</p>\nend\n")
  end
end
