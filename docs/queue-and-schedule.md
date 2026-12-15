# Durable Job Queue, Live `job_progress()` & Cron Scheduler

Offload slow work (CSV imports, PDF exports, emails, webhooks) to `Lyn::Queue` with automatic retries, dead-letter tracking, and **realtime browser progress bars** via `job_progress()` + `live()`.

## Defining & Dispatching Durable Jobs

```ruby
# bootstrap.rb
Lyn::Queue.use_directory(File.expand_path("storage/queue", __dir__))

Lyn::Queue.define("import_csv", max_attempts: 3) do |payload, job|
  rows = payload["rows"] || []
  rows.each_with_index do |row, idx|
    # ... process row ...
    pct = (((idx + 1).to_f / rows.length) * 100).round
    job.progress(pct, "Imported #{idx + 1}/#{rows.length} rows")
  end
  { imported: rows.length }
end
```

Dispatch from any server RPC or endpoint:

```ruby
def start_import(rows)
  dispatch_job("import_csv", { "rows" => rows })
end
```

## Live Progress Bar in UI Components

Every `job.progress(pct, msg)` call automatically broadcasts on `job:<id>` and `jobs` via `LiveHub`:

```ruby
def JobBanner(job_id:)
  info = live("job:#{job_id}", job_progress(job_id))
  pct  = info ? info["percent"] : 0
  return (
    <div class="card">
      <strong>{info ? info["status"] : "queued"}</strong> — {info ? info["message"] : "Waiting..."} ({pct}%)
      <div style={"height:6px;background:#10b981;width:#{pct}%"}></div>
    </div>
  )
end
```

## Running the Worker

```bash
# Drain all currently queued jobs and exit (great for tests / cron)
lynr queue:work . --once

# Continuous worker loop
lynr queue:work .
```

Inspect queued, running, completed, and failed jobs live inside **Lyn Studio → Jobs & Queue** (`/_lyn/studio`).

## Cron Task Scheduler (`Lyn::Schedule`)

Register recurring tasks with fluent helpers or standard 5-field cron syntax (`min hour day month weekday`):

```ruby
# bootstrap.rb
Lyn::Schedule.every_minute("heartbeat")      { Lyn::Cache.put("heartbeat", Time.now.to_i) }
Lyn::Schedule.hourly("prune_cache", minute: 15) { Lyn::Cache.flush }
Lyn::Schedule.daily_at("nightly_digest", "02:30") { dispatch_job("send_digest") }
Lyn::Schedule.weekly("sunday_backup", day: 0, hhmm: "03:00") { dispatch_job("backup_db") }
Lyn::Schedule.cron("every_10m", "*/10 * * * *") { Lyn::Events.emit("metrics.flush") }
```

Trigger from system cron every minute:

```cron
* * * * * cd /srv/myapp && bundle exec lynr schedule:run . >> log/schedule.log 2>&1
```
