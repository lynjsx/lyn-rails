# frozen_string_literal: true

require "json"
require "socket"
require "digest"
require "fileutils"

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
    end

    class FileStore
      # Cached values can be anything an app keeps (sessions, tokens, revoked token ids): the folder is the
      # owner's only (0700) and each file 0600
      def initialize(dir)
        @dir = dir.to_s
        FileUtils.mkdir_p(@dir, mode: 0o700)
      end

      def get(key)
        path = file_for(key)
        return nil unless File.file?(path)
        payload = JSON.parse(File.read(path, encoding: "UTF-8"))
        if payload["expires_at"] && Time.now.to_f > payload["expires_at"].to_f
          File.delete(path) rescue nil
          return nil
        end
        payload["value"]
      rescue StandardError
        nil
      end

      def put(key, value, ttl: nil)
        exp = ttl ? Time.now.to_f + ttl.to_f : nil
        File.open(file_for(key), File::WRONLY | File::CREAT | File::TRUNC, 0o600) do |f|
          f.write(JSON.generate({ "value" => value, "expires_at" => exp }))
        end
        value
      end

      def remember(key, ttl: nil)
        val = get(key)
        return val unless val.nil?
        put(key, yield, ttl: ttl)
      end

      def increment(key, by = 1, ttl: nil)
        cur = get(key).to_i + by.to_i
        put(key, cur, ttl: ttl)
      end

      def forget(key)
        p = file_for(key)
        File.delete(p) if File.file?(p)
        true
      end

      def flush
        Dir.glob(File.join(@dir, "*.cache")).each { |f| File.delete(f) rescue nil }
        true
      end

      private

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

      def command(*parts)
        sock = Socket.tcp(@host, @port, connect_timeout: @timeout)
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

      def send_resp(sock, args)
        buf = +"*#{args.length}\r\n"
        args.each { |a| buf << "$#{a.bytesize}\r\n#{a}\r\n" }
        sock.write(buf)
      end

      def read_resp(sock)
        line = sock.gets("\r\n")
        return nil unless line
        prefix = line[0]
        body = line[1..].chomp("\r\n")
        case prefix
        when "+" then body
        when "-" then raise "Redis error: #{body}"
        when ":" then body.to_i
        when "$"
          len = body.to_i
          return nil if len < 0
          data = sock.read(len)
          sock.read(2) # trailing CRLF
          data
        when "*"
          cnt = body.to_i
          return nil if cnt < 0
          Array.new(cnt) { read_resp(sock) }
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
      def forget(key) = store.forget(key)
      def flush = store.flush
      def reset! = (@store = MemoryStore.new)
    end
  end
end
