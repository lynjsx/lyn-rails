# Lyn Ruby (`.lynr`)

> **Zero-dependency full-stack JSX-in-Ruby framework (`v0.12.0`)** — part of the [LynJSX](https://lynjsx.com) family alongside **Lyn PHP** (`.lyn`), **Lyn Go** (`.lyng`), and **Lyn Perl** (`.lynp`).

**[Lyn Ruby on lynjsx.com](https://lynjsx.com/ruby)** · [Guides](https://lynjsx.com/ruby/docs) · [Live demos](https://lynjsx.com/ruby/demo)

Files end in `.lynr` or, meaning the same, `.lrb`. It was called `lyn-rails` up to 0.8. It runs on its own or inside a Ruby on Rails app.

Write server-rendered HTML, reactive browser islands, HTML5 Drag-and-Drop, realtime `live()` subscriptions, durable job queues with live progress, SQLite/ActiveRecord queries, S3/R2 uploads, and component HTML emails **directly in modern Ruby 3.3+ / 4.0+** — compiled natively with Ruby's built-in **Prism** parser, with **0 external gem dependencies** and **0 bytes of JS** on static pages.

```ruby
# ui/pages/index.lynr
def list_notes
  Note.all
end

def save_note(text)
  clean = validate({ text: text }, { text: "required|min:2|max:140" })
  Note.create(body: clean["text"])
  live_notify("notes")   # every open page re-runs list_notes()
  list_notes
end

def Notes
  notes = live("notes", list_notes())
  draft = state("")
  Page.title("Notes (#{notes.length})")

  return (
    <section>
      <input value={draft} onInput={->(e) { draft = e.target.value }} />
      <button onClick={-> { notes = save_note(draft); draft = "" }}>Add</button>
      <ul>{notes.map { |n| <li key={n["id"]}>{n["body"]}</li> }}</ul>
    </section>
  )
end
```

## Full-Stack Batteries (0 Gem Dependencies)

| Layer | Built-in Module | Highlights |
| --- | --- | --- |
| **UI & Islands** | `Compiler` + `BrowserRuntime` | Built-in Prism AST, 0 B JS when static, zero `async`/`await`, tree-shaken `__pe.rb`, HTML5 DnD, reactive `Page.*`, `z_index` |
| **Config & `.env`** | `Lyn::Env` | Zero-dep `.env` loader (`Env.load`, `Env.get`, `Env.int`, `Env.bool`, `Env.require!`) |
| **Database & ORM** | `Lyn::Db` | Lazy `Db.register`, opt-in WAL SQLite3 + ActiveRecord/PG/MySQL adapters, fluent `Query` (joins, aggregates, upsert), `Model` with relations, soft deletes and `live_channel`, schema builder and migrations, `lynr make:crud` |
| **Cache & Redis** | `Lyn::Cache` | `MemoryStore`, `FileStore`, and pure-Ruby TCP RESP2 `RedisStore` (`remember`, `increment`, TTL) |
| **Durable Queue** | `Lyn::Queue` | Retries + exponential backoff, dead-letter jobs, live `job.progress(pct, msg)` progress bars (see [queue-and-schedule.md](docs/queue-and-schedule.md)) |
| **Cron Scheduler** | `Lyn::Schedule` | 5-field cron matcher (`every_minute`, `hourly`, `daily_at`, `weekly`, `lynr schedule:run`) |
| **Storage & S3/R2** | `Lyn::Storage` | `LocalDisk` + pure-Ruby AWS Signature V4 `S3Disk` (`put`, `get`, `delete`, `signed_url`) |
| **Mailer** | `Lyn::Mail` | HTML emails rendered from components, `ArrayDriver`, `LogDriver`, pure-Ruby `SmtpDriver` (local relays/Mailpit; see [mail.md](docs/mail.md)) |
| **Auth & RBAC** | `Lyn::Auth`, `Lyn::Permissions` | PBKDF2-HMAC-SHA256 passwords, HMAC-SHA256 signed sessions, CSRF, OAuth 2.0 PKCE, Granular RBAC Permission Objects (`<div permission="key">`, `permission(...)`, `isAllowed`/`is_allowed`, Roles & User Groups), middleware |
| **Admin Console** | `Lyn::Admin`, `Lyn::AdminPanel` | Built-in `/_lyn/admin` console (dev + production): 9 typed renderers, CSV Import/Export, Login + Localhost Quick Admin Picker, SVG-only icons, fixed 9-guide Docs dock, Access Control tab (see [admin.md](docs/admin.md)) |
| **Realtime & Mesh** | `LiveHub`, `Events`, `Service` | Multiplexed ETag 304 + SSE `live()`, Domain Events, `service "billing"` above a function and `lynr serve --split` for HMAC-signed microservices |
| **DX & Rails** | `HMR`, `Studio`, `Lsp`, `AppTester`, `Railtie` | State-preserving HMR (SSE push + poll fallback, instant CSS hot-swap, live error overlay), unified Lyn Studio (`/_lyn/studio`, with `Admin ↗` link to `/_lyn/admin`), LSP 3.17, `AppTester` with a headless browser, `lynr build` for production, Rails `<%= lyn(...) %>` + `LiveModel` |

## Documentation

> Online docs: [lynjsx.com/ruby/docs](https://lynjsx.com/ruby/docs) · AI / LLM reference: [llms.txt](llms.txt)

### New to Lyn Ruby? Start here

Read these in order. Each guide starts simple and builds up to real use cases, and ends with common mistakes and where to go next.

1. [Getting Started](docs/getting-started.md): install, create an app, and run it.
2. [How Lyn Ruby Works](docs/concepts.md): what runs on the server, what runs in the browser, and the words used across these docs.
3. [Components & State](docs/components.md): build interactive UI with `state()` and event handlers.
4. [Pages & Routing](docs/pages.md): add pages, URLs, layouts, and navigation.
5. [Common Snippets & Cookbook](docs/snippets.md): copy-paste recipes for everyday tasks.

Then pick the topics your app needs from the lists below.

### Getting Started
- [Getting Started, Config & `.env`](docs/getting-started.md)
- [Project Structure & lyn.json (same in every Lyn port; upgrading)](docs/project-structure.md)
- [How Lyn Ruby Works (concepts & glossary)](docs/concepts.md)
- [Common Snippets & Cookbook](docs/snippets.md)
- [CLI Commands & Scaffolding](docs/cli.md)

### Frontend & UI
- [Components, State, `call()` & Drag-and-Drop](docs/components.md)
- [Pages, Layouts, Dynamic Routes & SPA Nav](docs/pages.md)
- [Shared Context, Reactive `Page` & `z_index`](docs/context.md)
- [Ruby Functions in the Browser (`__pe.rb`)](docs/browser-stdlib.md)

### Backend & Data
- [JSON Endpoints, Validation & Middleware](docs/endpoints.md)
- [Database, Query Builder, Models & Migrations](docs/database.md)
- [Cache & Zero-Dep Redis Driver](docs/cache.md)
- [File Uploads, Local Disk & S3/R2 Storage](docs/uploads-and-storage.md)
- [Mailer & Component HTML Emails](docs/mail.md)
- [Auth, Signed Sessions, CSRF, OAuth 2.0 & Granular RBAC](docs/auth-and-middleware.md)
- [Admin Console (/_lyn/admin) & Granular RBAC](docs/admin.md)

### Realtime & Scale
- [Realtime `live()` Subscriptions & LiveHub](docs/live.md)
- [Live Updates with Uploads (overview)](docs/live-and-uploads.md)
- [Durable Job Queue, Live `job_progress()` & Cron Scheduler](docs/queue-and-schedule.md)
- [Microservices (`--split`)](docs/microservices.md)
- [Using Lyn inside a Rails App](docs/rails-integration.md)

### Developer Experience
- [Hot Module Replacement (HMR), Lyn Studio, LSP 3.17 & `AppTester`](docs/studio-lsp-testing.md)
- [CLI, LSP, Testing, Errors & Backtraces](docs/cli-lsp-testing.md)
