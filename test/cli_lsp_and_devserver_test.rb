# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "net/http"
require "open3"
require "json"
require_relative "../lib/lyn_rails"
require_relative "../lib/lyn/cli"
require_relative "../lib/lyn/lsp/server"

class CliLspAndDevServerTest < Minitest::Test
  def test_cli_new_check_list_cache_and_clear
    Dir.mktmpdir("lynr_cli") do |dir|
      app_dir = File.join(dir, "demo")
      assert_equal 0, capture_stdout { Lyn::Cli.run(["new", app_dir]) }
      assert File.file?(File.join(app_dir, "lyn.json"))
      assert File.file?(File.join(app_dir, "ui/pages/index.lynr"))

      check_out = +""
      code = capture_stdout(check_out) { Lyn::Cli.run(["check", app_dir, "--format=json"]) }
      assert_equal 0, code
      parsed = JSON.parse(check_out)
      assert_equal true, parsed["ok"]
      assert_equal 3, parsed["files"]

      list_out = +""
      assert_equal 0, capture_stdout(list_out) { Lyn::Cli.run(["list", app_dir, "--json"]) }
      listed = JSON.parse(list_out)
      assert_includes listed["rpcs"], "greet_server"

      assert_equal 0, capture_stdout { Lyn::Cli.run(["cache", app_dir]) }
      assert Dir.exist?(File.join(app_dir, ".lyn-cache/compiled"))
      assert_equal 0, capture_stdout { Lyn::Cli.run(["clear", app_dir]) }
      refute Dir.exist?(File.join(app_dir, ".lyn-cache"))
    end
  end

  def test_lsp_server_diagnostics_symbols_completions_and_hover
    out = StringIO.new
    srv = Lyn::Lsp::Server.new(input: StringIO.new, output: out)

    init = srv.handle_message("id" => 1, "method" => "initialize", "params" => {})
    assert_equal "lynr-lsp", init.dig("result", "serverInfo", "name")
    assert_equal true, init.dig("result", "capabilities", "documentSymbolProvider")

    # Open valid .lynr document -> empty diagnostics + symbols
    uri = "file:///tmp/sample.lynr"
    src = <<~'LYNR'
      def save_x(v)
        v
      end
      def Counter
        c = state(0)
        return <button onClick={-> { c = save_x(c + 1) }}>{c}</button>
      end
    LYNR
    srv.handle_message("method" => "textDocument/didOpen", "params" => { "textDocument" => { "uri" => uri, "text" => src } })
    assert_includes out.string, '"diagnostics":[]'

    syms = srv.handle_message("id" => 2, "method" => "textDocument/documentSymbol", "params" => { "textDocument" => { "uri" => uri } })
    names = syms["result"].map { |s| s["name"] }
    assert_includes names, "Counter"
    assert_includes names, "save_x"

    hover = srv.handle_message("id" => 3, "method" => "textDocument/hover", "params" => { "textDocument" => { "uri" => uri }, "position" => { "line" => 4, "character" => 8 } })
    assert_includes hover.dig("result", "contents", "value"), "state(initial)"

    # Open broken .lynr document -> diagnostic published
    bad_uri = "file:///tmp/bad.lynr"
    srv.handle_message("method" => "textDocument/didOpen", "params" => { "textDocument" => { "uri" => bad_uri, "text" => "def Bad\n  <div><span></div>\nend" } })
    assert_includes out.string, "Mismatched closing tag"
  end

  def test_live_dev_server_serves_http_and_rpc
    taskboard = File.expand_path("../examples/taskboard", __dir__)
    app = Lyn::Http::App.from_config(taskboard, hot: false)
    server = Lyn::Http::DevServer.new(app, host: "127.0.0.1", port: 0)
    thread = Thread.new { capture_stdout { server.start } }

    # Wait briefly for TCPServer to bind
    sleep 0.05 until server.port > 0

    res = Net::HTTP.get_response(URI("http://127.0.0.1:#{server.port}/api/health"))
    assert_equal "200", res.code
    assert_equal true, JSON.parse(res.body)["ok"]

    html_res = Net::HTTP.get_response(URI("http://127.0.0.1:#{server.port}/"))
    assert_equal "200", html_res.code
    assert_includes html_res.body, "Ruby TaskBoard"

    # Real HTTP RPC POST
    uri = URI("http://127.0.0.1:#{server.port}/_lyn/rpc")
    req = Net::HTTP::Post.new(uri, { "Content-Type" => "application/json", "X-Lyn-Rpc" => "1" })
    req.body = JSON.generate({ "fn" => "list_tasks", "args" => [] })
    rpc_res = Net::HTTP.start(uri.host, uri.port) { |http| http.request(req) }
    assert_equal "200", rpc_res.code
    assert_equal true, JSON.parse(rpc_res.body)["ok"]
  ensure
    server&.stop
    thread&.join(1)
  end

  def test_browser_js_runtime_hydration_and_reactivity_in_node
    # Compiles a real .lynr component, renders SSR HTML, executes runtime/dist/lyn.js + rb.json + compiled JS
    # in Node with a lightweight DOM mock, triggers events, and verifies DOM text/attr/RPC updates!
    src = <<~'LYNR'
      def save_name(name)
        "Saved #{name.upcase}"
      end

      def Counter(initial: 2)
        count = state(initial)
        name = state("ruby")
        status = state("")
        double = count * 2

        return (
          <section>
            <p>{count} / {double} / {name.upcase}</p>
            <button onClick={-> { count += 1 }}>+</button>
            <button onClick={-> { status = save_name(name) }} disabled={name.strip.empty?}>Save</button>
            <span>{status}</span>
          </section>
        )
      end
    LYNR

    cf = Lyn::Compiler::FileCompiler.compile_source(src, file: "node_check.lynr")
    lyn_js = Lyn::Runtime::BrowserRuntime.dist_file("lyn.js")
    rb_js = Lyn::Runtime::BrowserRuntime.rb_bundle_for(cf.used_rb)

    harness = <<~JS
      // Minimal DOM harness verifying real runtime/dist/lyn.js hydration + state/derived/RPC updates
      const listeners = new Map();
      class NodeMock {
        constructor(type, val) { this.nodeType = type; this.nodeValue = val || ''; this.parentNode = null; this.childNodes = []; }
        get nextSibling() {
          if (!this.parentNode) return null;
          const i = this.parentNode.childNodes.indexOf(this);
          return this.parentNode.childNodes[i + 1] || null;
        }
        get parentElement() { return this.parentNode && this.parentNode.nodeType === 1 ? this.parentNode : null; }
      }
      class ElMock extends NodeMock {
        constructor(tag, attrs = {}) {
          super(1);
          this.tagName = tag.toUpperCase();
          this.attrs = Object.assign({}, attrs);
          this.isConnected = true;
        }
        append(child) { child.parentNode = this; this.childNodes.push(child); return child; }
        insertBefore(node, ref) {
          node.parentNode = this;
          const idx = ref ? this.childNodes.indexOf(ref) : -1;
          if (idx === -1) this.childNodes.push(node); else this.childNodes.splice(idx, 0, node);
        }
        hasAttribute(k) { return Object.prototype.hasOwnProperty.call(this.attrs, k); }
        getAttribute(k) { return this.attrs[k] ?? null; }
        setAttribute(k, v) { this.attrs[k] = String(v); }
        removeAttribute(k) { delete this.attrs[k]; }
        closest(sel) {
          let cur = this;
          while (cur) {
            if (sel === '[data-pe-id]' && cur.hasAttribute('data-pe-id')) return cur;
            cur = cur.parentElement;
          }
          return null;
        }
        querySelectorAll(sel) {
          const out = [];
          const walk = (n) => {
            for (const c of n.childNodes) {
              if (c.nodeType === 1) {
                if (sel === '[data-pe-e]' && c.hasAttribute('data-pe-e')) out.push(c);
                if (sel === '[data-pe-id]' && c.hasAttribute('data-pe-id')) out.push(c);
                if (sel === '[data-pe-h]' && c.hasAttribute('data-pe-h')) out.push(c);
                walk(c);
              }
            }
          };
          walk(this);
          return out;
        }
        addEventListener(ev, fn) {
          const key = this.attrs['data-pe-e'] + ':' + ev;
          listeners.set(key, fn);
        }
      }

      const root = new ElMock('section', { 'data-pe-id': 'i1', 'data-pe-comp': 'Counter' });
      const p = root.append(new ElMock('p'));
      p.append(new NodeMock(8, 'pe:t:0')); const t0 = p.append(new NodeMock(3, '2'));
      p.append(new NodeMock(8, 'pe:t:1')); const t1 = p.append(new NodeMock(3, '4'));
      p.append(new NodeMock(8, 'pe:t:2')); const t2 = p.append(new NodeMock(3, 'RUBY'));
      const btnInc = root.append(new ElMock('button', { 'data-pe-e': '0' }));
      const btnSave = root.append(new ElMock('button', { 'data-pe-e': '1' }));
      const span = root.append(new ElMock('span'));
      span.append(new NodeMock(8, 'pe:t:3')); const t3 = span.append(new NodeMock(3, ''));

      globalThis.Node = { ELEMENT_NODE: 1, TEXT_NODE: 3, COMMENT_NODE: 8 };
      globalThis.NodeFilter = { SHOW_COMMENT: 128 };
      globalThis.window = globalThis;
      globalThis.document = {
        readyState: 'complete',
        title: '',
        querySelector(sel) {
          if (sel.includes('data-pe-state="i1"')) {
            return { textContent: JSON.stringify({ state: { count: 2, name: 'ruby', status: '' }, props: { initial: 2 } }) };
          }
          return null;
        },
        querySelectorAll(sel) { return sel === '[data-pe-id]' ? [root] : []; },
        createTextNode(s) { return new NodeMock(3, s); },
        createTreeWalker(r) {
          const comments = [];
          const walk = (n) => { for (const c of n.childNodes) { if (c.nodeType === 8) comments.push(c); if (c.nodeType === 1) walk(c); } };
          walk(r);
          let i = 0;
          return { nextNode: () => comments[i++] || null };
        }
      };

      #{lyn_js}
      __lyn.callServer = async (fn, args) => {
        if (fn === 'save_name') return 'Saved ' + String(args[0]).toUpperCase();
        throw new Error('unexpected rpc ' + fn);
      };
      #{rb_js}
      #{cf.js_code}

      (async () => {
        // Click +1 button -> count 2->3, derived double 4->6!
        listeners.get('0:click')({});
        await new Promise((r) => setTimeout(r, 10));
        if (t0.nodeValue !== '3' || t1.nodeValue !== '6' || t2.nodeValue !== 'RUBY') {
          throw new Error('Reactivity mismatch: ' + JSON.stringify([t0.nodeValue, t1.nodeValue, t2.nodeValue]));
        }
        // Click Save -> auto-awaited server RPC updates status!
        await listeners.get('1:click')({});
        await new Promise((r) => setTimeout(r, 10));
        if (t3.nodeValue !== 'Saved RUBY') {
          throw new Error('RPC update mismatch: ' + t3.nodeValue);
        }
        console.log('NODE_HYDRATION_OK');
      })().catch((e) => { console.error(e); process.exit(1); });
    JS

    out, err, status = Open3.capture3("node", stdin_data: harness)
    assert status.success?, "Node hydration test failed:\nSTDERR: #{err}\nSTDOUT: #{out}"
    assert_includes out, "NODE_HYDRATION_OK"
  end

  private

  def capture_stdout(buf = +"")
    orig = $stdout
    $stdout = StringIO.new(buf)
    yield
  ensure
    $stdout = orig
  end
end
