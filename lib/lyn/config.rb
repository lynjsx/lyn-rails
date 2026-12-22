# frozen_string_literal: true

require "json"

module Lyn
  class Config
    attr_accessor :root, :sources, :pages_dir, :cache_dir, :navigation,
                  :bootstrap, :public_dir, :rpc_path, :live_path, :assets_path,
                  :hot_reload, :studio, :studio_path, :admin, :admin_path,
                  :csrf_verifier, :auth_resolver, :impersonation_resolver, :rpc_guard,
                  :studio_hosts, :allowed_origins, :trusted_proxies, :max_body_bytes, :login_path,
                  :security_headers, :error_logger, :require_service_signature, :max_json_bytes, :hsts,
                  :migrations_dir, :middleware, :name, :components_dir, :database, :port
    attr_writer :service_secret

    # Peers whose X-Forwarded-For is believed: loopback and private networks (a reverse proxy on the same host or LAN)
    DEFAULT_TRUSTED_PROXIES = %w[127.0.0.0/8 ::1/128 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 fc00::/7].freeze

    DEFAULT_SECURITY_HEADERS = {
      "x-content-type-options" => "nosniff",
      "x-frame-options" => "SAMEORIGIN",
      "referrer-policy" => "strict-origin-when-cross-origin",
      "cross-origin-opener-policy" => "same-origin"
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
      @impersonation_resolver = nil # ->(account) { user }: the user object of an account Studio signs in as
      @rpc_guard = nil
      @studio_hosts = []          # extra Host names Studio answers to, besides localhost / 127.0.0.1 / [::1]
      @allowed_origins = []       # origins (https://app.example.com) allowed to send unsafe cross-site requests
      @trusted_proxies = DEFAULT_TRUSTED_PROXIES.dup
      @max_body_bytes = 10 * 1024 * 1024  # any request body (uploads)
      @max_json_bytes = 1024 * 1024       # JSON bodies and RPC calls
      @hsts = nil                         # e.g. "max-age=31536000; includeSubDomains": sent on HTTPS requests only
      @login_path = nil           # where pages guarded by `auth` send signed-out visitors (401 page when nil)
      @security_headers = DEFAULT_SECURITY_HEADERS.dup
      @error_logger = lambda do |err, req|
        frames = Lyn::SourceMap.app_frames(err).map { |f| "    #{f}" }
        warn(["[lyn-ruby] #{Config.log_safe(req&.method)} #{Config.log_safe(req&.path)}: #{err.class}: " \
              "#{Config.log_message(err.message)}", *frames].join("\n"))
      end
      @service_secret = nil
      @require_service_signature = false
      @migrations_dir = nil       # lyn.json "migrations"; nil: database/migrations (db/migrations in older apps)
      @middleware = [] # names of middleware `lynr serve` installs (lyn.json "middleware"), see Lyn::Middleware
      @name = nil                 # lyn.json "name": the app's name, the Admin Console's title ("<name> Admin")
      @components_dir = nil       # lyn.json "components"; nil: components/ in the first source folder
      @database = nil             # lyn.json "database": the SQLite file used when the bootstrap connects none
      @port = nil                 # lyn.json "port": what `lynr serve` listens on without --port (8080)
    end

    DEFAULT_MIGRATIONS = "database/migrations"
    OLD_MIGRATIONS = "db/migrations"

    # The migrations folder: lyn.json "migrations", else database/migrations. An app made before the standard layout
    # that has db/migrations (and no database/migrations) keeps it, with a notice naming the new folder.
    def migrations_path
      return File.expand_path(@migrations_dir.to_s, @root) if @migrations_dir && !@migrations_dir.to_s.empty?
      standard = File.expand_path(DEFAULT_MIGRATIONS, @root)
      old = File.expand_path(OLD_MIGRATIONS, @root)
      if !File.directory?(standard) && File.directory?(old)
        Config.notice(@root, "the migrations folder is now #{DEFAULT_MIGRATIONS} (still reading #{OLD_MIGRATIONS}; " \
                             "move it, or set \"migrations\": \"#{OLD_MIGRATIONS}\" in lyn.json)")
        return old
      end
      standard
    end

    # Where components go (lynr ui:add, Studio's UI kit and generators): lyn.json "components", else components/ in
    # the first source folder
    def components_path
      return File.expand_path(@components_dir.to_s, @root) if @components_dir && !@components_dir.to_s.empty?
      File.join(source_paths.first || File.expand_path("ui", @root), "components")
    end

    def database_path
      return nil if @database.nil? || @database.to_s.empty?
      File.expand_path(@database.to_s, @root)
    end

    DEFAULT_PORT = 8080

    def serve_port
      @port.to_i.positive? ? @port.to_i : DEFAULT_PORT
    end

    # One line, once per project and message, about an old key or folder that still works
    def self.notice(root, message)
      @notices ||= {}
      key = "#{root}\0#{message}"
      return if @notices[key]
      @notices[key] = true
      warn "[lyn-ruby] lyn.json: #{message}" unless ENV["LYN_QUIET_NOTICES"] == "1"
    end

    # config.service_secret, else LYN_SERVICE_SECRET as it is now: read when used, so a secret that bootstrap.rb
    # loads from .env still counts
    def service_secret
      @service_secret.to_s.empty? ? ENV["LYN_SERVICE_SECRET"] : @service_secret
    end

    # Whether error details may be shown to the client: hot-reload / development only, never in production
    def debug?
      !!@hot_reload && !Lyn::Config.production?
    end

    # Text from a request as one log line may hold it: line breaks and other control characters as \xNN, so a
    # visitor can't start a line that looks like the app's own, or send escape sequences to the terminal that shows
    # the log.
    def self.log_safe(text)
      str = text.to_s.dup.force_encoding(Encoding::UTF_8).scrub("\uFFFD")
      str.gsub(/[\x00-\x1F\x7F\u0080-\u009F\u2028\u2029]/) { |c| c.ord < 256 ? format("\\x%02X", c.ord) : format("\\u%04X", c.ord) }
    end

    # As log_safe, for messages that may rightly have several lines (compile errors): the lines after the first are
    # marked, so none of them can pass for a log entry
    def self.log_message(text)
      text.to_s.dup.force_encoding(Encoding::UTF_8).scrub("\uFFFD").split(/\r?\n/).map { |l| log_safe(l) }.join("\n    | ")
    end

    # LYN_ENV / APP_ENV / RAILS_ENV / RACK_ENV says production
    def self.production?
      %w[LYN_ENV APP_ENV RAILS_ENV RACK_ENV].any? { |k| ENV[k].to_s.downcase == "production" }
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
        cfg.migrations_dir = data["migrations"] if data["migrations"].is_a?(String)
        cfg.middleware = Array(data["middleware"]).map(&:to_s) if data["middleware"]
        cfg.name = data["name"].to_s.strip if data["name"].is_a?(String) && !data["name"].strip.empty?
        cfg.components_dir = data["components"] if data["components"].is_a?(String)
        cfg.database = data["database"] if data["database"].is_a?(String)
        cfg.port = data["port"].to_i if data["port"].is_a?(Integer) || data["port"].to_s.match?(/\A\d+\z/)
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

    # Studio shows paths, routes and ENV and can publish Live events: never in production, whatever is set
    def studio_enabled?
      return false if Lyn::Config.production?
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
