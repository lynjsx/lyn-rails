# Auth, Signed Sessions, CSRF & OAuth 2.0

`Lyn::Auth` provides zero-dependency authentication primitives built on Ruby stdlib `OpenSSL`: PBKDF2-HMAC-SHA256 password hashing, HMAC-SHA256 signed stateless sessions, constant-time CSRF verification, and OAuth 2.0 PKCE helpers.

## Password Hashing (PBKDF2-HMAC-SHA256)

```ruby
hash = Lyn::Auth.hash_password("s3cr3t-pass!")
# => "pbkdf2$100000$<32-hex-salt>$<64-hex-dk>"

Lyn::Auth.verify_password("s3cr3t-pass!", hash)  # => true
Lyn::Auth.verify_password("wrong", hash)         # => false
```

## Signed Stateless Session Cookies

Sessions are signed with `Lyn::Auth.secret`, else `LYN_APP_SECRET`. With neither set, production
(`APP_ENV`, `RACK_ENV`, `RAILS_ENV` or `LYN_ENV` = `production`) raises; development signs with a random key that
lasts until the process exits.

```ruby
Lyn::Auth.secret = Lyn::Env.require!("LYN_APP_SECRET")

token = Lyn::Auth.encode_session({ "id" => 42, "role" => "admin" }, ttl: 86_400)
user  = Lyn::Auth.decode_session(token) # => { "id" => 42, "role" => "admin", "_exp" => ... }
```

Attach `Lyn::Auth.session_middleware` to hydrate `req.user` automatically on every request. `auth` guards use
`config.auth_resolver`'s answer when there is one, else `req.user`:

```ruby
app.use(Lyn::Auth.session_middleware(cookie_name: "lyn_session"))
```

## Declarative `auth` & `rate_limit` Guards

Protect any server RPC, HTTP endpoint or page component right above `def`:

```ruby
auth "admin"
rate_limit max: 20, per: 60
def delete_user(id)
  User.destroy(id)
end

auth                      # any signed-in user
def Dashboard
  <h1>Dashboard</h1>
end
```

`auth` alone needs a signed-in user (401 otherwise). `auth "ability"` also needs the user to have that ability
(403 otherwise), checked by `Lyn::Auth.allowed?(user, ability)` in this order:

1. `user.can?(ability)`, when the user responds to `can?`;
2. `abilities` (array), `role` or `roles` — hash keys or methods — containing the ability or `"admin"`;
3. `user.admin? == true`.

A user that answers none of these is **denied**. A page whose visitor isn't signed in gets a 401 page, or a
redirect to `config.login_path` (with `?next=`) when you set one.

`rate_limit` counts per client IP. `X-Forwarded-For` is believed only from `config.trusted_proxies` (loopback and
private networks by default); inside Rails, `ActionDispatch::RemoteIp`'s answer is used.

When used inside Ruby on Rails, `Lyn::Rails::Middleware` automatically resolves Devise / Warden `current_user`.

## Cross-Site Request Protection

- **RPC** (`POST /_lyn/rpc`) needs `Content-Type: application/json` and an `X-Lyn-Rpc: 1` (or non-empty
  `X-CSRF-Token`) header. A cross-site page can send neither without a CORS preflight, which Lyn never grants.
  The runtime sends both, plus the `<meta name="csrf-token">` value.
- **RPC and endpoints** refuse unsafe methods (anything but GET/HEAD/OPTIONS) with 403 when the browser says the
  request is cross-site: `Sec-Fetch-Site: cross-site`, or an `Origin` whose host and port differ from `Host`.
  Requests without those headers (curl, server-to-server) are unaffected. To accept another origin of your own,
  list it: `config.allowed_origins = ["https://admin.example.com"]`.
- Lyn does **not** check Rails' CSRF token by itself. To require it, plug in a verifier. A sketch for Rails 7.1+
  (it calls a private Rails method, so cover it with a test when you upgrade Rails):

```ruby
# config/initializers/lyn.rb
Lyn.config.csrf_verifier = lambda do |req|
  token = req.header("x-csrf-token").to_s
  next false if token.empty?
  controller = ActionController::Base.new
  controller.set_request!(ActionDispatch::Request.new(req.env))
  controller.send(:valid_authenticity_token?, controller.session, token)
end
```

## Security Settings (`Lyn::Config`)

| Setting | Default | Meaning |
| --- | --- | --- |
| `allowed_origins` | `[]` | Origins allowed to send unsafe cross-site requests |
| `trusted_proxies` | loopback + private CIDRs | Peers whose `X-Forwarded-For` is believed |
| `max_body_bytes` | 16 MiB | Larger request bodies get 413 |
| `login_path` | `nil` | Where `auth` pages send signed-out visitors |
| `security_headers` | `nosniff`, `SAMEORIGIN`, `strict-origin-when-cross-origin` | Added to responses that don't set them |
| `error_logger` | prints message + `.lynr`-mapped frames to stderr | Receives 500 errors (backtraces already mapped to `.lynr` lines); clients see only "Internal Server Error" outside hot reload |
| `studio_hosts` | `[]` | Extra `Host` names Lyn Studio answers to (it only ever answers loopback clients) |
| `service_secret` | `LYN_SERVICE_SECRET` | Checks `X-Lyn-Service-Sig` on RPC (see [microservices](microservices.md)) |
| `require_service_signature` | `false` | Refuses RPC without a valid service signature |

## CSRF Helpers

```ruby
csrf = Lyn::Auth.generate_csrf_token
Lyn::Auth.verify_csrf(session_csrf, req.header("x-csrf-token")) # => true / false
```

## OAuth 2.0 PKCE (Google / GitHub / Auth0)

```ruby
pkce = Lyn::Auth.pkce_pair
# => { verifier: "...", challenge: "...", method: "S256" }

url = Lyn::Auth.oauth_authorize_url(
  endpoint:       "https://accounts.google.com/o/oauth2/v2/auth",
  client_id:      Lyn::Env.require!("GOOGLE_CLIENT_ID"),
  redirect_uri:   "https://myapp.com/auth/google/callback",
  scope:          "openid email profile",
  state:          Lyn::Auth.generate_csrf_token,
  code_challenge: pkce[:challenge]
)
```
