# shellcheck shell=bash
# Run once by bats before the suite, for `bats tests/` and for a single file alike (bats looks for it next to the test file).
# Every test file runs under a UTF-8 locale, whatever the caller's: the glyphs follow the locale (S21), and a LANG=C machine or a runner without LANG
# would turn the ✓ ✗ ▶ the tests assert into ASCII. A test of the ASCII fallback sets LC_ALL=C for its own command.
setup_suite() {
  export LC_ALL=C.UTF-8
}
