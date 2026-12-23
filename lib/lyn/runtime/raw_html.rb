# frozen_string_literal: true

require "cgi"

module Lyn
  module Runtime
    # Marks already-escaped or explicitly trusted HTML strings (e.g. from JSX or `html={...}`).
    class RawHtml
      BOOL_ATTRS = %w[
        disabled checked selected readonly required multiple hidden open autofocus novalidate
      ].freeze

      # Attributes holding a URL, and the schemes they may use (as Lyn PHP's Html::safeUrl and runtime/lyn.js)
      URL_ATTRS = %w[href xlink:href src action formaction poster cite srcset data].freeze
      SAFE_SCHEMES = %w[http https mailto tel sms blob].freeze
      # Attributes that load an image, where data:image/... is an image and nothing more. On href, action and the
      # rest a data: URL is a document of its own, so it is refused there.
      IMAGE_ATTRS = %w[src poster srcset].freeze

      attr_reader :html

      # url, or about:blank when its scheme could run script on the page (javascript:, vbscript:) or open a page
      # of its own (data:text/html). The scheme is read as a browser reads it: after leading spaces and control
      # characters, with tabs and newlines inside it ignored. Relative URLs are kept.
      def self.safe_url(url, image: true)
        str = valid_text(url)
        bare = str.sub(/\A[\x00-\x20]+/, "").delete("\t\n\r")
        m = /\A([a-z][a-z0-9+.\-]*):/i.match(bare)
        return str unless m
        scheme = m[1].downcase
        return str if SAFE_SCHEMES.include?(scheme)
        return str if image && scheme == "data" && bare.match?(%r{\Adata:image/(?!svg)[a-z0-9.+\-]+[;,]}i)
        "about:blank"
      end

      # srcset is a list of "url [descriptor]" candidates: each URL is checked as an image URL
      def self.safe_srcset(value)
        valid_text(value).split(/,(?=\s)|,\z/).map do |cand|
          lead = cand[/\A\s*/]
          url, rest = cand.strip.split(/\s+/, 2)
          next cand if url.nil?
          "#{lead}#{safe_url(url)}#{rest ? " #{rest}" : ''}"
        end.join(",")
      end

      # on* handlers and srcdoc are HTML/script, not data: they are never filled from an expression (an event
      # handler is onClick={-> { ... }}, compiled to a listener)
      def self.script_attr?(name)
        lower = name.to_s.downcase
        lower.start_with?("on") || lower == "srcdoc"
      end

      # A ; { or } in a style value stays part of it ("red;position:fixed" can't add a declaration)
      def self.css_escape(css)
        valid_text(css).gsub(/\\[\s\S]?|[;{}]/) { |m| m.length == 2 ? m : "\\#{m}" }
      end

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

      # As UTF-8 text; bytes that aren't become U+FFFD (a regular expression raises on them, and the page with it)
      def self.valid_text(value)
        str = value.to_s
        str.valid_encoding? ? str : str.dup.force_encoding(Encoding::UTF_8).scrub("\uFFFD")
      end

      def self.escape(str)
        str = str.to_s
        str = str.dup.force_encoding(Encoding::UTF_8).scrub("\uFFFD") unless str.valid_encoding?
        str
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

      # The content of <textarea value={val}>: the text, as the browser's `value` shows it. Browsers leave out the first
      # line break after the tag, so a text that starts with one gets another in front
      def self.textarea_text(val)
        text = render_value(val == true ? "1" : val)
        text.match?(/\A[\r\n]/) ? "\n#{text}" : text
      end

      # The options of <select value={val}> with the one whose value is val marked (several, for a list), and no other
      def self.select_options(val, html)
        wanted = (val.is_a?(Array) ? val : [val]).map { |v| v == true ? "1" : v == false ? "" : valid_text(v) }
        found = false
        valid_text(html).gsub(%r{<option\b((?:[^>"]|"[^"]*")*)>(.*?)(?=</option>|<option\b|</select>|</optgroup>|\z)}im) do
          attrs, label = $1, $2
          attrs = attrs.gsub(/("[^"]*")|\sselected(?:="[^"]*")?(?=[\s>\/]|\z)/i) { $1.to_s }
          value = attrs[/\svalue="([^"]*)"/i, 1]
          # (one without a value attribute has its text as the value, with its blanks and line breaks joined)
          value ||= label.gsub(/<!--.*?-->|<[^>]*>/m, "").split(/[ \t\n\f\r]+/).reject(&:empty?).join(" ")
          if wanted.include?(CGI.unescapeHTML(value)) && (!found || val.is_a?(Array))
            found = true
            attrs += " selected"
          end
          "<option#{attrs}>#{label}"
        end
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
            "#{css_escape(prop)}:#{css_escape(v)}"
          end.join(";")
          return css.empty? ? "" : " style=\"#{escape(css)}\""
        end

        return "" if script_attr?(lower)
        return " #{name}" if val == true

        str = val.to_s
        if lower == "srcset"
          str = safe_srcset(str)
        elsif URL_ATTRS.include?(lower)
          str = safe_url(str, image: IMAGE_ATTRS.include?(lower))
        end
        " #{name}=\"#{escape(str)}\""
      end
    end
  end
end
