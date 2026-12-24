# frozen_string_literal: true

require_relative "support/parity_app"

# An administrator behind a thousand customers: a person is found by role, id or address, never among "the first N"
class BehindAThousandTest < Minitest::Test
  include ParityApp

  MANY = 1100

  def people
    (1..MANY).map { |i| { "id" => i, "name" => "Customer #{i}", "email" => "c#{i}@example.com", "role" => "member" } } +
      [{ "id" => MANY + 1, "name" => "Ada", "email" => "ada@example.com", "role" => " Owner " }]
  end

  def check(app)
    page = admin(app, "GET", "/")
    assert_includes page.body_string, "devAccounts"
    offered = page.body_string.scan(/"email":"([^"]+)"/).flatten
    assert_equal ["ada@example.com"], offered, "the one-click sign-in"

    signed_in = admin(app, "POST", "/api/dev-login", { "userId" => (MANY + 1).to_s, "user_id" => (MANY + 1).to_s, "id" => (MANY + 1).to_s })
    assert_equal 200, signed_in.status, signed_in.body_string
    cookie = cookie_of(signed_in)
    refute_includes admin(app, "GET", "/", cookie: cookie).body_string, "devAccounts", "and it holds"

    found = studio(app, "impersonation/start", { "email" => "ada@example.com" })
    assert_equal [200, "Ada"], [found[0], found[1].dig("currentUser", "name")]
    assert_equal "Ada", Lyn::Permissions.inspect_user((MANY + 1).to_s).fetch("user")["name"]
  end

  def test_in_the_database
    app = make_app({}, {}, admin: {})
    users_table!([])
    Lyn::Db.connection.transaction { people.each { |row| Lyn::Db.table("users").insert(row.merge("password_hash" => password_hash)) } }
    check(app)
    assert_equal [], Lyn::Auth.impersonatable_accounts(5, roles: ["none"])
    Lyn::Db.connection.execute("ALTER TABLE users DROP COLUMN role")
    assert_equal [], Lyn::Auth.impersonatable_accounts(5, roles: ["owner"]), "a table without roles"
  end

  def test_from_the_apps_own_list
    app = make_app({}, {}, admin: { require_login: true })
    rows = people.map { |row| row.merge("password_hash" => password_hash) }
    Lyn::Auth.configure(users_provider: ->(limit) { rows.first(limit) })
    check(app)
    # (with a password too)
    assert_equal 200, admin(app, "POST", "/api/login", { "email" => "ada@example.com", "username" => "ada@example.com", "password" => "s3cret-pass" }).status
  end
end
