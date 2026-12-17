# Auth, Signed Sessions, CSRF & OAuth 2.0

`Lyn::Auth` gives you the building blocks to sign users in and keep attackers out, using only Ruby's standard
library (`OpenSSL`, no gems):

- password hashing (PBKDF2-HMAC-SHA256),
- signed session cookies (HMAC-SHA256, with an expiry time),
- the `auth`, `permission` and `rate_limit` guards for pages, server functions, components and endpoints,
- Granular RBAC Permission Objects, Roles, and User Groups (`Lyn::Permissions`),
- protection against cross-site requests (CSRF),
- helpers for "Sign in with Google / GitHub" (OAuth 2.0 with PKCE).

This guide builds a real sign-up / login / logout flow step by step, then protects pages, server functions and
endpoints with it. If you haven't written an endpoint yet, read [endpoints](endpoints.md) first: login and logout
are endpoints.

Contents:

- [Words you will meet](#words-you-will-meet)
- [How the pieces fit together](#how-the-pieces-fit-together)
- [Step 1: Set the app secret](#step-1-set-the-app-secret)
- [Step 2: Turn on sessions (`server.rb`)](#step-2-turn-on-sessions-serverrb)
- [Password Hashing (PBKDF2-HMAC-SHA256)](#password-hashing-pbkdf2-hmac-sha256)
- [Signed Stateless Session Cookies](#signed-stateless-session-cookies)
- [Use case: sign up, log in, log out](#use-case-sign-up-log-in-log-out)
- [Declarative `auth` & `rate_limit` Guards](#declarative-auth--rate_limit-guards)
- [Granular RBAC: Permission Objects, Roles & User Groups](#granular-rbac-permission-objects-roles--user-groups)
- [Rate limiting](#rate-limiting)
- [Cross-Site Request Protection](#cross-site-request-protection) and [CSRF Helpers](#csrf-helpers)
- [OAuth 2.0 PKCE (Google / GitHub / Auth0)](#oauth-20-pkce-google--github--auth0)
- [Middleware for auth](#middleware-for-auth)
- [Security Settings (`Lyn::Config`)](#security-settings-lynconfig)
- [Production checklist](#production-checklist), [Common mistakes](#common-mistakes), [Next steps](#next-steps)

---

## Words you will meet

| Word | Meaning |
| --- | --- |
| **Authentication** | Finding out *who* someone is ("this is Ada"). Logging in is authentication. |
| **Authorization** | Deciding what that person *may do* ("Ada may delete users"). `auth "admin"` is authorization. |
| **Hashing** | Turning a password into a fingerprint that **cannot be turned back** into the password. You store the fingerprint; at login you hash what was typed and compare. |
| **Encryption** | Scrambling data so that someone with the key **can** turn it back. Passwords should be hashed, never encrypted. |
| **Salt** | A random value mixed into each password before hashing, so two users with the same password get different hashes. Lyn adds one for you. |
| **Cookie** | A small value the browser stores for your site and sends back with every request to it. |
| **Session** | "Who is signed in" for one browser, kept between requests. Lyn keeps it in a cookie. |
| **Signed token** | Data plus a signature made with your secret key. Anyone can *read* the data, but nobody without the key can *change* it without the signature breaking. |
| **CSRF** (cross-site request forgery) | An attack where another website makes the visitor's browser send a request to *your* site. The browser attaches your cookies, so the request looks like it came from the signed-in user. |
| **Rate limiting** | Refusing a caller who makes too many requests in a short time, for example 5 login attempts a minute. Slows down password guessing. |
| **OAuth 2.0** | The standard behind "Sign in with GitHub": GitHub tells your app who the user is, and the user never gives you their GitHub password. |
| **PKCE** | "Proof Key for Code Exchange", an extra OAuth step that makes a stolen one-time login code useless to anyone but your app. |

More shared terms are in [concepts](concepts.md).

---

## How the pieces fit together

```text
 1. Ada submits the login form          POST /login  (email + password)
 2. Your login endpoint checks the password hash, then answers with
                                        Set-Cookie: lyn_session=<signed token>
 3. Her browser sends the cookie back on every request
                                        Cookie: lyn_session=<signed token>
 4. Lyn::Auth.session_middleware checks the signature and the expiry time,
    and puts the token's data in        req.user  => {"id" => 1, "role" => "member", ...}
 5. `auth` above a page, server function or endpoint looks at req.user:
       nobody signed in      -> 401 (pages: a 401 page, or a redirect to your login page)
       missing the ability   -> 403
       otherwise             -> your code runs
```

---

## Step 1: Set the app secret

Session cookies are signed with a secret key. Whoever knows it can sign a cookie saying
`{"id": 1, "role": "admin"}`, so it must be long, random and private.

Lyn uses `Lyn::Auth.secret` when you set it, else the `LYN_APP_SECRET` environment variable:

- **In production** (when `APP_ENV`, `RACK_ENV`, `RAILS_ENV` or `LYN_ENV` is `production`), a missing secret is
  an error. Signing a session raises
  `Lyn::Error: LYN_APP_SECRET is not set: set it (or Lyn::Auth.secret) to a long random value`.
- **In development**, Lyn prints a warning and signs with a random key that lasts until the process exits. Every
  restart signs everybody out.

Make a secret:

```bash
$ ruby -rsecurerandom -e 'puts SecureRandom.hex(32)'
5d0f0c8e...(64 hex characters)
```

Put it in a `.env` file (and add `.env` to `.gitignore`), and load that file in `bootstrap.rb`:

```bash
# .env — never commit this file
LYN_APP_SECRET=paste-the-64-hex-characters-here
```

```ruby
# bootstrap.rb
Lyn::Env.load(File.join(__dir__, ".env"))
```

In production, set `LYN_APP_SECRET` in your host's environment settings instead. Changing the secret signs
everybody out, because old cookies no longer match the signature.

---

## Step 2: Turn on sessions (`server.rb`)

The session middleware reads the cookie on every request and fills `req.user`. `lynr serve` has no option for
middleware, so start the app from a small file of your own:

```ruby
# server.rb — starts the app with sessions turned on
require "lyn_rails"

# 1. Read lyn.json, then change settings BEFORE the project is built
config = Lyn::Config.load_file(__dir__)
config.hot_reload = !Lyn::Auth.production? # reload .lynr files on change, except in production
config.login_path = "/login"               # signed-out visitors of `auth` pages go here

# 2. Build the app (this also runs bootstrap.rb)
app = Lyn::Http::App.new(Lyn::Project.new(config))

# 3. Read the signed "lyn_session" cookie on every request and put its data in req.user
app.use(Lyn::Auth.session_middleware(cookie_name: "lyn_session"))

# 4. Listen for requests
Lyn::Http::DevServer.new(app, host: "127.0.0.1", port: Integer(ENV.fetch("PORT", "8080"))).start
```

Run it with `ruby server.rb` (or `bundle exec ruby server.rb` when your app has a Gemfile). It prints the same
`Listening on http://127.0.0.1:8080` line as `lynr serve`.

Settings such as `config.rpc_guard` and `config.auth_resolver` are read on every request, so they apply even when
set after `Lyn::Project.new`. Setting everything first is still the clearest.

`cookie_name:` defaults to `"lyn_session"`. A cookie with a bad signature, a broken format or a past expiry time
is ignored, and the request simply has no user.

**Inside Rails** you don't need this file: `Lyn::Rails::Middleware` picks up Devise / Warden's `current_user`
automatically (unless you set `config.auth_resolver` yourself). See [Rails integration](rails-integration.md).

---

## Password Hashing (PBKDF2-HMAC-SHA256)

Never store a password as typed. If your database leaks, every user's password (often reused on other sites)
leaks with it. Store a **hash** instead:

```ruby
hash = Lyn::Auth.hash_password("s3cr3t-pass!")
# => "pbkdf2$100000$8aa8adeee80f2f71a4986d2024006779$1bf0fca6a96e8f09...5d7e86155"

Lyn::Auth.verify_password("s3cr3t-pass!", hash)  # => true
Lyn::Auth.verify_password("wrong", hash)         # => false
```

The stored string has four parts separated by `$`:

| Part | Example | Meaning |
| --- | --- | --- |
| algorithm | `pbkdf2` | PBKDF2 with HMAC-SHA256 |
| iterations | `100000` | How many times the hash is repeated. More is slower for you and for an attacker guessing passwords. |
| salt | `8aa8adee...` | 16 random bytes (32 hex characters), new for every call |
| hash | `1bf0fca6...` | The 32-byte result (64 hex characters) |

Hashing the same password twice gives two different strings, because the salt differs. That is expected:
`verify_password` reads the salt and iteration count from the stored string. It compares in constant time and
returns `false` (never raises) for anything that isn't a valid hash, including `nil` or `""`.

The default is 100,000 iterations. Current OWASP guidance for PBKDF2-HMAC-SHA256 is higher (600,000). You can
ask for more: `Lyn::Auth.hash_password(password, iterations: 600_000)`. Each login then takes longer, and
existing hashes keep working because each one stores its own count.

---

## Signed Stateless Session Cookies

A session token is your data, plus an expiry time, plus a signature:

```ruby
Lyn::Auth.secret = Lyn::Env.require!("LYN_APP_SECRET")

token = Lyn::Auth.encode_session({ "id" => 42, "role" => "admin" }, ttl: 86_400)
# => "eyJpZCI6NDIsInJvbGUiOiJhZG1pbiIsIl9leHAiOjE3OTc0ODE5NzJ9.0dee46096339826945394e27e9a61baba54a1a3cc5b0eff4f13e3d00ac0b87fb"

Lyn::Auth.decode_session(token)
# => {"id" => 42, "role" => "admin", "_exp" => 1797481972}

Lyn::Auth.decode_session(token.sub(/.\z/, "0"))                     # signature changed => nil
Lyn::Auth.decode_session(Lyn::Auth.encode_session({}, ttl: -1))     # already expired  => nil
```

- `ttl:` is the lifetime in seconds (default `86_400`, one day). Lyn stores the expiry time as `"_exp"`.
- `decode_session` returns `nil` for a wrong signature, an expired token or garbage. It never raises.
- Use **String keys** (`"id"`, not `:id`): the data goes through JSON, so it always comes back with String keys.

**Signed is not encrypted.** The part before the dot is plain base64. Anyone holding the cookie can read it:

```bash
$ echo 'eyJpZCI6NDIsInJvbGUiOiJhZG1pbiIsIl9leHAiOjE3OTc0ODE5NzJ9' | base64 -d
{"id":42,"role":"admin","_exp":1797481972}
```

So keep the payload small and harmless: an id and a role. Never put a password hash, an email you must keep
private, or an API key in it.

**"Stateless" means the server keeps no list of sessions.** The cookie alone proves who you are. That is simple
and fast, but it has two consequences you must design around:

1. **Logging out deletes the cookie; revoke the token too.** Call `Lyn::Auth.revoke_session(token)` on logout and
   a copy of the token (stolen, or saved before logout) stops working on the server as well. Revocations live in
   `Lyn::Cache` until the token would have expired, so with several processes use a shared store
   (`Lyn::Cache.use(Lyn::Cache::FileStore.new(...))` or `RedisStore`). Keep `ttl` reasonable (hours to days, not
   months). To sign out *everyone*, change the secret.
2. **The payload can go stale.** If you make a user an admin, their current cookie still says `"member"` until they
   log in again. See [Keep `req.user` fresh](#keep-requser-fresh-load-the-user-on-every-request) for the fix.

> **Every token has a purpose.** `encode_session` / `decode_session` make and read tokens for the purpose
> `"session"`, which is all the session middleware accepts. For other signed values use
> `Lyn::Auth.sign_token(data, purpose: "password_reset", ttl: 3600)` and
> `Lyn::Auth.verify_token(token, purpose: "password_reset")`: a reset link or an OAuth `state` is then refused as a
> session cookie, and a session token is refused as a reset link. Tokens made before v0.3 carry no purpose and are
> no longer accepted, so users sign in again once after upgrading.

---

## Use case: sign up, log in, log out

A complete flow: a sign-up form, a login form, a logout button, a session cookie, and a JSON endpoint that
returns the signed-in user. It builds on the `server.rb` from [step 2](#step-2-turn-on-sessions-serverrb).

### The users table

```ruby
# bootstrap.rb — runs once when the app starts
Lyn::Env.load(File.join(__dir__, ".env"))
require_relative "lib/app_session"

Lyn::Db.register do
  Lyn::Db.connect(File.join(__dir__, "storage/app.sqlite3"))
end

Lyn::Db::Migrator.new.run([
  ["001_create_users", <<~SQL]
    CREATE TABLE users (
      id            INTEGER PRIMARY KEY AUTOINCREMENT,
      email         TEXT NOT NULL UNIQUE,
      password_hash TEXT NOT NULL,
      role          TEXT NOT NULL DEFAULT 'member'
    );
  SQL
])
```

Remember to add `"bootstrap": "bootstrap.rb"` to `lyn.json` (see [the database guide](database.md)).

### A helper for the session cookie

Signing in and out happens in more than one `.lynr` file (the login form here, "Sign in with GitHub" later).
A method defined in one `.lynr` file can't be called from another, so shared helpers go in a plain Ruby file
that `bootstrap.rb` requires:

```ruby
# lib/app_session.rb — sign-in helpers shared by every .lynr file
module AppSession
  COOKIE = "lyn_session"
  TTL = 7 * 24 * 60 * 60 # one week, in seconds

  # Redirects to `to` and stores a signed session token in a cookie
  def self.sign_in(req, user, to: "/dashboard")
    token = Lyn::Auth.encode_session({ "id" => user["id"], "role" => user["role"] }, ttl: TTL)
    Lyn::Http::Response.redirect(to, headers: { "set-cookie" => cookie(req, token, TTL) })
  end

  # Redirects to `to` and deletes the session cookie
  def self.sign_out(req, to: "/")
    Lyn::Http::Response.redirect(to, headers: { "set-cookie" => cookie(req, "", 0) })
  end

  def self.cookie(req, value, max_age)
    secure = req.https? ? "; Secure" : ""
    "#{COOKIE}=#{value}; Path=/; HttpOnly; SameSite=Lax; Max-Age=#{max_age}#{secure}"
  end
end
```

What each cookie attribute does:

| Attribute | Why |
| --- | --- |
| `Path=/` | The browser sends the cookie with every request to your site. |
| `HttpOnly` | JavaScript can't read the cookie, so an injected script can't steal the session. |
| `SameSite=Lax` | The browser doesn't send the cookie with `POST`s started by other sites (a second layer against CSRF), but still sends it when someone follows a link to your site. |
| `Max-Age=604800` | The browser forgets the cookie after a week. `Max-Age=0` deletes it now (logout). |
| `Secure` | Only sent over HTTPS. Added when the request came over HTTPS (`req.https?`), so it also works on `http://127.0.0.1` in development. |

### The endpoints

```ruby
# ui/api/auth.lynr

# A small HTML error page for the sign-up and login forms
def form_error(message, back:, status: 422)
  text = Lyn::Runtime::RawHtml.escape(message)
  Lyn::Http::Response.html(%(<p>#{text}</p><p><a href="#{back}">Try again</a></p>), status: status)
end

route "/signup", methods: ["POST"]
def signup(req)
  begin
    clean = validate(req.params, { email: "required|email|max:254", password: "required|string|min:8|max:200" })
  rescue Lyn::ValidationError => e
    # e.errors is a Hash such as {"password" => ["must be at least 8 characters"]}
    return form_error(e.errors.map { |field, problems| "#{field} #{problems.join(', ')}" }.join(". "), back: "/signup")
  end

  email = clean["email"].strip.downcase
  if Db.table("users").where("email", email).exists?
    return form_error("That email is already registered.", back: "/signup")
  end

  id = Db.table("users").insert(email: email, password_hash: Lyn::Auth.hash_password(clean["password"]))
  AppSession.sign_in(req, Db.table("users").where("id", id).first)
end

rate_limit max: 5, per: 60
route "/login", methods: ["POST"]
def login(req)
  email = req.params["email"].to_s.strip.downcase
  user = Db.table("users").where("email", email).first
  if user.nil? || !Lyn::Auth.verify_password(req.params["password"].to_s, user["password_hash"])
    return form_error("Wrong email or password.", back: "/login", status: 401)
  end

  # The login form posts to its own URL, so "?next=/somewhere" from the `auth` redirect is still here.
  # Only accept a path on this site ("/dashboard"), never "//evil.example" or "https://evil.example".
  target = req.query["next"].to_s
  target = "/dashboard" unless target.match?(%r{\A/(?![/\\])})
  AppSession.sign_in(req, user, to: target)
end

route "/logout", methods: ["POST"]
def logout(req)
  AppSession.sign_out(req)
end

auth
route "/api/me", methods: ["GET"]
def me(req)
  user = Db.table("users").select("id", "email", "role").where("id", req.user["id"]).first
  { user: user }
end
```

Why it is written this way:

- **Emails are lowercased** before saving and before lookup, so `Ada@Example.com` and `ada@example.com` are the
  same account.
- **The login error never says which part was wrong.** "Wrong email or password" doesn't tell an attacker which
  emails have accounts.
- **`rate_limit max: 5, per: 60`** allows 5 login attempts a minute from one IP address (see
  [Rate limiting](#rate-limiting)).
- **The `next` check prevents an "open redirect".** Without it, a link such as
  `https://yourapp/login?next=https://evil.example` would send people to a fake site right after they logged in
  on your real one.
- **Logout is a `POST`**, not a link. A `GET` logout could be triggered by any image tag on another site.
- **The validation error is rescued inside `begin ... end`** so the form shows a sentence, not JSON. (A
  method-level `rescue` doesn't compile correctly in `.lynr` files yet.)

### The pages

```ruby
# ui/pages/signup.lynr  ->  GET /signup
def Signup
  Page.title("Create an account")
  return (
    <section class="card">
      <h1>Create an account</h1>
      <form method="post" action="/signup">
        <p><input type="email" name="email" placeholder="you@example.com" required /></p>
        <p><input type="password" name="password" placeholder="At least 8 characters" minlength="8" required /></p>
        <button type="submit">Sign up</button>
      </form>
      <p>Already have an account? <a href="/login">Log in</a></p>
    </section>
  )
end
```

```ruby
# ui/pages/login.lynr  ->  GET /login
# The form has no action, so it posts to the URL it is on: /login, or /login?next=/admin
def Login
  Page.title("Log in")
  return (
    <section class="card">
      <h1>Log in</h1>
      <form method="post">
        <p><input type="email" name="email" placeholder="you@example.com" required /></p>
        <p><input type="password" name="password" placeholder="Password" required /></p>
        <button type="submit">Log in</button>
      </form>
      <p>New here? <a href="/signup">Create an account</a></p>
    </section>
  )
end
```

These are ordinary HTML forms. The browser posts them to the endpoints above and follows the redirect.

### Trying it with curl

`-c jar.txt` saves cookies to a file and `-b jar.txt` sends them back, like a browser does:

```bash
# Too short a password: the form error page
$ curl -i -X POST http://127.0.0.1:8080/signup -d 'email=ada@example.com&password=short'
HTTP/1.1 422 Unprocessable Entity
content-type: text/html; charset=utf-8

<p>password must be at least 8 characters</p><p><a href="/signup">Try again</a></p>

# Sign up: redirected to /dashboard with a session cookie
$ curl -i -c jar.txt -X POST http://127.0.0.1:8080/signup \
    -d 'email=Ada@Example.com&password=correct-horse-battery'
HTTP/1.1 302 Found
location: /dashboard
set-cookie: lyn_session=eyJpZCI6MSwicm9sZSI6Im1lbWJlciIsIl9leHAiOjE3OTgwMDA0MDh9.10d3a36e...; Path=/; HttpOnly; SameSite=Lax; Max-Age=604800

# Who am I?
$ curl -b jar.txt http://127.0.0.1:8080/api/me
{"user":{"id":1,"email":"ada@example.com","role":"member"}}

# Without the cookie
$ curl -i http://127.0.0.1:8080/api/me
HTTP/1.1 401 Unauthorized
content-type: application/json; charset=utf-8

{"ok":false,"error":"Authentication required","data":null}

# Wrong password
$ curl -i -X POST http://127.0.0.1:8080/login -d 'email=ada@example.com&password=nope'
HTTP/1.1 401 Unauthorized
content-type: text/html; charset=utf-8

<p>Wrong email or password.</p><p><a href="/login">Try again</a></p>

# Log out: the cookie is replaced by an empty one that expires now
$ curl -i -b jar.txt -c jar.txt -X POST http://127.0.0.1:8080/logout
HTTP/1.1 302 Found
location: /
set-cookie: lyn_session=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0

$ curl -b jar.txt http://127.0.0.1:8080/api/me
{"ok":false,"error":"Authentication required","data":null}
```

And an attacker who edits the cookie to say `"role":"admin"` gets nowhere: the signature no longer matches, so
the middleware ignores the cookie and the visitor counts as signed out.

---

## Declarative `auth` & `rate_limit` Guards

Put `auth` (and optionally `rate_limit`) directly above the `def` of a page component, a server function or an
endpoint:

| You write | Who gets in | Everyone else gets |
| --- | --- | --- |
| `auth` | any signed-in user | 401 |
| `auth "admin"` (or `auth :admin`) | signed-in users with that ability | 401 if signed out, 403 if signed in |

For a **page**, 401 means an HTML page saying `401 Unauthorized`, or a redirect to `config.login_path` (with
`?next=` and the page's path) when you set one. 403 is a page saying `403 Forbidden`. For **endpoints** and
**server functions**, both are JSON (`{"ok":false,"error":"Authentication required","data":null}`), and in the
browser a failed server-function call raises an error with that message.

### Protecting a page and a server function

```ruby
# ui/pages/dashboard.lynr  ->  GET /dashboard (signed-in users only)

# A server function. `auth` means the browser can only call it with a valid session.
auth
def todo_stats
  todos = Db.table("todos").get
  { "total" => todos.length, "done" => todos.count { |t| t["done"] == 1 } }
end

auth
def Dashboard
  Page.title("Dashboard")
  stats = state(nil)

  return (
    <section class="card">
      <h1>Dashboard</h1>
      <p>Only signed-in users can see this page.</p>
      <button onClick={-> { stats = todo_stats }}>Load todo stats</button>
      {stats ? <p>{stats["done"]} of {stats["total"]} todos are done.</p> : nil}
      <form method="post" action="/logout">
        <button type="submit">Log out</button>
      </form>
    </section>
  )
end
```

(This uses the `todos` table from the [endpoints guide](endpoints.md#use-case-a-json-api-for-todos).)

Both need their own `auth`. Protecting the page does **not** protect `todo_stats`: anyone can send a request
to `/_lyn/rpc` directly, without ever opening the page:

```bash
# Signed out: the page redirects to the login page (because config.login_path is set)
$ curl -i http://127.0.0.1:8080/dashboard
HTTP/1.1 302 Found
location: /login?next=%2Fdashboard

# Signed out: calling the server function directly is refused
$ curl -i -X POST http://127.0.0.1:8080/_lyn/rpc \
    -H "Content-Type: application/json" -H "X-Lyn-Rpc: 1" -d '{"fn":"todo_stats","args":[]}'
HTTP/1.1 401 Unauthorized
content-type: application/json; charset=utf-8

{"ok":false,"error":"Authentication required","data":null}

# Signed in
$ curl -b jar.txt -X POST http://127.0.0.1:8080/_lyn/rpc \
    -H "Content-Type: application/json" -H "X-Lyn-Rpc: 1" -d '{"fn":"todo_stats","args":[]}'
{"ok":true,"result":{"total":2,"done":1}}
```

After logging in from `/login?next=%2Fdashboard`, the login endpoint above sends the user on to `/dashboard`.

### Admin-only pages and abilities

An **ability** is a name for something a user may do: `"admin"`, `"users:delete"`, `"billing"`. You pick the
names. `Lyn::Auth.can?(ability, user)` and `auth "users:delete"` check access in this order:

1. If an explicit gate was registered with `Lyn::Auth.define_gate(ability) { |u| ... }`, that gate decides alone.
2. If the user object has a `can?` method, `user.can?(ability)` decides alone.
3. Otherwise the user is allowed when:
   - `abilities` (an Array) contains the ability, or
   - `role` or `roles` contains the ability, or
   - `role` or `roles` contains `"admin"` (admins may do everything), or
   - `user.admin?` returns `true`, or
   - `Lyn::Permissions.allowed?(ability, user)` returns `true` (evaluating Roles and User Groups from the Granular RBAC store).

`abilities`, `role` and `roles` are read as Hash keys (String or Symbol) or as methods, so a session Hash, a
`Struct` or an ActiveRecord model all work. A user that answers none of these is **denied**. Permission caches
are cleared automatically on `Lyn::Auth.login`, `Lyn::Auth.logout`, `Lyn::Auth.current_user=`,
`Lyn::Auth.with_user`, `Lyn::Auth.define_gate`, and `Lyn::Auth.reset!`.

```ruby
Lyn::Auth.allowed?({ "role" => "admin" }, "users:delete")                                  # => true
Lyn::Auth.allowed?({ "role" => "member" }, "users:delete")                                 # => false
Lyn::Auth.allowed?({ "role" => "member", "abilities" => ["users:delete"] }, "users:delete") # => true
Lyn::Auth.allowed?({ "roles" => ["editor", "billing"] }, "billing")                        # => true
```

Note that only a *role* named `"admin"` grants everything. An `abilities` list containing `"admin"` only grants
the ability called `"admin"`.

Our session stores `"role"`, so an admin page and an admin endpoint look like this:

```ruby
# ui/pages/admin.lynr  ->  GET /admin (users whose role is "admin" only)
auth "admin"
def Admin
  Page.title("Admin")
  return (
    <section class="card">
      <h1>Admin</h1>
      <p>Welcome, administrator.</p>
    </section>
  )
end
```

```ruby
# ui/api/admin.lynr — only users allowed to "users:delete" may call this
auth "users:delete"
route "/api/users/:id", methods: ["DELETE"]
def delete_user(id)
  Db.table("users").where("id", id.to_i).delete
  Lyn::Http::Response.new("", status: 204)
end
```

```bash
# A member
$ curl -i -b jar.txt http://127.0.0.1:8080/admin
HTTP/1.1 403 Forbidden
content-type: text/html; charset=utf-8

<h1>403 Forbidden</h1>

$ curl -i -b jar.txt -X DELETE http://127.0.0.1:8080/api/users/1
HTTP/1.1 403 Forbidden
content-type: application/json; charset=utf-8

{"ok":false,"error":"Forbidden (users:delete required)","data":null}
```

To make someone an admin, change the database (`UPDATE users SET role = 'admin' WHERE email = '...'`). Their
**current** cookie still says `"member"`, so they get 403 until they log in again, or until you load the user
fresh on every request as shown next.

### Reading the signed-in user

| Where | How you get the user |
| --- | --- |
| an endpoint | `req.user` (add a `req` argument), as `/api/me` does |
| a middleware | `req.user` |
| a page component (and the components it renders) or a server function | `Lyn::Auth.current_user`: the same user, or `nil` when nobody is signed in |

`Lyn::Auth.current_user` is the user of the request being answered (the middlewares' `req.user`, or what
`config.auth_resolver` returned), set while the page renders or the server function runs.

### Keeping a visitor's data across pages (a multi-step form)

A flow over several pages (a wizard, a checkout) keeps what the visitor entered on the server, under their user id.
Each step's page reads it while it renders, so the server's HTML already shows it, and a server function saves each
step:

```ruby
# ui/pages/wizard/step1.lynr
def save_step1(name)
  user = Lyn::Auth.current_user
  raise Lyn::ValidationError.new({ "name" => ["can't be blank"] }) if name.to_s.strip.empty?
  draft = Lyn::Cache.get("wizard:#{user['id']}") || {}
  Lyn::Cache.put("wizard:#{user['id']}", draft.merge("name" => name.strip), ttl: 3600)
  "/wizard/step2"
end

auth
def Step1
  draft = Lyn::Cache.get("wizard:#{Lyn::Auth.current_user['id']}") || {}
  name = state(draft["name"] || "")
  errors = state({})
  return (
    <form onSubmit={->(e) {
      e.preventDefault()
      begin
        navigate(save_step1(name))
      rescue Lyn::ValidationError => err
        errors = err.data["errors"]
      end
    }}>
      <input value={name} onInput={->(e) { name = e.target.value }} />
      <p class="error">{(errors["name"] || []).join(", ")}</p>
      <button type="submit">Next</button>
    </form>
  )
end

# ui/pages/wizard/step2.lynr
auth
def Step2
  draft = Lyn::Cache.get("wizard:#{Lyn::Auth.current_user['id']}") || {}
  return (<p>Hello {draft["name"]}, one more step.</p>)
end
```

Submitting an empty name shows "can't be blank" under the field; submitting "Ada" opens `/wizard/step2`, whose
HTML from the server already says "Hello Ada, one more step." The `auth` lines make sure there is a user. A
visitor who isn't signed in has no `current_user`: for them, keep the data in a signed cookie of your own
(`Lyn::Auth.sign_token(data, purpose: "wizard")`) that an endpoint reads with `req.cookies`.

### Keep `req.user` fresh: load the user on every request

Add a second middleware **after** the session middleware. It swaps the cookie's data for the current database
row:

```ruby
# server.rb (add after app.use(Lyn::Auth.session_middleware(...)))
app.use do |req, next_fn|
  if req.user
    # nil when the user was deleted: the request then counts as signed out
    req.user = Lyn::Db.table("users").select("id", "email", "role").where("id", req.user["id"]).first
  end
  next_fn.call(req)
end
```

Now a role change applies on the next request, and a deleted user's old cookie stops working (`/api/me` answers
401). The cost is one database query per request that carries a session cookie.

`config.auth_resolver` (a lambda, `->(req) { user }`) works too. When it is set, its answer is final: `nil` means
signed out, even if a middleware put a user on `req.user` from a still-valid cookie. So a resolver that loads the
user from the database signs out a deleted user at once. Rails sets it to Warden's user.

### Rules for writing guards

- Guards must sit **directly** above the `def`, in any order with `route` and each other. Comments may sit in
  between.
- Write their values out: one ability in quotes or as a symbol (`auth "admin"`), plain numbers in `rate_limit`
  (`max: 5, per: 60`), `true` or `false` for `enforce:`. A constant or a calculation can't be read.
- A guard that breaks these rules, or has an unknown option, or is there twice is a **compile error**, so it can't be left out
  without you knowing.
- **Guards check calls from outside**: the browser, HTTP and the Admin Console. When your own Ruby calls a guarded function,
  for example a page while it renders (`{todo_stats()}`, or the first value of `live(todo_stats())`), the guard doesn't run:
  guard the page too. A guard on a function that is *only* called that way would never run, so it is a compile error.
- A function with a guard or `admin` is never compiled into the browser's JavaScript.
- `auth` above a `Layout` guards every page inside it, as if written above each page. Keep your login page outside it.
- `auth` above a component that is only part of a page hides the component from everyone else, as `permission` does.
  `rate_limit` there is a compile error: it counts requests, so it belongs above the page.

When used inside Ruby on Rails, `Lyn::Rails::Middleware` automatically resolves Devise / Warden `current_user`.

---

## Granular RBAC: Permission Objects, Roles & User Groups

When flat roles (`"admin"`, `"member"`) are not fine-grained enough, use `Lyn::Permissions` for **Granular RBAC**
with named **Permission Objects**, **Roles**, and **User Groups** — managed interactively in the
[Admin Console (`/_lyn/admin`)](admin.md#8-granular-rbac--permission-objects-roles--user-groups) or via Ruby.

### Declaring & checking permissions in `.lynr`

1. **Endpoints, server functions (RPCs), pages, and components (`permission(...)`)**:
   ```ruby
   # Enforces HTTP 401 (signed out) / 403 (missing permission) on endpoints and RPCs:
   permission "tasks.delete", label: "Delete Tasks", group: "Tasks"
   route "/api/tasks/:id", method: "DELETE"
   def delete_task(id)
     Db.table("tasks").where("id", id.to_i).delete
     { "deleted" => id.to_i }
   end

   # Hides a component (or renders fallback HTML) when denied:
   permission "analytics.view", label: "View Board Analytics", group: "Analytics", fallback: ""
   def AnalyticsWidget
     return <div class="analytics">...</div>
   end
   ```
2. **JSX tags (`permission="..."`)**: `<div permission="tasks.delete">...</div>` and `<BillingPanel permission="billing.view" />` omit unauthorized elements on both SSR and browser renders and strip the `permission` attribute from the DOM.
3. **Inline checks (`is_allowed("key")` / `isAllowed("key")`)**: evaluate the active user's effective permissions on SSR and in hydrated browser islands via `<meta name="lyn-permissions" content='[...]'>`.

### Managing Roles & User Groups (`Lyn::Permissions`)

When `Lyn::Db` is connected, `Lyn::Permissions` persists to 7 auto-created tables (`lyn_permission_objects`,
`lyn_roles`, `lyn_role_permissions`, `lyn_user_groups`, `lyn_user_group_members`, `lyn_group_roles`,
`lyn_user_roles`). Without a database connection, it seamlessly uses a thread-safe in-memory store.

```ruby
Lyn::Permissions.define(
  "tasks.export",
  label: "Export Tasks CSV",
  category: "Tasks",
  description: "Download task lists as CSV files."
)

lead_role = Lyn::Permissions.create_role(
  "Board Lead",
  slug: "lead",
  description: "Full task management and analytics.",
  permissions: %w[tasks.* analytics.view]
)

Lyn::Permissions.create_user_group(
  "Engineering Leads",
  slug: "engineering-leads",
  role_ids: [lead_role["id"]],
  member_ids: [2, 5]
)

Lyn::Permissions.allowed?("tasks.delete", user)        # => true (matched by tasks.*)
Lyn::Permissions.allowed?("tasks.edit|tasks.manage")   # OR expression (| or ,)
Lyn::Permissions.allowed_all?(%w[tasks.create analytics.view], user)
Lyn::Permissions.inspect_user(2)                       # => { groups:, roles:, effective_permissions: }
```

Wildcards (`*`, `tasks.*`, `billing:*`) and OR expressions (`tasks.edit|tasks.manage`) are supported everywhere.
For a custom identity provider, use `Lyn::Permissions.resolve_using { |user| ... }`: it is asked for every user. For unit
tests and scripts there is `Lyn::Permissions.grant(["tasks.*"])` (pass `nil` to restore). It holds for the current thread
only and, when called during a request, until that request ends.

Because `Lyn::Auth.can?` and `Lyn::Auth.allowed?` delegate to `Lyn::Permissions.allowed?` whenever no explicit
`Lyn::Auth.define_gate` callback matches, existing `auth "tasks.delete"` guards and `app.admin(ability: ...)`
work automatically with Roles and User Groups managed under `/_lyn/admin#rbac/roles`. See the complete reference
in [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md).

---

## Rate limiting

`rate_limit max: N, per: SECONDS` lets each client IP address call that page, server function or endpoint at
most `N` times in any window of `SECONDS` seconds. Without arguments it is `max: 60, per: 60`. (`decay_seconds:`
is accepted as another name for `per:`.)

The login endpoint above has `rate_limit max: 5, per: 60`. Six wrong guesses in a row:

```bash
$ for i in 1 2 3 4 5 6; do
    curl -s -o /dev/null -w "attempt $i: %{http_code}\n" -X POST http://127.0.0.1:8080/login \
      -d "email=ada@example.com&password=guess-$i"
  done
attempt 1: 401
attempt 2: 401
attempt 3: 401
attempt 4: 401
attempt 5: 401
attempt 6: 429

# Now even the right password has to wait
$ curl -i -X POST http://127.0.0.1:8080/login -d 'email=ada@example.com&password=correct-horse-battery'
HTTP/1.1 429 Too Many Requests
content-type: application/json; charset=utf-8

{"ok":false,"error":"Rate limit exceeded for login()","data":{"retry_after":60}}
```

Every call counts, successful or not, and the answer is JSON (also for HTML forms and pages). `retry_after` is
the window length in seconds, and the `Retry-After` header says the same.

How the counting works, and what that means for you:

- **Per method name and client IP.** Each IP has its own count for each guarded method.
- **In memory, per process, unless the cache is shared.** With the default memory cache, counts reset when the server
  restarts, and each process keeps its own: with 4 processes, a client can make up to 4 x `max` calls. With a
  [`FileStore` or `RedisStore`](cache.md#choosing-a-cache-driver), calls are also counted there, in fixed windows of
  `per` seconds, and the limit holds across all processes.
- **IPv6 clients count by network.** A subscriber gets a whole `/64`, so its addresses share one count.
- **The client IP behind a proxy.** `X-Forwarded-For` is believed only from `config.trusted_proxies` (loopback
  and private networks by default), so a client can't reset its count by sending a fake header. If your load
  balancer connects from a public address, add its range to `trusted_proxies`, or every user will share the load
  balancer's IP and one count. Inside Rails, `ActionDispatch::RemoteIp`'s answer is used.
- **Many users, one IP.** People behind the same office or school network share a count. Pick limits that a
  real crowd won't hit.

---

## Cross-Site Request Protection

**The attack.** Ada is signed in to your app. She visits `evil.example`, which contains a hidden form that posts
to `https://yourapp/logout` (or `/api/users/1` with `DELETE`, or your server functions). Her browser sends the
request **with her cookies**, so without protection your app would think Ada asked for it. That is CSRF.

**What Lyn does about it, automatically:**

- **RPC** (`POST /_lyn/rpc`, how the browser calls server functions) needs `Content-Type: application/json` and
  an `X-Lyn-Rpc: 1` (or non-empty `X-CSRF-Token`) header. A cross-site page can send neither without a CORS
  preflight, which Lyn never grants. The runtime sends both, plus the `<meta name="csrf-token">` value.
- **RPC and endpoints** refuse unsafe methods (anything but GET/HEAD/OPTIONS) with 403 when the browser says the
  request is cross-site: `Sec-Fetch-Site: cross-site`, or an `Origin` whose host and port differ from `Host`
  (an `Origin` of `null` is refused too). Requests without those headers (curl, server-to-server) are
  unaffected. To accept another origin of your own, list it:
  `config.allowed_origins = ["https://admin.example.com"]`.
- The session cookie from this guide is `SameSite=Lax`, so browsers don't attach it to cross-site `POST`s in the
  first place. That is a second, independent layer.

You can see the checks with curl by sending the headers a browser would send:

```bash
# A form on evil.example posting to /logout: refused
$ curl -i -X POST http://127.0.0.1:8080/logout -H "Origin: https://evil.example"
HTTP/1.1 403 Forbidden
content-type: application/json; charset=utf-8

{"ok":false,"error":"Cross-site request refused"}

# The same request from your own page (Origin matches Host): allowed
$ curl -i -X POST http://127.0.0.1:8080/logout -H "Origin: http://127.0.0.1:8080"
HTTP/1.1 302 Found
location: /
set-cookie: lyn_session=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0

# A browser saying the request is cross-site: refused
$ curl -i -X POST http://127.0.0.1:8080/api/todos -H "Sec-Fetch-Site: cross-site" -d 'title=x'
HTTP/1.1 403 Forbidden
content-type: application/json; charset=utf-8

{"ok":false,"error":"Cross-site request refused"}

# RPC without the X-Lyn-Rpc header
$ curl -i -X POST http://127.0.0.1:8080/_lyn/rpc -H "Content-Type: application/json" \
    -d '{"fn":"greet_server","args":["Ada"]}'
HTTP/1.1 403 Forbidden
content-type: application/json; charset=utf-8

{"ok":false,"error":"Missing X-Lyn-Rpc header"}

# RPC with a content type an HTML form could send
$ curl -i -X POST http://127.0.0.1:8080/_lyn/rpc -H "Content-Type: text/plain" -H "X-Lyn-Rpc: 1" \
    -d '{"fn":"greet_server","args":["Ada"]}'
HTTP/1.1 415 Unsupported Media Type
content-type: application/json; charset=utf-8

{"ok":false,"error":"RPC requires application/json"}

# What the Lyn runtime sends: accepted
$ curl -X POST http://127.0.0.1:8080/_lyn/rpc -H "Content-Type: application/json" -H "X-Lyn-Rpc: 1" \
    -d '{"fn":"greet_server","args":["Ada"]}'
{"ok":true,"result":"Hello Ada from Ruby 4.0.7 at 12:38:49!"}
```

Three things follow from this:

- **Never change data in a `GET` endpoint.** `GET` requests are not checked (links and images on other sites
  make them all the time). Use `POST`, `PATCH`, `PUT` or `DELETE` for anything that changes something.
- **curl and other servers are not blocked**, because they send no `Origin` or `Sec-Fetch-Site`. This
  protection is about browsers carrying a victim's cookies. Protect data from scripts with `auth`, API keys and
  rate limits.
- **A front-end on another origin** (say `https://admin.example.com` calling `https://api.example.com`) gets 403
  on unsafe methods until you list it in `config.allowed_origins`.

### Adding a token check (optional)

On top of the checks above, you can require a CSRF **token** on server-function calls with
`config.csrf_verifier`, a lambda that gets the request and returns `true` or `false`. When it is set, it replaces
the `X-Lyn-Rpc` header check (the content-type and cross-site checks still run first), and a `false` answer
returns **419** `{"ok":false,"error":"Invalid CSRF token"}`. It applies to `POST /_lyn/rpc` only, not to your
endpoints.

Standalone Lyn already gives every page a token: page responses set an `_lyn_csrf` cookie (32 hex characters,
`HttpOnly; SameSite=Lax`, plus `Secure` over HTTPS) and put the same value in `<meta name="csrf-token">`, which
the runtime sends back as an `X-CSRF-Token` header. A "double-submit" check compares the two:

```ruby
# server.rb (set before Lyn::Project.new(config))
config.csrf_verifier = lambda do |req|
  Lyn::Auth.verify_csrf(req.cookies["_lyn_csrf"], req.header("x-csrf-token"))
end
```

An attacker's page can't read your cookie or your page's `<meta>` tag, so it can't send a matching pair. Calls
without a token now get 419, including your own `curl` tests.

Lyn does **not** check Rails' CSRF token by itself. To require it, plug in a verifier. A sketch for Rails 7.1+
(it calls a private Rails method, so cover it with a test when you upgrade Rails):

```ruby
# config/initializers/lyn.rb
Lyn.config.csrf_verifier = lambda do |req|
  token = req.header("x-csrf-token").to_s
  next false if token.empty?
  controller = ActionController::Base.new
  controller.set_request!(ActionDispatch::Request.new(req.env))
  controller.send(:valid_authenticity_token?, controller.session, token)
end
```

---

## CSRF Helpers

For your own token checks (in an endpoint, a middleware, or a verifier as above):

```ruby
csrf = Lyn::Auth.generate_csrf_token
# => "mhJ4-ihh9dbZcm6Kfs3sG03zf3ntYxab"  (24 random bytes, URL-safe base64)

Lyn::Auth.verify_csrf(session_csrf, req.header("x-csrf-token")) # => true / false
```

`verify_csrf` returns `false` when either value is missing or empty, and compares in constant time.
`generate_csrf_token` is also a good source for any random, unguessable value, such as the OAuth `state` below.

---

## OAuth 2.0 PKCE (Google / GitHub / Auth0)

"Sign in with GitHub" lets users skip creating a password for your app. The flow, in plain words:

1. Your app sends the browser to GitHub with your **client id**, a **redirect URI** (where GitHub should send the
   user back), a random **state**, and a PKCE **code challenge**.
2. The user logs in to GitHub and clicks "Authorize".
3. GitHub sends the browser back to your redirect URI with a one-time **code** and the same **state**.
4. Your server checks the state, then trades the code (plus the PKCE **verifier** and your **client secret**)
   for an **access token**, server to server.
5. Your server asks GitHub's API who the token belongs to, finds or creates the user, and signs them in.

What the two random values are for:

- **state** ties step 3 to step 1 *in this browser*. Without it, an attacker could make you finish a login they
  started, and you would end up signed in to *their* account.
- **PKCE**: in step 1 you send only a hash of a random **verifier** (the *challenge*); in step 4 you send the
  verifier itself. A code stolen in step 3 is useless without the verifier, which never left your server and
  the visitor's cookie.

Lyn provides the two pieces that are easy to get wrong:

```ruby
pkce = Lyn::Auth.pkce_pair
# => {verifier: "1cwbHu_lYh4-fU78c6g1RNTFqU_vgMTMvkcu0wac03w", challenge: "MDP-DNs-4Kv6ZCixPQz3bHiUw6BAgVHhsl9A15nIiFw", method: "S256"}

url = Lyn::Auth.oauth_authorize_url(
  endpoint:       "https://accounts.google.com/o/oauth2/v2/auth",
  client_id:      Lyn::Env.require!("GOOGLE_CLIENT_ID"),
  redirect_uri:   "https://myapp.com/auth/google/callback",
  scope:          "openid email profile",
  state:          Lyn::Auth.generate_csrf_token,
  code_challenge: pkce[:challenge]
)
# => "https://accounts.google.com/o/oauth2/v2/auth?response_type=code&client_id=...&redirect_uri=...
#     &scope=openid+email+profile&state=...&code_challenge=...&code_challenge_method=S256"
```

`oauth_authorize_url` adds `response_type=code`, URL-encodes everything, and adds `code_challenge_method=S256`
when you pass `code_challenge:`. `scope:` defaults to `"openid email profile"`. The token exchange (step 4) and
the profile request (step 5) differ per provider, so you write them with `Net::HTTP` from Ruby's standard library,
as below.

### Use case: "Sign in with GitHub"

1. On GitHub, open **Settings > Developer settings > OAuth Apps > New OAuth App**. Set the
   **Authorization callback URL** to `http://127.0.0.1:8080/auth/github/callback` for development.
2. Put the client id and a generated client secret in `.env`:

   ```bash
   # .env
   GITHUB_CLIENT_ID=Ov23li...
   GITHUB_CLIENT_SECRET=...
   APP_URL=http://127.0.0.1:8080
   ```

3. Give users a `github_id` column (accounts made through GitHub have no password):

   ```ruby
   # bootstrap.rb — add to the list passed to Lyn::Db::Migrator.new.run([...])
   ["002_add_github_id_to_users", "ALTER TABLE users ADD COLUMN github_id INTEGER;"]
   ```

4. Add the two endpoints:

```ruby
# ui/api/github_auth.lynr — "Sign in with GitHub" (OAuth 2.0 with PKCE)
require "net/http"
require "json"

def github_redirect_uri
  Lyn::Env.get("APP_URL", "http://127.0.0.1:8080") + "/auth/github/callback"
end

# Step 1. The "Sign in with GitHub" link points here. We send the browser on to GitHub.
route "/auth/github", methods: ["GET"]
def github_start(req)
  state = Lyn::Auth.generate_csrf_token # random value; proves the callback belongs to this browser
  pkce = Lyn::Auth.pkce_pair            # { verifier:, challenge:, method: "S256" }

  url = Lyn::Auth.oauth_authorize_url(
    endpoint: "https://github.com/login/oauth/authorize",
    client_id: Lyn::Env.require!("GITHUB_CLIENT_ID"),
    redirect_uri: github_redirect_uri,
    scope: "read:user",
    state: state,
    code_challenge: pkce[:challenge]
  )

  # Remember state and verifier for step 2, for 10 minutes, in a cookie only the server reads
  secure = req.https? ? "; Secure" : ""
  cookie = "github_oauth=#{state}.#{pkce[:verifier]}; Path=/auth/github; HttpOnly; SameSite=Lax; Max-Age=600#{secure}"
  Lyn::Http::Response.redirect(url, headers: { "set-cookie" => cookie }, allow_external: true)
end

# Step 2. GitHub sends the browser back here with ?code=...&state=...
route "/auth/github/callback", methods: ["GET"]
def github_callback(req, code = nil, state = nil)
  saved_state, verifier = req.cookies["github_oauth"].to_s.split(".", 2)
  if code.nil? || verifier.nil? || !Lyn::Auth.verify_csrf(saved_state, state)
    return Lyn::Http::Response.html('<p>That sign-in link expired. <a href="/auth/github">Try again</a></p>', status: 400)
  end

  access_token = github_access_token(code, verifier)
  if access_token.nil?
    return Lyn::Http::Response.html('<p>GitHub refused the sign-in. <a href="/auth/github">Try again</a></p>', status: 400)
  end

  profile = github_get("/user", access_token) # {"id" => 583231, "login" => "octocat", ...}
  user = Db.table("users").where("github_id", profile["id"]).first
  if user.nil?
    id = Db.table("users").insert(
      email: "#{profile['id']}+#{profile['login']}@users.noreply.github.com",
      password_hash: "", # no password: this account can only sign in with GitHub
      github_id: profile["id"]
    )
    user = Db.table("users").where("id", id).first
  end

  AppSession.sign_in(req, user)
end

# Trades the one-time code (plus the PKCE verifier) for an access token
def github_access_token(code, verifier)
  res = Net::HTTP.post(
    URI("https://github.com/login/oauth/access_token"),
    URI.encode_www_form(
      client_id: Lyn::Env.require!("GITHUB_CLIENT_ID"),
      client_secret: Lyn::Env.require!("GITHUB_CLIENT_SECRET"),
      code: code,
      redirect_uri: github_redirect_uri,
      code_verifier: verifier
    ),
    { "Accept" => "application/json" }
  )
  # Success: {"access_token": "gho_...", "token_type": "bearer", ...}  Failure: {"error": "bad_verification_code", ...}
  JSON.parse(res.body)["access_token"]
end

# Calls the GitHub API as the signed-in GitHub user
def github_get(path, access_token)
  uri = URI("https://api.github.com#{path}")
  get = Net::HTTP::Get.new(uri)
  get["Authorization"] = "Bearer #{access_token}"
  get["Accept"] = "application/vnd.github+json"
  get["User-Agent"] = "my-lyn-app"
  res = Net::HTTP.start(uri.host, uri.port, use_ssl: true) { |http| http.request(get) }
  JSON.parse(res.body)
end
```

5. Link to it from your login page: `<a href="/auth/github">Sign in with GitHub</a>`.

What you see when you start the flow:

```bash
$ curl -i http://127.0.0.1:8080/auth/github
HTTP/1.1 302 Found
location: https://github.com/login/oauth/authorize?response_type=code&client_id=Ov23li...&redirect_uri=http%3A%2F%2F127.0.0.1%3A8080%2Fauth%2Fgithub%2Fcallback&scope=read%3Auser&state=MFmL7h2IPj7UXm4B4ZDqWf7HYtcFnmSc&code_challenge=Bl10JIzELJBGdHCFGg2YxSgkm1EqL-pMxLFS-600_Xw&code_challenge_method=S256
set-cookie: github_oauth=MFmL7h2IPj7UXm4B4ZDqWf7HYtcFnmSc.zQKI3sCDhuA46Win-FARgStiTBb83dZp59B0qTngwzU; Path=/auth/github; HttpOnly; SameSite=Lax; Max-Age=600

# A callback whose state doesn't match the cookie (forged, or from another browser)
$ curl -i "http://127.0.0.1:8080/auth/github/callback?code=abc&state=wrong" -H "Cookie: github_oauth=good.verifier"
HTTP/1.1 400 Bad Request
content-type: text/html; charset=utf-8

<p>That sign-in link expired. <a href="/auth/github">Try again</a></p>
```

Design notes:

- **Why a plain cookie for state and verifier, not `encode_session`?** Anything signed with `encode_session` is
  accepted as a session cookie (see [the warning above](#signed-stateless-session-cookies)). The values only need
  to come back from the same browser, and `HttpOnly` keeps scripts from reading them.
- **`SameSite=Lax`, not `Strict`.** GitHub sends the user back with a top-level navigation from github.com. Lax
  cookies are sent on such navigations; Strict cookies are not, and the callback would always fail.
- **`Path=/auth/github`** keeps the cookie off every other request. It expires by itself after 10 minutes. (A
  response can set only one cookie, and the callback uses that one for the session cookie.)
- **New accounts are matched by `github_id`, not by email.** Linking a GitHub login to an existing account just
  because the emails match would let anyone who controls that email on GitHub take over the account.
- **Errors:** if GitHub is down or the code expired, `github_access_token` returns `nil` and the user sees a
  "try again" page. `JSON.parse` raises if GitHub answers with something that isn't JSON, which becomes a 500.

**Other providers** follow the same steps with different URLs. For Google, the authorize endpoint is
`https://accounts.google.com/o/oauth2/v2/auth`, the token endpoint is `https://oauth2.googleapis.com/token`, and
`scope: "openid email profile"` gets the user's email. Check your provider's documentation for the token
endpoint, the profile endpoint, and whether it requires PKCE.

---

## Middleware for auth

Middleware (see [endpoints](endpoints.md#middleware-pipeline-appuse) for the basics) is where request-wide auth
logic belongs:

- `Lyn::Auth.session_middleware(cookie_name: "lyn_session")` reads the session cookie and sets `req.user`
  ([step 2](#step-2-turn-on-sessions-serverrb)).
- A middleware after it can [load the user from the database](#keep-requser-fresh-load-the-user-on-every-request).
- A middleware can protect a whole group of paths at once:

```ruby
# server.rb (add after the session middleware)
app.use do |req, next_fn|
  if req.path.start_with?("/internal/") && !Lyn::Auth.allowed?(req.user, "admin")
    next Lyn::Http::Response.json({ ok: false, error: "Forbidden" }, status: 403)
  end
  next_fn.call(req)
end
```

`Lyn::Auth.allowed?(nil, ...)` is `false`, so signed-out visitors are refused too.

For server functions there is also `config.rpc_guard`, a lambda called before **every** server-function call:
`->(fn_name, args, req, user) { true or false }`. A `false` answer returns 403 `{"ok":false,"error":"Forbidden"}`.
Set it before `Lyn::Project.new(config)`: a guard set afterwards is not picked up.

```ruby
# server.rb (before Lyn::Project.new(config)): server functions whose name starts with admin_ need an admin
config.rpc_guard = lambda do |fn_name, _args, _req, user|
  !fn_name.start_with?("admin_") || Lyn::Auth.allowed?(user, "admin")
end
```

---

## Security Settings (`Lyn::Config`)

Set these on `config` in your `server.rb` (before `Lyn::Project.new(config)`), or in `Lyn.configure do |cfg| ... end`
inside Rails.

| Setting | Default | Meaning |
| --- | --- | --- |
| `allowed_origins` | `[]` | Origins allowed to send unsafe cross-site requests |
| `trusted_proxies` | loopback + private CIDRs | Peers whose `X-Forwarded-For` is believed |
| `max_body_bytes` | 10 MiB | Larger request bodies get 413 |
| `max_json_bytes` | 1 MiB | Larger JSON bodies and server function calls get 413 |
| `login_path` | `nil` | Where `auth` pages send signed-out visitors |
| `security_headers` | `nosniff`, `SAMEORIGIN`, `strict-origin-when-cross-origin` | Added to responses that don't set them |
| `error_logger` | prints message + `.lynr`-mapped frames to stderr | Receives 500 errors (backtraces already mapped to `.lynr` lines); clients see only "Internal Server Error" outside hot reload |
| `hot_reload` | `false` (`lynr serve` turns it on unless `--no-hot`) | Reloads changed files and shows error details to clients. Keep it off in production |
| `auth_resolver` | `nil` | `->(req) { user }`; its answer is used by `auth` when not `nil`, else `req.user` |
| `csrf_verifier` | `nil` | `->(req) { true/false }`; replaces the `X-Lyn-Rpc` check on RPC; `false` gives 419 |
| `rpc_guard` | `nil` | `->(fn_name, args, req, user) { true/false }`; runs before every server function, also when the Admin Console calls it; `false` gives 403. Read on every call |
| `studio_hosts` | `[]` | Extra `Host` names Lyn Studio answers to (it only ever answers loopback clients) |
| `admin` | `nil` (follows `hot_reload`) | Enable or disable auto-mounting the `/_lyn/admin` console; configure production auth via `app.admin(...)` |
| `admin_path` | `"/_lyn/admin"` | Mount prefix for the built-in Application Admin Console (see [admin.md](admin.md)) |
| `service_secret` | `LYN_SERVICE_SECRET` | Checks `X-Lyn-Service-Sig` on RPC (see [microservices](microservices.md)) |
| `require_service_signature` | `false` | Refuses RPC without a valid service signature |

The default `trusted_proxies` are `127.0.0.0/8`, `::1/128`, `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16` and
`fc00::/7`. The `security_headers` are sent as `x-content-type-options: nosniff`, `x-frame-options: SAMEORIGIN`
and `referrer-policy: strict-origin-when-cross-origin`; set a header to `nil` in the Hash to stop sending it.

---

## Production checklist

- [ ] `LYN_APP_SECRET` is set to a long random value, and it is not in Git.
- [ ] `APP_ENV=production` (or `RACK_ENV`/`RAILS_ENV`/`LYN_ENV`) is set, so a missing secret fails loudly.
- [ ] Hot reload is off (`config.hot_reload = false`, or `lynr serve --no-hot`).
- [ ] The site is served over HTTPS, so cookies get `Secure`. If HTTPS ends at a proxy, the proxy is in
      `trusted_proxies` and sends `X-Forwarded-Proto: https`.
- [ ] Every page, server function and endpoint that shows or changes private data has `auth`.
- [ ] Login, sign-up and password-reset endpoints have `rate_limit`.
- [ ] Nothing changes data in response to a `GET`.
- [ ] Session `ttl` is as short as your users will accept.

---

## Common mistakes

- **Storing the password itself, or a fast hash of it** (`Digest::SHA256.hexdigest(password)`). Use
  `Lyn::Auth.hash_password`: it is salted and deliberately slow.
- **Comparing secrets with `==`.** Use `Lyn::Auth.secure_compare(a, b)` or `verify_csrf`, which take the same time
  no matter where the strings differ.
- **No `LYN_APP_SECRET` in production.** Signing a session raises. In development a missing secret means
  everybody is signed out on every restart.
- **Committing `.env`.** Anyone with the repository can then sign admin cookies.
- **Protecting the page but not the server function.** Each server function needs its own `auth`; anyone can call
  `/_lyn/rpc` without opening the page.
- **Expecting `auth` to work under `lynr serve` without a session middleware.** With no middleware, nobody is ever
  signed in, so every `auth` answers 401. Start the app from a `server.rb` as in [step 2](#step-2-turn-on-sessions-serverrb).
- **Signing other tokens with `encode_session`.** They become valid session cookies. Use a separate HMAC key.
- **Putting private data in the session.** It is signed, not encrypted: anyone holding the cookie can read it.
- **Expecting logout to end a stolen session.** It only clears the cookie in that browser. Keep `ttl` short; change
  the secret to sign everyone out.
- **Getting 403 "Cross-site request refused" from your own front-end** on another origin or port
  (`localhost:5173` calling `localhost:8080`). Add that origin to `config.allowed_origins`.
- **Getting 403 "Missing X-Lyn-Rpc header" or 415 when calling `/_lyn/rpc` yourself.** Send
  `Content-Type: application/json` and `X-Lyn-Rpc: 1`, as the runtime does. With a `csrf_verifier`, 419 means the
  token is missing or doesn't match: reload the page to get a fresh one.
- **Redirecting to `?next=` without checking it.** Only accept paths that start with a single `/`.

## Next steps

- [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md): built-in admin UI, login + localhost quick picker, Permission Objects, Roles, and User Groups.
- [Mail](mail.md): welcome emails and a password-reset link that can only be used once.
- [Endpoints](endpoints.md): more about `route`, `validate` and middleware.
- [Rails integration](rails-integration.md): Devise / Warden users inside Rails.
- [Microservices](microservices.md): signed calls between Lyn services.
- [Concepts](concepts.md): how pages, server functions and endpoints fit together.
