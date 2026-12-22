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
    # (at the +, also where Prism names the `end` that can't continue it)
    assert_equal [3, 12], [diags[0]["range"]["start"]["line"] + 1, diags[0]["range"]["start"]["character"]]
    assert_equal 1, diags[0]["severity"]
    # (blank lines and comments between them, a comment after the +, a + inside a string)
    [
      ["  total = 1 +\n\n  # more to come\n\nend\n", 1, 12],
      ["  total = 1 + # more to come\nend\n", 1, 12],
      ["  total = \"a # b\" +\nend\n", 1, 18]
    ].each do |body, line, col|
      err = assert_raises(Lyn::CompileError) { Lyn::Compiler::FileCompiler.compile_source("def helper\n#{body}", file: "t.lynr") }
      assert_equal [line + 1, col + 1], [err.line, err.col], body
    end
    # (other errors stay where Prism puts them)
    err = assert_raises(Lyn::CompileError) { Lyn::Compiler::FileCompiler.compile_source("def helper\n  x = (1\nend\n", file: "t.lynr") }
    refute_includes err.raw_message, "after the operator"
    at = ->(src, line, col) { Lyn::Compiler::Analyzer.allocate.send(:dangling_operator_at, src, "expected an expression after the operator", line, col) }
    assert_equal [1, 0], at.call("end\n", 1, 0) # (nothing before it)
    assert_equal [1, 4], at.call("x = 1 + )\n", 1, 4) # (not at the end of its line)
    assert_equal [1, 6], at.call("x = 1 +\n", 1, 7) # (Prism before 1.0: just after the operator)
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

  # What the editor sees around the check: later edits, closing, line endings, wide characters, big pages, files that
  # aren't in a project, and a check that fails

  MISSPELLED = PAGE.sub('TaskBoardStore.create(clean["title"])', 'TaskBoardStore.create(claen["title"])')
  UNUSED = [[2, 2, "assigned but unused variable - clean"]].freeze

  def published(*messages)
    uri = "file:///app/ui/pages/index.lynr"
    frames = [frame("jsonrpc" => "2.0", "id" => 1, "method" => "initialize", "params" => {})]
    messages.each do |kind, text|
      params = { "textDocument" => { "uri" => uri, "languageId" => "lynr", "version" => 1, "text" => text } }
      params = { "textDocument" => { "uri" => uri, "version" => 2 }, "contentChanges" => [{ "text" => text }] } if kind == :change
      params = { "textDocument" => { "uri" => uri } } if kind == :close
      frames << frame("jsonrpc" => "2.0", "method" => "textDocument/did#{kind.to_s.capitalize}", "params" => params)
    end
    frames << frame("jsonrpc" => "2.0", "id" => 2, "method" => "shutdown") << frame("jsonrpc" => "2.0", "method" => "exit")
    out = StringIO.new
    Lyn::Lsp::Server.new(input: StringIO.new(frames.join), output: out).run
    read_frames(out.string).select { |m| m["method"] == "textDocument/publishDiagnostics" }.map { |m| lines_of(m.dig("params", "diagnostics")) }
  end

  def test_a_newer_change_replaces_the_result
    assert_equal [UNUSED, []], published([:open, MISSPELLED], [:change, PAGE])
    assert_equal [[], UNUSED], published([:open, PAGE], [:change, MISSPELLED])
  end

  def test_closing_the_file_clears_its_diagnostics
    assert_equal [UNUSED, []], published([:open, MISSPELLED], [:close, nil])
  end

  def test_windows_line_endings
    assert_equal UNUSED, lines_of(lsp_diagnostics(MISSPELLED.gsub("\n", "\r\n")))
    assert_equal [], lsp_diagnostics(PAGE.gsub("\n", "\r\n"))
  end

  def test_columns_count_utf16_units
    # (é is one unit, the emoji two: an editor counts in UTF-16, as LSP says)
    text = PAGE.sub('  TaskBoardStore.create(clean["title"])', "  label = \"é😀\"; cleen = 1\n  TaskBoardStore.create(clean[\"title\"], label)")
    diags = lsp_diagnostics(text)
    assert_equal [[3, 2, "assigned but unused variable - cleen"]], lines_of(diags)
    line = text.lines[2]
    units = line[0, line.index("cleen")].encode("UTF-16LE").bytesize / 2
    assert_equal line.index("cleen") + 1, units
    assert_equal [units, units + 5], [diags[0]["range"]["start"]["character"], diags[0]["range"]["end"]["character"]]
    assert_equal 3, Lyn::Lsp::RubyCheck.utf16("a😀b", 2)
    assert_equal 6, Lyn::Lsp::RubyCheck.utf16("a😀b", 5) # (past the end of the line: as many more)
    assert_equal 2, Lyn::Lsp::RubyCheck.utf16("a\xFFb".dup.force_encoding("UTF-8"), 2) # (not UTF-8: characters)
  end

  def test_a_page_lyn_rejects_gives_lyns_error_alone
    diags = lsp_diagnostics(MISSPELLED.sub("</form>", ""))
    assert_equal ["lyn-ruby"], diags.map { |d| d["source"] }
    assert_includes diags[0]["message"], "Unclosed JSX tag <form>"
  end

  def test_a_file_outside_a_project_and_an_unsaved_new_file
    srv = Lyn::Lsp::Server.new(input: StringIO.new, output: StringIO.new)
    ["file:///tmp/elsewhere/page.lynr", "untitled:Untitled-1"].each do |uri|
      assert_equal UNUSED, lines_of(srv.analyze_diagnostics(uri, MISSPELLED)), uri
    end
  end

  def test_a_big_page
    helpers = (0...400).map { |i| "\ndef helper_#{i}(x)\n  y = x + #{i}\n  y\nend\n" }.join
    text = MISSPELLED + helpers + "\ndef last\n  unused_at_the_end = 1\nend\n"
    srv = Lyn::Lsp::Server.new(input: StringIO.new, output: StringIO.new)
    last = text.lines.length - 1
    assert_equal UNUSED + [[last, 2, "assigned but unused variable - unused_at_the_end"]], lines_of(srv.analyze_diagnostics("file:///a/big.lynr", text))
  end

  def test_other_warnings_ruby_gives
    page = "def helper(clean)\n  %s\n  clean\nend\n\ndef Index\n  <p>{helper(1)}</p>\nend\n"
    srv = Lyn::Lsp::Server.new(input: StringIO.new, output: StringIO.new)
    assert_equal [[2, 2, "possibly useless use of == in void context"]], lines_of(srv.analyze_diagnostics("file:///a/b.lynr", format(page, "clean == 1")))
    assert_equal [[2, 2, "literal in condition"]], lines_of(srv.analyze_diagnostics("file:///a/b.lynr", format(page, "if 1 then clean end")))
  end

  def test_a_failing_compiler_or_check_is_logged_once_and_the_server_goes_on
    srv = Lyn::Lsp::Server.new(input: StringIO.new, output: StringIO.new)
    check = Lyn::Lsp::RubyCheck.method(:diagnostics)
    compile = Lyn::Compiler::FileCompiler.method(:compile_source)
    _out, err = capture_io do
      Lyn::Lsp::RubyCheck.define_singleton_method(:diagnostics) { |*| raise "boom" }
      2.times { assert_equal [], srv.analyze_diagnostics("file:///a.lynr", MISSPELLED) }
      Lyn::Compiler::FileCompiler.define_singleton_method(:compile_source) { |*, **| raise KeyError, "x" }
      2.times { assert_equal [], srv.analyze_diagnostics("file:///a.lynr", MISSPELLED) }
    ensure
      Lyn::Lsp::RubyCheck.define_singleton_method(:diagnostics, check)
      Lyn::Compiler::FileCompiler.define_singleton_method(:compile_source, compile)
    end
    logged = err.strip.split("\n")
    assert_equal 2, logged.length, err
    assert_includes logged[0], "the Ruby check failed on /a.lynr: RuntimeError: boom"
    assert_includes logged[1], "the compiler failed on /a.lynr: KeyError"
    # (and then it checks again)
    assert_equal UNUSED, lines_of(srv.analyze_diagnostics("file:///a.lynr", MISSPELLED))
  end

  # Lyn's compiler parses the page with Prism first, so the module it writes has no syntax error that Prism finds: these
  # are what the check does when Ruby's compiler still rejects it (Ruby 3.3, whose compiler isn't Prism), checked here
  # on code given to it directly
  Compiled = Struct.new(:ruby_code, :line_map, :file)

  def test_syntax_errors_in_the_compiled_module
    found = Lyn::Lsp::RubyCheck.diagnostics(Compiled.new("x = 1\ny = (1 +\n", [nil, 7], "/a.lynr"), "a\nb\nc\nd\ne\nf\n  y = (1 +\n")
    assert_equal [[7, 1]], lines_of(found).map { |l, s, _| [l, s] }.uniq
    assert_equal 2, found[0]["range"]["start"]["character"]
    assert_equal [], Lyn::Lsp::RubyCheck.diagnostics(Compiled.new("y = (1 +\n", [nil], "/a.lynr"), "") # (Lyn's own line)
  end

  def test_compile_errors_read_from_rubys_message
    # (Ruby 3.4+'s words, with Prism's lines under the first one)
    prism = "/a.lynr:3: syntax error found\n  2 | def f\n> 3 |   redo\n    |   ^~~~ Invalid redo\n  4 | end\n"
    assert_equal [[3, "Invalid redo"]], Lyn::Lsp::RubyCheck.compile_errors(prism)
    older = "/a.lynr: compile error (SyntaxError)\n/a.lynr:3: Invalid redo\n"
    assert_equal [[3, "Invalid redo"]], Lyn::Lsp::RubyCheck.compile_errors(older)
    assert_equal [[2, "syntax error found"]], Lyn::Lsp::RubyCheck.compile_errors("/a.lynr:2: syntax error found\n")
    assert_equal [], Lyn::Lsp::RubyCheck.compile_errors("no line here")
    # (an error Prism can't place, as on Ruby 3.3: the line from Ruby's message)
    compiled = Compiled.new("def f\n  redo\nend\n", [1, 2, 3], "/a.lynr")
    Prism.singleton_class.alias_method(:__lyn_parse, :parse)
    Prism.define_singleton_method(:parse) { |code| __lyn_parse("") }
    begin
      assert_equal [[2, 1, "Invalid redo"]], lines_of(Lyn::Lsp::RubyCheck.diagnostics(compiled, "def f\n  redo\nend\n")).map { |l, s, m| [l, s, m[/Invalid redo/]] }
    ensure
      Prism.singleton_class.alias_method(:parse, :__lyn_parse)
      Prism.singleton_class.remove_method(:__lyn_parse)
    end
  end
end
