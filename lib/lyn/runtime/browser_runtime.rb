# frozen_string_literal: true

require "json"
require "digest"

module Lyn
  module Runtime
    # Assembles the exact minimal JS scripts for a page:
    # - 0 bytes if no interactive islands rendered (unless SPA nav / HMR explicitly enabled)
    # - Includes ONLY the runtime modules (`blocks`, `components`, `context`, `live`, `call`, `server`)
    #   and ONLY the tree-shaken Ruby helpers (`rb.json`) actually used by islands on this page!
    class BrowserRuntime
      DIST_DIR = File.expand_path("../../../runtime/dist", __dir__)
      INLINE_MODULES = %w[blocks components context live call server].freeze

      class << self
        def dist_file(name)
          @cache ||= {}
          @cache[name] ||= File.read(File.join(DIST_DIR, name), encoding: "UTF-8")
        end

        # A fingerprint of the browser runtime a page uses (<meta name="lyn-version">). SPA navigation swaps a page in
        # place only when the next page has the same one; after a deploy that changes the runtime it loads the page in
        # full, so the new scripts run.
        def version
          @version ||= begin
            digest = Digest::SHA256.new
            (%w[lyn.js nav.js hmr.js rb.json] + INLINE_MODULES.map { |m| "#{m}.js" }).sort.each do |name|
              digest << name << "\0" << dist_file(name) << "\0"
            end
            digest.hexdigest[0, 16]
          end
        end

        def rb_catalog
          @rb_catalog ||= JSON.parse(dist_file("rb.json"))
        end

        def asset_content(name)
          safe = File.basename(name)
          return nil unless %w[lyn.js nav.js hmr.js].include?(safe)
          dist_file(safe)
        end

        def rb_bundle_for(used_helpers)
          return "" if used_helpers.nil? || used_helpers.empty?

          cat = rb_catalog
          fns = cat["functions"] || {}
          helpers = cat["helpers"] || {}
          needs = cat["needs"] || {}

          # Transitive closure of needed helpers & functions
          needed_fns = {}
          needed_helpers = {}
          queue = used_helpers.map(&:to_s).uniq
          while (item = queue.shift)
            if fns.key?(item) && !needed_fns[item]
              needed_fns[item] = true
              (needs[item] || []).each { |dep| queue << dep }
            elsif helpers.key?(item) && !needed_helpers[item]
              needed_helpers[item] = true
              (needs[item] || []).each { |dep| queue << dep }
            end
          end

          return "" if needed_fns.empty?

          helper_code = needed_helpers.keys.map { |k| helpers[k] }.join(";")
          fn_code = needed_fns.keys.map { |k| fns[k] }.join(",")
          body = "#{helper_code}#{helper_code.empty? ? '' : ';'}const rb={#{fn_code}};return rb;"
          "__pe.rb=Object.assign(__pe.rb||{},((#{cat['params']})=>{#{body}})({php:__pe.php,global:window}));"
        end

        def scripts_for(compiled_files:, islands:, assets_path: "/_lyn/assets", spa: false, hot: false)
          return "" if islands.empty? && !spa && !hot

          parts = []
          used_mods = {}
          used_rb = {}
          comp_js_seen = {}
          island_scripts = []
          debug_scripts = [] # (one for each component, with its source map: see Compiler::DebugCode)
          shown = {}

          unless islands.empty?
            by_file = compiled_files.each_with_object({}) { |cf, h| h[cf.file] = cf }
            islands.each do |isl|
              cf = by_file[isl[:file]]
              next unless cf
              cf.used_modules.each { |m| used_mods[m] = true }
              cf.used_rb.each { |r| used_rb[r] = true }
              shown[cf.file] = cf
              unless comp_js_seen[cf.file]
                comp_js_seen[cf.file] = true
                if hot && cf.debug_parts
                  cf.debug_parts.each do |name, js|
                    debug_scripts << Lyn::Compiler::DebugCode.browser(js, cf.file, "lyn:///#{File.basename(cf.file)}.#{name}.js")
                  end
                else
                  island_scripts << cf.js_code unless cf.js_code.strip.empty?
                end
              end
            end
          end

          # The components in markup the browser renders, from these files and others
          if shown.each_value.any? { |cf| cf.used_components&.any? }
            extra = Lyn::Compiler::BrowserComponents.new(compiled_files).for_files(shown.values, allowed: Lyn::Permissions.method(:allowed?))
            extra[:modules].each { |m| used_mods[m] = true }
            extra[:rb].each { |r| used_rb[r] = true }
            island_scripts = extra[:js] + island_scripts
          end

          # With the version in the address, a browser that kept an older runtime loads this one
          asset = ->(name) { %(<script src="#{assets_path}/#{name}.js?v=#{version}" data-lyn-runtime></script>) }
          parts << asset.call("lyn")
          parts << asset.call("nav") if spa || used_mods["nav"] || hot
          parts << asset.call("hmr") if hot

          inline = []
          INLINE_MODULES.each do |mod|
            inline << dist_file("#{mod}.js").strip if used_mods[mod]
          end

          rb_js = rb_bundle_for(used_rb.keys)
          inline << rb_js unless rb_js.empty?
          inline.concat(island_scripts)

          [inline.join("\n"), *debug_scripts].each do |js|
            next if js.empty?
            # </script in any case, or <!--, would end or derail the inline script
            safe_js = js.gsub(%r{</(script)}i, '<\\/\\1').gsub("<!--", '<\\!--')
            parts << "<script data-lyn-components>#{safe_js}</script>"
          end

          parts.join("\n")
        end
      end
    end
  end
end
