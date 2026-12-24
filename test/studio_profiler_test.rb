# frozen_string_literal: true

require_relative "support/parity_app"

# Studio's Profiler keeps whole requests: no secret of the person who made one may be in it, in whatever form it came.
class StudioProfilerTest < Minitest::Test
  include ParityApp

  SECRET = "hunter2-\u{1F511}\"<&"

  API = <<~'LYNR'
    route "/api/echo", methods: ["POST", "GET"]
    def echo_text(request)
      Lyn::Db.connection.execute("SELECT ? AS echoed", [request.query["q"] || "none"]) if Lyn::Db.connected?
      { "ok" => true }
    end

    route "/reset/{token}"
    def reset_page(token)
      { "token" => token, "seen" => "for #{token}" }
    end

    route "/api/fail", method: "POST"
    def fail_loudly(request)
      raise "could not sign in with #{request.json.inspect} at postgres://app:pg-pass-1@db.internal/shop"
    end
  LYNR

  PAGE = <<~'LYNR'
    def change_password(name, new_password, *codes)
      { "saved" => name }
    end

    def Index
      <button onClick={-> { change_password("a", "b") }}>Save</button>
    end
  LYNR

  def make
    @app = make_app({ "ui/pages/index.lynr" => PAGE, "ui/api/echo.lynr" => API })
  end

  # The entry the page gets for a request (as JSON text, and parsed)
  def profiled(method, path, body: "", type: "application/json", headers: {}, status: nil)
    studio(@app, "profiler/clear", {})
    res = @app.handle(request(method, path, headers: { "Content-Type" => type }.merge(headers), body: body))
    assert_equal status, res.status, res.body_string[0, 300] if status
    _, data = studio(@app, "profiler")
    assert_equal 1, data["entries"].length, data.inspect[0, 500]
    [JSON.generate(data), data["entries"].first]
  end

  def refute_secret(text, *values, what)
    values.each do |v|
      [v, JSON.generate(v)[1...-1], URI.encode_www_form_component(v), URI.encode_uri_component(v), CGI.escapeHTML(v)].uniq.each do |form|
        refute_includes text, form, "#{what}: #{text[0, 1500]}"
      end
    end
  end

  def test_query_strings_and_paths
    make
    q = URI.encode_www_form("api-key" => SECRET, "q" => "shoes", "page" => "2")
    text, entry = profiled("GET", "/api/echo?#{q}", headers: { "Referer" => "http://127.0.0.1:4567/login?#{q}" }, status: 200)
    refute_secret text, SECRET, "a query string"
    assert_equal ["shoes", "2"], entry["params"]["query"].values_at("q", "page")
    assert_includes entry["uri"], "q=shoes&page=2"
    assert_includes entry["headers"].find { |k, _| k.casecmp?("referer") }.last, "q=shoes"

    text, entry = profiled("GET", "/reset/tok-1234567", status: 200)
    refute_secret text, "tok-1234567", "a path parameter, its path and the answer that repeats it"
    assert_equal ["endpoint", "/reset/{token}", "reset_page"], entry["route"].values_at("kind", "pattern", "handler")
    assert_equal "for ••••••••", entry["response"]["preview"]["seen"]
  end

  # The whole value of a parameter whose name says it is secret, whatever it is made of, also where it is repeated
  def test_secrets_inside_other_values
    make
    call = ->(*args) { profiled("POST", "/_lyn/rpc", body: JSON.generate({ "fn" => "change_password", "args" => args }), headers: { "X-Lyn" => "1", "Origin" => "http://127.0.0.1:4567" }) }
    text, entry = call.("maya nested-1 list-22 88442211", { "a" => "nested-1", "b" => ["list-22", 88_442_211] })
    refute_secret text, "nested-1", "list-22", "88442211", "a secret of several values"
    assert_includes JSON.generate(entry["params"]), "maya"
    many = (1..150).to_h { |i| ["key#{i}", i] }
    _, entry = profiled("POST", "/api/echo", body: JSON.generate(many), status: 200)
    assert_equal ["(50 more)"], JSON.generate(entry["params"]).scan(/\(50 more\)/)
  end

  def test_headers
    make
    secret = { "Authorization" => "Bearer abcdef", "Cookie" => "sid=abcdef", "X-Auth-Token" => "abcdef", "X-Vault-Secret" => "abcdef", "X-Api-Key" => "abcdef" }
    text, entry = profiled("GET", "/api/echo", headers: secret.merge("X-Trace" => "t-1"))
    refute_secret text, "abcdef", "a header"
    assert_equal "t-1", entry["headers"].find { |k, _| k.casecmp?("x-trace") }.last
  end

  def test_bodies_that_are_no_valid_json
    make
    {
      "cut off" => '{"name":"Maya","password":"cut-secret-1',
      "broken" => '{"name":"Maya","password":"cut-secret-1",}',
      "a list that is cut off" => '{"name":"Maya","tokens":["cut-secret-1","cut-secret-2"',
      "arguments by position" => '{"name":"Maya","fn":"change_password","args":["Maya","cut-secret-1"',
      "invalid UTF-8" => "{\"name\":\"Maya\",\"password\":\"cut-secret-1\",\"x\":\"\xFF\"}".b,
      "a page's field" => 'Maya <input name="password" type="password" value="cut-secret-1">',
      "a multipart part with another type" => "Maya\r\n--b\r\nContent-Disposition: form-data; name=\"password\"\r\n\r\ncut-secret-1\r\n--b--"
    }.each do |what, body|
      ["application/json", "text/plain"].each do |type|
        text, entry = profiled("POST", "/api/echo", body: body, type: type)
        refute_secret text, "cut-secret-1", "cut-secret-2", "#{what} (#{type})"
        assert_includes JSON.generate(entry["params"]["body"]), "Maya", what
      end
    end

    # Neither does the answer's own message repeat what was sent
    res = @app.handle(request("POST", "/api/echo", body: '{"name":"Maya","password":"cut-secret-1', headers: { "Content-Type" => "application/json" }))
    assert_match(/\A\{"ok":false,"error":"Invalid JSON body: [^{"]+"/, res.body_string)
    refute_includes res.body_string, "cut-secret-1"

    long = '{"note":"' + ("x" * 5000) + '","password":"cut-secret-1"}'
    text, = profiled("POST", "/api/echo", body: long)
    refute_secret text, "cut-secret-1", "after the first 4096 characters"
    _, entry = profiled("POST", "/api/echo", body: "password=cut-secret-1&name=Maya", type: "application/x-www-form-urlencoded")
    assert_equal({ "password" => "••••••••", "name" => "Maya" }, entry["params"]["body"])
  end

  def test_server_function_arguments_go_by_position
    make
    call = { "fn" => "change_password", "args" => ["Maya", SECRET, "code-1111"] }
    text, entry = profiled("POST", "/_lyn/rpc", body: JSON.generate(call), headers: { "X-Lyn-Rpc" => "1", "Origin" => "http://#{HOST}" })
    refute_secret text, SECRET, "a server function's argument"
    assert_equal ["Maya", "••••••••", "code-1111"], entry["params"]["rpc"]["args"]
    assert_equal ["rpc", "change_password"], entry["route"].values_at("kind", "handler")

    text, entry = profiled("POST", "/_lyn/rpc", body: JSON.generate({ "batch" => [call, { "fn" => "nobody", "args" => [SECRET, 5, [SECRET]] }] }))
    refute_secret text, SECRET, "a batch"
    assert_equal ["••••••••", 5, "••••••••"], entry["params"]["rpc"]["batch"][1]["args"], "a function that isn't known"
  end

  def test_sql_and_error_messages
    make
    Lyn::Db.connect(File.join(@dir, "p.sqlite3"))
    hash = Lyn::Auth.hash_password("x", iterations: 100_000)
    text, entry = profiled("GET", "/api/echo?" + URI.encode_www_form("q" => hash), status: 200)
    refute_secret text, hash, "a password hash"
    assert_equal ["••••••••"], entry["queries"].first["bindings"]
    text, entry = profiled("GET", "/api/echo?" + URI.encode_www_form("q" => "same-secret", "otp_token" => "same-secret"), status: 200)
    refute_secret text, "same-secret", "a binding that repeats a secret"
    assert_equal 1, entry["queryCount"]

    text, entry = profiled("POST", "/api/fail", body: JSON.generate({ "name" => "Maya", "pwd" => "err-secret-1" }), status: 500)
    refute_secret text, "err-secret-1", "pg-pass-1", "an error message"
    assert_includes entry["error"], "could not sign in with"
    assert_includes entry["error"], "Maya"
  end

  def test_names_that_only_look_alike_stay
    make
    _, entry = profiled("POST", "/api/echo", body: JSON.generate({ "className" => "btn", "ssn" => "078-05-1120", "user_ssn" => "078-05-1120", "Api Key" => "k", "cardNumber" => 4_111_111_111 }))
    assert_equal ["btn", "••••••••", "••••••••", "••••••••", "••••••••"], entry["params"]["body"].values_at("className", "ssn", "user_ssn", "Api Key", "cardNumber")
  end
end
