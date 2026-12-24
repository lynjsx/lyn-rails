# frozen_string_literal: true

require_relative "lyn/version"
require_relative "lyn/errors"
require_relative "lyn/source_file"
require_relative "lyn/source_map"
require_relative "lyn/env"
require_relative "lyn/config"
require_relative "lyn/db"
require_relative "lyn/cache"
require_relative "lyn/queue"
require_relative "lyn/schedule"
require_relative "lyn/storage"
require_relative "lyn/mail"
require_relative "lyn/auth"
require_relative "lyn/middleware"
require_relative "lyn/permissions"
require_relative "lyn/admin"
require_relative "lyn/events"
require_relative "lyn/service"
require_relative "lyn/compiler/file_compiler"
require_relative "lyn/runtime/raw_html"
require_relative "lyn/runtime/handler"
require_relative "lyn/runtime/page"
require_relative "lyn/runtime/z_index"
require_relative "lyn/runtime/context_store"
require_relative "lyn/runtime/live_hub"
require_relative "lyn/runtime/component_context"
require_relative "lyn/runtime/browser_runtime"
require_relative "lyn/runtime/server_registry"
require_relative "lyn/runtime/helpers"
require_relative "lyn/project"
require_relative "lyn/http/uploaded_file"
require_relative "lyn/http/request"
require_relative "lyn/http/response"
require_relative "lyn/http/app"
require_relative "lyn/http/dev_server"
require_relative "lyn/studio"
require_relative "lyn/admin_panel"
require_relative "lyn/testing/app_tester"
require_relative "lyn/rails/view_helpers"
require_relative "lyn/rails/controller_concern"
require_relative "lyn/rails/active_record_live"
require_relative "lyn/rails/middleware"
require_relative "lyn/rails/railtie" if defined?(::Rails::Railtie)

module Lyn
  class << self
    def config
      @config ||= Config.new
    end

    def configure
      yield config
      @project = nil
      @app = nil
      config
    end

    def project
      @project ||= Project.new(config)
    end

    def app
      @app ||= Http::App.new(project)
    end

    def reset!
      @config = nil
      @project = nil
      @app = nil
      Config.built = false
      Runtime::LiveHub.reset!
      Runtime::ContextStore.reset_policies!
      Db.reset!
      Cache.reset!
      Queue.reset!
      Schedule.reset!
      Storage.reset!
      Mail.reset!
      Studio::ActivityStore.keep_in(nil)
      Auth.reset!
      Permissions.reset!
      Admin.reset!
      AdminPanel.reset_rate_limits!
      Events.reset!
      Service.reset!
      # Line maps of modules compiled for the project just dropped (each load registers its own again), and this
      # thread's request state, so the next app or test doesn't start with the last one's context or islands
      SourceMap.reset!
      Runtime::ContextStore.reset!
      Runtime::ZIndex.reset!
      Runtime::ComponentContext.reset!
      Runtime::Page.reset!
    end
  end
end
