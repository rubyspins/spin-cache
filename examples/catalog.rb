# A public product catalog with a cached category summary. The catalog lives in the app's
# own database (authoritative); the cache is a separate, disposable file. Nothing here
# depends on who is asking, so one cached summary serves every visitor. Never cache a
# response that differs per user (a cart, prices after a personal discount) under a
# shared key.
#
#   catalog = Catalog.new(app_db)
#   cached = CachedCatalog.new(catalog, SpinCache::Store.new(cache_db, "catalog"), 300_000)
#   cached.summary("tea")              # computed once, then read from the cache
#   cached.update_price(42, 1_350)     # commits, then drops the "tea" summary
require "spinoff"

class Catalog
  CATEGORIES = ["tea", "teaware", "sweets", "books", "incense", "paper"].freeze
  attr_reader :db

  def initialize(db) = @db = db

  def self.install(db)
    db.run(<<~SQL)
      CREATE TABLE IF NOT EXISTS products (
        id INTEGER PRIMARY KEY,
        category TEXT NOT NULL,
        name TEXT NOT NULL,
        price_cents INTEGER NOT NULL,
        stock INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS products_category ON products (category, price_cents, id);
    SQL
  end

  # per_category products in each category, from a fixed generator.
  def self.seed(db, per_category)
    seed = 12_345
    db.transaction(immediate: true) do
      CATEGORIES.each do |category|
        per_category.times do |i|
          seed = (seed * 1_103_515_245 + 12_345) % 2_147_483_648
          price = 300 + seed % 9_700
          stock = (seed / 7) % 40
          db.write("INSERT INTO products (category, name, price_cents, stock) VALUES (?, ?, ?, ?)",
                   [category, "#{category} #{i + 1}", price, stock])
        end
      end
    end
  end

  def category_of(id) = @db.single_value("SELECT category FROM products WHERE id = ?", [id])

  # One price: a primary-key lookup, cheaper than any cache read.
  def price(id) = @db.single_value("SELECT price_cents FROM products WHERE id = ?", [id])

  def update_price(id, cents)
    @db.write("UPDATE products SET price_cents = ? WHERE id = ?", [cents, id])
  end

  # The category page's summary as JSON text: counts, price statistics with tax, a price
  # histogram and the five cheapest products in stock. Reads every product of the category.
  def summary(category)
    prices = []
    in_stock = 0
    cheapest = []
    @db.each_values("SELECT id, name, price_cents, stock FROM products WHERE category = ? " \
                    "ORDER BY price_cents, id", [category]) do |row|
      prices << row[2]
      if row[3] > 0
        in_stock += 1
        cheapest << "{\"id\":#{row[0]},\"name\":\"#{row[1]}\",\"price\":#{with_tax(row[2])}}" if cheapest.length < 5
      end
    end
    return "{\"category\":\"#{category}\",\"count\":0}" if prices.empty?
    bands = Array.new(10, 0)
    total = 0
    prices.each do |p|
      total += with_tax(p)
      band = p / 1_000
      bands[band > 9 ? 9 : band] += 1
    end
    median = with_tax(prices[prices.length / 2])
    "{\"category\":\"#{category}\",\"count\":#{prices.length},\"in_stock\":#{in_stock}," \
      "\"min\":#{with_tax(prices[0])},\"median\":#{median},\"max\":#{with_tax(prices[-1])}," \
      "\"mean\":#{total / prices.length},\"bands\":[#{bands.join(",")}],\"cheapest\":[#{cheapest.join(",")}]}"
  end

  private

  # 10% consumption tax, rounded half up to the cent.
  def with_tax(cents) = (cents * 110 + 50) / 100
end

class CachedCatalog
  # Spinel infers @ttl as untyped without this, which --strict-rbs refuses where it
  # reaches Store#fetch's Integer ttl_ms. CRuby ignores the comment.
  # @rbs @ttl: Integer

  def initialize(catalog, store, ttl_ms)
    @catalog = catalog
    @store = store
    @ttl = ttl_ms
  end

  def summary(category) = @store.fetch("summary/#{category}", ttl_ms: @ttl) { @catalog.summary(category) }

  # Commits the new price, then drops the cached summary of its category. A write that
  # raises or rolls back leaves the cache alone. A busy cache keeps the old summary until
  # its TTL ends, so the TTL bounds how stale a summary can be.
  def update_price(id, cents)
    category = nil
    @catalog.db.transaction(immediate: true) do
      category = @catalog.category_of(id)
      raise ArgumentError, "no product #{id}" if category.nil?
      @catalog.update_price(id, cents)
    end
    @store.delete("summary/#{category}")
  end
end
