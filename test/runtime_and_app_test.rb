# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require_relative "../lib/lyn_ruby"

class RuntimeAndAppTest < Minitest::Test
  TASKBOARD_DIR = File.expand_path("../examples/taskboard", __dir__)

  def setup
    Lyn::Runtime::LiveHub.reset!
    Lyn::Runtime::ContextStore.reset_policies!
    Lyn::Runtime::ZIndex.reset!
    Lyn::Permissions.reset!
    Lyn::Admin.reset!
    Lyn::Auth.reset!
  end

  def teardown
    Lyn::Permissions.reset!
    Lyn::Admin.reset!
    Lyn::Auth.reset!
  end

  def test_taskboard_ssr_rpc_live_and_multipart_upload
    Lyn::Live.channel("tasks") { |_user| true }
    tester = Lyn::Testing::AppTester.from_config(TASKBOARD_DIR)

    # 1. Interactive home page SSR
    home = tester.get("/").assert_ok
    home.assert_see("Ruby TaskBoard")
    home.assert_see('data-pe-comp="Index"')
    home.assert_see("/_lyn/assets/lyn.js")
    home.assert_see("/_lyn/assets/nav.js")
    home.assert_see("Build Prism JSX compiler for .lynr")

    # 2. Static About page ships NO Index island JS
    about = tester.get("/about").assert_ok
    about.assert_see("Zero-JS Static Page")
    about.assert_dont_see("data-pe-comp")

    # 3. Assets served with JS content-type
    asset = tester.get("/_lyn/assets/lyn.js").assert_ok
    assert_includes asset.header("content-type"), "application/javascript"
    asset.assert_see("__lyn")

    # ... which a browser keeps only under the address the page links: after an upgrade, an older one it kept
    # must not run with a newer page
    linked = home.body[%r{src="(/_lyn/assets/lyn\.js[^"]*)"}, 1]
    assert_equal "/_lyn/assets/lyn.js?v=#{Lyn::Runtime::BrowserRuntime.version}", linked
    assert_equal "public, max-age=31536000, immutable", tester.get(linked).assert_ok.header("cache-control")
    assert_equal "no-cache", asset.header("cache-control")
    assert_equal "no-cache", tester.get("/_lyn/assets/lyn.js?v=older").assert_ok.header("cache-control")

    # 4. JSON endpoint GET /api/health
    tester.get("/api/health").assert_ok
          .assert_json_path("ok", true)
          .assert_json_path("framework", "lyn-ruby")

    # 5. Multipart upload endpoint POST /api/upload
    up = tester.post_multipart(
      "/api/upload",
      files: { "file" => { filename: "spec.txt", content_type: "text/plain", content: "hello lyn-ruby" } }
    ).assert_ok
    up.assert_json_path("ok", true)
    up.assert_json_path("filename", "spec.txt")
    up.assert_json_path("size", 14)

    # 6. RPC validation error returns HTTP 422
    tester.rpc("create_task", ["x", "high"]).assert_status(422)
          .assert_json_path("ok", false)

    # 7. RPC without X-Lyn-Rpc header is rejected (403) & wrong content-type rejected (415)
    tester.post_json("/_lyn/rpc", { "fn" => "list_tasks", "args" => [] }).assert_status(403)
    req_bad = Lyn::Http::Request.build(method: "POST", path: "/_lyn/rpc", headers: { "Content-Type" => "text/plain" }, body: "x")
    assert_equal 415, tester.app.handle(req_bad).status

    # 8. RPC create_task succeeds AND notifies LiveHub("tasks")
    cursor_before = Lyn::Live.cursor
    created = tester.rpc("create_task", ["Ship Ruby Gem", "high"]).assert_ok
    created.assert_json_path("ok", true)
    titles = created.json["result"].map { |t| t["title"] }
    assert_includes titles, "Ship Ruby Gem"

    live = tester.get("/_lyn/live?channels=tasks&since=#{cursor_before}").assert_ok
    assert_operator live.json["events"].length, :>=, 1
    assert_equal "tasks", live.json["events"].last["channel"]

    # 9. ETag 304 Not Modified when no new events arrived
    etag = live.header("etag")
    latest_cursor = live.json["cursor"]
    tester.get("/_lyn/live?channels=tasks&since=#{latest_cursor}", headers: { "If-None-Match" => etag })
          .assert_status(304)

    # 10. Unauthorized live channel returns empty events (deny-by-default)
    Lyn::Live.notify("secret_admin", { "x" => 1 })
    secret_poll = tester.get("/_lyn/live?channels=secret_admin&since=0").assert_ok
    assert_empty secret_poll.json["events"]
  end

  def test_lyn_studio_ui_apis_and_request_profiler
    app = Lyn::Http::App.from_config(TASKBOARD_DIR, hot: true)
    tester = Lyn::Testing::AppTester.new(app)

    # Trigger a normal request so profiler captures it
    tester.get("/api/health").assert_ok

    # Studio's page: the shared file of every Lyn port, with the graph view put in
    page = tester.get("/_lyn/studio").assert_ok.body
    assert_equal Lyn::PortInfo.ui_file("studio.html").sub("__STUDIO_GRAPH_JS__", Lyn::PortInfo.ui_file("studio-graph.js")), page

    # Studio JSON APIs
    tester.get("/_lyn/studio/api/overview").assert_ok
          .assert_json_path("framework.id", "lyn-ruby")
          .assert_json_path("pagesCount", 2)
          .assert_json_path("endpointsCount", 9)

    routes = tester.get("/_lyn/studio/api/routes").assert_ok.json
    assert_includes routes["serverFunctions"].map { |r| r["function"] }, "move_task"

    assert_equal [], tester.get("/_lyn/studio/api/diagnostics").assert_ok.json["problems"]

    prof = tester.get("/_lyn/studio/api/profiler").assert_ok.json
    assert prof["entries"].any? { |e| e["path"] == "/api/health" && e["status"] == 200 && e["route"]["kind"] == "endpoint" }

    # Studio's own UI sends X-Lyn-Studio: 1 with every request (POSTs without it are refused)
    tester.post_json("/_lyn/studio/api/live/send", { "channel" => "tasks", "payload" => '{"from":"studio"}' },
                     headers: { "X-Lyn-Studio" => "1" })
          .assert_ok
          .assert_json_path("ok", true)
    live = tester.get("/_lyn/studio/api/live", headers: { "X-Lyn-Studio" => "1" }).assert_ok.json
    assert live["events"].any? { |e| e["channel"] == "tasks" && e["payload"] == '{"from":"studio"}' }

    tester.post_json("/_lyn/studio/api/profiler/clear", {}, headers: { "X-Lyn-Studio" => "1" }).assert_ok
    assert_empty tester.get("/_lyn/studio/api/profiler").assert_ok.json["entries"]
  end

  def test_reactive_text_slots_are_closed_so_following_text_survives_updates
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "ui/pages"))
      File.write(File.join(dir, "lyn.json"), '{"sources":["ui"],"pages":"ui/pages","navigation":"ssr"}')
      File.write(File.join(dir, "ui/pages/index.lynr"), <<~'LYNR')
        def Index
          count = state(3)
          return (
            <main>
              <p id="probe">{count} clicks, {count} / 10 done</p>
              <button onClick={-> { count += 1 }}>+</button>
            </main>
          )
        end
      LYNR

      html = Lyn::Testing::AppTester.from_config(dir).get("/").assert_ok.body
      # The browser binds each `pe:t` slot to the text node after its marker; without the closing marker, the
      # static " clicks, " would merge into that node and vanish on the first update ("3 clicks, ..." -> "4")
      assert_match %r{<p id="probe"><!--pe:t:(\d+)-->3<!--/pe:t:\1--> clicks, <!--pe:t:(\d+)-->3<!--/pe:t:\2--> / 10 done</p>}, html
    end
  end

  def test_auth_rate_limit_params_redirect_and_z_index
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "ui/pages"))
      File.write(File.join(dir, "lyn.json"), '{"sources":["ui"],"pages":"ui/pages","navigation":"ssr"}')

      File.write(File.join(dir, "ui/pages/index.lynr"), <<~'LYNR')
        auth :admin
        rate_limit max: 2, per: 60
        def secret_op(val)
          "secret:#{val}"
        end

        route "/go-away"
        def GoAway
          Page.redirect("/posts/hello-ruby")
          return <p>Redirecting</p>
        end

        route "/posts/:slug"
        def PostShow(slug:)
          Page.title("Post: #{slug}")
          return <article><h1>{slug}</h1></article>
        end

        def Index
          z1 = z_index(:modal)
          z2 = z_index_next(:modal)
          msg = state("")
          return (
            <main>
              <span data-z1={z1} data-z2={z2}>{msg}</span>
              <button onClick={-> { msg = secret_op("ok") }}>Run</button>
            </main>
          )
        end
      LYNR

      tester = Lyn::Testing::AppTester.from_config(dir)

      # Z-index rendered
      tester.get("/").assert_ok.assert_see('data-z1="1300"').assert_see('data-z2="1301"')

      # Parameterized route
      tester.get("/posts/hello-ruby").assert_ok.assert_see("<h1>hello-ruby</h1>").assert_see("<title>Post: hello-ruby</title>")

      # Redirect
      redir = tester.get("/go-away").assert_status(302)
      assert_equal "/posts/hello-ruby", redir.header("location")

      # Auth required (401 unauthenticated, 403 non-admin, 200 admin)
      tester.rpc("secret_op", ["a"]).assert_status(401)
      tester.acting_as({ "id" => 1, "role" => "member" })
      tester.rpc("secret_op", ["a"]).assert_status(403)
      tester.acting_as({ "id" => 2, "role" => "admin" })
      tester.rpc("secret_op", ["a"]).assert_ok.assert_json_path("result", "secret:a")
      tester.rpc("secret_op", ["b"]).assert_ok.assert_json_path("result", "secret:b")
      # 3rd call hits rate_limit max: 2 -> 429
      tester.rpc("secret_op", ["c"]).assert_status(429)
    end
  end
end
