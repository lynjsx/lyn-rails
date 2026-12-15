# Lyn Studio, LSP 3.17 & `AppTester`

## Unified Lyn Studio (`/_lyn/studio`)

Auto-enabled during development, **Lyn Studio** uses the exact same dark/light Developer Management UI across Lyn PHP, Lyn Rails, Lyn Go, and Lyn Perl:

- **Overview & Redacted ENV**: Ruby version, `.lynr` file count, Static vs Interactive split, and redacted `LYN_*`/`RAILS_*`/`RACK_*` variables
- **Routes & RPC Playground**: Inspect pages & endpoints and execute any Ruby Server RPC with timing + pretty JSON output
- **Live Hub**: Inspect active channels/cursor and push test live events to open browser tabs
- **Jobs & Queue**: Monitor queued, running, completed, and failed durable jobs with live percentage progress
- **Request Profiler**: Live HTTP/RPC timing table with 4xx/5xx error filter
- **Diagnostics**: Static Prism check + per-file emitted JS bytes, runtime modules, and tree-shaken `__pe.rb` helpers

## Built-In Language Server (`lynr lsp`)

Zero-dependency stdio **LSP 3.17** server for Neovim, Helix, Emacs, and VS Code:
- Live Prism + JSX parse diagnostics on `didOpen` / `didChange`
- Document outline (`documentSymbol`) distinguishing Static (0 B JS) vs Interactive Islands, Endpoints, and RPCs
- Completions and hover docs for `state`, `context`, `live`, `call`, `Page.*`, `navigate`, `live_notify`, `dispatch_job`, `job_progress`, `z_index*`, `validate`, `route`, `auth`, and `rate_limit`

## Testing with `Lyn::Testing::AppTester`

Test SSR pages, Server RPCs, auth guards, live channels, and multipart file uploads directly in Minitest/RSpec with zero network overhead:

```ruby
require "minitest/autorun"
require "lyn_rails"

class AppTest < Minitest::Test
  def test_full_stack_flow
    t = Lyn::Testing::AppTester.from_config(".")

    # SSR HTML + 0-JS static page
    t.get("/").assert_ok.assert_see('data-pe-comp="TaskBoard"')
    t.get("/about").assert_ok.assert_see("About")

    # Server RPC + validation
    t.rpc("create_task", ["Ship v0.2", "high"]).assert_ok.assert_json_path("ok", true)

    # Multipart upload
    t.post_multipart("/api/upload", files: {
      "file" => { filename: "spec.txt", content_type: "text/plain", content: "hello" }
    }).assert_ok.assert_json_path("filename", "spec.txt")

    # Studio & Queue API
    t.get("/_lyn/studio/api/queue").assert_ok.assert_json_path("failed", 0)
  end
end
```
