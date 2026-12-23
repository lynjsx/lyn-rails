# frozen_string_literal: true

require "json"
require "socket"
require "digest"
require "fileutils"
require "securerandom"

module Lyn
  # Zero-dependency Cache with MemoryStore, FileStore, and a pure-Ruby RESP RedisStore.
  module Cache
    class MemoryStore
      def initialize
        @data = {}
        @mutex = Mutex.new
      end

      def get(key)
        @mutex.synchronize do
          entry = @data[key.to_s]
          return nil unless entry
          if entry[:expires_at] && Time.now.to_f > entry[:expires_at]
            @data.delete(key.to_s)
            return nil
          end
          entry[:value]
        end
      end

      def put(key, value, ttl: nil)
        @mutex.synchronize do
          exp = ttl ? Time.now.to_f + ttl.to_f : nil
          @data[key.to_s] = { value: value, expires_at: exp }
          value
        end
      end

      def remember(key, ttl: nil)
        val = get(key)
        return val unless val.nil?
        put(key, yield, ttl: ttl)
      end

      # Stores value only if key has none, as one step: true when it was stored, false when key was taken. What
      # "only once" checks (a nonce, a lock) need: get then put would let two callers both see nothing.
      def add(key, value, ttl: nil)
        @mutex.synchronize do
          entry = @data[key.to_s]
          return false if entry && !(entry[:expires_at] && Time.now.to_f > entry[:expires_at])
          @data[key.to_s] = { value: value, expires_at: ttl ? Time.now.to_f + ttl.to_f : nil }
          true
        end
      end

      def increment(key, by = 1, ttl: nil)
        @mutex.synchronize do
          cur = (@data[key.to_s]&.dig(:value) || 0).to_i + by.to_i
          exp = ttl ? Time.now.to_f + ttl.to_f : @data[key.to_s]&.dig(:expires_at)
          @data[key.to_s] = { value: cur, expires_at: exp }
          cur
        end
      end

      def forget(key)
        @mutex.synchronize { @data.delete(key.to_s) }
        true
      end

      def flush
        @mutex.synchronize { @data.clear }
        true
      end

      # The keys (never the values): [{"key", "bytes", "expiresAt"}], up to limit (Lyn Studio's Cache view)
      def entries(limit = 200)
        now = Time.now.to_f
        @mutex.synchronize do
          @data.each_with_object([]) do |(key, entry), out|
            next if entry[:expires_at] && now > entry[:expires_at]
            break out if out.length >= limit
            out << { "key" => key, "bytes" => Cache.size_of(entry[:value]), "expiresAt" => entry[:expires_at]&.to_i }
          end
        end
      end
    end

    class FileStore
      # Cached values can be anything an app keeps (sessions, tokens, revoked token ids): the folder is the
      # owner's only (0700) and each file 0600
      def initialize(dir)
        @dir = dir.to_s
        FileUtils.mkdir_p(@dir, mode: 0o700)
        @prune_at = 0
        @prune_mutex = Mutex.new
      end

      def get(key)
        get!(key)
      rescue StandardError
        nil
      end

      # As get, but a value that is there and can't be read (another user's file, too many open files, a damaged disk) is
      # an error, not "none": for what lets somebody in when there is none, such as the list of revoked tokens
      def get!(key)
        payload = JSON.parse(File.read(file_for(key), encoding: "UTF-8"))
        raise "The cache's file for #{key} is damaged" unless payload.is_a?(Hash) && payload.key?("value")
        # (prune deletes the file: deleting it here could take a value another process stores at this moment)
        return nil if payload["expires_at"] && Time.now.to_f > payload["expires_at"].to_f
        payload["value"]
      rescue Errno::ENOENT
        nil
      end

      def put(key, value, ttl: nil)
        with_lock { write_entry(key, value, ttl) }
        prune
        value
      end

      # As MemoryStore#add; the lock makes it one step across processes too
      def add(key, value, ttl: nil)
        added = with_lock { get(key).nil? && (write_entry(key, value, ttl) || true) }
        prune
        added
      end

      def remember(key, ttl: nil)
        val = get(key)
        return val unless val.nil?
        put(key, yield, ttl: ttl)
      end

      def increment(key, by = 1, ttl: nil)
        count = with_lock { (get(key).to_i + by.to_i).tap { |n| write_entry(key, n, ttl) } }
        prune
        count
      end

      def forget(key)
        p = file_for(key)
        File.delete(p) if File.file?(p)
        true
      end

      def flush
        Dir.glob("*.cache", base: @dir).each { |f| File.delete(File.join(@dir, f)) rescue nil }
        true
      end

      # As MemoryStore#entries. A file names its key from this version on; older ones are left out.
      def entries(limit = 200)
        now = Time.now.to_f
        Dir.glob("*.cache", base: @dir).sort.map { |f| File.join(@dir, f) }.each_with_object([]) do |path, out|
          break out if out.length >= limit
          begin
            data = JSON.parse(File.read(path, encoding: "UTF-8"))
          rescue StandardError
            next
          end
          next unless data.is_a?(Hash) && data["key"].is_a?(String)
          next if data["expires_at"] && now > data["expires_at"].to_f
          out << { "key" => data["key"], "bytes" => File.size(path), "expiresAt" => data["expires_at"]&.to_i }
        end
      end

      private

      def write_entry(key, value, ttl)
        exp = ttl ? Time.now.to_f + ttl.to_f : nil
        path = file_for(key)
        # Written next to it, then renamed over it: a reader in another process sees the old value or the new one,
        # never a half-written file (which would read as "not there", so a revoked token would pass)
        tmp = "#{path}.#{Process.pid}.#{SecureRandom.hex(4)}.tmp"
        begin
          File.open(tmp, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |f|
            # (expires_at last: expired_file? reads it from the end)
            f.write(JSON.generate({ "key" => key.to_s, "value" => value, "expires_at" => exp }))
          end
          File.rename(tmp, path)
        rescue StandardError
          File.delete(tmp) rescue nil
          raise
        end
      end

      # Seconds between two looks for expired files, and how many files one look reads (a look that had to leave some
      # is followed by another soon)
      PRUNE_EVERY = 60
      PRUNE_MAX = 5_000

      # Deletes expired entries. Keys that are written once and never read again (a rate-limit count for each client
      # and minute) would otherwise fill the disk.
      def prune
        files = @prune_mutex.synchronize do
          return if Time.now.to_f < @prune_at
          all = Dir.children(@dir).select { |f| f.end_with?(".cache") }
          @prune_at = Time.now.to_f + (all.length > PRUNE_MAX ? 2 : PRUNE_EVERY)
          all.length > PRUNE_MAX ? all.sample(PRUNE_MAX) : all
        end
        files.each do |name|
          path = File.join(@dir, name)
          # Looked at again with the lock held: it may have got a new value in between
          with_lock { File.delete(path) if expired_file?(path) } if expired_file?(path)
        end
      rescue SystemCallError
        nil
      end

      # Reads only the end of the file, where write_entry puts the expiry
      def expired_file?(path)
        tail = File.open(path, "rb") { |f| f.seek(-[f.size, 64].min, IO::SEEK_END) && f.read }
        exp = tail[/"expires_at":(\d+(?:\.\d+)?)\}\z/, 1]
        !exp.nil? && Time.now.to_f > exp.to_f
      rescue SystemCallError
        false
      end

      def with_lock
        File.open(File.join(@dir, ".lock"), File::RDWR | File::CREAT, 0o600) do |f|
          f.flock(File::LOCK_EX)
          yield
        end
      end

      def file_for(key)
        File.join(@dir, "#{Digest::SHA1.hexdigest(key.to_s)}.cache")
      end
    end

    # Pure-Ruby TCP RESP2 client — zero redis gem dependency!
    class RedisStore
      def initialize(host: "127.0.0.1", port: 6379, password: nil, prefix: "lyn:", timeout: 2.0)
        @host = host
        @port = port.to_i
        @password = password
        @prefix = prefix
        @timeout = timeout
      end

      def get(key)
        raw = command("GET", "#{@prefix}#{key}")
        return nil if raw.nil?
        JSON.parse(raw)
      rescue JSON::ParserError
        raw
      end

      def put(key, value, ttl: nil)
        encoded = JSON.generate(value)
        if ttl && ttl.to_i > 0
          command("SETEX", "#{@prefix}#{key}", ttl.to_i.to_s, encoded)
        else
          command("SET", "#{@prefix}#{key}", encoded)
        end
        value
      end

      def remember(key, ttl: nil)
        val = get(key)
        return val unless val.nil?
        put(key, yield, ttl: ttl)
      end

      # As MemoryStore#add (SET ... NX)
      def add(key, value, ttl: nil)
        args = ["SET", "#{@prefix}#{key}", JSON.generate(value), "NX"]
        args.push("EX", ttl.to_i.to_s) if ttl && ttl.to_i > 0
        command(*args) == "OK"
      end

      def increment(key, by = 1, ttl: nil)
        k = "#{@prefix}#{key}"
        res = command("INCRBY", k, by.to_i.to_s).to_i
        command("EXPIRE", k, ttl.to_i.to_s) if ttl && ttl.to_i > 0
        res
      end

      def forget(key)
        command("DEL", "#{@prefix}#{key}")
        true
      end

      # Deletes this store's keys (the ones under its prefix)
      def flush
        each_key { |k| command("DEL", k) }
        true
      end

      # As MemoryStore#entries, for the keys under this store's prefix
      def entries(limit = 200)
        out = []
        each_key do |k|
          break if out.length >= limit
          ttl = command("PTTL", k).to_i
          out << { "key" => k.delete_prefix(@prefix), "bytes" => command("STRLEN", k).to_i,
                   "expiresAt" => ttl.positive? ? ((Time.now.to_f * 1000 + ttl) / 1000).to_i : nil }
        end
        out
      end

      def command(*parts)
        sock = Socket.tcp(@host, @port, connect_timeout: @timeout)
        sock.timeout = @timeout # reads and writes too: a server that stops answering must not hold the request
        begin
          send_resp(sock, ["AUTH", @password]) if @password && !@password.empty?
          read_resp(sock) if @password && !@password.empty?
          send_resp(sock, parts.map(&:to_s))
          read_resp(sock)
        ensure
          sock.close rescue nil
        end
      end

      private

      def each_key
        cursor = "0"
        pattern = "#{@prefix.gsub(/[*?\[\]\\]/) { |c| "\\#{c}" }}*"
        loop do
          cursor, keys = command("SCAN", cursor, "MATCH", pattern, "COUNT", "200")
          Array(keys).each { |k| yield k }
          break if cursor.to_s == "0"
        end
      end

      def send_resp(sock, args)
        buf = +"*#{args.length}\r\n"
        args.each { |a| buf << "$#{a.bytesize}\r\n#{a}\r\n" }
        sock.write(buf)
      end

      # A reply longer than this (or an array with more items, or nested deeper) is refused rather than read
      MAX_REPLY_BYTES = 64 * 1024 * 1024
      MAX_REPLY_ITEMS = 1_000_000
      MAX_REPLY_DEPTH = 8

      def read_resp(sock, depth = 0)
        raise "Redis error: reply nested too deeply" if depth > MAX_REPLY_DEPTH
        line = sock.gets("\r\n", 64 * 1024)
        # (not nil, which is Redis's "there is no such key": a revoked token would pass)
        raise "Redis error: the connection was closed before the answer" unless line
        prefix = line[0]
        body = line[1..].chomp("\r\n")
        case prefix
        when "+" then body
        when "-" then raise "Redis error: #{body}"
        when ":" then body.to_i
        when "$"
          len = body.to_i
          return nil if len < 0
          raise "Redis error: reply too large" if len > MAX_REPLY_BYTES
          data = sock.read(len).to_s
          raise "Redis error: the connection was closed within the answer" if data.bytesize < len
          sock.read(2) # trailing CRLF
          data.force_encoding(Encoding::UTF_8) # (keys and values are written as UTF-8)
        when "*"
          cnt = body.to_i
          return nil if cnt < 0
          raise "Redis error: reply too large" if cnt > MAX_REPLY_ITEMS
          Array.new(cnt) { read_resp(sock, depth + 1) }
        else
          body
        end
      end
    end

    class << self
      def store
        @store ||= MemoryStore.new
      end

      def use(custom_store)
        @store = custom_store
      end

      def get(key) = store.get(key)
      def put(key, val, ttl: nil) = store.put(key, val, ttl: ttl)
      def remember(key, ttl: nil, &block) = store.remember(key, ttl: ttl, &block)
      def increment(key, by = 1, ttl: nil) = store.increment(key, by, ttl: ttl)
      def add(key, val, ttl: nil) = store.add(key, val, ttl: ttl)
      def forget(key) = store.forget(key)
      def flush = store.flush

      # The cached keys (never the values), or nil when the store can't list them
      def entries(limit = 200)
        store.respond_to?(:entries) ? store.entries(limit) : nil
      end

      def listed? = store.respond_to?(:entries)

      def size_of(value)
        JSON.generate(value).bytesize
      rescue StandardError
        value.to_s.bytesize
      end

      # Whether the store is one that other processes of the app may see too (not this process's memory). Rate
      # limits and one-time nonces are counted there, so they hold across processes.
      def shared?
        !store.is_a?(MemoryStore)
      end

      # Counts a hit on key in the shared store and says whether it is within max per `per` seconds, or nil when
      # the store can't say (not shared, or unreachable): the caller's own per-process count still applies.
      def within_limit?(key, max, per)
        return nil unless shared? && store.respond_to?(:increment)
        window = [per.to_i, 1].max
        store.increment("lyn:rl:#{Digest::SHA256.hexdigest(key.to_s)[0, 32]}:#{Time.now.to_i / window}", 1, ttl: window * 2) <= max
      rescue StandardError
        nil
      end
      def reset! = (@store = MemoryStore.new)
    end
  end
end
