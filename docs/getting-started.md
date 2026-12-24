# Getting Started, Config & `.env`

Lyn Ruby lets you write web pages as Ruby methods that return HTML. The HTML goes straight into your Ruby code,
in `.lynr` files:

```ruby
# ui/pages/hello.lynr
def Hello
  return <h1>Hello from Ruby {RUBY_VERSION}</h1>
end
```

Lyn compiles these files with Ruby's built-in **Prism** parser (part of Ruby 3.3+ / 4.0+). It needs
**0 external gems** and **no Node.js**.

This guide takes you from an empty folder to a small app with a static page, an interactive page, a page that
calls Ruby on the server, and a page with a URL parameter. It takes about 20 minutes. If you want to understand
how things work under the hood first, read [How Lyn Ruby Works](concepts.md).

## Requirements

- **Ruby 3.3 or later**, which brings Prism along. Check with `ruby -v`. Ubuntu 24.04's own Ruby is 3.2, which is too old
  (`gem install` refuses it): there, `sudo snap install ruby --classic` has a current one, or use
  [rbenv](https://github.com/rbenv/rbenv).
- **Git**, to get the gem.
- **SQLite**, for the database of a new app: its library or the `sqlite3` tool. The `--minimal` starter does without.
- Optional: Ruby on Rails 7.1 or later, when you put Lyn inside a Rails app (see [Rails Integration](rails-integration.md)).

```bash
sudo apt install git sqlite3        # Ubuntu, Debian
brew install ruby git sqlite        # macOS, whose own Ruby is too old: export PATH="$(brew --prefix ruby)/bin:$PATH"
```

You do not need Node.js, npm, a JavaScript bundler or any other gem.

## Installation

The gem is released on GitHub, not on RubyGems. For the whole machine:

```bash
git clone --branch v0.12.0 https://github.com/lynjsx/lyn-ruby.git
cd lyn-ruby && gem build && gem install ./lyn-ruby-0.12.0.gem && cd ..
export PATH="$PATH:$(ruby -e 'print Gem.bindir'):$(ruby -e 'print Gem.user_dir')/bin"   # where gem puts commands
lynr version
# lyn-ruby 0.12.0 (Ruby 4.0.7)
```

Write the line with `PATH` into your `~/.bashrc` (or `~/.zshrc`) too, or a new terminal says `command not found: lynr`.

Or with Bundler, in a folder with a `Gemfile` (`bundle init` makes one). Add the line, and run `bundle install`:

```ruby
gem "lyn-ruby", github: "lynjsx/lyn-ruby", tag: "v0.12.0"
```

Then put `bundle exec` in front of every command (`bundle exec lynr version`).

To update, change the version to the [latest release](https://github.com/lynjsx/lyn-ruby/releases), install again, and
restart your servers.

> **Coming from `lyn-rails`?** That was this gem's name up to 0.8. Change it to `lyn-ruby` in your `Gemfile`.
> `require "lyn_rails"` still works, and so do your `.lynr` files, the `lynr` command and the `Lyn::Rails` module.

## Make an app and run it

```bash
lynr new my-app
```

```text
Created the app My App in /home/you/my-app (preset: default)

Next steps:
  cd my-app
  lynr migrate
  lynr serve
  Open http://127.0.0.1:8080
  Lyn Studio, for developing: http://127.0.0.1:8080/_lyn/studio
```

Do what it says:

```bash
cd my-app
lynr migrate
lynr serve
```

```text
[lyn-ruby] Listening on http://127.0.0.1:8080 (hot reload: on)
[lyn-ruby] Lyn Studio UI: http://127.0.0.1:8080/_lyn/studio
[lyn-ruby] Lyn Admin UI:  http://127.0.0.1:8080/_lyn/admin
```

Open `http://127.0.0.1:8080/`. You see a click counter and a text box with a **Call Ruby Server** button. Click it: the
browser asks the server to run a Ruby method and shows the answer, with the server's Ruby version and time. **Sign up**
makes an account and takes you to **Dashboard**, a page that only people who are signed in can open. The **About** page
is static: it sends no JavaScript.

`lynr new` has four starters:

| Command | What is in it |
| --- | --- |
| `lynr new my-app` | A first page, `/register`, `/login`, sign-out, and `/dashboard` for who is signed in |
| `lynr new my-app --minimal` | The first page only, without a table to migrate |
| `lynr new my-app --api` | JSON endpoints (`/api/items`) and no pages |
| `lynr new my-app --saas` | The default one, with `/projects`, where people see and change their own only, and `/settings` |

They have the layout that every Lyn port uses (see [Project structure](project-structure.md)):

```text
my-app/
├── lyn.json              # App settings: name, folders, bootstrap, database, port
├── .env                  # APP_ENV, APP_NAME, a random APP_KEY (never commit it)
├── .gitignore            # .env, .lyn-cache/, the database
├── app/
│   └── boot.rb           # Runs first: loads .env, connects the database
├── database/
│   └── migrations/       # The table of the accounts. lynr make:migration writes here
├── public/
│   └── style.css         # Static files, served as-is at /style.css
└── ui/
    ├── api/
    │   └── auth.lynr     # What the sign-up and sign-in forms send
    ├── components/
    │   └── counter.lynr  # A component the home page uses
    └── pages/
        ├── layout.lynr   # Around every page: the header with the links
        ├── index.lynr    # The home page, GET /
        ├── about.lynr    # GET /about
        ├── register.lynr, login.lynr
        └── dashboard.lynr
```

**Lyn Studio** is a dashboard for developers. It lists your routes and server functions, recent requests,
background jobs, live channels, and your environment variables with secrets hidden. It is only available while
hot reload is on, and only from `localhost`/`127.0.0.1`.

(Pages are `.lynr` files. `.lrb` means the same, for whoever likes it better:
[file extensions](project-structure.md#file-extensions).)

**Hot reload** is on by default with `lynr serve`: when you save a `.lynr` file, the server recompiles it and the
open page updates by itself, keeping what you typed and the islands' state (see
[Hot Module Replacement](cli.md#hot-module-replacement-hmr)). No restart and no refresh needed. Keep the server running while you work through the rest of this guide. Stop it with `Ctrl+C`.

## Your first page

Create a new file:

```ruby
# ui/pages/hello.lynr
def Hello
  Page.title("Hello")

  return (
    <section class="card">
      <h1>Hello, Lyn!</h1>
      <p>Today is {Time.now.strftime("%A")}.</p>
    </section>
  )
end
```

Open `http://127.0.0.1:8080/hello`. You will see the heading and "Today is Wednesday." (with today's day). The
server sends this HTML inside the layout:

```html
<section class="card"><h1>Hello, Lyn!</h1><p>Today is Wednesday.</p></section>
```

What is going on:

- **The file name gives the URL.** `ui/pages/hello.lynr` answers `GET /hello`.
- **The method name must match the file name**, in CamelCase: `hello.lynr` needs `def Hello`, and
  `team_members.lynr` would need `def TeamMembers` (and would answer `/team-members`).
- **A capitalized method is a component.** It returns markup. The markup goes inside `return ( ... )`; the
  parentheses let it span several lines.
- **`{ ... }` runs Ruby.** `{Time.now.strftime("%A")}` is evaluated on the server and its result is written into
  the HTML. Text is HTML-escaped automatically, so a value like `<script>` shows up as text. `nil`, `true` and
  `false` show nothing.
- **`Page.title("Hello")`** sets the browser tab title.
- **The layout wraps the page.** The header with **Home** and **About** links comes from `ui/pages/layout.lynr`,
  which receives your page as `children`.
- **This page is static.** It has no changing values and no event handlers, so the server sends finished HTML and
  no JavaScript for it.

## Make it interactive

Now a page with a button that changes something:

```ruby
# ui/pages/clicks.lynr
def Clicks
  count = state(0)

  return (
    <section class="card">
      <h1>Click counter</h1>
      <p>You clicked {count} times.</p>
      <button onClick={-> { count += 1 }}>Click me</button>
    </section>
  )
end
```

Open `http://127.0.0.1:8080/clicks` and click the button three times. The text changes to "You clicked 3 times."
without reloading the page.

- **`state(0)`** creates a value that can change while the page is open, starting at `0`.
- **`onClick={-> { count += 1 }}`** is an event handler: a Ruby lambda that runs in the browser when the button is
  clicked. Lyn translated it to JavaScript for you.
- **Assigning to `count`** updates every place on the page that shows it. Only the number changes; nothing else is
  redrawn and nothing is sent to the server.

Because this component has state and an event handler, it is an **island**: an interactive area in an otherwise
static page. Read [How Lyn Ruby Works](concepts.md) to see exactly what the server sends.

## Call Ruby on the server

Event handlers run in the browser. When a handler needs the server (a database, files, the server's clock, a
secret API key), put that work in a **lowercase** method in the same file and call it from the handler:

```ruby
# ui/pages/greeting.lynr
def make_greeting(name)
  clean = name.to_s.strip
  clean = "stranger" if clean.empty?
  "Hello, #{clean}! The server clock says #{Time.now.strftime('%H:%M')}."
end

def Greeting
  name    = state("")
  message = state("")

  return (
    <section class="card">
      <h1>Say hello to the server</h1>
      <input value={name} placeholder="Your name" onInput={->(e) { name = e.target.value }} />
      <button onClick={-> { message = make_greeting(name) }}>Send</button>
      {message != "" ? <p>{message}</p> : nil}
    </section>
  )
end
```

Open `/greeting`, type "Ana" and click **Send**. The page shows "Hello, Ana! The server clock says 12:29.".

- **`onInput={->(e) { name = e.target.value }}`** copies what you type into the `name` state. `e` is the browser
  event; `e.target.value` is the text in the input. Setting `value={name}` keeps the input and the state in sync.
- **`make_greeting(name)` inside the click handler** is sent to the server. Lyn registers `make_greeting` as a
  **server function**, the browser posts the arguments to `/_lyn/rpc`, the server runs the method, and the result
  is assigned to `message`. You do not write `fetch`, `async` or `await`.
- **`{message != "" ? <p>{message}</p> : nil}`** shows the paragraph only when there is a message. `nil` renders
  nothing.

> **Security**: a server function can be called by anyone who can reach your app, with any arguments, not only by
> your page. Treat its arguments like form input: clean and validate them (the built-in `validate(...)` helper
> helps), and protect methods that need a signed-in user with `auth`. See
> [Auth & Middleware](auth-and-middleware.md).

## Pages with URL parameters

To build one page for many URLs (`/users/1`, `/users/2`, ...), put a `route` line above the component and give the
component a keyword argument with the same name as the `:id` placeholder:

```ruby
# ui/pages/users/show.lynr
route "/users/:id"
def UserShow(id:)
  Page.title("User ##{id}")

  return (
    <section class="card">
      <h1>User number {id}</h1>
      <p>This page was built for the URL /users/{id}.</p>
    </section>
  )
end
```

Open `/users/7`: the heading says "User number 7" and the tab title is "User #7".

- The value of `id` is always a **string** (`"7"`). Convert it with `id.to_i` before looking up a record.
- Without a `route` line, required keyword arguments are added to the file-based URL instead. For example
  `ui/pages/users/profile.lynr` with `def Profile(id:)` answers `/users/profile/:id`.
- File names with square brackets, such as `users/[id].lynr`, do **not** create a route in Lyn Ruby. Use one of
  the two ways above.

## A custom 404 page

Without one, unknown URLs get a bare "404 Not Found". Add a `NotFound` component anywhere under `ui/pages/`:

```ruby
# ui/pages/not_found.lynr
def NotFound
  Page.title("Page not found")

  return (
    <section class="card">
      <h1>We could not find that page</h1>
      <p><a href="/">Go back home</a></p>
    </section>
  )
end
```

Now `/does-not-exist` shows this page inside your layout, with HTTP status 404.

## Check your work

Two commands help you catch mistakes before you open the browser. Run them from the app folder:

```bash
lynr check
```

```text
No problems in 8 files (8 components, 2 server functions, 0 endpoints).
```

`lynr check` compiles every `.lynr` file and stops at the first syntax error it finds, printing file, line and
column:

```text
/home/you/my-app/ui/pages/broken.lynr:2:21: Mismatched closing tag </div>; expected </p> (opened at line 2)
```

`lynr list` shows every URL and server function the app has:

```bash
lynr list
```

```text
Pages:
  GET /greeting                -> Greeting (/home/you/my-app/ui/pages/greeting.lynr)
  GET /clicks                  -> Clicks (/home/you/my-app/ui/pages/clicks.lynr)
  GET /about                   -> About (/home/you/my-app/ui/pages/about.lynr)
  GET /hello                   -> Hello (/home/you/my-app/ui/pages/hello.lynr)
  GET /                        -> Index (/home/you/my-app/ui/pages/index.lynr)
  GET /users/:id               -> UserShow (/home/you/my-app/ui/pages/users/show.lynr)
Endpoints:
Server Functions (RPC): make_greeting, greet_server
Components: About, Clicks, Greeting, Hello, Index, Layout, NotFound, UserShow
```

If a page you created is missing from this list, its component name probably does not match its file name. See
[CLI Commands](cli.md) for every command.

## Project Structure

As an app grows, this layout works well. Only `lyn.json` and `ui/pages/` are required. Older apps keep
`bootstrap.rb` next to `lyn.json` and `db/migrations`; that still works (see
[Project structure](project-structure.md#compatibility)).

```text
my-app/
├── .env                  # Local environment variables (keep it out of Git)
├── .gitignore            # List .env and .lyn-cache/ here
├── lyn.json              # App config (name, pages, components, bootstrap, database, port)
├── app/
│   └── boot.rb           # Startup hook (Env, Db, Cache, Queue jobs, Schedule, live channels)
├── database/
│   ├── app.sqlite        # The default SQLite database (lyn.json "database")
│   └── migrations/       # Migrations, run in file-name order
├── public/
│   └── style.css         # Static assets served directly
└── ui/
    ├── api/
    │   └── endpoints.lynr     # JSON endpoints: lowercase methods with `route "/api/..."`
    ├── components/
    │   └── badges.lynr        # Components shared by several pages
    └── pages/
        ├── layout.lynr        # Shared page shell: def Layout(children:)
        ├── index.lynr         # GET /
        ├── about.lynr         # GET /about
        ├── not_found.lynr     # def NotFound: shown for unknown URLs (404)
        └── users/
            └── show.lynr      # route "/users/:id" above def UserShow(id:)
```

- Every `.lynr` file under a folder listed in `"sources"` is compiled. Its components can be used from any other
  file, so component names must be unique across the whole app.
- Only files under `"pages"` become URLs (plus any component with a `route` line).
- Lowercase methods can only be called from the same file. Shared Ruby code (a store, an API client) belongs in a
  plain Ruby file loaded from `app/boot.rb`.
- Files in `public/` are served as they are, at the same path: `public/style.css` is `/style.css`. Files and
  folders whose name starts with a dot (such as `.env`) are never served.

## `lyn.json` Reference

This is the file `lynr new` writes (the same keys in every Lyn port):

```json
{
  "name": "My App",
  "sources": ["ui"],
  "pages": "ui/pages",
  "components": "ui/components",
  "extension": "lynr",
  "public": "public",
  "cache": ".lyn-cache",
  "navigation": "spa",
  "bootstrap": "app/boot.rb",
  "database": "database/app.sqlite",
  "migrations": "database/migrations",
  "port": 8080
}
```

| Key | Default | What it does |
| --- | --- | --- |
| `sources` | `["ui"]` | Folders searched (with their subfolders) for `.lynr` files. |
| `pages` | `"ui/pages"` | Folder whose files become URLs. Set it to `false` to turn off file-based pages and use only `route` lines. |
| `navigation` | `"spa"` | `"spa"`: links inside the app are handled by the small `nav.js` script. Any other value, such as `"mpa"`: links are ordinary links, and pages without islands load no JavaScript at all. See [Pages](pages.md). |
| `public` | `"public"` | Folder of static files served as they are. |
| `bootstrap` | none | Ruby file loaded once when the app starts. Without this key, no bootstrap file is loaded. |
| `cache` | `".lyn-cache"` | Folder that `lynr build` and `lynr cache` write compiled output to and `lynr clear` deletes. |
| `name` | none | The app's name: the title of a page that sets none, and the Admin Console's (`<name> Admin`). Without it `APP_NAME` of `.env` is, or the folder's name. |
| `components` | `"ui/components"` | Where `lynr ui:add`, `lynr make:component` and Studio's UI kit put components. |
| `database` | none | The default SQLite database, used when the bootstrap connects none. Opened on the first query. |
| `migrations` | `"database/migrations"` | The migrations folder (`db/migrations` is still read when only that one exists). |
| `port` | `8080` | The port `lynr serve` listens on unless `--port` is given. |

All paths are relative to the folder that holds `lyn.json`. Other keys are ignored. In particular, there is no
`lyn.json` switch for Lyn Studio: it is on whenever hot reload is on (`lynr serve` without `--no-hot`).

## Environment Variables & `.env`

Settings that change between your laptop and production (ports, passwords, API keys) belong in environment
variables, not in code. Lyn includes `Lyn::Env` to read them and to load a `.env` file, with no `dotenv` gem
required.

`lynr new` already loads `.env` in `app/boot.rb`, the startup file lyn.json names in `"bootstrap"` (in a Rails
app, use `config/initializers/lyn.rb`):

```ruby
# app/boot.rb
Lyn::Env.load(File.expand_path("../.env", __dir__))

PORT      = Lyn::Env.int("PORT", 8080)
DEBUG     = Lyn::Env.bool("LYN_DEBUG", false)
SECRET    = Lyn::Env.require!("LYN_APP_SECRET")
DB_PATH   = Lyn::Env.get("DB_PATH", "database/app.sqlite")
```

| Method | Returns |
| --- | --- |
| `Lyn::Env.load(path)` | Reads `KEY=value` lines into `ENV` and returns them as a hash. A variable that is already set is **not** overwritten (pass `overwrite: true` to change that). A missing file is skipped. |
| `Lyn::Env.get(key, default = nil)` | The value as a string, or `default` when it is missing or empty. |
| `Lyn::Env.int(key, default = 0)` | The value converted with `to_i`, or `default`. |
| `Lyn::Env.bool(key, default = false)` | `true` for `1`, `true`, `yes` or `on` (any case), `false` for any other value, `default` when missing. |
| `Lyn::Env.require!(key)` | The value, or raises `KeyError` ("Required environment variable ... is missing"). |

Inside `.lynr` files you can also write `env("KEY", "default")`, which does the same as `Lyn::Env.get`.

Example `.env`:

```dotenv
APP_ENV=development
PORT=8080
LYN_APP_SECRET=replace-with-64-char-random-hex
DB_PATH=database/app.sqlite
REDIS_HOST=127.0.0.1
REDIS_PORT=6379
S3_BUCKET=my-assets
S3_REGION=auto
S3_ENDPOINT=https://account-id.r2.cloudflarestorage.com/my-assets
S3_ACCESS_KEY=your-access-key
S3_SECRET_KEY=your-secret-key
```

Lyn does not read these `S3_*` names by itself: your `app/boot.rb` passes them to `Lyn::Storage::S3Disk.new(...)`.
The example is for Cloudflare R2, where the endpoint must **end with the bucket name**. For Amazon S3, leave
`S3_ENDPOINT` out and set a real region such as `S3_REGION=eu-west-1` (the default `auto` only works for R2). See
[Uploads & Storage](uploads-and-storage.md) for the full setup.

The format is one `KEY=value` per line. Blank lines and lines starting with `#` are ignored, a leading `export `
is allowed, values may be wrapped in `"double"` or `'single'` quotes, and a ` # comment` after an unquoted value
is dropped.

To create a random secret, run `ruby -rsecurerandom -e 'puts SecureRandom.hex(32)'`.

> **Security**: Never commit `.env` to Git. Keys matching `SECRET`, `TOKEN`, `PASSWORD`, `PASSWD`, `KEY`,
> `CREDENTIAL`, `AUTH`, `PRIVATE`, `DSN`, or `DATABASE_URL` have the middle of their value hidden inside
> **Lyn Studio → Overview → Environment** (**Unmask** and **Copy** fetch the full value of one loaded from a `.env` file).

Keep `.env` in the app folder, never inside `public/`. In production, set real environment variables on the
server instead of shipping a `.env` file.

## Common mistakes

**`command not found: lynr`**
: The gem's executables folder is not on your `PATH`, or the gem is installed with Bundler only. Use
  `bundle exec lynr ...`, or run `gem env`, find "EXECUTABLE DIRECTORY", and add it to your `PATH`.

**My new page shows 404**
: The component name must match the file name in CamelCase: `ui/pages/contact_us.lynr` needs `def ContactUs`
  (URL `/contact-us`). Run `lynr list` to see the URLs Lyn found. Also check that the file is inside the `pages`
  folder from `lyn.json` and ends in `.lynr`.

**Only the last element shows up**
: A component returns one value. `return (<h1>A</h1> <p>B</p>)` returns only the `<p>`, and `lynr check` does not
  warn about it. Wrap siblings in one element (`<div>...</div>`) or in a fragment (`<>...</>`), which adds no
  extra tag.

**My method is treated as a helper, not a component**
: Component names start with a capital letter: `def Profile`, not `def profile`. A lowercase tag such as
  `<profile />` is treated as a plain HTML tag.

**The form reloads the page when I submit it**
: Call `e.preventDefault()` in the `onSubmit` handler, **with the parentheses**. Without them the method is only
  read, not called, and the browser submits the form the normal way.

**`undefined method` for a method defined in another file**
: Lowercase methods are private to their `.lynr` file. Move the method into the file that calls it, or into a
  plain Ruby module loaded from `app/boot.rb`.

**`app/boot.rb` never runs, or `.env` values are missing**
: `lyn.json` must name it: `"bootstrap": "app/boot.rb"`. Remember that `Lyn::Env.load` does not overwrite variables
  that are already set in your shell.

**`lynr check` crashes in CI with `KeyError`**
: `lynr check`, `lynr list` and the other commands load `app/boot.rb` too. If it calls `Lyn::Env.require!`, set
  that variable in CI as well.

**`Port 8080 on 127.0.0.1 is in use by another program`**
: Another program (maybe another `lynr serve`) uses that port. Stop it, or pick another port:
  `lynr serve --port 3001`.

**My change does not show up**
: The page updates by itself within a second of saving. If it doesn't, check that the server was started without
  `--no-hot`, and look for a compile error (a red box on the page, or in the terminal); refreshing the browser does
  no harm.
  `app/boot.rb` and other plain Ruby files are only read at startup, so restart the server after changing them.

## Next steps

- [How Lyn Ruby Works](concepts.md): what runs on the server, what runs in the browser, and a glossary.
- [Common Snippets & Cookbook](snippets.md): a todo list, a search box, a signup form with validation, pagination,
  a settings page and more.
- [Components, State & `call()`](components.md): props, state, event handlers, forms.
- [Pages, Layouts & Routing](pages.md): layouts, redirects, navigation.
- [JSON Endpoints](endpoints.md) and [Database](database.md): store and serve real data.
- [CLI Commands](cli.md): every `lynr` command and option.
