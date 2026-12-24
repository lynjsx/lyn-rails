# frozen_string_literal: true

require "json"
require_relative "source_file"
require_relative "env"

module Lyn
  class Config
    attr_accessor :root, :sources, :pages_dir, :cache_dir, :navigation,
                  :bootstrap, :public_dir, :rpc_path, :live_path, :assets_path,
                  :hot_reload, :studio, :studio_path, :admin, :admin_path,
                  :csrf_verifier, :auth_resolver, :impersonation_resolver, :rpc_guard,
                  :studio_hosts, :allowed_origins, :trusted_proxies, :max_body_bytes, :login_path,
                  :security_headers, :error_logger, :require_service_signature, :max_json_bytes, :hsts,
                  :migrations_dir, :middleware, :name, :components_dir, :extension, :database, :port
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
      @extension = SourceFile::EXTENSIONS.first # lyn.json "extension": what the generators name source files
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
      if File.directory?(standard) && Dir.glob("*.{rb,sql}", base: old).any?
        Config.notice(@root, "migrations are read from #{DEFAULT_MIGRATIONS}: the ones still in #{OLD_MIGRATIONS} are not. Move them")
      end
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
      # ("sqlite:database/app.sqlite", as other ports write it, is the file, not a new one of that name)
      File.expand_path(@database.to_s.sub(%r{\Asqlite:(?://(?=/))?}i, ""), @root)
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

    # config.service_secret, else LYN_SERVICE_SECRET as it is now: read when used, so a secret that the bootstrap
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

    # Where a page guarded by `auth` sends a signed-out visitor: login_path, else the page at /login (or at
    # Lyn::Auth.login_redirect) when the app has one. nil: a 401 page. pages: the addresses of the app's pages
    def sign_in_path(pages)
      return @login_path if @login_path
      path = Auth.login_redirect
      path if pages.include?(path)
    end

    # The <title> of a page that sets none: lyn.json "name", or .env's APP_NAME, or the folder's name
    def title
      [@name, Env.get("APP_NAME"), File.basename(@root)].map { |t| t.to_s.dup.force_encoding(Encoding::UTF_8).scrub.strip }.find { |t| !t.empty? && t != "/" } || "Lyn Ruby"
    end

    STAGE_KEYS = %w[LYN_ENV APP_ENV RAILS_ENV RACK_ENV].freeze
    DEVELOPMENT = %w[development dev local test testing].freeze

    # Whether LYN_ENV, APP_ENV, RAILS_ENV or RACK_ENV says that this isn't a developer's computer: production, prod, and
    # every name that isn't known (staging, preview, a typing mistake), as nobody but the developer may have Studio and
    # error details. So the environments a Rails app adds count as production too. Nothing set: development, but for an app
    # that `lynr build` compiled for a server (RACK_ENV=development is no word on that: Puma and rackup set it themselves).
    def self.production?
      return true if Env.unreadable? || (@built && %w[LYN_ENV APP_ENV RAILS_ENV].all? { |key| ENV[key].to_s.strip.empty? })
      STAGE_KEYS.any? do |key|
        stage = ENV[key].to_s.dup.force_encoding(Encoding::UTF_8).scrub.strip
        next false if stage.empty? || DEVELOPMENT.include?(stage.downcase)
        unknown_stage(key, stage) unless %w[production prod].include?(stage.downcase)
        true
      end
    end

    class << self
      # Whether the app was compiled by `lynr build`, and runs on a server (Project says so)
      attr_writer :built

      # True while `lynr serve` runs the app: it is developed there, also after a build
      attr_accessor :serving
    end

    def self.unknown_stage(key, stage)
      report("#{key}=#{log_safe(stage)[0, 60]} counts as production. Where you develop, write local, development or test")
    end
    private_class_method :unknown_stage

    # Reads lyn.json (docs/project-structure.md). path: the file, or its folder. A key with a wrong value is named once
    # and its default used, and the other keys still count (`lynr check` fails until it is right). Three stop the app,
    # with a ConfigError: "sources", without which there is no app, and "bootstrap" and "middleware", without which it
    # would run without its sign-in and access rules. Unknown keys are ignored.
    def self.load_file(path)
      abs = File.expand_path(path)
      dir = File.directory?(abs) ? abs : File.dirname(abs)
      cfg_file = File.directory?(abs) ? File.join(abs, "lyn.json") : abs
      cfg = new(root: dir)
      unless File.file?(cfg_file)
        cfg.rails_folders! if rails?(dir)
        return cfg
      end

      cfg.send(:read_keys, parse_file(cfg_file), cfg_file)
      cfg.problems.each { |problem| report("#{cfg_file}: #{problem} (the default is used)") }
      cfg
    end

    def self.rails?(dir)
      File.file?(File.join(dir, "config/application.rb"))
    end

    # The app that a folder is in: the nearest folder with a lyn.json, there or above; else the folder itself, when it has
    # source files where an app without a lyn.json has them; else the Rails app it is in. nil: there is none.
    def self.find_root(dir)
      above = [File.expand_path(dir)]
      above << File.dirname(above.last) until above.last == File.dirname(above.last)
      above.find { |d| File.file?(File.join(d, "lyn.json")) } ||
        above.first(1).find { |d| !rails?(d) && SourceFile.in(File.join(d, "ui")).any? } || above.find { |d| rails?(d) }
    end

    # Where Lyn's files are in a Rails app without a lyn.json
    def rails_folders!
      @sources = %w[app/views/lyn app/components]
      @pages_dir = "app/views/lyn/pages"
      @cache_dir = "tmp/cache/lyn"
    end

    def self.parse_file(file)
      # (some Windows editors start a file with a byte order mark)
      data = JSON.parse(File.binread(file).force_encoding(Encoding::UTF_8).delete_prefix("\uFEFF"))
      return data if data.is_a?(Hash)
      raise ConfigError, "#{file} must be a JSON object, like {\"name\": \"My App\", \"sources\": [\"ui\"]}"
    rescue JSON::ParserError, EncodingError => e
      raise ConfigError, "#{file} is not valid JSON: #{log_safe(e.message)[0, 300]}"
    end
    private_class_method :parse_file

    # Prints a message about lyn.json once per process
    def self.report(message)
      @reported ||= {}
      return if @reported[message]
      @reported[message] = true
      warn "[lyn-ruby] #{message}"
    end

    # What is wrong in lyn.json, by key ("\"port\" is a port number (1-65535)")
    def problems
      @problems ||= []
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

    private

    def read_keys(data, file)
      path = ->(v) { v.is_a?(String) && !v.strip.empty? && !v.include?("\0") }
      paths = ->(v) { v.is_a?(Array) && v.all?(&path) }
      text = ->(v) { v.is_a?(String) && !v.strip.empty? }
      must = ->(key, ok, what) { ok || raise(ConfigError, "#{file}: \"#{key}\" is #{what}") }

      sources = data["sources"]
      sources = sources.keys if sources.is_a?(Hash) # ({"ui": "App\\Ui"}, as ports with namespaces write it)
      must.call("sources", sources.nil? || paths.call(sources), 'a list of folders, such as ["ui"]')
      @sources = sources if sources
      if data["bootstrap"]
        must.call("bootstrap", path.call(data["bootstrap"]), "the path of a Ruby file")
        @bootstrap = data["bootstrap"]
      end
      if data["middleware"]
        names = data["middleware"].is_a?(String) ? [data["middleware"]] : data["middleware"]
        must.call("middleware", names.is_a?(Array) && names.all?(&text), "a list of middleware names")
        @middleware = names
      end

      @pages_dir = nil if data.key?("pages") && data["pages"].nil?
      read(data, "pages", "a folder's path, or false for none", ->(v) { v == false || path.call(v) }) { |v| @pages_dir = v }
      read(data, "navigation", '"spa" or "mpa"', text) { |v| @navigation = v } # (any other word means "mpa" too)
      read(data, "name", "the app's name, a text", text) { |v| @name = v.strip }
      read(data, "cache", "a folder's path", path) { |v| @cache_dir = v }
      read(data, "public", "a folder's path", path) { |v| @public_dir = v }
      read(data, "components", "a folder's path", path) { |v| @components_dir = v }
      read(data, "extension", SourceFile::EXTENSIONS.map { |e| "\"#{e}\"" }.join(" or "), ->(v) { SourceFile::EXTENSIONS.include?(v) }) { |v| @extension = v }
      read(data, "migrations", "a folder's path", path) { |v| @migrations_dir = v }
      read(data, "database", "the path of an SQLite file", path) { |v| @database = v }
      port = ->(v) { (v.is_a?(Integer) || (v.is_a?(String) && v.match?(/\A\d{1,5}\z/))) && v.to_i.between?(1, 65_535) }
      read(data, "port", "a port number (1-65535)", port) { |v| @port = v.to_i }
    end

    def read(data, key, what, valid)
      value = data[key]
      return if value.nil?
      return yield(value) if valid.call(value)
      problems << "\"#{key}\" is #{what}"
    end
  end
end
