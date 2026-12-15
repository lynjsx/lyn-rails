# Microservices (`--split`) & Ruby on Rails Integration

Scale a Lyn Rails application horizontally by splitting heavy RPC workloads onto dedicated service instances, or embed `.lynr` islands directly into an existing Ruby on Rails application.

## 1. `--split` Service Roles & Signed RPC Mesh (`Lyn::Service`)

Run specialized instances of the same codebase using `--split`:

```bash
# Primary web/UI node
lynr serve . --port 8080 --split=ui

# Dedicated compute/billing RPC worker node
lynr serve . --port 8091 --split=billing
```

Register remote services and invoke their server functions with automatic **HMAC-SHA256 (`X-Lyn-Service-Sig`)** signing:

```ruby
# bootstrap.rb
Lyn::Service.register(
  "billing",
  Lyn::Env.get("BILLING_URL", "http://127.0.0.1:8091"),
  secret: Lyn::Env.require!("LYN_SERVICE_SECRET")
)

# Inside any server function or endpoint:
receipt = Lyn::Service.call("billing", "charge_invoice", [invoice_id, amount_cents])
```

Verify incoming service signatures on the receiving node with `Lyn::Service.verify_signature(req.raw_body, req.header("x-lyn-service-sig"), secret)`.

## 2. Domain Events (`Lyn::Events`)

Decouple business logic from notifications, emails, and background jobs:

```ruby
Lyn::Events.on("order.paid") do |payload|
  live_notify("orders", payload)
  dispatch_job("send_receipt", payload)
end

emit_event("order.paid", { order_id: 101, total: 4900 })
```

## 3. Ruby on Rails Integration

When `lyn-rails` is in your Rails `Gemfile`, `Lyn::Rails::Railtie` wires everything automatically:

- **ERB Views**: `<%= lyn("TaskBoard", project_id: @project.id) %>` + `<%= lyn_scripts %>` (0 B JS if only static components were rendered!)
- **Controllers**: `render_lyn "Dashboard", stats: @stats`
- **ActiveRecord Live Sync**:
  ```ruby
  class Order < ApplicationRecord
    include Lyn::Rails::LiveModel
  end
  ```
- **Rack / Rails Middleware**: Mounts `/_lyn/assets/*`, `POST /_lyn/rpc`, `GET /_lyn/live`, and `/_lyn/studio` while inheriting Rails CSRF and Devise/Warden authentication.

See also the dedicated [Rails Integration Guide](rails-integration.md).
