# Common Snippets & Cookbook (Lyn Rails)

Copy-pasteable patterns for everyday tasks in `.lynr` files.

## 1. Counter with Derived State & Reactive Title

```ruby
def Counter(initial: 0)
  count  = state(initial)
  double = count * 2
  Page.title("Count: #{count}")

  return (
    <div>
      <p>{count} × 2 = {double}</p>
      <button onClick={-> { count += 1 }}>+1</button>
      <button onClick={-> { count = 0 }}>Reset</button>
    </div>
  )
end
```

## 2. Form Submit with Server Validation (`422`)

```ruby
def create_contact(name, email)
  clean = validate({ name: name, email: email }, { name: "required|min:2", email: "required|email" })
  Contact.create(name: clean["name"], email: clean["email"])
end

def ContactForm
  name  = state("")
  email = state("")
  error = state("")
  saved = state(false)

  return (
    <form onSubmit={->(e) {
      e.preventDefault
      error = ""
      begin
        create_contact(name, email)
        saved = true
        name = ""
        email = ""
      rescue => err
        error = err.message
      end
    }}>
      <input value={name} placeholder="Name" onInput={->(e) { name = e.target.value }} />
      <input value={email} placeholder="Email" onInput={->(e) { email = e.target.value }} />
      {error != "" ? <p class="err">{error}</p> : nil}
      {saved ? <p class="ok">Saved!</p> : nil}
      <button type="submit">Save Contact</button>
    </form>
  )
end
```

## 3. Shallow URL Filter (History API, No Reload)

```ruby
def TaskFilter
  prio = state("all")
  return (
    <div>
      {["all", "high", "low"].map { |p|
        <button key={p}
                class={prio == p ? "active" : ""}
                onClick={-> { prio = p; navigate(p == "all" ? "/" : "/?priority=#{p}", shallow: true) }}>
          {p.upcase}
        </button>
      }}
    </div>
  )
end
```

## 4. Background Job with Live Progress Bar

```ruby
def start_import(filename)
  dispatch_job("import_csv", { "file" => filename })
end

def ImportWidget
  job_id = state("")
  status = live("jobs", nil)

  return (
    <div>
      <button onClick={-> { job_id = start_import("users.csv") }}>Start Import</button>
      {job_id != "" ? <JobProgressCard id={job_id} /> : nil}
    </div>
  )
end

def JobProgressCard(id:)
  info = live("job:#{id}", job_progress(id))
  pct  = info ? info["percent"] : 0
  return (
    <div>
      <p>{info ? info["message"] : "Queued..."} ({pct}%)</p>
      <div style={"width: #{pct}%; height: 8px; background: #10b981"}></div>
    </div>
  )
end
```

## 5. File Upload with Live 0–100% Progress (`call()`)

```ruby
def AvatarUploader
  data, status, err, loading, upload, progress = call("/api/upload", method: "POST", lazy: true)
  return (
    <div>
      <input type="file" onChange={->(e) {
        f = e.target.files[0]
        upload.call(f) if f
      }} />
      <p>{status} — {progress}%</p>
      {data ? <p>Uploaded: {data["filename"]}</p> : nil}
    </div>
  )
end
```

## 6. Stacking Modal with Semantic `z_index`

```ruby
def ConfirmModal
  open = state(false)
  z    = state(1300)
  return (
    <div>
      <button onClick={-> { z = z_index_next(:modal); open = true }}>Open</button>
      {open ? (
        <div class="backdrop" style={"z-index: #{z}"}>
          <div class="dialog">
            <p>Confirm action?</p>
            <button onClick={-> { z_index_release(:modal, z); open = false }}>Close</button>
          </div>
        </div>
      ) : nil}
    </div>
  )
end
```
