# frozen_string_literal: true

require_relative "support/parity_app"

# What a visitor typed or chose in a served page before its scripts ran, in inputs inside a block: it stays when the
# server wrote the input for the state's value. The page is served by an App and run by js/typed-before.js (lyn-php's),
# in the gem's small DOM and in jsdom, which has a browser's own rules for inputs. And <textarea value> and <select
# value> as the server writes them, which also have to be right in a page without any JavaScript.
class TypedBeforeTest < Minitest::Test
  include ParityApp

  # Each input in a block that keeps the server's elements (keep) and in one that builds them again (copy)
  FIELDS = <<~'LYNR'
    <input id="{in}-text" value={text} onInput={->(ev) { text = ev.target.value }}/>
    <input id="{in}-search" type="search" value={text}/>
    <input id="{in}-email" type="email" value={mail}/>
    <input id="{in}-number" type="number" value={num} onInput={->(ev) { num = ev.target.value.to_i }}/>
    <input id="{in}-range" type="range" value={num}/>
    <input id="{in}-date" type="date" value={day}/>
    <input id="{in}-null" value={none}/>
    <input id="{in}-false" value={no}/>
    <input id="{in}-zero" value={zero}/>
    <input id="{in}-true" value={yes}/>
    <input id="{in}-free" type="range"/>
    <input id="{in}-hidden" type="hidden" value={text}/>
    <input id="{in}-file" type="file"/>
    <input id="{in}-on" type="checkbox" value={text} checked={yes} onChange={->(ev) { yes = ev.target.checked }}/>
    <input id="{in}-off" type="checkbox" value={none} checked={no}/>
    <input id="{in}-left" type="checkbox" checked={yes}/>
    <input id="{in}-alone" type="radio" value={none} checked={yes}/>
    <input id="{in}-a" type="radio" name="{in}" value="a" checked={pick == "a"}/>
    <input id="{in}-b" type="radio" name="{in}" value="b" checked={pick == "b"}/>
    <input id="{in}-c" type="radio" name="{in}" value="c" checked={pick == "c"}/>
  LYNR

  PAGE = <<~'LYNR'
    def Index
      n = state(0)
      open = state(true)
      text = state("saved")
      mail = state("saved@example.com")
      num = state(5)
      day = state("2026-01-02")
      none = state(nil)
      no = state(false)
      zero = state(0)
      yes = state(true)
      pick = state("a")
      rows = state([1, 2, 3])
      return (
        <form>
          <p id="n">{n}</p>
          <div>{open ? <section>{n}{KEEP}<input id="both-keep" type="radio" name="both" checked={pick == "b"}/></section> : nil}</div>
          <div>{open ? <section><b>x</b><i>{n}</i>{n >= 0 ? <u>{COPY}<input id="both-copy" type="radio" name="both" checked={pick == "a"}/></u> : nil}</section> : nil}</div>
          <ul>{rows.map { |r| <li key={r}><b>{n}</b>{r > 0 ? <u><input id={"row-#{r}"} type="radio" name="row" checked={r == zero + 1}/></u> : nil}</li> }}</ul>
        </form>
      )
    end
  LYNR

  def test_what_was_typed_before_the_scripts_ran
    source = PAGE.sub("{KEEP}", FIELDS.gsub("{in}", "keep")).sub("{COPY}", FIELDS.gsub("{in}", "copy"))
    page = page_with_its_scripts(source, "ui/pages/index.lynr")
    assert_includes page, '<input id="keep-text" value="saved"', "the server fills the inputs in"
    file = write("page.html", page)
    %w[inputs untouched typed reported chosen anotherState anotherChoice chosenFile].each do |name|
      ["fake", ("jsdom" if jsdom?)].compact.each do |dom|
        said, = Open3.capture2e("node", File.expand_path("js/typed-before.js", __dir__), file, name, dom)
        assert_equal "#{name}: ok", said.strip, "typed before the start, #{name} in #{dom}"
      end
    end
  end

  # The text a prefilled <textarea> has in a browser: from the server alone, and after the page's scripts ran, also when it
  # is in markup that the browser renders again
  def test_a_textarea_shows_its_value
    write("ui/pages/plain.lynr", <<~'LYNR')
      def Plain
        long = "\n\n<b>&\"two\"</b>"
        return <main><textarea id="a" value={long}></textarea><textarea id="b" value="set & done" rows="2"/><textarea id="c" value={true}/><textarea id="d" value={nil}/><textarea id="e" value={42}>no</textarea><textarea id="f" value={"\r\nx"}/></main>
      end
    LYNR
    html = make_app.handle(request("GET", "/plain")).body_string
    [
      %(<textarea id="a">\n\n\n&lt;b&gt;&amp;&quot;two&quot;&lt;/b&gt;</textarea>), %(<textarea id="b" rows="2">set &amp; done</textarea>),
      '<textarea id="c">1</textarea>', '<textarea id="d"></textarea>', '<textarea id="e">42</textarea>', "<textarea id=\"f\">\n\r\nx</textarea>"
    ].each { |markup| assert_includes html, markup }

    source = <<~'LYNR'
      def Index
        body = state("\n kept <i>&")
        show = state(true)
        rows = state([1])
        n = state(0)
        return (
          <main>
            <textarea class="t" value={body}></textarea>
            {show ? <p>{n}<textarea class="t" value={body}/></p> : nil}
            {rows.map { |r| <p key={r}><textarea class="t" value={body}/></p> }}
            <button onClick={-> { n = n + 1 }}>{n}</button>
          </main>
        )
      end
    LYNR
    file = write("page.html", page_with_its_scripts(source, "ui/pages/index.lynr"))
    skip "jsdom not installed" unless jsdom?
    said, = Open3.capture2e("node", "-e", <<~'JS', file, chdir: File.expand_path("js", __dir__))
      const { JSDOM } = require('jsdom');
      const page = new JSDOM(require('fs').readFileSync(process.argv[1], 'utf8'), { runScripts: 'dangerously', url: 'http://localhost/', pretendToBeVisual: true });
      const texts = () => [...page.window.document.querySelectorAll('.t')].map((t) => t.value);
      page.window.addEventListener('load', () => {
        const before = texts();
        page.window.document.querySelector('button').click();
        setTimeout(() => { console.log(JSON.stringify([before, texts(), page.window.document.querySelector('button').textContent])); process.exit(0); }, 20);
      });
    JS
    kept = ["\n kept <i>&"] * 3
    assert_equal [kept, kept, "1"], JSON.parse(said), said
  end

  def test_a_select_marks_the_option_of_its_value
    write("ui/pages/plain.lynr", <<~'LYNR')
      def Plain
        size = "m"
        return (
          <main>
            <select id="a" value={size}><option value="s">Small</option><option value="m">Medium</option><option value="m">Again</option></select>
            <select id="b" value="Two words">{["One", "Two  words"].map { |o| <option>{o}</option> }}</select>
            <select id="c" value={["s", "l"]} multiple><option value="s" selected>S</option><option value="m" selected>M</option><option value="l">L</option></select>
            <select id="d" value={'a"b<'}><option value={'a"b<'} title="x selected y">x</option></select>
            <select id="e" value={nil}><option value="">-</option><option value="1">1</option></select>
            <select id="f" value={7}><option value="7">7</option></select>
            <select id="g"><option value="1" selected>1</option></select>
          </main>
        )
      end
    LYNR
    html = make_app.handle(request("GET", "/plain")).body_string
    chosen = html.scan(%r{<select id="(\w)"[^>]*>(.*?)</select>}m).to_h { |id, inner| [id, inner.scan(/<option([^>]*)>([^<]*)/).select { |attrs, _| attrs.end_with?(" selected") }.map(&:last)] }
    assert_equal({ "a" => ["Medium"], "b" => ["Two  words"], "c" => %w[S L], "d" => ["x"], "e" => ["-"], "f" => ["7"], "g" => ["1"] }, chosen)
    refute_match(/<(select|textarea)[^>]* value=/, html)
  end

  def jsdom?
    installed = File.directory?(File.expand_path("../node_modules/jsdom", __dir__))
    refute ENV["CI"] && !installed, "CI has jsdom (npm ci --ignore-scripts)"
    installed
  end

  # The served page, with the runtime's scripts in it instead of their addresses
  def page_with_its_scripts(source, file)
    app = make_app({ file => source }, { "navigation" => "mpa" }, hot: false)
    res = app.handle(request("GET", "/"))
    assert_equal 200, res.status, res.body_string
    page = res.body_string.gsub(/<script src="([^"]*)"[^>]*><\/script>/) do
      script = app.handle(request("GET", CGI.unescapeHTML($1)))
      assert_equal 200, script.status, $1
      "<script>#{script.body_string.gsub('</script', '<\/script')}</script>"
    end
    refute_match(/<script[^>]*\ssrc=/, page)
    page
  end
end
