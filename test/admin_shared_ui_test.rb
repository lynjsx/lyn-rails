# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "digest"
require "open3"
require_relative "../lib/lyn_ruby"

# The Admin Console serves the shared pages of every Lyn port (lib/lyn/ui, copies of lyn-php's src/Dev/ui) and answers
# their API as lyn-php's docs/studio-api.md says.
class AdminSharedUiTest < Minitest::Test
  # SHA-256 of the shared files: the same in every Lyn port. Never edit a copy: change lyn-php's file, copy it to every
  # port and update these.
  SHARED_FILES = {
    "studio.html" => "3776d6deeff10f5fd40b8dc81bd443c0c27f824defcc4ae16db61a1179f2940d",
    "studio-graph.js" => "69291bbca5b3c031b65b1c10d7aaad0e07db6b8586d3515fb286b7e72dd87d3c",
    "admin.html" => "e927c948e6e49327b034ca443c6d42137931a48a15de495912d6897e5975b58a",
    "admin-login.html" => "6bf88d207a20a44813e0b7640e2326c5bbe7a8d5819b4a17a820387a6501e530",
    "admin-forbidden.html" => "c0b658c5f8856905640bf945a088e5dd4a6d3075995d7f436e794ab0940e8bcc"
  }.freeze
  ADMIN_FILES = %w[admin.html admin-login.html admin-forbidden.html].freeze
  # lyn-php's copies, when the checkout sits next to this one (not on CI)
  PHP_UI_DIR = ENV["LYN_PHP_UI_DIR"] || File.expand_path("../../parity-php/src/Dev/ui", __dir__)

  DOC_SECTIONS = %w[quickstart discovery attributes groups types fields csv rbac security].freeze
  TEXT_KEYS = %w[emptyTitle emptyIntro emptyCode discoveryAttribute discoveryRegistered groupSnippet permissionAttr
                 rbacDbWarn rbacNoPermissions].freeze
  ITEM_KEYS = %w[id kind group groupSlug groupOrder type title description icon order ability method path fn placeholders
                 hasUpload columns attributes source confirm danger autoLoad submitLabel discovery params].freeze
  PARAM_KEYS = %w[name label valueType input source required nullable default placeholder help options min max step
                  rows].freeze
  HOST = "127.0.0.1:4567"

  def setup
    Lyn.reset!
    Lyn::AdminPanel.reset_rate_limits!
    @saved_env = {}
    %w[LYN_ENV APP_ENV RAILS_ENV RACK_ENV LYN_ADMIN_USER LYN_ADMIN_EMAIL LYN_ADMIN_PASSWORD LYN_ADMIN_PASSWORD_HASH
       LYN_ADMIN_HOSTS].each do |k|
      @saved_env[k] = ENV[k]
      ENV.delete(k)
    end
    @dir = Dir.mktmpdir("lyn-admin-ui")
  end

  def teardown
    @saved_env.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    FileUtils.rm_rf(@dir)
    Lyn.reset!
    Lyn::AdminPanel.reset_rate_limits!
  end

  def make_app(extra_json = {}, files = {})
    FileUtils.mkdir_p(File.join(@dir, "ui/pages"))
    File.write(File.join(@dir, "lyn.json"), JSON.generate({ "sources" => ["ui"], "pages" => "ui/pages",
                                                            "navigation" => "ssr" }.merge(extra_json)))
    { "ui/pages/index.lynr" => "def Index\n  <p>Hi</p>\nend\n" }.merge(files).each do |rel, src|
      FileUtils.mkdir_p(File.dirname(File.join(@dir, rel)))
      File.write(File.join(@dir, rel), src)
    end
    Lyn::Http::App.from_config(@dir, hot: true)
  end

  def get(app, path, headers: {}, remote_addr: "127.0.0.1", admin: true)
    h = { "Host" => HOST }
    h["X-Lyn-Admin"] = "1" if admin
    app.handle(Lyn::Http::Request.build(method: "GET", path: path, headers: h.merge(headers), remote_addr: remote_addr))
  end

  def post(app, path, payload, headers: {}, remote_addr: "127.0.0.1")
    h = { "Host" => HOST, "Origin" => "http://#{HOST}", "Content-Type" => "application/json", "X-Lyn-Admin" => "1" }
    app.handle(Lyn::Http::Request.build(method: "POST", path: path, headers: h.merge(headers),
                                        body: JSON.generate(payload), remote_addr: remote_addr))
  end

  # Replaces a module method for the block (minitest/mock isn't always installed)
  def stubbing(mod, name, value)
    original = mod.method(name)
    mod.define_singleton_method(name) { |*_args, **_kw| value }
    yield
  ensure
    mod.define_singleton_method(name, original)
  end

  # The file with only its placeholders replaced, by plain String#gsub
  def expected_page(file, values)
    page = Lyn::PortInfo.ui_file(file)
    values.each { |k, v| page = page.gsub(k, v) }
    page
  end

  def assert_page(file, values, html)
    placeholders = Lyn::PortInfo.ui_file(file).scan(/__[A-Z_]+__/).uniq.sort
    assert_equal placeholders, values.keys.sort, "#{file}: the documented placeholders"
    assert_equal expected_page(file, values), html
    placeholders.each { |ph| refute_includes html, ph, "#{file}: #{ph} left in the page" }
  end

  def assert_admin_headers(res)
    assert_equal "no-store", res.headers["cache-control"]
    assert_equal "nosniff", res.headers["x-content-type-options"]
    assert_equal "DENY", res.headers["x-frame-options"]
    assert_equal "frame-ancestors 'none'", res.headers["content-security-policy"]
    assert_equal "same-origin", res.headers["cross-origin-resource-policy"]
    assert_equal "no-referrer", res.headers["referrer-policy"]
  end

  # --- The shared files ---------------------------------------------------------------------------------------------

  def test_shared_files_have_the_known_hashes
    SHARED_FILES.each do |file, sha|
      path = File.join(Lyn::PortInfo::UI_DIR, file)
      assert File.file?(path), "missing #{path}"
      assert_equal sha, Digest::SHA256.file(path).hexdigest, "#{file} differs from lyn-php's: copy it again, never edit it"
    end
  end

  def test_shared_files_equal_lyn_php_copies
    skip "lyn-php checkout not found at #{PHP_UI_DIR} (set LYN_PHP_UI_DIR); the hard-coded hashes are checked instead" unless File.directory?(PHP_UI_DIR)
    SHARED_FILES.each_key do |file|
      assert_equal Digest::SHA256.file(File.join(PHP_UI_DIR, file)).hexdigest,
                   Digest::SHA256.file(File.join(Lyn::PortInfo::UI_DIR, file)).hexdigest, file
    end
  end

  def test_script_json_escapes_for_script_tags
    assert_equal '"/_lyn/admin"', Lyn::PortInfo.script_json("/_lyn/admin")
    assert_equal '"\u003C/script\u003E\u0026\u0027\u0022"', Lyn::PortInfo.script_json(%q(</script>&'"))
    assert_equal '{"a\u003C":["x\\\\\u0022"]}', Lyn::PortInfo.script_json({ "a<" => ['x\\"'] })
    assert_equal({ "a<" => ['x\\"'] }, JSON.parse(Lyn::PortInfo.script_json({ "a<" => ['x\\"'] })))
    # One pass: a value holding another placeholder's name stays as it is
    assert_equal "__B__ b", Lyn::PortInfo.fill("__A__ __B__", "__A__" => "__B__", "__B__" => "b")
  end

  # --- Served pages ---------------------------------------------------------------------------------------------------

  # An account's name can hold bytes that are not UTF-8: the page's script must not be left as `const LOGIN = ;`
  def test_script_json_and_titles_survive_invalid_utf_8
    [+"Zo\xEB", (+"Zo\xEB").b].each do |name|
      assert_equal %({"name":"Zo\uFFFD"}), Lyn::PortInfo.script_json({ "name" => name })
      assert_equal "Zo\uFFFD&lt;", Lyn::PortInfo.html_escape(name + "<")
    end
    assert_equal '{"n":null}', Lyn::PortInfo.script_json({ "n" => Float::NAN })
  end

  def test_console_page_is_the_shared_file
    app = make_app
    res = get(app, "/_lyn/admin", admin: false)
    assert_equal 200, res.status
    assert_includes res.headers["content-type"], "text/html"
    assert_admin_headers(res)
    assert_page("admin.html", { "__BASE_JSON__" => '"/_lyn/admin"', "__ADMIN_TITLE__" => "Lyn Admin",
                                "__ADMIN_PREFIX__" => "/_lyn/admin" }, res.body_string)
  end

  def test_title_and_prefix_are_escaped
    app = make_app
    app.admin(guard: ->(_req) { true }, title: %q(Ops <b>&"x'), prefix: "/ops/admin")
    res = get(app, "/ops/admin", admin: false)
    assert_equal 200, res.status
    assert_page("admin.html", { "__BASE_JSON__" => '"/ops/admin"', "__ADMIN_TITLE__" => "Ops &lt;b&gt;&amp;&quot;x&#39;",
                                "__ADMIN_PREFIX__" => "/ops/admin" }, res.body_string)
    schema = JSON.parse(get(app, "/ops/admin/api/schema").body_string)
    assert_equal %q(Ops <b>&"x'), schema["title"]
    assert_equal "/ops/admin", schema["prefix"]
  end

  def test_title_defaults_to_the_project_name
    app = make_app("name" => "Acme")
    assert_equal "Acme", app.project.config.name
    assert_equal "Acme Admin", JSON.parse(get(app, "/_lyn/admin/api/schema").body_string)["title"]
    app.admin(guard: ->(_req) { true })
    assert_equal "Acme Admin", JSON.parse(get(app, "/_lyn/admin/api/schema").body_string)["title"]
    app.admin(guard: ->(_req) { true }, title: "Back Office")
    assert_equal "Back Office", JSON.parse(get(app, "/_lyn/admin/api/schema").body_string)["title"]
  end

  def test_login_page_is_the_shared_file
    app = make_app
    app.admin(ability: "admin")
    res = get(app, "/_lyn/admin/login", admin: false)
    assert_equal 200, res.status
    assert_admin_headers(res)
    login_json = '{"studioUrl":"/_lyn/studio","devAccounts":[]}'
    assert_page("admin-login.html", { "__BASE_JSON__" => '"/_lyn/admin"', "__ADMIN_TITLE__" => "Lyn Admin",
                                      "__ADMIN_PREFIX__" => "/_lyn/admin", "__LOGIN_JSON__" => login_json },
                res.body_string)
    # The console itself shows the sign-in page to someone not signed in
    page = get(app, "/_lyn/admin", admin: false)
    assert_equal 200, page.status
    assert_equal res.body_string, page.body_string
    assert_equal "", app.handle(Lyn::Http::Request.build(method: "HEAD", path: "/_lyn/admin/login",
                                                         headers: { "Host" => HOST }, remote_addr: "127.0.0.1")).body_string
  end

  def test_login_page_lists_dev_admin_accounts_as_strings
    app = make_app
    accounts = [{ "id" => 7, "name" => "Ada <Admin>", "email" => "ada@example.com", "role" => "admin" },
                { "id" => 8, "name" => "Bob", "email" => "bob@example.com", "role" => "member" }]
    stubbing(Lyn::Auth, :impersonatable_accounts, accounts) do
      html = get(app, "/_lyn/admin/login", admin: false).body_string
      login = { "studioUrl" => "/_lyn/studio",
                "devAccounts" => [{ "id" => "7", "name" => "Ada <Admin>", "email" => "ada@example.com", "role" => "admin" }] }
      assert_page("admin-login.html", { "__BASE_JSON__" => '"/_lyn/admin"', "__ADMIN_TITLE__" => "Lyn Admin",
                                        "__ADMIN_PREFIX__" => "/_lyn/admin",
                                        "__LOGIN_JSON__" => Lyn::PortInfo.script_json(login) }, html)
      assert_includes html, 'Ada \u003CAdmin\u003E'
      refute_includes html, "bob@example.com"
      # Not from another address: no accounts
      remote = get(app, "/_lyn/admin/login", admin: false, remote_addr: "203.0.113.9")
      assert_equal 403, remote.status
    end
  end

  def test_forbidden_page_is_the_shared_file
    app = make_app
    app.admin(guard: ->(_req) { false })
    res = get(app, "/_lyn/admin", admin: false)
    assert_equal 403, res.status
    assert_admin_headers(res)
    assert_page("admin-forbidden.html", { "__BASE_JSON__" => '"/_lyn/admin"', "__ADMIN_TITLE__" => "Lyn Admin",
                                          "__REASON__" => "Your request was rejected by the configured admin guard." },
                res.body_string)
    api = get(app, "/_lyn/admin/api/schema")
    assert_equal 403, api.status
    assert_equal({ "ok" => false, "error" => "Forbidden" }, JSON.parse(api.body_string))
  end

  def test_inline_scripts_of_the_pages_parse
    skip "node not found" unless system("node", "--version", out: File::NULL, err: File::NULL)
    app = make_app
    pages = { "admin" => get(app, "/_lyn/admin", admin: false).body_string }
    app.admin(ability: "admin")
    pages["login"] = get(app, "/_lyn/admin/login", admin: false).body_string
    app.admin(guard: ->(_req) { false })
    pages["forbidden"] = get(app, "/_lyn/admin", admin: false).body_string
    pages.each do |name, html|
      scripts = html.scan(%r{<script>(.*?)</script>}m).flatten
      refute_empty scripts, name
      scripts.each_with_index do |js, i|
        path = File.join(@dir, "#{name}-#{i}.js")
        File.write(path, js)
        out, status = Open3.capture2e("node", "--check", path)
        assert status.success?, "#{name} script #{i}: #{out}"
      end
    end
  end

  # --- API ------------------------------------------------------------------------------------------------------------

  def test_schema_has_framework_features_text_and_complete_items
    app = make_app({}, "ui/api/admin.lynr" => <<~'LYNR')
      # Everyone on the team.
      admin group: "Users", type: Lyn::Admin::TABLE, title: "All Users", columns: %w[id name]
      auth "admin"
      rate_limit max: 5, per: 60
      route "/api/admin/users", method: "GET"
      def list_admin_users(search = "", limit = 10, ratio = 1.5, active = true, anything = nil)
        { "items" => [] }
      end
    LYNR
    stubbing(Lyn::Auth, :can?, true) do
      res = get(app, "/_lyn/admin/api/schema")
      assert_equal 200, res.status
      assert_admin_headers(res)
      schema = JSON.parse(res.body_string)
      assert_equal Lyn::PortInfo.framework, schema["framework"]
      assert_equal "lyn-ruby", schema["framework"]["id"]
      assert_equal ".lynr", schema["framework"]["fileExt"]
      assert_equal %w[groups login devLogin rbac rbac.inspect docs csv.import csv.export], schema["features"]
      assert_equal TEXT_KEYS.sort, schema["text"].keys.sort
      TEXT_KEYS.each { |k| refute_empty schema["text"][k].to_s, k }
      refute schema.key?("rubyVersion")
      %w[ok title prefix rpcPath studioUrl mode loggedIn loginAvailable user rbacSummary counts groups items].each do |k|
        assert schema.key?(k), "schema has #{k}"
      end
      assert_equal "dev-loopback", schema["mode"]
      assert_equal "/_lyn/studio", schema["studioUrl"]

      item = schema["items"].find { |it| it["fn"] == "list_admin_users" }
      refute_nil item
      assert_equal ITEM_KEYS.sort, (item.keys & ITEM_KEYS).sort
      assert_equal "endpoint:GET:/api/admin/users", item["id"]
      assert_equal "attribute", item["discovery"]
      assert_equal ['auth "admin"', "rate_limit max: 5, per: 60", 'admin group: "Users", type: "table"'], item["attributes"]
      types = item["params"].to_h { |p| [p["name"], p["valueType"]] }
      assert_equal({ "search" => "string", "limit" => "int", "ratio" => "float", "active" => "bool", "anything" => "mixed" }, types)
      item["params"].each do |p|
        assert_equal PARAM_KEYS.sort, (p.keys & PARAM_KEYS).sort
        assert_includes %w[int float bool string array mixed], p["valueType"]
      end
      schema["items"].each do |it|
        it["params"].each { |p| assert_includes %w[int float bool string array mixed], p["valueType"], "#{it['id']} #{p['name']}" }
      end
    end
  end

  def test_group_snippet_and_texts_are_ruby
    text = Lyn::PortInfo.admin_text
    %w[{name} {nameJson} {iconJson} {descriptionJson} {order} {nextOrder} {slug} {slugIdent}].each do |ph|
      assert_includes text["groupSnippet"], ph
    end
    filled = text["groupSnippet"].gsub(/\{(?:name|nameJson|iconJson|descriptionJson|order|nextOrder|slug|slugIdent)\}/,
                                       "{name}" => "Users", "{nameJson}" => '"Users"', "{iconJson}" => '"users"',
                                       "{descriptionJson}" => '""', "{order}" => "2", "{nextOrder}" => "30",
                                       "{slug}" => "users", "{slugIdent}" => "users")
    assert_includes filled, 'Lyn::Admin.group("Users", icon: "users", order: 2, description: "")'
    # Both samples are valid Ruby
    RubyVM::InstructionSequence.compile(filled)
    RubyVM::InstructionSequence.compile(text["emptyCode"])
  end

  def test_docs_has_nine_sections_in_ruby
    app = make_app
    res = get(app, "/_lyn/admin/api/docs")
    assert_equal 200, res.status
    assert_admin_headers(res)
    docs = JSON.parse(res.body_string)
    assert_equal true, docs["ok"]
    assert_equal DOC_SECTIONS, docs["sections"].map { |s| s["id"] }
    docs["sections"].each do |s|
      %w[label icon keywords html].each { |k| refute_empty s[k].to_s, "#{s['id']}.#{k}" }
      refute_includes s["html"], "${", s["id"]
      s["html"].scan(/\{\{([^}]*)\}\}/).flatten.each do |token|
        assert_match(/\A(icon:[a-z-]+:\d+|copy|prefix|rpcPath|mode|count:(total|endpoints|groups|rpcsAll)|widget:discoveryRows)\z/,
                     token, "#{s['id']}: unknown token {{#{token}}}")
      end
      refute_match(/#\[|\$app->|<\?php/, s["html"], "#{s['id']}: PHP left in the Ruby docs")
    end
    all = docs["sections"].map { |s| s["html"] }.join
    assert_includes all, "{{widget:discoveryRows}}"
    assert_includes all, "Lyn::Admin.register"
    assert_equal 405, post(app, "/_lyn/admin/api/docs", {}).status
  end

  # --- Guards ---------------------------------------------------------------------------------------------------------

  def test_guards
    app = make_app
    missing = get(app, "/_lyn/admin/api/schema", admin: false)
    assert_equal 403, missing.status
    assert_admin_headers(missing)
    assert_equal false, JSON.parse(missing.body_string)["ok"]
    assert_equal 403, get(app, "/_lyn/admin/api/schema", headers: { "Sec-Fetch-Site" => "cross-site" }).status
    assert_equal 403, get(app, "/_lyn/admin/api/schema", headers: { "Origin" => "https://evil.example" }).status
    assert_equal 403, post(app, "/_lyn/admin/api/login", { "email" => "a", "password" => "b" },
                           headers: { "Origin" => "https://evil.example" }).status
    bad_host = get(app, "/_lyn/admin/api/schema", headers: { "Host" => "evil.example:4567" })
    assert_equal 403, bad_host.status
    assert_equal false, JSON.parse(bad_host.body_string)["ok"]
    assert_equal 403, get(app, "/_lyn/admin", admin: false, headers: { "Host" => "evil.example" }).status
    assert_equal 403, get(app, "/_lyn/admin/api/schema", remote_addr: "203.0.113.42").status
    assert_equal 403, get(app, "/_lyn/admin", admin: false, remote_addr: "203.0.113.42").status
    assert_equal 200, get(app, "/_lyn/admin/api/schema").status
    assert_equal 404, get(app, "/_lyn/admin/api/nope").status
    assert_equal 404, get(app, "/_lyn/admin/elsewhere", admin: false).status
  end

  def test_login_rate_limit_per_address
    ENV["LYN_ADMIN_PASSWORD"] = "right-password"
    app = make_app
    app.admin
    10.times do
      assert_equal 401, post(app, "/_lyn/admin/api/login", { "email" => "admin", "password" => "wrong" },
                             remote_addr: "198.51.100.7").status
    end
    limited = post(app, "/_lyn/admin/api/login", { "email" => "admin", "password" => "right-password" },
                   remote_addr: "198.51.100.7")
    assert_equal 429, limited.status
    assert_operator limited.headers["retry-after"].to_i, :>=, 1
    assert_admin_headers(limited)
    assert_equal false, JSON.parse(limited.body_string)["ok"]
  end

  def test_login_rate_limit_per_account_spares_known_addresses
    ENV["LYN_ADMIN_PASSWORD"] = "right-password"
    app = make_app
    app.admin
    ok = post(app, "/_lyn/admin/api/login", { "email" => "admin", "password" => "right-password" }, remote_addr: "192.0.2.1")
    assert_equal 200, ok.status
    20.times do |i|
      assert_equal 401, post(app, "/_lyn/admin/api/login", { "email" => "admin", "password" => "guess#{i}" },
                             remote_addr: "203.0.113.#{i + 1}").status
    end
    limited = post(app, "/_lyn/admin/api/login", { "email" => "admin", "password" => "right-password" },
                   remote_addr: "203.0.113.200")
    assert_equal 429, limited.status
    assert_operator limited.headers["retry-after"].to_i, :>=, 1
    # The address that signed in to the account lately is not held up by the others
    assert_equal 200, post(app, "/_lyn/admin/api/login", { "email" => "admin", "password" => "right-password" },
                           remote_addr: "192.0.2.1").status
  end
end
