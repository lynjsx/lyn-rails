# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "tmpdir"
require_relative "../lib/lyn_ruby"

class CompilerTest < Minitest::Test
  def assert_valid_js(code)
    out, err, status = Open3.capture3("node", "--check", stdin_data: code)
    assert status.success?, "Invalid JS emitted:\n#{code}\nSTDERR: #{err}\nSTDOUT: #{out}"
  end

  def test_static_component_ships_zero_bytes_of_js
    src = <<~'LYNR'
      def Hero(title: "Hello")
        return (
          <section class="hero">
            <h1>{title}</h1>
            <p>Pure Ruby SSR</p>
          </section>
        )
      end
    LYNR

    cf = Lyn::Compiler::FileCompiler.compile_source(src, file: "hero.lynr")
    assert_equal "", cf.js_code
    assert_empty cf.used_modules
    assert_empty cf.used_rb
    assert_equal 1, cf.components.size
    refute cf.components.first.is_interactive
  end

  # A Ruby hash keeps the order its keys are written in; a JS object literal lists integer-like keys first. Most
  # literals are already in JS's order and stay plain object literals; the others are built in order by rb.hash.
  def test_hash_literals_stay_object_literals_unless_js_would_reorder_them
    emit = lambda do |code|
      Lyn::Compiler::RbToJs.new(locals: { "h" => true, "k" => true }).emit_expr(Prism.parse(code).value)
    end
    assert_equal '({ "a": 1, "b": 2 })', emit.('{ a: 1, "b" => 2 }')
    assert_equal '({ "1": "x", "2": "y", "z": 0 })', emit.('{ 1 => "x", 2 => "y", z: 0 }')
    assert_equal '__pe.rb.hash([["b", 1], ["10", 2]])', emit.('{ "b" => 1, "10" => 2 }')
    assert_equal '__pe.rb.hash([["2", 1], ["1", 2]])', emit.('{ 2 => 1, 1 => 2 }')
    assert_equal '__pe.rb.hash([[k, 1]])', emit.('{ k => 1 }')
    assert_equal '__pe.rb.hash(h, [["a", 1]])', emit.('{ **h, "a" => 1 }')
    assert_equal '__pe.rb.hash([["__proto__", 1]])', emit.('{ "__proto__" => 1 }')
    assert_equal "__pe.rb.eq(h, k)", emit.("h == k")
    assert_equal "((h) === (1))", emit.("h == 1")
    assert_equal "__pe.php.json(h)", emit.("JSON.generate(h)")
    assert_equal "__pe.rb.keys(__pe.php.parseJson(k))", emit.("JSON.parse(k).keys")
  end

  def test_jsx_parser_distinguishes_less_than_operator_from_jsx_tags
    src = <<~'LYNR'
      def Meter(limit: 10)
        n = state(3)
        return (
          <div>
            {n < limit ? <span class="ok">Under</span> : <span class="warn">Over</span>}
            <button onClick={-> { n += 1 }}>+</button>
          </div>
        )
      end
    LYNR

    cf = Lyn::Compiler::FileCompiler.compile_source(src, file: "meter.lynr")
    assert cf.components.first.is_interactive
    assert_includes cf.used_modules, "blocks"
    assert_valid_js(cf.js_code)
  end

  def test_jsx_rejects_html_attr_with_children_and_mismatched_tags
    err1 = assert_raises(Lyn::CompileError) do
      Lyn::Compiler::FileCompiler.compile_source("def Bad\n  <div html={x}>oops</div>\nend", file: "bad.lynr")
    end
    assert_includes err1.message, "cannot have children"
    assert_equal 2, err1.line

    err2 = assert_raises(Lyn::CompileError) do
      Lyn::Compiler::FileCompiler.compile_source("def Bad\n  <div><span></div>\nend", file: "bad.lynr")
    end
    assert_includes err2.message, "Mismatched closing tag"
  end

  def test_prism_syntax_error_preserves_original_line_number
    src = <<~'LYNR'
      def Ok
        return (
          <div>
            <p>line 4</p>
          </div>
        )
      end

      def Broken
        x = (1 +
      end
    LYNR

    err = assert_raises(Lyn::CompileError) do
      Lyn::Compiler::FileCompiler.compile_source(src, file: "broken.lynr")
    end
    assert_operator err.line, :>=, 10
  end

  def test_compiles_call_6_slots_server_rpc_local_handlers_and_page_title
    src = <<~'LYNR'
      def save_name(name)
        "Saved #{name.upcase}"
      end

      def fmt_clicks(n)
        n == 1 ? "1 click" : "#{n} clicks"
      end

      def Panel(initial: 0)
        count = state(initial)
        name = state("")
        msg = state("")
        doubled = count * 2
        res, st, err, loading, upload, progress = call("/api/upload", method: "POST")
        bump = -> { count += 1 }
        Page.title("Panel #{count}")

        return (
          <section>
            <h2>{fmt_clicks(count)} ({doubled})</h2>
            <button onClick={bump}>+</button>
            <input value={name} onInput={->(e) { name = e.target.value }} />
            <button onClick={-> { msg = save_name(name) }} disabled={name.strip.empty?}>Save</button>
            <input type="file" onChange={->(e) { upload.call(e.target.files[0]) if e.target.files[0] }} />
            {loading ? <progress max="100" value={progress}>{progress}%</progress> : nil}
            {msg != "" ? <p>{msg}</p> : nil}
          </section>
        )
      end
    LYNR

    cf = Lyn::Compiler::FileCompiler.compile_source(src, file: "panel.lynr")
    assert_valid_js(cf.js_code)
    assert_includes cf.js_code, 'await __lyn.callServer("save_name", [s.name])'
    assert_includes cf.js_code, "await s.__call(0,"
    assert_includes cf.js_code, '"progress":"progress"'
    assert_includes cf.js_code, "__pe.fn.fmt_clicks"
    assert_includes cf.used_modules, "call"
    assert_includes cf.used_modules, "server"
    assert_includes cf.used_modules, "blocks"
    assert_includes cf.used_rb, "strip"
    assert_includes cf.used_rb, "empty"
  end

  def test_rb_json_tree_shaking_includes_only_requested_helpers
    bundle = Lyn::Runtime::BrowserRuntime.rb_bundle_for(["empty", "strip"])
    assert_match(/\bstrip\b/, bundle)
    assert_match(/\bempty\b/, bundle)
    assert_match(/\blength\b/, bundle) # transitive dep of empty()
    refute_match(/\bsort_by\b/, bundle)
    refute_match(/\bgroup_by\b/, bundle)
    assert_valid_js("var __pe = { php: {} }; #{bundle}")
  end

  def test_heredocs_and_html_entities_compile_cleanly
    src = <<~'LYNR'
      def CodeCard
        sample = <<~'RUBY'
          puts "hi"
        RUBY
        return (
          <section>
            <p>A &amp; B &lt;code&gt;</p>
            <pre>{sample}</pre>
          </section>
        )
      end
    LYNR

    cf = Lyn::Compiler::FileCompiler.compile_source(src, file: "code_card.lynr")
    Object.class_eval(cf.ruby_code, cf.file, 1)
    mod = Lyn::Compiled.const_get(cf.module_name.sub(/\ALyn::Compiled::/, ""))
    html = mod.CodeCard.to_s
    assert_includes html, "A &amp; B &lt;code&gt;"
    refute_includes html, "&amp;amp;"
    assert_includes html, "puts &quot;hi&quot;"
  end

  def test_multi_param_local_handler_lambdas_preserve_all_parameters
    src = <<~'LYNR'
      def MultiParamDemo
        emp = state(0)
        dept = state(1)
        day = state(0)
        open_modal = ->(emp_id, dept_id, day_idx) do
          emp = emp_id
          dept = dept_id
          day = day_idx
        end
        decide = lambda { |loan_id, decision| emp = loan_id; dept = decision }
        return (
          <div>
            <button type="button" onClick={-> { open_modal.call(7, 3, 2) }}>Add</button>
            <button type="button" onClick={-> { decide.call(9, 1) }}>Approve</button>
            <span>{emp}:{dept}:{day}</span>
          </div>
        )
      end
    LYNR

    cf = Lyn::Compiler::FileCompiler.compile_source(src, file: "multi_param_demo.lynr")
    assert_includes cf.js_code, "(s, p, emp_id, dept_id, day_idx) =>"
    assert_includes cf.js_code, "(s, p, loan_id, decision) =>"
    assert_valid_js(cf.js_code)
  end

  def test_block_loop_var_named_p_or_s_does_not_shadow_handler_params
    src = <<~'LYNR'
      def ShadowSafeDemo
        items = state([{ "id" => 10, "name" => "Sencha" }, { "id" => 20, "name" => "Matcha" }])
        picked = state(0)
        pick = ->(p, extra) { picked = p + extra }
        return (
          <div>
            {items.map { |p|
              <button key={p["id"]} type="button" onClick={-> { pick.call(p["id"], 5) }}>{p["name"]}</button>
            }}
            <span>{picked}</span>
          </div>
        )
      end
    LYNR

    cf = Lyn::Compiler::FileCompiler.compile_source(src, file: "shadow_safe_demo.lynr")
    # A Ruby local named like the generated code's own names (s, p, e) or a JS reserved word is written $name
    assert_includes cf.js_code, "($p) =>"
    assert_includes cf.js_code, "(s, p, $p, extra) =>"
    assert_valid_js(cf.js_code)
  end

  # A # comment runs to the end of its line, and the } is on the next one: nothing after it may go missing
  def test_comments_in_markup_expressions
    src = <<~'LYNR'
      def Row(label:, wide: false)
        <li class={wide ? "wide" : "narrow" # by default
        }>{label # what it says
        }</li>
      end

      def Index
        total = 5
        ok = true
        open = state(true)
        <div class={ok ? "a" : "b" # one of two
        }>
          {# only a note
          }
          <h1>Hello</h1>
          {# another note
          # on two lines
          }
          {total # of all rows
          } items, {total + 1} more
          {if open
            <b>open # no comment</b>
          end # of open
          }
          {open ? "yes" : "no" # reactive text
          }
          <Row label={"x # y" # a string, then a note
          } wide={true} />
          <p html={"<i>raw</i>" # as it is
          }></p>
          <button onClick={-> { open = !open } # toggles
          }>Toggle</button>
          {# last
          }
        </div>
      end
    LYNR
    cf = Lyn::Compiler::FileCompiler.compile_source(src, file: "comments.lynr")
    html = Dir.mktmpdir do |dir|
      File.write(File.join(dir, "comments.lynr"), src)
      project = Lyn::Project.new(Lyn::Config.new(root: dir).tap { |c| c.sources = ["."] })
      Lyn::Runtime::ComponentContext.reset!(resolver: project.method(:resolve_component))
      project.render_component("Index", {}).to_s.squeeze(" ")
    end
    assert_equal ['<h1>Hello</h1>', '5 items, 6 more', '<!--pe:b:0--><b>open # no comment</b><!--/pe:b:0-->', '<!--pe:t:0-->yes<!--/pe:t:0-->',
                  '<li class="wide">x # y</li>', '<i>raw</i></p>', 'Toggle</button>'], html.scan(%r{<h1>.*?</h1>|5 items, 6 more|<!--pe:b:0-->.*?<!--/pe:b:0-->|<!--pe:t:0-->.*?<!--/pe:t:0-->|<li.*?</li>|<i>raw</i></p>|Toggle</button>}m)
    assert_match(/\A<div[^>]* class="a"/, html)
    refute_match(/note|of all rows|toggles|by default/, html)
    assert_valid_js(cf.js_code)
  end

  # The lines of errors after such a comment are still the file's
  def test_the_line_of_an_error_after_a_comment
    src = "def Index\n  <div>\n    {1 # one\n    }\n    {# note\n    }\n    <p>{raise \"boom\"}</p>\n  </div>\nend\n"
    map = Lyn::Compiler::FileCompiler.compile_source(src, file: "lines.lynr").then { |cf| cf.ruby_code.lines.zip(cf.line_map) }
    assert_equal [7], map.select { |code, _| code.include?("raise") }.map(&:last)
  end
end
