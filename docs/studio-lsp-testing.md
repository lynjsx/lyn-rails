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
   - `code` hashes `(relpath, mtime, size)` for all `.lynr` files in `sources`, `lyn.json`, `app/boot.rb`, and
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

- Passing `--no-hot` to `lynr serve` or running with `LYN_ENV` / `RAILS_ENV` / `RACK_ENV` / `APP_ENV=production`,
  also when only `.env` says so,
  omits `<meta name="lyn-hmr">` and `hmr.js`, keeps static pages at **0 bytes of JS**, and returns `404` for
  `/_lyn/hmr`.
- Even in development, `/_lyn/hmr` enforces the exact same loopback peer and `Host` checks as Lyn Studio (`403`
  from remote machines or unrecognized `Host` headers).

## Unified Lyn Studio (`/_lyn/studio`)

Auto-enabled during development, **Lyn Studio** is the same page in every Lyn port (PHP, Go, Python, Ruby and
the rest): the same tabs, the same look and the same JSON API, with this port's data and code samples. Open it at
`http://127.0.0.1:8080/_lyn/studio` while `lynr serve` runs.

It is on whenever hot reload is on: in `lynr serve` (unless you pass `--no-hot`) and in a Rails app in
development. In Rails you can force it with `Lyn.config.studio = true` or `false`. `lynr serve` prints its address
when it starts:

```text
[lyn-ruby] Listening on http://127.0.0.1:8080 (hot reload: on)
[lyn-ruby] Lyn Studio UI: http://127.0.0.1:8080/_lyn/studio
[lyn-ruby] Lyn Admin UI:  http://127.0.0.1:8080/_lyn/admin
```

### What each tab shows

- **Overview**: file, component, page, endpoint and server function counts, the last compile, recent requests and
  errors, the database, and an **Environment** list. The list shows the values loaded from `.env` files with
  `Lyn::Env.load`, and the variables starting with `LYN_`, `RAILS_`, `RACK_`, `RUBY`, `PORT`, `HOST` and
  `APP_`. Any whose name contains `SECRET`, `TOKEN`, `PASSWORD`, `PASSWD`, `KEY`, `CREDENTIAL`, `AUTH`,
  `PRIVATE`, `DSN` or `DATABASE_URL` arrives with its middle hidden (`sk_l••••••••3f9a`), and the password in a URL
  is hidden too. For a value from a `.env` file, **Unmask** and **Copy** fetch it from
  `POST /_lyn/studio/api/env/reveal`, which never gives values set only in the process environment. The **Cache**
  card lists the keys in `Lyn::Cache` (memory, file or Redis store; never the values) with **Forget** and **Flush**.
- **Routes & RPC**: every page, endpoint and server function with its parameters, `auth` and `rate_limit` lines, the
  file and line of a server function and the components that call it; the services of a split app; and the **RPC Playground**,
  which calls a server function through the real `POST /_lyn/rpc`, so `auth` and validation apply.
- **Components**: the component graph (below).
- **Auth & Middleware**: who you are, and **impersonation**: pick an account from the `users` table and Studio
  signs you in as that user in this browser (a separate signed cookie, never in production), with **Stop**. The
  route matrix shows each page, endpoint and server function with its `auth`/`rate_limit` lines; then the global
  middlewares (`app.use`) and the built-in ones.
- **Database**: the tables and their rows (25 a page; passwords, tokens and secrets
  masked); the **SQL runner**; the migrations in lyn.json's `migrations` folder with **Run** and **Rollback**; and the
  queue (counts, jobs, failed jobs with **Retry** and **Forget**, progress, and **Work** to run some jobs now).
  With several connections (`Lyn::Db.connect(..., name: :reports)`) you choose one above the tables, the SQL and the
  migrations. A connection that isn't the default one shows no row counts: it may be a very large database. While
  migrations run on it, `Lyn::Db.connection` and `Lyn::Db.table` in them mean that connection, so the default one isn't
  touched.
  The SQL runner runs a read (`SELECT`, `WITH`, `EXPLAIN`, `PRAGMA name`) in a read-only transaction and refuses
  anything else, or anything it can't be sure of (several statements, comments that MySQL runs, `load_extension`),
  with "Not run, because ...". Tick **Allow write queries** to run a write.
- **Activity**: what the app does when nobody looks ([below](#activity-live-events-scheduled-tasks-and-mail)):
  `live()` channels with their latest events and a form that sends one, the scheduled tasks with **Run now**, and the
  mail the app sent.
- **UI & Generator**: the UI kit (**Add** copies `DataTable`, `Pagination` or `VirtualList` to `ui/components/`),
  the components in lynjsx/ruby-components on GitHub (a preview, a live demo, and **Install**, pinned to the commit
  you looked at and written to `lyn-ui.lock.json`; see [below](#a-component-from-github-is-someone-elses-code)), the
  CRUD generator (`lynr make:crud` with a form: a paginated
  table, or a VirtualList of every row), and **Export**/**Install** of a component as a `.lyn-ui.json` bundle.
- **Profiler**: the latest page, endpoint and RPC requests: method, path, status, time, memory, the route and its
  handler, params, headers, the user, the response and the SQL queries with their times. Secrets in params,
  headers and cookies are masked. Studio's own requests, hot-reload polls and assets are left out.
- **Diagnostics**: the result of `lynr check`, with file, line and column, and every file that was checked. Studio opens while a file doesn't compile,
  so this is where to look when every page shows the error.

### Activity: live events, scheduled tasks and mail

- **Live Hub** lists the channels of `Lyn::Live.channel` and those that had an event, with the latest 50 events (each
  payload up to 8 KB). The form publishes to a channel as `Lyn::Live.notify` does, so open pages react. With the hub in
  memory you see this server process only, and it says so; with `Lyn::Live.use_database` you see every process. How many
  browsers follow a channel is shown under `lynr serve`; a server such as Puma may have more processes than this one,
  so there it isn't.
- **Schedules** lists the tasks of `Lyn::Schedule` with their next and last run. An expression the scheduler can't read is
  shown as an error: that task never runs. **Run now** starts the task once in a process of its own
  (`lynr schedule:run` with that task), so a task that crashes, calls `exit` or takes long doesn't take the server
  with it. Nobody is signed in there. Studio waits up to 30 seconds and then says that it is still running; the task
  goes on. Its output goes to the server's log. It needs a `lyn.json` whose `"bootstrap"` file registers the task.
- **Mail** shows each message given to the mail driver, who got it (Cc and Bcc too, also when they are given as headers), what became
  of it, its text and headers, and its HTML in a frame that runs no scripts and loads nothing.

**Mail and last runs are kept in files**, so that you also see what `lynr queue:work`, `lynr schedule:work`,
`lynr schedule:run` and Puma's workers (each from its first request on) did. They are in the cache folder's `studio/` (`.lyn-cache/studio/`; Rails:
`tmp/cache/lyn/studio/`), which only you can open: the last 50 mails (at most 8 MB, a mail's text and HTML up to 256 KB
each), for 24 hours. Mails can hold links that sign somebody in: **Clear Mail** deletes them.
Nothing is kept in production, in a test run, on another computer than the one where Studio was opened, or when Studio
hasn't been used for a day.

**In a Rails app** these pages are about Lyn's own hub, scheduler, queue and mailer. What goes through Action Mailer,
Active Job, Action Cable, or the recurring jobs of Solid Queue, Sidekiq or cron isn't listed, and the pages say so.

### A component from GitHub is someone else's code

A live demo runs it on your machine, so Studio starts a process of its own for it and the operating system keeps that
process in. Ruby can't do that itself: whatever a list of forbidden methods leaves out, another method reaches.

| | macOS | Linux (x86-64, ARM64) | Windows and others |
| --- | --- | --- | --- |
| How | `sandbox-exec` with a profile that allows only what is listed | a system call filter (seccomp), put on before the demo's first line runs | the demo isn't run: Studio says so |
| Files | reads Ruby, Lyn and the demo; of yours, nothing | opens none | |
| Writing | none | none | |
| Network, also this computer's | none | none | |
| Other programs and processes | none | none | |
| What can still be seen | that a path of the folders above Ruby's exists; `/etc/hosts`, `/etc/resolv.conf`, the time zone | the process's own id and folder; memory and load of the machine | |

On both it gets none of your environment (no `.env`, keys or tokens), 10 seconds, 1 GB of memory and 2 MB of output,
which is read from a pipe. The page is shown in a sandboxed frame that can't reach Studio or your cookies. For a
repository other than lynjsx/ruby-components Studio asks first. A sandbox can have holes that nobody knows of yet, and
the filter on Linux doesn't hide what the process has in memory: Ruby and Lyn, nothing of your app. So still look at the
source of a repository you don't know, above all before you install a component: then it is code of your app, with no
sandbox.

An install writes one new file in the components folder (an existing one only when you say to overwrite it), after checking that it
compiles, that it is at most 200,000 bytes, and that the app has the components it uses: an exported bundle lists
those of other files in `requires`.

Each tab reads a JSON API you can also call from a terminal (on the same machine). Its shapes and guards are the
same in every port, and are listed in lyn-php's
[docs/studio-api.md](https://github.com/lynjsx/lyn-php/blob/main/docs/studio-api.md). A few answers from
`examples/coop`:

```bash
curl -s http://127.0.0.1:8080/_lyn/studio/api/overview    # counts, framework, features, env, the last compile
curl -s http://127.0.0.1:8080/_lyn/studio/api/db/tables
# {"connected":true,"driver":"sqlite","tables":[{"name":"co_maker_requests","rows":3,"columns":[{"name":"id","type":"INTEGER","nullable":false,"default":null,"pk":true}, ...]}, ...]}
curl -s 'http://127.0.0.1:8080/_lyn/studio/api/db/tables?connection=reports'   # one that isn't the default
curl -s http://127.0.0.1:8080/_lyn/studio/api/diagnostics
# {"files":8,"checked":[{"file":"ui/pages/index.lynr","errors":0,"warnings":0}, ...],"problems":[]}

# Actions that change something are POST, with the X-Lyn-Studio header. live, mail and mail/message want it too
curl -s -H 'X-Lyn-Studio: 1' http://127.0.0.1:8080/_lyn/studio/api/mail
curl -s -X POST -H 'X-Lyn-Studio: 1' -H 'Content-Type: application/json' \
  -d '{"sql":"SELECT count(*) AS n FROM members"}' http://127.0.0.1:8080/_lyn/studio/api/db/query
# {"type":"select","rows":[{"n":4}],"count":1,"durationMs":0.17}
curl -s -X POST -H 'X-Lyn-Studio: 1' -H 'Content-Type: application/json' \
  -d '{"sql":"DELETE FROM members"}' http://127.0.0.1:8080/_lyn/studio/api/db/query
# {"error":"Not run, because a read starts with SELECT, WITH, VALUES, EXPLAIN, SHOW, DESCRIBE or PRAGMA. To run it anyway, enable \"Allow write queries\""}
curl -s http://127.0.0.1:8080/_lyn/studio/api/graph       # the component graph
```

The graph's shape is the same in every Lyn port, which all draw it with the same view: `{components: [{id, name,
file, line, kind, route, layouts, props: [{name, type, required, default}], renders: [{component, tag, props, line}],
contexts: [{id, key, kind, access, variable?}]}], contexts: [{id, key, kind, default, readers, writers}], problems:
[{file, line, message}]}`. `kind` is `page`, `layout` or `component`; a context's `kind` is `client` (`context()`)
or `server` (`ContextStore`), and its `default` the code written as the default, or null. Every component is a
box; an arrow goes to each component it renders, labelled with the props it passes; shared browser state and the
request's server values are round boxes, with an orange arrow from each writer and a dotted one to each reader.

### Jumping to Lyn Admin (`/_lyn/admin`)

Studio's topbar includes an `Admin ↗` button that jumps straight to your application's built-in **Lyn Admin Console**
(`config.admin_path`, defaulting to `/_lyn/admin`), which is auto-enabled alongside Studio during `lynr serve`.

- **Lyn Studio (`/_lyn/studio`)** is strictly development-only (loopback diagnostics, RPC playground, database,
  SQL runner, migrations, queue, impersonation, UI kit, profiler, and compiler diagnostics).
- **Lyn Admin (`/_lyn/admin`)** is your application's own admin console — featuring 9 typed renderers (`stats`,
  `table`, `chart`, `log`, `detail`, `form`, `import`, `action`, `custom`), CSV import/export, built-in login +
  localhost dev quick admin picker, SVG-only icons, a fixed 9-guide Docs dock, and a Granular RBAC **Access Control**
  tab — and runs in **both development and production** (fail-closed in production via `app.admin(...)`).

See [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md) for setup, `admin(...)` annotations, and production
security configuration.

### Why Studio only answers this machine

Studio shows your routes, file paths, environment and mail, and it can publish live events and run tasks. That must never be open to
the internet or to other websites, so Studio answers only when all of these are true:

1. **The request comes from loopback**, and no header says that a tunnel or proxy on this machine passed it on for
   someone elsewhere ([more below](#tunnels-and-proxies)).
2. **The `Host` header is a loopback name** (`localhost`, `*.localhost`, `127.0.0.1`, `::1`) or one you listed in
   `LYN_STUDIO_HOSTS` (in `.env`, comma-separated) or `config.studio_hosts`. This stops "DNS rebinding", where a
   malicious website gets its own domain name to point at `127.0.0.1` and then reads Studio through it.
3. **The request is not cross-site**: a `Sec-Fetch-Site: cross-site` request, or an `Origin` that isn't the
   `Host`, is refused.
4. **Actions that change something are POST and carry `X-Lyn-Studio: 1`** (a GET gets 405 with `Allow: POST`).
   Studio's own UI sends this header; a form or a script on another website cannot. The component demo frame only
   loads in Studio's own page (`Sec-Fetch-Site: same-origin`).

Real answers from a server started with `lynr serve . --host 0.0.0.0`:

```bash
# From another computer on the network (the app itself still answers: /chat gives 200)
curl -s http://192.168.1.20:8742/_lyn/studio/api/overview
# {"error":"Lyn Studio is only available from this machine"}

# From this machine, but with a foreign Host name
curl -s http://127.0.0.1:8742/_lyn/studio/api/overview -H 'Host: myapp.test:8742'
# {"error":"Lyn Studio doesn't answer to the host name 'myapp.test': only to localhost, *.localhost, ... add LYN_STUDIO_HOSTS=myapp.test to .env."}

# A POST without the header
curl -s -X POST http://127.0.0.1:8742/_lyn/studio/api/cache/flush
# {"error":"Missing X-Lyn-Studio header"}

# With the header
curl -s -X POST http://127.0.0.1:8742/_lyn/studio/api/cache/flush -H 'X-Lyn-Studio: 1'
# {"ok":true}
```

All refusals are HTTP 403 (405 for a GET to an action).

**Using Studio on a remote dev server or a VM.** Forward the port over SSH and open Studio through the tunnel. The
request then reaches the server from loopback, with a loopback `Host`:

```bash
ssh -L 8080:127.0.0.1:8080 you@devbox
# then, on your laptop: http://localhost:8080/_lyn/studio
```

#### Tunnels and proxies

A tunnel (ngrok, cloudflared) or a reverse proxy connects from this machine for visitors anywhere, so Lyn also reads
what it says about them. Every address in `X-Forwarded-For`, `X-Real-IP`, `CF-Connecting-IP`, `True-Client-IP`,
`X-Client-IP`, `X-Cluster-Client-IP`, `Fly-Client-IP`, any other header whose name ends like one of these
(`X-Original-Forwarded-For`) and `Forwarded` must be a loopback address, and `X-Forwarded-Host` and the `host=` of
`Forwarded`, when they are sent, a local name or the same as `Host`. A `Forwarded` that can't be read from end to end
counts as from elsewhere. Otherwise Studio answers 403 and names the header. Your visitors still get the app itself.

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
    "completionProvider":{"triggerCharacters":[".","<","{"]}},"serverInfo":{"name":"lynr-lsp","version":"0.11.1"}}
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
# (Set it before the first AppTester loads app/boot.rb.)
ENV["LYN_QUEUE_DIR"] = Dir.mktmpdir("queue-test")

class AppTest < Minitest::Test
  APP_DIR = File.expand_path("..", __dir__)

  def setup
    # A fresh tester for each test. app/boot.rb is loaded only once per process.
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
| `Lyn::Testing::AppTester.from_config(dir)` | Loads the app in `dir` (its `lyn.json` and `app/boot.rb`), without hot reload and Studio |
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

- `app/boot.rb` is loaded **once per test process**, the first time an app is built. Data your stores keep in
  memory, opened live channels and defined jobs carry over from one test to the next. Write tests that don't
  depend on order, or reset your own stores in `setup`.
- Don't call `Lyn.reset!`, `Lyn::Live.reset!` or `Lyn::Queue.reset!` in tests that need what `app/boot.rb` set
  up: they forget the channels and job definitions, and `app/boot.rb` won't run again to restore them.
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
- [Realtime `live()`](live.md) and [queue and schedule](queue-and-schedule.md): what Studio's queue and `api/live`
  tabs show.
