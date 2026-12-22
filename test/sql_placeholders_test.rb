# frozen_string_literal: true

require_relative "support/parity_app"

# Which column each placeholder of a statement belongs to: what the profiler hides goes by that.
class SqlPlaceholdersTest < Minitest::Test
  U = Lyn::Studio::SqlPlaceholders::UNKNOWN

  def columns(sql, count) = Lyn::Studio::SqlPlaceholders.columns(sql, count)

  def test_the_columns_of_placeholders
    {
      "INSERT INTO t (a, secret, b) VALUES (1, ?, ?)" => [%w[secret], %w[b]],
      "INSERT INTO t (a, secret) VALUES ('x, y (', ?), (?, NULL), (f(1, 2), lower(trim(?)))" => [%w[secret], %w[a], %w[secret]],
      "INSERT INTO users VALUES (?, ?)" => [[U], [U]],
      "INSERT INTO t (a) VALUES (?, ?)" => [%w[a], [U]],
      %(insert or ignore into main."t" (`a`, [secret]) values (?, ?) ON CONFLICT (a) DO UPDATE SET token = ?, b = excluded.b WHERE t.id = ?) => [%w[a], %w[secret], %w[token], %w[id]],
      "INSERT INTO t AS x (a, token) VALUES (?, ?) RETURNING id" => [%w[a], %w[token]],
      "INSERT INTO t (a, secret) SELECT id, ? FROM z WHERE q = ?" => [%w[secret], %w[q]],
      "INSERT INTO t SELECT ?, 1" => [[U]],
      "INSERT INTO t (a, b) VALUES ((SELECT id FROM s WHERE token = ?), ?)" => [%w[a token], %w[b]],
      "INSERT INTO t SET secret = ?, a = ?" => [%w[secret], %w[a]],
      "INSERT INTO t (a) VALUE (?)" => [%w[a]],
      "INSERT INTO t (a) VALUES ROW(?), ROW(?)" => [%w[a], %w[a]],
      "INSERT INTO t DEFAULT VALUES; UPDATE t SET a = ?" => [%w[a]],
      "INSERT INTO t VALUES (1); SELECT * FROM t WHERE (id = ?)" => [%w[id]],
      "REPLACE INTO t (secret) VALUES (?)" => [%w[secret]],
      "MERGE INTO t USING s ON t.id = s.id WHEN NOT MATCHED THEN INSERT (id, secret) VALUES (?, ?)" => [%w[id], %w[secret]],
      "UPDATE t SET token = ?, name = ? WHERE id = ? AND ? = password LIMIT ?" => [%w[token], %w[name], %w[id], %w[password], []],
      "SELECT * FROM tokens WHERE tokens.id IN (?, ?) AND LOWER(token) = ? OR secret BETWEEN ? AND ? AND a LIKE ?" => [%w[id], %w[id], %w[token], %w[secret], %w[secret], %w[a]],
      "SELECT * FROM t WHERE (a = ? AND token = ?) OR (token, id) IN ((?, ?), (?, ?))" => [%w[a], %w[token], *([%w[token id]] * 4)],
      "SELECT * FROM t WHERE COALESCE(?, 'x') = token AND a = ?" => [%w[token], %w[a]],
      "SELECT x FROM y WHERE note = 'it''s ?' AND a = ? -- token ?\n/* ? */ AND \"b?\" = $$ ? $$ AND c = ?" => [%w[a], %w[c]],
      "SELECT x FROM y WHERE note = 'it\\'s ?' AND token = ?" => [%w[token]],
      "SELECT 'c:\\' , ? FROM y" => [[]],
      "SELECT ? ) ( ?" => [[], []],
      # An array is one value of its row, and only what [ opened is closed by ]
      "INSERT INTO t (a, tags, secret) VALUES (1, ARRAY[?, ?], ?), (ARRAY[1, 2], ?], ?)" => [%w[tags], %w[tags], %w[secret], %w[tags], %w[secret]],
      "INSERT INTO t (a, secret, b) SELECT 1, ?, ? FROM u WHERE id = ? UNION ALL SELECT ?, ?, 3" => [%w[secret], %w[b], %w[id], %w[a], %w[secret]],
      "INSERT INTO t (a, secret) (SELECT ?, ? UNION SELECT (SELECT ?), ?)" => [%w[a], %w[secret], %w[a], %w[secret]],
      "INSERT INTO t (a, secret) WITH u AS (SELECT 1 WHERE n = ?) SELECT 1, ? FROM (SELECT ?) u" => [%w[n u], %w[secret], %w[u]],
      "INSERT INTO t (a, secret) WITH RECURSIVE u AS (SELECT 1) SELECT 1, ? FROM u" => [%w[secret]],
      "SELECT x FROM y WHERE a = $x$ ? $$ ? $x$ AND b = ?" => [%w[b]],
      "é = ?" => [%w[é]],
      "" => []
    }.each { |sql, found| assert_equal found, columns(sql, found.length), sql }
  end

  # Misread, wrong or too long: nothing is said, so that no text is shown
  def test_what_cannot_be_told
    assert_equal [[U], [U]], columns("SELECT ? FROM t", 2)
    assert_equal [[U]], columns("SELECT ?, 'open FROM t", 1)
    assert_equal [[U]], columns("UPDATE t SET a = ? #{'-' * 200_000}", 1)
    assert_equal [], columns("SELECT ?", 0)
    assert_equal [[U], [U]], columns("UPDATE t SET a = $$ open, token = ? WHERE id = ?", 2)
    names = ->(n) { (1..n).map { |i| "a#{i}" } }
    assert_equal [names.(100)], columns("SELECT 1 WHERE #{names.(100).join(' + ')} = ?", 1)
    assert_equal [[U]], columns("SELECT 1 WHERE #{names.(101).join(' + ')} = ?", 1)
  end

  # Statements made to be slow: a request must not wait for its profile. (None of these takes a second; each took many, or
  # would)
  def test_no_statement_takes_long
    many = (1..13_000).map { |i| "a#{i}" }
    { "(" * 190_000 + " ?" => [U], "VALUES (" + "(" * 190_000 + " ?" => [U], "x" + "[a" * 95_000 + " ?" => [U], many.map { |n| "$#{n}$ " }.join + "?" => [U],
      "(" * 400 + "a = ?" + ")" * 400 => ["a"], "SELECT #{many.join(' = ? + ')} = ?" => [U], "/*" * 90_000 + " ?" => nil, '"a' * 90_000 + " ?" => ["a"],
      "(" * 499 + "?," * 90_000 + "1" => [], "SELECT #{'a = ? + ' * 20_000}1" => ["a"],
      "SELECT * FROM t WHERE token IN (#{'?,' * 65_000}1)" => ["token"] }.each do |sql, last|
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      found = columns(sql, last.nil? ? 0 : sql.count("?"))
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - start, :<, 10, sql[0, 40]
      last.nil? ? assert_empty(found) : assert_equal(last, found.last, sql[0, 40])
    end
  end

  def test_the_profiler_hides_by_them
    profiler = Lyn::RequestProfiler.new
    shown = lambda do |sql, values|
      profiler.send(:redact_query, { "sql" => sql, "bindings" => values }, {})["bindings"]
    end
    assert_equal [Lyn::RequestProfiler::MASK, "b"], shown.("INSERT INTO t (a, secret, b) VALUES (1, ?, ?)", %w[hunter2 b])
    assert_equal [Lyn::RequestProfiler::MASK, 5, nil], shown.("INSERT INTO users VALUES (?, ?, ?)", ["hunter2", 5, nil])
    assert_equal ["a", 3], shown.("SELECT * FROM t WHERE name = ? LIMIT ?", ["a", 3])
    assert_equal [Lyn::RequestProfiler::MASK], shown.("UPDATE users SET api_key = ?", [123_456])
  end
end
