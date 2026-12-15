# Lyn Rails (`.lynr`)

> **Zero-dependency full-stack JSX-in-Ruby framework (`v0.2.0`)** — part of the [LynJSX](https://lynjsx.com) family alongside **Lyn PHP** (`.lyn`), **Lyn Go** (`.lyng`), and **Lyn Perl** (`.lynp`).

Write server-rendered HTML, reactive browser islands, HTML5 Drag-and-Drop, realtime `live()` subscriptions, durable job queues with live progress, SQLite/ActiveRecord queries, S3/R2 uploads, and component HTML emails **directly in modern Ruby 3.3+ / 4.0+** — compiled natively with Ruby's built-in **Prism** parser, with **0 external gem dependencies** and **0 bytes of JS** on static pages.

```ruby
# ui/pages/index.lynr
def save_note(text)
  clean = validate({ text: text }, { text: "required|min:2|max:140" })
  Note.create(body: clean["text"])
end

def Notes
  notes = live("notes", Note.all)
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
| **Database & ORM** | `Lyn::Db` | Lazy `Db.register`, opt-in WAL SQLite3 + ActiveRecord/PG/MySQL adapters, fluent `Query`, `Model` with `live_channel`, `Migrator` |
| **Cache & Redis** | `Lyn::Cache` | `MemoryStore`, `FileStore`, and pure-Ruby TCP RESP2 `RedisStore` (`remember`, `increment`, TTL) |
| **Durable Queue** | `Lyn::Queue` | Retries + exponential backoff, dead-letter jobs, live `job.progress(pct, msg)` → `live("job:#{id}", job_progress(id))` |
| **Cron Scheduler** | `Lyn::Schedule` | 5-field cron matcher (`every_minute`, `hourly`, `daily_at`, `weekly`, `lynr schedule:run`) |
| **Storage & S3/R2** | `Lyn::Storage` | `LocalDisk` + pure-Ruby AWS Signature V4 `S3Disk` (`put`, `get`, `delete`, `signed_url`) |
| **Mailer** | `Lyn::Mail` | Component HTML emails (`deliver_component`), `ArrayDriver`, `LogDriver`, pure-Ruby `SmtpDriver` |
| **Auth & Security** | `Lyn::Auth` | PBKDF2-HMAC-SHA256 passwords, HMAC-SHA256 signed sessions, CSRF, OAuth 2.0 PKCE, middleware |
| **Realtime & Mesh** | `LiveHub`, `Events`, `Service` | Multiplexed ETag 304 + SSE `live()`, Domain Events, HMAC-signed microservice RPCs & `--split` |
| **DX & Rails** | `Studio`, `Lsp`, `AppTester`, `Railtie` | Unified Lyn Studio (`/_lyn/studio`), LSP 3.17, `AppTester`, Rails `<%= lyn(...) %>` + `LiveModel` |

## Documentation

### Getting Started
- [Getting Started, Config & `.env`](docs/getting-started.md)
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
- [Auth, Signed Sessions, CSRF & OAuth 2.0](docs/auth-and-middleware.md)

### Realtime & Scale
- [Realtime `live()` Subscriptions & LiveHub](docs/live.md)
- [Durable Job Queue, Live `job_progress()` & Cron Scheduler](docs/queue-and-schedule.md)
- [Microservices (`--split`) & Ruby on Rails Integration](docs/microservices.md)

### Developer Experience
- [Lyn Studio, LSP 3.17 & `AppTester`](docs/studio-lsp-testing.md)
