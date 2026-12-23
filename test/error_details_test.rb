# frozen_string_literal: true

require "minitest/autorun"
require_relative "support/parity_app"

# Who reads what an error tells: in development the visitor at this computer, and nobody else
class ErrorDetailsTest < Minitest::Test
  include ParityApp

  FILES = {
    "ui/pages/index.lynr" => <<~LYN,
      def Index
        <main>
          <h1>Shop</h1>
          <Prices />
        </main>
      end
    LYN
    "ui/prices.lynr" => <<~LYN,
      def load_prices(id)
        raise "can't open postgres://shop:hunter2-pw@db.internal/shop (secret table prices)"
      end

      def refuse
        raise Lyn::RpcError.new("Sold out", 409)
      end

      def Prices
        rows = load_prices(1)
        open = state(false)
        ask = ->(e) do
          a = load_prices(2)
          b = refuse()
        end
        return <button onClick={ask}>{rows}{open}</button>
      end
    LYN
    "ui/api.lynr" => "route \"/api/prices\"\ndef prices_api\n  raise ArgumentError, \"secret table prices\"\nend\n"
  }.freeze
  TELLS = ["secret table", "hunter2", "RuntimeError", "ArgumentError", "prices.lynr", "load_prices", "api.lynr"].freeze
  ELSEWHERE = [{ ip: "192.0.2.7" }, { ip: "127.0.0.1", headers: { "X-Forwarded-For" => "192.0.2.7" } }, { ip: "::ffff:128.0.0.1" }].freeze

  def setup
    super
    @app = make_app(FILES)
    @log = []
    @app.project.config.error_logger = ->(err, _req) { @log << err.message }
  end

  def rpc(fn, args = [], headers: {}, **opts)
    body = JSON.generate("fn" => fn, "args" => args)
    @app.handle(request("POST", "/_lyn/rpc", headers: { "Content-Type" => "application/json", "X-Lyn-Rpc" => "1" }.merge(headers), body: body, **opts))
  end

  def test_the_developer_sees_the_message_the_file_and_the_line
    res = @app.handle(request("GET", "/", ip: "::ffff:127.0.0.1"))
    assert_equal 500, res.status
    html = CGI.unescapeHTML(res.body_string)
    assert_includes html, "RuntimeError: can't open postgres://••••••••@db.internal/shop (secret table prices)"
    assert_match(%r{ui/prices\.lynr:2:in}, html)
    assert_match(/^>    2 \|   raise "can't open postgres:/, html)
    assert_includes html, "    1 | def load_prices(id)"
    refute_includes html, "hunter2", "not in the source line either"

    json = JSON.parse(rpc("load_prices", [1]).body_string)
    assert_equal "can't open postgres://••••••••@db.internal/shop (secret table prices)", json["error"]
    assert_equal "RuntimeError", json["exception"]
    assert_match(%r{\Aui/prices\.lynr:2:in}, json["trace"].first)
  end

  def test_everyone_else_gets_what_production_gives
    ELSEWHERE.each do |from|
      answers = [@app.handle(request("GET", "/", **from)), rpc("load_prices", [1], **from), @app.handle(request("GET", "/api/prices", **from)),
                 @app.handle(request("GET", "/api/prices", **from, headers: { "Accept" => "text/html" }.merge(from[:headers] || {})))]
      answers.each do |res|
        assert_equal 500, res.status
        TELLS.each { |word| refute_includes res.body_string, word }
      end
      assert_equal "<title>Lyn error</title>", answers[0].body_string[%r{<title>.*</title>}]
      assert_includes answers[0].body_string, "The details are in the terminal of the development server, and in a browser on the developer's own computer."
      assert_equal({ "ok" => false, "error" => "Internal Server Error" }, JSON.parse(answers[1].body_string))
      # What the app says to its visitors stays
      assert_equal({ "ok" => false, "error" => "Sold out", "data" => nil }, JSON.parse(rpc("refuse", **from).body_string))
    end
    assert_equal 4 * ELSEWHERE.length, @log.length, "the terminal has the details, whoever asked"
    assert(@log.all? { |line| line.include?("secret table") })
  end

  def test_a_file_that_doesnt_compile
    write("ui/prices.lynr", "def Prices\n  secret_name = \"abc\"\n  return <b>{oops</b>\nend\n")
    local = @app.handle(request("GET", "/"))
    assert_equal 500, local.status
    assert_includes local.body_string, "Compile error: "
    assert_match(/^>    3 \|   return/, CGI.unescapeHTML(local.body_string))
    ELSEWHERE.each do |from|
      res = @app.handle(request("GET", "/", **from))
      assert_equal 500, res.status
      %w[secret_name oops prices.lynr Compile].each { |word| refute_includes res.body_string, word }
      assert_equal "Internal Server Error", JSON.parse(rpc("refuse", **from).body_string)["error"]
    end
  end

  # A guard may let somebody elsewhere into Studio: errors stay with the developer. And production tells nobody
  def test_production
    ENV["APP_ENV"] = "production"
    ENV["LYN_APP_SECRET"] = "x" * 40
    app = Lyn::Http::App.from_config(@dir, hot: false)
    app.project.config.error_logger = nil
    res = app.handle(request("GET", "/"))
    assert_equal 500, res.status
    assert_includes res.body_string, "500 Internal Server Error"
    TELLS.each { |word| refute_includes res.body_string, word }
  end

  def test_the_admin_consoles_functions
    ENV["LYN_ADMIN_PASSWORD"] = "letmein-123"
    app = make_app(FILES)
    app.project.config.error_logger = ->(err, _req) { @log << err.message }
    Lyn::Admin.register("prices", group: "Shop", type: Lyn::Admin::ACTION) { raise "can't open postgres://shop:hunter2-pw@db.internal/shop" }
    cookie = cookie_of(admin(app, "POST", "/api/login", { "email" => "admin", "password" => "letmein-123" }))
    call = ->(**from) { admin(app, "POST", "/api/invoke", { "id" => "registered:prices" }, cookie: cookie, **from) }
    assert_includes parse(call.call)["error"], "postgres://••••••••@db.internal/shop"
    away = call.call(headers: { "X-Forwarded-For" => "192.0.2.7" })
    assert_equal [500, "Internal Server Error"], [away.status, parse(away)["error"]]
    assert_equal 2, @log.length
  end
end

# What is taken out of messages, headers and addresses before a page shows them
class MaskTest < Minitest::Test
  include ParityApp

  Mask = Lyn::Studio::Mask
  X = Mask::TEXT

  def test_messages
    {
      %({"id":7,"to":"ann@x.example"}) => nil,
      %({'id':7,'to':'ann@x.example'}) => nil,
      %({\\"id\\":7,\\"to\\":\\"ann@x.example\\"}) => nil,
      "write to ann@x.example" => nil,
      "dsn=':secret@host'" => "dsn='#{X}@host'",
      %("app:secret@db:5432") => %("#{X}@db:5432"),
      "redis://app:sec/r@et@cache:6379/1" => "redis://#{X}@cache:6379/1",
      "no: password='a b' and pwd=x" => "no: password=#{X} and pwd=#{X}"
    }.each { |message, masked| assert_equal masked || message, Mask.secrets(message) }
  end

  def test_a_folder_isnt_a_secret
    ENV["MY_KEY_DIR"] = @dir
    ENV["AUTH_VALUE"] = "/not/a/folder/here"
    ENV["PWD"] = @dir
    message = "No such file: #{@dir}/ui/x.lynr and /not/a/folder/here"
    assert_equal "No such file: #{@dir}/ui/x.lynr and #{X}", Mask.secrets(message)
  end

  def test_headers_and_addresses
    { "Cookie" => X, "Set-Cookie" => X, "Authorization" => X, "Proxy-Authorization" => X, "X-CSRF-Token" => X, "X-Api-Key" => X,
      "Accept" => "a=b", "Referer" => "a=b" }.each { |name, masked| assert_equal masked, Mask.header(name, "a=b"), name }
    assert_equal "/reset?token=#{X}&id=7", Mask.header("Referer", "/reset?token=abc&id=7")
    { "/reset?token=abc" => "/reset?token=#{X}", "/a?b=c;api%5Fkey=1#x" => "/a?b=c;api%5Fkey=#{X}#x",
      "/login?next=/reset?token=abc" => "/login?next=#{X}", "/login?next=%2Freset%3Ftoken%3Dabc" => "/login?next=#{X}",
      "/login?next=%252Freset%253Ftoken%253Dabc&x=1" => "/login?next=#{X}&x=1", "/login?next=%2Fhome%3Ftab%3D2" => nil,
      "/a?b=%25252525252541" => "/a?b=#{X}", "/a?b=%ff%" => nil }.each { |url, masked| assert_equal masked || url, Mask.url(url) }
  end

  def test_the_profiler
    app = make_app({ "ui/api.lynr" => "route \"/save\", method: \"POST\"\ndef save(next_page = nil)\n  { \"next\" => next_page }\nend\n" })
    app.handle(request("POST", "/save?back=%2Freset%3Ftoken%3Dq-secret", headers: { "Content-Type" => "application/x-www-form-urlencoded", "Referer" => "http://127.0.0.1/login?next=/reset?token=r-secret" },
                                 body: "next_page=%2Freset%253Ftoken%253Df-secret&note=is+it+ok%3F+a%3D1"))
    kept = JSON.generate(studio(app, "profiler"))
    %w[q-secret r-secret f-secret].each { |secret| refute_includes kept, secret }
    assert_includes kept, "is it ok? a=1"
  end

  # A page with many fields, and a form of quotes: the time must not grow with the square of the size
  def test_masking_takes_time_in_proportion
    app = make_app({ "ui/api.lynr" => "route \"/save\", method: \"POST\"\ndef save\n  \"ok\"\nend\n" })
    post = lambda do |body, type|
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      app.handle(request("POST", "/save", headers: { "Content-Type" => type }, body: body))
      Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
    end
    form = "application/x-www-form-urlencoded"
    assert_operator post.(Array.new(700) { |n| "password_#{n}=value-#{n}" }.join("&"), form), :<, 3
    assert_operator post.("x=" + ("a:%22" * 80_000), form), :<, 3
    assert_operator post.("a:\"" * 80_000, "text/plain"), :<, 3
    assert_operator post.("{\"a\":\"" * 40_000, "application/json"), :<, 3
  end
end

# Which names of an environment are a developer's computer
class StageTest < Minitest::Test
  include ParityApp

  def test_names
    Lyn::Config.instance_variable_set(:@reported, nil)
    refute Lyn::Config.production?, "nothing set"
    Lyn::Config::STAGE_KEYS.each do |key|
      ["development", " dev\r", "LOCAL", "Test", "testing", ""].each { |name| refute with(key, name) { Lyn::Config.production? }, "#{key}=#{name}" }
      _out, err = capture_io { ["production", " Prod\r", "PRODUCTION"].each { |name| assert with(key, name) { Lyn::Config.production? }, "#{key}=#{name}" } }
      assert_empty err
      _out, err = capture_io { ["staging", "live", "developement", "\xFF"].each { |name| 3.times { assert with(key, name) { Lyn::Config.production? } } } }
      assert_equal 4, err.lines.length, "one warning for each name"
      assert_equal "[lyn-ruby] #{key}=staging counts as production. Where you develop, write local, development or test\n", err.lines.first
    end
    # One that is production is enough
    ENV["APP_ENV"] = ""
    ENV["LYN_ENV"] = "development"
    ENV["RAILS_ENV"] = "production"
    assert_predicate Lyn::Config, :production?
  end

  def with(key, name)
    ENV[key] = name
    yield
  ensure
    ENV.delete(key)
  end

  def test_an_unknown_name_opens_no_development_tools
    ENV["LYN_APP_SECRET"] = "x" * 40
    ENV["RAILS_ENV"] = "staging"
    capture_io do
      app = Lyn::Http::App.from_config(@dir.tap { write("lyn.json", "{\"sources\":[\"ui\"]}"); write("ui/pages/index.lynr", "def Index\n  raise \"details\"\nend\n") }, hot: true)
      assert_equal 404, app.handle(request("GET", "/_lyn/studio")).status
      assert_equal 404, app.handle(request("GET", "/_lyn/hmr")).status
      res = app.handle(request("GET", "/"))
      assert_equal 500, res.status
      refute_includes res.body_string, "details"
    end
  end

  def test_env_files
    write(".env", "A=\"production\" # where it runs\nB='x # y' # \"z\"\nC=\"a\\nb\\\"c\"\nD=\"\nE=\"one\" two\nF=plain # note\nG=\"\"\n")
    Lyn::Env.load(File.join(@dir, ".env"), overwrite: true)
    assert_equal ["production", "x # y", "a\nb\"c", "\"", "\"one\" two", "plain", ""], %w[A B C D E F G].map { |k| Lyn::Env.loaded(k) }
    # Not UTF-8: as Latin-1, whole. The other lines stay what they are
    write(".env", "NAME=\u00e9t\u00e9\n".b + "PASS_WORD=caf\xE9".b)
    Lyn::Env.load(File.join(@dir, ".env"), overwrite: true)
    assert_equal ["\u00e9t\u00e9", "caf\u00e9"], [ENV["NAME"], ENV["PASS_WORD"]].map { |v| v.dup.force_encoding("UTF-8") }
    # As some Windows editors save it
    write(".env", "\uFEFFAPP_ENV=production\r\nX=2\r\n".encode("UTF-16LE").b)
    Lyn::Env.load(File.join(@dir, ".env"), overwrite: true)
    assert_equal %w[production 2], [ENV["APP_ENV"], ENV["X"]]
  end

  def test_an_env_file_that_cant_be_read_counts_as_production
    skip "root reads every file" if Process.uid.zero?
    file = write(".env", "APP_ENV=production\n")
    File.chmod(0, file)
    assert_raises(Errno::EACCES) { Lyn::Env.load(file) }
    assert_predicate Lyn::Config, :production?
    File.chmod(0o600, file)
    ENV["APP_ENV"] = "local"
    Lyn::Env.load(file)
    refute_predicate Lyn::Config, :production?
  end
end
