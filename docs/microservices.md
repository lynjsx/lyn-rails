# Microservices (`--split`) & Ruby on Rails Integration

This guide shows how to run one Lyn app as several processes that call each other: for example a **UI node** that
serves pages to browsers and a **billing node** that charges cards. It also covers **domain events**, a simple way
to keep "what happened" separate from "what we do about it". For using Lyn inside an existing Rails app, see the
[Rails integration guide](rails-integration.md).

## Words used in this guide

- **Microservice**: a separate process (often on another machine) that does one job, like billing, and that other
  parts of the app call over HTTP. Here every node runs the **same codebase**; they differ in what you send them.
- **Node**: one running server process, started with `lynr serve`.
- **RPC (remote procedure call)**: calling a function in another process as if it were local. Lyn's browser
  runtime already does this with `POST /_lyn/rpc`; `Lyn::Service.call` does the same from one node to another.
- **Shared secret**: a long random string that every node knows and nobody else does.
- **HMAC signature**: a short code computed from the request body, the time, and the shared secret (HMAC-SHA256).
  The receiving node computes it again; if the codes match, the request came from a node that knows the secret and
  was not changed on the way.
- **Replay**: an attacker records a valid signed request and sends it again later. Lyn's signatures include the
  time and expire after 5 minutes to stop this.
- **Domain event**: a message saying something happened in your business, like `"invoice.paid"`, that other code
  can react to.

### Should you split at all?

Usually not at first. One process is simpler to run, debug and deploy. Split when one kind of work needs to be
isolated: it needs its own machine (CPU-heavy reports), its own secrets (payment keys only on the billing
machine), its own network (a node inside a private network), or its own deploy schedule.

## 1. `service "name"` and `serve --split`

```ruby
# ui/pages/invoice.lynr
service "billing"
auth
def charge_invoice(id, cents)
  { "id" => id, "cents" => cents, "by" => Lyn::Auth.current_user["id"], "node" => ENV["LYN_SPLIT_ROLE"] }
end

def Invoice
  receipt = state(nil)
  return <button onClick={-> { receipt = charge_invoice(42, 4900) }}>{receipt ? "Paid" : "Pay"}</button>
end
```

```bash
lynr serve              # one process: charge_invoice runs in it
lynr serve --split      # the app, and one process for each service
# Service billing      -> http://127.0.0.1:52817
```

The page doesn't change: the browser calls the app, which checks `auth`, `permission`, `rate_limit` and `middleware`, then
sends the call on, signed, with the signed-in user. `RpcError` and validation errors reach the browser as before; a
service that can't be reached answers 503.

```bash
lynr split:plan
# billing
#   charge_invoice               browser and other nodes
lynr serve --split --replicas=2 --split-port=9100    # two processes for each service, on ports 9100, 9101, ...
```

Calls take turns between the replicas. A service process that stops is started again, and all stop with the app.

### On more than one machine

```bash
LYN_SERVICE_SECRET=$SECRET lynr serve --host 10.0.0.7 --port 8091 --split=billing    # on the billing machine
```

```ruby
# bootstrap.rb, on every machine
Lyn::Service.register("billing", "http://10.0.0.7:8091, http://10.0.0.8:8091")       # secret: LYN_SERVICE_SECRET
```

A node started with `--split=billing` refuses every server function call without that signature, and runs the billing
functions itself. `serve --split` doesn't start a service that has an address in `bootstrap.rb`.

Good to know:

- Only a call from the browser (or the Admin Console) is sent on. Ruby code on a page calls `charge_invoice` in its own
  process; `Lyn::Service.call("billing", "charge_invoice", [42, 4900])` calls the node.
- The service trusts the node that signed: the guards above the function ran there and don't run again.
- The user arrives as a hash without keys like `password`, `token` or `secret`; of any other user object, only its `id`.
- Every node serves the app's pages and endpoints too: keep service nodes on a private network.
- A function only other nodes call needs `service` and nothing else; `/_lyn/rpc` answers visitors with 404.

### Example: a UI node that calls a billing node

Both nodes load the same `bootstrap.rb`:

```ruby
# bootstrap.rb (loaded by every node: the UI node and the billing node run the same code)

# Where the billing node listens, and the shared secret both nodes sign and check calls with.
Lyn::Service.register(
  "billing",
  Lyn::Env.get("BILLING_URL", "http://127.0.0.1:8091"),
  secret: Lyn::Env.require!("LYN_SERVICE_SECRET")
)

# Domain events: one place that reacts when an invoice is paid.
Lyn::Live.channel("invoices")
Lyn::Events.on("invoice.paid") do |payload|
  Lyn::Live.notify("invoices", payload)
  Lyn::Queue.dispatch("send_receipt", payload)
end

Lyn::Queue.define("send_receipt") do |payload, job|
  puts "Would email receipt #{payload['receipt']} for invoice #{payload['invoice_id']}"
end
```

(`bootstrap.rb` must be listed in `lyn.json` as `"bootstrap": "bootstrap.rb"`.)

The function the billing node offers:

```ruby
# ui/billing/billing.lynr
# Runs on the billing node. Other nodes call it with Lyn::Service.call("billing", "charge_invoice", [...]).
service "billing"
def charge_invoice(invoice_id, amount_cents)
  raise Lyn::RpcError.new("Amount must be positive", 422) unless amount_cents.to_i > 0
  # ... talk to the payment provider here ...
  {
    "invoice_id" => invoice_id,
    "charged_cents" => amount_cents.to_i,
    "receipt" => "rcpt_#{invoice_id}_#{Time.now.to_i}",
    "node" => ENV["LYN_SPLIT_ROLE"]
  }
end
```

Nothing in the browser calls it, so visitors get `404` for it; a node with the secret gets an answer.

The page on the UI node:

```ruby
# ui/pages/checkout.lynr
# Runs on the UI node. Called by the browser; it calls the billing node in turn.
def pay_invoice(invoice_id, amount_cents)
  begin
    receipt = Lyn::Service.call("billing", "charge_invoice", [invoice_id, amount_cents])
  rescue Lyn::Service::Error, SystemCallError, Timeout::Error, JSON::ParserError => e
    raise Lyn::RpcError.new("Payment failed: #{e.message}", 502)
  end
  emit_event("invoice.paid", receipt)
  receipt
end

def Checkout
  Page.title("Checkout")
  receipt = state(nil)
  error = state("")

  pay = -> do
    error = ""
    begin
      receipt = pay_invoice("inv_42", 4900)
    rescue => ex
      error = ex.message
    end
  end

  return (
    <section class="card">
      <h1>Invoice inv_42: $49.00</h1>
      <button onClick={pay}>Pay now</button>
      {receipt ? <p>Paid. Receipt {receipt["receipt"]}</p> : nil}
      {error != "" ? <p>{error}</p> : nil}
    </section>
  )
end
```

What happens when the visitor clicks **Pay now**: the browser calls `pay_invoice` on the UI node; the UI node
signs a request and calls `charge_invoice` on the billing node; the receipt comes back; the UI node emits
`"invoice.paid"`, which publishes a live event and queues a receipt email; the page shows "Paid. Receipt ...".

`Lyn::Service.call` raises `Lyn::Service::Error` when the other node answers with an error (the message is the
other node's `error`). When the node can't be reached it raises the network error itself (`Errno::ECONNREFUSED`
is a `SystemCallError`; timeouts are `Timeout::Error`), which is why the `rescue` lists them.

### Running it

Make one secret and give it to both nodes **through the environment of the process**:

```bash
export LYN_SERVICE_SECRET=$(ruby -rsecurerandom -e 'puts SecureRandom.hex(32)')

lynr serve . --port 8091 --split=billing
# Lyn split service role: billing
# RPC requires a valid X-Lyn-Service-Sig (LYN_SERVICE_SECRET)
# [lyn-rails] Listening on http://127.0.0.1:8091 (hot reload: on)

# in a second terminal, with the same LYN_SERVICE_SECRET exported
lynr serve . --port 8080 --split=ui
# Lyn split service role: ui
# [lyn-rails] Listening on http://127.0.0.1:8080 (hot reload: on)
```

Real results (the same calls the browser makes):

```bash
# A successful payment: the UI node called the billing node
curl -s -X POST http://127.0.0.1:8080/_lyn/rpc -H 'Content-Type: application/json' -H 'X-Lyn-Rpc: 1' \
  -d '{"fn":"pay_invoice","args":["inv_42",4900]}'
# {"ok":true,"result":{"invoice_id":"inv_42","charged_cents":4900,"receipt":"rcpt_inv_42_1797396011","node":"billing"}}

# The billing node's error reaches the UI node as Lyn::Service::Error
curl -s -X POST http://127.0.0.1:8080/_lyn/rpc -H 'Content-Type: application/json' -H 'X-Lyn-Rpc: 1' \
  -d '{"fn":"pay_invoice","args":["inv_43",0]}'
# {"ok":false,"error":"Payment failed: Amount must be positive","data":null}

# Calling the billing node directly without a signature is refused
curl -s -i -X POST http://127.0.0.1:8091/_lyn/rpc -H 'Content-Type: application/json' -H 'X-Lyn-Rpc: 1' \
  -d '{"fn":"charge_invoice","args":["inv_99",100]}'
# HTTP/1.1 401 Unauthorized
# {"ok":false,"error":"Invalid service signature"}

# The domain event published a live event on the UI node
curl -s "http://127.0.0.1:8080/_lyn/live?channels=invoices&since=0"
# {"cursor":3,"etag":"...","events":[{"id":1,"channel":"invoices","payload":{"invoice_id":"inv_42",...}}]}

# With the billing node stopped
curl -s -X POST http://127.0.0.1:8080/_lyn/rpc -H 'Content-Type: application/json' -H 'X-Lyn-Rpc: 1' \
  -d '{"fn":"pay_invoice","args":["inv_44",100]}'
# {"ok":false,"error":"Payment failed: Failed to open TCP connection to 127.0.0.1:8091 (Connection refused - connect(2) for \"127.0.0.1\" port 8091)","data":null}
```

### How signatures work

`Lyn::Service.call` sends `POST <url>/_lyn/rpc` with the body `{"fn": "...", "args": [...]}` and, when the service
has a secret, the header:

```text
X-Lyn-Service-Sig: t=<unix time>,n=<random nonce>,v1=<hex HMAC-SHA256 of "<t>.<nonce>.<METHOD>.<path>.<body>">
```

Signatures cover the method, path, body, a nonce and the time they were made. They are valid for 5 minutes (300
seconds), and each nonce is accepted once, so a captured call can't be sent again, later or right away, nor to
another endpoint. (Signatures from before v0.3, `t=...,v1=...`, are refused: upgrade both ends together.) Keep the nodes' clocks in sync (NTP); a node whose
clock is more than 5 minutes off rejects every call. A node that runs as several processes needs a
[shared cache store](cache.md#choosing-a-cache-driver) to accept each nonce once in all of them; with the memory store,
each process remembers its own.

On the receiving node, set the same secret (`LYN_SERVICE_SECRET`, or `config.service_secret`): RPC then refuses
any request whose signature is invalid or expired. `lynr serve --split=<role>` (any role but `ui`) with a secret
set also refuses **unsigned** RPC; elsewhere, set `config.require_service_signature = true`. If
`require_service_signature` is on but no secret is configured, every RPC fails with
`500 {"ok":false,"error":"Service secret not configured"}`.

The receiving side reads `LYN_SERVICE_SECRET` when it checks a call, so a secret loaded from `.env` in
`bootstrap.rb` counts. In production (`LYN_ENV`/`RACK_ENV`/`RAILS_ENV`/`APP_ENV` = `production`),
`lynr serve --split=<role>` refuses to start a service node without a secret.

A signature proves who sent a request; it does not hide it. Use `https://` URLs between machines.

To check by hand, use
`Lyn::Service.verify_signature(req.raw_body, req.header("x-lyn-service-sig"), secret)`. For example, an endpoint
that only other nodes may call:

```ruby
# ui/billing/webhooks.lynr
# An endpoint that only accepts calls signed with the shared secret.
route "/internal/refunds", method: "POST"
def create_refund(request, invoice_id, amount_cents)
  secret = Lyn::Env.require!("LYN_SERVICE_SECRET")
  signature = request.header("x-lyn-service-sig")
  unless Lyn::Service.verify_signature(request.raw_body, signature, secret, method: "POST", path: "/internal/refunds")
    raise Lyn::RpcError.new("Invalid signature", 401)
  end
  { "ok" => true, "refunded_cents" => amount_cents.to_i, "invoice_id" => invoice_id }
end
```

The caller signs the exact method, path and body it sends with `Lyn::Service.sign(body, secret, method:, path:)`:

```ruby
body = JSON.generate({ "invoice_id" => "inv_42", "amount_cents" => 500 })
sig  = Lyn::Service.sign(body, ENV.fetch("LYN_SERVICE_SECRET"), method: "POST", path: "/internal/refunds")
# => "t=1797395696,n=5be0...,v1=c46df200dafc..."
# POST body with headers Content-Type: application/json and X-Lyn-Service-Sig: sig
# Real answers: signed -> 200 {"ok":true,"refunded_cents":500,"invoice_id":"inv_42"}
#               unsigned, or signed 10 minutes ago -> 401 {"ok":false,"error":"Invalid signature","data":null}
```

### `Lyn::Service` reference

| Call | What it does |
| --- | --- |
| `Lyn::Service.register(name, base_url, secret: nil, rpc_path: "/_lyn/rpc", timeout: 30)` | Names a node (or several: an array, or URLs with commas between). `timeout` is for forwarded browser calls. Without `secret:`, uses `ENV["LYN_SERVICE_SECRET"]` at that moment; with no secret at all, calls are sent unsigned |
| `Lyn::Service.call(name, fn, args = [], timeout: 10)` | Calls `fn(*args)` on that node and returns its result. Raises `Lyn::Service::Error` on an error answer (`e.status`, `e.data`) |
| `Lyn::Service.sign(body, secret, method: "POST", path: "/_lyn/rpc")` | The `X-Lyn-Service-Sig` value for that request |
| `Lyn::Service.verify_signature(body, sig, secret, method: "POST", path: "/_lyn/rpc")` | Whether `sig` signs that request with `secret`, is less than 5 minutes old and wasn't seen before |

## 2. Domain Events (`Lyn::Events`)

Domain events keep the code that *does* something (charge an invoice) separate from the code that *reacts* to it
(update dashboards, send a receipt, notify accounting). The payment code says "invoice.paid" once; each reaction
is a listener you can add or remove without touching the payment code.

```ruby
# bootstrap.rb
Lyn::Events.on("order.paid") do |payload|
  Lyn::Live.notify("orders", payload)
  Lyn::Queue.dispatch("send_receipt", payload)
end

Lyn::Events.once("order.paid") do |payload|
  puts "First paid order since the server started: #{payload['order_id']}"
end
```

```ruby
# inside a server function in a .lynr file
emit_event("order.paid", { "order_id" => 101, "total" => 4900 })

# anywhere else
Lyn::Events.emit("order.paid", { "order_id" => 101, "total" => 4900 })
```

Things to know:

- **Listeners run right away, in the same process and thread**, one after the other, before `emit` returns.
  `emit` returns an array with each listener's return value.
- **Events don't travel between nodes.** An event emitted on the UI node only runs the UI node's listeners. To
  reach another node, call it with `Lyn::Service.call`.
- **An exception in a listener reaches the code that emitted the event**, and the remaining listeners don't run.
  Keep listeners small and quick, and hand slow or unreliable work (email, HTTP calls) to a background job, as
  above.
- `once` listeners run for the next emit only. `Lyn::Events.clear!` removes all listeners (tests).
- In `bootstrap.rb` and listeners, use the full names `Lyn::Live.notify` and `Lyn::Queue.dispatch`; the short
  helpers (`live_notify`, `dispatch_job`, `emit_event`) exist only inside `.lynr` files.

## 3. Ruby on Rails Integration

`lyn-rails` also runs inside an existing Rails app: render `.lynr` islands in ERB views with
`<%= lyn("TaskBoard", project_id: @project.id) %>` and `<%= lyn_scripts %>`, render whole pages from controllers
with `render_lyn`, and publish ActiveRecord changes to `live()` with `include Lyn::Rails::LiveModel`. Lyn's
middleware answers `/_lyn/assets/*`, `POST /_lyn/rpc`, `GET /_lyn/live`, `/_lyn/hmr` and (in development)
`/_lyn/studio`, with Devise/Warden's user and Lyn's cross-site protection. Lyn does not check Rails' CSRF token
by itself; see [Auth](auth-and-middleware.md#cross-site-request-protection) to add that check.

Everything about it is in the dedicated [Rails Integration Guide](rails-integration.md).

## Common mistakes and troubleshooting

**`KeyError: Required environment variable LYN_SERVICE_SECRET is missing` at startup.** That is
`Lyn::Env.require!` in `bootstrap.rb` doing its job. Export the variable before starting the node. Note that
`lynr check`, `lynr list` and your tests load `bootstrap.rb` too, so they need it as well (any value works for
them).

**`Payment failed: Invalid service signature`.** The nodes don't share the same secret, the caller has no secret
(it then sends unsigned calls), or the clocks differ by more than 5 minutes.

**The service node accepts unsigned calls.** It didn't see the secret at startup: the "RPC requires a valid
X-Lyn-Service-Sig" line is missing from its output. Export `LYN_SERVICE_SECRET` in its environment rather than
loading it from `.env` in `bootstrap.rb`.

**`Unknown server function 'charge_invoice'`.** The function isn't marked `service "billing"`, or the call isn't
signed. Check `lynr split:plan`.

**`Errno::ECONNREFUSED` / timeouts.** The other node is down or the URL is wrong. Check `BILLING_URL` and that the
node listens on that host and port (`lynr serve` listens on `127.0.0.1` unless you pass `--host`).

**A live event emitted on one node doesn't reach browsers on another.** Live events stay in the process that
published them. Publish them on the node the browsers poll (usually the UI node), as the example does after
`Lyn::Service.call` returns.

## Next steps

- [Rails integration](rails-integration.md): islands in ERB views, `render_lyn`, `LiveModel`.
- [Queue and schedule](queue-and-schedule.md): the background jobs that listeners hand work to.
- [Realtime `live()`](live.md): channels, guards and what a node's LiveHub keeps.
- [Auth](auth-and-middleware.md): cross-site protection and the rest of the security settings.
