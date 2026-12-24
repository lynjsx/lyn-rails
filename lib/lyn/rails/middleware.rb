# frozen_string_literal: true

require_relative "../http/app"

module Lyn
  module Rails
    # Rack middleware mounted automatically by Lyn::Rails::Railtie.
    # Intercepts `/_lyn/rpc`, `/_lyn/live`, `/_lyn/assets/*`, and `/_lyn/hmr` and delegates
    # all other paths straight through to the host Rails application.
    class Middleware
      def initialize(app, lyn_app: nil)
        @app = app
        @lyn_app = lyn_app
      end

      def call(env)
        path = env["PATH_INFO"].to_s
        lyn_app = @lyn_app || Lyn.app
        cfg = lyn_app.project.config
        Lyn::Studio::ActivityStore.served(cfg, env) # (this process may send Lyn's mail for a request that is Rails')

        if path == cfg.rpc_path || path == cfg.live_path ||
           path == "/_lyn/hmr" || path.start_with?(cfg.assets_path + "/") ||
           (cfg.studio_enabled? && (path == cfg.studio_path || path.start_with?(cfg.studio_path + "/"))) ||
           (lyn_app.admin_panel && lyn_app.admin_panel.handles?(path))
          # Wire Warden/Devise user automatically if no custom auth_resolver is set
          if cfg.auth_resolver.nil? && env["warden"]
            cfg.auth_resolver = ->(req) { req.env["warden"]&.user }
          end
          return lyn_app.call(env)
        end

        @app.call(env)
      end
    end
  end
end
