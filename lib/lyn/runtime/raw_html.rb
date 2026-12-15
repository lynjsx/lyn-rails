# frozen_string_literal: true

module Lyn
  module Runtime
    # Marks already-escaped or explicitly trusted HTML strings (e.g. from JSX or `html={...}`).
    class RawHtml
      BOOL_ATTRS = %w[
        disabled checked selected readonly required multiple hidden open autofocus novalidate
      ].freeze

      attr_reader :html

      def initialize(html)
        @html = html.to_s
      end

      def to_s
        @html
      end

      def html_safe?
        true
      end

      def self.wrap(val)
        val.is_a?(self) ? val : new(render_value(val))
      end

      def self.escape(str)
        str.to_s
           .gsub("&", "&amp;")
           .gsub("<", "&lt;")
           .gsub(">", "&gt;")
           .gsub('"', "&quot;")
           .gsub("'", "&#39;")
      end

      def self.render_value(val)
        case val
        when nil, false, true
          ""
        when RawHtml
          val.html
        when Array
          val.map { |v| render_value(v) }.join
        else
          escape(val.to_s)
        end
      end

      def self.join(parts)
        new(parts.map { |p| render_value(p) }.join)
      end

      def self.attr(name, val)
        return "" if val.nil? || val == false

        lower = name.to_s.downcase
        if BOOL_ATTRS.include?(lower)
          return val ? " #{name}" : ""
        end

        if lower == "style" && val.is_a?(Hash)
          css = val.filter_map do |k, v|
            next if v.nil? || v == false
            prop = k.to_s.gsub(/([A-Z])/, '-\1').downcase.tr("_", "-")
            "#{prop}:#{v}"
          end.join(";")
          return css.empty? ? "" : " style=\"#{escape(css)}\""
        end

        return " #{name}" if val == true

        " #{name}=\"#{escape(val.to_s)}\""
      end
    end
  end
end
