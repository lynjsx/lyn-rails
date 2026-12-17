# Deterministic 10,000-row dataset used by the table pages
module Dataset
  CITIES = ["London", "Paris", "Zürich", "東京", "São Paulo", "Montréal", "Reykjavík", "Kraków"].freeze
  ROWS = (1..10_000).map do |i|
    {
      "id" => i,
      "name" => "Item #{i.to_s.rjust(5, '0')} #{%w[alpha beta gamma delta epsilon][i % 5]}",
      "city" => CITIES[(i * 7) % CITIES.length],
      "qty" => (i * 37) % 101 - 50,
      "price" => ((i * 7919) % 100_000) / 100.0,
      "active" => i % 3 != 0
    }
  end.freeze

  SORTABLE = %w[id name city qty price].freeze

  def self.query(q, sort, dir, page, per: 50)
    rows = ROWS
    needle = q.to_s.strip.downcase
    needle = "" if needle == "-"
    rows = rows.select { |r| r["name"].downcase.include?(needle) || r["city"].downcase.include?(needle) } unless needle.empty?
    sort = "id" unless SORTABLE.include?(sort)
    rows = rows.sort_by { |r| [r[sort], r["id"]] }
    rows = rows.reverse if dir == "desc"
    pages = [(rows.length / per.to_f).ceil, 1].max
    page = page.to_i.clamp(1, pages)
    { "rows" => rows.slice((page - 1) * per, per) || [], "page" => page, "pages" => pages, "total" => rows.length,
      "sum_qty" => rows.sum { |r| r["qty"] }, "sum_price" => rows.sum { |r| r["price"] }.round(2) }
  end
end
