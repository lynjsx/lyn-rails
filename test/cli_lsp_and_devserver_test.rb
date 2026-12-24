# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "net/http"
require "open3"
require "json"
require_relative "../lib/lyn_ruby"
require_relative "../lib/lyn/cli"
require_relative "../lib/lyn/lsp/server"
require_relative "support/clean_env"

class CliLspAndDevServerTest < Minitest::Test
  include CleanEnv

  def test_cli_new_check_list_cache_and_clear
    Dir.mktmpdir("lynr_cli") do |dir|
      app_dir = File.join(dir, "demo")
      assert_equal 0, capture_stdout { Lyn::Cli.run(["new", app_dir, "--minimal"]) }
      assert File.file?(File.join(app_dir, "lyn.json"))
      assert File.file?(File.join(app_dir, "ui/pages/index.lynr"))

      check_out = +""
      code = capture_stdout(check_out) { Lyn::Cli.run(["check", app_dir, "--format=json"]) }
      assert_equal 0, code
      parsed = JSON.parse(check_out)
      assert_equal true, parsed["ok"]
      assert_equal 4, parsed["files"] # layout, index, about and the Counter component

      list_out = +""
      assert_equal 0, capture_stdout(list_out) { Lyn::Cli.run(["list", app_dir, "--json"]) }
      listed = JSON.parse(list_out)
      assert_includes listed["rpcs"], "greet_server"

      assert_equal 0, capture_stdout { Lyn::Cli.run(["cache", app_dir]) }
      assert Dir.exist?(File.join(app_dir, ".lyn-cache/compiled"))
      assert_equal 0, capture_stdout { Lyn::Cli.run(["clear", app_dir]) }
      refute Dir.exist?(File.join(app_dir, ".lyn-cache"))
    ensure
      Lyn::Db.reset! # (else a later test that asks the database makes the folder again)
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
    Lyn::Permissions.reset!
    Lyn::Admin.reset!
    Lyn::Auth.reset!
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

      globalThis.Node = class { static ELEMENT_NODE = 1; static TEXT_NODE = 3; static COMMENT_NODE = 8; };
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

  def test_taskboard_vnode_drag_and_drop_handlers_receive_event_arg_and_call_move_task
    index_file = File.expand_path("../examples/taskboard/ui/pages/index.lynr", __dir__)
    cf = Lyn::Compiler::FileCompiler.compile_file(index_file)
    lyn_js = Lyn::Runtime::BrowserRuntime.dist_file("lyn.js")
    blocks_js = Lyn::Runtime::BrowserRuntime.dist_file("blocks.js")
    rb_js = Lyn::Runtime::BrowserRuntime.rb_bundle_for(cf.used_rb)

    # Verify every vnode drag handler takes (s, p, e) so blocks.js call(el, fn, e) passes DragEvent as 3rd arg!
    # (a Ruby local e is written $e: e alone could be a name the generated code uses)
    assert_includes cf.js_code, '"onDragOver": (s, p, $e) =>'
    assert_includes cf.js_code, '"onDrop": async (s, p, $e) =>'
    assert_includes cf.js_code, '"onDragStart": (s, p, $e) =>'

    # Execute actual blocks.js + compiled TaskBoard block["4"] and simulate dragstart -> dragover -> drop!
    script = <<~JS
      const { installBrowser } = (() => {
        const listeners = new WeakMap();
        class FakeNode {
          constructor(type, val = '') { this.nodeType = type; this.nodeValue = val; this.parentNode = null; this.childNodes = []; }
          get firstChild() { return this.childNodes[0] || null; }
          get lastChild() { return this.childNodes[this.childNodes.length - 1] || null; }
          get nextSibling() { if (!this.parentNode) return null; const i = this.parentNode.childNodes.indexOf(this); return this.parentNode.childNodes[i + 1] || null; }
          get parentElement() { return this.parentNode && this.parentNode.nodeType === 1 ? this.parentNode : null; }
          get namespaceURI() { return 'http://www.w3.org/1999/xhtml'; }
        }
        class FakeEl extends FakeNode {
          constructor(tag) { super(1); this.tagName = tag.toUpperCase(); this.nodeName = this.tagName; this.attrs = {}; this.isConnected = true; }
          get className() { return this.attrs.class || ''; }
          set className(v) { this.attrs.class = String(v); }
          appendChild(c) { if (c.parentNode) c.parentNode.removeChild(c); c.parentNode = this; this.childNodes.push(c); return c; }
          insertBefore(c, ref) {
            if (c.parentNode) c.parentNode.removeChild(c);
            c.parentNode = this;
            const i = ref ? this.childNodes.indexOf(ref) : -1;
            if (i === -1) this.childNodes.push(c); else this.childNodes.splice(i, 0, c);
            return c;
          }
          removeChild(c) { const i = this.childNodes.indexOf(c); if (i >= 0) { this.childNodes.splice(i, 1); c.parentNode = null; } return c; }
          hasAttribute(k) { return Object.prototype.hasOwnProperty.call(this.attrs, k); }
          getAttribute(k) { return this.attrs[k] ?? null; }
          setAttribute(k, v) { this.attrs[k] = String(v); }
          removeAttribute(k) { delete this.attrs[k]; }
          closest(sel) { let c = this; while (c) { if (sel === '[data-pe-id]' && c.hasAttribute('data-pe-id')) return c; c = c.parentElement; } return null; }
          addEventListener(ev, fn) { let m = listeners.get(this); if (!m) { m = {}; listeners.set(this, m); } (m[ev] = m[ev] || []).push(fn); }
          dispatch(ev, obj) { const m = listeners.get(this); const fns = (m && m[ev]) || []; obj.currentTarget = this; obj.type = ev; return Promise.all(fns.map((f) => f(obj))); }
          findAll(pred, out = []) { for (const c of this.childNodes) { if (c.nodeType === 1) { if (pred(c)) out.push(c); c.findAll(pred, out); } } return out; }
        }
        return { installBrowser: () => ({ FakeNode, FakeEl }) };
      })();

      const { FakeNode, FakeEl } = installBrowser();
      globalThis.Node = FakeNode;
      globalThis.NodeFilter = { SHOW_COMMENT: 128 };
      globalThis.window = globalThis;
      globalThis.document = {
        readyState: 'complete',
        title: '',
        createElement: (t) => new FakeEl(t),
        createTextNode: (s) => new FakeNode(3, s),
        createComment: (s) => new FakeNode(8, s),
        querySelector: () => null,
        querySelectorAll: () => [],
      };

      let registered = null;
      #{lyn_js}
      #{blocks_js}
      #{rb_js}
      const origReg = __lyn.register;
      __lyn.register = (name, def) => { registered = def; };
      #{cf.js_code}

      const rpcCalls = [];
      __lyn.callServer = async (fn, args) => {
        rpcCalls.push([fn, args]);
        return state.tasks.map((t) => t.id === args[0] ? Object.assign({}, t, { column: args[1] }) : t);
      };

      const state = {
        tasks: [
          { id: 3, title: 'Drag me', column: 'todo', priority: 'medium' },
          { id: 2, title: 'In progress', column: 'doing', priority: 'high' }
        ],
        draft: '', priority: 'medium', filter: 'all', dragging: 0, over_col: '', err_msg: '',
        uploaded: null, upload_status: 'idle', upload_err: null, uploading: false, progress: 0
      };

      // Render block 4 via real blocks.js update()
      const board = new FakeEl('section');
      const start = new FakeNode(8, 'pe:b:4');
      const end = new FakeNode(8, '/pe:b:4');
      board.appendChild(start);
      board.appendChild(end);
      const slots = new Map([['4', { start, end }]]);
      const blocksMod = __lyn.extend ? null : null;
      // Call update via __lyn.register on a real hydrated container
      const root = new FakeEl('div');
      root.setAttribute('data-pe-id', 'i1');
      root.setAttribute('data-pe-comp', 'Index');
      root.appendChild(board);
      root.closest = (sel) => sel === '[data-pe-id]' ? root : null;
      root.querySelectorAll = () => [];
      document.querySelector = (sel) => sel.includes('data-pe-state="i1"') ? { textContent: JSON.stringify({ state, props: {} }) } : null;
      document.querySelectorAll = (sel) => sel === '[data-pe-id]' ? [root] : [];
      document.createTreeWalker = (r) => {
        const cs = [];
        const walk = (n) => { for (const c of n.childNodes) { if (c.nodeType === 8) cs.push(c); if (c.nodeType === 1) walk(c); } };
        walk(r);
        let i = 0;
        return { nextNode: () => cs[i++] || null };
      };

      origReg('Index', { blocks: { '4': registered.blocks['4'] } });

      (async () => {
        const card = board.findAll((el) => el.getAttribute('data-task-id') === '3')[0];
        const doingCol = board.findAll((el) => el.getAttribute('data-col') === 'doing')[0];
        if (!card || !doingCol) throw new Error('Missing card or doing column');

        const dt = { data: {}, effectAllowed: '', dropEffect: '', setData(k, v) { this.data[k] = v; }, getData(k) { return this.data[k] || ''; } };
        await card.dispatch('dragstart', { dataTransfer: dt, preventDefault() {} });
        if (root.__peState.dragging !== 3 || dt.data['text/plain'] !== '3') {
          throw new Error('dragstart did not set dragging/dataTransfer');
        }

        const overEv = { dataTransfer: dt, defaultPrevented: false, preventDefault() { this.defaultPrevented = true; } };
        await doingCol.dispatch('dragover', overEv);
        if (!overEv.defaultPrevented || dt.dropEffect !== 'move' || root.__peState.over_col !== 'doing') {
          throw new Error('dragover failed: ' + JSON.stringify({ prevented: overEv.defaultPrevented, dropEffect: dt.dropEffect, over: root.__peState.over_col }));
        }

        const dropEv = { dataTransfer: dt, defaultPrevented: false, preventDefault() { this.defaultPrevented = true; } };
        await doingCol.dispatch('drop', dropEv);
        await new Promise((r) => setTimeout(r, 15));
        if (!dropEv.defaultPrevented || rpcCalls.length !== 1 || rpcCalls[0][0] !== 'move_task' || rpcCalls[0][1][0] !== 3 || rpcCalls[0][1][1] !== 'doing') {
          throw new Error('drop did not call move_task(3, doing): ' + JSON.stringify(rpcCalls));
        }
        console.log('TASKBOARD_DND_VERIFIED');
      })().catch((e) => { console.error(e); process.exit(1); });
    JS

    out, err, status = Open3.capture3("node", stdin_data: script)
    assert status.success?, "TaskBoard DnD Node test failed:\nSTDERR: #{err}\nSTDOUT: #{out}"
    assert_includes out, "TASKBOARD_DND_VERIFIED"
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
