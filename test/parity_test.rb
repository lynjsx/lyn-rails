# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "json"
require "prism"
require_relative "../lib/lyn_ruby"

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
    # What Ruby refuses to add to or change is refused too, with the same class of error, and the value stays
    { code: 'a = [1, 2]; r = begin; a["x"] = 3; "set"; rescue TypeError; "type"; end; [r, a]' },
    { code: 'a = [1, 2]; r = begin; a[-3] = 3; "set"; rescue IndexError; "index"; end; a[-1] = 5; a[4] = 9; a[1.9] = 7; [r, a, a[-9], a[0.5], a[10]]' },
    { code: 'a = [1, 2]; [begin; a["0"]; rescue TypeError; "type"; end, begin; a[nil]; rescue TypeError; "type"; end]' },
    { code: 'h = { "a" => 1 }; r = begin; h << 3; "added"; rescue NoMethodError; "none"; end; [r, h]' },
    { code: 'n = nil; [begin; n << 3; rescue NoMethodError; "none"; end, begin; n["a"] = 3; rescue NoMethodError; "none"; end, begin; true << 3; rescue NoMethodError; "none"; end]' },
    { code: 's = +"a"; s << "b" << 99; r = begin; s << nil; "added"; rescue TypeError; "type"; end; r2 = begin; s << [1]; "added"; rescue TypeError; "type"; end; [s, r, r2, 3 << 2, 3 << -1]' },
    { code: 'h = { "s" => +"a", "l" => [1], "n" => nil }; r = (h["s"] << "b" << "c"); h["l"] << 2 << 3; e = begin; h["n"] << 1; rescue NoMethodError; "none"; end; [h, r, e]' },
    { code: '[begin; [1].merge({ "a" => 1 }); rescue NoMethodError; "none"; end, begin; { "a" => 1 }.merge([1]); rescue TypeError; "type"; end]' },
    { code: '[begin; { "a" => 1 }.concat([1]); rescue NoMethodError; "none"; end, begin; [1].concat(2); rescue TypeError; "type"; end, [1].concat([2]), (+"a").concat("b")]' },
    { code: 'r = begin; input["list"]["x"] = 1; "set"; rescue TypeError; "type"; end; [r, input]', input: { "list" => [1, 2] }, state: true },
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
    { code: 'a = [1, 2, 3]; a[-1] = 9; a' },
    # format rounds as Ruby does (DC-01): half-way cases round to even on the exact binary value
    { code: '[format("%.2f", 2.675), format("%.0f", 0.5), format("%.1f", 0.25), format("%.0f", 2.5), format("%.0f", 3.5), format("%.2f", -0.0), format("%.2f", 1.005)]' },
    { code: '[format("%.2f", 1234567.125), format("%.1f", -0.05), format("%.3f", 2.0005), format("%.2f", 0.125), format("%.2f", 0.375), format("%.0f", -0.5), format("%.1f", 0.95)]' },
    { code: '[format("%05.1f", -2.345), format("%+d", 5), format("% d", 5), format("%x", 255), format("%#o", 8), format("%-5s|", "ab"), format("%5.1s|", "xyz"), format("%08.3f", 3.14159)]' },
    { code: '[format("%e", 12345.678), format("%.2e", 0.000123456), format("%g", 0.0001234), format("%.3g", 1234567.0), format("%g", 100000.0), format("%g", 1e6), format("%G", 1e-10)]' },
    { code: '[format("%d", 3.99), format("%d", -3.99), format("%s and %p", "a", nil), format("%<a>s-%<b>05.1f", a: "x", b: 2.25), format("%{a}!", a: 1), format("%c%c", 65, "bc"), format("%b", 10), format("%%")]' },
    { code: '[format("%x", -255), format("%o", -8), format("%.10f", 0.1), format("%.15g", 0.1), format("%.17g", 0.1), format("%10.4f|", Math::PI)]' },
    { code: '[1.0 / 3, 2.0 / 3, 1e-5, 123456789.123, 1e15 + 0.5, -1.5e-7].map { |x| format("%.3f|%.6e|%g", x, x, x) }' },
    { code: '["%.2f" % 2.675, "%05d" % -42, "%-6.2f|" % 3.14159, "%s" % [[1, 2]]]' },
    { code: 'format("%d %d", 1)' },
    # each_with_index and with_index (DC-02): with a block it gives the receiver, without one the [x, i] pairs
    { code: 'r = ["a", "b", "c"]; [r.each_with_index.map { |x, i| "#{i}:#{x}" }, r.map.with_index { |x, i| "#{i}:#{x}" }, r.map.with_index(1) { |x, i| "#{i}.#{x}" }]' },
    { code: 'r = ["a", "b", "c"]; out = []; back = r.each_with_index { |x, i| out << "#{x}#{i}" }; [back, out]' },
    { code: 'r = ["a", "b", "c"]; [r.select.with_index { |x, i| i > 0 }, r.reject.with_index { |x, i| i == 1 }, r.each.with_index(1).map { |x, i| x * i }, r.each_with_index.to_a]' },
    { code: '{ "a" => 1, "b" => 2 }.each_with_index.map { |(k, v), i| "#{k}#{v}#{i}" }' },
    { code: '[[1, 2], [3, 4]].map { |a, b| a + b }' },
    { code: '[[1, 2], [3, 4]].map { |pair| pair.length }' },
    { code: '[[1, [2, 3]]].map { |a, (b, c)| a + b + c }' },
    { code: '{ "x" => 1, "y" => 2 }.map { |pair| pair.join("=") }' },
    # gsub and sub replacements (DC-03): \1, \0, \k<name>, a hash, a block
    { code: '["1234567.5".gsub(/(\d)(?=(\d{3})+\.)/, "\\\\1,"), "abc".gsub(/(\w)(\w)/, "\\\\2\\\\1"), " 42 ".gsub(/(\w)(\w)/, "\\\\2\\\\1")]' },
    { code: '["john smith".sub(/(?<first>\w+) (?<last>\w+)/, "\\\\k<last> \\\\k<first>"), "cat".sub(/a/, "\\\\0\\\\0"), "cat".gsub(/a/, "[\\\\&]"), "a-b".gsub("-", "\\\\\\\\"), "a.b.c".gsub(".", "-")]' },
    { code: '["hello".gsub(/l/) { |m| m.upcase }, "hello".gsub(/[el]/, "e" => 3, "l" => "L"), "a1b22".gsub(/\d+/) { |d| (d.to_i * 2).to_s }, "x".sub(/y/, "z"), "aaa".sub("a", "b")]' },
    { code: '["foo bar".gsub(/o/, "0"), "path/to/file".gsub("/", "::"), "AbC".gsub(/[A-Z]/) { |c| "_" + c.downcase }, "tab\there".gsub(/\s/, "_")]' },
    # next, break and loops (DC-04)
    { code: '[1, 2, 3, 4].map { |x| next nil if x.odd?; "<#{x}>" }.join' },
    { code: '[nil, 0, 1, 2, 3, 4].map { |i| next "skip" if i.nil? || i.odd?; i * 10 }' },
    { code: '[1, 2, 3, 4, 5].select { |x| next false if x == 3; x.odd? }' },
    { code: 't = 0; [1, 2, 3, 4, 5].each { |x| next if x == 2; break if x == 4; t += x }; t' },
    { code: 'i = 0; s = []; while i < 6; i += 1; next if i == 2; break if i == 5; s << i; end; s' },
    { code: 'n = 10; until n < 3; n -= 4; end; n' },
    { code: 'out = []; for x in [3, 4] do out << x * 2 end; [out, x]' },
    { code: 'out = []; 3.times { |i| out << i }; 1.upto(3) { |i| out << i * 10 }; 3.downto(2) { |i| out << -i }; out' },
    { code: 'h = { "a" => 1, "b" => 2 }; keys = []; h.each { |k, v| keys << "#{k}=#{v}" }; h.each_pair { |k, v| keys << k }; keys' },
    { code: 'i = 0; loop do i += 1; break if i > 3; end; i' },
    { code: 'x = 0; x += 1 while x < 5; y = 9; y -= 2 until y < 0; [x, y]' },
    { code: 'r = []; [1, 2, 3].each_with_index { |v, i| next if i == 1; r << v }; r' },
    # Multiple assignment, swaps and statement modifiers
    { code: 'a, b = 1, 2; a, b = b, a; [a, b]' },
    { code: 'x, *rest = [1, 2, 3]; first, second = "solo"; (p1, p2), c = [1, 2], 3; m, n = nil; [x, rest, first, second, p1, p2, c, m, n]' },
    { code: 'a = [1, 2, 3]; a[0], a[2] = a[2], a[0]; a' },
    { code: 'v = 5; label = if v > 3 then "big" else "small" end; other = case v when 1..3 then "low" when 4..6 then "mid" else "high" end; [label, other]' },
    { code: 'def_val = nil; r = (def_val || "fallback"); s = "x" unless r.empty?; [r, s]' },
    { code: 'kind = ->(v) { case v when Integer then "int" when Float then "float" when String, Symbol then "str" when Array then "list" when Hash then "hash" when nil then "nil" else "other" end }; [kind.(1), kind.(1.5), kind.("a"), kind.([1]), kind.({ "a" => 1 }), kind.(nil), kind.(true)]' },
    { code: 'case "hello" when /^h/ then 1 else 2 end' },
    # Rescue with several clauses, else and ensure
    { code: 'log = []; r = begin; raise ArgumentError, "bad"; rescue TypeError; "type"; rescue ArgumentError => e; "arg:" + e.message; ensure; log << "done"; end; [r, log]' },
    { code: 'r = begin; Integer("12x"); rescue ArgumentError; "not a number"; end; [r, Integer("42"), Integer(" 7 "), Float("1.5"), Integer("0x1A"), Integer("1_000")]' },
    { code: 'r = begin; raise "boom"; rescue => e; e.message; end; r2 = begin; 1; rescue; 2; else; 3; end; [r, r2]' },
    { code: 'x = (Integer("zz") rescue -1); x' },
    { code: 'begin; x = nil; x.zork; rescue NoMethodError; "no method"; end' },
    { code: 'begin; JSON.parse("{bad"); rescue JSON::ParserError; "bad json"; end' },
    # Locals named like the generated code's own names or JS reserved words
    { code: 's = 1; p = 2; e = 3; el = 4; new = 5; default = 6; this = 7; var = 8; [s, p, e, el, new, default, this, var].sum' },
    { code: '[1, 2].map { |s| s * 2 } + [3].map { |p| p + 1 } + [4].map { |function| function }' },
    # Numbers as Ruby writes them (DC-09)
    { code: '[1.5.to_s, 0.1 + 0.2, 1e-5.to_s, 1234567.891.to_s, 1234567890123456.7.to_s, 2.5e-5.to_s, -0.0.to_s, 1.0e-100.to_s, (10**20).to_s, (10**25).to_s, -1.5e-300.to_s]' },
    { code: '["1_000".to_i, " -12".to_i, "1e3".to_i, "0b101".to_i, "ff".to_i(16), "z".to_i(36), "1_000.5".to_f, "-.5".to_f, "+3".to_i]' },
    # (Ruby 3.4 reads "1." and "1.e3" with to_f as 1.0 and 1000.0; 3.3 stops at the dot. The browser reads them as 3.4 does)
    *(RUBY_VERSION >= "3.4" ? [{ code: '["1.e3".to_f, "1.".to_f, "2.e-1".to_f]' }] : []),
    { code: '[[0.1, 0.2, 0.3].sum, [0.1] * 10, ([0.1] * 10).sum, [1e100, 1.0, -1e100].sum, [3, 0.1].sum, [1, 2].sum(0.0)]' },
    { code: '[[1, 2, 3].inject(:+), [1, 2, 3].reduce(10) { |a, b| a + b }, [2, 3].inject(:*), ["a", "b"].inject(:+), [[1], [2]].sum([])]' },
    { code: '["#{1.5}", "#{0.1 + 0.2}", "#{1e-7}", "#{-2.5}", "#{12.0 / 5}", "#{[1, "a", nil, 2.5]}", "#{nil}|#{true}"]' },
    # Strings (DC-10): Ruby's whitespace, code points, sort order
    { code: '[" x ".strip, "\u0000x\u0000".strip, "\t x \n".strip, " x".lstrip, "x 　".rstrip, "a b".split, "a b\tc\n".split]' },
    { code: '["\u{1F600}ab".split(""), "héllo".split(""), "a,b".split(/,/), "a1b2c3".split(/\d/), "abc".split("", 2), "a b c".split(" ", -1)]' },
    { code: '[["b", "a", "é", "B", "\u{1F600}", "～"].sort, ["\u{1F600}", "～"].max, "\u{1F600}" < "～", ["ab", "a", "b"].sort, "abc" <=> "abd", [2, 1] <=> [2, 3]]' },
    { code: '["\u{1F600}abc"[0], "\u{1F600}abc"[1, 2], "\u{1F600}abc"[-1], "\u{1F600}abc"[1..], "\u{1F600}abc".slice(0, 2), "abc"[5], "\u{1F600}x".index("x"), "\u{1F600}".bytesize]' },
    { code: '["ab".ljust(5, "*"), "ab".rjust(5), "ab".center(7, "<>"), "\u{1F600}".ljust(3, "."), "x" * 3, [0] * 3, [1, 2] * ","]' },
    { code: '["a".inspect, "é\n\"\\\\".inspect, nil.inspect, [1, "a", nil].inspect, 1.5.inspect, "\e\u007f".inspect]' },
    # Interpolating arrays and hashes (DC-11)
    { code: '["#{[1, [2, nil]]}", "#{[]}", "#{["a"]}", "x#{[1.5]}y"]' },
    # (Ruby 3.4 writes a hash as {"a" => 1, b: 2}; 3.3 as {"a"=>1, :b=>2}, and the browser as 3.4 does)
    *(RUBY_VERSION >= "3.4" ? [{ code: '["#{{ "a" => 1, "b" => [nil, "x"] }}", { "k" => { "n" => 1.5 } }.inspect, "#{{}}"]' }] : []),
    # Lists
    { code: '[[1, 2, 1].uniq, [[1], [1], [2]].uniq, [1, 2, 3, 4].filter_map { |x| x * 2 if x.even? }, %w[a b a].tally, [3, 1, 2].find_index(1), [1, 2, 3, 1].take_while { |x| x < 3 }, [1, 2, 3, 1].drop_while { |x| x < 3 }]' },
    { code: '[[1, 2, 3, 4, 5].each_slice(2).to_a, [1, 2, 3].partition(&:odd?), [3, 1, 2].min_by { |x| -x }, [1, 2] <=> [1, 2], [[2, "b"], [1, "a"]].sort, [1, 2, 3].sum { |x| x / 2.0 }]' },
    { code: 'a = [1, 2]; b = a.dup; b << 3; h = { "k" => 1 }; g = h.dup; g["z"] = 2; [a, b, h, g]' },
    { code: 'list = []; list << 1 << 2; str = "a".dup; str << "b"; [list, str, list.is_a?(Array), str.is_a?(String), 1.is_a?(Integer), 1.5.is_a?(Integer), nil.is_a?(NilClass)]' },
    { code: 'x = nil; [x&.length, "ab"&.length, [1, 2].map(&:to_s), [["a", 2]].to_h, { "a" => 1 }.to_a, { "a" => 1 }.any? { |k, v| v > 0 }]' },
    { code: 'h = {}; h["a"] ||= []; h["a"] << 1; h["n"] = 0; h["n"] += 5; [h]' }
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
    { code: 'nil > 0', browser: false },
    # A whole-number Float reaches the browser as the same number as the Integer (JSON has one kind of number)
    { code: '[1e15.to_s, 100.0.to_s, "#{1e20}", 1e100.to_s]', browser: ["1000000000000000", "100", "100000000000000000000", "1" + "0" * 100] },
    { code: '[1, 1.0, 2].uniq', browser: [1, 2] },
    # A symbol is a string in the browser; the Ruby helpers treat nil as empty
    { code: '[:s].inspect', browser: '["s"]' },
    { code: 'nil.upcase', browser: "" }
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
      tr = Lyn::Compiler::RbToJs.new
      body = tr.emit_function_body(Prism.parse(c[:code]).value.statements.body, params: ["input"])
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
