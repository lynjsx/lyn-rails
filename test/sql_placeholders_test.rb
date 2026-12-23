# frozen_string_literal: true

require_relative "support/parity_app"

# Which columns each placeholder of a statement belongs to: what the profiler hides goes by that. (The cases are those of
# lyn-php's tests/ProfilerTest.php.)
class SqlPlaceholdersTest < Minitest::Test
  Placeholders = Lyn::Studio::SqlPlaceholders
  U = Placeholders::UNKNOWN
  MASK = Lyn::RequestProfiler::MASK

  # [statement, the columns of each placeholder: a+b for one that belongs to two, ? where it isn't told]
  CASES = [
    ["INSERT INTO t (a, secret, b) VALUES (1, ?, ?)", "secret b"],
    ["INSERT INTO t (a, secret, b) VALUES ('x, (?', ?, NULL), (?, 'it''s', ?)", "secret a b"],
    ["INSERT INTO t (a, secret, b) VALUES (COALESCE(?, 1, 2), LOWER(?), ?)", "a secret b"],
    ["INSERT INTO t (a, b, secret) VALUES (?, -1.5e3, ?),(?,?,?)", "a secret a b secret"],
    ["INSERT INTO t (a, secret) VALUES (/* , ? */ 1, -- , ?\n ?)", "secret"],
    ["INSERT INTO t (a, tags, secret) VALUES (1, ARRAY[?, ?], ?)", "tags tags secret"],
    ["INSERT INTO t (a, secret) VALUES (CASE WHEN ? THEN 1 ELSE 2 END, ?)", "a secret"],
    ["INSERT INTO t (a, owner) VALUES (?, (SELECT id FROM u WHERE token = ?))", "a owner+token"],
    ["INSERT INTO \"my db\".\"my (t)\" (\"a, b\", \"secret\"\" (x)\") VALUES (1, ?)", "secret\" (x)"],
    ["INSERT INTO `s`.`t` (`a`, `VALUES`, `secret`) VALUES (1, 2, ?)", "secret"],
    ["INSERT INTO [dbo].[my t] ([a], [secret (x)]) OUTPUT inserted.id VALUES (1, ?)", "secret (x)"],
    ["insert\n into\tt(a,secret)values(1,?)", "secret"],
    ["INSERT INTO t (\"ключ\", пароль) VALUES (1, ?)", "пароль"],
    ["INSERT OR REPLACE INTO t (a, secret) VALUES (1, ?)", "secret"],
    ["INSERT IGNORE INTO t (a, secret) VALUE (1, ?)", "secret"],
    ["REPLACE INTO t (a, secret) VALUES (1, ?)", "secret"],
    ["INSERT INTO t AS x (a, secret) OVERRIDING SYSTEM VALUE VALUES (1, ?)", "secret"],
    ["INSERT INTO t (a, secret) VALUES (1, ?) ON CONFLICT (a) DO UPDATE SET b = ?, secret = excluded.secret, c = ? RETURNING id", "secret b c"],
    ["INSERT INTO t (a, secret) VALUES (1, ?) ON DUPLICATE KEY UPDATE a = VALUES(a), secret = ?, b = ?", "secret secret b"],
    ["INSERT INTO t SET a = ?, secret = ?", "a secret"],
    ["INSERT INTO t (a, secret, b) SELECT 1, ?, ? FROM u WHERE id = ? UNION ALL SELECT ?, ?, 3", "secret b id a secret"],
    ["INSERT INTO t (a, secret) (SELECT 1, ? FROM u WHERE id = ?)", "secret id"],
    ["WITH u AS (SELECT id FROM v WHERE n = ?) INSERT INTO t (a, secret) SELECT id, ? FROM u", "n secret"],
    ["INSERT INTO t (a, secret) WITH u AS (SELECT 1 WHERE n = ?) SELECT 1, ? FROM u", "n secret"],
    ["INSERT INTO a (x, y) VALUES (?, ?); UPDATE b SET z = ?", "x y z"],
    ["INSERT INTO t DEFAULT VALUES", ""],
    ["INSERT INTO t VALUES (1, ?, ?)", "? ?"],
    ["INSERT INTO t SELECT ?, ? FROM u WHERE id = ?", "? ? id"],
    ["INSERT INTO t (a) VALUES (?, ?)", "a ?"],
    ["INSERT INTO t", ""],
    ["INSERT", ""],
    ["MERGE INTO t USING (SELECT ? AS [a], ? AS [secret]) AS [s] ON (t.a = s.a) WHEN NOT MATCHED THEN INSERT ([a], [secret]) VALUES ([s].[a], ?);", "a secret secret"],
    ["MERGE INTO t USING (VALUES (1, ?, ?), (?, ?, ?)) AS s (a, secret, b) ON t.a = s.a", "secret b a secret b"],
    ["SELECT * FROM (VALUES (?, ?)) v", "? ?"],
    ["SELECT * FROM (VALUES ROW(?, 1), ROW(2, ?)) AS v (a, secret)", "a+? secret+?"],
    ["SELECT * FROM t WHERE a = 1 AND \"t\".\"secret\" = ? OR b <> ? LIMIT ? OFFSET ?", "secret b  "],
    ["SELECT * FROM t WHERE secret IN (?, ?) AND b NOT IN (?) AND c NOT LIKE ? AND ? < d", "secret secret b c d"],
    ["SELECT * FROM t WHERE secret BETWEEN ? AND ? AND ? = b", "secret secret b"],
    ["UPDATE t SET a = a + ?, secret = COALESCE(?, secret), b = CASE WHEN c = ? THEN ? ELSE b END WHERE LOWER(d) = ?", "a secret b+c b d"],
    ["UPDATE t SET a = REPLACE(a, ?, ?), b = INSERT(b, 1, 2, ?), secret = ?", "a a b secret"],
    ["SELECT * FROM t WHERE LOWER(?) = secret", "secret"],
    ["SELECT * FROM t WHERE CAST(? AS TEXT) = secret", "secret+TEXT"],
    ["SELECT ?, secret FROM t WHERE x->>'a' = ? AND data ?? 'k' AND e = ?", " x e"],
    ["SELECT '?', \"a?\", `b?` FROM t WHERE a = $$ ? $$ AND b = $x$ ? $$ $x$ AND c = ? /* ? */ -- ?", "c"],
    ["SELECT * FROM t WHERE (secret, a) = (?, ?) AND b = ?", "secret+a secret+a b"],
    ["SELECT * FROM t WHERE (a, secret) IN ((?, ?), (?, ?))", "a+secret a+secret a+secret a+secret"],
    ["UPDATE t SET (secret, a) = ROW(?, ?), b = ?", "secret+a secret+a b"],
    ["SELECT * FROM t WHERE COALESCE(secret, '') = ? AND ? = COALESCE(b, secret, 'x')", "secret b+secret"],
    ["SELECT * FROM t WHERE ? = LOWER(t.secret) OR ? = b", "secret b"],
    ["SELECT * FROM t WHERE secret || a = ? AND ? IN (b, secret)", "secret+a b+secret"],
    ["SELECT * FROM t WHERE (a = ? OR secret = ?) AND NOT (secret = 1 AND a = 2) AND b = ?", "a secret b"],
    ["SELECT * FROM t WHERE secret IS NOT DISTINCT FROM ? AND SUBSTRING(secret FROM ? FOR 2) = b", "secret b+secret"],
    ["SELECT * FROM t WHERE ? = (SELECT secret FROM u WHERE id = ? LIMIT 1) AND a = ?::text", "secret id a"],
    ["SELECT ARRAY[?], b FROM t WHERE secret && ARRAY[?] AND ARRAY[?, 1] = a AND secret = ANY(ARRAY[?])", " secret a secret"],
    ["UPDATE t SET a = ARRAY[?], secret = ARRAY[b, ?]", "a secret+b"],
    ["SELECT * FROM t WHERE CASE secret WHEN ? THEN 1 WHEN ? THEN ? ELSE ? END = b", "b+secret b+secret b b"],
    ["SELECT * FROM t WHERE CASE ? WHEN 1 THEN 2 WHEN secret THEN a END = b", "b+secret"],
    ["SELECT CASE WHEN secret = ? AND c = ? THEN b WHEN c = ? THEN ? END, CASE a WHEN 1 THEN 2 WHEN ? END FROM t", "secret c c  a"],
    ["INSERT INTO t (a, secret) SELECT ?, ? UNION SELECT ?, ? INTERSECT SELECT ?, ?", "a secret a secret a secret"],
    ["INSERT INTO t (a, secret) (SELECT ?, ?) UNION ALL ((SELECT ?, ?)) ORDER BY 1 LIMIT ?", "a secret a secret "],
    ["INSERT INTO t (a, secret) SELECT u.*, ? FROM u", "?"],
    ["INSERT INTO t (a, secret) SELECT 1, 2 * ? FROM u ON CONFLICT (a) DO UPDATE SET b = ?", "secret b"],
    ["INSERT INTO t (a, secret) (VALUES (?, ?))", "a secret"],
    ["INSERT INTO t (a, secret) WITH u AS (SELECT ? AS x, ? AS y WHERE n = ?), v AS (SELECT 1) SELECT x, ? FROM u", "?+x ?+y n secret"],
    ["INSERT INTO t (a, secret) WITH u (x, secret) AS (VALUES (?, 1)) VALUES (?, ?)", "x+secret+? a secret"],
    ["UPDATE t SET secret = v.x FROM (SELECT ? AS x FROM w WHERE n = ?) v WHERE t.id = ?", "?+x n id"],
    ["SELECT COUNT(*) FROM (SELECT * FROM t WHERE a = ? AND secret = ?) AS s JOIN unnest(?) AS token ON b = ?", "a secret token+? b"],
    ["WITH secrets AS (INSERT INTO t (a, secret) VALUES (?, ?) RETURNING id), d AS (UPDATE t SET a = ?, secret = ? WHERE b = ?) SELECT 1", "a secret a secret b"],
    ["MERGE INTO t USING (SELECT 1 AS b, ?) AS s ON (t.a = s.a) WHEN MATCHED THEN UPDATE SET c = ?", "? c"],
    ["SELECT * FROM t WHERE data->>'secret' = ? AND data->>'a' = ? AND b = 'secret'", "data+'secret' data"],
    ["UPDATE t SET data = json_set(data, '$.secret', ?), b = ? WHERE kind = 'secret' AND c = ?", "data+'$.secret' b c"],
    ["SELECT set_secret(?, ?), LOWER(?)", "set_secret set_secret "],
    ["SELECT 'secretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecretsecret' || ?", ""],
    ["WITH u AS (SELECT LOWER(secret) AS s, b AS c FROM t AS b) SELECT * FROM u WHERE s = ? AND C = ?", "s+secret C+b"],
    ["SELECT x AS y, CAST(b AS y) FROM (SELECT secret AS X FROM t) AS u WHERE y = ? AND b = ?", "y+x+secret b"],
    ["SELECT 1 FROM t WHERE (SELECT * FROM u) = ? AND a = ?", "? a"],
    ["SELECT 1 FROM t WHERE ? IN (SELECT u.* FROM u) AND ? = (SELECT COUNT(*) FROM u)", "? "],
    ["SELECT 1 FROM t WHERE ? IN (SELECT a, * FROM u) OR ? IN (SELECT DISTINCT * FROM u) OR ? IN (TABLE u) OR 2 * ? = b", "a+? ? ?+TABLE+u b"],
    ["INSERT INTO t (a, secret, b, c) VALUES (?3, ?1, ?, ?1)", "secret+c ? a b"],
    ["SELECT 1 WHERE a = ?3", "? ? a"],
    ["UPDATE t SET secret = u.s FROM unnest(?, ?) AS u (id, s) WHERE t.id = u.id AND b = ?", "id+s+? id+s+? b"],
    ["SELECT * FROM login(?, LOWER(?)) WHERE a = ?", "? ? a"],
    ["INSERT INTO t (a, secret) VALUES (1, :v) ON CONFLICT DO UPDATE SET n = :n::int", ":v=secret :n=n"],
    [")) ] END , ? (", ""],
    ["SELECT 1 WHERE #{(1..60).map { |i| "c#{i}" }.join(" || ")} = ?", "#{(1..50).map { |i| "c#{i}" }.join("+")}+?"],
    ["SELECT #{(1..60).map { |i| "c#{i} AS k" }.join(", ")} WHERE k = ?", "k+#{(1..49).map { |i| "c#{i}" }.join("+")}+?"]
  ].freeze

  def columns(sql, count) = Placeholders.columns(sql, count)

  def test_the_columns_of_placeholders
    CASES.each do |sql, expected|
      found = Placeholders.all(sql).map { |name, of_it| "#{":#{name}=" if name}#{of_it.join("+")}" }
      assert_equal expected, found.join(" "), sql[0, 300]
    end
  end

  # In MySQL \\' doesn't end a text, elsewhere it does: the number of values tells which it is
  def test_a_backslash_before_a_quote
    assert_equal [%w[b]], columns("INSERT INTO t (a, b) VALUES ('x\\', ?)", 1)
    assert_equal [%w[secret]], columns("INSERT INTO t (a, b, secret) VALUES ('x\\'?', 2, ?)", 1)
    [1, 2, 3].each { |times| assert_equal [%w[secret]], columns("UPDATE t SET a = '#{"it\\'s ?" * times}', secret = ?", 1), times }
    # Both can be: a value has the columns of either
    assert_equal [%w[b secret], %w[c]], columns("INSERT INTO t (a, secret, b) VALUES ('x\\',\\'', ?, 1) ON CONFLICT DO UPDATE SET c = ?", 2)
    assert_equal [["v", %w[b]], ["v", %w[secret]]], Placeholders.all("INSERT INTO t (a, secret, b) VALUES ('x\\',\\'', :v, 1)")
  end

  # Misread, wrong or too long: nothing is said about any value, so that no text is shown, and nothing is raised
  def test_what_cannot_be_told
    assert_equal [[U]] * 3, columns("SELECT 1 WHERE a = ?", 3), "another number of values"
    assert_equal [], columns("SELECT ?", 0)
    assert_equal [], columns("", 0)
    ["SELECT CASE a ? THEN 1 SELECT ? ; ELSE 3 END", "CASE 0 ? ELSE UPDATE THEN USING (THEN", "SELECT CASE a WHEN 1 THEN ? SELECT ? END",
     "SELECT CASE a WHEN ? THEN 1 FROM t", "CASE [ ? ] THEN INSERT INSERT t (a) THEN", "SELECT 1 WHERE a = ?) OR b = ?", "SELECT 1 WHERE a = (? ; b = ?",
     "INSERT INTO t (a, b) VALUES (?, ?", "INSERT INTO t (a, b) VALUES (? ; ?)", "SELECT (CASE WHEN a = ?) FROM t",
     "SELECT 1 # it's\n WHERE a = ?", "SELECT 1 WHERE $x$ = $y$ AND a = ?", 'UPDATE t SET b = "x, a = ?', "UPDATE t SET `b = 1, a = ?",
     "UPDATE t SET a = $$ open, token = ?", "UPDATE t SET a = '#{"x" * 200_000}', secret = ?", ")) ] END ? ("].each do |sql|
      marks = sql.count("?")
      assert_equal [[U]] * marks, columns(sql, marks), sql[0, 200]
    end
    { 400 => %w[a], 600 => [U] }.each { |deep, known| assert_equal [known], columns("SELECT 1 WHERE #{"(" * deep}a = ?#{")" * deep}", 1), deep }
    assert_equal [[U]], columns("SELECT 1 WHERE a = ?300000000", 1), "no list of so many is made"
    assert_equal [%w[a], %w[secret]], columns("INSERT INTO t (a, secret) VALUES (? END], ?)", 2)
    assert_equal [[U], [U]], columns("SELECT 1 WHERE a = :a AND b = ?", 2), "names, and values without one"
    assert_equal [["\u00e9"]], columns("SELECT 1 WHERE \u00e9 = ? AND 'x' = $$ \u00e9' ? $$", 1)
  end

  # The time of the processor: that of the clock depends on what else the computer does. (Coverage makes it slower.)
  def soon(sql, count = sql.count("?"))
    since = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
    found = columns(sql, count)
    took = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - since
    assert_operator took, :<, defined?(Coverage) && Coverage.running? ? 5 : 1.5, sql[0, 40]
    found
  end

  # Statements made to be slow: a request must not wait for its profile
  def test_no_statement_takes_long
    # Fifty names that stand for fifty others each, in thousands of brackets
    names = (1..50).map { |k| "#{(1..50).map { |c| "c#{k}x#{c}" }.join("+")} AS k#{k}" }.join(", ")
    found = soon("SELECT #{names} WHERE #{(1..50).map { |k| "k#{k}" }.join("+")} = #{(1..3000).map { |i| "(b#{i} = ?)" }.join("+")}")
    assert_equal 3000, found.length
    assert_includes found.last, U, "more names than are kept: not all are known"
    many = soon("INSERT INTO t (a, secret) VALUES #{(["(?, ?)"] * 5000).join(", ")} -- '#{"x" * 50_000}")
    assert_equal [10_000, %w[a], %w[secret]], [many.length, *many.last(2)]
    ["it''s ", "\\'"].each { |part| assert_equal [%w[secret]], soon("UPDATE t SET a = '#{part * 30_000}', secret = ?") }
    { "(" => "(", "VALUES (" => "(", "CASE " => "CASE ", "x" => "[x" }.each { |start, part| assert_equal [[U]], soon("#{start}#{part * (190_000 / part.length)} ?"), part }
    { "(" => "", "CASE " => "", "[x" => "", "? " => "", "? a " => "", ":a" => "", "INSERT(" => "", "INSERT(a " => "", "REPLACE(a," => "", "INSERT INTO t OUTPUT a " => "",
      "$a " => "", "(?)" => "", "a=?1 OR " => "", "VALUES (?)," => "", "(VALUES (?)) AS s (a) " => "", "CASE a WHEN ? END " => "", "/*" => "", '"a' => "",
      "UNION SELECT ?, ? " => "INSERT INTO t (a, b) SELECT 1, 2 ", "?," => "a = (" * 490, "b" => "? " * 40_000 }.each { |part, start| soon("#{start}#{part * (190_000 / part.length)}"[0, 200_000]) }
    soon("#{(1..490).map { |i| "a#{i} = (" }.join}#{(1..15_000).map { |i| "b#{i}=?" }.join(",")}")
    soon((1..20_000).map { |i| "$a#{i}$" }.join(" "))
  end

  def shown(sql, values, secrets = {})
    Lyn::RequestProfiler.new.send(:redact_query, { "sql" => sql, "bindings" => values }, secrets)["bindings"]
  end

  def test_the_profiler_hides_by_them
    secret = "hunter2"
    [["INSERT INTO t (a, secret, b) VALUES (1, ?, ?)", [secret, "b"], [MASK, "b"]],
     ["INSERT INTO users VALUES (?, ?, ?)", [secret, 5, nil], [MASK, 5, nil]],
     ["SELECT * FROM t WHERE name = ? LIMIT ?", ["a", 3], ["a", 3]],
     ["UPDATE users SET api_key = ?", [123_456], [MASK]],
     ["SELECT 1", [secret, 3], [MASK, 3]],
     ["INSERT INTO t (a, secret) VALUES (?2, ?1)", [secret, "shown"], [MASK, "shown"]],
     ["INSERT INTO t (a, secret) VALUES (@a, $b)", ["Ann", secret], [MASK, MASK]],
     ["SELECT token AS t, name FROM u WHERE t = ?", [secret], [MASK]],
     ["SELECT * FROM t WHERE data->>'token' = ? AND b = ?", [secret, "shown"], [MASK, "shown"]],
     ["UPDATE t SET data = json_set(data, '$.password', ?)", [secret], [MASK]],
     ["SELECT set_password(?)", [secret], [MASK]],
     ["INSERT INTO t (secret, n) VALUES (:v, :n)", { ":v" => secret, ":n" => "shown" }, { ":v" => MASK, ":n" => "shown" }],
     ["UPDATE t SET secret = :v WHERE n = :n", { v: secret, n: "shown" }, { v: MASK, n: "shown" }],
     ["SELECT :v", { v: "Ann" }, { v: "Ann" }],
     ["SELECT CASE secret :v THEN 1 SELECT 2 ; ELSE 3 END", { v: secret }, { v: MASK }],
     ["INSERT INTO t (secret, a) VALUES (:v, 'it", { v: secret }, { v: MASK }]].each { |sql, values, wanted| assert_equal wanted, shown(sql, values), sql }
  end

  # A long statement is kept in part, and says so; a secret in it is taken out before that
  def test_a_long_statement_is_cut
    kept = ->(sql) { Lyn::RequestProfiler.new.send(:redact_query, { "sql" => sql }, { "s3cret-value" => true })["sql"] }
    note = "\u2026 (cut at 100,000 characters)"
    assert_equal "\u00e9#{"x" * 99_999}", kept.("\u00e9#{"x" * 99_999}")
    assert_equal "\u00e9#{"x" * 99_999}#{note}", kept.("\u00e9#{"x" * 100_000}")
    assert_equal "#{"x" * 99_990}#{MASK}\uFFFDy#{note}", kept.("#{"x" * 99_990}s3cret-value\xFFyz")
  end
end
