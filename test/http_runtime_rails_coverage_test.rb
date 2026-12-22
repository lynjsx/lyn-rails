# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "stringio"
require_relative "../lib/lyn_ruby"

class HttpRuntimeRailsCoverageTest < Minitest::Test
  def setup
    Lyn.reset!
  end

  def teardown
    Lyn.reset!
  end

  def make_project(dir, files)
    FileUtils.mkdir_p(File.join(dir, "ui/pages"))
    File.write(File.join(dir, "lyn.json"), JSON.generate(
      "sources" => ["ui"],
      "pages" => "ui/pages",
      "navigation" => "spa",
      "public" => "public"
    ))
    files.each do |rel, content|
      path = File.join(dir, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, content)
    end
  end

  def test_http_app_hmr_not_found_csrf_service_sig_sse_endpoints_and_static_errors
    Dir.mktmpdir do |dir|
      make_project(dir, {
        "ui/pages/index.lynr" => <<~'LYNR',
          def echo_rpc(a, b = 2, tag: "x", opt: "y")
            { "a" => a, "b" => b, "tag" => tag, "opt" => opt }
          end

          def named_rpc(req, x, y = 5, k:, o: "ok")
            { "path" => req.path, "x" => x, "y" => y, "k" => k, "o" => o }
          end

          def kw_only_rpc(k:, o: "d")
            { "k" => k, "o" => o }
          end

          def Home
            n = state(0)
            return (
              <div>
                <button onClick={-> { echo_rpc(n) }}>1</button>
                <button onClick={-> { named_rpc(nil, n, k: "v") }}>2</button>
                <button onClick={-> { kw_only_rpc(k: "v") }}>3</button>
              </div>
            )
          end
        LYNR
        "ui/pages/not_found.lynr" => "def NotFound\n  <h1>Custom 404</h1>\nend\n",
        "ui/api/upload.lynr" => <<~'LYNR',
          route "/api/upload", method: "POST"
          def upload_ep(req, files, doc, num = 10, ratio = 1.5, flag = false, arr = [], map = {}, key:, kopt: "ko")
            {
              "path" => req.path,
              "file_keys" => files.keys,
              "doc" => doc&.filename,
              "num" => num,
              "ratio" => ratio,
              "flag" => flag,
              "arr" => arr,
              "map" => map,
              "key" => key,
              "kopt" => kopt,
              "user" => req.user
            }
          end

          route "/api/boom", method: "GET"
          def boom_ep
            raise RuntimeError, "endpoint explosion"
          end
        LYNR
      })

      FileUtils.mkdir_p(File.join(dir, "public"))
      File.write(File.join(dir, "public/hello.txt"), "hi")

      app = Lyn::Http::App.from_config(dir, hot: true)

      # 1. GET /_lyn/hmr in hot reload mode
      r_hmr = app.handle(Lyn::Http::Request.build(method: "GET", path: "/_lyn/hmr"))
      assert_equal 200, r_hmr.status
      assert JSON.parse(r_hmr.body_string)["version"]

      # 2. Custom NotFound route (404)
      r_404 = app.handle(Lyn::Http::Request.build(method: "GET", path: "/no-such-page"))
      assert_equal 404, r_404.status
      assert_includes r_404.body_string, "Custom 404"

      # 3. resolve_user via signed _lyn_admin_session cookie + endpoint with files/req/coercion/kw_args
      admin_tok = Lyn::Auth.sign_token({ "id" => 77, "role" => "admin", Lyn::AdminPanel::QUICK_KEY => false }, purpose: Lyn::AdminPanel::SESSION_PURPOSE)
      tester = Lyn::Testing::AppTester.new(app)
      tester.with_header("Cookie", "#{Lyn::AdminPanel::COOKIE_NAME}=#{admin_tok}")
      r_up = tester.post_multipart(
        "/api/upload",
        fields: { "num" => "42", "ratio" => "3.25", "flag" => "true", "key" => "mykey", "kopt" => "kv" },
        files: { "doc" => { filename: "notes.txt", content_type: "text/plain", content: "hello" } }
      )
      assert_equal 200, r_up.status
      r_up.assert_json_path("num", 42)
      r_up.assert_json_path("ratio", 3.25)
      r_up.assert_json_path("flag", true)
      r_up.assert_json_path("doc", "notes.txt")
      r_up.assert_json_path("key", "mykey")
      r_up.assert_json_path("kopt", "kv")
      r_up.assert_json_path("file_keys.0", "doc")
      r_up.assert_json_path("user.id", 77)

      # Exercise parse_param_default for [], {}, unknown; a typed value that doesn't fit is INVALID (an endpoint answers 400)
      assert_equal [], app.send(:parse_param_default, "[]")
      assert_equal({}, app.send(:parse_param_default, "{}"))
      assert_nil app.send(:parse_param_default, "some_expr")
      assert_same Lyn::Http::ParamTypes::INVALID, Lyn::Http::ParamTypes.coerce("notanint", Lyn::Http::ParamTypes.type_of("10"))

      # 4. internal_error when error_logger itself raises StandardError
      app.project.config.error_logger = ->(_err, _req) { raise RuntimeError, "logger broken" }
      r_boom = app.handle(Lyn::Http::Request.build(method: "GET", path: "/api/boom"))
      assert_equal 500, r_boom.status

      # 5. RPC custom csrf_verifier (419 when false, 200 when true)
      app.project.config.csrf_verifier = ->(req) { req.header("x-good") == "yes" }
      r_csrf_bad = app.handle(Lyn::Http::Request.build(
        method: "POST", path: "/_lyn/rpc",
        headers: { "Content-Type" => "application/json" },
        body: JSON.generate({ "fn" => "kw_only_rpc", "args" => { "k" => "v" } })
      ))
      assert_equal 419, r_csrf_bad.status
      r_csrf_ok = app.handle(Lyn::Http::Request.build(
        method: "POST", path: "/_lyn/rpc",
        headers: { "Content-Type" => "application/json", "X-Good" => "yes" },
        body: JSON.generate({ "fn" => "kw_only_rpc", "args" => { "k" => "v" } })
      ))
      assert_equal 200, r_csrf_ok.status
      app.project.config.csrf_verifier = nil

      # 6. service_signature_refusal when require_service_signature=true and secret is empty (500)
      app.project.config.require_service_signature = true
      app.project.config.service_secret = ""
      r_sig = app.handle(Lyn::Http::Request.build(
        method: "POST", path: "/_lyn/rpc",
        headers: { "Content-Type" => "application/json", "X-Lyn-Rpc" => "1" },
        body: JSON.generate({ "fn" => "kw_only_rpc", "args" => { "k" => "v" } })
      ))
      assert_equal 500, r_sig.status
      app.project.config.require_service_signature = false

      # 7. try_static SystemCallError rescue branch
      orig_binread = File.method(:binread)
      File.define_singleton_method(:binread) { |*_| raise Errno::EACCES, "denied" }
      begin
        assert_nil app.send(:try_static, "/hello.txt")
      ensure
        File.define_singleton_method(:binread, orig_binread)
      end

      # 8. handle_live SSE stream=1 (503 limit reached + real stream Enumerator draining initial + pushed + keepalive)
      Lyn::Runtime::LiveHub.channel("updates") { |_user, _ch| true }
      Lyn::Runtime::LiveHub.notify("updates", { "n" => 1 })

      orig_count = Lyn::Http::App.sse_streams
      Lyn::Http::App.sse_streams = Lyn::Http::App::MAX_SSE_STREAMS
      r_503 = app.handle(Lyn::Http::Request.build(method: "GET", path: "/_lyn/live?stream=1&channels=updates"))
      assert_equal 503, r_503.status
      Lyn::Http::App.sse_streams = orig_count

      r_sse = app.handle(Lyn::Http::Request.build(method: "GET", path: "/_lyn/live?stream=1&channels=updates&since=0"))
      assert_equal 200, r_sse.status
      assert_instance_of Enumerator, r_sse.body

      # Drive the SSE Enumerator instantaneously by letting 1st loop pop a live event, 2nd hit ThreadError/sleep, then expire deadline
      chunks = []
      ticks = 0
      orig_time_now = Time.method(:now)
      base_t = orig_time_now.call
      app.define_singleton_method(:sleep) { |_| nil }
      Time.define_singleton_method(:now) do
        ticks += 1
        # First call sets deadline = base_t + 25; calls 2 & 3 stay before deadline; call 4+ jumps past deadline
        ticks <= 3 ? base_t : base_t + 100
      end
      begin
        # Push a live event right after SSE queue registers
        orig_reg = Lyn::Runtime::LiveHub.method(:register_sse_queue)
        Lyn::Runtime::LiveHub.define_singleton_method(:register_sse_queue) do |q, **channels|
          orig_reg.call(q, **channels)
          q.push(Lyn::Runtime::LiveHub::Event.new(id: 99, channel: "updates", payload: { "n" => 2 }, ts: 123))
        end
        begin
          r_sse.body.each { |c| chunks << c }
        ensure
          Lyn::Runtime::LiveHub.define_singleton_method(:register_sse_queue, orig_reg)
        end
      ensure
        Time.define_singleton_method(:now, orig_time_now)
      end
      joined = chunks.join
      assert_includes joined, '"n":1'
      assert_includes joined, '"n":2'
      assert_includes joined, ": keepalive"
      assert_equal orig_count, Lyn::Http::App.sse_streams
    end
  end

  def test_server_registry_batch_guard_named_args_and_defaults
    Dir.mktmpdir do |dir|
      make_project(dir, {
        "ui/pages/index.lynr" => <<~'LYNR',
          def pos_only(a, b)
            a + b
          end

          def pos_and_kw(a, tag: "t", num: 1)
            [a, tag, num]
          end

          def named_fn(req, a, b = 10, c = true, d = false, e = 2.5, f = "hi", g = [], h = {}, i = other(), k:, o: "opt")
            { "path" => req.path, "a" => a, "b" => b, "k" => k, "o" => o }
          end

          def kw_only(k:, o: "def")
            [k, o]
          end

          def Home
            n = state(0)
            return (
              <div>
                <button onClick={-> { pos_only(n, 1) }}>1</button>
                <button onClick={-> { pos_and_kw(n, tag: "x") }}>2</button>
                <button onClick={-> { named_fn(nil, n, k: "v") }}>3</button>
                <button onClick={-> { kw_only(k: "v") }}>4</button>
              </div>
            )
          end
        LYNR
      })

      proj = Lyn::Project.from_config(dir)
      reg = proj.server_registry
      req = Lyn::Http::Request.build(method: "POST", path: "/_lyn/rpc")

      assert reg.registered?("pos_only")
      refute reg.registered?("no_such_fn")

      # Batch dispatch & > MAX_BATCH error
      res_b = reg.dispatch({ "batch" => [{ "fn" => "pos_only", "args" => [2, 3] }, { "fn" => "pos_and_kw", "args" => [1, { "tag" => "z", "num" => 9 }] }] }, request: req)
      assert_equal [5, [1, "z", 9]], res_b["results"]

      # Positional-only call to function with keyword params (line 118)
      res_pk = reg.dispatch({ "fn" => "pos_and_kw", "args" => [7] }, request: req)
      assert_equal [7, "t", 1], res_pk["result"]

      # Too few args (line 108)
      assert_raises(Lyn::RpcError) { reg.dispatch({ "fn" => "pos_only", "args" => [1] }, request: req) }

      # Batch exceeds MAX_BATCH (line 42)
      too_many = Array.new(Lyn::Runtime::ServerRegistry::MAX_BATCH + 1) { { "fn" => "pos_only", "args" => [1, 2] } }
      assert_raises(Lyn::RpcError) { reg.dispatch({ "batch" => too_many }, request: req) }

      # Global guard rejection (line 64)
      reg.guard = ->(_fn, _args, _r, _u) { false }
      assert_raises(Lyn::AuthError) { reg.dispatch({ "fn" => "pos_only", "args" => [1, 2] }, request: req) }
      reg.guard = nil

      # Named args (Hash): req injection, missing req, missing keyreq, optional defaults, kw_only
      assert_raises(Lyn::RpcError) { reg.dispatch({ "fn" => "named_fn", "args" => { "k" => "v" } }, request: req) }
      assert_raises(Lyn::RpcError) { reg.dispatch({ "fn" => "named_fn", "args" => { "a" => 1 } }, request: req) }

      res_n = reg.dispatch({ "fn" => "named_fn", "args" => { "a" => 1, "i" => 99, "k" => "kv", "o" => "ov" } }, request: req)
      assert_equal "/_lyn/rpc", res_n.dig("result", "path")
      assert_equal 10, res_n.dig("result", "b")
      assert_equal "ov", res_n.dig("result", "o")

      res_kw = reg.dispatch({ "fn" => "kw_only", "args" => { "k" => "val" } }, request: req)
      assert_equal ["val", "def"], res_kw["result"]

      # parse_default_val direct coverage for all branches
      assert_nil reg.send(:parse_default_val, "nil")
      assert_equal true, reg.send(:parse_default_val, "true")
      assert_equal false, reg.send(:parse_default_val, "false")
      assert_equal 42, reg.send(:parse_default_val, "42")
      assert_equal 3.14, reg.send(:parse_default_val, "3.14")
      assert_equal "hi", reg.send(:parse_default_val, '"hi"')
      assert_equal [], reg.send(:parse_default_val, "[]")
      assert_equal({}, reg.send(:parse_default_val, "{}"))
      assert_nil reg.send(:parse_default_val, "other()")
    end
  end

  def test_rails_railtie_controller_concern_and_middleware
    # 1. Load & exercise lib/lyn/rails/railtie.rb with clean temporary ::Rails / ::ActiveSupport doubles
    had_rails = Object.const_defined?(:Rails)
    had_as = Object.const_defined?(:ActiveSupport)

    unless had_rails
      rails_mod = Module.new
      railtie_cls = Class.new do
        class << self
          def initializers
            @initializers ||= []
          end

          def initializer(name, &block)
            initializers << [name, block]
          end
        end
      end
      rails_mod.const_set(:Railtie, railtie_cls)
      Object.const_set(:Rails, rails_mod)
    end

    on_load_hooks = {}
    unless had_as
      as_mod = Module.new
      as_mod.define_singleton_method(:on_load) { |name, &blk| on_load_hooks[name] = blk }
      Object.const_set(:ActiveSupport, as_mod)
    end

    begin
      load File.expand_path("../lib/lyn/rails/railtie.rb", __dir__)
      assert defined?(Lyn::Rails::Railtie)

      Dir.mktmpdir do |dir|
        env_obj = Object.new
        env_obj.define_singleton_method(:development?) { true }
        ::Rails.define_singleton_method(:root) { dir }
        ::Rails.define_singleton_method(:env) { env_obj }

        used_mw = []
        mw_stack = Object.new
        mw_stack.define_singleton_method(:use) { |m| used_mw << m }
        fake_rails_app = Object.new
        fake_rails_app.define_singleton_method(:middleware) { mw_stack }

        # Run initializers WITHOUT lyn.json (hits default Rails paths branch)
        Lyn::Rails::Railtie.initializers.each do |name, blk|
          name == "lyn_ruby.configure" ? blk.call(fake_rails_app) : blk.call
        end
        assert_includes used_mw, Lyn::Rails::Middleware
        assert_equal %w[app/views/lyn app/components], Lyn.config.sources

        # Run configure initializer WITH lyn.json (hits lyn.json loading branch)
        File.write(File.join(dir, "lyn.json"), JSON.generate(
          "sources" => ["custom_ui"], "pages" => "custom_ui/pages", "cache" => ".cache", "navigation" => "ssr"
        ))
        cfg_init = Lyn::Rails::Railtie.initializers.find { |n, _| n == "lyn_ruby.configure" }.last
        cfg_init.call(fake_rails_app)
        assert_equal ["custom_ui"], Lyn.config.sources
        assert_equal "ssr", Lyn.config.navigation

        # Execute ActiveSupport.on_load blocks for :action_view and :action_controller
        av_cls = Class.new
        ac_cls = Class.new do
          def self.around_actions
            @around_actions ||= []
          end

          def self.around_action(sym)
            around_actions << sym
          end
        end
        av_cls.class_eval(&on_load_hooks[:action_view]) if on_load_hooks[:action_view]
        ac_cls.class_eval(&on_load_hooks[:action_controller]) if on_load_hooks[:action_controller]
        assert_includes av_cls.included_modules, Lyn::Rails::ViewHelpers
        assert_includes ac_cls.included_modules, Lyn::Rails::ControllerConcern
        assert_includes ac_cls.around_actions, :_with_lyn_request_context

        # Exercise ControllerConcern: _with_lyn_request_context, redirect_to, render, fallback hash
        make_project(dir, {
          "ui/pages/index.lynr" => <<~'LYNR'
            def HelloCard
              return (<p>Hello Rails</p>)
            end

            def RedirectCard
              Page.redirect("/login", status: 302)
              return (<p>Going</p>)
            end
          LYNR
        })
        Lyn.configure { |c| c.root = dir; c.sources = ["ui"]; c.pages_dir = "ui/pages" }

        ctrl_with_methods = ac_cls.new
        rendered_opts = nil
        redirected_opts = nil
        ctrl_with_methods.define_singleton_method(:render) { |**kw| rendered_opts = kw }
        ctrl_with_methods.define_singleton_method(:redirect_to) { |url, **kw| redirected_opts = [url, kw] }

        ctrl_with_methods.send(:_with_lyn_request_context) do
          ctrl_with_methods.render_lyn("HelloCard")
          assert_includes rendered_opts[:html], "Hello Rails"
          ctrl_with_methods.render_lyn("RedirectCard")
          assert_equal ["/login", { status: 302 }], redirected_opts
        end

        ctrl_plain = ac_cls.new
        redir_hash = ctrl_plain.render_lyn("RedirectCard")
        assert_equal({ redirect: "/login", status: 302 }, redir_hash)

        # Middleware Warden auto-wiring (line 27)
        app = Lyn::Http::App.from_config(dir, hot: false)
        warden = Object.new
        warden.define_singleton_method(:user) { { "id" => 99, "name" => "WardenUser" } }
        mw = Lyn::Rails::Middleware.new(->(_e) { [200, {}, ["rails"]] }, lyn_app: app)
        mw.call("PATH_INFO" => "/_lyn/assets/lyn.js", "REQUEST_METHOD" => "GET", "warden" => warden)
        assert app.project.config.auth_resolver
        req_w = Lyn::Http::Request.new({ "warden" => warden })
        assert_equal 99, app.project.config.auth_resolver.call(req_w)["id"]
      end
    ensure
      Lyn::Rails.send(:remove_const, :Railtie) if Lyn::Rails.const_defined?(:Railtie, false)
      Object.send(:remove_const, :Rails) unless had_rails
      Object.send(:remove_const, :ActiveSupport) unless had_as
    end
  end

  def test_runtime_helpers_context_live_page_zindex_component_handler_raw_html_uploaded_request_tester
    # 1. Runtime::Helpers (env, dispatch_job, job_progress, emit_event, raw_html, z_index_release, live_notify, navigate, validate)
    helper_host = Object.new
    helper_host.extend(Lyn::Runtime::Helpers)

    assert_equal "def", helper_host.env("MISSING_LYN_KEY_XYZ", "def")
    jid = helper_host.dispatch_job("bg_task", { "x" => 1 })
    assert_equal "bg_task", helper_host.job_progress(jid)["name"]
    events_seen = []
    Lyn::Events.on("ping") { |p| events_seen << p }
    helper_host.emit_event("ping", { "ok" => true })
    assert_equal [{ "ok" => true }], events_seen

    rh = helper_host.raw_html("<b>ok</b>")
    assert rh.html_safe?
    assert_equal "<b>ok</b>", rh.to_s

    z1 = helper_host.z_index_next(:modal)
    assert_nil helper_host.z_index_release(:modal, z1)
    assert_equal z1, helper_host.z_index_next(:modal)

    ev = helper_host.live_notify("ch", { "a" => 1 })
    assert_equal "ch", ev.channel
    assert_nil helper_host.navigate("/home")

    # validate errors for string, int, min numeric, max string, max numeric
    verr = assert_raises(Lyn::ValidationError) do
      helper_host.validate(
        { "s" => 123, "i" => "abc", "nmin" => 2, "smax" => "toolong", "nmax" => 99 },
        { "s" => "string", "i" => "int", "nmin" => "min:5", "smax" => "max:3", "nmax" => "max:10" }
      )
    end
    assert_includes verr.errors["s"], "must be a string"
    assert_includes verr.errors["i"], "must be an integer"
    assert_includes verr.errors["nmin"], "must be at least 5"
    assert_includes verr.errors["smax"], "must be at most 3 characters"
    assert_includes verr.errors["nmax"], "must be at most 10"

    # 2. Runtime::ContextStore (define & exposed?)
    Lyn::Runtime::ContextStore.define(:secret, default: "s", server_only: true)
    Lyn::Runtime::ContextStore.define(:guarded, default: "g", guard: ->(u) { u == :ok })
    Lyn::Runtime::ContextStore.define(:open_ctx, default: "o")
    assert Lyn::Runtime::ContextStore.exposed?(:unregistered)
    refute Lyn::Runtime::ContextStore.exposed?(:secret)
    assert Lyn::Runtime::ContextStore.exposed?(:guarded, user: :ok)
    refute Lyn::Runtime::ContextStore.exposed?(:guarded, user: :no)
    assert Lyn::Runtime::ContextStore.exposed?(:open_ctx)
    assert_equal "o", Lyn::Runtime::ContextStore.read(:open_ctx)

    # 3. Runtime::LiveHub (SSE queue push & rescue, 2-arity guard)
    Lyn::Runtime::LiveHub.channel("room:*") { |u, ch| u == "u1" && ch == "room:42" }
    assert Lyn::Runtime::LiveHub.authorized?("room:42", user: "u1")
    refute Lyn::Runtime::LiveHub.authorized?("room:42", user: "u2")

    q_ok = ::Thread::Queue.new
    q_bad = Object.new
    q_bad.define_singleton_method(:push) { |_| raise RuntimeError, "closed queue" }
    Lyn::Runtime::LiveHub.register_sse_queue(q_ok)
    Lyn::Runtime::LiveHub.register_sse_queue(q_bad)
    Lyn::Runtime::LiveHub.notify("room:42", "hi")
    assert_equal "hi", q_ok.pop(true).payload
    Lyn::Runtime::LiveHub.unregister_sse_queue(q_ok)
    Lyn::Runtime::LiveHub.unregister_sse_queue(q_bad)

    # 4. Runtime::Page (meta with name & property, status, path)
    Lyn::Runtime::Page.reset!(path: "/init")
    Lyn::Runtime::Page.meta(name: "desc", content: "hi")
    Lyn::Runtime::Page.meta(name: "og", property: "og:title", content: "T")
    assert_equal 200, Lyn::Runtime::Page.status
    Lyn::Runtime::Page.status(201)
    assert_equal 201, Lyn::Runtime::Page.status
    assert_equal "/init", Lyn::Runtime::Page.path
    Lyn::Runtime::Page.path("/updated")
    assert_equal "/updated", Lyn::Runtime::Page.path

    # 5. Runtime::ComponentContext (json_safe?, wrap_island without root tag, unknown component)
    assert Lyn::Runtime::ComponentContext.json_safe?([1, { a: "b" }])
    refute Lyn::Runtime::ComponentContext.json_safe?(Object.new)
    wrapped = Lyn::Runtime::ComponentContext.wrap_island("hi", id: "i1", component: "X", state: {}, props: {}, live: {}, has_root_tag: false)
    assert_includes wrapped.to_s, '<div data-pe-id="i1"'
    Lyn::Runtime::ComponentContext.reset!(resolver: nil)
    assert_raises(Lyn::Error) { Lyn::Runtime::ComponentContext.call_component("MissingComp", Module.new, {}) }

    # 6. Runtime::Handler::NOOP & Http::Response.text
    assert_nil Lyn::Runtime::Handler::NOOP.call(1, 2)
    txt_res = Lyn::Http::Response.text("plain", status: 200)
    assert_equal "text/plain; charset=utf-8", txt_res.headers["content-type"]

    # 7. Http::UploadedFile (extension, validate! errors, save_to, to_h)
    up = Lyn::Http::UploadedFile.new(field_name: "avatar", filename: "photo.JPG", content_type: "image/png", bytes: "\x89PNG\r\n\x1A\n123456".b)
    assert_equal "jpg", up.extension
    assert_equal "photo.JPG", up.to_h["filename"]
    assert_raises(Lyn::ValidationError) { up.validate!(max_bytes: 2) }
    assert_raises(Lyn::ValidationError) { up.validate!(mimes: ["text/plain"]) }
    assert_raises(Lyn::ValidationError) { up.validate!(extensions: ["png"]) }
    Dir.mktmpdir do |dir|
      dest = File.join(dir, "sub/saved.bin")
      assert_equal dest, up.save_to(dest)
      assert_equal up.read, File.binread(dest)
    end

    # 8. Http::Request edge cases (invalid IPs, invalid Origin URI, invalid query, invalid JSON, fallback file, bad trusted_proxy CIDR)
    req_bad = Lyn::Http::Request.new({
      "REQUEST_METHOD" => "POST",
      "PATH_INFO" => "/",
      "QUERY_STRING" => "a=\xFF".dup.force_encoding("UTF-8"),
      "REMOTE_ADDR" => "not-an-ip",
      "HTTP_ORIGIN" => "http://[invalid",
      "HTTP_HOST" => "localhost",
      "CONTENT_TYPE" => "application/json",
      "rack.input" => StringIO.new("{bad json")
    })
    req_bad.trusted_proxies = ["not-a-cidr", "127.0.0.0/8"]
    refute req_bad.trusted_proxy?("not-an-ip")
    assert req_bad.trusted_proxy?("127.0.0.1")
    refute req_bad.loopback_peer?
    assert req_bad.cross_site?
    assert_equal({}, req_bad.query)
    # Not JSON: a 400, not a nil that looks like an empty body
    assert_equal 400, assert_raises(Lyn::RpcError) { req_bad.json }.status

    # file("other") falls back to first uploaded file
    req_mp = Lyn::Http::Request.build(
      method: "POST",
      path: "/u",
      headers: { "Content-Type" => "multipart/form-data; boundary=B1" },
      body: "--B1\r\nContent-Disposition: form-data; name=\"first\"; filename=\"a.txt\"\r\nContent-Type: text/plain\r\n\r\nhi\r\n--B1--\r\n"
    )
    assert_equal "a.txt", req_mp.file("nonexistent").filename

    # 9. Testing::TestResponse failure assertions & JSON path traversal
    tr = Lyn::Testing::TestResponse.new(Lyn::Http::Response.json({ "ok" => true, "items" => [{ "name" => "A" }] }, status: 201))
    assert_raises(Lyn::Testing::AssertionError) { tr.assert_ok }
    assert_raises(Lyn::Testing::AssertionError) { tr.assert_see("missing") }
    assert_raises(Lyn::Testing::AssertionError) { tr.assert_dont_see("items") }
    tr.assert_json_path("items.0.name", "A")
    assert_raises(Lyn::Testing::AssertionError) { tr.assert_json_path("ok.deep", "nope") }
  end
end
