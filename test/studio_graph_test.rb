# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "open3"
require_relative "../lib/lyn_ruby"

# The component graph Studio draws (Project#graph, GET /_lyn/studio/api/graph and the Components tab): props, what
# renders what (with the props passed), pages, layouts and contexts.
class StudioGraphTest < Minitest::Test
  FILES = {
    "ui/components/card.lynr" => <<~'LYNR',
      def Card(title:, count: 0, children: nil)
        return <div><h2>{title}</h2>{children}</div>
      end

      def Unused
        return <p>x</p>
      end
    LYNR
    "ui/pages/layout.lynr" => <<~'LYNR',
      def Layout(children:)
        locale = Lyn::Runtime::ContextStore.read(:locale)
        cart = context("cart", [])
        return <main><span>{cart.length}</span>{children}</main>
      end
    LYNR
    "ui/pages/index.lynr" => <<~'LYNR',
      def Index
        cart = context("cart", [])
        return (
          <section>
            <Card title="Cart" count={cart.length} key="c">
              <button onClick={-> { cart = cart + [1] }}>Add</button>
            </Card>
            {[1, 2].map { |i| <Card title={i} /> }}
          </section>
        )
      end
    LYNR
    "ui/pages/users/show.lynr" => <<~'LYNR',
      def Show(id: Integer)
        Lyn::Runtime::ContextStore.set("cart", [])
        return <p>{id}</p>
      end
    LYNR
    "bootstrap.rb" => "Lyn::Runtime::ContextStore.define(:locale, default: \"en\")\n",
    "lyn.json" => JSON.generate("sources" => ["ui"], "pages" => "ui/pages", "bootstrap" => "bootstrap.rb")
  }.freeze

  def setup
    @dir = Dir.mktmpdir("lyn-graph")
    FILES.each do |path, code|
      FileUtils.mkdir_p(File.dirname(File.join(@dir, path)))
      File.write(File.join(@dir, path), code)
    end
  end

  def teardown
    FileUtils.rm_rf(@dir)
    Lyn::Runtime::ContextStore.reset_policies!
  end

  def graph
    Lyn::Project.new(Lyn::Config.load_file(@dir), load: false).graph
  end

  def test_the_graph_of_a_project
    g = graph
    assert_equal [], g["problems"]
    by_id = g["components"].to_h { |c| [c["id"], c] }
    assert_equal %w[Card Unused Index Layout Show], g["components"].map { |c| c["id"] }, "sorted by file, then line"

    card = by_id["Card"]
    assert_equal ["component", "ui/components/card.lynr", 1, nil, []], card.values_at("kind", "file", "line", "route", "layouts")
    assert_equal [
      { "name" => "title", "type" => "", "required" => true, "default" => nil },
      { "name" => "count", "type" => "", "required" => false, "default" => "0" },
      { "name" => "children", "type" => "", "required" => false, "default" => "nil" }
    ], card["props"]
    assert_equal [], card["contexts"]

    index = by_id["Index"]
    assert_equal ["page", "/", ["Layout"]], index.values_at("kind", "route", "layouts")
    assert_equal [
      { "component" => "Card", "tag" => "Card", "props" => %w[title count children], "line" => 5 },
      { "component" => "Card", "tag" => "Card", "props" => %w[title], "line" => 8 }
    ], index["renders"], "tags inside {...} count too; key is not a prop"
    assert_equal [{ "id" => "client:cart", "key" => "cart", "kind" => "client", "access" => "write", "variable" => "cart" }],
                 index["contexts"], "a handler assigns to it"

    layout = by_id["Layout"]
    assert_equal ["layout", nil, []], layout.values_at("kind", "route", "layouts")
    assert_equal [
      { "id" => "client:cart", "key" => "cart", "kind" => "client", "access" => "read", "variable" => "cart" },
      { "id" => "server:locale", "key" => "locale", "kind" => "server", "access" => "read" }
    ], layout["contexts"]

    show = by_id["Show"]
    assert_equal ["page", "/users/show/:id", ["Layout"]], show.values_at("kind", "route", "layouts")
    assert_equal [{ "name" => "id", "type" => "Integer", "required" => true, "default" => nil }], show["props"]

    contexts = g["contexts"].to_h { |c| [c["id"], c] }
    assert_equal %w[client:cart server:cart server:locale], contexts.keys
    assert_equal ["[]", ["Index"], %w[Index Layout]], contexts["client:cart"].values_at("default", "writers", "readers")
    assert_equal [["Show"], []], contexts["server:cart"].values_at("writers", "readers")
    assert_equal [["bootstrap.rb"], ["Layout"]], contexts["server:locale"].values_at("writers", "readers"), "bootstrap.rb defines it"
  end

  def test_a_broken_file_is_reported_and_the_rest_still_drawn
    File.write(File.join(@dir, "ui/components/broken.lynr"), "def Broken\n  return <div>\nend\n")
    g = graph
    assert_equal 1, g["problems"].length
    assert_equal "ui/components/broken.lynr", g["problems"][0]["file"]
    assert_operator g["problems"][0]["line"], :>, 0
    assert_equal 5, g["components"].length
  end

  def test_the_page_for_everything_else_and_a_file_that_cannot_be_read
    File.write(File.join(@dir, "ui/pages/missing.lynr"), "def NotFound\n  <p>Nothing here</p>\nend\n")
    assert_equal ["page", "/*"], graph["components"].find { |c| c["name"] == "NotFound" }.values_at("kind", "route")
    skip "root may read anything" if Process.uid.zero?
    File.chmod(0, File.join(@dir, "ui/components/card.lynr"))
    g = graph
    assert_equal [["ui/components/card.lynr", true]], g["problems"].map { |p| [p["file"], p["message"].match?(/permission denied/i)] }
    assert_includes g["components"].map { |c| c["name"] }, "Index"
  end

  def test_a_name_in_two_files_gets_the_file_in_its_id
    File.write(File.join(@dir, "ui/pages/users/layout.lynr"), "def Layout(children:)\n  return <div>{children}</div>\nend\n")
    by_id = graph["components"].to_h { |c| [c["id"], c] }
    assert_equal ["ui/pages/layout.lynr:Layout", "ui/pages/users/layout.lynr:Layout"], by_id["Show"]["layouts"], "outermost first"
    assert_equal ["ui/pages/layout.lynr:Layout"], by_id["Index"]["layouts"]
  end

  def studio(path)
    @app ||= Lyn::Http::App.new(Lyn::Project.new(Lyn::Config.load_file(@dir)).tap { |pr| pr.config.studio = true })
    @app.handle(Lyn::Http::Request.build(method: "GET", path: "/_lyn/studio#{path}", headers: { "Host" => "localhost" }, remote_addr: "127.0.0.1"))
  end

  def test_studio_has_the_components_tab_and_the_endpoint
    html = studio("").body_string
    assert_includes html, 'data-tab="graph"'
    assert_includes html, "window.LynGraph = { mount, layout };", "the shared graph view is in the page"
    assert_includes html, File.read(File.expand_path("../lib/lyn/ui/studio-graph.js", __dir__)), "unchanged"
    res = studio("/api/graph")
    assert_equal 200, res.status
    data = JSON.parse(res.body_string)
    assert_equal 2, data["components"].count { |c| c["kind"] == "page" }
    assert_equal [], data["problems"]
    remote = @app.handle(Lyn::Http::Request.build(method: "GET", path: "/_lyn/studio/api/graph", headers: { "Host" => "localhost" }, remote_addr: "203.0.113.5"))
    assert_equal 403, remote.status, "only this machine"
  end

  # The tab in Node, with the page's own scripts: it hands the endpoint's answer to LynGraph.mount, or shows the error
  def test_the_components_tab_mounts_the_graph
    html = studio("").body_string
    scripts = html.scan(%r{<script>(.*?)</script>}m).flatten
    harness = <<~'JS'
      const els = {}; const el = id => els[id] ||= { innerHTML: '', textContent: '', dataset: {}, style: {}, classList: { toggle() {}, add() {}, remove() {} }, setAttribute() {}, addEventListener() {}, querySelectorAll: () => [], querySelector: () => null };
      globalThis.window = globalThis;
      globalThis.localStorage = { getItem: () => null, setItem() {} };
      globalThis.matchMedia = () => ({ matches: false });
      globalThis.addEventListener = () => {};
      globalThis.setInterval = () => 0;
      globalThis.document = { getElementById: el, querySelectorAll: () => [], querySelector: () => el('q'), addEventListener() {}, createElement: () => el('new'), head: { appendChild() {} }, documentElement: { dataset: {} }, body: el('body') };
      let reply = { components: [{ id: 'Index' }], contexts: [], problems: [] };
      globalThis.fetch = async url => ({ ok: true, status: 200, text: async () => JSON.stringify(url.endsWith('/api/graph') ? reply : { pages: [], endpoints: [], rpcs: [], env: {} }) });
    JS
    check = <<~'JS'
      ;(async () => {
        const mounted = [];
        window.LynGraph = { mount: (box, data) => mounted.push(data.components[0].id) };
        await renderGraph();
        reply = { error: '<b>boom</b>' };
        await renderGraph();
        console.log(JSON.stringify([typeof window.LynGraph.layout, mounted, els['lyn-graph'].innerHTML.includes('&lt;b&gt;boom')]));
        process.exit(0);
      })();
    JS
    file = File.join(@dir, "graph.cjs")
    File.write(file, "#{harness}\n#{scripts.join("\n;\n")}\nconst real = window.LynGraph;\n#{check.sub('window.LynGraph = {', 'window.LynGraph = { layout: real.layout,')}")
    out, err, = Open3.capture3("node", file)
    assert_equal '["function",["Index"],true]', out.lines.last.to_s.strip, err
  end
end
