# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "net/http"
require "open3"
require "rbconfig"
require "socket"
require_relative "../lib/lyn_ruby"
require_relative "../lib/lyn/cli"

# Debugging in VS Code (docs/cli.md, "Debug in VS Code"): source maps of the dev server's browser code, compiled Ruby on
# the .lynr file's lines under rdbg, the .vscode files of `lynr new`, and `lynr serve --reuse`.
class VscodeDebugTest < Minitest::Test
  ENV_KEYS = %w[LYN_APP_SECRET RACK_ENV RAILS_ENV APP_ENV LYN_ENV].freeze
  EXE = File.expand_path("../exe/lynr", __dir__)
  DebugCode = Lyn::Compiler::DebugCode

  PAGE = <<~'LYNR'
    API_KEY = "server-only-key"

    def save_note(text)
      clean = text.strip
      clean + API_KEY[0, 0]
    end

    def shout(text) = text.upcase

    def Index
      count = state(0)
      said = state("")
      size = 2
      words = %w[a b].map do |w|
        w * size
      end
      reset = -> {
        count = 0
      }

      return (
        <main>
          <p>{words.join(",")}</p>
          <b>{shout("c#{count}")}</b>
          <button id="add" onClick={-> {
            count += 1
            said = "N#{count}" if count > 1
          }}>{count}</button>
          <button id="one" onClick={-> { count += 10; said = save_note("x") }}>{said}</button>
          <button id="reset" onClick={reset}>reset</button>
          <ul>{[1, 2].map { |i| <li onClick={-> { count = i }}>{i + count}</li> }}</ul>
        </main>
      )
    end
  LYNR

  def setup
    @saved_env = ENV_KEYS.to_h { |k| [k, ENV.delete(k)] }
    ENV["LYN_APP_SECRET"] = "s" * 40
    Lyn.reset!
    @dir = File.realpath(Dir.mktmpdir("lyn_vscode"))
    @pids = []
  end

  def teardown
    @pids.each do |pid|
      Process.kill("KILL", pid)
      Process.wait(pid)
    rescue SystemCallError
      nil
    end
    Lyn.reset!
    @saved_env.each { |k, v| v ? ENV[k] = v : ENV.delete(k) }
    FileUtils.rm_rf(@dir)
  end

  # --- Browser ------------------------------------------------------------------------------------------------------

  def test_handlers_map_to_their_lines_and_share_none_with_code_that_runs_at_load
    script = scripts(page(hot: true)).find { |s| s.include?('__lyn.guard("Index"') }
    lines, map = decode(script)
    assert_includes script, "\n//# sourceURL=lyn:///index.lynr.Index.js\n"
    assert_equal ["file://#{@dir}/ui/pages/index.lynr"], map["sources"]
    {
      "(s.count += 1);" => "count += 1", "s.said = (\"N\"" => "said = \"N", "(s.count += 10);" => "count += 10",
      "s.said = await" => "save_note(", "s.count = 0;" => "count = 0", "s.count = i;" => "count = i"
    }.each do |js, ruby|
      at = lines.index { |l, _| l.include?(js) }
      refute_nil at, js
      code, from = lines[at]
      from ||= lines[at - 1][1] # (a statement with a condition has its line where the if starts)
      assert_includes PAGE.lines[from - 1], ruby, js
      refute_match(/__lyn\.(guard|register)|fn: \(s, p\) =>|\(s, p\) => \(__pe/, code, js)
    end
    lines.each { |code, from| refute_match(/__lyn\.(guard|register)|texts:/, code) if from }
  end

  def test_a_helper_is_a_script_of_its_own
    script = scripts(page(hot: true)).find { |s| s.start_with?("__pe.fn.shout") }
    lines, = decode(script)
    assert_includes script, "//# sourceURL=lyn:///index.lynr.shout.js"
    assert_equal [8], lines.filter_map { |_, from| from }
  end

  def test_the_map_has_no_server_code
    body = page(hot: true)
    maps = body.scan(/base64,([A-Za-z0-9+\/=]+)/).map { |(data)| data.unpack1("m") }
    refute_empty maps
    maps.each { |map| refute_includes JSON.parse(map), "sourcesContent" }
    refute_includes body + maps.join, "server-only-key"
  end

  def test_production_has_no_map_and_the_same_code
    body = page(hot: false)
    refute_match(/sourceMappingURL|sourceURL|[\x01\x02]/, body)
    assert_equal 1, scripts(body).length
    ENV["LYN_ENV"] = "production"
    refute_match(/sourceMappingURL|sourceURL/, page(hot: true))
  end

  def test_compiling_for_debugging_changes_nothing_else
    Dir.glob(File.expand_path("../examples/**/*.lynr", __dir__)).each do |file|
      plain = Lyn::Compiler::FileCompiler.compile_file(file)
      debug = Lyn::Compiler::FileCompiler.compile_file(file, debug: true)
      assert_nil plain.debug_parts
      %i[js_code component_js browser_components ruby_code].each { |part| assert_equal plain[part], debug[part], "#{file} #{part}" }
      assert_equal plain.js_code, debug.debug_parts.map { |_, js| DebugCode.strip(js) }.join("\n"), file
    end
  end

  def test_the_debug_code_runs
    skip "node not installed" unless system("node", "-v", out: File::NULL, err: File::NULL)
    body = page(hot: true)
    file = File.join(@dir, "pages.json")
    File.write(file, JSON.generate("/" => { "body" => body }))
    spec = { "watch" => ['[id="add"]', '[id="one"]'], "actions" => %w[add add reset].map { |id| { "selector" => "[id=\"#{id}\"]", "type" => "click" } } }
    out, status = Open3.capture2e("node", File.join(__dir__, "js/doc_challenge.js"), file, File.join(__dir__, "../runtime/dist"), "/", JSON.generate(spec))
    assert status.success?, out
    got = JSON.parse(out.lines.last)
    assert_empty got["errors"]
    assert_equal %w[0 1 2 0], got["texts"]['[id="add"]'].drop(1)
    assert_equal ["", "", "N2", "N2"], got["texts"]['[id="one"]'].drop(1)
  end

  # --- Server -------------------------------------------------------------------------------------------------------

  def test_compiled_ruby_on_the_lines_of_the_file_is_the_same_program
    files = Dir.glob(File.expand_path("../examples/**/*.lynr", __dir__))
    files.each do |file|
      cf = Lyn::Compiler::FileCompiler.compile_file(file)
      lines = cf.ruby_code.lines(chomp: true)
      defs = Prism.parse(cf.ruby_code).value.statements.body.first.body.body
      defs.each do |node|
        range = (node.location.start_line - 1)..(node.location.end_line - 1)
        placed = DebugCode.on_source_lines(lines[range], cf.line_map[range], cf.line_map[range].compact.min || 1)
        assert DebugCode.same_code?(lines[range].join("\n"), placed), "#{file}: #{lines[range].first}"
      end
    end
  end

  def test_a_breakpoint_stops_in_a_component_and_a_server_function
    rdbg = File.join(RbConfig::CONFIG["bindir"], "rdbg")
    skip "rdbg not installed" unless File.executable?(rdbg)
    project
    script = File.join(@dir, "run.rb")
    File.write(script, <<~RUBY)
      require #{File.expand_path('../lib/lyn_ruby', __dir__).inspect}
      app = Lyn::Http::App.from_config(#{@dir.inspect}, hot: true)
      puts Lyn::Testing::AppTester.new(app).get("/").body[/<p>.*?<\\/p>/]
      mod = Lyn::Compiled.const_get(Lyn::Compiled.constants.grep(/M_Index/).first)
      puts mod.save_note(" ok ")
    RUBY
    file = File.join(@dir, "ui/pages/index.lynr")
    out, = Open3.capture2e({ "NO_COLOR" => "1" }, rdbg, "-c", "-e", "break #{file}:15 do: p [:block, w, size]",
                           "-e", "break #{file}:5 do: p [:function, clean]", "-e", "c", "--", RbConfig.ruby, script, stdin_data: "")
    assert_includes out, '[:block, "a", 2]'
    assert_includes out, '[:function, "ok"]'
    assert_includes out, "<p>aa,bb</p>"
  end

  # --- lynr new -----------------------------------------------------------------------------------------------------

  def test_new_writes_files_whose_names_fit_together
    files = vscode_files
    launch = files["launch.json"]
    labels = files["tasks.json"]["tasks"].map { |t| t["label"] }
    names = launch["configurations"].map { |c| c["name"] }
    assert_equal ["Lyn: browser only", "Lyn: server only", "Lyn: browser at 8090"], names
    launch["configurations"].filter_map { |c| c["preLaunchTask"] }.each { |label| assert_includes labels, label }
    assert_equal ["Lyn: full stack (server + browser)"], launch["compounds"].map { |c| c["name"] }
    launch["compounds"].each { |c| assert_empty c["configurations"] - names }
    assert_equal({ "debug.allowBreakpointsEverywhere" => true }, files["settings.json"])
  end

  def test_new_keeps_files_that_are_there
    FileUtils.mkdir_p(File.join(@dir, "app/.vscode"))
    File.write(File.join(@dir, "app/.vscode/launch.json"), "mine")
    capture_io { assert_equal 0, Lyn::Cli.run(["new", File.join(@dir, "app")]) }
    assert_equal "mine", File.read(File.join(@dir, "app/.vscode/launch.json"))
    assert File.file?(File.join(@dir, "app/.vscode/tasks.json"))
  end

  def test_the_documented_files_are_the_ones_new_writes
    blocks = File.read(File.expand_path("../docs/cli.md", __dir__)).scan(/^```json\n(.*?)^```/m).flatten
    vscode_files.each { |name, data| assert(blocks.any? { |b| (JSON.parse(b) rescue nil) == data }, name) }
  end

  # --- lynr serve ---------------------------------------------------------------------------------------------------

  def test_serve_reuse
    project
    tasks = vscode_files["tasks.json"]["tasks"]
    ready = Regexp.new(tasks[0]["problemMatcher"]["background"]["endsPattern"])
    port = free_port
    out = serve(port)
    assert_match ready, out

    said, status = lynr("serve", @dir, "--reuse", "--port", port)
    assert status.success?, said
    assert_match ready, said
    said, status = lynr("serve", @dir, "--port", port)
    assert_equal 1, status.exitstatus
    assert_includes said, "127.0.0.1:#{port} is already in use"
    refute_match ready, said

    said, status = lynr("serve", File.join(@dir, "app"), "--reuse", "--port", port) # another project
    assert_equal 1, status.exitstatus
    assert_includes said, "is already in use by another server"
    refute_match ready, said

    # The full stack option's wait for the server
    wait = tasks[1]
    out, status = Open3.capture2e(wait["command"], *wait["args"].map { |a| a.sub("8090", port.to_s) })
    assert status.success?, out
  end

  def test_the_project_is_named_by_a_hash_in_development_only
    app = Lyn::Http::App.from_config(project, hot: true)
    res = Lyn::Testing::AppTester.new(app).get("/_lyn/hmr")
    assert_match(/\A\h{16}\z/, res.headers["x-lyn-project"])
    res = Lyn::Testing::AppTester.new(Lyn::Http::App.from_config(@dir, hot: false)).get("/_lyn/hmr")
    assert_nil res.headers["x-lyn-project"]
  end

  private

  def project
    FileUtils.mkdir_p(File.join(@dir, "ui/pages"))
    File.write(File.join(@dir, "lyn.json"), JSON.generate("sources" => ["ui"], "pages" => "ui/pages"))
    File.write(File.join(@dir, "ui/pages/index.lynr"), PAGE)
    @dir
  end

  def page(hot:)
    res = Lyn::Testing::AppTester.new(Lyn::Http::App.from_config(project, hot: hot)).get("/")
    assert_equal 200, res.status, res.body[0, 600]
    res.body
  end

  def scripts(body) = body.scan(%r{<script data-lyn-components[^>]*>(.*?)</script>}m).flatten

  # [[[generated line, the .lynr line it is from or nil], ...], the map]
  def decode(script)
    map = JSON.parse(script[/base64,([A-Za-z0-9+\/=]+)/, 1].unpack1("m"))
    line = 0
    from = map["mappings"].split(";", -1).map do |segment|
      fields = segment.empty? ? [] : vlq(segment)
      next nil if fields.length < 4
      line += fields[2]
      line + 1
    end
    [script.lines(chomp: true).first(from.length).zip(from), map]
  end

  def vlq(text)
    out = []
    value = shift = 0
    text.each_char do |c|
      digit = DebugCode::BASE64.index(c)
      value |= (digit & 31) << shift
      shift += 5
      next if digit & 32 != 0
      out << (value.odd? ? -(value >> 1) : value >> 1)
      value = shift = 0
    end
    out
  end

  def vscode_files
    dir = File.join(@dir, "app")
    capture_io { assert_equal 0, Lyn::Cli.run(["new", dir]) } unless File.directory?(dir)
    Dir.children(File.join(dir, ".vscode")).to_h { |name| [name, JSON.parse(File.read(File.join(dir, ".vscode", name)))] }
  end

  def free_port = TCPServer.open("127.0.0.1", 0) { |s| s.addr[1] }

  def lynr(*args) = Open3.capture2e(RbConfig.ruby, EXE, *args.map(&:to_s))

  # Starts a server and returns the line that says it runs
  def serve(port)
    read, write = IO.pipe
    @pids << spawn(RbConfig.ruby, EXE, "serve", @dir, "--port", port.to_s, out: write, err: write)
    write.close
    assert read.wait_readable(30), "nothing printed"
    read.gets
  end
end
