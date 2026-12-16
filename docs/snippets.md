# Common Snippets & Cookbook (Lyn Rails)

Copy-pasteable patterns for everyday tasks in `.lynr` files.

Each recipe is a complete file (or a few files) that you can drop into an app made with `lynr new`, then open in
the browser. The first line of each snippet says where the file goes. Recipes start simple and grow into
realistic features. If a word is new to you (state, island, server function, live channel), see the
[glossary](concepts.md#glossary).

Several recipes keep their data in a Ruby array or hash at the top of the file, so they run without a database.
That data lives in the server's memory: it is lost when the server restarts, and when you edit that file (hot
reload recompiles it). In a real app, store it with [Lyn::Db or ActiveRecord](database.md) instead; the
components stay the same.

| # | Recipe | You will learn |
| --- | --- | --- |
| 1 | [Counter with derived state & reactive title](#1-counter-with-derived-state--reactive-title) | `state`, derived locals, reusable components with props |
| 2 | [Show and hide content](#2-show-and-hide-content-faq) | conditional markup, booleans |
| 3 | [Filter a list in the browser](#3-filter-a-list-in-the-browser) | lists, `select`, `key` |
| 4 | [Todo list saved on the server](#4-todo-list-saved-on-the-server) | server functions, forms, checkboxes |
| 5 | [Live search box](#5-live-search-box) | calling the server while typing |
| 6 | [Form submit with server validation (`422`)](#6-form-submit-with-server-validation-422) | `validate`, error messages per field |
| 7 | [Paginated list](#7-paginated-list) | loading pages of data, disabled buttons |
| 8 | [Settings page with Save and Undo](#8-settings-page-with-save-and-undo) | selects, checkboxes, "unsaved changes" |
| 9 | [Shallow URL filter (History API, no reload)](#9-shallow-url-filter-history-api-no-reload) | `navigate(..., shallow: true)` |
| 10 | [Background job with live progress bar](#10-background-job-with-live-progress-bar) | `Lyn::Queue`, `live`, `job_progress` |
| 11 | [File upload with live 0–100% progress (`call()`)](#11-file-upload-with-live-0100-progress-call) | `call()`, upload endpoints |
| 12 | [Guestbook that updates in every open tab](#12-guestbook-that-updates-in-every-open-tab) | `live`, `live_notify` |
| 13 | [Stacking modal with semantic `z_index`](#13-stacking-modal-with-semantic-z_index) | modals, `z_index_next` |

---

## 1. Counter with Derived State & Reactive Title

A reusable counter component. `double` is a **derived local**: it is computed from `count`, so it updates by
itself whenever `count` changes. `Page.title(...)` reads `count` too, so the browser tab title follows along.

```ruby
# ui/components/counter.lynr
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

Use it from any page. `initial={10}` passes the Integer `10` as the `initial:` keyword argument (a **prop**):

```ruby
# ui/pages/counter_demo.lynr
def CounterDemo
  return (
    <section class="card">
      <h1>Two independent counters</h1>
      <Counter />
      <Counter initial={10} />
    </section>
  )
end
```

Open `/counter-demo`. The page shows "0 × 2 = 0" and "10 × 2 = 20". Click **+1** under the second counter: it
shows "11 × 2 = 22", the first counter does not change, and the tab title becomes "Count: 11". Each `<Counter />`
is its own island with its own state. When several islands set `Page.title`, the last one to change wins.

**Why `count * 2` and not a method?** Any local variable in a component that reads state is recomputed in the
browser. You do not need to "watch" or "subscribe" to anything.

---

## 2. Show and Hide Content (FAQ)

A question that opens and closes when clicked. `open` is a boolean in state; `!open` flips it.

```ruby
# ui/components/faq_item.lynr
def FaqItem(question:, answer:)
  open = state(false)

  return (
    <div class="faq">
      <button onClick={-> { open = !open }}>
        {open ? "▾" : "▸"} {question}
      </button>
      {open ? <p>{answer}</p> : nil}
    </div>
  )
end
```

```ruby
# ui/pages/faq.lynr
def Faq
  Page.title("FAQ")

  return (
    <section class="card">
      <h1>Frequently asked questions</h1>
      <FaqItem question="Do I need Node.js?" answer="No. The compiler is written in Ruby." />
      <FaqItem question="Does a static page load JavaScript?" answer="A static component adds none of its own." />
    </section>
  )
end
```

At first only the two questions are visible. Click one: its answer appears below it and the arrow turns from ▸
to ▾. Click again to hide it.

- `{open ? <p>{answer}</p> : nil}` is the usual way to show something conditionally. `nil` renders nothing.
- `true` and `false` also render nothing. To print a boolean, convert it: `{open ? "yes" : "no"}`.
- The `Faq` page itself has no state, so it is static. Only the two `FaqItem` islands get browser code.

---

## 3. Filter a List in the Browser

When all the data is already on the page and the list is small (dozens or a few hundred items), filter it in the
browser: it is instant and needs no server.

```ruby
# ui/pages/team.lynr
def Team
  people = state([
    { "name" => "Ana", "role" => "Designer" },
    { "name" => "Ben", "role" => "Developer" },
    { "name" => "Chloe", "role" => "Developer" },
    { "name" => "Dev", "role" => "Support" }
  ])
  filter = state("")
  shown  = people.select { |person| person["name"].downcase.include?(filter.downcase) || person["role"].downcase.include?(filter.downcase) }

  return (
    <section class="card">
      <h1>Team</h1>
      <input value={filter} placeholder="Filter by name or role" onInput={->(e) { filter = e.target.value }} />
      <p>Showing {shown.length} of {people.length}</p>
      <ul>{shown.map { |person| <li key={person["name"]}>{person["name"]} ({person["role"]})</li> }}</ul>
    </section>
  )
end
```

Type "dev": the list shrinks to Ben (Developer), Chloe (Developer) and Dev (Support), and the text says
"Showing 3 of 4".

- `shown` is a derived local, so it is recomputed on every keystroke.
- `.map { |person| <li ...> }` turns an array into a list of elements. Give each element a `key` that is unique in
  the list (an id or a name). Lyn uses it to update the right `<li>` when the list changes.
- `select`, `downcase`, `include?`, `length` and `map` run in the browser because Lyn translates them to
  JavaScript. See [Ruby Functions in the Browser](browser-stdlib.md) for the full list.
- Use hash keys written as strings (`"name"`), as above. Data that travels between the server and the browser is
  JSON, and JSON keys are always strings.

For large data sets, filter on the server instead: see [recipe 5](#5-live-search-box).

---

## 4. Todo List Saved on the Server

A classic todo list: add items, tick them off, delete them. The list is kept on the server, so it survives a page
reload. Each lowercase method called from an event handler becomes a **server function**.

```ruby
# ui/pages/todos.lynr

# A tiny in-memory store so this recipe runs without a database.
# It is emptied when the server restarts or this file is edited.
TODOS = []
TODOS_LOCK = Mutex.new

def list_todos
  TODOS_LOCK.synchronize { TODOS.map(&:dup) }
end

def add_todo(title)
  clean = validate({ title: title.to_s.strip }, { title: "required|max:100" })
  TODOS_LOCK.synchronize do
    next_id = (TODOS.map { |t| t["id"] }.max || 0) + 1
    TODOS << { "id" => next_id, "title" => clean["title"], "done" => false }
  end
  list_todos
end

def toggle_todo(id)
  TODOS_LOCK.synchronize do
    todo = TODOS.find { |t| t["id"] == id.to_i }
    todo["done"] = !todo["done"] if todo
  end
  list_todos
end

def delete_todo(id)
  TODOS_LOCK.synchronize { TODOS.reject! { |t| t["id"] == id.to_i } }
  list_todos
end

def Todos
  todos = state(list_todos)
  draft = state("")
  error = state("")
  left  = todos.count { |t| !t["done"] }
  Page.title("Todos (#{left} left)")

  add = ->(e) do
    e.preventDefault()
    error = ""
    begin
      todos = add_todo(draft)
      draft = ""
    rescue => err
      error = err.message
    end
  end

  return (
    <section class="card">
      <h1>Todos</h1>
      <form onSubmit={add}>
        <input value={draft} placeholder="What needs doing?" onInput={->(e) { draft = e.target.value }} />
        <button type="submit" disabled={draft.strip.empty?}>Add</button>
      </form>
      {error != "" ? <p class="error">{error}</p> : nil}
      <ul>
        {todos.map { |t|
          <li key={t["id"]}>
            <label>
              <input type="checkbox" checked={t["done"]} onChange={-> { todos = toggle_todo(t["id"]) }} />
              <span style={t["done"] ? "text-decoration: line-through" : ""}>{t["title"]}</span>
            </label>
            <button onClick={-> { todos = delete_todo(t["id"]) }}>Delete</button>
          </li>
        }}
      </ul>
      <p>{left} of {todos.length} left</p>
    </section>
  )
end
```

What you will see at `/todos`:

1. The **Add** button is disabled while the input is empty (`disabled={draft.strip.empty?}`).
2. Type "Buy milk" and press Enter: the item appears, the input clears, and the text says "1 of 1 left". The tab
   title becomes "Todos (1 left)".
3. Tick the checkbox: the title is crossed out and the text says "0 of 1 left".
4. Click **Delete**: the item disappears.
5. Reload the page: the list is still there, because it was saved on the server.

How it works:

- `state(list_todos)` runs `list_todos` on the server while the page is built. Since `list_todos` is only called
  there, it is not exposed to the browser.
- `add_todo`, `toggle_todo` and `delete_todo` are called from event handlers, so Lyn turns each call into a
  request to the server. Each returns the new list, which the handler assigns to `todos`, and the page updates.
- `add = ->(e) do ... end` is a **local handler**: a lambda stored in a variable and passed as
  `onSubmit={add}`. Use one when a handler is more than one line.
- `e.preventDefault()` stops the browser from submitting the form the old way (which would reload the page). The
  parentheses are required.
- `begin ... rescue => err` catches errors raised on the server. If someone bypasses the disabled button and sends
  an empty title, `validate` raises and the page shows "Validation failed".
- Arguments from the browser can be any JSON value, so the server converts ids with `id.to_i` before comparing
  them.

---

## 5. Live Search Box

When the data is large or lives in a database, search on the server and send back only the matches.

```ruby
# ui/pages/books.lynr
BOOKS = [
  { "id" => 1, "title" => "Practical Object-Oriented Design", "author" => "Sandi Metz" },
  { "id" => 2, "title" => "Eloquent Ruby", "author" => "Russ Olsen" },
  { "id" => 3, "title" => "The Well-Grounded Rubyist", "author" => "David A. Black" },
  { "id" => 4, "title" => "Metaprogramming Ruby", "author" => "Paolo Perrotta" }
].freeze

def search_books(query)
  q = query.to_s.strip.downcase
  return [] if q.length < 2

  BOOKS.select { |b| b["title"].downcase.include?(q) || b["author"].downcase.include?(q) }.first(20)
end

def Books
  query   = state("")
  results = state([])

  return (
    <section class="card">
      <h1>Find a book</h1>
      <input
        type="search"
        value={query}
        placeholder="Type at least 2 letters"
        onInput={->(e) {
          query = e.target.value
          results = search_books(query)
        }}
      />
      {query.strip.length < 2 ? <p>Start typing to search.</p> : nil}
      {query.strip.length >= 2 && results.empty? ? <p>No books match "{query}".</p> : nil}
      <ul>
        {results.map { |b| <li key={b["id"]}><strong>{b["title"]}</strong> by {b["author"]}</li> }}
      </ul>
    </section>
  )
end
```

At `/books` you first see "Start typing to search.". Type "ru": three books appear (Eloquent Ruby, The
Well-Grounded Rubyist, Metaprogramming Ruby). Type "zzz": the page says `No books match "zzz".`.

- Each keystroke sends one small request: `search_books` runs on the server and returns at most 20 results.
- The server ignores queries shorter than 2 letters, so a single keystroke does not return the whole catalogue.
  Always limit results on the server: the browser can send any query, not only what your input allows.
- With a database, replace `BOOKS.select { ... }` with a query, for example
  `Db.table("books").where("title", "LIKE", "%#{q}%").limit(20).get`. See [Database](database.md).

---

## 6. Form Submit with Server Validation (`422`)

A signup form that checks the input on the server and shows a message under each field that has a problem.

```ruby
# ui/pages/signup.lynr
ACCOUNTS = {}
ACCOUNTS_LOCK = Mutex.new

def create_account(name, email, password)
  clean = validate(
    { name: name.to_s.strip, email: email.to_s.strip.downcase, password: password.to_s },
    { name: "required|min:2|max:60", email: "required|email", password: "required|min:8" }
  )

  ACCOUNTS_LOCK.synchronize do
    if ACCOUNTS.key?(clean["email"])
      raise Lyn::ValidationError.new({ "email" => ["is already registered"] })
    end
    ACCOUNTS[clean["email"]] = { "name" => clean["name"] }
  end

  { "name" => clean["name"] }
end

def Signup
  name     = state("")
  email    = state("")
  password = state("")
  errors   = state({})
  welcome  = state("")
  saving   = state(false)

  submit = ->(e) do
    e.preventDefault()
    saving = true
    errors = {}
    begin
      account = create_account(name, email, password)
      welcome = "Welcome, #{account["name"]}! Your account is ready."
      password = ""
    rescue => err
      errors = err.data && err.data["errors"] ? err.data["errors"] : { "form" => [err.message] }
    end
    saving = false
  end

  return (
    <section class="card">
      <h1>Create an account</h1>
      {welcome != "" ? <p class="ok">{welcome}</p> : nil}
      <form onSubmit={submit}>
        <p>
          <label>Name<br /><input value={name} onInput={->(e) { name = e.target.value }} /></label>
          {errors["name"] ? <small class="error">Name {errors["name"].join(", ")}</small> : nil}
        </p>
        <p>
          <label>Email<br /><input type="email" value={email} onInput={->(e) { email = e.target.value }} /></label>
          {errors["email"] ? <small class="error">Email {errors["email"].join(", ")}</small> : nil}
        </p>
        <p>
          <label>Password<br /><input type="password" value={password} onInput={->(e) { password = e.target.value }} /></label>
          {errors["password"] ? <small class="error">Password {errors["password"].join(", ")}</small> : nil}
        </p>
        {errors["form"] ? <p class="error">{errors["form"].join(", ")}</p> : nil}
        <button type="submit" disabled={saving}>{saving ? "Creating..." : "Sign up"}</button>
      </form>
    </section>
  )
end
```

What you will see at `/signup`:

- Click **Sign up** with empty fields. Under each field: "Name is required, must be at least 2 characters",
  "Email is required", "Password is required, must be at least 8 characters".
- Fill in "Ana", "ana@example.com" and a password of 8+ characters: "Welcome, Ana! Your account is ready." appears
  and the password field is cleared.
- Submit the same email again: "Email is already registered".
- While the request runs, the button is disabled and says "Creating...", so a double click does not create two
  accounts.

How the errors travel:

1. `validate(data, rules)` returns a hash with only the validated keys (as strings), or raises
   `Lyn::ValidationError`. You can also raise it yourself with your own messages, as done for the duplicate email.
2. The server answers with HTTP **422** and a body like
   `{"ok":false,"error":"Validation failed","data":{"errors":{"email":["is already registered"]}}}`.
3. In the browser, the call to `create_account` raises. `err.message` is `"Validation failed"` and
   `err.data["errors"]` is the hash of field errors, which the handler stores in `errors`.

Available rules: `required`, `string`, `integer` (or `int`), `email`, `min:N`, `max:N` (length for strings, value
for numbers) and `in:a,b,c`. See [Endpoints & Validation](endpoints.md).

> **Security**: never trust checks done only in the browser. Disabling a button or adding `type="email"` helps
> honest users; the `validate(...)` call on the server is what actually protects your data. In a real app, store
> a password hash (see [`Lyn::Auth`](auth-and-middleware.md)), never the password itself, and never put it in
> `state(...)`.

---

## 7. Paginated List

Show a long list a few items at a time, with **Previous** and **Next** buttons. The first page is rendered by the
server; the other pages are fetched when the buttons are clicked.

```ruby
# ui/pages/articles.lynr
PER_PAGE = 5
ARTICLES = (1..23).map { |n| { "id" => n, "title" => "Article number #{n}" } }.freeze

def load_articles(page)
  total_pages = (ARTICLES.length + PER_PAGE - 1) / PER_PAGE
  current = page.to_i.clamp(1, total_pages)
  items = ARTICLES.slice((current - 1) * PER_PAGE, PER_PAGE)
  { "items" => items, "page" => current, "pages" => total_pages, "total" => ARTICLES.length }
end

def Articles
  data    = state(load_articles(1))
  loading = state(false)

  go = ->(n) do
    loading = true
    data = load_articles(n)
    loading = false
  end

  return (
    <section class="card">
      <h1>Articles</h1>
      <ul>
        {data["items"].map { |a| <li key={a["id"]}>{a["title"]}</li> }}
      </ul>
      <nav>
        <button disabled={loading || data["page"] <= 1} onClick={-> { go.call(data["page"] - 1) }}>← Previous</button>
        <span> Page {data["page"]} of {data["pages"]} ({data["total"]} articles) </span>
        <button disabled={loading || data["page"] >= data["pages"]} onClick={-> { go.call(data["page"] + 1) }}>Next →</button>
      </nav>
    </section>
  )
end
```

At `/articles` you see articles 1 to 5, "Page 1 of 5 (23 articles)", and a disabled **Previous** button. Click
**Next**: articles 6 to 10 and "Page 2 of 5". On the last page **Next** is disabled.

- One server function returns everything the page needs (the items **and** the page numbers) in one hash. One
  request per click, and the numbers can never disagree with the items.
- `page.to_i.clamp(1, total_pages)` protects the server from silly values: the browser could send `-3` or
  `"abc"`.
- `go = ->(n) do ... end` is a local handler that takes an argument. Call it with `go.call(...)`.
- `loading` disables both buttons while a request is running, so fast clicking cannot skip pages.
- With a database, use `LIMIT`/`OFFSET` (for example `.limit(PER_PAGE).offset((current - 1) * PER_PAGE)`) and
  `count` instead of an array. See [Database](database.md).

---

## 8. Settings Page with Save and Undo

A settings form with a text input, a select and a checkbox. **Save** and **Undo** are only enabled when something
changed.

```ruby
# ui/pages/settings.lynr
SETTINGS = { "display_name" => "Ana", "theme" => "dark", "newsletter" => true }
SETTINGS_LOCK = Mutex.new

def load_settings
  SETTINGS_LOCK.synchronize { SETTINGS.dup }
end

def save_settings(display_name, theme, newsletter)
  clean = validate(
    { display_name: display_name.to_s.strip, theme: theme.to_s },
    { display_name: "required|min:2|max:40", theme: "required|in:light,dark,system" }
  )
  SETTINGS_LOCK.synchronize do
    SETTINGS["display_name"] = clean["display_name"]
    SETTINGS["theme"] = clean["theme"]
    SETTINGS["newsletter"] = newsletter == true
    SETTINGS.dup
  end
end

def Settings
  saved      = state(load_settings)
  name       = state(saved["display_name"])
  theme      = state(saved["theme"])
  newsletter = state(saved["newsletter"])
  notice     = state("")
  dirty      = name != saved["display_name"] || theme != saved["theme"] || newsletter != saved["newsletter"]

  save = -> do
    notice = ""
    begin
      saved = save_settings(name, theme, newsletter)
      notice = "Settings saved."
    rescue => err
      problems = err.data && err.data["errors"] ? err.data["errors"].values.flatten.join(", ") : err.message
      notice = "Could not save: #{problems}"
    end
  end

  return (
    <section class="card">
      <h1>Settings</h1>
      <p><label>Display name <input value={name} onInput={->(e) { name = e.target.value }} /></label></p>
      <p>
        <label>Theme
          <select value={theme} onChange={->(e) { theme = e.target.value }}>
            <option value="light">Light</option>
            <option value="dark">Dark</option>
            <option value="system">Same as my computer</option>
          </select>
        </label>
      </p>
      <p>
        <label>
          <input type="checkbox" checked={newsletter} onChange={->(e) { newsletter = e.target.checked }} />
          Email me the monthly newsletter
        </label>
      </p>
      <button disabled={!dirty} onClick={save}>Save changes</button>
      <button disabled={!dirty} onClick={-> { name = saved["display_name"]; theme = saved["theme"]; newsletter = saved["newsletter"] }}>Undo</button>
      {notice != "" ? <p>{notice}</p> : nil}
    </section>
  )
end
```

At `/settings` both buttons start disabled. Change the display name: they become enabled. Click **Save changes**:
"Settings saved." appears and the buttons are disabled again, because `saved` now matches the form. Change the
name to a single letter and save: "Could not save: must be at least 2 characters". **Undo** puts back the last
saved values.

- `saved` holds what the server has; `name`, `theme` and `newsletter` hold what is in the form. `dirty` compares
  them, so it is `true` exactly when there are unsaved changes.
- For text inputs and selects, read `e.target.value`. For checkboxes, read `e.target.checked` (`true`/`false`).
- `save_settings` returns the stored settings, and the handler assigns them to `saved`. The page always shows what
  the server really stored, not what the browser hoped it stored.
- `newsletter == true` on the server turns anything that is not exactly `true` into `false`, so a crafted request
  cannot store a strange value there.

---

## 9. Shallow URL Filter (History API, No Reload)

Buttons that filter a list **and** update the address bar, so the filtered view can be bookmarked and the Back
button works, without asking the server for a new page.

```ruby
# ui/pages/tasks_filter.lynr
def TasksFilter
  prio  = state("all")
  tasks = state([
    { "id" => 1, "title" => "Fix login bug", "priority" => "high" },
    { "id" => 2, "title" => "Update README", "priority" => "low" },
    { "id" => 3, "title" => "Ship release", "priority" => "high" }
  ])
  shown = prio == "all" ? tasks : tasks.select { |t| t["priority"] == prio }

  return (
    <section class="card">
      <div>
        {["all", "high", "low"].map { |level|
          <button key={level}
                  class={prio == level ? "active" : ""}
                  onClick={-> { prio = level; navigate(level == "all" ? "/tasks-filter" : "/tasks-filter?priority=#{level}", shallow: true) }}>
            {level.upcase}
          </button>
        }}
      </div>
      <ul>{shown.map { |t| <li key={t["id"]}>{t["title"]}</li> }}</ul>
    </section>
  )
end
```

At `/tasks-filter`, click **HIGH**: the list shows "Fix login bug" and "Ship release", the **HIGH** button gets
the `active` class, and the address bar changes to `/tasks-filter?priority=high`. The page does not reload.

- `navigate(url, shallow: true)` changes the URL in the address bar and adds a history entry, without fetching
  anything. Add `replace: true` to replace the current history entry instead of adding one.
- Without `shallow: true`, `navigate(url)` goes to that page, like clicking a link.
- Name block variables something other than `s`, `p` or `e` (here: `level`). Inside event handlers those three
  names are used by the generated browser code, and a block variable with one of those names is not seen by the
  handler.
- Lyn page components do not receive the query string, so opening `/tasks-filter?priority=high` directly still
  starts with "all". The shallow URL is useful for bookmarks and sharing when your page reads the filter from the
  path instead (for example `route "/tasks/:priority"`).

---

## 10. Background Job with Live Progress Bar

Slow work (imports, exports, sending many emails) should not run inside a request. Put it in a background job and
show its progress on a status page that updates by itself.

First, define the job and open the live channel in `bootstrap.rb` (make sure `lyn.json` has
`"bootstrap": "bootstrap.rb"`):

```ruby
# bootstrap.rb
# live() channels are closed until you open them here.
Lyn::Live.channel("job:*")

# A background job: pretends to import `rows` rows, reporting progress as it goes.
Lyn::Queue.define("import_rows", max_attempts: 3) do |payload, job|
  rows = payload["rows"].to_i
  rows.times do |i|
    sleep 0.3 # stands in for real work
    job.progress(((i + 1) * 100) / rows, "Imported #{i + 1} of #{rows} rows")
  end
  { "imported" => rows }
end

# Run queued jobs on a thread inside the web server process.
# Good for development and small apps: the job's progress reaches live() in this same process.
Thread.new do
  loop { Lyn::Queue.work_next || sleep(0.2) }
end
```

A page with a button that starts the job and goes to its status page:

```ruby
# ui/pages/import.lynr
def start_import(rows)
  dispatch_job("import_rows", { "rows" => rows.to_i.clamp(1, 50) })
end

def Import
  starting = state(false)

  return (
    <section class="card">
      <h1>Import</h1>
      <p>Imports run in the background. You can leave the status page and come back.</p>
      <button disabled={starting} onClick={-> {
        starting = true
        job_id = start_import(10)
        navigate("/imports/#{job_id}")
      }}>Start import</button>
    </section>
  )
end
```

The status page subscribes to the job's channel:

```ruby
# ui/pages/import_status.lynr
def import_status(id)
  job_progress(id)
end

route "/imports/:id"
def ImportStatus(id:)
  info = live("job:#{id}", import_status(id))
  pct  = info ? info["percent"] : 0
  Page.title("Import #{pct}%")

  return (
    <section class="card">
      <h1>Import status</h1>
      {info ? <p>{info["message"]} ({pct}%)</p> : <p>No job with this id.</p>}
      <div style="height: 8px; background: #334155">
        <div style={"height: 8px; background: #10b981; width: #{pct}%"}></div>
      </div>
      {info && info["status"] == "completed" ? <p>Done! <a href="/import">Start another</a></p> : nil}
      {info && info["status"] == "failed" ? <p class="error">The import failed: {info["error"]}</p> : nil}
    </section>
  )
end
```

Click **Start import** at `/import`. The browser goes to `/imports/job_63a6ac3bdad9` (the id is random). The text
starts at "Queued (0%)", then counts up ("Imported 4 of 10 rows (40%)") while the green bar grows, and ends with
"Imported 10 of 10 rows (100%)" and "Done!". The tab title shows the percentage too.

How it works:

- `dispatch_job(name, payload)` stores the job and returns its id right away; the request does not wait for the
  work.
- Inside the job, `job.progress(percent, message)` saves the progress and announces it on the channels
  `job:<id>` and `jobs`.
- `live("job:#{id}", import_status(id))` renders the current progress on the server, then subscribes the browser
  to `job:<id>`. On each announcement the browser calls `import_status(id)` again and updates the page.
- The status function is defined in this file (instead of calling `job_progress` directly inside `live`) because
  only methods from the same file can be called from the browser.
- `Lyn::Live.channel("job:*")` allows browsers to subscribe to any `job:...` channel. Without it, the page renders
  but never updates.
- Job ids are random, but anyone who knows one can read that job's progress. Do not put private data in progress
  messages, or check the user in `import_status`.

**Where jobs run.** The thread in `bootstrap.rb` runs jobs inside the web server process, which is what makes the
live progress work: `live()` announcements only reach browsers connected to the same process. `lynr queue:work`
runs jobs in a separate process instead; see [CLI Commands](cli.md#lynr-queuework) and
[Queue & Schedule](queue-and-schedule.md) for its limits.

---

## 11. File Upload with Live 0–100% Progress (`call()`)

An avatar upload with a progress bar. The file goes to a JSON endpoint; `call()` handles the request and reports
upload progress without any JavaScript from you.

The endpoint that receives the file:

```ruby
# ui/api/upload.lynr
route "/api/avatar", methods: ["POST"]
def upload_avatar(file)
  raise Lyn::RpcError.new("Choose a file first", 400) unless file.is_a?(Lyn::Http::UploadedFile)

  file.validate!(max_bytes: 2 * 1024 * 1024, mimes: ["image/png", "image/jpeg"])
  { "filename" => file.filename, "size" => file.size }
end
```

The page with the file input:

```ruby
# ui/pages/avatar.lynr
def Avatar
  data, status, err, loading, upload, progress = call("/api/avatar", method: "POST")

  return (
    <section class="card">
      <h1>Upload an avatar</h1>
      <input type="file" accept="image/png,image/jpeg" disabled={loading} onChange={->(e) {
        f = e.target.files[0]
        upload.call(f) if f
      }} />
      {loading ? <progress max="100" value={progress}>{progress}%</progress> : nil}
      {status == "success" ? <p>Uploaded {data["filename"]} ({data["size"]} bytes)</p> : nil}
      {err ? <p class="error">{err}</p> : nil}
    </section>
  )
end
```

At `/avatar`, pick a PNG or JPEG: a progress bar fills while it uploads, then a line such as
"Uploaded me.png (48213 bytes)" appears. Pick a text file instead: "Validation failed" appears, and nothing is stored.

- `call(url, method: "POST")` gives you six values, in this order: the response `data`, a `status` (`"idle"`,
  `"loading"`, `"success"` or `"error"`), an error message, a `loading` flag, a function that starts the request
  (`upload`), and the upload `progress` from 0 to 100. You can name them however you like.
- A `POST` call waits until you start it with `upload.call(...)`. (A `GET` call starts by itself when the page
  loads.)
- Passing a file to `upload.call(f)` sends it as `multipart/form-data` in a field named `file`. That is why the
  endpoint's argument is called `file`: Lyn fills endpoint arguments named `file` (or `upload`) with the uploaded
  file.
- `file.validate!(...)` checks the size, the declared type, and that the bytes really look like a PNG or JPEG. It
  raises a validation error (HTTP 422) otherwise.
- To keep the file, save it with `file.save_to(path)` or a [storage disk](uploads-and-storage.md).

---

## 12. Guestbook that Updates in Every Open Tab

A message list that updates for everyone who has the page open, without reloading. Open it in two browser tabs to
see it.

Open the channel in `bootstrap.rb`:

```ruby
# bootstrap.rb
Lyn::Live.channel("guestbook")
```

```ruby
# ui/pages/guestbook.lynr
ENTRIES = []
ENTRIES_LOCK = Mutex.new

def list_entries
  ENTRIES_LOCK.synchronize { ENTRIES.last(20).reverse }
end

def sign_guestbook(name, message)
  clean = validate({ name: name.to_s.strip, message: message.to_s.strip },
                   { name: "required|max:40", message: "required|max:200" })
  ENTRIES_LOCK.synchronize do
    ENTRIES << { "id" => ENTRIES.length + 1, "name" => clean["name"], "message" => clean["message"] }
  end
  live_notify("guestbook")
  list_entries
end

def Guestbook
  entries = live("guestbook", list_entries)
  name    = state("")
  message = state("")

  return (
    <section class="card">
      <h1>Guestbook</h1>
      <input value={name} placeholder="Name" onInput={->(e) { name = e.target.value }} />
      <input value={message} placeholder="Say hi" onInput={->(e) { message = e.target.value }} />
      <button onClick={-> { entries = sign_guestbook(name, message); message = "" }}>Sign</button>
      <ul>{entries.map { |en| <li key={en["id"]}><strong>{en["name"]}:</strong> {en["message"]}</li> }}</ul>
    </section>
  )
end
```

Open `/guestbook` in two tabs. In the first, type a name and "Hello from tab 1" and click **Sign**: the entry
appears right away in that tab, and within a few seconds in the other tab too.

- `live("guestbook", list_entries)` works like `state(list_entries)`, plus a subscription to the `guestbook`
  channel.
- `live_notify("guestbook")` tells every subscribed page that something changed. Each page then calls
  `list_entries` again (that is why it becomes a server function) and shows the new list.
- The tab that signed does not wait for the notification: `sign_guestbook` returns the new list and the handler
  assigns it directly.
- Browsers check for changes by polling, every 1.5 seconds at first and up to every 10 seconds when nothing
  happens.
  See [Live](live.md) for the details and for Server-Sent Events.

---

## 13. Stacking Modal with Semantic `z_index`

A confirmation dialog that always appears above the page. `z_index_next(:modal)` hands out the next free layer
number in the "modal" band, so two dialogs opened on top of each other stack correctly.

```ruby
# ui/pages/modal_demo.lynr
def ModalDemo
  open = state(false)
  z    = state(z_index(:modal))

  return (
    <section class="card">
      <button onClick={-> { z = z_index_next(:modal); open = true }}>Delete account…</button>
      {open ? (
        <div class="backdrop" style={"position: fixed; inset: 0; background: rgba(0,0,0,.5); z-index: #{z}"}>
          <div class="dialog card" style="max-width: 360px; margin: 20vh auto">
            <p>Are you sure? This cannot be undone.</p>
            <button onClick={-> { z_index_release(:modal, z); open = false }}>Cancel</button>
          </div>
        </div>
      ) : nil}
    </section>
  )
end
```

Click **Delete account…**: a dark backdrop covers the page with the dialog in the middle. Its style contains
`z-index: 1301`. **Cancel** closes it and gives the layer number back with `z_index_release`.

The layers are `base: 0`, `dropdown: 1000`, `sticky: 1100`, `overlay: 1200`, `modal: 1300`, `popover: 1400`,
`toast: 1500` and `tooltip: 1600`. See [Context, `Page` & `z_index`](context.md).

---

## Common Mistakes

**A block variable named `p`, `s` or `e` inside an event handler**
: `items.map { |p| <button onClick={-> { pick = p }}>...</button> }` does not work: inside the handler, `p` means
  something else in the generated browser code. Use a longer name: `items.map { |item| ... }`.

**`e.preventDefault` without parentheses**
: In a handler, `e.preventDefault` only reads the method and does nothing, so the form submits and the page
  reloads. Write `e.preventDefault()`.

**Calling a method from another file in a handler**
: `lynr check` passes, but the click fails in the browser because the method is not found. Event handlers can only
  call lowercase methods defined in the same `.lynr` file.

**A server-only method inside markup that changes**
: `{format_date(created_at)}` inside an island must be translatable to JavaScript when it reads state. If the
  method uses `Time`, constants, the database or instance variables, compute the value on the server instead (in a
  server function, or before the data goes into `state`).

**Two files define the same server function name**
: If two files each have a `save` method called from handlers, they share one name at `/_lyn/rpc`, and one file
  ends up calling the other file's method. Give server functions names that are unique across the app
  (`save_todo`, `save_settings`).

**Symbol keys in data sent to the browser**
: A server function that returns `{ name: "Ana" }` arrives in the browser as `{"name" => "Ana"}`. Use string keys
  everywhere (`{ "name" => "Ana" }`) so the same code works on the server and in the browser.

**Passing state to a child component**
: `<Badge n={count} />` inside a component that has state, or a component inside a `{cond ? ... : nil}` or
  `.map` block of an island, currently fails in the browser ("`__pe.comp is not a function`" in the console).
  Until that is fixed, keep the markup inside the island itself (as the recipes above do), or render child
  components only from static parents with fixed props, like the `FaqItem` example.

**The page never updates from `live()`**
: Open the channel in `bootstrap.rb` (`Lyn::Live.channel("name")`), check that `lyn.json` has
  `"bootstrap": "bootstrap.rb"`, and make sure the code calling `live_notify` runs in the same process as the web
  server.

## Next Steps

- [How Lyn Rails Works](concepts.md): the ideas behind these recipes, and a glossary.
- [Components, State & `call()`](components.md): props, local handlers, `call()` options, drag and drop.
- [JSON Endpoints & Validation](endpoints.md): `route`, `validate`, middleware.
- [Database](database.md): replace the in-memory arrays with real tables.
- [Live](live.md) and [Queue & Schedule](queue-and-schedule.md): realtime updates and background work.
- [Auth & Middleware](auth-and-middleware.md): sign-in, `auth` on server functions, CSRF.
