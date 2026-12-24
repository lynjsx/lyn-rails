# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "stringio"
require "socket"
require_relative "../lib/lyn_ruby"
require_relative "../lib/lyn/cli"

class CliLspStudioProjectCoverageTest < Minitest::Test
  def setup
    Lyn.reset!
    @saved_env = {}
    %w[LYN_SERVICE_SECRET LYN_SPLIT_ROLE LYN_TEST_SECRET LYN_TEST_PUBLIC LYN_PRESENT_KEY].each do |k|
      @saved_env[k] = ENV[k]
      ENV.delete(k)
    end
  end

  def teardown
    @saved_env.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    Lyn.reset!
  end

  def make_project(dir, files, lyn_json: nil)
    FileUtils.mkdir_p(File.join(dir, "ui/pages"))
    cfg = lyn_json || {
      "sources" => ["ui"],
      "pages" => "ui/pages",
      "navigation" => "spa"
    }
    File.write(File.join(dir, "lyn.json"), JSON.generate(cfg))
    files.each do |rel, content|
      path = File.join(dir, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, content)
    end
  end

  def lsp_frame(obj)
    json = obj.is_a?(String) ? obj : JSON.generate(obj)
    "Content-Length: #{json.bytesize}\r\n\r\n#{json}"
  end

  def test_cli_commands_options_and_error_formats
    # version & help & unknown command
    out, _ = capture_io { assert_equal 0, Lyn::Cli.run(["version"]) }
    assert_includes out, Lyn::VERSION

    out, _ = capture_io { assert_equal 0, Lyn::Cli.run(["--help"]) }
    assert_includes out, "Usage:"

    _, err = capture_io { assert_equal 1, Lyn::Cli.run(["nonexistent_cmd"]) }
    assert_includes err, "There is no command nonexistent_cmd: see lynr help"

    # `new` without directory
    _, err = capture_io { assert_equal 1, Lyn::Cli.run(["new"]) }
    assert_includes err, "Usage: lynr new"

    # `compile` without valid file
    _, err = capture_io { assert_equal 1, Lyn::Cli.run(["compile", "/no/such/file.lynr"]) }
    assert_includes err, "There is no file /no/such/file.lynr"

    Dir.mktmpdir do |dir|
      make_project(dir, {
        "ui/pages/index.lynr" => <<~'LYNR',
          route "/api/ping", method: "GET"
          def ping
            { "ok" => true }
          end

          def save_msg(msg)
            msg
          end

          def Index
            n = state(0)
            return (<button onClick={-> { save_msg(n) }}>{n}</button>)
          end
        LYNR
        "ui/pages/about.lynr" => "def About\n  <p>Static</p>\nend\n"
      })

      # `compile` on interactive & static files
      out, _ = capture_io { assert_equal 0, Lyn::Cli.run(["compile", File.join(dir, "ui/pages/index.lynr")]) }
      assert_includes out, "=== RUBY"
      assert_includes out, "=== JS"

      out, _ = capture_io { assert_equal 0, Lyn::Cli.run(["compile", File.join(dir, "ui/pages/about.lynr")]) }
      assert_includes out, "0 bytes"

      # `check` text format (clean)
      out, _ = capture_io { assert_equal 0, Lyn::Cli.run(["check", dir, "--format", "text"]) }
      assert_includes out, "No problems in"

      # `list` text & json (with endpoints)
      out, _ = capture_io { assert_equal 0, Lyn::Cli.run(["list", dir]) }
      assert_includes out, "Pages:"
      assert_includes out, "Endpoints:"
      assert_includes out, "Server Functions"

      out, _ = capture_io { assert_equal 0, Lyn::Cli.run(["list", dir, "--json"]) }
      parsed_list = JSON.parse(out)
      assert_equal 1, parsed_list["endpoints"].size

      # `queue:work --once` and continuous loop (interrupted after 1 iteration)
      Lyn::Queue.define("demo") { |_| :done }
      Lyn::Queue.dispatch("demo", { "x" => 1 })
      out, _ = capture_io { assert_equal 0, Lyn::Cli.run(["queue:work", dir, "--once"]) }
      assert_includes out, "Processed 1 job(s)."

      slept = false
      Lyn::Queue.manager.define_singleton_method(:sleep) { |_| slept = true; throw :stopped }
      capture_io { catch(:stopped) { Lyn::Cli.run(["queue:work", dir]) } }
      assert slept

      # `schedule:run` with no due tasks and with a due task
      out, _ = capture_io { assert_equal 0, Lyn::Cli.run(["schedule:run", dir]) }
      assert_includes out, "No scheduled tasks due."

      Lyn::Schedule.every_minute("heartbeat") { :ok }
      out, _ = capture_io { assert_equal 0, Lyn::Cli.run(["schedule:run", dir]) }
      assert_includes out, "Ran scheduled task(s): heartbeat"

      # `serve` with --split=api and LYN_SERVICE_SECRET (stub DevServer#start)
      ENV["LYN_SERVICE_SECRET"] = "mesh-secret-123"
      started = nil
      orig_new = Lyn::Http::DevServer.method(:new)
      Lyn::Http::DevServer.define_singleton_method(:new) do |app, host:, port:|
        started = { app: app, host: host, port: port }
        obj = Object.new
        obj.define_singleton_method(:start) { true }
        obj
      end
      begin
        out, _ = capture_io { assert_equal 0, Lyn::Cli.run(["serve", dir, "--host", "127.0.0.1", "--port", "9123", "--split=api", "--no-hot"]) }
        assert_includes out, "Lyn split service role: api"
        assert_includes out, "X-Lyn-Service-Sig"
        assert_equal 9123, started[:port]
        assert started[:app].project.config.require_service_signature
      ensure
        Lyn::Http::DevServer.define_singleton_method(:new, orig_new)
      end

      # `lsp` command (stub Lsp::Server.new)
      lsp_ran = false
      orig_lsp = Lyn::Lsp::Server.method(:new)
      Lyn::Lsp::Server.define_singleton_method(:new) do |*_|
        obj = Object.new
        obj.define_singleton_method(:run) { lsp_ran = true }
        obj
      end
      begin
        assert_equal 0, Lyn::Cli.run(["lsp"])
        assert lsp_ran
      ensure
        Lyn::Lsp::Server.define_singleton_method(:new, orig_lsp)
      end

      # `check` with syntax error across json, github, text formats (hits rescue CompileError lines 235-242)
      File.write(File.join(dir, "ui/pages/broken.lynr"), "def Broken\n  <div><span></div>\nend\n")
      out, _ = capture_io { assert_equal 1, Lyn::Cli.run(["check", dir, "--format=json"]) }
      assert_equal false, JSON.parse(out)["ok"]

      out, _ = capture_io { assert_equal 1, Lyn::Cli.run(["check", dir, "--format=github"]) }
      assert_includes out, "::error file="

      _, err = capture_io { assert_equal 1, Lyn::Cli.run(["check", dir, "--format=text"]) }
      assert_includes err, "Mismatched closing tag"

      # `check` when project.check! returns non-empty errors (hits lines 226-233)
      orig_proj_new = Lyn::Project.method(:new)
      fake_proj = Object.new
      fake_err = Lyn::CompileError.new("bad tag", file: "a.lynr", line: 3, col: 2)
      fake_proj.define_singleton_method(:check!) { [fake_err] }
      Lyn::Project.define_singleton_method(:new) { |*, **| fake_proj }
      begin
        out, _ = capture_io { assert_equal 1, Lyn::Cli.run(["check", dir, "--format=json"]) }
        assert_equal "bad tag", JSON.parse(out)["errors"].first["message"]

        out, _ = capture_io { assert_equal 1, Lyn::Cli.run(["check", dir, "--format=github"]) }
        assert_includes out, "::error file=a.lynr,line=3,col=2::bad tag"

        _, err = capture_io { assert_equal 1, Lyn::Cli.run(["check", dir, "--format=text"]) }
        assert_includes err, "bad tag"
      ensure
        Lyn::Project.define_singleton_method(:new, orig_proj_new)
      end
    end
  end

  def test_lsp_server_stdio_loop_symbols_hover_and_malformed_json
    doc_uri = "file:///app/ui/demo.lynr"
    doc_src = <<~'LYNR'
      route "/api/ping", method: "GET"
      def ping
        "pong"
      end

      def save_it(x)
        x
      end

      def pure_fmt(x)
        x.to_s.upcase
      end

      def server_only
        File.exist?("/")
      end

      def StaticView
        return (<p>hi</p>)
      end

      def InteractiveView
        n = state(0)
        return (<button onClick={-> { save_it(n) }}>{n}</button>)
      end
    LYNR

    stream = +""
    stream << lsp_frame("jsonrpc" => "2.0", "id" => 1, "method" => "initialize", "params" => {})
    stream << lsp_frame("jsonrpc" => "2.0", "method" => "initialized", "params" => {})
    stream << lsp_frame("jsonrpc" => "2.0", "method" => "textDocument/didOpen", "params" => {
      "textDocument" => { "uri" => doc_uri, "text" => doc_src }
    })
    stream << lsp_frame("jsonrpc" => "2.0", "id" => 2, "method" => "textDocument/documentSymbol", "params" => {
      "textDocument" => { "uri" => doc_uri }
    })
    stream << lsp_frame("jsonrpc" => "2.0", "id" => 3, "method" => "textDocument/completion", "params" => {})
    stream << lsp_frame("jsonrpc" => "2.0", "id" => 4, "method" => "textDocument/hover", "params" => {
      "textDocument" => { "uri" => doc_uri }, "position" => { "line" => 22, "character" => 10 }
    })
    stream << lsp_frame("jsonrpc" => "2.0", "id" => 5, "method" => "textDocument/hover", "params" => {
      "textDocument" => { "uri" => doc_uri }, "position" => { "line" => 1, "character" => 6 }
    })
    stream << lsp_frame("jsonrpc" => "2.0", "method" => "textDocument/didChange", "params" => {
      "textDocument" => { "uri" => doc_uri }, "contentChanges" => [{ "text" => "def Bad\n  <div></span>\nend" }]
    })
    stream << lsp_frame("jsonrpc" => "2.0", "id" => 6, "method" => "textDocument/documentSymbol", "params" => {
      "textDocument" => { "uri" => doc_uri }
    })
    stream << lsp_frame("jsonrpc" => "2.0", "id" => 7, "method" => "custom/unknown", "params" => {})
    stream << lsp_frame("jsonrpc" => "2.0", "method" => "custom/notif", "params" => {})
    stream << lsp_frame("jsonrpc" => "2.0", "method" => "textDocument/didClose", "params" => {
      "textDocument" => { "uri" => doc_uri }
    })
    stream << lsp_frame("jsonrpc" => "2.0", "id" => 8, "method" => "shutdown", "params" => {})
    stream << lsp_frame("jsonrpc" => "2.0", "method" => "exit", "params" => {})

    input = StringIO.new(stream)
    output = StringIO.new
    server = Lyn::Lsp::Server.new(input: input, output: output)
    server.run

    out_str = output.string
    assert_includes out_str, "Endpoint GET /api/ping"
    assert_includes out_str, "Server Function (RPC)"
    assert_includes out_str, "Helper (compiled to JS)"
    assert_includes out_str, "Server Helper"
    assert_includes out_str, "Lyn Component (static, 0 JS)"
    assert_includes out_str, "Lyn Component (interactive)"
    assert_includes out_str, '"id":3'
    assert_includes out_str, '"id":6,"result":[]'
    assert_includes out_str, '"id":8,"result":null'

    # Malformed JSON triggers JSON::ParserError rescue in read_message
    bad_in = StringIO.new(lsp_frame("{not valid json"))
    bad_srv = Lyn::Lsp::Server.new(input: bad_in, output: StringIO.new)
    assert_nil bad_srv.send(:read_message)
  end

  def test_dev_server_streaming_eof_error_and_stop_edge_cases
    Dir.mktmpdir do |dir|
      make_project(dir, { "ui/pages/index.lynr" => "def Index\n  <p>Ok</p>\nend\n" })
      app = Lyn::Http::App.from_config(dir, hot: false)
      ds = Lyn::Http::DevServer.new(app, host: "127.0.0.1", port: 0)

      # 1. stop when @server.close raises IOError
      broken_srv = Object.new
      broken_srv.define_singleton_method(:close) { raise IOError, "already closed" }
      ds.instance_variable_set(:@server, broken_srv)
      assert_nil ds.stop

      # 2. write_error rescues StandardError on dead socket
      dead_sock = Object.new
      dead_sock.define_singleton_method(:write) { |_| raise Errno::EPIPE }
      assert_nil ds.send(:write_error, dead_sock, 500, "err")

      # 3. read_body hitting EOFError before full Content-Length
      s_read, s_write = UNIXSocket.pair
      s_write.write("abc")
      s_write.close
      assert_equal "abc", ds.send(:read_body, s_read, 10)
      s_read.close

      # 4. Streaming Enumerator response (SSE) via serve_client
      sse_app = Object.new
      sse_app.define_singleton_method(:project) { app.project }
      sse_app.define_singleton_method(:call) do |_env|
        enum = Enumerator.new do |y|
          y << "data: hello\n\n"
          y << "data: world\n\n"
        end
        [200, { "content-type" => "text/event-stream" }, enum]
      end
      ds_sse = Lyn::Http::DevServer.new(sse_app)
      c_sock, s_sock = UNIXSocket.pair
      c_sock.write("GET /_lyn/live HTTP/1.1\r\nHost: localhost\r\n\r\n")
      ds_sse.send(:serve_client, s_sock)
      raw_resp = c_sock.read
      c_sock.close
      assert_includes raw_resp, "HTTP/1.1 200 OK"
      assert_includes raw_resp, "data: hello"
      assert_includes raw_resp, "data: world"

      # 5. serve_client rescuing StandardError from @app.call
      boom_app = Object.new
      boom_app.define_singleton_method(:project) { app.project }
      boom_app.define_singleton_method(:call) { |_| raise RuntimeError, "dev explosion" }
      ds_boom = Lyn::Http::DevServer.new(boom_app)
      c_sock2, s_sock2 = UNIXSocket.pair
      c_sock2.write("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
      _, err_out = capture_io { ds_boom.send(:serve_client, s_sock2) }
      raw_500 = c_sock2.read
      c_sock2.close
      assert_includes raw_500, "HTTP/1.1 500 Internal Server Error"
      assert_includes err_out, "dev explosion"
    end
  end

  def test_studio_project_config_and_env_edge_cases
    # Env.require! present & missing
    ENV["LYN_PRESENT_KEY"] = "val123"
    assert_equal "val123", Lyn::Env.require!("LYN_PRESENT_KEY")
    assert_raises(KeyError) { Lyn::Env.require!("LYN_DEFINITELY_MISSING_XYZ") }

    Dir.mktmpdir do |dir|
      # Config with Hash sources + default error_logger
      make_project(
        dir,
        {
          "ui/pages/layout.lynr" => "def Layout(children:)\n  <div>{children}</div>\nend\n",
          "ui/pages/index.lynr" => "def Index\n  <p>Home</p>\nend\n",
          "ui/pages/not_found.lynr" => "def NotFound\n  <p>404 Custom</p>\nend\n",
          "ui/pages/docs/guide.lynr" => "def Guide(slug:)\n  <p>Guide {slug}</p>\nend\n",
          "ui/pages/boom.lynr" => "def Boom\n  raise RuntimeError, 'page crash'\n  <p>Never</p>\nend\n",
          "ui/pages/temp.lynr" => "def Temp\n  <p>Tmp</p>\nend\n"
        },
        lyn_json: { "sources" => { "ui" => {} }, "pages" => "ui/pages", "navigation" => "spa" }
      )

      cfg = Lyn::Config.load_file(dir)
      assert_equal ["ui"], cfg.sources
      req_dummy = Lyn::Http::Request.build(method: "GET", path: "/err")
      _, logged = capture_io { cfg.error_logger.call(RuntimeError.new("log me"), req_dummy) }
      assert_includes logged, "GET /err"

      app = Lyn::Http::App.from_config(dir, hot: true)
      proj = app.project

      # version_token
      tok1 = proj.version_token
      assert_equal 12, tok1.length

      # NotFound route & nested layout & param-derived page route
      assert proj.not_found_route
      route, params = proj.match_page("/docs/guide/intro")
      assert route
      assert_equal({ "slug" => "intro" }, params)
      assert_equal 1, route.layouts.size

      # render_page_route remapping error via SourceMap
      boom_route, _ = proj.match_page("/boom")
      assert_raises(RuntimeError) { proj.render_page_route(boom_route) }

      # Removing a file and refreshing cleans up @compiled_files & @modules
      FileUtils.rm(File.join(dir, "ui/pages/temp.lynr"))
      assert proj.refresh!
      refute proj.components.key?("Temp")

      # Studio edge cases: redacted ENV, /api/queue, 404, invalid X-Forwarded-For, diagnostics with compile error
      ENV["LYN_TEST_SECRET"] = "supersecret"
      ENV["LYN_TEST_PUBLIC"] = "hello_pub"

      r_ov = app.handle(Lyn::Http::Request.build(method: "GET", path: "/_lyn/studio/api/overview", headers: { "Host" => "localhost" }, remote_addr: "127.0.0.1"))
      ov = JSON.parse(r_ov.body_string)
      env_rows = ov["env"].to_h { |r| [r["key"], r] }
      assert env_rows.dig("LYN_TEST_SECRET", "masked")
      assert_equal "su••••••••et", env_rows.dig("LYN_TEST_SECRET", "value")
      assert_equal "hello_pub", env_rows.dig("LYN_TEST_PUBLIC", "value")

      r_q = app.handle(Lyn::Http::Request.build(method: "GET", path: "/_lyn/studio/api/queue", headers: { "Host" => "localhost" }, remote_addr: "127.0.0.1"))
      assert_equal 200, r_q.status

      r_404 = app.handle(Lyn::Http::Request.build(method: "GET", path: "/_lyn/studio/api/nope", headers: { "Host" => "localhost" }, remote_addr: "127.0.0.1"))
      assert_equal 404, r_404.status

      r_bad_xff = app.handle(Lyn::Http::Request.build(method: "GET", path: "/_lyn/studio/api/overview", headers: { "Host" => "localhost", "X-Forwarded-For" => "not-an-ip" }, remote_addr: "127.0.0.1"))
      assert_equal 403, r_bad_xff.status

      # Add a broken .lynr file with studio enabled & hot_reload off -> diagnostics & project.check! capture CompileError
      proj.config.studio = true
      proj.config.hot_reload = false
      File.write(File.join(dir, "ui/pages/bad_syntax.lynr"), "def BadSyntax\n  <div></span>\nend\n")
      r_diag = app.handle(Lyn::Http::Request.build(method: "GET", path: "/_lyn/studio/api/diagnostics", headers: { "Host" => "localhost" }, remote_addr: "127.0.0.1"))
      diag = JSON.parse(r_diag.body_string)
      assert_equal 1, diag["problems"].size
      assert_equal "ui/pages/bad_syntax.lynr", diag["problems"][0]["file"]
    end
  end
end
