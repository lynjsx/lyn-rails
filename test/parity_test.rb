# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "json"
require "prism"
require_relative "../lib/lyn_rails"

# Differential test: each case is Ruby that Lyn can run in the browser. Ruby runs it, and Node runs what Lyn compiles
# it to, with the runtime a page gets (runtime/dist/lyn.js and the minified rb helpers the case uses). The results
# must match. A hash's results list each key's type and place: JSON alone would hide both (1 and "1" are the same
# key there, and a JS object lists integer-like keys first).
#
# A case's `input` is a value the server has: Ruby gets it as is, the browser as a page does, through JSON
# (JSON.generate on the server, then the runtime's parser), and with `state: true` behind the reactive proxy that
# state is (so h["k"] = v and h.delete(k) go through its traps).
class ParityTest < Minitest::Test
  CASES = [
    # Key order: integer-like string keys among other keys, added after, deleted and added again
    { code: 'h = { "b" => 1 }; h["10"] = 2; h["2"] = 3; h["a"] = 4; h' },
    { code: '{ "b" => 1, "10" => 2, "2" => 3 }' },
    { code: '{ "3" => "c", "1" => "a", "2" => "b" }' },
    { code: '{ b: 1, "10" => 2, "2" => 3 }.keys' },
    { code: '{ "b" => 1, "10" => 2, "2" => 3 }.values' },
    { code: '{ "b" => 1, "10" => 2, "2" => 3 }.map { |k, v| "#{k}=#{v}" }.join(",")' },
    { code: '{ "b" => 1, "10" => 2, "2" => 3 }.select { |k, v| v > 1 }' },
    { code: '{ "b" => 1, "10" => 2, "2" => 3 }.reject { |k, v| v == 2 }' },
    { code: '{ "b" => 1, "10" => nil, "2" => 3, "1" => nil }.compact' },
    { code: '{ "b" => 1, "10" => 2 }.merge({ "2" => 3, "b" => 9 })' },
    { code: '{ "1" => "x" }.merge({ "z" => 1, "0" => "y" })' },
    { code: 'h = { "z" => 1, "7" => 0 }; { **h, "5" => 2, "1" => 3 }' },
    { code: 'h = { "9" => 0, "a" => 5 }; { "a" => 1, **h }' },
    { code: 'k = "9"; { "x" => 1, k => 2, "1" => 3 }' },
    { code: '{ "a" => 1, "a" => 2, "1" => 3 }' },
    { code: '[10, 2, 10, 3].group_by { |n| n.to_s }' },
    { code: '["b10", "a2", "c10"].group_by { |w| w.slice(1, 2) }.keys' },
    { code: 'h = { "b" => 1, "10" => 2, "2" => 3 }; h.delete("10"); h["10"] = 4; h' },
    { code: 'h = { "b" => 1, "10" => 2, "2" => 3 }; [h.delete("2"), h.delete("nope"), h]' },
    { code: 'h = { "b" => 1, "10" => 2 }; h["b"] = 5; h["10"] = 6; h' },
    { code: 'h = {}; (1..12).map { |i| h[(13 - i).to_s] = i }; [h.keys, h.values.first(3)]' },
    { code: 'h = {}; (1..12).map { |i| h[(13 - i).to_s] = i }; h.delete("5"); h["5"] = 0; h.keys' },
    { code: '{ "o" => { "3" => "c", "1" => "a" } }["o"].keys' },
    { code: '{ "o" => { "3" => "c", "1" => "a" } }.dig("o", "1")' },
    { code: 'h = { "10" => 1, "a" => 2 }; [h.length, h.size, h.empty?, h.include?("10"), h.fetch("a", 0), h.fetch("x", 7), h["10"], h["zz"]]' },
    { code: '{ "c" => 3, "1" => 1 }.map { |k, v| [k, v * 2] }' },
    { code: 'h = { "x" => [1] }; h["x"] = h["x"] + [2]; h' },
    # JSON in (state from the server) and out
    { code: "input", input: { "b" => 1, "10" => 2, "2" => 3 } },
    { code: "input.keys", input: { "b" => 1, "10" => 2, "2" => 3 } },
    { code: 'input["rows"].map { |r| r["by"].keys.join(",") }',
      input: { "rows" => [{ "id" => "7", "by" => { "30" => "x", "4" => "y" } }, { "id" => "8", "by" => {} }] } },
    { code: "input", input: { "z" => { "5" => [1, { "9" => true, "0" => false }], "a" => nil }, "\u0000x" => 1, "1" => "one" } },
    { code: 'input["list"]', input: { "list" => [{ "2" => "b", "1" => "a" }, [3, 4]] } },
    { code: "JSON.generate(input)", input: { "b" => 1, "10" => [2, { "4" => 0, "3" => 1 }], "2" => "x" } },
    { code: "JSON.generate(input)", input: { "q" => "a\"b\\\"c", "5" => "é" } },
    { code: 'JSON.parse("{\"b\":1,\"10\":2,\"2\":{\"9\":0,\"8\":1}}")' },
    { code: 'JSON.parse("{\"b\":1,\"10\":2}").keys' },
    { code: 'JSON.parse(JSON.generate({ "b" => 1, "3" => 2 }))' },
    { code: 'JSON.pretty_generate({ "b" => [1, 2], "1" => { "x" => nil } })' },
    # State: the reactive proxy keeps the order of what is added through it
    { code: 'input["10"] = 5; input["a"] = 1; input["2"] = 0; input', input: { "b" => 1 }, state: true },
    { code: 'input.delete("10"); input["10"] = 9; input', input: { "b" => 1, "10" => 2, "2" => 3 }, state: true },
    { code: 'input["m"]["2"] = "y"; input["m"]["1"] = "z"; input["m"].keys', input: { "m" => { "b" => "x" } }, state: true },
    { code: 'input.merge({ "1" => "x" }).keys', input: { "b" => 1, "10" => 2 }, state: true },
    { code: 'input.select { |k, v| v > 1 }', input: { "b" => 1, "10" => 2, "2" => 3 }, state: true },
    # Truthiness
    { code: '[0 ? "t" : "f", "" ? "t" : "f", nil ? "t" : "f", false ? "t" : "f", [] ? "t" : "f", {} ? "t" : "f"]' },
    { code: '[nil || "d", false || 0, 0 || 1, "" && "x", nil && 1, !0, !nil]' },
    { code: 'x = nil; x ||= 5; y = 0; y ||= 9; [x, y]' },
    { code: '[0.zero?, "".empty?, nil.nil?, [].empty?, {}.empty?, " ".empty?]' },
    # Equality and comparison
    { code: '[1 == 1.0, "1" == 1, nil == false, 0 == false, "a" == "a", 1 != "1", nil == nil]' },
    { code: '[[1, 2] == [1, 2], [1, 2] == [2, 1], [[1]] == [[1]], [1] == [1.0], [1] != [1]]' },
    { code: '[{ "a" => 1 } == { "a" => 1 }, { "a" => 1, "b" => 2 } == { "b" => 2, "a" => 1 }, { "a" => 1 } == { "a" => 2 }, { "a" => [1] } == { "a" => [1] }]' },
    { code: 'a = [1, 2]; b = [1, 2]; h = { "k" => a }; [a == b, h["k"] == b, h == { "k" => [1, 2] }]' },
    { code: '[[1, 2].include?(2.0), [[1]].include?([1]), [{ "a" => 1 }].include?({ "a" => 1 })]' },
    { code: '["10" < "9", "abc" < "abd", 2 < 10, 1.5 <= 1.5, "a" > "B", "Z" < "a"]' },
    { code: '[[3, 1, 2].sort, ["b", "B", "a"].sort, ["10", "9", "1"].sort, [10, 9, 1].sort, [2.5, 1, 2].max, ["2", "10"].max]' },
    # Numbers
    { code: '[7 + 3 * 2, 2 ** 10, 10 % 3, -7 % 3, 7 % -3, -7 % -3, 7.5 % 2, -7.5 % 2]' },
    { code: 'n = -7; n %= 3; n' },
    { code: '["%.1f" % 3.14159, "%s-%d" % ["a", 7], "%d%%" % 5]' },
    { code: '[10 / 4.0, 1.5 + 1, 0.1 + 0.2, 2.5 * 2, 2 ** -1.0, 10.0 / 4]' },
    { code: '["12abc".to_i, "abc".to_i, " 42".to_i, "-3.9".to_i, 3.99.to_i, -3.99.to_i, nil.to_i, "0x1A".to_i]' },
    { code: '["1.5abc".to_f, "abc".to_f, ".5".to_f, "1e3".to_f, "-0.25".to_f]' },
    { code: '[2.5.round, -2.5.round, 1.5.round, 0.5.round, -0.5.round, 3.14159.round(2), -1.25.round(1), 2.675.round(2), 1234.5678.round(-2)]' },
    { code: '[-7.abs, 3.7.floor, -3.2.ceil, 15.clamp(1, 10), 5.between?(1, 10), 4.even?, -3.odd?]' },
    # Strings
    { code: '["a,b,,c".split(","), "a,b,,".split(","), " a  b ".split, "a-b-c".split("-", 2), "".split(","), " a  b ".split(" "), "a,b,,".split(",", -1)]' },
    { code: '["héllo".length, "\u{1F600}".length, "\u{1F600}x".reverse, "\u{1F600}ab".chars, "abc".slice(1, 5)]' },
    { code: '["hello world".capitalize, "  x ".strip, "a\n".chomp, "Ruby".start_with?("Ru"), "x".gsub("x", "yy"), "#{nil}-#{true}-#{1.5}-#{7}"]' },
    # Lists
    { code: '[[3, 1, 2].sort_by { |x| -x }, [1, 2, 2, 3].uniq, [1, [2, [3]]].flatten, [1, nil, 2].compact, [1, 2] + [3]]' },
    { code: '[[1, 2, 3].sum, [1, 2, 3].sum { |x| x * 2 }, [4, 5].first, [4, 5].last(1), [1, 2, 3].take(2), [1, 2, 3].drop(1)]' },
    { code: '[[1, 2, 3].count(2), [1, 2, 3].count { |x| x > 1 }, [1, 2, 3][-1], [1, 2, 3].index(2), [].first, [].max, [1, 2].find { |x| x > 5 }]' },
    { code: '[(1..4).map { |i| i * i }, (1...4).map { |i| i }, [1, 2, 3].any? { |x| x > 2 }, [1, 2].all? { |x| x > 1 }, [nil, false].none?]' },
    { code: 'a = [1, 2, 1, 3]; r = a.delete(1); [r, a, a.delete(9)]' },
    { code: 'a = [[1], [2], [1]]; a.delete([1]); a' },
    { code: 'a = [1, 2, 3]; a[-1] = 9; a' }
  ].freeze

  # What JS can't tell apart: a key is a string in the browser (as JSON makes it), so a Ruby hash's integer, symbol
  # and string keys are all strings there; 1 and "1" (or :a and "a") are the same key. For these the browser keeps
  # the order and the values, and its keys are the Ruby keys as strings (`json_keys`), or the result is the one
  # given (`browser`). Each one is listed in docs/browser-stdlib.md ("Where the Browser Differs from Ruby").
  KNOWN = [
    { code: '{ 1 => "a", 2 => "b" }', json_keys: true },
    { code: '{ 10 => "a", 2 => "b", "x" => "c" }', json_keys: true },
    { code: 'h = { "b" => 1 }; h[10] = 2; h[2] = 3; h', json_keys: true },
    { code: '[3, 1, 2].group_by { |n| n.odd? }', json_keys: true },
    { code: "input", input: { 10 => "a", 2 => "b", c: "c" }, json_keys: true },
    { code: '{ 1 => "a", "1" => "b" }', browser: { "1" => "b" } },
    { code: '{ a: 1, "a" => 2 }', browser: { "a" => 2 } },
    { code: '{ 1 => "x" }.keys', browser: ["1"] },
    { code: '[{ "1" => "x" }[1], { a: 1 }["a"], { 1 => "x" }["1"]]', browser: ["x", 1, "x"] },
    { code: '7 / 2', browser: 3.5 },
    { code: '"#{2.0}"', browser: "2" },
    { code: '[3, "a"].sort', browser: [3, "a"] },
    { code: '"a" < 1', browser: false },
    { code: 'nil > 0', browser: false }
  ].freeze

  def setup
    skip "node not installed" unless system("node", "-v", out: File::NULL, err: File::NULL)
  end

  def test_ruby_and_the_browser_agree
    results = run_in_node(CASES)
    failures = []
    CASES.each_with_index do |c, i|
      ruby = run_in_ruby(c)
      js = results[i]
      failures << mismatch(c, ruby, js) unless same?(ruby, js)
    end
    assert failures.empty?, "#{failures.length} parity mismatch(es) between Ruby and the browser:\n  - #{failures.join("\n  - ")}"
  end

  def test_what_the_browser_cannot_tell_apart_is_as_documented
    results = run_in_node(KNOWN)
    failures = []
    KNOWN.each_with_index do |c, i|
      ruby = run_in_ruby(c)
      js = results[i]
      if c[:json_keys]
        refute same?(ruby, js), "Ruby and the browser agree on #{c[:code]}: move it to CASES"
        ruby = { ok: true, v: describe(ruby[:raw], json_keys: true) } if ruby[:ok]
        failures << mismatch(c, ruby, js) unless same?(ruby, js)
      else
        expected = { ok: true, v: describe(c[:browser]) }
        failures << mismatch(c, expected, js) unless same?(expected, js)
      end
    end
    assert failures.empty?, "#{failures.length} browser result(s) not as documented:\n  - #{failures.join("\n  - ")}"
  end

  # The browser's own objects (elements, events, dates) have no keys of their own. They are equal only when they are
  # the same one: `e.target == e.currentTarget` is how a click on a backdrop is told from one inside it.
  def test_browser_objects_are_equal_only_to_themselves
    script = <<~JS
      global.window = global;
      global.document = { readyState: "complete", querySelectorAll: () => [] };
      require(#{JSON.generate(File.join(Lyn::Runtime::BrowserRuntime::DIST_DIR, "lyn.js"))});
      #{Lyn::Runtime::BrowserRuntime.rb_bundle_for(%w[eq include index delete count])}
      const rb = __pe.rb;
      class El {}
      const a = new El(), b = new El();
      const set = new Set([1, 2]);
      console.log(JSON.stringify([
        rb.eq(a, b), rb.eq(a, a), rb.eq(new Date(0), new Date(5)), rb.eq({ el: a }, { el: b }), rb.eq({ el: a }, { el: a }),
        rb.include([a], b), rb.index([a, b], b), rb.count([a, b], b),
        rb.delete(set, 1), set.size, rb.delete(new URLSearchParams("q=1"), "q") === undefined,
      ]));
    JS
    out, err, status = Open3.capture3("node", stdin_data: script)
    assert status.success?, err
    assert_equal [false, true, false, false, true, false, 1, 1, true, 1, true], JSON.parse(out)
  end

  private

  def same?(ruby, js)
    ruby[:ok] == js[:ok] && (!ruby[:ok] || ruby[:v] == js[:v])
  end

  def mismatch(c, ruby, js)
    show = ->(r) { r[:ok] ? JSON.generate(r[:v]) : "raised #{r[:v]}" }
    "#{c[:code]}\n      Ruby: #{show.(ruby)}\n      JS:   #{show.(js)}"
  end

  # A value as the two sides can be compared: each hash as its [key, value] pairs in order, each key with its type
  # (str for strings and symbols, which are strings in the browser; int for integers). A whole-number float is an
  # integer: JSON gives the browser the same number for 2 and 2.0 (see docs/browser-stdlib.md).
  def describe(v, json_keys: false)
    case v
    when Hash then { "hash" => v.map { |k, x| [key_of(k, json_keys), describe(x, json_keys: json_keys)] } }
    when Array then v.map { |x| describe(x, json_keys: json_keys) }
    when Float then v.finite? && v == v.floor && v.abs < 1e15 ? v.to_i : v
    when Symbol then v.to_s
    else v
    end
  end

  def key_of(k, json_keys)
    type = case k
           when String, Symbol then "str"
           when Integer then "int"
           else k.class.name.downcase
           end
    "#{json_keys ? 'str' : type}:#{k}"
  end

  def run_in_ruby(c)
    verbose = $VERBOSE
    $VERBOSE = nil # a case may repeat a key on purpose
    fn = eval("->(input) { #{c[:code]} }", TOPLEVEL_BINDING) # rubocop:disable Security/Eval
    $VERBOSE = verbose
    input = c.key?(:input) ? Marshal.load(Marshal.dump(c[:input])) : nil
    value = fn.call(input)
    { ok: true, v: describe(value), raw: value }
  rescue StandardError => e
    { ok: false, v: e.class.name }
  end

  # Compiles every case as a browser function of `input` and runs them all in one Node process
  def run_in_node(cases)
    used = {}
    fns = cases.map do |c|
      tr = Lyn::Compiler::RbToJs.new(locals: { "input" => true })
      body = tr.emit_statements(Prism.parse(c[:code]).value.statements.body, return_last: true)
      tr.used_rb.each_key { |k| used[k] = true }
      "function (input) { #{body} }"
    end
    inputs = cases.map { |c| [c.key?(:input) ? JSON.generate(c[:input]) : nil, c[:state] ? true : false] }
    lyn_js = File.join(Lyn::Runtime::BrowserRuntime::DIST_DIR, "lyn.js")
    script = <<~JS
      global.window = global;
      global.document = { readyState: "complete", querySelectorAll: () => [] };
      require(#{JSON.generate(lyn_js)});
      let reactive = null;
      __lyn.extend("parity", (api) => { reactive = api.reactive; return {}; });
      #{Lyn::Runtime::BrowserRuntime.rb_bundle_for(used.keys)}
      const php = __pe.php;
      const toJson = php.json || JSON.stringify;
      const parse = php.parseJson || JSON.parse;
      const inputs = #{JSON.generate(inputs)};
      const fns = [#{fns.join(",\n")}];
      const out = fns.map((fn, i) => {
        try {
          let input = inputs[i][0] === null ? null : parse(inputs[i][0]);
          if (inputs[i][1]) input = reactive(input, () => {});
          const v = fn(input);
          return { ok: true, v: toJson(v === undefined ? null : v) };
        } catch (e) {
          return { ok: false, v: String(e && e.message) };
        }
      });
      console.log(JSON.stringify(out));
    JS
    out, err, status = Open3.capture3("node", stdin_data: script)
    assert status.success?, "Node failed running the parity script:\n#{err}\n#{out}"
    JSON.parse(out).map do |r|
      r["ok"] ? { ok: true, v: describe(JSON.parse(r["v"])) } : { ok: false, v: r["v"] }
    end
  end
end
