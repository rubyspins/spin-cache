# SpinCache's checks as specs, the same on CRuby and as a native binary. A manual clock
# drives time; processes are ordered with pipes, never with sleeps.
#
#   ruby -I lib -I "$SPINOFF_LIB" -I "$SPIN_SPEC_LIB" spec/spin_cache_spec.rb
require "spin_spec"
require_relative "../lib/spin_cache"
require_relative "../examples/catalog"

DIR = "build/spec-data"
Dir.mkdir("build") unless Dir.exist?("build")
Dir.mkdir(DIR) unless Dir.exist?(DIR)
START = 1_800_000_000_000
$files = 0

# A path no other example uses, with no leftover database files.
def fresh(name)
  $files += 1
  path = "#{DIR}/#{name}-#{$files}.sqlite3"
  [path, "#{path}-wal", "#{path}-shm", "#{path}-journal"].each { |f| File.delete(f) if File.exist?(f) }
  path
end

def connect(path, busy = 2000)
  Spinoff.sqlite(path, journal_mode: "wal", synchronous: "normal", busy_timeout: busy)
end

def cache_at(path)
  db = connect(path)
  SpinCache.install(db)
  db
end

def store_on(db, ns = "catalog", now = START, on_busy: :miss)
  SpinCache::Store.new(db, ns, clock: SpinCache::ManualClock.new(now), on_busy: on_busy)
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

describe "SpinCache.install" do
  let(:db) { cache_at(fresh("install")) }
  after { db.close }

  it("records schema version 1") { expect(db.single_value("SELECT max(version) FROM spin_cache_schema", [])).to eq(1) }

  it("is a no-op the second time") do
    SpinCache.install(db)
    expect(db.single_value("SELECT count(*) FROM spin_cache_schema", [])).to eq(1)
  end

  it("refuses a newer schema") do
    db.write("UPDATE spin_cache_schema SET version = 2", [])
    expect { SpinCache.install(db) }.to raise_error(SpinCache::Error)
  end
end

describe SpinCache::Store do
  let(:db) { cache_at(fresh("store")) }
  let(:store) { store_on(db) }
  after { db.close }

  describe "values" do
    it("round-trips text") do
      store.write("plain", "抹茶 ¥1,200")
      expect(store.read("plain")).to eq("抹茶 ¥1,200")
    end

    it("keeps digits as text") do
      store.write("digits", "007")
      expect(store.read("digits")).to eq("007")
    end

    it("treats an empty string as a hit") do
      store.write("empty", "")
      expect(store.read("empty")).to eq("")
    end

    it("answers nil for a missing key") { expect(store.read("absent")).to be_nil }

    it("refuses values that are not Strings") do
      expect { store.write("k", nil) }.to raise_error(TypeError)
      expect { store.write("k", false) }.to raise_error(TypeError)
      expect { store.write("k", 12) }.to raise_error(TypeError)
    end

    it("refuses a negative ttl") { expect { store.write("k", "v", ttl_ms: -1) }.to raise_error(ArgumentError) }

    it("refuses empty and long keys") do
      expect { store.read("") }.to raise_error(ArgumentError)
      expect { store.read("k" * 1025) }.to raise_error(ArgumentError)
    end

    it("refuses a bad namespace") { expect { store_on(db, "Catalog") }.to raise_error(ArgumentError) }

    it("stores nothing for a zero ttl") do
      expect(store.write("zero", "v", ttl_ms: 0)).to be_falsey
      expect(store.read("zero")).to be_nil
    end

    it("computes every time with a zero ttl") do
      calls = 0
      2.times { store.fetch("zero", ttl_ms: 0) { calls += 1; "v#{calls}" } }
      expect(calls).to eq(2)
      expect(store.read("zero")).to be_nil
    end

    it("does not store nil from a block") do
      calls = 0
      2.times { store.fetch("none") { calls += 1; nil } }
      expect(calls).to eq(2)
      expect(store.count).to eq(0)
    end

    it("refuses false from a block") { expect { store.fetch("f") { false } }.to raise_error(TypeError) }

    it("lets a block error reach the caller and stores nothing") do
      expect { store.fetch("boom") { raise ArgumentError, "upstream" } }.to raise_error(ArgumentError, "upstream")
      expect(store.read("boom")).to be_nil
    end
  end

  describe "bytes" do
    it("round-trips NUL bytes") do
      store.write("nul", "a\u0000b")
      expect(store.read("nul").bytes).to eq([97, 0, 98])
    end

    it("refuses invalid UTF-8 and binary bytes, from a block too, storing nothing") do
      expect { store.write("bad", "caf\xC3".dup.force_encoding("UTF-8")) }.to raise_error(ArgumentError)
      expect { store.write("bin", "\xFF\xFE".dup.force_encoding("BINARY")) }.to raise_error(ArgumentError)
      expect { store.fetch("bin") { "\xFF".dup.force_encoding("BINARY") } }.to raise_error(ArgumentError)
      expect(store.count).to eq(0)
    end

    it("reads valid UTF-8 in another encoding back as UTF-8") do
      store.write("ascii-binary", "plain".dup.force_encoding("BINARY"))
      back = store.read("ascii-binary")
      expect(back).to eq("plain")
      expect(back.encoding.to_s).to eq("UTF-8")
    end
  end

  describe "ttl" do
    before do
      store.write("short", "v", ttl_ms: 1000)
      store.write("forever", "v")
    end

    it("hits 1 ms before expiry") do
      store.clock.advance(999)
      expect(store.read("short")).to eq("v")
    end

    it("misses at expiry and counts the expired entry") do
      store.clock.advance(1000)
      expect(store.read("short")).to be_nil
      expect(store.count(live: false)).to eq(1)
    end

    it("never expires without a ttl") do
      store.clock.advance(365 * 86_400_000)
      expect(store.read("forever")).to eq("v")
    end

    context "with a live entry" do
      before { store.write("live", "old", ttl_ms: 5000) }

      it("keeps it on a fill") { expect(store.fetch("live", ttl_ms: 5000) { "new" }).to eq("old") }

      it("replaces it on a write") do
        store.write("live", "replaced", ttl_ms: 5000)
        expect(store.read("live")).to eq("replaced")
      end

      it("replaces it on a fill once expired") do
        store.clock.advance(5000)
        expect(store.fetch("live", ttl_ms: 5000) { "refilled" }).to eq("refilled")
        expect(store.stats.to_s).to eq("hits=0 misses=1 fills=1 busy=0")
      end
    end
  end

  describe "namespaces" do
    let(:other) { store_on(db, "search") }

    before do
      store.write("k", "catalog value", ttl_ms: 10)
      other.write("k", "search value", ttl_ms: 10)
    end

    it("keeps the same key apart") { expect([store.read("k"), other.read("k")]).to eq(["catalog value", "search value"]) }

    it("deletes only in its own") do
      store.delete("k")
      expect([store.read("k"), other.read("k")]).to eq([nil, "search value"])
    end

    it("prunes only its own") do
      store.clock.advance(10)
      expect(store.prune(100)).to eq(1)
      expect(other.count).to eq(1)
    end
  end

  describe "pruning" do
    let(:other) { store_on(db, "other") }

    before do
      25.times { |i| store.write("old-#{i}", "x", ttl_ms: 100 + i) }
      5.times { |i| store.write("live-#{i}", "x", ttl_ms: 10_000) }
      3.times { |i| other.write("old-#{i}", "x", ttl_ms: 100) }
      store.clock.advance(1000)
      other.clock.advance(1000)
    end

    it("deletes in batches and keeps live entries") do
      expect(Array.new(4) { store.prune(10) }).to eq([10, 10, 5, 0])
      expect(store.count).to eq(5)
      expect(other.count(live: false)).to eq(3)
    end

    it("needs a positive limit") { expect { store.prune(0) }.to raise_error(ArgumentError) }
  end
end

describe "A cache file" do
  it("keeps values and expiry across a restart") do
    path = fresh("restart")
    db = cache_at(path)
    s = store_on(db)
    s.write("kept", "persisted", ttl_ms: 60_000)
    s.write("gone", "deleted")
    s.delete("gone")
    db.close
    db = connect(path)
    s = store_on(db, "catalog", START + 59_999)
    expect([s.read("kept"), s.read("gone")]).to eq(["persisted", nil])
    s.clock.advance(1)
    expect(s.read("kept")).to be_nil
    db.close
  end

  context "when damaged" do
    let(:garbage) do
      path = fresh("garbage")
      File.write(path, "not a database " * 100)
      path
    end

    let(:truncated) do
      path = fresh("truncated")
      db = Spinoff.sqlite(path, journal_mode: "delete")
      SpinCache.install(db)
      s = store_on(db)
      300.times { |i| s.write("key#{i}", "v" * 200) }
      db.close
      data = File.binread(path)
      File.binwrite(path, data[0, data.bytesize / 2])
      path
    end

    it("raises and is left alone, and deleting it recovers") do
      [garbage, truncated].each do |path|
        expect { cache_at(path).close }.to raise_error(Spinoff::SQLiteError)
        expect(File.exist?(path)).to be_truthy
        [path, "#{path}-wal", "#{path}-shm"].each { |f| File.delete(f) if File.exist?(f) }
        db = cache_at(path)
        expect(store_on(db).write("k", "v")).to be_truthy
        db.close
      end
    end
  end
end

describe "Two processes" do
  it("see each other's values") do
    path = fresh("processes")
    cache_at(path).close
    r, w = IO.pipe
    pid = fork do
      r.close
      db = connect(path)
      s = store_on(db)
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
    s = store_on(db)
    expect(child_saw).to eq("miss")
    expect(s.read("from-child")).to eq("written by the child")
    s.write("from-parent", "written by the parent")
    db.close
    r, w = IO.pipe
    pid = fork do
      r.close
      db = connect(path)
      w.write(store_on(db).read("from-parent").to_s)
      w.close
      db.close
      exit!(0)
    end
    w.close
    expect(r.read).to eq("written by the parent")
    r.close
    Process.wait(pid)
  end

  # Two processes miss the same key and compute different values. While both compute, a
  # third connection writes with busy_timeout 0 (no lock is held). Then a fills first,
  # b second: b's fetch returns a's value, so both callers see the same.
  it("racing to fill agree on the first value") do
    path = fresh("race")
    cache_at(path).close
    started_r, started_w = IO.pipe
    results_r, results_w = IO.pipe
    gos = []
    pids = []
    ["a", "b"].each do |name|
      go_r, go_w = IO.pipe
      gos << go_w
      pids << fork do
        started_r.close
        results_r.close
        go_w.close
        db = connect(path)
        s = store_on(db)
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
    expect(started_r.read(2).chars.sort.join).to eq("ab")
    db = connect(path, 0)
    expect(store_on(db, "other").write("probe", "no lock held")).to be_truthy
    gos[0].write("g")
    gos[0].close
    first = read_until(results_r, ";")
    gos[1].write("g")
    gos[1].close
    second = read_until(results_r, ";")
    results_r.close
    pids.each { |pid| Process.wait(pid) }
    expect(first).to eq("a=computed by a|fills=1;")
    expect(second).to eq("b=computed by a|fills=0;")
    expect(store_on(db).read("summary/tea")).to eq("computed by a")
    db.close
  end
end

# A writer holds the cache file's lock. Reads still work in WAL; writes are misses with
# on_busy: :miss and errors with on_busy: :raise. Then a rollback-journal cache held
# exclusively: reads are misses too.
describe "A locked cache" do
  context "in WAL mode" do
    let(:path) { fresh("locked") }
    let(:holder) { cache_at(path) }
    let(:db) { connect(path, 0) }
    let(:store) { store_on(db) }

    before do
      holder
      store.write("cached", "before the lock")
      holder.run("BEGIN IMMEDIATE")
      holder.write("INSERT INTO spin_cache (namespace, key, value, written_at) VALUES ('x', 'x', 'x', 0)", [])
    end

    after do
      db.close
      holder.close
    end

    it("still reads, skips writes, deletes and prunes, and counts them busy") do
      expect(store.read("cached")).to eq("before the lock")
      expect(store.write("new", "v")).to be_falsey
      expect(store.fetch("new") { "computed" }).to eq("computed")
      expect(store.read("new")).to be_nil
      expect(store.delete("cached")).to be_falsey
      expect(store.prune(10)).to eq(0)
      expect(store.stats.busy).to eq(4)
      holder.run("COMMIT")
    end

    it("raises with on_busy: :raise") do
      expect { store_on(db, "catalog", on_busy: :raise).write("new", "v") }.to raise_error(Spinoff::DatabaseBusy)
      holder.run("COMMIT")
    end

    it("lets a block error win over busy") do
      expect { store.fetch("new") { raise IOError, "upstream" } }.to raise_error(IOError)
      holder.run("COMMIT")
    end

    it("writes once the lock is gone") do
      holder.run("COMMIT")
      expect(store.write("new", "v")).to be_truthy
    end
  end

  context "held exclusively in rollback-journal mode" do
    it("misses on read, or raises with on_busy: :raise") do
      path = fresh("exclusive")
      holder = Spinoff.sqlite(path, journal_mode: "delete", busy_timeout: 2000)
      SpinCache.install(holder)
      db = Spinoff.sqlite(path, busy_timeout: 0)
      s = store_on(db)
      s.write("cached", "v")
      holder.run("BEGIN EXCLUSIVE")
      expect(s.read("cached")).to be_nil
      expect { store_on(db, "catalog", on_busy: :raise).read("cached") }.to raise_error(Spinoff::DatabaseBusy)
      holder.run("COMMIT")
      expect(s.read("cached")).to eq("v")
      db.close
      holder.close
    end
  end
end

describe CachedCatalog do
  let(:app) do
    db = connect(fresh("app"))
    Catalog.install(db)
    Catalog.seed(db, 50)
    db
  end
  let(:cache_db) { cache_at(fresh("catalog-cache")) }
  let(:store) { store_on(cache_db) }
  let(:cached) { CachedCatalog.new(Catalog.new(app), store, 300_000) }
  let(:first) { cached.summary("tea") }

  after do
    cache_db.close
    app.close
  end

  it("summarizes a category, as SQL counts it") do
    sql = "SELECT count(*), sum(stock > 0), min(price_cents), max(price_cents) FROM products WHERE category = 'tea'"
    row = nil
    app.each_values(sql, []) { |values| row = values }
    head = "{\"category\":\"tea\",\"count\":#{row[0]},\"in_stock\":#{row[1]},\"min\":#{(row[2] * 110 + 50) / 100},"
    expect(row[0]).to eq(50)
    expect(first).to start_with(head)
    expect(first).to include("\"max\":#{(row[3] * 110 + 50) / 100},")
  end

  it("answers the second request from the cache") do
    first
    expect(cached.summary("tea")).to eq(first)
    expect(store.stats.to_s).to eq("hits=1 misses=1 fills=1 busy=0")
  end

  it("keeps the cache table out of the app database") do
    first
    expect(app.table_exists?("spin_cache")).to be_falsey
  end

  it("keeps the cache when a write fails") do
    first
    expect { cached.update_price(999_999, 100) }.to raise_error(ArgumentError)
    expect(cached.summary("tea")).to eq(first)
  end

  it("drops the summary after a committed write") do
    first
    cheapest = app.single_value("SELECT id FROM products WHERE category = 'tea' AND stock > 0 ORDER BY price_cents, id LIMIT 1", [])
    cached.update_price(cheapest, 100)
    after = cached.summary("tea")
    expect(after).not_to eq(first)
    expect(after).to include("\"min\":110")
    expect(store.read("summary/sweets")).to be_nil
    expect(store.stats.to_s).to eq("hits=0 misses=3 fills=2 busy=0")
  end
end

exit SpinSpec.run($stdout, ARGV)
