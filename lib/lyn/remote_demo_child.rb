# frozen_string_literal: true

# The process Lyn::RemoteDemo starts: renders the demo in the folder it is given and writes one line of JSON,
# {"html": the page} or {"error": why not}. What the demo itself prints goes to the standard error.
require "json"
require_relative "../lyn_ruby"

module Lyn
  module RemoteDemoChild
    BODY = '<body style="margin:0;padding:16px;background:#f8fafc;font-family:ui-sans-serif,system-ui,sans-serif">'

    module_function

    def answer(dir)
      { "html" => page(dir) }
    rescue SystemExit
      { "error" => "The demo ended the process while it was rendered." }
    rescue StandardError, ScriptError, SystemStackError, NoMemoryError => e
      { "error" => "The demo could not be shown: #{e.message}".encode(Encoding::UTF_8, invalid: :replace, undef: :replace) }
    end

    def page(dir)
      project = Project.new(Config.load_file(dir))
      route = project.page_routes.find { |r| r.comp_def.name == "Demo" } || project.page_routes.first
      raise Lyn::Error, "the demo file has no component" unless route
      html = project.render_page_route(route, request_path: route.pattern)[:html].to_s.scrub
      inline_runtime(html).sub("<body>") { BODY }
    end

    # The page can't load the app's scripts from where it is shown (an origin of its own): it brings them along
    def inline_runtime(html)
      html.gsub(%r{<script src="[^"]*/(\w+\.js)(?:\?[^"]*)?" data-lyn-runtime></script>}) do
        "<script data-lyn-runtime>#{Runtime::BrowserRuntime.asset_content(Regexp.last_match(1))}</script>"
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  answer_to = $stdout.dup
  $stdout.reopen($stderr)
  answer_to.write(JSON.generate(Lyn::RemoteDemoChild.answer(ARGV.fetch(0))), "\n")
  answer_to.flush
  exit!(0) # (whatever the demo registered with at_exit)
end
