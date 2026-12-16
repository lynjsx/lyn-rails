# frozen_string_literal: true

require "time"

module SiteStore
  @mutex = Mutex.new
  @theme = "light"
  @order_seq = 1040
  @cart = {} # { sku => qty }

  CATALOG = [
    {
      "sku" => "shizuoka-sencha",
      "name" => "Shizuoka First-Flush Sencha",
      "category" => "tea",
      "category_label" => "Loose-Leaf Tea",
      "origin" => "Kawane, Shizuoka",
      "unit" => "100g airtight tin",
      "price_cents" => 1850,
      "featured" => true,
      "badge" => "Spring Harvest",
      "accent" => "#2f6f4e",
      "tagline" => "Steamed first-flush mountain green tea with crisp sweet-grass clarity.",
      "description" => "Harvested in early May from high-elevation terraced gardens along the Oi River. Lightly steamed for 35 seconds to preserve emerald needle leaf structure, delivering bright umami, toasted nori aroma, and a clean mineral finish.",
      "notes" => ["Sweet grass", "Young edamame", "Clean mineral finish"],
      "brew" => "75°C · 4g per 180ml · 60 sec first steep"
    },
    {
      "sku" => "uji-ceremonial-matcha",
      "name" => "Uji Stone-Milled Matcha",
      "category" => "tea",
      "category_label" => "Loose-Leaf Tea",
      "origin" => "Uji, Kyoto",
      "unit" => "40g caddy",
      "price_cents" => 3200,
      "featured" => true,
      "badge" => "Ceremonial",
      "accent" => "#3f7d45",
      "tagline" => "Shade-grown Samidori cultivar ground slowly on granite mills.",
      "description" => "Shaded under woven reed canopies for 24 days prior to hand-picking. Granite-milled in small dark-room batches for vivid jade crema, creamy white-chocolate body, and virtually zero bitterness.",
      "notes" => ["Sweet cream", "Fresh pistachio", "Velvet umami"],
      "brew" => "78°C · 2g sifted in 70ml · whisk briskly"
    },
    {
      "sku" => "assam-single-estate",
      "name" => "Upper Assam Golden Tip Black",
      "category" => "tea",
      "category_label" => "Loose-Leaf Tea",
      "origin" => "Dibrugarh, Assam",
      "unit" => "100g tin",
      "price_cents" => 1600,
      "featured" => false,
      "badge" => "Second Flush",
      "accent" => "#9a4b2a",
      "tagline" => "Full-bodied malty amber infusion rich with golden buds.",
      "description" => "Orthodox whole-leaf second flush harvested in June. Steeped neat it reveals honeyed malt and dried fig; brewed slightly stronger it pairs effortlessly with steamed oat or dairy milk.",
      "notes" => ["Toasted malt", "Wildflower honey", "Warm cacao"],
      "brew" => "96°C · 3g per 200ml · 3 min steep"
    },
    {
      "sku" => "kyoto-roasted-hojicha",
      "name" => "Kyoto Charcoal-Roasted Hojicha",
      "category" => "tea",
      "category_label" => "Loose-Leaf Tea",
      "origin" => "Wazuka, Kyoto",
      "unit" => "80g pouch",
      "price_cents" => 1550,
      "featured" => false,
      "badge" => "Low Caffeine",
      "accent" => "#8a5a3b",
      "tagline" => "First-harvest stems roasted in small porcelain drums for evening calm.",
      "description" => "Roasted kukicha stems yield a naturally sweet, nutty cup with comforting notes of caramel, cedarwood, and roasted hazelnut. Gentle enough for late-night brewing.",
      "notes" => ["Roasted hazelnut", "Warm caramel", "Cedar smoke"],
      "brew" => "92°C · 4g per 200ml · 45 sec steep"
    },
    {
      "sku" => "tokoname-kyusu-teapot",
      "name" => "Tokoname Clay Kyusu Teapot",
      "category" => "ceramics",
      "category_label" => "Handcrafted Ceramics",
      "origin" => "Tokoname, Aichi",
      "unit" => "280ml · built-in clay mesh",
      "price_cents" => 6800,
      "featured" => true,
      "badge" => "Wheel-Thrown",
      "accent" => "#7c4a36",
      "tagline" => "Unglazed iron-rich shudei clay side-handle pot that softens green tea.",
      "description" => "Individually thrown by a third-generation workshop in Tokoname. Naturally occurring iron oxides interact gently with tea catechins to round out astringency, while the hand-carved ceramic sasame strainer pours cleanly to the final drop.",
      "notes" => ["Iron-rich red clay", "Drip-free spout", "Hand-pierced strainer"],
      "brew" => "Rinse with warm water only; never use soap"
    },
    {
      "sku" => "shigaraki-stoneware-mug",
      "name" => "Shigaraki Ash-Glaze Mug",
      "category" => "ceramics",
      "category_label" => "Handcrafted Ceramics",
      "origin" => "Koka, Shiga",
      "unit" => "340ml stoneware",
      "price_cents" => 2900,
      "featured" => true,
      "badge" => "Wood-Fired",
      "accent" => "#5b6472",
      "tagline" => "Tactile speckled stoneware with natural feldspar flecking and kiln ash rim.",
      "description" => "Coarse Shigaraki mountain clay reveals warm toasted undertones where the satin white glaze thins along the lip. Balanced handle and thick foot keep infusions hot without warming your fingers.",
      "notes" => ["Coarse speckled clay", "Satin ash glaze", "Dishwasher safe"],
      "brew" => "340ml everyday vessel for black tea or hojicha"
    },
    {
      "sku" => "hagi-matcha-chawan",
      "name" => "Hagi Glazed Matcha Chawan",
      "category" => "ceramics",
      "category_label" => "Handcrafted Ceramics",
      "origin" => "Hagi, Yamaguchi",
      "unit" => "420ml tea bowl",
      "price_cents" => 5400,
      "featured" => false,
      "badge" => "Artisan Kiln",
      "accent" => "#8c7a6b",
      "tagline" => "Wide-basin hand-built bowl designed for effortless whisking.",
      "description" => "Porous ivory Hagi glaze develops subtle crazing over years of tea steeping—a cherished patina known as chana. Wide flat floor lets bamboo tines build dense micro-foam in seconds.",
      "notes" => ["Soft ivory glaze", "Wide whisking floor", "Signed foot ring"],
      "brew" => "Soak in clean water 5 min before first use"
    },
    {
      "sku" => "takayama-bamboo-chasen",
      "name" => "Takayama 100-Prong Bamboo Whisk",
      "category" => "tools",
      "category_label" => "Brewing Tools",
      "origin" => "Takayama, Nara",
      "unit" => "Natural golden bamboo",
      "price_cents" => 2600,
      "featured" => false,
      "badge" => "Hand-Carved",
      "accent" => "#a37b3b",
      "tagline" => "Single-piece cured bamboo carved into 100 resilient, hair-fine tines.",
      "description" => "Crafted in Nara where chasen making has been preserved for 500 years. Fine curled prongs aerate ceremonial matcha effortlessly without clumping.",
      "notes" => ["100 fine prongs", "Single-culm bamboo", "Includes storage tube"],
      "brew" => "Pre-soak tips in warm water 15 sec before whisking"
    }
  ].freeze

  class << self
    def products
      CATALOG.map(&:dup)
    end

    def featured_products
      CATALOG.select { |prod| prod["featured"] }.map(&:dup)
    end

    def find_product(sku)
      hit = CATALOG.find { |prod| prod["sku"] == sku.to_s }
      hit ? hit.dup : nil
    end

    def related_products(sku)
      current = find_product(sku)
      cat = current ? current["category"] : nil
      list = CATALOG.reject { |prod| prod["sku"] == sku.to_s }
      same_cat = cat ? list.select { |prod| prod["category"] == cat } : []
      others = list - same_cat
      (same_cat + others).first(3).map(&:dup)
    end

    def theme
      @mutex.synchronize { @theme }
    end

    def set_theme(next_theme)
      clean = next_theme.to_s == "dark" ? "dark" : "light"
      @mutex.synchronize { @theme = clean }
    end

    def cart
      @mutex.synchronize { build_cart_items_unlocked }
    end

    def add_to_cart(sku, qty = 1)
      prod = find_product(sku)
      raise Lyn::RpcError.new("Unknown product SKU '#{sku}'", 404) unless prod
      delta = qty.to_i
      delta = 1 if delta < 1
      delta = 25 if delta > 25

      @mutex.synchronize do
        cur = @cart[prod["sku"]].to_i
        @cart[prod["sku"]] = [cur + delta, 99].min
        build_cart_items_unlocked
      end
    end

    def update_cart_qty(sku, delta)
      key = sku.to_s
      @mutex.synchronize do
        return build_cart_items_unlocked unless @cart.key?(key)
        next_qty = @cart[key].to_i + delta.to_i
        if next_qty <= 0
          @cart.delete(key)
        else
          @cart[key] = [next_qty, 99].min
        end
        build_cart_items_unlocked
      end
    end

    def remove_from_cart(sku)
      @mutex.synchronize do
        @cart.delete(sku.to_s)
        build_cart_items_unlocked
      end
    end

    def checkout!
      @mutex.synchronize do
        items = build_cart_items_unlocked
        raise Lyn::RpcError.new("Your cart is empty", 422) if items.empty?
        subtotal = items.sum { |ci| ci["price_cents"] * ci["qty"] }
        shipping = subtotal >= 5000 ? 0 : 600
        total = subtotal + shipping
        @order_seq += 1
        ref = "KOTO-#{@order_seq}"
        count = items.sum { |ci| ci["qty"] }
        @cart.clear
        {
          "ok" => true,
          "order_ref" => ref,
          "item_count" => count,
          "total_cents" => total,
          "total_display" => format("$%.2f", total / 100.0),
          "cart" => []
        }
      end
    end

    def reset_demo!
      @mutex.synchronize do
        @cart.clear
        @theme = "light"
      end
    end

    private

    def build_cart_items_unlocked
      CATALOG.filter_map do |prod|
        qty = @cart[prod["sku"]].to_i
        next if qty <= 0
        {
          "sku" => prod["sku"],
          "name" => prod["name"],
          "category" => prod["category"],
          "unit" => prod["unit"],
          "price_cents" => prod["price_cents"],
          "qty" => qty
        }
      end
    end
  end
end
