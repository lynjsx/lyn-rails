# frozen_string_literal: true

require_relative "support/parity_app"
require_relative "../lib/lyn/remote_demo_child"

# ui/remote/demo shows other people's code: it must not run in the app's process, see its secrets, go on forever, or
# reach Studio from the page.
class RemoteDemoTest < Minitest::Test
  include ParityApp

  COMPONENT = "def Badge(text: \"\")\n  <b class=\"badge\">{text}</b>\nend\n"
  DEMO = "def Demo\n  <Badge text=\"Hello from the kit\" />\nend\n"
  COMMIT = "a" * 40
  FRAME = { "Sec-Fetch-Site" => "same-origin", "Sec-Fetch-Dest" => "iframe" }.freeze

  # GitHub with these files at one commit
  def github(files)
    Lyn::UiRemote.fetcher = lambda do |url|
      next { status: 200, body: JSON.generate({ "sha" => COMMIT }) } if url.include?("/commits/")
      body = files[url[%r{/#{COMMIT}/(.+)\z}, 1]]
      body ? { status: 200, body: body } : { status: 404, body: "404: Not Found" }
    end
  end

  def demo(app, file: "badge/Badge.lynr", demo: "badge/Demo.lynr", headers: FRAME)
    app.handle(request("GET", "/_lyn/studio/api/ui/remote/demo?repo=acme/kit&file=#{file}&demo=#{demo}", headers: headers))
  end

  def page(source, component: COMPONENT, **limits)
    Lyn::RemoteDemo.page(name: "Badge", component: component, demo: source, **limits)
  end

  # A demo that shows what Ruby evaluates code to
  def shows(code)
    "def Demo\n  seen = (#{code})\n  <pre>{seen.to_s}</pre>\nend\n"
  end

  # What a demo gets when it tries each of these: {name => its value or the error's class}
  def tries(codes)
    list = codes.map { |name, code| "#{name.to_s.dump} => tried { #{code} }" }.join(", ")
    html = page("def tried\n  yield.inspect[0, 200]\nrescue Exception => e\n  \"\#{e.class}: \#{e.message}\"[0, 200]\nend\n" \
                "#{shows("require 'json'; JSON.generate({ #{list} })")}")
    JSON.parse(CGI.unescapeHTML(html[%r{<pre>(.*?)</pre>}m, 1]))
  end

  # The ids of the processes that the block's demos ran in
  def pids_of_demos
    pids = []
    spawn = Process.method(:spawn)
    silently { Process.define_singleton_method(:spawn) { |*args, **opts| spawn.call(*args, **opts).tap { |pid| pids << pid } } }
    yield
    pids
  ensure
    silently { Process.define_singleton_method(:spawn, spawn) }
  end

  def silently
    old, $VERBOSE = $VERBOSE, nil
    yield
  ensure
    $VERBOSE = old
  end

  def alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end

  def test_the_page_and_its_headers
    github("badge/Badge.lynr" => COMPONENT, "badge/Demo.lynr" => DEMO)
    res = demo(make_app)
    assert_equal 200, res.status, res.body_string
    assert_includes res.body_string, '<b class="badge">Hello from the kit</b>'
    csp = res.headers["content-security-policy"]
    assert_match(/(\A|; )sandbox allow-scripts(;|\z)/, csp)
    refute_includes csp, "allow-same-origin"
    assert_includes csp, "frame-ancestors 'self'"
    assert_equal ["SAMEORIGIN", "nosniff", "no-store"], res.headers.values_at("x-frame-options", "x-content-type-options", "cache-control")
    assert_empty Dir.glob(File.join(@dir, "**/studio-demos")), "nothing is left in the project"
    assert_equal 403, demo(make_app, headers: {}).status, "only in Studio's own frame"
  end

  # In its own origin the page can't load the app's scripts: it has everything it needs, and its button works
  def test_an_interactive_demo_brings_the_runtime_along
    html = page("def Demo\n  n = state(0)\n  <button onClick={-> { n += 1 }}>Clicked {n}</button>\nend\n")
    refute_match(/<script[^>]+src=/, html)
    assert_includes html, Lyn::Runtime::BrowserRuntime.asset_content("lyn.js")
    assert_includes html, "data-lyn-components"
  end

  def test_the_demo_runs_in_another_process_without_the_apps_secrets
    write(".env", "PAYMENT_KEY=sk_live_from_env_file\n")
    Lyn::Env.load(File.join(@dir, ".env"))
    ENV["LYN_APP_SECRET"] = "app-secret-of-the-developer"
    ENV["SOME_CLOUD_TOKEN"] = "cloud-token"
    html = page(shows("[Process.pid, ENV.to_h, Dir.pwd, Dir.home].inspect"))
    refute_includes html, "[#{Process.pid},"
    %w[sk_live_from_env_file app-secret-of-the-developer cloud-token PAYMENT_KEY SOME_CLOUD_TOKEN].each { |s| refute_includes html, s }
    names = html.scan(/&quot;(\w+)&quot; ?=&gt;/).flatten
    assert_includes names, "HOME"
    # (macOS adds __CF_USER_TEXT_ENCODING by itself)
    assert_empty names - Lyn::RemoteDemo::ENV_KEYS - %w[HOME TMPDIR TZ __CF_USER_TEXT_ENCODING], "only the allowed names"
    refute_includes html, Dir.pwd
    folder = html[%r{[^&;\s]*/lyn-demo-[^&;\s]*}]
    refute_nil folder, "it runs in a folder of its own"
    refute File.exist?(folder), "which is deleted"
  ensure
    ENV.delete("PAYMENT_KEY")
  end

  def test_the_demo_cannot_change_the_apps_process
    before = [$stdout, Lyn::RemoteDemo::TIME_LIMIT]
    page("module Lyn\n  def self.hijacked?\n    true\n  end\nend\ndef Demo\n  <p>x</p>\nend\n")
    refute_respond_to Lyn, :hijacked?
    assert_equal before, [$stdout, Lyn::RemoteDemo::TIME_LIMIT]
  end

  def test_a_demo_that_never_ends_is_stopped
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    pids = pids_of_demos do
      ["sleep", "nil while true", "trap(:TERM) { }; Thread.new { loop { } }; sleep"].each do |code|
        e = assert_raises(Lyn::RemoteDemo::Error, code) { page(shows(code), time_limit: 1.5) }
        assert_match(/longer than 1.5 seconds|stopped before it was rendered/, e.message)
      end
    end
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0, :<, 15
    assert_equal 3, pids.length
    pids.each { |pid| refute alive?(pid) }
  end

  # Whoever can push to the repository could otherwise read the developer's files, or call Studio's own API
  def test_no_way_out_of_the_demos_process
    secret = write("private.txt", "the developer's own")
    server = TCPServer.new("127.0.0.1", 0)
    socket = File.join(Dir.tmpdir, "lyn-t-#{Process.pid}.sock")
    unix = UNIXServer.new(socket)
    out = File.join(@dir, "made")
    got = tries(
      read: "File.read(#{secret.dump})", io_read: "IO.read(#{secret.dump})", list: "Dir.children(#{@dir.dump})", list_home: "Dir.children(#{Dir.home.dump})",
      passwd: "File.read('/etc/passwd')", load: "load(#{secret.dump})", open_pipe: "open('|ls')",
      write: "File.write(#{out.dump}, 'x')", write_here: "File.write('here', 'x')", write_temp: "File.write(File.join(ENV['TMPDIR'], 'x'), 'x')",
      append: "File.open(#{secret.dump}, 'a') { |f| f.write('x') }", delete: "File.delete(#{secret.dump})", rename: "File.rename(#{secret.dump}, #{out.dump})",
      mkdir: "Dir.mkdir(#{out.dump})", link: "File.symlink(#{secret.dump}, 'link')", fifo: "File.mkfifo('fifo')", chmod: "File.chmod(0o777, #{secret.dump})",
      truncate: "File.truncate(#{secret.dump}, 0)",
      tcp: "require 'socket'; TCPSocket.new('127.0.0.1', #{server.addr[1]})", raw: "Socket.tcp('127.0.0.1', #{server.addr[1]}, connect_timeout: 2)",
      unix: "UNIXSocket.new(#{socket.dump})", udp: "UDPSocket.new.send('x', 0, '127.0.0.1', #{server.addr[1]})", serve: "TCPServer.new('127.0.0.1', 0)",
      http: "Net::HTTP.get(URI('http://127.0.0.1:#{server.addr[1]}/'))", name: "Addrinfo.getaddrinfo('localhost.example', 80)",
      system: "system('/bin/echo', 'x') || raise('no')", tick: "`/bin/echo x`", spawn: "Process.spawn(RbConfig.ruby, '-e', '1')", fork: "fork { sleep 5 }",
      exec: "exec('/bin/echo', 'x')", kill: "Process.kill(0, Process.ppid)", kill_group: "Process.kill(0, #{Process.pid})"
    )
    allowed = got.reject { |_, said| said.match?(/\A(?:Errno::\w+|IOError|LoadError|SocketError|Socket::ResolutionError|NotImplementedError|RuntimeError: no|NoMethodError)/) }
    assert_empty allowed
    assert_equal "the developer's own", File.read(secret)
    refute File.exist?(out)
    assert_nil server.accept_nonblock(exception: false).then { |c| c == :wait_readable ? nil : c }, "nobody connected"
    assert_equal :wait_readable, unix.accept_nonblock(exception: false)
    got.values.each { |said| refute_includes said, "the developer" }
  ensure
    [server, unix].each { |s| s&.close }
    File.delete(socket) if socket && File.exist?(socket)
  end

  # With F_SETOWN and F_SETSIG the kernel itself sends a signal, KILL too, to any process of the same user
  def test_a_file_that_would_signal_another_process
    skip "Linux's" unless RUBY_PLATFORM.include?("linux")
    got = tries(owner: "IO.pipe[0].fcntl(8, #{Process.pid})", signal: "IO.pipe[0].fcntl(10, 9)", flags: "IO.pipe[0].fcntl(3).class")
    assert_match(/\AErrno::EPERM/, got["owner"])
    assert_match(/\AErrno::EPERM/, got["signal"])
    assert_equal "Integer", got["flags"]
  end

  # Native code isn't held by what Ruby allows, but by the operating system all the same
  def test_native_code_is_kept_in_too
    made = File.join(@dir, "native")
    said = tries(call: "require 'fiddle'; f = Fiddle::Function.new(Fiddle::Handle::DEFAULT['creat'], [Fiddle::TYPE_VOIDP, Fiddle::TYPE_INT], Fiddle::TYPE_INT); f.call(#{made.dump}, 0644)")["call"]
    assert_match(/\A(?:-1|LoadError|Errno|Fiddle)/, said)
    refute File.exist?(made)
  end

  # What a page may well use still works
  def test_what_rendering_needs_is_there
    got = tries(json: "JSON.generate({ 'a' => [1, 2.5] })", time: "Time.at(0).utc.year", local: "Time.at(1_800_000_000).strftime('%z')", date: "Date.new(2026, 1, 2).to_s",
                random: "SecureRandom.hex(4).length", hash: "Digest::SHA256.hexdigest('x')[0, 6]", utf16: "'é'.encode('UTF-16LE').bytesize",
                thread: "Thread.new { 1 }.value", queue: "q = Queue.new; Thread.new { sleep 0.05; q << 7 }; q.pop", timeout: "require 'timeout'; Timeout.timeout(2) { sleep 0.05; 3 }",
                gc: "GC.start", big: "('x' * 50_000_000).length", normal: "'é'.unicode_normalize(:nfd).length", pid: "Process.pid.positive?", tty: "$stdout.tty?")
    assert_equal({ "json" => "\"{\\\"a\\\":[1,2.5]}\"", "time" => "1970", "local" => Time.at(1_800_000_000).strftime("%z").inspect, "date" => "\"2026-01-02\"", "random" => "8",
                   "hash" => "\"2d7116\"", "utf16" => "2", "thread" => "1", "queue" => "7", "timeout" => "3", "gc" => "nil", "big" => "50000000", "normal" => "2",
                   "pid" => "true", "tty" => "false" }, got)
  end

  def test_a_demo_that_takes_too_much_memory
    e = assert_raises(Lyn::RemoteDemo::Error) { page(shows("a = []; 40.times { a << ('x' * 50_000_000) + 'y'; sleep 0.05 }; a.length")) }
    assert_match(/more than 1024 MB|failed to allocate memory|stopped before/, e.message)
  end

  # Its log is no file that it could put a link or an endless pipe in place of
  def test_much_said_on_the_standard_error_is_a_limit_too
    e = assert_raises(Lyn::RemoteDemo::Error) { page(shows("loop { warn 'x' * 10_000 }"), max_output: 100 * 1024) }
    assert_match(/larger than 100 KB/, e.message)
  end

  def test_systems_that_cannot_keep_a_demo_in_do_not_run_it
    assert_equal :sandbox, Lyn::RemoteDemo.kept_in_by("arm64-darwin25", RbConfig.ruby)
    assert_nil Lyn::RemoteDemo.kept_in_by("arm64-darwin25", File.join(@dir, "none"))
    assert_equal :filter, Lyn::RemoteDemo.kept_in_by("x86_64-linux")
    assert_nil Lyn::RemoteDemo.kept_in_by("x64-mingw-ucrt")
    asked = Lyn::RemoteDemo.method(:kept_in_by)
    silently { Lyn::RemoteDemo.define_singleton_method(:kept_in_by) { nil } }
    pids = pids_of_demos { assert_match(/Demos aren't run on this system/, assert_raises(Lyn::RemoteDemo::Error) { page(DEMO) }.message) }
    assert_empty pids
  ensure
    silently { Lyn::RemoteDemo.define_singleton_method(:kept_in_by, asked) } if asked
  end

  # macOS's profile as text (on macOS the tests above show what it does)
  def test_the_profile_allows_what_is_listed
    demo = Lyn::RemoteDemo.new(time_limit: 1, max_output: 1)
    odd = FileUtils.mkdir_p(File.join(@dir, 'a "b" \\c')).first
    rules = demo.send(:sandbox_profile, odd).lines.map(&:strip)
    assert_equal ["(version 1)", "(deny default)"], rules.first(2)
    assert_equal %w[process-exec* signal sysctl-read file-read-metadata file-read* file-write-data], rules.drop(2).map { |r| r[/\A\(allow (\S+?)\)?(?: |\z)/, 1] }
    assert_includes rules[-2], 'a \"b\" \\\\c"', "a name ends no text of the profile"
    readable = rules[-2].scan(/\(subpath "(.*?)"\)/).flatten
    assert_empty readable & ["/", Dir.home, File.dirname(odd), File.expand_path("..", __dir__), "/etc", "/private/etc", "/Users", "/home"]
    assert_equal '(allow file-write-data (literal "/dev/null"))', rules.last

    refute demo.send(:too_big?, Process.pid, "darwin")
    refute demo.send(:too_big?, 0, "darwin"), "asked a moment ago"
    ["", "x", "[1]", "null", "{"].each { |line| assert_nil demo.send(:parse, line) }
  end

  # Linux's filter as data (on Linux the tests above show what it does)
  def test_the_filter_lists_what_may_go_on
    filter = Lyn::RemoteDemoFilter
    names = filter::ALLOWED.keys
    assert_empty names & %i[open openat creat socket connect execve fork vfork kill unlink rename ptrace process_vm_readv mkdir io_uring_setup]
    %w[x86_64 aarch64].each_with_index do |machine, which|
      ops = filter.program(machine, 4711)
      run = lambda do |nr, *args, arch: filter::MACHINES[machine][1]|
        words = [nr, arch, 0, 0, *args.flat_map { |a| [a & 0xFFFFFFFF, a >> 32] }]
        at = 0
        a = 0
        loop do
          code, jt, jf, k = ops[at]
          at += 1
          case code
          when filter::LOAD then a = words[k / 4].to_i
          when filter::EQUAL then at += a == k ? jt : jf
          when filter::AT_LEAST then at += a >= k ? jt : jf
          when filter::ANY_BIT then at += (a & k).zero? ? jf : jt
          when filter::RETURN then break k
          end
        end
      end
      allow = filter::ALLOW
      refused = filter::FAIL | filter::EPERM
      filter::ALLOWED.each_value { |numbers| assert_equal allow, run.call(numbers[which]) if numbers[which] }
      # open, openat, socket, connect, execve, kill, unlinkat
      [[2, nil], [257, 56], [41, 198], [42, 203], [59, 221], [62, 129], [263, 35]].each { |n| assert_equal refused, run.call(n[which]) if n[which] }
      assert_equal [allow, refused], [run.call(filter::CLONE[which], 0x10000), run.call(filter::CLONE[which], 0x11)], "threads, not processes"
      assert_equal [allow, refused], [run.call(filter::TGKILL[which], 4711), run.call(filter::TGKILL[which], 1)]
      assert_equal [allow, refused], [run.call(filter::PRLIMIT[which], 0), run.call(filter::PRLIMIT[which], 4711)]
      assert_equal [allow, refused], [run.call(filter::IOCTL[which], 1, 0x5401), run.call(filter::IOCTL[which], 1, 0x5412)]
      assert_equal [allow, allow], [run.call(filter::FCNTL[which], 5, 1030), run.call(filter::FCNTL[which], 5, 4, 2048)]
      [8, 10, 15].each { |setting| assert_equal refused, run.call(filter::FCNTL[which], 5, setting, 4711), "who gets a file's signals, and which" }
      assert_equal filter::FAIL | filter::ENOSYS, run.call(filter::CLONE3[which])
      assert_equal filter::KILL, run.call(0, arch: 0x40000003), "another processor's numbers"
      assert_equal refused, run.call(0x40000000) if machine == "x86_64"
    end
    assert_raises(NotImplementedError) { filter.apply!("riscv64") }
    refute filter.refused?
  end

  # What the kernel is told, without telling it: on Linux too, this process stays as it is
  def test_the_filter_is_handed_to_the_kernel
    require "fiddle"
    filter = Lyn::RemoteDemoFilter
    memory = ->(address, length) { Fiddle::Pointer.new(address)[0, length] }
    [true, false].each do |works|
      calls = []
      told = -> { filter.apply!("x86_64") }
      with_stubs(filter, call: ->(*args) { calls << (args.length == 4 ? args.first(3) + [memory.(args[3], 16)] : args) }, refused?: -> { works }) do
        works ? told.call : assert_match(/does nothing/, assert_raises(NotImplementedError) { told.call }.message)
      end
      ops = filter.program("x86_64", Process.pid)
      assert_equal [[157, 38, 1, 0, 0, 0], [317, 1, 1]], [calls[0], calls[1].first(3)]
      length, address = calls[1][3].unpack("Sx6Q")
      assert_equal ops.length, length
      refute_equal 0, address
    end
    text = "a\0b".b
    assert_equal text, memory.(filter.address_of(text), 3)
    begin
      assert_equal Process.pid, filter.call(Etc.uname[:machine] == "x86_64" ? 39 : 172)
    rescue NotImplementedError
      refute_includes RUBY_PLATFORM, "linux"
    end
  end

  def with_stubs(object, **stubs)
    kept = stubs.to_h { |name, _| [name, object.method(name)] }
    silently { stubs.each { |name, block| object.define_singleton_method(name, &block) } }
    yield
  ensure
    silently { kept.each { |name, method| object.define_singleton_method(name, method) } }
  end

  def test_too_much_output_is_refused
    e = assert_raises(Lyn::RemoteDemo::Error) { page(shows("'x' * 300_000"), max_output: 100 * 1024) }
    assert_match(/larger than 100 KB/, e.message)
  end

  def test_what_a_demo_prints_is_not_the_page
    html = page(shows("puts '{\"html\":\"forged\"}'; $stdout.puts('noise'); $stdout.flush; 'real'"))
    assert_includes html, "<pre>real</pre>"
    refute_includes html, "forged"
  end

  def test_demos_that_fail_say_why
    github("b/Badge.lynr" => COMPONENT, "b/Broken.lynr" => "def Demo\n  <p>\nend\n", "b/Raises.lynr" => shows("raise 'no such thing <b>'"),
           "b/None.lynr" => "X = 1\n", "b/Exit.lynr" => shows("exit 3"), "b/Abort.lynr" => shows("exit!(3)"),
           "b/Dies.lynr" => shows("warn 'last words'; exit!(4)"),
           "b/Deep.lynr" => "def deep(n)\n  deep(n + 1)\nend\n#{shows('deep(0)')}")
    app = make_app
    { "Broken" => /could not be shown/, "Raises" => /no such thing <b>/, "None" => /no component/, "Exit" => /ended the process/,
      "Abort" => /stopped before it was rendered/, "Dies" => /It said: last words/, "Deep" => /could not be shown/ }.each do |name, why|
      res = demo(app, file: "b/Badge.lynr", demo: "b/#{name}.lynr")
      assert_equal 500, res.status, name
      assert_match why, res.body_string, name
      assert_equal "text/plain; charset=utf-8", res.headers["content-type"], "never HTML: the text is the demo's"
      assert_match(/sandbox/, res.headers["content-security-policy"])
    end
    res = demo(app, file: "b/Badge.lynr", demo: "b/Missing.lynr")
    assert_equal 500, res.status
    assert_match(/HTTP 404/, res.body_string)
    res = app.handle(request("GET", "/_lyn/studio/api/ui/remote/demo?file=b/Badge.lynr", headers: FRAME))
    assert_equal 400, res.status
    Lyn::RemoteDemo::HEADERS.each { |name, value| assert_equal value, res.headers[name], "on errors too" }
    ["../../etc/passwd", "/etc/passwd.lynr/..", "a%5C..%5Cb.lynr"].each { |f| assert_equal 500, demo(app, file: f).status, f }
  end

  def test_one_run_at_a_time_of_the_same_demo
    source = shows("t = Time.now.to_f; sleep 0.4; [t, Time.now.to_f].join(' ')")
    runs = 3.times.map { Thread.new { page(source, key: "same") } }.map { |t| t.value[%r{<pre>(.*?)</pre>}, 1].split.map(&:to_f) }.sort
    runs.each_cons(2) { |a, b| assert_operator a[1], :<=, b[0], "one after the other" }
    assert_empty Lyn::RemoteDemo.instance_variable_get(:@locks), "and nothing is remembered about them"
  end

  # A second wall: also without the sandbox or the filter its files stay empty, and it dies of too much computing
  def test_the_limits_of_the_process
    given = []
    spawn = Process.method(:spawn)
    silently { Process.define_singleton_method(:spawn) { |*args, **opts| given << opts and spawn.call(*args, **opts) } }
    page(DEMO)
    given = given.find { |opts| opts.key?(:rlimit_cpu) }
    assert_equal [10, 0, 0, true, true, true], given.values_at(:rlimit_cpu, :rlimit_fsize, :rlimit_core, :unsetenv_others, :pgroup, :close_others)
  ensure
    silently { Process.define_singleton_method(:spawn, spawn) }
  end

  # On Linux the process shuts itself in: after all files are compiled, and before a line of them runs
  def test_when_the_child_shuts_itself_in
    write("demo/lyn.json", '{"sources":["components","pages"],"pages":"pages","navigation":"mpa","cache":".cache"}')
    write("demo/components/Badge.lynr", "$demo_order << :component\n#{COMPONENT}")
    write("demo/pages/demo.lynr", "$demo_order << :demo\n#{DEMO}")
    $demo_order = []
    answer = Lyn::RemoteDemoChild.answer(File.join(@dir, "demo")) do
      $demo_order << :shut
      FileUtils.rm_rf(File.join(@dir, "demo")) # (nothing is read any more)
    end
    assert_includes answer["html"].to_s, "Hello from the kit", answer["error"]
    assert_equal :shut, $demo_order.first
    assert_equal %i[component demo shut], $demo_order.sort
    refused = Lyn::RemoteDemoChild.answer(@dir.then { |dir| write("again/pages/demo.lynr", "$demo_order << :again\n#{DEMO}") && write("again/lyn.json", '{"sources":["pages"],"pages":"pages"}') && File.join(dir, "again") }) { raise NotImplementedError, "no filter here" }
    assert_match(/could not be shown: no filter here/, refused["error"])
    refute_includes $demo_order, :again, "without the filter nothing of it runs"
  ensure
    $demo_order = nil
  end

  # The process's own file, as Lyn::RemoteDemo starts it
  def test_the_child_process
    write("demo/lyn.json", '{"sources":["components","pages"],"pages":"pages","navigation":"mpa","cache":".cache"}')
    write("demo/components/Badge.lynr", COMPONENT)
    write("demo/pages/demo.lynr", "at_exit { print 'late' }\n#{DEMO}")
    folder = File.join(@dir, "demo")
    out, _err, status = Open3.capture3(RbConfig.ruby, "-I", Lyn::RemoteDemo::LIB_DIR, Lyn::RemoteDemo::CHILD, folder)
    assert_predicate status, :success?
    assert_equal 1, out.lines.size, "one line, and nothing after it"
    assert_includes JSON.parse(out)["html"], "Hello from the kit"
    write("demo/pages/demo.lynr", DEMO)
    assert_equal JSON.parse(out), Lyn::RemoteDemoChild.answer(folder)
    write("demo/pages/demo.lynr", "def Demo\n  exit\n  <p>x</p>\nend\n")
    assert_match(/ended the process/, Lyn::RemoteDemoChild.answer(folder)["error"])
    write("demo/pages/demo.lynr", "def Demo\n  raise \"bad \\xFF byte\"\n  <p>x</p>\nend\n")
    assert_match(/could not be shown: bad . byte/, JSON.parse(JSON.generate(Lyn::RemoteDemoChild.answer(folder)))["error"])
  end
end
