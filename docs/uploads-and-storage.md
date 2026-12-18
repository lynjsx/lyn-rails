# File Uploads, Local Disk & S3/R2 Storage

This page shows how a file gets from a visitor's computer into your app, how to check it, and where to
keep it: on the server's own disk, or in object storage such as Amazon S3 or Cloudflare R2. It ends with
a complete avatar feature: upload with a progress bar, type and size checks, storage on disk or S3/R2,
private links, and clean-up when a user is deleted.

Words used on this page (the [concepts](concepts.md) page has more):

- **Multipart upload**: the format browsers use to send files (`multipart/form-data`). The request body
  holds several *parts*; each part is a form field or a file with its name and type.
- **MIME type** (or content type): a label for what a file is, like `image/png` or `application/pdf`.
  The browser *claims* a type when it uploads; the claim can be wrong or a lie.
- **Magic bytes**: the first bytes of many file formats are fixed (every PNG starts with `\x89PNG`).
  Checking them tells you whether the content really matches the claimed type.
- **Storage key**: the name a file is saved under, like `avatars/7-3f9c2a1b.png`. You store the key in
  your database, not the file itself.
- **Object storage**: a service that stores files ("objects") by key over HTTP: Amazon S3, Cloudflare
  R2, MinIO and others. Files live in a **bucket** (a named container), not on your server's disk.
- **Signed URL**: a link to a private file with a signature and an expiry time in it. Anyone holding the
  link can use it until it expires, and nobody can change the link without breaking the signature.

## How an upload travels

1. The visitor picks a file in an `<input type="file">`.
2. A component sends it with `call()`. Lyn puts the file in a multipart request under the field name
   `file`, and reports progress from 0 to 100.
3. A `route` endpoint on the server receives it as a `Lyn::Http::UploadedFile`.
4. Your code checks the size, type and content, picks a safe key, and saves the bytes to a storage
   *disk* (`Lyn::Storage.disk(:local)` or `Lyn::Storage.disk(:s3)`).
5. You save the key in the database and return a URL for the browser to show.

## 6-Slot `call()` Uploads with Live 0–100% Progress

`call()` gives you up to six variables (see [components](components.md)). When you bind the 6th slot of
`call()`, Lyn's browser runtime automatically switches to `XMLHttpRequest` to stream real upload progress
(`0` → `100`):

```ruby
# ui/components/asset_upload.lynr
def AssetUpload
  data, status, err, loading, upload, progress =
    call("/api/upload", method: "POST", lazy: true)

  return (
    <div>
      <input type="file" onChange={->(e) {
        f = e.target.files[0]
        upload.call(f) if f
      }} />
      <div style={"width: #{progress}%; height: 6px; background: #10b981"}></div>
      <p>{status} ({progress}%)</p>
      {err ? <p class="err">{err}</p> : nil}
      {status == "success" ? <p>Saved as <a href={data["url"]}>{data["key"]}</a></p> : nil}
    </div>
  )
end
```

```ruby
# ui/pages/upload_demo.lynr
def UploadDemo
  Page.title("Upload a file")
  return (
    <section class="card">
      <h1>Upload a file</h1>
      <AssetUpload />
    </section>
  )
end
```

What the visitor sees on `/upload-demo`: a file picker, an empty green bar and the text `idle (0%)`.
After picking a file, the text changes to `loading (35%)` and so on while the bar grows, then
`success (100%)` with a link to the saved file. If the server refuses the file, `err` holds its message.

How it works:

- `upload.call(f)` sends the `File` object. Lyn wraps it in form data under the field name **`file`**,
  with the file's own name.
- `method: "POST"` calls wait for you to start them. `lazy: true` says so explicitly (a `GET` call
  without `lazy: true` would run as soon as the component appears).
- `status` goes `"idle"` → `"loading"` → `"success"` or `"error"`. `data` is the parsed JSON the endpoint
  returned. `err` is the `error` text from the server's JSON answer.

## Handling Multipart Uploads on the Server

The endpoint for the component above:

```ruby
# ui/api/upload.lynr
route "/api/upload", methods: ["POST"]
def handle_upload(req)
  file = req.file("file")
  return Lyn::Http::Response.json({ error: "No file uploaded" }, status: 400) unless file

  file.validate!(max_bytes: 5 * 1024 * 1024, extensions: %w[png jpg jpeg pdf txt csv])

  key = "files/#{Time.now.strftime('%Y/%m')}/#{SecureRandom.hex(8)}.#{file.extension}"
  Lyn::Storage.disk(:local).put(key, file.bytes)
  { ok: true, key: key, url: Lyn::Storage.disk(:local).url(key), size: file.size, original_name: file.filename }
end
```

It needs a `:local` disk registered in `bootstrap.rb` (see [Local Disk Storage](#local-disk-storage-lynstoragelocaldisk) below).
Real answers from this endpoint:

```text
upload "Q1 report.csv" (text/csv)
=> 200 {"ok":true,"key":"files/2026/12/25152288f264411a.csv","url":"/uploads/files/2026/12/25152288f264411a.csv","size":14,"original_name":"Q1 report.csv"}

a form with no file
=> 400 {"error":"No file uploaded"}

upload "run.sh"
=> 422 {"ok":false,"error":"Validation failed","data":{"errors":{"file":["unsupported file extension .sh"]}}}
```

How it works:

- `req.file("file")` returns the uploaded file in the field named `file`, or `nil`. (If that field is
  missing, it falls back to the first uploaded file.) `req.files` is a hash of all of them.
- Instead of `req`, the endpoint can ask for the file directly by naming a parameter `file` or `upload`
  (or the exact field name), as the avatar example below does. A parameter named `files` gets the hash.
  Path parameters such as `:id` and form fields arrive by name too (see [endpoints](endpoints.md)).
- The key is made of a date folder, random hex and the checked extension. The visitor's own file name
  is returned for display only; it never becomes part of a path.
- Anyone can call this endpoint. In a real app, add `auth` above the `def` (see
  [auth & middleware](auth-and-middleware.md)).

### What's in a `Lyn::Http::UploadedFile`

```ruby
# script/try_uploaded_file.rb
require "lyn_rails"

png_bytes = "\x89PNG\r\n\x1A\n".b + ("\x00".b * 64)
file = Lyn::Http::UploadedFile.new(
  field_name:   "file",
  filename:     "C:\\Users\\ada\\Desktop\\me.PNG",
  content_type: "image/png",
  bytes:        png_bytes
)
p file.filename
p file.extension
p file.size
p file.content_matches_type?
p file.to_h

fake = Lyn::Http::UploadedFile.new(field_name: "file", filename: "cat.png", content_type: "image/png", bytes: "<script>alert(1)</script>")
begin
  fake.validate!(mimes: ["image/png", "image/jpeg"])
rescue Lyn::ValidationError => e
  p e.errors
end
```

```text
"me.PNG"
"png"
72
true
{"field" => "file", "filename" => "me.PNG", "content_type" => "image/png", "size" => 72}
{"file" => ["content is not image/png"]}
```

| Method | What it gives you |
| --- | --- |
| `filename` | The name the browser sent, cut down to its last part (`C:\Users\...\me.PNG` → `me.PNG`, `../../x.png` → `x.png`) with control characters removed. `"upload"` if nothing is left. |
| `extension` | Lowercased extension without the dot: `"png"`. |
| `content_type` | The MIME type the browser *claimed*, or `application/octet-stream`. |
| `bytes` | The file content as a binary string. |
| `size` | Size in bytes. |
| `field_name` | The form field it came from. |
| `content_matches_type?` | Whether the magic bytes match `content_type`, for PNG, JPEG, GIF, WebP and PDF. Other types return `true` (they can't be checked). |
| `validate!(max_bytes:, mimes:, extensions:)` | Raise `Lyn::ValidationError` (HTTP 422) if a check fails, else return the file. |
| `save_to(path)` | Write the bytes to a path (creating folders). Prefer a storage disk, which guards against bad paths. |
| `to_h` | A summary hash, handy for JSON answers. |

### Validating uploads

Never trust what the browser says about a file. The name, the claimed type and the content all come
from the visitor. `validate!` checks the three things that matter, in this order:

| Option | Check | Error message |
| --- | --- | --- |
| `max_bytes: 2 * 1024 * 1024` | Size is at most 2 MB. | `exceeds maximum size of 2097152 bytes` |
| `mimes: ["image/png", ...]` | The claimed type is in the list **and** the magic bytes match it (for the types listed in the table above). | `unsupported content type image/gif` / `content is not image/png` |
| `extensions: ["png", ...]` | The file name's extension is in the list (case doesn't matter). | `unsupported file extension .exe` |

Every option is optional, but give `max_bytes` and `mimes` for anything you will show to other people.

Separately, the whole request body is limited by the `max_body_bytes` setting (10 MiB by default, see
[auth & middleware](auth-and-middleware.md)). A bigger request is refused with HTTP 413
(`{"ok":false,"error":"Request body too large"}`) before your endpoint runs.

## Local Disk Storage (`Lyn::Storage::LocalDisk`)

A **disk** is a named place to keep files. Register disks once in `bootstrap.rb` and get them anywhere
with `Lyn::Storage.disk(name)` (`Storage.disk(name)` inside `.lynr` files). Code that saves files then
doesn't care whether the disk is local or S3.

Path-traversal protected local disk driver:

```ruby
# bootstrap.rb
Lyn::Storage.register(:local, Lyn::Storage::LocalDisk.new(
  root:          File.expand_path("public/uploads", __dir__),
  public_prefix: "/uploads"
))
```

- `root` is the folder files go into. It's created if it doesn't exist.
- Because this `root` is inside `public/`, Lyn serves the files as static files: a file saved as
  `avatars/7.png` is at `/uploads/avatars/7.png`. `public_prefix` is the URL prefix `url(key)` puts in
  front of the key. It should match where `root` sits under `public/`.
- For files that must stay private (invoices, exports), use a `root` **outside** `public/`, for example
  `storage/private`, and send them through an endpoint that checks who is asking.

```ruby
# script/try_storage.rb
require "lyn_rails"
require_relative "../bootstrap"

disk = Lyn::Storage.disk(:local)

p disk.put("reports/q1.csv", "id,total\n1,99\n")
p disk.exists?("reports/q1.csv")
p disk.get("reports/q1.csv")
p disk.list("reports")
p disk.url("reports/q1.csv")
p disk.root
p disk.delete("reports/q1.csv")
p disk.exists?("reports/q1.csv")
p disk.get("reports/q1.csv")

begin
  disk.get("../../bootstrap.rb")
rescue ArgumentError => e
  p e.message
end
```

```text
"reports/q1.csv"
true
"id,total\n1,99\n"
["reports/q1.csv"]
"/uploads/reports/q1.csv"
"/path/to/my_app/public/uploads"
true
false
nil
"Path traversal not allowed"
```

(`disk.root` printed your app's full path; it's shortened to `/path/to/my_app` here.)

| Method | What it does |
| --- | --- |
| `put(key, content)` | Write a file (folders are created). `content` is a string or anything with `bytes`, such as an `UploadedFile`. Returns the key. Overwrites an existing file. |
| `get(key)` | The bytes, or `nil` if there's no such file. |
| `exists?(key)` | `true` or `false`. |
| `delete(key)` | Remove the file if it exists. Returns `true` either way. |
| `list(prefix = "")` | All keys under a folder, sorted. |
| `url(key)` | `public_prefix` + `/` + key. |

A key containing `..`, or one that would end up outside `root`, raises `ArgumentError`, so a bad key
can't read or overwrite your app's own files. `Lyn::Storage.disk(:missing)` raises
`KeyError: Storage disk :missing not registered`.

### Private files: signed links

```ruby
# bootstrap.rb: a root outside public/, so nothing is served without a signature
Lyn::Storage.register(:local, Lyn::Storage::LocalDisk.new(root: File.expand_path("storage/files", __dir__)))

key = Lyn::Storage.store(file, dir: "invoices")         # "invoices/3f9c...e1.pdf" (extension from the bytes)
url = Lyn::Storage.temporary_url(key, expires: 300)     # "/_lyn/files/local/invoices/3f9c...e1.pdf?expires=...&sig=..."
```

The app serves `/_lyn/files/...` only with a valid, unexpired HMAC signature (403 otherwise); images and PDFs show
inline, anything else downloads, sandboxed. On an `S3Disk`, `temporary_url` is a presigned S3 URL.

## Use case: avatar upload with type and size checks

The `users` table from the [database guide](database.md#schema-migrations-lyndbmigrator) has an
`avatar_key` column (migration `003_create_users`), and `bootstrap.rb` loads the `User` model and
registers the `:local` disk.

The endpoint:

```ruby
# ui/api/avatars.lynr
route "/api/users/:id/avatar", method: "POST"
def upload_avatar(id, file)
  user = User.find(id.to_i)
  raise Lyn::RpcError.new("User not found", 404) unless user
  raise Lyn::RpcError.new("Choose a file first", 400) unless file.is_a?(Lyn::Http::UploadedFile)

  # 1. Check size, type and real content (magic bytes)
  begin
    file.validate!(
      max_bytes:  2 * 1024 * 1024,
      mimes:      ["image/png", "image/jpeg", "image/webp"],
      extensions: ["png", "jpg", "jpeg", "webp"]
    )
  rescue Lyn::ValidationError => e
    # Turn {"file" => ["exceeds maximum size of 2097152 bytes"]} into one readable message
    raise Lyn::RpcError.new("Avatar #{e.errors.values.flatten.join(', ')}", 422)
  end

  # 2. Pick our own file name; never reuse the one the browser sent
  ext = { "image/png" => "png", "image/jpeg" => "jpg", "image/webp" => "webp" }[file.content_type]
  key = "avatars/#{user["id"]}-#{SecureRandom.hex(8)}.#{ext}"

  # 3. Save the new file, remember its key, then remove the old file
  disk = Storage.disk(:local)
  disk.put(key, file)
  User.update_by_id(user["id"], avatar_key: key)
  disk.delete(user["avatar_key"]) if user["avatar_key"]

  { "ok" => true, "key" => key, "url" => disk.url(key), "size" => file.size }
end
```

Step by step:

1. `id` comes from the URL (`:id`), `file` from the upload. Both arrive as named parameters.
2. `validate!` refuses anything over 2 MB, anything not claimed as PNG/JPEG/WebP, anything whose bytes
   aren't really that type, and odd extensions. A plain `Lyn::ValidationError` would reach the browser as
   the generic "Validation failed"; re-raising it as `Lyn::RpcError` with status 422 puts the specific
   reason in `err`.
3. The extension comes from the **checked type**, not from the visitor's file name. A file can't end up
   as `avatar.html` on your site, where a browser would run it as a web page.
4. The random part (`SecureRandom.hex(8)`) gives every upload a new URL, so browsers never show a cached
   old avatar, and nobody can guess other users' file names.
5. The new file is saved and recorded first; the old file is deleted last. If anything fails half way,
   the worst case is an unused file, never a user pointing at a missing one.

> As written, anyone can change anyone's avatar. In a real app, put `auth` above the `def` and check
> that the signed-in user is the user being changed (see [auth & middleware](auth-and-middleware.md)).

The profile page with the upload control:

```ruby
# ui/pages/profile.lynr
def avatar_url_for(user)
  return "/default-avatar.png" unless user && user["avatar_key"]
  Storage.disk(:local).url(user["avatar_key"])
end

route "/users/:id/profile"
def Profile(id:)
  user = User.find(id.to_i)
  avatar = state(avatar_url_for(user))
  uploaded, status, err, uploading, upload, progress = call("/api/users/#{id}/avatar", method: "POST")

  return (
    <section class="card">
      <img src={status == "success" ? uploaded["url"] : avatar} width="96" height="96" alt="Avatar" />
      <input
        type="file"
        accept="image/png,image/jpeg,image/webp"
        disabled={uploading}
        onChange={->(e) { upload.call(e.target.files[0]) if e.target.files[0] }}
      />
      {uploading ? <progress max="100" value={progress}>{progress}%</progress> : nil}
      {err != nil ? <p class="err">{err}</p> : nil}
    </section>
  )
end
```

How it works:

- `avatar` is `state(...)` so the browser knows the starting URL. The `<img>` shows the new upload as
  soon as `status` is `"success"`.
- `accept="..."` only filters the browser's file picker. It's a convenience, not a security check; the
  endpoint's `validate!` is the real check.
- While uploading, the input is disabled and a `<progress>` bar shows the percentage.

Real answers from the endpoint (`id` 1 is a user named Ada):

```text
upload "../../me.png" (a real PNG)
=> 200 {"ok":true,"key":"avatars/1-913fb1c7d2c715c4.png","url":"/uploads/avatars/1-913fb1c7d2c715c4.png","size":72}

upload "me2.png" (a real PNG)
=> 200 {"ok":true,"key":"avatars/1-1ca10e1a46c38b63.png","url":"/uploads/avatars/1-1ca10e1a46c38b63.png","size":72}
   (the first file is deleted; the user row is now
    {"id" => 1, "name" => "Ada", "avatar_key" => "avatars/1-1ca10e1a46c38b63.png"})

GET /uploads/avatars/1-1ca10e1a46c38b63.png
=> 200, content-type image/png, 72 bytes

upload "cat.png" claiming image/png, containing PHP code
=> 422 {"ok":false,"error":"Avatar content is not image/png","data":null}

upload "cat.gif" (image/gif)
=> 422 {"ok":false,"error":"Avatar unsupported content type image/gif","data":null}

upload a 2 MB + 72 byte PNG
=> 422 {"ok":false,"error":"Avatar exceeds maximum size of 2097152 bytes","data":null}

upload "cat.exe" claiming image/png, with real PNG bytes
=> 422 {"ok":false,"error":"Avatar unsupported file extension .exe","data":null}

a form with no file
=> 400 {"ok":false,"error":"Choose a file first","data":null}

POST /api/users/999/avatar
=> 404 {"ok":false,"error":"User not found","data":null}
```

The `../../me.png` name did no harm: only `me.png` was kept, and it wasn't used for the key anyway.

## Use case: delete the file when the record is deleted

When a user is deleted, their avatar file should go too. Otherwise files pile up that nothing points
to. Put that rule in the model, so every caller gets it:

```ruby
# app/models/user.rb
class User < Lyn::Db::Model
  fillable :name, :email, :avatar_key

  # Delete the row, then the avatar file it pointed to
  def self.destroy(id)
    user = find(id)
    super
    Lyn::Storage.disk(:local).delete(user["avatar_key"]) if user && user["avatar_key"]
    true
  end
end
```

- `find` first, because after `super` deletes the row the key is gone.
- The row goes first and the file second, for the same reason as above: a leftover file is harmless,
  a row pointing at a missing file shows a broken image.
- Only `User.destroy` does this. A raw `DELETE FROM users` skips it.

Checked with the app: after `User.destroy(1)`, `User.find(1)` is `nil` and the avatar file no longer exists.

## Zero-Dep AWS S3 / Cloudflare R2 / MinIO (`S3Disk`)

Why object storage? A local disk lives on one server. If you run two servers, or your host wipes the
disk on every deploy, local files get lost or are only on one machine. Object storage keeps files in
one place that every server can reach, with backups and lots of space.

`S3Disk` talks to anything that speaks the S3 API. It's signed with pure-Ruby stdlib **AWS Signature V4**
(`OpenSSL::HMAC` + `Digest::SHA256` + `Net::HTTP`, no `aws-sdk` gems).

```ruby
# bootstrap.rb
Lyn::Storage.register(:s3, Lyn::Storage::S3Disk.new(
  bucket:     Lyn::Env.require!("S3_BUCKET"),
  region:     Lyn::Env.get("S3_REGION", "auto"),
  endpoint:   Lyn::Env.get("S3_ENDPOINT"),
  access_key: Lyn::Env.require!("S3_ACCESS_KEY"),
  secret_key: Lyn::Env.require!("S3_SECRET_KEY")
))
```

`Lyn::Env.require!` raises `KeyError` when a variable is missing, so a forgotten secret stops the app
at startup instead of failing on the first upload. Remember that `lynr check` loads `bootstrap.rb` too.

What to put in `.env` for each provider (the endpoint rules matter):

```dotenv
# Cloudflare R2: endpoint = account URL + "/" + bucket name, region "auto"
S3_BUCKET=my-app
S3_REGION=auto
S3_ENDPOINT=https://<ACCOUNT_ID>.r2.cloudflarestorage.com/my-app
S3_ACCESS_KEY=...
S3_SECRET_KEY=...
```

```dotenv
# Amazon S3: no endpoint, but a real region
S3_BUCKET=my-app
S3_REGION=eu-west-1
S3_ACCESS_KEY=...
S3_SECRET_KEY=...
```

```dotenv
# MinIO on your machine: endpoint = server URL + "/" + bucket name
S3_BUCKET=my-app
S3_REGION=us-east-1
S3_ENDPOINT=http://127.0.0.1:9000/my-app
S3_ACCESS_KEY=minioadmin
S3_SECRET_KEY=minioadmin
```

- Without `endpoint`, `S3Disk` uses `https://<bucket>.s3.<region>.amazonaws.com`. That's right for
  Amazon S3 only, and only with a real region. The default region `"auto"` is for R2.
- With `endpoint`, the object key is added straight after it, so **the endpoint must end with the bucket
  name** (`.../my-app`). `https://<ACCOUNT_ID>.r2.cloudflarestorage.com` alone would send requests to the
  wrong place.

| Method | What it does |
| --- | --- |
| `put(key, bytes, content_type: "application/octet-stream")` | Upload. Pass a **string** of bytes (`file.bytes`) and the content type, so browsers display the file correctly. Returns the key; raises on an HTTP error. |
| `get(key)` | Download: the bytes, or `nil` if the object doesn't exist. |
| `delete(key)` | Delete. Returns `true` (also when it was already gone). |
| `signed_url(key, method: "GET", expires: 3600)` | Build a signed link, valid for `expires` seconds. Makes no network request. |

`S3Disk` has no `url`, `exists?` or `list`. For a private bucket, a signed URL *is* the URL. For a public
bucket, build the link from your bucket's public address and the key.

### Signed URLs

A **signed URL** lets a browser fetch one private file for a short time, straight from the bucket,
without your server passing the bytes along and without making the bucket public.

```ruby
# Generate presigned GET or direct-upload PUT URL (valid 15 min)
url = Lyn::Storage.disk(:s3).signed_url("exports/report.pdf", method: "GET", expires: 900)

# Or upload / download directly from Ruby
Lyn::Storage.disk(:s3).put("exports/report.pdf", pdf_bytes, content_type: "application/pdf")
```

A real signed URL (R2 settings from above, fake keys, signed at 09:00 UTC):

```text
https://ACCOUNT_ID.r2.cloudflarestorage.com/my-app/avatars/1-abc.png?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=AKIAEXAMPLE%2F20261216%2Fauto%2Fs3%2Faws4_request&X-Amz-Date=20261216T090000Z&X-Amz-Expires=300&X-Amz-SignedHeaders=host&X-Amz-Signature=85d954cfbf4ba9990acd674da52bcd55f167e4ab5df08294d2fc9c420799e041
```

The query string says who signed it (`X-Amz-Credential`), when (`X-Amz-Date`), for how long
(`X-Amz-Expires=300`, five minutes) and the signature. After five minutes the bucket answers
"expired". Changing any part, like the key, breaks the signature.

`method: "PUT"` creates a link that allows uploading to that key. Note that `call()` sends a `File` as
multipart form data, which S3 would store as-is, form boundaries included, so the upload examples here
send files through your server instead.

### Use case: store avatars on S3/R2 and serve them with signed URLs

Same feature as before, with the files in a private bucket. Register the `:s3` disk as shown above.

```ruby
# ui/api/avatars.lynr
route "/api/users/:id/avatar", method: "POST"
def upload_avatar(id, file)
  user = User.find(id.to_i)
  raise Lyn::RpcError.new("User not found", 404) unless user
  raise Lyn::RpcError.new("Choose a file first", 400) unless file.is_a?(Lyn::Http::UploadedFile)

  file.validate!(max_bytes: 2 * 1024 * 1024, mimes: ["image/png", "image/jpeg", "image/webp"])

  ext = { "image/png" => "png", "image/jpeg" => "jpg", "image/webp" => "webp" }[file.content_type]
  key = "avatars/#{user["id"]}-#{SecureRandom.hex(8)}.#{ext}"

  s3 = Storage.disk(:s3)
  s3.put(key, file.bytes, content_type: file.content_type)
  User.update_by_id(user["id"], avatar_key: key)
  s3.delete(user["avatar_key"]) if user["avatar_key"]

  # A private bucket: hand out a link that works for 10 minutes
  { "ok" => true, "key" => key, "url" => s3.signed_url(key, expires: 600) }
end
```

The differences from the local version:

- `s3.put(key, file.bytes, content_type: ...)`: S3 needs the bytes as a string and the content type.
  (Passing the `UploadedFile` object itself would upload the text of its Ruby `to_s`.)
- The database still stores only the key. Never store a signed URL: it expires.
- The answer contains a fresh signed URL, so the profile page from before works unchanged.

A page that shows the avatar with a fresh signed URL on every render:

```ruby
# ui/pages/avatar.lynr
route "/users/:id/avatar"
def Avatar(id:)
  user = User.find(id.to_i)
  if user.nil? || user["avatar_key"].nil?
    Page.status(404)
    return <p>No avatar yet.</p>
  end

  # Signed while the page renders; the link stops working after 10 minutes
  url = Storage.disk(:s3).signed_url(user["avatar_key"], expires: 600)
  return <img src={url} width="96" height="96" alt={"#{user["name"]}'s avatar"} />
end
```

It renders (against a local test server standing in for the bucket):

```html
<img src="http://127.0.0.1:60014/my-app/avatars/1-f0ff3593472ad571.png?X-Amz-Algorithm=AWS4-HMAC-SHA256&amp;X-Amz-Credential=AK%2F20261216%2Fauto%2Fs3%2Faws4_request&amp;X-Amz-Date=20261216T043137Z&amp;X-Amz-Expires=600&amp;X-Amz-SignedHeaders=host&amp;X-Amz-Signature=953bc0c3769d18021448ea3d8ea379de590283f768d61315c2de46d68b5496ce" width="96" height="96" alt="Ada&#39;s avatar">
```

A new signature means a new URL, so the browser can't reuse its cached copy of the image. To let it,
reuse one signed URL for a while with the [cache](cache.md), keeping the cache TTL shorter than the
link's lifetime:

```ruby
url = Lyn::Cache.remember("signed-url:#{key}", ttl: 540) do
  Lyn::Storage.disk(:s3).signed_url(key, expires: 600)
end
```

And delete from the bucket when the user is deleted:

```ruby
# app/models/user.rb
class User < Lyn::Db::Model
  fillable :name, :email, :avatar_key

  def self.destroy(id)
    user = find(id)
    super
    Lyn::Storage.disk(:s3).delete(user["avatar_key"]) if user && user["avatar_key"]
    true
  end
end
```

## Testing uploads

`Lyn::Testing::AppTester` sends multipart requests without a browser or a running server
(see [testing](studio-lsp-testing.md)):

```ruby
# test/avatar_test.rb
require "minitest/autorun"
require "lyn_rails"

class AvatarTest < Minitest::Test
  APP_DIR = File.expand_path("..", __dir__)
  PNG = "\x89PNG\r\n\x1A\n".b + ("\x00".b * 64)

  def setup
    @app = Lyn::Testing::AppTester.from_config(APP_DIR)
    @app.get("/")                                    # first request loads bootstrap.rb
    @user_id = Lyn::Db.table("users").insert(name: "Test user")
  end

  def teardown
    User.destroy(@user_id)                           # also removes the avatar file
  end

  def test_accepts_a_real_png
    res = @app.post_multipart("/api/users/#{@user_id}/avatar",
      files: { "file" => { filename: "me.png", content_type: "image/png", content: PNG } })

    res.assert_ok
    assert_match %r{\A/uploads/avatars/#{@user_id}-\h{16}\.png\z}, res.json["url"]
    assert Lyn::Storage.disk(:local).exists?(res.json["key"])
  end

  def test_rejects_a_fake_png
    res = @app.post_multipart("/api/users/#{@user_id}/avatar",
      files: { "file" => { filename: "me.png", content_type: "image/png", content: "<?php echo 1; ?>" } })

    res.assert_status(422)
    assert_equal "Avatar content is not image/png", res.json["error"]
  end
end
```

```text
$ ruby test/avatar_test.rb
Run options: --seed 8988

# Running:

..

Finished in 0.084914s, 23.5532 runs/s, 47.1065 assertions/s.

2 runs, 4 assertions, 0 failures, 0 errors, 0 skips
```

This test uses the app's real database and `public/uploads` folder, and cleans up after itself. For a
bigger suite, point `bootstrap.rb` at a separate test database through an environment variable.

## Common mistakes

- **Trusting the file name.** Don't build paths or keys from `file.filename`. Generate the key yourself
  and take the extension from the checked type.
- **Trusting the content type.** `content_type` is whatever the browser (or an attacker's script) sent.
  Use `validate!(mimes: [...])`, which also checks the magic bytes.
- **No size limit.** Without `max_bytes`, one visitor can fill your disk with 10 MiB files.
- **Uploading HTML or SVG into `public/`.** A file served from your domain as `text/html` or
  `image/svg+xml` can run scripts as your site. Only allow the types you need, with your own extensions.
- **Keeping private files in `public/`.** Everything under `public/` is downloadable by anyone who
  guesses the URL. Use a `root` outside `public/`, or a private bucket with signed URLs.
- **Storing signed URLs in the database.** They expire. Store the key and sign when you show it.
- **Passing an `UploadedFile` to `S3Disk#put`.** Pass `file.bytes` and `content_type: file.content_type`.
- **An R2/MinIO endpoint without the bucket name.** The endpoint must end with `/<bucket>`.
- **Forgetting to delete files.** Replacing or deleting a record should delete its old file.
- **No `auth` on upload endpoints.** Check who is uploading and what they may change.

## Next steps

- [Database](database.md): the `users` table, migrations and models used here.
- [Cache](cache.md): cache signed URLs and other expensive answers.
- [Components](components.md): every slot of `call()`.
- [Endpoints](endpoints.md): `route`, parameters and error responses.
- [Auth & middleware](auth-and-middleware.md): protect upload endpoints with `auth` and `rate_limit`.
- [Concepts](concepts.md): the glossary.
