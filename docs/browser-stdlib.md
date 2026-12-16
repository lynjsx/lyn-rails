# Ruby Functions in the Browser (`__pe.rb`)

Event handlers and reactive markup are written in Ruby, but they run in the browser, and browsers only run
JavaScript. Lyn Rails translates that Ruby into JavaScript when it compiles your `.lynr` files. This page explains
which Ruby you can use there, where the browser behaves differently from Ruby, and how Lyn keeps the amount of
JavaScript small.

When interactive `.lynr` components call idiomatic Ruby methods on strings, arrays, hashes, or numbers inside reactive
expressions or event handlers, Lyn Rails compiles them to tree-shaken helpers from `runtime/dist/rb.json`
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
| Reactive `Page.title` / `Page.head` arguments | `Page.title("(#{unread}) Inbox")` |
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
is `""` and `"".empty?` is `true`).

| Category | Supported Ruby Methods & Idioms |
| --- | --- |
| **Strings** | `.upcase`, `.downcase`, `.capitalize`, `.strip`, `.lstrip`, `.rstrip`, `.chomp`, `.length`, `.size`, `.empty?`, `.include?`, `.start_with?`, `.end_with?`, `.split`, `.gsub`, `.sub`, `.chars`, `.lines`, `.reverse`, `.slice(start, length)`, `.index`, `.to_s`, `.to_i`, `.to_f`, `"#{interp}"`, `+` |
| **Numbers** | `+ - * / % **`, `== != < <= > >=`, `.abs`, `.round`, `.round(digits)`, `.floor`, `.ceil`, `.clamp(min, max)`, `.between?(min, max)`, `.even?`, `.odd?`, `.zero?`, `.positive?`, `.negative?`, `.to_s`, `.to_i`, `.to_f` |
| **Arrays** | `.map` / `.collect`, `.each_with_index` (like `map` with the index as second block variable), `.select` / `.filter`, `.reject`, `.find` / `.detect`, `.any?`, `.all?`, `.none?`, `.count` (with no argument, a value, or a block), `.sum` (with or without a block), `.min`, `.max`, `.uniq`, `.compact`, `.flatten`, `.sort`, `.sort_by`, `.group_by`, `.first`, `.first(n)`, `.last`, `.last(n)`, `.take(n)`, `.drop(n)`, `.concat`, `.include?`, `.reverse`, `.join`, `.slice(start, length)`, `.index`, `.length`, `.size`, `.empty?`, `.delete(value)`, `list[i]` and `list[i] = v` (negative too), `a + b`, `&:method` shorthand (`names.map(&:upcase)`) |
| **Ranges** | `(1..5)` and `(1...5)` become arrays: `(1..pages).map { |n| ... }` |
| **Hashes** | `h["key"]`, `h["key"] = value`, `.delete(key)`, `.keys`, `.values`, `.merge`, `.fetch(key, default)`, `.dig("a", "b")`, `.include?(key)`, `.length`, `.size`, `.empty?`, `.map` / `.select` / `.reject` with `|key, value|`, `.compact`, `{ **other, "k" => v }` |
| **Equality** | `==` and `!=` compare arrays and hashes by their contents, as in Ruby: `[1, 2] == [1, 2]` is `true`, and so is `{ "a" => 1, "b" => 2 } == { "b" => 2, "a" => 1 }` |
| **JSON** | `JSON.generate(value)`, `JSON.pretty_generate(value)`, `JSON.parse(text)` (and JavaScript's `JSON.stringify` / `JSON.parse`), keeping each hash's key order |
| **Truthiness & Nil** | Ruby truthiness (`false` and `nil` are falsy; `0` and `""` are truthy!), `.nil?`, `.present?`, `.blank?`, `||`, `&&`, `!`, `||=`, ternary `a ? b : c` |
| **Control flow** | `if` / `elsif` / `else`, `unless`, modifier `if` / `unless`, `case` / `when`, `begin` / `rescue => err` / `ensure`, `raise "message"`, local variables, lambdas (`-> { }`, `lambda { }`) |
| **Formatting** | `format(...)` / `sprintf(...)` with `%s`, `%d`, `%f` and `%.2f`-style precision |
| **Z-Index** | `z_index(:modal, 0)`, `z_index_next(:modal)`, `z_index_release(:modal, z)` |
| **Navigation** | `navigate(url, shallow:, replace:, reload:, title:)`, `Page.title(...)`, `Page.head(...)`, `Page.path`, `Page.redirect(url)` |

Truthiness is Ruby's, not JavaScript's: in browser code `0` and `""` are still truthy, so `{count ? "yes" : "no"}`
shows "yes" for `0`, exactly as on the server.

So are `%` (`-7 % 3` is `2`, and `"%.1f" % x` formats), `.round` (halves away from zero: `(-2.5).round` is `-3`), and
a string's `.length`, `.slice` and `.index`, which count characters (an emoji is one).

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

Any method that is not in the lists above is **not translated**. Lyn writes it into the JavaScript as is, which
usually fails at runtime (`undefined`, or "is not a function"), and a method name ending in `?` (like `.key?`) is not
even valid JavaScript: it breaks the script of **every** component in the same file. `lynr check` does not catch
these, so watch the browser console for `[Lyn]` errors after a change.

| Not available | Use instead |
| --- | --- |
| `.each { ... }` | `.map { ... }` (or `.select`, `.find`, `.count`) |
| `.times { |i| ... }` | `(0...n).map { |i| ... }` |
| `list << item` | `list = list + [item]` |
| `.key?(k)`, `.has_key?(k)` | `h.include?(k)` or `h[k] != nil` |
| `.min_by`, `.max_by` | `.sort_by { ... }.first`, `.sort_by { ... }.last` |
| `.inject`, `.reduce` | `.sum { ... }`, or a `.map` followed by `.sum` |
| `.flat_map` | `.map { ... }.flatten` |
| `.to_sym`, `.tr`, `.ljust`, `.rjust`, `.zip`, `.each_slice`, `.sample`, `.shuffle` | compute on the server, in a server function or before the first render |
| `.strftime`, `Time.now`, `Date.today` | format dates on the server, and keep the formatted string in state |
| Constants (`MAX_ITEMS`, `LABELS`) | a literal value, a state variable, or a pure helper method that returns it |
| Bare `window`, `document`, `location` | `e.target`, `el`, or `el.ownerDocument` (bare browser globals are compiled as function calls in this version) |

A few JavaScript array methods happen to share their Ruby name (`.push`, `.pop`, `.shift`) and pass through to the
browser unchanged. They change the array in place; prefer `list = list + [item]` and `list.reject { ... }`, which
read the same way on the server and in the browser.

---

## Where the Browser Differs from Ruby

The helpers follow Ruby, but a few operators come straight from JavaScript. Know these before they surprise you:

| Ruby code | On the server | In the browser | What to do |
| --- | --- | --- | --- |
| `7 / 2` | `3` | `3.5` | Use `(a / b).floor` when you want whole numbers. |
| `2.0.to_s` or `{price}` with `2.0` | `"2.0"` | `"2"` | Format numbers with `format("%.2f", price)`. |
| `"abc".gsub(/\Aa/, "X")` | `"Xbc"` | `"abc"` | Regular expressions run as JavaScript regexes: use `^` and `$`, not `\A` and `\z`. |
| `format("%05d", n)` | `"00042"` | not supported | Only `%s`, `%d`, `%f`, `%.Nf` are supported in the browser. |
| `name.blank?`, `name.present?` | error outside Rails | works | Use `name.strip.empty?` in reactive markup. |
| `{ id: 1 }[:id]` | `1` | `1` (all keys become strings) | Use string keys everywhere (see [components](components.md#reactive-state--derived-locals)). |
| `{ 1 => "a" }.keys`, `{ 1 => "a" }["1"]` | `[1]`, `nil` | `["1"]`, `"a"` | A key is a string in the browser, as JSON makes it: an integer or symbol key becomes its string. The order is kept. |
| `{ 1 => "a", "1" => "b" }`, `{ a: 1, "a" => 2 }` | two keys | one key (`"1" => "b"`, `"a" => 2`) | Don't mix `1` and `"1"` (or `:a` and `"a"`) as keys of one hash. |
| `[3, 1].group_by(&:odd?)` | keys `true`, `false` | keys `"true"`, `"false"` | Group by a string. |
| `"a" < 1`, `[3, "a"].sort`, `nil > 0` | raises | `false`, `[3, "a"]`, `false` | Compare values of one type. |

`.blank?` and `.present?` come from Rails (ActiveSupport). In a standalone Lyn app the server render fails with
`undefined method 'blank?'` when reactive markup uses them, because that markup also runs on the server. Inside
event handlers, which only run in the browser, they are safe.

### Ruby Methods on Browser Values

Methods are translated by looking at the value they are called on. Values that come from the browser (anything
reached through a variable named `e`, `ev`, `event`, `el`, `elem`, `target`, `doc` or `win`, or through `Math`,
`JSON` and the other browser objects) are left to the browser, so Ruby methods on them are **not** translated:

```ruby
# Wrong: the browser has no "strip" property on strings, so name becomes nil
onInput={->(e) { name = e.target.value.strip }}

# Right: copy the value into a variable first, then use Ruby methods on it
onInput={->(e) {
  raw = e.target.value
  name = raw.strip
}}
```

For the same reason, do not name your own variables `target`, `event` or `el`.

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

- uses any constant (`Time`, `File`, `Db`, `MAX`, your own classes), an `@instance` or `$global` variable;
- calls a method without a receiver (like `format(...)` or `my_helper(...)`) that is neither one of the supported
  methods above nor another method of the same file;
- has a `route` or `auth` line above it;
- is called from an event handler, a `call()` lambda or `live()` anywhere in the file: then it is a **server
  function**, even if it is pure.

Two consequences:

- A helper that is **not** pure must not be used in reactive markup: the browser has no copy of it, and the update
  fails (`ReferenceError`). Keep the computed value in state instead.
- A helper used **both** in a handler (so it is a server function) and in reactive markup breaks the file's
  JavaScript. Use two helpers.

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

**1. Using a method from the "Not supported" table in a handler or reactive markup.** The component, and often
every other component in the same file, stops reacting. Check the browser console.

**2. Calling Ruby methods directly on `e.target.value`.** Copy it into a variable first.

**3. Expecting integer division.** `count / 2` can be a fraction in the browser. Use `.floor`.

**4. Showing floats without `format`.** The server prints `18.0`, the browser prints `18`. Use
`format("%.2f", price)` for money.

**5. Using `.blank?` / `.present?` in reactive markup in a standalone app.** The server render fails. Use
`.strip.empty?`.

**6. Using `\A` and `\z` in regexes in browser code.** Use `^` and `$`.

**7. Using constants in browser code.** A constant becomes its own name as a string (`"MAX_ITEMS"`). Use a literal
or state.

---

## Next Steps

- [Components & State](components.md): where handlers and reactive markup fit.
- [How Lyn Rails Works](concepts.md): the server/browser split in one picture.
- [CLI](cli.md): `lynr compile` and `lynr check`.
- [Lyn Studio & Testing](studio-lsp-testing.md): the Diagnostics panel.
