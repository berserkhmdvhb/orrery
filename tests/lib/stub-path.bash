# shellcheck shell=bash
# Shared by the bats files (`load lib/stub-path`): put the stub dirs first on PATH, then the pinned tools dir spelled exactly as
# scripts/lib/common.sh spells it, so common.sh finds it on PATH and does not put the real tools ahead of the stubs. A file run
# alone (not through make scripts-check) then reaches only stubs. Usage: stub_path DIR...
stub_path() {
  local root dir front=""
  root="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  for dir in "$@"; do front+="${dir}:"; done
  # the glyphs are UTF-8 under a UTF-8 locale and ASCII otherwise (S21): every test that loads this helper runs under C.UTF-8
  export LC_ALL=C.UTF-8
  export PATH="${front}${root}/.tools/bin:${PATH}"
  # a git call that misses its stub must fail at once, never reach a remote: only local paths are a transport (AGENTS.md rule 4)
  export GIT_ALLOW_PROTOCOL=file
}
