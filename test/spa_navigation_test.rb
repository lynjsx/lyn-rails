# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "open3"
require "timeout"
require_relative "../lib/lyn_rails"

# SPA navigation on pages Lyn Rails renders: the body in <lyn-slot data-pe-slot="">, each layout's children in a slot
# of their own, <meta name="lyn-layouts"> and <meta name="lyn-version">, and nav.js swapping pages in place with them
# (test/js/runtime_hardening.js).
class SpaNavigationTest < Minitest::Test
  ENV_KEYS = %w[LYN_APP_SECRET RACK_ENV RAILS_ENV APP_ENV LYN_ENV].freeze

  def setup
    @saved_env = ENV_KEYS.to_h { |k| [k, ENV.delete(k)] }
    ENV["LYN_APP_SECRET"] = "s" * 40
    Lyn.reset!
    @dir = Dir.mktmpdir("lyn_spa")
    File.write(File.join(@dir, "lyn.json"), JSON.generate("sources" => ["ui"], "pages" => "ui/pages", "navigation" => "spa"))
    write("ui/counter.lynr", <<~'LYNR')
      def Counter
        n = state(0)
        return (<button class="counter" onClick={-> { n += 1 }}>{n}</button>)
      end
    LYNR
    write("ui/cart.lynr", <<~'LYNR')
      def Cart
        n = state(0)
        return (<button class="cart" onClick={-> { n += 1 }}>{n}</button>)
      end
    LYNR
    write("ui/total.lynr", <<~'LYNR')
      def Adder
        total = context("total", 0)
        return (<button class="adder" onClick={-> { total += 1 }}>add</button>)
      end

      def Total
        total = context("total", 0)
        return (<p class="total">{total}</p>)
      end
    LYNR
    write("ui/pages/index.lynr", "def Index\n  return (<main><h1>Home</h1><a href=\"/about\">About</a></main>)\nend\n")
    write("ui/pages/about.lynr", "def About\n  return (<main><h1>About</h1><Counter /><Total /></main>)\nend\n")
    write("ui/pages/shop/layout.lynr", <<~'LYNR')
      def Layout(children:)
        return (<div class="shop"><Cart /><section>{children}</section></div>)
      end
    LYNR
    write("ui/pages/shop/index.lynr", "def Index\n  return (<main><h1>Shop</h1></main>)\nend\n")
    write("ui/pages/shop/item.lynr", "def Item\n  return (<main><h1>Item</h1><Counter /><Adder /></main>)\nend\n")
  end

  def teardown
    Lyn.reset!
    @saved_env.each { |k, v| v ? ENV[k] = v : ENV.delete(k) }
    FileUtils.rm_rf(@dir)
  end

  def test_pages_mark_their_slots_layouts_and_runtime_version
    app = make_app
    item = page(app, "/shop/item")[:body]
    version = Lyn::Runtime::BrowserRuntime.version
    assert_match(/\A\h{16}\z/, version)
    assert_includes item, %(<meta name="lyn-layouts" content="shop/layout:Layout">)
    assert_includes item, %(<meta name="lyn-version" content="#{version}">)
    assert_includes item, "<style>lyn-slot{display:contents}</style>"
    assert_includes item, %(<body>\n<lyn-slot data-pe-slot=""><div class="shop">)
    assert_includes item, %(<section><lyn-slot data-pe-slot="shop/layout:Layout"><main><h1>Item</h1>)
    about = page(app, "/about")[:body]
    assert_includes about, %(<meta name="lyn-layouts" content="">)
    assert_includes about, %(<body>\n<lyn-slot data-pe-slot=""><main><h1>About</h1>)

    # Not with navigation "mpa": the markup stays as written
    File.write(File.join(@dir, "lyn.json"), JSON.generate("sources" => ["ui"], "pages" => "ui/pages", "navigation" => "mpa"))
    Lyn.reset!
    mpa = page(make_app, "/shop/item")[:body]
    refute_includes mpa, "lyn-slot"
    refute_includes mpa, "lyn-layouts"
    assert_includes mpa, %(<section><main><h1>Item</h1>)
  end

  def test_navigation_inside_a_layout_and_out_of_it_swaps_in_place
    assert_equal "ok", run_js("layouts", %w[/shop /shop/item /about])
  end

  def test_navigation_between_pages_without_a_layout_swaps_in_place
    assert_equal "ok", run_js("noLayout", %w[/ /about])
  end

  def test_a_page_with_another_runtime_version_is_loaded_in_full
    assert_equal "ok", run_js("version", %w[/shop /shop/item]) { |app, pages|
      # (rendered by a server whose runtime is another)
      runtime = Lyn::Runtime::BrowserRuntime
      current = runtime.version
      begin
        runtime.instance_variable_set(:@version, "0123456789abcdef")
        pages["/shop/item-new"] = page(app, "/shop/item")
      ensure
        runtime.instance_variable_set(:@version, current)
      end
      assert_includes pages["/shop/item-new"][:body], %(content="0123456789abcdef")
    }
  end

  # What navigation swaps in and runs: not a download or a sandboxed document, and only scripts the new page's policy
  # allows (hardening round 2)
  def test_navigation_swaps_in_only_pages_and_runs_only_allowed_scripts
    assert_equal "ok", run_js("navigation", %w[/ /about])
  end

  private

  def run_js(scenario, paths)
    skip "node not installed" unless system("node", "-v", out: File::NULL, err: File::NULL)
    app = make_app
    pages = paths.to_h { |path| [path, page(app, path)] }
    yield app, pages if block_given?
    file = File.join(@dir, "pages.json")
    File.write(file, JSON.generate(pages))
    out, = Timeout.timeout(60) do
      Open3.capture2e("node", File.join(__dir__, "js/runtime_hardening.js"), scenario, file, File.join(__dir__, "../runtime/dist"))
    end
    out.strip
  end

  def page(app, path)
    res = app.handle(Lyn::Http::Request.build(method: "GET", path: path, headers: { "Host" => "127.0.0.1:8080" },
                                              remote_addr: "127.0.0.1"))
    assert_equal 200, res.status, Array(res.body).join
    { status: 200, headers: { "Content-Type" => "text/html; charset=utf-8" }, body: Array(res.body).join }
  end

  def make_app
    cfg = Lyn::Config.load_file(@dir)
    cfg.error_logger = ->(_e, _r) {}
    Lyn::Http::App.new(Lyn::Project.new(cfg))
  end

  def write(rel, code)
    path = File.join(@dir, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, code)
  end
end
