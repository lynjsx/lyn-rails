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

  def processes_with(marker)
    `ps -A -o command=`.lines.grep(/#{marker}/).reject { |l| l.include?("ps -A") }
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
    assert_empty names - Lyn::RemoteDemo::ENV_KEYS - %w[HOME TMPDIR __CF_USER_TEXT_ENCODING], "only the allowed names"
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

  def test_a_demo_that_never_ends_is_stopped_with_everything_it_started
    marker = "lyn_demo_leftover_#{Process.pid}_#{rand(1_000_000)}"
    source = shows("Process.spawn('#{RbConfig.ruby}', '-e', 'sleep 60', '#{marker}'); sleep")
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    e = assert_raises(Lyn::RemoteDemo::Error) { page(source, time_limit: 2) }
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0, :<, 10
    assert_match(/longer than 2 seconds/, e.message)
    assert_empty processes_with(marker)
  end

  # It finished, but left a process holding its output open: the answer doesn't wait for that one
  def test_a_process_left_behind_neither_delays_the_page_nor_survives
    marker = "lyn_demo_background_#{Process.pid}_#{rand(1_000_000)}"
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    html = page(shows("Process.spawn('#{RbConfig.ruby}', '-e', 'sleep 60', '#{marker}').positive?"))
    assert_includes html, "<pre>true</pre>"
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0, :<, 15
    assert_empty processes_with(marker)
  end

  # One in a session of its own isn't in the group that is stopped. The answer doesn't wait for it either, nor does the
  # time limit when the demo itself never answers
  def test_a_process_that_leaves_the_group_does_not_hold_studio
    escaped = File.join(@dir, "escaped")
    leave = "fork { Process.setsid; File.write('#{escaped}', Process.pid.to_s); sleep 60 }; sleep 0.05 until File.size?('#{escaped}')"
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_includes page(shows("#{leave}; 'shown'")), "<pre>shown</pre>"
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0, :<, 15
    Process.kill(:KILL, File.read(escaped).to_i)
    File.delete(escaped)
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_match(/longer than 3 seconds/, assert_raises(Lyn::RemoteDemo::Error) { page(shows("#{leave}; sleep"), time_limit: 3) }.message)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0, :<, 10
    Process.kill(:KILL, File.read(escaped).to_i)
    File.delete(escaped)
  ensure
    Process.kill(:KILL, File.read(escaped).to_i) if File.size?(escaped)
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
           "b/Dies.lynr" => shows("warn 'last words'; Process.kill(:KILL, Process.pid); sleep"),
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
    log = File.join(@dir, "runs.log")
    source = shows("File.write('#{log}', \"in\\n\", mode: 'a'); sleep 0.4; File.write('#{log}', \"out\\n\", mode: 'a'); 'ok'")
    pages = 3.times.map { Thread.new { page(source, key: "same") } }.map(&:value)
    assert_equal 3, pages.count { |html| html.include?("<pre>ok</pre>") }
    assert_equal %w[in out] * 3, File.readlines(log, chomp: true), "one after the other"
    assert_empty Lyn::RemoteDemo.instance_variable_get(:@locks), "and nothing is remembered about them"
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
