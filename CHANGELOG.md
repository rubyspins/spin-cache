# Changelog

## 0.1.0 (unreleased)

First release, extracted from the Ruby Spins prototype. Changes from the prototype:

- Values that are not valid UTF-8 raise `ArgumentError` on `write` and `fetch`. They
  used to be stored and read back differently from what was written.
- Documented and tested: no size bound, recovery from a damaged file, NUL bytes.
