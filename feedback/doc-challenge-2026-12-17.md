# Lyn Rails docs-only challenge (2026-12-17)

Tester: a developer who has only the docs (`README.md`, `llms.txt`, `SECURITY.md`, `docs/**`). No framework source,
tests, examples or installed gem files were opened. The app is in
[`doc-challenge-2026-12-17/app/`](doc-challenge-2026-12-17/app/). The Chrome scripts that produced the browser output
are in `app/scripts/`.

## 1. Summary

**What I built.** I scaffolded the app with `lynr new` and ran it with the documented `server.rb` (session middleware,
`login_path`, hot reload on, port 9300; a second copy with hot reload off on 9301 for production behaviour). It has:

- components nested 10+ levels deep (with an island at the bottom);
- a recursive `TreeNode` rendering 1,961 nodes, 50 levels deep;
- an edge-value table (nil, booleans, `""`, `-0.0`, 2^53+1, 0.1+0.2, 1e20, NaN, Infinity);
- loops nested three deep with skip and early exit, and long `if/elsif`, `case` (ranges, regex) and ternary chains,
  compared between server and browser;
- a 10,000-row table: filter, sort and pagination in path parameters (SSR), in a server function (RPC), and in
  browser state (10k rows);
- RFC 4180 CSV, arithmetic-expression and Markdown-lite parsers behind endpoints and server functions, plus
  JSON-depth, unicode, big-number and query-string probes;
- a client page with nested state (projects, tasks, tags): add, remove, reorder, edit, validation and number
  formatting;
- a server-vs-browser parity harness (pure helpers and reactive lists evaluated over many edge inputs; SSR fetched
  with HTTP and compared with the DOM after a state change);
- a three-page wizard with server state (endpoints, a signed cookie and `call()`);
- a live board (`live()` + `live_notify`) tested from two Chrome instances at once;
- uploads with `call()` progress, an auth-protected page, a server function and an endpoint, redirects, 404 and
  error pages;
- hostile-input pages (injection in text, attributes, URLs and the title; control characters; 1 MB strings;
  very long URLs);
- timing of the 10k render, RPC bursts and big parses.

| Category | High | Medium | Low | Total |
| --- | --- | --- | --- | --- |
| Bug | 0 | 2 | 1 | 3 |
| Crash | 0 | 1 | 0 | 1 |
| Parity | 0 | 4 | 3 | 7 |
| Security | 0 | 0 | 0 | 0 |
| Perf | 0 | 0 | 1 | 1 |
| Doc gap | 0 | 1 | 3 | 4 |
| Doc wrong | 0 | 1 | 2 | 3 |
| **Total** | **0** | **9** | **10** | **19** |

**Top 5**

1. **DC-01**: `format("%.2f")`/`"%.0f"`/`"%.1f"` round differently in the browser (`2.675` gives `2.68` on the
   server and `2.67` in the browser; `0.5` gives `0` and `1`). The docs promise that `format` "prints money the same
   way on the server and in the browser".
2. **DC-02**: the documented `.each_with_index { |x, i| ... }` ("like `map`") renders the bare array on the server
   (`"ab"`) but mapped markup in the browser. The Ruby idioms `each_with_index.map` and `map.with_index` render on the
   server but throw `TypeError: r is not a function` in the browser.
3. **DC-06**: a `SystemStackError` (or any exception that is not a `StandardError`) in an endpoint or server function
   kills the request thread. The client gets no HTTP response at all, in development and in production. The browser
   says "Could not reach the server".
4. **DC-07**: the request body limit is 10 MiB, not the documented 16 MiB. Above it the 413 body is plain text, not
   the documented JSON. JSON bodies (endpoints and RPC) are capped at 1 MiB, which `docs/` never mentions.
5. **DC-05**: a lowercase helper that uses `JSON.generate`/`JSON.parse` is not compiled for the browser, although both
   are listed as supported. Reactive markup that calls it fails with `ReferenceError: helper is not defined` and the
   value freezes.

## 2. Findings

### DC-01: `format` rounding differs between server and browser (money formatting)

- **Category / severity:** Parity (also Doc wrong), Medium
- **Docs:** `docs/components.md:267-268`: "`format("%.2f", ...)` prints money the same way on the server and in the
  browser". `docs/browser-stdlib.md:57` lists `format(...)` with `%.2f`-style precision as supported.
- **Repro** (`app/ui/pages/repro.lynr`; the button does `n += 1; n -= 1` to make the browser recompute):

  ```ruby
  <li id="r_fmt">{format("%.2f", 2.675 + n)} {format("%.0f", 0.5 + n)} {format("%.1f", 0.25 + n)}</li>
  ```

- **Expected:** the same text on both sides.
- **Actual** (`node scripts/t_repro.mjs`; "server" is the HTML from `GET /repro`, "browser" is the DOM after the
  click):

  ```text
  r_fmt     server: "2.68 0 0.2"     browser: "2.67 1 0.3"   <-- DIFF
  ```

  The parity harness found the same for `format("%.0f", 2.5)`: server `"2"`, browser `"3"`. It also found that
  `format("%.2f", -0.0)` is `"-0.00"` on the server and `"0.00"` in the browser (`cout.c_f25`, `out.fmt2` for input
  `-0`).
- **Reproduced:** 2 times (parity harness, repro page).

### DC-02: `.each_with_index` renders differently on the server and in the browser; Ruby's indexed-map idioms break in the browser

- **Category / severity:** Parity, Medium
- **Docs:** `docs/browser-stdlib.md:50`: "`.each_with_index` (like `map` with the index as second block variable)".
- **Repro** (`app/ui/pages/ewi.lynr`):

  ```ruby
  rows = state(["a", "b", "c"])
  <ul id="documented">{rows.each_with_index { |row, idx| <li key={idx}>{idx}:{row}</li> }}</ul>
  <ul id="chained">{rows.each_with_index.map { |row, idx| <li key={idx}>{idx}:{row}</li> }}</ul>
  <ul id="mapwi">{rows.map.with_index { |row, idx| <li key={idx}>{idx}:{row}</li> }}</ul>
  <button id="add" onClick={-> { rows = rows + ["d"] }}>add</button>
  ```

- **Expected:** the documented form renders the same `<li>` list on the server and in the browser.
- **Actual, SSR** (`curl /ewi`): the documented form prints the array itself, because Ruby's `each_with_index`
  returns the receiver.

  ```html
  <ul id="documented"><!--pe:b:0-->abc<!--/pe:b:0--></ul>
  <ul id="chained"><!--pe:b:1--><li>0:a</li><li>1:b</li><li>2:c</li><!--/pe:b:1--></ul>
  ```

  **Actual, browser** (`scripts/t_ewi.mjs`, after clicking "add"):

  ```text
  documented after add: "0:a1:b2:c3:d"
  chained after add: "0:a1:b2:c"
  mapwi after add: "0:a1:b2:c"
  [Lyn] <Ewi> rendering block 1 failed: TypeError: r is not a function
  [Lyn] <Ewi> rendering block 2 failed: TypeError: r is not a function
  ```

  So no indexed iteration renders correctly in both places. The same `TypeError` broke the CSV result table in
  `parse.lynr` (`rows.each_with_index.map`), and in `client.lynr` the documented form left the task list empty in the
  SSR HTML.
- **Reproduced:** 3 times (ewi, parse and client pages).

### DC-03: `gsub` replacement back-references (`"\\1"`) are not translated in the browser

- **Category / severity:** Parity, Medium
- **Docs:** `docs/browser-stdlib.md:48` lists `.gsub` and `.sub` as supported, and `:135` says regexes "run as
  JavaScript regexes", naming only the `\A`/`\z` anchors as a difference. Replacement strings are not mentioned.
- **Repro:**

  ```ruby
  <li id="r_gsub">{"1234567.5".gsub(/(\d)(?=(\d{3})+\.)/, "\\1,") + n.to_s}</li>
  ```

- **Actual:**

  ```text
  r_gsub    server: "1,234,567.50"   browser: "\\1,23\\1,567.50"   <-- DIFF
  ```

  On the client page, thousands-separated totals turned into `Total: $\1,23\1,49\1,990.90` as soon as the user typed.
  The parity harness showed the same for `txt.gsub(/(\w)(\w)/, "\\2\\1")` on every input it changes (for `abc`: server
  `"bac"`, browser `"\2\1c"`; for `" 42 "`: `" 24 "` against `" \2\1 "`).
- **Reproduced:** 3 times.

### DC-04: `next` inside a `.map` block is ignored in the browser

- **Category / severity:** Parity, Medium
- **Docs:** not documented. `next` is in neither the supported list (`docs/browser-stdlib.md:56`, "Control flow") nor
  the "Not supported" table, and nothing warns about it.
- **Repro** (`app/ui/pages/cond.lynr`):

  ```ruby
  items = state([nil, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10])
  <ul id="next">{items.map { |item| next nil if item.nil? || item.odd?; <li key={item}>{item}</li> }}</ul>
  ```

- **Actual** (`scripts/t_cond.mjs`: SSR text against the DOM right after load):

  ```text
  next: server="0246810" browser="012345678910"
  ```

  In `repro.lynr`, `[1, 2, 3, 4].map { |x| next nil if x.odd?; "<#{x + n}>" }.join` gave server `"<2><4>"` and browser
  `"<1><2><3><4>"`. Skipped rows come back, with no console error.
- **Reproduced:** 2 times (11 inputs on `/cond/:n`, and the repro page).

### DC-05: a helper that uses `JSON.generate` / `JSON.parse` is not compiled to the browser

- **Category / severity:** Bug (behaviour contradicts the docs), Medium
- **Docs:** `docs/browser-stdlib.md:54` lists `JSON.generate(value)`, `JSON.pretty_generate`, `JSON.parse(text)` as
  supported. `:171-172`: a method is pure if "it only uses its arguments, the methods above, and other methods of the
  same file".
- **Repro** (`app/ui/pages/pure/p_json_gen.lynr`):

  ```ruby
  def helper_json_gen(x)
    JSON.generate([x])
  end

  def PJsonGen
    v = state("a")
    return <p onClick={-> { v = v + "b" }}>{helper_json_gen(v)}</p>
  end
  ```

- **Expected:** `helper_json_gen` is emitted as `__pe.fn.helper_json_gen`, and clicking shows `["ab"]`.
- **Actual:** `lynr compile` emits no `__pe.fn.helper_json_gen`; `helper_json_parse` behaves the same, while the same
  helper with `x.upcase` is emitted. In Chrome:

  ```text
  before click: ["a"]
  after click: ["a"]
  [Lyn] <PJsonGen> updating text binding 0 failed: ReferenceError: helper_json_gen is not defined
  ```

  In the big parity helper, one `JSON.parse` entry made the whole helper fail (`ReferenceError: probe is not defined`),
  so every reactive list that used it stopped updating. `JSON.generate` used directly in reactive markup works.
- **Reproduced:** 3 times (parity page, the minimal page, and a bisect with `lynr compile`).

### DC-06: a `SystemStackError` (non-`StandardError`) in an endpoint or server function drops the connection with no response

- **Category / severity:** Crash, Medium
- **Docs:** `docs/endpoints.md:477`: `500` when "Your code raised any other exception". Production shows
  `{"ok":false,"error":"Internal Server Error"}` (`:519-521`).
- **Repro** (`app/ui/api/crash.lynr`):

  ```ruby
  def recurse(n)
    recurse(n + 1) + 1
  end

  route "/api/stack", methods: ["GET"]
  def api_stack
    recurse(0)
  end
  ```

- **Actual:**

  ```text
  $ curl -s -i http://127.0.0.1:9300/api/stack -w "\n[http=%{http_code}]\n"
  [http=000]
  $ curl -s -i http://127.0.0.1:9301/api/stack -w "[http=%{http_code}]"      # hot reload off
  [http=000]
  ```

  Server stderr (this trace is from the RPC case below, where the recursion is in my own parser):

  ```text
  #<Thread:0x0000000125f90d28 .../lib/lyn/http/dev_server.rb:93 run> terminated with exception (report_on_exception is true):
  .../lib/parsers.rb:219:in 'Array#map': stack level too deep (SystemStackError)
  ```

  The same happens for `raise Interrupt` (`/api/nomem`, `http=000`). It also happens through RPC with user input:
  `rpc_json` given a 1,000-deep JSON string recursed in app code, and Chrome showed
  `0 Could not reach the server to call rpc_json()` and `net::ERR_EMPTY_RESPONSE`. The server process stayed up.
- **Reproduced:** 4 times (dev endpoint, prod endpoint, `Interrupt`, RPC from Chrome).

### DC-07: the body-size limits and the 413 body differ from the docs

- **Category / severity:** Doc wrong, Medium
- **Docs:**
  - `docs/endpoints.md:474`: 413 when "larger than `config.max_body_bytes` (16 MiB by default)", body
    `{"ok":false,"error":"Request body too large"}`.
  - `docs/auth-and-middleware.md:1154`: `max_body_bytes` 16 MiB.
  - `docs/uploads-and-storage.md:193`: "16 MB by default".
  - `docs/` never mentions a separate JSON limit. Only `llms.txt:71` says "`max_body_bytes` defaults to 10 MiB and
    `max_json_bytes` (RPC/JSON) to 1 MiB".
- **Repro / actual:**

  ```text
  POST /api/csv (text/csv) 10485760 bytes => [200 4.211886s]
  POST /api/csv (text/csv) 10485761 bytes => [413 0.004094s]   body "Payload Too Large", content-type: text/plain
  csv text/csv 12m => HTTP/1.1 413 Payload Too Large content-type: text/plain Payload Too Large [413 0.000409s]
  POST /api/json (application/json) 1048576 bytes => 200
  POST /api/json (application/json) 1048577 bytes => {"ok":false,"error":"Request body too large"} [413]
  POST /_lyn/rpc 1049037 bytes => {"ok":false,"error":"Request body too large"} [413]
  huge.txt 11534336 => error | ok: null | err: Payload Too Large | progress seen: 0,100,0,100,0,5   (call() in Chrome)
  ```

  So the real limits are 10 MiB for any body and 1 MiB for JSON bodies (endpoints and RPC). Above 10 MiB the answer
  is plain text, not JSON.
- **Reproduced:** 5+ times (curl at several sizes, and Chrome upload).

### DC-08: valid JSON nested about 65 levels or deeper is silently dropped; deep results give 500

- **Category / severity:** Bug, Medium
- **Docs:** `docs/endpoints.md:159`: "`req.json`: the parsed JSON body, or `nil` when the body is empty or not valid
  JSON". No nesting limit is documented anywhere.
- **Repro:** `route "/api/json"` returns `req.json`'s class and depth (`app/ui/api/parse.lynr`).

  ```text
  depth 50:  {"class":"Array","depth":50,...}
  65:{"class":"Array","depth":
  66:{"class":"NilClass","dept
  depth 1000: {"class":"NilClass","depth":0,...}
  {"b":1e400} => {"class":"NilClass","depth":0,...}      # valid JSON, whole body dropped
  ```

  RPC: arguments 64+ levels deep give `{"ok":false,"error":"Invalid JSON payload"} [400]` (the payload is valid
  JSON). A server function returning data 100 levels deep gives a 500:

  ```text
  {"ok":false,"error":"nesting of 100 is too deep. Did you try to serialize objects with circular references?","exception":"JSON::NestingError",...}
  ```

- **Expected:** valid JSON parses, or the limit is documented with a clear error. Today a deep body looks exactly
  like an empty one.
- **Reproduced:** 3 times (endpoint bisect, RPC arguments, RPC result).

### DC-09: numeric parity gaps that the docs don't mention

- **Category / severity:** Parity, Low
- **Docs:** `docs/browser-stdlib.md:43-44`: "The browser versions follow Ruby's behaviour". The table at `:131-142`
  lists only `7 / 2`, `2.0.to_s`, `%05d`, keys and mixed-type comparisons.
- **Actual** (`scripts/t_repro.mjs`, and the parity harness `scripts/t_parity.mjs`):

  ```text
  r_big     server: "9007199254740993"          browser: "9007199254740992"
  r_float   server: "1.0 1.0e+20 -0.0"          browser: "1 1.0E+20 -0"
  r_under   server: "1000"                      browser: "1"              # "1_000".to_i
  r_pow     server: "1/2"                       browser: "0.5"            # 2**-1
  out.mod3  input 9007199254740993: server "0" browser "2"; out.even server false, browser true
  out.sq    input 9007199254740993: server 81129638414606699710187514626049, browser 8.112963841460668e+31
  cout.c_uniq_1      [1, 1.0].uniq   server [1,1.0]  browser [1]
  cout.c_sum_floats  [0.1,0.2,0.3].sum  server 0.6  browser 0.6000000000000001   (in a block)
  cout.c_1e16        1e16.to_s  server "1.0e+16"  browser "10000000000000000"
  jout.j_parse       JSON.parse("[1.0, 9007199254740993, ...]")  server [1.0,9007199254740993,..] browser [1,9007199254740992,..]
  ```

  Note: `1e20` shows as `1.0E+20` (upper-case `E`) in a text binding and `100000000000000000000` in a block, so the
  browser is not even consistent with itself. In the repro page's text binding, `[0.1, 0.2, 0.3].sum + n` showed
  `0.6` on both sides, so I only saw the `sum` difference inside a block.
- **Reproduced:** 2 times (25-input harness, repro page).

### DC-10: string parity gaps (whitespace, astral characters, sort order)

- **Category / severity:** Parity, Low
- **Docs:** `docs/browser-stdlib.md:43-44` ("follow Ruby's behaviour"); `:64-65`: `.length`, `.slice` and `.index`
  "count characters (an emoji is one)".
- **Actual:**

  ```text
  r_strip   " x ".strip   server: "[ x ]0"   browser: "[x]0"        # Ruby keeps NBSP, browser strips it
  c_nul_strip "\u0000x\u0000".strip.length  server 1  browser 3            # Ruby strips NUL, browser doesn't
  r_split   "a👍b".split("").length  server: "3"  browser: "4"
  out.split_empty  "👨‍👩‍👧,é,𝒳,ｚ,z".split("")  browser: ["\ud83d","\udc68",...]   # lone surrogates
  r_sort    ["ｚ","𝒳"].sort  server: "ｚ,𝒳"  browser: "𝒳,ｚ"                    # code point vs UTF-16 order
  out.split_space / split_none on " padded ": server [" padded "] browser ["padded"]
  ```

  `.length`, `.chars.length`, `.reverse` and `.slice` matched for the same inputs. Only `split("")` and sorting
  break on astral characters.
- **Reproduced:** 2 times.

### DC-11: string interpolation of arrays and hashes differs

- **Category / severity:** Parity, Low
- **Docs:** `docs/browser-stdlib.md:48` lists `"#{interp}"` as supported.
- **Repro:** `<li id="r_interp">{"#{[1, nil, "x"]} #{{ "a" => n }}"}</li>`
- **Actual:**

  ```text
  r_interp  server: "[1, nil, \"x\"] {\"a\" => 0}"   browser: "1,,x [object Object]"
  ```

  The harness showed the same for `"#{array}"` on every input (`outs.split_comma`: server `["abc"]`, browser `abc`),
  and `"#{hash}"` gave `[object Object]`.
- **Reproduced:** 2 times.

### DC-12: hydration re-renders blocks; the server HTML is not simply reused

- **Category / severity:** Doc wrong, Low
- **Docs:** `docs/concepts.md:344-345`: Hydration "... attaches its event handlers and state. The HTML is not rebuilt;
  it is reused."
- **Actual:** on `/parity/616263`, the SSR HTML from `curl` has `<li data-k="c_div">3</li>`. Right after the page
  loads in Chrome, before any interaction, the DOM shows `c_div=3.5` (`scripts/t_par1.mjs`):

  ```text
  SSR: c_div=3.5 c_negmod=2 c_sum_floats=0.6000000000000001 c_2_53=9007199254740992 ... 0   (tick still 0)
  ```

  `/cond/:n` behaves the same: the list built with `next` (DC-04) changes on load. Plain text bindings are not
  re-rendered on load (`repro.lynr` only differed after a state change). So any parity difference inside a list or
  conditional shows up as a flash of changed content when the page loads.
- **Reproduced:** 2 times.

### DC-13: repeated query keys and `a[]` arrays are not documented (last value wins)

- **Category / severity:** Doc gap, Low
- **Docs:** `docs/endpoints.md:157` (`req.query` → `{"done" => "true"}`). Nothing about
  repeated keys or brackets.
- **Actual:**

  ```text
  ?a=1&a=2&a=3      => {"query":{"a":"3"},"params":{"a":"3"},"a":"3",...}
  ?tag[]=x&tag[]=y  => {"query":{"tag[]":"y"},...}
    ?a=1;a=2          => {"query":{"a":"1;a=2"}}
  ```

  There is no documented way to read all the values (`req.raw_body` works for forms; for GET you would have to parse
  `req.path`/env yourself).
- **Reproduced:** 1 time per variant (one run over several query strings).

### DC-14: no documented way to keep server session state for a multi-page flow

- **Category / severity:** Doc gap, Medium
- **Docs:** `docs/auth-and-middleware.md:623`: in "a page component or a server function" the user is "not
  available". `docs/pages.md:89`: pages can't read the query string. Sessions are stateless signed cookies
  . No page explains how a page or a server function reads a cookie or per-visitor server state.
- **What I had to build:** the wizard (`app/ui/api/wizard.lynr`, `ui/pages/wizard/step*.lynr`) needs a separate
  endpoint, its own `sign_token` cookie (`purpose: "wizard"`), an in-memory store, and `call("/api/wizard")` on every
  page. So the SSR HTML of step 2 and step 3 never contains the saved data: it appears after a client fetch. Server
  functions can't take part in the flow at all, because they don't see the cookie. It works (validation, ordering
  guards and Back all behaved), but only by leaving the RPC model that the rest of the docs recommend.
- **Reproduced:** 1 full flow in Chrome (`scripts/t_wizard.mjs`).

### DC-15: `call()` gives no way to show per-field validation errors

- **Category / severity:** Doc gap, Low
- **Docs:** `docs/components.md:842`: `error` slot "`nil` or error message string". Server functions expose
  `err.data["errors"]` (`:732`), but `call()` has no equivalent.
- **Actual:** posting invalid wizard data through `call("/api/wizard/1", method: "POST")` gave `post_err ==
  "Validation failed"`. The 422 body's `data.errors` (`{"email":["must be a valid email"]}`) can't be reached.
  Console: `[Lyn] <Step1> call() failed: Error: Validation failed`.
- **Reproduced:** 2 times (steps 1 and 2).

### DC-16: an exception while rendering a page answers JSON, not an HTML error page

- **Category / severity:** Doc gap, Low
- **Docs:** `docs/pages.md` covers 404 and `Page.status`, but not what a page that raises returns.
  `docs/endpoints.md:465-523` describes JSON errors for endpoints only.
- **Repro:** `def PageError; raise "page exploded: secret=xyz"; ...` (`app/ui/pages/page_error.lynr`).
- **Actual:**

  ```text
  HTTP/1.1 500 Internal Server Error
  content-type: application/json; charset=utf-8
  {"ok":false,"error":"page exploded: secret=xyz","exception":"RuntimeError","trace":["ui/pages/page_error.lynr:2:in ..."]}
  ```

  With hot reload off it is `{"ok":false,"error":"Internal Server Error"}`, still JSON. A visitor sees raw JSON, and no
  `Error` page or hook is documented. The same happens for `Page.redirect` to an external URL (500 JSON).
- **Reproduced:** 3 times (dev, prod, and `/go/abs`).

### DC-17: wrong HTTP reason phrase for some status codes

- **Category / severity:** Bug, Low
- **Docs:** not documented (HTTP semantics).
- **Actual:** `Page.status(410)` gives `HTTP/1.1 410 OK`. An endpoint raising `Lyn::RpcError.new(..., 409)` shows in
  Chrome as `the server responded with a status of 409 (OK)`. (401/403/404/413/422/429 have correct phrases.)
- **Reproduced:** 2 times.

### DC-18: Getting Started says pages do not reload by themselves; the CLI docs (and the app) say HMR updates them

- **Category / severity:** Doc wrong, Low
- **Docs:** `docs/getting-started.md:100-102` ("Save a file, refresh the browser") and `:473-474` ("Refresh the
  browser: the page does not reload by itself") against `docs/cli.md:96-97` ("no manual browser refresh needed").
- **Actual** (`scripts/t_hmr.mjs`, `server.rb` with hot reload): after editing `deep.lynr`, the page updated in place
  within 3 s, and island state and a `window` marker survived:

  ```text
  before:     bottom 8+1...
  after edit: bottom-edited 8+1... | marker: kept
  ```

- **Reproduced:** 1 time.

### DC-19: `Expect: 100-continue` is not answered, so clients stall for 1 s on large bodies

- **Category / severity:** Perf, Low
- **Docs:** not documented.
- **Actual:**

  ```text
  qs form 1000000: 200 0.005564s
  qs form 2000000: 200 1.017721s
  with Expect disabled 2MB: 200 0.007533s
  json 1048577 bytes (413) => [413 1.008436s]
  ```

  curl sends `Expect: 100-continue` above 1 MB and waits 1 s for an answer that never comes. Browsers don't send the
  header, so this affects API clients and scripts only.
- **Reproduced:** 3 times.

## 3. What held up

- **Escaping:** text, every attribute (`title`, `class`, `data-*`, `style`, `alt`, `value`), `<title>` (reactive
  `Page.title`), `Page.meta`, and the `data-pe-state` JSON (`</script>` becomes `</script>`). This held on
  the server and after browser updates, for `<img onerror>`, `"><svg onload>`, `</script><script>`, `<!--`,
  U+2028/2029 and C0 control characters. No `alert` fired in Chrome.
- **URL filtering** on SSR and in the browser: `javascript:` (including leading space, tab inside, upper case),
  `vbscript:` and `data:text/html` become `about:blank`. `data:image/...` is kept in `img src` and dropped from
  `<a href>`. `navigate("javascript:...")` is refused with a console error.
- **RPC hardening:**
  - Unknown functions, components (`Index`), SSR-only helpers (`build_tree`), private helpers, `system`/`send`/`eval`
    and `validate`/`live_notify` all give a 404 "Unknown server function".
  - Argument-count errors give a clear 400.
  - Malformed JSON, `[]`, `null` and an empty body give 400 "Invalid JSON payload".
  - `text/plain` gives 415, a missing header gives 403, and a cross-site or `null` `Origin` gives 403.
- **Auth:**
  - Pages redirect to `login_path` with `?next=`; admin-only pages give 403 to members.
  - An `auth` server function gives 401 without a session and 200 with one.
  - `rate_limit` gives a JSON 429 with `retry-after: 60`.
- **`Page.redirect`** refuses `https://`, `//`, `/\`, `/\t/` and `javascript:` targets, and strips CR/LF from
  `Location`. Static files refuse `../` and `%2e%2e`, and `.env` is not served. URLs over about 64 KB get 431.
- **Uploads:** magic-byte checks (`fake.png` gives 422 `content is not image/png`), extension and MIME lists, filenames reduced to their last
  segment (`../../etc/passwd.txt` becomes `passwd.txt`), and `call()` upload progress 0→100 in Chrome.
- **Rendering at scale:**
  - 10 nested component levels with a working island at the bottom (25 rapid clicks gave exactly 30).
  - The recursive tree (1,961 nodes, depth 50) renders in 11–15 ms.
  - The full 10k-row table (1 MB of HTML) renders in 0.16–0.19 s over 5 runs.
  - Paginated pages render in about 11 ms; `/table/-/bogus/sideways/99999` still answers 200 (9 ms). In the
    interactive table, an invalid sort column gives 422.
- **Client logic:**
  - Nested state: adding, removing, reordering (keyed), editing and toggling all stayed consistent, and duplicate
    validation works.
  - `case` with ranges and regex `when`, nested ternaries, `unless`, `&&`/`||` with `nil`, and three-deep loops with
    `select`/`reject`/`take` all matched the server on 11 inputs.
  - Filtering 10k rows in browser state re-renders in under 50 ms (1,250 matching rows in the DOM for "krak").
- **Live:** a second Chrome instance saw the first one's post after 260 ms. 40 concurrent votes from both gave
  exactly 40 on both and on the server. Form-2 `live_notify` payloads from an endpoint worked, and more than 64
  channels gives `{"ok":false,"error":"Too many channels (max 64)"}` (400).
- **Load:**
  - 200 sequential RPCs took 429 ms; 200 concurrent took 165 ms, all 200 returning distinct counter values.
  - 200 concurrent heavy RPCs (each filtering and sorting 10k rows) took 6,592 ms, all OK.
  - Parses: 0.9 MB CSV (20k rows, quoted newlines) in 0.29–0.42 s, a 96 KB expression in 0.45 s, 0.7 MB of Markdown
    in 0.27 s.
  - A 1 MB string (just under the JSON limit) went through an RPC echo from Chrome (3.1 s) and rendered (89 ms).
- **Production mode** (`HOT=0`): messages are masked, details go to stderr, and Studio and Admin answer 404.

## 4. Not tested

- Database/`Model`/`Migrator`, Cache/Redis, Queue/Schedule, Mail, S3/R2, Admin console, RBAC `Lyn::Permissions`,
  microservices `--split`, Rails integration, LSP, `AppTester`. These are out of the brief's scope, and time went to
  the required areas.
- `context()` and `ContextStore` policies; SSE `stream=1`; prefetch on hover; the HMR compile-error overlay (I saved a
  broken file but couldn't find the overlay text in `document.body.innerText`; it may be in a shadow root, so this is
  inconclusive, not a finding).
- Component tags inside reactive markup: documented as unsupported (`components.md:1254`), so I didn't test them.
- Multi-process deployments (live events across processes are documented as unsupported).
- Requests over about 1 MB of URL (my shell's argument limit stopped curl at 1.1 MB; 64 KB already gave 431).

## 5. Environment

- macOS 26.7.1 (arm64), Google Chrome 159.0.8154.60 (headless, driven over CDP from Node v24.11.0)
- Ruby 4.0.7 (2026-09-15 revision 229531a6cf) +PRISM [arm64-darwin25]
- `bundle exec lynr version`: `lyn-rails 0.4.1 (Ruby 4.0.7)`, used through a Gemfile `path:` pointing at the
  worktree
- Worktree commit `e9b4413bbe743d92fdc8cd939510dcfe6014def2` (branch `doc-challenge`)
- App: `ruby server.rb` (documented session setup) on 127.0.0.1:9300 (hot reload) and :9301 (`HOT=0`); Chrome
  debugging ports 9305–9307
- `lynr check`: `No problems in 37 files (43 components, 14 server functions, 18 endpoints).`

## 6. Reading log

In order:

1. `ls -a` of the worktree top level, `ls -R docs`, `git status` / `git log --oneline -3`, `wc -l` of the allowed
   docs
2. `README.md` (full), `llms.txt` (full), `SECURITY.md` (full)
3. `docs/getting-started.md` (full)
4. `docs/concepts.md` (full)
5. `docs/components.md` (full)
6. `docs/browser-stdlib.md` (full)
7. `docs/pages.md` (full)
8. `docs/endpoints.md` (full)
9. `grep '^#'` headings of `docs/auth-and-middleware.md`, `docs/snippets.md`, `docs/context.md`, `docs/live.md`,
   `docs/uploads-and-storage.md`, `docs/cli.md`, `docs/cli-lsp-testing.md`, `docs/studio-lsp-testing.md`
10. `docs/auth-and-middleware.md` lines 1–920 and 1110–1219
11. `docs/live.md` lines 1–300 and 380–572
12. `docs/context.md` lines 1–260
13. `docs/uploads-and-storage.md` lines 86–200; `docs/cli.md` lines 1–145
14. `docs/cli.md` lines 144–300 and 430–500; `docs/snippets.md` lines 1–35 and 885–935
15. `grep` for body-size wording in `docs/`, `README.md`, `llms.txt`
16. `grep` of `docs/*.md` for the line references in this report. This printed single matching lines, including
    `docs/queue-and-schedule.md:258` and `docs/uploads-and-storage.md:675`.

I also looked at what a user is allowed to see:

- output of `lynr new/check/list/compile/version` (the documented `lynr compile` output of my own files);
- HTTP responses and the HTML/JS my app returned;
- Chrome console output;
- server stderr, whose stack traces print framework file paths and line numbers (I didn't open those files).

**Rule slip (listing only):** when I copied the app I ran `ls lyn-rails-wt/feedback/` to check the target folder.
That listed four existing file names (`feedback1.md`, `feedback2.md`, `hardening-baseline.md`,
`hardening-round2.md`). I never opened, read or searched them.
