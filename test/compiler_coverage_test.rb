# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require_relative "../lib/lyn_ruby"

class CompilerCoverageTest < Minitest::Test
  def assert_valid_js(code)
    out, err, status = Open3.capture3("node", "--check", stdin_data: code)
    assert status.success?, "Invalid JS emitted:\n#{code}\nSTDERR: #{err}\nSTDOUT: #{out}"
  end

  def compile_and_eval(src, file: "cov_test.lynr")
    cf = Lyn::Compiler::FileCompiler.compile_source(src, file: file)
    Object.class_eval(cf.ruby_code, cf.file, 1)
    mod = Lyn::Compiled.const_get(cf.module_name.sub(/\ALyn::Compiled::/, ""))
    [cf, mod]
  end

  def test_rb_to_js_expressions_operators_and_control_flow
    src = <<~'LYNR'
      def save_remote(val)
        val.to_s
      end

      def helper_multi(x)
        y = x + 1
        y * 2
      end

      def ExprKitchen(label: "hi", ratio: 1.5, perm_key: "docs.edit")
        count = state(1)
        flag = state(false)
        items = state([1, 2, 3])
        meta = state({ a: 1, "b" => 2 })
        text = state("hello")
        opt = state(nil)
        dyn_perm = state("docs.view")
        cur_path = Page.path
        res, st, err, loading, run_it, prog = call("/api/data", method: "POST", headers: { "X-A" => "1" }, body: { c: count }, credentials: "include", lazy: false)
        cb_data, cb_st, cb_err, cb_load, cb_run = call(->(id) { save_remote(id) }, lazy: true)
        cb2_data, _cb2_st = call(-> { save_remote(count) })

        local_fn = -> { count += 1 }
        local_async = ->(x) { save_remote(x) }
        old_lambda = lambda { |ev| count -= 1 }

        Page.title("Count #{count}")
        Page.head({ description: "Count #{count}" })
        Page.redirect("/go/#{count}")

        return (
          <div class="kitchen">
            <p>{cur_path} {Page.path}</p>
            <p>{count + 1.5}</p>
            <p>{flag ? "yes" : "no"}</p>
            <p>{unless flag; "off"; else "on"; end}</p>
            <p>{if count == 1; "one"; elsif count == 2; "two"; else "many"; end}</p>
            <p>{if count > 5; "big"; end}</p>
            <p>{case; when count > 2; "gt2"; else "le2"; end}</p>
            <p>{(1..count).to_s} {(1...count).to_s}</p>
            <p>{items.map(&:to_s).join(",")} {items.map(&:custom_prop).join(",")}</p>
            <p>{items.map { |x| y = x + 1; y * 2 }.join(",")}</p>
            <p>{(count += 1; count -= 1; count *= 2; count /= 2; count %= 3; count **= 2; opt ||= "def")}</p>
            <p>{[*items, 99].length} {({ k: 1, "s" => 2, count => 3, **meta }).keys.length}</p>
            <p>{!flag} {-count} {+count}</p>
            <p>{Math.max(count, 2)} {Date.new(count).to_s}</p>
            <p>{text.sub(/abc/im, "x")}</p>
            <p>{Permissions.allowed?("docs.view")} {Lyn::Permissions.allowed?(perm_key)}</p>
            <p>{begin; count + 1; rescue => ex; ex.message; ensure; count += 0; end}</p>
            <p>{(x = 10; x = 20; x)}</p>
            <p>{(->(a) { save_remote(a) }).to_s}</p>
            <p>{cb_data} {cb2_data} {res} {st} {err} {loading} {prog}</p>
            <button onClick={run_it}>Run</button>
            <button onClick={old_lambda}>OldLambda</button>
            <button onClick={local_fn}>LocalFn</button>
            <button onClick={save_remote(count)}>DirectCall</button>
            <button onClick={count += 1}>DirectAssign</button>
            <button onClick={lambda { |e| count += 1 }}>InlineLambda</button>
            <button onClick={->(e) {
              local_fn
              local_async.call(count)
              run_it(count)
              cb_run.call(count)
              setTimeout(-> { count += 1 }, 10)
              count **= 2
              v = (count += 1)
              unless flag
                count += 1
              else
                count -= 1
              end
              if count == 1
                count = 2
              elsif count == 2
                count = 3
              else
                count = 4
              end
              begin
                Page.title("Updated")
                Page.title
                Page.head({ title: "H" })
                Page.redirect("/next")
                return count if count > 10
                return
              rescue => e2
                count = 0
              ensure
                flag = true
              end
            }}>Complex</button>
            {count > 0 ? (
              <>
                <span disabled permission="docs.view" onClick="noop">A</span>
                <span permission={perm_key} onClick={run_it}>B</span>
                <span onClick={local_fn}>C</span>
                <span onClick={lambda { |e| count += 1 }}>D</span>
                <span onClick={save_remote(count)}>E</span>
                <span onClick={count += 1}>F</span>
                <ChildWidget title="hello" active count={count} onClick={-> { count += 1 }} permission="docs.edit">
                  <em>Nested</em>
                </ChildWidget>
                <ChildWidget title="plain" permission={perm_key} />
                <ChildWidget title="noperm" />
              </>
            ) : nil}
            <div html={text}></div>
            <div html="<b>static</b>"></div>
            <div class="empty"></div>
            <span permission={dyn_perm}>ReactivePerm</span>
            <ChildWidget title="static" active>
              <span>ChildBody</span>
            </ChildWidget>
          </div>
        )
      end

      def ChildWidget(title: "", active: false, count: 0, onClick: nil, children: nil)
        return (<div data-title={title} data-active={active}>{children}</div>)
      end
    LYNR

    cf = Lyn::Compiler::FileCompiler.compile_source(src, file: "kitchen.lynr")
    assert_valid_js(cf.js_code)
    assert_includes cf.used_modules, "nav"
    assert_includes cf.used_modules, "call"
    assert_includes cf.used_modules, "blocks"
    assert_includes cf.used_modules, "components"
    assert_includes cf.used_modules, "server"
    assert_includes cf.used_rb, "range"
    assert_includes cf.used_rb, "is_allowed"
    assert_includes cf.js_code, "nav: true"
    assert_includes cf.js_code, "__pe.frag("
    assert_includes cf.js_code, "__pe.c(__pe.cmp[\"ChildWidget@"
    assert_includes cf.js_code, "new Date("
    assert_includes cf.js_code, "/abc/ims" # Ruby's /m (a dot matches a newline) is JS's s; ^ and $ always match per line
    assert_includes cf.js_code, "credentials:"
    assert_includes cf.js_code, "headers:"
    assert_includes cf.js_code, "body:"
  end

  def test_rb_to_js_direct_edge_cases
    # Exercise remaining direct unit paths in RbToJs
    tr = Lyn::Compiler::RbToJs.new(
      jsx_nodes: [],
      state_vars: { "cnt" => true },
      derived_vars: { "dbl" => Prism.parse("cnt * 2").value },
      prop_vars: { "title" => true },
      local_handlers: {},
      call_runners: { "go" => 0 },
      locals: { "loc" => true }
    )

    assert_equal "", tr.emit_derived_preamble
    tr_empty = Lyn::Compiler::RbToJs.new
    assert_equal "", tr_empty.emit_derived_preamble

    # Ruby the browser compiler can't translate is a compile error, never JavaScript that fails in the browser
    self_node = Prism.parse("self").value.statements.body.first
    assert_raises(Lyn::CompileError) { tr.emit_expr(self_node) }

    # ReturnNode as expr (with and without value)
    ret_val = Prism.parse("return 42").value.statements.body.first
    ret_nil = Prism.parse("return").value.statements.body.first
    assert_equal "42", tr.emit_expr(ret_val)
    assert_equal "null", tr.emit_expr(ret_nil)

    # LocalVariableWriteNode as expr (for state var and non-state var)
    w_state = Prism.parse("cnt = 5").value.statements.body.first
    assert_equal "(s.cnt = 5)", tr.emit_expr(w_state)
    w_loc = Prism.parse("fresh = 7").value.statements.body.first
    assert_equal "(fresh = 7)", tr.emit_expr(w_loc)

    # LocalVariableOrWriteNode on prop and unknown var
    or_prop = Prism.parse("title ||= 'x'").value.statements.body.first
    assert_includes tr.emit_expr(or_prop), "p.title"
    or_unk = Prism.parse("other ||= 1").value.statements.body.first
    assert_includes tr.emit_expr(or_unk), "other"

    # Unless statement with as_return: true
    unl = Prism.parse("unless cnt > 0; 1; end").value.statements.body.first
    assert_includes tr.emit_statement(unl, as_return: true), "if (!__pe.rb.truthy("

    # Globals don't exist in the browser (`"#$foo"`)
    interp = Prism.parse('"#{$foo}#$bar"').value.statements.body.first
    assert_raises(Lyn::CompileError) { tr.emit_expr(interp) }

    # emit_jsx_vnode with unknown node
    assert_equal "null", tr.emit_jsx_vnode(:unknown)

    # emit_permission_attr_js fallback (non-string, non-expr)
    bool_perm = Lyn::Compiler::JsxAst::AttrNode.new(name: "permission", kind: :bool, value: true, line: 1, col: 1)
    assert_equal '""', tr.send(:emit_permission_attr_js, bool_perm)

    # permissions_receiver? with ::Permissions and non-Lyn::Permissions
    cpath_root = Prism.parse("::Permissions.allowed?('a')").value.statements.body.first
    assert_includes tr.emit_expr(cpath_root), '__pe.rb.is_allowed("a")'
    cpath_other = Prism.parse("Other::Permissions.allowed?('a')").value.statements.body.first
    assert_raises(Lyn::CompileError) { tr.emit_expr(cpath_other) }
    cpath_nonperm = Prism.parse("Other::Foo.allowed?('a')").value.statements.body.first
    assert_raises(Lyn::CompileError) { tr.emit_expr(cpath_nonperm) }

    # emit_var_read unknown bare name & call_runners
    err = assert_raises(Lyn::CompileError) { tr.send(:emit_var_read, "mystery") }
    assert_includes err.message, "mystery isn't available in the browser"
    assert_includes tr.send(:emit_var_read, "go"), "s.__call(0"

    # LocalVariableWriteNode statement updating existing local with as_return
    tr2 = Lyn::Compiler::RbToJs.new(locals: { "a" => true })
    lw = Prism.parse("a = 9").value.statements.body.first
    assert_equal "return (a = 9);", tr2.emit_statement(lw, as_return: true)
    assert_equal "a = 9;", tr2.emit_statement(lw, as_return: false)

    # Multi-statement StatementsNode as expression
    stmts = Prism.parse("x = 1; x + 2").value.statements
    assert_includes tr2.emit_expr(stmts), "(() => {"
  end

  def test_jsx_parser_ruby_literals_fragments_comments_and_errors
    src = <<~'LYNR'
      def RichSyntax
        cmd = `echo ok`
        re = /hello\s+world/im
        s1 = :"sym one"
        s2 = :'sym two'
        iv = @inst
        cv = @@cls
        gv = $glob
        sq = 'it\'s escaped'
        dq = "quote \"here\" #{1 + 2}"
        nested_pct = %q(outer(inner)end)
        nested_arr = %w[a[b] c]
        pairs = [[1, 2]].map { |(a, b)| a + b }
        return (
          <>
            <!-- html comment ignored -->
            <div title="say \"hello\"">
              <span>{pairs.first}</span>
            </div>
          </>
        )
      end
    LYNR

    parsed = Lyn::Compiler::JsxParser.new(src, file: "rich.lynr").parse
    assert_includes parsed.ruby_source, "`echo ok`"
    assert_includes parsed.ruby_source, "/hello\\s+world/im"
    assert_includes parsed.ruby_source, ':"sym one"'
    assert_includes parsed.ruby_source, ":'sym two'"
    assert_includes parsed.ruby_source, "@inst"
    assert_includes parsed.ruby_source, "@@cls"
    assert_includes parsed.ruby_source, "$glob"
    assert_includes parsed.ruby_source, "%q(outer(inner)end)"
    assert_equal 1, parsed.nodes.length
    assert_instance_of Lyn::Compiler::JsxAst::FragmentNode, parsed.nodes.first

    # Error cases
    e1 = assert_raises(Lyn::CompileError) { Lyn::Compiler::JsxParser.new("def A\n  <div\nend").parse }
    assert_includes e1.message, "Expected '>' or '/>'"

    e2 = assert_raises(Lyn::CompileError) { Lyn::Compiler::JsxParser.new("def A\n  <div id=123 />\nend").parse }
    assert_includes e2.message, "expects a string or {expression}"

    e3 = assert_raises(Lyn::CompileError) { Lyn::Compiler::JsxParser.new("def A\n  <><span>hi</span></bad>\nend").parse }
    assert_includes e3.message, "Expected '</>'"

    e4 = assert_raises(Lyn::CompileError) { Lyn::Compiler::JsxParser.new("def A\n  <div><!-- nope</div>\nend").parse }
    assert_includes e4.message, "Unterminated HTML comment"

    e5 = assert_raises(Lyn::CompileError) { Lyn::Compiler::JsxParser.new("def A\n  <div><span>hi\nend").parse }
    assert_includes e5.message, "Unclosed JSX tag <span>"

    e6 = assert_raises(Lyn::CompileError) { Lyn::Compiler::JsxParser.new("def A\n  <>hi\nend").parse }
    assert_includes e6.message, "Unclosed JSX tag <>"
  end

  def test_analyzer_and_ruby_emitter_annotations_params_live_and_fragments
    src = <<~'LYNR'
      TOP_VALUE = 123

      route "/items", methods: ["GET", "POST"]
      def list_items(a, b = 1, *rest, key:, opt: 2, **kw)
        @server_only = true
        [a, b, rest, key, opt, kw, TOP_VALUE]
      end

      route "/weird", method: 123
      def weird_route
        "ok"
      end

      admin "OpsGroup", type: Lyn::Admin::LIST, order: 5.-@, group_order: 1.5.-@, description: nil,
            fields: { rate: 2.5, neg: -2.5, flag: nil }
      def ops_action
        []
      end

      def uses_ivar
        @server_only = true
      end

      def fetch_feed
        ["a", "b"]
      end

      def LiveAndFrag(*extras, cond: true, **opts)
        items = live(fetch_feed)
        raw_live = live("ch:raw", [1, 2])
        n = state(0)
        return if false
        cond ? (
          <>
            <p>{items.length}</p>
            <p>{raw_live.length}</p>
            <button onClick={-> { n += 1 }}>Go {n}</button>
          </>
        ) : (
          <span>Fallback</span>
        )
      end

      def FragEventsOnly
        return (
          <>
            <button onClick={-> { alert("hi") }}>Click</button>
          </>
        )
      end

      def EmptyReturn
        return
      end
    LYNR

    cf, mod = compile_and_eval(src, file: "ann_and_emit.lynr")
    assert_equal 123, mod.const_get(:TOP_VALUE)
    assert_includes cf.ruby_code, "LiveHub.track_channels"
    assert_includes cf.ruby_code, "RawHtml.join"
    assert_includes cf.ruby_code, "def self.list_items(a, b = 1, *rest, key:, opt: 2, **kw)"
    assert_includes cf.ruby_code, "def self.LiveAndFrag(*extras, cond: true, **opts)"
    assert_equal "", mod.EmptyReturn.to_s
    assert_valid_js(cf.js_code)

    # Verify analyzer metadata
    an = Lyn::Compiler::Analyzer.new(src, file: "ann_and_emit.lynr").analyze
    assert_includes an.top_level_code, "TOP_VALUE = 123"
    list_fn = an.functions.find { |f| f.name == "list_items" }
    assert_equal %w[GET POST], list_fn.route.methods
    refute list_fn.can_run_in_browser # uses @server_only
    weird_fn = an.functions.find { |f| f.name == "weird_route" }
    assert_equal ["GET"], weird_fn.route.methods
    ops_fn = an.functions.find { |f| f.name == "ops_action" }
    assert_equal "OpsGroup", ops_fn.admin.meta.group
    assert_equal(-5, ops_fn.admin.meta.order)

    frag_comp = an.components.find { |c| c.name == "FragEventsOnly" }
    assert frag_comp.is_interactive

    # Test RubyEmitter unknown JSX node fallback & fragment jsx_reactive_or_interactive?
    em = Lyn::Compiler::RubyEmitter.new(an, module_const: "Lyn::Compiled::M_Dummy")
    assert_equal "::Lyn::Runtime::RawHtml.new('')", em.send(:emit_jsx_ruby, :unknown_node, nil)
    counting = Lyn::Compiler::Analyzer.new("def Counting\n  n = state(0)\n  return <p>{n}</p>\nend").analyze.components.first
    em.instance_variable_set(:@flow, counting.flow)
    frag = Lyn::Compiler::JsxAst::FragmentNode.new(
      children: [Lyn::Compiler::JsxAst::ExprNode.new(code: "n + 1", line: 1, col: 1)],
      line: 1, col: 1
    )
    assert em.send(:jsx_reactive_or_interactive?, frag)
    # LocalVariableReadNode branch in expr_reactive? (e.g. `n = 1; n`)
    assert em.send(:expr_reactive?, "n = 1; n")
    bool_perm = Lyn::Compiler::JsxAst::AttrNode.new(name: "permission", kind: :bool, value: true, line: 1, col: 1)
    assert_equal '""', em.send(:permission_attr_ruby, bool_perm)

    # Error branches in Analyzer
    e_perm = assert_raises(Lyn::CompileError) do
      Lyn::Compiler::Analyzer.new("permission \"   \"\ndef Foo; <div/>; end", file: "bad_p.lynr").analyze
    end
    assert_includes e_perm.message, "permission() key cannot be empty"

    e_admin = assert_raises(Lyn::CompileError) do
      Lyn::Compiler::Analyzer.new("admin type: \"invalid_type\"\ndef act; end", file: "bad_a.lynr").analyze
    end
    assert_includes e_admin.message, "Invalid admin type"

    # Non-symbol/string key in keyword hash (via extract_keyword_literals)
    kw_res = an_inst = Lyn::Compiler::Analyzer.new("def A; <div/>; end", file: "k.lynr")
    kw_ast = Prism.parse("foo(1 => 2, a: 3)").value.statements.body.first.arguments.arguments
    extracted = an_inst.send(:extract_keyword_literals, kw_ast)
    assert_equal({ "a" => 3 }, extracted)
  end

  def test_source_map_reset_and_remap_rescue
    # Save existing maps so we don't disturb other tests
    saved_maps = Lyn::SourceMap.instance_variable_get(:@maps).dup
    saved_latest = Lyn::SourceMap.instance_variable_get(:@latest).dup
    begin
      Lyn::SourceMap.register("Lyn::Compiled::M_Tmp", "/tmp/a.lynr", [1, 2, 3])
      assert_equal 2, Lyn::SourceMap.source_line("/tmp/a.lynr", 2)
      Lyn::SourceMap.reset!
      assert_nil Lyn::SourceMap.source_line("/tmp/a.lynr", 2)
    ensure
      Lyn::SourceMap.instance_variable_set(:@maps, saved_maps)
      Lyn::SourceMap.instance_variable_set(:@latest, saved_latest)
    end

    # Error whose #backtrace raises StandardError -> remap! rescues and returns error
    bad_err = Object.new
    def bad_err.backtrace
      raise StandardError, "broken backtrace"
    end
    assert_same bad_err, Lyn::SourceMap.remap!(bad_err)
  end
end
