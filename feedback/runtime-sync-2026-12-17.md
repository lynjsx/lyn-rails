# Lyn Rails: shared browser runtime synced from Lyn PHP (2026-12-17)

`runtime/blocks.js`, `call.js`, `components.js`, `hmr.js` and `lyn.js` are byte-for-byte copies of Lyn PHP's
`runtime/` at lynjsx/lyn-php 4f53e64 (they were copies of a34d507). `runtime/nav.js` and `runtime/rb.js` are Lyn Rails'
own and did not change. `runtime/dist` is rebuilt with `npm run build`.

Tests: `test/runtime_sync_test.rb` runs the pages Lyn Rails renders, with the rebuilt runtime, in node
(`test/js/doc_challenge.js`).

| What | Lyn Rails | Tests |
| --- | --- | --- |
| `call()` gives a failed response's data and the HTTP status | `error_data` (7th variable) and `code` (8th): `data, status, error, loading, run, progress, error_data, code = call(...)`. On the server they are `nil` and `0`. | `test_call_slots_compile_to_the_runtime_names`, `test_doc_waitlist_example_shows_each_fields_error_and_the_status`, `test_call_code_and_error_data_for_other_answers`, `test_call_error_data_from_a_server_function` |
| Hydration keeps the server's text for a number written another way | Ruby's `2.0` and `9007199254740993` stay as the server wrote them when the page loads (the browser holds `2` and `9007199254740992`). `lyn.keepServerText` stays off: Lyn Rails doesn't need it, and it would break text where the server wrote several values as one text (below). | `test_hydration_keeps_whole_floats_and_big_integers` |
| A focused row that moves keeps its focus and caret | Lists Lyn Rails compiles (`__pe.h` rows with `key`) | `test_focus_and_caret_stay_on_a_keyed_row_that_moves` |
| Islands fail on their own | Checked with what Lyn Rails compiles: a text or block that raises keeps what it showed, the island's other bindings and the other islands go on, also when an island raises while the page loads. (These tests pass with the old runtime too; they guard against a regression.) | `test_an_island_that_fails_to_update_leaves_its_other_bindings_and_islands_working`, `test_an_island_that_fails_to_hydrate_leaves_the_others_working` |

Docs: `docs/components.md` (the 8 `call()` variables, "Showing Each Field's Error", focus on keyed moves),
`docs/browser-stdlib.md` (numbers kept on load, errors nothing rescues), `docs/concepts.md` (hydration), `llms.txt`.

## Upgrade notes

- `call()` has two more variables: `error_data` (what a failed response said beyond its message: a `422`'s
  `{"errors" => {...}}`, for a URL as for a server function) and `code` (the HTTP status of the last response; `0`
  before the first answer, while loading and after a network error). Six variables still work as before.
- A whole float (`2.0`) or an integer beyond ±(2^53 − 1) that is all of a node's text no longer changes to the
  browser's way of writing it when the page loads; it does once that text is computed again.
- A focused input in a keyed row that moves keeps the focus and the caret.
- Errors nothing rescues are reported as `[Lyn] <Name> ... failed:` and as a `lyn:error` event; one island's error
  doesn't stop the others (now documented in `docs/browser-stdlib.md`).

## Needs a shared runtime change

1. `blocks.js` `adopt()` with `keepsServerText()` (and `keepText()`): the server writes adjacent values of a block as
   one text node (`<p>{a}{b}</p>` is `<p>00</p>` for `a = b = 0`), but the browser has one text vnode per value. Adopting
   the first vnode keeps the whole server text when it is "the same number" (`Number("00") === Number("0")`), then the
   second vnode is added: `{n >= 0 ? <p>{n}{n}</p> : nil}` with `n = 0` shows `000` after hydration (it showed `00`
   with the earlier blocks.js). With `lyn.keepServerText` on, `<p>{price}/{big}</p>` becomes
   `2.0/9007199254740993/9007199254740992`. The server text should be kept only when the text node holds that one
   value: when the next vnode isn't text, or by comparing the server text with the joined texts of the adjacent text
   vnodes. Reproduced in Lyn Rails only; likely the same in every port whose server writes adjacent values without a separator.
2. `lyn.js` `updateTexts()`: a plain text binding compares the new text with the node's, so a kept `2.0` turns into
   `2` on the island's next update even when `price` didn't change. Remembering the last computed text (and writing
   only when it changes) would keep the server's text until the value changes, as blocks do.
