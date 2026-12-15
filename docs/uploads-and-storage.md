# File Uploads, Local Disk & S3/R2 Storage

## 6-Slot `call()` Uploads with Live 0–100% Progress

When you bind the 6th slot of `call()`, Lyn's browser runtime automatically switches to `XMLHttpRequest` to stream real upload progress (`0` → `100`):

```ruby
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
    </div>
  )
end
```

## Handling Multipart Uploads on the Server

```ruby
route "/api/upload", methods: ["POST"]
def handle_upload(req)
  file = req.file("file")
  return Lyn::Http::Response.json({ error: "No file uploaded" }, status: 400) unless file

  key = "avatars/#{Time.now.to_i}-#{file.filename}"
  Lyn::Storage.disk(:local).put(key, file.bytes)
  { ok: true, key: key, url: Lyn::Storage.disk(:local).url(key), size: file.size }
end
```

## Local Disk Storage (`Lyn::Storage::LocalDisk`)

Path-traversal protected local disk driver:

```ruby
Lyn::Storage.register(:local, Lyn::Storage::LocalDisk.new(
  root:          File.expand_path("public/uploads", __dir__),
  public_prefix: "/uploads"
))

disk = Lyn::Storage.disk(:local)
disk.put("reports/q1.csv", "id,total\n1,99\n")
disk.exists?("reports/q1.csv")  # => true
disk.get("reports/q1.csv")      # => "id,total\n1,99\n"
disk.list("reports")            # => ["reports/q1.csv"]
disk.delete("reports/q1.csv")
```

## Zero-Dep AWS S3 / Cloudflare R2 / MinIO (`S3Disk`)

Signed with pure-Ruby stdlib **AWS Signature V4** (`OpenSSL::HMAC` + `Digest::SHA256` + `Net::HTTP` — zero `aws-sdk` gems!):

```ruby
Lyn::Storage.register(:s3, Lyn::Storage::S3Disk.new(
  bucket:     Lyn::Env.require!("S3_BUCKET"),
  region:     Lyn::Env.get("S3_REGION", "auto"),
  endpoint:   Lyn::Env.get("S3_ENDPOINT"), # e.g. https://<acct>.r2.cloudflarestorage.com
  access_key: Lyn::Env.require!("S3_ACCESS_KEY"),
  secret_key: Lyn::Env.require!("S3_SECRET_KEY")
))

# Generate presigned GET or direct-upload PUT URL (valid 15 min)
url = Lyn::Storage.disk(:s3).signed_url("exports/report.pdf", method: "GET", expires: 900)

# Or upload / download directly from Ruby
Lyn::Storage.disk(:s3).put("exports/report.pdf", pdf_bytes, content_type: "application/pdf")
```
