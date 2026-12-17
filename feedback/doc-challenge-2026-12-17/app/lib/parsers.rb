# Server-side parsers shared by endpoints and server functions
module Parsers
  class ParseError < StandardError
    attr_reader :pos
    def initialize(msg, pos)
      super("#{msg} at #{pos}")
      @pos = pos
    end
  end

  # RFC 4180 CSV: quoted fields, "" escapes, embedded newlines/commas, CRLF
  def self.csv(text)
    rows = []
    row = []
    field = +""
    i = 0
    inq = false
    s = text.to_s
    n = s.length
    while i < n
      c = s[i]
      if inq
        if c == '"'
          if s[i + 1] == '"'
            field << '"'
            i += 1
          else
            inq = false
          end
        else
          field << c
        end
      elsif c == '"'
        raise ParseError.new("unexpected quote", i) unless field.empty?
        inq = true
      elsif c == ","
        row << field
        field = +""
      elsif c == "\r" && s[i + 1] == "\n"
        # handled by \n
      elsif c == "\n" || c == "\r"
        row << field
        rows << row
        row = []
        field = +""
      else
        field << c
      end
      i += 1
    end
    raise ParseError.new("unterminated quoted field", n) if inq
    unless field.empty? && row.empty?
      row << field
      rows << row
    end
    rows
  end

  # Recursive-descent arithmetic: + - * / % ** (right assoc), unary -, parens, ints/floats
  class Expr
    def initialize(src)
      @src = src.to_s
      @toks = tokenize(@src)
      @i = 0
    end

    def tokenize(src)
      toks = []
      i = 0
      while i < src.length
        c = src[i]
        if c =~ /\s/
          i += 1
        elsif c =~ /[0-9.]/
          j = i
          j += 1 while j < src.length && src[j] =~ /[0-9._eE]/
          lit = src[i...j]
          raise ParseError.new("bad number #{lit.inspect}", i) unless lit.match?(/\A\d[\d_]*(\.\d+)?([eE][+-]?\d+)?\z|\A\.\d+\z/)
          toks << [:num, lit.include?(".") || lit =~ /e/i ? Float(lit.delete("_")) : Integer(lit.delete("_"), 10), i]
          i = j
        elsif src[i, 2] == "**"
          toks << [:op, "**", i]
          i += 2
        elsif "+-*/%()".include?(c)
          toks << [:op, c, i]
          i += 1
        else
          raise ParseError.new("unexpected character #{c.inspect}", i)
        end
      end
      toks << [:eof, nil, src.length]
    end

    def peek = @toks[@i]
    def take = (@i += 1; @toks[@i - 1])

    def parse
      v = expr(0)
      raise ParseError.new("trailing input", peek[2]) unless peek[0] == :eof
      v
    end

    def expr(depth)
      raise ParseError.new("too deep", peek[2]) if depth > 500
      v = term(depth)
      while peek[0] == :op && %w[+ -].include?(peek[1])
        op = take[1]
        r = term(depth)
        v = op == "+" ? v + r : v - r
      end
      v
    end

    def term(depth)
      v = unary(depth)
      while peek[0] == :op && %w[* / %].include?(peek[1])
        t = take
        r = unary(depth)
        raise ParseError.new("division by zero", t[2]) if %w[/ %].include?(t[1]) && r == 0
        v = case t[1]
            when "*" then v * r
            when "/" then v.is_a?(Integer) && r.is_a?(Integer) ? Rational(v, r) : v / r
            else v % r
            end
      end
      v
    end

    def unary(depth)
      if peek[0] == :op && peek[1] == "-"
        take
        return -unary(depth + 1)
      end
      power(depth)
    end

    def power(depth)
      base = atom(depth)
      if peek[0] == :op && peek[1] == "**"
        take
        exp = unary(depth + 1)
        raise ParseError.new("exponent too large", peek[2]) if exp.abs > 10_000
        return base**exp
      end
      base
    end

    def atom(depth)
      t = take
      case t[0]
      when :num then t[1]
      when :op
        if t[1] == "("
          v = expr(depth + 1)
          raise ParseError.new("expected )", peek[2]) unless peek[1] == ")"
          take
          v
        else
          raise ParseError.new("unexpected #{t[1]}", t[2])
        end
      else
        raise ParseError.new("unexpected end", t[2])
      end
    end
  end

  def self.eval_expr(src)
    v = Expr.new(src).parse
    v = v.denominator == 1 ? v.numerator : v.to_f if v.is_a?(Rational)
    v
  end

  ESC = { "&" => "&amp;", "<" => "&lt;", ">" => "&gt;", '"' => "&quot;", "'" => "&#39;" }.freeze
  def self.esc(t) = t.to_s.gsub(/[&<>"']/, ESC)

  # Markdown-lite: # headings, - lists, **bold**, *em*, `code`, [text](url) with scheme filter, nested emphasis
  def self.markdown(src)
    out = []
    list = false
    src.to_s.split(/\r?\n/).each do |line|
      if line =~ /\A\s*[-*]\s+(.*)\z/
        out << "<ul>" unless list
        list = true
        out << "<li>#{inline($1)}</li>"
        next
      end
      if list
        out << "</ul>"
        list = false
      end
      if line =~ /\A(#{'#'}{1,6})\s+(.*)\z/
        lvl = $1.length
        out << "<h#{lvl}>#{inline($2)}</h#{lvl}>"
      elsif line.strip.empty?
        next
      else
        out << "<p>#{inline(line)}</p>"
      end
    end
    out << "</ul>" if list
    out.join
  end

  def self.inline(text)
    t = esc(text)
    t = t.gsub(/`([^`]+)`/) { "<code>#{$1}</code>" }
    t = t.gsub(/\*\*(.+?)\*\*/) { "<strong>#{$1}</strong>" }
    t = t.gsub(/\*(.+?)\*/) { "<em>#{$1}</em>" }
    t.gsub(/\[([^\]]+)\]\(([^)\s]+)\)/) do
      label = $1
      url = $2
      safe = url.match?(%r{\A(https?://|/(?!/)|#)}i) ? url : "#"
      %(<a href="#{safe}">#{label}</a>)
    end
  end

  def self.depth(v, d = 0)
    case v
    when Array then v.empty? ? d + 1 : v.map { |x| depth(x, d + 1) }.max
    when Hash then v.empty? ? d + 1 : v.values.map { |x| depth(x, d + 1) }.max
    else d
    end
  end

  def self.describe(str)
    s = str.to_s
    { "length" => s.length, "bytesize" => s.bytesize, "codepoints" => s.codepoints.length,
      "graphemes" => s.grapheme_clusters.length, "reverse" => s.reverse, "upcase" => s.upcase,
      "valid" => s.valid_encoding? }
  end
end
