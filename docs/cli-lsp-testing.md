# CLI (`lynr`), Lyn Studio, LSP & Testing

This page is the quick reference for the `lynr` command and the place that explains **errors and backtraces**:
what you see when your `.lynr` code is wrong, at compile time and while it runs. The tools themselves (Studio, the
language server and `AppTester`) are explained step by step in
[Studio, LSP and testing](studio-lsp-testing.md); every command and flag in detail is in [cli.md](cli.md).

## CLI Command Reference (`lynr`)

Run these from your app folder (`target` defaults to the current folder). With Bundler, prefix them with
`bundle exec`.

| Command | Description |
| --- | --- |
| `lynr new <dir>` | Scaffold a ready-to-run `.lynr` project |
| `lynr serve [target] [--host 127.0.0.1] [--port 8080] [--no-hot] [--split=<role>]` | Start the zero-dependency pure-Ruby dev server with hot reload & Lyn Studio. `--no-hot` turns off hot reload, Studio and debug error details; `--split` starts the app's services too, see [microservices](microservices.md) |
| `lynr check [target] [--format=text\|json\|github]` | Static-check every `.lynr` file with exact `file:line:col` diagnostics (CI-ready). Exits with 1 when there are errors |
| `lynr list [target] [--json]` | List all pages, JSON/multipart endpoints, components, and server RPC functions |
| `lynr compile <file.lynr>` | Inspect the compiled Ruby SSR code, client JS, modules, and tree-shaken `rb` helpers |
| `lynr build [target]`, then `lynr serve [target] --prod` | Compile every file, and start from that in production |
| `lynr make:crud <Model>`, `lynr ui:add <Component>` | A working page for a table; a UI kit component. See [the CLI guide](cli.md#lynr-makecrud-and-the-ui-kit) |
| `lynr queue:work [target] [--once]` | Run background jobs: all due ones then exit (`--once`), or loop. See [queue and schedule](queue-and-schedule.md#running-the-worker) |
| `lynr schedule:run [target]` | Run the scheduled tasks due this minute (call it from cron every minute) |
| `lynr lsp` | Start the built-in stdio Language Server Protocol (LSP 3.17) server |
| `lynr version` | Print the `lyn-ruby` and Ruby versions, e.g. `lyn-ruby 0.11.1 (Ruby 4.0.7)` |

`lynr check`, `list`, `queue:work`, `schedule:run` and `serve` all load `bootstrap.rb`, so environment variables
it requires (with `Lyn::Env.require!`) must be set for them too.

---

## Lyn Studio (`/_lyn/studio`)

Automatically enabled in `lynr serve` and Rails development mode (`Rails.env.development?`). Studio answers only
requests from this machine: a loopback client that no tunnel or proxy connects for, a loopback `Host` (add others with
`config.studio_hosts`), and for POSTs the `X-Lyn-Studio: 1` header its own UI sends. Shares the unified Lyn Studio layout across dark and light themes:

- **Overview**: Ruby version, `lyn-ruby` version, static vs interactive component counts, pages/endpoints/RPCs, and the `.env` and runtime environment variables (the middle of secrets hidden, with **Unmask** and **Copy** for values from `.env` files).
- **Routes & RPC Playground**: browse all `.lynr` pages and endpoints, select any Ruby server function, pass JSON arguments, and invoke live RPCs with timing & formatted output.
- **Live Hub**: inspect authorized `Lyn::Live` channels, monotonic cursor, recent event log, and broadcast test notifications.
- **Jobs & Queue**: queued, running, completed and failed jobs with their percent and errors.
- **Request Profiler**: live ring buffer of HTTP & RPC requests with status badges, durations (ms), and error filtering.
- **Diagnostics & Bundles**: live Prism + JSX `lynr check` results plus exact emitted JS byte counts, runtime modules, and tree-shaken `rb` helpers per `.lynr` file.

Why it refuses other machines, how to reach it through an SSH tunnel, and its JSON APIs:
[Studio guide](studio-lsp-testing.md#unified-lyn-studio-_lynstudio).

---

## Errors & Backtraces

Backtraces from `.lynr` code name the `.lynr` file and the line you wrote, even inside JSX. Lyn compiles each
`.lynr` file to Ruby (and, for islands, JavaScript); the compiled Ruby has different line numbers, so Lyn keeps a
map from compiled lines back to your lines and rewrites backtraces with it. There are two kinds of errors.

### Compile errors: caught before the code runs

A mistake in the JSX or the Ruby syntax stops the file from compiling. `lynr check`, the language server and
Studio's Diagnostics tab report it with `file:line:col` directly. For this file:

```ruby
# ui/pages/index.lynr (broken on purpose)
def Index
  name = state("Ada")
  return (
    <section>
      <h1>Hello {name}</h1>
      <p>Welcome back</section>
  )
end
```

```bash
lynr check .
# /app/ui/pages/index.lynr:7:22: Mismatched closing tag </section>; expected </p> (opened at line 7)
echo $?
# 1

lynr check . --format=json
# {"ok":false,"errors":[{"file":"/app/ui/pages/index.lynr","line":7,"col":22,"message":"Mismatched closing tag </section>; expected </p> (opened at line 7)"}]}

lynr check . --format=github
# ::error file=/app/ui/pages/index.lynr,line=7,col=22::Mismatched closing tag </section>; expected </p> (opened at line 7)
```

The `github` format makes GitHub Actions show the error on the right line of a pull request. A clean project
prints `No problems in 3 files (3 components, 1 server functions, 0 endpoints).` and exits with 0.

### Runtime errors: raised while handling a request

Take an endpoint that forgets that an order may not exist:

```ruby
# ui/api/order_lookup.lynr
route "/api/orders/:id", method: "GET"
def show_order(id)
  order = OrderStore.all.find { |o| o["id"] == id.to_i }
  { "id" => order["id"], "customer" => order["customer"].upcase }
end
```

`GET /api/orders/999` finds no order, so `order` is `nil` on line 5. What you see depends on where you look
(real output):

- **Server log**: every 500 is logged with its message and the app's frames (`config.error_logger`; stderr by
  default):

  ```text
  [lyn-ruby] GET /api/orders/999: NoMethodError: undefined method '[]' for nil
      /app/ui/api/order_lookup.lynr:5:in 'Lyn::Compiled::M_OrderLookup_b0e86fe7596e.show_order'
  ```

- **Hot-reload / development**: the 500 response also carries `"exception"` and a `"trace"` of project-relative
  frames:

  ```json
  {"ok":false,"error":"undefined method '[]' for nil","exception":"NoMethodError","trace":["ui/api/order_lookup.lynr:5:in 'Lyn::Compiled::M_OrderLookup_b0e86fe7596e.show_order'"]}
  ```

  In production (`lynr serve --no-hot`, or any app without hot reload) it says only `"Internal Server Error"`:

  ```json
  {"ok":false,"error":"Internal Server Error"}
  ```

- **Rails**: errors from `lyn(...)` and `render_lyn` reach Rails (and error trackers) with the same `.lynr` lines.
- **Errors you catch yourself**: call `Lyn::SourceMap.remap!(error)` before reporting them, e.g.
  `Sentry.capture_exception(Lyn::SourceMap.remap!(e))`. It is safe to call more than once.

How to read the frame `ui/api/order_lookup.lynr:5:in 'Lyn::Compiled::M_OrderLookup_b0e86fe7596e.show_order'`:
the file and line are yours; `M_OrderLookup_...` is the module Lyn compiled the file into, and `show_order` is
your function. Open line 5 and ask which value could be `nil`. The fix here is to answer 404 when nothing is
found:

```ruby
raise Lyn::RpcError.new("Order not found", 404) unless order
```

Errors you raise on purpose are not 500s: `Lyn::RpcError.new(message, status)` gives that status with
`{"ok":false,"error":message}`, and `validate(...)` failures give 422 with the field errors.

To send 500s to an error tracker in Rails, replace the logger (the error already has `.lynr` lines):

```ruby
# config/initializers/lyn.rb
Lyn.config.error_logger = ->(err, req) { Sentry.capture_exception(err) }
```

If a line number ever looks wrong, `lynr compile ui/api/order_lookup.lynr` prints the compiled Ruby, so you can
see what Lyn generated.

---

## Built-in Language Server (`lynr lsp`)

`lynr lsp` implements LSP 3.17 over stdio. Any editor that can start a language server for a file type can use it
(Neovim, Helix, Zed, VS Code with a generic LSP client extension, RubyMine with LSP support):
- Live `.lynr` syntax & JSX diagnostics on open/change, for the text in the editor
- What Ruby itself says about the module the file compiles to, at the `.lynr` line: syntax errors (an `Invalid break`
  too) and the warnings `ruby -wc` prints, such as `assigned but unused variable - clean` (a misspelled local shows up
  this way: Ruby can't know that a bare name is undefined, as it may be a method)
- Document symbols (`textDocument/documentSymbol`) distinguishing static (0 JS) components, interactive components, server RPCs, helpers, and endpoints
- Completions & hover docs for `state`, `context`, `live`, `call`, `Page.*` (`title`, `head`, `path`, `redirect`), `navigate`, `z_index*`, `validate`, `route`, `auth`

Example Neovim (`lspconfig`) setup:

```lua
-- ~/.config/nvim/init.lua (Neovim 0.11+)
vim.filetype.add({ extension = { lynr = 'lynr' } })

vim.lsp.config('lynr', {
  cmd = { 'lynr', 'lsp' },
  filetypes = { 'lynr' },
  root_markers = { 'lyn.json', 'Gemfile' },
})
vim.lsp.enable('lynr')
```

A recorded editor session and troubleshooting: [Studio, LSP and testing](studio-lsp-testing.md#built-in-language-server-lynr-lsp).

---

## Built-in Testing (`Lyn::Testing::AppTester`)

Test full-stack SSR pages, server RPCs, auth guards, multipart uploads, and live channels with zero external test
gems. This example runs against the `examples/taskboard` app in this repository:

```ruby
# test/taskboard_test.rb (run from the repository root: ruby -Ilib test/taskboard_test.rb)
require "minitest/autorun"
require "lyn_ruby"

class TaskBoardTest < Minitest::Test
  def test_pages_rpc_and_upload
    tester = Lyn::Testing::AppTester.from_config("examples/taskboard")

    # SSR page assertions
    tester.get("/").assert_ok.assert_see("Ruby TaskBoard")
    tester.get("/about").assert_ok.assert_dont_see("data-pe-comp")

    # Server RPC + validation assertions
    tester.rpc("create_task", ["x", "high"]).assert_status(422)
    tester.rpc("create_task", ["Ship v0.2", "high"]).assert_ok.assert_json_path("ok", true)

    # Auth impersonation helper
    tester.acting_as({ "id" => 1, "role" => "admin" })

    # Multipart file upload assertion
    tester.post_multipart(
      "/api/upload",
      files: { "file" => { filename: "notes.txt", content_type: "text/plain", content: "hello" } }
    ).assert_ok.assert_json_path("filename", "notes.txt")
  end
end
```

- `rpc("create_task", ["x", "high"])` fails validation (a title needs 2 characters), so the status is 422.
- `acting_as(user)` makes the following requests run as that user, for `auth` guards and live channel guards.
- Each `assert_*` returns the response, so checks chain; a failing one raises `Lyn::Testing::AssertionError`
  with the status and the start of the body.

A full walkthrough (pages, RPCs, validation errors, live channels, background jobs, Studio APIs) with real test
output is in [Testing with `AppTester`](studio-lsp-testing.md#testing-with-lyntestingapptester).

## Next steps

- [Studio, LSP and testing](studio-lsp-testing.md): the full guide to these tools.
- [CLI reference](cli.md): every command and flag.
- [Getting started](getting-started.md): create and run your first app.
