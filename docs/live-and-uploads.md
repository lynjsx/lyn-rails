# Realtime `live()`, Multipart Uploads & Guards

This page is a short overview of three features that often appear together in one screen: a list that updates
live, a file upload endpoint, and the guards that protect them. Each section shows a small working example and
points to the full guide:

- Realtime `live()`: [live.md](live.md)
- Uploads, local disk and S3/R2 storage: [uploads-and-storage.md](uploads-and-storage.md)
- Endpoints and validation: [endpoints.md](endpoints.md)
- `auth`, `rate_limit` and the rest of security: [auth-and-middleware.md](auth-and-middleware.md)

## Realtime `live()` Subscriptions

`live(channel, initial)` renders data on the server and keeps it fresh in the browser. When server code calls
`live_notify(channel)`, every open page that follows that channel calls the server function again and redraws.

```ruby
# ui/pages/board.lynr
def list_tasks
  TaskBoardStore.all
end

def Board
  tasks = live("tasks", list_tasks())
  return (
    <ul>
      {tasks.map { |t| <li key={t["id"]}>{t["title"]}</li> }}
    </ul>
  )
end
```

```ruby
# bootstrap.rb (listed in lyn.json as "bootstrap": "bootstrap.rb")
module TaskBoardStore
  @tasks = [{ "id" => 1, "title" => "Write docs" }]
  def self.all = @tasks.map(&:dup)
  def self.add(title)
    @tasks << { "id" => @tasks.length + 1, "title" => title }
    Lyn::Live.notify("tasks", { "action" => "create", "id" => @tasks.length })
  end
end
```

`list_tasks` must be defined in the same `.lynr` file as `Board`: the browser calls it again by name when an event
arrives. The [live() guide](live.md) explains the three forms of `live()`, a chat example, per-record channels and
how to debug with `curl`.

### Deny-by-Default Channel Authorization

Every channel is denied by default until explicitly authorized via `Lyn::Live.channel`:

```ruby
# bootstrap.rb or config/initializers/lyn.rb
Lyn::Live.channel("tasks") { |user| !user.nil? }
Lyn::Live.channel("projects:*") { |user, ch| user && user["role"] == "admin" }
```

A browser that polls a channel nobody opened gets `"events":[]`. `*` matches one part between colons
(`"projects:*"` matches `"projects:7"`). Details: [Channel Authorization](live.md#channel-authorization).

### Broadcasting Updates

Notify subscribers from any server function, background job, or ActiveRecord `LiveModel`:

```ruby
# in bootstrap.rb, a job, a model or a console
Lyn::Live.notify("tasks", { "action" => "create", "id" => task_id })

# inside a .lynr file, the short helper does the same
live_notify("tasks", { "action" => "create", "id" => task_id })
```

The payload is visible to everyone allowed on the channel; send ids, not private data. Notifications reach only
browsers polling the same Ruby process (see [Limits to know](live.md#limits-to-know)).

### Built-in Transport Features

- **Multiplexed cursor polling** (`GET /_lyn/live?channels=tasks&since=42`): one request per page for all its
  `live()` islands, with **ETag / HTTP `304 Not Modified`** when idle and a wait that grows from 1.5 s to 10 s.
- **Native Server-Sent Events (SSE)** (`GET /_lyn/live?channels=tasks&stream=1`) with `Last-Event-ID` resume, for
  your own JavaScript and tools. Lyn's browser runtime itself polls.
- **Cross-tab `BroadcastChannel`** sharing, so events one tab receives also update your other tabs right away.

How each of these works, with real `curl` output: [Built-In Scalability Architecture](live.md#built-in-scalability-architecture).

---

## JSON & Multipart Upload Endpoints

Attach `route` directly above any lowercase Ruby function in a `.lynr` file to expose an HTTP endpoint. The return
value is sent as JSON.

```ruby
# ui/api/uploads.lynr
route "/api/health", method: "GET"
def health
  { "ok" => true, "ruby" => RUBY_VERSION }
end

route "/api/upload", method: "POST"
def upload_attachment(file)
  raise Lyn::RpcError.new("Missing file upload", 400) unless file.is_a?(Lyn::Http::UploadedFile)
  file.validate!(
    max_bytes: 5 * 1024 * 1024,
    extensions: %w[png jpg jpeg pdf txt md]
  )
  saved = file.save_to("storage/uploads/#{SecureRandom.hex(8)}-#{file.filename}")
  { "ok" => true, "filename" => file.filename, "size" => file.size, "path" => saved }
end
```

- `file.validate!` raises a validation error (HTTP 422) when the file is too big or has another extension. It also
  accepts `mimes: [...]`, which checks the declared type and, for common image and PDF types, the file's first
  bytes.
- `file.filename` is already cleaned to its last path part, so `../../etc/passwd` can't escape the folder. The
  random prefix keeps two uploads with the same name from overwriting each other.
- `save_to` creates the folder if needed. Relative paths are relative to the folder the server was started in.

Real results (from an `AppTester` run):

```text
GET  /api/health                      -> 200 {"ok":true,"ruby":"4.0.7"}
POST /api/upload  notes.txt (5 bytes) -> 200 {"ok":true,"filename":"notes.txt","size":5,"path":"storage/uploads/6ad9f40a253352cf-notes.txt"}
POST /api/upload  evil.exe            -> 422 {"ok":false,"error":"Validation failed","data":{"errors":{"file":["unsupported file extension .exe"]}}}
```

Upload progress bars in the browser, S3/R2 storage and signed URLs are covered in
[uploads-and-storage.md](uploads-and-storage.md).

### Special Parameter Injections

Endpoints fill each parameter by its name:

- `request` / `req` → the `Lyn::Http::Request` (headers, `raw_body`, `params`, `cookies`, `user`)
- `file` / `upload` (or matching multipart field name) → a `Lyn::Http::UploadedFile`
- `files` → Hash of all uploaded `UploadedFile`s, by field name
- Path parameters (`/api/tasks/:id`) and JSON / query / form parameters by name

A required parameter with no matching value is `nil`; an optional one (`def f(page = 1)`) keeps its default. See
[endpoints.md](endpoints.md) for methods, status codes and returning custom responses.

---

## Declarative `auth` and `rate_limit` Guards

Protect any server RPC, HTTP endpoint or page with one line above `def` (several lines may be stacked, together
with `route`):

```ruby
# ui/api/uploads.lynr (continued)
auth "admin"
rate_limit max: 5, per: 60
route "/api/admin/cache/clear", method: "POST"
def clear_cache
  Lyn::Cache.flush
  { "ok" => true }
end
```

- Unauthenticated calls return HTTP `401` (`Lyn::AuthError`).
- Missing ability/role returns HTTP `403`.
- Exceeding `rate_limit` returns HTTP `429` (`Lyn::RateLimitError`), counted per client IP and per function.

Real results: signed out `401`; signed in as `{"role" => "user"}` `403`; as an admin, five calls `200` and the
sixth within a minute `429 {"ok":false,"error":"Rate limit exceeded for clear_cache()","data":{"retry_after":60}}`.

`auth "admin"` and `auth :admin` mean the same. How Lyn finds the signed-in user and decides abilities:
[auth-and-middleware.md](auth-and-middleware.md).

## Next steps

- [Realtime `live()`](live.md), the complete guide.
- [Uploads and storage](uploads-and-storage.md), including upload progress and S3/R2.
- [Queue and schedule](queue-and-schedule.md): process an uploaded file in a background job with a live progress bar.
