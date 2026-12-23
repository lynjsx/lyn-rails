# Lyn Admin Console (`/_lyn/admin`)

**Lyn Admin** is a built-in, zero-dependency application admin console served at `/_lyn/admin`. It shares the exact look, dark/light theme, SVG-only iconography, and ergonomics of [Lyn Studio](studio-lsp-testing.md), while focusing on **your application's own admin endpoints, REST APIs, CSV imports, RPC functions, and Granular RBAC Access Control** — grouped into top-level tabs and rendered automatically according to each item's declared type.

Unlike Lyn Studio (which is strictly development-only), **Lyn Admin works in both development and production** with built-in authentication, rate-limited login, signed HttpOnly sessions, CSRF header and origin checks, and per-item RBAC.

```bash
bundle exec lyn dev
# App:           http://127.0.0.1:4567
# Lyn Studio UI: http://127.0.0.1:4567/_lyn/studio
# Lyn Admin UI:  http://127.0.0.1:4567/_lyn/admin
```

---

## Built-in Interactive Documentation (Available in Every Tab)

Full interactive documentation is built right into `/_lyn/admin` and accessible from every screen:

- **Topbar `Docs` tab & pill button** (`/_lyn/admin#docs/quickstart`) — opens the searchable 9-guide reference covering Quickstart & Architecture, Discovery & Live Inspector, `admin(...)` & Ruby API Reference, Groups/Tabs & interactive click-to-copy SVG Icon Gallery, Panel Types & Return Shapes (with live semantic badge preview), Forms/Fields & Validation, CSV Import & Export, Permissions & RBAC, and Login/Auth/Troubleshooting.
- **Fixed bottom `Documentation` dock on every tab** — keeps the `Documentation` label pinned at the bottom of the left sidebar with all 9 Docs sub-tabs right below it across Overview, Group tabs, Access Control, and Docs.
- **Contextual `Tab Docs` button in every Group Tab** — click **Tab Docs** in any group tab header (or the compact **Tab Docs** pill in the sidebar `Documentation` header) to expand an inline guide showing that tab's `Lyn::Admin.group(...)` snippet, live discovery breakdown of every panel inside that tab, quick links to matching panel-type docs, and copyable boilerplate targeting that exact group.

---

## 1. Quickstart: Annotate Endpoints & RPCs with `admin(...)`

Place `admin(...)` directly above any `route` endpoint, public RPC server function, or admin-only plain function inside a `.lynr` file:

```ruby
# ui/api/admin.lynr

# 1. KPI Stats card (auto-loads on tab open)
route "/api/admin/kpis", method: "GET"
admin group: "Dashboard", type: Lyn::Admin::STATS, title: "Workspace KPIs", order: 1
def admin_kpis
  {
    "healthy" => true,
    "users" => Lyn::Db.table("users").count,
    "open_tickets" => Lyn::Db.table("tickets").where("status", "open").count
  }
end

# 2. Searchable, sortable, CSV-exportable table (auto-links to group Import CSV)
route "/api/admin/users", method: "GET"
admin group: "Users",
      type: Lyn::Admin::TABLE,
      title: "All Users",
      order: 1,
      columns: %w[id name email role],
      fields: {
        role: { type: "select", options: %w[admin lead member] }
      }
def list_admin_users(role = "", search = "")
  q = Lyn::Db.table("users")
  q = q.where("role", role) unless role.to_s.strip.empty?
  { "items" => q.get }
end

# 3. Auto-generated typed form (admin-only function — never exposed on public /_lyn/rpc!)
admin group: "Users",
      type: Lyn::Admin::FORM,
      title: "Create User",
      order: 2,
      submit_label: "Create Account",
      fields: {
        email: { type: "email", placeholder: "ada@example.com" },
        role: { type: "select", options: %w[member lead admin] }
      }
auth :admin
def create_admin_user(name, email, role = "member")
  clean = validate(
    { name: name.to_s.strip, email: email.to_s.strip.downcase },
    name: "required|min:2",
    email: "required|email"
  )
  id = Lyn::Db.table("users").insert(clean.merge("role" => role))
  clean.merge("id" => id, "role" => role)
end

# 4. Bulk CSV Import (file dropzone + Paste CSV + live preview + Download Template CSV)
route "/api/admin/users/import", method: "POST"
admin group: "Users",
      type: Lyn::Admin::IMPORT,
      title: "Import Users CSV",
      icon: "upload",
      order: 3,
      columns: %w[name email role],
      fields: {
        dry_run: { type: "checkbox", label: "Dry run (validate only)", default: false }
      }
auth :admin
def import_admin_users(file = nil, csv = "", dry_run = false)
  raw = file.is_a?(Lyn::Http::UploadedFile) ? file.read : csv.to_s
  # parse CSV rows and return { "dry_run" => ..., "total_rows" => ..., "imported" => ..., "errors" => [...] }
end

# 5. Destructive operational action with inline confirmation bar
admin group: "Maintenance",
      type: Lyn::Admin::ACTION,
      title: "Prune Expired Sessions",
      confirm: "Remove expired sessions now?",
      danger: true,
      submit_label: "Run Prune"
auth :admin
def prune_sessions(older_than_days = 30)
  { "pruned" => 0, "older_than_days" => older_than_days.to_i }
end
```

---

## 2. How Discovery & Smart Inference Work

### 4 Ways Endpoints & RPCs Appear in `/_lyn/admin`

| Source | Item ID Prefix | Transport | How to Declare | Publicly Exposed? |
|---|---|---|---|---|
| **HTTP Endpoints** | `endpoint:METHOD:/path` | Direct HTTP `GET`/`POST`/`PUT`/`PATCH`/`DELETE` or `multipart/form-data` | Add `admin(...)` alongside `route "/api/..."` in a `.lynr` file | At its `route` URL |
| **Public RPC Functions** | `rpc:fn_name` | `POST /_lyn/rpc` | Add `admin(...)` to a server function called from a browser event handler | Via `/_lyn/rpc` |
| **Admin-Only `.lynr` Functions** | `admin_rpc:fn_name` | `POST /_lyn/admin/api/invoke` | Add `admin(...)` to a plain `.lynr` function with no `route` and no UI callers | **Admin only** (never on `/_lyn/rpc`) |
| **Programmatic Callables** | `registered:id` | `POST /_lyn/admin/api/invoke` | Call `Lyn::Admin.register("id", ...) { ... }` in `app/boot.rb` | **Admin only** |

### Automatic Convention Discovery (`auto_discover: true`)

Even without an explicit `admin(...)` declaration, any `route` endpoint or public RPC is auto-discovered when **any** of these match:

- Route path equals or starts with `/admin` or `/api/admin`, or contains `/admin/`
- Function name starts with `admin_`
- Function declares `auth` containing `admin` (e.g. `auth :admin`, `auth "billing.admin"`)

Plain `.lynr` helper functions without `route` or UI callers are **never** guessed by convention — they only appear when explicitly annotated with `admin(...)`.

Control discovery scope with:
- `admin hidden: true` — exclude a specific route even if its URL starts with `/api/admin/`
- `app.admin(auto_discover: false)` — require explicit `admin(...)` declarations only
- `app.admin(include_all: true)` — surface every endpoint and public RPC in the project (except `hidden: true`)

### Metadata Auto-Inference Rules

When properties are omitted on convention-discovered items:

| Property | Inference Rule |
|---|---|
| `group` | First non-placeholder URL segment after skipping leading `api` / `admin` (e.g. `/api/admin/reports/summary` -> **Reports**); for RPCs, derived from the module/file name; fallback **General** |
| `type` | 1) `file` / `upload` + `import\|csv\|bulk` (or `import_*`) -> `import`<br>2) `stats\|metrics\|kpi\|summary\|overview\|counts` -> `stats`<br>3) `audit\|log\|logs\|activity\|activities\|events\|feed\|history` -> `log`<br>4) `chart\|breakdown\|series\|trend\|distribution` -> `chart`<br>5) `health\|status\|info\|config\|detail\|inspect\|get_\|show_` -> `detail`<br>6) HTTP `GET` or `list_\|all_\|search_\|find_\|browse_\|fetch_` -> `table`<br>7) HTTP `DELETE` or `delete_\|remove_\|purge_\|prune_\|clear_\|reset_\|flush_\|run_\|trigger_\|dispatch_\|revoke_\|suspend_\|ban_` -> `action`<br>8) Otherwise `form` if it takes parameters, else `action` |
| `danger` & `confirm` | Auto-enabled for HTTP `DELETE` or names matching `delete\|remove\|purge\|prune\|flush\|revoke\|reset\|drop\|destroy\|ban\|suspend` |
| `title` | Humanized function name (e.g. `list_admin_users` -> **List Admin Users**) |
| `description` | First summary line extracted from leading Ruby `#` comments above the function |
| `auto_load` | `true` for `table`, `stats`, `log`, `detail`, `chart` **when no required parameter lacks a default**; `false` for `form`, `action`, `import`, `custom` |
| `ability` | Falls back to the function's `auth` ability (or `permission` key) if `admin(ability: ...)` is omitted |

---

## 3. `admin(...)` Macro & Ruby API Reference

### `admin(...)` Options (All 15 Keyword Arguments)

| Parameter | Type | Default | Description |
|---|---|---|---|
| `group:` | `String` | `"General"` | Top-level tab name |
| `type:` | `String` | `Lyn::Admin::ACTION` | One of `table`, `stats`, `chart`, `log`, `detail`, `form`, `import`, `action`, `custom` |
| `title:` | `String, nil` | `nil` | Display title (defaults to humanized function name) |
| `description:` | `String` | `""` | Subtitle shown on the card (falls back to leading `#` comment) |
| `icon:` | `String` | `""` | Built-in SVG icon key (defaults to panel type icon) |
| `order:` | `Integer` | `100` | Sort priority within its group tab (lower comes first) |
| `group_order:` | `Integer, nil` | `nil` | Optional sort priority for the group tab |
| `ability:` | `String, nil` | `nil` | Per-item `Lyn::Auth.can?(ability)` gate (hides from schema + 403 on direct invoke) |
| `fields:` | `Hash` | `{}` | Per-parameter UI overrides keyed by Ruby parameter name |
| `columns:` | `Array<String>` | `[]` | Preferred table column order for `TABLE`, or CSV template header columns for `IMPORT` |
| `confirm:` | `String, nil` | `nil` | Inline amber confirmation prompt required before executing |
| `danger:` | `Boolean` | `false` | Renders the action/submit button in destructive red styling |
| `auto_load:` | `Boolean, nil` | `nil` | Override automatic loading on tab open for `table`, `stats`, `log`, `detail` and `chart` (`nil` uses type default). A `form`, `action`, `import` or `custom` item never loads by itself: Refresh would run it again |
| `submit_label:` | `String, nil` | `nil` | Custom submit button text |
| `hidden:` | `Boolean` | `false` | Exclude from `/_lyn/admin` even if auto-discovery matches |

### `Lyn::Admin.group(...)` & `Lyn::Admin.register(...)`

Configure group tab metadata and register plain Ruby callables/blocks outside `.lynr` files in `app/boot.rb`:

```ruby
Lyn::Admin.group("Overview", icon: "dashboard", order: 1, description: "Live KPIs and charts")
Lyn::Admin.group("Users", icon: "users", order: 2, description: "Accounts, roles, and CSV import")
Lyn::Admin.group("Maintenance", icon: "settings", order: 3, description: "Operational commands")

Lyn::Admin.register(
  "flush_cache",
  group: "Maintenance",
  type: Lyn::Admin::ACTION,
  title: "Flush Cache",
  fields: { tag: { type: "select", options: %w[all routes views] } },
  confirm: "Flush application cache?",
  danger: true,
  submit_label: "Flush Cache"
) do |tag = "all"|
  Lyn::Cache.flush
  { "flushed" => tag }
end
```

### `app.admin(...)` Options (All 10 Keyword Arguments)

| Parameter | Type | Default | Description |
|---|---|---|---|
| `guard:` | `#call(req) -> bool` | `nil` | Explicit access predicate (must return `true`) |
| `ability:` | `String, Symbol, nil` | `nil` | `Lyn::Auth.can?(ability)` gate required to access `/_lyn/admin` |
| `authenticate:` | `#call(login, password, req)` | `nil` | Custom login verifier returning user Hash, `true`, or `nil`/`false` |
| `title:` | `String` | `"<name> Admin"` | Console brand title; `<name>` is `name` in lyn.json (without one: `"Lyn Admin"`) |
| `built_in_login:` | `Boolean` | `true` | Serve built-in login page (`false` redirects guests via `Lyn::Auth.login_redirect`) |
| `require_login:` | `Boolean, nil` | `nil` | Force login in dev (`true`) or let a visitor at this machine in without one (`false`); `nil` auto-enables login when auth is configured |
| `auto_discover:` | `Boolean` | `true` | Enable convention discovery |
| `include_all:` | `Boolean` | `false` | Discover all endpoints and public RPCs |
| `allowed_hosts:` | `Array<String>` | `[]` | Host allow-list (merged with comma-separated `LYN_ADMIN_HOSTS`) |
| `prefix:` | `String` | `"/_lyn/admin"` | Custom mount URL prefix |

---

## 4. Groups, Tabs & Built-in SVG Icons

- **Tab ordering**: `Lyn::Admin.group(..., order: N)` takes precedence, then the lowest `group_order` among items in that group, then the lowest item `order`, then alphabetical.
- **Built-in SVG icon names (23 icons, zero emojis)**:
  `dashboard`, `users`, `tasks`, `settings`, `table`, `stats`, `chart`, `form`, `action`, `log`, `detail`, `import`, `upload`, `download`, `shield`, `database`, `mail`, `key`, `layers`, `folder`, `terminal`, `spreadsheet`, `book`.
- **Automatic group icon fallback**: when `icon:` is omitted, group names containing `dash`/`over`, `user`/`team`/`member`, `task`/`audit`/`order`, `op`/`maint`/`sys`/`set`, `mail`/`notif`, or `db`/`data` automatically receive their matching SVG icon (else `folder`).

---

## 5. Supported Panel Types & Return Shapes

| Constant | Value | Default Auto-Load | Rendered UI | Expected Return Shape |
|---|---|---|---|---|
| `Lyn::Admin::STATS` | `"stats"` | Yes | KPI `.stat` grid + boolean Yes/No coloring + nested sub-tables | Flat scalar Hash + optional nested arrays of row Hashes |
| `Lyn::Admin::TABLE` | `"table"` | Yes | Searchable, sortable, paginated (25/pg) table + Export/Import CSV | Array of row Hashes, or `{items\|data\|rows\|records\|entries\|logs\|events\|users\|tasks\|results: [...]}` |
| `Lyn::Admin::CHART` | `"chart"` | Yes | Proportional horizontal bar chart with share % & optional `color` | Array of `{label, value, color?}` or `{key => number}` Hash |
| `Lyn::Admin::LOG` | `"log"` | Yes | Chronological event/audit stream with status badges and live filter | Array of log/event Hashes |
| `Lyn::Admin::DETAIL` | `"detail"` | Yes | Two-column key/value property inspector with formatted nested JSON | Hash |
| `Lyn::Admin::FORM` | `"form"` | No | Auto-generated labeled typed form with inline HTTP `422` field errors | Any JSON value (auto-refreshes sibling auto-load panels) |
| `Lyn::Admin::IMPORT` | `"import"` | No | Drag-and-drop `.csv` upload, Paste CSV toggle, live preview table, Download Template CSV, and summary stats | Summary Hash (e.g. `{dry_run, total_rows, imported, errors_count, errors}`) |
| `Lyn::Admin::ACTION` | `"action"` | No | Operational command card with optional `danger` styling and inline `confirm` prompt | Any JSON summary (auto-refreshes sibling auto-load panels) |
| `Lyn::Admin::CUSTOM` | `"custom"` | No | Flexible executor with smart response renderer and Raw JSON toggle | Any JSON value |

### Semantic Status Badge Auto-Coloring

Table, log, stats, and detail cells automatically render semantic badges for booleans and common status keywords:
- **Green**: `active`, `completed`, `ok`, `done`, `open`, `enabled`, `pass`, `admin`, `approved`, `true`
- **Amber**: `pending`, `warning`, `warn`, `medium`, `lead`, `delayed`, `in progress`, `draft`
- **Red**: `failed`, `error`, `deleted`, `blocked`, `suspended`, `rejected`, `critical`, `high`, `false`

When a `form`, `action`, or `import` succeeds inside a group tab, read-only auto-loaded panels (`table`, `stats`, `chart`, `log`, `detail`) in the same group automatically refresh so tables and KPIs stay in sync.

---

## 6. Forms, Fields, Parameter Binding & CSV Import

### Parameter Binding by Transport

- Route placeholders (`:user_id`) are URL-encoded into the endpoint path.
- `GET` / `DELETE` parameters bind as query-string parameters.
- `POST` / `PUT` / `PATCH` parameters bind as a JSON request body.
- `file` / `upload` parameters (or `type: Lyn::Admin::IMPORT`) automatically switch the endpoint request to `multipart/form-data`, and `lyn-ruby` automatically coerces sibling boolean/integer/float multipart form fields based on parameter defaults (e.g. `dry_run = false` receives Ruby `false` instead of the string `"false"`).
- A `request` / `req` parameter is automatically injected server-side and hidden from the form UI.

### Automatic Input Type Inference

| Default / Parameter Name | Inferred Control |
|---|---|
| Default `true` / `false` (or name `dry_run`, `is_*`, `has_*`, `enabled`, `force`) | `checkbox` |
| Integer / Float default (or name `*_id`, `limit`, `offset`, `days`, `count`, `page`) | `number` |
| Array / Hash default (or name `json`, `payload`, `config`, `metadata`) | `json` (`<textarea>`, validated via `JSON.parse`) |
| Name `file`, `csv_file`, `upload`, `attachment` | `file` (or interactive CSV Dropzone for `Lyn::Admin::IMPORT`) |
| Name contains `password`, `passwd`, `secret`, `token` | `password` |
| Name contains `email` | `email` |
| Name matches `date`, `*_date`, `due_date`, `start_date`, `end_date` | `date` |
| Name matches `url`, `*_url`, `website`, `endpoint`, `webhook` | `url` |
| Name contains `body`, `content`, `description`, `notes`, `bio`, `message`, `reason`, `sql`, `markdown`, `html`, `csv` | `textarea` |
| Everything else | `text` |

Override any parameter with `fields: { param: { ... } }` supporting `type`, `label`, `options` (array `%w[a b]`, map `{ "k" => "Label" }`, or `[{ value: "k", label: "Label" }]`), `placeholder`, `help`, `default`, `required`, `min`, `max`, `step`, and `rows`.

### CSV Import Pairing

When a `Lyn::Admin::TABLE` and a `Lyn::Admin::IMPORT` share the same `group`, the table toolbar automatically adds an **Import CSV** button beside **Export CSV**. Exported cells that a spreadsheet would run as a formula (they start with `=`, `+`, `-` or `@` and aren't plain numbers) get a leading `'`. Setting `columns: %w[title priority column]` on `Lyn::Admin::IMPORT` generates a **Download Template CSV** button with those headers.

---

## 7. Built-in Login, Localhost Picker & Production Security

`/_lyn/admin` includes a zero-dependency, Studio-styled login page (`/_lyn/admin/login`, `POST /_lyn/admin/api/login`, `POST /_lyn/admin/api/logout`) with brute-force rate limiting, signed HttpOnly session cookies, and a Sign Out button in the topbar.

Login attempts are limited per address (`10` / `60s`; an IPv6 address counts as its `/64` network) and per account (`20` / `300s`, from addresses that haven't signed in to it in the last 30 days, so others can't lock its owner out). With a [cache store shared between processes](cache.md#choosing-a-cache-driver) both limits hold across all of them.

Changing an account's password (or `LYN_ADMIN_PASSWORD` / `LYN_ADMIN_PASSWORD_HASH`) ends the console sessions made with the old one. This doesn't apply to accounts checked by your own `authenticate:`, whose passwords Lyn can't see.

Credentials are verified automatically in this priority order:
1. **Custom verifier**: `app.admin(authenticate: ->(login, password, req) { ... })`
2. **Environment credentials**: `LYN_ADMIN_PASSWORD_HASH` (or `LYN_ADMIN_PASSWORD`) + optional `LYN_ADMIN_EMAIL` / `LYN_ADMIN_USER` (defaults to `"admin"`)
3. **Database `users` table / `Lyn::Auth.users_provider`** (a lambda that lists users): verifies email/username against `Lyn::Auth.table_name` and `Lyn::Auth.password_column` with constant-time dummy-hash PBKDF2 protection

### Who May Enter

Being signed in to your app is not enough. Who may enter depends on the options:

| Configured | Who gets in |
| --- | --- |
| `ability: "x"` | Users for whom `Lyn::Auth.can?("x")` is true |
| `guard:` | Requests your callback returns true for |
| `authenticate:` | Whoever it accepts |
| None of these | Administrators: the `LYN_ADMIN_PASSWORD` login, users whose `role` / `roles` include `admin`, `super`, `superadmin`, `super_admin` or `owner`, and users for whom `Lyn::Auth.can?("admin")` is true. Anyone else gets `403` |

**While the database doesn't answer**, `LYN_ADMIN_PASSWORD` and a `guard:` or `authenticate:` of yours that doesn't ask it go
on working. What needs it lets nobody in: the accounts, their roles, and an `ability:` that a role gives. Such a request
gets a `403` (the API: `503`) with the reason. A rule of yours that raises an error gives `403`, and the error is in the
log.

### Localhost Quick Admin Sign-In (Development Only)

In development the login screen shows a **Localhost Dev — Quick Admin Sign-In** list of the accounts whose `role` is `admin`, `super`, `superadmin`, `super_admin` or `owner`, for one-click sign-in without a password (`POST /_lyn/admin/api/dev-login`). Other accounts are not listed and get HTTP `403`.

It is only for you, on the machine the app runs on. All of these must hold:

- **Nothing else says who may enter.** The app is not in production, and none of `LYN_ADMIN_PASSWORD`, `LYN_ADMIN_PASSWORD_HASH`, `ability:`, `guard:` and `authenticate:` is configured. Once one is, sign in with it.
- **You use a name of this machine**: `localhost`, `*.localhost` or a loopback address (`127.0.0.1`, `[::1]`). A name in `allowed_hosts:` or `LYN_ADMIN_HOSTS` is not enough. At such a name (`myapp.test`) the login page tells you to open it at `localhost`.
- **The connection comes from this machine**, and no header says that a tunnel or proxy passed it on for someone elsewhere: the [same check as Lyn Studio's](studio-lsp-testing.md#tunnels-and-proxies).

A session made this way works only from this machine, and ends when you configure one of the options above.

### The Console in Development

- An app without a `users` table, password or other access rule opens the console without signing in, to a visitor at this machine only. An allowed name works then too.
- Under `lynr serve` the console answers only to local names, IP addresses and the names in `allowed_hosts:` or `LYN_ADMIN_HOSTS`, also when `LYN_ADMIN_PASSWORD` is set: a website whose domain resolves to `127.0.0.1` is refused.
- **To show the console to someone else**, use an HTTP tunnel such as ngrok or cloudflared, set `LYN_ADMIN_PASSWORD`, and put the tunnel's name in `LYN_ADMIN_HOSTS`.
- **What passes on no address can't be told from you**: `ssh -R`, `ngrok tcp`, or a proxy such as nginx with only `proxy_pass`. Its visitors get the quick sign-in and the open console. Never put one in front of a development server that others can reach; the [Studio guide](studio-lsp-testing.md#tunnels-and-proxies) has the lines that a proxy needs.

### Production Configuration (Fail-Closed)

In production ([what counts as production](cli.md#development-or-production)), `app.admin` refuses to start (raising `Lyn::Error`) unless at least one of `ability:`, `guard:`, `authenticate:`, or `LYN_ADMIN_PASSWORD` / `LYN_ADMIN_PASSWORD_HASH` is configured:

```ruby
# Option 1: Gate with Lyn::Auth ability (built-in login screen; pass built_in_login: false for 302 redirect)
app.admin(
  ability: "admin",
  title: "Acme Admin",
  allowed_hosts: ["admin.acme.test"]
)

# Option 2: Custom credential verifier + custom mount prefix
app.admin(
  authenticate: ->(email, pw, _req) { verify_admin(email, pw) },
  title: "Acme Admin",
  prefix: "/internal/admin"
)

# Option 3: Explicit request guard callback (must return true)
app.admin(
  guard: ->(_req) { Lyn::Auth.can?("admin") },
  allowed_hosts: ["admin.acme.test"]
)
```

### Rails Mounting

When running `lyn-ruby` inside Ruby on Rails via `Lyn::Rails::Middleware`, any configured admin prefix (`/_lyn/admin` by default) is intercepted automatically by the middleware and routed directly to `lyn_app.admin_panel` alongside `/_lyn/rpc`, `/_lyn/live`, and `/_lyn/studio`.

Security guarantees enforced on every request:
- Every `/_lyn/admin/api/*` call requires `X-Lyn-Admin: 1`, same-origin `Origin`/`Host`, and non-`cross-site` `Sec-Fetch-Site`.
- Per-item `admin(ability: "...")` (or `auth` / `permission`) hides unauthorized items from `/_lyn/admin/api/schema` and refuses direct `/_lyn/admin/api/invoke` calls with HTTP `403`.
- Target functions' own `auth`, `permission`, and `rate_limit` declarations are always enforced on invocation.
- Responses always include `Cache-Control: no-store`, `X-Frame-Options: DENY`, `Content-Security-Policy: frame-ancestors 'none'`, `Cross-Origin-Resource-Policy: same-origin`, and `Referrer-Policy: no-referrer`.

---

## 8. Granular RBAC — Permission Objects, Roles & User Groups

Lyn Admin includes a built-in **Access Control** tab (`/_lyn/admin#rbac/roles`) where administrators create **Roles**, assign granular **Permission Objects** via categorized checkboxes (or wildcards like `*` and `tasks.*`), create **User Groups**, assign Roles to User Groups, manage group members, and inspect any user's effective permissions live.

The tab and its API (`/_lyn/admin/api/rbac*`) have their own check, on top of the console's:

- **Administrators** (see [Who May Enter](#who-may-enter)), and requests your `guard:`, or an `authenticate:` without `ability:`, let in, may change everything.
- **Someone with the `admin.rbac` permission** may manage roles and groups within their own permissions: they can't grant a permission they don't hold, nor change, assign or delete a role or group that holds one.
- **Anyone else** who may enter the console (through `ability:`) gets `403` there.

### 4 Ways Developers Define & Check Permission Objects

Permission Objects are automatically discovered across your `.lynr` project and surfaced inside `/_lyn/admin#rbac/permissions` and the role permission matrix:

1. **JSX element or component tag (`permission="..."`)** — unauthorized elements are omitted cleanly from both SSR HTML and reactive browser renders (the `permission` attribute is stripped and never leaks into DOM HTML):
   ```ruby
   <div permission="tasks.delete" class="danger-zone">
     <button onClick={-> { delete_task(task["id"]) }}>Delete</button>
   </div>
   <BillingPanel permission="billing.view" />
   ```
2. **Component, page, endpoint, or RPC declaration (`permission(...)`)**:
   ```ruby
   permission "analytics.view", label: "View Board Analytics", group: "Analytics", fallback: ""
   def AnalyticsWidget
     return <div class="analytics">...</div>
   end
   ```
3. **Top component body (`is_allowed()` / `isAllowed()`)**:
   ```ruby
   can_manage_columns = isAllowed("board.manage_columns")
   return "" unless is_allowed("tasks.view")
   ```
4. **Inline JSX flow (`{is_allowed("key") && ...}` / `{isAllowed("key") ? ... : ...}`)**:
   ```ruby
   {isAllowed("tasks.create") && <button onClick={open_create}>New Task</button>}
   {is_allowed("tasks.export") ? <a href="/export">Export CSV</a> : <span>Read-only</span>}
   ```

Effective permissions for the active user are evaluated on the server during SSR and hydrated into `<meta name="lyn-permissions" content='[...]'>` so reactive client-side re-renders and SPA navigations stay 100% consistent with server-side checks. Only pages whose browser code asks for a permission carry the list; the others don't look for it, and don't open the database for it.

### Programmatic RBAC API (`Lyn::Permissions`)

`Lyn::Permissions` automatically persists all 7 RBAC tables (`lyn_permission_objects`, `lyn_roles`, `lyn_role_permissions`, `lyn_user_groups`, `lyn_user_group_members`, `lyn_group_roles`, `lyn_user_roles`) when `Lyn::Db` is connected, and falls back to a thread-safe in-memory store when running without a database:

```ruby
Lyn::Permissions.define(
  "tasks.export",
  label: "Export Tasks CSV",
  category: "Tasks",
  description: "Download task lists as CSV files."
)

lead_role = Lyn::Permissions.create_role(
  "Board Lead",
  slug: "lead",
  description: "Full task management and analytics.",
  permissions: %w[tasks.* analytics.view]
)

Lyn::Permissions.create_user_group(
  "Engineering Leads",
  slug: "engineering-leads",
  role_ids: [lead_role["id"]],
  member_ids: [2, 5]
)

Lyn::Permissions.allowed?("tasks.delete", user)        # => true (matched by tasks.*)
Lyn::Permissions.allowed?("tasks.edit|tasks.manage")   # OR expression
Lyn::Permissions.allowed_all?(%w[tasks.create analytics.view], user)
Lyn::Permissions.inspect_user(2)                       # => { groups:, roles:, effective_permissions: }
```

The tables are made by the first change, not by reading. Each change is one transaction. An id of a role or user group that
doesn't exist is refused with `ArgumentError` ("Role #9 not found."), and nothing is changed.

`Lyn::Auth.can?` automatically checks explicit `Lyn::Auth.define_gate` callbacks first and falls back to `Lyn::Permissions.allowed?` when no explicit gate is registered, clearing permission caches automatically on login, logout, and `Lyn::Auth.reset!`.
