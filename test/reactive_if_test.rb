# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "open3"
require_relative "../lib/lyn_ruby"

# Conditions in a component's body (docs/components.md, "Conditions: `if`"): values, returned markup and Page.* chosen
# by if/unless/case follow the state in the browser, the server decides the conditions that read no state, and what
# the browser can't follow is a compile error at its line.
class ReactiveIfTest < Minitest::Test
  ENV_KEYS = %w[LYN_APP_SECRET RACK_ENV RAILS_ENV APP_ENV LYN_ENV].freeze
  UNTITLED = "Untitled" # (the title of a page without one: the app's name)

  def setup
    @saved_env = ENV_KEYS.to_h { |k| [k, ENV.delete(k)] }
    ENV["LYN_APP_SECRET"] = "s" * 40 # (no warning about a random one)
    Lyn.reset!
    @dir = Dir.mktmpdir("lyn_if")
    File.write(File.join(@dir, "lyn.json"), JSON.generate("name" => UNTITLED, "sources" => ["ui"], "pages" => "ui/pages"))
  end

  def teardown
    Lyn.reset!
    @saved_env.each { |k, v| v ? ENV[k] = v : ENV.delete(k) }
    FileUtils.rm_rf(@dir)
  end

  # --- Values -----------------------------------------------------------------------------------------------------------

  INC = '<button id="inc" onClick={-> { n += 1 }}>+</button>'

  # name => [what stands between `n = state(0)` and the return, #out for n = 0, 1, 2, 3, 4]
  VALUES = {
    "if/else" => ["if n > 1\n  label = \"many\"\nelse\n  label = \"few\"\nend", %w[few few many many many]],
    "a value before the if" => ["label = \"few\"\nif n > 1\n  label = \"many\"\nend", %w[few few many many many]],
    "elsif" => ["if n == 0\n  label = \"zero\"\nelsif n == 1\n  label = \"one\"\nelse\n  label = \"many\"\nend", %w[zero one many many many]],
    "nested" => ["label = \"zero\"\nif n > 0\n  if n > 2\n    label = \"many\"\n  else\n    label = \"some\"\n  end\nend",
                 %w[zero some some many many]],
    "unless/else" => ["unless n > 1\n  label = \"few\"\nelse\n  label = \"many\"\nend", %w[few few many many many]],
    "postfix if" => ["label = \"few\"\nlabel = \"many\" if n > 1", %w[few few many many many]],
    "postfix unless" => ["label = \"few\"\nlabel = \"many\" unless n < 2", %w[few few many many many]],
    "nothing without an else" => ["if n > 1\n  label = \"many\"\nend", ["", "", "many", "many", "many"]],
    "an if as a value" => ["label = if n > 1 then \"many\" else \"few\" end", %w[few few many many many]],
    "the assigned value is computed" => ["if n > 1\n  label = \"n=\#{n}\"\nelse\n  label = \"few \#{n * 10}\"\nend", ["few 0", "few 10", "n=2", "n=3", "n=4"]],
    "a value from a value" => ["if n > 1\n  size = \"many\"\nelse\n  size = \"few\"\nend\nlabel = size + \"!\"", %w[few! few! many! many! many!]],
    "two values" => ["if n.even?\n  a = \"even\"\n  b = n\nelse\n  a = \"odd\"\n  b = -n\nend\nlabel = \"\#{a} \#{b}\"", ["even 0", "odd -1", "even 2", "odd -3", "even 4"]],
    "the condition is a value too" => ["if n > 1\n  big = true\nelse\n  big = false\nend\nif big\n  label = \"many\"\nelse\n  label = \"few\"\nend", %w[few few many many many]],
    "and, or, not" => ["if n > 0 and not n > 2 or n == 4\n  label = \"in\"\nelse\n  label = \"out\"\nend", %w[out in in out in]],
    "||=" => ["if n > 1\n  label = \"many\"\nend\nlabel ||= \"few\"", %w[few few many many many]],
    "+=" => ["label = \"n\"\nif n > 1\n  label += \"!\"\nend\nlabel += \"?\"", %w[n? n? n!? n!? n!?]],
    "case" => ["case n\nwhen 0 then label = \"zero\"\nwhen 1, 2\n  label = \"some\"\nelse label = \"many\"\nend", %w[zero some some many many]],
    "case with ranges" => ["label = \"many\"\ncase n\nwhen 0..1 then label = \"few\"\nwhen 2...4 then label = \"some\"\nend", %w[few few some some many]],
    "case without a subject" => ["case\nwhen n > 2 then label = \"many\"\nwhen n > 0 then label = \"some\"\nelse label = \"zero\"\nend", %w[zero some some many many]],
    "markup" => ["if n > 1\n  label = <b>many {n}</b>\nelse\n  label = <i>few</i>\nend", ["few", "few", "many 2", "many 3", "many 4"]],
    "markup or nothing" => ["label = nil\nlabel = <b>many</b> if n > 1", ["", "", "many", "many", "many"]],
    "used in a block" => ["if n > 1\n  mark = \"*\"\nelse\n  mark = \"-\"\nend\nlabel = [1, 2].map { |i| \"\#{mark}\#{i}\" }.join(\" \")", ["-1 -2", "-1 -2", "*1 *2", "*1 *2", "*1 *2"]]
  }.freeze

  VALUES.each do |name, (code, expected)|
    define_method("test_value_#{name.gsub(/\W+/, '_')}") do
      page("index", "def Index\n  n = state(0)\n#{indent(code)}\n  return <main>#{INC}<p id=\"out\">{label}</p></main>\nend\n")
      assert_equal expected, click("/", "inc", 4)["out"], name
    end
  end

  def test_comments_and_defaults_with_quotes_and_brackets
    page("index", <<~LYNR)
      # it's a comment above an import
      require "json" # it's one behind it
      # and "one" below

      def Tag(
        n: 5, # it's five, (really)
        t: "a, )",
        b: true
      )
        return <b>{n}|{t}|{b ? "yes" : "no"}</b>
      end

      def Index
        n = state(0)
        return (
          <main>
            {/* it's a "comment } */}{# it's one
            }
      require "zero"
            <input id="field" pattern="\\d+" />
            #{INC}<p id="out">{n > 0 ? <i>don't {/* it's */}<Tag /><Tag n={0} b={false} /></i> : "none"}</p>
          </main>
        )
      end
    LYNR
    body = get("/").body
    assert_includes body, 'require "zero"'
    assert_includes body, 'pattern="\\d+"'
    refute_includes body, "it's"
    assert_equal ["none", "don't 5|a, )|yes0|a, )|no"], click("/", "inc", 1)["out"]
  end

  def test_a_value_in_attributes_text_and_lists
    page("index", <<~LYNR)
      def Index
        n = state(0)
        if n > 0
          cls = "on"
          rows = %w[a b c]
        else
          cls = "off"
          rows = []
        end
        return (
          <main class={cls}>#{INC}
            <ul id="rows">{rows.map { |r| <li class={cls}>{r}{cls}</li> }}</ul>
            <p id="count">{rows.length} rows</p>
          </main>
        )
      end
    LYNR
    got = click("/", "inc", 1, watch: %w[rows count])
    assert_equal ["", "aonbonc" + "on"], got["rows"]
    assert_equal ["0 rows", "3 rows"], got["count"]
  end

  def test_a_handler_sees_the_current_value
    page("index", <<~LYNR)
      def Index
        n = state(0)
        said = state("")
        if n > 0
          label = "some"
        else
          label = "none"
        end
        say = -> { said = label + "!" }
        return (<main>#{INC}<button id="say" onClick={say}>say</button><button id="in" onClick={-> { said = label }}>say</button><p id="out">{said}</p></main>)
      end
    LYNR
    assert_equal ["", "none!", "none!", "some!", "some"], run_page("/", %w[say inc say in])["out"]
  end

  def test_a_handler_chosen_by_an_if
    page("index", <<~'LYNR')
      def Index
        n = state(0)
        if n < 2
          step = -> { n += 1 }
        else
          step = -> { n -= 2 }
        end
        return (<main><button id="inc" onClick={step}>+</button><p id="out">{n}</p></main>)
      end
    LYNR
    assert_equal %w[0 1 2 0 1], click("/", "inc", 4)["out"]
  end

  # --- Returns ----------------------------------------------------------------------------------------------------------

  # name => [the code after `n = state(0)`, #out for n = 0, 1, 2, then 1 and 0 again (dec)]
  RETURNS = {
    "an early return" => ["if n > 0\n  return <main>@<p id=\"out\">some {n}</p></main>\nend\nreturn <main>@<p id=\"out\">none</p></main>",
                          ["none", "some 1", "some 2", "some 1", "none"]],
    "postfix if" => ["return <main>@<p id=\"out\">some</p></main> if n > 0\nreturn <section>@<p id=\"out\">none</p></section>", %w[none some some some none]],
    "postfix unless" => ["return <main>@<p id=\"out\">none</p></main> unless n > 0\n<section>@<p id=\"out\">some</p></section>", %w[none some some some none]],
    "both branches return" => ["if n > 0\n  return <main>@<p id=\"out\">some</p></main>\nelse\n  return <main>@<p id=\"out\">none</p></main>\nend",
                               %w[none some some some none]],
    "a last if without return" => ["if n > 0\n  <main>@<p id=\"out\">some</p></main>\nelse\n  <main>@<p id=\"out\">none</p></main>\nend",
                                   %w[none some some some none]],
    "a last unless without return" => ["unless n > 0\n  <main>@<p id=\"out\">none</p></main>\nelse\n  <main>@<p id=\"out\">some</p></main>\nend",
                                       %w[none some some some none]],
    "a last conditional" => ["n > 0 ? <main>@<p id=\"out\">some</p></main> : <main>@<p id=\"out\">none</p></main>", %w[none some some some none]],
    "elsif" => ["if n == 0\n  return <main>@<p id=\"out\">zero</p></main>\nelsif n == 1\n  return <main>@<p id=\"out\">one</p></main>\nelse\n  return <main>@<p id=\"out\">two</p></main>\nend",
                %w[zero one two one zero]],
    "nested" => ["if n > 0\n  if n > 1\n    return <main>@<p id=\"out\">two</p></main>\n  end\n  return <main>@<p id=\"out\">one</p></main>\nend\nreturn <main>@<p id=\"out\">zero</p></main>",
                 %w[zero one two one zero]],
    "case" => ["case n\nwhen 0 then return <main>@<p id=\"out\">zero</p></main>\nwhen 1\n  return <main>@<p id=\"out\">one</p></main>\nend\nreturn <main>@<p id=\"out\">two</p></main>",
               %w[zero one two one zero]],
    "a last case without return" => ["case n\nwhen 0 then <main>@<p id=\"out\">zero</p></main>\nwhen 1 then <main>@<p id=\"out\">one</p></main>\nelse <main>@<p id=\"out\">two</p></main>\nend",
                                     %w[zero one two one zero]],
    "the condition is a value" => ["open = n > 0\nreturn <main>@<p id=\"out\">some</p></main> if open\nreturn <main>@<p id=\"out\">none</p></main>",
                                   %w[none some some some none]],
    "a value in each" => ["if n > 0\n  label = \"some\"\n  return <main>@<p id=\"out\">{label} {n}</p></main>\nend\nlabel = \"none\"\nreturn <main>@<p id=\"out\">{label}</p></main>",
                          ["none", "some 1", "some 2", "some 1", "none"]],
    "a value after the return" => ["if n > 1\n  return <main>@<p id=\"out\">two</p></main>\nend\nlabel = \"n is \#{n}\"\nreturn <main>@<p id=\"out\">{label}</p></main>",
                                   ["n is 0", "n is 1", "two", "n is 1", "n is 0"]],
    "a fragment" => ["if n > 0\n  return <><p id=\"out\">some</p>@</>\nend\nreturn <><p id=\"out\">none</p>@</>", %w[none some some some none]],
    "markup from a local" => ["body = <p id=\"out\">{n}</p>\nreturn <main>@<b>some</b>{body}</main> if n > 0\nreturn <main>@{body}</main>", %w[0 1 2 1 0]]
  }.freeze
  BUTTONS = '<button id="inc" onClick={-> { n += 1 }}>+</button><button id="dec" onClick={-> { n -= 1 }}>-</button>'

  RETURNS.each do |name, (code, expected)|
    define_method("test_return_#{name.gsub(/\W+/, '_')}") do
      page("index", "def Index\n  n = state(0)\n#{indent(code.gsub('@', BUTTONS))}\nend\n")
      assert_equal expected, run_page("/", %w[inc inc dec dec])["out"], name
      # ... and from the other side: the server renders the second return, the browser the first
      page("index", "def Index\n  n = state(2)\n#{indent(code.gsub('@', BUTTONS))}\nend\n")
      assert_equal expected.values_at(2, 3, 4, 3, 2), run_page("/", %w[dec dec inc inc])["out"], "#{name}, starting at 2"
    end
  end

  def test_returning_nothing_and_coming_back
    page("index", <<~'LYNR')
      def Toast(text:)
        shown = state(true)
        return nil unless shown
        return <p class="toast">{text}<button id="close" onClick={-> { shown = false }}>x</button></p>
      end

      def Menu
        open = state(false)
        onKeyDown = -> { open = !open }
        return <button id="open" onClick={-> { open = true }}>menu</button> if !open
        <div id="menu"><button id="shut" onClick={onKeyDown}>close</button></div>
      end

      def Index
        return (<main><div id="toast"><Toast text="Saved" /></div><div id="nav"><Menu /></div></main>)
      end
    LYNR
    got = run_page("/", %w[close open shut open], watch: %w[open shut], selectors: ["p.toast"])
    assert_equal ["Savedx", "", "", "", ""], got["p.toast"]
    assert_equal ["menu", "menu", "", "menu", ""], got["open"]
    assert_equal ["", "", "close", "", "close"], got["shut"]
  end

  # --- Page.* -----------------------------------------------------------------------------------------------------------

  def test_page_title_in_if_else_and_case
    { "if n > 1\n  Page.title(\"Many\")\nelse\n  Page.title(\"Few\")\nend" => %w[Few Few Many Many],
      "Page.title(\"Few\")\nPage.title(\"Many \#{n}\") if n > 1" => ["Few", "Few", "Many 2", "Many 3"],
      "case n\nwhen 0 then Page.title(\"Zero\")\nelse Page.title(\"N \#{n}\")\nend" => ["Zero", "N 1", "N 2", "N 3"],
      "if n > 1\n  title = \"Many\"\nelse\n  title = \"Few\"\nend\nPage.title(title)" => %w[Few Few Many Many] }.each do |code, expected|
      page("index", "def Index\n  n = state(0)\n#{indent(code)}\n  return <main>#{INC}</main>\nend\n")
      assert_equal expected, run_page("/", %w[inc inc inc], watch: [], title: true)["title"], code
    end
  end

  def test_a_title_without_an_else_goes_back_to_the_title_before
    page("index", "def Index\n  n = state(1)\n  Page.title(\"One\") if n == 1\n  return <main>#{INC}</main>\nend\n")
    assert_equal ["One", UNTITLED], run_page("/", %w[inc], watch: [], title: true)["title"]
    page("index", "def Index\n  n = state(0)\n  Page.title(\"One\") if n == 1\n  return <main>#{INC}</main>\nend\n")
    assert_equal [UNTITLED, "One", UNTITLED], run_page("/", %w[inc inc], watch: [], title: true)["title"]
  end

  def test_page_title_after_an_early_return
    page("index", <<~LYNR)
      def Index
        n = state(0)
        Page.title("Start")
        return <main>#{INC}</main> if n == 1
        Page.title("Page \#{n}")
        return <main>#{INC}</main>
      end
    LYNR
    assert_equal ["Page 0", "Start", "Page 2"], run_page("/", %w[inc inc], watch: [], title: true)["title"]
  end

  def test_page_head_in_an_if
    page("index", <<~LYNR)
      def Index
        n = state(0)
        if n > 0
          Page.head('<style id="s">b { color: red }</style>')
        end
        return <main>#{INC}</main>
      end
    LYNR
    assert_equal ["", "b { color: red }"], run_page("/", %w[inc], watch: %w[s])["s"]
  end

  def test_page_redirect_in_an_if
    page("done", "def Done\n  return <main>Done</main>\nend\n")
    page("index", "def Index\n  n = state(0)\n  Page.redirect(\"/done\") if n > 1\n  return <main>#{INC}<p id=\"out\">{n}</p></main>\nend\n")
    run_page("/", %w[inc])
    assert_empty @fetches
    run_page("/", %w[inc inc])
    assert_equal ["/done"], @fetches
  end

  def test_call_slots_decide_what_is_returned
    page("index", <<~'LYNR')
      def Index
        row, _status, _error, loading, run = call("/ann.json", lazy: true)
        return <main><p id="out">loading</p></main> if loading
        return <main><p id="out">{row["name"]}</p></main> if row
        <main><p id="out">none</p><button id="go" onClick={run}>go</button></main>
      end
    LYNR
    ann = { "/ann.json" => { "status" => 200, "body" => '{"name":"Ann"}', "headers" => { "Content-Type" => "application/json" } } }
    assert_equal %w[none Ann], run_page("/", %w[go], others: ann)["out"]
  end

  # --- Every return is an island ------------------------------------------------------------------------------------------

  def test_whichever_return_the_server_picks_is_alive
    page("index", <<~'LYNR')
      def Box(full:)
        n = state(0)
        if full
          return <div id="full"><button id="add" onClick={-> { n += 1 }}>+</button><b id="sum">{n}</b></div>
        end
        return <span id="small"><button id="double" onClick={-> { n = (n + 1) * 2 }}>*</button><b id="prod">{n}</b></span>
      end

      def Index
        return (<main><Box full={true} /><Box full={false} /></main>)
      end
    LYNR
    got = run_page("/", %w[add double add double], watch: %w[sum prod])
    assert_equal %w[0 1 1 2 2], got["sum"]
    assert_equal %w[0 0 2 2 6], got["prod"]
  end

  def test_a_return_chosen_by_props_then_by_state
    page("index", <<~'LYNR')
      def Login(name: nil)
        open = state(false)
        return <a id="a" href="/me">{name}</a> if name
        return <button id="b" onClick={-> { open = true }}>log in</button> unless open
        <form id="b" onClick={-> { open = false }}>form</form>
      end

      def Index
        return (<main><Login name="Ann" /><Login /></main>)
      end
    LYNR
    got = run_page("/", %w[b b], watch: %w[a b])
    assert_equal %w[Ann Ann Ann], got["a"]
    assert_equal ["log in", "form", "log in"], got["b"]
  end

  # --- The server decides -------------------------------------------------------------------------------------------------

  def test_props_only_in_a_component_without_state_add_no_javascript
    page("index", <<~'LYNR')
      def Badge(kind:)
        if kind == "new"
          label = "New"
        elsif kind == "old"
          label = "Old"
        end
        return nil if label.nil?
        case label
        when "New" then <b id="new">{label}</b>
        else <i id="old">{label}</i>
        end
      end

      def Index
        return (<main><Badge kind="new" /><Badge kind="old" /><Badge kind="?" /></main>)
      end
    LYNR
    body = get("/").body
    assert_includes body, '<main><b id="new">New</b><i id="old">Old</i></main>'
    refute_includes body, "data-pe-id"
    refute_includes body, "__lyn.register"
    refute_includes body, "data-lyn-components"
  end

  # The page for a guest must not contain the value (anywhere: state, props, markup, code), the one for an admin must.
  # name => the component, with props admin: and secret:
  SECRETS = {
    "an inner return" => <<~'RUBY',
      open = state(false)
      if admin
        return <main><button id="b" onClick={-> { open = !open }}>x</button>{open ? <p id="out">{secret}</p> : nil}</main> if true
      end
      return <main><button id="b" onClick={-> { open = !open }}>x</button></main>
    RUBY
    "a returned branch" => <<~'RUBY',
      open = state(false)
      if open
        if admin
          return <main><button id="b" onClick={-> { open = false }}>x</button><p id="out">{secret}</p></main>
        end
        return <main><button id="b" onClick={-> { open = false }}>x</button></main>
      end
      return <main><button id="b" onClick={-> { open = true }}>x</button></main>
    RUBY
    "a value" => <<~'RUBY',
      open = state(false)
      label = open ? "opened" : "closed"
      if admin
        label = open ? secret : "shut"
      end
      return <main><button id="b" onClick={-> { open = !open }}>x</button><p id="out">{label == "opened" ? "" : label}</p></main>
    RUBY
    "admin and open" => <<~'RUBY',
      open = state(false)
      if admin and open
        return <main><button id="b" onClick={-> { open = false }}>x</button><p id="out">{secret}</p></main>
      end
      return <main><button id="b" onClick={-> { open = true }}>x</button></main>
    RUBY
    "open and admin" => <<~'RUBY',
      open = state(false)
      if open and admin
        return <main><button id="b" onClick={-> { open = false }}>x</button><p id="out">{secret}</p></main>
      end
      return <main><button id="b" onClick={-> { open = true }}>x</button></main>
    RUBY
    "open && (admin && !busy) in parentheses" => <<~'RUBY',
      open = state(false)
      busy = state(false)
      label = open && (admin && !busy) ? secret : ""
      return <main><button id="b" onClick={-> { open = !open }}>x</button><p id="out">{label}</p></main>
    RUBY
    "not admin or not open" => <<~'RUBY',
      open = state(false)
      if not open or not admin
        label = ""
      else
        label = secret
      end
      return <main><button id="b" onClick={-> { open = !open }}>x</button><p id="out">{label}</p></main>
    RUBY
    "a later operand of the condition" => <<~'RUBY',
      open = state(false)
      code = state("")
      if admin and code == secret
        label = "right"
      else
        label = "wrong"
      end
      return <main><button id="b" onClick={-> { open = !open }}>x</button><p>{label}</p><p id="out">{open && admin ? secret : ""}</p></main>
    RUBY
    "unless" => <<~'RUBY',
      open = state(false)
      label = ""
      label = secret unless !admin || !open
      return <main><button id="b" onClick={-> { open = !open }}>x</button><p id="out">{label}</p></main>
    RUBY
    "an early return" => <<~'RUBY',
      open = state(false)
      return <main><button id="b" onClick={-> { open = !open }}>{open ? "a" : "b"}</button></main> unless admin
      label = open ? secret : ""
      return <main><button id="b" onClick={-> { open = !open }}>x</button><p id="out">{label}</p></main>
    RUBY
    "case" => <<~'RUBY',
      open = state(false)
      label = ""
      case admin
      when true then label = open ? secret : "shut"
      end
      return <main><button id="b" onClick={-> { open = !open }}>x</button><p id="out">{label}</p></main>
    RUBY
    "a condition in markup" => <<~'RUBY',
      open = state(false)
      return <main><button id="b" onClick={-> { open = !open }}>x</button>{open && admin ? <p id="out">{secret}</p> : nil}</main>
    RUBY
    "markup around markup" => <<~'RUBY',
      open = state(false)
      return <main><button id="b" onClick={-> { open = !open }}>x</button>{admin ? <p id="out">{open ? secret : ""}</p> : nil}</main>
    RUBY
    "an attribute" => <<~'RUBY',
      open = state(false)
      return <main><button id="b" onClick={-> { open = !open }} title={admin && open ? secret : "x"}>x</button><p id="out">{open && admin ? secret : ""}</p></main>
    RUBY
    "a condition kept in a local" => <<~'RUBY',
      open = state(false)
      show = open && admin
      label = ""
      label = secret if show
      return <main><button id="b" onClick={-> { open = !open }}>x</button><p id="out">{label}</p></main>
    RUBY
    "a condition an if gives a local" => <<~'RUBY',
      open = state(false)
      show = false
      if admin
        show = open
      end
      label = show ? secret : ""
      return <main><button id="b" onClick={-> { open = !open }}>x</button><p id="out">{label}</p></main>
    RUBY
    "the opposite kept in a local" => <<~'RUBY',
      open = state(false)
      shut = !open || !admin
      hidden = shut
      label = hidden ? "" : secret
      return <main><button id="b" onClick={-> { open = !open }}>x</button><p id="out">{label}</p></main>
    RUBY
    "a handler in markup" => <<~'RUBY',
      open = state(false)
      said = state("")
      return <main><button id="b" onClick={-> { open = !open }}>x</button>{admin ? <p id="out" onClick={-> { said = secret }}>{open ? secret : said}</p> : nil}</main>
    RUBY
    "a list" => <<~'RUBY',
      open = state(false)
      rows = [1].map { |i| admin && open ? secret : "" }
      return <main><button id="b" onClick={-> { open = !open }}>x</button><p id="out">{rows}</p></main>
    RUBY
    "state with a secret first value" => <<~'RUBY'
      open = state(false)
      draft = state(admin ? secret : "")
      hidden = state(secret)
      if admin and open
        return <main><button id="b" onClick={-> { open = false }}>x</button><p id="out">{hidden}</p></main>
      end
      return <main><button id="b" onClick={-> { open = true }}>x</button></main>
    RUBY
  }.freeze

  SECRETS.each do |name, code|
    define_method("test_secret_#{name.gsub(/\W+/, '_')}") do
      page("index", <<~LYNR)
        def Panel(admin:, secret:)
        #{indent(code)}
        end

        def Index
          admin = Auth.user.is_a?(Hash)
          return <div><Panel admin={admin} secret={"s3cr3t-" + "v4lue"} /></div>
        end
      LYNR
      refute_includes get("/").body, "s3cr3t-v4lue", "#{name}: a guest's page"
      assert_equal "", run_page("/", %w[b])["out"].last, "#{name}: a guest, opened"
      refute_includes @body, "s3cr3t-v4lue"
      assert_equal "s3cr3t-v4lue", run_page("/", %w[b], user: { "id" => 1 })["out"].last, "#{name}: an admin, opened"
    end
  end

  # A flag set in several steps, or asked in another way. With n = state(0), admin: and secret:, each shows an admin the
  # secret once n is 1, and a guest never (name => code, or [code, what a guest reads when n is 1]).
  FLAGS = {
    "assigned in an if" => "show = false\nif admin\n  show = n > 0\nend\nv = \"no\"\nv = secret if show",
    "assigned in both branches" => "if admin\n  show = n > 0\nelse\n  show = false\nend\nv = \"no\"\nv = secret if show",
    "taken back" => "show = n > 0\nshow = false unless admin\nv = \"no\"\nv = secret if show",
    "from itself" => "show = n > 0\nshow = show && admin\nv = \"no\"\nv = secret if show",
    "&&=" => "show = n > 0\nshow &&= admin\nv = \"no\"\nv = secret if show",
    "||=" => "hide = n == 0\nhide ||= !admin\nv = \"no\"\nv = secret unless hide",
    "&&= the secret itself" => "v = n > 0\nv &&= admin\nv &&= secret\nv ||= \"no\"",
    "elsif" => "hide = false\nif !admin\n  hide = true\nelsif n == 0\n  hide = true\nend\nv = \"no\"\nv = secret if !hide",
    "ten steps" => "show = n > 0\nshow = false unless admin\n#{(3..11).map { |i| "show = false if n == #{i}\n" }.join}v = show ? secret : \"no\"",
    "a conditional" => "show = admin ? n > 0 : false\nv = show ? secret : \"no\"",
    "conditionals in conditionals" => "show = n > 5 ? false : (admin ? (n > 0 ? true : false) : false)\nv = show ? secret : \"no\"",
    "a conditional on state" => "hide = n > 5 ? !admin : (admin ? n == 0 : true)\nv = hide ? \"no\" : secret",
    "an if as a value" => "show = if admin then n > 0 else false end\nv = show ? secret : \"no\"",
    "an if as a value without an else" => "show = if admin\n  n > 0\nend\nv = show ? secret : \"no\"",
    "an unless as a value" => "show = unless admin then false else n > 0 end\nv = show ? secret : \"no\"",
    "a branch of several steps" => "show = if n > 0\n  x = n\n  y = admin\n  x > 0 && y\nelse\n  false\nend\nv = show ? secret : \"no\"",
    "a case as a value" => "show = case admin when true then n > 0 else false end\nv = show ? secret : \"no\"",
    "a case on state as a value" => "show = case n when 0 then false else admin end\nv = show ? secret : \"no\"",
    "a case without a subject" => "show = case when !admin then false when n > 0 then true else false end\nv = show ? secret : \"no\"",
    "a case on the flag" => "show = admin ? n > 0 : false\ncase show\nwhen true then v = secret\nelse v = \"no\"\nend",
    "through other locals" => "a = admin && n > 0\nb = a\nc = !b\nd = c ? false : b\nv = d || (a && b) ? secret : \"no\"",
    "two ways in" => "staff = admin == true\nshow = (n > 0 && admin) || (n > 1 && staff)\nv = show ? secret : \"no\"",
    "unless and else" => "show = admin ? n > 0 : false\nunless show\n  v = \"no\"\nelse\n  v = secret\nend",
    "an assignment in the condition" => "v = \"no\"\nif (show = n > 0 && admin)\n  v = secret\nend",
    "all?" => "v = [n > 0, admin].all? ? secret : \"no\"",
    "any?" => "v = [n == 0, !admin].any? ? \"no\" : secret",
    "in a hash" => "can = { \"see\" => admin && n > 0 }\nv = can[\"see\"] ? secret : \"no\"",
    "== true" => "show = admin ? n > 0 : false\nv = show == true ? secret : \"no\"",
    "true ==" => "show = admin ? n > 0 : false\nv = true == show ? secret : \"no\"",
    "!= true" => "show = n > 0 && admin\nv = show != true ? \"no\" : secret",
    "== false" => "show = n > 0 && admin\nv = show == false ? \"no\" : secret",
    "!= false" => "show = admin ? n > 0 : false\nv = show != false ? secret : \"no\"",
    "!!" => "show = admin ? n > 0 : false\nv = !!show ? secret : \"no\"",
    "nil?" => "x = admin && n > 0 ? n : nil\nv = x.nil? ? \"no\" : secret",
    "not nil?" => "x = nil\nx = n if admin && n > 0\nv = !x.nil? ? secret : \"no\"",
    "!= nil" => "x = admin ? (n > 0 ? \"x\#{n}\" : nil) : nil\nv = x != nil ? secret : \"no\"",
    "nil ==" => "x = if admin then (n if n > 0) end\nv = nil == x ? \"no\" : secret",
    "nil? in a local" => "x = admin && n > 0 ? n : nil\ngone = x.nil?\nv = gone ? \"no\" : secret",
    "markup or nil" => "x = admin && n > 0 ? <b>{n}</b> : nil\nv = x.nil? ? \"no\" : secret",
    "a text" => "mode = admin ? (n > 0 ? \"edit\" : \"view\") : \"view\"\nv = mode == \"edit\" ? secret : \"no\"",
    "a number" => "level = 0\nlevel = 2 if admin\nlevel = 1 if n == 0\nv = level >= 2 ? secret : \"no\"",
    "a prop assigned again" => "admin = false if n == 0\nv = admin ? secret : \"no\"",
    "a prop &&=" => "admin &&= n > 0\nv = admin ? secret : \"no\"",
    "the same question again" => ["if n > 0 && !admin\n  v = \"denied\"\nelsif n > 0\n  v = secret\nelse\n  v = \"no\"\nend", "denied"],
    "the same question in a case" => ["tab = n > 0 ? \"pay\" : \"home\"\nif tab == \"pay\" && !admin\n  v = \"denied\"\nelse\n  case tab\n  when \"pay\" then v = secret\n  else v = \"no\"\n  end\nend", "denied"],
    "the same question in a local" => ["on = n > 0\nbad = on && !admin\nv = bad ? \"denied\" : (on ? secret : \"no\")", "denied"],
    "taken back for a guest" => ["v = \"no\"\nv = secret if n > 0\nv = \"denied\" if n > 0 && !admin", "denied"]
  }.freeze

  FLAGS.each do |name, (code, denied)|
    define_method("test_flag_#{name.gsub(/\W+/) { |x| x.bytes.join('_') }}") do
      flag_page("#{indent(code)}\n  return <main>#{INC}<p id=\"out\">{v}</p></main>")
      assert_flag(name, denied || "no")
    end
  end

  # ... and in the markup itself
  {
    "a conditional" => "{show ? secret : \"no\"}", "== true" => "{show == true ? secret : \"no\"}", "!!" => "{!!show ? secret : \"no\"}",
    "and" => "{show && secret}{show ? \"\" : \"no\"}", "or" => "{show ? \"\" : \"no\"}{show ? secret : \"\"}", "unless" => "{(secret unless !show) || \"no\"}",
    "case" => "{case show when true then secret else \"no\" end}", "nil?" => "{x.nil? ? \"no\" : secret}",
    "a list" => "{[1].map { |i| show && i > 0 ? secret : \"no\" }}", "an element" => "{show ? <b title={secret}>{secret}</b> : \"no\"}"
  }.each do |name, markup|
    define_method("test_flag_in_markup_#{name.gsub(/\W+/) { |x| x.bytes.join('_') }}") do
      flag_page("  show = admin ? n > 0 : false\n  x = show ? n : nil\n  return <main>#{INC}<p id=\"out\">#{markup}</p></main>")
      assert_flag(name)
    end
  end

  def test_flags_and_returns
    {
      "an early return unless" => "show = admin ? n > 0 : false\nreturn <main>#{INC}<p id=\"out\">no</p></main> unless show\nv = secret\nreturn <main>#{INC}<p id=\"out\">{v}</p></main>",
      "&&= and a return" => "show = n > 0\nshow &&= admin\nif show\n  return <main>#{INC}<p id=\"out\">{secret}</p></main>\nend\nreturn <main>#{INC}<p id=\"out\">no</p></main>",
      "a guest turned away first" => "if n > 0 && !admin\n  return <main>#{INC}<p id=\"out\">denied</p></main>\nend\nreturn <main>#{INC}<p id=\"out\">{secret}</p></main> if n > 0\nreturn <main>#{INC}<p id=\"out\">no</p></main>"
    }.each do |name, code|
      flag_page(indent(code))
      assert_flag(name, name.include?("guest") ? "denied" : "no")
    end
  end

  def test_a_flag_and_the_page_title
    flag_page("  show = n > 0\n  show &&= admin\n  Page.title(show ? secret : \"no\")\n  return <main>#{INC}</main>")
    assert_equal %w[no no], run_page("/", %w[inc], watch: [], title: true)["title"]
    refute_includes @body, "s3cr3t-v4lue"
    assert_equal %w[no s3cr3t-v4lue], run_page("/", %w[inc], watch: [], title: true, user: { "id" => 1 })["title"]
  end

  # What a flag is made of isn't sent either, and a handler still sees the flag as it is
  def test_the_parts_of_a_flag
    page("index", <<~'LYNR')
      def Panel(admin:, code:)
        n = state(0)
        said = state("")
        show = n.to_s == code
        hide = !show
        hide = true unless admin
        v = hide ? "no" : "yes"
        return <main><button id="inc" onClick={-> { n += 1 }}>+</button><p id="out">{v}</p></main>
      end

      def Index
        return <div><Panel admin={Auth.user.is_a?(Hash)} code={"1"} /></div>
      end
    LYNR
    assert_equal %w[no no no], click("/", "inc", 2)["out"]
    refute_includes @body, '"code"'
    assert_equal %w[no yes no], run_page("/", %w[inc inc], user: { "id" => 1 })["out"]
  end

  class Gate
    attr_reader :asked

    def initialize = @asked = []
    def method_missing(name, *) = (@asked << name; name != :closed?)
    def respond_to_missing?(*) = true
  end

  # The server decides in the order of the code: what an earlier condition rules out isn't asked
  def test_conditions_are_asked_in_order
    page("index", <<~'LYNR')
      def Panel(gate:)
        n = state(0)
        return <main>away</main> if n > 8
        return <main><button id="inc" onClick={-> { n += 1 }}>{n}</button></main> if gate.first?
        show = n > 0 && gate.second?
        show &&= gate.third?
        return <main><button id="inc" onClick={-> { n += 1 }}>{show ? "yes" : "no"}</button></main>
      end

      def Other(gate:)
        n = state(0)
        show = gate.closed? ? gate.never? && n > 0 : n > 0
        show = show && gate.open? && gate.last?
        return <p onClick={-> { n += 1 }}>{show ? "yes" : "no"}</p>
      end

      def Index
        return <div><Panel gate={$lyn_if_gates[0]} /><Other gate={$lyn_if_gates[1]} /></div>
      end
    LYNR
    $lyn_if_gates = [Gate.new, Gate.new]
    get("/")
    assert_equal %i[first?], $lyn_if_gates[0].asked.uniq
    assert_equal %i[closed? open? last?], $lyn_if_gates[1].asked.uniq
  ensure
    $lyn_if_gates = nil
  end

  def test_and_with_one_sign_is_an_error_that_says_what_to_write
    src = "def Index(admin: false)\n  n = state(0)\n  show = n > 0\n  show &= admin\n  return <p>{show ? 1 : 2}</p>\nend\n"
    err = assert_raises(Lyn::CompileError) { Lyn::Compiler::FileCompiler.compile_source(src, file: "t.lynr") }
    assert_match(/\At\.lynr:4:.*the & operator isn't supported in the browser: use &&/, err.message)
  end

  def test_the_server_decides_admin_though_open_is_false_at_first
    page("index", <<~'LYNR')
      def Index(admin: false)
        open = state(false)
        secret = "x"
        if open and admin
          label = "a"
        else
          label = "b"
        end
        return <main><button id="b" onClick={-> { open = !open }}>x</button><p id="out">{label}</p></main>
      end
    LYNR
    assert_equal %w[b b], run_page("/", %w[b])["out"]
    assert_includes @body, '"__if":{"1":false}'
  end

  # (the server only asks because the browser may need the answer later: it has shown nothing that depends on it)
  def test_a_condition_that_raises_sends_neither_side
    page("index", <<~'LYNR')
      def Panel(user:, secret:)
        open = state(false)
        if open
          if user["role"] == "guest"
            return <main><p id="out">guest</p></main>
          end
          return <main><p id="out">{secret}</p></main>
        end
        return <main><button id="b" onClick={-> { open = true }}>x</button></main>
      end

      def Index
        return <div><Panel user={nil} secret={"s3cr3t-" + "v4lue"} /></div>
      end
    LYNR
    refute_includes get("/").body, "s3cr3t-v4lue"
  end

  def test_page_effects_after_an_early_return_are_not_sent_or_run
    page("index", <<~'LYNR')
      def Panel(admin:, secret:)
        n = state(0)
        return <main><button id="b" onClick={-> { n += 1 }}>x</button></main> if not admin
        Page.title("#{secret} #{n}")
        Page.head("<meta name=\"x\" content=\"#{secret}#{n}\">")
        return <main><button id="b" onClick={-> { n += 1 }}>x</button></main>
      end

      def Index
        return <div><Panel admin={Auth.user.is_a?(Hash)} secret={"s3cr3t-" + "v4lue"} /></div>
      end
    LYNR
    assert_equal [UNTITLED, UNTITLED], run_page("/", %w[b], watch: [], title: true)["title"]
    refute_includes @body, "s3cr3t-v4lue"
    assert_equal ["s3cr3t-v4lue 0", "s3cr3t-v4lue 1"], run_page("/", %w[b], watch: [], title: true, user: { "id" => 1 })["title"]
  end

  def test_a_prop_read_only_by_markup_that_is_not_rendered_is_not_sent
    page("index", <<~'LYNR')
      def Panel(user:, secret:, note:)
        n = state(0)
        return <main><button id="b" onClick={-> { n += 1 }}>{n}</button></main> unless user
        return (
          <main>
            <button id="b" onClick={-> { n += 1 }}>x</button>
            <p id="out">{n > 0 ? secret : ""}</p>
            <p permission="notes.read" title={n > 5 ? note : ""}>{n}</p>
          </main>
        )
      end

      def Index
        return <div><Panel user={Auth.user.is_a?(Hash)} secret={"s3cr3t-" + "v4lue"} note={"n0te-" + "v4lue"} /></div>
      end
    LYNR
    guest = get("/").body
    refute_includes guest, "s3cr3t-v4lue"
    refute_includes guest, "n0te-v4lue"
    user = get("/", user: { "id" => 1 }).body
    assert_includes user, "s3cr3t-v4lue"
    refute_includes user, "n0te-v4lue" # (no permission: the element isn't there)
  end

  def test_a_server_function_in_a_branch_the_server_rules_out_is_not_called
    page("index", <<~'LYNR')
      def load_secret
        $lyn_if_calls = $lyn_if_calls.to_i + 1
        return "s3cr3t-" + "v4lue"
      end

      def Index
        open = state(false)
        admin = Auth.user.is_a?(Hash)
        if admin and load_secret() == "s3cr3t-v4lue" and open
          label = "in"
        else
          label = "out"
        end
        return <main><button id="b" onClick={-> { open = !open }}>x</button><p id="out">{label}</p></main>
      end
    LYNR
    $lyn_if_calls = 0
    assert_equal %w[out out], run_page("/", %w[b])["out"]
    assert_equal 0, $lyn_if_calls
    assert_equal %w[out in], run_page("/", %w[b], user: { "id" => 1 })["out"]
    assert_equal 1, $lyn_if_calls
    refute_includes @body, "s3cr3t-v4lue"
  ensure
    $lyn_if_calls = nil
  end

  # --- The documentation's examples --------------------------------------------------------------------------------------

  def test_the_inbox_of_the_docs
    page("inbox", doc_example("# ui/pages/inbox.lynr"))
    got = run_page("/inbox", %i[li button button button], watch: [], selectors: %w[h2 article])
    assert_equal ["2 messages", "", "2 messages", "1 messages", "No messages"], got["h2"]
    assert_equal ["", "BackNoon at the corner place.", "", "", ""], got["article"]
  end

  def test_the_salaries_of_the_docs
    page("index", doc_example("# ui/components/salaries.lynr") + <<~'LYNR')
      def Index
        return <main><Salaries is_admin={Auth.user.is_a?(Hash)} rows={[{ "name" => "Ana", "salary" => 4321 }]} /></main>
      end
    LYNR
    assert_equal ["Not for you", "Ask your manager for access."], run_page("/", %i[p], watch: [], selectors: %w[p])["p"]
    refute_includes @body, "4321"
    assert_equal ["", "Ana: 4321"], run_page("/", %i[button], watch: [], selectors: %w[ul], user: { "id" => 1 })["ul"]
  end

  # --- Components in markup the browser renders ---------------------------------------------------------------------------

  BADGE = <<~'LYNR'
    def tone_of(done) = done ? "green" : "gray"
    def Badge(label:, done: false, tone: tone_of(done), children: nil)
      text = "#{label}!"
      return (<b class={tone}>{text}{children}</b>)
    end
  LYNR

  def component(name, code)
    FileUtils.mkdir_p(File.join(@dir, "ui/components"))
    File.write(File.join(@dir, "ui/components", "#{name}.lynr"), code)
  end

  def test_components_in_a_list_a_condition_and_with_a_prop_of_state
    component("badge", BADGE)
    page("index", <<~'LYNR')
      def tone_of(done) = "another helper of this name"
      def Dot(n:) = (<i>{n}</i>)
      def Row(item:)
        return (<span><Badge label={item["t"]} done={item["on"]} /><Dot n={item["id"]} /></span>)
      end
      def Index
        n = state(0)
        rows = state([{ "id" => 1, "t" => "a", "on" => false }, { "id" => 2, "t" => "b", "on" => true }])
        flip = -> { n += 1; rows = rows.map { |r| r.merge("on" => !r["on"]) } }
        return (
          <main>
            <button id="go" onClick={flip}>go</button>
            <p id="list">{rows.map { |r| <Row key={r["id"]} item={r} /> }}</p>
            <p id="cond">{n > 0 && <Badge label="shown"><em>{n}</em></Badge>}</p>
            <p id="prop"><Badge label={"n#{n}"} tone="red" /></p>
            <p id="tone">{tone_of(n > 0)}</p>
          </main>
        )
      end
    LYNR
    got = run_page("/", %w[go go], watch: %w[list cond prop tone], selectors: [".green"])
    assert_equal ["a!1b!2"] * 3, got["list"]
    assert_equal ["b!", "a!", "b!"], got[".green"]
    assert_equal ["", "shown!1", "shown!2"], got["cond"]
    assert_equal %w[n0! n1! n2!], got["prop"]
    assert_equal ["another helper of this name"] * 3, got["tone"]
  end

  def test_two_files_of_a_page_can_have_a_component_of_one_name
    page("Layout", "def Chip(n:) = (<b>layout {n}</b>)\ndef Layout(children: nil)\n  m = state(0)\n  return <div><button id=\"one\" onClick={-> { m += 1 }}>1</button><p id=\"a\"><Chip n={m} /></p>{children}</div>\nend\n")
    page("index", "def Chip(n:) = (<b>page {n}</b>)\ndef Index\n  n = state(0)\n  return <div><button id=\"two\" onClick={-> { n += 1 }}>2</button><p id=\"b\"><Chip n={n} /></p></div>\nend\n")
    got = run_page("/", %w[one two], watch: %w[a b])
    assert_equal ["layout 0", "layout 1", "layout 1"], got["a"]
    assert_equal ["page 0", "page 0", "page 1"], got["b"]
  end

  def test_the_components_code_comes_only_with_markup_that_uses_it
    component("badge", BADGE)
    page("index", "def Index\n  n = state(0)\n  return <main><button onClick={-> { n += 1 }}>{n}</button><Badge label=\"x\" /></main>\nend\n")
    refute_includes get("/").body, "tone_of"
    refute_includes get("/").body, "__pe.cmp"
  end

  def test_a_component_with_a_permission_is_sent_to_who_has_it
    component("chip", "permission \"money.view\"\ndef Chip(n:)\n  return <b>secret margin {n}</b>\nend\n")
    page("index", "def Index\n  n = state(0)\n  return <main><button id=\"go\" onClick={-> { n += 1 }}>go</button><p id=\"out\"><Chip n={n} /></p></main>\nend\n")
    assert_equal ["", ""], click("/", "go", 1)["out"]
    refute_includes @body, "secret margin"
    seen = run_page("/", %w[go], user: { "id" => 1, "permissions" => ["money.view"] })["out"]
    assert_equal ["secret margin 0", "secret margin 1"], seen
  end

  # name => [the component, part of the message]
  NOT_THERE = {
    "state" => ["def Bad\n  m = state(1)\n  return <b>{m}</b>\nend", "it has state of its own"],
    "a handler" => ["def Bad\n  return <b onClick={-> { nil }}>x</b>\nend", "it has event handlers of its own"],
    "auth" => ["auth\ndef Bad\n  return <b>x</b>\nend", "it has auth above it"],
    "server code" => ["def Bad\n  size = File.size(\"/etc/hosts\")\n  return <b>{size}</b>\nend", "its code can't run there"],
    "one inside it" => ["def Bad\n  return <i><Inner /></i>\nend\ndef Inner\n  m = state(1)\n  return <b>{m}</b>\nend", "it shows <Inner>: it has state of its own"]
  }.freeze

  NOT_THERE.each do |name, (code, part)|
    define_method("test_a_component_the_browser_cannot_render_#{name.tr(' ', '_')}") do
      component("bad", "#{code}\n")
      page("index", "def Index\n  n = state(0)\n  return (\n    <main onClick={-> { n += 1 }}>\n      {n > 0 ? <Bad /> : nil}\n    </main>)\nend\n")
      err = assert_raises(Lyn::CompileError) { Lyn::Http::App.from_config(@dir, hot: false) }
      assert_match(%r{ui/pages/index\.lynr:5:\d+: <Bad> is in markup}, err.message)
      assert_includes err.message, part
      page("index", "def Index\n  n = state(0)\n  return <main onClick={-> { n += 1 }}>{n}<Bad /></main>\nend\n")
      Lyn::Http::App.from_config(@dir, hot: false) # (where it always is, it's fine)
    end
  end

  def test_an_unknown_component_there_is_an_error
    page("index", "def Index\n  n = state(0)\n  return <main onClick={-> { n += 1 }}>{n > 0 && <Nope />}</main>\nend\n")
    err = assert_raises(Lyn::CompileError) { Lyn::Http::App.from_config(@dir, hot: false) }
    assert_includes err.message, "there is no component of that name"
  end

  # --- Compile errors -------------------------------------------------------------------------------------------------------

  # name => [what stands after `n = state(0)` (line 3 on), the line, part of the message]
  ERRORS = {
    "changed in a loop" => ["label = \"\"\n3.times { |i| label += n.to_s }\nreturn <p>{label}</p>", 4, "label"],
    "changed in a while" => ["label = n\nwhile label < 3\n  label += 1\nend\nreturn <p>{label}</p>", 5, "label"],
    "changed in begin" => ["label = \"\"\nbegin\n  label = n.to_s\nrescue StandardError\n  label = \"?\"\nend\nreturn <p>{label}</p>", 5, "label"],
    "a list changed in place" => ["rows = [n]\nif n > 0\n  rows << 2\nend\nreturn <p>{rows.length}</p>", 5, "rows"],
    "a return in a loop over state" => ["[1, 2].each { |i| return <b>{i}</b> if n == i }\nreturn <p>{n}</p>", 3, "inside a loop"],
    "a return in case/in" => ["case { n: n }\nin { n: 0 } then return <b>zero</b>\nelse nil\nend\nreturn <p>{n}</p>", 4, "inside a loop"],
    "a title in a loop" => ["[1, 2].each { |i| Page.title(\"T\#{n}\") if n == i }\nreturn <p>{n}</p>", 3, "Page.title"],
    "a redirect in an expression" => ["if n > 0\n  Page.redirect(\"/x\") and return\nend\nreturn <p>{n}</p>", 4, "on a line of its own"],
    "children in a returned branch" => ["return <b>{children}</b> if n > 0\nreturn <p>{n}</p>", 3, "hidden={...}"],
    "state() in an if" => ["if n > 0\n  m = state(1)\nend\nreturn <p>{n}</p>", 4, "state()"],
    "state() after a return" => ["return <b>{n}</b> if n > 0\nm = state(1)\nreturn <p>{m}</p>", 4, "state"],
    "assigning state in the body" => ["if n > 5\n  n = 0\nend\nreturn <p>{n}</p>", 4, "n"],
    "a server function in a branch" => ["label = \"\"\nif n > 0\n  label = load_it(n)\nend\nreturn <p>{label}</p>", 5, "load_it"],
    "a plain local in a returned branch" => ["total = File.size(\"/etc/hosts\")\nreturn <b>{total}</b> if n > 0\nreturn <p>{n}</p>", 4, "total can't be computed in the browser (line 3: File.size"],
    "a component in a returned branch" => ["return <Other /> if n > 0\nreturn <p>{n}</p>", 3, "<Other> is in markup the browser renders again"]
  }.freeze

  ERRORS.each do |name, (code, line, part)|
    define_method("test_error_#{name.gsub(/\W+/, '_')}") do
      src = "def Index(children: nil)\n  n = state(0)\n#{indent(code)}\nend\ndef Other\n  return <i onClick={-> { nil }}>o</i>\nend\ndef load_it(n)\n  return File.read(\"/etc/hosts\") + n.to_s\nend\n"
      err = assert_raises(Lyn::CompileError, name) { Lyn::Compiler::FileCompiler.compile_source(src, file: "t.lynr") }
      assert_match(/\At\.lynr:#{line}:/, err.message, name)
      assert_includes err.message, part, name
    end
  end

  # Known only when the page renders: the prop isn't data that can be sent
  def test_an_object_an_if_on_state_needs_is_an_error_that_names_it
    page("index", <<~'LYNR')
      def Box(at:)
        n = state(0)
        return <b>{at.year}</b> if n > 0
        return <p>{n}</p>
      end

      def Index
        return <main><Box at={Time.at(0)} /></main>
      end
    LYNR
    tester = Lyn::Testing::AppTester.new(Lyn::Http::App.from_config(@dir, hot: false))
    _, log = capture_io { @status = tester.get("/").status }
    assert_equal 500, @status
    assert_includes log, "<Box>: the browser needs the prop at"
  end

  # What the browser doesn't read, or what no state decides, still compiles
  def test_code_the_browser_does_not_need_still_compiles
    page("index", <<~'LYNR')
      def Index(kind: "b")
        n = state(0)
        total = 0
        [1, 2, 3].each { |i| total += i }
        rows = []
        rows << "a" if kind == "b"
        begin
          note = Integer("x")
        rescue ArgumentError
          note = "none"
        end
        case { kind: kind }
        in { kind: "z" } then return <p>z</p>
        else nil
        end
        %w[x y].each { |k| return <p>{k}</p> if k == kind }
        return <main><button id="inc" onClick={-> { n += 1 }}>+</button><p id="out">{n}</p><p id="sum">{total} {rows} {note}</p></main>
      end
    LYNR
    got = run_page("/", %w[inc], watch: %w[out sum])
    assert_equal %w[0 1], got["out"]
    assert_equal ["6 a none", "6 a none"], got["sum"]
  end

  private

  # A page with a component that has n, a counter on state, and the props admin (true for a user) and secret
  def flag_page(body)
    page("index", <<~LYNR)
      def Panel(admin:, secret:)
        n = state(0)
      #{body}
      end

      def Index
        return <div><Panel admin={Auth.user.is_a?(Hash)} secret={"s3cr3t-" + "v4lue"} /></div>
      end
    LYNR
  end

  def assert_flag(name, denied = "no")
    assert_equal ["no", denied, denied], click("/", "inc", 2)["out"], "#{name}: a guest"
    refute_includes @body, "s3cr3t-v4lue", "#{name}: a guest's page"
    assert_equal ["no", "s3cr3t-v4lue", "s3cr3t-v4lue"], run_page("/", %w[inc inc], user: { "id" => 1 })["out"], "#{name}: an admin"
    assert_includes @body, "s3cr3t-v4lue", name
  end

  def indent(code, by = "  ") = code.lines.map { |l| by + l }.join

  def doc_example(marker)
    File.read(File.expand_path("../docs/components.md", __dir__)).scan(/^```ruby\n(.*?)^```/m).flatten.find { |b| b.start_with?(marker) }
  end

  def page(name, code)
    path = File.join(@dir, "ui/pages", "#{name}.lynr")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, code)
  end

  def get(path, user: nil, &block)
    app = Lyn::Http::App.from_config(@dir, hot: false)
    tester = Lyn::Testing::AppTester.new(app)
    tester.acting_as(user) if user
    res = tester.get(path)
    assert_equal 200, res.status, res.body[0, 600]
    res
  end

  def click(path, id, times, watch: %w[out]) = run_page(path, [id] * times, watch: watch)

  # Loads the page and clicks the elements with these ids (a symbol: the first such tag): { watched id => its text at first and after each click }.
  # The text the server sent has to be the one the browser starts with.
  def run_page(path, clicks, watch: %w[out], title: false, selectors: [], user: nil, others: {})
    skip "node not installed" unless system("node", "-v", out: File::NULL, err: File::NULL)
    body = get(path, user: user).body
    @body = body
    file = File.join(@dir, "pages.json")
    File.write(file, JSON.generate({ path => { "body" => body } }.merge(others)))
    by_selector = watch.to_h { |id| ["[id=\"#{id}\"]", id] }
    by_selector["title"] = "title" if title
    selectors.each { |s| by_selector[s] = s }
    spec = { "watch" => by_selector.keys, "actions" => clicks.map { |id| { "selector" => id.is_a?(Symbol) ? id.to_s : "[id=\"#{id}\"]", "type" => "click" } } }
    out, status = Open3.capture2e("node", File.join(__dir__, "js/doc_challenge.js"), file, File.join(__dir__, "../runtime/dist"), path, JSON.generate(spec))
    assert status.success?, out
    got = JSON.parse(out.lines.last)
    assert_empty got["errors"], path
    @fetches = got["fetches"]
    got["texts"].to_h do |sel, texts|
      assert_equal texts[0], texts[1], "#{sel}: the server's text, then the browser's"
      [by_selector[sel], texts.drop(1)]
    end
  end
end
