# frozen_string_literal: true

require_relative "support/parity_app"
require_relative "../lib/lyn/cli"

# An error names the file and the line of the statement in it: each expression below marked with at("...") throws in turn,
# and the first frame of the error has to be its own line.
class ErrorLinesTest < Minitest::Test
  include ParityApp

  PAGE = <<~'LYNR'
    # A page with markup of all kinds
    TOP = at("a constant")

    def helper(
      value = at("a default by position"),
      other: at("a default")
    )
      text = <<~TEXT
        one
        #{at("a heredoc")}
      TEXT
      at("after a heredoc")
      text + value.to_s
    end

    def Row(
      label:,
      size: at("a component's default"),
      children: nil
    )
      at("a component before the page")
      <li
        class="row"
        title={
          at("an attribute on a line of its own")
        }
      >
        {label}

        {children}
        {at("after children")}
      </li>
    end

    def Index
      n = state(at("a first value"))
      double = n.to_i * 2
      items = [
        1,
        at("in an array")
      ]
      save = ->(e) do
        e.preventDefault()
        n = 1
      end
      Page.title(
        at("an argument on a line of its own")
      )
      at("before the markup")
      return (
        <main class={"a" + at("an attribute").to_s} data-x="1"
              id={at("a second line of a tag")}>
          <style>{"
            .a { color: red }
          "}</style>
          {at("a child")}
          text of
          several lines {at("after text")} and {at("twice on a line")}
          <button onClick={save}>{n} {double}</button>
          {items.map { |item|
            <Row label={at("a prop in a list")} key={item}>
              <b>
                {at("children in a list")}
              </b>
            </Row>
          }}
          {items.any? ? (
            <p>
              {at("in a condition")}
            </p>
          ) : (
            <i>none</i>
          )}
          {if items.any?
            at("in an if")
          end}
          <Row
            label={helper()}
          />
          <></>
          <After />
        </main>
      )
    end

    def After
      at("a component after the page")
      total = [1, 2].sum do |x|
        at("in a block")
        x
      end
      return <p>
        {total}
        {at("in short markup")}
      </p>
    end

    route "/api/last"
    def last
      at("an endpoint after the components")
      { ok: true }
    end
  LYNR

  SPOTS = PAGE.lines.each_with_index.flat_map { |line, i| line.scan(/at\("([^"]+)"\)/).flatten.map { |name| [name, i + 1] } }.to_h
  HELPER = 'module Kernel; def at(name) = $spot == name ? raise("spot: #{name}") : 0; end'

  def setup
    super
    $spot = nil
    Object.class_eval(HELPER, "/elsewhere/helper.rb")
  end

  def teardown
    $spot = nil
    Kernel.send(:remove_method, :at)
    super
  end

  # The line of the first frame in the file, for an error at each marked place
  def lines_named(root = @dir)
    capture_io do
      @app = make_app({ "ui/pages/index.lynr" => PAGE })
      @app = Lyn::Http::App.from_config(root, hot: true) unless root == @dir
    end
    file = File.join(root, "ui/pages/index.lynr")
    (SPOTS.keys - ["a constant"]).to_h do |name|
      $spot = name
      logged = nil
      @app.project.config.error_logger = ->(error, _req) { logged = error }
      res = nil
      capture_io { res = @app.handle(request("GET", name == "an endpoint after the components" ? "/api/last" : "/")) }
      assert_equal 500, res.status, name
      assert_equal "spot: #{name}", logged.message
      frames = logged.backtrace.grep(/index\.lynr:/)
      assert frames.first&.start_with?(file), "#{name}: #{frames.first}"
      [name, [frames.first[/index\.lynr:(\d+)/, 1].to_i, res.body_string]]
    end
  end

  def test_every_place_names_its_line
    lines = lines_named
    assert_equal SPOTS.reject { |name, _| name == "a constant" }, lines.transform_values(&:first)
    lines.each { |name, (line, body)| assert_match(/index\.lynr:#{line}\b/, body, name) }
  end

  # The project, its cache and the folder for temporary files reached through links, as /var is on a Mac and the shared
  # folder of a release on a server
  def test_the_same_through_links
    link = "#{@dir}-link"
    File.symlink(@dir, link)
    FileUtils.mkdir_p(File.join(@dir, "real/cache"))
    File.symlink(File.join(@dir, "real/cache"), File.join(@dir, ".lyn-cache"))
    assert_equal SPOTS.reject { |name, _| name == "a constant" }, lines_named(link).transform_values(&:first)
    assert_equal 0, Lyn::Cli.new(["build", link]).then { |cli| capture_io { @code = cli.run } && @code }
    app = Lyn::Http::App.from_config(link, hot: false)
    assert_equal 1, app.project.from_build
    $spot = "in a condition"
    _, err = capture_io { assert_equal 500, app.handle(request("GET", "/")).status }
    assert_match(/index\.lynr:#{SPOTS['in a condition']}\b/, err)
  ensure
    File.unlink(link)
  end

  # A call with too few arguments: Ruby names the def
  def test_a_call_that_does_not_fit
    app = make_app({ "ui/pages/index.lynr" => "def Index\n  <p>{pair(1)}</p>\nend\n\n\ndef pair(one, two)\n  one\nend\n" })
    logged = nil
    app.project.config.error_logger = ->(error, _req) { logged = error }
    capture_io { assert_equal 500, app.handle(request("GET", "/")).status }
    assert_equal %w[6 2], logged.backtrace.grep(/index\.lynr:/).first(2).map { |frame| frame[/lynr:(\d+)/, 1] }
  end

  # What only Ruby's compiler finds names lines of the compiled code
  def test_a_syntax_error_of_rubys_compiler
    app = make_app
    write("ui/pages/index.lynr", "def Index\n  n = state(0)\n  <p>\n    {n}\n    <button onClick={-> { n += 1 }}>x</button>\n  </p>\nend\n\ndef other(x)\n  x.match?(/[/)\nend\n")
    compiled = Lyn::Compiler::FileCompiler.compile_file(File.join(@dir, "ui/pages/index.lynr"))
    error = assert_raises(Lyn::CompileError) { app.project.send(:load_compiled_module, compiled) }
    assert_equal 10, error.line
    refute_includes error.message, "Compiled"
  end
end
