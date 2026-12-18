# frozen_string_literal: true

require "json"
require "open3"
require "uri"

module Lyn
  module Testing
    # A headless browser for tests: the app's pages with Lyn's real browser runtime, in Node.js with a small fake DOM
    # (no gem, no Chrome). Clicks and typing run the compiled handlers, and their server calls reach the app.
    #
    #   browser = Lyn::Testing::AppTester.from_config(".").browser("/")
    #   browser.fill("input", "Buy milk").click("Add").assert_see("Buy milk")
    #   browser.close
    #
    # It has no layout and no CSS: test what a page does here, and how it looks in a real browser.
    class Browser
      ORIGIN = "http://localhost"
      # "#id", ".class", "[attr]" or a tag at the start: a selector. Anything else is the text of a button or link
      SELECTOR = /\A(?:[#.\[]|(?:a|button|input|select|textarea|form|label|li|ul|ol|tr|td|th|table|div|span|p|section|nav|main|summary|h[1-6])(?:[#.\[\s]|\z))/
      Element = Struct.new(:text, :value, :checked, :disabled, :attributes, :html, keyword_init: true)

      # timeout: seconds one step may take before the session is ended and the test fails
      def initialize(app, path = nil, timeout: 20)
        @app = app
        @timeout = timeout
        @cookies = {}
        @errors = []
        visit(path) if path
      end

      # Opens a page the way an address typed in does: a new document, the cookies kept
      def visit(path)
        load_page("GET", URI.join(ORIGIN, path).to_s)
      end

      # click("Save") is the button or link with that text; click("#save") or click(".row button", text: "Edit") is the
      # element a selector finds
      def click(target, text: nil, index: 0)
        step("click", **target_of(target, text), index: index)
      end

      def fill(selector, value, index: 0)
        step("fill", selector: selector, value: value.to_s, index: index)
      end

      def select(selector, option, index: 0)
        step("select", selector: selector, value: option.to_s, index: index)
      end

      def check(selector, index: 0)
        step("check", selector: selector, on: true, index: index)
      end

      def uncheck(selector, index: 0)
        step("check", selector: selector, on: false, index: index)
      end

      def submit(selector = "form", index: 0)
        step("submit", selector: selector, index: index)
      end

      def press(selector, key, index: 0)
        step("press", selector: selector, key: key, index: index)
      end

      # HTML5 drag and drop: dragstart, dragover, drop, dragend
      def drag(from, to)
        step("drag", selector: from, to: to)
      end

      def back
        step("back")
      end

      # For timers of the page's own; a step already waits until its server calls are answered
      def wait(milliseconds)
        step("wait", ms: milliseconds.to_i)
      end

      # Fetches what was published on the page's live() channels since it loaded, as its next poll would
      def live
        step("live")
      end

      # The elements a selector finds: tags, #ids, .classes, [attributes] and descendants ("table .total")
      def all(selector)
        ask({ "op" => "query", "selector" => selector }).map { |e| Element.new(**e.transform_keys(&:to_sym)) }
      end

      def find(selector)
        all(selector).first || flunk!("No element #{selector} on #{path}")
      end

      def path
        @state["url"]
      end

      def title
        @state["title"]
      end

      # The page's text, without scripts and styles
      def text
        @state["text"]
      end

      def status
        @status
      end

      # What went wrong in the page's code, on every page visited
      def errors
        @errors + Array(@state && @state["errors"])
      end

      def assert_see(content)
        text.include?(content.to_s) ? self : flunk!("Expected to see #{content.inspect} on #{path}. The page says: #{text[0, 400]}")
      end

      def assert_dont_see(content)
        text.include?(content.to_s) ? flunk!("Expected not to see #{content.inspect} on #{path}") : self
      end

      def assert_text(selector, content)
        found = find(selector).text
        found.include?(content.to_s) ? self : flunk!("Expected #{selector} to say #{content.inspect}, it says #{found.inspect}")
      end

      def assert_path(expected)
        path == expected ? self : flunk!("Expected to be on #{expected}, not #{path}")
      end

      def assert_title(expected)
        title.include?(expected.to_s) ? self : flunk!("Expected the title #{expected.inspect}, not #{title.inspect}")
      end

      def assert_no_errors
        errors.empty? ? self : flunk!("Errors in the browser: #{errors.join('; ')}")
      end

      def close
        return unless @stdin
        @stdin.close unless @stdin.closed?
        @wait.join(2) || Process.kill("KILL", @wait.pid)
        [@stdout, @stderr].each { |io| io.close unless io.closed? }
        @stdin = nil
      end

      private

      def flunk!(message)
        raise AssertionError, message
      end

      def target_of(target, text)
        return { selector: target, text: text } if text || target.to_s.match?(SELECTOR)
        { text: target.to_s }
      end

      def step(op, **args)
        ask({ "op" => op }.merge(args.transform_keys(&:to_s)))
        if (nav = @state["navigation"])
          load_page(nav["method"], nav["url"], nav["body"])
        end
        self
      end

      # A page load: the request, its redirects, then a new document in a new Node process
      def load_page(method, url, body = nil)
        res, final = request(method, url, { "accept" => "text/html" }, body, navigate: true)
        @errors = errors
        close
        @state = nil
        @status = res.status
        start
        ask({ "html" => html_of(res), "url" => final })
        self
      end

      def html_of(res)
        body = res.body_string.to_s.dup.force_encoding(Encoding::UTF_8).scrub
        type = res.headers["content-type"].to_s
        return body if type.start_with?("text/html") && body.match?(/<html/i)
        shown = type.start_with?("text/html") ? body : "<pre>#{Runtime::RawHtml.escape(body)}</pre>"
        "<!DOCTYPE html><html><head><title></title></head><body>#{shown}</body></html>"
      end

      def request(method, url, headers, body, navigate: false)
        5.times do
          uri = URI.parse(url)
          return [Http::Response.text("Not this app: #{url}", status: 404), url] unless url.start_with?("#{ORIGIN}/") || url == ORIGIN
          sent = { "Host" => "localhost", "Sec-Fetch-Site" => "same-origin" }.merge(headers)
          sent["Origin"] = ORIGIN unless %w[GET HEAD].include?(method)
          sent["Cookie"] = @cookies.map { |k, v| "#{k}=#{v}" }.join("; ") unless @cookies.empty?
          sent["Content-Type"] = "application/x-www-form-urlencoded" if body && navigate
          res = @app.handle(Http::Request.build(method: method, path: uri.request_uri, headers: sent, body: body.to_s))
          keep_cookies(res)
          location = res.headers["location"]
          return [res, url] unless location && (300..399).cover?(res.status)
          url = URI.join(url, location).to_s
          method, body = "GET", nil unless [307, 308].include?(res.status)
        end
        flunk!("Too many redirects, the last one to #{url}")
      end

      def keep_cookies(res)
        Array(res.headers["set-cookie"]).flat_map { |c| c.to_s.split("\n") }.each do |line|
          pair, *attrs = line.split(/;\s*/)
          name, value = pair.to_s.split("=", 2)
          gone = value.to_s.empty? || attrs.any? { |a| a.match?(/\Amax-age=(?:0|-\d+)\z/i) }
          gone ? @cookies.delete(name) : @cookies[name] = value
        end
      end

      def start
        script = File.expand_path("browser/session.js", __dir__)
        runtime = File.join(Runtime::BrowserRuntime::DIST_DIR, "lyn.js")
        @stdin, @stdout, @stderr, @wait = Open3.popen3("node", script, runtime)
        [@stdin, @stdout].each { |io| io.set_encoding(Encoding::UTF_8) }
        @printed = +""
        Thread.new(@stderr) do |io|
          io.each_line { |l| @printed << l }
        rescue IOError
          nil
        end
      rescue Errno::ENOENT
        flunk!("Lyn::Testing::Browser needs Node.js (node) on the PATH")
      end

      # Sends one message and answers the page's fetches until the step is done
      def ask(message)
        raise AssertionError, "The browser is closed: visit a page first" unless @stdin
        @stdin.puts(JSON.generate(message))
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @timeout
        loop do
          msg = read_line(deadline)
          if (f = msg["fetch"])
            res, final = request(f["method"].to_s.upcase, f["url"], f["headers"], f["body"])
            headers = res.headers.to_h { |k, v| [k.downcase, Array(v).join(", ")] }
            body = res.body_string.to_s.dup.force_encoding(Encoding::UTF_8).scrub
            @stdin.puts(JSON.generate("answer" => f["id"], "status" => res.status, "headers" => headers, "url" => final, "body" => body))
          elsif msg["done"]
            @state = msg["state"] if msg["state"]
            flunk!(msg["error"]) if msg["error"]
            return msg["result"]
          end
        end
      end

      def read_line(deadline)
        left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        unless left.positive? && @stdout.wait_readable(left)
          Process.kill("KILL", @wait.pid)
          close
          flunk!("The browser did not finish a step in #{@timeout} s")
        end
        line = @stdout.gets
        return JSON.parse(line) if line
        close
        flunk!("The browser stopped: #{@printed[-600..] || @printed}")
      end
    end
  end
end
