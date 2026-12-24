# Lyn Ruby (`.lynr`)

> **Zero-dependency full-stack JSX-in-Ruby framework (`v0.12.0`)** — part of the [LynJSX](https://lynjsx.com) family alongside **Lyn PHP** (`.lyn`), **Lyn Go** (`.lyng`), and **Lyn Perl** (`.lynp`).

**[Lyn Ruby on lynjsx.com](https://lynjsx.com/ruby)** · [Guides](https://lynjsx.com/ruby/docs) · [Live demos](https://lynjsx.com/ruby/demo)

Files end in `.lynr` or, meaning the same, `.lrb`. It was called `lyn-rails` up to 0.8. It runs on its own or inside a Ruby on Rails app.

Write server-rendered HTML, reactive browser islands, HTML5 Drag-and-Drop, realtime `live()` subscriptions, durable job queues with live progress, SQLite/ActiveRecord queries, S3/R2 uploads, and component HTML emails **directly in modern Ruby 3.3+ / 4.0+** — compiled natively with Ruby's built-in **Prism** parser, with **0 external gem dependencies** and **0 bytes of JS** on static pages.

## What you need

- **Ruby 3.3 or later.** Ubuntu 24.04's own Ruby is 3.2, which is too old: there, `sudo snap install ruby --classic` has a current one (or use [rbenv](https://github.com/rbenv/rbenv)).
- **Git**, and **SQLite** for the database of a new app.

```bash
sudo apt install git sqlite3        # Ubuntu, Debian
brew install ruby git sqlite        # macOS, whose own Ruby is too old: export PATH="$(brew --prefix ruby)/bin:$PATH"
```

No Node.js, and no other gems.

## Your first app

The gem is on GitHub, not on RubyGems yet:

```bash
git clone --branch v0.12.0 https://github.com/lynjsx/lyn-ruby.git
cd lyn-ruby && gem build && gem install ./lyn-ruby-0.12.0.gem && cd ..
export PATH="$PATH:$(ruby -e 'print Gem.bindir'):$(ruby -e 'print Gem.user_dir')/bin"   # where gem puts commands
```

(Write the last line into your `~/.bashrc` or `~/.zshrc` too. With a Gemfile instead:
[Installation](docs/getting-started.md#installation).) Then, wherever your projects are:

```bash
lynr new my-app
cd my-app
lynr migrate
lynr serve
```

Open http://127.0.0.1:8080: a page, sign-up and sign-in, and a dashboard. [Lyn Studio](docs/studio-lsp-testing.md) is at http://127.0.0.1:8080/_lyn/studio. `lynr new my-app --minimal` makes one page only, `--api` JSON endpoints, `--saas` projects and settings as well.

A page of your own needs a table:

```bash
lynr make:migration create_notes
```

Give it a column in the file that this wrote, and run it:

```ruby
# database/migrations/..._create_notes.rb
Lyn::Db.migration do
  up do |schema|
    schema.create("notes") do |t|
      t.id
      t.string("body")
      t.timestamps
    end
  end

  down { |schema| schema.drop("notes") }
end
```

```bash
lynr migrate
```

```ruby
# ui/pages/index.lynr
def list_notes
  Db.table("notes").order_by("id", :desc).get
end

def save_note(text)
  clean = validate({ "text" => text }, { "text" => "required|min:2|max:140" })
  Db.table("notes").insert("body" => clean["text"])
  live_notify("notes")   # every open page asks list_notes() again
  list_notes
end

def Index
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

Save it: the open page changes by itself. `lynr make:crud Product --fields=name:string,price:float` writes a whole page that lists, adds, edits and deletes the rows of a table, for people who are signed in, and says how to open it.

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
