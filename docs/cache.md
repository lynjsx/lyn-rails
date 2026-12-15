# Cache & Zero-Dep Redis Driver

`Lyn::Cache` provides a unified caching API across **MemoryStore**, **FileStore**, and a **pure-Ruby TCP RESP2 `RedisStore`**—with zero `redis` gem dependency.

## Basic Operations

```ruby
# Store for 5 minutes (300 seconds)
Lyn::Cache.put("stats:home", { users: 420 }, ttl: 300)

# Fetch
stats = Lyn::Cache.get("stats:home")

# Cache-aside `remember`
posts = Lyn::Cache.remember("posts:latest", ttl: 60) do
  Lyn::Db.table("posts").order_by("id", :desc).limit(10).get
end

# Atomic counters (great for custom rate limits or metrics)
hits = Lyn::Cache.increment("hits:/pricing", 1, ttl: 3600)

# Invalidate
Lyn::Cache.forget("stats:home")
Lyn::Cache.flush
```

## Choosing a Cache Driver

### 1. In-Memory Store (Default)

Thread-safe per-process store with automatic TTL expiration:

```ruby
Lyn::Cache.use(Lyn::Cache::MemoryStore.new)
```

### 2. File Store (Multi-Process Safe on One Host)

Persists JSON cache entries with SHA-1 filenames:

```ruby
Lyn::Cache.use(Lyn::Cache::FileStore.new("tmp/lyn-cache"))
```

### 3. Pure-Ruby RESP2 Redis Store (Zero Gem Deps)

Connect directly to Redis, Valkey, or KeyDB over `TCPSocket`:

```ruby
Lyn::Cache.use(Lyn::Cache::RedisStore.new(
  host:     Lyn::Env.get("REDIS_HOST", "127.0.0.1"),
  port:     Lyn::Env.int("REDIS_PORT", 6379),
  password: Lyn::Env.get("REDIS_PASSWORD"),
  prefix:   "myapp:"
))
```

Need a raw Redis command? Call `store.command("PING")` or `store.command("PUBLISH", "events", payload)` directly!
