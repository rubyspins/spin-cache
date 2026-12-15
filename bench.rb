# Cost of a category summary computed directly, as a cache miss (compute + store) and as
# a cache hit, next to a primary-key price lookup computed directly and as a hit. Prints
# microseconds per operation (the median of each run's mean); numbers vary by machine.
#
#   ruby -I lib -I "$SPINOFF_LIB" bench.rb build/bench-ruby
require_relative "lib/spin_cache"
require_relative "examples/catalog"

DIR = ARGV.length > 0 ? ARGV[0] : "build/bench"
Dir.mkdir(DIR) unless Dir.exist?(DIR)
PER_CATEGORY = 2_000

def fresh(name)
  path = "#{DIR}/#{name}.sqlite3"
  [path, "#{path}-wal", "#{path}-shm"].each { |f| File.delete(f) if File.exist?(f) }
  path
end

def connect(path) = Spinoff.sqlite(path, journal_mode: "wal", synchronous: "normal", busy_timeout: 2000)

def now_us = Process.clock_gettime(Process::CLOCK_MONOTONIC, :microsecond)

# Median over 5 runs of the mean time of n calls, in microseconds (one decimal).
def measure(label, n)
  means = []
  i = 0
  5.times do
    start = now_us
    n.times do
      yield i
      i += 1
    end
    means << (now_us - start) * 10 / n
  end
  m = means.sort[2]
  puts "#{label.ljust(36)} #{(m / 10).to_s.rjust(7)}.#{m % 10} us"
end

app = connect(fresh("app"))
Catalog.install(app)
Catalog.seed(app, PER_CATEGORY)
catalog = Catalog.new(app)
cache_db = connect(fresh("cache"))
SpinCache.install(cache_db)
store = SpinCache::Store.new(cache_db, "catalog")
puts "#{PER_CATEGORY} products per category; WAL, synchronous=normal"

summary = catalog.summary("tea")
measure("summary, direct", 20) { |_| catalog.summary("tea") }
measure("summary, miss (compute + store)", 20) { |i| store.fetch("miss/#{i}", ttl_ms: 60_000) { catalog.summary("tea") } }
store.write("summary/tea", summary, ttl_ms: 600_000)
measure("summary, hit", 2_000) { |_| store.fetch("summary/tea", ttl_ms: 600_000) { catalog.summary("tea") } }
measure("price by id, direct", 2_000) { |i| catalog.price(1 + i % 100) }
100.times { |i| store.write("price/#{i + 1}", catalog.price(i + 1).to_s, ttl_ms: 600_000) }
measure("price by id, hit", 2_000) { |i| store.fetch("price/#{1 + i % 100}", ttl_ms: 600_000) { catalog.price(1 + i % 100).to_s } }
puts "summary bytes #{summary.bytesize}; cache stats #{store.stats}"
cache_db.close
app.close
