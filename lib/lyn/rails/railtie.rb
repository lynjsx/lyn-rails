# frozen_string_literal: true

require_relative "view_helpers"
require_relative "controller_concern"
require_relative "active_record_live"
require_relative "middleware"

module Lyn
  module Rails
    if defined?(::Rails::Railtie)
      class Railtie < ::Rails::Railtie
        initializer "lyn_rails.configure" do |app|
          Lyn.configure do |cfg|
            cfg.root = ::Rails.root.to_s
            lyn_json = File.join(cfg.root, "lyn.json")
            if File.file?(lyn_json)
              loaded = Lyn::Config.load_file(lyn_json)
              cfg.sources = loaded.sources
              cfg.pages_dir = loaded.pages_dir
              cfg.cache_dir = loaded.cache_dir
              cfg.navigation = loaded.navigation
              cfg.bootstrap = loaded.bootstrap
              cfg.middleware = loaded.middleware
            else
              cfg.sources = %w[app/views/lyn app/components]
              cfg.pages_dir = "app/views/lyn/pages"
              cfg.cache_dir = "tmp/cache/lyn"
            end
            cfg.hot_reload = ::Rails.env.development?
          end

          app.middleware.use Lyn::Rails::Middleware
        end

        initializer "lyn_rails.view_helpers" do
          ActiveSupport.on_load(:action_view) do
            include Lyn::Rails::ViewHelpers
          end
          ActiveSupport.on_load(:action_controller) do
            include Lyn::Rails::ControllerConcern
          end
        end
      end
    end
  end
end
