# Project structure and lyn.json

Every Lyn port (PHP, Go, Python, Ruby, and the rest) uses the same project layout and the same `lyn.json`
keys, so a Lyn app looks the same whatever language runs it. This page is the same in every port; only the
code-entry file and the namespace syntax change. In lyn-ruby the code entry is `app/boot.rb`, and source
folders have no namespace (Ruby components are found by name, across the whole app).

## The layout

`lynr new my-app` creates:

```
my-app/
├── lyn.json              the project's settings (below)
├── .env                  APP_ENV, APP_KEY (random), APP_NAME, DB settings; never committed
├── .gitignore            .env, the cache, database/*.sqlite
├── ui/
│   ├── pages/            pages: ui/pages/index.lynr is /, ui/pages/layout.lynr wraps them
│   └── components/       components the pages use
├── public/               static files (images, CSS, favicon), served as they are
├── database/
│   ├── app.sqlite        the default SQLite database (created on first use, gitignored)
│   └── migrations/       migrations, run in file-name order
├── app/                  server code in Ruby, with the bootstrap (lyn-ruby: app/boot.rb)
└── tests/                optional
```

lyn-ruby needs no Gemfile in a new app (the gem has no runtime dependencies); add one when the app uses other
gems.

Other folders under `ui/` are yours: `ui/api/` for JSON endpoints, `ui/billing/` for a team's feature. Every
`.lynr` file under a source folder belongs to the project.

## File extensions

A source file ends in `.lynr` or in `.lrb`: `card.lynr` and `card.lrb` are the same kind of file. Use the one you like, or
both in one project; components, pages, layouts and hot reloading work across them. To switch, rename the files:
nothing in them changes, and addresses stay the same (`ui/pages/about.lrb` is still `/about`).

`"extension"` in lyn.json says which one the generators write (`lynr make:page`, `lynr make:crud`, `lynr ui:add`,
Studio's UI kit). `lynr new my-app --ext=lrb` starts an app with it. A component can't be in two files, so having both
`card.lynr` and `card.lrb` declare `Card` is an error that names both files; the generators replace or refuse the
file that is there, whichever extension it has.

Every Lyn port has two extensions: its own `.lyn…` one, and `l` with the language's (`.lpy`, `.lrs`, `.lgo`).

## lyn.json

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

Every key may be left out; the default is used then. `lynr new` writes them all so they are easy to find and
change. Paths are relative to the folder lyn.json is in (absolute paths work too).

| Key | Meaning | Default |
| --- | --- | --- |
| `name` | The app's name: the Admin Console's title (`<name> Admin`) | none (`Lyn Admin`) |
| `sources` | The source folders. Ruby has no namespaces, so it is a list (`["ui"]`) | `["ui"]` |
| `pages` | The pages folder; `false` for none (`route` lines still work) | `ui/pages` |
| `components` | The components folder: where `lynr ui:add`, Studio's UI kit and the generators put components | `ui/components` |
| `extension` | What the generators name source files: `"lynr"` or `"lrb"`. Files of both are always read | `"lynr"` |
| `public` | Static files, served as they are (never dotfiles) | `public` |
| `cache` | Compiled files and the cache's data. Give it a folder of its own: `lynr clear` deletes nothing in one that holds something of the app | `.lyn-cache` |
| `navigation` | `"spa"`: links load the next page in the background and keep shared layouts alive; `"mpa"`: every link loads a whole page | `"spa"` |
| `bootstrap` | The code every entry point runs first: `.env`, the database, auth, context | none |
| `database` | The default SQLite database: used when the bootstrap connects no database. Opened on the first query | none |
| `migrations` | The migrations folder: `lynr migrate`, `lynr make:migration`, Studio's Migrations tab | `database/migrations` |
| `port` | The port `lynr serve` listens on unless `--port` is given | `8080` |

A value of the wrong type (`"port": "80a"`) is named in one line when the app starts, and the default is used for
that key; the other keys count as written. `lynr check`, `lynr cache` and `lynr build` fail on it, and Studio's
Diagnostics tab lists it. The app doesn't start at all when lyn.json isn't valid JSON, when `sources`, `bootstrap` or
`middleware` has the wrong type, or when the bootstrap file it names doesn't exist: without those it would run
without its pages, its sign-in or its guards. A key Lyn doesn't know is ignored.

lyn-ruby: any `navigation` value other than `"spa"` (such as `"mpa"` or `"ssr"`) means `"mpa"`. A
`Lyn::Db.connect` in `app/boot.rb` can open another database (in a Rails app:
`Lyn::Db.connect(native: ActiveRecord::Base.connection)`); `database` is the SQLite fallback.

## Folder names and case

The standard folders are lowercase: `ui/pages`, `ui/components`. A port may keep another case only where its
language has a hard rule that requires it.

**lyn-ruby has no such rule.** Folders are lowercase, and so are file names, as usual in Ruby:
`ui/pages/index.lynr`, `ui/pages/users/show.lynr`, `ui/components/counter.lynr`. A page file's URL comes from
its path, and its page component is the one named after the file (`index.lynr` → `def Index`,
`not_found.lynr` → `def NotFound`). Components are found by name, so a component's name must be unique in the
app; its file name doesn't matter.

## Compatibility

Projects made before this layout keep working unchanged:

- lyn-ruby: every key it read before (`sources`, `pages`, `public`, `cache`, `navigation`, `bootstrap`) means
  what it meant, and a `bootstrap.rb` at the project's root works as before when lyn.json names it. The old
  migrations folder `db/migrations` is still read when `database/migrations` doesn't exist and lyn.json sets no
  `migrations`; Lyn then prints one line naming the new folder:
  `[lyn-ruby] lyn.json: the migrations folder is now database/migrations (still reading db/migrations; ...)`.
  Set `LYN_QUIET_NOTICES=1` to hide it.
- Other ports read their old keys and folders too (for example COBOL's `src/`, Lua's `sourceDir`, Java's and
  OCaml's `title`, `data/`, `storage/`) and print one line naming the new key or folder, such as
  `lyn.json: "title" is now "name"`.

`lynr new` only writes the standard layout.

## What `lynr new` writes

Every starter (the default one, `--minimal`, `--api` and `--saas`) writes the same base:
`lyn.json` with every key above, `.env` with a random `APP_KEY`, `.gitignore`, `app/boot.rb`,
`public/style.css`, `ui/pages/`, `ui/components/`, `database/migrations/` (empty folders get a `.gitkeep`). The
presets differ in what is in them:

| Preset | ui/pages | ui/components | Other |
| --- | --- | --- | --- |
| `default` | layout, index, about, register, login, dashboard | counter | users migration, `ui/api/auth.lynr`, the database, queue and live setup in `app/boot.rb` |
| `minimal` | layout, index, about | counter | no database code (`database` still works) |
| `api` | none | none | items migration, `ui/api/endpoints.lynr` |
| `saas` | those of `default`, projects, settings | counter | those of `default`, projects migration |

The app's name comes from its folder: `lynr new my-shop` names it "My Shop" in `lyn.json` and `.env`.

## Upgrading an existing project

The files can stay where they are ([what changes all the same](#what-changes-for-an-app-made-with-0111)). To use the
standard layout:

1. Move `bootstrap.rb` to `app/boot.rb` and set `"bootstrap": "app/boot.rb"`. Paths in it that use `__dir__`
   now start one folder lower: `File.expand_path(".env", __dir__)` becomes
   `File.expand_path("../.env", __dir__)`.
2. Move `db/migrations` to `database/migrations` (`git mv db/migrations database/migrations`), and SQLite files
   to `database/` if you like (change the path in `Lyn::Db.connect`, or drop the connect and set `database`).
3. Add the keys you want: `name`, `components`, `database`, `migrations`, `port`.

### After 0.12.0

- **`lynr new` makes an app with sign-up, sign-in and a dashboard.** What it made before is `lynr new my-app --minimal`, and
  `--api` has no pages now. A folder that holds files is refused.
- **`lynr make:crud User`** writes a page for the role `admin` only: before, everybody who was signed in could change every
  account. `--public` still opens it. A page that is there stays as it is: make it again with `--force`, or write
  `auth "admin"` where it says `auth`.
- **Commands stop at what they don't know**: an option, an argument too many, a folder without an app (`check` said "No
  problems in 0 files" there). `lynr queue:retry --all` with no failed job is no error any more.
- **A bootstrap that runs migrations does that when the app is served, not in a command.** Before, `lynr migrate:status` ran
  what it was asked about, and `migrate:rollback` was undone by the next command. An app that counts on a worker to migrate
  runs `lynr migrate` first.
- **After `lynr build`, an app without `LYN_ENV`, `APP_ENV` and `RAILS_ENV` (also not in `.env`) is in production**, whatever
  server runs it: no Lyn Studio, no error details. `lynr serve` is for developing, as before.
- **A page with `auth` sends signed-out visitors to the app's own page at `/login`** when there is one and `login_path` isn't
  set. Without one they get the 401 page, as before.
- **New migrations are named `2026_12_24_120000_create_posts.rb`**, in UTC, and always sort after those that are there. Two
  made in the same second ran by their names before. The names that you have stay valid.
- **A page that sets no title has the app's name** (`name` in lyn.json, `APP_NAME`, or the folder's). It was "Lyn Ruby".
- **The log has one line for a mistake in a page**, with the file and the line, and not the compiler's own stack.

### 0.12.0

- **An environment name Lyn doesn't know is production.** `LYN_ENV`, `APP_ENV`, `RAILS_ENV` or `RACK_ENV` with a name such as
  `staging` turns off Lyn Studio, hot reload and error details, and a missing `LYN_APP_SECRET` is an error there. Before,
  such an app ran with the development tools. Development is `development`, `dev`, `local`, `test` or `testing`
  ([more](cli.md#development-or-production)).
- **Error details of a development server are shown only on this computer** ([more](cli.md#error-details-are-for-this-computer)).
- **Pages read only "The job failed" of a job that failed**, in development too. Raise `Lyn::RpcError` with a text that
  visitors may read. The worker prints each failure in its log.
- **`make:crud` and Studio's "Create CRUD" leave out more columns of a table**: `pwd`, `private_key`, `permissions` in camel case and
  the like, beside `password_hash`, `role` and `is_admin` as before, and what the model calls `hidden`. The page names them in a
  comment. A page that an older version made from a table with such a column shows it: make it again with `--force`, or
  take the column out.
- **Make your generated pages again** (`lynr make:crud <Model> --force`, after your own changes are safe) when a table's ids can
  be 9007199254740992 or more, such as snowflake ids: a browser rounds them, and Delete in a page of an older version could
  delete the row beside the one you meant. New pages send such numbers as text, and say "Saved" and "Deleted" only when the
  database changed a row.
- **`Lyn::Db` `insert` returns `false`, and a model's `create` returns `nil`, when SQLite inserted no row** (`INSERT OR IGNORE`, a
  trigger). Before, they returned the row inserted before it.
- **Two workers never run the same job at the same time**, whatever the database. Until the last
  worker of an older version has stopped, a job can run twice as before. What a run that lost its lease still reports is ignored
  ([more](queue-and-schedule.md)).
- **A Redis connection that closes in the middle of an answer is an error**, not "no such key". A list of revoked sessions
  that can't be read refuses the session.
- **`<meta name="lyn-permissions">` is only in pages whose browser code asks for a permission** (`is_allowed`, or `permission=""` in
  markup that changes). It was in every page of an app with roles, which asked the database for it. A script of your own that
  reads it needs such a component on the page.
- **Nobody is signed in anew while the table of the accounts can't be read.**
- **`validate` with `nullable`** takes an empty text for a number, a `boolean` or an `in:` choice as `nil`. Before, a page made
  with `make:crud` couldn't save a form whose optional number was left empty.
- **Live events have larger numbers**: clock milliseconds, so they never start over after a restart. A page that is open
  during the update goes on. Events of a transaction are stored after its COMMIT, and dropped by a ROLLBACK
  ([more](live.md)).
- **The Admin Console is closed while its accounts can't be read**: pages answer 403 and its API 503. Before, a
  database that was down opened it to the developer's computer. `LYN_ADMIN_PASSWORD`, `guard:`, `authenticate:` and
  `require_login: false` go on working.
- **`Response.redirect` and `Page.redirect` refuse an address that begins with a space or a control character**, and send
  every character outside ASCII percent-encoded (`/café` is `/caf%C3%A9`). `headers["location"]` shows it as it is sent.
- **A form with more than 20,000 fields is refused** with a 413.
- **An OAuth profile without an id is refused** with `Lyn::Auth::OAuth::Error`.
- **`Lyn::Schedule.cron` and `daily_at` raise nothing** for an expression, a time or a time zone they can't read: that task shows
  its error and never runs, the others do.
- **A failed migration names its file** in its message, and the error is always a `Lyn::Db::Error`; `cause` is the original one.
- **A guard or `route` that Ruby would take for an ordinary call is an error** in `lynr check` and at the start: a name that is
  nearly a directive's (`permision "x"`) above a `def`, a directive with an `if`, or inside the `def`. `route` takes only a path
  written out and `method:` or `methods:` with HTTP methods; before, `route "/x", methd: "POST"` was a GET.
- **Two files that declare the same component are an error that names both** ([file extensions](#file-extensions)). So are
  two layouts or two 404 pages in one folder.

### After 0.11.1: Studio's Activity tab and what goes with it

- **Scheduled tasks are read more strictly.** An expression with a part Lyn can't read (`MON`, `61`, an empty item, `5/15`,
  a range that ends outside the field such as `0-24` for the hour) never runs, and a warning says so. Before, the part
  counted as a number, and such a range as its part inside the field. `7` is Sunday now, and `1-30/5` every fifth minute. Look for `will not run` in the output of `lynr schedule:run` once after the update.
- **A mail driver of your own whose `deliver` returns `false`** still raises nothing, but Studio shows the mail as failed.
- **Admin items of type `form`, `action`, `import` and `custom` no longer load by themselves**, also with
  `auto_load: true`.
- **`Lyn::Http::Response.redirect` and `Page.redirect` refuse an address with a NUL or another control character that
  would lead to another site** (`/`, NUL, `/other.example`). They raise `ArgumentError`, as for every other address
  that isn't on this site.
- **Roles and user groups** (`Lyn::Permissions`, the Admin Console's Access Control): an id of a role or group that doesn't
  exist is refused with `ArgumentError` ("Role #9 not found."), also by `set_user_roles`, `set_group_roles` and
  `set_group_members`; before, it was stored. What such rows gave before counts no more: a role that was deleted
  gives no permission. Reading Access Control makes no tables; the first change makes them.
- **`Lyn::Schedule.run_due!` goes on when the cache is down**: a task with `without_overlapping: true` is then reported as
  failed, and the others run. Before, the cache's error ended the run.
- **Studio's API**: `live/notify` is `live/send` (its `payload` is JSON in a text), `database` and `database/table` are
  `db/tables` and `db/rows` with `?connection=`, and `diagnostics/files` is `checked` in `diagnostics`. The old names
  answer 404.
- **Component demos** don't run on Windows any more, and on Linux only on x86-64 and ARM64: see
  [why](studio-lsp-testing.md#a-component-from-github-is-someone-elses-code).
- Development keeps mails and last runs in `.lyn-cache/studio/`
  ([what and how long](studio-lsp-testing.md#activity-live-events-scheduled-tasks-and-mail)). Keep `.lyn-cache/` in
  `.gitignore`, where `lynr new` puts it.

### What changes for an app made with 0.11.1

- **`name`, `database` and `port` in lyn.json count now.** If yours has them: `lynr serve` listens on that port, the Admin
  Console is called "<name> Admin" (without `name`: "Lyn Admin", as before), and an app whose bootstrap connects no
  database gets that SQLite file.
- **A lyn.json that isn't valid, or names a bootstrap file that doesn't exist, stops the app** ([lyn.json](#lynjson)).
  Before, a missing bootstrap was skipped, and the app ran without its database and sign-in rules.
- **`APP_KEY` signs sessions when `LYN_APP_SECRET` isn't set.** An app that has both in its environment sees no difference.
  One that has only `APP_KEY` signs with it from now on; in production it must have 32 bytes or more.
- **`APP_ENV=production` in the `.env` file that your bootstrap loads turns Studio and hot reload off** under `lynr serve`,
  as it does in the environment.
- **Everybody signs in to the Admin Console once more**: its older sessions end with the update. After 20 failed sign-ins to
  one account in 5 minutes, from addresses that are new to it, those wait ([login](admin.md#7-built-in-login-localhost-picker--production-security)).
- **Studio, and an Admin Console without a password, answer this computer only**, also behind a tunnel or proxy that says who
  it connects for: see [Tunnels and proxies](studio-lsp-testing.md#tunnels-and-proxies).
- **`database/migrations` wins over `db/migrations`** when an app has both; a line at the start says so when migrations are
  left in the old one.
- **`lynr make:*` ends with status 1 when the file exists already** (it is kept, as before), and writes a page's folders in
  lowercase: `make:page Admin/Users` is `ui/pages/admin/users.lynr`.
