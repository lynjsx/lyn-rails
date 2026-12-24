# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require_relative "../lib/lyn_ruby"

# `module Shop::Ui::Pages ... end` around a whole .lynr file is the file's namespace.
class NamespaceTest < Minitest::Test
  CARD = "def Card(title:)\n  return (<b class=\"card\">{title}</b>)\nend\n"
  HOME = <<~LYN
    def Index
      open = state(false)
      msg = state("")
          return (<main><Card title="Tea" /><button onClick={-> { msg = save_note("x"); open = true }}>Save</button>{msg}{open ? <p class="open">open</p> : nil}</main>)
    end
  LYN
  SAVE = "def save_note(text)\n  \"saved \#{text}\"\nend\n\n"
  API = "def count_notes\n  2\nend\n\nprivate\n\ndef secret_note\n  1\nend\n"

  def within(name, source)
    "module #{name}\n#{source.gsub(/^(?=.)/, "  ")}end\n"
  end

  def compile(source)
    Lyn::Compiler::FileCompiler.compile_source(source, file: "a.lynr")
  end

  def error_of(source)
    assert_raises(Lyn::CompileError) { compile(source) }
  end

  def test_files_with_a_namespace_make_one_app
    Dir.mktmpdir("lyn-ns") do |dir|
      { "pages/index" => within("Shop::Ui::Pages", SAVE + HOME), "components/card" => within("Shop::Ui::Components", CARD),
        "api/notes" => within("Shop::Ui::Api", API) }.each do |path, source|
        FileUtils.mkdir_p(File.dirname(File.join(dir, "ui", path)))
        File.write(File.join(dir, "ui", "#{path}.lynr"), source)
      end
      app = Lyn::Http::App.from_config(dir)
      res = app.handle(Lyn::Http::Request.build(method: "GET", path: "/", headers: {}, body: "", remote_addr: "203.0.113.5"))
      assert_equal 200, res.status
      assert_includes Array(res.body).join, '<b class="card">Tea</b>'
      assert_equal %w[Card Index], app.project.components.keys.sort
    end
  end

  def test_the_compiled_code_is_that_of_the_same_file_without_it
    plain = compile(SAVE + HOME)
    named = compile(within("Shop::Ui::Pages", SAVE + HOME))
    assert_equal plain.js_code, named.js_code
    assert_equal %w[count_notes secret_note], compile(within("Shop::Ui::Api", API)).functions.map(&:name)
  end

  def test_line_numbers_stay_those_of_the_file
    bad = "def Home\n  return (<p><b>x</p>)\nend\n"
    assert_equal error_of("\n#{bad}").line, error_of(within("Shop::Ui", bad)).line
  end

  def test_a_namespace_holds_the_whole_file
    assert_match(/must hold the whole file/, error_of(within("Shop::Ui", CARD) + HOME).message)
    assert_match(/must hold the whole file/, error_of(within("Shop::Ui", CARD) + within("Shop::Api", API)).message)
    # The message names what stands outside, at its line, and where to put it
    above = error_of("# notes\nrequire \"json\"\n" + within("Shop::Ui", CARD))
    assert_equal [2, 'module Shop::Ui must hold the whole file: move require "json" below the line module Shop::Ui'], [above.line, above.message[/module Shop.*/]]
    below = error_of(within("Shop::Ui", CARD) + "\nhelper :x\n")
    assert_match(/move helper :x above the module's last end/, below.message)
    assert_match(/put Shop::Api into a file of its own/, error_of(within("Shop::Ui", CARD) + within("Shop::Api", API)).message)
    assert_match(/give the module your own name/, error_of(within("Lyn::Ui", CARD)).message)
  end

  def test_a_module_with_one_name_is_still_a_module_of_helpers
    code = compile("module Money\n  def self.format(cents)\n    cents\n  end\nend\n\n#{CARD}")
    assert_equal %w[Card], code.components.map(&:name)
    assert_empty code.functions
    assert_includes code.ruby_code, "module Money"
  end
end
