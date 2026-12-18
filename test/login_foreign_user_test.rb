# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../lib/lyn_rails"

# Auth.login keeps a reference to a row of the users table only for a user that is that row. Anyone else with the same
# id (a provider's profile, another system's user) stays who they are.
class LoginForeignUserTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("lyn-login")
    Lyn::Db.reset!
    Lyn::Db.connect(File.join(@dir, "app.sqlite3"))
    Lyn::Db.connection.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT, role TEXT, password_hash TEXT)")
    Lyn::Db.table("users").insert("id" => 7, "email" => "ana@example.test", "role" => "admin", "password_hash" => "x")
  end

  def teardown
    Lyn::Db.reset!
    FileUtils.rm_rf(@dir)
  end

  def next_request(user)
    Lyn::Auth.send(:resolve_session, Lyn::Auth.send(:session_payload, Lyn::Auth.send(:public_user, user)))
  end

  def test_a_row_is_loaded_again_on_the_next_request
    row = Lyn::Db.table("users").where("id", 7).first
    assert_equal "admin", next_request(row)["role"]
    payload = Lyn::Auth.send(:session_payload, row)
    Lyn::Db.table("users").where("id", 7).update("role" => "guest")
    assert_equal "guest", Lyn::Auth.send(:resolve_session, payload)["role"], "a changed role counts at once"
    Lyn::Db.table("users").where("id", 7).delete
    assert_nil Lyn::Auth.send(:resolve_session, payload), "a deleted account is out"
  end

  def test_some_columns_of_a_row_are_enough
    assert_equal "admin", next_request({ "id" => 7, "email" => "ana@example.test" })["role"]
  end

  def test_another_user_with_the_id_of_a_row_stays_who_they_are
    [
      { "id" => "7", "email" => "ben@example.test", "name" => "Ben" },
      { "id" => 7, "email" => "ben@example.test" },
      { "id" => "7", "email" => "ana@example.test" },
      { "id" => 7, "name" => "Ben", "avatar" => nil },
      { "id" => 7, "email" => nil }
    ].each do |user|
      seen = next_request(user)
      assert_nil seen["role"], user.inspect
      assert_equal user["id"], seen["id"], user.inspect
    end
  end
end
