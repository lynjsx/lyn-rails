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

```ruby
Lyn::Auth.secret = Lyn::Env.require!("LYN_APP_SECRET")

token = Lyn::Auth.encode_session({ "id" => 42, "role" => "admin" }, ttl: 86_400)
user  = Lyn::Auth.decode_session(token) # => { "id" => 42, "role" => "admin", "_exp" => ... }
```

Attach `Lyn::Auth.session_middleware` to hydrate `req.user` automatically on every request:

```ruby
app.use(Lyn::Auth.session_middleware(cookie_name: "lyn_session"))
```

## Declarative `auth` & `rate_limit` Guards

Protect any server RPC or HTTP endpoint right above `def`:

```ruby
auth "admin"
rate_limit max: 20, per: 60
def delete_user(id)
  User.destroy(id)
end
```

When used inside Ruby on Rails, `Lyn::Rails::Middleware` automatically resolves Devise / Warden `current_user` and validates Rails CSRF tokens (`X-CSRF-Token` / `X-XSRF-TOKEN`).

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
