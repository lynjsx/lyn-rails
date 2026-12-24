# frozen_string_literal: true

require_relative "support/parity_app"

# A guard that isn't read as one must not vanish: a slip in its name, an option it doesn't have, or a place where Ruby
# takes it for an ordinary call is an error of the file, in `lynr check` too
class DirectivesInPlaceTest < Minitest::Test
  include ParityApp

  WRONG = {
    "atuh \"admin\"\ndef save\n  1\nend\n" => [1, "there is no directive atuh: did you mean auth?"],
    "Auth \"admin\"\ndef save\n  1\nend\n" => [1, "did you mean auth?"],
    "auth\npermision \"a.b\"\ndef save\n  1\nend\n" => [2, "did you mean permission?"],
    "ratelimit max: 3\nauth\ndef save\n  1\nend\n" => [1, "did you mean rate_limit?"],
    "rout \"/x\"\ndef save\n  1\nend\n" => [1, "did you mean route?"],
    "self.auth \"admin\"\ndef save\n  1\nend\n" => [1, "auth takes no receiver"],
    "auth \"admin\" if true\ndef save\n  1\nend\n" => [1, "without a condition"],
    "auth \"admin\" unless ENV[\"OPEN\"]\ndef save\n  1\nend\n" => [1, "without a condition"],
    "begin\n  middleware :x\nend\ndef save\n  1\nend\n" => [2, "without a condition"],
    "def save\n  auth \"admin\"\n  1\nend\n" => [2, "above the def it is for, not inside it"],
    "def save\n  auth\n  1\nend\n" => [2, "not inside it"],
    "def Panel\n  permission \"a.b\", label: \"x\"\n  <p>1</p>\nend\n" => [2, "not inside it"],
    "def save(a)\n  if a\n    1\n  else\n    rate_limit max: 1\n    2\n  end\nend\n" => [5, "not inside it"],
    # These were a GET that anyone can call
    "route \"/x\", methd: \"POST\"\ndef save\n  1\nend\n" => [1, "route has no option 'methd'"],
    "route \"/x\", method: verb\ndef save\n  1\nend\n" => [1, "takes HTTP methods written out"],
    "route \"/x\", method: \"PSOT\"\ndef save\n  1\nend\n" => [1, "takes HTTP methods written out"],
    "route \"/x\", methods: []\ndef save\n  1\nend\n" => [1, "takes HTTP methods written out"],
    "route \"/x\", method: \"GET\", methods: [\"POST\"]\ndef save\n  1\nend\n" => [1, "takes HTTP methods written out"],
    "route x\ndef save\n  1\nend\n" => [1, "route takes one path written out"]
  }.freeze

  RIGHT = [
    "def auth(name)\n  name\nend\ndef save\n  auth \"admin\"\n  1\nend\n", # a method of the file's own
    "def save\n  value = permission(\"x\")\n  value\nend\n",
    "def save\n  service\nend\n", "def save\n  auth\nend\n", # what another module's method returns
    "include Comparable\nauto :x\ndef save\n  1\nend\n",
    "attr_reader :a\ndef save\n  1\nend\n", "desc \"x\"\ndef save\n  1\nend\n", "puts 1\ndef save\n  1\nend\n",
    "atuh \"admin\"\nX = 1\ndef save\n  1\nend\n", # (not above a def: Ruby says what it is when the file is loaded)
    "route \"/x\", methods: [\"post\", :PATCH]\ndef save\n  1\nend\n", "route \"/x\", method: \"ANY\"\ndef save\n  1\nend\n"
  ].freeze

  def analyzed(source) = Lyn::Compiler::Analyzer.new(source, file: "save.lynr").analyze

  def test_a_directive_that_is_not_read_as_one_is_an_error
    WRONG.each do |source, (line, message)|
      error = assert_raises(Lyn::CompileError, source) { analyzed(source) }
      assert_equal line, error.line, source
      assert_includes error.message, message, source
    end
  end

  def test_ordinary_code_is_not_refused
    RIGHT.each { |source| assert_includes analyzed(source).functions.map(&:name), "save", source }
    assert_equal [%w[POST PATCH], ["ANY"]], RIGHT.last(2).map { |source| analyzed(source).functions[0].route.methods }
  end

  def test_check_reports_it
    write("lyn.json", JSON.generate("sources" => ["ui"], "pages" => "ui/pages"))
    write("ui/pages/index.lynr", ParityApp::INDEX)
    write("ui/api/save.lynr", WRONG.keys.first)
    out, err, status = run_lynr("check")
    refute status.success?
    assert_includes out + err, "did you mean auth?"
  end
end
