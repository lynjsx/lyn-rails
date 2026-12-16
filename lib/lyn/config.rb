# frozen_string_literal: true

require "json"

module Lyn
  class Config
    attr_accessor :root, :sources, :pages_dir, :cache_dir, :navigation,
                  :bootstrap, :public_dir, :rpc_path, :live_path, :assets_path,
                  :hot_reload, :studio, :studio_path, :admin, :admin_path,
                  :csrf_verifier, :auth_resolver, :rpc_guard,
                  :studio_hosts, :allowed_origins, :trusted_proxies, :max_body_bytes, :login_path,
                  :security_headers, :error_logger, :service_secret, :require_service_signature

    # Peers whose X-Forwarded-For is believed: loopback and private networks (a reverse proxy on the same host or LAN)
    DEFAULT_TRUSTED_PROXIES = %w[127.0.0.0/8 ::1/128 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 fc00::/7].freeze

    DEFAULT_SECURITY_HEADERS = {
      "x-content-type-options" => "nosniff",
      "x-frame-options" => "SAMEORIGIN",
      "referrer-policy" => "strict-origin-when-cross-origin"
    }.freeze

    def initialize(root: Dir.pwd)
      @root = File.expand_path(root)
      @sources = ["ui"]
      @pages_dir = "ui/pages"
      @cache_dir = ".lyn-cache"
      @navigation = "spa"
      @bootstrap = nil
      @public_dir = "public"
      @rpc_path = "/_lyn/rpc"
      @live_path = "/_lyn/live"
      @assets_path = "/_lyn/assets"
      @hot_reload = false
      @studio = nil
      @studio_path = "/_lyn/studio"
      @admin = nil
      @admin_path = "/_lyn/admin"
      @csrf_verifier = nil
      @auth_resolver = nil
      @rpc_guard = nil
      @studio_hosts = []          # extra Host names Studio answers to, besides localhost / 127.0.0.1 / [::1]
      @allowed_origins = []       # origins (https://app.example.com) allowed to send unsafe cross-site requests
      @trusted_proxies = DEFAULT_TRUSTED_PROXIES.dup
      @max_body_bytes = 16 * 1024 * 1024
      @login_path = nil           # where pages guarded by `auth` send signed-out visitors (401 page when nil)
      @security_headers = DEFAULT_SECURITY_HEADERS.dup
      @error_logger = lambda do |err, req|
        frames = Lyn::SourceMap.app_frames(err).map { |f| "    #{f}" }
        warn(["[lyn-rails] #{req&.method} #{req&.path}: #{err.class}: #{err.message}", *frames].join("\n"))
      end
      @service_secret = ENV["LYN_SERVICE_SECRET"]
      @require_service_signature = false
    end

    # Whether error details may be shown to the client (hot-reload / development only).
    def debug?
      !!@hot_reload
    end

    def self.load_file(path)
      abs = File.expand_path(path)
      dir = File.directory?(abs) ? abs : File.dirname(abs)
      cfg_file = File.directory?(abs) ? File.join(abs, "lyn.json") : abs
      cfg = new(root: dir)
      if File.file?(cfg_file)
        data = JSON.parse(File.read(cfg_file, encoding: "UTF-8"))
        if data["sources"].is_a?(Array)
          cfg.sources = data["sources"]
        elsif data["sources"].is_a?(Hash)
          cfg.sources = data["sources"].keys
        end
        cfg.pages_dir = data["pages"] if data.key?("pages")
        cfg.cache_dir = data["cache"] if data["cache"]
        cfg.navigation = data["navigation"].to_s if data["navigation"]
        cfg.bootstrap = data["bootstrap"] if data["bootstrap"]
        cfg.public_dir = data["public"] if data["public"]
      end
      cfg
    end

    def source_paths
      @sources.map { |s| File.expand_path(s, @root) }
    end

    def pages_path
      return nil if @pages_dir == false || @pages_dir.nil?
      File.expand_path(@pages_dir.to_s, @root)
    end

    def cache_path
      File.expand_path(@cache_dir, @root)
    end

    def public_path
      File.expand_path(@public_dir, @root)
    end

    def studio_enabled?
      @studio.nil? ? !!@hot_reload : !!@studio
    end

    def admin_enabled?
      @admin.nil? ? !!@hot_reload : !!@admin
    end

    def bootstrap_path
      return nil unless @bootstrap
      File.expand_path(@bootstrap, @root)
    end
  end
end
