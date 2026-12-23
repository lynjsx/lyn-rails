# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "tmpdir"
require "fileutils"
require "open3"
require "rbconfig"
require "net/http"
require "socket"
require "timeout"
require_relative "../../lib/lyn_ruby"

# An app in a folder of its own, asked through Http::App as `lynr serve` runs it (hot: true), with a clean process
# state before and after each test. For the tests of the Studio, the Admin Console and the project files.
module ParityApp
  ENV_KEYS = (%w[RACK_ENV RAILS_ENV APP_ENV LYN_ENV LYN_APP_SECRET LYN_SERVICE_SECRET LYN_STUDIO_HOSTS LYN_QUEUE_URL
                 LYN_ADMIN_PASSWORD LYN_ADMIN_PASSWORD_HASH LYN_ADMIN_USER LYN_ADMIN_EMAIL LYN_ADMIN_HOSTS
                 DATABASE_URL DB_FILE LYN_SPLIT_ROLE LYN_UI_REGISTRY]).freeze
  HOST = "127.0.0.1:4567"
  INDEX = "def Index\n  <p>Home</p>\nend\n"
  LYNR = File.expand_path("../../exe/lynr", __dir__)

  def setup
    super
    @saved_env = ENV.to_h
    ENV_KEYS.each { |k| ENV.delete(k) }
    reset_lyn!
    @dir = File.realpath(Dir.mktmpdir("lyn-parity"))
  end

  def teardown
    reset_lyn!
    ENV.replace(@saved_env)
    [@dir, *Dir.glob("**/", base: @dir).map { |d| File.join(@dir, d) }].each { |d| File.chmod(0o755, d) unless File.writable?(d) } if File.exist?(@dir)
    FileUtils.rm_rf(@dir)
    super
  end

  def reset_lyn!
    Lyn.reset!
    Lyn::Db.reset!
    Lyn::Queue.reset!
    Lyn::Cache.reset!
    Lyn::Auth.reset!
    Lyn::Auth.secret = nil # (one that another test set, or the environment's of then)
    Lyn::UiRemote.reset!
    Lyn::Env.reset_loaded!
    Lyn::AdminPanel.reset_rate_limits!
  end

  def write(rel, content, dir: @dir)
    path = File.join(dir, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, content)
    path
  end

  def read(rel, dir: @dir)
    File.read(File.join(dir, rel), encoding: "UTF-8")
  end

  # files: { "ui/pages/index.lynr" => source }; config: the keys of lyn.json
  def make_app(files = {}, config = {}, hot: true, admin: nil)
    write("lyn.json", JSON.generate({ "sources" => ["ui"], "pages" => "ui/pages" }.merge(config))) unless config.nil?
    { "ui/pages/index.lynr" => INDEX }.merge(files).each { |rel, src| write(rel, src) unless src.nil? }
    app = Lyn::Http::App.from_config(@dir, hot: hot)
    app.admin(**admin) if admin
    app
  end

  def users_table!(rows = nil)
    Lyn::Db.connect(File.join(@dir, "storage-test.sqlite3")) unless Lyn::Db.connected?
    Lyn::Db.connection.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, role TEXT, password_hash TEXT)")
    rows ||= [{ "name" => "Maya", "email" => "maya@example.com", "role" => "admin" },
              { "name" => "Bob", "email" => "bob@example.com", "role" => "member" }]
    rows.each { |r| Lyn::Db.table("users").insert({ "password_hash" => password_hash }.merge(r)) }
  end

  # (one slow hash for the whole run)
  def password_hash
    ParityApp.password_hash
  end

  def self.password_hash
    @password_hash ||= Lyn::Auth.hash_password("s3cret-pass")
  end

  def request(method, path, headers: {}, body: "", ip: "127.0.0.1", host: HOST)
    h = host.nil? ? {} : { "Host" => host }
    Lyn::Http::Request.build(method: method, path: path, headers: h.merge(headers), body: body, remote_addr: ip)
  end

  # A Studio action as the page asks for it. Returns [status, parsed body]
  def studio(app, action, body = nil, headers: {}, **opts)
    h = { "X-Lyn-Studio" => "1", "Content-Type" => "application/json" }.merge(headers)
    raw = body.nil? || body.is_a?(String) ? body.to_s : JSON.generate(body)
    res = app.handle(request(body.nil? ? "GET" : "POST", "/_lyn/studio/api/#{action}", headers: h, body: raw, **opts))
    [res.status, parse(res)]
  end

  # An Admin API call as the page makes it. Returns the response
  def admin(app, method, path, body = nil, headers: {}, cookie: nil, **opts)
    h = { "X-Lyn-Admin" => "1", "Content-Type" => "application/json" }
    h["Cookie"] = cookie if cookie
    raw = body.nil? || body.is_a?(String) ? body.to_s : JSON.generate(body)
    app.handle(request(method, "/_lyn/admin#{path}", headers: h.merge(headers), body: raw, **opts))
  end

  def parse(res)
    JSON.parse(res.body_string)
  rescue JSON::ParserError
    res.body_string
  end

  def cookie_of(res)
    res.headers["set-cookie"].to_s[/\A[^;]+/]
  end

  def run_lynr(*args, dir: @dir, env: {}, stdin: "")
    Open3.capture3(env, RbConfig.ruby, LYNR, *args, chdir: dir, stdin_data: stdin)
  end

  def free_port = TCPServer.open("127.0.0.1", 0) { |s| s.addr[1] }

  # `lynr serve` on dir, in a process of its own; the block gets a caller, call.(path, headers, body = nil) => the
  # Net::HTTP response, what the server has printed, its port and its process id
  def serve(dir, *options, env: {})
    port = free_port
    log = File.join(@dir, "server-#{port}.log")
    pid = Process.spawn(env, RbConfig.ruby, LYNR, "serve", dir, "--port=#{port}", *options, chdir: @dir, out: [log, "a"], err: [log, "a"])
    Timeout.timeout(20) do
      TCPSocket.new("127.0.0.1", port).close
    rescue Errno::ECONNREFUSED
      flunk File.read(log) if Process.wait(pid, Process::WNOHANG)
      sleep 0.05
      retry
    end
    yield(lambda do |path, headers = {}, body = nil|
      Net::HTTP.start("127.0.0.1", port, read_timeout: 20) do |http|
        req = (body ? Net::HTTP::Post : Net::HTTP::Get).new(path, headers)
        req.body = body
        http.request(req)
      end
    end, -> { File.read(log) }, port, pid)
  ensure
    if pid
      Process.kill("TERM", pid) rescue nil
      Process.wait(pid) rescue nil
    end
  end
end
