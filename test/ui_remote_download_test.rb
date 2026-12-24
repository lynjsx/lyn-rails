# frozen_string_literal: true

require_relative "support/parity_app"

# The online explorer over real HTTP, with a server of this test in GitHub's place: which addresses it may ask, how
# often, how much it reads, and what it does with a repository's folders.
class UiRemoteDownloadTest < Minitest::Test
  include ParityApp

  RAW = "https://raw.githubusercontent.com/me/kit/main/"
  SHA = "0123456789abcdef0123456789abcdef01234567"

  # answers: what each connection gets, in turn (the last one for all that follow): a status and a body, :close
  def github_is(*answers)
    @requests = []
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    thread = Thread.new do
      loop do
        sock = server.accept
        head = +""
        while (line = sock.gets) && line != "\r\n" do head << line end
        @requests << head
        answer = answers.length > 1 ? answers.shift : answers.first
        unless answer == :close
          status, body = answer
          sock.write("HTTP/1.1 #{status} X\r\ncontent-length: #{body.bytesize}\r\nlocation: http://127.0.0.1:1/\r\nconnection: close\r\n\r\n#{body}")
        end
      rescue SystemCallError
        nil # it had read enough
      ensure
        sock&.close
      end
    end
    thread.report_on_exception = false
    real = Net::HTTP.method(:start)
    hosts = @hosts = []
    Net::HTTP.define_singleton_method(:start) do |host, at, **options, &block|
      hosts << [host, at, options[:use_ssl]]
      real.call("127.0.0.1", port, read_timeout: 5, &block)
    end
    yield
  ensure
    Net::HTTP.define_singleton_method(:start, real) if real
    thread&.kill
    server&.close
  end

  def download(url) = Lyn::UiRemote.send(:fetch, url)

  def test_a_file_is_read_over_tls_from_github
    github_is([200, "héllo"]) do
      answer = download("#{RAW}a%20b.lynr")
      assert_equal [200, "héllo".b], [answer[:status], answer[:body].b]
      assert_equal [["raw.githubusercontent.com", 443, true]], @hosts
      assert_match(%r{\AGET /me/kit/main/a%20b\.lynr HTTP/1\.1\r\n}, @requests.first)
      assert_match(/^user-agent: lyn-studio\r$/i, @requests.first)
      refute_match(/cookie|authorization/i, @requests.first)
    end
  end

  def test_only_githubs_two_addresses
    github_is([200, "x"]) do
      %w[http://api.github.com/x https://github.com/x https://api.github.com.evil.test/x https://169.254.169.254/latest file:///etc/passwd].each do |url|
        assert_equal "Only HTTPS to GitHub", assert_raises(Lyn::UiRemote::Error, url) { download(url) }.message
      end
      assert_empty @requests
    end
    # and none that it is sent on to
    github_is([302, ""]) { assert_equal [302, 1], [download("#{RAW}x.lynr")[:status], @requests.length] }
  end

  def test_a_server_that_is_busy_or_cuts_the_line_is_asked_again
    github_is([503, ""], [502, ""], [200, "third time"]) { assert_equal "third time", download("#{RAW}x.lynr")[:body] }
    github_is([504, ""]) do
      assert_equal 504, download("#{RAW}x.lynr")[:status]
      assert_equal 3, @requests.length, "three times, not for ever"
    end
    github_is(:close, [200, "second time"]) { assert_equal "second time", download("#{RAW}x.lynr")[:body] }
    github_is(:close) do
      error = assert_raises(Lyn::UiRemote::Error) { download("#{RAW}x.lynr") }
      assert_match(/\ACould not reach GitHub \(raw\.githubusercontent\.com\): /, error.message)
    end
    github_is([404, ""]) { assert_equal [404, 1], [download("#{RAW}x.lynr")[:status], @requests.length] }
  end

  def test_a_file_that_is_too_large
    big = "x" * (Lyn::UiRemote::MAX_BYTES + 1)
    github_is([200, big]) do
      error = assert_raises(Lyn::UiRemote::Error) { download("#{RAW}x.lynr") }
      assert_includes error.message, "is larger than #{Lyn::UiRemote::MAX_BYTES} bytes"
      assert_equal 1, @requests.length, "asking again wouldn't make it smaller"
    end
  end

  # A repository without a registry.json: its folders say what there is
  def test_the_folders_of_a_repository
    paths = %w[components/data-display/Badge/component/Badge.lynr components/data-display/Badge/demo/Demo.lynr
               components/data-display/Badge/docs/README.md components/data-display/Badge/faq/FAQ.md
               components/data-display/Badge/preview/shot.png components/data-display/Badge/preview/run.sh
               components/data-display/Empty/docs/README.md
               Card/component/Card.lyn-ui.json Loose.lynr forms/Field.lyn-ui.json forms/notes.txt .github/x.yml]
    app = make_app
    Lyn::UiRemote.fetcher = lambda do |url|
      if url.include?("/commits/") then { status: 200, body: JSON.generate("sha" => SHA) }
      elsif url.include?("registry.json") then { status: 404, body: "" }
      else { status: 200, body: JSON.generate("tree" => paths.map { |p| { "path" => p, "type" => "blob" } }) }
      end
    end
    res = app.handle(request("GET", "/_lyn/studio/api/ui/remote?refresh=1&repo=me%2Fkit", headers: { "X-Lyn-Studio" => "1" }))
    list = JSON.parse(res.body_string)
    assert_equal [200, "me/kit", SHA, "github-tree"], [res.status, *list.values_at("repo", "commit", "source")]
    items = list["items"].to_h { |i| [i["name"], i] }
    assert_equal %w[Badge Card Field Loose], items.keys.sort, "a folder without a component is none"
    base = "components/data-display/Badge"
    assert_equal ["Data Display", "#{base}/component/Badge.lynr", "#{base}/demo/Demo.lynr", "#{base}/docs/README.md", "#{base}/faq/FAQ.md", "#{base}/preview/shot.png", "lyn"],
                 items["Badge"].values_at("category", "file", "demo", "docs", "faq", "image", "kind")
    assert_equal "https://raw.githubusercontent.com/me/kit/#{SHA}/#{base}/preview/shot.png", items["Badge"]["imageUrl"]
    assert_equal ["Components", "bundle", ["components", "bundle"], nil], items["Card"].values_at("category", "kind", "tags", "imageUrl")
    assert_equal [%w[General lyn], %w[Forms bundle]], %w[Loose Field].map { |n| items[n].values_at("category", "kind") }
  end

  def test_a_component_where_no_folder_can_be
    write("ui/components", "a file")
    error = assert_raises(Lyn::UiKit::Error) { Lyn::UiKit.write_new(File.join(@dir, "ui/components/A.lynr"), "x", false) }
    assert_includes error.message, "a file is where its folder would be"
    # Written over an old one: whole or not at all
    path = write("ui/old/A.lynr", "old")
    Lyn::UiKit.write_new(path, "new", true)
    assert_equal ["new", ["A.lynr"]], [File.read(path), Dir.children(File.dirname(path))]
    FileUtils.mkdir_p(File.join(@dir, "ui/dir/B.lynr/x"))
    assert_raises(Lyn::UiKit::Error) { Lyn::UiKit.write_new(File.join(@dir, "ui/dir/B.lynr"), "new", true) }
    assert_equal ["B.lynr"], Dir.children(File.join(@dir, "ui/dir")), "nothing of it is left behind"
  end

  # What is installed is what was looked at: another content under the same commit is refused, and a lock file that
  # can't be read isn't written over
  def test_a_pinned_component_that_changed_on_the_way
    write("lyn.json", "{}")
    source = "def Badge\n  <b>x</b>\nend\n"
    Lyn::UiRemote.fetcher = ->(url) { url.include?("/commits/") ? { status: 200, body: JSON.generate("sha" => SHA) } : { status: 200, body: source } }
    to = File.join(@dir, "ui/components")
    first = Lyn::UiRemote.install_pinned("Badge.lynr", to, repo: "me/kit", branch: "main")
    assert_equal [SHA, source], [first["commit"], File.read(first["path"])]
    source = "def Badge\n  <b>other</b>\nend\n"
    error = assert_raises(Lyn::UiRemote::Error) { Lyn::UiRemote.install_pinned("Badge.lynr", to, repo: "me/kit", branch: "main", overwrite: true) }
    assert_includes error.message, "doesn't match the sha256"
    assert_includes File.read(first["path"]), "<b>x</b>"
    write("lyn-ui.lock.json", "{broken")
    error = assert_raises(Lyn::UiRemote::Error) { Lyn::UiRemote.install_pinned("Badge.lynr", File.join(@dir, "ui/two"), repo: "me/kit", branch: "main") }
    assert_includes error.message, "is not a Lyn UI lock file"
    assert_equal "{broken", read("lyn-ui.lock.json")
    ["Not a commit SHA", "notasha"].then { |message, sha| assert_includes assert_raises(Lyn::UiRemote::Error) { Lyn::UiRemote.install_pinned("Badge.lynr", to, repo: "me/kit", branch: "main", commit: sha) }.message, message }
    source = "{\"schema\":\"lyn-ui/v1\",\"name\":\"Pack\",\"source\":\"def Pack\\n  <i>p</i>\\nend\\n\"}"
    FileUtils.rm_f(File.join(@dir, "lyn-ui.lock.json"))
    pack = Lyn::UiRemote.install_pinned("Pack.lyn-ui.json", to, repo: "me/kit", branch: "main")
    assert_equal "def Pack\n  <i>p</i>\nend\n", File.read(pack["path"])
    assert_equal ["ui/components/Pack.lynr"], JSON.parse(read("lyn-ui.lock.json"))["components"].keys
  end
end
