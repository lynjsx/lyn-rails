# Pages, Layouts, Dynamic Routes & SPA Navigation

## File-Based Page Routing

Place `.lynr` files under `ui/pages/` to create GET routes automatically:

| File | URL Pattern | Props Passed |
| --- | --- | --- |
| `ui/pages/index.lynr` | `/` | none |
| `ui/pages/pricing.lynr` | `/pricing` | none |
| `ui/pages/users/[id].lynr` | `/users/:id` | `id:` |
| `ui/pages/docs/[...slug].lynr` | `/docs/*slug` | `slug:` |
| `ui/pages/not_found.lynr` | 404 fallback | `path:` |

## Explicit `route` Annotations

Bind any component to a custom URL pattern directly in code:

```ruby
route "/articles/:slug"
def ArticleShow(slug:)
  Page.title("Article: #{slug}")
  return <article><h1>{slug}</h1></article>
end
```

## Persistent Layouts (`layout.lynr`)

Create `ui/pages/layout.lynr` (and nested `ui/pages/admin/layout.lynr` for sub-sections). Lyn wraps `{children}` in `<lyn-slot data-pe-slot="Layout">` so SPA navigation swaps only the inner content while preserving layout island state:

```ruby
def Layout(children:)
  Page.head('<link rel="stylesheet" href="/style.css">')
  return (
    <div class="shell">
      <nav>
        <a href="/">Home</a>
        <a href="/pricing">Pricing</a>
        <a href="/_lyn/studio" data-reload>Lyn Studio ↗</a>
      </nav>
      <main>{children}</main>
    </div>
  )
end
```

## SPA vs MPA Navigation & Shallow URL Updates

- **`"navigation": "spa"`** (default): Internal `<a>` links prefetch on hover and swap `<lyn-slot>` in place. Add `data-reload` on links that should trigger a full browser reload.
- **`"navigation": "mpa"`**: Standard full-page loads—static pages with no islands ship **0 bytes of JS**.
- **Shallow History API updates**: Update the browser URL without re-fetching from the server:

```ruby
navigate("/?tab=billing", shallow: true)
navigate("/?tab=billing", shallow: true, replace: true)
```

## Redirects & HTTP Status

```ruby
def LegacyPage
  Page.redirect("/new-home", status: 301)
  return <div>Redirecting...</div>
end
```
