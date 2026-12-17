# Hardening round 2 (H-36..H-53)

Second security round, after [`hardening-baseline.md`](hardening-baseline.md). Tests are in
`test/hardening_round2_test.rb`, named after the item. Each fix's test was also run on the code before it, and fails there. Four
tests only keep what already held: `test_h45_documented_guards_still_compile`, `test_h45_console_calls_run_…`,
`test_h53_console_sessions_follow_…` and `test_h38_one_recipient_…`.

| Item | Finding in v0.4.1 | Fix | Test |
| --- | --- | --- | --- |
| H-36 Cost | One RPC or form body with a 1 MB number held Ruby's global lock for 3.6 s. | Numbers over 400 digits are refused in JSON and stay text in forms; `validate` refuses them (`http/request.rb`, `http/app.rb`, `runtime/helpers.rb`). | `test_h36_huge_numbers_…` |
| H-36 Replies | A Redis or SMTP server that stopped mid-reply held the thread without limit; reply sizes had no cap. | Timeouts on every read and write, caps on size, lines and depth (`cache.rb`, `mail.rb`). | `test_h36_redis_and_smtp_…` |
| H-36 Disk | `FileStore` deleted an expired entry only when its key was read again. | Expired files are removed as the store is written to (`cache.rb`). | `test_h36_expired_cache_files_…` |
| H-37 Slow clients | A client that sent half a line and stopped kept its thread for ever. | One 15 s deadline for the whole head, one for the body, 30 s per write (`http/dev_server.rb`). | `test_h37_a_client_that_stops_…` |
| H-37 Connections | Too many open connections raised `EMFILE` in the accept loop and ended the server. | The loop goes on, and connections are capped (503). | `test_h37_running_out_…` |
| H-37 Ambiguous requests | `Transfer-Encoding`, duplicate or invalid `Content-Length`, duplicate `Host`, `Host :`, folded lines and NUL were accepted. | 501 for `Transfer-Encoding`, 400 for the rest. | `test_h37_ambiguous_…` |
| H-37 Client IP | `X_Forwarded_For` replaced the `X-Forwarded-For` a proxy had set, and with it the client IP that rate limits use. | Header names with `_` are dropped, as nginx does. | `test_h37_underscore_…` |
| H-37 Live streams | A client that hung up before the body was read used up a stream slot for good: 256 such requests ended live streams for everyone. One address could also hold them all, and a slow reader's queue grew without end. | The slot comes back on `close`, 64 streams per address, slow readers are disconnected (`http/app.rb`, `runtime/live_hub.rb`). | `test_h37_abandoned_…`, `…_one_address_…`, `…_slow_live_client_…` |
| H-38 Bad text | A cookie with bad %-encoding (which a sibling subdomain can set) made every page a 500. So did such paths, form bodies and URL attributes. | The cookie is kept as it is, paths get 400 / 404, forms 400, attributes U+FFFD. | `test_h38_…` |
| H-39 Caching | Pages of signed-in visitors, pages with a CSRF cookie and RPC answers had no `Cache-Control`; live ones lacked `private`. | `private, no-cache` by default for those, `no-store` for RPC. An app's own header wins. | `test_h39_…` |
| H-40 Logs | Line breaks and escape sequences from a request went into the log as they were. | Control characters are escaped, and extra lines of a message are marked (`config.rb`, `mail.rb`). | `test_h40_requests_cannot_forge_…` |
| H-40 Values | sqlite3 errors held the SQL with its values (password hashes, tokens). Job errors went to browsers in production. Studio showed passwords inside URLs. | SQL is shown with `?`; browsers get a general job message; URL passwords are masked (`db.rb`, `queue.rb`, `studio.rb`). | `test_h40_database_…`, `…_job_errors_…`, `…_studio_…` |
| H-42 Options | A database file name starting with `-` was read as a sqlite3 option. | Passed as `./-…`. | `test_h42_…` |
| H-43 Files | `lynr new` in an existing app replaced its files. `LocalDisk` wrote outside its root through a dangling symlink. | Existing files are kept; such links are refused (`cli.rb`, `storage.rb`). | `test_h43_…` |
| H-44 CSV | Exported cells could be formulas. | They get a leading `'`; plain numbers don't. | `test_h44_…` |
| **H-45 Entry** | With `LYN_ADMIN_PASSWORD` (or a users table) and no `ability:`, **any signed-in user of the app** was let into the Admin Console, could run its actions and create roles with `*`. | Without `ability:` / `guard:` / `authenticate:` only administrators enter (`admin_panel.rb`). | `test_h45_an_app_user_…`, `…_ordinary_account_…` |
| **H-45 RBAC** | Whoever could enter the console could edit roles, so a limited admin could give their own role `*`. | RBAC needs an administrator or `admin.rbac`; with the latter nobody can grant, change or assign more than they hold. | `test_h45_a_limited_admin_…` |
| H-45 Logins | Limits were per address only (each address of an IPv6 network counted apart), and the counters could grow past their cap. | Also per account, IPv6 per `/64`, bounded. | `test_h45_logins_…`, `…_login_counters_…` |
| H-45 Rebinding | A website whose domain resolves to 127.0.0.1 could use the development quick sign-in from the developer's browser. | `Host` must be a local name. | `test_h45_quick_dev_login_…` |
| H-45 Cache | Effective permissions were cached by user id and role, without the permissions on the user object: a narrower token of the same user got the wider result. | They are part of the key (`permissions.rb`). | `test_h45_permission_cache_…` |
| **H-45 Ignored guards** | A guard the compiler couldn't read was dropped without a word. With a statement between `auth "admin"` and its `def`, the function was **public**; so it was with `permission "x", enforce: FLAG`. `auth ADMIN` (a constant), `auth ability: "admin"` or a second `auth` let in any signed-in user. `rate_limit` with a constant fell back to 60 per minute. | Compile errors, also in `lynr check` (`compiler/analyzer.rb`). | `test_h45_guards_that_would_be_ignored_…` |
| **H-45 Guards without effect** | `auth` above a `Layout`, or above a component that isn't the page itself, did nothing, also in Rails views. A guard on a function only called while rendering never ran. | A layout's `auth` covers its pages; components are hidden, with the user from Rails where Rails renders them. Guards that can't run are compile errors. | `test_h45_auth_above_…` (2), `…_never_run_…`, `…_every_guard_refuses_on_every_target` |
| **H-45 Grants** | `Permissions.grant` held for the whole process: called for one visitor in a middleware, it granted everyone. | It holds for the request, or the thread (`permissions.rb`). | `test_h45_a_permission_granted_…` |
| H-45 RPC guard | `config.rpc_guard` didn't see calls made through the Admin Console. | It does (`server_registry.rb`, `admin_panel.rb`). | `test_h45_the_global_rpc_guard_…` |
| H-45 Startup login | On a server that answers requests on its main thread, `Auth.login` at startup signed in every visitor. | Ignored in production. | `test_h45_a_login_at_startup_…` |
| H-47 Queue | Several workers on one folder ran the same job (236 runs of 60 jobs in one measurement), and a running worker never saw later jobs. | Jobs are taken under a lock and the folder is re-read (`queue.rb`). | `test_h47_a_job_…`, `…_running_worker_…` |
| H-47 Transactions | With the built-in driver, a write from another request during a transaction joined it, and was lost if it rolled back. | Transaction state is per thread; a write waits 5 s for a lock (`db.rb`). | `test_h47_a_transaction_…` |
| H-47 Shared counters | `FileStore#increment` lost counts; rate limits and service nonces held per process only. | Locked, atomic writes, new `Cache.add`; with a shared store both hold across processes (`cache.rb`, `service.rb`, `server_registry.rb`). | `test_h47_file_store_…`, `…_rate_limits_…` |
| **H-48 Bundle** | Every helper simple enough to run in a browser was sent to it, also those only server code calls, with any key written in them. So was a function with `rate_limit` used in markup, whose limit then didn't run. | Only helpers that browser code reaches are sent, and none with a guard (`compiler/js_emitter.rb`, `analyzer.rb`). | `test_h48_…` (2) |
| H-49 RPC | Malformed batch items gave 500, after the items before them had run. `1e999` became `Infinity`. | The whole payload is checked first (400). | `test_h49_…` |
| H-52 CI and gem | Actions pinned to tags only; dotfiles under `lib/` or `docs/` would be packaged; a file name could add a workflow command to `lynr check --format github`. | Pinned to commits, `persist-credentials: false`, no dotfiles, escaped annotations. | `test_h52_…` |
| **H-53 Thread** | `Lyn::Auth.login` in a middleware, page or Rails controller left the user on the server thread: **the next visitor on that thread was signed in as them**. | Each request puts the thread's user back (`http/app.rb`, `rails/controller_concern.rb`). | `test_h53_a_login_…` (2) |
| H-53 Password change | Console sessions went on for up to 8 hours after a password change. | The session carries a keyed fingerprint of the stored password. | `test_h53_changing_…` |
| H-48 Browser runtime | A form in `html={...}` content with a control named like a DOM property (`<input name="getAttribute">`) stopped every island of the page. `<object data="javascript:...">` kept its URL. An element with the id `__lynZ` became the store of `z_index`. | Ported from lyn-php (`runtime/*.js`, `raw_html.rb`). Its other fixes there, for pages swapped in while navigating and for clicks inside rows, came along but can't be reached here: pages are always loaded whole, and rows have their own listeners. | `test_browser_runtime_html_content_…` |

Checked and found sound:

- H-36: the multipart, boundary, cookie and email patterns are linear.
- H-36, measured up to 6 MB: multipart (also with a 1.6 MB boundary), form fields, cookies, `srcset` and the `email` rule grow
  in line with the input. `validate` has no rule that takes a regular expression.
- H-38: a mail recipient is one address; `"a@x, b@y"` is refused.
- H-45: console calls run the function's own `auth`, `permission` and `rate_limit`. There is no impersonation, in Studio or
  elsewhere; the console's quick sign-in is for development on the same machine.
- H-53: a console session ends when the account is deleted, and loses access when it is demoted.
- Webhooks, `traceparent` and functions assigned to a remote service don't exist in this port (`Lyn::Service.call` is an
  ordinary call your code makes).
- H-41: no Marshal, YAML or eval on cache, queue, session or request data.
- H-42: child processes are started without a shell.
- H-46: no CORS headers are sent at all.
- H-48: tag and attribute names are static (no spreads), and `<script>`, `<style>`, `<title>` and `<textarea>` can't be
  closed from a value.
- H-50: compiled code is never loaded back from disk.
- H-51: no absolute URL is built from `Host`.
- H-43 component bundles don't apply: this port has no UI kit.

## Upgrade notes

**Admin Console**

- Without `ability:`, `guard:` or `authenticate:`, only administrators get in: the env password, an admin role (`admin`,
  `super`, `superadmin`, `super_admin`, `owner`), or `can?("admin")`. To let others in, set `ability:`.
- The Access Control tab needs an administrator or the new `admin.rbac` permission. Holders of `admin.rbac` can't grant
  or touch what they don't hold themselves.
- Everyone signs in to the console once more. A password change ends its sessions.
- Logins are limited to 30 per account in 5 minutes, besides 10 per address in a minute.
- In development, the console without login and the quick sign-in need a local host name. Add others to `allowed_hosts`.

**Requests**

- RPC: `args` must be an array or object. Malformed calls get 400, and a batch with one runs nothing.
- JSON with a number over 400 digits, `1e999` or invalid UTF-8 gets 400. Invalid paths get 400 or 404.
- `lynr serve` answers 501 to `Transfer-Encoding: chunked`, 400 to ambiguous headers, drops header names with `_`, and
  serves at most 1024 connections at once (fewer with a low file descriptor limit).
- Responses to signed-in visitors, or with a cookie, get `cache-control: private, no-cache` unless the app sets its own.
- At most 64 live streams per client address. Behind a proxy that isn't in `trusted_proxies`, all visitors count as one.
- IPv6 clients are rate-limited by `/64` network.

**Guards**

- New compile errors, for guards that did nothing until now. Run `lynr check`, and look at each function and page it names: it was
  not protected. They are: a guard not directly above its `def`, given twice, with a constant or calculation as value, or with
  an unknown option; a guard on a function only your own code calls; `rate_limit` above a component that isn't a page; `admin`
  above a component.
- `auth` above a `Layout` guards all its pages, a login page inside it included. `auth` above a component inside a page hides it.
- In Rails, `auth` and `permission` above components also work with `lyn(...)` and `render_lyn`. The user comes from
  `auth_resolver`, Warden or the controller's `current_user`. Without any of these, such components stay hidden.
- `Permissions.grant` holds for the current request or thread. For rules that apply to everyone, use `resolve_using`.
- `config.rpc_guard` also runs for Admin Console calls, with the arguments as a Hash.
- In production, `Auth.login` outside a request has no effect on requests. A Rack middleware before Lyn can use `Auth.with_user`.

**Data and jobs**

- With `FileStore` or `RedisStore`, `rate_limit`, console logins and service nonces are also counted there. If the store
  can't be reached, signed service calls are refused; rate limits fall back to the count per process.
- Built-in database driver: writes from threads started inside a `transaction` block no longer join it. Error messages
  show `?` in place of values.
- In production, browsers see only that a job failed. The error is in `Lyn::Queue.failed_jobs`.
- `LocalDisk` refuses dangling symlinks.

**Compiler, CLI and logs**

- `__pe.fn` holds only the helpers browser code uses. Handwritten JavaScript that called another one no longer finds it.
- `lynr new` keeps existing files. Control characters in logs appear as `\x1B`.

## Left open

- **Guards check calls from outside.** A guarded function that a public page calls while rendering shows its result to everyone, as
  in the other ports: guard the page too. This is now documented.
- **An open live stream** keeps its rights until it ends, at most 25 seconds after sign-out or a lost permission.
- **Markup under `<div permission="…">` that the browser renders** is in the page's JavaScript, where anyone can read it. Load
  secrets through a guarded function.
- **`Reply-To` and other address headers** may hold several addresses: validate a visitor's address with the `email` rule.
- **Expressions inside `<script>`** are HTML-escaped, which is safe against closing the tag but isn't JavaScript
  escaping: don't put visitors' text there.
- **The per-account login limit** lets someone who knows an admin's login name keep that account from signing in, for as
  long as they go on. Existing sessions aren't affected.
- **`authenticate:` sessions** can't be ended by a password change, since Lyn doesn't see those passwords. They last 8 hours.
- **App sessions** (`Lyn::Auth` tokens) aren't tied to the password either: revoke them when it changes.
- **`lynr serve` has no connection limit per address.** Use a reverse proxy in front of it in public.
- **`RedisStore#increment`** sends `INCRBY` and `EXPIRE` as two commands. If the process dies between them, a counter stays.
- **Not tested against a real Redis:** the new `RedisStore#add` (`SET … NX EX`) and the shared limits on Redis. The tests use
  `FileStore`, and fake servers for the timeouts and caps.
- **A job whose worker dies** stays `running` (documented, not a security matter).
- **Rails' CSRF token** still isn't checked by default (see round 1); Origin / Sec-Fetch-Site checks apply.
- **`LocalDisk` files** keep the process umask (see round 1).

The browser runtime items round 1 left open (`srcset`, `data:` on `href`) have been fixed since in the shared runtime.
