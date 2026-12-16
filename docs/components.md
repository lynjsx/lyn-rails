# Components, State, `call()` & Server Functions

## The Core Rules

- **Capitalized `def Name(...)` = Component.** Returns inline JSX and renders as `<Name prop={val} />`.
- **Lowercase `def helper(...)` = Plain Ruby.**
  - Called only during SSR → stays private on the server, never exposed over HTTP.
  - Pure Ruby called inside reactive markup (`{plural(count, "item")}`) → compiled automatically to tiny browser JS (`__pe.fn.*`).
  - Called inside an event handler (`onClick={-> { save_note(text) }}`) → registered as a CSRF-protected server RPC (`POST /_lyn/rpc`) and awaited automatically — **no `async` or `await`**.
- **Only props the browser reads are shipped.** An interactive component's props go into the page only when its
  browser code (event handlers, reactive text, attributes or blocks) reads them. A prop used only while rendering
  on the server — say a user record with a password hash — never leaves the server.
- **URLs are filtered.** `href`, `src`, `action`, `formaction`, `poster`, `cite` and `xlink:href` given from an
  expression keep http(s), mailto, tel, sms, blob, relative URLs and `data:image/…`; anything else (`javascript:`)
  becomes `about:blank`, on the server and in the browser.
- **Static components ship 0 bytes of JavaScript.** If a component has no `state()`, `context()`, `live()`, `call()`, reactive `Page.*`, or event handlers, Lyn emits pure HTML only.
- **Idiomatic Ruby in the browser.** Methods like `.strip`, `.upcase`, `.downcase`, `.empty?`, `.blank?`, `.present?`, `.map`, `.select`, `.reject`, `.count`, `.sum`, `.sort_by`, `.uniq`, `.compact`, `.join`, `.split`, `.gsub`, `format(...)`, and `z_index(...)` compile to tree-shaken helpers from `runtime/dist/rb.json` — pages download ONLY the methods they use.

---

## Reactive `state()` & Derived Locals

Declare reactive variables with `state(initial)` at the top of a component. Any local variable assigned from reactive values recomputes automatically in the browser:

```ruby
def CartSummary(tax_rate: 0.08)
  items = state([
    { "id" => 1, "name" => "Ruby Mug", "price" => 18.0, "qty" => 2 },
    { "id" => 2, "name" => "Stickers", "price" => 5.0, "qty" => 1 }
  ])

  subtotal = items.sum { |it| it["price"] * it["qty"] }
  total = subtotal * (1 + tax_rate)

  return (
    <aside>
      <p>Subtotal: ${format("%.2f", subtotal)}</p>
      <p><strong>Total: ${format("%.2f", total)}</strong></p>
    </aside>
  )
end
```

---

## Local Handler Lambdas

Extract reusable handlers as Ruby lambdas (`-> { ... }` or `->(e) { ... }`) and pass them directly to JSX event attributes or call them with `.call(...)`:

```ruby
def Counter(step: 1)
  count = state(0)
  bump = -> { count += step }
  reset = -> { count = 0 }

  return (
    <div>
      <span>{count}</span>
      <button onClick={bump}>+{step}</button>
      <button onClick={reset}>Reset</button>
    </div>
  )
end
```

---

## Controlled Forms, Validation & Server RPCs

Server functions can use the built-in `validate(data, rules)` helper, which returns only validated keys and raises `Lyn::ValidationError` (HTTP `422`) on failure:

```ruby
def create_task(title, priority)
  clean = validate(
    { title: title.to_s.strip, priority: priority.to_s },
    title: "required|min:2|max:120",
    priority: "required|in:low,medium,high"
  )
  TaskStore.create(clean["title"], clean["priority"])
end

def TaskForm
  draft = state("")
  priority = state("medium")
  error = state("")

  submit = ->(e) do
    e.preventDefault()
    error = ""
    begin
      create_task(draft, priority)
      draft = ""
    rescue => ex
      error = ex.message
    end
  end

  return (
    <form onSubmit={submit}>
      <input value={draft} onInput={->(e) { draft = e.target.value }} />
      <select value={priority} onChange={->(e) { priority = e.target.value }}>
        <option value="high">High</option>
        <option value="medium">Medium</option>
        <option value="low">Low</option>
      </select>
      <button type="submit" disabled={draft.strip.empty?}>Add</button>
      {error != "" ? <p class="err">{error}</p> : nil}
    </form>
  )
end
```

---

## Reactive `call()` Wrapper (External APIs & File Upload Progress)

Eliminate `async`/`await` for external REST APIs, `File`/`Blob` multipart uploads, and browser Promise APIs using `call()` destructured into up to 6 slots:

```ruby
data, status, error, loading, run, progress = call(target, initial: nil, method: "GET", headers: {}, body: nil, lazy: nil)
```

| Slot | Variable | SSR Initial | Browser Runtime Values |
| --- | --- | --- | --- |
| `0` | `data` | `initial:` (`nil`) | Parsed JSON, text, or resolved lambda value |
| `1` | `status` | `"idle"` | `"idle"`, `"loading"`, `"success"`, `"error"` |
| `2` | `error` | `nil` | `nil` or error message string |
| `3` | `loading` | `false` | `true` while request is in flight |
| `4` | `run` | no-op | Trigger for handlers (`onClick={run}` or `run.call(payload)`) |
| `5` | `progress` | `0` | `0`–`100` upload progress via `XMLHttpRequest` for `File`/`Blob`/`FormData` |

```ruby
def AttachmentUploader
  uploaded, status, err, uploading, do_upload, progress = call("/api/upload", method: "POST")

  return (
    <div>
      <input
        type="file"
        disabled={uploading}
        onChange={->(e) { do_upload.call(e.target.files[0]) if e.target.files[0] }}
      />
      {uploading ? <progress max="100" value={progress}>{progress}%</progress> : nil}
      {status == "success" ? <p>Uploaded {uploaded["filename"]} ({uploaded["size"]} B)</p> : nil}
      {err != nil ? <p class="err">{err}</p> : nil}
    </div>
  )
end
```

---

## HTML5 Drag and Drop

All standard drag events (`onDragStart`, `onDragOver`, `onDrop`, `onDragEnd`) work natively in `.lynr` with zero custom JavaScript:

```ruby
<div
  key={col}
  class={over_col == col ? "col drop-active" : "col"}
  onDragOver={->(e) { e.preventDefault(); e.dataTransfer.dropEffect = "move" if e.dataTransfer; over_col = col if over_col != col }}
  onDrop={->(e) {
    e.preventDefault()
    over_col = ""
    id = dragging > 0 ? dragging : (e.dataTransfer ? e.dataTransfer.getData("text/plain").to_i : 0)
    dragging = 0
    tasks = move_task(id, col) if id > 0
  }}
>
  {items.map { |t|
    <article
      key={t["id"]}
      draggable="true"
      onDragStart={->(e) { dragging = t["id"]; e.dataTransfer.setData("text/plain", t["id"].to_s) if e.dataTransfer }}
      onDragEnd={-> { dragging = 0; over_col = "" }}
    >
      {t["title"]}
    </article>
  }}
</div>
```

---

## Reactive `Page.*`, SPA Navigation & Z-Index Layers

- **`Page.title("Tasks (#{open_count})")`**: sets `<title>` during SSR AND updates `document.title` reactively in the browser.
- **`Page.head('<link rel="stylesheet" href="/style.css">')`**: appends `<head>` tags during SSR or updates them reactively.
- **`Page.path`**: reads current pathname during SSR and reacts to SPA `lyn:navigated` events.
- **`navigate("/?priority=#{filter}", shallow: true)`**: updates URL & browser Back/Forward history without refetching HTML.
- **`z_index(:modal)` / `z_index_next(:modal)` / `z_index_release(:modal, z)`**: semantic stacking layers with SSR + client parity.
- **Trusted raw HTML**: `<article html={rendered_markdown}></article>` (children are forbidden on `html=` elements to prevent accidental XSS).
