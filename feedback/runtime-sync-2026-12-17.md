# Lyn Rails: shared browser runtime synced from Lyn PHP (2026-12-17)

`runtime/blocks.js`, `call.js`, `components.js`, `hmr.js` and `lyn.js` are byte-for-byte copies of Lyn PHP's
`runtime/` at lynjsx/lyn-php 4979f4d (they were copies of a34d507; `call.js`, `components.js` and `hmr.js` are
unchanged since 4f53e64). `runtime/nav.js` and `runtime/rb.js` are Lyn Rails'
own and did not change. `runtime/dist` is rebuilt with `npm run build`.

Tests: `test/runtime_sync_test.rb` runs the pages Lyn Rails renders, with the rebuilt runtime, in node
(`test/js/doc_challenge.js`).

| What | Lyn Rails | Tests |
| --- | --- | --- |
| `call()` gives a failed response's data and the HTTP status | `error_data` (7th variable) and `code` (8th): `data, status, error, loading, run, progress, error_data, code = call(...)`. On the server they are `nil` and `0`. | `test_call_slots_compile_to_the_runtime_names`, `test_doc_waitlist_example_shows_each_fields_error_and_the_status`, `test_call_code_and_error_data_for_other_answers`, `test_call_error_data_from_a_server_function` |
| Hydration keeps the server's text for a number written another way | Ruby's `2.0` and `9007199254740993` stay as the server wrote them (the browser holds `2` and `9007199254740992`) until their value changes: in plain text bindings, list rows, and where the server wrote several values as one text node (`{n}{n}` is `00`, `{price}/{big}` keeps each piece). `lyn.keepServerText` stays off: number formatting is the only difference left between Ruby's text and the browser's (`rb.text` matches the rest), and the default already keeps it. Both cases are tested with it off and on. | `test_hydration_keeps_whole_floats_and_big_integers`, `test_hydration_of_values_written_as_one_text` |
| A focused row that moves keeps its focus and caret | Lists Lyn Rails compiles (`__pe.h` rows with `key`) | `test_focus_and_caret_stay_on_a_keyed_row_that_moves` |
| Islands fail on their own | Checked with what Lyn Rails compiles: a text or block that raises keeps what it showed, the island's other bindings and the other islands go on, also when an island raises while the page loads. (These tests pass with the old runtime too; they guard against a regression.) | `test_an_island_that_fails_to_update_leaves_its_other_bindings_and_islands_working`, `test_an_island_that_fails_to_hydrate_leaves_the_others_working` |

Docs: `docs/components.md` (the 8 `call()` variables, "Showing Each Field's Error", focus on keyed moves),
`docs/browser-stdlib.md` (numbers kept on load, errors nothing rescues), `docs/concepts.md` (hydration), `llms.txt`.

## Upgrade notes

- `call()` has two more variables: `error_data` (what a failed response said beyond its message: a `422`'s
  `{"errors" => {...}}`, for a URL as for a server function) and `code` (the HTTP status of the last response; `0`
  before the first answer, while loading and after a network error). Six variables still work as before.
- A whole float (`2.0`) or an integer beyond ±(2^53 − 1) no longer changes to the browser's way of writing it when
  the page loads or when the island updates for another reason; only a new value is written the browser's way.
- A focused input in a keyed row that moves keeps the focus and the caret.
- Errors nothing rescues are reported as `[Lyn] <Name> ... failed:` and as a `lyn:error` event; one island's error
  doesn't stop the others (now documented in `docs/browser-stdlib.md`).

## Shared runtime changes (done)

Both were found here and fixed in Lyn PHP 4979f4d, which this copy includes:

1. `blocks.js`: the server writes adjacent values of a block as one text node (`<p>{a}{b}</p>` is `<p>00</p>` for
   `a = b = 0`), but the browser has one text vnode per value. Hydration kept the whole server text for the first
   value and added the second: `{n}{n}` with `n = 0` showed `000`, and with `lyn.keepServerText` on
   `{price}/{big}` showed `2.0/9007199254740993/9007199254740992`. Runs of text are now matched as one server node
   and split per value.
2. `lyn.js`: a plain text binding compared the new text with the node's, so a kept `2.0` became `2` on the
   island's next update even when `price` didn't change. Text bindings now remember their last computed text.

`test_hydration_of_values_written_as_one_text` covers both (it fails with the 4f53e64 runtime).
