# Realtime `live()` Subscriptions & LiveHub

This guide shows how to make a page update by itself when data changes on the server: a chat that shows new
messages, a dashboard counter that goes up when an order arrives, a progress bar for a background job. You write
two lines: `live(...)` in the component that shows the data, and `live_notify(...)` in the code that changes it.
There is no WebSocket server to run and no JavaScript to write.

If words like "island" or "server function" are new to you, read [concepts](concepts.md) first.

## Words used in this guide

- **Realtime update**: the page changes on its own, without the visitor clicking reload.
- **Channel**: a name for one stream of news, like `"chat"`, `"orders"` or `"project:7"`. The server posts news to a
  channel; browsers that follow that channel hear about it.
- **Subscribe**: a component says "tell me when there is news on channel X". `live(...)` does this.
- **Notify** (or publish, broadcast): the server posts news to a channel. `live_notify(...)` does this.
- **Event**: one piece of news on a channel. It has an `id` (a number that only goes up, and is never
  below the clock in milliseconds), the `channel`, a
  `payload` (any JSON data you choose) and `ts` (when it happened, in Unix seconds).
- **Cursor**: the id of the last event a browser has seen. The browser sends it back so it only gets newer events.
- **Polling**: the browser asks the server "anything new?" every few seconds. This is what Lyn's browser runtime does.
- **Server-sent events (SSE)**: one long HTTP response that the server keeps open and writes events into as they
  happen. Lyn's server offers this too, for your own scripts and tools (see
  [below](#built-in-scalability-architecture)).
- **LiveHub**: the part of Lyn that keeps the recent events (in memory, or in the database with
  `Lyn::Live.use_database`) and answers the browsers.
  `Lyn::Live` is a short name for `Lyn::Runtime::LiveHub`.

## How it works, in four steps

1. You open a channel in `app/boot.rb`: `Lyn::Live.channel("chat")`. Every channel starts closed, so this step
   is required.
2. A component reads its data with `messages = live("chat", list_messages())`. On the server, Lyn calls
   `list_messages()` and renders the page with the result, like any other state.
3. In the browser, the island asks `GET /_lyn/live?channels=chat&since=<cursor>` every few seconds.
4. When your code calls `live_notify("chat", ...)`, the next poll returns that event. The browser then calls
   `list_messages()` again (through the normal RPC endpoint) and redraws the list with the fresh data.

Everyone who has the page open sees the change within a few seconds, including the person who caused it.

## Subscribing in `.lynr` Components

### Before you start: `app/boot.rb`

Channels are opened in `app/boot.rb`, a plain Ruby file that Lyn loads once when the app starts. `lynr new`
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

Lyn loads `app/boot.rb` with `require`, so it runs once per process. Hot reload picks up changes to `.lynr`
files, but **restart `lynr serve` after you edit `app/boot.rb`**.

### Example 1: a live team chat

First the data and the channel. This store keeps messages in memory to keep the example short; a real app would
use a database table (see [database](database.md)).

```ruby
# app/boot.rb
# Runs once when the app starts (lynr serve, lynr queue:work, lynr schedule:run, AppTester).

# A tiny in-memory chat store. A real app would use a database table.
module ChatStore
  @mutex = Mutex.new
  @messages = []
  @next_id = 1

  class << self
    def recent(limit = 50)
      @mutex.synchronize { @messages.last(limit).map(&:dup) }
    end

    def add(author, text)
      @mutex.synchronize do
        msg = { "id" => @next_id, "author" => author, "text" => text, "at" => Time.now.strftime("%H:%M") }
        @next_id += 1
        @messages << msg
        msg
      end
    end
  end
end

# Live channels are closed until you open them. Anyone may read the chat.
Lyn::Live.channel("chat")
```

Now the page:

```ruby
# ui/pages/chat.lynr
def list_messages
  ChatStore.recent
end

def send_message(author, text)
  clean = validate({ author: author, text: text }, { author: "required|max:30", text: "required|max:500" })
  ChatStore.add(clean["author"], clean["text"])
  live_notify("chat", { "from" => clean["author"] })
  ChatStore.recent
end

def Chat
  messages = live("chat", list_messages())
  author = state("Guest")
  draft = state("")
  error = state("")

  submit = ->(e) do
    e.preventDefault()
    error = ""
    begin
      messages = send_message(author, draft)
      draft = ""
    rescue => ex
      error = ex.message
    end
  end

  return (
    <section class="card">
      <h1>Team chat</h1>
      <ul>
        {messages.map { |m| <li key={m["id"]}><strong>{m["author"]}</strong> ({m["at"]}): {m["text"]}</li> }}
      </ul>
      <form onSubmit={submit}>
        <input value={author} onInput={->(e) { author = e.target.value }} />
        <input value={draft} onInput={->(e) { draft = e.target.value }} placeholder="Say something..." />
        <button type="submit">Send</button>
      </form>
      {error != "" ? <p class="error">{error}</p> : nil}
    </section>
  )
end
```

What each part does:

- `list_messages` and `send_message` are **server functions**: lowercase `def`s that the component calls. They run
  in Ruby on the server; the browser reaches them through `POST /_lyn/rpc`.
- `messages = live("chat", list_messages())` renders the current messages and subscribes the island to `"chat"`.
- `send_message` saves the message, then `live_notify("chat", ...)` tells every subscriber that something changed.
  It also returns the new list, so the sender sees their message at once, without waiting for the next poll.
- The payload `{ "from" => ... }` is only a hint here. Because `live()` was given a server function, the browsers
  ignore the payload and call `list_messages()` again.

Run it with `lynr serve .` and open `http://127.0.0.1:8080/chat` in two browser windows. Type in one; the message
appears in the other within about two seconds.

You can watch the same thing with `curl`, which is a good way to debug. Here is a real session against
`lynr serve --port 8741`:

```bash
# Nothing has happened yet: no events (the cursor is the time the server started, in milliseconds)
curl -s "http://127.0.0.1:8741/_lyn/live?channels=chat&since=0"
# {"cursor":1797395230114,"etag":"464a7f3193b12f76","events":[]}

# Send a message the way the browser does (JSON body + X-Lyn-Rpc header)
curl -s -X POST http://127.0.0.1:8741/_lyn/rpc -H 'Content-Type: application/json' -H 'X-Lyn-Rpc: 1' \
  -d '{"fn":"send_message","args":["Ada","Hello team!"]}'
# {"ok":true,"result":[{"id":1,"author":"Ada","text":"Hello team!","at":"12:27"}]}

# The next poll returns the event
curl -s "http://127.0.0.1:8741/_lyn/live?channels=chat&since=0"
# {"cursor":1797395235020,"etag":"6c7d136c37952645","events":[{"id":1797395235020,"channel":"chat","payload":{"from":"Ada"},"ts":1797395235}]}

# An empty message fails validation: HTTP 422 with the field errors
curl -s -X POST http://127.0.0.1:8741/_lyn/rpc -H 'Content-Type: application/json' -H 'X-Lyn-Rpc: 1' \
  -d '{"fn":"send_message","args":["Ada",""]}'
# {"ok":false,"error":"Validation failed","data":{"errors":{"text":["is required"]}}}
```

### The three ways to call `live()`

`live()` takes a channel and a starting value. What you pass as the starting value decides what the browser does
when an event arrives.

| You write | On the server | When an event arrives, the browser... |
| --- | --- | --- |
| `live("chat", list_messages())` | calls `list_messages()` | calls `list_messages()` again and shows the result |
| `live("ticker", 0)` | uses `0` | uses the event's **payload** as the new value |
| `live(recent_activity())` | calls `recent_activity()` and notes which channels it read | calls `recent_activity()` again |

**Form 1: channel + server function (the one you will use most).** The second argument must be a plain call to a
lowercase function **defined in the same `.lynr` file**, such as `list_messages()` or `project_tasks(project_id)`.
Lyn remembers the function's name and its arguments, and turns the function into an RPC so the browser can call
it again. A call with a receiver (`Note.all`, `OrderStore.all`) or a helper defined somewhere else (in
`app/boot.rb`, or a Lyn helper like `job_progress`) cannot be called again from the browser. Wrap it in a small
function in the same file instead:

```ruby
# ui/components/orders_badge.lynr
def order_stats
  orders = OrderStore.all
  { "count" => orders.length, "revenue_cents" => orders.sum { |o| o["total_cents"] } }
end

def OrdersBadge
  stats = live("orders", order_stats())
  return (
    <div class="card">
      <strong>{stats["count"]}</strong> orders today,
      revenue ${format("%.2f", stats["revenue_cents"] / 100.0)}
    </div>
  )
end
```

**Form 2: channel + plain value.** When the starting value is not a function call, the browser takes the event's
payload as the new value. This suits small values that the notifier already knows, like a price or a counter:

```ruby
# ui/components/ticker.lynr
def Ticker
  price = live("ticker", 0)
  return <p class="card">BTC: <strong>{price}</strong></p>
end
```

```ruby
# app/boot.rb: open the channel
Lyn::Live.channel("ticker")

# anywhere on the server (a job, a webhook handler, a console):
Lyn::Live.notify("ticker", 64000)
```

Every island showing `Ticker` now shows `64000`. An event with a `nil` payload is ignored in this form. Keep the
payload the same shape as the starting value: if you start with a number and send a Hash, the page shows the Hash.

**Form 3: one argument, channels found for you.** With a single argument, Lyn runs the function and records which
channels it *read* while running. Nothing records reads by itself; you mark them, either with
`Lyn::Live.record_read("name")` or, in Rails, with `Model.lyn_track` (see
[Rails integration](rails-integration.md#4-realtime-activerecord-subscriptions-livemodel)):

```ruby
# ui/components/activity_feed.lynr
def recent_activity
  Lyn::Live.record_read("activity")
  ActivityLog.last(10)
end

def ActivityFeed
  items = live(recent_activity())
  return <ul class="card">{items.map { |line| <li>{line}</li> }}</ul>
end
```

The rendered island subscribes to `["activity"]` (`ActivityLog` here is an array defined in `app/boot.rb`, and
`Lyn::Live.channel("activity")` opens the channel). If the function records nothing, the island subscribes to a
channel named `"default"`, which you would also have to open and notify. When in doubt, use form 1 and name the
channel yourself.

### Example 2: one channel per record

Put an id in the channel name when different pages need different news. A task list for project 7 only cares about
project 7:

```ruby
# ui/components/project_tasks.lynr
def project_tasks(project_id)
  TaskStore.for_project(project_id)
end

def ProjectTasks(project_id:)
  tasks = live("project:#{project_id}", project_tasks(project_id))
  return (
    <div class="card">
      <h2>Project {project_id}: {tasks.length} tasks</h2>
      <ul>{tasks.map { |t| <li key={t["id"]}>{t["title"]}</li> }}</ul>
    </div>
  )
end
```

Lyn stores the arguments with the subscription, so for `<ProjectTasks project_id={7} />` the browser later calls
`project_tasks(7)`. This is what the page carries (real output):

```json
{"live":{"tasks":{"channels":["project:7"],"rpc":"project_tasks","args":[7],"cursor":1797395235020}}}
```

Publish to the same name when a task in that project changes: `live_notify("project:#{task["project_id"]}")`.
Open all project channels with one wildcard rule; see [Channel Authorization](#channel-authorization).

## Publishing Updates from the Server

Inside a `.lynr` file, call `live_notify(channel, payload = nil)` from any server function or endpoint. Everywhere
else (`app/boot.rb`, job handlers, models, Rails code, a console) call `Lyn::Live.notify(channel, payload = nil)`,
which does the same thing. (`live_notify`, `dispatch_job`, `job_progress` and `emit_event` are helpers that exist
only inside `.lynr` files.)

```ruby
# inside a server function in a .lynr file
live_notify("orders", { "action" => "created", "id" => order["id"] })
live_notify("project:#{project_id}", { "action" => "moved" })

# anywhere else
Lyn::Live.notify("chat")   # no payload: "something changed, fetch again"
```

### Example 3: a dashboard counter that goes up when an order is created

Orders arrive through a JSON endpoint (from a checkout page, a mobile app, a webhook). The dashboard shows the
`OrdersBadge` component from above and updates without a reload.

```ruby
# app/boot.rb (add to the file from Example 1)
module OrderStore
  @mutex = Mutex.new
  @orders = []

  class << self
    def all
      @mutex.synchronize { @orders.map(&:dup) }
    end

    def create(customer, total_cents)
      @mutex.synchronize do
        order = { "id" => @orders.length + 1, "customer" => customer, "total_cents" => total_cents }
        @orders << order
        order
      end
    end
  end
end

Lyn::Live.channel("orders") { |user| true }
```

```ruby
# ui/api/orders.lynr
route "/api/orders", method: "POST"
def create_order(customer, total_cents)
  clean = validate({ customer: customer, total_cents: total_cents },
                   { customer: "required|max:80", total_cents: "required|integer" })
  order = OrderStore.create(clean["customer"], clean["total_cents"].to_i)
  live_notify("orders", { "action" => "created", "id" => order["id"] })
  order
end
```

```ruby
# ui/pages/dashboard.lynr
def Dashboard
  Page.title("Dashboard")
  return (
    <section>
      <h1>Dashboard</h1>
      <OrdersBadge />
    </section>
  )
end
```

Open `/dashboard`, then create an order from a terminal:

```bash
curl -s -X POST http://127.0.0.1:8741/api/orders -H 'Content-Type: application/json' \
  -d '{"customer":"Ada","total_cents":4900}'
# {"id":1,"customer":"Ada","total_cents":4900}

curl -s "http://127.0.0.1:8741/_lyn/live?channels=orders&since=0"
# {"cursor":1797395261480,"etag":"7a1d8794971ba12f","events":[{"id":1797395261480,"channel":"orders","payload":{"action":"created","id":1},"ts":1797395261}]}

# What the browser calls next (form 1: it runs order_stats again)
curl -s -X POST http://127.0.0.1:8741/_lyn/rpc -H 'Content-Type: application/json' -H 'X-Lyn-Rpc: 1' \
  -d '{"fn":"order_stats","args":[]}'
# {"ok":true,"result":{"count":1,"revenue_cents":4900}}
```

The badge on the open dashboard changes from "0 orders today, revenue $0.00" to "1 orders today, revenue $49.00".

### Other places that publish for you

- **`Lyn::Db::Model`** with `live_channel "tasks"` publishes `{ action: "create" | "update" | "delete", id: }` on
  every `create`, `update_by_id` and `destroy` (see [database](database.md)).
- **Rails models** that `include Lyn::Rails::LiveModel` publish on `after_commit` to `"<table>"` and
  `"<table>:<id>"` (see [Rails integration](rails-integration.md#4-realtime-activerecord-subscriptions-livemodel)).
- **Background jobs** publish their progress on `"job:<id>"` and a summary on `"jobs"` (see
  [queue and schedule](queue-and-schedule.md#live-progress-bar-in-ui-components)).
- **By hand**, while you develop: **Lyn Studio → Activity → Live Hub** sends a test event to a channel, and lists the
  channels and the latest events. From a terminal (the payload is JSON in a text, up to 64 KB; its numbers and the order
  of its keys stay as you wrote them):

  ```bash
  curl -s -X POST -H 'X-Lyn-Studio: 1' -H 'Content-Type: application/json' \
    -d '{"channel":"orders","payload":"{\"action\":\"created\"}"}' http://127.0.0.1:8080/_lyn/studio/api/live/send
  # {"ok":true,"registered":true}
  curl -s -H 'X-Lyn-Studio: 1' http://127.0.0.1:8080/_lyn/studio/api/live
  ```

  `registered` says whether a `Lyn::Live.channel` lets pages follow it.

### In a transaction

Other visitors must not hear of a row that they can't read yet, or of one that is never written. So:

- A model's event (`live_channel`) is sent after the COMMIT of the transaction that the row was written in, and not at
  all when that is rolled back. It makes no difference in which database the events are kept.
- With `Lyn::Live.use_database`, `Lyn::Live.notify` in a transaction on the database that keeps the events is stored after
  its COMMIT; a rollback drops it. The event it returns has no `id` yet. This holds for `Lyn::Db.transaction`,
  ActiveRecord's `transaction` (7.2 and later) and `execute("BEGIN")`.
- `Lyn::Live.notify` is sent at once when the events are kept in memory, or in another database than the transaction's.
  Wrap it in `Lyn::Db.connection.after_commit { ... }` when it is about rows of that transaction.
- Of a transaction with very many events (an import), the first 1,000 are sent, then the last one of each channel.
- An event that can't be stored after the COMMIT is written to the server's log. The rows are saved, so the code that saved
  them gets no error.

### What to put in the payload

The payload goes to every browser allowed on that channel, so treat it as public to them. Send ids and short
hints (`{ "action" => "created", "id" => 42 }`), not private data. With form 1 the browser fetches fresh data
through your server function anyway, and that function can check who is asking.

## Channel Authorization

Every channel is **closed by default**: a browser that asks for a channel nobody opened gets no events, even if
events were published. You open channels in `app/boot.rb` (or `config/initializers/lyn.rb` in Rails) with
`Lyn::Live.channel(pattern) { |user, channel| ... }`. The block is a **guard**: it returns true to let a visitor
follow the channel.

```ruby
# app/boot.rb
Lyn::Live.channel("chat")                              # no block: everyone may follow
Lyn::Live.channel("orders") { |user| !user.nil? }      # signed-in users only
Lyn::Live.channel("jobs") { |user| Lyn::Auth.allowed?(user, "admin") }

# "project:*" matches "project:7" but not "project:7:files" (a * stands for one part between colons).
Lyn::Live.channel("project:*") do |user, channel|
  project_id = channel.split(":").last.to_i
  user && Array(user["project_ids"]).include?(project_id)
end
```

How it decides:

- An exact name wins over a wildcard. Otherwise the first matching wildcard pattern is used.
- `*` matches one part between colons: `"project:*"` matches `"project:7"`, not `"project:7:files"` and not
  `"project"`. Add `"project:*:*"` if you need the longer names.
- The block may take no arguments, `|user|`, or `|user, channel|`.
- `user` is whoever your auth setup says is signed in: `config.auth_resolver`, or the `req.user` set by
  `Lyn::Auth.session_middleware`, or Devise/Warden's user in Rails. It is `nil` for visitors who are not signed in.
  See [auth](auth-and-middleware.md).
- The guard is checked on every poll, so a user who loses access stops getting events.

You can check a rule from a console or a test (real results for the rules above):

```ruby
Lyn::Live.authorized?("project:7", user: { "project_ids" => [7] })        # => true
Lyn::Live.authorized?("project:9", user: { "project_ids" => [7] })        # => false
Lyn::Live.authorized?("project:7", user: nil)                             # => false
Lyn::Live.authorized?("project:7:files", user: { "project_ids" => [7] })  # => false
Lyn::Live.authorized?("nobody-opened-this")                               # => false
```

> Older versions of this page showed `Lyn::Runtime::LiveHub.allow(...)`. That method does not exist; use
> `Lyn::Live.channel(...)` as above.

The guard only decides who hears about changes. The server function that `live()` calls again is a normal RPC,
so protect it the normal way (with `auth` above the `def`, or a check inside it) if its data is private.

## Built-In Scalability Architecture

This section explains what travels over the network. You don't need it to use `live()`, but it helps when you
debug.

### Polling, cursors and ETags

All `live()` islands on one page share **one** poll. The browser runtime (`runtime/live.js`, sent only on pages
that use `live()`) collects every channel and asks:

```text
GET /_lyn/live?channels=chat,orders&since=12
```

- `since` is the cursor: the browser gets only events with a higher id. The first cursor comes from the page
  itself, so a fresh page doesn't replay old events. The server takes it before the page's first component with `live()`
  runs, so a change that comes while the page reads its values is told to it.
- A page that is more than 1,000 events behind gets the first 1,000, then the newest one of each channel.
- A page of an app whose events can't be read (the database is down) is still shown. The log says it, once a minute.
- The answer is `{"cursor": <latest id>, "etag": "...", "events": [...]}`, with only the events of the channels this
  user may follow.
- **ETag / `304 Not Modified`**: the browser sends back the last ETag in `If-None-Match`. When nothing changed, the
  server answers `304` with an empty body:

```bash
curl -s -i "http://127.0.0.1:8741/_lyn/live?channels=chat&since=1797395235020" -H 'If-None-Match: "6c7d136c37952645"' | head -1
# HTTP/1.1 304 Not Modified
```

- **Adaptive backoff with jitter**: after a poll with news the browser waits about 1.5 seconds; each empty poll
  makes it wait longer, `1.5s → 3s → 5s → 10s`. Each wait is moved by up to ±15% at random ("jitter"), so
  thousands of open tabs don't all ask at the same moment. Any event resets the wait to 1.5 s.
- **Hidden tabs don't poll.** When the tab comes back into view, it polls at once.
- **Cross-tab sharing**: a tab that receives events passes them to your other open tabs of the same site with the
  browser's `BroadcastChannel`, so those tabs update right away too.
- When an event arrives for a form-1 subscription, each browser waits a random 0–150 ms before calling your server
  function again, so a busy channel doesn't hit the server with every browser at the same instant.

A request may name at most 64 channels (more gives `400`).

### Server-Sent Events (SSE)

Add `stream=1` and the server keeps the response open and writes each event as it happens:

```bash
curl -s -N "http://127.0.0.1:8741/_lyn/live?channels=chat&stream=1&since=0"
```

Real output, while someone sent a second chat message:

```text
id: 1797395235020
data: {"id":1797395235020,"channel":"chat","payload":{"from":"Ada"},"ts":1797395235}

id: 1797395240377
data: {"id":1797395240377,"channel":"chat","payload":{"from":"Grace"},"ts":1797395240}

```

- Only `stream=1` turns streaming on (an `Accept: text/event-stream` header alone does not).
- The stream first sends the events after `since` (or after the `Last-Event-ID` header, which a browser's
  `EventSource` sends when it reconnects; the larger one counts), then new ones as they come.
- Each stream ends after about 25 seconds with a `: keepalive` comment. An `EventSource` reconnects by itself and
  carries on from the last id.
- At most 256 streams are open at once per process, and 64 per client address; the next one gets `503` with
  `Retry-After: 5`.
- A client that reads more slowly than events arrive is disconnected once 1000 events wait for it.
- Lyn's own browser runtime uses polling, not this stream. The stream is there for your own JavaScript
  (`new EventSource("/_lyn/live?channels=chat&stream=1")`), scripts and monitoring tools.

### Limits to know

- **Several processes: use the database transport.**

  ```ruby
  # app/boot.rb, after Lyn::Db.connect
  Lyn::Live.use_database   # events in _lyn_live_events, kept an hour
  ```

  Without it, events live in one process's memory (the last 1000), and a notification from another process (a
  `lynr queue:work` worker, a second server, a console) never reaches this one's browsers. With it, polls and SSE
  streams read the table, so every process that loads `app/boot.rb` shares them.
  Events are removed after an hour (`retention_seconds:`); the newest one of each channel stays for a day, for a page on a
  computer that slept. SQLite, PostgreSQL and MySQL work; the table is made with the first event. A database user without
  the right to create tables needs the table made before.
- **Restarting the server** clears the events in memory. Open pages go on: the ids start at the clock, so they are higher
  than those before, and a page that asks with an older one is told once that each of its channels changed (an event
  with the payload `null`). It then asks its server functions again; a value that comes from the payload (form 2) stays
  until the next event. A new or restored database gives ids from the clock too.
- With events in memory, each channel's newest event is kept beside the last 1,000 (for up to 5,000 channels).

## `Lyn::Live` reference

| Method | What it does |
| --- | --- |
| `Lyn::Live.channel(pattern) { \|user, channel\| ... }` | Opens a channel or wildcard pattern; the block decides who may follow it (no block: everyone) |
| `Lyn::Live.notify(channel, payload = nil)` | Publishes an event and returns it (`id`, `channel`, `payload`, `ts`; `id` is `nil` while it waits for a COMMIT) |
| `live_notify(channel, payload = nil)` | The same, inside `.lynr` files |
| `Lyn::Live.authorized?(channel, user: nil)` | Whether `user` may follow `channel` |
| `Lyn::Live.cursor` | The id of the latest event |
| `Lyn::Live.events_since(id, channels:, user: nil)` | What a poll would return: `{"cursor", "etag", "events"}` |
| `Lyn::Live.recent_events(limit: 50)` | The latest events, newest first (what Studio shows) |
| `Lyn::Live.channel_patterns` | The opened channel names and patterns |
| `Lyn::Live.record_read(channel)` | Marks a channel as read, for the one-argument `live(fn())` form |
| `Lyn::Live.reset!` | Forgets all channels and events (tests) |

## Common mistakes and troubleshooting

**The page never updates.** Check, in order:

1. Is the channel open? Without `Lyn::Live.channel("name")` the poll returns `"events":[]` even after
   `live_notify`. Try `curl "http://127.0.0.1:8080/_lyn/live?channels=name&since=0"`.
2. Is `app/boot.rb` loaded at all? `lyn.json` needs `"bootstrap": "app/boot.rb"`. After editing `app/boot.rb`,
   restart the server.
3. Do the names match exactly? `live("order", ...)` and `live_notify("orders")` are different channels.
4. Was the notification made in another process without `Lyn::Live.use_database`? See [Limits to know](#limits-to-know).
5. Is the guard returning false for this user? Test it with `Lyn::Live.authorized?`.

**The browser console shows `[Lyn] live refresh job_progress failed: ... Unknown server function`.** The second
argument of `live()` calls something the browser can't call again (a helper or a function from another file).
Wrap it in a function defined in the same `.lynr` file (form 1).

**The list turns into a Hash like `{"action":"created","id":3}` after an update.** You used form 2 by accident:
`live("notes", Note.all)` has a receiver, so the browser uses the event payload as the new value. Write
`def list_notes; Note.all; end` in the same file and call `live("notes", list_notes())`.

**Updates arrive late.** An idle page polls only every 10 seconds; the first event brings it back to 1.5 seconds.
That is the trade-off of polling. If your own JavaScript needs faster first updates, use the SSE stream.

**A value from the payload is old after a deploy or restart.** Events in memory are gone then, and a page with
`live("ticker", 0)` waits for the next one. Use `Lyn::Live.use_database`, or a server function (form 1).

**Private data shows up in the browser's network tab.** Payloads go to everyone allowed on the channel. Send ids,
and let the server function decide what each user may see.

## Next steps

- [Queue and schedule](queue-and-schedule.md): live progress bars for background jobs.
- [Rails integration](rails-integration.md): `LiveModel` publishes ActiveRecord changes for you.
- [Uploads and storage](uploads-and-storage.md) and the [live() and uploads overview](live-and-uploads.md).
- [Studio, LSP and testing](studio-lsp-testing.md): send test events from Studio and test channels with `AppTester`.
- [Auth](auth-and-middleware.md): where `user` in channel guards comes from.
