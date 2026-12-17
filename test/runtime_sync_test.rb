# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "open3"
require "timeout"
require_relative "../lib/lyn_rails"

# The browser runtime shared with Lyn PHP (runtime/{lyn,blocks,components,call,hmr}.js), run on what Lyn Rails
# compiles and renders: call()'s error_data and code, the server's text kept on hydration, focus on keyed moves, and
# islands that fail on their own.
class RuntimeSyncTest < Minitest::Test
  ENV_KEYS = %w[LYN_APP_SECRET RACK_ENV RAILS_ENV APP_ENV LYN_ENV].freeze

  def setup
    @saved_env = ENV_KEYS.to_h { |k| [k, ENV.delete(k)] }
    Lyn.reset!
    @dir = Dir.mktmpdir("lyn_rt")
    File.write(File.join(@dir, "lyn.json"), JSON.generate("sources" => ["ui"], "pages" => "ui/pages"))
  end

  def teardown
    Lyn.reset!
    @saved_env.each { |k, v| v ? ENV[k] = v : ENV.delete(k) }
    FileUtils.rm_rf(@dir)
  end

  # --- call(): error_data and code ---

  def test_call_slots_compile_to_the_runtime_names
    cf = compile(<<~'LYNR')
      def Slots
        data, status, error, loading, run, progress, error_data, code = call("/api/x", method: "POST")
        return (<p onClick={run}>{data}{status}{error}{loading}{progress}{error_data}{code}</p>)
      end
    LYNR
    assert_includes cf.js_code,
                    '{"data":"data","status":"status","error":"error","loading":"loading","progress":"progress",' \
                    '"errorData":"error_data","code":"code"}'
    # On the server, before any request: nil and 0
    assert_includes cf.ruby_code, "error_data = nil"
    assert_includes cf.ruby_code, "code = 0"

    skipped = compile(<<~'LYNR')
      def Skipped
        data, _s, _e, _l, run, _p, _d, code = call("/api/x")
        return (<p onClick={run}>{data}{code}</p>)
      end
    LYNR
    assert_includes skipped.js_code, 'vars: {"data":"data","code":"code"}'
  end

  # docs/components.md "Showing Each Field's Error": a 422's per-field errors and the status code, for a URL call()
  def test_doc_waitlist_example_shows_each_fields_error_and_the_status
    skip "node not installed" unless node?
    write_doc_example("docs/components.md", "# ui/api/waitlist.lynr")
    write_doc_example("docs/components.md", "# ui/pages/waitlist.lynr")
    app = make_app
    bad = app.handle(req("POST", "/api/waitlist", { "Content-Type" => "application/json" }, JSON.generate("email" => "nope")))
    assert_equal 422, bad.status
    good = app.handle(req("POST", "/api/waitlist", { "Content-Type" => "application/json" }, JSON.generate("email" => "a@b.co")))
    assert_equal 200, good.status

    watch = ["p.field-error", "p.error", "p.ok"]
    submit = { selector: "form", type: "submit" }
    # The 422 first, then the next request (answered 200): error_data goes back to nil
    texts = browse_raw("/waitlist", app: app, watch: watch, actions: [submit, submit],
                                  pages: { "/api/waitlist" => [bad, good] }, errors: true)["texts"]
    assert_equal ["", "", "must be a valid email", ""], texts["p.field-error"]
    assert_equal ["", "", "Validation failed (HTTP 422)", ""], texts["p.error"]
    assert_equal ["", "", "", "On the list as a@b.co (HTTP 200)"], texts["p.ok"]
  end

  def test_call_code_and_error_data_for_other_answers
    skip "node not installed" unless node?
    write("ui/pages/codes.lynr", <<~'LYNR')
      def Codes
        _d, status, error, _l, run, _p, error_data, code = call("/api/thing", method: "POST")
        return (
          <div>
            <p class="out">{status}|{error}|{JSON.generate(error_data)}|{code}</p>
            <button onClick={-> { run.call({ "a" => 1 }) }}>go</button>
          </div>
        )
      end
    LYNR
    run = lambda do |answer|
      browse_raw("/codes", watch: ["p.out"], actions: [{ selector: "button", type: "click" }],
                           pages: { "/api/thing" => [answer] }, errors: true)["texts"]["p.out"]
    end
    # A JSON error with only "errors", one with neither, and one that isn't JSON
    errors_only = { status: 400, headers: { "Content-Type" => "application/json" }, body: '{"errors":{"a":["bad"]}}' }
    assert_equal ["idle||null|0"] * 2 + ['error|HTTP 400|{"errors":{"a":["bad"]}}|400'], run.(errors_only)
    plain = { status: 404, headers: { "Content-Type" => "application/json" }, body: '{"ok":false,"error":"Gone"}' }
    assert_equal "error|Gone|null|404", run.(plain).last
    text = { status: 503, headers: { "Content-Type" => "text/plain" }, body: "Down for maintenance" }
    assert_equal "error|Down for maintenance|null|503", run.(text).last
    created = { status: 201, headers: { "Content-Type" => "application/json" }, body: '{"id":1}' }
    assert_equal "success||null|201", run.(created).last
  end

  # A server function that raises Lyn::ValidationError: error_data is its data, code its 422
  def test_call_error_data_from_a_server_function
    skip "node not installed" unless node?
    write("ui/pages/fn_errors.lynr", <<~'LYNR')
      def save_name(name)
        raise Lyn::ValidationError.new({ "name" => ["can't be blank"] }) if name.to_s.strip.empty?
        name
      end

      def FnErrors
        _d, status, _e, _l, save, _p, error_data, code = call(->(name) { save_name(name) })
        return (
          <div>
            <p class="out">{status} {code} {error_data ? error_data["errors"]["name"].join : "-"}</p>
            <button onClick={-> { save.call("  ") }}>save</button>
          </div>
        )
      end
    LYNR
    out = browse_raw("/fn-errors", watch: ["p.out"], actions: [{ selector: "button", type: "click" }],
                                   rpc: { "fn" => "save_name", "args" => ["  "] }, errors: true)
    assert_equal ["idle 0 -", "idle 0 -", "error 422 can't be blank"], out["texts"]["p.out"]
    assert_equal ["[Lyn] <FnErrors> call() failed: LynServerError: Validation failed"], out["errors"]
  end

  # --- Hydration keeps the server's text ---

  # Ruby writes 2.0 and 9007199254740993; the browser holds 2 and 9007199254740992. Hydration keeps what the server
  # wrote (a text binding, and a row of a list) without lyn.keepServerText, also after an update that doesn't change it
  def test_hydration_keeps_whole_floats_and_big_integers
    skip "node not installed" unless node?
    write("ui/pages/nums.lynr", <<~'LYNR')
      def Nums
        n = state(0)
        price = state(2.0)
        big = state(9007199254740993)
        rows = state([2.0, 9007199254740993, 1.5])
        return (
          <main>
            <p class="price">{price}</p>
            <p class="big">{big}</p>
            <ul class="rows">{rows.each_with_index.map { |r, i| <li class="row" key={i}>{r}</li> }}</ul>
            <button onClick={-> { n += 1 }}>bump</button>
          </main>
        )
      end
    LYNR
    texts = browse("/nums", watch: ["p.price", "p.big", "li.row"], actions: [{ selector: "button", type: "click" }])
    # (the click changes n, which none of them reads)
    assert_equal ["2.0"] * 3, texts["p.price"]
    assert_equal ["9007199254740993"] * 3, texts["p.big"]
    # A list's rows keep it until their values change
    assert_equal ["2.0|9007199254740993|1.5"] * 3, texts["li.row"]
    # The page never asks to keep all text: the runtime doesn't need it for Rails
    refute_match(/keepServerText\s*=/, render("/nums"))
  end

  RUNS = <<~'LYNR'
    def Runs
      n = state(0)
      m = state(0)
      price = state(2.0)
      big = state(9007199254740993)
      return (
        <main>
          {n >= 0 ? <p class="zeros">{n}{n}</p> : nil}
          {n >= 0 ? <p class="mixed">{price}/{big}</p> : nil}
          {n >= 0 ? <p class="joined">{n}{price} and {m}</p> : nil}
          <p class="plain">{price} {big}</p>
          <p class="other">{m}</p>
          <button class="other" onClick={-> { m += 1 }}>other</button>
          <button class="value" onClick={-> { price = 3.5 }}>value</button>
        </main>
      )
    end
  LYNR

  # The server writes the values next to each other in a block as one text node ("00" for {n}{n}); hydration matches
  # each value with its piece of that text, so nothing is written twice, with lyn.keepServerText off and on
  def test_hydration_of_values_written_as_one_text
    skip "node not installed" unless node?
    write("ui/pages/runs.lynr", RUNS)
    watch = ["p.zeros", "p.mixed", "p.joined", "p.plain", "p.other"]
    actions = [{ selector: "button.other", type: "click" }, { selector: "button.value", type: "click" }]
    keep_all = ->(html) { html.sub("<script data-lyn-components>", "<script data-lyn-components>__lyn.keepServerText = true;</script>\\0") }
    [nil, keep_all].each do |edit|
      how = edit ? "with keepServerText" : "without keepServerText"
      texts = browse("/runs", watch: watch, actions: actions, edit: edit)
      # [server, hydrated, after m changed, after price changed]
      assert_equal ["00"] * 4, texts["p.zeros"], how
      assert_equal ["2.0/9007199254740993"] * 3 + ["3.5/9007199254740993"], texts["p.mixed"], how
      assert_equal ["02.0 and 0", "02.0 and 0", "02.0 and 1", "03.5 and 1"], texts["p.joined"], how
      # A plain text binding keeps the server's numbers through an update that doesn't change them (big, also when
      # price changes)
      assert_equal ["2.0 9007199254740993"] * 3 + ["3.5 9007199254740993"], texts["p.plain"], how
      assert_equal %w[0 0 1 1], texts["p.other"], how
    end
  end

  # --- Focus on keyed moves ---

  def test_focus_and_caret_stay_on_a_keyed_row_that_moves
    skip "node not installed" unless node?
    write("ui/pages/reorder.lynr", <<~'LYNR')
      def Reorder
        rows = state([{ "id" => 1, "n" => "a" }, { "id" => 2, "n" => "b" }, { "id" => 3, "n" => "c" }])
        return (
          <div>
            <ul>{rows.map { |r| <li class="row" key={r["id"]}>{r["n"]}<input class={"in" + r["n"]} value={r["n"]} /></li> }}</ul>
            <button onClick={-> { rows = rows.drop(1) + rows.first(1) }}>a to the end</button>
          </div>
        )
      end
    LYNR
    out = browse_raw("/reorder", watch: ["li.row"],
                                 actions: [{ selector: "input.inb", type: "focus", caret: 1 },
                                           { selector: "input.ina", type: "focus", caret: 1 },
                                           { selector: "button", type: "click" }])
    # (a moved to the end: a browser takes the focus from an element it moves)
    assert_equal "b|c|a", out["texts"]["li.row"].last
    html, same = out["active"].last
    assert same, "the focused input itself keeps the focus after its row moved: #{out["active"].inspect}"
    assert_includes html, 'class="ina"'
    assert_equal [1, 1], out["caret"], "its caret is put back where it was, once"
  end

  # --- Islands fail on their own ---

  ISLANDS = <<~'LYNR'
    def check(x)
      raise ArgumentError, "boom #{x}" if x == 7
      "ok #{x}"
    end

    def Breaks
      n = state(0)
      return (
        <div>
          <p class="a-text">{check(n)}</p>
          <ul class="a-list">{[n].map { |v| <li key={v}>{check(v)}</li> }}</ul>
          <p class="a-other">{n + 1}</p>
          <button class="a-break" onClick={-> { n = 7 }}>break</button>
        </div>
      )
    end

    def Works
      m = state(0)
      return (<div><p class="b-text">{m}</p><button class="b-bump" onClick={-> { m += 1 }}>+</button></div>)
    end

    def Islands
      return (<main><Breaks /><Works /></main>)
    end
  LYNR

  def test_an_island_that_fails_to_update_leaves_its_other_bindings_and_islands_working
    skip "node not installed" unless node?
    write("ui/pages/islands.lynr", ISLANDS)
    out = browse_raw("/islands", watch: ["p.a-text", "ul.a-list", "p.a-other", "p.b-text"],
                                 actions: [{ selector: "button.a-break", type: "click" },
                                           { selector: "button.b-bump", type: "click" }], errors: true)
    texts = out["texts"]
    assert_equal "ok 0", texts["p.a-text"].last, "a binding that raised keeps its text"
    assert_equal "ok 0", texts["ul.a-list"].last, "a list that raised keeps its rows"
    assert_equal ["1", "1", "8", "8"], texts["p.a-other"], "the island's other bindings still update"
    assert_equal ["0", "0", "0", "1"], texts["p.b-text"], "the other island still works"
    refute_empty out["errors"]
    assert out["errors"].all? { |e| e.include?("Breaks") }, out["errors"].inspect
  end

  def test_an_island_that_fails_to_hydrate_leaves_the_others_working
    skip "node not installed" unless node?
    write("ui/pages/islands.lynr", ISLANDS)
    # The page carries state its markup can't show in the browser (a page cached before a change)
    out = browse_raw("/islands", watch: ["p.a-text", "p.b-text"], actions: [{ selector: "button.b-bump", type: "click" }],
                                 errors: true, edit: ->(html) { html.sub('{"state":{"n":0}', '{"state":{"n":7}') })
    assert_equal ["0", "0", "1"], out["texts"]["p.b-text"]
    refute_empty out["errors"]
    assert out["errors"].all? { |e| e.include?("Breaks") }, out["errors"].inspect
  end

  private

  def node?
    system("node", "-v", out: File::NULL, err: File::NULL)
  end

  # Writes the code block of a doc that starts with `# <path>` to that path
  def write_doc_example(doc, marker)
    blocks = File.read(File.expand_path("../#{doc}", __dir__)).scan(/^```ruby\n(.*?)^```/m).flatten
    code = blocks.find { |b| b.start_with?(marker) } or flunk "no example starting with #{marker} in #{doc}"
    write(marker.delete_prefix("# "), code)
  end

  def render(path, app: nil)
    res = (app || make_app).handle(req("GET", path))
    assert_equal 200, res.status, Array(res.body).join
    Array(res.body).join
  end

  def browse(path, watch:, actions:, **opts)
    out = browse_raw(path, watch: watch, actions: actions, **opts)
    out["texts"]
  end

  # Renders path, runs it in the fake browser and gives {"texts" => {selector => [server, hydrated, after each
  # action...]}, "active", "caret", "errors"}. pages: other paths the browser fetches, each with the answers to give in
  # turn (responses, or {status:, headers:, body:}). rpc: a server function call to answer as the app does. errors:
  # whether errors are expected (otherwise there must be none). edit: changes the page's HTML before the browser loads it.
  def browse_raw(path, watch:, actions:, app: nil, pages: {}, rpc: nil, errors: false, edit: nil)
    app ||= make_app
    body = render(path, app: app)
    body = edit.(body) if edit
    served = { path => { status: 200, headers: {}, body: body } }
    pages.each { |p, answers| served[p] = answers.map { |a| page_of(a) } }
    if rpc
      r = app.handle(req("POST", "/_lyn/rpc", { "Content-Type" => "application/json", "X-Lyn-Rpc" => "1" },
                         JSON.generate(rpc)))
      served["/_lyn/rpc"] = page_of(r)
    end
    file = File.join(@dir, "pages.json")
    File.write(file, JSON.generate(served))
    out, = Timeout.timeout(60) do
      Open3.capture2e("node", File.join(__dir__, "js/doc_challenge.js"), file, File.join(__dir__, "../runtime/dist"), path,
                      JSON.generate(watch: watch, actions: actions))
    end
    result = JSON.parse(out.lines.last.to_s)
    refute result["fatal"], result["fatal"]
    # (the console's messages: each also comes as a lyn:error event, whose detail prints as [object Object])
    result["errors"] = result["errors"].reject { |e| e == "[object Object]" }
    assert_empty result["errors"], out unless errors
    result
  end

  def page_of(res)
    return res if res.is_a?(Hash)

    { status: res.status, headers: res.headers, body: Array(res.body).join }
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
    app.project.config.error_logger = ->(e, _r) {}
    app
  end

  def req(method, path, headers = {}, body = "")
    Lyn::Http::Request.build(method: method, path: path, headers: headers, body: body, remote_addr: "203.0.113.5")
  end
end
