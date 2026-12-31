# Changelog

## Unreleased

- Needs Ruby 3.4 or later. Ruby 3.2 has reached the end of its life, and 3.3 does in March 2027.

## 0.1.4 (2026-12-31)

- The gem's files have no `# frozen_string_literal: true`: run Ruby with `--enable-frozen-string-literal` to freeze string literals, as Spinel does.

## 0.1.3 (2026-12-28)

- The code is formatted with [spin-lint](https://github.com/rubyspins/spin-lint). The gem's behavior does not change.

## 0.1.2 (2026-12-25)

- Checked with [Spinel 2026.12.22.1](https://github.com/matz/spinel/releases/tag/2026.12.22.1), the official
  release, instead of our fork. The gem's behavior does not change.

## 0.1.1 (2026-12-21)

- RBS signatures for the public API in `sig/spin_cache.rbs`, shipped in the gem. CI
  validates them with `rbs`, and `bin/check` also builds the checks with them under
  Spinel's `--strict-rbs` and `-DSP_RBS_CHECK`, compared with CRuby byte for byte.
- `Store#count` and `Store#prune` always return an Integer to native code too, so a
  signed build keeps them unboxed. Their results are unchanged.

## 0.1.0 (2026-12-16)

First release, extracted from the Ruby Spins prototype. Changes from the prototype:

- Values that are not valid UTF-8 raise `ArgumentError` on `write` and `fetch`. They
  used to be stored and read back differently from what was written.
- Documented and tested: no size bound, recovery from a damaged file, NUL bytes.
