# Pages, Layouts, Dynamic Routes & SPA Navigation

A **page** is a component that has its own URL. This guide shows how files in `ui/pages/` become URLs, how to read
values from the URL (`/posts/:slug`), how to wrap pages in shared layouts, how to show a 404 page, how to redirect,
and how navigation between pages works.

It assumes you know what a component is. If not, read [Components & State](components.md) first. For the overall
picture of server and browser, see [How Lyn Ruby Works](concepts.md).

## Words Used on This Page

| Word | Meaning |
| --- | --- |
| **Route** | A rule that connects a URL pattern (`/posts/:slug`) to the component that renders it. |
| **Path** | The part of the URL after the domain and before `?`: in `https://example.com/posts/hello?x=1` it is `/posts/hello`. |
| **Route parameter** | A part of the path that changes, written `:name` in a pattern. In `/posts/:slug`, visiting `/posts/hello` gives `slug = "hello"`. |
| **Query string** | The part after `?` (`?page=2`). |
| **Layout** | A component that wraps many pages with the same header, navigation and footer. |
| **Redirect** | An answer that tells the browser "go to this other URL instead". |
| **Status code** | The number the server sends with every answer: `200` OK, `301`/`302` redirect, `404` not found. |

---

## File-Based Page Routing

Every `.lynr` file under `ui/pages/` whose component is named after the file becomes a page answering `GET`
requests:

| File | Component | URL |
| --- | --- | --- |
| `ui/pages/index.lynr` | `def Index` | `/` |
| `ui/pages/pricing.lynr` | `def Pricing` | `/pricing` |
| `ui/pages/about_us.lynr` | `def AboutUs` | `/about-us` |
| `ui/pages/docs/index.lynr` | `def Index` | `/docs` |
| `ui/pages/docs/install.lynr` | `def Install` | `/docs/install` |
| `ui/pages/user.lynr` | `def User(id:)` | `/user/:id` (see [Dynamic Routes](#dynamic-routes-url-parameters)) |
| `ui/pages/layout.lynr` | `def Layout(children:)` | none: wraps the other pages (see [Layouts](#persistent-layouts-layoutlynr)) |
| `ui/pages/not_found.lynr` | `def NotFound` | none: shown for unknown URLs, with status 404 |

The rules:

1. **The component name must match the file name** in CamelCase: `about_us.lynr` needs `def AboutUs`. Other
   components in the same file are ordinary components (or get a URL with [`route`](#explicit-route-annotations)).
2. **Folders become path segments**: `ui/pages/docs/install.lynr` → `/docs/install`.
3. **`index.lynr` is the folder's own URL**: `ui/pages/docs/index.lynr` → `/docs`.
4. **Underscores and CamelCase become hyphens** and the URL is lower-case: `about_us.lynr` → `/about-us`.
5. **Required keyword arguments become route parameters**, in order (next section).
6. A trailing slash and the query string are ignored when matching: `/pricing/` and `/pricing?ref=mail` both show
   `/pricing`.

`lynr list` prints every route of your app, which is the quickest way to check what URL a file got:

```bash
lynr list
# Pages:
#   GET /about-us     -> AboutUs (ui/pages/about_us.lynr)
#   GET /posts/:slug  -> PostShow (ui/pages/posts/show.lynr)
```

> Lyn Ruby does not use bracket file names such as `[id].lynr` or `[...slug].lynr`. A file named that way gets no
> URL. Use keyword arguments or `route` instead.

---

## Dynamic Routes (URL Parameters)

When a page component has **required keyword arguments** (no default value), each one is added to the URL as a
parameter, in the order you wrote them:

```ruby
# ui/pages/archive.lynr
def Archive(year:, month:)
  Page.title("Posts from #{month}/#{year}")
  return <h1>Archive for {month}/{year}</h1>
end
```

This file answers `/archive/:year/:month`. Visiting `/archive/2026/12` renders `<h1>Archive for 12/2026</h1>` with the
title "Posts from 12/2026". `/archive` alone and `/archive/2026` are not matched (they show the 404 page).

Things to know:

- Untyped parameters are strings, URL-decoded: `/archive/2026/d%C3%A9c` gives `month = "déc"`.
- Visitors can type anything into a URL. Check parameters before you use them (does the post exist?).

### Typed parameters and the query string

```ruby
# ui/pages/user.lynr  ->  /user/:id
def User(id: Integer, tab: "profile", page: 1)
  sort = Page.query("sort") # any query value, nil when absent
  return <h1>User {id + 1}, tab {tab}, page {page}, sort {sort}</h1>
end
```

`id: Integer` (or `Float`, `String`) is a required, typed path segment: `/user/abc` is a 404. Keywords with a
default come from the query string (`/user/7?tab=posts&page=2`), typed by their default; a wrong type answers 400.

---

## Explicit `route` Annotations

Bind any component to a custom URL pattern by writing `route` on the line above it. This is the most flexible way to
name URLs, and it lets one file serve several of them:

```ruby
# ui/pages/articles.lynr
route "/articles/:slug"
def ArticleShow(slug:)
  Page.title("Article: #{slug}")
  return <article><h1>{slug}</h1></article>
end
```

`/articles/hello-ruby` renders `<article><h1>hello-ruby</h1></article>`. Patterns can use `:name` or `{name}` for a
parameter. When several patterns could match, static routes (`/posts/new`) win over routes with parameters
(`/posts/:slug`).

A component with `route` inside `ui/pages/` is wrapped by the layouts of its folder. One outside `ui/pages/` (for
example in `ui/components/`) still gets the URL, but no layout.

---

## Example: a Blog with `/posts/:slug`

This example builds a small blog with a list page, a post page, a 404 answer for unknown posts, and a form that
creates a post and then sends you to it.

First, the data. Helper methods in a `.lynr` file are private to that file, so code that several pages share goes in
`app/boot.rb` (see [Sharing Ruby Code Between Pages](#sharing-ruby-code-between-pages)). `lynr new` names that
file in `lyn.json`:

```json
{
  "sources": ["ui"],
  "pages": "ui/pages",
  "cache": ".lyn-cache",
  "navigation": "spa",
  "bootstrap": "app/boot.rb",
  "public": "public"
}
```

```ruby
# app/boot.rb
module Blog
  @posts = [
    { "slug" => "hello-lyn", "title" => "Hello, Lyn", "body" => "Our very first post." },
    { "slug" => "routing-101", "title" => "Routing 101", "body" => "How URLs map to files." }
  ]

  def self.all
    @posts
  end

  def self.find(slug)
    @posts.find { |post| post["slug"] == slug }
  end

  def self.create(title, body)
    slug = title.downcase.gsub(/[^a-z0-9]+/, "-").delete_prefix("-").delete_suffix("-")
    post = { "slug" => slug, "title" => title, "body" => body }
    @posts << post
    post
  end
end
```

(This keeps posts in memory so the example stays short; they disappear when the server restarts. Use a database
table in a real app: see [Database](database.md).)

The list of posts, at `/posts`:

```ruby
# ui/pages/posts/index.lynr
def Index
  Page.title("Blog")

  return (
    <section>
      <h1>Blog</h1>
      <ul>
        {Blog.all.map { |post|
          <li key={post["slug"]}><a href={"/posts/#{post["slug"]}"}>{post["title"]}</a></li>
        }}
      </ul>
      <a href="/posts/new">Write a post</a>
    </section>
  )
end
```

One post, at `/posts/:slug`. The file is called `show.lynr`, so the URL comes from `route`:

```ruby
# ui/pages/posts/show.lynr
route "/posts/:slug"
def PostShow(slug:)
  post = Blog.find(slug)

  if post.nil?
    Page.status(404)
    Page.title("Post not found")
    return <p>There is no post called "{slug}". <a href="/posts">Back to the blog</a></p>
  end

  Page.title(post["title"])
  Page.meta(name: "description", content: post["body"])

  return (
    <article>
      <h1>{post["title"]}</h1>
      <p>{post["body"]}</p>
      <a href="/posts">All posts</a>
    </article>
  )
end
```

- `/posts/hello-lyn` shows the post, with `<title>Hello, Lyn</title>` and a `<meta name="description">` tag.
- `/posts/nope` shows "There is no post called "nope"." with HTTP status **404**, so search engines know the page
  does not exist. Returning early from a static component like this is fine.

A form that creates a post, at `/posts/new`, then **redirects after saving**:

```ruby
# ui/pages/posts/new.lynr
def create_post(title, body)
  clean = validate({ title: title.to_s.strip, body: body.to_s.strip }, title: "required|min:3|max:100", body: "required")
  Blog.create(clean["title"], clean["body"])["slug"]
end

def New
  Page.title("Write a post")
  title = state("")
  body = state("")
  error = state("")

  save = ->(e) do
    e.preventDefault()
    begin
      slug = create_post(title, body)
      navigate("/posts/#{slug}")
    rescue => err
      error = err.message
    end
  end

  return (
    <form onSubmit={save}>
      <h1>Write a post</h1>
      {error != "" ? <p class="err">{error}</p> : nil}
      <input placeholder="Title" value={title} onInput={->(e) { title = e.target.value }} />
      <textarea placeholder="Say something" value={body} onInput={->(e) { body = e.target.value }}></textarea>
      <button type="submit">Publish</button>
    </form>
  )
end
```

Submit an empty form and you see "Validation failed". Fill in "My Second Post" and some text, press "Publish", and
the browser goes to `/posts/my-second-post`. `/posts/new` is matched before `/posts/:slug` because static routes win.

`navigate(url)` is how browser code changes page. It runs after `create_post` has returned, so the new post exists by
the time the next page loads. (`Page.redirect` is for server-side redirects; see
[Redirects](#redirects--http-status).)

---

## Sharing Ruby Code Between Pages

Lowercase methods in a `.lynr` file belong to that file only. If `ui/pages/posts/index.lynr` defines
`def all_posts`, `ui/pages/posts/show.lynr` cannot call it (you get `undefined method 'all_posts'`). Components are
different: a component can be used from any file.

To share plain Ruby (data access, formatting, API clients):

1. Put it in `app/boot.rb`, or in Ruby files next to it that `app/boot.rb` requires (`app/blog.rb`:
   `require_relative "blog"`).
2. `lyn.json` names that file: `"bootstrap": "app/boot.rb"` (`lynr new` writes both). It is loaded once, when the
   app starts, so restart `lynr serve` after you change it.
3. Call it from any `.lynr` file: `Blog.find(slug)`.

`app/boot.rb` is also where you configure the database, cache and background jobs; see
[Getting Started](getting-started.md).

---

## Persistent Layouts (`layout.lynr`)

A **layout** wraps pages with the markup they share: header, navigation, footer, stylesheet. Create a component named
`Layout` that takes `children:` and puts it where the page goes:

```ruby
# ui/pages/layout.lynr
def Layout(children:)
  Page.head('<link rel="stylesheet" href="/style.css">')

  return (
    <div class="shell">
      <nav>
        <a href="/">Home</a>
        <a href="/posts">Blog</a>
        <a href="/admin">Admin</a>
        <a href="/_lyn/studio" data-reload>Lyn Studio</a>
      </nav>
      <main>{children}</main>
      <footer>Made with Lyn Ruby</footer>
    </div>
  )
end
```

Every page in `ui/pages/` and its sub-folders is now rendered inside `<main>`. `/posts/hello-lyn` becomes:

```html
<div class="shell"><nav>...</nav><main><article><h1>Hello, Lyn</h1>...</article></main><footer>Made with Lyn Ruby</footer></div>
```

The layout is not a page: it has no URL of its own. `Page.head(...)` in a layout adds the tag to every page.

`data-reload` on a link means "always do a normal browser page load" (see
[SPA vs MPA Navigation](#spa-vs-mpa-navigation--shallow-url-updates)); use it for links that leave your Lyn pages,
such as Lyn Studio.

### Nested Layouts

A `Layout` in a sub-folder wraps only the pages in that folder, and sits **inside** the layouts of the folders above
it:

```ruby
# ui/pages/admin/layout.lynr
def Layout(children:)
  return (
    <section class="admin">
      <aside>
        <a href="/admin">Dashboard</a>
        <a href="/admin/users">Users</a>
      </aside>
      <div class="admin-content">{children}</div>
    </section>
  )
end
```

```ruby
# ui/pages/admin/index.lynr
def Index
  Page.title("Admin")
  return <h1>Dashboard</h1>
end
```

```ruby
# ui/pages/admin/users.lynr
def Users
  Page.title("Admin: users")
  return <h1>Users</h1>
end
```

`/admin/users` renders the root layout, then the admin layout, then the page:

```html
<div class="shell"><nav>...</nav><main>
  <section class="admin"><aside>...</aside><div class="admin-content"><h1>Users</h1></div></section>
</main><footer>Made with Lyn Ruby</footer></div>
```

Pages outside `ui/pages/admin/` (like `/posts`) only get the root layout.

### Highlighting the Current Link

In `"spa"` navigation mode, Lyn adds `aria-current="page"` to every link that points to the current page (same path
and query). Style it with CSS, no Ruby needed:

```css
/* public/style.css */
nav a[aria-current="page"] { font-weight: bold; text-decoration: underline; }
```

On `/posts`, the "Blog" link is bold. If you need the current path in Ruby instead (for a class name or a
breadcrumb), read `Page.path`: `class={Page.path == "/posts" ? "active" : ""}`. Note that using `Page.path` in a
component makes it interactive, so it ships a little JavaScript.

---

## Not-Found Pages (404)

When no route matches a URL, Lyn renders the component named `NotFound` from `ui/pages/` (any file there; by
convention `not_found.lynr`), inside the layouts of its folder, with status **404**:

```ruby
# ui/pages/not_found.lynr
def NotFound
  Page.title("Page not found")

  return (
    <section>
      <h1>We could not find that page</h1>
      <p>Nothing lives at <code>{Page.path}</code>.</p>
      <a href="/">Go to the home page</a>
    </section>
  )
end
```

Visit `/nope/deeper`: you get this page inside your layout, the text "Nothing lives at /nope/deeper.", and status
404. `NotFound` gets no props; read the requested path with `Page.path`. Without a `NotFound` component, Lyn answers
with a plain `<h1>404 Not Found</h1>`.

`NotFound` only handles URLs that match no route. When a route matches but the thing it names does not exist (a
post slug nobody wrote), call `Page.status(404)` yourself, as [`PostShow`](#example-a-blog-with-postsslug) does.

---

## Redirects & HTTP Status

`Page.redirect(url, status: 302)` makes the server answer with a redirect instead of the page. Use it for moved
pages:

```ruby
# ui/pages/old_blog.lynr
def OldBlog
  Page.redirect("/posts", status: 301)
  return <p>The blog has moved to <a href="/posts">/posts</a>.</p>
end
```

A request for `/old-blog` gets status `301` and `Location: /posts`; the browser goes straight to `/posts` and never
shows the `<p>`. Use `301` when the move is permanent and `302` (the default) when it is temporary.

- Call `Page.redirect` while the server renders the page, typically at the top of the component.
- It redirects within your site. A URL on another site (`https://...`, `//host`) raises `ArgumentError` unless you
  pass `allow_external: true`, so a `?next=` value from the query string can't turn the page into an open redirect.
  `nil` or `""` does nothing.
- In browser code (event handlers), use `navigate(url)` after an action instead, as in the
  [blog form](#example-a-blog-with-postsslug). `Page.redirect(url)` inside a handler also works: it navigates there,
  replacing the current history entry.
- `Page.status(code)` changes the status of a page that still renders normally, for example `Page.status(404)` for a
  missing record or `Page.status(410)` for deleted content.

### When a Page Raises

A page whose component raises (a bug, a record that is gone, an external `Page.redirect` without
`allow_external: true`) is answered with status `500` and an HTML page, never with JSON:

```ruby
# ui/pages/boom.lynr
def Boom
  raise "page exploded: secret=xyz"
  <p>never shown</p>
end
```

- In development (hot reload on), `/boom` shows the error message and the `.lynr` line on the page.
- In production (hot reload off), it shows a plain "500 Internal Server Error" page, without the message (it can
  contain secrets, as this one does). The message and the `.lynr` lines go to `config.error_logger` (stderr by
  default).

Show your own page for an expected problem with `Page.status(...)` and normal markup, as for a missing record above.

---

## Example: Pagination in the URL

Putting the page number in the path makes every page of a list shareable, bookmarkable and reload-safe, and it needs
no JavaScript at all. One file serves both `/catalog` and `/catalog/page/:page`:

```ruby
# ui/pages/catalog.lynr
PER_PAGE = 10

def catalog_items
  (1..35).map { |i| "Item #{i}" }
end

route "/catalog/page/:page"
def CatalogPage(page:)
  items = catalog_items
  pages = (items.length / PER_PAGE.to_f).ceil
  current = page.to_i.clamp(1, pages)
  Page.title("Catalog, page #{current}")

  return (
    <section>
      <h1>Catalog (page {current} of {pages})</h1>
      <ul>
        {items.slice((current - 1) * PER_PAGE, PER_PAGE).map { |name| <li key={name}>{name}</li> }}
      </ul>
      <nav>
        {current > 1 ? <a href={"/catalog/page/#{current - 1}"}>Previous</a> : nil}
        {current < pages ? <a href={"/catalog/page/#{current + 1}"}>Next</a> : nil}
      </nav>
    </section>
  )
end

def Catalog
  return <CatalogPage page="1" />
end
```

`/catalog` shows "Catalog (page 1 of 4)" and items 1 to 10. "Next" goes to `/catalog/page/2`. `/catalog/page/99` is
clamped to page 4 instead of crashing. `Catalog` matches the file name, so it gets `/catalog`; it simply renders
`CatalogPage` for page 1. Compare with the [in-place paginated table](components.md#example-a-paginated-table),
which changes pages without a reload but forgets the page on reload.

---

## The `Page` Object

`Page` describes the page being rendered. All methods work on the server; the ones marked "browser" also work in
browser code.

| Call | What it does | Browser |
| --- | --- | --- |
| `Page.title("Blog")` | Sets the `<title>`. In the body of an interactive component, an expression or an `if` that reads state keeps the title updated (see [Reactive `Page`](context.md#reactive-pagetitle-pagehead-pagepath--pageredirect)). | yes |
| `Page.head('<link rel="stylesheet" href="/x.css">')` | Adds a tag to `<head>`. | yes |
| `Page.meta(name: "description", content: "...")` | Adds `<meta name="..." content="...">`, escaping both values. | no |
| `Page.status(404)` | Sets the HTTP status code of the page. | no |
| `Page.redirect("/new", status: 301)` | Answers with a redirect instead of the page (default status 302). | yes: navigates |
| `Page.path` | The current path, such as `/posts/hello-lyn` (no query string). | yes |
| `Page.query("tab")` / `Page.query` | One value of the request's query string (nil when absent) / all of them. | no |

---

## SPA vs MPA Navigation & Shallow URL Updates

`"navigation"` in `lyn.json` chooses how links between your pages behave:

- **`"navigation": "spa"`** (the default): every page loads the small navigation script (`/_lyn/assets/lyn.js` and
  `nav.js`). It **prefetches** a page when you hover over a link to it (or touch it), marks links to the current page
  with `aria-current="page"`, and powers `navigate(...)`. Add `data-reload` on links that should always trigger a
  full browser reload, and `data-no-prefetch` on links that must not be fetched early.
- **`"navigation": "mpa"`** (any value other than `"spa"`): links are plain browser links. Static pages with no
  islands ship **0 bytes of JS** (the development server still adds its hot-reload script).

With `"spa"`, a click on a link to another page fetches that page and swaps in only what is inside the deepest
layout both pages share: from `/shop` to `/shop/item`, the shop layout stays, and its islands keep their state.
Between pages that share no layout, the whole body is swapped. `context()` values live as long as the document, so
they carry over too. The URL, title, scroll position and focus are updated as on a normal load. A page is loaded
normally instead when it can't be swapped in: another site, a response that isn't a Lyn page, or a page from a server
running another version of the Lyn runtime (after a deploy), so its new scripts run.

To make this work, each page marks where its parts start:

- the whole body is in `<lyn-slot data-pe-slot="">`, and each layout's `children` in a `<lyn-slot>` named after that
  layout (`data-pe-slot="shop/layout:Layout"`: its file under `ui/pages`, and the component);
- `<meta name="lyn-layouts">` lists the page's layouts, outermost first, and `<meta name="lyn-version">` holds a
  fingerprint of the browser runtime;
- `<style>lyn-slot{display:contents}</style>` keeps the slots from adding boxes, so the layout looks as before.

With `"mpa"`, none of this is written: the markup is exactly what your components return.

> **Upgrading from v0.4.1 or earlier with `"spa"`:** before, changing page was always a full page load, because
> pages had no slots. They do now, so CSS selectors and scripts that count on an element being a direct child of
> `<body>`, or of the element that holds a layout's `children`, no longer match: `body > div` and
> `document.body.children[0]` now meet the `<lyn-slot>` first, and so does `main > article` when the layout writes
> `<main>{children}</main>`. Use a class (`.shell`) or a descendant selector (`main article`), or set
> `"navigation": "mpa"` to keep the old markup and full page loads.

### Changing page from code: `navigate`

In an event handler, `navigate(url)` goes to another page. Options:

| Call | Effect |
| --- | --- |
| `navigate("/posts/hello")` | Goes to the page (adds a history entry, so Back returns here). |
| `navigate("/login", replace: true)` | Goes to the page, replacing the current history entry (Back skips this page). |
| `navigate("/", reload: true)` | Always a full browser load, even in SPA mode. |
| `navigate("/?tab=billing", shallow: true)` | Only changes the URL in the address bar (see below). |
| `navigate("/?tab=billing", shallow: true, replace: true)` | Same, without adding a history entry. |
| `navigate("/?tab=billing", shallow: true, title: "Billing")` | Same, and also sets the document title. |

Only `http(s)` URLs, relative URLs and pages of your own site are accepted; anything else (`javascript:...`) is
refused and reported in the console.

### Shallow URL updates

A **shallow** navigation updates the address bar and browser history without asking the server for anything.
Use it to reflect the state of the page in the URL, so the user can copy the link:

```ruby
# ui/pages/reports.lynr
def Reports
  period = state("week")

  choose = ->(choice) do
    period = choice
    navigate("/reports?period=#{choice}", shallow: true)
  end

  return (
    <section>
      <button class={period == "week" ? "active" : ""} onClick={-> { choose.call("week") }}>This week</button>
      <button class={period == "month" ? "active" : ""} onClick={-> { choose.call("month") }}>This month</button>
      <p>Showing the report for this {period}.</p>
    </section>
  )
end
```

Click "This month": the text changes to "Showing the report for this month." and the address bar shows
`/reports?period=month`, with no request to the server. `Page.path` in any component updates after a shallow
navigation.

Know the limits: the server cannot read `?period=month` when it renders the page (see
[Dynamic Routes](#dynamic-routes-url-parameters)), so reloading that URL, or going Back to it, renders the page with
its default state ("this week"). When the value must survive a reload, use a path parameter instead.

---

## Protecting Pages

Write `auth` above a page component to require a signed-in user (`auth`) or a specific ability (`auth :admin`):

```ruby
# ui/pages/admin/audit_log.lynr
auth :admin
def AuditLog
  return <h1>Audit log</h1>
end
```

Signed-out visitors of `/admin/audit-log` get a `401` page (or are redirected to the login path you configured), and signed-in users
without the ability get `403`. How users sign in, and how abilities are checked, is explained in
[Auth & Middleware](auth-and-middleware.md).

---

## Common Mistakes

**1. Component name does not match the file name.** `ui/pages/about_us.lynr` with `def About` gets no URL. Name it
`AboutUs`, or add a `route` line. Run `lynr list` to check.

**2. Using bracket file names.** `ui/pages/users/[id].lynr` gets no URL in Lyn Ruby. Use `def User(id:)` in
`ui/pages/user.lynr`, or `route "/users/:id"`.

**3. Forgetting that untyped parameters are strings.** `id == 5` is always false for `id = "5"`. Write
`def User(id: Integer)`, or use `id.to_i == 5`.

**4. Giving a route parameter a value default.** `def User(id: nil)` makes `id` a query parameter (`?id=`), not
part of the URL. For a typed segment, use `id: Integer`.

**5. Calling a helper from another page file.** Helpers are private to their file. Move shared code to
`app/boot.rb`.

**6. Reading the query string by hand.** Give the page a keyword with a default (`page: 1`) or call
`Page.query("page")`.

**7. Expecting all state to survive navigation.** With `"spa"`, the islands of a layout both pages share keep their
state, and `context()` values carry over; the islands of the page itself start again from what the server renders,
and a full page load (a reload, `data-reload`, a deploy) resets everything. Store what must persist on the server
(database, session).

**8. Rendering a "not found" message with status 200.** Call `Page.status(404)` when a record is missing, so
browsers, crawlers and monitoring tools see the right status.

**9. Changing `app/boot.rb` without restarting.** It is loaded once at startup; `.lynr` files reload by themselves,
`app/boot.rb` does not.

---

## Next Steps

- [Components & State](components.md): make your pages interactive.
- [Shared Context, Reactive `Page` & `z_index`](context.md): update the title from state and share state between
  components.
- [Endpoints & Validation](endpoints.md): JSON APIs next to your pages (`route "/api/..."` on a lowercase method).
- [Auth & Middleware](auth-and-middleware.md): sign-in, sessions and `auth` guards.
- [Database](database.md): store your blog posts for real.
- [CLI](cli.md): `lynr list`, `lynr check` and the other commands.
