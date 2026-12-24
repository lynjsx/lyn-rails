# JSON Endpoints, Validation & Middleware

An **endpoint** is a Ruby method that answers one URL, such as `GET /api/todos`. You write it in a `.lynr` file,
put `route "..."` above it, and Lyn calls it when a request for that URL arrives. Whatever the method returns
goes back to the client, usually as JSON.

Use an endpoint when something that is **not** one of your own pages needs to talk to your app:

| You want to... | Use |
| --- | --- |
| Show HTML to a person in a browser | a [page](pages.md) |
| Run Ruby when a button on one of your pages is clicked | a server function, called from an event handler (see [components](components.md)) |
| Answer `curl`, a mobile app, another server, a webhook, a plain HTML `<form>`, or a front-end built with another tool | an **endpoint** (this guide) |

If these words are new, [concepts](concepts.md) explains pages, server functions and endpoints side by side.

This guide covers:

- [Your first endpoint](#your-first-endpoint)
- [Defining HTTP Endpoints (`route`)](#defining-http-endpoints-route)
- [Where the method's arguments come from](#where-the-methods-arguments-come-from)
- [What an endpoint can return](#what-an-endpoint-can-return)
- [Use case: a JSON API for todos](#use-case-a-json-api-for-todos)
- [Built-In `validate()`](#built-in-validate)
- [Error responses](#error-responses)
- [Protecting endpoints](#protecting-endpoints-auth-and-rate_limit)
- [Named middleware (`middleware :name`)](#named-middleware)
- [Middleware Pipeline (`app.use`)](#middleware-pipeline-appuse)
- [Testing endpoints](#testing-endpoints)
- [Common mistakes](#common-mistakes) and [Next steps](#next-steps)

---

## Your first endpoint

Create a file anywhere under `ui/`. A folder such as `ui/api/` keeps endpoints apart from pages:

```ruby
# ui/api/hello.lynr
route "/api/hello", methods: ["GET"]
def hello(name = "world")
  { message: "Hello, #{name}!", time: Time.now.utc.iso8601 }
end
```

What happens:

- `route "/api/hello", methods: ["GET"]` tells Lyn: "when a `GET` request for `/api/hello` arrives, call the
  method below me".
- `name` is filled from the query string (`?name=Ada`). When the request has no `name`, Ruby's default
  `"world"` is used.
- The method returns a Ruby `Hash`. Lyn turns it into JSON and sends it with status `200 OK`.

Start the dev server (`lynr serve .`) and call it from another terminal:

```bash
$ curl -i http://127.0.0.1:8080/api/hello
HTTP/1.1 200 OK
content-type: application/json; charset=utf-8

{"message":"Hello, world!","time":"2026-12-16T04:28:30Z"}

$ curl http://127.0.0.1:8080/api/hello?name=Ada
{"message":"Hello, Ada!","time":"2026-12-16T04:28:30Z"}
```

In the `curl -i` outputs of this guide, some headers are left out to keep them short: `content-length`,
`connection`, and the `x-content-type-options`, `x-frame-options` and `referrer-policy` headers that Lyn adds to
every response.

`lynr serve` reloads `.lynr` files when you save them, so you can edit the endpoint and call it again without a
restart.

---

## Defining HTTP Endpoints (`route`)

`route` goes directly above a **lowercase** method. (A method whose name starts with a capital letter is a
component, not an endpoint.) It takes one path and `method:` or `methods:` (`GET`, which it is without one, `POST`, `PUT`,
`PATCH`, `DELETE`, `HEAD`, `OPTIONS` or `ANY`), written out in the file: another option or an unknown method is an error.

```ruby
# ui/api/orders.lynr  (needs an "orders" table with id and status columns)
route "/api/orders", methods: ["GET"]
def list_orders(req)
  status = req.query["status"]
  q = Db.table("orders").order_by("id", :desc)
  q.where("status", status) if status && !status.empty?
  { orders: q.get }
end

route "/api/orders/:id", methods: ["POST", "PATCH"]
auth "orders:write"
rate_limit max: 30, per: 60
def update_order(req, id)
  clean = validate(req.json, { status: "required|in:pending,paid,shipped" })
  Db.table("orders").where("id", id.to_i).update(status: clean["status"])
  { order: Db.table("orders").where("id", id.to_i).first }
end
```

The parts:

| Part | What it does |
| --- | --- |
| `route "/path"` | The URL path. Without `methods:` the endpoint answers `GET` only. |
| `methods: ["POST", "PATCH"]` | The HTTP methods it answers. `method: "POST"` (one string) works too. `"ANY"` matches every method. |
| `:id` or `{id}` in the path | A **path parameter**: it matches one path segment (anything but `/`) and is passed to the argument named `id`. |
| `auth`, `rate_limit` | Optional guards (see [Protecting endpoints](#protecting-endpoints-auth-and-rate_limit)). |

`route`, `auth` and `rate_limit` can come in any order, but they must sit **directly** above the `def`. Comments
between them are fine. Any other statement in between (for example a constant such as `LIMIT = 5`) cancels them.

How Lyn picks the endpoint for a request:

1. A trailing slash is ignored: `/api/todos/` is the same as `/api/todos`.
2. For `GET` requests, files in `public/` come first: a file `public/api/todos` would be served instead of your
   endpoint.
3. Paths without parameters are tried before paths with parameters, so `/api/todos/stats` wins over
   `/api/todos/:id`.
4. Endpoints are tried before pages. A page and an endpoint can share a path when their methods differ, for
   example a `/login` page (`GET`) and a `/login` endpoint (`POST`).
5. When nothing matches, the answer is `404` with the HTML body `<h1>404 Not Found</h1>` (or your `NotFound`
   page). A known path with the wrong method, such as `PUT /api/todos` when only `GET` and `POST` exist, is also
   that HTML `404`, not a `405`.

> **Inside a Rails app**, Lyn's Rails middleware only answers `/_lyn/...` paths (server-function calls, live
> updates, assets, Studio). Write JSON APIs there as Rails controllers. `route` endpoints are served when Lyn runs
> on its own (`lynr serve`, or your own `server.rb` as shown [below](#middleware-pipeline-appuse)).

---

## Where the method's arguments come from

Lyn looks at the **names** of your method's arguments and fills each one:

| Argument name | Gets |
| --- | --- |
| `req` or `request` | The request object (`Lyn::Http::Request`, described below) |
| a path parameter name (`id` for `/api/todos/:id`) | That part of the URL, converted to the parameter's type |
| `file` or `upload` | The uploaded file with that field name (or else the first upload) |
| `files` | A Hash of every uploaded file (see [uploads & storage](uploads-and-storage.md)) |
| any other name | The value with that name from the query string, the form body, or the JSON body |

When a value is missing, a required argument (`def show(id)`) gets `nil`, and an optional one
(`def hello(name = "world")`) keeps its default. Keyword arguments (`def search(q:, page: 1)`) are filled the same
way.

```ruby
route "/api/notes/:id", method: "GET"
def note(id: Integer, full: false)  # /api/notes/5?full=1 -> id = 5, full = true
  Lyn::Db.table("notes").where("id", id).first || raise(Lyn::RpcError.new("Note not found", 404))
end
```

A parameter is typed by its default: `Integer`/`Float`/`String` (required), or a literal such as `0`, `1.5`,
`true`. A value of the wrong type, or a missing required one, answers `400` (`/api/notes/abc`); untyped values from
the URL and forms stay Strings, and JSON values keep their JSON type.

### The request object (`req`)

| Method | Returns |
| --- | --- |
| `req.method` | `"GET"`, `"POST"`, ... |
| `req.path` | `"/api/todos/3"` |
| `req.query` | Query-string values: `{"done" => "true"}`. A key given more than once keeps its last value (`?a=1&a=2` is `{"a" => "2"}`), and brackets are part of the name (`?tag[]=x` is `{"tag[]" => "x"}`) |
| `req.query_all` | Every value of each key, in order: `?a=1&a=2&tag[]=x` is `{"a" => ["1", "2"], "tag[]" => ["x"]}` |
| `req.params` | The query string merged with the form or JSON body (path parameters are not included) |
| `req.json` | The parsed JSON body, or `nil` when the body is empty. A body that isn't valid JSON is a `400` (see [error responses](#error-responses)) |
| `req.raw_body` | The body exactly as received |
| `req.header("x-api-key")` | One request header (name in any case), or `nil` |
| `req.content_type` | The `Content-Type` header |
| `req.cookies` | `{"name" => "value"}` |
| `req.remote_ip` | The client's IP address (see `trusted_proxies` in the [security settings](auth-and-middleware.md#security-settings-lynconfig)) |
| `req.https?` | Whether the request came over HTTPS |
| `req.user` | The signed-in user, when a session middleware found one (see [auth](auth-and-middleware.md)) |
| `req.files`, `req.file("avatar")` | Uploaded files from a `multipart/form-data` body |

---

## What an endpoint can return

| Return value | The client receives |
| --- | --- |
| a `Hash` or an `Array` | JSON, status `200` |
| a `String`, a number, `true`, `nil` | That value as JSON (`"text"`, `42`, `true`, `null`), status `200` |
| a `Lyn::Http::Response` | Exactly that response: your status code, headers and body |

Build a `Lyn::Http::Response` when you need another status code, a header, HTML, plain text, or a redirect:

```ruby
# ui/api/health.lynr
route "/api/health", methods: ["GET"]
def health_check
  Lyn::Http::Response.json(
    { ok: true, ruby: RUBY_VERSION },
    status: 200,
    headers: { "cache-control" => "no-store" }
  )
end
```

```bash
$ curl -i http://127.0.0.1:8080/api/health
HTTP/1.1 200 OK
content-type: application/json; charset=utf-8
cache-control: no-store

{"ok":true,"ruby":"4.0.7"}
```

All the ways to build a response:

```ruby
Lyn::Http::Response.json({ id: 1 }, status: 201)                   # JSON
Lyn::Http::Response.html("<p>Saved!</p>")                          # HTML
Lyn::Http::Response.text("pong")                                   # plain text
Lyn::Http::Response.redirect("/dashboard")                         # 302 redirect (status: 301, 303 ... also work)
Lyn::Http::Response.redirect(provider_url, allow_external: true)   # another site: only when you say so
Lyn::Http::Response.new("", status: 204)                           # no body at all
Lyn::Http::Response.json({ ok: true }, headers: { "x-request-id" => "abc" })
```

Good to know:

- Header names are stored in lowercase. Line breaks inside a header value are removed, so a value built from user
  input cannot add extra headers.
- A response holds **one value per header name**, so one response can set only one cookie with `set-cookie`.
- `Response.html` sends your string as it is. If the string contains anything a user typed, escape that part with
  `Lyn::Runtime::RawHtml.escape(text)` first, or a user could inject HTML and scripts into your page.

---

## Use case: a JSON API for todos

A complete API that lists, shows, creates, updates and deletes todos, stored in SQLite with
[Lyn's database layer](database.md). `lyn.json` names the bootstrap file, which runs once when the app starts
(`lynr new` writes both):

```json
{
  "sources": ["ui"],
  "pages": "ui/pages",
  "cache": ".lyn-cache",
  "navigation": "spa",
  "public": "public",
  "bootstrap": "app/boot.rb"
}
```

```ruby
# app/boot.rb — runs once when the app starts
Lyn::Db.register do
  Lyn::Db.connect(File.expand_path("../database/app.sqlite", __dir__))
end

Lyn::Db::Migrator.new.run([
  ["001_create_todos", <<~SQL]
    CREATE TABLE todos (
      id    INTEGER PRIMARY KEY AUTOINCREMENT,
      title TEXT    NOT NULL,
      done  INTEGER NOT NULL DEFAULT 0
    );
  SQL
])
```

(The SQLite driver runs the `sqlite3` command-line tool, which macOS and most Linux systems already have.)

Now the five endpoints. Two share the path `/api/todos` and three share `/api/todos/:id`: the HTTP method decides
which one runs.

```ruby
# ui/api/todos.lynr

# GET /api/todos            -> every todo
# GET /api/todos?done=true  -> only finished todos
route "/api/todos", methods: ["GET"]
def list_todos(done = nil)
  query = Db.table("todos").order_by("id")
  query.where("done", done == "true" ? 1 : 0) unless done.nil?
  { todos: query.get }
end

# GET /api/todos/3
route "/api/todos/:id", methods: ["GET"]
def show_todo(id)
  todo = Db.table("todos").where("id", id.to_i).first
  return Lyn::Http::Response.json({ ok: false, error: "Todo not found" }, status: 404) if todo.nil?

  { todo: todo }
end

# POST /api/todos   body: {"title": "Buy milk"}
route "/api/todos", methods: ["POST"]
def create_todo(req)
  clean = validate(req.params, { title: "required|string|max:200" })
  id = Db.table("todos").insert(title: clean["title"].strip, done: 0)
  todo = Db.table("todos").where("id", id).first
  Lyn::Http::Response.json({ todo: todo }, status: 201)
end

# PATCH /api/todos/3   body: {"done": true} and/or {"title": "..."}
route "/api/todos/:id", methods: ["PATCH"]
def update_todo(req, id)
  todo = Db.table("todos").where("id", id.to_i).first
  return Lyn::Http::Response.json({ ok: false, error: "Todo not found" }, status: 404) if todo.nil?

  clean = validate(req.params, { title: "string|max:200", done: "in:true,false" })
  changes = {}
  changes[:title] = clean["title"].strip if clean.key?("title")
  changes[:done] = clean["done"].to_s == "true" ? 1 : 0 if clean.key?("done")
  Db.table("todos").where("id", todo["id"]).update(changes) unless changes.empty?

  { todo: Db.table("todos").where("id", todo["id"]).first }
end

# DELETE /api/todos/3
route "/api/todos/:id", methods: ["DELETE"]
def delete_todo(id)
  Db.table("todos").where("id", id.to_i).delete
  Lyn::Http::Response.new("", status: 204)
end
```

A session with `curl`, with the real answers:

```bash
# Create two todos: 201 Created, and the new row comes back
$ curl -i -X POST http://127.0.0.1:8080/api/todos \
    -H "Content-Type: application/json" -d '{"title": "Buy milk"}'
HTTP/1.1 201 Created
content-type: application/json; charset=utf-8

{"todo":{"id":1,"title":"Buy milk","done":0}}

$ curl -X POST http://127.0.0.1:8080/api/todos \
    -H "Content-Type: application/json" -d '{"title": "Write docs"}'
{"todo":{"id":2,"title":"Write docs","done":0}}

# List them
$ curl http://127.0.0.1:8080/api/todos
{"todos":[{"id":1,"title":"Buy milk","done":0},{"id":2,"title":"Write docs","done":0}]}

# Mark the first one done, then list only finished todos
$ curl -X PATCH http://127.0.0.1:8080/api/todos/1 \
    -H "Content-Type: application/json" -d '{"done": true}'
{"todo":{"id":1,"title":"Buy milk","done":1}}

$ curl "http://127.0.0.1:8080/api/todos?done=true"
{"todos":[{"id":1,"title":"Buy milk","done":1}]}

# Bad input: 422, with a list of problems for each field
$ curl -i -X POST http://127.0.0.1:8080/api/todos \
    -H "Content-Type: application/json" -d '{}'
HTTP/1.1 422 Unprocessable Entity
content-type: application/json; charset=utf-8

{"ok":false,"error":"Validation failed","data":{"errors":{"title":["is required"]}}}

$ curl -X POST http://127.0.0.1:8080/api/todos \
    -H "Content-Type: application/json" -d '{"title": 42}'
{"ok":false,"error":"Validation failed","data":{"errors":{"title":["must be a string"]}}}

$ curl -X PATCH http://127.0.0.1:8080/api/todos/1 \
    -H "Content-Type: application/json" -d '{"done": "maybe"}'
{"ok":false,"error":"Validation failed","data":{"errors":{"done":["must be one of: true, false"]}}}

# A todo that doesn't exist
$ curl -i http://127.0.0.1:8080/api/todos/99
HTTP/1.1 404 Not Found
content-type: application/json; charset=utf-8

{"ok":false,"error":"Todo not found"}

# Delete: 204 No Content, empty body
$ curl -i -X DELETE http://127.0.0.1:8080/api/todos/2
HTTP/1.1 204 No Content

# The same endpoint also accepts a plain HTML form (application/x-www-form-urlencoded)
$ curl -X POST http://127.0.0.1:8080/api/todos -d 'title=From a form'
{"todo":{"id":3,"title":"From a form","done":0}}
```

Things worth noticing:

- `create_todo` reads `req.params`, so it accepts JSON **and** form posts with no extra code.
- `validate` returns only the fields you listed. A client that sends `{"title": "x", "done": 1, "id": 99}` to
  `create_todo` cannot set `done` or `id`, because `clean` holds `title` only.
- SQLite has no boolean type, so `done` is stored and returned as `0` or `1`.

---

## Built-In `validate()`

`validate(data, rules)` checks a Hash (usually `req.params` or `req.json`) against your rules:

- When every rule passes, it returns a new Hash with **only the fields named in the rules** (with String keys).
  Fields you didn't list are dropped.
- When a rule fails, it raises `Lyn::ValidationError`. If you don't rescue it, the client gets **HTTP 422**
  with every problem, grouped by field:

```json
{"ok":false,"error":"Validation failed","data":{"errors":{"email":["must be a valid email"],"password":["is required"]}}}
```

Write the rules as one string separated by `|` (`"required|string|max:200"`) or as an array
(`["required", "min:8"]`).

| Rule | Passes when |
| --- | --- |
| `required` | The value is present: not `nil`, not a blank string, not an empty array |
| `string` | The value is a String (or missing) |
| `int` / `integer` | The value is an Integer or a String of digits such as `"42"` or `"-3"` (or missing) |
| `email` | The value looks like `name@domain.tld` (a format check only; it doesn't prove the address exists) |
| `numeric` | The value is a number or a String such as `"4.5"` (or missing) |
| `boolean` | `true`, `false`, `0`, `1`, `"0"`, `"1"`, `"true"` or `"false"` (or missing) |
| `array` | The value is an Array (or missing) |
| `min:N` | With `integer`/`numeric` (or a number given): at least N. Strings: at least N characters. Arrays: N items |
| `max:N` | With `integer`/`numeric` (or a number given): at most N. Strings: at most N characters. Arrays: N items |
| `in:a,b,c` | The value, as a string, is one of the listed values |
| `nullable` | An empty text for a number, a `boolean` or an `in:` choice is `nil`: a form sends an empty field as `""`. (A field is optional unless `required`) |
| `sometimes` | Accepted and ignored |

Only `required` rejects a missing field. A field without `required` may be left out, and its other rules only run
when it is there:

```ruby
validate({}, { nickname: "string|max:20" })           # => {}  (passes)
validate({ "age" => 17 }, { age: "integer|min:18" })  # raises: {"age" => ["must be at least 18"]}
```

Two things to know:

1. **With `integer` or `numeric`, `min` and `max` compare the number.** Form and query values are Strings, so
   `validate({ "age" => "17" }, { age: "integer|min:18" })` fails with `"must be at least 18"`, and
   `"999"` fails `integer|max:10`. Without a numeric rule, a String's length is checked.
2. **A rule name Lyn doesn't know raises `ArgumentError`** (a 500 in production, so you see it while testing):
   a typo such as `"requred"` can't silently check nothing.

### Showing validation errors on an HTML form

A JSON 422 is right for API clients, but a person who submitted an HTML form would see raw JSON in the browser.
Catch the error and answer with HTML instead:

```ruby
# ui/api/contact.lynr
route "/contact", methods: ["POST"]
def contact(req)
  begin
    clean = validate(req.params, { email: "required|email", message: "required|string|max:2000" })
  rescue Lyn::ValidationError => e
    # e.errors is a Hash: {"email" => ["must be a valid email"], ...}
    problems = e.errors.map { |field, list| "#{field} #{list.join(', ')}" }.join(". ")
    return Lyn::Http::Response.html(
      "<p>#{Lyn::Runtime::RawHtml.escape(problems)}</p><p><a href=\"/contact\">Go back</a></p>",
      status: 422
    )
  end

  # ... save clean["email"] and clean["message"] ...
  Lyn::Http::Response.redirect("/contact/thanks")
end
```

```bash
$ curl -X POST http://127.0.0.1:8080/contact -d 'email=nope&message=Hi'
<p>email must be a valid email</p><p><a href="/contact">Go back</a></p>
```

> Put the `rescue` inside a `begin ... end` block, as above. A method-level rescue
> (`def contact(req) ... rescue ... end`) does not compile correctly in `.lynr` files yet.

---

## Error responses

Every error Lyn produces for an endpoint is JSON with `"ok": false` and an `"error"` message:

| Status | When | Body |
| --- | --- | --- |
| `401` | `auth` is above the endpoint and nobody is signed in | `{"ok":false,"error":"Authentication required","data":null}` |
| `403` | The user lacks the ability named in `auth "..."` | `{"ok":false,"error":"Forbidden (orders:write required)","data":null}` |
| `403` | A browser sent `POST`/`PATCH`/`PUT`/`DELETE` from another site | `{"ok":false,"error":"Cross-site request refused"}` |
| `400` | `req.json` or `req.params` read a JSON body that isn't valid JSON, is nested deeper than 64 levels, or has a number no Float holds (`1e400`) or with more than 400 digits | `{"ok":false,"error":"Invalid JSON body: nested deeper than 64 levels","data":null}` |
| `413` | The body is larger than `config.max_body_bytes` (10 MiB by default), or a JSON body (and every server function call) larger than `config.max_json_bytes` (1 MiB by default), or a form with more than 20,000 fields | `{"ok":false,"error":"Request body too large"}` |
| `422` | `validate` failed | `{"ok":false,"error":"Validation failed","data":{"errors":{...}}}` |
| `429` | `rate_limit` was exceeded | `{"ok":false,"error":"Rate limit exceeded for login()","data":{"retry_after":60}}` |
| `500` | Your code raised any other exception, also one that isn't a `StandardError` (a `SystemStackError` from a recursion that never ends), or returned data nested deeper than 100 levels | see below |

To answer with an error status of your own, raise `Lyn::RpcError.new(message, status)`. This is handy deep inside
helper methods, where returning a response is awkward:

```ruby
# ui/api/books.lynr
route "/api/books/:isbn", methods: ["GET"]
def find_book(isbn)
  raise Lyn::RpcError.new("No book with ISBN #{isbn}", 404) unless isbn == "978-0132350884"

  { isbn: isbn, title: "Clean Code" }
end
```

```bash
$ curl -i http://127.0.0.1:8080/api/books/123
HTTP/1.1 404 Not Found
content-type: application/json; charset=utf-8

{"ok":false,"error":"No book with ISBN 123","data":null}
```

`Lyn::RpcError.new(message, status, data: { ... })` also fills `"data"`.

**Invalid JSON.** A JSON body is read when your code asks for it (`req.json`, `req.params`, or a server function
call). Lyn answers `400` for anything it can't read, so a broken body never looks like an empty one:

```bash
$ curl -i -X POST http://127.0.0.1:8080/api/todos -H 'Content-Type: application/json' -d '{"title":'
HTTP/1.1 400 Bad Request
content-type: application/json; charset=utf-8

{"ok":false,"error":"Invalid JSON body: unexpected end of input","data":null}
```

(After `Invalid JSON body:` comes the JSON parser's own message, which depends on the Ruby version.)

A string with half of a UTF-16 surrogate pair (`"\ud800"`, which JavaScript strings can hold) is read with U+FFFD in
its place. In what Lyn sends (JSON responses, server function results, the state in a page), `NaN` and `Infinity`,
which JSON can't write, become `null`.

**Unexpected exceptions (500).** Take an endpoint that raises by mistake:

```ruby
# ui/api/oops.lynr
route "/api/oops", methods: ["GET"]
def oops
  raise "database password is hunter2"
end
```

- In development (hot reload on, the default for `lynr serve`), the client sees the message and the `.lynr`
  line, to help you debug:

  ```json
  {"ok":false,"error":"database password is hunter2","exception":"RuntimeError","trace":["ui/api/oops.lynr:4:in 'Lyn::Compiled::M_Oops_01b5799b4e4a.oops'"]}
  ```

- In production (hot reload off: `lynr serve --no-hot`, or `config.hot_reload = false`), the client only sees
  `{"ok":false,"error":"Internal Server Error"}`. The message and the `.lynr` lines are printed to stderr
  instead (`config.error_logger` decides where they go).

Never run production with hot reload on: exception messages can contain secrets, as this one does.

---

## Protecting endpoints (`auth` and `rate_limit`)

Endpoints use the same guards as pages and server functions:

```ruby
# ui/api/admin.lynr — only users allowed to "users:delete" may call this
auth "users:delete"
route "/api/users/:id", methods: ["DELETE"]
def delete_user(id)
  Db.table("users").where("id", id.to_i).delete
  Lyn::Http::Response.new("", status: 204)
end

# Any signed-in user, at most 10 calls a minute per IP address
auth
rate_limit max: 10, per: 60
route "/api/reports", methods: ["POST"]
def create_report(req)
  clean = validate(req.params, { title: "required|string|max:100" })
  { ok: true, report: clean["title"] }
end
```

`auth` needs to know who is signed in, so it only works once a session middleware is installed. The
[auth guide](auth-and-middleware.md) walks through sign-up, login, sessions, abilities and rate limiting step by
step.

Endpoints that change data (`POST`, `PATCH`, `PUT`, `DELETE`) are also protected against cross-site requests
automatically: see [Cross-Site Request Protection](auth-and-middleware.md#cross-site-request-protection).

---

## Named middleware

```ruby
# app/boot.rb ("bootstrap": "app/boot.rb" in lyn.json)
Lyn::Middleware.define(:verified) do |req, next_fn|
  next Lyn::Http::Response.redirect("/verify") unless req.user && req.user["verified"]
  next_fn.call(req)
end
```

```ruby
# ui/pages/billing/layout.lynr: every page in ui/pages/billing/ and the folders below it
middleware :verified
def Layout(children:)
  return <main>{children}</main>
end
```

```ruby
# Above an endpoint or a server function too (also for its calls through /_lyn/rpc), and with classes
middleware :verified, AuditLog
def pay_invoice(id)
  Db.table("invoices").where("id", id.to_i).update("paid" => 1)
end
```

```json
{ "sources": ["ui"], "pages": "ui/pages", "bootstrap": "app/boot.rb", "middleware": ["request_log"] }
```

The names in `lyn.json` run around every request, the layouts' next (outermost first), then the page's own, left to
right; `auth`, `permission` and `rate_limit` are checked after them. A name nobody defined answers 500 instead of being
skipped, and a `Response` a middleware gives for a server function refuses the call with that status.

---

## Middleware Pipeline (`app.use`)

**Middleware** is code that runs around **every** request, before and after Lyn finds the page or endpoint. Use
it for work that applies to many URLs at once: logging, API keys, extra headers, loading the signed-in user.

A middleware receives the request and `next_fn`. Calling `next_fn.call(req)` runs the rest of the app (the next
middleware, then Lyn) and gives back its response. A middleware must return a response: either that one (changed
or not), or one of its own, which stops the request there.

### Where to add middleware: your own `server.rb`

With `lynr serve`, use [named middleware](#named-middleware). `app.use` is for an app you start from a Ruby file of
your own:

```ruby
# server.rb
require "lyn_ruby"

config = Lyn::Config.load_file(__dir__)
config.hot_reload = !Lyn::Auth.production?
app = Lyn::Http::App.new(Lyn::Project.new(config))

# 1. Log every request: method, path, status and how long it took
app.use do |req, next_fn|
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  res = next_fn.call(req)
  ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round(1)
  puts "#{req.method} #{req.path} -> #{res.status} (#{ms} ms)"
  res
end

# 2. Paths under /api/partner/ need the secret API key in an X-Api-Key header
app.use do |req, next_fn|
  if req.path.start_with?("/api/partner/")
    given = req.header("x-api-key").to_s
    unless Lyn::Auth.secure_compare(given, Lyn::Env.require!("PARTNER_API_KEY"))
      next Lyn::Http::Response.json({ ok: false, error: "Invalid API key" }, status: 401)
    end
  end
  next_fn.call(req)
end

# 3. Let the front-end at FRONTEND_ORIGIN read GET responses from /api/ with fetch()
frontend = Lyn::Env.get("FRONTEND_ORIGIN", "http://localhost:5173")
app.use do |req, next_fn|
  res = next_fn.call(req)
  if req.path.start_with?("/api/") && req.header("origin") == frontend
    res["access-control-allow-origin"] = frontend
    res["vary"] = "Origin"
  end
  res
end

Lyn::Http::DevServer.new(app, port: Integer(ENV.fetch("PORT", "8080"))).start
```

```ruby
# ui/api/partner.lynr — only callers with the right X-Api-Key header get here
route "/api/partner/todos", methods: ["GET"]
def partner_todos
  { todos: Db.table("todos").select("id", "title").get }
end
```

Start it with `PARTNER_API_KEY=s3cret-partner-key ruby server.rb` (or `bundle exec ruby server.rb` when your app
has a Gemfile), then:

```bash
$ curl -i http://127.0.0.1:8080/api/partner/todos
HTTP/1.1 401 Unauthorized
content-type: application/json; charset=utf-8

{"ok":false,"error":"Invalid API key"}

$ curl -H "X-Api-Key: s3cret-partner-key" http://127.0.0.1:8080/api/partner/todos
{"todos":[{"id":1,"title":"Buy milk"},{"id":3,"title":"From a form"}]}

$ curl -i -H "Origin: http://localhost:5173" http://127.0.0.1:8080/api/todos
HTTP/1.1 200 OK
content-type: application/json; charset=utf-8
access-control-allow-origin: http://localhost:5173
vary: Origin

{"todos":[{"id":1,"title":"Buy milk","done":1},{"id":3,"title":"From a form","done":0}]}
```

The server's terminal shows one log line per request:

```text
GET /api/partner/todos -> 401 (0.0 ms)
GET /api/partner/todos -> 200 (3.3 ms)
GET /api/todos -> 200 (3.5 ms)
```

How it works:

- `Lyn::Config.load_file(__dir__)` reads `lyn.json`, as `lynr serve` does. Change settings on `config`
  **before** `Lyn::Project.new(config)`: that is when the project is built and `app/boot.rb` runs.
- `app.use` takes a block, or any object with a `call(req, next_fn)` method (a lambda, for example).
- Middleware runs in the order you add it. The logger was added first, so it sees the request first and the
  response last, and its timing includes the other middleware.
- Inside an `app.use do ... end` block, stop early with `next response`, not `return`. (`return` inside a block
  raises `LocalJumpError`.)
- `Lyn::Auth.secure_compare` compares two strings in constant time, so an attacker can't guess a key one
  character at a time by measuring how long the check takes. Use it instead of `==` for secrets.
- Middleware runs for every request: pages, endpoints, server-function calls (`/_lyn/rpc`), static files and
  Studio. Check `req.path` when it should only apply to some of them.
- Lyn's security headers (`x-content-type-options`, `x-frame-options`, `referrer-policy`) are added after all
  middleware has run, and only for headers your code hasn't set.
- The CORS example only lets another site **read** `GET` responses. Lyn never answers CORS preflight (`OPTIONS`)
  requests, and refuses cross-site `POST`/`PATCH`/`PUT`/`DELETE` from browsers unless the origin is listed in
  `config.allowed_origins` (see [Cross-Site Request Protection](auth-and-middleware.md#cross-site-request-protection)).

`Lyn::Http::DevServer` is the same small server `lynr serve` uses. `Lyn::Http::App` is also a Rack application
(it has `call(env)`), so a Rack server can run the same `app` object.

The most common middleware of all, the one that reads the session cookie, is covered in the
[auth guide](auth-and-middleware.md#step-2-sessions-are-on).

---

## Testing endpoints

`Lyn::Testing::AppTester` sends requests to your app inside the test process: no server, no network.

```ruby
# test/todos_api_test.rb — run with: ruby test/todos_api_test.rb
require "minitest/autorun"
require "lyn_ruby"

class TodosApiTest < Minitest::Test
  def setup
    @app = Lyn::Testing::AppTester.from_config(File.expand_path("..", __dir__))
  end

  def test_create_then_read_a_todo
    created = @app.post_json("/api/todos", { title: "Write tests" }).assert_status(201)
    id = created.json["todo"]["id"]

    @app.get("/api/todos/#{id}").assert_ok.assert_json_path("todo.title", "Write tests")
  end

  def test_title_is_required
    res = @app.post_json("/api/todos", {}).assert_status(422)
    assert_equal ["is required"], res.json["data"]["errors"]["title"]
  end
end
```

```text
2 runs, 1 assertions, 0 failures, 0 errors, 0 skips
```

(`assert_status` and the other `assert_*` helpers of the response raise on failure, but Minitest doesn't count
them as assertions.) These tests use the same database as `app/boot.rb` sets up. More helpers, such as
`acting_as(user)` and `post_multipart`, are covered in [testing](cli-lsp-testing.md).

---

## Common mistakes

- **Expecting numbers from the URL or a form.** `id` in `/api/todos/:id` is `"3"`, not `3`. Call `.to_i`.
- **Using `min:`/`max:` on numbers that arrive as text without `integer` or `numeric`.** They count characters
  then. See [Built-In `validate()`](#built-in-validate).
- **Putting code between `route` and `def`.** Only comments may sit between the annotations and the method.
- **Sending JSON without `Content-Type: application/json`.** `req.json` parses the body anyway, but `req.params`
  and named arguments only read JSON when the content type says it is JSON. With `curl`, add
  `-H "Content-Type: application/json"`.
- **Expecting a `405` or a JSON `404`** for a wrong method or an unknown path. Lyn answers both with its HTML
  `404`.
- **Using `return` in an `app.use` block.** Use `next`.
- **Leaving hot reload on in production.** Error messages and stack traces would be shown to every client.

## Next steps

- [Auth, sessions, CSRF & OAuth](auth-and-middleware.md): sign users in and protect endpoints with `auth`.
- [Database](database.md): the query builder used in the todo example.
- [Uploads & storage](uploads-and-storage.md): accept files in endpoints.
- [Mail](mail.md): send an email from an endpoint.
- [Concepts](concepts.md): how pages, server functions and endpoints fit together.
