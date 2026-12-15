# JSON Endpoints, Validation & Middleware

## Defining HTTP Endpoints (`route`)

Annotate any lowercase Ruby method in a `.lynr` file with `route` to expose a JSON, HTML, or multipart HTTP endpoint:

```ruby
# ui/api/orders.lynr
route "/api/orders", methods: ["GET"]
def list_orders(req)
  status = req.query["status"]
  q = Db.table("orders").order_by("id", :desc)
  q.where("status", status) if status && !status.empty?
  { orders: q.get }
end

route "/api/orders/:id", methods: ["POST", "PATCH"]
auth "orders:write"
rate_limit max: 30, per: 60
def update_order(req, id)
  clean = validate(req.json, { status: "required|in:pending,paid,shipped" })
  Order.update_by_id(id.to_i, status: clean["status"])
end
```

Returning a Ruby `Hash` or `Array` serializes automatically to `application/json`. To customize status codes or headers, return `Lyn::Http::Response`:

```ruby
route "/api/health", methods: ["GET"]
def health_check
  Lyn::Http::Response.json({ ok: true, ruby: RUBY_VERSION }, status: 200, headers: { "cache-control" => "no-store" })
end
```

## Built-In `validate()`

`validate(data, rules)` checks payloads and raises `Lyn::ValidationError` (automatically rendered as **HTTP 422** `{ "error": ..., "errors": { ... } }`):

| Rule | Meaning |
| --- | --- |
| `required` | Non-nil, non-empty string/array |
| `string` | String value |
| `int` / `integer` | Integer or integer string |
| `email` | Basic email format check |
| `min:N` / `max:N` | Minimum/maximum string length or numeric bound |
| `in:a,b,c` | Must match one of the listed values |

## Middleware Pipeline (`app.use`)

Attach Rack-style middleware to `Lyn::Http::App` for logging, CORS, security headers, or session hydration:

```ruby
app = Lyn::Http::App.from_config(".")

# Hydrate req.user from signed HMAC session cookie
app.use(Lyn::Auth.session_middleware(cookie_name: "lyn_session"))

# Add custom response header / request timing
app.use do |req, next_fn|
  res = next_fn.call(req)
  res.headers["x-frame-options"] = "DENY"
  res
end
```
