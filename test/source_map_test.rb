# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require_relative "../lib/lyn_rails"

# Backtraces from compiled .lynr code point at the .lynr line that raised (Lyn::SourceMap).
class SourceMapTest < Minitest::Test
  DRIFT = <<~'LYNR'
    def first_fn
      raise "line 2"
    end

    def Drift(n: 1)
      label = n > 0 ? "pos" : "neg"
      x = state(0)
      <div>
        <p>{label}</p>
        <button onClick={-> { x = x + 1 }}>{x}</button>
        <span>{boom_in_jsx(n)}</span>
      </div>
    end

    def boom_in_jsx(n)
      raise "line 16"
    end

    def Nest(items: [{ "n" => 1 }, { "n" => nil }])
      <ul>
        {items.map { |it|
          <li key={it["n"]}>
            <b>{it["n"] + 1}</b>
          </li>
        }}
      </ul>
    end

    def MultiLineAttr
      <p class={
        nil.upcase
      }>x</p>
    end

    route "/api/boom", method: "GET"
    def boom
      Integer("not a number")
    end
  LYNR

  def setup
    Lyn::Runtime::LiveHub.reset!
    @dir = Dir.mktmpdir("lyn_srcmap")
    FileUtils.mkdir_p(File.join(@dir, "ui/pages"))
    @file = File.join(@dir, "ui/pages/drift.lynr")
    File.write(@file, DRIFT)
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def project(hot: false, &blk)
    cfg = Lyn::Config.new(root: @dir)
    cfg.hot_reload = hot
    cfg.error_logger = nil
    blk&.call(cfg)
    Lyn::Project.new(cfg)
  end

  # The .lynr lines of the backtrace, innermost first ("drift.lynr:16 boom_in_jsx")
  def lynr_lines(error)
    error.backtrace.grep(/drift\.lynr:/).map do |f|
      "#{f[/drift\.lynr:\d+/]} #{f[/\.(\w+)'?\z/, 1]}"
    end
  end

  def render_error(proj, component)
    Lyn::Runtime::ComponentContext.reset!(resolver: proj.method(:resolve_component))
    proj.render_component(component, {})
    flunk "#{component} should raise"
  rescue StandardError => e
    e
  end

  def test_functions_map_to_their_lines
    mod = project.components["Drift"][:mod]
    err = assert_raises(RuntimeError) { mod.first_fn }
    Lyn::SourceMap.remap!(err)
    assert_equal "drift.lynr:2 first_fn", lynr_lines(err).first
  end

  def test_rendering_errors_map_through_jsx
    proj = project
    assert_equal ["drift.lynr:16 boom_in_jsx", "drift.lynr:11 Drift"], lynr_lines(render_error(proj, "Drift")).first(2)
    assert_equal "drift.lynr:23 Nest", lynr_lines(render_error(proj, "Nest")).first, "inside nested JSX in a .map block"
    assert_equal "drift.lynr:31 MultiLineAttr", lynr_lines(render_error(proj, "MultiLineAttr")).first,
                 "code on the line after the attribute's {"
  end

  def test_verbatim_lines_map_to_their_source_line
    files = Dir[File.expand_path("../examples/**/*.lynr", __dir__)] + [@file]
    checked = 0
    files.each do |f|
      src = File.readlines(f, chomp: true)
      cf = Lyn::Compiler::FileCompiler.compile_file(f)
      refute_match(/[\u0001\u0002]|# @lyn:/, cf.ruby_code, "no bookkeeping left in #{f}")
      assert_equal cf.line_map.length + 2, cf.ruby_code.lines.length, "map covers all but the LYN_CLIENT_PROPS lines"
      cf.ruby_code.lines(chomp: true).each_with_index do |line, i|
        t = line.strip
        next if t.length < 12 || t.start_with?("#")
        hits = src.each_index.select { |j| src[j].strip == t }
        next unless hits.size == 1
        checked += 1
        assert_equal hits.first + 1, cf.line_map[i], "#{File.basename(f)} compiled line #{i + 1}: #{t}"
      end
    end
    assert_operator checked, :>=, 20
  end

  def test_remap_is_idempotent_and_follows_causes
    mod = project.components["Drift"][:mod]
    outer = begin
      begin
        mod.first_fn
      rescue StandardError
        raise ArgumentError, "wrapped"
      end
    rescue StandardError => e
      e
    end
    Lyn::SourceMap.remap!(outer)
    once = outer.cause.backtrace.dup
    Lyn::SourceMap.remap!(outer)
    assert_equal once, outer.cause.backtrace
    assert_equal "drift.lynr:2 first_fn", lynr_lines(outer.cause).first
    assert_equal "drift.lynr:2", Lyn::SourceMap.app_frames(outer.cause).first[/drift\.lynr:\d+/]
  end

  def test_http_errors_carry_mapped_lines
    logged = []
    app = Lyn::Http::App.new(project(hot: true) { |c| c.error_logger = ->(e, _r) { logged << e.backtrace.first } })
    res = app.handle(Lyn::Http::Request.build(method: "GET", path: "/api/boom"))
    assert_equal 500, res.status
    body = JSON.parse(res.body_string)
    assert_equal "ArgumentError", body["exception"]
    assert_match(%r{\Aui/pages/drift\.lynr:37:}, body["trace"].first, "dev mode: relative path, .lynr line")
    assert_match(/drift\.lynr:37:/, logged.first)

    prod = Lyn::Http::App.new(project)
    body = JSON.parse(prod.handle(Lyn::Http::Request.build(method: "GET", path: "/api/boom")).body_string)
    assert_equal({ "ok" => false, "error" => "Internal Server Error" }, body)
  end

  def test_hot_reload_uses_the_new_lines
    proj = project(hot: true)
    assert_equal "drift.lynr:16 boom_in_jsx", lynr_lines(render_error(proj, "Drift")).first
    File.write(@file, "# a comment\n# another\n#{DRIFT}")
    File.utime(Time.now + 5, Time.now + 5, @file)
    proj.refresh!
    assert_equal "drift.lynr:18 boom_in_jsx", lynr_lines(render_error(proj, "Drift")).first
  end
end
