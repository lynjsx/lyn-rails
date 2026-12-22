# frozen_string_literal: true

require "json"
require "cgi"
require_relative "http/response"
require_relative "version"

module Lyn
  # What Studio's and the Admin Console's pages show that differs between Lyn ports: the framework's name, language
  # and file extension, the sections this port has, and the texts and code samples in Ruby. The pages themselves
  # (lib/lyn/ui/*) are the same files in every Lyn port, byte for byte; see lyn-php's docs/studio-api.md.
  #
  # Texts are trusted HTML written here (never user data): the pages put them in as they are.
  module PortInfo
    UI_DIR = File.expand_path("ui", __dir__)

    # Every Studio section (tab.section); the page hides the ones a port leaves out
    STUDIO_FEATURES = %w[
      overview.summary overview.env overview.cache
      routes.pages routes.endpoints routes.rpc routes.services routes.playground
      graph
      auth.impersonation auth.matrix auth.global auth.builtin
      db.tables db.sql db.migrations db.queue
      ui.catalog ui.remote ui.crud ui.export ui.install
      profiler
      diagnostics
    ].freeze

    # Every Admin Console feature; the page hides the tabs of the ones a port leaves out
    ADMIN_FEATURES = %w[groups login devLogin rbac rbac.inspect docs csv.import csv.export].freeze

    COMPONENTS_REPO = "lynjsx/ruby-components"

    class << self
      def framework
        {
          "name" => "Lyn Ruby",
          "id" => "lyn-ruby",
          "lang" => "ruby",
          "version" => Lyn::VERSION,
          "fileExt" => ".lynr",
          "runtime" => "Ruby",
          "runtimeVersion" => RUBY_VERSION,
          "componentsRepo" => COMPONENTS_REPO,
          "keywords" => %w[def end do elsif unless until module require nil self yield lambda attr_reader puts
                           gem bundle rake lynr]
        }
      end

      # One of the shared files, as it is
      def ui_file(name)
        File.read(File.join(UI_DIR, name), mode: "rb").force_encoding(Encoding::UTF_8)
      end

      # Fills the placeholders of a shared file in one pass: each placeholder is replaced where it is met, so a value
      # that happens to contain another placeholder's name is left as it is. Nothing else changes.
      def fill(template, values)
        return template.dup if values.empty?
        pattern = Regexp.union(values.keys.sort_by { |k| -k.length })
        template.gsub(pattern) { |key| values.fetch(key) }
      end

      # A value as JSON that is safe inside <script>: < > & ' " as \u escapes, / left as it is
      def script_json(value)
        # Only strings hold these characters; a " inside one (JSON's \") becomes \u0022 too, while the quotes that
        # delimit strings stay. (generate_json: bytes that aren't UTF-8 must not leave the page's script without a value)
        Http::Response.generate_json(value).gsub(/\\.|[<>&']/m) do |m|
          case m
          when '\\"' then "\\u0022"
          when "<", ">", "&", "'" then format("\\u%04X", m.ord)
          else m
          end
        end
      end

      def html_escape(text)
        CGI.escapeHTML(text.to_s.dup.force_encoding(Encoding::UTF_8).scrub)
      end
    end

    # ---------------------------------------------------------------------------------------------------------------
    # Studio: hints and samples in Ruby (lyn-php: PortInfo::studioText). HTML, except rpcPlaceholder and
    # bundlePlaceholder, which the page escapes.

    class << self
      def studio_text
        {
          "envEmpty" => "No .env variables loaded via <code>Lyn::Env.load</code>",
          "cacheEmpty" => "Nothing is cached. Keep a slow result with " \
                          "<code>Lyn::Cache.remember(key, ttl: seconds) { ... }</code>.",
          "servicesEmpty" => "No remote microservices registered. Call " \
                             "<code>Lyn::Service.register(\"billing\", \"http://...\")</code> in <code>app/boot.rb</code> " \
                             "and mark functions with <code>service \"billing\"</code>.",
          "rpcPlaceholder" => "Server function name (e.g. save_task)",
          "middlewareEmpty" => "No global middleware: add it with <code>app.use { |req, next_fn| ... }</code> or " \
                               "lyn.json <code>\"middleware\"</code> and <code>Lyn::Middleware.define</code>.",
          "accountsEmpty" => "No accounts discovered. Connect a database with a <code>users</code> table, or configure " \
                             "<code>Lyn::Auth.configure(users_provider: -&gt;(limit) { [...] })</code>.",
          "dbNotConnected" => "No database connected. Set <code>\"database\"</code> in lyn.json, or call " \
                              "<code>Lyn::Db.connect(File.expand_path(\"../database/app.sqlite\", __dir__))</code> in " \
                              "<code>app/boot.rb</code>.",
          "queueEmpty" => "No active or delayed jobs in queue. Dispatch jobs with " \
                          "<code>Lyn::Queue.dispatch(\"job_name\", { ... })</code>.",
          "queueProgressEmpty" => "No tracked progress yet. Call <code>job.progress(pct, msg)</code> inside a " \
                                  "<code>Lyn::Queue.define</code> handler.",
          "crudAuthLabel" => "Protect with <code>auth</code>",
          "bundlePlaceholder" => '{"schema":"lyn-ui/v1","name":"MyCard","source":"def MyCard(title: \"\")\n  ..."}'
        }
      end
    end

    # ---------------------------------------------------------------------------------------------------------------
    # Admin Console: texts and the Docs tab (lyn-php: PortInfo::adminText, PortInfo::adminDocs)

    ADMIN_DOCS_FILE = File.expand_path("admin-docs.json", __dir__)

    class << self
      # Hints and samples of the Admin Console in Ruby. HTML, except emptyCode and groupSnippet (plain text)
      def admin_text
        {
          "emptyTitle" => "Quickstart — Annotate Endpoints &amp; RPCs with admin(...)",
          "emptyIntro" => "No admin endpoints or RPCs were discovered yet. Add <code>admin(...)</code> above any " \
                          "<code>route</code> endpoint, RPC server function, or plain <code>.lynr</code> function " \
                          "(or create routes under <code>/api/admin/*</code>):",
          "emptyCode" => <<~'RUBY'.chomp,
            admin group: "Users", type: Lyn::Admin::TABLE, title: "All Users"
            route "/api/admin/users"
            def list_admin_users(search = "")
              { "items" => [] }
            end

            admin group: "Users", type: Lyn::Admin::IMPORT, title: "Import Users CSV", columns: %w[name email role]
            route "/api/admin/users/import", method: "POST"
            def import_admin_users(file, dry_run = false)
              { "dryRun" => dry_run, "imported" => 0 }
            end
          RUBY
          "discoveryAttribute" => "admin(...)",
          "discoveryRegistered" => "Lyn::Admin.register()",
          # {name} raw; {nameJson}, {iconJson}, {descriptionJson} as JSON strings; {order}, {nextOrder} numbers;
          # {slug} the group's slug and {slugIdent} the slug with non-alphanumerics as _
          "groupSnippet" => <<~'RUBY'.chomp,
            # app/boot.rb — Tab configuration for "{name}"
            Lyn::Admin.group({nameJson}, icon: {iconJson}, order: {order}, description: {descriptionJson})

            # Add another endpoint or admin-only RPC to this tab:
            admin group: {nameJson}, type: Lyn::Admin::TABLE, title: "New Panel", order: {nextOrder}
            route "/api/admin/{slug}/example"
            def example_{slugIdent}
              { "items" => [] }
            end
          RUBY
          "permissionAttr" => "permission(...)",
          "rbacDbWarn" => "<strong>Database not connected:</strong> Discovered Permission Objects from <code>.lynr</code> " \
                          "files are shown read-only. Connect a database via <code>Lyn::Db.connect</code> in " \
                          "<code>app/boot.rb</code> to create Roles and User Groups.",
          "rbacNoPermissions" => "No permission objects match. Add <code>&lt;div permission=\"key\"&gt;</code> or " \
                                 "<code>is_allowed(\"key\")</code> in a <code>.lynr</code> component, or define a custom " \
                                 "permission object in the Permission Objects tab."
        }
      end

      # The Admin Console's Docs tab: {"sections" => [{id, label, icon, keywords, html}]}, html with the tokens of
      # docs/studio-api.md ({{icon:name:size}}, {{copy}}, {{prefix}}, ...)
      def admin_docs
        docs = JSON.parse(File.read(ADMIN_DOCS_FILE, encoding: "UTF-8"))
        docs.is_a?(Hash) && docs["sections"].is_a?(Array) ? docs : { "sections" => [] }
      rescue Errno::ENOENT, JSON::ParserError
        { "sections" => [] }
      end
    end
  end
end
