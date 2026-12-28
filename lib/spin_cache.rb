# frozen_string_literal: true

# SpinCache: an optional cache in a disposable SQLite file of its own, through spin-off
# (>= 0.8.3). Runs on CRuby and as a Spinel native binary.
#
#   cache_db = Spinoff.sqlite("cache.sqlite3", journal_mode: "wal", synchronous: "normal",
#                             busy_timeout: 50)
#   SpinCache.install(cache_db)                      # explicit, once; never on the app database
#   prices = SpinCache::Store.new(cache_db, "catalog")
#   prices.fetch("category/tea", ttl_ms: 60_000) { compute_text }   # => a String
#   prices.delete("category/tea")                    # after the app's write commits
#   prices.prune(500)                                # from a timer or a job, in batches
#
# The cache is never authoritative: deleting the file at any time loses only work.
#
# Values are valid UTF-8 Strings (NUL bytes included), stored as SQLite TEXT and read
# back byte for byte as UTF-8. Other bytes raise ArgumentError: encode them yourself
# (JSON for structures, Base64 for binary); nothing is ever deserialized into Ruby objects. nil is "no value": read returns nil on a miss, and a fetch block returning nil
# stores nothing. false and other non-Strings are refused with TypeError.
#
# TTLs are whole milliseconds from the injected clock. An entry written at T with ttl_ms N
# is a hit while now < T + N and a miss from T + N on. ttl_ms nil never expires; ttl_ms 0
# stores nothing (fetch still computes and returns); a negative TTL raises ArgumentError.
#
# A busy cache (SQLite still locked after the connection's busy_timeout) is a miss when
# the store was made with on_busy: :miss, the default: read returns nil, write and delete
# return false, fetch computes and returns without storing, prune returns 0. With
# on_busy: :raise it raises Spinoff::DatabaseBusy. Only the cache's own statements are
# guarded: an error raised by a fetch block always reaches the caller, and nothing is
# stored for it.
require "spinoff"
require_relative "spin_cache/version"

module SpinCache
  TABLE = "spin_cache"
  # This library's own schema version, kept in spin_cache_schema.
  SCHEMA_VERSION = 1
  NAMESPACE = /\A[a-z0-9][a-z0-9_.:-]{0,63}\z/
  MAX_KEY_BYTES = 1024

  class Error < StandardError; end

  # Creates the table when missing. Call it on the cache's own database, from a setup
  # command or at boot; it never runs by itself. Raises when the file holds a newer
  # SpinCache schema than this code knows.
  def self.install(db)
    db.transaction(immediate: true) do
      db.run(<<~SQL)
        CREATE TABLE IF NOT EXISTS spin_cache_schema (version INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS spin_cache (
          namespace TEXT NOT NULL,
          key TEXT NOT NULL,
          value TEXT NOT NULL,
          expires_at INTEGER,
          written_at INTEGER NOT NULL,
          PRIMARY KEY (namespace, key)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS spin_cache_expiry ON spin_cache (namespace, expires_at)
          WHERE expires_at IS NOT NULL;
      SQL
      version = db.single_value("SELECT max(version) FROM spin_cache_schema", [])
      if version.nil?
        db.write("INSERT INTO spin_cache_schema (version) VALUES (?)", [SCHEMA_VERSION])
      elsif version > SCHEMA_VERSION
        raise Error, "spin_cache schema #{version} is newer than this SpinCache (#{SCHEMA_VERSION})"
      end
    end
    nil
  end

  # Wall-clock milliseconds. Tests pass a ManualClock instead.
  class SystemClock
    def now_ms = Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond)
  end

  # A clock that moves only when told to.
  class ManualClock
    def initialize(now_ms) = @now = now_ms
    def now_ms = @now
    def advance(ms) = @now += ms
  end

  # Counters for one store, since it was made.
  class Stats
    attr_reader :hits, :misses, :fills, :busy

    def initialize
      @hits = 0
      @misses = 0
      @fills = 0
      @busy = 0
    end

    def hit! = @hits += 1
    def miss! = @misses += 1
    def fill! = @fills += 1
    def busy! = @busy += 1
    def to_s = "hits=#{@hits} misses=#{@misses} fills=#{@fills} busy=#{@busy}"
  end

  # One namespace of the cache on one connection. Keys of different namespaces never meet.
  class Store
    attr_reader :namespace, :clock, :stats

    def initialize(db, namespace, clock: SystemClock.new, on_busy: :miss)
      raise ArgumentError, "namespace must match #{NAMESPACE.source}" unless namespace.is_a?(String) && NAMESPACE.match?(namespace)
      raise ArgumentError, "on_busy must be :miss or :raise" unless on_busy == :miss || on_busy == :raise

      @db = db
      @namespace = namespace
      @clock = clock
      @raise_busy = on_busy == :raise
      @stats = Stats.new
    end

    # The value, or nil when missing, expired or (on_busy: :miss) busy.
    def read(key)
      check_key(key)
      value = nil
      found = guarded(false) do
        value = lookup(key, @clock.now_ms)
        true
      end
      if found && !value.nil?
        @stats.hit!
        value
      else
        @stats.miss!
        nil
      end
    end

    # Stores value, replacing whatever the key held. Returns true, or false when the TTL
    # is 0 or the cache was busy (on_busy: :miss).
    def write(key, value, ttl_ms: nil)
      check_key(key)
      check_value(value)
      expires = expiry(ttl_ms)
      return false if expires == 0

      guarded(false) do
        @db.write(UPSERT_SQL, [@namespace, key, value, expires == -1 ? nil : expires, @clock.now_ms])
        true
      end
    end

    # The cached value, or the block's result after storing it.
    #
    # The block runs with no cache statement or transaction open; call fetch outside the
    # app's own write transactions too, so a slow computation never holds a write lock.
    # When several processes fill the same key at once, the first fill to commit wins:
    # a later fill does not replace a live entry, and its fetch returns the stored value
    # instead of its own, so every racer returns the same value. (write always replaces.)
    def fetch(key, ttl_ms: nil)
      check_key(key)
      expires = expiry(ttl_ms)
      cached = read(key)
      return cached unless cached.nil?

      value = yield
      return nil if value.nil?

      check_value(value)
      return value if expires == 0

      stored = nil
      guarded(false) do
        @db.transaction(immediate: true) do
          now = @clock.now_ms
          @stats.fill! if @db.write(FILL_SQL, [@namespace, key, value, expires == -1 ? nil : expires, now, now]) > 0
          stored = lookup(key, now)
        end
        true
      end
      stored.nil? ? value : stored
    end

    # Removes the key. Returns true when an entry was removed; false when there was none
    # or the cache was busy (on_busy: :miss).
    def delete(key)
      check_key(key)
      guarded(false) do
        @db.write("DELETE FROM spin_cache WHERE namespace = ? AND key = ?", [@namespace, key]) > 0
      end
    end

    # Deletes up to limit expired entries of this namespace, oldest expiry first, in one
    # short transaction. Returns how many; call again until it returns less than limit.
    def prune(limit = 500)
      raise ArgumentError, "limit must be a positive Integer" unless limit.is_a?(Integer) && limit > 0

      removed = 0
      guarded(false) do
        removed = @db.write(PRUNE_SQL, [@namespace, @clock.now_ms, limit])
        true
      end
      removed
    end

    # Live and expired entries in this namespace, for operators.
    def count(live: true)
      sql = if live
              "SELECT count(*) FROM spin_cache WHERE namespace = ? AND (expires_at IS NULL OR expires_at > ?)"
            else
              "SELECT count(*) FROM spin_cache WHERE namespace = ? AND expires_at <= ?"
            end
      @db.single_value(sql, [@namespace, @clock.now_ms]).to_i
    end

    UPSERT_SQL = "INSERT INTO spin_cache (namespace, key, value, expires_at, written_at) VALUES (?, ?, ?, ?, ?) " \
                 "ON CONFLICT (namespace, key) DO UPDATE SET value = excluded.value, " \
                 "expires_at = excluded.expires_at, written_at = excluded.written_at"
    # A fill replaces only an expired entry.
    FILL_SQL = "INSERT INTO spin_cache (namespace, key, value, expires_at, written_at) VALUES (?, ?, ?, ?, ?) " \
               "ON CONFLICT (namespace, key) DO UPDATE SET value = excluded.value, " \
               "expires_at = excluded.expires_at, written_at = excluded.written_at " \
               "WHERE spin_cache.expires_at IS NOT NULL AND spin_cache.expires_at <= ?"
    PRUNE_SQL = "DELETE FROM spin_cache WHERE namespace = ?1 AND key IN (" \
                "SELECT key FROM spin_cache WHERE namespace = ?1 AND expires_at <= ?2 " \
                "ORDER BY expires_at, key LIMIT ?3)"

    private

    def lookup(key, now)
      @db.single_value("SELECT value FROM spin_cache WHERE namespace = ? AND key = ? " \
                       "AND (expires_at IS NULL OR expires_at > ?)", [@namespace, key, now])
    end

    # Runs the block; on a busy database returns fallback, or raises with on_busy: :raise.
    def guarded(fallback)
      yield
    rescue Spinoff::DatabaseBusy => e
      @stats.busy!
      raise e if @raise_busy

      fallback
    end

    # -1 for no expiry, 0 for do-not-store, else the absolute expiry.
    def expiry(ttl_ms)
      return -1 if ttl_ms.nil?
      raise ArgumentError, "ttl_ms must be nil or an Integer >= 0" unless ttl_ms.is_a?(Integer) && ttl_ms >= 0
      return 0 if ttl_ms == 0

      @clock.now_ms + ttl_ms
    end

    def check_key(key)
      raise ArgumentError, "key must be a non-empty String" unless key.is_a?(String) && !key.empty?
      raise ArgumentError, "key longer than #{MAX_KEY_BYTES} bytes" if key.bytesize > MAX_KEY_BYTES
    end

    def check_value(value)
      raise TypeError, "cache values are Strings; encode #{value.class} first" unless value.is_a?(String)

      text = value.encoding == Encoding::UTF_8 ? value : value.dup.force_encoding(Encoding::UTF_8)
      raise ArgumentError, "cache values must be valid UTF-8; encode binary data (Base64) first" unless text.valid_encoding?
    end
  end
end
