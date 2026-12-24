# CLI Commands & Scaffolding (`lynr`)

The `lynr` executable ships with `lyn-ruby` and runs with zero external gems.

You use it to create an app, run the development server, check your `.lynr` files for errors, see what routes your
app has, and run background work. This page explains every command with real output, then lists common problems.

## How to Run `lynr`

| You installed Lyn with | Run commands as |
| --- | --- |
| `gem install` ([for the whole machine](getting-started.md#installation)) | `lynr check` |
| A `Gemfile` (Bundler) | `bundle exec lynr check` |
| A clone of the lyn-ruby repository | `ruby -Ilib exe/lynr check` (from the repository folder) |

The examples below use the short form `lynr`.

**Which app does a command work on?** Most commands take an optional folder (written `[dir]` below). Without it,
they are for the app you are in, also from a folder below it: the nearest one with a `lyn.json`. These two are the same:

```bash
cd my-app && lynr check
lynr check my-app
```

Where there is no app, a command says so and ends with status 1: `There is no lyn.json in /home/you or above: lynr new
my-app makes an app`. (An app without a `lyn.json` that has its files in `ui/` goes on working. In a Rails app without one,
`lynr check` looks at `app/views/lyn` and `app/components`.)

A command or an option that doesn't exist is refused too, and nothing is written. `lynr help <command>` has its options.

**`app/boot.rb` is loaded by most commands.** `serve`, `check`, `list`, `cache`, `clear`, `queue:work` and
`schedule:run` all load the app, which runs the `bootstrap` file named in `lyn.json`. Anything that file needs (for
example environment variables read with `Lyn::Env.require!`) must be available when you run those commands too,
including in CI.

## Command Reference

| Command | Description |
| --- | --- |
| `lynr new <folder> [--minimal\|--api\|--saas]` | Make an app in the [standard layout](project-structure.md), in a new or empty folder |
| `lynr serve [dir] [--port 8080] [--host 127.0.0.1] [--no-hot]` | Start the pure-Ruby `DevServer` with hot reload and Lyn Studio |
| `lynr build [dir]` | Compile every file for a production start |
| `lynr serve [dir] --prod` | Production: from the build, no hot reload, Studio or error details |
| `lynr serve [dir] --split [--replicas=N] [--split-port=N]` | Start the app and a process for each `service "name"` ([microservices](microservices.md)) |
| `lynr serve [dir] --split=billing` | Run as one service: only signed calls from other nodes; sets `LYN_SPLIT_ROLE` (`--only` is an alias) |
| `lynr split:plan [dir] [--json]` | The services and their functions |
| `lynr check [dir] [--format=text\|json\|github]` | Parse & compile every `.lynr` file via Prism; exit 1 on the first error |
| `lynr list [dir] [--json]` | List all discovered pages, JSON endpoints, components, and RPCs |
| `lynr compile <file.lynr>` | Print compiled Ruby SSR module and tree-shaken JS bundle for inspection |
| `lynr cache [dir]` | Write the compiled Ruby and JS of every `.lynr` file into `.lyn-cache/compiled/` |
| `lynr clear [dir]` | Remove `.lyn-cache/` (see [below](#lynr-cache-and-lynr-clear)) |
| `lynr migrate [dir]`, `migrate:rollback [--steps N]`, `migrate:status` | Run, undo and list [migrations](database.md#schema-migrations) |
| `lynr make:migration <name>`, `make:page`, `make:component`, `make:model` | A new file to fill in |
| `lynr make:crud <Model> [dir] [--fields=...] [--public\|--ability=NAME] [--virtual]` | A page to list, edit and delete a table's rows, and the table when there is none. It asks for a sign-in unless `--public` is given (`--virtual`: every row in a VirtualList, and a form to add one) |
| `lynr ui:list`, `ui:add <Component>\|--all [dir]` | The UI kit, and a copy of one of its components, or of all |
| `lynr queue:status`, `queue:failed`, `queue:retry <id>\|--all` | Job counts, failed jobs, and another try |
| `lynr schedule:work [dir]`, `schedule:list [dir]` | Run due tasks every minute; list them with their next run |
| `lynr queue:work [dir] [--once]` | Process durable background jobs (`--once` drains queued jobs and exits) |
| `lynr schedule:run [dir]` | Run all due cron tasks registered in `Lyn::Schedule` (invoke every minute via cron) |
| `lynr lsp` | Start the built-in stdio Language Server Protocol (LSP 3.17) server |
| `lynr version` | Print `lyn-ruby` and Ruby version (also `-v`, `--version`) |
| `lynr help [command]` | Print every command, or how one is used (also `-h`, `--help`, or no command at all) |

Options can be written as `--port=8080` or `--port 8080`.

## `lynr new`

Makes a working app in a new or empty folder (one with only `.git` in it is fine too; with files in it, it is refused).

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

The starters, each as an option (`--saas`) or as `--preset=saas`:

| Starter | What is in it |
| --- | --- |
| `default` | A first page, `/register`, `/login`, sign-out, and `/dashboard` for who is signed in |
| `minimal` | The first page only: a counter, and a button that calls a Ruby method on the server |
| `api` | JSON endpoints (`/api/items`, `/api/health`) and no pages |
| `saas` | The default one, with `/projects`, where people see and change their own only, and `/settings` |

Each has the layout every Lyn port uses ([Project structure](project-structure.md)): `lyn.json` with every standard key,
`.env` with a random `APP_KEY` that only you can read, `.gitignore`, `app/boot.rb`, `public/style.css`,
`database/migrations/` and `ui/`. The app's name comes from the folder. `--ext=lrb` names the source files `.lrb`.

## `lynr make:crud` and the UI kit

```bash
lynr make:crud Task --fields="title:string,price:float:nullable,status:enum(open|closed),done:boolean"
lynr make:crud User                         # the table exists: its columns are the fields
lynr make:crud Task --ability=tasks.manage  # who may open it; --public asks for no sign-in
```

```text
Created /app/database/migrations/2026_12_18_101530_create_tasks.rb, and the table tasks
Created /app/ui/pages/tasks.lynr

Next steps:
  lynr serve
  Open http://127.0.0.1:8080/tasks

Whoever is signed in may open the page and change its rows: sign up at http://127.0.0.1:8080/register.
```

Who may open the page and change its rows:

| Option | Who |
| --- | --- |
| none, or `--auth` | Whoever is signed in. For the table of the accounts: only the role `admin` |
| `--ability=tasks.manage` | Accounts with that permission, and the role `admin` |
| `--public` | Everybody |

The command prints this and a way in, such as the line that gives an account the role. An app without a sign-in needs one
first ([auth](auth-and-middleware.md)), or `--public`.

The page lists, searches, sorts, creates, edits and deletes rows, with the form checked on the server; it is your file
from then on. Made from an existing table, it leaves out what holds a secret (`password_hash`, `remember_token`, ...), what
decides who may do what (`role`, `roles`, `is_admin`, `is_staff`, `is_superuser`, `admin`, `permissions`), and what its model
calls `hidden`: in the list, in the form, in what it saves and in its queries, so none of it reaches the browser. The command
prints which columns these are, and a comment at the top of the page names them, also those that a new row needs a value
for. Columns that you name with `--fields` are taken as named.

Field types: `string` `text` `integer` `float` `boolean` `email` `date` `datetime` `enum(a|b)`, each with `:nullable`
when it may stay empty. It needs a database connected in `app/boot.rb`.

A table that is there needs an `id` column that is a whole number or text, and is the whole key. New rows get their id
from the database when it numbers them or the column has a default. Otherwise the page gives the next number, or a UUID
in a text column: change that line in the page if your ids have another form.

```bash
lynr ui:list                # DataTable, Pagination, VirtualList
lynr ui:add DataTable       # ui/components/DataTable.lynr
```

```ruby
<DataTable rows={people} columns={[{ "key" => "name", "label" => "Name" }]} title="People" />
```

The files get the extension that `"extension"` in lyn.json says ([.lynr or .lrb](project-structure.md#file-extensions)).

## `lynr serve`

Starts the built-in web server for development.

```bash
lynr serve --port 8080
```

```text
[lyn-ruby] Listening on http://127.0.0.1:8080 (hot reload: on)
[lyn-ruby] Lyn Studio UI: http://127.0.0.1:8080/_lyn/studio
```

| Option | Default | Meaning |
| --- | --- | --- |
| `--port N` | `8080` | Port to listen on. |
| `--host ADDR` | `127.0.0.1` | Address to listen on. `127.0.0.1` accepts connections from your own computer only. Use `0.0.0.0` to let other devices on your network (a phone, a VM) reach the app. [Lyn Studio](studio-lsp-testing.md#why-studio-only-answers-this-machine) and hot reload still answer only this computer. |
| `--no-hot` | hot reload on | Turn off hot reload. This also turns off Lyn Studio and the detailed error messages. |
| `--split=ROLE` / `--only=ROLE` | none | Run as one role of a split deployment. See [Microservices](microservices.md). |

### Hot Module Replacement (HMR)

`lynr serve` enables **automatic, state-preserving Hot Module Replacement (HMR)** by default — no manual browser
refresh needed:

- **Live `.lynr` component swap**: when you save a `.lynr` file (or `.rb` helper under `ui/`, `app/`, `lib/`), the
  server recompiles only changed files and the browser swaps the updated page in place — preserving every island's
  `state()` (matched by component and position), `context()`, and scroll position, while replacing updated handlers
  and markup.
- **Instant CSS hot-swap**: saving a stylesheet under `public/**/*.css` reloads only `<link rel="stylesheet">` tags
  in place without touching the DOM or resetting state.
- **Live compile error overlay**: saving a syntax or JSX error shows a red overlay at the top of the page with the
  exact `.lynr` file, line, column, and error message. Saving the fix clears the overlay and updates the page
  automatically, keeping your island state intact.
- **SSE push + automatic poll fallback**: `lynr serve`'s built-in `DevServer` streams Server-Sent Events on
  `GET /_lyn/hmr` (`Accept: text/event-stream`), pushing new fingerprints within ~150 ms. When mounted inside Rack,
  Puma, or Rails in development, `GET /_lyn/hmr` answers with JSON (`{"code":"...","css":"...","version":"..."}`,
  `cache-control: no-store`) and `hmr.js` falls back to polling automatically.
- **Dev-only & loopback-only**: `/_lyn/hmr` enforces the same checks as Lyn Studio: only a visitor at this computer,
  not one of a tunnel or proxy, and only a local `Host` (`403` otherwise).
  `app/boot.rb` and `lyn.json` execute once at startup, so restart `lynr serve` (`Ctrl+C`)
  when changing startup configuration.

What changes with `--no-hot` (or [in production](#development-or-production)):

```bash
lynr serve --no-hot
```

```text
[lyn-ruby] Listening on http://127.0.0.1:8080 (hot reload: off)
```

- `.lynr` files are compiled once at startup; edits need a restart.
- Pages omit `<meta name="lyn-hmr">` and `hmr.js` (static pages ship **0 bytes of JS**).
- `/_lyn/hmr` and `/_lyn/studio` answer `404`.
- An unexpected error in a server function or endpoint answers `{"ok":false,"error":"Internal Server Error"}`
  instead of the real message and stack trace. This is what you want in production, because error messages can
  reveal details about your code.

### Error details are for this computer

While you develop, the answer to an unexpected error says what went wrong: a page with the message, the line of the `.lynr`
file and the stack, or JSON with the message for a server function and an endpoint. Only a browser on this computer gets
them, by the same rule as Lyn Studio. Everybody else, such as a phone in your network or a visitor of a tunnel, gets
status 500 and a plain answer without them. The terminal always has the details. Passwords and keys in a message are
hidden for everybody. What your code tells its visitors (`Lyn::RpcError`, a validation error) is told to everybody.

### Development or production

Lyn reads `LYN_ENV`, `APP_ENV`, `RAILS_ENV` and `RACK_ENV`, in the environment or in the `.env` that `app/boot.rb` loads.
It is production when one of them is `production` or `prod`, or a name Lyn doesn't know, such as `staging`: Lyn then says so
in one line. Development has these names: `development`, `dev`, `local`, `test`, `testing`. When none of the four is set, it is
development, unless the app was built: after `lynr build`, an app that a server such as Puma runs is in production until
`LYN_ENV`, `APP_ENV` or `RAILS_ENV` says otherwise (`RACK_ENV=development` doesn't, as Puma and `rackup` set it by
themselves). `lynr serve` stays for developing. In production, sessions need an `APP_KEY` (or `LYN_APP_SECRET`): without one
a line at the start says so. A `.env` file that is there but can't be read counts as production.

A Rails app with environments of its own (`staging`, `review`) is therefore a production app for Lyn: no Lyn Studio, no
hot reload, no error details, and a missing secret is an error.

With `--split`, the server prints the role first. When `LYN_SERVICE_SECRET` is set and the role is not `ui`, server
function calls must carry a valid signature:

```text
Lyn split service role: api
RPC requires a valid X-Lyn-Service-Sig (LYN_SERVICE_SECRET)
[lyn-ruby] Listening on http://127.0.0.1:8080 (hot reload: on)
```

`lynr serve` keeps running until you press `Ctrl+C`.

## `lynr check`

Compiles every `.lynr` file without starting a server. Run it before committing, and in CI.

```bash
lynr check
```

```text
No problems in 8 files (8 components, 2 server functions, 0 endpoints).
```

When a file has a syntax error, `lynr check` prints the file, line and column, and exits with status 1:

```text
/home/you/my-app/ui/pages/broken.lynr:2:21: Mismatched closing tag </div>; expected </p> (opened at line 2)
```

It stops at the **first** error. Fix it and run `lynr check` again until it reports no problems.

Choose the output format with `--format`:

| Format | Use it for | Output on error |
| --- | --- | --- |
| `text` (default) | Reading in a terminal | `file:line:col: message` |
| `json` | Scripts and editors | `{"ok":false,"errors":[{"file":"...","line":2,"col":21,"message":"Mismatched closing tag </div>; expected </p> (opened at line 2)"}]}` |
| `github` | GitHub Actions | `::error file=...,line=2,col=21::Mismatched closing tag </div>; expected </p> (opened at line 2)` |

On success, `--format=json` prints a summary:

```json
{"ok":true,"files":8,"components":8,"rpcs":2,"endpoints":0,"errors":[]}
```

What `lynr check` does **not** catch: it checks syntax and compiles the files, but it does not run your pages.
Mistakes such as calling a method that does not exist, a page whose component name does not match its file name,
or two sibling tags in one `return (...)` only show up when you open the page or run `lynr list`. See
[Troubleshooting](#troubleshooting).

## `lynr list`

Shows every URL, endpoint, server function and component Lyn found. Use it when a page answers 404, or to check
which methods the browser can call.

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

- **Pages** are the URLs that render a component. `:id` marks a part of the URL that becomes a keyword argument.
- **Endpoints** are lowercase methods with a `route` line. An app with an upload endpoint shows a line such as
  `POST   /api/avatar           -> upload_avatar (/home/you/my-app/ui/api/upload.lynr)`.
- **Server Functions (RPC)** are the lowercase methods the browser is allowed to call through `POST /_lyn/rpc`.
  Every name here is reachable by anyone who can reach your app, so each one should validate its arguments and,
  when needed, check the user (see [Auth](auth-and-middleware.md)). A method that is missing from this list cannot
  be called from the browser. Two files can't each have a server function of one name: that is a compile error.
- **Components** lists every component name. Names are shared across files; if you expected two components with
  the same name, one of them replaced the other.

`--json` prints the same information as JSON (`pages`, `endpoints`, `rpcs`, `components`), for scripts:

```json
{
  "pages": [
    {
      "path": "/greeting",
      "component": "Greeting",
      "file": "/home/you/my-app/ui/pages/greeting.lynr"
    }
  ],
  "endpoints": [],
  "rpcs": [
    "make_greeting",
    "greet_server"
  ],
  "components": [
    "About",
    "Clicks",
    "Greeting",
    "Hello",
    "Index",
    "Layout",
    "NotFound",
    "UserShow"
  ]
}
```

(Shortened: the real output lists every page in `"pages"`.)

## `lynr compile`

Shows what Lyn generates from one file: the Ruby module used on the server, and the JavaScript sent to the
browser. You never need this to build an app, but it is the best way to see what is going on, or to check that a
page really sends no JavaScript.

```bash
lynr compile ui/pages/about.lynr
```

```text
=== RUBY (Lyn::Compiled::M_About_77182fc61579) ===
# frozen_string_literal: true
# Compiled by lyn-ruby from /home/you/my-app/ui/pages/about.lynr

module Lyn::Compiled::M_About_77182fc61579
  extend ::Lyn::Runtime::Helpers

  def self.About(children: nil)
    Page.title("About — lyn-ruby")
    return ::Lyn::Runtime::RawHtml.wrap(::Lyn::Runtime::RawHtml.new("<section" + (" class=\"card\"") + ">" + ...))
  end

end

Lyn::Compiled::M_About_77182fc61579::LYN_CLIENT_PROPS = {}.freeze
=== JS (modules: ; rb: ) ===
(0 bytes — static component)
```

(The long `RawHtml` line is shortened here.)

For an interactive page, the JS part shows which runtime modules and Ruby helpers the page needs, and the
generated handlers:

```bash
lynr compile ui/pages/clicks.lynr
```

```text
=== JS (modules: ; rb: ) ===
__lyn.register("Clicks", { events: [{ el: 0, event: "click", fn: (s, p, e) => { (s.count += 1); } }], texts: { "0": (s, p) => (s.count) } });
```

- `modules:` lists the parts of the browser runtime the file uses, such as `server` (calls to server functions),
  `blocks` (markup that appears, disappears or repeats), `live`, `call`, `nav`.
- `rb:` lists the Ruby methods translated to JavaScript, such as `upcase` or `map`. Only those are sent to the
  browser. See [Ruby Functions in the Browser](browser-stdlib.md).
- A call to a server function shows up as `await __lyn.callServer("name", [...])`. If you expected a server call
  and see a plain `name(...)` instead, the method is not defined in the same file.

The argument must be a path to a `.lynr` file. Without one, `lynr compile` prints
`Usage: lynr compile <file.lynr>` and exits with status 1.

## `lynr build`

```bash
lynr build                              # every .lynr file, compiled, in .lyn-cache/build.bin
lynr serve --prod --host 0.0.0.0        # reads it: no compiling at the start
# [lyn-ruby] production: 8 of 8 files from lynr build
```

It prints every compile error and exits with 1, so a broken file fails the deploy; `app/boot.rb` doesn't run, so the
build machine needs no secrets. A file that changed after the build is compiled at the start, and so is everything after
a change of Ruby, Lyn or the app's folder: build in the folder the app runs in.

A Rails app reads the build in production too, when its folders are in `lyn.json`.

## `lynr cache` and `lynr clear`

```bash
lynr cache      # the generated code to read: .lyn-cache/compiled/about.77182fc61579.rb, clicks.783a95656ab5.js, ...
lynr clear      # deletes .lyn-cache/, with the build
```

When lyn.json's `cache` names another folder, `lynr clear` deletes only Lyn's own files in it, and other files stay. It
deletes nothing, and exits with 1, when that folder holds something of the app (`"cache": "."`, `"ui"`, `"public"`).

No server reads `compiled/`. Add `.lyn-cache/` to `.gitignore`.

## `lynr queue:work`

Runs background jobs that were queued with `dispatch_job(...)` / `Lyn::Queue.dispatch(...)`. Jobs are defined in
`app/boot.rb` with `Lyn::Queue.define`. See [Queue & Schedule](queue-and-schedule.md).

```bash
lynr queue:work --once
```

```text
Processed 0 job(s).
```

```bash
lynr queue:work
```

```text
Lyn Ruby queue worker started (Ctrl+C to stop)...
```

- `--once` runs every job that is ready, prints how many ran, and exits.
- Without `--once`, the worker keeps running and checks for jobs a few times per second.

Things to know, because the worker is a **separate process** from the web server:

- The worker only sees jobs stored on disk. Call `Lyn::Queue.use_directory(...)` in `app/boot.rb` (and make sure
  `lyn.json` names `app/boot.rb`). Without it, jobs live only in the memory of the process that queued them, and
  the worker reports `Processed 0 job(s).`
- The worker reads that folder **when it starts**. A long-running `lynr queue:work` does not see jobs queued after
  it started. Running `lynr queue:work . --once` regularly (for example every minute from cron) picks up new jobs
  each time.
- Progress reported by a job in the worker process (`job.progress(...)`) does not reach `live()` subscribers of the
  web server, which run in another process. For live progress bars, run jobs inside the web server process instead
  (see [recipe 10 in the cookbook](snippets.md#10-background-job-with-live-progress-bar)).

## `lynr schedule:run`

Runs the scheduled tasks that are due **this minute**, then exits. Tasks are registered in `app/boot.rb`:

```ruby
# app/boot.rb
Lyn::Schedule.every_minute("heartbeat") { |time| puts "heartbeat at #{time.strftime('%H:%M')}" }
Lyn::Schedule.daily_at("nightly_report", "02:30") { puts "building report" }
```

```bash
lynr schedule:run
```

```text
heartbeat at 12:34
Ran scheduled task(s): heartbeat
```

When nothing is due, it prints `No scheduled tasks due.`

`lynr schedule:run` does not keep running by itself. Ask your system's scheduler to start it once a minute, for
example with a crontab line:

```text
* * * * * cd /path/to/my-app && bundle exec lynr schedule:run . >> log/schedule.log 2>&1
```

Other helpers: `every_five_minutes`, `hourly(name, minute: 0)`, `weekly(name, day: 0, hhmm: "00:00")` and
`cron(name, "*/15 * * * *")` for any 5-field cron expression. See [Queue & Schedule](queue-and-schedule.md).

## `lynr lsp`

Starts the Lyn language server on standard input/output (LSP 3.17). You do not run it by hand: your editor starts
it to show `.lynr` errors as you type. See [Lyn Studio, LSP & Testing](studio-lsp-testing.md) for editor setup.

## `lynr version` and `lynr help`

```bash
lynr version
```

```text
lyn-ruby 0.13.0 (Ruby 4.0.7)
```

`lynr help` (or `lynr` alone) prints a short summary of the commands. An unknown command prints the same summary
and exits with status 1.

## CI / GitHub Actions Integration

Add a fast static check step with native GitHub annotations:

```yaml
- name: Check Lyn Ruby templates
  run: bundle exec lynr check . --format=github
```

On an error, GitHub Actions shows the message on the job summary; the step fails because `lynr check` exits with
status 1. Remember that the check loads `app/boot.rb`: give the step the environment variables it needs.

## Production

```dockerfile
RUN bundle exec lynr build .
CMD ["bundle", "exec", "lynr", "serve", ".", "--prod", "--host", "0.0.0.0", "--port", "8080"]
```

`--prod` sets `LYN_ENV=production`: no hot reload, no Studio, no error details. `Lyn::Http::App`
is also a Rack application (`call(env)`), for Rails ([Rails integration](rails-integration.md)) or any Rack server.

## Exit Codes

| Command | Exit status 0 | Exit status 1 |
| --- | --- | --- |
| `lynr check` | No problems | A file has a compile error |
| `lynr new`, `lynr compile` | Done | Missing or wrong argument (usage printed) |
| `lynr help`, `lynr version` | Always | — |
| Unknown command | — | Always (usage printed) |

Scripts can rely on these, for example `lynr check || exit 1`.

## Troubleshooting

**`command not found: lynr`**
: Use `bundle exec lynr` if Lyn is in your `Gemfile`. Otherwise run `gem env`, find "EXECUTABLE DIRECTORY", and
  add it to your `PATH`.

**`Address already in use - bind(2) for "127.0.0.1" port 8080 (Errno::EADDRINUSE)`**
: Another program already uses the port, often a `lynr serve` you started earlier in another terminal. Stop it, or
  choose another port with `--port 3001`.

**`lynr check` says "No problems", but the page is broken**
: `check` only compiles. Run `lynr list` to see whether the page and its server functions were found, open the page
  with `lynr serve`, and look at the browser console. Common causes: a component name that does not match its file
  name, a method called from another file, or a block variable named `p`, `s` or `e` inside an event handler (see
  the [cookbook's common mistakes](snippets.md#common-mistakes)).

**A page answers 404**
: Run `lynr list`. If the page is missing, check that the file is under the `pages` folder from `lyn.json`, ends in
  `.lynr`, and defines a component named after the file (`contact_us.lynr` → `def ContactUs` → `/contact-us`).

**A method is missing from "Server Functions (RPC)"**
: Only lowercase methods called from an event handler, a `call()` callback or a `live()` value **in the same file**
  are listed. A method used only while building the page is intentionally not callable from the browser.

**A command crashes with `KeyError` or another error from `app/boot.rb`**
: The command loaded `app/boot.rb`, and it failed. Provide the environment variables it needs (or a `.env` file),
  or fix the error it prints.

**Studio answers 404**
: Studio is only on with hot reload. Start the server without `--no-hot`, and open it through `localhost` or
  `127.0.0.1`.

**`lynr queue:work` never runs my job**
: See the notes under [`lynr queue:work`](#lynr-queuework): set `Lyn::Queue.use_directory` in `app/boot.rb`, and
  restart the worker (or use `--once`) after jobs are queued.

## Next Steps

- [Getting Started](getting-started.md): create and run your first app.
- [How Lyn Ruby Works](concepts.md): what the generated Ruby and JavaScript are for.
- [Lyn Studio, LSP & Testing](studio-lsp-testing.md): the developer dashboard, editor support and `AppTester`.
- [Queue & Schedule](queue-and-schedule.md): defining jobs and scheduled tasks.
- [Microservices](microservices.md): `--split` roles and signed service calls.
