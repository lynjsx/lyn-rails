# Lyn Rails docs-only challenge: fixes (2026-12-17)

Fixes for the findings in [doc-challenge-2026-12-17.md](doc-challenge-2026-12-17.md). Each fix was reproduced first and
has a regression test that failed before it. Browser behaviour is tested by running the generated JavaScript in node
(`test/js/doc_challenge.js` for whole pages, `test/parity_test.rb` for helpers and expressions).

| Status | Count |
| --- | --- |
| Fixed | 15 |
| Doc fixed | 4 |
| Not a bug | 0 |
| Left open | 0 (two parts left open, see below) |

## Findings

| ID | Status | What changed | Files | Tests |
| --- | --- | --- | --- | --- |
| DC-01 | Fixed | `format` in the browser now emulates Ruby's `BSD__dtoa` rounding: `format("%.2f", 2.675)` is `2.68` and `format("%.0f", 0.5)` is `0` on both sides. Checked against Ruby on 80,000 values. | `runtime/rb.js` | `ParityTest` (format cases), `test_server_and_browser_render_the_same_text` |
| DC-02 | Fixed | `.each_with_index`/`.each` with markup in the block is a compile error (it renders nothing on the server); use `map`/`each_with_index.map`. `each_with_index.map`, `map.with_index(1)`, `each.with_index` and `with_index` on other methods work in the browser. Block arguments spread the way Ruby's do. | `rb_to_js.rb`, `rb.js`, `docs/browser-stdlib.md`, `docs/components.md` | `ParityTest` (with_index, block args), `test_untranslatable_ruby_is_a_compile_error_at_its_line` |
| DC-03 | Fixed | `gsub`/`sub` replacement strings translate `\\1`, `\\k<name>`, `\\0`, `\\&` and `\\\\`. | `runtime/rb.js` | `ParityTest` (gsub cases) |
| DC-04 | Fixed | `next`, `break` and `return` work in blocks and loops (`while`, `until`, `for`, `loop do`, `each`, `times`, `upto`...). Untranslatable Ruby is a compile error with file and line instead of silently wrong JavaScript. | `rb_to_js.rb`, `js_emitter.rb`, `ruby_emitter.rb` | `test_loops_typed_locals_multi_assign_and_rescue_compile_to_valid_javascript`, `test_doc_loop_example`, `ParityTest` |
| DC-05 | Fixed | Helpers are compiled for the browser whenever their body translates (JSON, Math, other helpers...). A helper that can't run there (server function, guard, database, untranslatable code) used by reactive markup is a compile error naming the helper, the reason and the line. | `analyzer.rb`, `js_emitter.rb`, `rb_to_js.rb` | `test_helpers_the_browser_cannot_run_are_compile_errors_with_file_and_line`, `HardeningRound2Test#test_h48...` |
| DC-06 | Fixed | `SystemStackError`, `NoMemoryError`, `ScriptError` and other non-`StandardError` exceptions in endpoints, server functions and pages answer 500 (one request fails, the server goes on); the dev server catches them too. | `lib/lyn/http/app.rb`, `lib/lyn/http/dev_server.rb` | `test_errors_that_are_not_standard_errors_answer_500` |
| DC-07 | Fixed | The dev server's 413 is the documented JSON `{"ok":false,"error":"Request body too large"}` and uses the app's limit. Docs now say 10 MiB for bodies and 1 MiB for JSON bodies (`max_body_bytes`, `max_json_bytes`). | `dev_server.rb`, `docs/auth-and-middleware.md`, `docs/uploads-and-storage.md`, `docs/endpoints.md` | `test_dev_server_limits_reason_phrases_and_expect_continue` |
| DC-08 | Fixed | Invalid, too-deep (over 64 levels), non-UTF-8 or out-of-range JSON bodies answer `400 {"ok":false,"error":"Invalid JSON body: ..."}` instead of `req.json` returning `nil`. Lone surrogate escapes become U+FFFD. Documented, with the response-depth limit. | `lib/lyn/http/request.rb`, `docs/endpoints.md` | `test_invalid_json_is_a_400_and_non_finite_numbers_are_null`, `CommonHardeningTest#test_h06...` |
| DC-09 | Fixed | `"1_000".to_i`, `1e16.to_s`, `1e20` (now `1.0e+20` everywhere), sums (Kahan-Babuska like Ruby), integers ≥ 1e21, `Integer()`/`Float()` match Ruby. What can't match (whole floats print like integers, integers beyond ±(2^53−1), `2**-1`, `[1, 1.0].uniq`) is in the "Where the Browser Differs" table. | `rb.js`, `docs/browser-stdlib.md` | `ParityTest` (numbers) |
| DC-10 | Fixed | `strip` removes what Ruby removes (NUL, not NBSP); `split("")`, `chars` and `reverse` keep emoji whole; `sort` compares code points; `split` with no argument / `" "` matches Ruby. | `rb.js` | `ParityTest` (strings) |
| DC-11 | Fixed | `"#{array}"` and `"#{hash}"` use Ruby's `inspect` (Ruby 3.4 hash style; Ruby 3.3 prints `{"a"=>1}`, documented). | `rb.js`, `rb_to_js.rb`, `docs/browser-stdlib.md` | `ParityTest` (interpolation) |
| DC-12 | Doc fixed | Text the browser computes now matches the server's (DC-01, 09, 10, 11 and every text binding goes through `rb.text`), so hydration no longer changes what the server rendered. `docs/concepts.md` says what hydration does (blocks are rendered again and replace the server's nodes when they differ). Not rewriting server text during hydration at all needs a shared runtime change (below). | `docs/concepts.md`, `rb_to_js.rb` | `test_server_and_browser_render_the_same_text` |
| DC-13 | Fixed | Documented: last value wins in `req.query`, brackets are not parsed. New `req.query_all` returns every value of each key. | `request.rb`, `docs/endpoints.md` | `test_query_all_has_every_value_of_a_key` |
| DC-14 | Doc fixed | The doc was wrong: `Lyn::Auth.current_user` works in pages and server functions. New "Keeping a visitor's data across pages" section with a tested wizard that keeps its data on the user's row through server functions. | `docs/auth-and-middleware.md` | `test_doc_wizard_example` |
| DC-15 | Doc fixed | Documented how to show each field's errors: call the server function from a handler and `rescue Lyn::ValidationError => err` (`err.data["errors"]`); rescue in browser code now compiles. `call()`'s `error` slot is documented as the message only. Reaching `data.errors` from a URL `call()` needs a shared runtime change (below). | `docs/components.md`, `docs/browser-stdlib.md`, `rb_to_js.rb` | `test_doc_rescue_example` |
| DC-16 | Fixed | A page that raises answers an HTML 500 page in production (`text/html`, `no-store`, no message or trace); development still shows the details. Documented in "When a Page Raises". | `app.rb`, `docs/pages.md` | `test_a_page_that_raises_answers_html` |
| DC-17 | Fixed | The dev server has the full reason-phrase table (`410 Gone`, `409 Conflict`...); an unknown code gets no phrase instead of `OK`. | `dev_server.rb` | `test_dev_server_limits_reason_phrases_and_expect_continue` |
| DC-18 | Doc fixed | Getting Started now says saved changes show up by themselves (HMR), and how to recover when one doesn't. | `docs/getting-started.md` | (doc only) |
| DC-19 | Fixed | The dev server answers `Expect: 100-continue` with `100 Continue` (and `417` for other expectations). | `dev_server.rb` | `test_dev_server_limits_reason_phrases_and_expect_continue` |

`llms.txt` says the same as the docs about browser compile errors, JSON bodies and DOM values.

## Upgrade notes

- **Browser code that used to compile to wrong JavaScript is now a compile error** with file and line: unsupported
  methods (`tr`, `squeeze`, `sample`, `send`, `strftime`...), unknown constants and names, `self`, globals, unmapped
  `?`/`!` methods, `.each` with markup in its block, regex features JavaScript lacks, and helpers that call the server
  or have a guard when reactive markup uses them. `lynr check` shows them.
- A server function called from markup that updates in the browser is a compile error (markup can't wait for it);
  call it from an event handler instead.
- `req.json` raises a 400 for an invalid, too-deep or out-of-range body instead of returning `nil`. An empty body is
  still `nil`.
- Non-finite floats (`NaN`, `Infinity`) in responses and page props become `null` instead of failing the request.
- Dev server error bodies (`400`, `413`, `503`...) are JSON `{"ok":false,"error":...}`.
- A page that raises answers HTML in production, not JSON.
- Ruby methods on DOM values (`e.target.value.to_i`, `.strip`, `.empty?`) are translated; JavaScript names
  (`length`, `slice`, `split`, `join`, `map`...) are still called as JavaScript.
- Generated JavaScript renames locals that clash with JavaScript or runtime names (`$e`, `$p`, `$class`).

## Needs a shared runtime change

1. `blocks.js` (adopting server nodes, around `if (node.nodeValue !== v.text) node.nodeValue = v.text;`): on the
   first render after hydration, keep the server's text and don't assign `nodeValue`; assign it only on later renders.
   Lyn Rails doesn't need this any more (its browser text matches the server's), but it would make "the HTML is reused"
   true for every port.
2. `call.js` (`unwrapResponse`): when the response is not OK, attach the parsed body to the thrown error
   (`err.status = res.status; err.data = body && body.data !== undefined ? body.data : (body && body.errors ? { errors: body.errors } : null)`),
   and expose it next to `error` in the `call()` result (for example a 4th slot, `error_data`), so a URL `call()`
   can show each field's `data.errors` from a 422.

(Island isolation, cross-port decision 5, needs no change: `lyn.js` already catches errors per text, attribute, block
and island.)

## Left open

- Anonymous visitors (no login) still have no per-visitor server state in pages and server functions; the documented
  way is an endpoint plus a signed cookie. Adding one is a feature, not a fix.
- Whole floats and integers beyond ±(2^53−1) can't be told apart from other numbers in JavaScript; documented rather
  than emulated.
