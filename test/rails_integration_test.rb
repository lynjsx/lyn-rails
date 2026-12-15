# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require_relative "../lib/lyn_rails"

class RailsIntegrationTest < Minitest::Test
  def setup
    Lyn.reset!
    @tmpdir = Dir.mktmpdir("lyn_rails_test")
    FileUtils.mkdir_p(File.join(@tmpdir, "app/views/lyn"))

    File.write(File.join(@tmpdir, "app/views/lyn/widgets.lynr"), <<~'LYNR')
      def save_greeting(name)
        "Hi #{name}!"
      end

      def StaticBadge(label: "Ruby")
        return <span class="badge">{label}</span>
      end

      def CounterWidget(initial: 0)
        count = state(initial)
        theme = context(:theme, "light")
        reply = state("")
        return (
          <div class={"widget-#{theme}"}>
            <span>{count}</span>
            <button onClick={-> { count += 1 }}>+</button>
            <button onClick={-> { reply = save_greeting("Rails") }}>Greet</button>
          </div>
        )
      end
    LYNR

    Lyn.configure do |cfg|
      cfg.root = @tmpdir
      cfg.sources = ["app/views/lyn"]
      cfg.pages_dir = false
    end
  end

  def teardown
    Lyn.reset!
    FileUtils.rm_rf(@tmpdir)
  end

  def test_view_helpers_render_static_zero_js_and_interactive_islands
    view_class = Class.new do
      include Lyn::Rails::ViewHelpers
      def request
        Struct.new(:path).new("/dashboard")
      end
    end

    # 1. Static component -> 0 bytes from lyn_scripts
    Thread.current[:lyn_rails_ctx_initialized] = false
    v1 = view_class.new
    html_static = v1.lyn("StaticBadge", label: "Rails 8")
    assert_includes html_static, '<span class="badge">Rails 8</span>'
    assert_equal "", v1.lyn_scripts

    # 2. Interactive component + shared lyn_context -> hydrated HTML + exact scripts
    Thread.current[:lyn_rails_ctx_initialized] = false
    Lyn::Runtime::ContextStore.reset!
    v2 = view_class.new
    v2.lyn_context(:theme, "dark")
    html_inter = v2.lyn("CounterWidget", initial: 7)
    assert_includes html_inter, 'class="widget-dark"'
    assert_includes html_inter, 'data-pe-comp="CounterWidget"'
    assert_includes html_inter, '"count":7'
    scripts = v2.lyn_scripts
    assert_includes scripts, "/_lyn/assets/lyn.js"
    assert_includes scripts, '__lyn.register("CounterWidget"'
  end

  def test_controller_concern_render_lyn
    ctrl_class = Class.new do
      include Lyn::Rails::ControllerConcern
      def request
        Struct.new(:path).new("/orders")
      end
      def form_authenticity_token
        "rails-csrf-abc123"
      end
    end

    res = ctrl_class.new.render_lyn("CounterWidget", initial: 4)
    assert_equal 200, res[:status]
    assert_includes res[:html], '<meta name="csrf-token" content="rails-csrf-abc123">'
    assert_includes res[:html], 'data-pe-comp="CounterWidget"'
    assert_includes res[:html], "/_lyn/assets/lyn.js"
  end

  def test_active_record_live_model_broadcasts_on_commit
    # Mock ActiveRecord::Base callback registration
    fake_model = Class.new do
      class << self
        attr_reader :commit_callbacks
        def table_name; "orders"; end
        def after_commit(sym)
          (@commit_callbacks ||= []) << sym
        end
      end
      include Lyn::Rails::LiveModel
      attr_reader :id
      def initialize(id); @id = id; end
      def simulate_commit!
        self.class.commit_callbacks.each { |cb| send(cb) }
      end
    end

    Lyn::Live.channel("orders") { true }
    Lyn::Live.channel("orders:*") { true }
    before = Lyn::Live.cursor

    # Track read channel
    val, tracked = Lyn::Live.track_channels do
      fake_model.lyn_track
      ["order-1"]
    end
    assert_equal ["order-1"], val
    assert_equal ["orders"], tracked

    # Simulate AR commit -> notifies both "orders" and "orders:42"
    fake_model.new(42).simulate_commit!
    ev = Lyn::Live.events_since(before, channels: ["orders", "orders:42"])
    channels = ev["events"].map { |e| e["channel"] }
    assert_includes channels, "orders"
    assert_includes channels, "orders:42"
  end

  def test_rails_middleware_intercepts_lyn_paths_and_delegates_others
    downstream = ->(env) { [200, { "content-type" => "text/plain" }, ["Rails handled #{env['PATH_INFO']}"]] }
    mw = Lyn::Rails::Middleware.new(downstream)

    # Normal Rails route passes through untouched
    st, _h, body = mw.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/posts/99")
    assert_equal 200, st
    assert_equal "Rails handled /posts/99", body.join

    # /_lyn/assets/lyn.js handled by Lyn
    st2, h2, body2 = mw.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/_lyn/assets/lyn.js")
    assert_equal 200, st2
    assert_includes h2["content-type"], "application/javascript"
    assert_includes body2.join, "__lyn"

    # /_lyn/rpc handled by Lyn with Rails CSRF header
    st3, _h3, body3 = mw.call(
      "REQUEST_METHOD" => "POST",
      "PATH_INFO" => "/_lyn/rpc",
      "CONTENT_TYPE" => "application/json",
      "HTTP_X_CSRF_TOKEN" => "valid-token",
      "rack.input" => StringIO.new('{"fn":"save_greeting","args":["Rails"]}')
    )
    assert_equal 200, st3
    assert_equal({ "ok" => true, "result" => "Hi Rails!" }, JSON.parse(body3.join))
  end
end
