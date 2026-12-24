# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "open3"
require "socket"
require "timeout"
require_relative "../lib/lyn_ruby"
require_relative "../lib/lyn/cli"

# Regression tests for the findings of the documentation challenge of 2026-12-17 (feedback/doc-challenge-2026-12-17.md):
# what the server renders and what the browser computes from the same state must be the same text, Ruby the browser
# can't run is a compile error, and every request gets an answer.
class DocChallengeTest < Minitest::Test
  ENV_KEYS = %w[LYN_APP_SECRET RACK_ENV RAILS_ENV APP_ENV LYN_ENV].freeze

  REPRO = <<~'LYNR'
    def helper_json_gen(x)
      JSON.generate([x])
    end

    def helper_json_parse(text)
      JSON.parse(text)["a"]
    end

    def total_until_stop(items)
      total = 0
      items.each do |x|
        next if x.nil?
        break if x == "stop"
        total += x
      end
      total
    end

    def thousands(amount)
      format("%.2f", amount).gsub(/(\d)(?=(\d{3})+\.)/, "\\1,")
    end

    def Repro
      n = state(0)
      v = state("a")
      rows = state(["a", "b", "c"])
      items = state([nil, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10])
      stops = state([1, nil, 2, "stop", 5])
      return (
        <main>
          <p id="r_fmt">{format("%.2f", 2.675 + n)} {format("%.0f", 0.5 + n)} {format("%.1f", 0.25 + n)} {format("%.0f", 2.5 + n)} {format("%.2f", -0.0 * (n + 1))}</p>
          <p id="r_fmt2">{format("%05.1f|%+d|%x|%-4s|%e|%g", -2.345 + n, 5 + n, 255 + n, "ab", 12345.678 + n, 0.0001234 + n)}</p>
          <p id="r_money">{thousands(1234567.5 + n)}</p>
          <p id="r_gsub">{"1234567.5".gsub(/(\d)(?=(\d{3})+\.)/, "\\1,") + n.to_s} {"abc".gsub(/(\w)(\w)/, "\\2\\1") + n.to_s}</p>
          <p id="r_next">{[1, 2, 3, 4].map { |x| next nil if x.odd?; "<#{x + n}>" }.join}</p>
          <ul id="next">{items.map { |item| next nil if item.nil? || item.odd?; <li key={item}>{item}</li> }}</ul>
          <ul id="chained">{rows.each_with_index.map { |row, idx| <li key={idx}>{idx}:{row}</li> }}</ul>
          <ul id="mapwi">{rows.map.with_index(1) { |row, idx| <li key={idx}>{idx}.{row}</li> }}</ul>
          <p id="r_json" onClick={-> { v = v + "b" }}>{helper_json_gen(v)} {helper_json_parse("{\"a\":" + n.to_s + "}")}</p>
          <p id="r_loop">{total_until_stop(stops) + n}</p>
          <p id="r_interp">{"#{[1, nil, "x", 2.5]} #{n}"}</p>
          <p id="r_strip">{"[" + " x ".strip + "]" + "\u0000x\u0000".strip.length.to_s + n.to_s}</p>
          <p id="r_split">{"a\u{1F600}b".split("").length + n} {["ｚ", "\u{1D4B3}"].sort.join(",") + n.to_s}</p>
          <p id="r_float">{(0.1 + 0.2 + n).to_s} {-0.0 * (n + 1)} {1e-5 + n} {[0.1, 0.2, 0.3].sum + n} {"1_000".to_i + n}</p>
          <p id="r_text">{0.5 + n} {1.0e-7 * (n + 1)}</p>
          <button id="bump" onClick={-> { n += 1; n -= 1 }}>bump</button>
        </main>
      )
    end
  LYNR

  def setup
    @saved_env = ENV_KEYS.to_h { |k| [k, ENV.delete(k)] }
    Lyn.reset!
    @dir = Dir.mktmpdir("lyn_dc")
    write("ui/pages/repro.lynr", REPRO)
    File.write(File.join(@dir, "lyn.json"), JSON.generate("sources" => ["ui"], "pages" => "ui/pages"))
  end

  def teardown
    Lyn.reset!
    @saved_env.each { |k, v| v ? ENV[k] = v : ENV.delete(k) }
    FileUtils.rm_rf(@dir)
  end

  # DC-01 to DC-05, DC-09 to DC-11: the text the server sends is the text the browser computes, after hydration and
  # after a change of state
  def test_server_and_browser_render_the_same_text
    skip "node not installed" unless system("node", "-v", out: File::NULL, err: File::NULL)
    res = make_app.handle(req("GET", "/repro"))
    assert_equal 200, res.status, Array(res.body).join
    pages = File.join(@dir, "pages.json")
    File.write(pages, JSON.generate("/repro" => { status: 200, headers: res.headers, body: Array(res.body).join }))
    out, = Timeout.timeout(60) do
      Open3.capture2e("node", File.join(__dir__, "js/doc_challenge.js"), pages, File.join(__dir__, "../runtime/dist"), "/repro")
    end
    result = JSON.parse(out.lines.last.to_s)
    refute result["fatal"], result["fatal"]
    texts = result["texts"].transform_keys { |k| k[/"(.*)"/, 1] }

    # The server side is Ruby's own
    assert_equal "2.68 0 0.2 2 -0.00", texts["r_fmt"][0]
    assert_includes texts["r_gsub"][0], "1,234,567.50"
    assert_equal "<2><4>", texts["r_next"][0]
    assert_equal "0246810", texts["next"][0]
    assert_equal "0:a1:b2:c", texts["chained"][0]
    assert_equal "1.a2.b3.c", texts["mapwi"][0]

    texts.each do |id, (server, hydrated, recomputed)|
      next if id == "bump"
      assert_equal server, hydrated, "##{id} changed when the page hydrated"
      assert_equal server, recomputed, "##{id} differs once the browser computes it"
    end
    assert_empty result["errors"]
  end

  # DC-05: a helper using JSON is sent to the browser; one the browser can't run is a compile error saying why
  def test_helpers_the_browser_cannot_run_are_compile_errors_with_file_and_line
    cf = Lyn::Compiler::FileCompiler.compile_source(REPRO, file: "repro.lynr")
    assert_includes cf.js_code, "__pe.fn.helper_json_gen = function(x)"
    assert_includes cf.js_code, "__pe.fn.helper_json_parse = function(text)"

    err = assert_raises(Lyn::CompileError) { compile(<<~'LYNR') }
      def stamp(x)
        Time.now.to_s + x
      end

      def Page1
        n = state("")
        return (<p onClick={-> { n = n + "a" }}>{stamp(n)}</p>)
      end
    LYNR
    assert_equal ["t.lynr", 7], [err.file, err.line]
    assert_includes err.message, "stamp() can't run in the browser (it uses Time, which only the server has)"

    err = assert_raises(Lyn::CompileError) { compile(<<~'LYNR') }
      def fetch_rows(q)
        [q]
      end

      def Page2
        n = state(0)
        return (
          <div>
            <button onClick={-> { n = fetch_rows(n).length }}>go</button>
            <p>{fetch_rows(n).length}</p>
          </div>
        )
      end
    LYNR
    assert_equal 10, err.line
    assert_includes err.message, "fetch_rows() calls the server: markup that updates in the browser can't wait for it"
  end

  # The browser compiler never emits code it can't translate: each of these was JavaScript that failed in the browser
  # (or did not parse, and stopped every island of the file), and is now a compile error at its line
  def test_untranslatable_ruby_is_a_compile_error_at_its_line
    {
      "MAX_X + n" => "the constant MAX_X isn't available in the browser",
      "n.to_s.tr(\"a\", \"b\")" => "the method tr isn't available in the browser: use gsub instead",
      "@count.to_s + n.to_s" => "can't be translated to JavaScript",
      "n.frozen?" => "the method frozen? isn't available in the browser",
      "[n].each { |x| <b>{x}</b> }" => ".each { ... } gives back the list itself",
      "n.to_s.match?(/(?i)a/)" => "uses Ruby syntax JavaScript doesn't have",
      "mystery(n)" => "mystery isn't available in the browser",
      "[n].map { |x| return x }" => "return inside a block"
    }.each do |expr, message|
      err = assert_raises(Lyn::CompileError, expr) { compile("def P\n  n = state(0)\n  return (\n    <div>\n      <p>{#{expr}}</p>\n      <button onClick={-> { n += 1 }}>+</button>\n    </div>\n  )\nend\n") }
      assert_equal 5, err.line, expr
      assert_includes err.message, message, expr
      assert_includes err.message, "t.lynr:5:"
    end

    # The same error in a handler, at the handler's line, and through `lynr check`
    write("ui/pages/bad.lynr", "def Bad\n  n = state(0)\n  return (\n    <button onClick={-> {\n      n += 1\n      n = n.to_s.squeeze\n    }}>+</button>\n  )\nend\n")
    out, = capture_io { assert_equal 1, Lyn::Cli.run(["check", @dir, "--format=json"]) }
    errors = JSON.parse(out)["errors"]
    assert_equal 1, errors.length
    assert_equal [File.join(@dir, "ui/pages/bad.lynr"), 6], [File.expand_path(errors[0]["file"], @dir), errors[0]["line"]]
    assert_includes errors[0]["message"], "squeeze isn't available in the browser"
  end

  # Common constructs translate, and names the generated code uses itself (s, p, e, new) don't collide with locals
  def test_loops_typed_locals_multi_assign_and_rescue_compile_to_valid_javascript
    cf = compile(<<~'LYNR')
      def Kitchen
        s = state(0)
        new = state([3, 1, 2])
        swap = -> {
          a, b = new[0], new[1]
          a, b = b, a
          e = 0
          default = 1
          i = 0
          while i < 3
            i += 1
            next if i == 2
            e += i
          end
          new.each_with_index { |x, idx| e += x * idx }
          begin
            s = Integer("4x")
          rescue ArgumentError => err
            s = -1
          rescue Lyn::RpcError, TypeError
            s = -2
          else
            s = 0
          ensure
            default += 1
          end
          new = [b, a] + new.drop(2)
          s += e + default
        }
        return (<p onClick={swap}>{s} {new.join(",")}</p>)
      end
    LYNR
    js = cf.js_code
    out, err, status = Open3.capture3("node", "--check", stdin_data: js)
    assert status.success?, "#{err}\n#{out}\n#{js}"
    assert_includes js, "$e = null"
    assert_includes js, "$default = null"
    assert_includes js, "s.new"
    assert_includes js, "continue;"
  end

  # DC-06: a SystemStackError (not a StandardError) fails its request with a 500, in production and development, and
  # through the dev server the client gets that answer instead of a dropped connection
  def test_errors_that_are_not_standard_errors_answer_500
    write("ui/api.lynr", <<~'LYNR')
      def recurse(n)
        recurse(n + 1) + 1
      end

      route "/api/stack", methods: ["GET"]
      def api_stack
        recurse(0)
      end

      route "/api/interrupt", methods: ["GET"]
      def api_interrupt
        raise Interrupt
      end
    LYNR
    write("ui/pages/caller.lynr", <<~'LYNR')
      def recurse_more(n)
        recurse_more(n + 1) + 1
      end

      def deep_rpc(n)
        recurse_more(n)
      end

      def Caller
        n = state(0)
        return (<p onClick={-> { n = deep_rpc(n) }}>{n}</p>)
      end
    LYNR
    app = make_app
    res = app.handle(req("GET", "/api/stack"))
    assert_equal 500, res.status
    assert_equal({ "ok" => false, "error" => "Internal Server Error" }, JSON.parse(Array(res.body).join))
    assert_match(/SystemStackError/, @errors.join)
    assert_equal 500, app.handle(req("GET", "/api/interrupt")).status
    rpc = app.handle(req("POST", "/_lyn/rpc", { "Content-Type" => "application/json", "X-Lyn-Rpc" => "1" },
                         JSON.generate("fn" => "deep_rpc", "args" => [0])))
    assert_equal 500, rpc.status

    ENV["LYN_ENV"] = "development"
    dev = make_app { |cfg| cfg.hot_reload = true }
    body = JSON.parse(Array(dev.handle(req("GET", "/api/stack", from: "127.0.0.1")).body).join)
    assert_equal "SystemStackError", body["exception"]
    assert_match(/stack level too deep/, body["error"])

    with_dev_server(app) do |port|
      status, = raw_request(port, "GET /api/stack HTTP/1.1\r\nHost: x\r\n\r\n")
      assert_equal "HTTP/1.1 500 Internal Server Error", status
    end
  end

  # DC-07, DC-17, DC-19: the dev server's own answers: the documented 413 JSON (before reading the body, with the
  # app's limit for JSON), reason phrases for every status, and 100 Continue for a client that waits for it
  def test_dev_server_limits_reason_phrases_and_expect_continue
    write("ui/api.lynr", <<~'LYNR')
      route "/api/conflict", methods: ["GET"]
      def conflict
        raise Lyn::RpcError.new("taken", 409)
      end

      route "/api/echo", methods: ["POST"]
      def echo(request)
        { "bytes" => request.raw_body.bytesize }
      end
    LYNR
    write("ui/pages/gone.lynr", "def Gone\n  Page.status(410)\n  <p>gone</p>\nend\n")
    app = make_app
    with_dev_server(app) do |port|
      status, headers, body = raw_request(port, "GET /api/conflict HTTP/1.1\r\nHost: x\r\n\r\n")
      assert_equal "HTTP/1.1 409 Conflict", status
      status, = raw_request(port, "GET /gone HTTP/1.1\r\nHost: x\r\n\r\n")
      assert_equal "HTTP/1.1 410 Gone", status

      big = app.project.config.max_body_bytes + 1
      status, headers, body = raw_request(port, "POST /api/echo HTTP/1.1\r\nHost: x\r\nContent-Type: text/csv\r\nContent-Length: #{big}\r\n\r\n")
      assert_equal "HTTP/1.1 413 Payload Too Large", status
      assert_includes headers, "content-type: application/json; charset=utf-8"
      assert_equal({ "ok" => false, "error" => "Request body too large" }, JSON.parse(body))
      json_big = app.project.config.max_json_bytes + 1
      status, = raw_request(port, "POST /api/echo HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: #{json_big}\r\n\r\n")
      assert_equal "HTTP/1.1 413 Payload Too Large", status

      # Expect: 100-continue is answered before the body is sent
      Socket.tcp("127.0.0.1", port, connect_timeout: 2) do |sock|
        sock.write("POST /api/echo HTTP/1.1\r\nHost: x\r\nContent-Type: text/plain\r\nContent-Length: 5\r\nExpect: 100-continue\r\n\r\n")
        assert sock.wait_readable(2), "no 100 Continue"
        assert_equal "HTTP/1.1 100 Continue\r\n", sock.gets
        assert_equal "\r\n", sock.gets
        sock.write("hello")
        assert_equal "HTTP/1.1 200 OK\r\n", sock.gets
        assert_includes sock.read, '{"bytes":5}'
      end
    end
  end

  # DC-08 and the JSON rules: a body that isn't JSON, or is nested deeper than 64 levels, or has a number no Float
  # holds, is a documented 400 on every path (req.json, req.params, RPC); NaN and Infinity in a response are null
  def test_invalid_json_is_a_400_and_non_finite_numbers_are_null
    write("ui/api.lynr", <<~'LYNR')
      route "/api/json", methods: ["POST"]
      def parse_it(request)
        { "class" => request.json.class.name }
      end

      route "/api/params", methods: ["POST"]
      def params_it(request)
        { "keys" => request.params.keys }
      end

      route "/api/nan", methods: ["GET"]
      def nan_it
        { "nan" => Float::NAN, "inf" => [1.0 / 0], "ok" => 1.5 }
      end
    LYNR
    write("ui/pages/caller.lynr", "def echo_rpc(value)\n  value\nend\n\ndef Caller\n  n = state(0)\n  return (<p onClick={-> { n = echo_rpc(n) }}>{n}</p>)\nend\n")
    app = make_app
    json = { "Content-Type" => "application/json" }
    post = ->(path, body) { app.handle(req("POST", path, json, body)) }

    assert_equal({ "class" => "Array" }, JSON.parse(Array(post.("/api/json", "[" * 64 + "]" * 64).body).join))
    {
      "[" * 65 + "]" * 65 => "Invalid JSON body: nested deeper than 64 levels",
      '{"b":1e400}' => "Invalid JSON body: a number is too large for a Float",
      "{bad" => "Invalid JSON body:"
    }.each do |body, message|
      %w[/api/json /api/params].each do |path|
        res = post.(path, body)
        assert_equal 400, res.status, "#{path} #{body[0, 20]}"
        data = JSON.parse(Array(res.body).join)
        assert_equal false, data["ok"]
        assert data["error"].start_with?(message), data["error"]
      end
    end
    assert_equal({ "class" => "NilClass" }, JSON.parse(Array(post.("/api/json", "").body).join))
    # A lone UTF-16 surrogate (JavaScript strings can hold one) becomes U+FFFD
    assert_equal 200, post.("/api/json", '["\ud800"]').status

    deep = "[" * 70 + "1" + "]" * 70
    rpc = app.handle(req("POST", "/_lyn/rpc", json.merge("X-Lyn-Rpc" => "1"), "{\"fn\":\"echo_rpc\",\"args\":[#{deep}]}"))
    assert_equal 400, rpc.status
    assert_includes Array(rpc.body).join, "nested deeper than 64 levels"

    res = app.handle(req("GET", "/api/nan"))
    assert_equal 200, res.status
    assert_equal({ "nan" => nil, "inf" => [nil], "ok" => 1.5 }, JSON.parse(Array(res.body).join))
  end

  # DC-13: repeated query keys: query keeps the last, query_all has them all
  def test_query_all_has_every_value_of_a_key
    r = req("GET", "/x?a=1&a=2&tag[]=x&tag[]=y&b=")
    assert_equal({ "a" => "2", "tag[]" => "y", "b" => "" }, r.query)
    assert_equal({ "a" => %w[1 2], "tag[]" => %w[x y], "b" => [""] }, r.query_all)
  end

  # DC-16: a page that raises answers an HTML page, not JSON: a plain one in production, the error in development
  def test_a_page_that_raises_answers_html
    write("ui/pages/boom.lynr", "def Boom\n  raise \"page exploded: secret=xyz\"\n  <p>x</p>\nend\n")
    res = make_app.handle(req("GET", "/boom", { "Accept" => "*/*" }))
    assert_equal 500, res.status
    assert_includes res.headers["content-type"], "text/html"
    body = Array(res.body).join
    assert_includes body, "500 Internal Server Error"
    refute_includes body, "secret=xyz"

    ENV["LYN_ENV"] = "development"
    dev = make_app { |cfg| cfg.hot_reload = true }
    res = dev.handle(req("GET", "/boom", { "Accept" => "*/*" }, from: "127.0.0.1"))
    assert_equal 500, res.status
    assert_includes res.headers["content-type"], "text/html"
    assert_includes Array(res.body).join, "page exploded"
  end

  # The examples the docs gained for these findings, as the docs show them

  # docs/browser-stdlib.md "Loops, next and break"
  def test_doc_loop_example
    skip "node not installed" unless node?
    write("ui/pages/loop_demo.lynr", doc_example("docs/browser-stdlib.md", "def LoopDemo"))
    texts = browse("/loop-demo", watch: ["p"], action: { selector: "button", type: "click" })
    assert_equal ["3|- 20 - 40"] * 3, texts["p"]
  end

  # docs/browser-stdlib.md "Errors in the Browser": a handler rescues Lyn::ValidationError and shows each field's message
  def test_doc_rescue_example
    skip "node not installed" unless node?
    button = doc_example("docs/browser-stdlib.md", "rescue Lyn::ValidationError => e")
    write("ui/pages/profile.lynr", <<~LYNR)
      def save_profile(form)
        raise Lyn::ValidationError.new({ "email" => ["is invalid"] }) unless form["email"].to_s.include?("@")
        true
      end

      def Profile
        form = state({ "email" => "nope" })
        errors = state({})
        flash = state("")
        return (
          <div>
            #{button.gsub("\n", "\n    ")}
            <p class="errors">{(errors["email"] || []).join(", ")}</p>
            <p class="flash">{flash}</p>
          </div>
        )
      end
    LYNR
    texts = browse("/profile", watch: ["p.errors", "p.flash"], action: { selector: "button", type: "click" },
                               rpc: { "fn" => "save_profile", "args" => [{ "email" => "nope" }] })
    assert_equal ["", "", "is invalid"], texts["p.errors"]
    assert_equal ["", "", ""], texts["p.flash"]
  end

  # docs/auth-and-middleware.md "Keeping a visitor's data across pages"
  def test_doc_wizard_example
    code = doc_example("docs/auth-and-middleware.md", "# ui/pages/wizard/step1.lynr")
    code.split(/^(?=# ui\/)/).each { |part| write(part[/\A# (\S+)/, 1], part) }
    users = { "7" => { "id" => 7 } }
    app = make_app { |cfg| cfg.auth_resolver = ->(r) { users[r.header("x-user").to_s] } }
    signed_in = { "X-User" => "7" }
    rpc = lambda do |name|
      app.handle(req("POST", "/_lyn/rpc", signed_in.merge("Content-Type" => "application/json", "X-Lyn-Rpc" => "1"),
                     JSON.generate("fn" => "save_step1", "args" => [name])))
    end

    res = rpc.("  ")
    assert_equal 422, res.status
    assert_equal({ "errors" => { "name" => ["can't be blank"] } }, JSON.parse(Array(res.body).join)["data"])
    res = rpc.(" Ada ")
    assert_equal 200, res.status
    assert_includes Array(res.body).join, "/wizard/step2"
    page = app.handle(req("GET", "/wizard/step2", signed_in))
    assert_equal 200, page.status
    assert_includes Array(page.body).join, "Hello Ada, one more step."
    assert_includes Array(app.handle(req("GET", "/wizard/step1", signed_in)).body).join, 'value="Ada"'
    refute_equal 200, app.handle(req("GET", "/wizard/step2")).status

    return unless node?

    # In the browser: an empty name shows the server's message under the field
    Lyn::Cache.forget("wizard:7")
    texts = browse("/wizard/step1", app: app, headers: signed_in, watch: ["p.error"],
                                    action: { selector: "form", type: "submit" },
                                    rpc: { "fn" => "save_step1", "args" => [""] })
    assert_equal ["", "", "can't be blank"], texts["p.error"]
  end

  private

  def node?
    system("node", "-v", out: File::NULL, err: File::NULL)
  end

  # The code block of a doc that contains `marker`
  def doc_example(doc, marker)
    blocks = File.read(File.expand_path("../#{doc}", __dir__)).scan(/^```ruby\n(.*?)^```/m).flatten
    blocks.find { |b| b.include?(marker) } or flunk "no example with #{marker} in #{doc}"
  end

  # Renders path, runs it in the fake browser (answering the server function call `rpc` as the app does), and gives
  # each watched selector's texts: [server, hydrated, after the action]
  def browse(path, watch:, action:, rpc: nil, app: nil, headers: {})
    app ||= make_app
    res = app.handle(req("GET", path, headers))
    assert_equal 200, res.status, Array(res.body).join
    pages = { path => { status: 200, headers: res.headers, body: Array(res.body).join } }
    if rpc
      r = app.handle(req("POST", "/_lyn/rpc", headers.merge("Content-Type" => "application/json", "X-Lyn-Rpc" => "1"),
                         JSON.generate(rpc)))
      pages["/_lyn/rpc"] = { status: r.status, headers: r.headers, body: Array(r.body).join }
    end
    file = File.join(@dir, "pages.json")
    File.write(file, JSON.generate(pages))
    out, = Timeout.timeout(60) do
      Open3.capture2e("node", File.join(__dir__, "js/doc_challenge.js"), file, File.join(__dir__, "../runtime/dist"), path,
                      JSON.generate(watch: watch, action: action))
    end
    result = JSON.parse(out.lines.last.to_s)
    refute result["fatal"], result["fatal"]
    assert_empty result["errors"], out
    result["texts"]
  end

  def write(rel, code)
    path = File.join(@dir, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, code)
  end

  def compile(src)
    Lyn::Compiler::FileCompiler.compile_source(src, file: "t.lynr")
  end

  def make_app
    app = Lyn::Http::App.from_config(@dir)
    @errors = []
    app.project.config.error_logger = ->(e, _r) { @errors << "#{e.class}: #{e.message}" }
    yield app.project.config if block_given?
    app
  end

  def req(method, path, headers = {}, body = "", from: "203.0.113.5")
    Lyn::Http::Request.build(method: method, path: path, headers: headers, body: body, remote_addr: from)
  end

  def with_dev_server(app)
    server = Lyn::Http::DevServer.new(app, host: "127.0.0.1", port: 0)
    thread = Thread.new do
      $stdout = StringIO.new
      server.start
    end
    Timeout.timeout(5) { sleep 0.02 until server.port.positive? }
    yield server.port
  ensure
    server&.stop
    thread&.join(2)
    $stdout = STDOUT
  end

  # [status line, header lines, body] of one request on a fresh connection
  def raw_request(port, head)
    Socket.tcp("127.0.0.1", port, connect_timeout: 2) do |sock|
      sock.write(head)
      raw = Timeout.timeout(10) { sock.read }
      head_part, body = raw.split("\r\n\r\n", 2)
      lines = head_part.split("\r\n")
      [lines.first, lines.drop(1), body.to_s]
    end
  end
end
