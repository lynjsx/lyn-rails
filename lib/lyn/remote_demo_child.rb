# frozen_string_literal: true

# The process Lyn::RemoteDemo starts: renders the demo in the folder it is given and writes one line of JSON,
# {"html": the page} or {"error": why not}. What the demo itself prints goes to the standard error.
require "json"
require_relative "../lyn_ruby"
require_relative "remote_demo_filter"

module Lyn
  module RemoteDemoChild
    BODY = '<body style="margin:0;padding:16px;background:#f8fafc;font-family:ui-sans-serif,system-ui,sans-serif">'

    # The demo's project. All its files are read and compiled before the first of them runs: from then on (locked) no file
    # can be opened
    class DemoProject < Project
      def initialize(config, &lock)
        @lock = lock
        super(config)
      end

      private

      def compile(file)
        @units ||= discover_files.to_h { |f| [f, super(f)] }
        @units.fetch(file)
      end

      def file_stamp(path)
        @stamps ||= discover_files.to_h { |f| [f, super(f)] }
        @stamps[path]
      end

      def load_compiled_module(unit)
        @lock&.call
        @lock = nil
        super
      end
    end

    module_function

    # Writes the answer for the demo in dir to out, and returns the process's exit status. filter: whether this process
    # has to shut itself in (Linux); elsewhere it was started that way
    def main(dir, out = $stdout, filter: false)
      answer_to = out.dup
      out.reopen($stderr)
      answer_to.write(JSON.generate(answer(dir) { RemoteDemoFilter.apply! if filter }), "\n")
      answer_to.close
      0
    end

    def answer(dir, &lock)
      { "html" => page(dir, &lock) }
    rescue SystemExit
      { "error" => "The demo ended the process while it was rendered." }
    rescue StandardError, ScriptError, SystemStackError, NoMemoryError => e
      { "error" => "The demo could not be shown: #{e.message}".encode(Encoding::UTF_8, invalid: :replace, undef: :replace) }
    end

    def page(dir, &lock)
      prepare
      project = DemoProject.new(Config.load_file(dir), &lock)
      route = project.page_routes.find { |r| r.comp_def.name == "Demo" } || project.page_routes.first
      raise Lyn::Error, "the demo file has no component" unless route
      html = project.render_page_route(route, request_path: route.pattern)[:html].to_s.scrub
      inline_runtime(html).sub("<body>") { BODY }
    end

    # What is loaded only when it is first used, while files can still be opened
    def prepare
      Runtime::BrowserRuntime.version # (reads every script)
      %w[date time set pp erb cgi/escape digest securerandom bigdecimal ostruct strscan forwardable].each do |library|
        require library
      rescue LoadError
        nil # (some are gems of their own in newer versions of Ruby)
      end
      %w[UTF-16LE UTF-16BE UTF-32LE ISO-8859-1 ISO-8859-15 Windows-1252 US-ASCII].each { |name| "a".encode(name) }
      "é".unicode_normalize(:nfd)
      Time.now.zone
    end

    # The page can't load the app's scripts from where it is shown (an origin of its own): it brings them along
    def inline_runtime(html)
      html.gsub(%r{<script src="[^"]*/(\w+\.js)(?:\?[^"]*)?" data-lyn-runtime></script>}) do
        "<script data-lyn-runtime>#{Runtime::BrowserRuntime.asset_content(Regexp.last_match(1))}</script>"
      end
    end
  end
end

# exit!: nothing the demo registered with at_exit runs
exit!(Lyn::RemoteDemoChild.main(ARGV.fetch(0), filter: ARGV[1] == "filter")) if $PROGRAM_NAME == __FILE__
