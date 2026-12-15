# frozen_string_literal: true

require_relative "raw_html"

module Lyn
  module Runtime
    # Request-scoped page metadata (title, head tags, meta, status, redirect, path).
    class Page
      class << self
        def state
          Thread.current[:lyn_page] ||= default_state
        end

        def reset!(path: "/")
          Thread.current[:lyn_page] = default_state(path: path)
        end

        def title(val = :__get__)
          return state[:title] if val == :__get__
          state[:title] = val.nil? ? nil : val.to_s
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

        def redirect(url, status: 302)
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
          { title: nil, head: [], status: 200, redirect: nil, path: path.to_s }
        end
      end
    end
  end

  Page = Runtime::Page
end
