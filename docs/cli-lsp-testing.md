# CLI (`lynr`), Lyn Studio, LSP & Testing

## CLI Command Reference (`lynr`)

| Command | Description |
| --- | --- |
| `lynr new <dir>` | Scaffold a ready-to-run `.lynr` project |
| `lynr serve [target] [--host 127.0.0.1] [--port 8080] [--no-hot]` | Start the zero-dependency pure-Ruby dev server with hot reload & Lyn Studio |
| `lynr check [target] [--format=text\|json\|github]` | Static-check every `.lynr` file with exact `file:line:col` diagnostics (CI-ready) |
| `lynr list [target] [--json]` | List all pages, JSON/multipart endpoints, components, and server RPC functions |
| `lynr compile <file.lynr>` | Inspect the compiled Ruby SSR code, client JS, modules, and tree-shaken `rb` helpers |
| `lynr cache [target]` / `lynr clear [target]` | Precompile `.lyn-cache` for production or clear it |
| `lynr lsp` | Start the built-in stdio Language Server Protocol (LSP 3.17) server |

---

## Lyn Studio (`/_lyn/studio`)

Automatically enabled in `lynr serve` and Rails development mode (`Rails.env.development?`). Studio answers only
requests from this machine: a loopback client, a loopback `Host` (add others with `config.studio_hosts`), and for
POSTs the `X-Lyn-Studio: 1` header its own UI sends. Shares the unified Lyn Studio layout across dark and light themes:

- **Overview**: Ruby version, `lyn-rails` version, static vs interactive component counts, pages/endpoints/RPCs, and redacted runtime environment variables.
- **Routes & RPC Playground**: browse all `.lynr` pages and endpoints, select any Ruby server function, pass JSON arguments, and invoke live RPCs with timing & formatted output.
- **Live Hub**: inspect authorized `Lyn::Live` channels, monotonic cursor, recent event log, and broadcast test notifications.
- **Request Profiler**: live ring buffer of HTTP & RPC requests with status badges, durations (ms), and error filtering.
- **Diagnostics & Bundles**: live Prism + JSX `lynr check` results plus exact emitted JS byte counts, runtime modules, and tree-shaken `rb` helpers per `.lynr` file.

---

## Errors & Backtraces

Backtraces from `.lynr` code name the `.lynr` file and the line you wrote, even inside JSX:

```text
[lyn-rails] GET /api/orders: NoMethodError: undefined method 'upcase' for nil
    /app/ui/pages/orders.lynr:31:in 'Lyn::Compiled::M_Orders_3f2a9c1e7b44.Orders'
```

- **Server log**: every 500 is logged with its message and the app's frames (`config.error_logger`; stderr by default).
- **Hot-reload / development**: the 500 response also carries `"exception"` and a `"trace"` of project-relative
  frames. In production it says only `"Internal Server Error"`.
- **Rails**: errors from `lyn(...)` and `render_lyn` reach Rails (and error trackers) with the same `.lynr` lines.
- **Errors you catch yourself**: call `Lyn::SourceMap.remap!(error)` before reporting them, e.g.
  `Sentry.capture_exception(Lyn::SourceMap.remap!(e))`. It is safe to call more than once.

Compile errors (`lynr check`, the LSP, Studio's Diagnostics) give `file:line:col` directly.

---

## Built-in Language Server (`lynr lsp`)

`lynr lsp` implements LSP 3.17 over stdio for **Neovim, Zed, Helix, RubyMine, and VS Code**:
- Live `.lynr` syntax & JSX diagnostics on open/change
- Document symbols (`textDocument/documentSymbol`) distinguishing static (0 JS) components, interactive components, server RPCs, helpers, and endpoints
- Completions & hover docs for `state`, `context`, `live`, `call`, `Page.*`, `navigate`, `z_index*`, `validate`, `route`, `auth`

Example Neovim (`lspconfig`) setup:

```lua
vim.lsp.config('lynr', {
  cmd = { 'lynr', 'lsp' },
  filetypes = { 'lynr' },
  root_markers = { 'lyn.json', 'Gemfile' },
})
vim.lsp.enable('lynr')
```

---

## Built-in Testing (`Lyn::Testing::AppTester`)

Test full-stack SSR pages, server RPCs, auth guards, multipart uploads, and live channels with zero external test gems:

```ruby
require "minitest/autorun"
require "lyn_rails"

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
