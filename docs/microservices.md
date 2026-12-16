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

Signatures cover the body and the time they were made (`X-Lyn-Service-Sig: t=<unix time>,v1=<hex>`) and are
valid for 5 minutes, so a captured call can't be replayed later. On the receiving node, set the same secret
(`LYN_SERVICE_SECRET`, or `config.service_secret`): RPC then refuses any request whose signature is invalid or
expired. `lynr serve --split=<role>` (any role but `ui`) with a secret set also refuses **unsigned** RPC; elsewhere,
set `config.require_service_signature = true`. To check by hand, use
`Lyn::Service.verify_signature(req.raw_body, req.header("x-lyn-service-sig"), secret)`.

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
- **Rack / Rails Middleware**: Mounts `/_lyn/assets/*`, `POST /_lyn/rpc`, `GET /_lyn/live`, and `/_lyn/studio` with Devise/Warden authentication and Lyn's cross-site protection (see [Auth](auth-and-middleware.md#cross-site-request-protection) to add Rails' CSRF token check).

See also the dedicated [Rails Integration Guide](rails-integration.md).
