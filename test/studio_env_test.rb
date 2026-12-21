# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require_relative "../lib/lyn_ruby"

# Studio's Environment view: a secret arrives with its middle hidden; Unmask and Copy fetch the full value from
# POST /_lyn/studio/api/env/reveal, which gives only values loaded from .env files.
class StudioEnvTest < Minitest::Test
  B = "\u2022" * 8
  SECRET = "sk_live_0123456789abcdef3f9a"

  def setup
    @dir = Dir.mktmpdir("lyn-studio-env")
    @env = ENV.to_h
    %w[LYN_ENV APP_ENV RACK_ENV RAILS_ENV].each { |k| ENV.delete(k) }
    FileUtils.mkdir_p(File.join(@dir, "ui/pages"))
    File.write(File.join(@dir, "lyn.json"), JSON.generate("sources" => ["ui"], "pages" => "ui/pages"))
    File.write(File.join(@dir, "ui/pages/index.lynr"), "def Index\n  <p>hi</p>\nend\n")
    File.write(File.join(@dir, ".env"), <<~ENVFILE)
      STUDIO_T_API_KEY=#{SECRET}
      STUDIO_T_DB_PASSWORD=hunter2
      STUDIO_T_EMPTY_TOKEN=
      STUDIO_T_MODE=local
      STUDIO_T_NAME=café
      STUDIO_T_REDIS=redis://:pa55word@localhost:6379
    ENVFILE
    Lyn::Env.reset_loaded!
    Lyn::Env.load(File.join(@dir, ".env"), overwrite: true)
    ENV["LYN_STUDIO_T_SECRET"] = "process-only-secret-value-123"
    cfg = Lyn::Config.load_file(@dir)
    cfg.hot_reload = false
    cfg.error_logger = nil
    cfg.studio = true
    @app = Lyn::Http::App.new(Lyn::Project.new(cfg))
  end

  def teardown
    Lyn::Env.reset_loaded!
    ENV.replace(@env)
    FileUtils.rm_rf(@dir)
  end

  def call(method, path, headers: {}, body: "")
    @app.handle(Lyn::Http::Request.build(method: method, path: "/_lyn/studio#{path}", headers: { "Host" => "localhost" }.merge(headers),
                                         body: body, remote_addr: "127.0.0.1"))
  end

  def reveal(key = "STUDIO_T_API_KEY", method: "POST", headers: {})
    call(method, "/api/env/reveal", headers: { "Content-Type" => "application/json" }.merge(headers), body: JSON.generate("key" => key))
  end

  def test_mask_middle_by_character
    assert_equal "sk_l#{B}3f9a", Lyn::Env.mask_middle(SECRET)
    assert_equal "ab#{B}yz", Lyn::Env.mask_middle("abcdefxyz" + "yz")
    assert_equal "ab#{B}gh", Lyn::Env.mask_middle("abcdefgh")
    assert_equal "abcd#{B}mnop", Lyn::Env.mask_middle("abcdefghijklmnop")
    assert_equal B, Lyn::Env.mask_middle("short")
    assert_equal "éé#{B}üü", Lyn::Env.mask_middle("ééabcdefüü")
    assert_equal "éé#{B}üü", Lyn::Env.mask_middle("ééabcdefüü".b), "a UTF-8 byte string is masked by character too"
    assert_equal B, Lyn::Env.mask_middle("ééé")
  end

  def test_loaded_ignores_the_process_environment
    assert_equal SECRET, Lyn::Env.loaded("STUDIO_T_API_KEY")
    assert_nil Lyn::Env.loaded("PATH")
    assert_nil Lyn::Env.loaded("LYN_STUDIO_T_SECRET")
  end

  def test_overview_never_carries_a_full_secret
    res = call("GET", "/api/overview")
    assert_equal 200, res.status
    body = res.body_string.dup.force_encoding(Encoding::UTF_8)
    rows = JSON.parse(body)["env"].to_h { |r| [r["key"], r] }
    assert rows["STUDIO_T_API_KEY"]["masked"]
    assert_equal "sk_l#{B}3f9a", rows["STUDIO_T_API_KEY"]["value"]
    assert rows["STUDIO_T_API_KEY"]["fromFile"]
    assert_equal B, rows["STUDIO_T_DB_PASSWORD"]["value"]
    assert_equal "•••••••• (redacted)", rows["STUDIO_T_EMPTY_TOKEN"]["value"]
    refute rows["STUDIO_T_MODE"]["masked"]
    assert_equal "local", rows["STUDIO_T_MODE"]["value"]
    assert_equal "café", rows["STUDIO_T_NAME"]["value"]
    assert_equal "redis://••••@localhost:6379", rows["STUDIO_T_REDIS"]["value"], "a URL password is hidden"
    assert rows["STUDIO_T_REDIS"]["masked"], "... and the row can be unmasked"
    assert rows["LYN_STUDIO_T_SECRET"]["masked"]
    refute rows["LYN_STUDIO_T_SECRET"]["fromFile"]
    [SECRET, "hunter2", "pa55word", "process-only-secret-value-123"].each { |full| refute_includes body, full }
  end

  def test_reveal_and_its_guards
    shown = reveal(headers: { "X-Lyn-Studio" => "1" })
    assert_equal 200, shown.status
    assert_equal SECRET, JSON.parse(shown.body_string)["value"]
    assert_equal "café", JSON.parse(reveal("STUDIO_T_NAME", headers: { "X-Lyn-Studio" => "1" }).body_string.dup.force_encoding(Encoding::UTF_8))["value"]
    assert_equal 405, reveal(method: "GET", headers: { "X-Lyn-Studio" => "1" }).status
    assert_equal 403, reveal.status
    assert_equal 403, reveal(headers: { "X-Lyn-Studio" => "1", "Sec-Fetch-Site" => "cross-site" }).status
    assert_equal 403, reveal(headers: { "X-Lyn-Studio" => "1", "Origin" => "https://evil.example" }).status
    assert_equal 404, reveal("PATH", headers: { "X-Lyn-Studio" => "1" }).status
    assert_equal 404, reveal("LYN_STUDIO_T_SECRET", headers: { "X-Lyn-Studio" => "1" }).status
    assert_equal 404, reveal("", headers: { "X-Lyn-Studio" => "1" }).status
  end

  def test_page_has_unmask_and_copy
    page = call("GET", "/").body_string
    assert_includes page, "env/reveal"
    assert_includes page, "Unmask"
    assert_includes page, "execCommand('copy')"
  end
end
