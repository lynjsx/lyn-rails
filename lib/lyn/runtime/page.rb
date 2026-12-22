# frozen_string_literal: true

require_relative "raw_html"
require_relative "../http/response"

module Lyn
  module Runtime
    # Request-scoped page metadata (title, head tags, meta, status, redirect, path).
    class Page
      class << self
        def state
          Thread.current[:lyn_page] ||= default_state
        end

        def reset!(path: "/", query: {})
          Thread.current[:lyn_page] = default_state(path: path).merge(query: query.to_h)
        end

        # The request's query string: Page.query("tab") is one value (nil when absent), Page.query all of them
        def query(name = nil)
          q = state[:query] || {}
          name.nil? ? q.dup : q[name.to_s]
        end

        def title(val = :__get__)
          return state[:title] if val == :__get__
          state[:title] = val.nil? ? nil : val.to_s
        end

        # The title of a page no component gives one (nil: whoever renders the document decides)
        def fallback_title(val = nil)
          return state[:fallback_title] if val.nil?
          state[:fallback_title] = val.to_s
        end

        def head(html = nil)
          return state[:head] if html.nil?
          state[:head] << html.to_s
          nil
        end

        def meta(name:, content:, property: nil)
          attr = property ? "property=\"#{RawHtml.escape(property)}\"" : "name=\"#{RawHtml.escape(name)}\""
          head("<meta #{attr} content=\"#{RawHtml.escape(content)}\">")
        end

        def status(code = nil)
          return state[:status] if code.nil?
          state[:status] = code.to_i
        end

        # Redirects the page being rendered. As Response.redirect, a URL off this site raises ArgumentError unless
        # allow_external: true; nil or "" is ignored (no redirect to nowhere).
        def redirect(url, status: 302, allow_external: false)
          return nil if url.nil? || url.to_s.b.strip.empty?
          unless allow_external || ::Lyn::Http::Response.local_url?(url.to_s)
            raise ArgumentError, "Page.redirect to an external URL #{url.to_s[0, 80].inspect}: pass allow_external: true if meant"
          end
          state[:redirect] = url.to_s
          state[:status] = status.to_i
          nil
        end

        def path(val = nil)
          return state[:path] if val.nil?
          state[:path] = val.to_s
        end

        def snapshot
          state.dup
        end

        private

        def default_state(path: "/")
          { title: nil, head: [], status: 200, redirect: nil, path: path.to_s, fallback_title: nil, query: {} }
        end
      end
    end
  end

  Page = Runtime::Page
end
