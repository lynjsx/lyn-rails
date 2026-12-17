# Shared Context, Reactive `Page` & `z_index`

This guide covers three tools for components that need to reach beyond themselves:

- **`context()`**: state shared by several components on the same page (a cart badge in the header and "Add to cart"
  buttons in the page body).
- **Reactive `Page`**: a browser tab title, `<head>` tags and the current path that follow your state.
- **`z_index`**: named stacking layers, so dialogs, dropdowns and toasts appear in the right order.

Read [Components & State](components.md) first: this page assumes you know `state()`, props and event handlers.

## Words Used on This Page

| Word | Meaning |
| --- | --- |
| **Context** | A named piece of state that every component on the page can read and change. Created with `context("name", default)`. |
| **Island** | An interactive component. Each island normally has its own private state. |
| **Prop drilling** | Passing a value through many layers of components only so that a deep one can use it. Context avoids it. |
| **Stacking order** | Which element is drawn on top when two overlap. CSS decides it with `z-index`: the higher number wins. |

---

## Shared Reactive `context()`

State created with `state()` belongs to one component. Two separate components cannot see each other's state, and
props only flow from a parent into its children. So how does a cart badge in the header learn that a button
somewhere else added an item? With **context**.

`context(key, default)` works like `state()`, but every component that uses the same key reads and writes the
**same value**:

```ruby
# ui/components/cart_widgets.lynr
def CartCount
  cart = context("cart", [])
  return <span class="badge">Cart ({cart.length})</span>
end

def BuyButton(sku:)
  cart = context("cart", [])
  in_cart = cart.include?(sku)

  return (
    <button disabled={in_cart} onClick={-> { cart = cart + [sku] }}>
      {in_cart ? "In your cart" : "Add #{sku}"}
    </button>
  )
end

def CartList
  cart = context("cart", [])

  return (
    <div>
      {cart.empty? ? <p>Your cart is empty.</p> : nil}
      <ul>
        {cart.map { |sku|
          <li key={sku}>
            {sku} <button onClick={-> { cart = cart.reject { |x| x == sku } }}>Remove</button>
          </li>
        }}
      </ul>
    </div>
  )
end
```

```ruby
# ui/pages/shop.lynr
def Shop
  return (
    <div>
      <header><CartCount /></header>
      <BuyButton sku="mug" />
      <BuyButton sku="tee" />
      <aside><CartList /></aside>
    </div>
  )
end
```

Open `/shop`. You see "Cart (0)", two buttons and "Your cart is empty."

- Click "Add mug": the badge says "Cart (1)", the mug button says "In your cart" and is disabled, and the list shows
  "mug" with a Remove button.
- Click "Add tee", then "Remove" next to mug: the badge still says "Cart (1)", and "Add mug" is enabled again.

Five islands (one `CartCount`, two `BuyButton`, one `CartList`) share one `cart` value, without passing props
between them and without any JavaScript store. When one assigns `cart = ...`, all of them update.

How it works:

- The **key** (`"cart"`) names the shared value. Use a string; a symbol (`:cart`) means the same key.
- The **default** (`[]`) is the value until someone changes it. In the browser, the first island to start provides
  the starting value, so **use the same default everywhere** you use the key.
- Change it only by assigning (`cart = cart + [sku]`, `cart = cart.reject { ... }`), exactly like state.
- Like state, the value must be JSON-friendly: strings, numbers, booleans, `nil`, arrays and hashes with string keys.
- A context variable can be read in markup, derived locals (`in_cart = cart.include?(sku)`) and event handlers.

### Starting Value from the Server

By default every island starts from the default you pass. To start from a value computed on the server (the
signed-in user's saved cart, for example), set it at the top of the page component, before the components that read
it are rendered:

```ruby
# ui/pages/my_cart.lynr
def MyCart
  Lyn::Runtime::ContextStore.set("cart", ["mug"])

  return (
    <div>
      <header><CartCount /></header>
      <BuyButton sku="tee" />
      <aside><CartList /></aside>
    </div>
  )
end
```

`/my-cart` starts with "Cart (1)" and "mug" in the list. The value is reset for every request, so it never leaks
from one visitor to another. Layouts are rendered after the page, so islands in your layout see it too. Inside a
Rails view, use the `lyn_context(:cart, [...])` helper instead (see [Rails integration](rails-integration.md)).

### Another Example: a Theme Switch

Context is not only for lists. Here one button switches the colors of every panel on the page:

```ruby
# ui/components/theme.lynr
def ThemeToggle
  theme = context("theme", "light")
  return (
    <button onClick={-> { theme = theme == "light" ? "dark" : "light" }}>
      Switch to {theme == "light" ? "dark" : "light"} mode
    </button>
  )
end

def ThemedPanel(title:)
  theme = context("theme", "light")
  return (
    <section class={"panel theme-#{theme}"} style={theme == "dark" ? "background: #222; color: #eee" : "background: #fff; color: #222"}>
      <h2>{title}</h2>
      <p>The current theme is {theme}.</p>
    </section>
  )
end
```

```ruby
# ui/pages/theme_demo.lynr
def ThemeDemo
  return (
    <div>
      <ThemeToggle />
      <ThemedPanel title="News" />
      <ThemedPanel title="Weather" />
    </div>
  )
end
```

Click "Switch to dark mode": both panels turn dark, both say "The current theme is dark.", and the button now says
"Switch to light mode".

### Context Lives as Long as the Open Page

A context value lives as long as the open document. With `"navigation": "spa"`, moving to another page of your app
swaps it in place (see [SPA vs MPA Navigation](pages.md#spa-vs-mpa-navigation--shallow-url-updates)), so the values
carry over to the next page. A full page load (a reload, a link with `data-reload`, `"mpa"`, a deploy) starts them
again from their default (or from the server value). To keep a cart across those too, save it on the server with a
server function and set it back with `ContextStore.set` when the next page renders.

### Keeping a context value on the server

A context value an island reads is sent to the browser with the island's state. To keep one on the server, or
send it only to some users, define a policy in `bootstrap.rb`:

```ruby
Lyn::Runtime::ContextStore.define(:billing, server_only: true)              # never sent to the browser
Lyn::Runtime::ContextStore.define(:flags, allow: ["admin"])                  # only to users allowed "admin"
Lyn::Runtime::ContextStore.define(:team, guard: ->(user) { user && user["team_id"] })
```

When the policy says no, the server render still sees the value, but the browser gets `nil`.

### State, Props or Context?

| Use | When |
| --- | --- |
| `state()` | Only one component needs the value (a counter, an open/closed flag, a form field). |
| Props | A parent passes a value down to a child it renders (`<Badge label="New" />`). |
| `context()` | Several separate components on the page need to read or change the same value. |

Start with `state()`. Reach for context when you notice two islands that need to stay in sync.

---

## Reactive `Page.title`, `Page.head`, `Page.path` & `Page.redirect`

`Page` describes the page being rendered (its full reference is in [Pages & Routing](pages.md#the-page-object)).
When an interactive component calls `Page.title` or `Page.head` **in its body**, also in an `if`, and state decides the
argument or whether it is called, Lyn renders it on the server **and** keeps it updated in the browser:

```ruby
# ui/pages/inbox.lynr
def Inbox
  unread = state(3)
  Page.title(unread > 0 ? "(#{unread}) Inbox" : "Inbox")
  Page.head('<meta name="robots" content="noindex">')

  return (
    <section>
      <p>You have {unread} unread messages.</p>
      <p>Current route: <code>{Page.path}</code></p>
      <button onClick={-> { unread += 1 }}>Simulate new mail</button>
      <button onClick={-> { unread = 0 }}>Mark all read</button>
    </section>
  )
end
```

Open `/inbox`. The browser tab says "(3) Inbox". Click "Simulate new mail": the tab says "(4) Inbox". Click "Mark
all read": the tab says "Inbox". The page shows "Current route: /inbox".

The details:

- **`Page.title(expr)`**: sets `<title>` during SSR. If `expr` reads state, `document.title` follows it in the
  browser. Calling `Page.title("...")` inside an event handler also sets the title, once.
- **`Page.head(html)`**: adds tags to `<head>` during SSR. With an argument that reads state, the tags are updated in
  the browser (a tag with the same identity, such as a `<meta name="...">`, is replaced instead of added twice).
- **`Page.path`**: the current path. On the server it is the requested path; in the browser it is
  `location.pathname`, and markup that reads it updates after a [shallow navigation](pages.md#shallow-url-updates).
  Using `Page.path` makes a component interactive.
- **`Page.redirect(url)`**: on the server it redirects (see [Redirects](pages.md#redirects--http-status)); inside an
  event handler it navigates to `url`, replacing the current history entry. In an `if` on state
  (`Page.redirect("/thanks") if done`) the browser navigates when the condition becomes true; calling
  `navigate("/thanks")` from the handler that sets `done` says the same more directly.

They follow the `if`s around them, and the returns before them:

```ruby
Page.title("Inbox")
Page.title("(#{unread}) Inbox") if unread > 0
return <p>All read</p> if unread == 0
Page.head('<meta name="robots" content="noindex">')   # only while unread > 0
```

When no `Page.title` applies any more, the page gets the title it had before. A title the server rules out (after
`return <Login /> unless user`) isn't sent to the browser. In a loop, a block or `begin`/`rescue`, a call that depends
on state is a compile error; in a helper method, `Page.title(...)` runs on the server only. See
[Conditions: `if`](components.md#conditions-if).

---

## Semantic `z_index` Stack Manager

When elements overlap, CSS `z-index` decides which is on top. Teams often end up with random numbers like
`z-index: 9999` in different places, and a dropdown suddenly appears above a dialog. `z_index` replaces magic numbers
with named layers (`base: 0`, `dropdown: 1000`, `sticky: 1100`, `overlay: 1200`, `modal: 1300`, `popover: 1400`,
`toast: 1500`, `tooltip: 1600`):

| Layer | Base value | Typical use |
| --- | --- | --- |
| `:base` | `0` | normal page content |
| `:dropdown` | `1000` | menus that drop down from a button |
| `:sticky` | `1100` | sticky headers and toolbars |
| `:overlay` | `1200` | dark backdrops |
| `:modal` | `1300` | dialogs |
| `:popover` | `1400` | popovers attached to elements |
| `:toast` | `1500` | notifications in a corner |
| `:tooltip` | `1600` | tooltips, always on top |

The functions work the same on the server and in the browser:

| Call | Returns |
| --- | --- |
| `z_index(:modal)` | The layer's base value: `1300`. |
| `z_index(:modal, 5)` | Base plus an offset: `1305`. |
| `z_index_next(:modal)` | The next free value in the layer: `1301`, then `1302`, ... Use it when something opens on top of everything else in its layer. |
| `z_index_release(:modal, z)` | Gives `z` back when that element closes, so the next one opened reuses it. Returns `nil`. |

The "next free value" counter is per page in the browser, and per request on the server. An unknown layer name
counts as `0`.

### Stacking Two Dialogs

A settings dialog opens a confirmation dialog on top of itself. Each takes the next value when it opens and releases
it when it closes, so the newest one is always on top:

```ruby
# ui/pages/dialogs.lynr
def Dialogs
  settings_open = state(false)
  confirm_open = state(false)
  settings_z = state(z_index(:modal))
  confirm_z = state(z_index(:modal))
  saved = state(false)

  open_settings = -> do
    settings_z = z_index_next(:modal)
    settings_open = true
  end

  close_settings = -> do
    z_index_release(:modal, settings_z)
    settings_open = false
  end

  open_confirm = -> do
    confirm_z = z_index_next(:modal)
    confirm_open = true
  end

  close_confirm = -> do
    z_index_release(:modal, confirm_z)
    confirm_open = false
  end

  return (
    <div>
      <button onClick={open_settings}>Open settings</button>
      {saved ? <p>Settings saved.</p> : nil}

      {settings_open ? (
        <div class="overlay" style={"position: fixed; inset: 0; background: rgba(0,0,0,.3); z-index: #{settings_z}"}>
          <div class="dialog" style="background: white; margin: 10vh auto; max-width: 30rem; padding: 1rem">
            <h2>Settings (z-index {settings_z})</h2>
            <button onClick={open_confirm}>Save…</button>
            <button onClick={close_settings}>Close</button>
          </div>
        </div>
      ) : nil}

      {confirm_open ? (
        <div class="overlay" style={"position: fixed; inset: 0; background: rgba(0,0,0,.3); z-index: #{confirm_z}"}>
          <div class="dialog" style="background: white; margin: 30vh auto; max-width: 20rem; padding: 1rem">
            <h2>Save changes? (z-index {confirm_z})</h2>
            <button onClick={-> { saved = true; close_confirm.call; close_settings.call }}>Yes</button>
            <button onClick={close_confirm}>No</button>
          </div>
        </div>
      ) : nil}
    </div>
  )
end
```

Click "Open settings": the heading says "Settings (z-index 1301)". Click "Save…": the confirmation says "Save
changes? (z-index 1302)" and covers the settings dialog. Click "Yes": both close and "Settings saved." appears. Open
settings again and it gets `1301` again, because both values were released.

For a single dialog, see the [modal example](components.md#example-a-modal-dialog).

---

## Common Mistakes

**1. Different defaults for the same context key.** `context("cart", [])` in one component and
`context("cart", nil)` in another: whichever island starts first decides the value, and the other renders something
different on the server. Use one default per key.

**2. Expecting context to survive a full page load.** It lives in the open document: SPA navigation keeps it, a
reload doesn't. Save it on the server if it must persist.

**3. Using context where state is enough.** Context makes every island using that key update on every change. Keep
values that only one component needs in `state()`.

**4. Writing `Page.title` in a helper method and expecting it to update.** Only a `Page.title(...)` in the component's
own body (also in an `if`) is kept in sync. Let the helper return the text: `Page.title(inbox_title(unread))`.

**5. A `Page.redirect` whose condition is true from the start.** The server already redirects then, and the page is never
shown.

**6. Forgetting `z_index_release`.** Each `z_index_next` without a release makes the next element one higher. Always
release in the same lambda that closes the element.

---

## Next Steps

- [Components & State](components.md): the full guide to state, events, forms and lists.
- [Pages & Routing](pages.md): `Page.*`, layouts and navigation between pages.
- [Realtime `live()`](live.md): share data between *different browsers*, not just components on one page.
- [Rails integration](rails-integration.md): `lyn_context` from Rails views.
