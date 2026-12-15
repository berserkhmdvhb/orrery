# shellcheck shell=bash
# Run once by bats before the suite, for `bats tests/` and for a single file alike (bats looks for it next to the test file).
# Every test file runs under a UTF-8 locale, whatever the caller's: the glyphs follow the locale (S21), and a LANG=C machine or a runner without LANG
# would turn the ✓ ✗ ▶ the tests assert into ASCII. A test of the ASCII fallback sets LC_ALL=C for its own command.
# It also runs without the caller's CI variables: the library reads GITHUB_ACTIONS (annotations instead of ✗ lines, groups) and CI (labs refuse),
# and a runner sets both, so a test that asserts a ✗ line would fail there and pass on a laptop. A test of Actions or CI behaviour sets the variable
# for its own command.
# It runs with a HOME of the suite too, under BATS_RUN_TMPDIR, and without the XDG_*_HOME variables (XDG_RUNTIME_DIR stays: make_private_dir uses it, and
# its tests set it): the library's defaults (state, logs, drills, config) then resolve under that directory, so a test file that sets no HOME of its own can never read
# or write the caller's real home. A test that needs its own HOME still sets one.
# Last, it runs without any ORRERY_* variable, DRY_RUN and NO_COLOR of the caller: `make scripts-check` exports ORRERY_MAKE_TARGET and ORRERY_RUN_ID to every
# recipe, and an owner's shell may export ORRERY_ENV, ORRERY_YES, DRY_RUN or NO_COLOR; each would change what a script prints. A test sets what it needs itself.
setup_suite() {
  local v
  while read -r v; do unset "${v}"; done < <(compgen -v ORRERY_)
  unset DRY_RUN NO_COLOR
  export LC_ALL=C.UTF-8
  unset GITHUB_ACTIONS CI XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_DATA_HOME
  export HOME="${BATS_RUN_TMPDIR}/home"
  mkdir -p "${HOME}"
}
