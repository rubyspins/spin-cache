# The catalog example as a script: a cached summary, a price change, then pruning.
#
#   ruby -I lib -I "$SPINOFF_LIB" examples/catalog_app.rb build/app
#   $SPINEL_ROOT/bin/spinel --strict-require -I lib -I "$SPINOFF_LIB" examples/catalog_app.rb -o build/catalog
require "spin_cache"
require_relative "catalog"

dir = ARGV.fetch(0)
Dir.mkdir(dir) unless Dir.exist?(dir)
["app", "cache"].each do |name|
  path = "#{dir}/#{name}.sqlite3"
  [path, "#{path}-wal", "#{path}-shm"].each { |f| File.delete(f) if File.exist?(f) }
end
app_db = Spinoff.sqlite("#{dir}/app.sqlite3", journal_mode: "wal")
Catalog.install(app_db)
Catalog.seed(app_db, 20)
cache_db = Spinoff.sqlite("#{dir}/cache.sqlite3", journal_mode: "wal", synchronous: "normal", busy_timeout: 50)
SpinCache.install(cache_db)

clock = SpinCache::ManualClock.new(1_800_000_000_000)
store = SpinCache::Store.new(cache_db, "catalog", clock: clock)
cached = CachedCatalog.new(Catalog.new(app_db), store, 300_000)

first = cached.summary("tea")
puts "same summary from the cache: #{cached.summary("tea") == first}"
puts "dropped after a price change: #{cached.update_price(1, 1_350)}"
puts "recomputed: #{cached.summary("tea") != first}"
clock.advance(300_000)
puts "pruned after the TTL: #{store.prune(500)}"
puts "stats #{store.stats}"
puts "version #{SpinCache::VERSION}"
app_db.close
cache_db.close
