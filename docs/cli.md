# CLI Commands & Scaffolding (`lynr`)

The `lynr` executable ships with `lyn-rails` and runs with zero external gems.

## Command Reference

| Command | Description |
| --- | --- |
| `lynr new <dir>` | Scaffold a ready-to-run `.lynr` app (`lyn.json`, `ui/pages/`, `public/`) |
| `lynr serve [dir] [--port 8080] [--host 127.0.0.1]` | Start the pure-Ruby `DevServer` with hot reload and Lyn Studio |
| `lynr serve [dir] --split=api` | Start a microservice role (`api`, `ui`, `worker`) setting `LYN_SPLIT_ROLE` |
| `lynr check [dir] [--format=text\|json\|github]` | Parse & compile every `.lynr` file via Prism; exit 1 on any error |
| `lynr list [dir] [--json]` | List all discovered pages, JSON endpoints, components, and RPCs |
| `lynr compile <file.lynr>` | Print compiled Ruby SSR module and tree-shaken JS bundle for inspection |
| `lynr cache [dir]` | Pre-compile all `.lynr` files into `.lyn-cache/` for fast production boot |
| `lynr clear [dir]` | Remove `.lyn-cache/` |
| `lynr queue:work [dir] [--once]` | Process durable background jobs (`--once` drains queued jobs and exits) |
| `lynr schedule:run [dir]` | Run all due cron tasks registered in `Lyn::Schedule` (invoke every minute via cron) |
| `lynr lsp` | Start the built-in stdio Language Server Protocol (LSP 3.17) server |
| `lynr version` | Print `lyn-rails` and Ruby version |

## CI / GitHub Actions Integration

Add a fast static check step with native GitHub annotations:

```yaml
- name: Check Lyn Rails templates
  run: bundle exec lynr check . --format=github
```

## Production Precompilation

Pre-compile templates during your Docker or deploy build:

```bash
bundle exec lynr check .
bundle exec lynr cache .
```
