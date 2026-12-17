# Cache & Zero-Dep Redis Driver

A **cache** is a place to keep the answer to a slow question so you don't have to ask it again. If the
home page runs a database query that takes 50 ms and the answer only changes a few times an hour, you can
store the answer for a while and reuse it.

`Lyn::Cache` gives you one API with three places to keep answers ("stores"): **MemoryStore**,
**FileStore**, and a **pure-Ruby TCP RESP2 `RedisStore`**, with no `redis` gem needed.

A few words you will see on this page (the [concepts](concepts.md) page has more):

- **Key**: the name an answer is stored under, like `"posts:page:1"`. Pick names that say what's inside.
- **Hit / miss**: a *hit* means the key was in the cache and you got the stored value. A *miss* means it
  wasn't (never stored, expired or removed), so you get `nil` and have to compute the value.
- **TTL** ("time to live"): how many seconds an entry stays valid. After that it counts as a miss.
  Without a TTL, an entry stays until you remove it (or, for the memory store, until the app restarts).
- **Invalidation**: removing or replacing cached values when the real data changes, so nobody sees an
  old answer. This is the hard part of caching; the [invalidation example](#use-case-cache-an-expensive-query-and-invalidate-it-on-save)
  shows a simple, reliable pattern.

## Basic Operations

`Lyn::Cache` works without any setup: it uses an in-memory store by default.

```ruby
# script/try_cache.rb
require "lyn_rails"

# put + get
Lyn::Cache.put("stats:home", { users: 420 }, ttl: 300)   # keep for 5 minutes
p Lyn::Cache.get("stats:home")
p Lyn::Cache.get("never:stored")                          # a miss

# remember: run the block only on a miss
2.times do
  value = Lyn::Cache.remember("slow:answer", ttl: 60) do
    puts "  (computing...)"
    sleep 0.5
    42
  end
  p value
end

# increment: counters
p Lyn::Cache.increment("hits:/pricing")
p Lyn::Cache.increment("hits:/pricing")
p Lyn::Cache.increment("hits:/pricing", 10)

# TTL in action
Lyn::Cache.put("flash", "saved!", ttl: 1)
p Lyn::Cache.get("flash")
sleep 1.1
p Lyn::Cache.get("flash")

# forget one key, or flush everything
Lyn::Cache.forget("stats:home")
p Lyn::Cache.get("stats:home")
Lyn::Cache.flush
p Lyn::Cache.get("hits:/pricing")
```

Output:

```text
{users: 420}
nil
  (computing...)
42
42
1
2
12
"saved!"
nil
nil
nil
```

What each call does:

| Call | What it does | Returns |
| --- | --- | --- |
| `Lyn::Cache.put(key, value, ttl: nil)` | Store `value` under `key`, for `ttl` seconds (forever if `nil`). | `value` |
| `Lyn::Cache.get(key)` | Read a value. | The value, or `nil` on a miss |
| `Lyn::Cache.remember(key, ttl: nil) { ... }` | `get`; on a miss, run the block, `put` its result, return it. This pattern is called *cache-aside*. | The cached or fresh value |
| `Lyn::Cache.increment(key, by = 1, ttl: nil)` | Add `by` (can be negative) to a number. A missing key counts as `0`. | The new number |
| `Lyn::Cache.add(key, value, ttl: nil)` | Store `value` only if `key` has none, as one step (across processes too, with a shared store). For locks and "only once" checks. | `true` if stored, `false` if the key was taken |
| `Lyn::Cache.forget(key)` | Remove one key. | `true` |
| `Lyn::Cache.flush` | Remove every key in the store (not supported by `RedisStore`, see below). | `true` |

Things to know:

- **`remember` doesn't store `nil`.** If the block returns `nil` (say, "no such post"), it runs again on
  every call. Store something else, like `false` or `[]`, if "nothing" is a valid answer you want cached.
- **Keys are strings.** `:stats` and `"stats"` are the same key.
- **Increment and TTL:** passing `ttl:` to `increment` restarts the countdown on every call. Without
  `ttl:`, the memory store and Redis keep the existing expiry, but the file store drops it (the counter
  then never expires). See the [rate counter](#use-case-a-rate-counter) for how to count per time window.

## Choosing a Cache Driver

Pick the store once, in `bootstrap.rb` (see [database](database.md#lazy-registration-vs-eager-connection)
for how `bootstrap.rb` is loaded). Everything else in your app keeps calling `Lyn::Cache.*`.

| Store | Where values live | Shared between server processes? | Survives a restart? | Good for |
| --- | --- | --- | --- | --- |
| `MemoryStore` (default) | Ruby memory of one process | No | No | Development, a single server process |
| `FileStore` | Files in a folder | Yes, on one machine | Yes | Several processes on one machine, no Redis |
| `RedisStore` | A Redis/Valkey/KeyDB server | Yes, across machines | Yes (Redis decides) | Several machines, shared counters |

### 1. In-Memory Store (Default)

Thread-safe per-process store with automatic TTL expiration:

```ruby
# bootstrap.rb
Lyn::Cache.use(Lyn::Cache::MemoryStore.new)
```

- Fastest option: values are plain Ruby objects, nothing is converted.
- `get` returns **the same object** you stored, not a copy. If you change it (`list << 3`), you change the
  cached value too. Treat cached values as read-only, or `dup` them first.
- An expired entry is removed only when someone reads it. Keys that are never read again stay in memory
  until `flush` or a restart.
- If your server runs several processes (for example Puma workers), each has its own memory cache.
  `forget` in one process doesn't reach the others.

### 2. File Store (Multi-Process Safe on One Host)

Persists JSON cache entries with SHA-1 filenames:

```ruby
# bootstrap.rb
Lyn::Cache.use(Lyn::Cache::FileStore.new(File.expand_path("tmp/lyn-cache", __dir__)))
```

Each key becomes one file named after the SHA-1 hash of the key. The value is stored as JSON, so it
comes back the way JSON would give it back:

```ruby
# script/try_file_cache.rb
require "lyn_rails"

Lyn::Cache.use(Lyn::Cache::FileStore.new(File.expand_path("../tmp/lyn-cache", __dir__)))

Lyn::Cache.put("stats:home", { users: 420, updated: Time.utc(2026, 12, 16) }, ttl: 300)
p Lyn::Cache.get("stats:home")
p Dir.children(File.expand_path("../tmp/lyn-cache", __dir__))
```

```text
{"users" => 420, "updated" => "2026-12-16 00:00:00 UTC"}
["406bc9fede34d5189798794b05ea741a213c4ca2.cache"]
```

Symbol keys came back as strings, and the `Time` came back as a string. Store plain data (strings,
numbers, `true`/`false`/`nil`, arrays, hashes with string keys) and your code behaves the same with every
store. Database rows from `Lyn::Db` are already plain data.

Every process on the machine reads the same files, so `forget` in one process is seen by all of them.
`increment` and `add` take a lock file, so counts stay exact when several processes use the same key.

### 3. Pure-Ruby RESP2 Redis Store (Zero Gem Deps)

Connect directly to Redis, Valkey, or KeyDB over `TCPSocket`:

```ruby
# bootstrap.rb
Lyn::Cache.use(Lyn::Cache::RedisStore.new(
  host:     Lyn::Env.get("REDIS_HOST", "127.0.0.1"),
  port:     Lyn::Env.int("REDIS_PORT", 6379),
  password: Lyn::Env.get("REDIS_PASSWORD"),
  prefix:   "myapp:"
))
```

| Option | Default | Meaning |
| --- | --- | --- |
| `host` | `"127.0.0.1"` | Redis server address. |
| `port` | `6379` | Redis port. |
| `password` | `nil` | Sent with `AUTH` when set. |
| `prefix` | `"lyn:"` | Put in front of every key, so `"stats:home"` is stored as `"myapp:stats:home"`. Lets several apps share one Redis. |
| `timeout` | `2.0` | Seconds to wait for the connection, and for each read and write. |

How it talks to Redis (useful when you look at Redis with `redis-cli MONITOR`):

| Lyn call | Redis command |
| --- | --- |
| `put("stats:home", {users: 420}, ttl: 300)` | `SETEX myapp:stats:home 300 {"users":420}` |
| `put(key, value)` (no TTL) | `SET myapp:key <json>` |
| `get(key)` | `GET myapp:key`, then JSON-parsed |
| `increment(key, 1, ttl: 3600)` | `INCRBY myapp:key 1`, then `EXPIRE myapp:key 3600` |
| `add(key, value, ttl: 60)` | `SET myapp:key <json> NX EX 60` |
| `forget(key)` | `DEL myapp:key` |

Things to know:

- Values are stored as JSON, like the file store.
- Each command opens a new TCP connection (and sends `AUTH` first when there's a password). That's simple
  and safe across threads, but adds a round trip per call.
- TTLs are whole seconds; a TTL below 1 second stores the value with no expiry.
- It speaks plain TCP: no TLS (`rediss://`) and no database number selection (`SELECT`).
- **`RedisStore` has no `flush`**, so `Lyn::Cache.flush` raises `NoMethodError` with this store. Remove
  keys with `forget`, or change your key names (see the version-key pattern below).
- A Redis error (for example a wrong password) raises a `RuntimeError` whose message is
  `Redis error: ` followed by Redis's own message. If Redis is down, connecting raises (for example
  `Errno::ECONNREFUSED`), so a cache outage becomes a page error unless you rescue it.

Need a raw Redis command? Call `store.command("PING")` or `store.command("PUBLISH", "events", payload)` directly:

```ruby
store = Lyn::Cache::RedisStore.new(prefix: "myapp:")
store.command("PING")                     # => "PONG"
store.command("PUBLISH", "events", "{}")  # => number of subscribers that got it, e.g. 0
```

`command` does not add the prefix; you pass the exact key names.

## Use case: cache an expensive query and invalidate it on save

The [database guide](database.md#use-case-a-paginated-list-of-posts) builds a `/posts` page that runs
two queries on every visit. Let's cache them, and make sure a new post shows up right away.

The simple way to invalidate is `forget`: after saving a post, forget `"posts:page:1"`. But there are many
pages (`page:1`, `page:2`, ...) and the count. Forgetting each one is easy to get wrong.

A more reliable trick is a **version key**. Put a version number in every cache key
(`"posts:v3:page:1"`). When a post changes, add 1 to the version. All old keys stop being used at once,
and the next visit fills new ones. The old entries simply expire through their TTL.

Add this to the `Post` model from the database guide:

```ruby
# app/models/post.rb (add inside class Post)
  def self.cache_version
    Lyn::Cache.get("posts:version") || 0
  end

  def self.cached_page(page)
    Lyn::Cache.remember("posts:v#{cache_version}:page:#{page.to_i}", ttl: 600) do
      published_page(page)
    end
  end

  def self.cached_count
    Lyn::Cache.remember("posts:v#{cache_version}:count", ttl: 600) { published_count }
  end

  # Every write bumps the version, so all old "posts:v…" keys stop being read
  def self.expire_cache!
    Lyn::Cache.increment("posts:version")
  end

  def self.create(attrs)
    super.tap { expire_cache! }
  end

  def self.update_by_id(id, attrs)
    super.tap { expire_cache! }
  end

  def self.destroy(id)
    super.tap { expire_cache! }
  end
```

How it works:

- `create`, `update_by_id` and `destroy` are the model's own methods. Redefining them and calling
  `super` keeps their behaviour (including live notifications) and adds `expire_cache!` afterwards.
  `tap` returns the original result, so callers see no difference.
- `ttl: 600` is a safety net: even if some write forgets to bump the version, the cache is at most
  10 minutes old.

Now use the cached methods in the page. In `ui/pages/posts.lynr`, change the first lines of `PostList`:

```ruby
# ui/pages/posts.lynr
def PostList(page:)
  page = [page.to_i, 1].max
  posts = Post.cached_page(page)
  total_pages = (Post.cached_count + Post::PER_PAGE - 1) / Post::PER_PAGE

  return (
    <section class="card">
      <h1>Posts</h1>
      <ul>
        {posts.map { |post|
          <li key={post["id"]}>
            <a href={"/posts/#{post["id"]}"}>{post["title"]}</a> by {post["author"]}
          </li>
        }}
      </ul>
      <nav>
        {page > 1 ? <a href={"/posts/page/#{page - 1}"}>Newer</a> : nil}
        <span> Page {page} of {total_pages} </span>
        {page < total_pages ? <a href={"/posts/page/#{page + 1}"}>Older</a> : nil}
      </nav>
    </section>
  )
end

def Posts
  Page.title("Posts")
  return <PostList page={1} />
end

route "/posts/page/:page"
def PostsPage(page:)
  Page.title("Posts, page #{page}")
  return <PostList page={page} />
end
```

See it work (25 seeded posts):

```ruby
# script/try_cache_invalidation.rb
require "lyn_rails"
require_relative "../bootstrap"

def newest_titles = Post.cached_page(1).first(3).map { |post| post["title"] }

p newest_titles                                   # miss: runs the query, stores the result
p newest_titles                                   # hit: same answer, no query

# A write that bypasses the model: the cache doesn't know
Lyn::Db.table("posts").insert(title: "Sneaky insert", status: "published", author: "ada")
p newest_titles                                   # stale!

# A write through the model bumps the version
Post.publish!(title: "Through the model", body: "", author: "ada")
p Post.cache_version
p newest_titles                                   # fresh again
p Post.cached_count
```

```text
["Post number 25", "Post number 24", "Post number 23"]
["Post number 25", "Post number 24", "Post number 23"]
["Post number 25", "Post number 24", "Post number 23"]
1
["Through the model", "Sneaky insert", "Post number 25"]
27
```

The third line is the classic caching bug: the data changed, but the cache didn't hear about it. Send
every write through the model (or call `Post.expire_cache!` yourself after other writes).

> With the memory store and several server processes, each process has its own `posts:version`.
> Bumping it in one process leaves the others stale until their TTL runs out. Use the file store (one
> machine) or Redis (several machines) when you run more than one process.

## Use case: a page-view counter

`increment` is made for counters: it adds 1 and returns the new total in one call.

```ruby
# ui/pages/post_show.lynr
route "/posts/:id"
def PostShow(id:)
  post = Post.find(id.to_i)
  if post.nil?
    Page.status(404)
    return <section class="card"><h1>Post not found</h1></section>
  end

  # +1 every time this page is rendered; returns the new total
  views = Cache.increment("views:post:#{post["id"]}")

  Page.title(post["title"])
  return (
    <article class="card">
      <h1>{post["title"]}</h1>
      <p>{post["body"]}</p>
      <p><small>by {post["author"]} · {views} views</small></p>
    </article>
  )
end
```

Loading `/posts/7` three times, then a post that doesn't exist:

```text
200 <article class="card"><h1>Post number 7</h1><p>Body of post 7</p><p><small>by ada · 1 views</small></p></article>
200 <article class="card"><h1>Post number 7</h1><p>Body of post 7</p><p><small>by ada · 2 views</small></p></article>
200 <article class="card"><h1>Post number 7</h1><p>Body of post 7</p><p><small>by ada · 3 views</small></p></article>
404 <main><section class="card"><h1>Post not found</h1></section></main>
```

Notes:

- `Cache` inside a `.lynr` file is short for `Lyn::Cache`.
- There's no TTL, so the count keeps growing. With the memory store it resets when the app restarts.
  A cache is a fine place for "roughly how popular is this"; if the number must never be lost (billing,
  reports), store it in the database.
- Every render counts, including your own reloads and bots.

## Use case: a rate counter

A **rate limit** stops one visitor from calling something too often, for example a contact form. The
idea: count calls per visitor per minute, and refuse when the count is too high.

Put the minute in the key. Each minute gets a fresh counter, and the TTL cleans up old ones:

```ruby
# ui/api/contact.lynr
route "/api/contact", method: "POST"
def send_contact(req, message)
  # One counter per visitor IP per minute: "rate:contact:203.0.113.7:29956587"
  window = Time.now.to_i / 60
  key = "rate:contact:#{req.remote_ip}:#{window}"
  count = Cache.increment(key, 1, ttl: 60)
  raise Lyn::RateLimitError.new("Too many messages, try again in a minute", retry_after: 60) if count > 3

  clean = validate({ message: message }, message: "required|max:2000")
  { "ok" => true, "received" => clean["message"].length, "sent_this_minute" => count }
end
```

Posting `{"message": "Hello!"}` five times in the same minute:

```text
200 {"ok":true,"received":6,"sent_this_minute":1}
200 {"ok":true,"received":6,"sent_this_minute":2}
200 {"ok":true,"received":6,"sent_this_minute":3}
429 {"ok":false,"error":"Too many messages, try again in a minute","data":{"retry_after":60}}
429 {"ok":false,"error":"Too many messages, try again in a minute","data":{"retry_after":60}}
```

How it works:

- `req` is the request; `message` comes from the JSON body (see [endpoints](endpoints.md)).
- `Time.now.to_i / 60` is the number of whole minutes since 1970, so it changes once a minute.
- Why not one key `"rate:contact:IP"` with `ttl: 60`? Because `ttl:` restarts on every `increment`. A
  visitor who keeps sending would keep the counter alive forever and stay blocked.
- `Lyn::RateLimitError` becomes an HTTP 429 response.
- With the memory store, each server process counts separately. Use the file store (one machine) or Redis to share counts.

For the common case you don't need to write this yourself: the `rate_limit max: 30, per: 60`
annotation does it for any endpoint or server function (see [auth & middleware](auth-and-middleware.md)).
The hand-written version is useful when the rule is unusual: per user instead of per IP, or counting
only failed logins.

## Common mistakes

- **Forgetting invalidation.** You cache the list, a user adds a post, and it doesn't show up. Decide
  *when* each cached value must change and clear it there (or use a version key), and always set a TTL
  as a safety net.
- **Writing around the model.** A `Lyn::Db.table("posts").insert(...)` skips `expire_cache!`, so the
  cache stays stale.
- **Caching per-user data under a shared key.** `"dashboard"` cached for Ada is then shown to Grace.
  Put the user id in the key: `"dashboard:user:#{user_id}"`.
- **Expecting symbol keys back.** The file and Redis stores return JSON-shaped data: `{ "users" => 420 }`.
- **Changing a value you got from the memory store.** It changes the cached copy too.
- **Caching `nil`.** `remember` doesn't store it, so the block runs every time.
- **One process's memory cache in a multi-process server.** `forget` and version bumps don't reach the
  other processes.
- **Calling `Lyn::Cache.flush` with `RedisStore`.** It isn't implemented and raises `NoMethodError`.

## Next steps

- [Database](database.md): the `Post` model, migrations and the query builder used here.
- [Uploads & storage](uploads-and-storage.md): files, avatars and signed URLs (which you can also cache).
- [Auth & middleware](auth-and-middleware.md): the built-in `rate_limit` annotation.
- [Endpoints](endpoints.md): `route`, `validate()` and error responses.
- [Concepts](concepts.md): the glossary.
