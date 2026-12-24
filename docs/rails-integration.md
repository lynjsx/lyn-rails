# Ruby on Rails Integration

`lyn-ruby` integrates automatically with **Ruby on Rails 7.1 / 7.2 / 8.0+** via `Lyn::Rails::Railtie` — no
Webpacker, jsbundling-rails, Node.js, or manual route wiring required.

This guide is for you if you already have a Rails app and want to add interactive pieces to it (a counter, a live
order list, a form that talks to the server) without adding a JavaScript build. You keep your controllers,
models, routes and ERB views. Lyn adds `.lynr` components that you drop into a view with one helper call.

## Words used in this guide

- **Island**: one interactive component on an otherwise normal server-rendered page. The rest of the page stays
  plain HTML from your ERB view.
- **Railtie**: the standard way a gem plugs itself into Rails when the app boots. Lyn's Railtie sets everything up;
  you don't add routes or middleware by hand.
- **Middleware**: code that sees every request before your controllers. Lyn's middleware answers its own URLs
  (all starting with `/_lyn/`) and passes everything else to Rails.
- **Server function (RPC)**: a lowercase `def` in a `.lynr` file that the browser calls when the user clicks
  something. It runs in your Rails process, so it can use your models.
- **CSRF (cross-site request forgery)**: another website making a visitor's browser send a request to your app,
  with the visitor's cookies. See [section 6](#6-security-csrf-and-cross-site-requests).

For more background, see [concepts](concepts.md).

---

## 1. Install the Gem

```ruby
# Gemfile
gem "lyn-ruby", github: "lynjsx/lyn-ruby", tag: "v0.12.0"
```

Run `bundle install` and restart the server. When Rails boots, `Lyn::Rails::Railtie` automatically:

1. Sets Lyn's root to `Rails.root` and finds your `.lynr` files. If a `lyn.json` file exists in `Rails.root`, it
   reads the keys in it (see [Project structure](project-structure.md#lynjson)). Otherwise it uses `app/views/lyn`
   and `app/components` as sources, `app/views/lyn/pages` as the pages folder and `tmp/cache/lyn` as the cache.
2. Turns on hot reloading and **Lyn Studio (`/_lyn/studio`)** when `Rails.env.development?` (Studio answers only
   requests from this machine, even with `rails s -b 0.0.0.0`, and not those of a tunnel's visitors). Studio is about
   Lyn's own parts: its Mail, Queue & Jobs, Schedules and Live Hub pages list what goes through `Lyn::Mail`,
   `Lyn::Queue`, `Lyn::Schedule` and `Lyn::Live`, not Action Mailer's mails, Active Job's jobs, recurring jobs or
   Action Cable, and they say so. **Run now** for a task needs a `lyn.json` whose `"bootstrap"` file registers it.
3. Inserts `Lyn::Rails::Middleware`, which handles `/_lyn/rpc`, `/_lyn/live`, `/_lyn/assets/*`, `/_lyn/hmr` and
   (in development) `/_lyn/studio`. If you haven't set `config.auth_resolver`, it uses Warden/Devise's user
   (`request.env["warden"].user`) as the signed-in user.
4. Includes `Lyn::Rails::ViewHelpers` into Action View (`lyn`, `lyn_context`, `lyn_scripts`) and
   `Lyn::Rails::ControllerConcern` into Action Controller (`render_lyn`).

The middleware does **not** check Rails' CSRF token by itself. RPC calls are protected by Lyn's own cross-site
checks; [section 6](#6-security-csrf-and-cross-site-requests) shows how to require the Rails token too.

The middleware only answers paths that start with `/_lyn/`. Everything else goes to Rails, so inside Rails:

- `.lynr` **pages** are not served by URL. Show `.lynr` content with `lyn(...)` in a view or `render_lyn(...)` in a
  controller.
- `.lynr` **endpoints** (`route "/api/..."` above a `def`) are not served either; a request to their path reaches
  your Rails routes and gets Rails' 404. Prefer a server function called from a component, or a normal Rails
  controller. If you want to keep a `.lynr` endpoint, send its path to Lyn's Rack app from `config/routes.rb`:

```ruby
# config/routes.rb
Rails.application.routes.draw do
  # Hand /api/lyn/... to Lyn's own router (its `route` endpoints, guards and validation).
  match "/api/lyn/*rest", to: ->(env) { Lyn.app.call(env) }, via: :all
end
```

```ruby
# app/views/lyn/api/health.lynr
route "/api/lyn/health", method: "GET"
def lyn_health
  { "ok" => true, "ruby" => RUBY_VERSION }
end
```

Through `Lyn::Rails::Middleware` alone, `GET /api/lyn/health` falls through to Rails; through `Lyn.app` it
answers `200 {"ok":true,"ruby":"4.0.7"}`. Use `match ... to:` (not `mount`), so the path Lyn sees stays
`/api/lyn/health`.

### Optional: a `lyn.json` for the command line

The `lynr` commands (`lynr check`, `lynr list`) don't know about Rails. Without a `lyn.json` they look in `ui/` and
report `No problems in 0 files`. Add this file to `Rails.root` so both Rails and the CLI agree on where components
live:

```json
{
  "sources": ["app/views/lyn", "app/components"],
  "pages": "app/views/lyn/pages",
  "cache": "tmp/cache/lyn"
}
```

```bash
bundle exec lynr check .
# No problems in 6 files (5 components, 3 server functions, 1 endpoints).
```

Run `lynr check` in CI to catch JSX mistakes before they reach a browser (see
[CLI, LSP and testing](cli-lsp-testing.md)).

---

## 2. Embed `.lynr` Islands in ERB / Haml / Slim Views

### Example: a counter saved in the database

Create `app/components/counter.lynr`:

```ruby
# app/components/counter.lynr
def increment_counter(id, step)
  record = Counter.find(id)
  record.increment!(:value, step)
  record.value
end

def Counter(id:, initial: 0)
  count = state(initial)
  return (
    <div class="counter">
      <strong>{count}</strong>
      <button onClick={-> { count = increment_counter(id, 1) }}>+1</button>
    </div>
  )
end
```

- `Counter` (capitalized) is a component. `id:` and `initial:` are its props, passed from the view.
- `count = state(initial)` makes `count` reactive: when it changes in the browser, the `<strong>` updates.
- Clicking **+1** calls `increment_counter(id, 1)` on the server. It runs inside Rails, so `Counter.find` is your
  ActiveRecord model (here a `counters` table with an integer `value` column). The returned value becomes the
  new `count`.

Render it inside any Rails view and include `<%= lyn_scripts %>` once in your layout (typically before `</body>`):

```erb
<%# app/views/dashboard/show.html.erb %>
<h1>Dashboard</h1>
<%= lyn("Counter", id: @counter.id, initial: @counter.value) %>
```

```erb
<%# app/views/layouts/application.html.erb %>
<!DOCTYPE html>
<html>
<head>
  <%= csrf_meta_tags %>
</head>
<body>
  <%= yield %>
  <%= lyn_scripts %>
</body>
</html>
```

What the browser receives for `lyn("Counter", id: 5, initial: 3)` (real output):

```html
<div data-pe-id="i1" data-pe-comp="Counter" class="counter"><strong><!--pe:t:0-->3<!--/pe:t:0--></strong><button data-pe-e="0">+1</button></div><script type="application/json" data-pe-state="i1">{"state":{"count":3},"props":{"id":5}}</script>
```

The HTML is complete before any JavaScript runs, so the counter shows at once. The small JSON block carries the
state and the props the browser code needs (only `id` here, because only the click handler uses it).
`lyn_scripts` then adds Lyn's runtime and the compiled component code, once per page.

Things to know:

- `lyn_scripts` must come **after** every `lyn(...)` call on the page, because it adds code only for the islands
  that were rendered. Rails renders the view before the layout, so the end of the layout is the right place.
- If a view renders only static `.lynr` components (no state, handlers or `live()`), `<%= lyn_scripts %>` outputs
  **0 bytes**.
- Pass plain values as props (numbers, strings, Hashes from `as_json`), not ActiveRecord objects. Props that the
  browser code uses are written into the page as JSON, visible to anyone who views the source.
- `lyn` is also available as `lyn_component`.

### Sharing request values with `lyn_context`

Use `lyn_context(:current_user, current_user&.slice(:id, :name, :role))` to pass request-scoped values to
`context(:current_user)` inside any island. Call it **before** the `lyn(...)` calls that need it, for example at
the top of the view:

```ruby
# app/components/user_badge.lynr
def UserBadge
  user = context(:current_user, nil)
  return (
    <span class="badge">
      {user ? "Signed in as #{user["name"]}" : "Guest"}
    </span>
  )
end
```

```erb
<%# app/views/dashboard/show.html.erb %>
<% lyn_context(:current_user, current_user&.slice(:id, :name)) %>
<%= lyn("UserBadge") %>
```

Real output: `<span ... class="badge">Signed in as Ada</span>` followed by
`{"state":{"user":{"id":1,"name":"Ada"}},...}`. The value goes into the page, so pass only the fields the
component needs, never the whole user record (password digests, tokens). Values are reset at the start of each
controller action.

---

## 3. Render Full `.lynr` Pages from Rails Controllers

Use `render_lyn` directly inside any Rails controller action when the whole page is a Lyn component:

```ruby
# app/controllers/orders_controller.rb
class OrdersController < ApplicationController
  def index
    render_lyn("OrdersIndex", orders: Order.recent.limit(50).as_json(only: %i[id customer_name]))
  end
end
```

```ruby
# app/views/lyn/orders_index.lynr
def OrdersIndex(orders:)
  Page.title("Orders (#{orders.length})")
  return (
    <main>
      <h1>Orders</h1>
      <table>
        {orders.map { |o| <tr key={o["id"]}><td>{o["id"]}</td><td>{o["customer_name"]}</td></tr> }}
      </table>
      <RecentOrders />
    </main>
  )
end
```

(`Order.recent` stands for a scope in your model; `RecentOrders` is the live component from section 4.)

`render_lyn(name, status: 200, **props)` builds a complete HTML document (it does not use your Rails layout),
automatically injects Rails' `form_authenticity_token` into `<meta name="csrf-token">`, honors `Page.title(...)`,
`Page.head(...)`, `Page.status(...)`, and `Page.redirect(...)` (a redirect becomes Rails' `redirect_to`), and
resets per-request state cleanly around each action. With two orders, the page's title is `Orders (2)`.

Use `render_lyn` for pages built entirely in Lyn, and `lyn(...)` for islands inside your existing ERB pages.

---

## 4. Realtime ActiveRecord Subscriptions (`LiveModel`)

Include `Lyn::Rails::LiveModel` in any ActiveRecord model to broadcast `Lyn::Live.notify` automatically on
`after_commit`:

```ruby
# app/models/order.rb
class Order < ApplicationRecord
  include Lyn::Rails::LiveModel
end
```

After every committed create, update or destroy, the model publishes two events with the payload
`{ "id" => <record id> }`:

- on the table's channel, `"orders"` (from `Order.table_name`), for lists;
- on the record's channel, `"orders:<id>"`, for pages that show one order.

Channels are closed until you open them. Authorize the channel in `config/initializers/lyn.rb`:

```ruby
# config/initializers/lyn.rb
Lyn::Live.channel("orders") { |user| user.present? }
Lyn::Live.channel("orders:*") { |user, ch| user.present? }
```

`user` is the signed-in user (Devise/Warden's, or your `auth_resolver`'s). See
[Channel Authorization](live.md#channel-authorization) for wildcard rules.

### Example: a live "latest orders" box

```ruby
# app/components/recent_orders.lynr
def recent_orders
  Order.order(created_at: :desc).limit(5).as_json(only: %i[id customer_name total_cents])
end

def RecentOrders
  orders = live("orders", recent_orders())
  return (
    <div class="card">
      <h2>Latest orders ({orders.length})</h2>
      <ul>
        {orders.map { |o| <li key={o["id"]}>#{o["id"]} {o["customer_name"]}: {o["total_cents"]} cents</li> }}
      </ul>
    </div>
  )
end
```

```erb
<%# app/views/dashboard/show.html.erb %>
<%= lyn("RecentOrders") %>
```

Now any `.lynr` component using `orders = live("orders", recent_orders())` updates live across every connected
browser tab whenever an `Order` is created, updated, or destroyed: the commit publishes on `"orders"`, each open
page hears about it on its next poll, and calls `recent_orders` again to fetch the new list.

`recent_orders` must be defined in the same `.lynr` file as the component, because the browser calls it again by
name. `live("orders", Order.recent)` would not refresh the list (see
[the three ways to call live()](live.md#the-three-ways-to-call-live)).

### Letting the model choose the channel: `lyn_track`

Instead of naming the channel, you can let the function say what it read. `Order.lyn_track` marks the `"orders"`
channel as read, and `Order.lyn_track(42)` marks `"orders:42"`; `live()` with a single argument subscribes to the
marked channels:

```ruby
# app/components/order_status.lynr
def order_status(order_id)
  Order.lyn_track(order_id)
  Order.find(order_id).as_json(only: %i[id status])
end

def OrderStatus(order_id:)
  order = live(order_status(order_id))
  return <p>Order #{order["id"]}: {order["status"]}</p>
end
```

For `lyn("OrderStatus", order_id: 42)` the island subscribes to `"orders:42"` (real output:
`"live":{"order":{"channels":["orders:42"],"rpc":"order_status","args":[42],...}}`) and updates when that order
is saved.

### When live updates don't reach the browser

Lyn keeps live events in the memory of the Ruby process that published them. They reach browsers only when the
`after_commit` runs **in the same process that serves those browsers**:

- A change made in a Sidekiq/Active Job worker process, a `rails console`, a rake task or a cron job does not
  reach the browsers. Make the change in the web process (for example through an endpoint the job calls).
- Puma in **cluster mode** (`workers 2` or more) runs several processes; a browser's polls may land on a process
  that never saw the event. Use Puma in single mode (no `workers`, any number of threads) for apps that use
  `live()`.

---

## 5. Custom Configuration (`config/initializers/lyn.rb`)

```ruby
# config/initializers/lyn.rb
Lyn.configure do |cfg|
  cfg.sources = %w[app/views/lyn app/components]
  cfg.navigation = "spa"
  cfg.auth_resolver = ->(req) { req.env["warden"]&.user }
  cfg.rpc_guard = ->(fn_name, _args, _req, user) { !fn_name.start_with?("admin_") || user&.admin? }
end
```

- `cfg.sources`: folders searched for `.lynr` files.
- `cfg.navigation`: `"spa"` makes links between Lyn pages load without a full page reload.
- `cfg.auth_resolver`: a lambda that gets Lyn's request and returns the signed-in user (or `nil`). Its answer is
  the `user` in `auth` guards, `rpc_guard` and live channel guards. With Devise you can leave it out; the
  middleware uses Warden's user.
- `cfg.rpc_guard`: called before every server function call (from the Admin Console too) with `(fn_name, args, request, user)`. Return false to
  refuse the call with 403. The example refuses functions whose names start with `admin_` to non-admins.

You can also open live channels and set up mail, cache or queues in this file. More settings (allowed origins,
trusted proxies, `login_path`, error logger) are listed in [auth](auth-and-middleware.md#security-settings-lynconfig).

---

## 6. Security: CSRF and cross-site requests

Out of the box, every RPC (`POST /_lyn/rpc`) must have a JSON body and an `X-Lyn-Rpc: 1` or `X-CSRF-Token`
header, and requests that the browser marks as cross-site are refused with 403. Another website can't send those
headers without a CORS preflight, which Lyn never grants. The browser runtime also sends the
`<meta name="csrf-token">` value (from `csrf_meta_tags` or `render_lyn`) as `X-CSRF-Token`.

Lyn does **not** check that token against Rails' session by itself. If you want Rails' own check as well, plug
in a `config.csrf_verifier`. The [auth guide](auth-and-middleware.md#cross-site-request-protection) shows a
sketch for Rails 7.1+ that calls a private Rails method, so cover it with a test when you upgrade Rails. When a
verifier is set, a request it rejects gets HTTP 419 with `{"ok":false,"error":"Invalid CSRF token"}`.

---

## 7. Errors and tests

Errors raised inside `.lynr` code during `lyn(...)` or `render_lyn` reach Rails (and your error tracker) with
backtraces that name the `.lynr` file and line you wrote. See
[Errors & Backtraces](cli-lsp-testing.md#errors--backtraces).

To test server functions without a browser, point `AppTester` at Lyn's Rack app (it uses the configuration the
Railtie set up):

```ruby
# test/lyn/recent_orders_test.rb
require "test_helper"

class RecentOrdersTest < ActiveSupport::TestCase
  test "recent_orders returns the latest orders as JSON" do
    Order.create!(customer_name: "Ada", total_cents: 4900)
    tester = Lyn::Testing::AppTester.new(Lyn.app)
    res = tester.rpc("recent_orders").assert_ok
    assert_equal "Ada", res.json["result"].first["customer_name"]
  end
end
```

For pages that use `lyn(...)`, keep using Rails' own controller and system tests. More about `AppTester` in
[Studio, LSP and testing](studio-lsp-testing.md#testing-with-lyntestingapptester).

---

## Common mistakes and troubleshooting

**The island renders but clicking does nothing.** `<%= lyn_scripts %>` is missing from the layout, or comes before
the `lyn(...)` calls. Check the page source for `/_lyn/assets/lyn.js`.

**`Unknown Lyn component 'Counter'`.** The file isn't in a source folder (`app/views/lyn` or `app/components`
by default, or the `sources` in `lyn.json`), or the `def` name doesn't match.

**`lynr check` says `No problems in 0 files`.** Add the `lyn.json` from section 1 so the CLI looks in the same
folders as Rails.

**A component with `auth` or `permission` shows nothing.** Both also apply to components rendered with `lyn(...)` and
`render_lyn`. The signed-in user is the one from `config.auth_resolver`, else Warden's (Devise), else your controller's
`current_user`. If your app has none of these, set `auth_resolver`.

**`context(:current_user)` is always `nil`.** `lyn_context` was called after `lyn(...)` (for example in the layout,
which Rails renders after the view). Call it at the top of the view.

**Live updates work in development but not in production.** Look for a second process: Puma cluster mode,
updates made in background jobs, or several servers. See
[When live updates don't reach the browser](#when-live-updates-dont-reach-the-browser).

**Lyn Studio doesn't open on a remote dev box or in Docker.** Studio answers only requests from the same machine.
Use an SSH tunnel (`ssh -L 3000:127.0.0.1:3000 devbox`, then open `http://localhost:3000/_lyn/studio`). See
[Studio](studio-lsp-testing.md#unified-lyn-studio-_lynstudio).

**Which server may others reach in development?** Puma 6.4.3 or newer. Puma up to 6.4.2 and WEBrick let a visitor's
`X_Forwarded_For` replace the `X-Forwarded-For` that a tunnel adds, and Puma 5 reports `127.0.0.1` for a connection that
was reset. Lyn sees only what the server tells it, so with these it can take a visitor for you.

## Next steps

- [Realtime `live()`](live.md): channels, guards and polling in detail.
- [Components](components.md) and [context](context.md): state, handlers and shared values.
- [Auth](auth-and-middleware.md): `auth` guards, `rpc_guard` and the security settings.
- [Studio, LSP and testing](studio-lsp-testing.md): Studio inside `rails s`, editor support, tests.
