# Shared Context, Reactive `Page` & `z_index`

## Shared Reactive `context()`

Share reactive state across sibling or deeply nested islands—and preserve it across SPA navigations—with `context(key, default)`:

```ruby
def CartCount
  cart = context("cart", [])
  return <span class="badge">Cart ({cart.length})</span>
end

def BuyButton(sku:)
  cart = context("cart", [])
  return (
    <button onClick={-> { cart = cart + [sku] }}>
      Add {sku}
    </button>
  )
end
```

When `BuyButton` updates `cart`, `CartCount` re-renders immediately without prop drilling or a global JS store.

## Reactive `Page.title`, `Page.head`, `Page.path` & `Page.redirect`

Any `Page.*` call referencing reactive state updates both during initial SSR **and** reactively in the browser:

```ruby
def Inbox
  unread = state(3)
  Page.title(unread > 0 ? "(#{unread}) Inbox" : "Inbox")
  Page.head('<meta name="robots" content="noindex">')

  return (
    <section>
      <p>Current route: <code>{Page.path}</code></p>
      <button onClick={-> { unread = 0 }}>Mark all read</button>
    </section>
  )
end
```

## Semantic `z_index` Stack Manager

Eliminate magic `z-index: 9999` collisions with semantic layer tokens (`base: 0`, `dropdown: 1000`, `sticky: 1100`, `overlay: 1200`, `modal: 1300`, `popover: 1400`, `toast: 1500`, `tooltip: 1600`):

```ruby
def ModalStack
  open = state(false)
  z    = state(z_index(:modal))

  return (
    <div>
      <button onClick={-> { z = z_index_next(:modal); open = true }}>Open Modal</button>
      {open ? (
        <div class="overlay" style={"z-index: #{z}"}>
          <button onClick={-> { z_index_release(:modal, z); open = false }}>Close</button>
        </div>
      ) : nil}
    </div>
  )
end
```
