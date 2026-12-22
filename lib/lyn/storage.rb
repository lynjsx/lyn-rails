# frozen_string_literal: true

require "fileutils"
require "openssl"
require "digest"
require "net/http"
require "uri"
require "cgi"
require "securerandom"

module Lyn
  # Zero-dependency File Storage: LocalDisk + AWS S3 / Cloudflare R2 / MinIO SigV4 S3Disk.
  module Storage
    class LocalDisk
      attr_reader :root, :public_prefix

      def initialize(root:, public_prefix: "/uploads")
        @root = File.expand_path(root.to_s)
        @public_prefix = public_prefix.to_s.chomp("/")
        FileUtils.mkdir_p(@root)
      end

      def put(key, content)
        path = safe_path(key)
        FileUtils.mkdir_p(File.dirname(path))
        bytes = content.respond_to?(:bytes) && !content.is_a?(String) ? content.bytes : content.to_s
        File.binwrite(path, bytes)
        key.to_s
      end

      def get(key)
        path = safe_path(key)
        File.file?(path) ? File.binread(path) : nil
      end

      def exists?(key)
        File.file?(safe_path(key))
      end

      def delete(key)
        path = safe_path(key)
        File.delete(path) if File.file?(path)
        true
      end

      def list(prefix = "")
        base = safe_path(prefix)
        return [] unless File.directory?(base)
        Dir.glob("**/*", base: base).map { |f| File.join(base, f) }.select { |p| File.file?(p) }.map do |p|
          p.delete_prefix("#{@root}/")
        end.sort
      end

      def url(key)
        "#{@public_prefix}/#{key.to_s.sub(%r{\A/+}, '')}"
      end

      # The disk's name in signed URLs (Storage.register sets it)
      attr_accessor :name

      # A link that serves the file for `expires` seconds, then answers 403: for files that aren't public.
      # Served by the app at /_lyn/files/<disk>/<key>?expires=..&sig=.. (HMAC-SHA256 with the app secret).
      def signed_url(key, expires: 3600, now: Time.now.to_i)
        clean = key.to_s.sub(%r{\A/+}, "")
        safe_path(clean)
        until_t = now.to_i + expires.to_i
        disk = (@name || "local").to_s
        "#{Storage::FILES_PATH}/#{disk}/#{clean.split('/').map { |s| CGI.escape(s).gsub('+', '%20') }.join('/')}" \
          "?expires=#{until_t}&sig=#{Storage.sign(disk, clean, until_t)}"
      end
      alias temporary_url signed_url

      # The absolute path of a stored file (for serving), or nil
      def path_of(key)
        path = safe_path(key)
        File.file?(path) ? path : nil
      rescue ArgumentError
        nil
      end

      private

      def safe_path(key)
        clean = key.to_s.gsub("\\", "/").sub(%r{\A/+}, "")
        raise ArgumentError, "Path traversal not allowed" if clean.split("/").include?("..")
        raise ArgumentError, "Storage key contains a NUL byte" if clean.include?("\0")
        full = File.expand_path(File.join(@root, clean))
        raise ArgumentError, "Path escapes storage root" unless full == @root || full.start_with?("#{@root}/")
        # A symlink inside the root (made by someone else, or an old deploy) must not lead out of it: the deepest
        # part of the path that exists has to resolve inside the root too
        existing = full
        # (File.exist? says no for a symlink whose target isn't there yet, but writing to it would create the target)
        existing = File.dirname(existing) until File.exist?(existing) || File.symlink?(existing) || existing == @root
        real_root = File.realpath(@root)
        real = begin
          File.realpath(existing)
        rescue SystemCallError
          raise ArgumentError, "Path escapes storage root through a symlink"
        end
        unless real == real_root || real.start_with?("#{real_root}/")
          raise ArgumentError, "Path escapes storage root through a symlink"
        end
        full
      end
    end

    # Pure-Ruby AWS Signature V4 S3 / Cloudflare R2 / MinIO client (zero aws-sdk gem required).
    class S3Disk
      attr_reader :bucket, :region, :endpoint

      def initialize(bucket:, access_key:, secret_key:, region: "auto", endpoint: nil, timeout: 30)
        @timeout = timeout
        @bucket = bucket.to_s
        @access_key = access_key.to_s
        @secret_key = secret_key.to_s
        @region = region.to_s
        @endpoint = (endpoint || "https://#{@bucket}.s3.#{@region}.amazonaws.com").to_s.chomp("/")
      end

      def signed_url(key, method: "GET", expires: 3600, now: Time.now.utc)
        amz_date = now.strftime("%Y%m%dT%H%M%SZ")
        date_stamp = now.strftime("%Y%m%d")
        scope = "#{date_stamp}/#{@region}/s3/aws4_request"
        uri = URI.parse("#{@endpoint}/#{encode_key(key)}")
        host = uri.port == uri.default_port ? uri.host : "#{uri.host}:#{uri.port}"

        query = {
          "X-Amz-Algorithm" => "AWS4-HMAC-SHA256",
          "X-Amz-Credential" => "#{@access_key}/#{scope}",
          "X-Amz-Date" => amz_date,
          "X-Amz-Expires" => expires.to_i.to_s,
          "X-Amz-SignedHeaders" => "host"
        }
        canonical_qs = query.keys.sort.map { |k| "#{uri_encode(k)}=#{uri_encode(query[k])}" }.join("&")
        canonical_req = [method.upcase, uri.path, canonical_qs, "host:#{host}\n", "host", "UNSIGNED-PAYLOAD"].join("\n")
        string_to_sign = ["AWS4-HMAC-SHA256", amz_date, scope, Digest::SHA256.hexdigest(canonical_req)].join("\n")
        sig = OpenSSL::HMAC.hexdigest("SHA256", signing_key(date_stamp), string_to_sign)

        "#{uri}?#{canonical_qs}&X-Amz-Signature=#{sig}"
      end

      def put(key, content, content_type: "application/octet-stream")
        bytes = content.to_s
        url = signed_url(key, method: "PUT", expires: 300)
        uri = URI.parse(url)
        req = Net::HTTP::Put.new(uri)
        req["Content-Type"] = content_type
        req.body = bytes
        res = http(uri) { |h| h.request(req) }
        raise "S3 PUT failed (HTTP #{res.code}): #{res.body}" unless res.is_a?(Net::HTTPSuccess)
        key.to_s
      end

      def get(key)
        uri = URI.parse(signed_url(key, method: "GET", expires: 300))
        res = http(uri) { |h| h.get(uri) }
        return nil if res.code.to_i == 404
        raise "S3 GET failed (HTTP #{res.code})" unless res.is_a?(Net::HTTPSuccess)
        res.body
      end

      def delete(key)
        uri = URI.parse(signed_url(key, method: "DELETE", expires: 300))
        req = Net::HTTP::Delete.new(uri)
        res = http(uri) { |h| h.request(req) }
        res.is_a?(Net::HTTPSuccess) || res.code.to_i == 404
      end

      private

      def signing_key(date_stamp)
        k_date = OpenSSL::HMAC.digest("SHA256", "AWS4#{@secret_key}", date_stamp)
        k_region = OpenSSL::HMAC.digest("SHA256", k_date, @region)
        k_service = OpenSSL::HMAC.digest("SHA256", k_region, "s3")
        OpenSSL::HMAC.digest("SHA256", k_service, "aws4_request")
      end

      # Each segment percent-encoded (so ? and # stay in the key), and no "." or ".." segment: S3-compatible
      # servers with path-style URLs (MinIO) would resolve them into another bucket
      def encode_key(key)
        segs = key.to_s.sub(%r{\A/+}, "").split("/")
        raise ArgumentError, "Storage key may not contain . or .. segments" if segs.any? { |seg| seg == "." || seg == ".." }
        segs.map { |seg| uri_encode(seg) }.join("/")
      end

      def http(uri, &block)
        Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: @timeout,
                                            read_timeout: @timeout, write_timeout: @timeout, &block)
      end

      def uri_encode(str)
        CGI.escape(str.to_s).gsub("+", "%20").gsub("%7E", "~")
      end
    end

    FILES_PATH = "/_lyn/files"

    class << self
      def disks
        @disks ||= {}
      end

      def register(name, disk)
        disk.name = name.to_s if disk.respond_to?(:name=)
        disks[name.to_sym] = disk
      end

      # Stores an upload (or bytes) under "<dir>/<random>.<ext>" and returns the key. An upload's extension comes
      # from its content (Http::UploadedFile#safe_extension), never its file name.
      def store(file, dir: "uploads", disk: :local, extension: nil)
        target = disk.is_a?(Symbol) || disk.is_a?(String) ? self.disk(disk) : disk
        return file.store(target, dir) if file.respond_to?(:store) && extension.nil?
        ext = (extension || "bin").to_s.downcase.gsub(/[^a-z0-9]/, "")[0, 10]
        key = "#{dir.to_s.chomp('/')}/#{SecureRandom.hex(16)}.#{ext.empty? ? 'bin' : ext}".delete_prefix("/")
        target.put(key, file.respond_to?(:read) ? file.read : file.to_s)
        key
      end

      # A link to a stored file that stops working after `expires` seconds (S3: a presigned URL)
      def temporary_url(key, disk: :local, expires: 3600)
        d = self.disk(disk)
        d.respond_to?(:signed_url) ? d.signed_url(key, expires: expires) : d.url(key)
      end

      def sign(disk, key, until_t)
        OpenSSL::HMAC.hexdigest("SHA256", Lyn::Auth.secret, "lyn-file\0#{disk}\0#{key}\0#{until_t}")
      end

      # The file a signed URL names, or nil (wrong signature, expired, unknown disk, missing file)
      def resolve_signed(path, query, now: Time.now.to_i)
        rest = path.delete_prefix("#{FILES_PATH}/")
        disk_name, key = rest.split("/", 2)
        return nil if disk_name.to_s.empty? || key.to_s.empty?
        key = key.split("/").map { |s| URI.decode_www_form_component(s) }.join("/")
        until_t = query["expires"].to_s
        sig = query["sig"].to_s
        return nil unless until_t.match?(/\A\d{1,12}\z/) && until_t.to_i >= now
        return nil unless Lyn::Auth.secure_compare(sign(disk_name, key, until_t.to_i), sig)
        disk = disks[disk_name.to_sym]
        disk.respond_to?(:path_of) ? disk.path_of(key) : nil
      rescue ArgumentError
        nil
      end

      def disk(name = :local)
        disks[name.to_sym] || raise(KeyError, "Storage disk :#{name} not registered")
      end

      def reset!
        @disks = {}
      end
    end
  end
end
