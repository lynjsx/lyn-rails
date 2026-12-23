# Durable Job Queue, Live `job_progress()` & Cron Scheduler

Some work is too slow to do while a visitor waits for a page: sending email, importing a CSV file, building a PDF,
calling a slow partner API. This guide shows how to hand that work to a **background job**, how failed jobs are
retried, how to show a job's progress live in the browser, and how to run tasks on a timetable (every night at
03:15, every Monday morning) with the **cron scheduler**.

All of it is built in: `Lyn::Queue` and `Lyn::Schedule` need no Redis, no Sidekiq and no extra gems.

## Words used in this guide

- **Background job**: a piece of work saved for later, so the request that asked for it can answer at once. A job
  has a name (`"send_welcome_email"`) and a payload (the data it needs, such as an email address).
- **Queue**: the list of jobs waiting to run.
- **Dispatch**: put a job in the queue. `dispatch_job(...)` returns the new job's id, like `"job_6716730a0b5c"`.
- **Worker**: the code that takes jobs from the queue and runs them. `lynr queue:work` is a worker.
- **Durable**: jobs are saved as files on disk, so they survive a restart.
- **Retry with backoff**: when a job raises an error, Lyn runs it again later, waiting longer after each failure
  (2 seconds, then 4, then 8...). Waiting longer each time gives a broken mail server or API time to recover.
- **Dead letter**: a job that failed on every attempt. It stays in the queue with status `"failed"` so you can see
  what went wrong and decide what to do.
- **Cron expression**: five fields that describe a timetable, `minute hour day-of-month month day-of-week`.
  `15 3 * * *` means "at 03:15 every day". The name comes from `cron`, the Unix program that runs commands on a
  timetable.

## Defining & Dispatching Durable Jobs

### Step 1: check that `app/boot.rb` is loaded

Jobs are defined in `app/boot.rb`, which Lyn loads when the app starts (and when the worker starts). `lynr new`
creates it and names it in `lyn.json`; an app without the `"bootstrap"` line adds it:

```json
{
  "sources": ["ui"],
  "pages": "ui/pages",
  "cache": ".lyn-cache",
  "navigation": "spa",
  "bootstrap": "app/boot.rb",
  "public": "public"
}
```

### Step 2: define a job

Example: send a welcome email after someone signs up. Sending mail can take seconds, or fail when the mail server
is down, so it is a good first job.

```ruby
# app/boot.rb

# Keep jobs on disk so they survive a restart. Call this BEFORE Lyn::Queue.define:
# use_directory starts a fresh queue and forgets the jobs defined before it.
Lyn::Queue.use_directory(ENV.fetch("LYN_QUEUE_DIR", File.expand_path("../storage/queue", __dir__)))

# Print emails to the terminal while developing (see mail.md for SMTP).
Lyn::Mail.default_from = "hello@example.com"
Lyn::Mail.use(Lyn::Mail::LogDriver.new)

Lyn::Queue.define("send_welcome_email", max_attempts: 5) do |payload, job|
  Lyn::Mail.deliver(
    to: payload["email"],
    subject: "Welcome, #{payload['name']}!",
    html: "<h1>Welcome, #{payload['name']}!</h1><p>Your account is ready.</p>"
  )
  { "sent_to" => payload["email"] }
end
```

- `Lyn::Queue.define(name, max_attempts: 3) { |payload, job| ... }` registers the code for one kind of job.
  `max_attempts` is how many times it may run in total before it becomes a dead letter (default 3).
- The block gets the `payload` you dispatched and a `job` object (`job.id`, `job.name`, `job.payload`,
  `job.attempts`, `job.progress(...)`).
- Whatever the block returns is saved as the job's `result`. Raising an error marks the attempt as failed.
- `LYN_QUEUE_DIR` is optional; it lets tests point the queue at an empty folder (see
  [Testing jobs](#testing-jobs)).

### Step 3: dispatch it

```ruby
# ui/pages/signup.lynr
def sign_up(name, email)
  clean = validate({ name: name, email: email }, { name: "required|max:60", email: "required|email" })
  # ... save the user here ...
  job_id = dispatch_job("send_welcome_email", { "name" => clean["name"], "email" => clean["email"] })
  { "ok" => true, "job_id" => job_id }
end

def SignUp
  name = state("")
  email = state("")
  message = state("")

  submit = ->(e) do
    e.preventDefault()
    begin
      sign_up(name, email)
      message = "Thanks! Check your inbox."
    rescue => ex
      message = ex.message
    end
  end

  return (
    <form class="card" onSubmit={submit}>
      <input value={name} onInput={->(e) { name = e.target.value }} placeholder="Your name" />
      <input value={email} onInput={->(e) { email = e.target.value }} placeholder="you@example.com" />
      <button type="submit">Sign up</button>
      <p>{message}</p>
    </form>
  )
end
```

`sign_up` answers at once; the email goes out when a worker runs the job. Here is what happens, for real:

```bash
curl -s -X POST http://127.0.0.1:8741/_lyn/rpc -H 'Content-Type: application/json' -H 'X-Lyn-Rpc: 1' \
  -d '{"fn":"sign_up","args":["Ada","ada@example.com"]}'
# {"ok":true,"result":{"ok":true,"job_id":"job_6716730a0b5c"}}

cat storage/queue/job_6716730a0b5c.json
# {"id":"job_6716730a0b5c","name":"send_welcome_email","payload":{"name":"Ada","email":"ada@example.com"},
#  "status":"queued","percent":0,"message":"Queued","attempts":0,"max_attempts":5,...,"error":null,"result":null}

lynr queue:work . --once
# [Lyn::Mail] To: ada@example.com | From: hello@example.com | Subject: Welcome, Ada!
# Processed 1 job(s).

cat storage/queue/job_6716730a0b5c.json
# {..."status":"completed","percent":100,"message":"Completed","attempts":1,...,"result":{"sent_to":"ada@example.com"}}
```

Inside `.lynr` files, use the helper `dispatch_job(name, payload = {}, delay: 0, max_attempts: nil, unique_key: nil, priority: 0, owner: nil)`. Elsewhere
(bootstrap, scheduled tasks, other jobs, Rails code) call `Lyn::Queue.dispatch(...)` with the same arguments.

```ruby
# Run in one hour instead of now (seconds)
dispatch_job("send_reminder", { "user_id" => 7 }, delay: 3600)

# Try only once, whatever the job's definition says
dispatch_job("charge_card", { "order_id" => 42 }, max_attempts: 1)
```

### Unique keys, priorities, owners and leases

```ruby
Lyn::Queue.define("rebuild_index", lease_seconds: 120) { |p, job| job.extend_lease; ... }

Lyn::Queue.dispatch("rebuild_index", {}, unique_key: "index")    # again while queued/running: the same id
Lyn::Queue.dispatch("send_receipt", { "order" => 7 }, priority: 10) # higher runs first
id = Lyn::Queue.dispatch("export", {}, owner: Lyn::Auth.current_user["id"])

Lyn::Live.channel("job:*", &Lyn::Queue.job_guard)  # only the job's owner may follow job:<id>
Lyn::Queue.owner?(id, 7)                            # => true / false
Lyn::Queue.retry(failed_id)                         # a failed job back in the queue
```

A job whose worker died stays `running` until its lease (default 300 s, renewed by `job.progress` and
`job.extend_lease`) runs out; then another worker takes it. What a job returns is stored as JSON: a value that
can't be is dropped, and `job.progress(...)` returns plain progress data.

Each taking of a job is a run of its own. A worker that was slower than its lease changes nothing any more once another
one has the job: its progress and its end are ignored, and the log says so. Give a job that can take long a longer
`lease_seconds`, or call `job.extend_lease` now and then.

When the database or the folder can't be reached or written:

- A job that can't be marked as taken isn't run. The worker says so once, and goes on trying.
- A job that has run isn't run again because its end couldn't be written: the worker keeps the end for as long as it
  lives, and writes it before it takes the next job. If it is stopped before that, the job runs again when its lease is
  over.
- A progress report that can't be stored goes to the log, and the job goes on.
- A job whose stored record can't be read fails without being run. Lyn Studio shows the stored text with the failed job.

`unique_key` also holds for two requests at the same moment. (Not on MySQL, and not with the `sqlite3` command-line
driver: there two jobs can come out of it.)

### The life of a job

```text
dispatch ──> queued ──> running ──> completed
               ^           │
               │           └─ error ─┬─ attempts left ──> queued again (after 2^attempts seconds)
               │                     └─ no attempts left ─> failed  (a dead letter)
```

`job_progress(id)` (in `.lynr` files) or `Lyn::Queue.progress(id)` returns where a job is:

```ruby
{ "id" => "job_6716730a0b5c", "name" => "send_welcome_email", "status" => "completed", "percent" => 100,
  "message" => "Completed", "attempts" => 1, "error" => nil, "result" => { "sent_to" => "ada@example.com" } }
```

It returns `nil` for an id the queue doesn't know.

### Retries and backoff

When the block raises, Lyn saves the error and, if attempts are left, puts the job back with a wait of
`2 ** attempts` seconds: 2 s after the first failure, 4 s after the second, 8 s after the third, and so on. This is
a real run of a CSV import (defined [below](#live-progress-bar-in-ui-components)) whose second row has no email,
with `max_attempts: 3`:

```text
status "queued",  attempts 1, message "Retry 1/3: The job failed"
status "queued",  attempts 2, message "Retry 2/3: The job failed"
status "failed",  attempts 3, message "The job failed"
```

Each retry runs the **whole block again** from the start. Write jobs so that running them twice does no harm
("idempotent"): check whether the email was already sent, use `find_or_create`, skip rows already imported.

### Dead letters

A job that used all its attempts keeps status `"failed"`, with the last error in `"error"`.
What pages can read of it (`job_progress` and the live events) is only "The job failed", in development too: the real error
may hold paths, SQL or an address with its password. It is in the worker's log, in `Lyn::Queue.failed_jobs` (full job
records) and in Lyn Studio. An error that is meant for visitors is told: `raise Lyn::RpcError, "Row 3 has no email"`.

A record that can't be read (written by another program, or cut off) becomes a failed job, and the others still run. A job
that finished while its database didn't answer is written down as finished as soon as it does, so it doesn't run twice.

List the failed ones with
`Lyn::Queue.failed_jobs`, or open **Lyn Studio → Database → Queue & Jobs**.

Lyn has no "retry this failed job" command. To try again, dispatch a new job with the same name and payload; the
old record stays in the failed list as history. This admin page shows the counts live and offers a Retry button:

```ruby
# ui/pages/admin/jobs.lynr
auth "admin"
def job_overview
  stats = Lyn::Queue.stats
  failed = Lyn::Queue.failed_jobs.map { |j| { "id" => j["id"], "name" => j["name"], "error" => j["error"] } }
  stats.slice("queued", "running", "completed", "failed").merge("dead" => failed)
end

auth "admin"
def retry_job(job_id)
  job = Lyn::Queue.failed_jobs.find { |j| j["id"] == job_id }
  raise Lyn::RpcError.new("No failed job #{job_id}", 404) unless job
  Lyn::Queue.dispatch(job["name"], job["payload"])
end

auth "admin"
def Jobs
  Page.title("Jobs")
  overview = live("jobs", job_overview())
  notice = state("")

  return (
    <section class="card">
      <h1>Background jobs</h1>
      <p>
        Queued {overview["queued"]} · Running {overview["running"]} ·
        Completed {overview["completed"]} · Failed {overview["failed"]}
      </p>
      <h2>Dead letters</h2>
      <ul>
        {overview["dead"].map { |j|
          <li key={j["id"]}>
            {j["name"]} ({j["id"]}): {j["error"]}
            <button onClick={-> { notice = "Retrying as #{retry_job(j["id"])}" }}>Retry</button>
          </li>
        }}
      </ul>
      <p>{notice}</p>
    </section>
  )
end
```

```ruby
# app/boot.rb: only admins may follow the "jobs" channel
Lyn::Live.channel("jobs") { |user| Lyn::Auth.allowed?(user, "admin") }
```

Every job publishes a short summary (`{ id, name, status, percent }`) on the `"jobs"` channel whenever it changes,
so the counts on this page move by themselves. `auth "admin"` keeps both the page and its server functions for
admins (see [auth](auth-and-middleware.md)). Signed out, the page answers 401 and `retry_job` answers
`{"ok":false,"error":"Authentication required"}` with HTTP 401. As an admin, a retry answers
`{"ok":true,"result":"job_a53f9efdb9a6"}`, the id of the new job.

## Live Progress Bar in UI Components

Every `job.progress(percent, message)` call saves the job and publishes the job's full progress on the channel
`"job:<id>"` (and a summary on `"jobs"`). A component can follow that channel with `live()` and show a bar that
fills up while the job runs.

### Example: import contacts from a CSV file, with a progress bar

The job, in `app/boot.rb`:

```ruby
# app/boot.rb
Lyn::Queue.define("import_contacts", max_attempts: 3) do |payload, job|
  rows = payload["csv"].to_s.lines.map(&:strip).reject(&:empty?).drop(1) # drop the header row
  rows.each_with_index do |line, i|
    name, email = line.split(",", 2).map(&:strip)
    raise "Row #{i + 2}: missing email" if email.to_s.empty?
    # ... save the contact here (Contact.create(name: name, email: email)) ...
    sleep 0.2 # pretend each row is slow, so you can watch the bar move
    percent = ((i + 1) * 100.0 / rows.length).round
    job.progress(percent, "Imported #{i + 1} of #{rows.length} contacts")
  end
  { "imported" => rows.length }
end

# Lets the browser follow any job's progress. Job ids are random, so only someone who
# was given the id can follow it.
Lyn::Live.channel("job:*")
```

`job.progress(percent, message = nil)` clamps the percent to 0..100. Reaching 100 sets the status to
`"completed"`; when the block returns, the job is marked completed with its result.

The page where the user pastes the CSV file:

```ruby
# ui/pages/import.lynr
def start_import(csv)
  clean = validate({ csv: csv }, { csv: "required|max:100000" })
  dispatch_job("import_contacts", { "csv" => clean["csv"] })
end

def Import
  Page.title("Import contacts")
  csv = state("name,email\nAda,ada@example.com\nGrace,grace@example.com\nLinus,linus@example.com")
  error = state("")

  submit = ->(e) do
    e.preventDefault()
    begin
      job_id = start_import(csv)
      navigate("/imports/#{job_id}")
    rescue => ex
      error = ex.message
    end
  end

  return (
    <form class="card" onSubmit={submit}>
      <h1>Import contacts from CSV</h1>
      <textarea rows="6" cols="50" value={csv} onInput={->(e) { csv = e.target.value }}></textarea>
      <button type="submit">Start import</button>
      <p>{error}</p>
    </form>
  )
end
```

And the progress page it sends the user to:

```ruby
# ui/pages/import_status.lynr
# The browser calls this again each time the job reports progress.
def import_progress(job_id)
  job_progress(job_id)
end

route "/imports/:job_id"
def ImportStatus(job_id:)
  Page.title("Import progress")
  info = live("job:#{job_id}", import_progress(job_id))
  percent = info ? info["percent"] : 0

  return (
    <section class="card">
      <h1>Importing contacts</h1>
      {info.nil? ? <p>No job with id {job_id}.</p> : nil}
      <p><strong>{info ? info["status"] : "unknown"}</strong>: {info ? info["message"] : ""} ({percent}%)</p>
      <div style="background:#334155;height:10px;border-radius:5px">
        <div style={"background:#10b981;height:10px;border-radius:5px;width:#{percent}%"}></div>
      </div>
      {info && info["status"] == "failed" ? <p>The import failed: {info["error"]}</p> : nil}
      {info && info["status"] == "completed" ? <p><a href="/import">Import another file</a></p> : nil}
    </section>
  )
end
```

Why the small `import_progress` function? When an event arrives, the browser calls the function named in
`live()` again through RPC. Only functions defined in the same `.lynr` file can be called that way; the built-in
`job_progress` helper cannot. Writing `live("job:#{id}", job_progress(id))` renders fine, but every update then
fails in the browser with `Unknown server function 'job_progress'`. The wrapper is also the place to check that
the job belongs to the current user, if the results are private.

What the user sees: the bar starts at 0%, then moves to 33%, 67% and 100% with "Imported 3 of 3 contacts", and
a link to import another file. These are the real events the page received for a three-row file:

```text
job:job_578e2bee7575  status "queued"     0%  "Queued"
job:job_578e2bee7575  status "running"    0%  "Queued"
job:job_578e2bee7575  status "running"   33%  "Imported 1 of 3 contacts"
job:job_578e2bee7575  status "running"   67%  "Imported 2 of 3 contacts"
job:job_578e2bee7575  status "completed" 100% "Imported 3 of 3 contacts"
job:job_578e2bee7575  status "completed" 100% "Imported 3 of 3 contacts"   result {"imported":3}
```

### Progress from a separate worker

```ruby
# app/boot.rb: the web server and `lynr queue:work` both load it
Lyn::Db.connect(File.expand_path("../database/app.sqlite", __dir__), wal: true)
Lyn::Queue.use_database   # jobs in the _lyn_jobs table
Lyn::Live.use_database    # live events in _lyn_live_events
```

With both in the database, a job run by `lynr queue:work` updates `job_progress(id)` and the live progress bar in
the web process. `use_directory` also shares `job_progress(id)` across processes, but live events need
`Lyn::Live.use_database`.

## Running the Worker

A job only runs when a worker picks it up. There are two ways to run one. Several workers,
of either kind, can share a queue folder on one machine: each job is taken by one of them only.

| | Option A: in the web process | Option B: `lynr queue:work` |
| --- | --- | --- |
| Live progress bars | work | work with `Lyn::Live.use_database` |
| `job_progress(id)` in pages | up to date | up to date (`use_database` or `use_directory`) |
| Slow jobs | share CPU with your pages | run apart from your pages |
| Needs | nothing (memory) | `use_database` or `use_directory`: how jobs get to the worker |

### Option A: inside the web server process

Add a small thread to `app/boot.rb`. It takes the next job every half second:

```ruby
# app/boot.rb
# Run jobs inside this process, so job.progress reaches the browsers connected to it.
# Start the server with LYN_INLINE_WORKER=1 to turn it on.
if ENV["LYN_INLINE_WORKER"] == "1"
  Thread.new do
    loop do
      job = Lyn::Queue.work_next
      sleep(job ? 0.05 : 0.5)
    rescue StandardError => e
      warn "[inline worker] #{e.class}: #{e.message}"
      sleep 1
    end
  end
end
```

```bash
LYN_INLINE_WORKER=1 lynr serve . --port 8080
```

The environment variable keeps the thread out of `lynr check`, `lynr queue:work`, tests and other commands that
also load `app/boot.rb`. This setup suits small and medium apps: one process serves pages, runs jobs and pushes
their progress. Slow jobs share the CPU with your pages, so keep them reasonable.

When this process starts, it also loads the job files left on disk, so jobs that were still queued when the
server stopped run after the restart.

### Option B: a separate worker started by cron

`lynr queue:work . --once` loads the queue folder, runs every job that is due, prints how many it ran, and exits:

```bash
lynr queue:work . --once
# Processed 1 job(s).
```

Run it every minute from the system's crontab (`crontab -e` on Linux or macOS):

```cron
* * * * * cd /srv/myapp && /usr/local/bin/bundle exec lynr queue:work . --once >> log/queue.log 2>&1
```

The worker and the web server are separate processes, so the only thing they share is the queue folder. Without
`Lyn::Queue.use_directory(...)` in `app/boot.rb` the queue lives only in the memory of the process that
dispatched the job, and a separate worker never sees it (`Processed 0 job(s).`).

This keeps slow jobs away from the web process, which is good for email and other fire-and-forget work. Its
limits:

- A job waits up to a minute before it runs.
- Live progress bars need `Lyn::Live.use_database` (see [Progress from a separate worker](#progress-from-a-separate-worker)).
- If one run takes more than a minute, the next one starts while it is still busy and takes other jobs. To have one
  run at a time, on Linux, wrap the command in `flock -n /srv/myapp/tmp/queue.lock ...`.

`lynr queue:work .` without `--once` starts a worker that loops forever, for a process manager such as systemd. It sees
jobs that other processes (your web server) dispatch while it runs.

### Watching the queue

**Lyn Studio → Database → Queue & Jobs** (`/_lyn/studio`, development only) lists recent jobs with their status and percent,
and the failed ones. The same data is available as JSON (real output after the examples above):

```bash
curl -s http://127.0.0.1:8741/_lyn/studio/api/queue
# {"connected":true,"initialized":true,"stats":{"pending":0,"delayed":0,"reserved":0,"failed":1,"queues":{}},
#  "jobs":[],"failed":[{"id":...,"name":"import_contacts","error_message":"Row 3: missing email",...}],"progress":[...]}
```

`Lyn::Queue.stats` returns the counts and the most recent jobs in Ruby.

## Cron Task Scheduler (`Lyn::Schedule`)

The scheduler runs Ruby blocks on a timetable: clean up old files every night, send a weekly report, refresh a
cache every five minutes. You register tasks in `app/boot.rb`, and the system's cron runs
`lynr schedule:run .` once a minute. Each run executes the tasks whose timetable matches the current minute.

### Example: a nightly cleanup

```ruby
# app/boot.rb
# ---- Scheduled tasks (run by `lynr schedule:run`, once a minute from cron) ----
Lyn::Schedule.every_minute("heartbeat") do |now|
  puts "heartbeat at #{now.strftime('%H:%M')}"
end

Lyn::Schedule.daily_at("nightly_cleanup", "03:15") do
  Lyn::Queue.dispatch("cleanup_old_uploads", { "older_than_days" => 30 })
end

Lyn::Queue.define("cleanup_old_uploads") do |payload, job|
  dir = File.expand_path("../storage/uploads", __dir__)
  cutoff = Time.now - payload["older_than_days"] * 86_400
  old = Dir.glob(File.join(dir, "*")).select { |f| File.file?(f) && File.mtime(f) < cutoff }
  old.each { |f| File.delete(f) }
  { "deleted" => old.length }
end
```

The scheduled task only **dispatches** a job. That keeps `schedule:run` fast, and the job gets retries if it
fails. The block receives the time of the run (`now` above).

Run it by hand to see what is due (real output at 12:29):

```bash
lynr schedule:run .
# heartbeat at 12:29
# Ran scheduled task(s): heartbeat
```

At 03:15 the same command runs both tasks, and the next `lynr queue:work . --once` deletes the files.

Then add both commands to the crontab:

```cron
* * * * * cd /srv/myapp && /usr/local/bin/bundle exec lynr schedule:run . >> log/schedule.log 2>&1
* * * * * cd /srv/myapp && /usr/local/bin/bundle exec lynr queue:work . --once >> log/queue.log 2>&1
```

If your web server runs jobs itself (Option A), keep only the first line: a job dispatched by `lynr schedule:run` is
written to the queue folder, where the web process finds it.

### Helpers and cron syntax

```ruby
# app/boot.rb
Lyn::Schedule.every_minute("heartbeat")             { |now| Lyn::Cache.put("heartbeat", now.to_i) }
Lyn::Schedule.every_five_minutes("refresh_rates")   { Lyn::Queue.dispatch("refresh_rates") }
Lyn::Schedule.hourly("prune_cache", minute: 15)     { Lyn::Cache.flush }
Lyn::Schedule.daily_at("nightly_digest", "02:30")   { Lyn::Queue.dispatch("send_digest") }
Lyn::Schedule.weekly("sunday_backup", day: 0, hhmm: "03:00") { Lyn::Queue.dispatch("backup_db") }
Lyn::Schedule.cron("weekday_report", "0 9 * * 1-5") { Lyn::Queue.dispatch("send_report") }
Lyn::Schedule.cron("every_10m", "*/10 * * * *")     { Lyn::Events.emit("metrics.flush") }
```

These are plain Ruby blocks in `app/boot.rb`, so use the full names (`Lyn::Queue.dispatch`,
`Lyn::Live.notify`). The `.lynr` helpers `dispatch_job` and `live_notify` don't exist here.

The five fields of a cron expression are `minute hour day-of-month month day-of-week`:

| Field | Values | Example |
| --- | --- | --- |
| minute | 0-59 | `15` |
| hour | 0-23 | `3` |
| day of month | 1-31 | `1` |
| month | 1-12 | `12` |
| day of week | 0-7, Sunday is 0 and 7 | `1-5` (Monday to Friday) |

Each field may be `*` (any), a number, a range `a-b`, a step `*/n` ("every n") or `a-b/n` ("every n in this range"), or a
comma list of those (`0,30`). Names (`MON`, `JAN`) and shortcuts like `@daily` can't be read. **A task whose expression has
a part that can't be read never runs**, and neither does one whose time (`daily_at("...", "25:00")`) or time zone can't be
read. The app starts all the same, and the other tasks run: Lyn prints a warning when the task is registered,
`lynr schedule:list` and Studio's list say which part it is, and `schedule:run` reports it as failed. (Up to 0.11.1 such a part counted as a number, mostly 0: `0 9 * * MON` ran on
Sundays, `1-30/5` was `1-30`, and `7` never came.) Use `Lyn::Schedule.matches?` to check one:

```ruby
Lyn::Schedule.matches?("0 9 * * 1-5", Time.new(2026, 12, 18, 9, 0))   # => true  (a Friday)
Lyn::Schedule.matches?("0 9 * * 1-5", Time.new(2026, 12, 19, 9, 0))   # => false (a Saturday)
Lyn::Schedule.matches?("*/15 * * * *", Time.new(2026, 12, 18, 9, 45)) # => true
Lyn::Schedule.matches?("0 9 * * MON", Time.new(2026, 12, 14, 9, 0))   # => false (names aren't supported)
```

### Time zones

The scheduler uses the time zone of the process that runs `lynr schedule:run`, which is the server's local time
unless the `TZ` environment variable says otherwise. A server set to UTC runs `daily_at("...", "03:15")` at 03:15
UTC, which is 22:15 the day before in New York. To pin it, set `TZ` in the crontab line:

```cron
* * * * * cd /srv/myapp && TZ=Europe/Paris /usr/local/bin/bundle exec lynr schedule:run . >> log/schedule.log 2>&1
```

In a zone with daylight saving, tasks at a fixed time (minute and hour both not starting with `*`) run once a day
anyway, as in Vixie cron: when clocks go back, `daily_at("...", "01:30")` runs at the first 01:30 and not again at
the repeated one; when clocks go forward and skip 02:00-02:59, a 02:30 task runs at 03:00 instead. Tasks whose minute
or hour starts with `*` follow the real clock: `hourly` runs in both copies of a repeated hour, and not in a
skipped one.

### Seeing and running tasks in Studio

**Lyn Studio → Activity → Schedules** (development only) lists the tasks with their next and last run, and why the last one
failed. **Run now** runs one, now and in a process of its own, whatever its timetable says; the scheduler still runs it at
its time. A task with `without_overlapping: true` isn't started twice, also across processes when they share a cache
(`Lyn::Cache::FileStore` or `RedisStore`). See
[Activity](studio-lsp-testing.md#activity-live-events-scheduled-tasks-and-mail).

A task that raises an error doesn't stop the others. `lynr schedule:run` prints it and goes on. The same when the cache that
holds the lock of a `without_overlapping: true` task is down: that task doesn't run, and the others do. When a task's
process crashes under **Run now**, Studio gives its lock back.

### Testing a schedule without waiting

`Lyn::Schedule.run_due!(time)` runs what is due at any time you choose, and returns the names it ran:

```ruby
require "lyn_ruby"
Lyn::Project.from_config(".")   # loads app/boot.rb
p Lyn::Schedule.run_due!(Time.new(2026, 12, 17, 3, 15))
# heartbeat at 03:15
# ["heartbeat", "nightly_cleanup"]
```

## Testing jobs

In tests, dispatch through your server function, then run the queue in the test process with
`Lyn::Queue.work_all` and check the result. Point the queue at an empty folder first, so jobs left from
development don't run:

```ruby
# test/app_test.rb (part of it)
require "minitest/autorun"
require "tmpdir"
require "lyn_ruby"

# Use an empty job folder, so jobs left over from development don't run in tests.
# (Set it before the first AppTester loads app/boot.rb.)
ENV["LYN_QUEUE_DIR"] = Dir.mktmpdir("queue-test")

class AppTest < Minitest::Test
  def setup
    @t = Lyn::Testing::AppTester.from_config(File.expand_path("..", __dir__))
  end

  def test_sign_up_sends_a_welcome_email_in_the_background
    outbox = Lyn::Mail::ArrayDriver.new
    Lyn::Mail.use(outbox)

    job_id = @t.rpc("sign_up", ["Ada", "ada@example.com"]).assert_ok.json["result"]["job_id"]
    assert_equal "queued", Lyn::Queue.progress(job_id)["status"]
    assert_empty outbox.sent # nothing is sent until a worker runs the job

    Lyn::Queue.work_all # run every queued job now, in this process

    assert_equal "completed", Lyn::Queue.progress(job_id)["status"]
    assert_equal "Welcome, Ada!", outbox.sent.last.subject
  end
end
```

`work_all` only runs jobs that are due now; a retry waiting for its backoff is not due yet. Pass a later time to
run it: `Lyn::Queue.work_all(now: Time.now.to_f + 60)`. More on `AppTester` in
[Studio, LSP and testing](studio-lsp-testing.md#testing-with-lyntestingapptester).

## Reference

| Call | What it does |
| --- | --- |
| `Lyn::Queue.use_directory(dir)` | Saves jobs as JSON files in `dir` and loads the ones already there. Starts a fresh queue: call it before `define` |
| `Lyn::Queue.define(name, max_attempts: 3) { \|payload, job\| ... }` | Registers a job's code |
| `Lyn::Queue.dispatch(name, payload = {}, delay: 0, max_attempts: nil)` | Queues a job, returns its id. `dispatch_job(...)` in `.lynr` files |
| `Lyn::Queue.progress(id)` | The job's status Hash, or `nil`. `job_progress(id)` in `.lynr` files |
| `Lyn::Queue.work_next` | Runs the next due job, returns its record (or `nil` when nothing is due) |
| `Lyn::Queue.work_all(now: Time.now.to_f)` | Runs all jobs due at `now`, returns their records |
| `Lyn::Queue.stats` | Counts per status plus the 25 most recent job records |
| `Lyn::Queue.failed_jobs` | The dead letters |
| `job.progress(percent, message = nil)` | Inside a job: saves and publishes progress |
| `Lyn::Schedule.cron(name, "m h dom mon dow") { \|time\| ... }` | Registers a task; also `every_minute`, `every_five_minutes`, `hourly(name, minute: 0)`, `daily_at(name, "HH:MM")`, `weekly(name, day: 0, hhmm: "HH:MM")` |
| `Lyn::Schedule.run_due!(time = Time.now)` | Runs the tasks due at `time`, returns their names |
| `Lyn::Schedule.matches?(expr, time)` / `due_tasks(time)` / `tasks` | Check expressions and registered tasks |
| `lynr queue:work [dir] [--once]` | Runs jobs: all due ones then exit (`--once`), or loop forever |
| `lynr schedule:run [dir]` | Runs the tasks due this minute, then exits |

## Common mistakes and troubleshooting

**Jobs stay "queued" forever.** No worker is running for them. Run `lynr queue:work . --once` and look at its
output. If it says `Processed 0 job(s).`, check that `app/boot.rb` calls `Lyn::Queue.use_directory(...)` (without
it, jobs exist only in the memory of the process that dispatched them) and that the worker uses the same project
folder and queue directory as the web server. Remember that a looping `lynr queue:work .` started earlier does not see new jobs (see
[Option B](#option-b-a-separate-worker-started-by-cron)).

**`No job handler defined for 'send_welcome_email'`.** The process that ran the job didn't define it. Check the
spelling, that `app/boot.rb` is listed in `lyn.json`, and that `Lyn::Queue.use_directory` comes **before** the
`define` calls (it replaces the queue, definitions included). A job without a handler is retried like any
failure and ends as a dead letter.

**`NameError: undefined local variable or method 'dispatch_job'` in `app/boot.rb`.** The short helpers exist only
in `.lynr` files. Use `Lyn::Queue.dispatch` and `Lyn::Live.notify` in `app/boot.rb`, job blocks and scheduled
tasks.

**`payload[:email]` is `nil` in the worker.** Payloads are saved as JSON, so a worker that loads them from disk sees
string keys. Always dispatch and read with string keys: `{ "email" => ... }` and `payload["email"]`.

**The progress bar stays at 0% / "queued".** The job runs in another process, or the page calls `job_progress`
directly in `live()`. Use the in-process worker (Option A) and a wrapper function in the page's file.

**A job shows "running" forever.** The worker process stopped in the middle of it (crash, deploy, `kill`). Lyn
doesn't hand such a job to another worker. Dispatch it again with the same payload.

**The nightly task ran at the wrong hour.** It ran at 03:15 in the server's time zone. Set `TZ` in the crontab
line (see [Time zones](#time-zones)).

**The cron line works in my terminal but not from cron.** Cron starts with an almost empty environment: no
`PATH` from your shell, no exported variables. Use the full path to `bundle` (find it with `which bundle`), and set
needed variables in the crontab line or load them in `app/boot.rb` with `Lyn::Env.load`.

**A scheduled task ran twice in one minute.** `lynr schedule:run` was started twice in that minute (two crontab
lines, two servers with the same crontab). Run it from one place only.

## Next steps

- [Realtime `live()`](live.md): how live updates work, channels and guards.
- [Mail](mail.md): SMTP and test drivers for the emails your jobs send.
- [Uploads and storage](uploads-and-storage.md): upload the CSV file instead of pasting it.
- [Microservices](microservices.md): run billing or reporting work on its own node and react to domain events.
- [Studio, LSP and testing](studio-lsp-testing.md): Queue & Jobs in Studio, and testing with `AppTester`.
