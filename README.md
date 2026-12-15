# lyn-rails

**Reclaiming Old Glory of Ruby & Rails.** Part of the [**LynJSX**](https://lynjsx.com) ecosystem — a zero-dependency Ruby gem (Ruby 3.3+ / 4.0+ with built-in **Prism**) for reactive **`.lynr`** components — JSX-in-Ruby compiled to fast server-rendered HTML + minimal tree-shaken JavaScript, with **no Node.js required** and **zero `async`/`await`**.

- **Umbrella Portal**: https://lynjsx.com
- **Lyn Rails Docs & Live Demo**: https://lynjsx.com/rails · https://lynjsx.com/rails/docs · https://lynjsx.com/rails/demo
- **Lyn PHP**: https://lynjsx.com/php · https://lynphp.com

Works seamlessly **inside Ruby on Rails** (`Railtie`, ActionView `<%= lyn(...) %>`, `render_lyn`, ActiveRecord `LiveModel`, CSRF integration) **and standalone** via Rack or the built-in pure-Ruby dev server (`lynr serve`).

```ruby
# app/views/lyn/counter.lynr (or ui/pages/index.lynr)

# Lowercase method called from a handler = Server Function (CSRF-protected RPC, zero async/await!)
def save_note(text)
  clean = validate({ text: text }, text: "required|min:2|max:120")["text"]
  "Saved '#{clean}' at #{Time.now.strftime('%H:%M:%S')}"
end

# Pure Ruby helper used in markup = compiled automatically to tiny browser JS!
def pluralize_word(n, word)
  n == 1 ? "1 #{word}" : "#{n} #{word}s"
end

# Capitalized method = Component
def Notes(initial: 0)
  count = state(initial)
  text = state("")
  status = state("")
  double = count * 2

  Page.title("Notes (#{count})")

  return (
    <section class="notes">
      <p>{pluralize_word(count, "click")} (2x = {double})</p>
      <button onClick={-> { count += 1 }}>+</button>
      <input value={text} onInput={->(e) { text = e.target.value }} placeholder="Write a note..." />
      <button onClick={-> { status = save_note(text) }} disabled={text.strip.empty?}>Save</button>
      {status != "" ? <p class="ok">{status}</p> : nil}
    </section>
  )
end
```

---

## Why `lyn-rails`?

- **Zero runtime gem dependencies**: uses Ruby's built-in `Prism` parser, `JSON`, `Socket`, `Digest`, and `OpenSSL`.
- **0 bytes of JS on static components**: components with no `state()`, `context()`, `live()`, `call()`, or handlers ship pure HTML only.
- **No `async` / `await`**: calling a Ruby server function inside an event handler automatically compiles to `await __lyn.callServer(...)` with CSRF protection.
- **Tree-shaken Ruby-in-the-browser**: only the Ruby methods your interactive markup actually calls (`.strip`, `.upcase`, `.map`, `.select`, `.reject`, `.sum`, `.sort_by`, `format`, `z_index`, etc.) are bundled from `runtime/dist/rb.json`.
- **Reactive `call()` with live 0–100% upload `$progress`**: `data, status, error, loading, upload, progress = call("/api/upload", method: "POST")` handles external REST calls, `File`/`Blob` multipart uploads via `XMLHttpRequest`, and browser Promise APIs with latest-wins race protection and abort-on-unmount.
- **Realtime `live()` subscriptions**: native SSE (`GET /_lyn/live?stream=1`) + ETag 304 polling + cross-tab `BroadcastChannel`, with deny-by-default `Lyn::Live.channel` authorization and automatic ActiveRecord `after_commit` broadcasts via `Lyn::Rails::LiveModel`.
- **Built-in LSP 3.17 (`lynr lsp`) & `AppTester`**: editor diagnostics/hover/outline/completions out of the box plus fluent HTTP/RPC/multipart tests.

---

## Using Inside Ruby on Rails

Add to your `Gemfile`:

```ruby
gem "lyn-rails"
```

The `Railtie` automatically configures `app/views/lyn` + `app/components`, mounts `Lyn::Rails::Middleware` (for `/_lyn/rpc`, `/_lyn/live`, `/_lyn/assets/*`), and registers helpers.

### 1. Embed in any ERB / Haml / Slim view
```erb
<%= lyn("Notes", initial: 3) %>
<%= lyn_scripts %>
```

### 2. Render a full `.lynr` page from a controller
```ruby
class OrdersController < ApplicationController
  def index
    render_lyn("OrdersIndex", orders: Order.recent.as_json)
  end
end
```

### 3. Auto-broadcast ActiveRecord commits to `live()`
```ruby
class Order < ApplicationRecord
  include Lyn::Rails::LiveModel
end

# config/initializers/lyn.rb
Lyn::Live.channel("orders") { |user| user.present? }
```

---

## Standalone Mode (Zero Rails / Zero Gems Required)

```bash
# Scaffold a new project
./exe/lynr new my_app

# Start the built-in zero-dep dev server with hot reload
./exe/lynr serve my_app --port 8080

# Static-check every .lynr file
./exe/lynr check my_app

# Try the zero-JS Drag-and-Drop Kanban showcase app
./exe/lynr serve examples/taskboard --port 8082
```

---

## Running the Test Suite

```bash
ruby -Ilib:test -e 'Dir["test/**/*_test.rb"].sort.each { |f| require File.expand_path(f) }'
```

MIT licensed.
