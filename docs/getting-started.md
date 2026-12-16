# Getting Started, Config & `.env`

Lyn Rails compiles inline JSX inside Ruby 3.3+ / 4.0+ (`.lynr` files) using Ruby's built-in **Prism** parser—requiring **0 external gems** and **no Node.js**.

## Requirements

- Ruby **3.3+** or **4.0+** (ships with Prism in stdlib)
- Zero external runtime gem dependencies
- Optional: Ruby on Rails 7.1+ / 8.0+ when embedding inside Rails

## Installation

Add to your `Gemfile` or install directly:

```ruby
gem "lyn-rails", "~> 0.2"
```

```bash
gem install lyn-rails
lynr version
# lyn-rails 0.2.2 (Ruby 3.4.3)
```

## Scaffold & Run a Standalone App

```bash
lynr new my_app
cd my_app
lynr serve --port 8080
```

Open:
- App: `http://127.0.0.1:8080/`
- Lyn Studio: `http://127.0.0.1:8080/_lyn/studio`

## Environment Variables & `.env`

Load `.env` files in `bootstrap.rb` (or `config/initializers/lyn.rb`) with `Lyn::Env` — zero `dotenv` gem required:

```ruby
# bootstrap.rb
Lyn::Env.load(File.expand_path(".env", __dir__))

PORT      = Lyn::Env.int("PORT", 8080)
DEBUG     = Lyn::Env.bool("LYN_DEBUG", false)
SECRET    = Lyn::Env.require!("LYN_APP_SECRET")
DB_PATH   = Lyn::Env.get("DB_PATH", "storage/app.sqlite3")
```

Example `.env`:

```dotenv
APP_ENV=development
PORT=8080
LYN_APP_SECRET=replace-with-64-char-random-hex
DB_PATH=storage/app.sqlite3
REDIS_HOST=127.0.0.1
REDIS_PORT=6379
S3_BUCKET=my-assets
S3_REGION=auto
S3_ENDPOINT=https://account-id.r2.cloudflarestorage.com
S3_ACCESS_KEY=your-access-key
S3_SECRET_KEY=your-secret-key
```

> **Security**: Never commit `.env` to Git. Keys matching `SECRET`, `TOKEN`, `PASSWORD`, `KEY`, `AUTH`, `DSN`, or `DATABASE_URL` are automatically redacted inside **Lyn Studio → Overview → Environment**.

## Project Structure

```text
my_app/
├── .env                  # Local environment variables (gitignored)
├── lyn.json              # App config (sources, pages, navigation, public)
├── bootstrap.rb          # Startup hook (Env, Db, Cache, Queue jobs, Schedule)
├── public/
│   └── style.css         # Static assets served directly
└── ui/
    ├── api/
    │   └── endpoints.lynr
    ├── components/
    │   └── badges.lynr
    └── pages/
        ├── layout.lynr   # Persistent SPA shell (<lyn-slot>)
        ├── index.lynr    # GET /
        ├── about.lynr    # GET /about
        └── users/[id].lynr
```

## `lyn.json` Reference

```json
{
  "sources": ["ui"],
  "pages": "ui/pages",
  "cache": ".lyn-cache",
  "navigation": "spa",
  "public": "public",
  "studio": true
}
```
