# frozen_string_literal: true

require_relative "support/dev_app"

# What goes over the connection itself: a redirect's address, a request that ends too early, and an answer that comes
# before the request was read to its end.
class AddressesOverTheSocketTest < Minitest::Test
  include DevApp

  PAGE = <<~LYNR
    def Index(to: "")
      Page.redirect(to) unless to.to_s.empty?
      <p>Home</p>
    end
  LYNR
  ENDPOINT = <<~LYNR
    route "/api/go"
    def go(req)
      return Lyn::Http::Response.new("", status: 302, headers: { "location" => req.query["next"].to_s }) if req.query["bare"]
      Lyn::Http::Response.redirect(req.query["next"].to_s)
    end
  LYNR

  def head_of(port, target)
    sock = TCPSocket.new("127.0.0.1", port)
    sock.timeout = 10
    sock.write("GET #{target} HTTP/1.1\r\nHost: localhost\r\n\r\n")
    sock.read.b.split("\r\n\r\n", 2).first
  ensure
    sock&.close
  end

  def test_a_redirects_address_is_sent_in_ascii
    make_app({ "ui/pages/index.lynr" => PAGE, "ui/api/go.lynr" => ENDPOINT })
    serve do |port|
      ["/?to=", "/api/go?next=", "/api/go?bare=1&next="].each do |path|
        { "/%C4%AF/other.example" => "/%C4%AF/other.example", "/%C4%8D%C4%8A" => "/%C4%8D%C4%8A", "/%C4%8D%C4%8Ax-made:%201" => "/%C4%8D%C4%8Ax-made: 1" }.each do |given, sent|
          head = head_of(port, "#{path}#{given}")
          assert_match(%r{\AHTTP/1\.1 302 }, head, path)
          assert_equal ["location: #{sent}"], head.split(/[\r\n]+/n).grep(/location/i), "#{path}#{given}"
          assert head.ascii_only?, head
          refute_match(/^x-made/in, head)
        end
      end
    end
  end

  def test_the_address_is_encoded_once_and_other_headers_stay_whole
    response = Lyn::Http::Response
    assert_equal "/%C4%8D?q=%20a%25", response.redirect("/\u010D?q=%20a%25").headers["location"]
    assert_equal "/caf%C3%A9", response.redirect("/caf\u00e9".encode("ISO-8859-1")).headers["location"]
    assert_equal "/%FF", response.redirect("/\xFF".b).headers["location"]
    by_hand = response.new("", status: 302)
    by_hand.headers["Location"] = "/\u010D\r\nx-made: 1"
    assert_equal "/%C4%8Dx-made: 1", by_hand.to_rack[1]["Location"]
    named = response.new("x")
    named["x-name"] = "\u010A"
    assert_equal "\u010A", named.headers["x-name"]
    [" //other.example", "\t/x", "\u0000/x", " /x", "\u007f/x", "//other.example", "/\\other.example"].each do |address|
      refute response.local_url?(address), address.inspect
      assert_raises(ArgumentError, address.inspect) { response.redirect(address) }
    end
    ["/x", "x", "?a=1", "#f", ""].each { |address| assert response.local_url?(address), address.inspect }
  end

  def test_a_request_that_ends_too_early_reaches_no_code_of_the_app
    make_app({ "ui/api/save.lynr" => "route \"/api/save\", method: \"POST\"\ndef save(req)\n  File.write(#{File.join(@dir, 'saved').inspect}, \"1\")\n  { ok: true }\nend\n" })
    serve do |port|
      sock = TCPSocket.new("127.0.0.1", port)
      sock.timeout = 10
      sock.write("POST /api/save HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: 40\r\n\r\n{\"amount\": 1")
      sock.close_write
      assert_match(%r{\AHTTP/1\.1 400 }, sock.read)
      sock.close
      refute_path_exists File.join(@dir, "saved")
      assert_equal 200, raw(port, "POST /api/save HTTP/1.1", "Host: localhost", body: '{"amount": 1}').first
      assert_path_exists File.join(@dir, "saved")
    end
  end

  # A connection closed while the client still sends is reset, and the client may lose the answer with it
  def test_an_answer_before_the_whole_request_was_read_arrives
    make_app
    serve do |port|
      { "Content-Length: 50000000\r\n" => 413, "Transfer-Encoding: chunked\r\n" => 501, "Bad Name: x\r\n" => 400,
        "Expect: something\r\nContent-Length: 9\r\n" => 417, "X-Long: #{'x' * 9000}\r\n" => 431 }.each do |header, status|
        sock = TCPSocket.new("127.0.0.1", port)
        sock.timeout = 10
        sock.write("POST / HTTP/1.1\r\nHost: localhost\r\n#{header}\r\n")
        20.times do
          sock.write("y" * 100_000)
          sleep 0.005
        end
        sock.close_write
        assert_match(%r{\AHTTP/1\.1 #{status} }, sock.read, header[0, 40])
      ensure
        sock&.close
      end
    end
  end

  # Sends for longer than the server waits for a silent client, and reads last
  def test_an_early_answer_reaches_a_slow_sender
    make_app
    serve do |port|
      sock = TCPSocket.new("127.0.0.1", port)
      sock.timeout = 10
      sock.write("POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 50000000\r\n\r\n")
      16.times do
        sock.write("y" * 10_000)
        sleep 0.25
      end
      sock.close_write
      assert_match(%r{\AHTTP/1\.1 413 }, sock.read)
    ensure
      sock&.close
    end
  end

  def test_an_early_answer_waits_only_a_moment_for_the_client
    server = Lyn::Http::DevServer.new(nil)
    ours, theirs = UNIXSocket.pair
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    server.send(:read_on, ours, seconds: 0.2)
    assert_in_delta 0.2, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, 0.15
    theirs.write("x" * 5000)
    server.send(:read_on, ours, left: 1000)
    ours.close
    assert_nil server.send(:read_on, ours), "a connection that is gone"
  ensure
    theirs&.close
  end
end
