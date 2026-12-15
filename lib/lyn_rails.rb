# frozen_string_literal: true

require_relative "lyn/version"
require_relative "lyn/errors"
require_relative "lyn/config"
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
      Runtime::LiveHub.reset!
      Runtime::ContextStore.reset_policies!
    end
  end
end
