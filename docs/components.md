# Components, State, `call()` & Server Functions

This guide teaches you how to build user interfaces with Lyn Ruby components. It starts with a component that only
shows text and grows, step by step, into a todo list, a search box, tabs, a modal dialog, a form that saves to the
server, a paginated table and a drag-and-drop board.

You need to know basic Ruby (methods, hashes, arrays, blocks) and basic HTML. You do not need to know JSX, React or
JavaScript. If you have not created an app yet, start with [Getting Started](getting-started.md). For the big picture
(what runs on the server, what runs in the browser) read [How Lyn Ruby Works](concepts.md).

Every example on this page is a complete `.lynr` file. Its first line is a comment with the path where it lives, for
example `# ui/pages/todos.lynr`. Put the file there, run `lynr serve`, and open the matching URL (a file in
`ui/pages/` becomes a page; see [Pages & Routing](pages.md)).

## Words Used on This Page

| Word | Meaning |
| --- | --- |
| **Component** | A Ruby method whose name starts with a capital letter (`def TodoList`). It returns markup and is used like an HTML tag: `<TodoList />`. |
| **JSX** | The HTML-like markup you write inside Ruby: `<p>Hello {name}</p>`. Lyn turns it into HTML. |
| **Prop** | A value you pass into a component, like an HTML attribute: `<Badge label="New" />`. Props are the method's keyword arguments. |
| **State** | A variable created with `state(...)`. When it changes in the browser, the parts of the page that use it update by themselves. |
| **Reactive** | Code that reads state. Lyn re-runs it in the browser whenever that state changes. |
| **Event handler** | A small Ruby lambda (`-> { ... }`) that runs in the browser when something happens: a click, a key press, a form submit. |
| **Server function** | A lowercase Ruby method (`def save_note`) that an event handler calls. It runs on the server; the browser waits for its answer. Also called an RPC (remote procedure call). |
| **SSR** | Server-side rendering: the server runs your component and sends finished HTML. Every Lyn page is rendered this way first. |
| **Island** | An interactive component on an otherwise static page. Only islands download JavaScript. |
| **Hydration** | The moment the browser takes over an island: it reads the state the server sent and attaches the event handlers. |

---

## The Core Rules

- **Capitalized `def Name(...)` = Component.** Returns inline JSX and renders as `<Name prop={val} />`.
- **Lowercase `def helper(...)` = Plain Ruby.**
  - Called only during SSR → stays private on the server, never exposed over HTTP.
  - Pure Ruby called inside reactive markup (`{plural(count, "item")}`) → compiled automatically to tiny browser JS
    (`__pe.fn.*`). "Pure" means it only uses its arguments and the methods listed in
    [Ruby Functions in the Browser](browser-stdlib.md): no constants, no database, no `Time`.
  - Called inside an event handler (`onClick={-> { save_note(text) }}`) → registered as a CSRF-protected server RPC
    (`POST /_lyn/rpc`) and awaited automatically — **no `async` or `await`**.
  - Helpers are private to their file: a component in another `.lynr` file cannot call them (share Ruby code through
    `bootstrap.rb`, see [Pages & Routing](pages.md#sharing-ruby-code-between-pages)).
- **Only props the browser reads are shipped.** An interactive component's props go into the page only when its
  browser code (event handlers, reactive text, attributes or blocks) reads them. A prop used only while rendering
  on the server — say a user record with a password hash — never leaves the server. When browser code does read a
  prop, the *whole* value is sent, so pass only the fields you need.
- **URLs are filtered.** `href`, `src`, `action`, `formaction`, `poster`, `cite` and `xlink:href` given from an
  expression keep http(s), mailto, tel, sms, blob, relative URLs and `data:image/…`; anything else (`javascript:`)
  becomes `about:blank`, on the server and in the browser.
- **Text is escaped.** `{user_input}` is always shown as text, never run as HTML. Use `html={...}` only for HTML you
  trust (see [Trusted raw HTML](#trusted-raw-html-html)).
- **Static components ship 0 bytes of JavaScript.** If a component has no `state()`, `context()`, `live()`, `call()`,
  reactive `Page.*`, `Page.path`, or event handlers, Lyn emits pure HTML only. (A page in `"spa"` navigation mode
  still loads the small shared runtime, `lyn.js` and `nav.js`; see [Pages & Routing](pages.md).)
- **Idiomatic Ruby in the browser.** Methods like `.strip`, `.upcase`, `.downcase`, `.empty?`, `.map`, `.select`,
  `.reject`, `.count`, `.sum`, `.sort_by`, `.uniq`, `.compact`, `.join`, `.split`, `.gsub`, `format(...)`, and
  `z_index(...)` compile to tree-shaken helpers from `runtime/dist/rb.json` — pages download ONLY the methods they
  use. Not every Ruby method works in the browser: check the list in [Ruby Functions in the Browser](browser-stdlib.md).

---

## Your First Component

The simplest component returns markup and nothing else. It has no state and no event handlers, so it is rendered
once on the server and sends no JavaScript at all.

```ruby
# ui/pages/hello.lynr
def Hello
  name = "Ruby"
  weekday = Time.now.strftime("%A")

  return (
    <section class="card">
      <h1>Hello, {name}!</h1>
      <p>Today is {weekday}.</p>
    </section>
  )
end
```

Open `http://127.0.0.1:8080/hello`. The browser receives plain HTML:

```html
<section class="card"><h1>Hello, Ruby!</h1><p>Today is Tuesday.</p></section>
```

Because this code runs only on the server, you can use any Ruby here: `Time`, your database, `ENV`, gems.

### JSX in Five Minutes

The markup inside `return ( ... )` is **JSX**: HTML with Ruby expressions in curly braces. The rules:

- `{expr}` inserts the value of any Ruby expression: `{name}`, `{items.length}`, `{price * 2}`.
- `nil`, `true` and `false` print nothing. That is what makes `{cond ? <p>Yes</p> : nil}` work. To show a
  boolean, convert it: `{done ? "yes" : "no"}`.
- Attributes take a string (`class="card"`) or an expression (`class={active ? "on" : "off"}`). A `false` or
  `nil` attribute value leaves the attribute out, so `disabled={saving}` adds `disabled` only while `saving` is true.
- Write `class` (or `className`) and `for` (or `htmlFor`).
- Tags with no content must close themselves: `<br />`, `<input />`, `<Badge label="x" />`.
- Wrap multi-line markup in parentheses: `return ( ... )`. One-line markup can skip them: `return <p>Hi</p>`.
- To return several elements without a wrapper, use a fragment: `<>...</>`.
- Line breaks and indentation between tags are dropped, as in other JSX templates. Put text that must stay together
  on one line, or inside its own element.

---

## Props: Passing Data into a Component

Props are the keyword arguments of the component method. A prop without a default (`label:`) is required; a prop
with a default (`color: "gray"`) is optional.

```ruby
# ui/components/badge.lynr
def Badge(label:, color: "gray")
  return <span class={"badge badge-#{color}"}>{label}</span>
end
```

Pass a string with quotes (`label="Admin"`) or any Ruby value with curly braces (`label={member["role"]}`).

### Children

A component can wrap other markup. Whatever you put between its opening and closing tags arrives in the
`children:` prop.

```ruby
# ui/components/card.lynr
def Card(title:, children: nil)
  return (
    <section class="card">
      <h2>{title}</h2>
      {children}
    </section>
  )
end
```

### Using Components from Other Files

Component names are global across your app: a component defined in any `.lynr` file under `ui/` can be used in
any other file, by name. Here a page uses both components above:

```ruby
# ui/pages/team.lynr
def Team
  members = [
    { "name" => "Ana", "role" => "Admin" },
    { "name" => "Ben", "role" => "Editor" }
  ]

  return (
    <Card title="Our team">
      <ul>
        {members.map { |m|
          <li key={m["name"]}>
            {m["name"]} <Badge label={m["role"]} color={m["role"] == "Admin" ? "red" : "blue"} />
          </li>
        }}
      </ul>
      <Badge label="Hiring!" />
    </Card>
  )
end
```

`/team` renders (line breaks added for reading):

```html
<section class="card"><h2>Our team</h2><ul>
  <li>Ana <span class="badge badge-red">Admin</span></li>
  <li>Ben <span class="badge badge-blue">Editor</span></li>
</ul><span class="badge badge-gray">Hiring!</span></section>
```

This page is static, so using `members` (a plain local variable) inside `.map` is fine: it all runs on the server.

Because names are global, give every component you reuse a unique name. Two components with the same name in
different files make `<Name />` ambiguous.

---

## Reactive `state()` & Derived Locals

So far everything happened on the server. To make something change **in the browser** without reloading the page,
store it in **state**:

```ruby
# ui/pages/clicks.lynr
def Clicks
  count = state(0)

  return (
    <div>
      <p>You clicked {count} times.</p>
      <button onClick={-> { count += 1 }}>Click me</button>
      <button onClick={-> { count = 0 }}>Reset</button>
    </div>
  )
end
```

What happens, step by step:

1. The server runs `Clicks`. `count` is `0`, so it sends `<p>You clicked 0 times.</p>` plus the state (`{"count":0}`)
   and a few lines of JavaScript for this component.
2. The browser shows the HTML right away, then **hydrates** the component: it attaches the click handlers.
3. When you click "Click me", the handler runs **in the browser**: `count += 1`. Lyn notices the change and updates
   only the text `0` → `1`. No request goes to the server.

Rules for state:

- Declare state at the top level of the component body: `name = state(initial_value)`.
- Change it by assigning in an event handler: `count = 5`, `count += 1`, `items = items + [new_item]`. One that the
  component body assigns is computed instead: see [Derived Locals](#derived-locals).
- The initial value is computed on the server, so it can come from a database: `posts = state(load_posts)`.
- State is sent to the browser as JSON, so use JSON-friendly values: `nil`, `true`/`false`, numbers, strings,
  arrays and hashes. Convert database records to hashes first.
- **Use string keys in hashes** (`{ "id" => 1 }`, `todo["id"]`). In the browser every key is a string, and data
  coming back from server functions always has string keys. Symbol keys (`{ id: 1 }` with `todo[:id]`) work on the
  server but not with `todo["id"]`, and mixing the two gives you blank values on the first render.
- Each copy of a component has its own state. Two `<StepCounter />` on one page count separately.

### Derived Locals

A **derived local** is a variable computed from state. Assign it once, at the top level of the component, after
the state it reads. Lyn re-computes it in the browser whenever that state changes:

```ruby
# ui/components/cart_summary.lynr
def CartSummary(tax_rate: 0.08)
  items = state([
    { "id" => 1, "name" => "Ruby Mug", "price" => 18.0, "qty" => 2 },
    { "id" => 2, "name" => "Stickers", "price" => 5.0, "qty" => 1 }
  ])

  subtotal = items.sum { |item| item["price"] * item["qty"] }
  total = subtotal * (1 + tax_rate)

  return (
    <aside>
      <ul>
        {items.map { |item|
          <li key={item["id"]}>
            {item["name"]} × {item["qty"]}
            <button onClick={-> {
              items = items.map { |x| x["id"] == item["id"] ? x.merge({ "qty" => x["qty"] + 1 }) : x }
            }}>+1</button>
          </li>
        }}
      </ul>
      <p>Subtotal: ${format("%.2f", subtotal)}</p>
      <p><strong>Total: ${format("%.2f", total)}</strong></p>
    </aside>
  )
end
```

```ruby
# ui/pages/cart.lynr
def Cart
  return <CartSummary tax_rate={0.2} />
end
```

`/cart` first shows "Subtotal: $41.00" and "Total: $49.20". Click "+1" next to Stickers and both lines change to
$46.00 and $55.20. `subtotal` and `total` are derived: you never assign them in a handler. `format("%.2f", ...)`
prints money the same way on the server and in the browser: the browser rounds as Ruby does, so
`format("%.2f", 2.675)` is `"2.68"` in both (see
[where the browser differs from Ruby](browser-stdlib.md#where-the-browser-differs-from-ruby)).

A derived local can also get its value from `if` statements, or from several assignments one after the other: see
[Conditions: `if`](#conditions-if) below. When an `if` chooses the value, you can declare the variable with `state()`
to show readers that it changes on the page:

```ruby
# ui/components/stock.lynr
def Stock
  count = state(0)
  level = state("low")
  if count > 2
    level = "high"
  else
    level = "low"
  end

  return <button onClick={-> { count += 1 }}>{count}: {level}</button>
end
```

`level` starts at `"low"` and follows `count`. Because the component body assigns it, it is computed, and works
exactly like `level = "low"`. If nothing it reads is state, it is computed once, on the server.

Change a variable in one place. If the body computes it, an event handler can't set it: the next state change would
overwrite what the handler set. The compiler reports `state variable "level" is computed in the component body and
also changed in an event handler`. Let handlers change one `state()` variable, and compute a second variable from it.
The component body can't assign a `context()`, `live()` or `call()` variable.

---

## Conditions: `if`

An `if` that reads state works the way it reads. Values assigned in its branches update in the browser, and so does
the markup the component returns from them:

```ruby
# ui/pages/inbox.lynr
def Inbox
  messages = state([
    { "id" => 1, "subject" => "Lunch?", "body" => "Noon at the corner place." },
    { "id" => 2, "subject" => "Invoice", "body" => "Attached, thanks." }
  ])
  open = state(nil)

  label = "No messages"
  if messages.length > 9
    label = "Lots of messages"
  elsif !messages.empty?
    label = "#{messages.length} messages"
  end

  if open
    return (
      <article>
        <button onClick={-> { open = nil }}>Back</button>
        <p>{open["body"]}</p>
      </article>
    )
  end

  return (
    <section>
      <h2>{label}</h2>
      <ul>{messages.map { |m| <li key={m["id"]} onClick={-> { open = m }}>{m["subject"]}</li> }}</ul>
      <button onClick={-> { messages = messages.drop(1) }}>Delete the first</button>
    </section>
  )
end
```

On `/inbox`, click "Lunch?" and its text replaces the list; "Back" brings the list back. Click "Delete the first" and
the heading changes from "2 messages" to "1 messages", then to "No messages".

The browser turns the branches into `?:`: `label` is recomputed from them, and when `open` changes, it renders the
markup of the return that now applies. All of Ruby's forms work:

- `if` / `elsif` / `else`, `unless`, `case` / `when`, and `cond ? a : b`;
- after the statement: `label = "some" if n > 0`, `return <p>Empty</p> if items.empty?`, `return nil unless open`;
- a last `if`, `unless` or `case` whose branches are markup, without `return`;
- `label ||= "none"` and `label += "!"`, and markup kept in a local (`panel = <div>...</div>`).

`Page.title`, `Page.head` and `Page.redirect` follow the same paths: after `return <Login /> unless user`, a title
applies only to who gets that far, and after `return ... if open`, only while `open` is false. A `Page.title` without
an `else` gives the page its earlier title back.

### Branches for Some Visitors Only

The server decides a condition that reads no state. The browser gets the answer, and the page carries nothing that
only the other branch reads:

```ruby
# ui/components/salaries.lynr
def Salaries(is_admin: false, rows: [])
  open = state(false)
  return <p onClick={-> { open = !open }}>{open ? "Ask your manager for access." : "Not for you"}</p> unless is_admin

  if open
    return <ul>{rows.map { |r| <li key={r["name"]}>{r["name"]}: {r["salary"]}</li> }}</ul>
  end
  return <button onClick={-> { open = true }}>Show salaries</button>
end
```

A visitor who isn't an admin gets no `rows`. The same goes for values assigned in branches
(`if is_admin then label = secret end`), for the part of a condition that reads no state (`if open and is_admin`, in
either order), for conditions inside markup (`{open && is_admin ? <p>{secret}</p> : nil}`) and for what only an element
with a `permission="..."` the visitor doesn't have reads. Such a condition can use anything Ruby can, as it never runs
in the browser.

Four things it doesn't cover:

- The code of every branch, with the text written in it, is in the page's JavaScript. A secret doesn't belong there as
  a literal: keep it in data.
- In the code of an event handler the browser decides, so the page gets every value the handler reads, when the
  element with the handler is shown.
- A condition is split at `and`, `or`, `not`, `?:`, `if` and `case`, also when a local holds it, set in one step
  (`show = open && is_admin`) or several (`show = open`, then `show &&= is_admin`), and when it asks `show == true`,
  `x.nil?` or `level > 2` of such a local. In a helper method (`if visible?(open, is_admin)`) or a calculation
  (`if weight * factor > 2`) it is one condition that reads state, so the browser decides.
- The value of a `context()` is always sent, since every component on the page may read it.

The server decides once, when it renders the page. A condition behind an `if` on state is decided then too, even when
the page doesn't show that branch yet, so keep conditions free of side effects.

### What Can't Be Followed

A few things keep a value from being recomputed, and `lynr check` reports each of them, at its line, with what to do:

- Changing a local in a loop, a block or `begin`/`rescue`, or in place (`rows << row`), when browser code reads it and
  state decides it. Give it its value with `=` instead: `total = items.sum { |i| i["price"] }`.
- A `return`, or a `Page.title`, inside a loop, a block, `case`/`in` or `begin`/`rescue` that depends on state. Choose
  what to return with `if` or `case`/`when`.
- `state()`, `context()`, `live()` or `call()` inside an `if`, or after a return that depends on state. Declare them
  first.
- In markup a state-dependent `return` (or a local assigned in an `if`) gives the browser: `children`, or a component
  [the browser can't render](#components-in-lists-and-conditions). Write the markup inline, or keep it on the page in an
  element with `hidden={...}`.
- There too: a plain local whose value the browser can't compute, such as `stock = load_stock()`. Make it `state(...)`
  or a prop.

A prop that such code needs must be plain data (strings, numbers, lists, hashes). An object, such as a database record,
raises an error that names it when the page is rendered.

---

## Event Handlers

An event handler is a lambda in an attribute whose name starts with `on`. Lyn lower-cases the rest of the name to get
the browser event: `onClick` → `click`, `onInput` → `input`, `onKeyDown` → `keydown`, `onDragStart` → `dragstart`.
`onDoubleClick` becomes `dblclick`, and `onMount` is special (see
[`onMount`](#running-code-when-an-element-appears-onmount)).

| Attribute | Fires when | Useful values on `e` |
| --- | --- | --- |
| `onClick` | the element is clicked | |
| `onInput` | the text of an `<input>` or `<textarea>` changes (every key) | `e.target.value` |
| `onChange` | a checkbox, radio or `<select>` changes | `e.target.checked`, `e.target.value` |
| `onSubmit` | a `<form>` is submitted (Enter or a submit button) | call `e.preventDefault()` |
| `onKeyDown` / `onKeyUp` | a key is pressed / released | `e.key` (`"Enter"`, `"Escape"`, `"a"`) |
| `onFocus` / `onBlur` | an element gains / loses focus | |
| `onDragStart`, `onDragOver`, `onDrop`, `onDragEnd` | HTML5 drag and drop | `e.dataTransfer` |

Write `-> { ... }` when you don't need the event, and `->(e) { ... }` when you do. For longer handlers use
`->(e) do ... end`.

```ruby
# ui/pages/events_demo.lynr
def EventsDemo
  name = state("")
  agreed = state(false)
  size = state("m")
  last_key = state("")

  return (
    <form onSubmit={->(e) { e.preventDefault() }}>
      <label>
        Name
        <input value={name} onInput={->(e) { name = e.target.value }} />
      </label>
      <p>Hello, {name == "" ? "stranger" : name}!</p>

      <label>
        <input type="checkbox" checked={agreed} onChange={->(e) { agreed = e.target.checked }} />
        I agree
      </label>
      <p>{agreed ? "Thanks!" : "Please tick the box."}</p>

      <select value={size} onChange={->(e) { size = e.target.value }}>
        <option value="s">Small</option>
        <option value="m">Medium</option>
        <option value="l">Large</option>
      </select>
      <p>Size: {size.upcase}</p>

      <input placeholder="Press a key" onKeyDown={->(e) { last_key = e.key }} />
      <p>Last key: {last_key}</p>
    </form>
  )
end
```

On `/events-demo`, type "Ana" and the greeting changes to "Hello, Ana!" as you type. Tick the box and "Thanks!"
appears. Pick "Large" and you see "Size: L".

This pattern, `value={name}` plus `onInput={->(e) { name = e.target.value }}`, is called a **controlled input**: the
state is the single source of truth, and the input always shows it. Setting `name = ""` in a handler clears the box.

Event handlers run **only in the browser**. Inside them you can:

- assign state (`count += 1`);
- read the event: `e.target.value`, `e.target.checked`, `e.key`, and call `e.preventDefault()`, `e.stopPropagation()`;
- call server functions (see [forms](#controlled-forms-validation--server-rpcs)), `call()` runners, `navigate(...)`
  and `Page.title(...)`;
- use the Ruby methods listed in [Ruby Functions in the Browser](browser-stdlib.md).

You cannot use server-only Ruby (database, `File`, `Time`) directly in a handler. Put that code in a lowercase
method and call it from the handler: it becomes a server function.

---

## Local Handler Lambdas

When a handler is long, or used by several buttons, assign it to a local variable and pass the variable. Call it from
another handler with `.call(...)`:

```ruby
# ui/components/step_counter.lynr
def StepCounter(start: 0, step: 1)
  count = state(start)
  bump = -> { count += step }
  reset = -> { count = start }

  return (
    <div class="counter">
      <span>{count}</span>
      <button onClick={bump}>+{step}</button>
      <button onClick={reset}>Reset</button>
    </div>
  )
end
```

```ruby
# ui/pages/counters.lynr
def Counters
  return (
    <main>
      <h1>Two independent counters</h1>
      <StepCounter />
      <StepCounter start={100} step={10} />
    </main>
  )
end
```

On `/counters`, the second counter starts at 100 and goes up by 10; "Reset" puts it back to 100. The first counter
is not affected: every copy has its own state.

Props are read-only. To change a value that started as a prop, copy it into state first, as `count = state(start)`
does here.

---

## Conditionals

Show or hide markup with a ternary that returns `nil` for "nothing":

```ruby
{error != "" ? <p class="err">{error}</p> : nil}
```

`&&` works too (`{open && <p>Open</p>}`), and so do `if` and `case` expressions:

```ruby
{if open then <p>Open</p> else <p>Closed</p> end}
```

To choose between larger pieces of markup, use an `if` before the `return`: see [Conditions: `if`](#conditions-if).

All of them update in the browser when the state they read changes. See the [tabs](#example-tabs) example for `case`.

---

## Lists with `.map` and `key`

Turn an array into elements with `.map`. Give every element a `key` that is unique within the list and stays the
same for the same item, usually its id:

```ruby
<ul>{todos.map { |todo| <li key={todo["id"]}>{todo["title"]}</li> }}</ul>
```

**Why keys matter.** When the list changes, Lyn compares the new list with the old one. With keys, each row keeps
its own element on the page: a checkbox, the text typed in an input, or keyboard focus stays with the right item
when items are added, removed or re-ordered. A focused input whose row moves keeps the focus and its caret. Without keys (or with duplicate keys), rows are matched by position,
and typed text can jump to the wrong row. Do not use the array index as a key for lists that change order.

`key` is never written into the HTML.

---

## Example: a Todo List

This example puts state, derived locals, events, conditionals and keyed lists together. You can add, complete and
delete todos.

```ruby
# ui/pages/todos.lynr
def Todos
  todos = state([
    { "id" => 1, "title" => "Learn Lyn components", "done" => true },
    { "id" => 2, "title" => "Build a todo list", "done" => false }
  ])
  next_id = state(3)
  draft = state("")

  left = todos.count { |t| !t["done"] }

  add = ->(e) do
    e.preventDefault()
    title = draft.strip
    if title != ""
      todos = todos + [{ "id" => next_id, "title" => title, "done" => false }]
      next_id += 1
      draft = ""
    end
  end

  return (
    <section class="todos">
      <h1>Todos ({left} left)</h1>

      <form onSubmit={add}>
        <input value={draft} placeholder="What needs doing?" onInput={->(e) { draft = e.target.value }} />
        <button type="submit" disabled={draft.strip == ""}>Add</button>
      </form>

      {todos.empty? ? <p class="empty">Nothing to do. Enjoy your day!</p> : nil}

      <ul>
        {todos.map { |todo|
          <li key={todo["id"]} class={todo["done"] ? "done" : ""}>
            <label>
              <input
                type="checkbox"
                checked={todo["done"]}
                onChange={-> {
                  todos = todos.map { |t| t["id"] == todo["id"] ? t.merge({ "done" => !t["done"] }) : t }
                }}
              />
              {todo["title"]}
            </label>
            <button onClick={-> { todos = todos.reject { |t| t["id"] == todo["id"] } }}>Delete</button>
          </li>
        }}
      </ul>
    </section>
  )
end
```

On `/todos` the heading says "Todos (1 left)". Type "Write tests", press Enter: a third row appears and the heading
says "Todos (2 left)". Delete every row and "Nothing to do. Enjoy your day!" appears.

What to notice:

- **Adding**: `todos = todos + [new_todo]` builds a new array and assigns it. Assigning is what tells Lyn to update.
- **Toggling**: `.map` returns a new array where only the clicked todo is replaced by a copy with `"done"` flipped
  (`merge` returns a new hash).
- **Deleting**: `.reject` returns the array without the clicked todo.
- **Derived count**: `left` is recomputed after every change, so the heading always says how many are left.
- **The form**: pressing Enter in the input submits the form. `e.preventDefault()` stops the browser from reloading
  the page, which is what a form does by default.
- **The disabled button**: `disabled={draft.strip == ""}` updates as you type.
- The handlers inside `todos.map` can use the block variable `todo`: each row's handler remembers its own todo.

This list lives only in the browser: reload the page and it is back to the two starting todos. To keep the todos,
save them with a server function, as in the [form example](#controlled-forms-validation--server-rpcs).

---

## Example: Live Search Filter

Filter a list as the user types. The list comes from the server once; the filtering happens in the browser, so it is
instant.

```ruby
# ui/pages/people.lynr
def all_people
  [
    { "id" => 1, "name" => "Ada Lovelace", "city" => "London" },
    { "id" => 2, "name" => "Grace Hopper", "city" => "New York" },
    { "id" => 3, "name" => "Yukihiro Matsumoto", "city" => "Matsue" },
    { "id" => 4, "name" => "Sandi Metz", "city" => "Durham" }
  ]
end

def People
  people = state(all_people)
  query = state("")

  needle = query.strip.downcase
  matches = people.select { |person|
    needle == "" || person["name"].downcase.include?(needle) || person["city"].downcase.include?(needle)
  }

  return (
    <section>
      <input type="search" placeholder="Search by name or city" value={query} onInput={->(e) { query = e.target.value }} />
      <p>{matches.length} of {people.length} people</p>
      <ul>
        {matches.map { |person| <li key={person["id"]}>{person["name"]} ({person["city"]})</li> }}
      </ul>
      {matches.empty? ? <p>No one matches "{query}".</p> : nil}
    </section>
  )
end
```

Type "lo" and you see "1 of 4 people" and only Ada Lovelace (London). Type "zzz" and you see `No one matches "zzz".`

Why `people = state(all_people)` and not just `people = all_people`? The browser re-runs the filter, so it needs the
list. Values in state are sent to the browser; plain local variables are not (see
[Common mistakes](#common-mistakes)). For big lists, search on the server instead: see the
[book search](#searching-on-the-server-as-you-type) example.

---

## Example: Tabs

One piece of state remembers which tab is open. Buttons change it; a `case` expression picks the panel.

```ruby
# ui/pages/settings.lynr
def Settings
  tab = state("profile")

  return (
    <section>
      <nav class="tabs">
        <button class={tab == "profile" ? "tab active" : "tab"} onClick={-> { tab = "profile" }}>Profile</button>
        <button class={tab == "billing" ? "tab active" : "tab"} onClick={-> { tab = "billing" }}>Billing</button>
        <button class={tab == "security" ? "tab active" : "tab"} onClick={-> { tab = "security" }}>Security</button>
      </nav>

      {case tab
       when "profile" then <div class="panel"><h2>Profile</h2><p>Your name and photo.</p></div>
       when "billing" then <div class="panel"><h2>Billing</h2><p>Your plan and invoices.</p></div>
       else <div class="panel"><h2>Security</h2><p>Your password and sessions.</p></div>
       end}
    </section>
  )
end
```

Click "Billing": the Billing button gets the `active` class and the Billing panel replaces the Profile panel. To also
put the tab in the URL (`/settings?tab=billing`), see
[shallow URL updates](pages.md#spa-vs-mpa-navigation--shallow-url-updates).

---

## Example: a Modal Dialog

A modal is a box shown on top of the page. This one opens from a button and closes with "Cancel", a click on the
dark backdrop, or the Escape key. It uses `z_index` so it always sits on top (see
[z-index layers](context.md#semantic-z_index-stack-manager)).

```ruby
# ui/pages/modal_demo.lynr
def ModalDemo
  open = state(false)
  z = state(z_index(:modal))
  deleted = state(false)

  show = -> do
    z = z_index_next(:modal)
    open = true
  end

  hide = -> do
    z_index_release(:modal, z)
    open = false
  end

  return (
    <div>
      <button onClick={show}>Delete account…</button>
      {deleted ? <p>Your account was deleted (not really, this is a demo).</p> : nil}

      {open ? (
        <div class="backdrop" style={"position: fixed; inset: 0; background: rgba(0,0,0,.4); z-index: #{z}"} onClick={hide}>
          <div
            class="dialog"
            role="dialog"
            aria-modal="true"
            style="background: white; max-width: 24rem; margin: 20vh auto; padding: 1rem"
            onClick={->(e) { e.stopPropagation() }}
            onKeyDown={->(e) { hide.call if e.key == "Escape" }}
          >
            <h2>Are you sure?</h2>
            <p>This cannot be undone.</p>
            <button onClick={hide}>Cancel</button>
            <button onClick={-> { deleted = true; hide.call }}>Yes, delete</button>
          </div>
        </div>
      ) : nil}
    </div>
  )
end
```

What to notice:

- The dialog markup is written **inline** inside the conditional, since it has event handlers. A component without
  handlers or state can be there as a tag (see [Components in Lists and Conditions](#components-in-lists-and-conditions)).
- `e.stopPropagation()` on the dialog stops a click inside the box from reaching the backdrop, which would close it.
- `hide.call` runs the `hide` lambda from inside another handler.
- The Escape key works while focus is inside the dialog (for example after tabbing to a button).

---

## Components in Lists and Conditions

A component without state or event handlers also works in markup the browser renders again: in a list over state, in a
condition on state, or with a prop that reads state. It can be in the same file or in another one.

```ruby
# ui/components/status_badge.lynr
def StatusBadge(label:, done: false)
  tone = done ? "green" : "gray"
  return (<b class={"badge #{tone}"}>{label}</b>)
end
```

```ruby
# ui/pages/tasks.lynr
def Tasks
  tasks = state([{ "id" => 1, "title" => "Write docs", "done" => false }])
  finish = -> { tasks = tasks.map { |t| t.merge("done" => true) } }
  return (
    <main>
      <button onClick={finish}>Finish all</button>
      <ul>
        {tasks.map { |t|
          <li key={t["id"]}>{t["title"]} <StatusBadge label={t["done"] ? "Done" : "Open"} done={t["done"]} /></li>
        }}
      </ul>
    </main>
  )
end
```

The page gets such a component's code, with the helpers it calls, only when markup like this uses it. So don't keep
secrets in it, and use only what [the browser has](browser-stdlib.md).

These can't be there, and `lynr check` says so at the tag:

| Component | What to do |
|---|---|
| With `state()`, `context()`, `live()`, `call()` or event handlers | Write its markup in the list or condition, or keep the tag where it always is, with props that don't change |
| With `auth`, or a `permission` that has a `fallback:` | Put the condition inside the component, or use the `permission="..."` attribute |
| That calls a server function, the database or a constant | Compute the value on the server and pass it as a prop |

---

## Controlled Forms, Validation & Server RPCs

Anything that must run on the server (saving to a database, sending email, checking a password) goes in a
**server function**: a lowercase method in the same file, called from an event handler.

```ruby
# ui/pages/signup.lynr
def create_signup(name, email, plan)
  clean = validate(
    { name: name.to_s.strip, email: email.to_s.strip, plan: plan.to_s },
    name: "required|min:2|max:80",
    email: "required|email",
    plan: "required|in:free,pro"
  )
  # A real app would save to the database here (see docs/database.md)
  { "name" => clean["name"], "email" => clean["email"], "plan" => clean["plan"] }
end

def Signup
  name = state("")
  email = state("")
  plan = state("free")
  errors = state({})
  saving = state(false)
  saved = state(nil)

  submit = ->(e) do
    e.preventDefault()
    saving = true
    errors = {}
    begin
      saved = create_signup(name, email, plan)
      name = ""
      email = ""
    rescue => err
      errors = err.data ? err.data["errors"] : { "form" => [err.message] }
    ensure
      saving = false
    end
  end

  return (
    <form onSubmit={submit}>
      {saved ? <p class="ok">Welcome aboard, {saved["name"]}! Check {saved["email"]}.</p> : nil}
      {errors["form"] ? <p class="err">{errors["form"].join(", ")}</p> : nil}

      <label>Name <input value={name} onInput={->(e) { name = e.target.value }} /></label>
      {errors["name"] ? <p class="err">Name {errors["name"].join(", ")}</p> : nil}

      <label>Email <input type="email" value={email} onInput={->(e) { email = e.target.value }} /></label>
      {errors["email"] ? <p class="err">Email {errors["email"].join(", ")}</p> : nil}

      <select value={plan} onChange={->(e) { plan = e.target.value }}>
        <option value="free">Free</option>
        <option value="pro">Pro</option>
      </select>

      <button type="submit" disabled={saving}>{saving ? "Saving…" : "Sign up"}</button>
    </form>
  )
end
```

Try it on `/signup`:

- Submit the empty form. Under the inputs you see "Name is required, must be at least 2 characters" and
  "Email is required".
- Type a name and "ana@example". Only "Email must be a valid email" is left.
- Fix the email and submit. You see "Welcome aboard, Ana! Check ana@example.com." and the inputs are cleared.
- While the request is on its way, the button says "Saving…" and is disabled.

How it works:

1. `create_signup` is called inside an event handler, so Lyn turns it into a **server function**. In the browser,
   `create_signup(name, email, plan)` sends the three values as JSON to `POST /_lyn/rpc`, waits for the answer, and
   returns it. You write no `async`, `await` or `fetch`.
2. On the server, `validate(data, rules)` checks the values. It returns only the validated keys, **as strings**
   (`clean["name"]`), or raises `Lyn::ValidationError`, which the server answers with HTTP `422`.
3. In the browser, a failed call raises an error you catch with `rescue => err`:
   - `err.message`: the server's message (`"Validation failed"` for validation errors);
   - `err.status`: the HTTP status (`422`);
   - `err.data["errors"]`: for validation errors, a hash of field name → list of messages,
     for example `{ "email" => ["must be a valid email"] }`. For other errors `err.data` is `nil`.
4. `ensure` runs whether the call worked or not, so `saving` always goes back to `false`.

The validation rules (`required`, `string`, `integer`, `email`, `min:N`, `max:N`, `in:a,b`) are listed in
[Endpoints & Validation](endpoints.md).

Things to know about server functions:

- **Values travel as JSON.** Arguments arrive as strings, numbers, `true`/`false`, `nil`, arrays and hashes with
  string keys. Whatever you return is converted to JSON the same way: return plain hashes and arrays, not database
  objects.
- **Your own error messages.** `raise Lyn::RpcError.new("That name is taken", 409)` reaches the browser as
  `err.message == "That name is taken"` and `err.status == 409`. Other exceptions show their real message only in
  development (`lynr serve`); in production the browser gets `"Internal Server Error"`.
- **They are public endpoints.** Anyone who can open the page can call a server function with any arguments.
  Always validate input, and protect private functions with `auth` (and `rate_limit`) written on the line above
  the `def`. See [Auth & Middleware](auth-and-middleware.md).
- **Only functions called from browser code are exposed.** A lowercase method used only while rendering on the
  server is never reachable over HTTP.

---

## Example: a Paginated Table

Show 5 products at a time, with Previous and Next buttons that fetch the next page from the server without reloading.

```ruby
# ui/pages/products.lynr
PER_PAGE = 5

def all_products
  (1..23).map { |i| { "id" => i, "name" => "Product #{i}", "price" => i * 3 } }
end

def product_page(page)
  rows = all_products
  pages = (rows.length / PER_PAGE.to_f).ceil
  page = page.to_i.clamp(1, pages)
  { "rows" => rows.slice((page - 1) * PER_PAGE, PER_PAGE), "page" => page, "pages" => pages, "total" => rows.length }
end

def Products
  data = state(product_page(1))
  loading = state(false)

  go = ->(page) do
    loading = true
    begin
      data = product_page(page)
    ensure
      loading = false
    end
  end

  return (
    <section>
      <table>
        <thead><tr><th>#</th><th>Name</th><th>Price</th></tr></thead>
        <tbody>
          {data["rows"].map { |row|
            <tr key={row["id"]}>
              <td>{row["id"]}</td>
              <td>{row["name"]}</td>
              <td>${row["price"]}</td>
            </tr>
          }}
        </tbody>
      </table>

      <p>
        <button disabled={loading || data["page"] <= 1} onClick={-> { go.call(data["page"] - 1) }}>Previous</button>
        Page {data["page"]} of {data["pages"]} ({data["total"]} products)
        <button disabled={loading || data["page"] >= data["pages"]} onClick={-> { go.call(data["page"] + 1) }}>Next</button>
      </p>
    </section>
  )
end
```

`/products` shows products 1 to 5 and "Page 1 of 5 (23 products)". Click "Next": rows 6 to 10 appear without a page
reload. On page 5 the "Next" button is disabled.

What to notice:

- `product_page(1)` runs on the server for the first render, as plain Ruby. When "Next" is clicked, the same method
  is called from a handler, so it runs on the server again, as a server function. One method, two uses.
- The page number is checked on the server (`clamp`): never trust numbers that come from the browser.
- `PER_PAGE` is a constant used only in server code, which is fine. Constants cannot be used in browser code.
- Replace `all_products` with a database query that uses `LIMIT`/`OFFSET` in a real app (see
  [Database](database.md)).
- The page number is not in the URL, so a reload starts at page 1. If the page must survive a reload or be
  shareable, put it in the URL instead: see the [catalog example](pages.md#example-pagination-in-the-url).

---

## Reactive `call()` Wrapper (External APIs & File Upload Progress)

`call()` gives you reactive variables for a request: its result, its status, its error and whether it is loading.
Use it to load data from a URL (your own JSON endpoints or an external API), to call a server function with a
loading indicator, and to upload files with a progress bar. Destructure it into up to 8 slots:

```ruby
data, status, error, loading, run, progress, error_data, code = call(target, initial: nil, method: "GET", headers: {}, body: nil, lazy: nil)
```

| Slot | Variable | SSR Initial | Browser Runtime Values |
| --- | --- | --- | --- |
| `0` | `data` | `initial:` (`nil`) | Parsed JSON, text, or the value the lambda returned |
| `1` | `status` | `"idle"` | `"idle"`, `"loading"`, `"success"`, `"error"` |
| `2` | `error` | `nil` | `nil` or error message string (only the message: see below for each field's errors) |
| `3` | `loading` | `false` | `true` while request is in flight |
| `4` | `run` | no-op | Trigger for handlers (`onClick={run}` or `run.call(payload)`) |
| `5` | `progress` | `0` | `0`–`100` upload progress via `XMLHttpRequest` for `File`/`Blob`/`FormData` |
| `6` | `error_data` | `nil` | `nil`, or what a failed response said beyond its message: its `"data"` (a `422`'s `{"errors" => {...}}`), or `{"errors" => ...}` when it has only `"errors"`. `nil` again when the next request starts |
| `7` | `code` | `0` | The HTTP status of the last response (`200`, `404`, `422`...). `0` before the first answer, while a request is in flight, and after a network error. A lambda that returns anything but a `Response` counts as `200`; a server function that fails gives its status |

You can stop early: `data, status = call(...)` is fine. Name a slot with a leading underscore (`_err`) to skip it, as
in `data, status, error, _loading, _run, _progress, error_data = call(...)`. `credentials: "include"` is also
accepted, for cross-site APIs that need cookies.

`error` holds only the message (`"Validation failed"`). Each field's message (the `data.errors` of a `422`) is in
`error_data`: `error_data["errors"]` is `{"email" => ["is invalid"]}`, for a URL target as for a server function (see
[Showing Each Field's Error](#showing-each-fields-error) below). In an event handler you can also call the server
function yourself and rescue `Lyn::ValidationError` (see
[Errors in the Browser](browser-stdlib.md#errors-in-the-browser)).

**The target** is either a URL string or a lambda:

- **A URL** (`call("/api/quote")`): the browser fetches it. A JSON response is parsed into hashes and arrays;
  anything else arrives as text. A failed response (HTTP 4xx/5xx) sets `error` to the `"error"` or `"message"` field
  of its JSON, or to a message such as `"HTTP 404"`.
- **A lambda** (`call(->(term) { search_books(term) })`): the browser runs it; server functions called inside run on
  the server as usual. Its return value becomes `data`.

**When it runs.** `call()` never runs on the server: during SSR `data` is `initial:` and `status` is `"idle"`. In the
browser:

| Target | Runs by itself when the component appears? |
| --- | --- |
| URL with `method: "GET"` (the default) | yes |
| URL with any other method | no, only when you call `run` |
| lambda without parameters | yes |
| lambda with parameters (`->(term) { ... }`) | no, only when you call `run` |

`lazy: true` stops it from running by itself; `lazy: false` makes it run by itself.

**Running it.** `onClick={run}` or `run.call(...)` in a handler. For a lambda, the arguments go to the lambda. For a
URL, `run.call("/other/url")` fetches another URL, `run.call(body)` sends a body (a hash is sent as JSON, a
`File`/`Blob` as a multipart form field named `file`), and `run.call(url, body)` does both.

If `run` is called again before the previous request finished, the older answer is ignored ("latest wins"), and a
request still running when the component leaves the page is cancelled.

### Loading JSON from an Endpoint

First, a small JSON endpoint (endpoints are explained in [Endpoints](endpoints.md)):

```ruby
# ui/api/quotes.lynr
QUOTES = [
  "Programs must be written for people to read.",
  "Make it work, make it right, make it fast.",
  "Simple things should be simple."
]

route "/api/quote", method: "GET"
def random_quote
  { "text" => QUOTES.sample, "at" => Time.now.strftime("%H:%M:%S") }
end
```

Then a page that loads it:

```ruby
# ui/pages/quote.lynr
def Quote
  quote, status, error, loading, reload = call("/api/quote")

  return (
    <section>
      {loading ? <p>Loading…</p> : nil}
      {status == "success" ? <blockquote>{quote["text"]} <small>({quote["at"]})</small></blockquote> : nil}
      {error ? <p class="err">Could not load a quote: {error}</p> : nil}
      <button onClick={reload} disabled={loading}>Another one</button>
    </section>
  )
end
```

The page arrives with only the button (the server does not fetch the quote). Right after, the browser fetches
`/api/quote`, shows "Loading…" for a moment, then the quote. "Another one" fetches a new quote.

Note `status == "success" ? ... quote["text"] ...`: on the server and before the first answer, `quote` is `nil`, and
`nil["text"]` would crash the server render. Always check `status` (or `quote`) before reading inside `data`.

### Showing Each Field's Error

An endpoint that checks its input with `validate` answers a `422` with each field's problems
(`{"ok":false,"error":"Validation failed","data":{"errors":{"email":["must be a valid email"]}}}`, see
[Endpoints](endpoints.md#built-in-validate)). `error_data` holds its `data`, and `code` the status:

```ruby
# ui/api/waitlist.lynr
route "/api/waitlist", methods: ["POST"]
def join_waitlist(req)
  clean = validate(req.json || {}, { "email" => "required|email" })
  { "email" => clean["email"] }
end
```

```ruby
# ui/pages/waitlist.lynr
def Waitlist
  email = state("")
  account, status, error, saving, save, _progress, error_data, code = call("/api/waitlist", method: "POST")
  field_errors = error_data ? error_data["errors"] : {}

  return (
    <form onSubmit={->(e) {
      e.preventDefault()
      save.call({ "email" => email })
    }}>
      <input type="email" value={email} onInput={->(e) { email = e.target.value }} />
      <p class="field-error">{(field_errors["email"] || []).join(", ")}</p>
      {status == "error" ? <p class="error">{error} (HTTP {code})</p> : nil}
      {status == "success" ? <p class="ok">On the list as {account["email"]} (HTTP {code})</p> : nil}
      <button disabled={saving}>Join</button>
    </form>
  )
end
```

With `"nope"` the form shows "must be a valid email" under the field and "Validation failed (HTTP 422)"; with a
valid address, "On the list as ... (HTTP 200)". `error_data` is `nil` again as soon as the next request starts, and
`code` is `0` until its answer comes. A response that isn't JSON, or whose JSON has neither `"data"` nor `"errors"`,
leaves `error_data` `nil`; `code` still tells a `404` from a `500` (and is `0` when the network failed).

### Searching on the Server as You Type

When the list is too big to send to the browser, search on the server. The lambda takes the search term, so it only
runs when you call it:

```ruby
# ui/pages/books.lynr
def search_books(term)
  books = ["Eloquent Ruby", "Practical Object-Oriented Design", "The Well-Grounded Rubyist", "Metaprogramming Ruby"]
  needle = term.to_s.strip.downcase
  return [] if needle.empty?
  books.select { |title| title.downcase.include?(needle) }
end

def Books
  query = state("")
  results, status, error, searching, search = call(->(term) { search_books(term) }, initial: [])

  return (
    <section>
      <input
        type="search"
        placeholder="Search books"
        value={query}
        onInput={->(e) {
          query = e.target.value
          search.call(query)
        }}
      />
      {searching ? <p>Searching…</p> : nil}
      {error ? <p class="err">{error}</p> : nil}
      <ul>{results.map { |title| <li key={title}>{title}</li> }}</ul>
      {status == "success" && results.empty? ? <p>No books match "{query}".</p> : nil}
    </section>
  )
end
```

Type "ruby": three titles appear. Every key press sends a search, but because of "latest wins", a slow answer for
"rub" can never overwrite the answer for "ruby". `initial: []` makes `results` an empty list before the first
search, so `results.map` works on the server.

### File Upload with a Progress Bar

When you destructure the sixth slot, `progress`, uploads report their progress from 0 to 100:

```ruby
# ui/components/attachment_uploader.lynr
def AttachmentUploader
  uploaded, status, err, uploading, do_upload, progress = call("/api/upload", method: "POST")

  return (
    <div>
      <input
        type="file"
        disabled={uploading}
        onChange={->(e) { do_upload.call(e.target.files[0]) if e.target.files[0] }}
      />
      {uploading ? <progress max="100" value={progress}>{progress}%</progress> : nil}
      {status == "success" ? <p>Uploaded {uploaded["filename"]} ({uploaded["size"]} B)</p> : nil}
      {err != nil ? <p class="err">{err}</p> : nil}
    </div>
  )
end
```

It posts to this endpoint, which receives the file in its `file` argument:

```ruby
# ui/api/upload.lynr
route "/api/upload", method: "POST"
def upload_attachment(file)
  raise Lyn::RpcError.new("Missing file upload", 400) unless file.is_a?(Lyn::Http::UploadedFile)
  file.validate!(max_bytes: 5 * 1024 * 1024)
  { "filename" => file.filename, "size" => file.size }
end
```

Show the uploader on a page with `<AttachmentUploader />`. Pick a file and a progress bar fills up, then
"Uploaded notes.txt (13 B)" appears. Saving the file to disk or S3 is covered in
[Uploads & Storage](uploads-and-storage.md).

---

## HTML5 Drag and Drop

All standard drag events (`onDragStart`, `onDragOver`, `onDragLeave`, `onDrop`, `onDragEnd`) work in `.lynr` with
zero custom JavaScript. Here is a complete kanban board: drag cards between three columns, and the server remembers
where each card is.

```ruby
# ui/pages/kanban.lynr
module Board
  @cards = [
    { "id" => 1, "title" => "Write the docs", "column" => "todo" },
    { "id" => 2, "title" => "Review the pull request", "column" => "doing" },
    { "id" => 3, "title" => "Ship v1", "column" => "done" }
  ]

  def self.all
    @cards.map(&:dup)
  end

  def self.move(id, column)
    card = @cards.find { |c| c["id"] == id }
    card["column"] = column if card
    all
  end
end

def list_cards
  Board.all
end

def move_card(id, column)
  clean = validate({ column: column.to_s }, column: "required|in:todo,doing,done")
  Board.move(id.to_i, clean["column"])
end

def column_label(col)
  case col
  when "todo" then "To do"
  when "doing" then "In progress"
  else "Done"
  end
end

def Kanban
  cards = state(list_cards)
  dragging = state(0)
  over = state("")

  return (
    <section class="board" style="display: flex; gap: 1rem">
      {["todo", "doing", "done"].map { |col|
        <div
          key={col}
          class={over == col ? "column drop-target" : "column"}
          style="flex: 1; min-height: 8rem; padding: .5rem; border: 2px dashed #ccc"
          onDragOver={->(e) {
            e.preventDefault()
            over = col if over != col
          }}
          onDragLeave={-> { over = "" if over == col }}
          onDrop={->(e) {
            e.preventDefault()
            id = dragging
            dragging = 0
            over = ""
            cards = move_card(id, col) if id > 0
          }}
        >
          <h3>{column_label(col)} ({cards.count { |c| c["column"] == col }})</h3>
          {cards.select { |c| c["column"] == col }.map { |card|
            <article
              key={card["id"]}
              class="card"
              draggable="true"
              onDragStart={->(e) {
                dragging = card["id"]
                e.dataTransfer.setData("text/plain", card["id"].to_s)
              }}
              onDragEnd={-> { dragging = 0; over = "" }}
            >
              {card["title"]}
            </article>
          }}
        </div>
      }}
    </section>
  )
end
```

Drag "Write the docs" onto the Done column: the column is highlighted while you hover (`drop-target` class), the card
moves, and the counts change to "To do (0)" and "Done (2)". Reload the page and the card is still in Done, because
`move_card` saved it on the server and returned the new list.

How the pieces fit:

- `draggable="true"` makes a card draggable. `onDragStart` remembers which card is moving in `dragging` state.
  `e.dataTransfer.setData(...)` is needed by some browsers (Firefox) for the drag to start at all.
- `onDragOver` must call `e.preventDefault()`, otherwise the browser does not allow dropping there.
- `onDrop` reads `dragging`, resets the highlight, and calls the `move_card` server function. Its return value (all
  cards) replaces `cards`, so the board always shows what the server saved.
- `column_label` uses only its argument and a `case`, so it is a *pure* helper: Lyn compiles it to JavaScript and
  the column titles render in the browser too.
- The column names are written inline as `["todo", "doing", "done"]`. A local variable such as
  `columns = ["todo", "doing", "done"]` would not reach the browser (see [Common mistakes](#common-mistakes)).
- The `Board` module keeps cards in memory to keep the example short; it is reset when the server restarts or the
  file is reloaded. Use a database table in a real app. For a board that updates live in every open browser, combine
  this with [`live()`](live.md).

---

## Running Code When an Element Appears (`onMount`)

`onMount` runs once, in the browser, when the element appears on the page. The lambda receives the element itself
(`el`). If it returns a lambda, that one runs when the element is removed: use it to clean up timers and listeners.

```ruby
# ui/pages/mount_demo.lynr
def MountDemo
  seconds = state(0)
  note = state("")

  return (
    <section>
      <input
        placeholder="I get focus when the page loads"
        value={note}
        onInput={->(e) { note = e.target.value }}
        onMount={->(el) { el.focus() }}
      />
      <p onMount={->(el) {
        timer = setInterval(-> { seconds += 1 }, 1000)
        -> { clearInterval(timer) }
      }}>You have been here for {seconds} seconds.</p>
    </section>
  )
end
```

When `/mount-demo` loads, the cursor is already in the input, and the counter goes up every second.

---

## Trusted Raw HTML (`html=`)

Normally every `{value}` is escaped, so `<b>` shows up as the text "<b>". When you have HTML you trust (output of your
Markdown renderer, or HTML you sanitized), put it in the `html` attribute. The element must have no children:

```ruby
# ui/pages/article.lynr
def Article
  # Pretend this HTML came from your Markdown renderer or a sanitizer you trust
  body_html = "<p>Hello <strong>world</strong>.</p>"

  return <article class="prose" html={body_html}></article>
end
```

Renders `<article class="prose" data-pe-html><p>Hello <strong>world</strong>.</p></article>`. Never pass text typed
by users to `html=` without sanitizing it: it would let them inject scripts into your page.

---

## Reactive `Page.*`, SPA Navigation & Z-Index Layers

Components can also talk to the page around them. These are covered in their own guides:

- **`Page.title("Tasks (#{open_count})")`**: sets `<title>` during SSR AND updates `document.title` reactively in
  the browser. See [Shared Context & Reactive `Page`](context.md).
- **`Page.head('<link rel="stylesheet" href="/style.css">')`**: appends `<head>` tags during SSR or updates them
  reactively.
- **`Page.path`**: reads current pathname during SSR and reacts to `lyn:navigated` events in the browser.
- **`navigate("/?priority=#{filter}", shallow: true)`**: updates URL & browser Back/Forward history without
  refetching HTML. See [Pages & Routing](pages.md#spa-vs-mpa-navigation--shallow-url-updates).
- **`context("cart", [])`**: state shared by several components on the same page. See [Shared Context](context.md).
- **`z_index(:modal)` / `z_index_next(:modal)` / `z_index_release(:modal, z)`**: semantic stacking layers with SSR +
  client parity. See [`z_index`](context.md#semantic-z_index-stack-manager).
- **Trusted raw HTML**: `<article html={rendered_markdown}></article>` (children are forbidden on `html=` elements
  to prevent accidental XSS).

---

## Permission-Gated UI (`permission="..."`, `permission(...)`, `isAllowed` / `is_allowed`)

You can gate HTML elements, child components, and whole page/component definitions with Granular RBAC Permission Objects directly inside `.lynr` files.

- **JSX `permission="..."` attribute**: works on any HTML element or component tag. Unauthorized elements are omitted cleanly from both SSR HTML and reactive browser renders, and the `permission` attribute is stripped so it never leaks into DOM HTML:
  ```ruby
  <div permission="tasks.delete" class="danger-zone">
    <button onClick={-> { delete_task(task["id"]) }}>Delete</button>
  </div>
  <BillingPanel permission="billing.view" />
  ```
- **Component declaration (`permission(...)`)**: declare a permission above a component `def` with optional `label:`, `group:`, and `fallback:` metadata:
  ```ruby
  permission "analytics.view", label: "View Board Analytics", group: "Analytics", fallback: ""
  def AnalyticsWidget
    return <div class="analytics">...</div>
  end
  ```
- **Programmatic checks (`is_allowed("key")` / `isAllowed("key")`)**: use in component bodies and inline JSX conditionals (supports OR expressions like `"tasks.edit|tasks.manage"` and wildcards like `"tasks.*"`):
  ```ruby
  can_manage = isAllowed("board.manage_columns")

  return (
    <section>
      {isAllowed("tasks.create") && <button onClick={open_create}>New Task</button>}
      {is_allowed("tasks.export|tasks.manage") ? <a href="/export">Export CSV</a> : <span>Read-only</span>}
    </section>
  )
  ```

Effective permissions for the active user are evaluated on the server during SSR and hydrated into `<meta name="lyn-permissions" content='[...]'>` so client-side updates and SPA navigations stay consistent with server checks. Remember that hiding UI controls only controls presentation — always enforce permissions on your server functions and endpoints with `permission(...)` or `auth` too.

Every declared permission key is automatically discovered and surfaced inside `/_lyn/admin#rbac/permissions` so administrators can assign them to Roles and User Groups. See [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md#8-granular-rbac--permission-objects-roles--user-groups) and [Auth & Middleware](auth-and-middleware.md#granular-rbac-permission-objects-roles--user-groups).

---

## What Runs Where

| Code | On the server (first render) | In the browser |
| --- | --- | --- |
| The component body (`count = state(0)`, `Time.now`, database calls) | yes, once per page load | no |
| `{expression}` that reads state, derived locals, or props | yes | yes, again after every change |
| `{expression}` that reads no state | yes | no (the HTML stays as rendered) |
| `if`, `unless` and `case` on state, with the values, markup and `Page.*` in them | yes | yes, again after every change |
| A condition, or a part of one, that reads no state | yes, once per page load | no: the page gets the answer, and not what only the other branch needs |
| Event handler lambdas (`onClick={-> { ... }}`) | never | yes |
| A lowercase method called in a handler, a `call()` lambda or `live()` | yes, as a server function | no: the browser asks the server |
| A *pure* lowercase method used in reactive markup | yes | yes, compiled to JavaScript |
| `call("/url")` | never (`data` is `initial:`) | yes |

Use `lynr compile ui/pages/todos.lynr` to see the exact Ruby and JavaScript Lyn generates for a file.

---

## A namespace for each file

Optional: `module A::B`, around the whole file. One per file.

```ruby
# ui/components/card.lynr
module Shop::Ui::Components
  def Card(title:)
    return (<b class="card">{title}</b>)
  end
end
```

```ruby
# ui/pages/index.lynr
module Shop::Ui::Pages
  def Index
    return (<main><Card title="Tea" /></main>)
  end
end
```

Components and server functions are still found by name in the whole project, with nothing to import, so two files can't
both have a `Card`. A module with one name, `module Money`, is an ordinary Ruby module of helpers.

---

## Common Mistakes

**1. Using a plain local variable or a constant in reactive markup.**
Only state, props and derived locals reach the browser. A plain local or a constant that is read by markup that
updates in the browser is missing there (an `if` that reads no state makes no difference), so it is a compile error (`columns isn't available in the browser: ...`,
with the file and line), from `lynr check`, `lynr compile` and `lynr serve`.

```ruby
# Wrong: `columns` exists only on the server
columns = ["todo", "doing", "done"]
{columns.map { |col| <h3 key={col}>{col} ({count})</h3> }}

# Right: write the literal inline, or keep it in state
{["todo", "doing", "done"].map { |col| <h3 key={col}>{col} ({count})</h3> }}
```

**2. Putting a component with state or handlers inside a list or a conditional, or giving it a prop that reads state.**
That is a compile error: the browser renders that markup, and it can only render components without state or handlers
(see [Components in Lists and Conditions](#components-in-lists-and-conditions)). Write the markup inline instead, as the
[todo list](#example-a-todo-list) and [modal](#example-a-modal-dialog) do. With fixed props
(`<StepCounter step={10} />`), a component with state works fine outside reactive markup.

**3. Using symbol keys.** Use `{ "id" => 1 }` and `todo["id"]` everywhere. In the browser all keys are strings,
and so is everything returned by server functions.

**4. Assigning to something that is not state.** Inside a handler, only `state()` (and `context()`, `live()`,
`call()`) variables can be changed. Assigning to a prop or a plain local creates a temporary variable and nothing
updates. Copy props into state when they need to change.

**5. Expecting Ruby's `split`, `slice` or `length` on browser values.** On `e.target.value` and other values read
from the browser, the methods JavaScript has under the same name (`split`, `slice`, `length`, `join`, `map`, ...) are
JavaScript's. Other Ruby methods (`.strip`, `.to_i`, `.empty?`) work as in Ruby. Store the value first to get Ruby's:

```ruby
# JavaScript's split: "a  b".split(" ") gives ["a", "", "b"]
onInput={->(e) { words = e.target.value.split(" ") }}

# Ruby's split: ["a", "b"]
onInput={->(e) {
  raw = e.target.value
  words = raw.split(" ")
}}
```

**6. Using a Ruby method the browser does not have.** Most of Ruby's string, number, array and hash methods work in
browser code, and so do loops, `next`, `break` and `rescue`; the full list is in
[Ruby Functions in the Browser](browser-stdlib.md). One it doesn't have (`.tr`, `.strftime`, `.sample`) is a compile
error that names it and says what to use instead.

**7. Using `.blank?` or `.present?` in markup outside Rails.** They exist in the browser, but plain Ruby has no such
methods, so the server render fails with `undefined method 'blank?'`. Use `.strip.empty?` or `== ""`.

**8. Reading inside `call()` data before it arrives.** `data` is `nil` (or `initial:`) on the server and while
loading. Guard it: `{status == "success" ? data["name"] : nil}`.

**9. Forgetting `e.preventDefault()` in `onSubmit`.** The browser submits the form and reloads the page, and your
state is lost.

**10. Missing or repeated `key` in lists.** Typed text, checkbox state and focus can jump to the wrong row. Use a
stable, unique id.

**11. Naming a block variable `e` and using the event in a row's handler.** Any name works for a variable, also
`s`, `p`, `it` and JavaScript's reserved words (`new`, `default`). But inside a handler, `e` is the event only when
nothing around it is called `e`: in `items.map { |e| <button onClick={-> { pick(e) }}> }`, `e` is the item, as in
Ruby. Name the handler's parameter to get the event there (`->(ev) { ... }`), or use descriptive names (`item`).

**12. Using the same helper in a handler and in reactive markup.** A helper called from any handler in the file
becomes a server function, and then it cannot run in the browser for markup: that is a compile error. Write two
helpers, one for each use.

**13. Putting reactive text inside `<textarea>`.** Use the `value` attribute instead:
`<textarea value={body} onInput={->(e) { body = e.target.value }}></textarea>`.

**14. Expecting state to survive a page change.** State lives in the open page. Following a link loads the next page
fresh, so save anything important with a server function.

**15. Shipping secrets in props.** If an event handler or reactive markup reads `user["name"]`, the whole `user` hash
is sent to the browser. Pass only what the browser needs: `<Greeting name={user["name"]} />`.

---

## Next Steps

- [Pages & Routing](pages.md): turn components into pages, add URLs with parameters, layouts and a 404 page.
- [Shared Context, Reactive `Page` & `z_index`](context.md): share state between components and update the title.
- [Ruby Functions in the Browser](browser-stdlib.md): exactly which Ruby methods work in handlers and reactive markup.
- [Endpoints & Validation](endpoints.md): JSON APIs and all `validate` rules.
- [Database](database.md): save the todo list and the kanban board for real.
- [Realtime `live()`](live.md): push changes to every open browser.
- [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md): built-in admin panels, CSV import/export, Permission Objects, Roles, and User Groups.
- [Common Snippets & Cookbook](snippets.md): more copy-paste recipes.
