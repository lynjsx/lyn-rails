# Mailer & Component HTML Emails

`Lyn::Mail` sends emails from your app: welcome messages, password-reset links, receipts. You can write the
email's HTML as a `.lynr` component, with the same JSX you use for pages, and it needs no gems.

How it works, in one picture:

```text
Mail.deliver(to:, subject:, html:)  ->  checks the message  ->  the mail DRIVER  ->  wherever the driver sends it
                                                                 (memory, a log line, a file, an SMTP server, an API)
```

You choose the **driver** once at startup. Your code always calls `Mail.deliver`, so switching from "save to a
file" in development to "send for real" in production is a one-line change.

Contents:

- [Configure a Mail Driver](#configure-a-mail-driver)
- [Send Plain or HTML Email](#send-plain-or-html-email)
- [Render `.lynr` Components as HTML Emails](#render-lynr-components-as-html-emails)
- [Use case: welcome email after signup](#use-case-welcome-email-after-signup)
- [Use case: password-reset email with a signed link](#use-case-password-reset-email-with-a-signed-link)
- [Sending email in the background](#sending-email-in-the-background)
- [Previewing emails in development](#previewing-emails-in-development)
- [SMTP and production](#smtp-and-production)
- [Testing emails](#testing-emails)
- [Common mistakes](#common-mistakes) and [Next steps](#next-steps)

---

## Configure a Mail Driver

Lyn ships three drivers:

| Driver | What it does with each email | Use it for |
| --- | --- | --- |
| `Lyn::Mail::ArrayDriver.new` | Keeps it in memory, in `driver.sent` | tests |
| `Lyn::Mail::LogDriver.new` | Prints one line (to, from, subject; **not** the body) to stdout | quick checks |
| `Lyn::Mail::SmtpDriver.new(host:, port:, domain:, tls:, username:, password:)` | Sends it to an SMTP server (plain TCP, STARTTLS or TLS) | Mailpit / MailHog, a mail relay, a hosted SMTP service |
| `Lyn::Mail::HttpApiDriver.new(provider:, api_key:, domain: nil)` | Sends it through Resend, Postmark or Mailgun's HTTP API | production without SMTP |

```ruby
Lyn::Mail.use(Lyn::Mail::HttpApiDriver.new(provider: :resend, api_key: ENV["RESEND_API_KEY"]))
Lyn::Mail.use(Lyn::Mail::HttpApiDriver.new(provider: :postmark, api_key: ENV["POSTMARK_TOKEN"]))
Lyn::Mail.use(Lyn::Mail::HttpApiDriver.new(provider: :mailgun, api_key: ENV["MAILGUN_KEY"], domain: "mg.example.com"))
```

> **If you configure nothing,** `Mail.deliver` raises `Lyn::Mail::DeliveryError` in production; elsewhere it keeps
> the email (`Lyn::Mail.sent`) and prints "not sent (no mail driver configured)" to stderr.

Pick the driver and the default sender in `app/boot.rb` (the file `lyn.json` names as `"bootstrap"`, run once at
startup):

```ruby
# app/boot.rb
Lyn::Mail.default_from = Lyn::Env.get("MAIL_FROM", "My App <hello@myapp.test>")

# Development: one line per email in the terminal
Lyn::Mail.use(Lyn::Mail::LogDriver.new)

# Tests: keep sent messages in memory
# Lyn::Mail.use(Lyn::Mail::ArrayDriver.new)

# Mailpit / MailHog on this machine, or a mail relay that accepts plain SMTP (see "SMTP and production")
# Lyn::Mail.use(Lyn::Mail::SmtpDriver.new(
#   host:   Lyn::Env.get("SMTP_HOST", "127.0.0.1"),
#   port:   Lyn::Env.int("SMTP_PORT", 1025),
#   domain: "myapp.com"
# ))
```

With `LogDriver`, each email prints:

```text
[Lyn::Mail] To: ada@example.com | From: My App <hello@myapp.test> | Subject: Welcome to My App
```

`SmtpDriver.new` defaults to `host: "127.0.0.1", port: 1025, domain: "localhost"`, which is where Mailpit and
MailHog listen. `domain` is the name your app introduces itself with to the SMTP server (the `EHLO` greeting).

### Your own driver

A driver is any object with a `deliver(msg)` method. `msg` is a `Lyn::Mail::Message` with `to`, `from`,
`subject`, `html`, `text` and `headers`. Lyn has already checked the message (see
[below](#send-plain-or-html-email)) before your driver sees it.

This one saves every email as an HTML file you can open in a browser, which is handy in development:

```ruby
# app/file_mail_driver.rb — development mail driver: saves each email as an .html file you can open
require "fileutils"

class FileMailDriver
  def initialize(dir)
    @dir = dir
  end

  # Lyn::Mail calls deliver(msg) with a Lyn::Mail::Message (to, from, subject, html, text, headers)
  def deliver(msg)
    FileUtils.mkdir_p(@dir)
    slug = msg.subject.to_s.downcase.gsub(/[^a-z0-9]+/, "-")[0, 40]
    path = File.join(@dir, "#{Time.now.strftime('%Y%m%d-%H%M%S')}-#{slug}.html")
    header = "<p><b>To:</b> #{Lyn::Runtime::RawHtml.escape(Array(msg.to).join(', '))}<br>" \
             "<b>Subject:</b> #{Lyn::Runtime::RawHtml.escape(msg.subject)}</p><hr>"
    body = msg.html || "<pre>#{Lyn::Runtime::RawHtml.escape(msg.text)}</pre>"
    File.write(path, header + body)
    puts "[mail] saved #{path}"
    true
  end
end
```

Choose a driver by environment, so production can never write files and development can never send real mail:

```ruby
# app/boot.rb
require_relative "file_mail_driver"

Lyn::Mail.default_from = Lyn::Env.get("MAIL_FROM", "My App <hello@myapp.test>")

if Lyn::Auth.production?
  # A mail server that accepts plain, unauthenticated SMTP (see "SMTP and production")
  Lyn::Mail.use(Lyn::Mail::SmtpDriver.new(
    host: Lyn::Env.get("SMTP_HOST", "127.0.0.1"),
    port: Lyn::Env.int("SMTP_PORT", 25),
    domain: Lyn::Env.get("SMTP_HELO_DOMAIN", "myapp.test")
  ))
else
  # Development: write every email to tmp/mail/*.html instead of sending it
  Lyn::Mail.use(FileMailDriver.new(File.expand_path("../tmp/mail", __dir__)))
end
```

`Lyn::Auth.production?` is true when `APP_ENV`, `RACK_ENV`, `RAILS_ENV` or `LYN_ENV` is `production` or a name Lyn doesn't
know ([more](cli.md#development-or-production)).

---

## Send Plain or HTML Email

```ruby
Lyn::Mail.deliver(
  to:      "ada@example.com",
  subject: "Welcome to Lyn Ruby!",
  html:    "<h1>Welcome, Ada!</h1><p>Your account is ready.</p>"
)
```

Inside `.lynr` files you can write `Mail.deliver(...)` (the `Lyn::` prefix is optional there).

All the options:

| Option | Required | Meaning |
| --- | --- | --- |
| `to:` | yes | One address, or an Array of them. `"Ada <ada@example.com>"` (with a display name) works too. |
| `subject:` | yes | The subject line. Non-ASCII text (`"Café ☕"`) is encoded for you. |
| `html:` | one of `html:`/`text:` | The HTML body |
| `text:` | | A plain-text body |
| `from:` | no | The sender. Defaults to `Lyn::Mail.default_from`, else `"noreply@localhost"` |
| `headers:` | no | Extra headers, such as `{ "Reply-To" => "support@myapp.test" }` |

`deliver` returns the `Lyn::Mail::Message` it sent.

**Lyn refuses messages that could be used to inject headers or recipients.** Email headers end at a line break,
so a subject such as `"Hi\r\nBcc: everyone@example.com"` (built from a form field, say) would add a hidden
recipient. Lyn raises instead of sending:

```ruby
Lyn::Mail.deliver(to: "ada@example.com", subject: "Hi\r\nBcc: victim@example.com", text: "x")
# ArgumentError: Mail header contains a line break or NUL

Lyn::Mail.deliver(to: "not an email", subject: "Hi", text: "x")
# ArgumentError: Invalid mail address "not an email"
```

The same checks apply to `from`, every `to` address, and every extra header (header names may only contain
letters, digits and `-`). Validate user input with `validate(..., { email: "required|email" })` before you pass it
to `deliver`, so users get a 422 message instead of a 500.

---

## Render `.lynr` Components as HTML Emails

An email component is an ordinary component. Like on a page, every `{value}` is HTML-escaped, so a user named
`<script>` can't inject anything into your email:

```ruby
# ui/api/receipts.lynr
def ReceiptEmail(name:, total:)
  return (
    <div style="font-family:sans-serif;max-width:560px;margin:0 auto">
      <h1>Thanks, {name}!</h1>
      <p>We received your payment of <strong>{total}</strong>.</p>
    </div>
  )
end

route "/api/receipts/test", methods: ["POST"]
def send_test_receipt(name = "Ada", email = "ada@example.com")
  Mail.deliver(to: email, subject: "Your receipt", html: ReceiptEmail(name: name, total: "$12.00").to_s)
  { sent: true }
end
```

The rules:

- **Call the component like a method** (`ReceiptEmail(name: ..., total: ...)`) and add `.to_s` to get the HTML
  string.
- **Keep the email component in the same `.lynr` file as the code that sends it.** A method in one `.lynr` file
  can't call a method or component defined in another one.
- Email apps ignore `<style>` blocks and CSS classes more often than not. Put styles inline (`style="..."`) as
  above, and keep layouts simple (one column, `max-width` around 600px).
- Components rendered for email are static HTML: `state`, `onClick` and other interactive features do nothing in
  an inbox.

What `ReceiptEmail(name: "Ada <b>", total: "$12.00").to_s` returns (note the escaped name):

```html
<div style="font-family:sans-serif;max-width:560px;margin:0 auto"><h1>Thanks, Ada &lt;b&gt;!</h1><p>We received your payment of <strong>$12.00</strong>.</p></div>
```

**From plain Ruby** (a script, a Rake task, a test), where you have the project object, render by name with
`project.render_component`:

```ruby
# scripts/send_receipt.rb — run with: ruby scripts/send_receipt.rb
require "lyn_ruby"

project = Lyn::Project.from_config(File.expand_path("..", __dir__)) # also runs app/boot.rb
html = project.render_component("ReceiptEmail", name: "Ada", total: "$12.00").to_s
Lyn::Mail.deliver(to: "ada@example.com", subject: "Your receipt", html: html)
```

`Lyn::Mail.deliver_component(project: project, component: "ReceiptEmail", props: { name: "Ada" }, to: "ada@example.com",
subject: "Your receipt")` does both steps in one.

---

## Use case: welcome email after signup

This adds an email to the sign-up endpoint from the [auth guide](auth-and-middleware.md#use-case-sign-up-log-in-log-out).
Add a component and a helper to the end of `ui/api/auth.lynr`:

```ruby
# ui/api/auth.lynr (add at the end of the file)

def WelcomeEmail(email:, dashboard_url:)
  return (
    <div style="font-family:sans-serif;max-width:560px;margin:0 auto">
      <h1>Welcome aboard!</h1>
      <p>Your account <strong>{email}</strong> is ready.</p>
      <p>
        <a href={dashboard_url} style="display:inline-block;padding:10px 18px;background:#cc2244;color:#fff;border-radius:6px;text-decoration:none">
          Open your dashboard
        </a>
      </p>
      <p style="color:#666;font-size:12px">You get this email because you signed up at My App.</p>
    </div>
  )
end

def send_welcome_email(email)
  html = WelcomeEmail(email: email, dashboard_url: Lyn::Env.get("APP_URL", "http://127.0.0.1:8080") + "/dashboard").to_s
  Mail.deliver(
    to: email,
    subject: "Welcome to My App",
    html: html,
    text: "Welcome aboard! Your account #{email} is ready."
  )
end
```

Then call it in `signup`, after the user is saved:

```ruby
# ui/api/auth.lynr (the signup endpoint, with the new line marked)
route "/signup", methods: ["POST"]
def signup(req)
  begin
    clean = validate(req.params, { email: "required|email|max:254", password: "required|string|min:8|max:200" })
  rescue Lyn::ValidationError => e
    return form_error(e.errors.map { |field, problems| "#{field} #{problems.join(', ')}" }.join(". "), back: "/signup")
  end

  email = clean["email"].strip.downcase
  if Db.table("users").where("email", email).exists?
    return form_error("That email is already registered.", back: "/signup")
  end

  id = Db.table("users").insert(email: email, password_hash: Lyn::Auth.hash_password(clean["password"]))
  send_welcome_email(email) # <- new
  AppSession.sign_in(req, Db.table("users").where("id", id).first)
end
```

Sign up (with the `FileMailDriver` from above in development):

```bash
$ curl -i -X POST http://127.0.0.1:8080/signup -d 'email=ada@example.com&password=correct-horse-battery'
HTTP/1.1 302 Found
location: /dashboard
set-cookie: lyn_session=...
```

The server prints `[mail] saved .../tmp/mail/20261216-123328-welcome-to-my-app.html`, and the message holds:

```text
to:      ada@example.com
from:    My App <hello@myapp.test>
subject: Welcome to My App
html:    <div style="font-family:sans-serif;max-width:560px;margin:0 auto"><h1>Welcome aboard!</h1><p>Your account <strong>ada@example.com</strong> is ready.</p><p><a href="http://127.0.0.1:8080/dashboard" style="...">Open your dashboard</a></p>...</div>
text:    Welcome aboard! Your account ada@example.com is ready.
```

Why the link uses `APP_URL`: emails are read outside your site, so links must be absolute (`https://...`). Build
them from a setting you control, never from the request's `Host` header, which the client chooses.

`Mail.deliver` runs while the user waits. If the mail server is down it raises, and the sign-up request fails with
a 500 even though the user was already saved. For mail that must not slow down or break a request, send it
[in the background](#sending-email-in-the-background).

---

## Use case: password-reset email with a signed link

"Forgot your password?" works like this:

1. The user types their email on a form.
2. If an account exists, you email a link containing a **token**: a value only your server can make.
3. The link opens a "choose a new password" page. Submitting it checks the token and saves the new password.

The token must be impossible to forge, expire after a while, and work only once. This example builds it with an
HMAC (a signature made with a secret key, from Ruby's `OpenSSL`):

- **Can't be forged:** the signature's key includes `Lyn::Auth.secret`.
- **Expires:** the token contains its expiry time, and the signature covers it.
- **Works once:** the key also includes the user's current password hash. Saving a new password changes the hash,
  so the old link stops working.
- **Isn't a session:** it is *not* made with `Lyn::Auth.encode_session`. Every `encode_session` token is accepted
  as a login cookie, so a reset token made that way could be pasted into the session cookie (see the
  [auth guide](auth-and-middleware.md#signed-stateless-session-cookies)).

The whole feature in one file:

```ruby
# ui/api/password_reset.lynr — "Forgot your password?" by email

RESET_TTL = 60 * 60 # links work for one hour

def app_url
  Lyn::Env.get("APP_URL", "http://127.0.0.1:8080")
end

# The signature of a reset link. Its key includes the user's current password hash, so the link
# stops working as soon as the password changes (it can be used only once).
def reset_signature(user, data)
  key = "password-reset:#{Lyn::Auth.secret}:#{user['password_hash']}"
  OpenSSL::HMAC.hexdigest("SHA256", key, data)
end

# "<user id>.<expiry time>.<signature>"
def reset_token_for(user)
  data = "#{user['id']}.#{Time.now.to_i + RESET_TTL}"
  "#{data}.#{reset_signature(user, data)}"
end

# The user a token belongs to, or nil when it is forged, expired or already used
def user_for_reset_token(token)
  id, expires, sig = token.to_s.split(".", 3)
  return nil if sig.nil? || expires.to_i < Time.now.to_i

  user = Db.table("users").where("id", id.to_i).first
  return nil if user.nil?

  Lyn::Auth.secure_compare(reset_signature(user, "#{id}.#{expires}"), sig) ? user : nil
end

def ResetEmail(reset_url:)
  return (
    <div style="font-family:sans-serif;max-width:560px;margin:0 auto">
      <h1>Reset your password</h1>
      <p>Someone (hopefully you) asked to reset the password of your account.</p>
      <p><a href={reset_url}>Choose a new password</a></p>
      <p style="color:#666;font-size:12px">The link works for one hour. If you didn't ask for this, ignore this email.</p>
    </div>
  )
end

# The "Forgot password" form posts here
rate_limit max: 3, per: 300
route "/password/forgot", methods: ["POST"]
def forgot_password(email = nil)
  user = Db.table("users").where("email", email.to_s.strip.downcase).first
  if user
    url = "#{app_url}/reset-password/#{reset_token_for(user)}"
    Mail.deliver(to: user["email"], subject: "Reset your password", html: ResetEmail(reset_url: url).to_s)
  end

  # Same answer whether or not the email has an account, so nobody can use this form to find out
  Lyn::Http::Response.html("<p>If that email has an account, we sent it a reset link.</p>")
end

# The "Choose a new password" form posts here
route "/password/reset", methods: ["POST"]
def reset_password(token = nil, password = nil)
  user = user_for_reset_token(token)
  if user.nil?
    return Lyn::Http::Response.html('<p>This link expired or was already used. <a href="/forgot-password">Ask for a new one</a></p>', status: 400)
  end
  if password.to_s.length < 8
    return Lyn::Http::Response.html("<p>Passwords need at least 8 characters. Go back and try again.</p>", status: 422)
  end

  Db.table("users").where("id", user["id"]).update(password_hash: Lyn::Auth.hash_password(password))
  Lyn::Http::Response.redirect("/login")
end
```

And the two pages. The second one gets the token from its URL (`/reset-password/:token`) and puts it in a hidden
form field:

```ruby
# ui/pages/forgot_password.lynr  ->  GET /forgot-password
def ForgotPassword
  Page.title("Forgot your password?")
  return (
    <section class="card">
      <h1>Forgot your password?</h1>
      <form method="post" action="/password/forgot">
        <p><input type="email" name="email" placeholder="you@example.com" required /></p>
        <button type="submit">Email me a reset link</button>
      </form>
    </section>
  )
end
```

```ruby
# ui/pages/reset_password.lynr  ->  GET /reset-password/:token
def ResetPassword(token:)
  Page.title("Choose a new password")
  return (
    <section class="card">
      <h1>Choose a new password</h1>
      <form method="post" action="/password/reset">
        <input type="hidden" name="token" value={token} />
        <p><input type="password" name="password" placeholder="At least 8 characters" minlength="8" required /></p>
        <button type="submit">Save password</button>
      </form>
    </section>
  )
end
```

What happens, step by step (real responses):

```bash
# An email without an account: the same answer, and no email is sent
$ curl -X POST http://127.0.0.1:8080/password/forgot -d 'email=nobody@example.com'
<p>If that email has an account, we sent it a reset link.</p>

# Ada's email: the same answer, and she gets an email
$ curl -X POST http://127.0.0.1:8080/password/forgot -d 'email=ADA@example.com'
<p>If that email has an account, we sent it a reset link.</p>
```

The email's link looks like
`http://127.0.0.1:8080/reset-password/1.1797399113.3642a1a55bd9dda0776ddcb316b1d84a87bc262685c763c8a90cb812e42caa5b`
(user id 1, expiry time, signature). Opening it shows the form with the token in the hidden field. Then:

```bash
# Save the new password: redirected to the login page
$ curl -i -X POST http://127.0.0.1:8080/password/reset \
    -d 'token=1.1797399113.3642a1a5...&password=new-password-123'
HTTP/1.1 302 Found
location: /login

# The same link a second time: the password hash changed, so the signature no longer matches
$ curl -i -X POST http://127.0.0.1:8080/password/reset \
    -d 'token=1.1797399113.3642a1a5...&password=another-password-1'
HTTP/1.1 400 Bad Request
content-type: text/html; charset=utf-8

<p>This link expired or was already used. <a href="/forgot-password">Ask for a new one</a></p>
```

Logging in with `new-password-123` now works. Details worth copying into your own apps:

- `rate_limit max: 3, per: 300` stops anyone from flooding an inbox (or your mail bill) through the form.
- The token travels in the URL **path**, and the reset page sends it back in a **POST** body. The new password is
  never in a URL.
- Sessions made before the reset keep working until they expire (sessions are stateless; see the
  [auth guide](auth-and-middleware.md#signed-stateless-session-cookies)).

---

## Sending email in the background

```ruby
Lyn::Mail.queue(to: user["email"], subject: "Welcome", html: html, delay: 0) # => job id
```

`Mail.queue` dispatches Lyn's built-in `lyn.mail` job: whichever process runs the queue (`lynr queue:work`, or
`Lyn::Queue.work_next` in the web process) sends it, with the queue's retries. The longer example below defines its
own job instead.

A job queue sends the email in a separate worker process, so the request answers at once and a slow or failing
mail server doesn't break it. The queue retries failed jobs. (More in
[queue & schedule](queue-and-schedule.md).)

Define the job in `app/boot.rb`. The queue needs a directory, so the web server and the worker (two processes)
see the same jobs:

```ruby
# app/boot.rb
Lyn::Queue.use_directory(File.expand_path("../storage/queue", __dir__))

Lyn::Queue.define("send_email", max_attempts: 5) do |payload, _job|
  Lyn::Mail.deliver(to: payload["to"], subject: payload["subject"], html: payload["html"], text: payload["text"])
end
```

Render the HTML where the component lives, then hand the finished email to the queue:

```ruby
# ui/api/newsletter.lynr — subscribe to the newsletter; the confirmation email is sent by a background job
def ConfirmEmail(email:)
  return (
    <div style="font-family:sans-serif">
      <h1>You're subscribed</h1>
      <p>We'll write to <strong>{email}</strong> once a month.</p>
    </div>
  )
end

route "/api/newsletter", methods: ["POST"]
def subscribe(req)
  clean = validate(req.params, { email: "required|email" })
  job_id = dispatch_job("send_email", {
    "to" => clean["email"],
    "subject" => "You're subscribed",
    "html" => ConfirmEmail(email: clean["email"]).to_s
  })
  Lyn::Http::Response.json({ ok: true, job: job_id }, status: 202)
end
```

```bash
$ curl -X POST http://127.0.0.1:8080/api/newsletter \
    -H "Content-Type: application/json" -d '{"email":"grace@example.com"}'
{"ok":true,"job":"job_11e01319918c"}

# In another terminal: run the worker (here: process what is queued, then stop)
$ lynr queue:work . --once
[mail] saved .../tmp/mail/20261216-123357-you-re-subscribed.html
Processed 1 job(s).
```

In production, keep `lynr queue:work .` running next to your web server. The job payload is stored as JSON,
so pass plain values (Strings, numbers), not objects.

---

## Previewing emails in development

Four ways to look at an email before a real user does:

**1. Lyn Studio → Activity → Mail** lists what the app sent, whichever driver it uses, with the HTML, text and headers of
each message, or why it failed. It also has what `lynr queue:work` and scheduled tasks sent. In development only; see
[what is kept](studio-lsp-testing.md#activity-live-events-scheduled-tasks-and-mail). This works with
a driver of your own too; when its `deliver` returns `false`, the mail counts as not sent.

**2. Save emails as files.** With the [`FileMailDriver`](#your-own-driver) above, every email lands in `tmp/mail/`
as an `.html` file. Open it in your browser.

**3. A preview URL.** An endpoint can return the rendered component as a web page. Put it in the same file as the
component, and switch it off in production:

```ruby
# ui/api/auth.lynr (add next to WelcomeEmail)

# Development only: open http://127.0.0.1:8080/dev/emails/welcome to see the email in your browser
route "/dev/emails/welcome", methods: ["GET"]
def preview_welcome_email
  return Lyn::Http::Response.text("Not Found", status: 404) if Lyn::Auth.production?

  Lyn::Http::Response.html(WelcomeEmail(email: "ada@example.com", dashboard_url: "http://127.0.0.1:8080/dashboard").to_s)
end
```

Edit the component, save, and reload the page: `lynr serve` picks up the change.

**4. A fake inbox (Mailpit).** [Mailpit](https://mailpit.axllent.org/) is a small SMTP server that keeps every
email and shows them in a web inbox, including how they look in HTML and plain text. Run it with Docker:

```bash
$ docker run -d --name mailpit -p 1025:1025 -p 8025:8025 axllent/mailpit
```

then point Lyn at it in `app/boot.rb` and open `http://127.0.0.1:8025`:

```ruby
# app/boot.rb (development)
Lyn::Mail.use(Lyn::Mail::SmtpDriver.new(host: "127.0.0.1", port: 1025, domain: "myapp.test"))
```

Mailpit never delivers anything onward, so you can sign up with any address safely.

---

## SMTP and production

`SmtpDriver` speaks the basic SMTP conversation over a plain TCP connection: `EHLO`, `MAIL FROM`, one `RCPT TO`
per recipient, `DATA`, `QUIT`. Here is exactly what it sent for one message (captured by a local test server):

```text
EHLO myapp.test
MAIL FROM:<hello@myapp.test>
RCPT TO:<ada@example.com>
RCPT TO:<bob@example.com>
DATA
From: My App <hello@myapp.test>
To: ada@example.com, Bob <bob@example.com>
Subject: =?UTF-8?B?Q2Fmw6kgb3BlbmluZyDimJU=?=
Reply-To: support@myapp.test
MIME-Version: 1.0
Content-Type: text/html; charset=utf-8

<p>Hi!</p>
..
<p>bye</p>
.
QUIT
```

(for `Mail.deliver(to: ["ada@example.com", "Bob <bob@example.com>"], subject: "Café opening ☕",
html: "<p>Hi!</p>\n.\n<p>bye</p>", text: "Hi!", headers: { "Reply-To" => "support@myapp.test" })`). Notice the
encoded subject, and the body line `.` sent as `..`, so it can't end the message early.

Know what it does before you use it in production:

| `SmtpDriver` does | `SmtpDriver` does not |
| --- | --- |
| send to every `to` address | send `text:` when `html:` is also given (it sends the HTML only) |
| encode non-ASCII subjects, quote display names | add `Date` or `Message-ID` headers |
| refuse header injection, normalise line endings, escape lone dots | |
| TLS: `tls: :starttls` (port 587) or `tls: :ssl` (port 465), certificate and host name verified | |
| log in with `username:` / `password:` (AUTH PLAIN), **only over TLS** | |
| time out (`timeout:`, default 10 s) and raise `SmtpDriver::SmtpError` (a `RuntimeError`) when the server refuses | |

```ruby
Lyn::Mail.use(Lyn::Mail::SmtpDriver.new(
  host: "smtp.example.com", port: 587, domain: "myapp.test",
  tls: :starttls, username: ENV["SMTP_USER"], password: ENV["SMTP_PASSWORD"]
))
```

With `tls: :starttls`, a server that doesn't offer STARTTLS is an error, never a quiet fall back to plain text.
A `username:` without `tls:` raises rather than send the password in clear. `verify: false` turns certificate
checks off (a local test server only).

Hosted email services also offer HTTPS APIs. To use one, write a small driver that calls it:

```ruby
# app/http_api_mail_driver.rb — sends through an email provider's HTTPS API
require "net/http"
require "json"

class HttpApiMailDriver
  def initialize(url:, token:)
    @uri = URI(url)
    @token = token
  end

  def deliver(msg)
    body = JSON.generate(
      from: msg.from,
      to: Array(msg.to),
      subject: msg.subject,
      html: msg.html,
      text: msg.text
    )
    res = Net::HTTP.post(@uri, body, {
      "Content-Type" => "application/json",
      "Authorization" => "Bearer #{@token}"
    })
    raise "Mail API answered #{res.code}: #{res.body}" unless res.is_a?(Net::HTTPSuccess)

    true
  end
end
```

```ruby
# app/boot.rb (production)
require_relative "http_api_mail_driver"
Lyn::Mail.use(HttpApiMailDriver.new(url: Lyn::Env.require!("MAIL_API_URL"), token: Lyn::Env.require!("MAIL_API_TOKEN")))
```

Every provider names the JSON fields and the auth header a little differently: adjust `body` and the headers to
match its API documentation. Raising on an error matters: inside a [queue job](#sending-email-in-the-background)
it makes the job retry.

**Long lines.** A rendered component is one long line of HTML, and SMTP allows at most 1,000 characters per line.
`SmtpDriver` doesn't wrap lines, so a large email can be refused or damaged by a strict server. A subclass can
start a new line after each closing block tag:

```ruby
# app/line_safe_smtp_driver.rb — SmtpDriver that keeps HTML lines short
class LineSafeSmtpDriver < Lyn::Mail::SmtpDriver
  BLOCK_END = %r{(</(?:p|div|h[1-6]|ul|ol|li|table|tr|td|section)>)}i

  def deliver(msg)
    # A rendered component is one long line: start a new line after each closing block tag
    msg.html = msg.html.gsub(BLOCK_END, "\\1\n") if msg.html
    super
  end
end
```

Use it exactly like `SmtpDriver` (`Lyn::Mail.use(LineSafeSmtpDriver.new(host: ..., port: ..., domain: ...))`).
`<div><h1>Welcome</h1><p>Hi <strong>Ada</strong></p></div>` is sent as three lines, and the email looks the same.

---

## Testing emails

```ruby
def setup
  @app = Lyn::Testing::AppTester.from_config(File.expand_path("..", __dir__)) # runs app/boot.rb
  Lyn::Mail.fake!                                    # after bootstrap: nothing leaves this process
end

def test_signup_sends_a_welcome_email
  @app.post_json("/signup", { email: "ada@example.com", password: "correct-horse-battery" }).assert_status(302)
  Lyn::Mail.assert_sent(to: "ada@example.com", subject: /Welcome/, count: 1) { |m| m.html.include?("dashboard") }
  Lyn::Mail.sent(to: "ada@example.com").first.subject  # => "Welcome to My App"
end

def test_short_password_sends_nothing
  @app.post_json("/signup", { email: "short@example.com", password: "123" }).assert_status(422)
  Lyn::Mail.assert_nothing_sent
end
```

`assert_sent` fails the test (a `Minitest::Assertion`) when no message matches; `Lyn::Mail.reset!` goes back to
the unconfigured driver.

---

## Common mistakes

- **Configuring no driver.** Production raises `DeliveryError`; development only prints a line. Pick a driver in
  `app/boot.rb`.
- **Expecting `LogDriver` to show the email.** It prints only to / from / subject. Use the `FileMailDriver`, a
  preview URL or Mailpit to see the content.
- **Pointing `SmtpDriver` at a hosted provider without `tls:`.** A username and password need `tls: :starttls` (port
  587) or `tls: :ssl` (port 465).
- **Putting the email component in another `.lynr` file** than the code that sends it. Keep them together, or
  render it from plain Ruby with `project.render_component`.
- **Building links from the request's host.** Use an `APP_URL` setting.
- **Telling people whether an email has an account** ("No user with that email"). Answer the same either way.
- **Making reset tokens with `encode_session`.** They would also work as login cookies. Use a separate HMAC key, as
  in the [reset example](#use-case-password-reset-email-with-a-signed-link).
- **Sending mail inside the request when the mail server is slow or flaky.** Use the
  [queue](#sending-email-in-the-background).

## Next steps

- [Auth](auth-and-middleware.md): the sign-up and login flow these emails plug into.
- [Queue & schedule](queue-and-schedule.md): retries, progress, and scheduled jobs such as a weekly digest.
- [Endpoints](endpoints.md): `validate` the addresses users type before you email them.
- [Components](components.md): everything you can use inside an email component.
