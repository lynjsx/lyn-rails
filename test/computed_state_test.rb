# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "open3"
require_relative "../lib/lyn_ruby"

# A state() variable that the component's body assigns is computed: the same code with a plain local (docs/components.md,
# "Derived Locals"). An event handler can't change it too.
class ComputedStateTest < Minitest::Test
  ENV_KEYS = %w[LYN_APP_SECRET RACK_ENV RAILS_ENV APP_ENV LYN_ENV].freeze

  def setup
    @saved_env = ENV_KEYS.to_h { |k| [k, ENV.delete(k)] }
    ENV["LYN_APP_SECRET"] = "s" * 40
    Lyn.reset!
    @dir = Dir.mktmpdir("lyn_computed")
    File.write(File.join(@dir, "lyn.json"), JSON.generate("sources" => ["ui"], "pages" => "ui/pages"))
  end

  def teardown
    Lyn.reset!
    @saved_env.each { |k, v| v ? ENV[k] = v : ENV.delete(k) }
    FileUtils.rm_rf(@dir)
  end

  BUTTON = '<main><button id="inc" onClick={-> { count += 1 }}>{count}</button><p id="out">{level}</p></main>'

  # name => [the body after `count = state(0)`, the same with a plain local, #out at first and after each of 3 clicks]
  FORMS = {
    "if_else" => ["level = state(\"low\")\nif count > 2\n  level = \"high\"\nelse\n  level = \"low\"\nend",
                  "level = \"low\"\nif count > 2\n  level = \"high\"\nelse\n  level = \"low\"\nend", %w[low low low high]],
    "postfix_if" => ["level = state(\"low\")\nlevel = \"high\" if count > 1", "level = \"low\"\nlevel = \"high\" if count > 1", %w[low low high high]],
    "chain" => ["big = state(false)\nlevel = state(\"low\")\nbig = count > 1\nlevel = \"high\" if big",
                "big = false\nlevel = \"low\"\nbig = count > 1\nlevel = \"high\" if big", %w[low low high high]],
    "operator" => ["level = state(10)\nlevel += count", "level = 10\nlevel += count", %w[10 11 12 13]],
    "first_value_on_two_lines" => ["level = state(\n  \"low\"\n)\nlevel = \"high\" if count > 1", "level =\n  \"low\"\nlevel = \"high\" if count > 1", %w[low low high high]],
    "no_first_value" => ["level = state\nlevel = \"high\" if count > 1", "level = nil\nlevel = \"high\" if count > 1", ["", "", "high", "high"]],
    "no_state_read" => ["level = state(\"user\")\nlevel = \"admin\" if [1].any?", "level = \"user\"\nlevel = \"admin\" if [1].any?", %w[admin admin admin admin]]
  }.freeze

  FORMS.each do |name, (code, plain, expected)|
    define_method("test_#{name}_is_the_same_as_with_a_plain_local") do
      assert_equal compile(component(plain)).js_code, compile(component(code)).js_code
      page("index", component(code, "Index"))
      assert_equal expected, run_page("/", %w[inc inc inc])["out"]
      state = @body[/<script[^>]*data-pe-state[^>]*>.*?<\/script>/m].to_s
      refute_includes state, "level"
    end
  end

  def test_the_documented_example
    page("index", doc_example("# ui/components/stock.lynr") + "def Index\n  return <main><Stock /></main>\nend\n")
    assert_equal ["0: low", "1: low", "2: low", "3: high"], run_page("/", %i[button button button], watch: [], selectors: ["button"])["button"]
  end

  # name => what a handler does
  CHANGES = {
    "assigns" => "-> { level = 3 }", "adds" => "-> { level += 1 }", "or_assigns" => "-> { level ||= 1 }",
    "assigns_two" => "-> { level, count = 1, 2 }", "appends" => "-> { level << 1 }", "sets_an_element" => "-> { level[0] = 1 }",
    "takes_the_event" => "->(e) { level = e.target.value }", "assigns_in_a_block" => "-> { [1].each { |x| level = x } }"
  }.freeze

  CHANGES.each do |name, handler|
    define_method("test_a_handler_that_#{name}_is_an_error") do
      err = assert_raises(Lyn::CompileError) do
        compile("def X\n  count = state(0)\n  level = state([])\n  level = [count]\n  return (\n    <p onClick={#{handler}}>{level}</p>\n  )\nend\n")
      end
      assert_equal "t.lynr:6", err.message[/\At\.lynr:\d+/]
      assert_includes err.message, 'state variable "level" is computed in the component body and also changed in an event handler. ' \
                                   "Change it in one place: compute it in the body, or let handlers change it and compute a second variable from it"
    end
  end

  def test_a_handler_kept_in_a_local_and_the_callback_of_call
    err = assert_raises(Lyn::CompileError) { compile("def X\n  n = state(0)\n  level = state(1)\n  level = n\n  reset = -> { level = 0 }\n  return <p onClick={reset}>{level}</p>\nend\n") }
    assert_match(/\At\.lynr:5:.*"level" is computed/, err.message)
    err = assert_raises(Lyn::CompileError) { compile("def X\n  n = state(0)\n  level = state(1)\n  level = n\n  data, status, err, loading, run = call(-> { level = 0 })\n  return <p onClick={run}>{level}</p>\nend\n") }
    assert_match(/\At\.lynr:5:.*"level" is computed/, err.message)
  end

  def test_a_block_parameter_of_the_same_name_is_another_variable
    compile("def X\n  n = state(0)\n  level = state([])\n  level = [n]\n  return <p onClick={-> { n = [1].map { |level| level += 1 }.sum }}>{level}</p>\nend\n")
  end

  def test_the_body_cannot_assign_context_live_or_call_variables
    { "v = context(\"v\", 0)" => "v", "v = live(\"ch\", [])" => "v", "v, status = call(\"/x\")" => "v" }.each do |declared, name|
      err = assert_raises(Lyn::CompileError, declared) { compile("def X\n  n = state(0)\n  #{declared}\n  v = n\n  return <p onClick={-> { n += 1 }}>{v}</p>\nend\n") }
      assert_match(/\At\.lynr:4:.*#{name} is state, which only event handlers change/, err.message, declared)
    end
  end

  def test_state_changed_in_handlers_only_stays_state
    page("index", "def Index\n  count = state(0)\n  level = state(\"low\")\n  return <main><button id=\"inc\" onClick={-> { level = \"high\" }}>{count}</button><p id=\"out\">{level}</p></main>\nend\n")
    assert_equal %w[low high], run_page("/", %w[inc])["out"]
  end

  # What only a branch the server ruled out reads isn't in the page
  def test_data_of_a_branch_the_server_rules_out_stays_on_the_server
    page("index", <<~'LYNR')
      def Panel(admin:, secret:)
        count = state(0)
        label = state("no")
        if admin
          label = secret if count > 0
        end
        return <div><button id="inc" onClick={-> { count += 1 }}>{count}</button><p id="out">{label}</p></div>
      end

      def Index
        return <main><Panel admin={Auth.user.is_a?(Hash)} secret={"s3cr3t-" + "v4lue"} /></main>
      end
    LYNR
    assert_equal %w[no no], run_page("/", %w[inc])["out"]
    refute_includes @body, "s3cr3t-v4lue"
    assert_equal %w[no s3cr3t-v4lue], run_page("/", %w[inc], user: { "id" => 1 })["out"]
  end

  private

  def component(body, name = "X")
    "def #{name}\n  count = state(0)\n#{body.gsub(/^/, '  ')}\n  return #{BUTTON}\nend\n"
  end

  def compile(src) = Lyn::Compiler::FileCompiler.compile_source(src, file: "t.lynr")

  def doc_example(marker)
    File.read(File.expand_path("../docs/components.md", __dir__)).scan(/^```ruby\n(.*?)^```/m).flatten.find { |b| b.start_with?(marker) }
  end

  def page(name, code)
    path = File.join(@dir, "ui/pages", "#{name}.lynr")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, code)
  end

  # What reactive_if_test.rb's does: { watched id => its text at first and after each click }
  def run_page(path, clicks, watch: %w[out], selectors: [], user: nil)
    tester = Lyn::Testing::AppTester.new(Lyn::Http::App.from_config(@dir, hot: false))
    tester.acting_as(user) if user
    res = tester.get(path)
    assert_equal 200, res.status, res.body[0, 600]
    @body = res.body
    skip "node not installed" unless system("node", "-v", out: File::NULL, err: File::NULL)
    file = File.join(@dir, "pages.json")
    File.write(file, JSON.generate(path => { "body" => @body }))
    names = watch.to_h { |id| ["[id=\"#{id}\"]", id] }.merge(selectors.to_h { |s| [s, s] })
    spec = { "watch" => names.keys, "actions" => clicks.map { |id| { "selector" => id.is_a?(Symbol) ? id.to_s : "[id=\"#{id}\"]", "type" => "click" } } }
    out, status = Open3.capture2e("node", File.join(__dir__, "js/doc_challenge.js"), file, File.join(__dir__, "../runtime/dist"), path, JSON.generate(spec))
    assert status.success?, out
    got = JSON.parse(out.lines.last)
    assert_empty got["errors"], path
    got["texts"].to_h do |sel, texts|
      assert_equal texts[0], texts[1], "#{sel}: the server's text, then the browser's"
      [names[sel], texts.drop(1)]
    end
  end
end
