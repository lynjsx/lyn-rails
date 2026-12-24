# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "tmpdir"
require "fileutils"
require "rbconfig"
require "socket"
require "timeout"
require_relative "../../lib/lyn_ruby"

# An app in a folder of its own, as `lynr serve` runs it in development, for the tests of who may use Lyn Studio and
# the Admin Console there. What an app asks for is sent as a visitor would: every header and address can be chosen.
module DevApp
  ENV_KEYS = %w[RACK_ENV RAILS_ENV APP_ENV LYN_ENV LYN_APP_SECRET LYN_ADMIN_PASSWORD LYN_ADMIN_PASSWORD_HASH LYN_ADMIN_USER
                LYN_ADMIN_EMAIL LYN_ADMIN_HOSTS DATABASE_URL LYN_SPLIT_ROLE].freeze
  LYNR = File.expand_path("../../exe/lynr", __dir__)
  LAN = Socket.ip_address_list.find { |a| a.ipv4? && !a.ipv4_loopback? }&.ip_address

  def setup
    super
    @saved_env = ENV.to_h
    ENV_KEYS.each { |k| ENV.delete(k) }
    reset_lyn!
    @dir = File.realpath(Dir.mktmpdir("lyn-dev"))
  end

  def teardown
    reset_lyn!
    ENV.replace(@saved_env)
    FileUtils.rm_rf(@dir)
    super
  end

  def reset_lyn!
    Lyn.reset!
    Lyn::Db.reset!
    Lyn::Auth.secret = nil
    Lyn::Env.reset_loaded!
    Lyn::AdminPanel.reset_rate_limits!
  end

  def write(rel, content)
    path = File.join(@dir, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, content)
    path
  end

  # files: { "ui/pages/index.lynr" => source }; admin: the arguments of app.admin
  def make_app(files = {}, config = {}, hot: true, admin: nil)
    write("lyn.json", JSON.generate({ "sources" => ["ui"], "pages" => "ui/pages" }.merge(config)))
    { "ui/pages/index.lynr" => "def Index\n  <p>Home</p>\nend\n" }.merge(files).each { |rel, source| write(rel, source) }
    app = Lyn::Http::App.from_config(@dir, hot: hot)
    app.admin(**admin) if admin
    app
  end

  # Maya (1) is an administrator, Bob (2) isn't
  def users_table!
    Lyn::Db.connect(File.join(@dir, "test.sqlite3"))
    Lyn::Db.connection.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, role TEXT, password_hash TEXT)")
    [["Maya", "admin"], ["Bob", "member"]].each do |name, role|
      Lyn::Db.table("users").insert("name" => name, "email" => "#{name.downcase}@example.com", "role" => role, "password_hash" => DevApp.password_hash)
    end
  end

  # (one slow hash for the whole run)
  def self.password_hash = @password_hash ||= Lyn::Auth.hash_password("s3cret-pass")

  def ask(app, method, path, headers, body = "", ip: "127.0.0.1")
    app.handle(Lyn::Http::Request.build(method: method, path: path, headers: headers, body: body, remote_addr: ip))
  end

  # An Admin API call as the page makes it
  def admin(app, method, path, body = nil, headers: {}, cookie: nil, host: "localhost:8080", **opts)
    sent = { "Host" => host, "X-Lyn-Admin" => "1", "Content-Type" => "application/json" }
    sent["Cookie"] = cookie if cookie
    ask(app, method, "/_lyn/admin#{path}", sent.merge(headers), body.nil? || body.is_a?(String) ? body.to_s : JSON.generate(body), **opts)
  end

  def parse(res) = JSON.parse(res.body_string)

  def cookie_of(res) = res.headers["set-cookie"].to_s[/\A[^;]+/]

  # `lynr serve` on the app's folder, in a process of its own; the block gets its port
  def serve(*options, env: {})
    port = TCPServer.open("127.0.0.1", 0) { |s| s.addr[1] }
    log = File.join(@dir, "server.log")
    pid = Process.spawn(env, RbConfig.ruby, LYNR, "serve", @dir, "--port=#{port}", *options, chdir: @dir, out: [log, "a"], err: [log, "a"])
    Timeout.timeout(30) do
      TCPSocket.new("127.0.0.1", port).close
    rescue Errno::ECONNREFUSED
      flunk File.read(log) if Process.wait(pid, Process::WNOHANG)
      sleep 0.05
      retry
    end
    yield port
  ensure
    if pid
      Process.kill("TERM", pid) rescue nil
      Process.wait(pid) rescue nil
    end
  end

  # Sends the lines of a request over a socket of its own. Returns [status, body, cookie]; with reset, nothing: the
  # connection is reset before the server can answer
  def raw(port, *lines, body: nil, to: "127.0.0.1", reset: false)
    lines += ["Content-Type: application/json", "Content-Length: #{body.bytesize}"] if body
    sock = TCPSocket.new(to, port)
    sock.timeout = 10 # (an open hot-reload stream never ends: a failure, not a test that hangs)
    sock.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
    sock.write("#{lines.join("\r\n")}\r\n\r\n#{body}")
    return reset!(sock) if reset
    answer = sock.read
    [answer[%r{\AHTTP/1\.1 (\d+)}, 1].to_i, answer.split("\r\n\r\n", 2)[1], answer[/^set-cookie: ([^;\r]+)/i, 1]]
  ensure
    sock&.close
  end

  def reset!(sock)
    sock.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack("ii"))
    sock.close
    nil
  end
end
