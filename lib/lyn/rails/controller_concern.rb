# frozen_string_literal: true

require_relative "../runtime/component_context"
require_relative "../runtime/page"
require_relative "../runtime/z_index"
require_relative "../runtime/context_store"
require_relative "../http/app"

module Lyn
  module Rails
    # Who is signed in, for `auth`, permission and is_allowed in components a Rails controller or view renders: asked
    # only when a component needs it. config.auth_resolver first, then Warden (Devise), then the app's own current_user.
    # It holds for the block only: left on the thread, it would answer for the next visitor.
    module UserLookup
      def self.with(host)
        return yield if Thread.current[:lyn_current_user_set]
        previous = Thread.current[:lyn_user_loader]
        found = nil
        Thread.current[:lyn_user_loader] = -> { (found ||= [find(host)]).first }
        begin
          yield
        ensure
          Thread.current[:lyn_user_loader] = previous
        end
      end

      def self.find(host)
        config = Lyn.project.config
        env = host.respond_to?(:request) && host.request.respond_to?(:env) ? host.request.env : nil
        # (Without the body, which is Rails' to read)
        req = env && Lyn::Http::Request.new(env.merge("rack.input" => nil))
        user = if config.auth_resolver && req
                 config.auth_resolver.call(req)
               else
                 env&.[]("warden")&.user || (host.send(:current_user) if host.respond_to?(:current_user, true))
               end
        req ? Lyn::Auth.impersonated(req, user, config) : user
      end
    end

    # ActionController concern enabling full-page .lynr rendering from Rails controllers:
    #
    #   class OrdersController < ApplicationController
    #     def index
    #       render_lyn("OrdersIndex", orders: Order.recent.as_json)
    #     end
    #   end
    module ControllerConcern
      def self.included(base)
        if base.respond_to?(:around_action)
          base.around_action :_with_lyn_request_context
        end
      end

      def render_lyn(component_name, status: 200, **props)
        UserLookup.with(self) { _render_lyn_page(component_name, status, props) }
      end

      private

      def _render_lyn_page(component_name, status, props)
        project = Lyn.project
        req_path = respond_to?(:request) && request ? request.path : "/"
        Lyn::Runtime::Page.reset!(path: req_path)
        Lyn::Runtime::ZIndex.reset!
        Lyn::Runtime::ComponentContext.reset!(resolver: project.method(:resolve_component))

        body = project.render_component(component_name.to_s, props).to_s
        page_snap = Lyn::Runtime::Page.snapshot
        if page_snap[:redirect]
          return redirect_to(page_snap[:redirect], status: page_snap[:status]) if respond_to?(:redirect_to)
          return { redirect: page_snap[:redirect], status: page_snap[:status] }
        end

        islands = Lyn::Runtime::ComponentContext.islands
        scripts = Lyn::Runtime::BrowserRuntime.scripts_for(
          compiled_files: project.compiled_files.values,
          islands: islands,
          assets_path: project.config.assets_path,
          spa: project.config.navigation == "spa",
          hot: project.config.hot_reload && !Lyn::Config.production?
        )

        csrf = respond_to?(:form_authenticity_token, true) ? send(:form_authenticity_token) : nil
        doc = project.send(:wrap_document, body, page_snap, scripts, csrf_token: csrf)
        html = doc.respond_to?(:html_safe) ? doc.html_safe : doc

        if respond_to?(:render)
          render(html: html, status: page_snap[:status] == 200 ? status : page_snap[:status])
        else
          { html: html, status: page_snap[:status] == 200 ? status : page_snap[:status] }
        end
      end

      def _with_lyn_request_context
        Thread.current[:lyn_rails_ctx_initialized] = false
        Lyn::Runtime::ContextStore.reset!
        # A user signed in with Lyn::Auth.login during this request isn't the next one's (the thread serves both)
        Lyn::Http::App.isolate_auth { yield }
      ensure
        Thread.current[:lyn_rails_ctx_initialized] = false
        Lyn::Runtime::ContextStore.reset!
      end
    end
  end
end
