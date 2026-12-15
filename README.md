# SpinCache

An optional cache for Spinel and CRuby apps, kept in a disposable SQLite file of its
own through spin-off (v0.8.3 or later). It is not a session store and never holds
authoritative data: deleting the file at any time loses only work.

```ruby
require "spin_cache"

cache_db = Spinoff.sqlite("var/cache.sqlite3", journal_mode: "wal", synchronous: "normal",
                          busy_timeout: 50)
SpinCache.install(cache_db)                 # explicit; run it from a setup command
store = SpinCache::Store.new(cache_db, "catalog")

store.fetch("summary/tea", ttl_ms: 300_000) { catalog.summary("tea") }   # => String
store.write("summary/tea", text, ttl_ms: 300_000)
store.read("summary/tea")                   # => String or nil
store.delete("summary/tea")                 # => true when an entry was removed
store.prune(500)                            # => expired entries deleted (at most 500)
store.count                                 # live entries; count(live: false) for expired
store.stats.to_s                            # "hits=… misses=… fills=… busy=…"
```

`examples/catalog.rb` caches a public catalog's category summary and drops it after a
price change commits.

## Schema

`SpinCache.install(db)` creates `spin_cache` (primary key namespace + key, WITHOUT
ROWID) and `spin_cache_schema`, inside one immediate transaction. It is safe to run
again and raises `SpinCache::Error` when the file holds a newer schema. Nothing runs it
for you, and it belongs on the cache's own file: never install it in, or migrate, the
app database.

## Rules

- **Namespaces** match `[a-z0-9][a-z0-9_.:-]{0,63}`. Reads, writes, deletes, prunes and
  counts only see their own namespace.
- **Keys** are non-empty Strings up to 1024 bytes.
- **Values** are text Strings, stored as SQLite TEXT and read back byte for byte. `""` is
  a value (a hit). Encode anything else yourself: JSON for structures, Base64 for
  binary. Nothing is ever deserialized into Ruby objects (no Marshal, no YAML).
- **nil** means "no value". `read` returns nil on a miss. A `fetch` block returning nil
  stores nothing, so it runs again next time; to cache "not found", store a marker such
  as `"null"`. Writing nil, false or any non-String raises `TypeError`, and so does a
  block returning one.
- **TTL** is whole milliseconds from the store's clock (`SystemClock`, or `ManualClock`
  in tests). An entry written at T with `ttl_ms: N` is a hit while now < T + N and a miss
  from T + N on. `nil` never expires. `0` stores nothing: `write` returns false and
  `fetch` computes and returns every time. A negative TTL raises `ArgumentError`.
  Expired entries stay in the file until `prune`.

## Filling, concurrency and errors

- **The block runs with nothing open.** `fetch` reads, then runs the block with no cache
  statement or transaction open, then stores in one short `BEGIN IMMEDIATE`. Call it
  outside the app's own write transactions as well, so a slow computation never holds a
  write lock.
- **The first fill wins.** When several processes miss the same key and compute, the
  first fill to commit is kept. A later fill does not replace a live entry: its `fetch`
  returns the stored value instead of its own, so every racer answers the same. An
  expired entry is replaced. `write` always replaces; use it, or `delete`, when the
  source changed.
- **Busy is a miss by default.** A busy cache (still locked after the connection's
  `busy_timeout`) is a deliberate miss with `on_busy: :miss`:
  - `read` returns nil;
  - `write` and `delete` return false;
  - `fetch` computes and returns without storing;
  - `prune` returns 0.

  `stats.busy` counts these. With `on_busy: :raise` they raise `Spinoff::DatabaseBusy`
  instead. In WAL mode reads are not blocked by a writer; a rollback-journal file held
  `EXCLUSIVE` blocks reads too. Keep the cache connection's `busy_timeout` short, so a
  busy cache costs little more than a miss.
- **Block errors always reach the caller.** Only the cache's own statements are guarded.
  An error raised by a `fetch` block propagates, even when the cache is busy too, and
  nothing is stored for it.

## Invalidation

Invalidate after the app's write commits, never inside its transaction: a rollback must
leave the cache alone, and a cache delete inside the transaction would run before the
commit. `CachedCatalog#update_price` commits, then deletes. If the delete is refused as
busy, the old value stays until its TTL ends, so the TTL bounds how stale an entry can
get; choose it with that in mind, or use `on_busy: :raise` for the delete and retry.

Cache only what is the same for every visitor, such as a public catalog page. Never put
a per-user response (a cart, a member price, anything behind a login) under a shared
key.

## Pruning

`prune(limit)` deletes up to `limit` expired entries of the namespace, the oldest expiry
first, in one statement, and returns how many it deleted. Call it from a timer or a job
until it returns less than the limit. Each batch holds the write lock only for its own
delete.

## When caching does not help

From `bench.rb` (2,000 products per category, WAL, `synchronous=normal`), in
microseconds per operation:

| | macOS arm64, CRuby | macOS arm64, native | Linux amd64 (emulated), CRuby | Linux amd64 (emulated), native |
|---|---:|---:|---:|---:|
| summary, direct | 3,450 | 940 | 5,440 | 1,445 |
| summary, miss (compute + store) | 3,451 | 996 | 5,423 | 1,552 |
| summary, hit | 4.0 | 2.6 | 6.1 | 3.0 |
| price by id, direct | 2.0 | 2.1 | 2.8 | 1.9 |
| price by id, hit | 4.1 | 2.6 | 6.5 | 3.5 |

A hit costs about one indexed SQLite read, roughly 3–6 µs. Caching pays off when the work
costs much more than that and is read more often than it changes: the summary is
360–890 times faster as a hit. It does not help in these cases:

- **Cheap work.** A primary-key lookup is already one indexed read, so a hit is slower
  (4.1 µs against 2.0 µs on CRuby).
- **Data that changes about as often as it is read.** Each miss adds a store to the full
  computation, 6–7% natively.
- **Per-user responses.** They don't belong in a shared cache at all.
- **Small datasets on native builds.** The native runtime already makes the direct
  computation 3–4 times cheaper, so the threshold for caching sits higher there.

## Checks

```sh
SPINEL_ROOT=/path/to/spinel SPINOFF_LIB=/path/to/spinoff/lib bin/check
```

`bin/check` runs `check.rb` on CRuby, compiles it with `spinel --strict-require`,
runs the binary, and diffs the two outputs; each run also asserts its own values. Then it
runs `bench.rb` both ways and prints the timings without comparing them. Data goes to
`build/`; on Docker Desktop, run it on the container's own disk, not a bind mount
(cross-process SQLite locking is unreliable there).

`check.rb` covers:

- install;
- the value, nil, false, zero-TTL and key rules;
- the TTL boundary;
- fill and write replacement;
- namespace isolation;
- a restart;
- two independent processes;
- a racing fill across two processes, with a third connection writing while both compute;
- pruning in batches;
- a locked database (WAL writer and rollback-journal exclusive), with both `on_busy`
  modes and a block error during busy;
- the catalog, with invalidation after commit only.

## Limits

- One SQLite file, one machine. Processes share it; hosts do not.
- No size bound: entries leave only by expiry and `prune`, or `delete`. Use TTLs and
  prune regularly.
- No stampede protection beyond "first fill wins". Racers all compute; only one result
  is kept.
- Needs spin-off 0.8.3 natively. Before it, a write refused as busy could leave the
  connection locked out of writing after the lock was gone (shogi-dojo/spinoff#16).
