# Realtime `live()` Subscriptions & LiveHub

Subscribe any reactive state variable to server-pushed updates with `live()`—zero WebSocket boilerplate, zero client JS, and automatic scaling features built into `runtime/live.js`.

## Subscribing in `.lynr` Components

```ruby
# Explicit channel name
def OrderBoard
  orders = live("orders", list_orders())
  return <ul>{orders.map { |o| <li key={o["id"]}>{o["title"]}</li> }}</ul>
end

# Parameterized channel (e.g. per-project or per-job updates)
def ProjectBoard(project_id:)
  tasks = live("project:#{project_id}", list_project_tasks(project_id))
  return <div>{tasks.length} tasks</div>
end

# Single-argument form (channel inferred automatically from RPC name)
def LiveFeed
  items = live(list_feed())
  return <div>{items.length} events</div>
end
```

## Publishing Updates from the Server

Call `live_notify` from any server RPC, HTTP endpoint, ActiveRecord `LiveModel`, or background `Lyn::Queue` job:

```ruby
live_notify("orders", { action: "created", id: order["id"] })
live_notify("project:#{project_id}", { action: "moved" })
```

## Built-In Scalability Architecture

- **Single multiplexed cursor poll**: Multiple `live()` islands on one page share ONE request to `GET /_lyn/live?channels=orders,jobs&cursor=N`.
- **ETag / `304 Not Modified`**: Unchanged polls return empty `304` responses with zero JSON parsing.
- **Adaptive backoff + ±15% jitter**: Automatically slows from `1.5s → 3s → 5s → 10s` when idle and resets instantly on tab focus or new activity.
- **Cross-tab `BroadcastChannel`**: Sibling browser tabs share batches without multiplying server traffic.
- **Server-Sent Events (`SSE`)**: Pass `?stream=1` or `Accept: text/event-stream` on `/_lyn/live` for push streaming.

## Channel Authorization

Restrict which channels browsers may subscribe to in `bootstrap.rb`:

```ruby
Lyn::Runtime::LiveHub.allow("orders", "tasks", "project:*", "job:*", "jobs")
```
