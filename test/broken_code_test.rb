# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "open3"
require "timeout"
require_relative "../lib/lyn_rails"

# The browser runtime on pages Lyn Rails renders, when code fails or data names a tag (test/js/broken_code.js): a
# component script that throws after navigation or in a hot reload, or a component whose code throws while it
# registers, is reported once and the islands of the others still get their code; <script>, <base> and what isn't a
# tag name are never made from state.
class BrokenCodeTest < Minitest::Test
  ENV_KEYS = %w[LYN_APP_SECRET RACK_ENV RAILS_ENV APP_ENV LYN_ENV].freeze

  def setup
    @saved_env = ENV_KEYS.to_h { |k| [k, ENV.delete(k)] }
    ENV["LYN_APP_SECRET"] = "s" * 40 # (no warning about a random one)
    Lyn.reset!
    @dir = Dir.mktmpdir("lyn_broken")
    File.write(File.join(@dir, "lyn.json"), JSON.generate("sources" => ["ui"], "pages" => "ui/pages", "navigation" => "spa"))
    write("ui/pages/app/layout.lynr", <<~'LYNR')
      def Layout(children:)
        return (<div><nav>Nav</nav><Keeper />{children}</div>)
      end
    LYNR
    write("ui/keeper.lynr", <<~'LYNR')
      def Keeper
        n = state(0)
        return (<button class="keeper" onClick={-> { n += 1 }}>{n}</button>)
      end
    LYNR
    write("ui/pages/app/index.lynr", "def Index\n  return (<main><a href=\"/app/three\">Three</a></main>)\nend\n")
    write("ui/pages/app/three.lynr", "def Three\n  return (<main><Alpha /><Beta /><Gamma /></main>)\nend\n")
    write_islands("")
    write("ui/pages/tags.lynr", <<~'LYNR')
      def Tags
        on = state(true)
        return (<main><button class="toggle" onClick={-> { on = !on }}>t</button><p class="shown">{on ? <b>yes</b> : nil}</p></main>)
      end
    LYNR
  end

  def teardown
    Lyn.reset!
    @saved_env.each { |k, v| v ? ENV[k] = v : ENV.delete(k) }
    FileUtils.rm_rf(@dir)
  end

  def test_a_component_script_that_throws_after_navigation_leaves_the_others_working
    %w[eval element].each { |mode| assert_equal "ok", run_js("navigating", mode), mode }
  end

  def test_a_component_script_that_throws_in_a_hot_reload_leaves_the_others_working
    %w[eval element].each { |mode| assert_equal "ok", run_js("hotReload", mode), mode }
  end

  def test_a_component_whose_code_throws_while_it_registers_is_the_only_one_left_out
    assert_equal "ok", run_js("registering", "eval")
  end

  def test_script_base_and_what_is_not_a_tag_name_are_never_made_from_state
    assert_equal "ok", run_js("tagNames", "eval")
  end

  private

  def write_islands(label)
    %w[Alpha Beta Gamma].each do |name|
      write("ui/#{name.downcase}.lynr", <<~LYNR)
        def #{name}
          n = state(0)
          return (<button class="#{name.downcase}" onClick={-> { n += 1 }}>#{label}{n}</button>)
        end
      LYNR
    end
  end

  def run_js(scenario, mode)
    skip "node not installed" unless system("node", "-v", out: File::NULL, err: File::NULL)
    app = make_app
    pages = %w[/app /app/three /tags].to_h { |path| [path, page(app, path)] }
    write_islands("v2 ")
    pages["/app/three-v2"] = page(app, "/app/three")
    assert_includes pages["/app/three-v2"][:body], ">v2 <", "the edit is rendered"
    file = File.join(@dir, "pages.json")
    File.write(file, JSON.generate(pages))
    out, = Timeout.timeout(60) do
      Open3.capture2e("node", File.join(__dir__, "js/broken_code.js"), scenario, file, File.join(__dir__, "../runtime/dist"), mode)
    end
    write_islands("")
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
    cfg.hot_reload = true
    cfg.error_logger = ->(_e, _r) {}
    Lyn::Http::App.new(Lyn::Project.new(cfg))
  end

  def write(rel, code)
    path = File.join(@dir, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, code)
  end
end
