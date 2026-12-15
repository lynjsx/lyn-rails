# Mailer & Component HTML Emails

`Lyn::Mail` lets you send transactional HTML or plain-text emails—including rendering any `.lynr` component directly as an email template—with zero external gems.

## Configure a Mail Driver

```ruby
Lyn::Mail.default_from = "hello@myapp.com"

# Development (logs to stdout)
Lyn::Mail.use(Lyn::Mail::LogDriver.new)

# Testing (captures sent messages in memory)
Lyn::Mail.use(Lyn::Mail::ArrayDriver.new)

# Production / Mailpit / Mailhog (pure-Ruby TCP SMTP)
Lyn::Mail.use(Lyn::Mail::SmtpDriver.new(
  host:   Lyn::Env.get("SMTP_HOST", "127.0.0.1"),
  port:   Lyn::Env.int("SMTP_PORT", 1025),
  domain: "myapp.com"
))
```

## Send Plain or HTML Email

```ruby
Lyn::Mail.deliver(
  to:      "ada@example.com",
  subject: "Welcome to Lyn Rails!",
  html:    "<h1>Welcome, Ada!</h1><p>Your account is ready.</p>"
)
```

## Render `.lynr` Components as HTML Emails

Author responsive HTML emails using the exact same JSX-in-Ruby syntax you use for pages:

```ruby
# ui/emails/welcome_email.lynr
def WelcomeEmail(name:, verify_url:)
  return (
    <div style="font-family:sans-serif;max-width:560px;margin:0 auto">
      <h1>Welcome, {name}!</h1>
      <p>Click below to verify your email address:</p>
      <a href={verify_url} style="display:inline-block;padding:10px 18px;background:#cc2244;color:#fff;border-radius:6px">
        Verify Account
      </a>
    </div>
  )
end
```

Deliver it synchronously or from a background `Lyn::Queue` job:

```ruby
Lyn::Mail.deliver_component(
  project:   Lyn.project,
  component: "WelcomeEmail",
  props:     { name: "Ada", verify_url: "https://myapp.com/verify/tok123" },
  to:        "ada@example.com",
  subject:   "Verify your account"
)
```
