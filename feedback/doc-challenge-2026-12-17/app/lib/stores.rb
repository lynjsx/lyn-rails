require "securerandom"

# Shared in-memory stores (thread-safe)
module BoardStore
  @mutex = Mutex.new
  @items = []
  @next_id = 1
  class << self
    def all
      @mutex.synchronize { @items.map(&:dup) }
    end

    def add(text)
      @mutex.synchronize do
        @items << { "id" => @next_id, "text" => text, "votes" => 0 }
        @next_id += 1
      end
      all
    end

    def vote(id)
      @mutex.synchronize do
        it = @items.find { |x| x["id"] == id }
        it["votes"] += 1 if it
      end
      all
    end

    def reset!
      @mutex.synchronize { @items = []; @next_id = 1 }
    end
  end
end

module CounterStore
  @mutex = Mutex.new
  @n = 0
  def self.incr
    @mutex.synchronize { @n += 1 }
  end

  def self.value
    @mutex.synchronize { @n }
  end
end

# Wizard state, keyed by an opaque id stored in a signed cookie
module WizardStore
  @mutex = Mutex.new
  @data = {}
  def self.get(id)
    @mutex.synchronize { (@data[id] || {}).dup }
  end

  def self.merge(id, hash)
    @mutex.synchronize { @data[id] = (@data[id] || {}).merge(hash) }
  end

  def self.clear(id)
    @mutex.synchronize { @data.delete(id) }
  end
end

module AppSession
  COOKIE = "lyn_session"
  TTL = 3600

  def self.sign_in(req, user, to: "/secret")
    token = Lyn::Auth.encode_session({ "id" => user["id"], "role" => user["role"], "name" => user["name"] }, ttl: TTL)
    Lyn::Http::Response.redirect(to, headers: { "set-cookie" => cookie(req, token, TTL) })
  end

  def self.sign_out(req, to: "/")
    Lyn::Http::Response.redirect(to, headers: { "set-cookie" => cookie(req, "", 0) })
  end

  def self.cookie(req, value, max_age)
    secure = req.https? ? "; Secure" : ""
    "#{COOKIE}=#{value}; Path=/; HttpOnly; SameSite=Lax; Max-Age=#{max_age}#{secure}"
  end

  USERS = [
    { "id" => 1, "name" => "Ada", "email" => "ada@example.com", "role" => "admin",
      "password_hash" => Lyn::Auth.hash_password("correct-horse-battery") },
    { "id" => 2, "name" => "Bob <b>", "email" => "bob@example.com", "role" => "member",
      "password_hash" => Lyn::Auth.hash_password("member-password-1") }
  ].freeze
end
