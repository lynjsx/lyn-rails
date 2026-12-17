# frozen_string_literal: true

require_relative "../runtime/component_context"
require_relative "../runtime/browser_runtime"
require_relative "../runtime/context_store"
require_relative "controller_concern"

module Lyn
  module Rails
    # ActionView helpers for embedding .lynr components directly inside Rails ERB / Haml / Slim views:
    #
    #   <%= lyn("Counter", initial: 5) %>
    #   <%= lyn_scripts %>
    module ViewHelpers
      def lyn(component_name, **props)
        project = Lyn.project
        ensure_lyn_request_context!(project)
        html = UserLookup.with(self) { project.render_component(component_name.to_s, props).to_s }
        html.respond_to?(:html_safe) ? html.html_safe : html
      end
      alias lyn_component lyn

      def lyn_context(key, value)
        Lyn::Runtime::ContextStore.set(key, value)
        nil
      end

      def lyn_scripts(spa: false)
        project = Lyn.project
        islands = Lyn::Runtime::ComponentContext.islands
        scripts = Lyn::Runtime::BrowserRuntime.scripts_for(
          compiled_files: project.compiled_files.values,
          islands: islands,
          assets_path: project.config.assets_path,
          spa: spa,
          hot: project.config.hot_reload && !Lyn::Config.production?
        )
        scripts.respond_to?(:html_safe) ? scripts.html_safe : scripts
      end

      private

      def ensure_lyn_request_context!(project)
        return if Thread.current[:lyn_rails_ctx_initialized]
        Thread.current[:lyn_rails_ctx_initialized] = true
        req_path = respond_to?(:request) && request ? request.path : "/"
        Lyn::Runtime::Page.reset!(path: req_path)
        Lyn::Runtime::ZIndex.reset!
        Lyn::Runtime::ComponentContext.reset!(resolver: project.method(:resolve_component))
      end
    end
  end
end
