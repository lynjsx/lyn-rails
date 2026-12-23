# frozen_string_literal: true

require_relative "support/parity_app"

# A request that asks nothing of the database, the session or the permissions sends no query and opens no connection
class UnneededWorkTest < Minitest::Test
  include ParityApp

  FILES = {
    "ui/pages/plain.lynr" => "def Plain\n  return <p>Plain</p>\nend\n",
    "ui/pages/counter.lynr" => "def double(n)\n  n.to_i * 2\nend\ndef Counter\n  n = state(0)\n  return <button onClick={-> { n = double(n) }}>{n}</button>\nend\n",
    "ui/pages/gated.lynr" => "def Gated\n  n = state(0)\n  return <div><button onClick={-> { n += 1 }}>{n}</button>{n > 0 ? <b permission=\"tasks.edit\">Edit</b> : nil}</div>\nend\n",
    "ui/pages/asks.lynr" => "def Asks\n  n = state(0)\n  return <button onClick={-> { n += 1 }}>{n > 0 && is_allowed(\"tasks.edit\") ? \"may\" : \"may not\"}</button>\nend\n",
    "ui/pages/on_server.lynr" => "def OnServer\n  return <p>{is_allowed(\"tasks.edit\") ? \"may\" : \"may not\"}</p>\nend\n",
    "ui/pages/part.lynr" => "def Part\n  open = state(false)\n  return <div><button onClick={-> { open = true }}>x</button>{open ? <Inner /> : nil}</div>\nend\n",
    "ui/inner.lynr" => "def Inner\n  return <i permission=\"tasks.edit\">inner</i>\nend\n",
    "ui/x.lynr" => "route \"/api/x\"\ndef x\n  { ok: true }\nend\n"
  }.freeze

  def setup
    super
    @user = nil
    @app = make_app(FILES)
    @app.project.config.auth_resolver = ->(_req) { @user }
    @file = File.join(@dir, "app.sqlite")
  end

  # [status, whether the database was opened, the page's list of permissions]
  def answer(path, body: nil)
    opened = false
    Lyn::Db.reset!
    Lyn::Db.register { (opened = true) && Lyn::Db::Connection.new(path: @file) }
    Lyn::Permissions.clear_cache!
    res = @app.handle(request(body ? "POST" : "GET", path, headers: body ? { "Content-Type" => "application/json", "X-Lyn-Rpc" => "1" } : {}, body: body.to_s))
    list = res.body_string[/<meta name="lyn-permissions" content="([^"]*)">/, 1]
    [res.status, opened, list && CGI.unescapeHTML(list)]
  end

  def test_the_database_is_opened_only_for_a_page_that_asks
    %w[/plain /counter /api/x].each { |path| assert_equal [200, false, nil], answer(path), path }
    assert_equal [200, false, nil], answer("/_lyn/rpc", body: '{"fn":"double","args":[4]}')
    refute_path_exists @file
    assert_equal [200, true, nil], answer("/gated"), "it looks for the tables of roles: there are none"

    role = Lyn::Permissions.create_role("Editor", permissions: ["tasks.edit"])
    Lyn::Permissions.create_user_group("Editors", role_ids: [role["id"]], member_ids: ["7"])
    assert_equal [200, true, "[]"], answer("/gated"), "a visitor may nothing"
    @user = { "id" => 7 }
    %w[/gated /asks /part].each { |path| assert_equal [200, true, '["tasks.edit"]'], answer(path), path }
    %w[/plain /counter].each { |path| assert_equal [200, false, nil], answer(path), "#{path}, with roles and somebody signed in" }
    assert_equal [200, true, nil], answer("/on-server"), "what the server alone asks stays on the server"
  end

  # The account of a session is read with each request, as it may be gone or changed, but the table isn't looked for first
  def test_a_session_takes_one_query
    @app.project.config.auth_resolver = nil
    db = Lyn::Db.connect(@file)
    db.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)")
    db.table("users").insert("name" => "Ada")
    token = Lyn::Auth.issue_token({ "id" => 1, "name" => "Ada" })
    ask = lambda do
      Thread.current[:lyn_sql_log] = log = []
      found = Lyn::Auth.user_from_request(request("GET", "/", headers: { "Authorization" => "Bearer #{token}" }))
      [found && found["name"], log.map { |q| q["sql"][/\A\w+ .*?FROM \S+/] }]
    ensure
      Thread.current[:lyn_sql_log] = nil
    end
    assert_equal ["Ada", ['SELECT * FROM "users"']], ask.call
    db.execute("DROP TABLE users")
    assert_nil ask.call.first, "a table that is gone: nobody"
    db.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)")
    db.define_singleton_method(:query) { |sql, params = []| sql.include?('FROM "users"') ? raise(Lyn::Db::Error, "disk I/O error") : super(sql, params) }
    assert_raises(Lyn::Db::Error, "not signed out by a fault of the disk") { ask.call }
  end

  # In production the disk is asked one thing for a page: whether public/ has a file of that address
  def test_what_a_page_looks_up_on_the_disk
    FileUtils.mkdir_p(File.join(@dir, "public"))
    File.write(File.join(@dir, "public/a.txt"), "a")
    ENV["LYN_ENV"] = "production"
    ENV["LYN_APP_SECRET"] = "s" * 40
    app = Lyn::Http::App.from_config(@dir)
    { "/plain" => 1, "/counter" => 1, "/api/x" => 1 }.each do |path, expected|
      app.handle(request("GET", path))
      asked = []
      look = TracePoint.new(:c_call) do |t|
        asked << t.method_id if [File, Dir, IO, FileTest].any? { |c| t.self.equal?(c) } && !%i[expand_path basename extname dirname join split].include?(t.method_id)
      end
      look.enable(target_thread: Thread.current) { assert_equal 200, app.handle(request("GET", path)).status }
      assert_equal expected, asked.length, "#{path}: #{asked}"
    end
    assert_equal "a", app.handle(request("GET", "/a.txt")).body_string
  end
end
