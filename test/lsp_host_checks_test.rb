# frozen_string_literal: true

# `lynr lsp` reports what Ruby itself says about a page (lib/lyn/lsp/ruby_check.rb): syntax errors in the module the
# page compiles to and the warnings `ruby -wc` prints, at the .lynr line, and nothing for a clean page. (Ruby can't
# tell statically that a bare name is undefined: it may be a method. A misspelled local shows as Ruby's "assigned but
# unused variable" warning at the assignment.)

require "minitest/autorun"
require "json"
require "open3"
require "stringio"
require_relative "../lib/lyn_ruby"
require_relative "../lib/lyn/lsp/server"

class LspHostChecksTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)

  PAGE = <<~'LYNR'
    def create_task(title)
      clean = validate({ title: title.to_s }, title: "required")
      TaskBoardStore.create(clean["title"])
    end

    def Index
      tasks = state([])
      draft = state("")
      saved, status, err, loading = call("/api/save", method: "POST")

      add = ->(e) do
        e.preventDefault()
        tasks = create_task(draft)
        draft = ""
      end

      return (
        <form onSubmit={add}>
          <input value={draft} onInput={->(e) { draft = e.target.value }} />
          <button disabled={draft.strip.empty?}>Add</button>
          <p>{if status == "error" then err
              elsif loading then "..."
              else saved end}</p>
          <ul>{tasks.map { |t| <li key={t["id"]}>{t["title"]}</li> }}</ul>
        </form>
      )
    end
  LYNR

  def frame(obj)
    raw = JSON.generate(obj)
    "Content-Length: #{raw.bytesize}\r\n\r\n#{raw}"
  end

  def session(text, uri = "file:///app/ui/pages/index.lynr")
    [
      frame("jsonrpc" => "2.0", "id" => 1, "method" => "initialize", "params" => {}),
      frame("jsonrpc" => "2.0", "method" => "initialized", "params" => {}),
      frame("jsonrpc" => "2.0", "method" => "textDocument/didOpen",
            "params" => { "textDocument" => { "uri" => uri, "languageId" => "lynr", "version" => 1, "text" => text } }),
      frame("jsonrpc" => "2.0", "id" => 2, "method" => "shutdown"),
      frame("jsonrpc" => "2.0", "method" => "exit")
    ].join
  end

  def read_frames(data)
    io = StringIO.new(data)
    out = []
    while (hdr = io.gets)
      length = hdr[/Content-Length:\s*(\d+)/i, 1].to_i
      io.gets
      out << JSON.parse(io.read(length))
    end
    out
  end

  # The diagnostics the server publishes for the text sent with didOpen (the editor's, not the disk's)
  def lsp_diagnostics(text)
    out = StringIO.new
    Lyn::Lsp::Server.new(input: StringIO.new(session(text)), output: out).run
    published = read_frames(out.string).select { |m| m["method"] == "textDocument/publishDiagnostics" }
    assert_equal 1, published.length
    published.first.dig("params", "diagnostics")
  end

  def lines_of(diags)
    diags.map { |d| [d["range"]["start"]["line"] + 1, d["severity"], d["message"]] }
  end

  def test_a_clean_page_gives_nothing
    assert_equal [], lsp_diagnostics(PAGE)
  end

  def test_a_misspelled_local_is_rubys_unused_variable_warning
    text = PAGE.sub('TaskBoardStore.create(clean["title"])', 'TaskBoardStore.create(claen["title"])')
    diags = lsp_diagnostics(text)
    assert_equal [[2, 2, "assigned but unused variable - clean"]], lines_of(diags)
    assert_equal "ruby", diags[0]["source"]
    assert_equal text.lines[1].index("clean"), diags[0]["range"]["start"]["character"]
    assert_equal text.lines[1].index("clean") + 5, diags[0]["range"]["end"]["character"]
  end

  def test_trailing_plus_in_markup
    text = PAGE.sub("disabled={draft.strip.empty?}", "disabled={draft.strip.empty? +}")
    diags = lsp_diagnostics(text)
    assert_equal 1, diags.length
    assert_equal 20, diags[0]["range"]["start"]["line"] + 1
    assert_equal 1, diags[0]["severity"]
    assert_match(/expected an expression after the operator/, diags[0]["message"])
  end

  def test_trailing_plus_in_a_markup_child
    text = PAGE.sub('{t["title"]}', '{t["title"] +}')
    assert_equal [24], lsp_diagnostics(text).map { |d| d["range"]["start"]["line"] + 1 }
  end

  def test_trailing_plus_in_a_handler
    text = PAGE.sub("{->(e) { draft = e.target.value }}", "{->(e) { draft = e.target.value + }}")
    diags = lsp_diagnostics(text)
    assert_equal [19], diags.map { |d| d["range"]["start"]["line"] + 1 }
    assert_match(/expected an expression after the operator/, diags[0]["message"])
  end

  def test_trailing_plus_in_ruby_code
    text = PAGE.sub('  TaskBoardStore.create(clean["title"])', "  total = 1 +\nend\n\ndef other\n  TaskBoardStore.create(clean[\"title\"])")
    diags = lsp_diagnostics(text)
    refute_empty diags
    # (at the + or at the end that can't continue it: Ruby 3.3's Prism says the first)
    assert_includes [3, 4], diags[0]["range"]["start"]["line"] + 1
    assert_equal 1, diags[0]["severity"]
  end

  def test_what_only_rubys_compiler_rejects
    text = PAGE.sub('  TaskBoardStore.create(clean["title"])', "  redo\n  TaskBoardStore.create(clean[\"title\"])")
    assert_equal [[3, 1, "Invalid redo"]], lines_of(lsp_diagnostics(text)).map { |l, s, m| [l, s, m[/Invalid redo/] || m] }
  end

  def test_warnings_ruby_gives_with_w
    skip "Ruby 3.3's parser gives this warning to ruby -wc only" if Prism::VERSION.to_i < 1
    text = PAGE.sub('  TaskBoardStore.create(clean["title"])', "  if clean\n      TaskBoardStore.create(clean[\"title\"])\n    end")
    assert_equal [[5, 2, "mismatched indentations at 'end' with 'if' at 3"]], lines_of(lsp_diagnostics(text))
  end

  def test_the_lsp_command
    text = PAGE.sub('TaskBoardStore.create(clean["title"])', 'TaskBoardStore.create(claen["title"])')
    out, _err, _status = Open3.capture3(RbConfig.ruby, File.join(ROOT, "exe", "lynr"), "lsp", stdin_data: session(text), chdir: ROOT)
    published = read_frames(out).select { |m| m["method"] == "textDocument/publishDiagnostics" }
    assert_equal [[2, 2, "assigned but unused variable - clean"]], lines_of(published.first.dig("params", "diagnostics"))
  end

  def test_every_example_and_ui_kit_page_gives_nothing
    pages = Dir[File.join(ROOT, "{examples,lib/lyn/ui_kit}", "**", "*.lynr")]
    assert_operator pages.length, :>, 25
    srv = Lyn::Lsp::Server.new(input: StringIO.new, output: StringIO.new)
    pages.each do |page|
      assert_equal [], srv.analyze_diagnostics("file://#{page}", File.read(page)), page
    end
  end

  def test_markup_syntax_errors_stop_lynr_check_at_their_line
    err = assert_raises(Lyn::CompileError) do
      Lyn::Compiler::FileCompiler.compile_source(PAGE.sub('{t["title"]}', '{t["title"] +}'), file: "t.lynr")
    end
    assert_equal 24, err.line
  end
end
