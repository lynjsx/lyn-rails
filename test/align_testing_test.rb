# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require_relative "../lib/lyn_rails"

# The test tools apps get: AppTester's live helpers, and the headless browser (Lyn::Testing::Browser, needs node).
class AlignTestingTest < Minitest::Test
  Fail = Lyn::Testing::AssertionError

  PAGE = <<~'LYNR'
    def save_note(text)
      raise Lyn::RpcError.new("Too short", 422) if text.length < 3
      ($align_notes ||= []) << text
      live_notify("notes")
      $align_notes.dup
    end

    def all_notes
      $align_notes.dup
    end

    def Index(tab: "all")
      notes = live("notes", all_notes())
      text = state("")
      size = state("M")
      urgent = state(false)
      problem = state("")
      dragged = state("")
      Page.title("Notes (#{notes.length})")
      save = -> do
        problem = ""
        save_note(text)
        text = ""
      rescue Lyn::RpcError => e
        problem = e.message
      end
      return <main>
        <p id="tab">{tab}</p>
        <input class="text wide" value={text} onInput={->(e) { text = e.target.value }} />
        <select id="size" value={size} onChange={->(e) { size = e.target.value }}><option>S</option><option>M</option><option value="L">Large</option></select>
        <input type="checkbox" checked={urgent} onChange={->(e) { urgent = e.target.checked }} />
        <button onClick={save}>Add</button>
        <p id="summary">{size} {urgent ? "urgent" : "calm"} {problem}</p>
        <ul class="list">{notes.map { |n| <li key={n} draggable="true" onDragStart={-> { dragged = n }}>{n}</li> }}</ul>
        <div id="bin" onDragOver={->(e) { e.preventDefault() }} onDrop={-> { text = "dropped " + dragged }}>bin</div>
        <a href="/about">About</a>
      </main>
    end
  LYNR

  ABOUT = <<~'LYNR'
    route "/hello", method: "POST"
    def hello(name, color)
      res = Lyn::Http::Response.redirect("/about?greet=#{name}-#{color}")
      res.add_header("set-cookie", "seen=#{name}; Path=/")
      res
    end

    route "/whoami", method: "GET"
    def whoami(request)
      { "seen" => request.cookies["seen"] }
    end

    def About(greet: "nobody")
      Page.title("About")
      return <section><h1>Hello {greet}</h1>
        <form method="post" action="/hello"><input name="name" /><select name="color"><option>red</option><option>blue</option></select><button>Greet</button></form>
      </section>
    end
  LYNR

  BROKEN = <<~'LYNR'
    def out_of_order
      raise "wires crossed"
    end

    def Broken
      n = state(0)
      return <button onClick={-> { n = out_of_order() }}>Break {n}</button>
    end
  LYNR

  def setup
    @dir = Dir.mktmpdir("lyn-testing")
    Lyn::Live.reset!
    Lyn::Live.channel("notes")
    Lyn::Live.channel("secret") { |user, _ch| user && user["admin"] }
    $align_notes = ["first"]
    FileUtils.mkdir_p(File.join(@dir, "ui/pages"))
    { "index" => PAGE, "about" => ABOUT, "broken" => BROKEN }.each { |n, code| File.write(File.join(@dir, "ui/pages/#{n}.lynr"), code) }
    File.write(File.join(@dir, "lyn.json"), JSON.generate("sources" => ["ui"], "pages" => "ui/pages"))
    @t = Lyn::Testing::AppTester.from_config(@dir)
  end

  def teardown
    @browser&.close
    Lyn::Live.reset!
    FileUtils.rm_rf(@dir)
  end

  def test_live_helpers_see_what_the_acting_user_would
    events = @t.assert_live("notes") { @t.rpc("save_note", ["hello"]).assert_ok }
    assert_equal ["notes"], events.map { |e| e["channel"] }
    assert_raises(Fail) { @t.assert_live("notes") { nil } }
    @t.assert_no_live("notes") { @t.rpc("all_notes") }
    @t.assert_no_live("secret") { Lyn::Live.notify("secret", "x") } # a guest may not hear it
    @t.acting_as({ "admin" => true }).assert_live("secret") { Lyn::Live.notify("secret", "x") }
    assert_raises(Fail) { @t.assert_no_live("secret") { Lyn::Live.notify("secret", "x") } }
    assert_equal 404, @t.delete_json("/nothing").status
  end

  def test_browser_types_clicks_calls_the_server_and_follows_live
    @browser = b = @t.browser("/?tab=mine")
    b.assert_title("Notes (1)").assert_text("#tab", "mine").assert_see("first").assert_path("/?tab=mine")
    b.fill("input.text", "ab").click("Add")
    b.assert_text("#summary", "Too short")
    b.fill("input.wide", "Buy milk").click("Add")
    assert_equal ["first", "Buy milk"], $align_notes
    b.live.assert_see("Buy milk").assert_title("Notes (2)")
    $align_notes << "from elsewhere"
    Lyn::Live.notify("notes")
    b.assert_dont_see("from elsewhere").live.assert_see("from elsewhere")
    assert_equal ["first", "Buy milk", "from elsewhere"], b.all("ul.list li").map(&:text)

    b.select("#size", "Large").check("input[type=\"checkbox\"]").assert_text("#summary", "L urgent")
    b.uncheck("input[type=\"checkbox\"]").assert_text("#summary", "calm")
    b.drag(".list li", "#bin")
    assert_equal "dropped first", b.find("main input.text").value
    b.assert_no_errors
  end

  def test_browser_navigates_submits_forms_and_keeps_cookies
    @browser = b = @t.browser("/")
    b.click("About").assert_path("/about").assert_title("About").assert_see("Hello nobody")
    b.back.assert_path("/").assert_see("first")
    b.visit("/about").fill("input[name=\"name\"]", "Ada").select("select", "blue").click("Greet")
    b.assert_path("/about?greet=Ada-blue").assert_see("Hello Ada-blue")
    b.visit("/whoami").assert_see('{"seen":"Ada"}')
    assert_equal 404, b.visit("/nope").status
  end

  def test_browser_failures_say_what_is_wrong
    @browser = b = @t.browser("/")
    assert_match(/Expected to see "nowhere" on \/\. The page says: .*first/, assert_raises(Fail) { b.assert_see("nowhere") }.message)
    assert_match(/No element with the text|No element "Nope"/, assert_raises(Fail) { b.click("Nope") }.message)
    assert_raises(Fail) { b.find("#nothing") }
    @t.app.project.config.error_logger = nil
    b.visit("/broken").click("Break 0")
    assert_raises(Fail) { b.assert_no_errors }
    refute_empty b.errors
    b.close
    assert_raises(Fail) { b.click("Break 0") }
  end
end
