# frozen_string_literal: true

require_relative "support/parity_app"

# Who counts as the developer at this computer. A tunnel (ngrok, cloudflared) connects from 127.0.0.1 for visitors
# anywhere: they must not get the Studio, the Admin Console without a password, or its quick sign-in. The tables are
# lyn-php's (tests/LocalVisitorTest.php).
class LocalVisitorTest < Minitest::Test
  include ParityApp

  Visitor = Lyn::Http::LocalVisitor

  # What visitors of a tunnel send: its own name, or the Host rewritten to localhost, with each kind of header
  TUNNELS = {
    "its own name" => { "host" => "abc.example-tunnel.dev", "x-forwarded-for" => "203.0.113.9", "origin" => "https://abc.example-tunnel.dev" },
    "Host rewritten" => { "host" => "localhost:8080", "x-forwarded-for" => "203.0.113.9" },
    "a visitor who says 127.0.0.1" => { "host" => "localhost", "x-forwarded-for" => "127.0.0.1, 203.0.113.9" },
    "IPv6" => { "host" => "localhost", "x-forwarded-for" => "2001:db8::7" },
    "X-Real-IP" => { "host" => "localhost", "x-real-ip" => "203.0.113.9" },
    "CF-Connecting-IP" => { "host" => "127.0.0.1:8080", "cf-connecting-ip" => "203.0.113.9" },
    "True-Client-IP" => { "host" => "localhost", "true-client-ip" => "203.0.113.9" },
    "X-Client-IP" => { "host" => "localhost", "x-client-ip" => "203.0.113.9" },
    "X-Cluster-Client-IP" => { "host" => "localhost", "x-cluster-client-ip" => "203.0.113.9" },
    "Fly-Client-IP" => { "host" => "localhost", "fly-client-ip" => "203.0.113.9" },
    "a tunnel in front of a local proxy" => { "host" => "localhost", "x-forwarded-for" => "203.0.113.9:4000, 127.0.0.1" },
    "Forwarded after a quote the visitor left open" => { "host" => "localhost", "forwarded" => 'for="127.0.0.1:, for="203.0.113.9:4711";host="localhost:8080"' },
    "the same with a bracket" => { "host" => "localhost", "forwarded" => 'for="[::1], for="[2001:db8::7]:4711"' },
    "the same without quotes of its own" => { "host" => "localhost", "forwarded" => 'for="127.0.0.1:, for=203.0.113.9' },
    "more than an address" => { "host" => "localhost", "x-forwarded-for" => "127.0.0.1:80 203.0.113.9" },
    "Forwarded" => { "host" => "localhost", "forwarded" => 'for=127.0.0.1, for="[2001:db8::7]:4711";proto=https' },
    "an address it hides" => { "host" => "localhost", "x-forwarded-for" => "unknown" },
    "only the name" => { "host" => "localhost", "x-forwarded-host" => "abc.example-tunnel.dev" },
    # (what a visitor sends beside what the tunnel adds)
    **%w[X-Real-IP CF-Connecting-IP True-Client-IP X-Client-IP X-Cluster-Client-IP Fly-Client-IP].to_h do |name|
      ["#{name} after a local X-Forwarded-For", { "host" => "localhost", "x-forwarded-for" => "127.0.0.1", name.downcase => "203.0.113.9" }]
    end,
    # (more than lyn-php's: what was passed on without saying for whom)
    "another name for the name" => { "host" => "localhost", "x-forwarded-for" => "127.0.0.1", "x-original-host" => "abc.example-tunnel.dev" },
    "only the protocol" => { "host" => "localhost", "x-forwarded-proto" => "https" },
    "Via" => { "host" => "localhost", "via" => "1.1 tunnel" },
    "Forwarded without an address" => { "host" => "localhost", "forwarded" => "proto=https;host=localhost" },
    "Cloudflare without an address" => { "host" => "localhost", "cf-ray" => "8f2a-SIN" },
    "a CDN without one" => { "host" => "localhost", "cdn-loop" => "example-cdn" },
    "what it asked for" => { "host" => "localhost", "x-original-uri" => "/" },
    "an address under another name" => { "host" => "localhost", "client-ip" => "203.0.113.9" },
    "DO-Connecting-IP" => { "host" => "localhost", "do-connecting-ip" => "203.0.113.9" },
    "X-Remote-Addr" => { "host" => "localhost", "x-remote-addr" => "203.0.113.9" }
  }.freeze

  LOCAL = {
    "localhost" => { "host" => "localhost:8080", "origin" => "http://localhost:8080", "sec-fetch-site" => "same-origin" },
    "127.0.0.1" => { "host" => "127.0.0.1:8080" },
    "[::1]" => { "host" => "[::1]:8080" },
    "app.localhost" => { "host" => "app.localhost" },
    "behind a hot reload proxy" => { "host" => "localhost:8080", "x-forwarded-for" => "127.0.0.1", "x-forwarded-host" => "localhost:8080", "x-forwarded-proto" => "http" },
    "a local proxy" => { "host" => "localhost", "forwarded" => 'for="[::1]:4711";proto=http', "x-real-ip" => "::1", "via" => "1.1 Caddy" },
    "a local proxy that says For" => { "host" => "localhost", "forwarded" => "For=127.0.0.1;Proto=http", "via" => "1.1 Caddy" },
    "a list with an empty place" => { "host" => "localhost", "x-forwarded-for" => "127.0.0.1, , ::1", "x-forwarded-host" => " , localhost" },
    "an empty header" => { "host" => "localhost", "x-forwarded-for" => "", "via" => " " },
    "only an empty header" => { "host" => "localhost", "via" => "" }
  }.freeze

  def ask(app, method, path, headers, body = "", ip: "127.0.0.1")
    app.handle(Lyn::Http::Request.build(method: method, path: path, headers: headers, body: body, remote_addr: ip))
  end

  def overview(app, headers, **opts) = ask(app, "GET", "/_lyn/studio/api/overview", { "X-Lyn-Studio" => "1" }.merge(headers), **opts)
  def schema(app, headers, **opts) = ask(app, "GET", "/_lyn/admin/api/schema", { "X-Lyn-Admin" => "1" }.merge(headers), **opts)
  def sign_in_page(app, headers, **opts) = ask(app, "GET", "/_lyn/admin/login", headers, **opts)

  def quick_sign_in(app, headers, **opts)
    ask(app, "POST", "/_lyn/admin/api/dev-login", { "X-Lyn-Admin" => "1", "Content-Type" => "application/json" }.merge(headers), '{"id":1}', **opts)
  end

  def test_addresses_and_hosts
    ["127.0.0.1", "127.8.9.10", "::1", "0:0:0:0:0:0:0:1", "::ffff:127.0.0.1", " 127.0.0.1 ", "localhost"].each { |ip| assert Visitor.loopback?(ip), ip }
    ["", nil, "128.0.0.1", "10.0.0.1", "0.0.0.0", "::", "::2", "::ffff:10.0.0.1", "::127.0.0.1", "2001:db8::1", "127.0.0.1.evil.test",
     "127.1", "2130706433", "127.0.0.1/8", "unknown"].each { |ip| refute Visitor.loopback?(ip), ip.inspect }
    ["localhost", "LOCALHOST:8080", "a.localhost", "127.0.0.1:80", "[::1]", "[::1]:80", "::1"].each { |host| assert Visitor.local_host?(host), host }
    ["", nil, ":80", "[]", "[::1", "evil.test", "localhost.evil.test", "evillocalhost", "localhost@evil.test", "192.168.1.5", "0.0.0.0", "[2001:db8::1]"].each do |host|
      refute Visitor.local_host?(host), host.inspect
    end
    { "192.0.2.1" => "192.0.2.1", "192.0.2.1:4711" => "192.0.2.1", " \"[2001:db8::1]:4711\" " => "2001:db8::1", "2001:db8::1" => "2001:db8::1",
      "unknown" => nil, "_hidden" => nil, "1.2.3.4 5.6.7.8" => nil, "\"127.0.0.1:" => nil, "999.1.1.1" => nil, "127.0.0.0/8" => nil, "fe80::1%en0" => nil, "" => nil, "a.test:80" => nil }.each do |hop, address|
      address.nil? ? assert_nil(Visitor.hop_address(hop), hop) : assert_equal(address, Visitor.hop_address(hop), hop)
    end
  end

  def test_headers_under_every_name
    TUNNELS.each do |what, headers|
      assert Visitor.remote_header(headers), what
      refute Visitor.local?("127.0.0.1", headers), what
    end
    LOCAL.each do |what, headers|
      assert_nil Visitor.remote_header(headers), what
      assert Visitor.local?("::1", headers), what
      refute Visitor.local?("192.168.1.20", headers), "headers never make somebody elsewhere local: #{what}"
      refute Visitor.local?("", headers), "no address: #{what}"
    end
    # Two spellings of a name: the one a visitor sends doesn't hide the one a tunnel adds
    ["X_Forwarded_For", "X.Forwarded.For", "x-forwarded_for"].each do |name|
      assert_equal "X-Forwarded-For: 203.0.113.9", Visitor.remote_header({ name => "127.0.0.1", "X-Forwarded-For" => "203.0.113.9" })
      assert_equal "X-Forwarded-For: 203.0.113.9", Visitor.remote_header({ "x-forwarded-for" => "127.0.0.1", name => "203.0.113.9" })
    end
    assert_equal "X-Original-Forwarded-For: 203.0.113.9", Visitor.remote_header({ "X-Original-Forwarded-For" => "203.0.113.9", "X-Forwarded-For" => "127.0.0.1" })
    assert_nil Visitor.remote_header({ "X-Original-Forwarded-For" => "127.0.0.1" })
    # The first in a fixed order, not the order they came in
    assert_equal "X-Forwarded-For: 203.0.113.9", Visitor.remote_header({ "x-real-ip" => "198.51.100.1", "x-forwarded-for" => "203.0.113.9" })
    # The name the app is known by, passed on by a local proxy
    assert_nil Visitor.remote_header({ "host" => "myapp.test", "x-forwarded-host" => "myapp.test:443" })
    assert_nil Visitor.remote_header({ "host" => "myapp.test", "x-forwarded-host" => "localhost:8080" })

    assert_equal "", Visitor.reason({})
    assert_includes Visitor.reason({ "x-forwarded-for" => "203.0.113.9" }), "(X-Forwarded-For: 203.0.113.9)"
    assert_operator Visitor.reason({ "x-forwarded-for" => "9" * 5000 }).length, :<, 400
    assert Visitor.reason({ "x-forwarded-for" => "\xFF\xFE".b }).valid_encoding?
  end

  def test_studio_and_the_hot_reloader_stay_here
    app = make_app
    fingerprint = ->(headers) { ask(app, "GET", "/_lyn/hmr", headers).status }
    LOCAL.each { |what, headers| assert_equal [200, 200], [overview(app, headers).status, fingerprint.(headers)], what }
    ENV["LYN_STUDIO_HOSTS"] = "abc.example-tunnel.dev,,myapp.test"
    TUNNELS.each { |what, headers| assert_equal [403, 403], [overview(app, headers).status, fingerprint.(headers)], what }
    assert_includes parse(overview(app, TUNNELS["X-Real-IP"]))["error"], "X-Real-Ip: 203.0.113.9", "says why"
    assert_equal 200, overview(app, { "host" => "myapp.test", "x-forwarded-for" => "127.0.0.1", "x-forwarded-host" => "myapp.test" }).status, "behind a local proxy"
    ["evil.test", "[::1", ":80", "[]", "localhost.evil.test"].each { |host| assert_equal 403, overview(app, { "host" => host }).status, host }
    ["192.168.1.20", "", "unknown"].each { |ip| assert_equal 403, overview(app, LOCAL["localhost"], ip: ip).status, "from #{ip.inspect}" }
  end

  # Bytes that aren't UTF-8, a NUL, a Sec-Fetch-Site that browsers don't have: refused, and never an error of the app
  def test_headers_that_no_browser_sends
    app = make_app
    { "Host" => ["\xFF", "\xFF.localhost", "localhost\0", "evil.test\0.localhost"], "Origin" => ["\xFF", "http://\xFF", "null\0", "http://localhost\0", "http://[::1"],
      "Sec-Fetch-Site" => ["\xFF", "same-origin\0"] }.each do |name, values|
      values.product([Encoding::UTF_8, Encoding::BINARY]).each do |value, encoding|
        headers = LOCAL["localhost"].merge(name.downcase => value.dup.force_encoding(encoding))
        %w[/_lyn/studio /_lyn/studio/api/overview /_lyn/hmr].each { |path| assert_equal 403, ask(app, "GET", path, headers).status, "#{path} #{name}: #{value.inspect}" }
        next if name == "Origin" && value == "http://[::1" # (the console looks at Origin only where something is done)
        %w[/_lyn/admin /_lyn/admin/login /_lyn/admin/api/schema].each { |path| assert_equal 403, ask(app, "GET", path, headers).status, "#{path} #{name}: #{value.inspect}" }
      end
    end
    assert_equal 403, overview(app, LOCAL["localhost"].merge("sec-fetch-site" => "junk")).status
    ["same-origin", "same-site", "none", " None "].each { |site| assert_equal 200, overview(app, LOCAL["localhost"].merge("sec-fetch-site" => site)).status, site }
    ["\xFF", "application/json; charset=\xFF", "multipart/form-data; boundary=\xFF"].each do |type|
      res = app.handle(request("POST", "/", headers: { "Content-Type" => type }, body: "x"))
      refute_equal 500, res.status, type.inspect
    end
  end

  def test_the_console_without_a_password_stays_here
    app = make_app
    LOCAL.each { |what, headers| assert_equal 200, schema(app, headers).status, what }
    TUNNELS.each { |what, headers| assert_equal 403, schema(app, headers).status, what }
    ENV["LYN_ADMIN_HOSTS"] = "abc.example-tunnel.dev,myapp.test"
    refused = schema(app, TUNNELS["its own name"])
    assert_equal 403, refused.status, "an allowed name isn't an allowed visitor"
    assert_includes parse(refused)["error"], "X-Forwarded-For: 203.0.113.9"
    assert_equal 200, schema(app, { "host" => "myapp.test" }).status, "a name from /etc/hosts works"
    assert_equal 403, schema(app, LOCAL["localhost"], ip: "192.168.1.20").status
  end

  def test_quick_sign_in_is_only_for_this_computer
    users_table!
    app = make_app
    LOCAL.each do |what, headers|
      assert_includes sign_in_page(app, headers).body_string, "maya@example.com", what
      assert_equal 200, quick_sign_in(app, headers).status, what
    end
    [nil, "abc.example-tunnel.dev, evil.test"].each do |allowed|
      ENV["LYN_ADMIN_HOSTS"] = allowed
      TUNNELS.merge("DNS rebinding" => { "host" => "evil.test" }, "a LAN name" => { "host" => "192.168.1.5" }).each do |what, headers|
        refute_includes sign_in_page(app, headers).body_string, "maya@example.com", "#{what} (#{allowed})"
        res = quick_sign_in(app, headers)
        assert_equal [403, nil], [res.status, res.headers["set-cookie"]], "#{what} (#{allowed})"
      end
    end
  end

  def test_a_configured_password_is_the_only_way_in
    users_table!
    { "LYN_ADMIN_PASSWORD" => "supersecret", "LYN_ADMIN_PASSWORD_HASH" => Lyn::Auth.hash_password("supersecret") }.each do |name, value|
      ENV["LYN_ADMIN_HOSTS"] = "abc.example-tunnel.dev"
      ENV[name] = value
      app = make_app
      LOCAL.merge(TUNNELS).each do |what, headers|
        refute_includes sign_in_page(app, headers).body_string, "maya@example.com", "#{name}: #{what}"
        assert_equal 403, quick_sign_in(app, headers).status, "#{name}: #{what}"
      end
      # The password itself works through the tunnel
      headers = TUNNELS["its own name"].merge("X-Lyn-Admin" => "1", "Content-Type" => "application/json")
      res = ask(app, "POST", "/_lyn/admin/api/login", headers, '{"email":"admin","password":"supersecret"}')
      assert_equal 200, res.status, "#{name}: #{res.body_string}"
      assert_equal 200, schema(app, headers.merge("Cookie" => cookie_of(res))).status, name
      ENV.delete(name)
    end
  end

  def test_quick_sessions_stay_here
    users_table!
    app = make_app
    cookie = cookie_of(quick_sign_in(app, LOCAL["localhost"]))
    here = LOCAL["localhost"].merge("Cookie" => cookie)
    panel = app.instance_variable_get(:@admin_panel)
    user = ->(headers) { panel.session_user(Lyn::Http::Request.build(path: "/", headers: headers)) }
    assert_equal ["Maya", 200], [user.(here)["name"], schema(app, here).status]
    TUNNELS.each { |what, headers| assert_nil user.(headers.merge("Cookie" => cookie)), "its cookie used elsewhere: #{what}" }
    assert_equal 403, schema(app, TUNNELS["Host rewritten"].merge("Cookie" => cookie)).status

    # A session from before they said how they were made may be one that a tunnel's visitor got
    name, token = cookie.split("=", 2)
    data = Lyn::Auth.verify_token(token, purpose: Lyn::AdminPanel::SESSION_PURPOSE).except("_exp", "_quick")
    assert_equal 401, schema(app, here.merge("Cookie" => "#{name}=#{Lyn::Auth.sign_token(data, purpose: Lyn::AdminPanel::SESSION_PURPOSE, ttl: 60)}")).status

    # Signed in with a password, a visitor may be anywhere
    app = make_app(admin: { require_login: true, authenticate: ->(name, password, _request) { password == "pw" && { "id" => 7, "name" => name, "role" => "admin" } } })
    res = ask(app, "POST", "/_lyn/admin/api/login", LOCAL["localhost"].merge("X-Lyn-Admin" => "1", "Content-Type" => "application/json"), '{"email":"ops","password":"pw"}')
    [LOCAL["localhost"], TUNNELS["its own name"]].each { |headers| assert_equal 200, schema(app, headers.merge("Cookie" => cookie_of(res))).status }
  end

  # What limits count by: an address with a port is that address, whatever the port
  def test_the_port_of_a_hop_does_not_make_another_client
    ip = ->(value) { Lyn::Http::Request.build(path: "/", headers: { "X-Forwarded-For" => value }).remote_ip }
    assert_equal ["203.0.113.9"] * 3, ["203.0.113.9:4711", "203.0.113.9:4712", "9.9.9.9, 203.0.113.9:4713, 127.0.0.1:80"].map(&ip)
    assert_equal "2001:db8::7", ip.("[2001:db8::7]:4711")
    assert_equal "unknown", ip.("9.9.9.9, unknown"), "nothing further to the left is believed"
  end

  # config.trusted_proxies says whose X-Forwarded-For names the client (the default: the whole private network). Who the
  # developer is starts from the connection, or anybody in the network could write 127.0.0.1 there
  def test_a_trusted_proxy_does_not_make_a_developer
    users_table!
    ENV["LYN_STUDIO_HOSTS"] = ENV["LYN_ADMIN_HOSTS"] = "192.168.1.5"
    [nil, ["192.168.0.0/16"], ["0.0.0.0/0", "::/0"]].each do |trusted|
      app = make_app
      app.project.config.trusted_proxies = trusted if trusted
      ["localhost", "192.168.1.5"].product(["127.0.0.1", "::1", "127.0.0.1, 127.0.0.1", "localhost"]).each do |host, claimed|
        headers = { "host" => host, "x-forwarded-for" => claimed, "x-real-ip" => "127.0.0.1", "forwarded" => "for=127.0.0.1" }
        what = "#{trusted.inspect} #{host} #{claimed}"
        assert_equal 403, overview(app, headers, ip: "192.168.1.20").status, what
        assert_equal 403, ask(app, "GET", "/_lyn/hmr", headers, ip: "192.168.1.20").status, what
        assert_equal 403, schema(app, headers, ip: "192.168.1.20").status, what
        res = quick_sign_in(app, headers, ip: "192.168.1.20")
        assert_equal [403, nil], [res.status, res.headers["set-cookie"]], what
      end
      assert_equal 200, overview(app, { "host" => "localhost", "x-forwarded-for" => "127.0.0.1" }).status, "and none is needed here"
    end
  end

  # A server in front that writes the address of a header into REMOTE_ADDR: the headers still say who it is for
  def test_headers_count_whatever_the_peer_is
    app = make_app
    ["127.0.0.1", "::1"].each do |peer|
      assert_equal 403, overview(app, { "host" => "localhost", "x-forwarded-for" => "127.0.0.1, 203.0.113.9" }, ip: peer).status
      assert_equal 403, overview(app, { "host" => "localhost", "x-forwarded-for" => "203.0.113.9, 127.0.0.1" }, ip: peer).status
    end
  end

  LAN = Socket.ip_address_list.find { |a| a.ipv4? && !a.ipv4_loopback? }&.ip_address

  # A client that resets its connection has no address any more, though its request can still be read
  def test_a_request_from_a_connection_that_is_gone_is_dropped
    skip "this machine has no address but 127.0.0.1" unless LAN
    app = make_app({ "ui/api/mark.lynr" => "route \"/api/mark\"\ndef mark(req)\n  File.write(#{File.join(@dir, 'marked').inspect}, req.remote_ip)\n  {}\nend\n" })
    server = Lyn::Http::DevServer.new(app)
    TCPServer.open("0.0.0.0", 0) do |listening|
      ask_for = lambda do |reset|
        client = TCPSocket.new(LAN, listening.addr[1])
        sock = listening.accept
        client.write("GET /api/mark HTTP/1.1\r\nHost: localhost\r\n\r\n")
        sleep 0.05
        client.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack("ii")) if reset
        client.close if reset
        sleep 0.05
        server.send(:serve_client, sock)
        assert sock.closed?
        client.close
      end
      ask_for.(true)
      refute_path_exists File.join(@dir, "marked"), "it counted as a request from this machine"
      ask_for.(false)
      assert_equal LAN, File.read(File.join(@dir, "marked"))
    end
  end

  # With raw sockets, to the server as `lynr serve` starts it on every address of this machine
  def test_real_requests
    make_app
    serve(@dir, "--host=0.0.0.0") do |_call, _log, port|
      status = lambda do |*lines, from: "127.0.0.1", host: "localhost:#{port}"|
        TCPSocket.open(from, port) do |sock|
          sock.write(["GET /_lyn/studio/api/overview HTTP/1.1", "Host: #{host}", "X-Lyn-Studio: 1", *lines].join("\r\n") + "\r\n\r\n")
          sock.read[/\AHTTP\/1\.1 (\d+)/, 1].to_i
        end
      end
      assert_equal 200, status.(), "the developer"
      assert_equal 200, status.("X-Forwarded-For: 127.0.0.1", "X-Forwarded-Host: localhost:#{port}"), "behind a local proxy"
      ["X_Forwarded_For", "X.Forwarded.For", "x-forwarded_for", "X-Forwarded-For"].each do |name|
        assert_equal 403, status.("X-Forwarded-For: 203.0.113.9", "#{name}: 127.0.0.1"), "#{name} last"
        assert_equal 403, status.("#{name}: 127.0.0.1", "X-Forwarded-For: 203.0.113.9"), "#{name} first"
      end
      ["X-Real-IP: 203.0.113.9", "CF-Connecting-IP: 203.0.113.9", "Forwarded: for=203.0.113.9", "X-Forwarded-Host: abc.example-tunnel.dev"].each do |line|
        assert_equal 403, status.(line), line
      end
      assert_equal 403, status.(host: "\xFF.localhost"), "a Host that isn't text"
      assert_equal 200, status.("Content-Type: \xFF"), "broken bytes in a header that is only read"
      assert_equal 400, status.("X-A: b", " c", "X-Forwarded-For: 203.0.113.9"), "after a folded line"
      assert_equal 400, status.("X-A", "X-Forwarded-For: 203.0.113.9"), "after a line without a colon"
      if LAN
        assert_equal 403, status.(from: LAN), "from the network, as localhost"
        assert_equal 403, status.("X-Forwarded-For: 127.0.0.1", "X-Real-IP: 127.0.0.1", from: LAN)
      end
    end
  end
end
