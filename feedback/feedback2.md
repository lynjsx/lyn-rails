# Feedback #2: framework bugs found while rewriting the docs

These bugs were found while the guides in `docs/` were rewritten and each example was run against a real app,
an `AppTester` script or headless Chromium. None of them is fixed yet. Where a doc depends on one, the doc
documents it as a current limitation and shows a workaround. When a bug is fixed, update that doc as well.

> **Status (2026-12-16, branch `common-hardening`):** fixed with the cross-port hardening baseline (see
> [hardening-baseline.md](hardening-baseline.md)): #1 (tokens carry a purpose), #2 (`auth_resolver`'s answer is
> final), #3 (`rpc_guard` read on every call), #4 (`LYN_SERVICE_SECRET` read when used; a production split node
> refuses to start without it), #5 (context policies enforced), #6 (SMTP STARTTLS/TLS, AUTH, timeouts), #7 in part
> (`Retry-After` sent; counters are still per process), #18, #32 in part (`transaction` is atomic on the sqlite3
> CLI; no busy timeout yet), #33 and #41. The docs that described these limits were updated. The rest is open.

Severity: **S** is security, **H** is a crash or wrong result on a common path, **M** is a wrong result on a
less common path, **L** is polish.

## Security

| # | Sev | Problem | Where it is documented |
|---|---|---|---|
| 1 | S | Any token made by `Lyn::Auth.encode_session` is accepted as a session cookie, and a bare `auth` passes. So signing reset links or OAuth state with it lets someone log in with that token. | auth-and-middleware.md |
| 2 | S | When `config.auth_resolver` returns `nil`, auth falls back to `req.user`, so a deleted user whose cookie is still valid stays signed in. | auth-and-middleware.md |
| 3 | S | A `config.rpc_guard` set after `Lyn::Project.new` is silently ignored, because the project copies it once when built. | auth-and-middleware.md |
| 4 | S | `LYN_SERVICE_SECRET` is read before `bootstrap.rb` runs. If the secret is loaded from `.env` in bootstrap, a `--split` node accepts unsigned RPCs. | microservices.md |
| 5 | S | The policy options of `ContextStore.define` (`server_only`, `guard`, `allow`) are never enforced. | context.md |
| 6 | S | `SmtpDriver` has no TLS, no AUTH and no timeouts. | mail.md |
| 7 | M | Rate-limit counters live in memory per process, and a 429 sends no `Retry-After` header. | auth-and-middleware.md |
| 8 | M | Pages and server functions never receive the current user; only endpoints see it, via `req.user`. | auth-and-middleware.md |
| 9 | M | Lyn does not check the Rails CSRF token (`<meta name="csrf-token">`). | rails-integration.md |

## Compiler and browser runtime

| # | Sev | Problem |
|---|---|---|
| 10 | H | A component tag inside a reactive list or conditional, or with a prop that reads state, compiles to `__pe.comp(...)`. The runtime only has `__pe.c`, so the browser crashes. |
| 11 | H | Plain locals used in reactive markup raise a `ReferenceError` in the browser, and constants become the string `"NAME"`. Server-side locals in reactive attributes compile to `name()`. |
| 12 | H | A `def f … rescue … end` with a method-level `rescue` compiles to a nested `def`, so `f` returns its own name as a symbol. |
| 13 | H | `.key?`, `.has_key?`, `.push`, other unsupported `?` methods and `<<` compile to invalid JavaScript. That breaks every component in the same file, and `lynr check` doesn't report it. |
| 14 | H | A pure helper called from a handler becomes a server function for the whole file. If it is also used in reactive markup, the compiler emits `await` inside a non-async function. |
| 15 | M | Bare `window`, `document` and `location` compile to function calls. |
| 16 | M | Ruby methods called on event values (`e.target.value.strip`, `.to_i`) are not translated. Block variables named `it` compile to `null`. Locals named `s`, `p`, `e`, `ev`, `event`, `el`, `elem`, `target`, `doc` or `win` are shadowed by internals. |
| 17 | M | `return (...)` with two sibling roots renders only the last one. |
| 18 | M | `Page.redirect(nil)` and `Page.redirect("")` still send a 302 during the server render. |
| 19 | M | Reactive text inside `<textarea>` shows the raw `<!--pe:t:N-->` markers. |
| 20 | M | Cross-file calls fail: lowercase helpers and component tags from another `.lynr` file can't be called. Same-named server functions collide across files, and same-named components overwrite each other silently. |
| 21 | L | In the browser, `/` is not integer division, `2.0` prints as `"2"`, and `\A`/`\z` regexes don't match. `class={array}` renders differently on the server than in the browser. |
| 22 | L | Pure helpers are shipped to the browser even when only the server uses them. |
| 23 | L | `.blank?` and `.present?` are accepted for the browser but crash the server render outside Rails. |

## Routing, navigation and dev server

| # | Sev | Problem |
|---|---|---|
| 24 | H | SPA navigation never swaps pages in place: no `<lyn-slot>` or `lyn-layouts` meta is emitted, so every click is a full page load. Context values reset on every page. |
| 25 | M | No `lyn-hmr` meta is emitted, so the browser never reloads on change. |
| 26 | M | A page component has no way to read the query string. |
| 27 | M | Unknown paths and wrong methods return an HTML 404 page, even under `/api`. There is no 405. |
| 28 | L | The `DevServer` status line reads `303 OK` and `202 OK`. |
| 29 | M | The Rails middleware only serves `/_lyn/*`, so `.lynr` pages and `route` endpoints need a `match … to: Lyn.app` route. |
| 30 | L | `Page.meta` requires `name:` even when `property:` is given. |

## Database, cache, mail, validation

| # | Sev | Problem |
|---|---|---|
| 31 | H | `Db::Model.create` on native connections reads the new row back with `WHERE id = TRUE`. |
| 32 | H | SQLite has no busy timeout, so concurrent writes fail with "database is locked". `transaction` is a no-op on SQLite, and a migration that fails partway is not recorded. |
| 33 | M | `where(col, nil)` produces `= NULL`, and an unknown operator silently becomes `=`. |
| 34 | M | `Db.register` without `name:` replaces `:default`. |
| 35 | M | The `sqlite3` CLI is spawned once per query. |
| 36 | M | `Time#iso8601` is used without `require "time"`. |
| 37 | M | `MemoryStore` never evicts expired keys that are never read again, and `FileStore#increment` drops the expiry. |
| 38 | M | `RedisStore` reconnects and runs `AUTH` on every command, has no TLS, and `Lyn::Cache.flush` is missing for it. |
| 39 | H | `Lyn::Mail.deliver_component` calls `project.render_fragment`, which doesn't exist, so it raises `NoMethodError`. |
| 40 | M | `SmtpDriver` sends only the HTML part when both `html:` and `text:` are given. It adds no `Date` or `Message-ID` header and doesn't wrap lines, so a long line can exceed SMTP's 1,000-character limit. |
| 41 | M | The `validate` rules `min:` and `max:` count characters for numeric strings (`"17"` with `min:18` fails as "at least 18 characters"). Unknown rule names are ignored. |

## Jobs, live updates, services

| # | Sev | Problem |
|---|---|---|
| 42 | H | A looping `lynr queue:work` reads the queue folder only at startup, so jobs the web server dispatches later are never picked up. |
| 43 | H | Live events and job state are per process, so `job.progress` from a separate worker never reaches browsers. The same applies to Sidekiq, `rails console` and Puma cluster mode for `LiveModel`. |
| 44 | M | `Queue.use_directory` drops jobs defined before it. A worker crash leaves a job "running" forever, and a retry doesn't reset its percent. |
| 45 | M | The cron matcher ignores names like `MON`, so such an expression never matches. It also ignores the step in `a-b/n`. |
| 46 | M | `Lyn::Service.call` lets network errors (`ECONNREFUSED`, timeouts) through unwrapped. |
| 47 | M | A function becomes an RPC only if a component in the same file calls it, so service-only functions need a dummy component. |
| 48 | M | Standalone `lynr serve` builds its own Config, so `Lyn.configure` in `bootstrap.rb` has no effect. `LYN_SPLIT_ROLE` is set only after bootstrap runs. |

## CLI and tooling

| # | Sev | Problem |
|---|---|---|
| 49 | M | `lynr check` reports only the first error, misses calls to undefined methods, and `--format=github` prints absolute paths. |
| 50 | L | `lynr new` doesn't create `.env`, `.gitignore`, `bootstrap.rb` or the `"bootstrap"` key in `lyn.json`. |
| 51 | L | `lynr check` in a Rails app without a `lyn.json` checks 0 files. `lyn.json` `"studio"` is never read, and `lynr cache` is not used at boot. |
| 52 | L | The LSP offers no completions for `live_notify`, `dispatch_job`, `job_progress` or `rate_limit`. |
