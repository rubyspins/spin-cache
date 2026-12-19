# SpinCache

A small cache in a disposable SQLite file of its own, through
[spin-off](https://github.com/rubyspins/spinoff) 0.8.3 or later. The same code runs on
CRuby and compiles to a native binary with [Spinel](https://github.com/matz/spinel). It
is not a session store and never holds authoritative data: deleting the file at any time
loses only work.

**Nothing limits the file's size.** Entries leave only by expiry plus `prune`, or by
`delete`. Give entries a TTL and prune from a timer or a job:

```ruby
loop { break if store.prune(500) < 500 }   # e.g. every few minutes
```

## Use

```ruby
# Gemfile: gem "spin-cache"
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

[`examples/catalog.rb`](examples/catalog.rb) caches a public catalog's category summary
and drops it after a price change commits; [`examples/catalog_app.rb`](examples/catalog_app.rb)
runs it.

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
- **Values** are valid UTF-8 Strings, NUL bytes included, stored as SQLite TEXT and read
  back byte for byte as UTF-8. `""` is a value (a hit). Other bytes raise
  `ArgumentError`: encode them yourself, JSON for structures, Base64 for binary. Nothing
  is ever deserialized into Ruby objects (no Marshal, no YAML).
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

## A damaged file

A truncated or corrupt file raises `Spinoff::SQLiteError` (`file is not a database`,
`database disk image is malformed`) when opened or used. SpinCache never deletes it for
you. To recover: stop the app, delete the file with its `-wal` and `-shm`, start again
and run `SpinCache.install`.

## Pruning

`prune(limit)` deletes up to `limit` expired entries of the namespace, the oldest expiry
first, in one statement, and returns how many it deleted. Call it from a timer or a job
until it returns less than the limit. Each batch holds the write lock only for its own
delete.

## When caching does not help

From `bench.rb` (2,000 products per category, WAL, `synchronous=normal`), in
microseconds per operation, with spin-off 0.8.4 on 15 December 2026. macOS is an Apple silicon
Mac; Linux is a GitHub `ubuntu-24.04` runner.

| | macOS arm64, CRuby | macOS arm64, native | Linux amd64, CRuby | Linux amd64, native |
|---|---:|---:|---:|---:|
| summary, direct | 3,735 | 1,019 | 3,730 | 880 |
| summary, miss (compute + store) | 3,774 | 1,057 | 3,806 | 907 |
| summary, hit | 5.0 | 4.2 | 4.3 | 2.7 |
| price by id, direct | 2.6 | 3.0 | 2.4 | 1.6 |
| price by id, hit | 5.0 | 4.2 | 4.4 | 2.7 |

A hit costs about one indexed SQLite read, roughly 3–5 µs. Caching pays off when the work
costs much more than that and is read more often than it changes: the summary is
240–870 times faster as a hit. It does not help in these cases:

- **Cheap work.** A primary-key lookup is already one indexed read, so a hit is slower
  (5.0 µs against 2.6 µs on CRuby, macOS).
- **Data that changes about as often as it is read.** Each miss adds a store to the full
  computation, 3–4% natively.
- **Per-user responses.** They don't belong in a shared cache at all.
- **Small datasets on native builds.** The native runtime already makes the direct
  computation about 4 times cheaper, so the threshold for caching sits higher there.

## Native builds

Point Spinel at the installed gems:

```sh
lib() { ruby -e "print Gem::Specification.find_by_name('$1').full_gem_path"; }
spinel --strict-require -I "$(lib spin-cache)/lib" -I "$(lib spin-off)/lib" app.rb -o app
```

## Type signatures

The gem ships RBS signatures for its public API in `sig/spin_cache.rbs`: `SpinCache.install`,
`Store`, `Stats` and the two clocks. Editors and type checkers that read RBS pick them up
from the installed gem, and `rbs -I sig validate` checks them.

Spinel can take them too (`--rbs`). It trusts a signature and emits native code from it,
so `--strict-rbs` is worth passing with it: it refuses a build where the code contradicts
or silently drops a signature.

```sh
spinel --strict-require --rbs "$(lib spin-cache)/sig" --strict-rbs \
  -I "$(lib spin-cache)/lib" -I "$(lib spin-off)/lib" app.rb -o app
```

Two things change with `--rbs`:

- A call that passes a statically wrong type, such as `store.write("k", 12)`, is a compile
  error instead of a `TypeError` at run time. Values whose type is known only at run time
  still reach SpinCache's own checks and raise as on CRuby.
- Some slots that Spinel boxed are now typed (keys and values as Strings, for one), but
  on the bundled benchmark the seeded build runs within noise of the unseeded one.

The database is typed by the methods SpinCache calls on it (`SpinCache::_Database`), and a
clock by `now_ms` (`SpinCache::_Clock`), since spin-off ships no signatures yet. Keep
`sig/` in step with the code: a wrong signature is a wrong native program.

## Tested with

CRuby 3.3, 3.4 and 4.0. Native on macOS 15 arm64 and Ubuntu 24.04 amd64 with Spinel
[`4179478788`](https://github.com/rubyspins/spinel/commit/4179478788f298873e8206d07c503f664bd90723)
and spin-off 0.9.0.

```sh
SPINEL_ROOT=… SPINOFF_SRC=… bin/verify
```

`bin/verify` runs `bin/check`: every check in `check.rb` on CRuby and natively twice,
without signatures and with `sig/` (`--strict-rbs`, built with `-DSP_RBS_CHECK`), outputs
compared byte for byte, then `bench.rb` all three ways. It then installs the built gems in
an empty `GEM_HOME`, checks the gem ships `sig/`, and runs the catalog from there on CRuby
and natively, without signatures and with the gem's own. Run it on a local disk, not a
Docker Desktop bind mount, where cross-process SQLite locking doesn't work.

## Limits

- One SQLite file, one machine. Processes share it; hosts do not.
- No size bound: entries leave only by expiry and `prune`, or `delete`. Use TTLs and
  prune regularly.
- No stampede protection beyond "first fill wins". Racers all compute; only one result
  is kept.
- Needs spin-off 0.8.3 natively. Before it, a write refused as busy could leave the
  connection locked out of writing after the lock was gone
  ([spinoff#16](https://github.com/rubyspins/spinoff/pull/16)).

`rdoc --server` previews the API reference at http://localhost:4000 (RDoc 8.1 or later). The released one is at https://rubyspins.org/api/spin-cache/.

## Licence

MIT
