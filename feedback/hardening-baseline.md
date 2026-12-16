# Cross-port hardening baseline (H-01..H-35) for lyn-rails

The baseline is the set of security fixes that landed in at least one Lyn port (PHP, Java, Rails, Python, Perl,
Go). This file checks lyn-rails against every item, on branch `common-hardening` (from `main` at `0065fe7`),
2026-12-16. Feedback #1 had already fixed the items marked Met below. Security items from feedback #2 were folded in
where they matched a baseline item.

**Result:** 8 Met, 25 Gap (all fixed), 2 N/A. Each fix has a regression test in `test/common_hardening_test.rb`
(28 tests, 169 assertions). Run against the code from `main`, all 28 fail. The full suite went from 105 runs /
1,894 assertions to 133 runs / 2,061 assertions, all passing (`rake test`). Three existing tests were updated for
the new formats (service signature, admin session token, a redirect to user input).

| Item | Before | What changed | Test (`test/common_hardening_test.rb`) |
|---|---|---|---|
| H-01 Dev tools | Gap | `/_lyn/hmr` now runs Studio's loopback, Host and forwarded-for checks (`http/app.rb`, `studio.rb`). `Config#studio_enabled?` is false in production whatever is set (`config.rb`). The auto-mounted Admin console no longer has its loopback-only dev mode in production (`http/app.rb`). | `test_h01_studio_and_hmr_are_dev_and_loopback_only`, `test_h01_admin_is_not_loopback_open_in_production` |
| H-02 Production / error pages | Gap | `lynr serve` defaulted to hot reload, which turned on error details and Studio, even with `LYN_ENV=production`. It's now off in production unless `--hot` is passed (`cli.rb`). `Config#debug?` is false in production (`config.rb`). Production detection is `Lyn::Config.production?` (`LYN_ENV`, `APP_ENV`, `RAILS_ENV` or `RACK_ENV`). | `test_h02_error_details_hidden_in_production_even_with_hot_reload` |
| H-03 Signing secret | Gap | Production already refused a missing secret. It now also refuses one shorter than 32 bytes (`auth.rb`). Dev keeps a random per-process key. | `test_h03_short_secret_refused_in_production` |
| H-04 Health endpoint versions | N/A | There's no health endpoint. Versions show only in Studio (loopback only) and to signed-in Admin users. | none |
| H-05 Security headers | Gap | `cross-origin-opener-policy: same-origin` added to the defaults. New `config.hsts` (off by default) is sent on HTTPS requests only (`config.rb`, `http/app.rb`). nosniff, SAMEORIGIN and Referrer-Policy were already there. | `test_h05_coop_and_opt_in_hsts` |
| H-06 Size limits | Gap | `max_body_bytes` drops from 16 MiB to 10 MiB. New `max_json_bytes` (1 MiB) covers RPC and JSON bodies, checked on `Content-Length` before reading (`http/app.rb`). JSON nesting is capped at 64 and multipart at 256 parts, giving 413 (`http/request.rb`). | `test_h06_json_body_limit_depth_and_multipart_parts` |
| H-07 CSRF | Met | Feedback #1 #10/#18: cross-site `Sec-Fetch-Site` / `Origin` refused on RPC and unsafe endpoint methods. | (security_hardening_test #10) |
| H-08 Header splitting | Met | Feedback #1 #12/#13: `Response` strips CR, LF and NUL. Mail refuses them. | (security_hardening_test #12, #13) |
| H-09 Open redirects | Gap | `Response.redirect` and `Page.redirect` raise `ArgumentError` for another site (`https://…`, `//host`, `/\host`, `javascript:`) unless `allow_external: true` (`http/response.rb`, `runtime/page.rb`). `Page.redirect(nil/"")` is a no-op (feedback #2 #18). `//host/path` already didn't route as `/path`. | `test_h09_redirects_stay_on_site_unless_allowed` |
| H-10 Static files | Met | Feedback #1 #19: dotfiles, `..`, NUL, backslash and symlinks out of `public/` are refused. Paths aren't decoded, so `%2e%2e` names a literal file. | (security_hardening_test #19) |
| H-11 Session cookies | Gap | Admin cookie: purpose-bound token, `Max-Age` 8 h (token was 24 h), `Secure` in production as well as on HTTPS. Logout revokes the token on the server (`Auth.revoke_token`, kept in `Lyn::Cache`). A session from the users table / `users_provider` is looked up again on each request, so a deleted user or changed role applies at once (`admin_panel.rb`, `auth.rb`). `config.auth_resolver` returning nil now means signed out, with no fallback to a stale `req.user` (`http/app.rb`, feedback #2 #2). | `test_h11_logout_revokes_tokens_on_the_server`, `test_h11_admin_cookie_secure_in_production_and_session_follows_the_db`, `test_h11_auth_resolver_answer_is_final` |
| H-12 Client IP | Met | Feedback #1 #7: `X-Forwarded-For` is trusted only from `config.trusted_proxies`. In Rails, `action_dispatch.remote_ip`. | (security_hardening_test #7) |
| H-13 Guards fail closed | Gap | Guards already failed closed on pages, RPC and endpoints. Fixed: `config.rpc_guard` / `auth_resolver` set after `Project.new` were ignored (feedback #2 #3); the registry now reads them on every call (`server_registry.rb`, `project.rb`). `ContextStore` policies (`server_only`, `guard`, `allow`) were never enforced (feedback #2 #5); islands now get `nil` instead (`context_store.rb`, `ruby_emitter.rb`). | `test_h13_rpc_guard_set_after_project_build_applies`, `test_h13_context_policies_keep_values_on_the_server` |
| H-14 Rate limiting | Gap (minor) | It was already on when declared, keyed on the trusted IP, with bounded buckets. 429 now sends `Retry-After` (`http/app.rb`). | `test_h14_rate_limit_sends_retry_after` |
| H-15 Passwords | Gap | PBKDF2-SHA256 at 600,000 iterations (was 100,000). A stored iteration count outside 10k..10M is refused rather than run. New `Auth.needs_rehash?`, and Admin login upgrades old hashes. The dummy hash for unknown users was 10k iterations, so they answered faster (a timing leak); it now costs the same as a real hash. `LYN_ADMIN_PASSWORD` is compared through digests (`auth.rb`, `admin_panel.rb`). | `test_h15_password_hashing_parameters` (+ rehash in the H-11 DB test) |
| H-16 Constant time / CSPRNG | Met | `secure_compare` is used for signatures, tokens and passwords. All randomness is `SecureRandom`. | none |
| H-17 Token purpose | Gap | New `Auth.sign_token(data, purpose:, ttl:)` / `verify_token(token, purpose:)` with `_pur`, `_exp` and `_jti` claims. `encode_session` / `decode_session` are purpose `"session"`. The admin cookie has its own purpose (`auth.rb`, feedback #2 #1). | `test_h17_tokens_are_bound_to_a_purpose` |
| H-18 Service mesh | Gap | The signature now covers `t.nonce.METHOD.path.body`, and each nonce is accepted once within the 5-minute window (bounded cache) (`service.rb`). `config.service_secret` reads `LYN_SERVICE_SECRET` when used, so a secret loaded in bootstrap counts (feedback #2 #4). `lynr serve --split=<role>` refuses to start in production without a secret (`cli.rb`). | `test_h18_service_signatures_are_single_use_and_bound_to_the_path`, `test_h18_service_secret_read_lazily_and_split_node_refuses_without_one` |
| H-19 Live channels | Met | Channels deny unless an authorizer allows. No channel list means no events. Job channels (`job:<id>`, `jobs`) are deny-by-default too. | none |
| H-20 OAuth | N/A | Lyn only builds the authorize URL and PKCE pair. Callback, email linking and state storage are app code (the docs example keeps state in an HttpOnly cookie). | none |
| H-21 Mass assignment | Gap | `Db::Model.create` / `update_by_id` wrote every key given. Models must now declare `fillable :a, :b` or `guarded :role` (bare `guarded` accepts all); otherwise these raise `Db::Error`. Names are compared as SQL reads them, case-folded (`" ROLE"`, `"ro-le"` → `role`) (`db.rb`). Dynamic method access from input: RPC and Admin only call registered names (Met). | `test_h21_model_mass_assignment_is_closed_by_default` |
| H-22 SQL | Gap | Identifiers were already allow-listed and values bound. Fixed: `where(col, nil)` gave `= NULL` and now gives `IS NULL` / `IS NOT NULL`; an unknown operator became `=` and now raises (feedback #2 #33). `transaction` was a no-op on the sqlite3 CLI. It now collects the block's writes and runs one `BEGIN IMMEDIATE … COMMIT` script with `-bail`; reads inside the block raise. Migrations run in a transaction, so a failed one leaves nothing (`db.rb`, feedback #2 #32 in part). | `test_h22_null_operators_and_sqlite_transactions` |
| H-23 Validation | Gap | With `integer` / `numeric` (or a numeric value), `min` / `max` compare the number (`"999"` fails `max:10`). Unknown rules raise `ArgumentError`. `numeric`, `boolean`, `array`, `nullable` and `sometimes` were added (`runtime/helpers.rb`, feedback #2 #41). | `test_h23_numeric_rules_and_unknown_rules` |
| H-24 RPC arguments | Gap | Undeclared keyword or named arguments, and too many positional ones, now get 400. Before, they reached a `**opts` or raised a 500 (`server_registry.rb`). Props are already shipped only when browser code reads them (feedback #1 #11). Ruby has no declared types, so type coercion is N/A (endpoints already coerce by default value). | `test_h24_undeclared_rpc_arguments_are_refused` |
| H-25 URL / script attributes | Gap | `onclick={expr}` and `srcdoc={expr}` were rendered from data. They are now dropped on the server (`RawHtml.attr`) and never compiled into reactive or client-rendered markup (`ruby_emitter.rb`, `rb_to_js.rb`). `srcset` candidates are checked. `data:` is allowed only as a non-SVG image on `src` / `poster` / `srcset` (`runtime/raw_html.rb`). The browser side needs phpeir (see open items). | `test_h25_script_attributes_srcset_and_data_urls` |
| H-26 Prototype pollution | Met | Feedback #1 #6: `rb.at` / `rb.aset` use own keys only, and the runtime has the phpeir guards. | (security_hardening_test #6) |
| H-27 Island JSON | Gap | Escaping of `< > & U+2028 U+2029` was Met. Invalid UTF-8 in state or text gave a 500. It is now scrubbed to U+FFFD (`component_context.rb`, `raw_html.rb`, `project.rb`). | `test_h27_invalid_utf8_in_state_does_not_500` |
| H-28 SMTP | Gap | `SmtpDriver` gains `tls: :starttls / :ssl` (certificate and host name verified unless `verify: false`), AUTH PLAIN only over TLS (raises otherwise), no fallback when STARTTLS isn't offered, connect and read timeouts, and quoted / RFC 2047 display names (`mail.rb`, feedback #2 #6). CR/LF refusal, dot-stuffing and CRLF normalisation were already there. | `test_h28_smtp_needs_tls_for_auth_and_never_downgrades` |
| H-29 Uploads | Gap | New `detected_type` / `safe_extension` (from the bytes; `bin` if unknown) and `store(disk, dir)`, which names files `<random>.<safe_extension>`. `validate!(extensions:)` now also checks the content for png/jpg/gif/webp/pdf names. Filenames lose leading dots (`http/uploaded_file.rb`). | `test_h29_upload_extension_from_content` |
| H-30 Storage | Gap | `LocalDisk` refuses a path that leaves the root through a symlink, and NUL in keys. `Cache::FileStore` and the `Queue` storage dir are now created 0700, with 0600 files (`storage.rb`, `cache.rb`, `queue.rb`). S3 signed URLs already expired. | `test_h30_storage_symlinks_and_file_modes` |
| H-31 Outbound HTTP | Gap | S3 requests set open/read/write timeouts (default 30 s). Keys with `.` / `..` segments raise (path-style endpoints would leave the bucket). Redis connects with a timeout. TLS verification was already the `Net::HTTP` default (`storage.rb`, `cache.rb`). | `test_h31_s3_keys_cannot_leave_the_bucket` |
| H-32 SECURITY.md | Gap | Added: private reporting via GitHub advisories, supported versions, scope. | `test_h32_to_h34_repo_hygiene` |
| H-33 Dependabot | Gap | `.github/dependabot.yml`: bundler and npm, weekly. There's no `.github/workflows`, so no github-actions entry. | same |
| H-34 .gitignore | Gap | Added `.env`, `.env.*`, `*.pem`, `*.key`, `*.p12`, `*.db`, `storage/` and `coverage/`. | same |
| H-35 Dependency audit | Met | `bundle-audit check --update` (bundler-audit 0.9.3, advisory DB of 2026-12-13): no vulnerabilities. The gem has zero runtime dependencies. `npm audit --omit=dev` and `npm audit`: 0 vulnerabilities. | n/a |

Docs updated to match: `docs/auth-and-middleware.md`, `database.md`, `endpoints.md`, `mail.md`,
`microservices.md`, `pages.md`, `context.md`, `uploads-and-storage.md`, `llms.txt`. Feedback #2 now has a status
note.

## Upgrade notes

- **Sessions sign in again once.** Tokens now carry a purpose. Session and admin cookies made before this change
  have none and are refused. The admin session lasts 8 hours (was 24).
- **Service mesh: upgrade both ends together.** Signature format is `t=…,n=…,v1=…` over method, path and body.
  Manual checks need `verify_signature(body, sig, secret, method:, path:)` matching the caller's `sign(…, method:,
  path:)`. A production `--split` node without `LYN_SERVICE_SECRET` won't start.
- **Redirects to other sites need `allow_external: true`** (`Response.redirect`, `Page.redirect`), for example OAuth
  provider URLs.
- **`Lyn::Db::Model` needs `fillable` or `guarded`** before `create` / `update_by_id`.
- **`validate`:** unknown rule names raise `ArgumentError`. With `integer` / `numeric`, `min` / `max` compare
  values, not lengths.
- **RPC:** undeclared keyword/named arguments and extra positional arguments get 400.
- **Limits:** `max_body_bytes` is 10 MiB (was 16). JSON / RPC bodies are capped at 1 MiB (`config.max_json_bytes`),
  JSON depth at 64, multipart at 256 parts.
- **`config.auth_resolver` is authoritative:** nil means signed out, with no fallback to `req.user` or the admin
  cookie.
- **Passwords:** new hashes use 600k iterations. Hashes with fewer than 10,000 or more than 10,000,000 iterations no
  longer verify. Use `Auth.needs_rehash?` to upgrade at login.
- **Production:** `lynr serve` no longer hot-reloads by default (`--hot` to force). Studio and error details are
  off in production whatever is configured. `LYN_APP_SECRET` must be at least 32 bytes.
- **sqlite3 CLI `transaction`:** reads inside the block raise `Db::Error`, and `insert` inside returns `true`
  instead of the new id. `where(col, nil)` is now `IS NULL`. Unknown operators raise.
- **HTML:** `on*={expr}` and `srcdoc={expr}` are dropped. `data:` URLs work only as images on `src` / `srcset` /
  `poster`, and never as SVG.
- **`cross-origin-opener-policy: same-origin`** is a new default header. Pages that need `window.opener` across
  origins (some OAuth popups) can override it in `config.security_headers`.
- **Uploads:** filenames lose leading dots. `validate!(extensions: %w[png])` now also requires PNG bytes.
- **SMTP:** protocol errors are `SmtpDriver::SmtpError` (still a `RuntimeError`). `username:` needs `tls:`.
- **Context policies are enforced:** a `server_only` / `guard` / `allow` context reaches the browser as `nil`.
- **Token revocation** lives in `Lyn::Cache`. With several processes, configure a shared store (FileStore or Redis).

## Left open

- **Browser runtime (needs phpeir runtime sync).** `runtime/lyn.js` is a shared copy and was not edited. Its
  `URL_ATTRS` lacks `srcset`. `applyAttr` doesn't refuse `on*` / `srcdoc`. `safeUrl` allows `data:image/*`
  (including `image/svg+xml`) on every URL attribute, `href` included. From `.lynr` code the compiler no longer
  emits reactive `on*` / `srcdoc`, so only `srcset` and `data:` on `href` are reachable from the browser. No
  Rails-only runtime change was needed, so `runtime/rb.js` and `runtime/dist` are unchanged.
- **Rate-limit counters are per process** (feedback #2 #7). Memory is bounded and the key is the trusted IP, but
  N processes allow N× the limit. A shared store would need `Lyn::Cache` wiring.
- **Rails CSRF token (`<meta name="csrf-token">`) is not verified by default** (feedback #2 #9). H-07 is met by the
  Origin / Sec-Fetch-Site checks plus `X-Lyn-Rpc`. `config.csrf_verifier` plugs in Rails' check.
- **LocalDisk upload files keep the process umask.** They usually sit under `public/` and must stay readable by the
  web server, so 0600 there would break serving.
- **SQLite busy timeout** (rest of feedback #2 #32) and the other non-security feedback #2 bugs are unchanged.
