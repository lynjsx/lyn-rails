# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "net/http"
require "open3"
require_relative "../lib/lyn_ruby"
require_relative "../lib/lyn/cli"

# `service "name"` above a server function: where the call runs, who may make it, and `lynr serve --split`.
class AlignServiceTest < Minitest::Test
  SECRET = "mesh-secret-0123456789abcdef0123456789"
  PAGE = <<~'LYNR'
    service "billing"
    auth "pay"
    rate_limit max: 3, per: 60
    def charge(order, cents: 100)
      validate({ "cents" => cents }, { "cents" => "integer|min:1" })
      raise Lyn::RpcError.new("Card declined", 402, data: { "order" => order }) if order == "bad"
      raise "database password is hunter2" if order == "crash"
      { "order" => order, "cents" => cents, "by" => Lyn::Auth.current_user, "role" => ENV["LYN_SPLIT_ROLE"].to_s, "pid" => Process.pid }
    end

    service "billing"
    def refund(order)
      "refunded #{order} for #{Lyn::Auth.current_user.inspect}"
    end

    service "reports"
    def report
      ENV["LYN_SPLIT_ROLE"].to_s
    end

    def helper
      1
    end

    def Index
      out = state("")
      return <button onClick={-> { out = charge("o1", cents: 200); out = report() }}>{out}</button>
    end
  LYNR

  def setup
    @dir = Dir.mktmpdir("lyn-service")
    @env = ENV.to_h
    ENV.delete("LYN_SERVICE_SECRET")
    ENV.delete("LYN_SPLIT_ROLE")
    Lyn::Service.reset!
    FileUtils.mkdir_p(File.join(@dir, "ui/pages"))
    File.write(File.join(@dir, "lyn.json"), JSON.generate("sources" => ["ui"], "pages" => "ui/pages"))
    File.write(File.join(@dir, "ui/pages/index.lynr"), PAGE)
  end

  def teardown
    ENV.replace(@env)
    Lyn::Service.reset!
    FileUtils.rm_rf(@dir)
  end

  def tester
    t = Lyn::Testing::AppTester.from_config(@dir)
    t.app.project.config.error_logger = nil
    t
  end

  PAYER = { "id" => 7, "abilities" => ["pay"], "password_hash" => "hash", "api_token" => "tok" }.freeze

  # Net::HTTP of Lyn::Service goes to the node's app in this process, which has the role while it answers
  def mesh(node, role: "billing", down: [])
    calls = []
    started = lambda do |host, port, **_opts, &block|
      calls << port
      raise Errno::ECONNREFUSED, "#{host}:#{port}" if down.include?(port)
      http = Object.new
      http.define_singleton_method(:request) do |req|
        ENV["LYN_SPLIT_ROLE"] = role
        headers = req.each_header.to_h.reject { |k, _| k == "host" }
        res = node.send(:dispatch, "POST", req.path, body: req.body, headers: headers)
        (Net::HTTPResponse::CODE_TO_OBJ[res.status.to_s] || Net::HTTPOK).new("1.1", res.status.to_s, "").tap do |r|
          r.instance_variable_set(:@read, true)
          r.body = res.body
        end
      ensure
        ENV.delete("LYN_SPLIT_ROLE")
      end
      block.call(http)
    end
    real = Net::HTTP.method(:start)
    Net::HTTP.define_singleton_method(:start, started)
    begin
      yield calls
    ensure
      Net::HTTP.singleton_class.send(:remove_method, :start)
      Net::HTTP.define_singleton_method(:start, real)
    end
  end

  def test_in_one_process_the_functions_run_here_and_only_what_the_browser_calls_is_open
    t = tester.acting_as(PAYER)
    assert_equal "", t.rpc("charge", ["o1", { "cents" => 5 }]).json["result"]["role"]
    %w[refund helper].each do |fn|
      res = t.rpc(fn, ["o1"])
      assert_equal [404, "Unknown server function '#{fn}'"], [res.status, res.json["error"]]
    end
  end

  def test_the_browsers_call_goes_to_the_service_after_its_guards
    ENV["LYN_SERVICE_SECRET"] = SECRET
    node = tester
    node.app.project.config.require_service_signature = true
    Lyn::Service.register("billing", "http://10.0.0.1:81, http://10.0.0.2:82")
    t = tester
    mesh(node) do |calls|
      assert_equal 401, t.rpc("charge", ["o1"]).status
      t.acting_as({ "id" => 8, "abilities" => [] })
      assert_equal 403, t.rpc("charge", ["o1"]).status
      assert_empty calls, "a refused call never leaves"
      t.acting_as(PAYER)
      sent = t.rpc("charge", ["o1", { "cents" => 5 }]).assert_ok.json["result"]
      assert_equal ["o1", 5, "billing", { "id" => 7, "abilities" => ["pay"] }], sent.values_at("order", "cents", "role", "by")
      res = t.rpc("charge", ["bad"])
      assert_equal [402, "Card declined", { "order" => "bad" }], [res.status, *res.json.values_at("error", "data")]
      res = t.rpc("charge", ["o1", { "cents" => 0 }])
      assert_equal 422, res.status
      assert res.json["data"]["errors"]["cents"]
      assert_equal [81, 82, 81], calls, "the nodes take turns"
      assert_equal 429, t.rpc("charge", ["o1"]).status, "the limit counts where the visitor is"
    end
  end

  def test_a_service_that_is_down_or_fails
    ENV["LYN_SERVICE_SECRET"] = SECRET
    node = tester
    node.app.project.config.debug = false if node.app.project.config.respond_to?(:debug=)
    Lyn::Service.register("billing", ["http://10.0.0.1:81", "http://10.0.0.2:82"])
    t = tester.acting_as(PAYER)
    capture_io do
      mesh(node, down: [81]) do |calls|
        assert_equal 200, t.rpc("charge", ["o1"]).status
        assert_equal [81, 82], calls
      end
      mesh(node, down: [81, 82]) do
        res = t.rpc("charge", ["o1"])
        assert_equal [503, "The billing service is not available"], [res.status, res.json["error"]]
      end
      mesh(node) { assert_equal 500, t.rpc("charge", ["crash"]).status }
    end
    Lyn::Service.register("billing", "http://10.0.0.1:81", secret: "another-secret-0123456789abcdef01234")
    t = tester.acting_as(PAYER)
    mesh(node) { assert_equal 500, t.rpc("charge", ["o1"]).status, "a wrong secret is our mistake, not a sign-in page" }
    ENV.delete("LYN_SERVICE_SECRET")
    Lyn::Service.register("billing", "http://10.0.0.1:81")
    mesh(node) do |calls|
      assert_equal 500, t.rpc("charge", ["o1"]).status
      assert_empty calls, "never sent unsigned"
    end
  end

  def test_the_node_answers_other_nodes_only_with_a_signature
    ENV["LYN_SERVICE_SECRET"] = SECRET
    node = tester
    send_call = lambda do |payload, secret: SECRET, path: "/_lyn/rpc"|
      body = JSON.generate(payload)
      sig = Lyn::Service.sign(body, secret, path: path)
      node.send(:dispatch, "POST", "/_lyn/rpc", body: body, headers: { "content-type" => "application/json", "x-lyn-rpc" => "1", "x-lyn-service-sig" => sig })
    end
    assert_equal "refunded 5 for #{{ "id" => 3 }.inspect}", send_call.call({ "fn" => "refund", "args" => [5], "user" => { "id" => 3 } }).json["result"]
    assert_equal "refunded 5 for nil", send_call.call({ "fn" => "refund", "args" => { "order" => 5 } }).json["result"]
    assert_equal 401, send_call.call({ "fn" => "refund", "args" => [5] }, secret: "guess").status
    assert_equal 404, send_call.call({ "fn" => "helper", "args" => [] }).status
    unsigned = node.rpc("refund", [5])
    assert_equal 404, unsigned.status
    res = node.send(:dispatch, "POST", "/_lyn/rpc", body: JSON.generate("fn" => "charge", "args" => ["o1"], "user" => PAYER),
                                            headers: { "content-type" => "application/json", "x-lyn-rpc" => "1" })
    assert_equal 401, res.status, "a visitor can't name the user"
  end

  def test_the_directive
    {
      "service \"billing\"\ndef Page1\n  return <p></p>\nend" => /not for components/,
      "service \"billing\"\nroute \"/x\"\ndef x\n  1\nend" => /not for endpoints/,
      "service\ndef x\n  1\nend" => /takes one name/,
      "service \"a b\"\ndef x\n  1\nend" => /takes one name/,
      "service \"a\"\nservice \"b\"\ndef x\n  1\nend" => /a second service/,
      "service \"a\"\nauth\ndef x\n  1\nend" => /auth above x never runs/
    }.each do |source, message|
      error = assert_raises(Lyn::CompileError, source) { Lyn::Compiler::FileCompiler.compile_source(source) }
      assert_match(message, error.message)
    end
    File.write(File.join(@dir, "ui/other.lynr"), "service \"crm\"\ndef refund(x)\n  x\nend\n")
    assert_raises(Lyn::CompileError) { Lyn::Project.from_config(@dir).check! }
  end

  def test_split_plan
    out, = capture_io { assert_equal 0, Lyn::Cli.run(["split:plan", @dir, "--json"]) }
    assert_equal({ "services" => { "billing" => %w[charge refund], "reports" => ["report"] } }, JSON.parse(out))
    out, = capture_io { Lyn::Cli.run(["split:plan", @dir]) }
    assert_match(/refund +other nodes only/, out)
  end

  def alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end

  # The first of `count` ports in a row that nobody has. A random one: two runs of these tests at once must not meet
  def free_ports(count)
    first = Random.rand(20_000..45_000)
    (first...(first + count)).map { |port| TCPServer.new("127.0.0.1", port) }.each(&:close)
    first
  rescue SystemCallError
    retry
  end

  def test_serve_split_starts_restarts_and_stops_the_services
    port = free_ports(3)
    exe = File.expand_path("../exe/lynr", __dir__)
    log = File.join(@dir, "log")
    File.write(File.join(@dir, "ui/pages/index.lynr"), PAGE.sub("auth \"pay\"\n", "").sub("max: 3", "max: 100"))
    pid = Process.spawn({ "LYN_ENV" => "development" }, RbConfig.ruby, exe, "serve", "--split", @dir, "--port=#{port}", "--split-port=#{port + 1}", "--no-hot",
                        out: log, err: log)
    rpc = lambda do |to, fn, args = []|
      res = Net::HTTP.post(URI("http://127.0.0.1:#{to}/_lyn/rpc"), JSON.generate("fn" => fn, "args" => args),
                           "Content-Type" => "application/json", "X-Lyn-Rpc" => "1")
      [res.code.to_i, JSON.parse(res.body)]
    end
    eventually = lambda do |&check|
      deadline = Time.now + 20
      begin
        check.call
      rescue SystemCallError, Minitest::Assertion
        raise if Time.now > deadline
        sleep 0.05
        retry
      end
    end
    first = nil
    eventually.call { first = rpc.call(port, "charge", ["o1"]) }
    assert_equal [200, "billing"], [first[0], first[1]["result"]["role"]], File.read(log)
    refute_equal pid, first[1]["result"]["pid"]
    assert_equal "reports", rpc.call(port, "report")[1]["result"]
    assert_equal 401, rpc.call(port + 1, "charge", ["o1"])[0], "the service takes no calls from visitors"
    assert_equal 404, rpc.call(port, "refund", ["o1"])[0]

    Process.kill("KILL", first[1]["result"]["pid"])
    again = nil
    eventually.call do
      again = rpc.call(port, "charge", ["o1"])
      assert_equal 200, again[0]
    end
    refute_equal first[1]["result"]["pid"], again[1]["result"]["pid"]

    Process.kill("TERM", pid)
    Process.wait(pid)
    pid = nil
    refute alive?(again[1]["result"]["pid"]), "the services stop with the app"
  ensure
    if pid
      Process.kill("KILL", pid)
      Process.wait(pid)
    end
  end
end
