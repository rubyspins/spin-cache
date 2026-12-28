# Deterministic checks for SpinCache, the same on CRuby and as a native binary (bin/check
# compares the two). A manual clock drives time; processes are ordered with pipes, never
# with sleeps. Every expected value is asserted here, so a wrong result fails on its own
# runtime too.
#
#   ruby -I lib -I "$SPINOFF_LIB" check.rb build/check-ruby
require_relative "lib/spin_cache"
require_relative "examples/catalog"

$failures = 0

def check(label, actual, expected)
  ok = actual == expected
  $failures += 1 unless ok
  puts "#{ok ? "ok  " : "FAIL"} #{label}: #{actual.inspect}#{" (expected #{expected.inspect})" unless ok}"
end

# The class of the error the block raises, or "none".
def raised
  yield
  "none"
rescue StandardError => e
  e.class.name
end

DIR = ARGV.length > 0 ? ARGV[0] : "build/check"
Dir.mkdir(DIR) unless Dir.exist?(DIR)
START = 1_800_000_000_000

def fresh(name)
  path = "#{DIR}/#{name}.sqlite3"
  [path, "#{path}-wal", "#{path}-shm", "#{path}-journal"].each { |f| File.delete(f) if File.exist?(f) }
  path
end

def connect(path, busy = 2000) = Spinoff.sqlite(path, journal_mode: "wal", synchronous: "normal", busy_timeout: busy)

def cache_at(path)
  db = connect(path)
  SpinCache.install(db)
  db
end

def store(db, ns = "catalog", now = START, on_busy: :miss) = SpinCache::Store.new(db, ns, clock: SpinCache::ManualClock.new(now), on_busy:)

def install
  path = fresh("install")
  db = cache_at(path)
  SpinCache.install(db) # again: a no-op
  check "schema version", db.single_value("SELECT max(version) FROM spin_cache_schema", []), 1
  check "schema rows after two installs", db.single_value("SELECT count(*) FROM spin_cache_schema", []), 1
  db.write("UPDATE spin_cache_schema SET version = 2", [])
  check "newer schema refused", raised { SpinCache.install(db) }, "SpinCache::Error"
  db.close
end

def values
  db = cache_at(fresh("values"))
  s = store(db)
  s.write("plain", "抹茶 ¥1,200")
  check "text round trip", s.read("plain"), "抹茶 ¥1,200"
  s.write("digits", "007")
  check "digits stay text", s.read("digits"), "007"
  s.write("empty", "")
  check "empty string is a hit", s.read("empty"), ""
  check "missing key is nil", s.read("absent"), nil
  check "write nil refused", raised { s.write("k", nil) }, "TypeError"
  # false and 12 come out of a mixed Array, so their type is known only at run time. Written
  # as literals they are refused at compile time by a Spinel build with sig/ (bin/check
  # makes one), since the signature says value is a String; the run-time check is what
  # this tests.
  not_strings = [false, 12, "unused"]
  check "write false refused", raised { s.write("k", not_strings[0]) }, "TypeError"
  check "write Integer refused", raised { s.write("k", not_strings[1]) }, "TypeError"
  check "negative ttl refused", raised { s.write("k", "v", ttl_ms: -1) }, "ArgumentError"
  check "empty key refused", raised { s.read("") }, "ArgumentError"
  check "long key refused", raised { s.read("k" * 1025) }, "ArgumentError"
  check "bad namespace refused", raised { store(db, "Catalog") }, "ArgumentError"
  check "zero ttl write stores nothing", [s.write("zero", "v", ttl_ms: 0), s.read("zero")], [false, nil]
  calls = 0
  2.times do
    s.fetch("zero", ttl_ms: 0) do
      calls += 1
      "v#{calls}"
    end
  end
  check "zero ttl fetch computes every time", [calls, s.read("zero")], [2, nil]
  calls = 0
  2.times do
    s.fetch("none") do
      calls += 1
      nil
    end
  end
  check "nil from a block is not stored", [calls, s.count], [2, 3]
  check "false from a block refused", raised { s.fetch("f") { false } }, "TypeError"
  check "block error reaches the caller", raised { s.fetch("boom") { raise ArgumentError, "upstream" } }, "ArgumentError"
  check "nothing stored for a block error", s.read("boom"), nil
  db.close
end

def ttl
  db = cache_at(fresh("ttl"))
  s = store(db)
  s.write("short", "v", ttl_ms: 1000)
  s.write("forever", "v")
  s.clock.advance(999)
  check "hit 1 ms before expiry", s.read("short"), "v"
  s.clock.advance(1)
  check "miss at expiry", s.read("short"), nil
  check "expired entries counted", s.count(live: false), 1
  s.clock.advance(365 * 86_400_000)
  check "no ttl never expires", s.read("forever"), "v"
  s.write("live", "old", ttl_ms: 5000)
  check "fill keeps a live entry", s.fetch("live", ttl_ms: 5000) { "new" }, "old"
  s.write("live", "replaced", ttl_ms: 5000)
  check "write replaces a live entry", s.read("live"), "replaced"
  s.clock.advance(5000)
  check "fill replaces an expired entry", s.fetch("live", ttl_ms: 5000) { "refilled" }, "refilled"
  check "stats", s.stats.to_s, "hits=4 misses=2 fills=1 busy=0"
  db.close
end

def namespaces
  db = cache_at(fresh("namespaces"))
  a = store(db, "catalog")
  b = store(db, "search")
  a.write("k", "catalog value", ttl_ms: 10)
  b.write("k", "search value", ttl_ms: 10)
  check "same key, two namespaces", [a.read("k"), b.read("k")], ["catalog value", "search value"]
  a.delete("k")
  check "delete stays in its namespace", [a.read("k"), b.read("k")], [nil, "search value"]
  a.write("k", "again", ttl_ms: 10)
  a.clock.advance(10)
  check "prune stays in its namespace", [a.prune(100), b.count, b.count(live: true)], [1, 1, 1]
  db.close
end

def restart
  path = fresh("restart")
  db = cache_at(path)
  s = store(db)
  s.write("kept", "persisted", ttl_ms: 60_000)
  s.write("gone", "deleted")
  s.delete("gone")
  db.close
  db = connect(path)
  s = store(db, "catalog", START + 59_999)
  check "value survives a restart", [s.read("kept"), s.read("gone")], ["persisted", nil]
  s.clock.advance(1)
  check "expiry survives a restart", s.read("kept"), nil
  db.close
end

# Another process writes; this one reads, and the other way round.
def two_processes
  path = fresh("processes")
  cache_at(path).close
  r, w = IO.pipe
  pid = fork do
    r.close
    db = connect(path)
    s = store(db)
    s.write("from-child", "written by the child", ttl_ms: 1000)
    w.write(s.read("from-parent").nil? ? "miss" : "hit")
    w.close
    db.close
    exit!(0)
  end
  w.close
  child_saw = r.read
  r.close
  Process.wait(pid)
  db = connect(path)
  s = store(db)
  check "child saw nothing yet", child_saw, "miss"
  check "parent reads the child's value", s.read("from-child"), "written by the child"
  s.write("from-parent", "written by the parent")
  db.close
  r, w = IO.pipe
  pid = fork do
    r.close
    db = connect(path)
    w.write(store(db).read("from-parent").to_s)
    w.close
    db.close
    exit!(0)
  end
  w.close
  check "another child reads the parent's value", r.read, "written by the parent"
  r.close
  Process.wait(pid)
end

# Two processes miss the same key and compute different values. While both compute, a
# third connection writes with busy_timeout 0 (no lock is held). Then a fills first,
# b second: b's fetch returns a's value, so both callers see the same.
def racing_fill
  path = fresh("race")
  cache_at(path).close
  started_r, started_w = IO.pipe
  results_r, results_w = IO.pipe
  gos = []
  pids = []
  %w[a b].each do |name|
    go_r, go_w = IO.pipe
    gos << go_w
    pids << fork do
      started_r.close
      results_r.close
      go_w.close
      db = connect(path)
      s = store(db)
      value = s.fetch("summary/tea", ttl_ms: 60_000) do
        started_w.write(name)
        started_w.flush
        go_r.read(1)
        "computed by #{name}"
      end
      results_w.write("#{name}=#{value}|fills=#{s.stats.fills};")
      results_w.flush
      db.close
      exit!(0)
    end
    go_r.close
  end
  started_w.close
  results_w.close
  check "both missed and compute", started_r.read(2).chars.sort.join, "ab"
  db = connect(path, 0)
  other = store(db, "other")
  check "a write while both compute", other.write("probe", "no lock held"), true
  gos[0].write("g")
  gos[0].close
  first = read_until(results_r, ";")
  gos[1].write("g")
  gos[1].close
  second = read_until(results_r, ";")
  results_r.close
  pids.each { |pid| Process.wait(pid) }
  check "first fill wins", first, "a=computed by a|fills=1;"
  check "late filler returns the stored value", second, "b=computed by a|fills=0;"
  check "stored value", store(db).read("summary/tea"), "computed by a"
  db.close
end

def read_until(io, stop)
  text = ""
  loop do
    char = io.read(1)
    break if char.nil?

    text += char
    break if char == stop
  end
  text
end

def pruning
  db = cache_at(fresh("prune"))
  s = store(db)
  other = store(db, "other")
  25.times { |i| s.write("old-#{i}", "x", ttl_ms: 100 + i) }
  5.times { |i| s.write("live-#{i}", "x", ttl_ms: 10_000) }
  3.times { |i| other.write("old-#{i}", "x", ttl_ms: 100) }
  s.clock.advance(1000)
  other.clock.advance(1000)
  batches = []
  4.times { batches << s.prune(10) }
  check "prune in batches", batches, [10, 10, 5, 0]
  check "live entries kept", s.count, 5
  check "other namespace untouched", other.count(live: false), 3
  check "prune limit must be positive", raised { s.prune(0) }, "ArgumentError"
  db.close
end

# A writer holds the cache file's lock. Reads still work in WAL; writes are misses with
# on_busy: :miss and errors with on_busy: :raise. Then a rollback-journal cache held
# exclusively: reads are misses too.
def locked
  path = fresh("locked")
  holder = cache_at(path)
  db = connect(path, 0)
  s = store(db)
  loud = store(db, "catalog", on_busy: :raise)
  s.write("cached", "before the lock")
  holder.run("BEGIN IMMEDIATE")
  holder.write("INSERT INTO spin_cache (namespace, key, value, written_at) VALUES ('x', 'x', 'x', 0)", [])
  check "read while locked (wal)", s.read("cached"), "before the lock"
  check "write while locked is skipped", s.write("new", "v"), false
  check "fetch while locked computes", s.fetch("new") { "computed" }, "computed"
  check "nothing stored while locked", s.read("new"), nil
  check "delete while locked is skipped", s.delete("cached"), false
  check "prune while locked is skipped", s.prune(10), 0
  check "on_busy raise", raised { loud.write("new", "v") }, "Spinoff::DatabaseBusy"
  check "block error wins over busy", raised { s.fetch("new") { raise IOError, "upstream" } }, "IOError"
  check "busy counted", s.stats.busy, 4
  holder.run("COMMIT")
  check "write after the lock", s.write("new", "v"), true
  db.close
  holder.close

  path = fresh("exclusive")
  holder = Spinoff.sqlite(path, journal_mode: "delete", busy_timeout: 2000)
  SpinCache.install(holder)
  db = Spinoff.sqlite(path, busy_timeout: 0)
  s = store(db)
  s.write("cached", "v")
  holder.run("BEGIN EXCLUSIVE")
  check "read while held exclusively is a miss", s.read("cached"), nil
  check "on_busy raise on read", raised { store(db, "catalog", on_busy: :raise).read("cached") }, "Spinoff::DatabaseBusy"
  holder.run("COMMIT")
  check "read after the lock", s.read("cached"), "v"
  db.close
  holder.close
end

def catalog
  app = connect(fresh("app"))
  Catalog.install(app)
  Catalog.seed(app, 50)
  cache_db = cache_at(fresh("catalog-cache"))
  s = store(cache_db)
  cached = CachedCatalog.new(Catalog.new(app), s, 300_000)
  first = cached.summary("tea")
  # The expected head of the summary, from SQL rather than from Catalog#summary.
  sql = "SELECT count(*), sum(stock > 0), min(price_cents), max(price_cents) FROM products WHERE category = 'tea'"
  row = nil
  app.each_values(sql, []) { |values| row = values }
  head = "{\"category\":\"tea\",\"count\":#{row[0]},\"in_stock\":#{row[1]},\"min\":#{(row[2] * 110 + 50) / 100},"
  check "summary", [row[0], first.start_with?(head), first.include?("\"max\":#{(row[3] * 110 + 50) / 100},")], [50, true, true]
  check "second request is a hit", [cached.summary("tea") == first, s.stats.to_s], [true, "hits=1 misses=1 fills=1 busy=0"]
  check "app database has no cache table", app.table_exists?("spin_cache"), false
  check "update of a missing product", raised { cached.update_price(999_999, 100) }, "ArgumentError"
  check "failed write keeps the cache", cached.summary("tea") == first, true
  cheapest = app.single_value("SELECT id FROM products WHERE category = 'tea' AND stock > 0 ORDER BY price_cents, id LIMIT 1", [])
  cached.update_price(cheapest, 100)
  after = cached.summary("tea")
  check "committed write invalidates", [after == first, after.include?("\"min\":110")], [false, true]
  check "other categories untouched", s.read("summary/sweets"), nil
  check "stats after invalidation", s.stats.to_s, "hits=2 misses=3 fills=2 busy=0"
  cache_db.close
  app.close
end

# NUL bytes are text and round-trip; bytes that are not valid UTF-8 are refused, so both
# runtimes read back exactly what was written.
def binary_values
  db = cache_at(fresh("binary"))
  s = store(db)
  s.write("nul", "a\u0000b")
  check "NUL bytes round trip", s.read("nul").bytes, [97, 0, 98]
  check "invalid UTF-8 refused", raised { s.write("bad", "caf\xC3".dup.force_encoding("UTF-8")) }, "ArgumentError"
  check "binary bytes refused", raised { s.write("bin", "\xFF\xFE".dup.force_encoding("BINARY")) }, "ArgumentError"
  check "refused from a block too", raised { s.fetch("bin") { "\xFF".dup.force_encoding("BINARY") } }, "ArgumentError"
  check "nothing stored for them", s.count, 1
  s.write("ascii-binary", "plain".dup.force_encoding("BINARY"))
  back = s.read("ascii-binary")
  check "valid UTF-8 in another encoding is read back as UTF-8", [back, back.encoding.to_s], %w[plain UTF-8]
  db.close
end

# A damaged file raises Spinoff::SQLiteError and is never deleted for you. Deleting it
# with its -wal and -shm, then installing again, recovers.
def damaged_files
  garbage = fresh("garbage")
  File.write(garbage, "not a database " * 100)
  truncated = fresh("truncated")
  db = Spinoff.sqlite(truncated, journal_mode: "delete")
  SpinCache.install(db)
  s = store(db)
  300.times { |i| s.write("key#{i}", "v" * 200) }
  db.close
  data = File.binread(truncated)
  File.binwrite(truncated, data[0, data.bytesize / 2])
  [["garbage", garbage], ["truncated", truncated]].each do |name, path|
    check "#{name} file raises", raised { cache_at(path).close }, "Spinoff::SQLiteError"
    check "#{name} file is left alone", File.exist?(path), true
    [path, "#{path}-wal", "#{path}-shm"].each { |f| File.delete(f) if File.exist?(f) }
    db = cache_at(path)
    check "#{name} file recovered by deleting it", store(db).write("k", "v"), true
    db.close
  end
end

install
values
binary_values
damaged_files
ttl
namespaces
restart
two_processes
racing_fill
pruning
locked
catalog
puts $failures == 0 ? "all checks pass" : "#{$failures} checks failed"
exit($failures == 0 ? 0 : 1)
