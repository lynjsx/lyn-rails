# Feedback #1: security hardening audit of lyn-rails

A security audit of the lyn-rails framework itself (the gem, its Rack app, Rails glue and browser runtime), not of
an app built with it. It covers commit `b8228ed` (v0.2.0) on 2026-12-16.

**How findings were checked.** Each finding below was reproduced with a probe script against the real classes
(`Lyn::Http::App`, `Lyn::Project`, the compiler) or, for the browser runtime, by running the compiled JavaScript in
Node. Findings marked *(code-read)* were traced through the code from end to end but not run. Nothing that could not
be confirmed is included.

Severity: **High**: an exploit or data loss that needs only a common app pattern or the default setup;
**Medium**: needs a specific app pattern, or is a documented security feature that doesn't work; **Low**:
hardening, robustness, or a doc error.

| # | Finding | Severity | Area |
|---|---|---|---|
| 1 | Studio answers any client and any website: no loopback, Host or cross-site check | High | Dev tools |
| 2 | SQL injection through `Lyn::Db` on an ActiveRecord MySQL connection | High | Database |
| 3 | `auth "ability"` is ignored on HTTP endpoints: any signed-in user passes | High | Auth |
| 4 | `auth "ability"` fails open for user objects without `can?` (an ActiveRecord `User`) | High | Auth |
| 5 | A known default signing secret is used when `LYN_APP_SECRET` is unset | High | Auth |
| 6 | Prototype pollution through compiled `h[a][b] = v`, and the runtime lacks Lyn PHP's guards | High | Browser runtime |
| 7 | `rate_limit` is bypassed with a forged `X-Forwarded-For`, and its buckets grow without bound | High | Auth |
| 8 | `auth` above a page component is silently not enforced | Medium | Auth |
| 9 | `javascript:` URLs pass through `href`/`src` (server and browser) and `navigate()` | Medium | XSS |
| 10 | Endpoints accept cross-site form posts (CSRF) | Medium | Endpoints |
| 11 | Every prop of an interactive component is shipped to the page whole | Medium | Components |
| 12 | Mail: header injection through subject/addresses, and no dot-stuffing (SMTP smuggling) | Medium | Mail |
| 13 | CR/LF in a header value splits the response (`Response.redirect`, DevServer) | Medium | HTTP |
| 14 | 500 responses return the exception message (SQL with bound values, paths, secrets) | Medium | HTTP |
| 15 | `Auth.session_middleware` raises on every request carrying the cookie | Medium | Auth |
| 16 | Service-mesh signatures can be replayed forever and are compared in variable time | Medium | Mesh |
| 17 | No request size limits; DevServer reads any `Content-Length` and has no timeouts | Medium | HTTP |
| 18 | Docs say Rails CSRF tokens are validated; they aren't, and RPC has no Origin check | Low | CSRF, docs |
| 19 | Other hardening gaps | Low | Various |

The full test suite (27 runs, 215 assertions) passes, so **none of these is caught by an existing test**.

> **Status after the fixes (2026-12-16, branch `security-hardening`, uncommitted).** All 19 findings are fixed, and
> each has a test in `test/security_hardening_test.rb` (32 tests). Run against the unfixed code from `main`, all 32
> fail. The suite went from 27 runs / 215 assertions to 59 runs / 405, all passing. One existing test changed:
> `test_lyn_studio_ui_apis_and_request_profiler` now sends `X-Lyn-Studio: 1` with its two Studio POSTs, as Studio's
> own UI always has.
>
> The taskboard example was also run on `lynr serve` and driven in headless Chromium: hydration, adding a task over
> RPC, filtering (which compiles to the new `rb.at`), deleting, and SPA navigation all work, with no console errors.
> RPC from a foreign `Origin` got 403, Studio with a foreign `Host` got 403, and an SSE client received the live
> event.
>
> **Found while fixing** (all fixed):
> - SSE never streamed. `Response.new` turned the `Enumerator` body into the string `"#<Enumerator…>"`, and once
>   that was fixed, `Queue.new` inside `module Lyn` resolved to `Lyn::Queue` (the job queue), not `Thread::Queue`,
>   and raised. `/_lyn/live?stream=1` now streams.
> - Ctrl-C on `lynr serve` raised `deadlock; recursive locking`: the signal trap closed the listening socket while
>   `accept` was using it. The trap now stops the server from another thread.
> - `Db::Connection#quote_ident` wrapped identifiers in double quotes, which MySQL reads as strings. When the
>   ActiveRecord adapter can, it now quotes identifiers itself.
>
> **Behaviour changes worth noting in release notes:** service signatures have a new format
> (`t=<unix>,v1=<hex>`), so both ends of a mesh must be upgraded together. `auth "ability"` now denies users that
> expose no `can?`, `abilities`, `role(s)` or `admin?`. `auth` above a page now applies. Props that browser code
> never reads are no longer in the page. `Auth.secret` raises in production when unset.

---

## 1. Studio answers any client and any website (High)

`Studio#handle` (`lib/lyn/studio.rb`) serves every request routed to `/_lyn/studio`. Studio is on whenever hot
reload is on: in `lynr serve` by default, and in every Rails app in development (`Railtie` sets
`hot_reload = Rails.env.development?`). It has none of the checks Lyn PHP's Studio got in feedback #3:

- **No loopback check.** `lynr serve --host 0.0.0.0`, a Docker port mapping, or `rails s -b 0.0.0.0` exposes it to
  the network. Probe: `REMOTE_ADDR=203.0.113.9` got `200` from `/api/overview` with the project's absolute root path,
  the redacted ENV (every `LYN_`/`RAILS_` value whose name doesn't look secret), all routes, RPC names and guards,
  and the request profiler.
- **No Host check (DNS rebinding).** `Host: attacker.example` was accepted, so a page on a rebinding domain can read
  all of the above from a developer's machine even on 127.0.0.1.
- **No cross-site check on POST.** `POST /api/live/notify` parses the body with `req.json` whatever the content type.
  A `text/plain` form or `fetch(..., {mode: 'no-cors'})` from any website published a forged event on any Live
  channel (probe: `200 {"ok":true,"event":{... "channel":"orders" ...}}`). Studio's own UI already sends
  `X-Lyn-Studio: 1`, but the server never checks it.

**Fix.** Studio answers only loopback clients without a forwarded-for header from elsewhere, only for a loopback
`Host` (or one listed in `config.studio_hosts`), and its POSTs need `X-Lyn-Studio: 1` and a same-origin request.
Responses get `x-frame-options: DENY` and `cache-control: no-store`.

## 2. SQL injection through `Lyn::Db` on an ActiveRecord MySQL connection (High)

`Db::Connection#exec_native` sends ActiveRecord adapters (`exec_query`) the SQL from `interpolate`, which quotes
strings with `quote_val`. `quote_val` only doubles single quotes. MySQL (and MariaDB) by default treat a backslash as
an escape, so `\'` ends the escape and the next `'` closes the string:

```
where("name", "\\' OR 1=1 -- ")  =>  SELECT * FROM users WHERE name = '\'' OR 1=1 -- '
```

The doc promises `Db.connect(native: ActiveRecord::Base.connection)` works with PG/MySQL. **Fix:** when the native
connection can `quote` (every ActiveRecord adapter can), values are quoted by the adapter. Strings with a NUL byte
are refused on the sqlite3 CLI path, which reads SQL as C strings. NaN and Infinity, which aren't SQL, are refused
on every path.

## 3. `auth "ability"` is ignored on HTTP endpoints (High)

`App#handle_endpoint` checks only `route.fn_def.auth && user.nil?`. The ability is never looked at: with
`auth "admin"` above `route "/api/admin/wipe"`, any signed-in user got `200` (probe 1). The endpoint's `rate_limit`
is ignored too. **Fix:** endpoints go through the same guard as RPC: auth, ability and rate limit.

## 4. `auth "ability"` fails open for user objects without `can?` (High)

`ServerRegistry#invoke_one` checks an ability only when the user `respond_to?(:can?)` or `is_a?(Hash)`. A user of
any other class passes every `auth "ability"` check. Devise/Warden's `current_user` is an ActiveRecord `User`, which
has no `can?` unless the app adds one, and the Rails middleware wires Warden automatically. Probe 2: a
`Struct.new(:name)` user called an `auth "admin"` RPC and got `{"ok":true,"result":"secret"}`. **Fix:** one
`Lyn::Auth.allowed?(user, ability)` used by RPC, endpoints and pages. It checks `can?`, then `abilities`/`role` (hash
keys or methods), then `admin?`, and **denies** when none of them grants the ability.

## 5. A known default signing secret (High)

`Auth.secret` falls back to the constant `"lyn-dev-secret-change-in-production"` when `LYN_APP_SECRET` is unset. An
app deployed without the variable signs sessions with a key everyone knows, so anyone can mint
`{"id":1,"role":"admin"}`. **Fix:** in production (`APP_ENV`/`RACK_ENV`/`RAILS_ENV`/`LYN_ENV` = `production`) a
missing secret raises. Elsewhere a random per-process secret is used, with a one-time warning.

## 6. Prototype pollution in compiled browser code (High)

`RbToJs` compiles `h[k]` to `(h?.[k] ?? null)` and `h[k] = v` to `(h[k] = v)`. Both reach inherited properties, so
`h[data["a"]][data["b"]] = data["c"]` with `a = "__proto__"` writes to `Object.prototype`. This was confirmed by
running the compiled code in Node: `({}).isAdmin === true` afterwards. Any key that comes from RPC results, `live()`
data or props can do this, and a polluted prototype turns innocent attribute maps into script gadgets (same class as
Lyn PHP feedback #3, finding 5).

The browser runtime (`runtime/lyn.js`, `nav.js`, `blocks.js`, `hmr.js`) is a copy of Lyn PHP's from **before**
feedback #3. It lacks the own-key guards in the reactive proxy, `setKey`, `for…in` over attribute maps, the
`javascript:` URL filter (#9), the `html={...}` island-marker guard, and nav's refusal to swap in a page from another
origin after a redirect.

**Fix:** index reads and writes compile to `__pe.rb.at` / `__pe.rb.aset`, which touch own keys only. `rb.dig` and
`rb.merge` become own-key too. The four runtime files are brought up to Lyn PHP's hardened versions, the server marks
`html={...}` content with `data-pe-html` as Lyn PHP does, and `runtime/dist` is rebuilt.

## 7. `rate_limit` bypassed with `X-Forwarded-For` (High)

`Request#remote_ip` returns the first `X-Forwarded-For` entry from whoever sent the request. Rate-limit buckets are
keyed on it, so a new header value per attempt resets the limit (probe 3: three calls with `rate_limit max: 2` all
`200`). The usual target is a login or password-reset RPC. Every distinct value also adds a bucket that is never
removed, so the same trick grows memory without bound.

**Fix:** `X-Forwarded-For` is honoured only when the peer is a trusted proxy (loopback/private by default,
`config.trusted_proxies` to change). The right-most untrusted hop is used, and in Rails
`action_dispatch.remote_ip` wins. Empty buckets are swept and the table is capped.

## 8. `auth` above a page component is silently not enforced (Medium)

The analyzer accepts `auth "admin"` above `def Index` (Studio shows the guard), but `App#handle_page` never checks
it. Probe 7: the page rendered with `200` for an anonymous user. **Fix:** pages run the same guard, answering 401 or
403, or redirecting to `config.login_path` when one is set.

## 9. `javascript:` URLs (Medium)

`RawHtml.attr("href", "javascript:alert(1)")` renders it unchanged (probe 13), and so does the browser runtime's
`applyAttr` and `__lyn.navigate()`. A link built from user data (`<a href={profile["website"]}>`) is stored XSS.
**Fix:** URL attributes (`href`, `src`, `action`, `formaction`, `poster`, `cite`, `xlink:href`) keep only
http(s)/mailto/tel/sms/blob/relative URLs and `data:image/…`; anything else becomes `about:blank`, on both sides.

## 10. Endpoints accept cross-site form posts (Medium)

RPC needs a JSON content type plus a custom header, which a cross-site form can't send. `route` endpoints have no
such requirement and parse `application/x-www-form-urlencoded` and multipart. A form on any site, submitted with the
victim's cookies, reached `update_profile` (probe 4: `200 {"name":"pwned"}` with `Origin: https://evil.example`).
**Fix:** unsafe methods on endpoints and RPC are refused with 403 when the browser says the request is cross-site
(`Sec-Fetch-Site: cross-site`, or an `Origin` whose host differs from `Host`). Origins in `config.allowed_origins`
are exempt, and clients that send neither header (curl, server-to-server) are unaffected.

## 11. Every prop of an interactive component is shipped to the page (Medium)

The compiled component serializes every JSON-safe parameter into the island's state script. Probe:
`<Card user={...} />` where `Card`'s browser code never reads `user` put
`{"user":{"name":"bob","password_hash":"pbkdf2$…","api_token":"sk_live_123"}}` into the HTML. **Fix:** only props
the browser code actually reads are serialized. The JS emitter records them, and the compiled Ruby consults that
list.

## 12. Mail header injection and SMTP smuggling (Medium)

`SmtpDriver#build_mime` writes `From`, `To` and `Subject` as given, so `subject: "Hi\r\nBcc: victim@evil.com"` adds
a recipient (probe 12). Addresses go into `MAIL FROM:<…>` / `RCPT TO:<…>` unchecked, so CR/LF injects SMTP
commands. The body is not dot-stuffed and bare line endings are not normalised: a line holding only `.` ends `DATA`
early, and what follows runs as SMTP commands. **Fix:** header values and addresses with CR, LF or NUL are refused,
addresses must look like `local@domain`, line endings are normalised to CRLF, and leading dots are doubled.

## 13. Response splitting through header values (Medium)

`Response` stores header values as given. A redirect to a user-supplied URL carrying `%0d%0a` produced
`location: "https://x\r\nSet-Cookie: a=b"` (probe 5), and `DevServer` writes headers verbatim onto the socket.
**Fix:** `Response` refuses header names that aren't tokens and strips CR, LF and NUL from values. `DevServer`
writes only sanitized headers.

## 14. 500 responses leak exception messages (Medium)

`App#route_request` answers any `StandardError` with `{"error": e.message}`, as does `DevServer`. Messages include
`Lyn::Db::Error`'s full interpolated SQL (bound values included), file paths and anything an app interpolates
(probe 6). **Fix:** outside hot-reload/dev mode the body says `"Internal Server Error"`. The message goes to
`config.error_logger` (stderr by default).

## 15. `Auth.session_middleware` crashes (Medium)

The documented `app.use(Lyn::Auth.session_middleware)` calls `req.user = …`, but `Request` has no `user=`. Every
request with a valid session cookie raises `NoMethodError` (probe 9), outside the app's error handling. Even with
the setter, nothing reads `req.user`: RPC, endpoints and pages only ask `config.auth_resolver`. **Fix:** `Request`
gets `user`/`user=`, and the user is `auth_resolver`'s answer or else `req.user`.

## 16. Service-mesh signatures (Medium)

`Service.call` signs only the body, so a captured call (`charge_invoice(42, 4900)`) can be replayed to the service
indefinitely. `verify_signature` compares with `==` (timing leak), and nothing verifies signatures unless the app
remembers to in an `rpc_guard`. **Fix:** signatures cover a timestamp (`X-Lyn-Service-Ts`) and are valid for 5
minutes. Comparison is constant-time. `config.service_secret` (default `LYN_SERVICE_SECRET`) makes the RPC endpoint
reject any request whose signature is invalid, and `config.require_service_signature = true` (set by
`lynr serve --split=<role>` when a secret exists) rejects unsigned RPC as well.

## 17. No request size limits (Medium)

`Request.new` reads the whole body into memory, and `DevServer` calls `sock.read(Content-Length)` for any length,
reads unlimited header lines of unlimited length, and has no read timeout (slowloris). One request with
`Content-Length: 50000000000` makes the dev server try to buffer it. *(code-read)* **Fix:** `config.max_body_bytes`
(default 16 MiB) answers 413 before the body is read, in `App#call` and `DevServer`. DevServer caps request lines
and headers (8 KiB per line, 100 headers) and times out idle reads after 15 seconds.

## 18. Rails CSRF claim and RPC Origin check (Low)

`docs/auth-and-middleware.md` and `docs/microservices.md` say the Rails middleware "validates Rails CSRF tokens".
It doesn't: with no `csrf_verifier`, any non-empty `X-CSRF-Token` is accepted. RPC is still protected in practice,
because its custom header and JSON content type need a CORS preflight that the app never grants. **Fix:** RPC also
gets the cross-site check from #10, and the docs now say exactly what is checked and show how to plug Rails'
verifier into `config.csrf_verifier`.

## 19. Other hardening gaps (Low)

- **Static files.** `try_static` serves dotfiles (`public/.env`, `public/.git/config`) and follows symlinks out of
  `public/`. Fix: dot segments other than `.well-known` are refused, and the real path must stay inside `public/`.
- **CSRF cookie.** `_lyn_csrf` is set without `HttpOnly` or `Secure`, and any cookie value is echoed into the page.
  Fix: `HttpOnly`, `Secure` on HTTPS, and values that aren't 32 hex characters are replaced.
- **Inline script escaping.** Island JSON only escapes `</`, and inline JS escapes only lowercase `</script`.
  Fix: island JSON escapes `<`, `>`, `&`, U+2028 and U+2029, and inline JS escapes `</script` in any case and `<!--`.
- **Uploads.** The client's `Content-Type` is trusted by `validate!(mimes:)`, and `File.basename` leaves `..\..\x`
  and control characters in Windows-style filenames. Fix: for types with a known signature (PNG, JPEG, GIF, WebP,
  PDF) the bytes must match, and filenames drop path parts after `\` as well as `/`, plus control characters.
- **Live.** One request can name any number of channels, and SSE streams are unlimited. Fix: at most 64 channels per
  request and 256 concurrent streams (503 beyond).
- **Security headers.** HTML pages get only `nosniff`. Fix: `x-frame-options: SAMEORIGIN` and
  `referrer-policy: strict-origin-when-cross-origin` by default (`config.security_headers` to change).

## Checked and found sound

`Storage::LocalDisk` rejects traversal, and static files reject `..`. RPC can call only functions registered from
event handlers, and batches are capped. `LiveHub` denies channels without a guard. Cache and queue persistence use
JSON, never `Marshal`. Password and session-signature comparisons are constant-time. Query-builder identifiers and
operators are allow-listed.
