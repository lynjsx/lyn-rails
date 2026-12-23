# Hot Module Replacement (HMR), Lyn Studio, LSP 3.17 & `AppTester`

Four built-in tools help you while you build a Lyn app:

- **Hot Module Replacement (HMR)**, which updates open browser tabs automatically whenever you save a `.lynr` or
  `.css` file — preserving island `state()`, `context()`, and scroll position, and showing a live error overlay on
  compile errors.
- **Lyn Studio**, a web page inside your running app that shows its routes, server functions, live events, jobs,
  requests and compile errors, and lets you try them.
- **The language server (`lynr lsp`)**, which gives your editor error underlines, an outline and hover help for
  `.lynr` files.
- **`AppTester`**, which lets you write automated tests for pages, server functions and endpoints without
  starting a server or a browser.

The command reference and how errors and backtraces work are in [CLI, LSP and testing](cli-lsp-testing.md).

## Words used in this guide

- **LSP (Language Server Protocol)**: a standard way for an editor to ask a separate program about the code being
  edited ("what's wrong in this file?", "what is this word?"). One server works in many editors.
- **Diagnostic**: an error or warning the editor shows under your code.
- **Test assertion**: a line in a test that checks something and fails the test if it's not true, such as
  "the response status is 200".
- **Loopback**: the network address of the machine itself (`127.0.0.1`, `::1`, `localhost`). A request from
  loopback comes from a program on the same computer.

## Hot Module Replacement (HMR)

`lynr serve` (and Rails in development mode when `config.hot_reload = true`) enables **automatic, state-preserving
HMR** matching the shared Lyn `hmr.js` protocol across Lyn PHP, Lyn Go, and Lyn Ruby.

### How it works

1. **Page markers (dev only)**: every full page includes `<meta name="lyn-hmr" content="/_lyn/hmr">` in `<head>`,
   loads `lyn.js`, `nav.js`, and `hmr.js` (each tagged `data-lyn-runtime`), and tags the inline component bundle
   with `data-lyn-components`.
2. **SSE push first, poll fallback**:
   - On `lynr serve`, `DevServer` handles `GET /_lyn/hmr` with `Accept: text/event-stream` as a native Server-Sent
     Events stream, pushing `data: {"code":"...","css":"...","version":"..."}\n\n` immediately on connect and
     within ~150 ms of any file change.
   - Under Rack, Puma, or Rails (`Lyn::Rails::Middleware`), `GET /_lyn/hmr` returns JSON
     `{"code":"...","css":"...","version":"..."}` with `cache-control: no-store`, and `hmr.js` automatically falls
     back to polling twice a second.
3. **Stat-only fingerprints (`Project#hmr_fingerprint`)**:
   - `code` hashes `(relpath, mtime, size)` for all `.lynr` files in `sources`, `lyn.json`, `bootstrap.rb`, and
     `.rb` files under `ui/`, `app/`, and `lib/` — without compiling anything.
   - `css` hashes `(relpath, mtime, size)` for all `.css` files under `public/`.
4. **State-preserving live updates**:
   - **`.lynr` change** (`code` hash changes): `hmr.js` fetches the current URL, recompiles only changed `.lynr`
     files on the server, swaps the body in place, executes the new `script[data-lyn-components]` bundle, and
     re-hydrates every island while restoring its current `state()`, `context()`, and scroll position (matched by
     component name and position on the page).
   - **`.css` change** (only `css` hash changes): `hmr.js` cache-busts same-origin `<link rel="stylesheet">` tags
     with `?lyn-hmr=<timestamp>` without touching the DOM or resetting state.
   - **Live compile error overlay**: because `/_lyn/hmr` is stat-only and runs before recompilation, introducing a
     syntax or JSX error still pushes a new `code` hash. Fetching the page returns HTTP `500` with `<title>Lyn error</title>`
     and a `<pre>` block containing the compile error, which `hmr.js` displays in a dismiss-on-save red overlay.
     Failed compiles never poison file timestamps, so saving the fix recovers immediately on the next swap.

### Disabled in `--no-hot` and production

HMR is strictly a local development feature:

- Passing `--no-hot` to `lynr serve` or running with `LYN_ENV` / `RAILS_ENV` / `RACK_ENV` / `APP_ENV=production`
  omits `<meta name="lyn-hmr">` and `hmr.js`, keeps static pages at **0 bytes of JS**, and returns `404` for
  `/_lyn/hmr`.
- Even in development, `/_lyn/hmr` enforces the exact same loopback peer and `Host` checks as Lyn Studio (`403`
  from remote machines or unrecognized `Host` headers).

## Unified Lyn Studio (`/_lyn/studio`)

Auto-enabled during development, **Lyn Studio** uses the exact same dark/light Developer Management UI across Lyn
PHP, Lyn Ruby, Lyn Go, and Lyn Perl. Open it at `http://127.0.0.1:8080/_lyn/studio` while `lynr serve` runs.

It is on whenever hot reload is on: in `lynr serve` (unless you pass `--no-hot`) and in a Rails app in
development. In Rails you can force it with `Lyn.config.studio = true` or `false`. `lynr serve` prints its address
when it starts:

```text
[lyn-ruby] Listening on http://127.0.0.1:8080 (hot reload: on)
[lyn-ruby] Lyn Studio UI: http://127.0.0.1:8080/_lyn/studio
[lyn-ruby] Lyn Admin UI:  http://127.0.0.1:8080/_lyn/admin
```

### What each tab shows

- **Overview**: Ruby and `lyn-ruby` versions, file, component (static vs interactive), page, endpoint, server
  function and live channel counts, and an **Environment** list. The list shows the values loaded from `.env` files
  with `Lyn::Env.load`, and the variables starting with `LYN_`, `RAILS_`, `RACK_`, `RUBY`, `PORT`, `HOST` and
  `APP_ENV`. Any whose name contains `SECRET`, `TOKEN`, `PASSWORD`, `PASSWD`, `KEY`, `CREDENTIAL`, `AUTH`,
  `PRIVATE`, `DSN` or `DATABASE_URL` arrives with its middle hidden (`sk_l••••••••3f9a`; values under 8 characters
  are hidden whole), and the password in a URL (`redis://••••@host`) is hidden too. For a value from a `.env` file,
  **Unmask** shows the full value and **Copy** copies it; both fetch it then from `POST /_lyn/studio/api/env/reveal`,
  which only Studio's own page can call (`POST`, `X-Lyn-Studio: 1`, same-origin) and which only gives values loaded
  from `.env` files, never the process environment. A masked value set only in the process environment stays masked.
- **Routes & RPC**: every page and endpoint with its file and line, and the **RPC Playground**: pick a server
  function, type its arguments as a JSON array (`["Ada", "Hello"]`), press run, and see the HTTP status, the time
  in ms and the pretty-printed JSON answer. The playground goes through the real `POST /_lyn/rpc`, so `auth`
  guards and validation apply as they would for a visitor.
- **Components**: the component graph. Every component of the project is a box: pages (with their route), layouts
  and components, in columns from the pages to what they render.
  - **Renders**: an arrow from a component to each component it uses, labelled with the props it passes
    (`title, count, children`); tags inside `{...}` (a `.map { }` block, a condition) and attribute values count
    too. A layout's dashed arrow points to the pages it wraps.
  - **Contexts**: shared browser state (`cart = context("cart", [])`) and the request's values on the server
    (`Lyn::Runtime::ContextStore.read(:locale)`) are round boxes. An orange arrow goes from each component that
    writes a context (a handler assigns to its variable, `cart = cart + [sku]`, or the server calls
    `ContextStore.set` / `define`, in `bootstrap.rb` too), a dotted one to each component that only reads it. The
    server value of a key (`ContextStore.set("cart", ...)`, the starting value the islands get) is its own box,
    `server:cart`, next to the browser's `client:cart`.
  - Click a box for its details: the props with their defaults (a page's `id: Integer` shows `Integer` as its type),
    what it renders and with which props, who renders it (and a required prop they leave out), the layouts around
    it, and its contexts. Clicking a context lists who writes and who reads it.
  - The list on the left filters by name, route or file; scroll to zoom and drag to move. Components that nothing
    renders, and files that couldn't be read (with the compile error), are listed when nothing is selected.
  - The graph is read from the compiler's own analysis of every `.lynr` file (Prism and the JSX parser), so a file
    with an error is listed and the rest is still drawn. Pages and layouts are found the way the router finds them:
    `route "..."` above a def, or a file under `pages/`, with the `Layout` of its folder and the folders above it.
  - A component's `id` is its name, as tags find components by name. A name declared in more than one file (the
    `Layout` of each folder of `pages/`) gets its file in front: `ui/pages/admin/layout.lynr:Layout`.
- **Live Hub**: the opened channels and patterns, the current cursor, the 50 most recent events, and a form to
  **broadcast a test event** to any channel. Try it with the `Ticker` component from the
  [live() guide](live.md#the-three-ways-to-call-live): send payload `64000` on channel `ticker`, and every open
  page showing the ticker changes to 64000.
- **Jobs & Queue**: queued, running, completed and failed job counts, the recent jobs with status and percent, and
  the failed ones (dead letters) with their errors. See [queue and schedule](queue-and-schedule.md).
- **Database**: the tables of every connection, their rows (50 a page; passwords, tokens and secrets masked), and the
  migrations, with a button that runs the pending ones.
- **Profiler**: the latest HTTP and RPC requests with method, path, status and duration in ms, with a filter for
  errors (4xx/5xx). Studio's own requests and hot-reload polls are left out.
- **Diagnostics**: the result of `lynr check` (with file, line and column) and, per `.lynr` file, the bytes of
  JavaScript it sends to the browser, the runtime modules it uses (`live`, `server`, `blocks`...), the Ruby
  helpers compiled for the browser, and each component's state and live variables.

Each tab reads a JSON API you can also call from a terminal (on the same machine). Real answers from the chat
example in [live.md](live.md):

```bash
curl -s http://127.0.0.1:8080/_lyn/studio/api/routes      # pages, endpoints, rpcs
# ..."rpcs":[{"name":"send_message","file":"ui/pages/chat.lynr","line":6,
#   "params":[{"name":"author","kind":"req","default":null},{"name":"text","kind":"req","default":null}],
#   "auth":null,"rateLimit":null}, ...]

curl -s http://127.0.0.1:8080/_lyn/studio/api/live        # cursor, channels, recent events
# {"cursor":1,"channels":["chat","orders","project:*",...],"events":[{"id":1,"channel":"ticker","payload":64000,"ts":1797396264}]}

curl -s http://127.0.0.1:8080/_lyn/studio/api/diagnostics # check results and per-file JS size
# {"ok":true,"errors":[],"files":[{"file":"ui/pages/chat.lynr","jsBytes":855,"modules":["live","server","blocks"],
#   "rbHelpers":["map","at","truthy"],"components":[{"name":"Chat","interactive":true,
#   "stateVars":["author","draft","error"],"liveVars":["messages"],"callCount":0,"line":13}]}, ...]}

curl -s http://127.0.0.1:8080/_lyn/studio/api/graph       # the component graph (here: examples/coop)
# {"components":[{"id":"Layout","name":"Layout","file":"ui/pages/layout.lynr","line":22,"kind":"layout","route":null,
#   "layouts":[],"props":[{"name":"children","type":"","required":true,"default":null}],"renders":[],
#   "contexts":[{"id":"client:coop_theme","key":"coop_theme","kind":"client","access":"write","variable":"theme"}, ...]},
#   ...],
#  "contexts":[{"id":"client:coop_theme","key":"coop_theme","kind":"client","default":"CoopStore.theme",
#   "readers":["Layout"],"writers":["Layout"]}, ...],
#  "problems":[]}
```

The graph's shape is the same in every Lyn port, which all draw it with the same view: `{components: [{id, name,
file, line, kind, route, layouts, props: [{name, type, required, default}], renders: [{component, tag, props, line}],
contexts: [{id, key, kind, access, variable?}]}], contexts: [{id, key, kind, default, readers, writers}], problems:
[{file, line, message}]}`. `kind` is `page`, `layout` or `component`; a context's `kind` is `client` (`context()`)
or `server` (`ContextStore`), and its `default` the code written as the default, or null.

The other endpoints are `GET /api/overview`, `GET /api/queue`, `GET /api/profiler`, `POST /api/profiler/clear`
and `POST /api/live/notify` (body `{"channel": "...", "payload": ...}`), all under `/_lyn/studio`.

### Jumping to Lyn Admin (`/_lyn/admin`)

Studio's topbar includes an `Admin ↗` button that jumps straight to your application's built-in **Lyn Admin Console**
(`config.admin_path`, defaulting to `/_lyn/admin`), which is auto-enabled alongside Studio during `lynr serve`.

- **Lyn Studio (`/_lyn/studio`)** is strictly development-only (loopback diagnostics, RPC playground, Live Hub,
  queue stats, profiler, and compiler diagnostics).
- **Lyn Admin (`/_lyn/admin`)** is your application's own admin console — featuring 9 typed renderers (`stats`,
  `table`, `chart`, `log`, `detail`, `form`, `import`, `action`, `custom`), CSV import/export, built-in login +
  localhost dev quick admin picker, SVG-only icons, a fixed 9-guide Docs dock, and a Granular RBAC **Access Control**
  tab — and runs in **both development and production** (fail-closed in production via `app.admin(...)`).

See [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md) for setup, `admin(...)` annotations, and production
security configuration.

### Why Studio only answers this machine

Studio shows your routes, file paths and environment, and it can publish live events. That must never be open to
the internet or to other websites, so Studio answers only when all of these are true:

1. **The request comes from loopback**, and no header says that a tunnel or proxy on this machine passed it on for
   someone elsewhere ([more below](#tunnels-and-proxies)).
2. **The `Host` header is a loopback name** (`localhost`, `127.0.0.1`, `::1`) or one you listed in
   `config.studio_hosts`. This stops "DNS rebinding", where a malicious website gets its own domain name to point
   at `127.0.0.1` and then reads Studio through it.
3. **Anything but GET carries `X-Lyn-Studio: 1`** and is not cross-site. Studio's own UI sends this header; a form
   or a script on another website cannot.

Real answers from a server started with `lynr serve . --host 0.0.0.0`:

```bash
# From another computer on the network (the app itself still answers: /chat gives 200)
curl -s http://192.168.1.20:8742/_lyn/studio/api/overview
# {"ok":false,"error":"Lyn Studio is only available from this machine"}

# From this machine, but with a foreign Host name
curl -s http://127.0.0.1:8742/_lyn/studio/api/overview -H 'Host: myapp.test:8742'
# {"ok":false,"error":"Lyn Studio does not answer to Host myapp.test"}

# A POST without the header
curl -s -X POST http://127.0.0.1:8742/_lyn/studio/api/live/notify -H 'Content-Type: application/json' \
  -d '{"channel":"ticker","payload":64000}'
# {"ok":false,"error":"Lyn Studio requests must come from Studio itself"}

# With the header
curl -s -X POST http://127.0.0.1:8742/_lyn/studio/api/live/notify -H 'Content-Type: application/json' \
  -H 'X-Lyn-Studio: 1' -d '{"channel":"ticker","payload":64000}'
# {"ok":true,"event":{"id":1,"channel":"ticker","payload":64000,"ts":1797395540}}
```

All refusals are HTTP 403.

**Using Studio on a remote dev server or a VM.** Forward the port over SSH and open Studio through the tunnel. The
request then reaches the server from loopback, with a loopback `Host`:

```bash
ssh -L 8080:127.0.0.1:8080 you@devbox
# then, on your laptop: http://localhost:8080/_lyn/studio
```

#### Tunnels and proxies

A tunnel (ngrok, cloudflared) or a reverse proxy connects from this machine for visitors anywhere, so Lyn also reads
what it says about them. Every address in `X-Forwarded-For`, `X-Real-IP`, `CF-Connecting-IP`, `True-Client-IP`,
`X-Client-IP`, `X-Cluster-Client-IP`, `Fly-Client-IP` and `Forwarded` must be a loopback address, and
`X-Forwarded-Host`, when it is sent, a local name or the same as `Host`. Otherwise Studio answers 403 and names the
header. Your visitors still get the app itself.

**What Lyn can't detect** is whatever passes on no address. Its visitors look exactly like you, so Studio opens for
them, with the secrets of your `.env`. Never put one of these in front of a development server that others can reach:

- raw TCP forwards that end on this machine: `ssh -R`, `ngrok tcp`;
- a proxy that isn't set to pass the address on, such as nginx with only `proxy_pass`.

To share the app that way, run it with `lynr serve --prod`: there is no Studio in production.

A proxy on your own machine needs these lines in nginx. Apache passes the address on by itself; add
`ProxyPreserveHost On`, or Studio answers 403:

```nginx
proxy_set_header Host $host;
proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
```

**In Docker**, requests forwarded from the host arrive from the Docker network, not from loopback, so Studio
refuses them. Open it from inside the container, or run the container with host networking on Linux.
`config.studio_hosts` only adds allowed `Host` names; it does not let other machines in.

## Built-In Language Server (`lynr lsp`)

`lynr lsp` is a zero-dependency language server that talks LSP 3.17 over standard input and output. Your editor
starts it and keeps it running. It gives you:

- **Diagnostics while you type**: the same checks as `lynr check`, on open and on every change, and what Ruby
  itself says about the module the file compiles to: its syntax errors and the warnings of `ruby -wc` (`assigned but
  unused variable`, `mismatched indentations`), at the `.lynr` line. Warnings about code Lyn writes itself (a
  variable that only the markup or the browser reads) aren't shown.
- **Document outline** (`documentSymbol`): each component, marked "interactive" or "static, 0 JS", and each
  function, marked as an endpoint (`Endpoint POST /api/orders`), a server function (RPC), a helper compiled to
  JavaScript, or a server helper.
- **Completions and hover docs** for `state`, `context`, `live`, `call`, `navigate`, `Page.title`, `Page.head`,
  `Page.path`, `Page.redirect`, `z_index`, `z_index_next`, `z_index_release`, `validate`, `route` and `auth`.
  (Other helpers such as `live_notify`, `dispatch_job`, `job_progress` and `rate_limit` have no completion or
  hover yet.)

### Editor setup

Neovim 0.11+ (built-in LSP client):

```lua
-- ~/.config/nvim/init.lua
vim.filetype.add({ extension = { lynr = 'lynr' } })

vim.lsp.config('lynr', {
  cmd = { 'lynr', 'lsp' },
  filetypes = { 'lynr' },
  root_markers = { 'lyn.json', 'Gemfile' },
})
vim.lsp.enable('lynr')
```

Other editors: configure a generic language server with the command `lynr lsp` for files ending in `.lynr`. If
`lynr` is installed through Bundler, use `bundle exec lynr lsp` and start the editor in the project folder.

### What the editor and the server say to each other

You don't need this to use the server, but it shows what it does. This is a real session: the editor opens
`ui/pages/chat.lynr` from the [live() guide](live.md), asks for the outline, hovers over `live` on line 14, then
changes `</section>` to `</div>` by mistake:

```text
-> initialize
<- {"capabilities":{"textDocumentSync":1,"documentSymbolProvider":true,"hoverProvider":true,
    "completionProvider":{"triggerCharacters":[".","<","{"]}},"serverInfo":{"name":"lynr-lsp","version":"0.11.2"}}
-> textDocument/didOpen
<- publishDiagnostics: []                                   (no errors)
-> textDocument/documentSymbol
<- Chat           "Lyn Component (interactive)"
   list_messages  "Server Function (RPC)"
   send_message   "Server Function (RPC)"
-> textDocument/hover on "live"
<- "live(channel, initial)  Subscribe to realtime LiveHub updates"
-> textDocument/didChange
<- publishDiagnostics: line 42, col 5: "Mismatched closing tag </div>; expected </section> (opened at line 31)"
```

## Testing with `Lyn::Testing::AppTester`

`AppTester` sends requests straight into your app, in the same Ruby process as the test, and gives you the
response with assertion methods. No server, no browser, no network, and no extra gems: it works with Minitest
(part of Ruby) or RSpec.

### A complete test file

This file tests the chat, dashboard and sign-up examples from [live.md](live.md) and
[queue-and-schedule.md](queue-and-schedule.md):

```ruby
# test/app_test.rb
require "minitest/autorun"
require "tmpdir"
require "lyn_ruby"

# Use an empty job folder, so jobs left over from development don't run in tests.
# (Set it before the first AppTester loads bootstrap.rb.)
ENV["LYN_QUEUE_DIR"] = Dir.mktmpdir("queue-test")

class AppTest < Minitest::Test
  APP_DIR = File.expand_path("..", __dir__)

  def setup
    # A fresh tester for each test. bootstrap.rb is loaded only once per process.
    @t = Lyn::Testing::AppTester.from_config(APP_DIR)
  end

  # 1. A page renders and shows what we expect
  def test_chat_page_renders
    @t.get("/chat")
      .assert_ok
      .assert_see("Team chat")
      .assert_see('data-pe-comp="Chat"') # it is an interactive island
  end

  def test_about_page_ships_no_island
    @t.get("/about").assert_ok.assert_dont_see("data-pe-comp")
  end

  # 2. A server function (RPC) works and returns JSON
  def test_send_message_rpc
    res = @t.rpc("send_message", ["Ada", "Hello from a test"]).assert_ok
    res.assert_json_path("ok", true)
    assert_equal "Hello from a test", res.json["result"].last["text"]
  end

  # 3. A validation error comes back as HTTP 422 with the field errors
  def test_send_message_rejects_an_empty_text
    @t.rpc("send_message", ["Ada", ""])
      .assert_status(422)
      .assert_json_path("ok", false)
      .assert_json_path("data.errors.text.0", "is required")
  end

  # 4. The RPC told live() subscribers about the new message
  def test_send_message_notifies_the_chat_channel
    before = Lyn::Live.cursor
    @t.rpc("send_message", ["Grace", "Ping"]).assert_ok
    poll = @t.get("/_lyn/live?channels=chat&since=#{before}").assert_ok
    assert_equal ["chat"], poll.json["events"].map { |e| e["channel"] }
    poll.assert_json_path("events.0.payload.from", "Grace")
  end

  # 5. Channel guards: a user only hears about their own projects
  def test_project_channel_needs_membership
    Lyn::Live.notify("project:7", { "action" => "added" })
    anonymous = @t.get("/_lyn/live?channels=project:7&since=0").assert_ok
    assert_empty anonymous.json["events"]

    @t.acting_as({ "id" => 1, "project_ids" => [7] })
    member = @t.get("/_lyn/live?channels=project:7&since=0").assert_ok
    refute_empty member.json["events"]
  end

  # 6. A JSON endpoint
  def test_create_order_endpoint
    @t.post_json("/api/orders", { "customer" => "Linus", "total_cents" => 1200 })
      .assert_ok
      .assert_json_path("customer", "Linus")
  end

  # 7. A background job: dispatch it through the RPC, run it right here, check what it did
  def test_sign_up_sends_a_welcome_email_in_the_background
    outbox = Lyn::Mail::ArrayDriver.new
    Lyn::Mail.use(outbox)

    job_id = @t.rpc("sign_up", ["Ada", "ada@example.com"]).assert_ok.json["result"]["job_id"]
    assert_equal "queued", Lyn::Queue.progress(job_id)["status"]
    assert_empty outbox.sent # nothing is sent until a worker runs the job

    Lyn::Queue.work_all # run every queued job now, in this process

    assert_equal "completed", Lyn::Queue.progress(job_id)["status"]
    assert_equal "Welcome, Ada!", outbox.sent.last.subject
  end
end
```

Run it from the app folder (real output):

```bash
ruby test/app_test.rb
# Run options: --seed 23000
#
# # Running:
#
# ........
#
# Finished in 0.068659s, 116.5179 runs/s, 160.2121 assertions/s.
#
# 8 runs, 11 assertions, 0 failures, 0 errors, 0 skips
```

With Bundler, use `bundle exec ruby test/app_test.rb`, or a `Rakefile` with a `Rake::TestTask`.

### When a check fails

`AppTester` assertions raise `Lyn::Testing::AssertionError` with the status and the start of the body, so you see
what the app answered. Minitest counts this as an **error** (`E`), not a failure (`F`). Real output when a test
expects 200 but the RPC fails validation:

```text
  1) Error:
FailDemoTest#test_wrong_expectation:
Lyn::Testing::AssertionError: Expected HTTP 200, got 422.
Body: {"ok":false,"error":"Validation failed","data":{"errors":{"text":["is required"]}}}
    .../lib/lyn/testing/app_tester.rb:31:in 'Lyn::Testing::TestResponse#assert_status'
    .../lib/lyn/testing/app_tester.rb:37:in 'Lyn::Testing::TestResponse#assert_ok'
    test/fail_demo_test.rb:6:in 'FailDemoTest#test_wrong_expectation'

1 runs, 0 assertions, 0 failures, 1 errors, 0 skips
```

`AppTester`'s own assertions don't add to Minitest's "assertions" count; only `assert_equal` and friends do.

### `AppTester` reference

| Call | What it does |
| --- | --- |
| `Lyn::Testing::AppTester.from_config(dir)` | Loads the app in `dir` (its `lyn.json` and `bootstrap.rb`), without hot reload and Studio |
| `Lyn::Testing::AppTester.new(app)` | Wraps an app you built, e.g. `Lyn::Http::App.from_config(dir, hot: true)` (Studio on, debug errors) or `Lyn.app` in Rails |
| `get(path, headers: {})` | A GET request; put query strings in `path` |
| `post_json(path, data = {}, headers: {})` | A POST with a JSON body |
| `put_json` / `patch_json` / `delete_json` | The same with another method |
| `live(*channels, since: 0)` / `assert_live(channel) { }` / `assert_no_live(channel) { }` | [Live events](#live-events-and-the-headless-browser) the acting user may see |
| `browser(path)` | A [headless browser](#live-events-and-the-headless-browser) on the app |
| `rpc(fn, args = [], headers: {})` | Calls a server function the way the browser does |
| `post_multipart(path, fields: {}, files: {}, headers: {})` | A form upload; each file is `{ filename:, content_type:, content: }` |
| `acting_as(user)` | Makes `user` the signed-in user for the following requests (guards, `auth`, live channels) |
| `with_header(name, value)` | Adds a header to every following request |

Every request returns a response with `status`, `headers`, `header(name)`, `body`, `json`, and these checks, which
return the response so you can chain them:

| Check | Passes when |
| --- | --- |
| `assert_status(code)` / `assert_ok` | the status is `code` / 200 |
| `assert_see(text)` / `assert_dont_see(text)` | the body contains / doesn't contain `text` |
| `assert_json_path("a.b.0.c", value)` | the JSON value at that path equals `value` (numbers index arrays) |

### Live events and the headless browser

```ruby
t = Lyn::Testing::AppTester.from_config(File.expand_path("..", __dir__)).acting_as({ "id" => 7 })

t.assert_live("notes") { t.rpc("save_note", ["Buy milk"]).assert_ok } # published, and this user may hear it
t.assert_no_live("orders:8") { t.rpc("pay_order", [8]) }              # someone else's channel
t.live("notes", since: 12)                                            # => the events after cursor 12
```

```ruby
browser = t.browser("/notes")                     # the page with Lyn's real runtime, in Node.js (no gem, no Chrome)
browser.fill("input", "Buy milk").click("Add")    # the click runs the handler, its server calls reach your app
browser.assert_see("Buy milk").assert_title("Notes (1)").assert_no_errors

Lyn::Live.notify("notes")
browser.live                                      # what the page's next live() poll would bring, now
browser.all("ul.notes li").map(&:text)            # => ["Buy milk"]
browser.close
```

```ruby
browser.visit("/login").fill("input[name=\"email\"]", "ada@x.io").click("Sign in").assert_path("/dashboard")
browser.select("#size", "Large").check("input[type=\"checkbox\"]").press("input", "Enter").drag("#card-1", "#done")
browser.click(".row button", text: "Edit", index: 2)   # a selector and a text; click("Edit") is the text alone
browser.find("#total").value                           # also .text .checked .disabled .attributes .html
browser.back.wait(300)
```

It needs `node` on the PATH, keeps cookies between pages, and sends plain forms and links as a browser does. It has no
layout or CSS, and selectors are tags, `#ids`, `.classes`, `[attributes]` and descendants.

### More test recipes

```ruby
# test/upload_and_studio_test.rb
require "minitest/autorun"
require "tmpdir"
require "lyn_ruby"

ENV["LYN_QUEUE_DIR"] ||= Dir.mktmpdir("queue-test") # an empty queue, not the development one

class UploadAndStudioTest < Minitest::Test
  APP_DIR = File.expand_path("..", __dir__)

  # A multipart upload to the endpoint from live-and-uploads.md
  def test_upload_accepts_a_text_file
    t = Lyn::Testing::AppTester.from_config(APP_DIR)
    t.post_multipart("/api/upload", files: {
      "file" => { filename: "notes.txt", content_type: "text/plain", content: "hello" }
    }).assert_ok.assert_json_path("filename", "notes.txt")
  end

  # Studio only exists with hot reload on, so build the app with hot: true
  def test_no_jobs_failed
    t = Lyn::Testing::AppTester.new(Lyn::Http::App.from_config(APP_DIR, hot: true))
    t.get("/_lyn/studio/api/queue").assert_ok.assert_json_path("failed", 0)
  end
end
```

`AppTester.from_config` builds the app without hot reload, so Studio's URLs answer 404 there; that is why the
second test builds the app with `hot: true`. With `hot: true`, a 500 response also includes the exception and a
`.lynr` trace (see [Errors & Backtraces](cli-lsp-testing.md#errors--backtraces)).

### Things to know when testing

- `bootstrap.rb` is loaded **once per test process**, the first time an app is built. Data your stores keep in
  memory, opened live channels and defined jobs carry over from one test to the next. Write tests that don't
  depend on order, or reset your own stores in `setup`.
- Don't call `Lyn.reset!`, `Lyn::Live.reset!` or `Lyn::Queue.reset!` in tests that need what `bootstrap.rb` set
  up: they forget the channels and job definitions, and `bootstrap.rb` won't run again to restore them.
- `acting_as` lasts for the rest of that tester's requests. Use a new tester for a signed-out check.
- Payloads you dispatch keep their Ruby keys inside one process; a separate worker sees JSON string keys. Use
  string keys in tests too.

## Common mistakes and troubleshooting

**Studio says "only available from this machine".** You're reaching it over the network, through Docker or through
a proxy or tunnel (the message then names the header). Use an SSH tunnel; see
[above](#why-studio-only-answers-this-machine).

**Studio answers 404.** Hot reload is off (`lynr serve --no-hot`, production Rails, or `AppTester.from_config`).

**The RPC Playground answers 401 or 403.** The function has an `auth` guard and you're not signed in in that
browser, or the node was started with `--split=<role>` and a service secret, which refuses unsigned RPC.

**The editor shows no diagnostics.** Run `lynr lsp` in a terminal: it should wait silently for input (stop it with
Ctrl+C). If the command isn't found, give the editor the full path or `bundle exec lynr lsp`. Check that the editor
maps `.lynr` files to the `lynr` language.

**A test passes alone but fails with the others.** State from an earlier test (in-memory stores, `acting_as`,
events on the LiveHub) leaks into it. Build a fresh tester in `setup` and compare against `Lyn::Live.cursor` taken
at the start of the test, as test 4 does.

## Next steps

- [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md): built-in application admin panels, CSV import/export,
  and Roles/User Groups access control.
- [CLI, LSP and testing](cli-lsp-testing.md): every `lynr` command, and how errors and backtraces point at your
  `.lynr` lines.
- [CLI reference](cli.md): all commands and flags in detail.
- [Realtime `live()`](live.md) and [queue and schedule](queue-and-schedule.md): what Studio's Live Hub and Jobs
  tabs show.
