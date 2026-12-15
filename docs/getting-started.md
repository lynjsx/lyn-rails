# Getting Started with Lyn Rails (`.lynr`)

**`lyn-rails`** brings the LynJSX programming model to Ruby 3.3+ / 4.0+ and Ruby on Rails — **zero runtime gem dependencies** and **no Node.js build step**.

Write reactive UI components as plain Ruby methods with inline JSX (`.lynr`) compiled by Ruby's built-in **Prism** parser. Static components ship **0 bytes of JavaScript**; interactive components compile only the Ruby methods they call into a tiny tree-shaken runtime; and calling a Ruby server function from an event handler runs over CSRF-protected RPC automatically with **zero `async`/`await`**.

---

## Requirements

- **Ruby 3.3+ or 4.0+** (uses Ruby's built-in `Prism` parser, `JSON`, `Socket`, `Digest`, `OpenSSL`, `URI`)
- **Zero runtime gem dependencies** (no Webpack, Vite, esbuild, or Node.js required)
- Optional: **Ruby on Rails 7.1 / 7.2 / 8.0+** (auto-detected via `Rails::Railtie`)

---

## Quickstart (Standalone Mode)

```bash
# Install the gem
gem install lyn-rails

# Scaffold a new .lynr app
lynr new my_app

# Check all .lynr files for syntax/JSX/compile errors
lynr check my_app

# Start the zero-dependency dev server + Lyn Studio (/_lyn/studio)
lynr serve my_app --port 8080
```

Open `http://127.0.0.1:8080/` to see your app and `http://127.0.0.1:8080/_lyn/studio` for **Lyn Studio**.

---

## Project Layout (`lyn.json`)

```json
{
  "sources": ["ui"],
  "pages": "ui/pages",
  "cache": ".lyn-cache",
  "navigation": "spa",
  "bootstrap": "bootstrap.rb",
  "public": "public"
}
```

| Directory / File | Purpose |
| --- | --- |
| `ui/pages/layout.lynr` | Shared layout wrapping every page in `ui/pages/` (`def Layout(children:)`) |
| `ui/pages/index.lynr` | Home page at `/` (`def Index`) |
| `ui/pages/about.lynr` | Automatic route `/about` (`def About`) |
| `ui/pages/not_found.lynr` | Custom HTTP 404 page (`def NotFound`) |
| `ui/api/endpoints.lynr` | JSON & multipart HTTP endpoints (`route "/api/..."`) |
| `bootstrap.rb` | Startup code (database, `Lyn::Live.channel(...)`, `Lyn::Runtime::ContextStore.define(...)`) |
| `public/` | Static assets (`style.css`, favicons, images) |

---

## Your First `.lynr` Page

```ruby
# ui/pages/index.lynr

# Lowercase method called from a handler -> typed Server Function (RPC)
def greet_server(name)
  clean = name.to_s.strip
  clean = "Rubyist" if clean.empty?
  "Hello #{clean} from Ruby #{RUBY_VERSION}!"
end

# Pure Ruby helper used in markup -> compiled automatically to JS
def plural(n, word)
  n == 1 ? "1 #{word}" : "#{n} #{word}s"
end

# Capitalized method -> Lyn Component (in ui/pages/ = Page)
def Index
  Page.title("Hello — lyn-rails")
  count = state(0)
  name = state("Rails Dev")
  reply = state("")

  return (
    <section class="card">
      <h1>{plural(count, "click")}</h1>
      <button onClick={-> { count += 1 }}>+1</button>
      <input value={name} onInput={->(e) { name = e.target.value }} />
      <button onClick={-> { reply = greet_server(name) }}>Call Ruby Server</button>
      {reply != "" ? <p>{reply}</p> : nil}
    </section>
  )
end
```

---

## Running Behind Rack / Puma / Falcon

`Lyn::Http::App` is a standard Rack callable (`call(env) -> [status, headers, body]`):

```ruby
# config.ru
require "lyn_rails"
run Lyn::Http::App.from_config(__dir__)
```

See [Ruby on Rails Integration](rails-integration.md) to drop `.lynr` components straight into an existing Rails app.
