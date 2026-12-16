# Ruby on Rails Integration

`lyn-rails` integrates automatically with **Ruby on Rails 7.1 / 7.2 / 8.0+** via `Lyn::Rails::Railtie` — no Webpacker, jsbundling-rails, Node.js, or manual route wiring required.

---

## 1. Install the Gem

```ruby
# Gemfile
gem "lyn-rails"
```

When Rails boots, `Lyn::Rails::Railtie` automatically:
1. Configures component source paths (`app/views/lyn` and `app/components`, or reads `lyn.json` if present in `Rails.root`).
2. Enables hot reloading and **Lyn Studio (`/_lyn/studio`)** in `Rails.env.development?` (answering only requests from this machine, even with `rails s -b 0.0.0.0`).
3. Inserts `Lyn::Rails::Middleware` to handle `/_lyn/rpc`, `/_lyn/live`, `/_lyn/assets/*`, `/_lyn/hmr`, and `/_lyn/studio` with automatic Warden/Devise `current_user` detection and `<meta name="csrf-token">` verification.
4. Includes `Lyn::Rails::ViewHelpers` into `ActionView::Base` and `Lyn::Rails::ControllerConcern` into `ActionController::Base`.

---

## 2. Embed `.lynr` Islands in ERB / Haml / Slim Views

Create `app/components/counter.lynr`:

```ruby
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

Render it inside any Rails view and include `<%= lyn_scripts %>` once in your layout (typically before `</body>`):

```erb
<%# app/views/dashboard/show.html.erb %>
<h1>Dashboard</h1>
<%= lyn("Counter", id: @counter.id, initial: @counter.value) %>
```

```erb
<%# app/views/layouts/application.html.erb %>
<head>
  <%= csrf_meta_tags %>
</head>
<body>
  <%= yield %>
  <%= lyn_scripts %>
</body>
```

- If a view renders only static `.lynr` components, `<%= lyn_scripts %>` outputs **0 bytes**.
- Use `lyn_context(:current_user, current_user&.slice(:id, :name, :role))` in your Rails layout/view to pass request-scoped values to `context(:current_user)` inside any island.

---

## 3. Render Full `.lynr` Pages from Rails Controllers

Use `render_lyn` directly inside any Rails controller action:

```ruby
class OrdersController < ApplicationController
  def index
    render_lyn("OrdersIndex", orders: Order.recent.limit(50).as_json)
  end
end
```

`render_lyn` automatically injects Rails' `form_authenticity_token` into `<meta name="csrf-token">`, honors `Page.title(...)`, `Page.head(...)`, `Page.status(...)`, and `Page.redirect(...)`, and resets per-request state cleanly around each action.

---

## 4. Realtime ActiveRecord Subscriptions (`LiveModel`)

Include `Lyn::Rails::LiveModel` in any ActiveRecord model to broadcast `Lyn::Live.notify` automatically on `after_commit`:

```ruby
class Order < ApplicationRecord
  include Lyn::Rails::LiveModel
end
```

Authorize the channel in `config/initializers/lyn.rb`:

```ruby
Lyn::Live.channel("orders") { |user| user.present? }
Lyn::Live.channel("orders:*") { |user, ch| user.present? }
```

Now any `.lynr` component using `orders = live("orders", list_orders())` (or `orders = live(list_orders())` when `list_orders` calls `Order.lyn_track`) updates live across every connected browser tab whenever an `Order` is created, updated, or destroyed!

---

## 5. Custom Configuration (`config/initializers/lyn.rb`)

```ruby
Lyn.configure do |cfg|
  cfg.sources = %w[app/views/lyn app/components]
  cfg.navigation = "spa"
  cfg.auth_resolver = ->(req) { req.env["warden"]&.user }
  cfg.rpc_guard = ->(fn_name, _args, _req, user) { !fn_name.start_with?("admin_") || user&.admin? }
end
```
