# Ruby Functions in the Browser (`__pe.rb`)

Event handlers and reactive markup are written in Ruby, but they run in the browser, and browsers only run
JavaScript. Lyn Ruby translates that Ruby into JavaScript when it compiles your `.lynr` files. This page explains
which Ruby you can use there, where the browser behaves differently from Ruby, and how Lyn keeps the amount of
JavaScript small.

When interactive `.lynr` components call idiomatic Ruby methods on strings, arrays, hashes, or numbers inside reactive
expressions or event handlers, Lyn Ruby compiles them to tree-shaken helpers from `runtime/dist/rb.json`
(`__pe.rb.*`). For example `name.strip.upcase` becomes `__pe.rb.upcase(__pe.rb.strip(s.name))`.

**Only the exact helpers called on a page are shipped**—plus their transitive internal dependencies. This is called
**tree-shaking**: like shaking a tree so only the leaves you need are left. A page whose islands only use `.upcase`
downloads the `upcase` helper and nothing else; a static page downloads none.

Read [Components & State](components.md) first if you have not: it explains state, event handlers and reactive
markup.

## Which Code Is Translated

Ruby is translated to JavaScript in these places, and only there:

| Place | Example |
| --- | --- |
| Event handlers | `onClick={-> { count += 1 }}` |
| Reactive markup: text, attributes, conditionals and lists that read state | `{items.select { |i| i["done"] }.length}` |
| Derived locals | `left = todos.count { |t| !t["done"] }` |
| `if`, `unless` and `case` that read state, with what they assign and return | `return <p>Done</p> if left == 0` |
| Reactive `Page.title` / `Page.head` / `Page.redirect` arguments | `Page.title("(#{unread}) Inbox")` |
| `call()` lambdas and options | `call(->(term) { search_books(term) })` |
| Pure helper methods used in reactive markup | `def plural(count, word) ... end` (see below) |

Everything else (the component body, markup that reads no state, lowercase methods called from handlers) runs as
normal Ruby on the server, where every Ruby method and gem is available.

Because reactive markup and derived locals run in **both** places (once on the server for the first HTML, then in the
browser after every change), they must use methods that exist in both: the ones listed below, minus `.blank?` and
`.present?` outside Rails (see [differences](#where-the-browser-differs-from-ruby)).

---

## Supported Ruby Methods in Reactive Expressions

These methods work in all the places above. The browser versions follow Ruby's behaviour (for example `nil.to_s`
is `""`, `"".empty?` is `true` and `format("%.2f", 2.675)` is `"2.68"`); the few exceptions are listed in
[Where the Browser Differs from Ruby](#where-the-browser-differs-from-ruby).

| Category | Supported Ruby Methods & Idioms |
| --- | --- |
| **Strings** | `.upcase`, `.downcase`, `.capitalize`, `.strip`, `.lstrip`, `.rstrip`, `.chomp`, `.ljust`, `.rjust`, `.center`, `.length`, `.size`, `.bytesize`, `.empty?`, `.include?`, `.start_with?`, `.end_with?`, `.match?`, `.split`, `.gsub`, `.sub` (with `"\\1"`, `"\\k<name>"` and `"\\0"` in the replacement, a hash, or a block), `.scan`, `.chars`, `.lines`, `.reverse`, `.slice(start, length)`, `str[i]`, `str[a, n]`, `str[a..b]`, `.index`, `.to_s`, `.to_i`, `.to_f`, `.inspect`, `=~`, `"#{interp}"` (arrays and hashes as Ruby writes them), `+`, `*`, `<<` |
| **Numbers** | `+ - * / % **`, `== != < <= > >= <=>`, `.abs`, `.round`, `.round(digits)`, `.floor`, `.ceil`, `.clamp(min, max)`, `.between?(min, max)`, `.even?`, `.odd?`, `.zero?`, `.positive?`, `.negative?`, `.to_s`, `.to_i`, `.to_f`, `Integer("12")`, `Float("1.5")`, `Math::PI` |
| **Arrays** | `.map` / `.collect`, `.flat_map`, `.filter_map`, `.each_with_index.map { |x, i| }` and `.map.with_index(1) { |x, i| }` (also after `each`, `select`, `reject`), `.select` / `.filter`, `.reject`, `.partition`, `.find` / `.detect`, `.find_index`, `.any?`, `.all?`, `.none?`, `.count` (with no argument, a value, or a block), `.tally`, `.sum` (with or without a block, Ruby's compensated float sum), `.inject` / `.reduce` (with a block or `:+`), `.min`, `.max`, `.min_by`, `.max_by`, `.uniq`, `.compact`, `.flatten`, `.sort`, `.sort_by`, `.group_by`, `.zip`, `.each_slice(n)`, `.take_while`, `.drop_while`, `.first`, `.first(n)`, `.last`, `.last(n)`, `.take(n)`, `.drop(n)`, `.concat`, `.include?`, `.reverse`, `.join`, `.slice(start, length)`, `.index`, `.length`, `.size`, `.empty?`, `.delete(value)`, `.dup`, `list[i]` and `list[i] = v` (negative too), `a + b`, `a - b`, `list << item`, `&:method` shorthand (`names.map(&:upcase)`) |
| **Ranges** | `(1..5)` and `(1...5)` become arrays: `(1..pages).map { |n| ... }` |
| **Hashes** | `h["key"]`, `h["key"] = value`, `h["key"] ||= []`, `h["n"] += 1`, `.delete(key)`, `.keys`, `.values`, `.merge`, `.fetch(key, default)`, `.dig("a", "b")`, `.include?(key)`, `.key?(key)`, `.length`, `.size`, `.empty?`, `.map` / `.select` / `.reject` / `.each` with `|key, value|`, `.compact`, `.to_a`, `.to_h`, `{ **other, "k" => v }` |
| **Equality** | `==` and `!=` compare arrays and hashes by their contents, as in Ruby: `[1, 2] == [1, 2]` is `true`, and so is `{ "a" => 1, "b" => 2 } == { "b" => 2, "a" => 1 }` |
| **JSON** | `JSON.generate(value)`, `JSON.pretty_generate(value)`, `JSON.parse(text)` (and JavaScript's `JSON.stringify` / `JSON.parse`), keeping each hash's key order |
| **Truthiness & Nil** | Ruby truthiness (`false` and `nil` are falsy; `0` and `""` are truthy!), `.nil?`, `.present?`, `.blank?`, `||`, `&&`, `!`, `||=`, `&.`, ternary `a ? b : c` |
| **Control flow** | `if` / `elsif` / `else`, `unless`, modifier `if` / `unless` / `while` / `until`, `case` / `when` (values, ranges, regexes, classes), `while`, `until`, `loop do`, `for x in list`, `.each` / `.each_pair` / `.each_with_index` / `.times` / `.upto` / `.downto` as statements, `next` and `break`, `begin` / `rescue` (several clauses) / `else` / `ensure`, `x = y rescue z`, `raise`, local variables, multiple assignment (`a, b = b, a`, `first, *rest = list`), lambdas (`-> { }`, `lambda { }`) and `.call` / `.()`, `.is_a?(Integer)` |
| **Formatting** | `format(...)` / `sprintf(...)` / `"..." % args`, as Ruby's: `%s %d %i %f %e %g %x %o %b %c %p %%`, flags `- + 0 #` and space, widths, precisions, `%<name>s` and `%{name}` |
| **Z-Index** | `z_index(:modal, 0)`, `z_index_next(:modal)`, `z_index_release(:modal, z)` |
| **Navigation** | `navigate(url, shallow:, replace:, reload:, title:)`, `Page.title(...)`, `Page.head(...)`, `Page.path`, `Page.redirect(url)` |

Truthiness is Ruby's, not JavaScript's: in browser code `0` and `""` are still truthy, so `{count ? "yes" : "no"}`
shows "yes" for `0`, exactly as on the server.

So are `%` (`-7 % 3` is `2`, and `"%.1f" % x` formats), `.round` (halves away from zero: `(-2.5).round` is `-3`),
`format` (it rounds the exact value of the float, like Ruby: `format("%.2f", 2.675)` is `"2.68"`, `format("%.0f", 0.5)`
is `"0"` and `format("%.2f", -0.0)` is `"-0.00"`), and a string's `.length`, `.slice`, `.index`, `.split("")` and
`<`, which count and compare characters (an emoji is one). `.strip` and `.split` remove the whitespace Ruby does
(spaces, tabs, line breaks, and for `.strip` also `"\0"`), not a non-breaking space.

### Loops, `next` and `break`

Loops work as in Ruby, also in event handlers and pure helpers: `next` skips to the next item (in a `.map` block,
`next nil` gives `nil` for that item) and `break` leaves a loop.

```ruby
def total_until_stop(items)
  total = 0
  items.each do |x|
    next if x.nil?
    break if x == "stop"
    total += x
  end
  total
end

def LoopDemo
  items = state([1, nil, 2, "stop", 5])
  evens = state([1, 2, 3, 4])
  return (
    <div>
      <p>{total_until_stop(items)}</p>
      <p>{evens.map { |n| next "-" if n.odd?; n * 10 }.join(" ")}</p>
      <button onClick={-> { items = items + [3] }}>More</button>
    </div>
  )
end
```

The page shows "3" and "- 20 - 40", on the server and after each click. `.each { ... }` gives back the list itself,
as in Ruby, so markup inside its block is never shown: build markup with `.map` (or `.each_with_index.map`), which
Lyn reports as a compile error when you forget.

### Errors in the Browser

`rescue` works in browser code. A failed server function call raises `Lyn::RpcError` there (`e.status`, `e.data`), and
`Lyn::ValidationError` when the server raised one, so a handler can show each field's message:

```ruby
<button onClick={-> {
  begin
    save_profile(form)
    errors = {}
  rescue Lyn::ValidationError => e
    errors = e.data["errors"]
  rescue Lyn::RpcError => e
    flash = "Could not save (#{e.status})"
  end
}}>Save</button>
```

Errors that browser code raises itself (`raise ArgumentError, "..."`, `Integer("12x")`) can be rescued by their class
too; `rescue => e` and `rescue StandardError` catch everything.

An error nothing rescues (in markup, a handler or `call()`) is logged to the console as
`[Lyn] <Component> ... failed:` and sent as a `lyn:error` event on `window` (`e.detail` has `error`, `component` and
`where`). Only what raised stops: the text, attribute or list that raised keeps what it showed, and the island's other
markup and the other islands on the page go on working. An island whose markup raises while the page loads (a page
cached before a change, say) doesn't stop the others from starting, and neither does a component whose code fails
while it registers (`where` is `registering`). The same goes for the code of the next page after SPA navigation
(`navigating`) and for a hot reload in development (`hot reload`): what fails is reported, and the other islands
still start.

### Hashes Keep Their Order

A hash keeps its keys in the order they were added, in the browser as on the server, also when its keys look like
numbers. A plain JavaScript object would not: it lists keys like `"10"` and `"2"` first, in ascending order, so
`{ "b" => 1, "10" => 2, "2" => 3 }` would loop as `2, 10, b`. Lyn keeps the order through everything a hash goes
through in the browser: literals, `h[k] = v`, `.delete` and adding a key again (it goes last), `.merge`, `.select`,
`.reject`, `.compact`, `.group_by`, `**` splats, state changes, the state the server sends, server function results,
`live()` updates, and `JSON.generate` / `JSON.parse` in browser code. `.keys`, `.values`, `.map` and loops in markup
see the keys in that order, and what goes back to the server (server function arguments) is written in it too.

What JSON can't carry is a key's type: in the browser every key is a string (see the table below).

### Browser Features You Can Use

Inside event handlers you can also use what the browser offers:

- **The event and the element**: `e.target.value`, `e.target.checked`, `e.target.files[0]`, `e.key`,
  `e.preventDefault()`, `e.stopPropagation()`, `e.dataTransfer.setData(...)`, and in `onMount`, `el.focus()`.
  Properties and methods on these objects are passed to the browser as written.
- **Browser functions**, called with parentheses: `setTimeout`, `clearTimeout`, `setInterval`, `clearInterval`,
  `requestAnimationFrame`, `fetch`, `alert`, `confirm`, `prompt`, `encodeURIComponent`, `decodeURIComponent`,
  `parseInt`, `parseFloat`.
- **Browser classes and objects**: `Math.max(a, b)`, `Date.now()`, `JSON.stringify(data)`, and `.new` on browser
  classes, which becomes JavaScript's `new`: `URLSearchParams.new("a=1")`, `FormData.new`, `Date.new`.

```ruby
<button onClick={-> { items = [] if confirm("Delete everything?") }}>Clear</button>
```

Clicking shows the browser's "OK / Cancel" box; `items` is emptied only after "OK".

---

## Not Supported in the Browser

Ruby that Lyn can't translate is a **compile error**, with the file and line: `lynr check`, `lynr compile` and
`lynr serve` all report it, and nothing reaches the browser. (Before, it was written into the JavaScript as is, and
failed in the browser, or broke the script of every component in the file.) For example:

```text
ui/pages/report.lynr:14:1: the method tr isn't available in the browser: use gsub instead (in browser code)
ui/pages/report.lynr:20:1: MAX_ITEMS isn't available in the browser: ... (in browser code)
```

| Not available | Use instead |
| --- | --- |
| `.tr`, `.squeeze` | `.gsub` |
| `.sample`, `.shuffle`, `.cycle`, `.step` | compute on the server, or a loop |
| `.strftime`, `Time.now`, `Date.today` | format dates on the server, and keep the formatted string in state |
| Constants (`MAX_ITEMS`, `LABELS`) | a literal value, a state variable, or a pure helper method that returns it |
| `@instance` and `$global` variables, `self` | state, props, or locals |
| Methods ending in `?` or `!` not listed above (`.frozen?`, `.map!`) | the listed form (`.map`, then assign) |
| `case ... in` (pattern matching), `return` and `break` inside a block | `case ... when`; `next`, or a loop |
| A server function in reactive markup (`{fetch_total(id)}`) | call it from an event handler and keep the result in state, or use `call()` |
| Regex syntax JavaScript lacks (`(?i)` inline options, atomic groups, possessive `++`, `\G`, `\K`, `\p{...}`, the `x` flag) | a plain regex: `\A`, `\z`, `\Z`, `\h` and `/m` are translated |

A few JavaScript array methods happen to share their Ruby name (`.push`, `.pop`, `.shift`) and pass through to the
browser unchanged. They change the array in place; prefer `list << item` or `list = list + [item]` and
`list.reject { ... }`, which read the same way on the server and in the browser.

---

## Where the Browser Differs from Ruby

The helpers follow Ruby, but JavaScript has one kind of number and no symbols. Know these before they surprise you:

| Ruby code | On the server | In the browser | What to do |
| --- | --- | --- | --- |
| `7 / 2` | `3` | `3.5` | Use `(a / b).floor` when you want whole numbers. |
| `2.0.to_s` or `{price}` with `2.0`, `1e20.to_s` | `"2.0"`, `"1.0e+20"` | `"2"`, `"100000000000000000000"` | A whole-number float reaches the browser as the same number as the integer (JSON has one kind of number). The page keeps the server's `2.0` when it loads, also next to other text (`{price} kg`), and until `price` changes; a new value is written the browser's way (`3`, not `3.0`). Format numbers with `format("%.2f", price)`. Other floats print as Ruby prints them (`0.1 + 0.2` is `0.30000000000000004`, `1.0e-05`). |
| `[1, 1.0].uniq`, `1.0.is_a?(Float)` | `[1, 1.0]`, `true` | `[1]`, `false` | The same: `1.0` is `1` in the browser. |
| `2 ** -1` | `(1/2)` (a Rational) | `0.5` | Use `1.0 / 2`. |
| `9007199254740993`, `2 ** 64` | exact | `9007199254740992`, `18446744073709552000` | Integers beyond ±(2^53 − 1) lose digits in the browser (JavaScript numbers are floats). As with `2.0`, the page shows the server's digits when it loads, until the value changes. Keep big IDs and amounts as strings, and do their arithmetic on the server. |
| `name.blank?`, `name.present?` | error outside Rails | works | Use `name.strip.empty?` in reactive markup. |
| `nil.upcase`, `nil.length` | raises `NoMethodError` | `""`, `0` | The helpers that read treat `nil` as empty. Don't count on the error. What adds to or changes a value raises as in Ruby: `nil << 1`, `hash << 1`, `list["x"] = 1`, `list.merge(hash)`. |
| `{ id: 1 }[:id]`, `:a.inspect` | `1`, `":a"` | `1` (all keys become strings), `"a"` | A symbol is a string in the browser. Use string keys everywhere (see [components](components.md#reactive-state--derived-locals)). |
| `{ 1 => "a" }.keys`, `{ 1 => "a" }["1"]` | `[1]`, `nil` | `["1"]`, `"a"` | A key is a string in the browser, as JSON makes it: an integer or symbol key becomes its string. The order is kept. |
| `{ 1 => "a", "1" => "b" }`, `{ a: 1, "a" => 2 }` | two keys | one key (`"1" => "b"`, `"a" => 2`) | Don't mix `1` and `"1"` (or `:a` and `"a"`) as keys of one hash. |
| `[3, 1].group_by(&:odd?)` | keys `true`, `false` | keys `"true"`, `"false"` | Group by a string. |
| `"a" < 1`, `[3, "a"].sort`, `nil > 0` | raises | `false`, `[3, "a"]`, `false` | Compare values of one type. |
| `"#{ { "a" => 1 } }"` on Ruby 3.3 | `{"a"=>1}` | `{"a" => 1}` | The browser writes hashes as Ruby 3.4 does. |
| `"1.e3".to_f` on Ruby 3.3 | `1.0` | `1000.0` | The browser reads a number with nothing after the dot as Ruby 3.4 does. Write `"1.0e3"`. |
| `rescue TypeError` around `nil + 1` | caught | not caught (`nil + 1` doesn't raise in the browser) | Rescue `StandardError`, or check for `nil` first. |

### Ruby Methods on Browser Values

Values that come from the browser (anything reached through a variable named `e`, `ev`, `event`, `el`, `elem`,
`target`, `doc` or `win`, or through `Math`, `JSON` and the other browser objects) are the browser's: their
properties and methods are passed through as written (`e.target.value`, `e.preventDefault()`, `Math.max(a, b)`).

The Ruby methods listed above work on them too: `e.target.value.strip`, `e.key.downcase` and
`e.dataTransfer.getData("text/plain").to_i` do what they do in Ruby. The exceptions are the names JavaScript has as
well (`length`, `slice`, `split`, `join`, `map`, `concat`, `reverse`, `filter`, `find`, `sort`, `keys`, `values`,
`delete`), which call JavaScript's own, and the methods of a browser object itself (`Math.round(x)` is JavaScript's
`Math.round`). When you want Ruby's, copy the value into a variable first:

```ruby
onInput={->(e) {
  raw = e.target.value
  words = raw.split            # Ruby's split: on runs of whitespace
}}
```

---

## Pure Helper Methods (`__pe.fn`)

A lowercase method can run in the browser too, if it is **pure**: it only uses its arguments, the methods above, and
other methods of the same file. Lyn compiles such a method to JavaScript (`__pe.fn.name`) and reactive markup calls
it in both places:

```ruby
# ui/pages/stdlib_demo.lynr
def plural(count, word)
  count == 1 ? "1 #{word}" : "#{count} #{word}s"
end

def StdlibDemo
  tags = state(["ruby", "web", "jsx", "ruby"])
  input = state("")
  scores = state({ "ana" => 12, "ben" => 7 })

  unique_tags = tags.uniq.sort
  best = scores.keys.sort_by { |name| -scores[name] }.first

  add_tag = ->(e) do
    e.preventDefault()
    tag = input.strip.downcase.gsub(" ", "-")
    tags = tags + [tag] unless tag.empty?
    input = ""
  end

  return (
    <section>
      <p>{plural(unique_tags.length, "tag")}: {unique_tags.map { |t| "##{t}" }.join(", ")}</p>
      <p>Top scorer: {best.capitalize} with {scores[best]} points</p>
      <p>Average: {format("%.1f", scores.values.sum / scores.length.to_f)}</p>
      <form onSubmit={add_tag}>
        <input value={input} onInput={->(e) { input = e.target.value }} />
        <button type="submit">Add tag</button>
      </form>
    </section>
  )
end
```

`/stdlib-demo` shows "3 tags: #jsx, #ruby, #web", "Top scorer: Ana with 12 points" and "Average: 9.5". Type
"  Hot Wire " and press Enter: the first line becomes "4 tags: #hot-wire, #jsx, #ruby, #web". `plural` ran on the
server for the first render and in the browser after the change.

A method is **not** pure, and stays on the server, when it:

- uses a constant other than `JSON`, `Math` and the browser objects (`Time`, `File`, `Db`, `MAX`, your own
  classes), an `@instance` or `$global` variable;
- calls a method without a receiver that is neither one of the supported methods above (`format`, `Integer`,
  `puts`, ...) nor another method of the same file;
- uses Ruby the browser compiler can't translate (see [Not Supported](#not-supported-in-the-browser)), or calls a
  method that isn't pure;
- has a `route`, `auth`, `admin`, `rate_limit` or `permission` line above it;
- is called from an event handler, a `call()` lambda or `live()` anywhere in the file: then it is a **server
  function**, even if it is pure.

Using a helper that is not pure in reactive markup is a compile error that says why it can't run in the browser:

```text
ui/pages/report.lynr:12:1: label() can't run in the browser (it uses Time, which only the server has), and this
code runs there (in browser code)
```

Keep the computed value in state instead. A helper used **both** in a handler (so it is a server function) and in
reactive markup is a compile error too: use two helpers.

Pure helpers of a file are sent to the browser whenever one of that file's components is on the page, even helpers
only the server uses. They contain code, never data, but do not put secrets in them.

---

## Inspecting Your Exact Tree-Shaken Footprint

Use `lynr compile` or **Lyn Studio → Diagnostics** to inspect the exact byte count and helper list emitted for any
`.lynr` file:

```bash
lynr compile examples/taskboard/ui/pages/index.lynr
# === JS (modules: blocks, server, live, call, nav; rb: truthy, upcase, select, map, count) ===
```

The `=== JS` line lists the runtime **modules** the file needs (`blocks` for lists and conditionals, `server` for
server functions, `call` for `call()`, `live` for `live()`, `context` for `context()`, `nav` for navigation) and the
**rb helpers** it uses. Below it is the generated JavaScript, which is the best way to answer "does this line run in
the browser, and what does it become?". A page includes the modules and helpers of the files whose islands it
renders.

---

## Server-Only Code Stays Strictly on the Server

Server-only Ruby is never bundled for the browser. Code that uses ActiveRecord, `Lyn::Db`, `File`, `Net::HTTP`,
`ENV`, `Time`, `Lyn::Mail`, `Lyn::Storage`, `Lyn::Queue` or any other constant can only run on the server. To use it
from the browser, put it in a lowercase method and call that method from an event handler: Lyn turns the call into a
CSRF-protected `POST /_lyn/rpc` request instead, and the method runs on the server.

Lyn never translates the bodies of these methods to JavaScript: the browser only knows their names and sends their
arguments. Remember that the arguments come from the browser, so validate them (see
[forms](components.md#controlled-forms-validation--server-rpcs)).

---

## Common Mistakes

**1. Expecting Ruby's `split`, `slice` or `length` on `e.target.value`.** These call JavaScript's own. Copy the
value into a variable first.

**2. Expecting integer division.** `count / 2` can be a fraction in the browser. Use `.floor`.

**3. Showing floats without `format`.** The server prints `18.0`, the browser prints `18` (the page keeps `18.0` when
it loads, and shows the browser's way once the value changes). Use `format("%.2f", price)` for money.

**4. Using `.blank?` / `.present?` in reactive markup in a standalone app.** The server render fails. Use
`.strip.empty?`.

**5. Building markup with `.each`.** `.each` gives back the list, so its markup is never shown (a compile error in a
block). Use `.map`.

---

## Next Steps

- [Components & State](components.md): where handlers and reactive markup fit.
- [How Lyn Ruby Works](concepts.md): the server/browser split in one picture.
- [CLI](cli.md): `lynr compile` and `lynr check`.
- [Lyn Studio & Testing](studio-lsp-testing.md): the Diagnostics panel.
