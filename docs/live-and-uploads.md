# Realtime `live()`, Multipart Uploads & Guards

## Realtime `live()` Subscriptions

Bind reactive UI state to server data so changes broadcast across browsers automatically:

```ruby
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

### Deny-by-Default Channel Authorization

Every channel is denied by default until explicitly authorized via `Lyn::Live.channel`:

```ruby
# bootstrap.rb or config/initializers/lyn.rb
Lyn::Live.channel("tasks") { |user| !user.nil? }
Lyn::Live.channel("projects:*") { |user, ch| user && user["role"] == "admin" }
```

### Broadcasting Updates

Notify subscribers from any server function, background job, or ActiveRecord `LiveModel`:

```ruby
Lyn::Live.notify("tasks", { "action" => "create", "id" => task_id })
```

### Built-in Transport Features

- **Multiplexed cursor polling** (`GET /_lyn/live?channels=tasks&since=42`) with **ETag / HTTP `304 Not Modified`** when idle
- **Native Server-Sent Events (SSE)** (`GET /_lyn/live?channels=tasks&stream=1`) with `Last-Event-ID` resume
- **Cross-tab `BroadcastChannel`** sharing so sibling browser tabs reuse events without redundant requests

---

## JSON & Multipart Upload Endpoints

Attach `route` directly above any lowercase Ruby function in a `.lynr` file to expose an HTTP endpoint:

```ruby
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
  saved = file.save_to("storage/uploads/#{file.filename}")
  { "ok" => true, "filename" => file.filename, "size" => file.size, "path" => saved }
end
```

### Special Parameter Injections

Endpoints automatically inject:
- `request` / `req` → `Lyn::Http::Request`
- `file` / `upload` (or matching multipart field name) → `Lyn::Http::UploadedFile`
- `files` → Hash of all uploaded `UploadedFile`s
- Path parameters (`/api/tasks/:id`) and JSON / query / form parameters by name

---

## Declarative `auth` and `rate_limit` Guards

Protect any server RPC or HTTP endpoint with one line above `def`:

```ruby
auth :admin
rate_limit max: 20, per: 60
def purge_archive(project_id)
  # Only authenticated users with ability/role :admin, max 20 calls/min per IP
  ArchiveService.purge!(project_id)
end
```

- Unauthenticated calls return HTTP `401` (`Lyn::AuthError`).
- Missing ability/role returns HTTP `403`.
- Exceeding `rate_limit` returns HTTP `429` (`Lyn::RateLimitError`).
