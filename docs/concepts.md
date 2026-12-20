# How Lyn Ruby Works

This page explains the ideas behind Lyn Ruby. Read it after [Getting Started](getting-started.md), or before it if
you like to know how things work first. It assumes you know basic Ruby and HTML. You do not need to know
JavaScript, React, or JSX.

At the end there is a [glossary](#glossary) of the words used across these docs.

## The short version

- You write **Ruby methods that return HTML**, in `.lynr` files. The HTML is written directly inside the Ruby
  code (this style is called **JSX**).
- A method whose name starts with a **capital letter** (`def TodoList`) is a **component**: a piece of page.
  A method whose name starts with a **lowercase letter** (`def save_todo`) is a **plain Ruby method**.
- Every page is first built **on the server**, in Ruby, and sent to the browser as finished HTML.
- If a component has values that change (`state(...)`) or event handlers (`onClick={...}`), Lyn also sends a
  small piece of JavaScript for it. That JavaScript was **generated from your Ruby code**. You never write it.
- When an event handler calls one of your lowercase Ruby methods, the browser sends a request to the server, the
  server runs the method, and the browser gets the result back. You write it like a normal method call.
- A component with no changing values and no event handlers sends **no JavaScript of its own**.

## A request, step by step

Here is what happens when someone opens `http://127.0.0.1:8080/clicks` on an app that has this file:

```ruby
# ui/pages/clicks.lynr
def Clicks
  count = state(0)

  return (
    <section class="card">
      <h1>Click counter</h1>
      <p>You clicked {count} times.</p>
      <button onClick={-> { count += 1 }}>Click me</button>
    </section>
  )
end
```

1. **The browser asks for `/clicks`.** Lyn finds `ui/pages/clicks.lynr` (this is [file-based routing](#file-based-routing-in-one-paragraph)).
2. **The server runs `Clicks` in Ruby.** `state(0)` gives `count` its first value, `0`. The method returns HTML.
   If the page has a layout (`ui/pages/layout.lynr`), the page is placed inside it.
3. **The server sends finished HTML.** The visitor sees the heading, the text "You clicked 0 times." and the
   button right away, before any JavaScript runs. This is **server-side rendering (SSR)**.
4. **The browser runs the small script that came with the page.** It finds the counter on the page and connects
   the button to it. This step is called **hydration**.
5. **The visitor clicks the button.** The generated JavaScript runs `count += 1` in the browser. Lyn updates only
   the number inside the `<p>`. Nothing is sent to the server, and the page does not reload.

This is the HTML the server sends for the `<section>` (taken from a real response):

```html
<section data-pe-id="i1" data-pe-comp="Clicks" class="card">
  <h1>Click counter</h1>
  <p>You clicked <!--pe:t:0-->0<!--/pe:t:0--> times.</p>
  <button data-pe-e="0">Click me</button>
</section>
<script type="application/json" data-pe-state="i1">{"state":{"count":0},"props":{}}</script>
```

You never write these extra attributes yourself. They are markers that let the browser code find its way:

- `data-pe-id` and `data-pe-comp` mark the start of an interactive component (an **island**).
- `<!--pe:t:0-->...<!--/pe:t:0-->` surrounds a piece of text that can change.
- `data-pe-e="0"` marks an element that has an event handler.
- The `<script type="application/json">` holds the island's starting state, so the browser starts from exactly what
  the server showed.

And this is the browser code Lyn generated from the Ruby above (from `lynr compile ui/pages/clicks.lynr`):

```js
__lyn.register("Clicks", { events: [{ el: 0, event: "click", fn: (s, p, e) => { (s.count += 1); } }], texts: { "0": (s, p) => (s.count) } });
```

You can read it as: "when element 0 is clicked, add 1 to `count`; text 0 shows `count`". You do not need to read
or edit this code. It is shown here so you can see there is no magic: your Ruby lambda became a JavaScript
function.

## Who runs what: server or browser

| Code you write | Where it runs | When |
| --- | --- | --- |
| The body of a component (`def Clicks ... end`) | Server | Each time the page is requested |
| The first value given to `state(...)` | Server | When the page is built |
| Event handlers: `onClick={-> { ... }}`, `onInput={->(e) { ... }}` | Browser | When the event happens |
| `{count}` and other markup that reads state | Server first, then browser | On page load, then each time the state changes |
| A lowercase method called from an event handler | Server, through an [RPC](#calling-the-server-from-a-button) | Each time the handler calls it |
| A lowercase method called only while building the page | Server only | When the page is built |
| A [JSON endpoint](endpoints.md) (`route "/api/..."` above a lowercase method) | Server | When something sends an HTTP request to that URL |
| `bootstrap.rb` | Server | Once, when the app starts |

A useful rule of thumb: **event handlers run in the browser**. Anything that needs the server (the database,
files, `ENV`, secret keys, sending mail) goes in a lowercase method, and the handler calls that method.

## Components and plain Ruby methods

The first letter of a method name decides what it is:

```ruby
# ui/pages/shop.lynr
def price_label(cents)          # lowercase: a plain Ruby method
  format("$%.2f", cents / 100.0)
end

def ProductCard(name:, cents:)  # Capitalized: a component
  return (
    <article class="card">
      <h2>{name}</h2>
      <p>{price_label(cents)}</p>
    </article>
  )
end

def Shop                        # Capitalized: a component (and the page for /shop)
  return (
    <section>
      <ProductCard name="Ruby mug" cents={1800} />
      <ProductCard name="Sticker pack" cents={500} />
    </section>
  )
end
```

Visiting `/shop` shows two cards: "Ruby mug, $18.00" and "Sticker pack, $5.00".

- **Components** return markup. You use them like HTML tags: `<ProductCard name="Ruby mug" cents={1800} />`.
  The attributes become keyword arguments, called **props**. A string prop can be written in quotes
  (`name="Ruby mug"`); any other Ruby value goes in curly braces (`cents={1800}`).
- **Plain Ruby methods** do work and return values. What happens to one depends on where you call it:
  - Called only while the page is built on the server (like `price_label` above): it stays on the server. It is
    never reachable from the browser.
  - Called inside markup that changes in the browser, and it is "pure" (it only uses its arguments and simple
    Ruby methods such as `upcase`, `map`, `format`): Lyn also translates it to JavaScript so the browser can call
    it. See [Ruby Functions in the Browser](browser-stdlib.md).
  - Called from an event handler: it becomes a **server function** that the browser calls over HTTP. See
    [Calling the server from a button](#calling-the-server-from-a-button).

Two scoping rules that surprise people:

- **Components are shared by the whole app.** A component defined in `ui/components/badge.lynr` can be used in any
  page. Because of that, every component needs a **unique name**. If two files define `Counter`, one silently
  replaces the other.
- **Lowercase methods belong to their file.** A page can only call lowercase methods defined in the same `.lynr`
  file. To share Ruby code between files, put it in a plain Ruby module (for example in `bootstrap.rb` or a file it
  `require`s) and call that module from each file.

## Static parts and interactive islands

Most of a typical page never changes after it loads: headers, text, lists of records, footers. Lyn sends those as
plain HTML only.

A component becomes **interactive** when it uses any of these:

- `state(...)`, `context(...)`, `live(...)` or `call(...)`
- an event attribute such as `onClick`, `onInput`, `onSubmit`, `onChange`
- `Page.title(...)`, `Page.head(...)` or `Page.redirect(...)` with a value that reads state, or `Page.path`

Each interactive component on a page is an **island**: a small area that the browser keeps up to date, in a sea
of static HTML. Each island has its own state. If a page shows `<Counter />` twice, each counter counts on its
own.

Only the props an island's browser code actually reads are copied into the page. A prop used only while building
the HTML on the server (for example a user record with a password hash) never leaves the server.

## State: values that change in the browser

`state(initial)` creates a value the browser can change. Some things to know:

- **The first value is computed on the server.** `todos = state(list_todos)` calls `list_todos` on the server
  while the page is built, and puts the result in the page.
- **Assigning to the variable in an event handler updates the page.** `count += 1` or `todos = new_list` inside a
  handler changes the state, and Lyn updates every part of that island that reads it: text, attributes, and
  conditional or repeated markup.
- **The component method does not run again.** After the page has loaded, the Ruby `def Clicks` body is not re-run
  on the server when state changes. Only the parts of the markup that read the state are recomputed, in the
  browser.
- **Derived locals follow along.** A local variable assigned from state is recomputed whenever that state
  changes:

  ```ruby
  # ui/pages/cart.lynr
  def Cart
    qty   = state(1)
    total = qty * 25          # a derived local: recomputed when qty changes

    return (
      <section class="card">
        <p>{qty} ticket(s): ${total}</p>
        <button onClick={-> { qty += 1 }}>Add a ticket</button>
      </section>
    )
  end
  ```

  The page starts with "1 ticket(s): $25". Each click updates it: "2 ticket(s): $50", and so on. An `if` on state
  works the same way, for the values assigned in it and the markup returned from it: see
  [Conditions: `if`](components.md#conditions-if).
- **State is visible to the visitor.** Starting state is written into the page source (the `data-pe-state` script
  shown above). Never put secrets, password hashes or other people's data in `state(...)`.
- **State lives in one browser tab.** Reloading the page starts again from what the server sends. To keep data,
  save it on the server (see the next section). To share state between islands on the same page, use
  [`context()`](context.md). To show changes made by other visitors, use [`live()`](live.md).

## Calling the server from a button

When an event handler calls a lowercase method from the same file, Lyn turns that call into a request to the
server. This is called an **RPC** (remote procedure call): the browser asks the server to run a procedure and
send back the result.

```ruby
# ui/pages/greeting.lynr
def make_greeting(name)
  clean = name.to_s.strip
  clean = "stranger" if clean.empty?
  "Hello, #{clean}! The server clock says #{Time.now.strftime('%H:%M')}."
end

def Greeting
  name    = state("")
  message = state("")

  return (
    <section class="card">
      <h1>Say hello to the server</h1>
      <input value={name} placeholder="Your name" onInput={->(e) { name = e.target.value }} />
      <button onClick={-> { message = make_greeting(name) }}>Send</button>
      {message != "" ? <p>{message}</p> : nil}
    </section>
  )
end
```

Type "Ana" and click **Send**: a moment later the page shows "Hello, Ana! The server clock says 12:29.".

What happens behind the scenes:

1. Lyn sees that `make_greeting` is called inside an event handler, so it registers it as a **server function**.
   `lynr list` shows it under "Server Functions (RPC)".
2. In the generated browser code, the call becomes `await __lyn.callServer("make_greeting", [s.name])`. You never
   write `async` or `await`: Lyn adds them.
3. The browser sends `POST /_lyn/rpc` with the JSON body `{"fn":"make_greeting","args":["Ana"]}`.
4. The server runs `make_greeting("Ana")` and answers `{"ok":true,"result":"Hello, Ana! The server clock says 12:29."}`.
5. The handler continues: `message` gets the result, and the `<p>` appears.

Rules that follow from this:

- **Arguments and results travel as JSON.** Strings, numbers, `true`/`false`/`nil`, arrays and hashes work.
  Hash keys arrive as strings, so prefer string keys (`{ "name" => "Ana" }`) in data that goes to the browser.
  Symbols, dates and Ruby objects do not survive the trip. Values from form fields (`e.target.value`) are always
  strings: convert them on the server (`id.to_i`).
- **The method must be in the same file** as the component whose handler calls it.
- **Every server function is a public URL.** Anyone can send a request to `/_lyn/rpc` with any arguments, not just
  your page. Check every argument on the server (the built-in `validate(...)` helper does this), and protect
  methods that need a signed-in user with `auth` (see [Auth & Middleware](auth-and-middleware.md)).
  A request without the `X-Lyn-Rpc: 1` header (or a CSRF token) is refused with `403`, and requests that the
  browser marks as coming from another site are refused too.
- **Errors come back as exceptions.** If the server method raises, the call raises in the handler, so you can use
  `begin ... rescue => err ... end`. `err.message` is the server's message (for example "Validation failed"), and
  for validation errors `err.data["errors"]` holds the problems for each field. When hot reload is off (as in
  production), an unexpected error only says "Internal Server Error"; with `lynr serve` in development you get the
  real message.
- **Methods called only while building the page are not exposed.** Only methods called from event handlers,
  `call()` callbacks or `live()` are registered as server functions.

## Server-side rendering (SSR)

**Server-side rendering** means the server builds the full HTML for a page before sending it. Lyn always does
this. Benefits:

- Visitors see content immediately, even on slow phones or if JavaScript fails to load.
- Search engines and link previews see the real content.
- Your components can use the database, files and secrets directly while building the page, because that code
  runs on the server.

The browser code only takes over the interactive islands after the HTML is on screen.

## What "0 bytes of JavaScript" means

Lyn only generates browser code for interactive components. A **static component** (no state, no event handlers,
none of the items listed under [islands](#static-parts-and-interactive-islands)) compiles to no JavaScript at all.
`lynr compile ui/pages/about.lynr` shows `(0 bytes — static component)` for it.

How many `<script>` tags a page gets depends on your settings:

| Page | `"navigation": "spa"` (the default) | `"navigation": "mpa"` |
| --- | --- | --- |
| No islands | The shared runtime `lyn.js` and the link handler `nav.js` | **No scripts at all** |
| With islands | `lyn.js`, `nav.js`, plus one inline script with only the runtime parts and Ruby helpers those islands use | `lyn.js` plus that inline script |

While `lynr serve` runs with hot reload (the default in development), pages also load the hot-reload script
`hmr.js`. See [Pages & Navigation](pages.md) for what `"spa"` and `"mpa"` change.

## File-based routing in one paragraph

Each `.lynr` file under `ui/pages/` whose main component is named after the file becomes a page: `about.lynr`
with `def About` answers `GET /about`, `index.lynr` with `def Index` answers `/`, and `team_members.lynr` with
`def TeamMembers` answers `/team-members` (underscores become dashes). Folders add to the path:
`blog/archive.lynr` with `def Archive` answers `/blog/archive`. Required keyword arguments of the page component
become URL segments (`users/profile.lynr` with `def Profile(id:)` answers `/users/profile/:id`), or you can
write any pattern with `route "/users/:id"` on the line above the component. A `layout.lynr` with
`def Layout(children:)` wraps every page in its folder and below, and a component named `NotFound` in `ui/pages/`
is shown for unknown URLs. Run `lynr list` to see every route. Details: [Pages, Layouts & Routing](pages.md).

## Glossary

**Block**
: A piece of markup that can appear, disappear or repeat in the browser: `{error != "" ? <p>{error}</p> : nil}` or
  `{todos.map { |t| <li key={t["id"]}>{t["title"]}</li> }}`. Inside an island, Lyn re-renders a block when the state
  it reads changes. (A Ruby `do ... end` or `{ |x| ... }` block is still a Ruby block; this meaning is specific to
  markup.)

**Bootstrap (`bootstrap.rb`)**
: A Ruby file that runs once when the app starts. Use it to load `.env`, register jobs and schedules, open
  `live()` channels, and set up the database. It only runs if `lyn.json` names it: `"bootstrap": "bootstrap.rb"`.

**`call()`**
: A helper for talking to HTTP URLs (or running slow work) from a component without writing `async`/`await`. It
  gives you the data, a status, an error, a loading flag, a function to start it, and upload progress. See
  [Components](components.md).

**Component**
: A Ruby method whose name starts with a capital letter and returns markup. Used like an HTML tag:
  `<ProductCard name="Mug" />`.

**Context**
: State shared by several islands on the same page, by name: `cart = context("cart", [])`. See [Context](context.md).

**Derived local**
: A local variable in a component that is computed from state, like `total = qty * 25`. Lyn recomputes it in the
  browser whenever that state changes, also when `if` statements give it its value. A `state()` variable that the
  component body assigns is one too, so event handlers can't change it.

**Endpoint**
: A lowercase method with `route "/api/..."` above it. It answers HTTP requests at that URL and usually returns
  JSON. See [Endpoints](endpoints.md).

**Event handler**
: A Ruby lambda given to an `on...` attribute: `onClick={-> { count += 1 }}`. Use `->(e) { ... }` when you need
  the browser event, for example `e.target.value` or `e.preventDefault()`. Event handlers run in the browser.

**Hot reload**
: In development, `lynr serve` checks your `.lynr` files on every request and recompiles the ones you changed, so
  refreshing the browser shows your edit without restarting the server.

**Hydration**
: The moment, right after the page loads, when the browser code finds each island in the server's HTML and attaches
  its event handlers and state. The elements are reused, not rebuilt. Lists and conditionals (`{items.map { ... }}`,
  `{done ? ... : nil}`) are computed once more in the browser from the state the server sent, and their text replaces
  the server's where they differ, so a difference between Ruby and the browser (see
  [Where the Browser Differs from Ruby](browser-stdlib.md#where-the-browser-differs-from-ruby)) shows as the page
  loads. A number the server wrote another way (`2.0` for the browser's `2`, or an integer beyond ±(2^53 − 1) that the
  browser holds rounded) is kept until its value changes, also where the server wrote several values as one text
  (`{n}{price} kg`). Plain text keeps the server's text until its value changes, and attributes until the island's
  state changes.

**Island**
: An interactive component on a page: one with state, event handlers, `live()`, `call()` and so on. The rest of
  the page is static HTML. Each island keeps its own state.

**JSX**
: The style of writing HTML tags directly inside code, as in `return (<p>Hello {name}</p>)`. Curly braces `{...}`
  hold Ruby expressions. Lyn reads JSX inside Ruby with its own compiler (based on Ruby's built-in Prism parser).

**Layout**
: A component named `Layout` in a `layout.lynr` file under `ui/pages/`. It receives the page as `children:` and
  wraps it, so every page shares the same header, navigation and footer.

**Live channel**
: A named stream of change notices, such as `"orders"` or `"job:42"`. A component subscribes with
  `orders = live("orders", list_orders)`; server code announces changes with `live_notify("orders")`, and every open
  page subscribed to that channel refreshes the value. Channels are closed until you open them in `bootstrap.rb`
  with `Lyn::Live.channel("orders")`. See [Live](live.md).

**Prop**
: A value passed to a component, like an argument: in `<ProductCard name="Mug" cents={1800} />`, `name` and `cents`
  are props. The component receives them as keyword arguments: `def ProductCard(name:, cents:)`.

**RPC (remote procedure call)**
: Calling a method that runs on another computer as if it were local. In Lyn, a lowercase method called from an
  event handler is called this way: the browser sends `POST /_lyn/rpc` and waits for the result.

**Server function**
: A lowercase method that the browser may call through RPC. Lyn makes a method a server function when an event
  handler, a `call()` callback or a `live()` value in the same file calls it.

**SPA / MPA navigation**
: With `"navigation": "spa"` (single-page app), clicks on links inside your app are handled by `nav.js`, which
  fetches the next page in the background. With `"mpa"` (multi-page app), links work like ordinary links and each
  click loads a whole new page.

**SSR (server-side rendering)**
: Building a page's full HTML on the server before sending it, so it shows up without waiting for JavaScript.

**State**
: A value created with `state(initial)` that can change while the page is open. Changing it in an event handler
  updates the parts of the page that use it.

**Static component**
: A component with no state, no event handlers and nothing else that makes it an island. It becomes plain HTML and
  sends no JavaScript.

**Studio (Lyn Studio)**
: A developer dashboard at `/_lyn/studio` while `lynr serve` runs in development: routes, server functions, live
  channels, jobs, the environment (with secrets hidden) and more. It only answers on `localhost`/`127.0.0.1`.

## Next steps

- [Getting Started](getting-started.md): install Lyn Ruby and build your first pages.
- [Common Snippets & Cookbook](snippets.md): complete examples (todo list, search box, signup form, pagination,
  settings page).
- [Components, State & `call()`](components.md): everything components can do.
- [Pages, Layouts & Routing](pages.md): URLs, layouts, redirects and navigation.
- [Ruby Functions in the Browser](browser-stdlib.md): which Ruby methods work inside event handlers and reactive
  markup.
