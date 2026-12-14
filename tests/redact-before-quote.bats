#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0

# A secret is masked BEFORE it is shell-quoted: printf %q escapes a space, $, !, ', " and \ , and the mask matches the raw value only.
# Every secret here is a fake sentinel registered with redaction::add.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES ORRERY_ENV ORRERY_NODES_FILE
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}"
  cd "${ROOT}" || return 1
}

SECRETS=('FAKE$SENT inel' 'FAKE!SENT inel' "FAKE'SENT inel" 'FAKE"SENT inel' 'FAKE\SENT inel')

# probe SECRET BODY: a script file that sources common.sh (its own ERR trap, banner and masking), registers SECRET and runs BODY; stdout and stderr together.
probe() {
  local f="${BATS_TEST_TMPDIR}/probe.sh"
  printf '#!/usr/bin/env bash\nsource "%s/scripts/lib/common.sh"\nORRERY_BANNER=plain\nquiet=0\nredaction::add "${S}"\n%s\n' "${ROOT}" "$2" >"${f}"
  chmod +x "${f}"
  S="$1" env -u ORRERY_BANNER_SHOWN "${f}" 2>&1
}
# no_leak SECRET OUTPUT: neither the raw value nor its %q form is in OUTPUT, and *** is.
no_leak() {
  local q
  q="$(printf '%q' "$1")"
  [[ "$2" != *"$1"* ]]
  [[ "$2" != *"${q}"* ]]
  [[ "$2" == *'***'* ]]
}

@test "run through redaction::run masks the secret alone and inside x: <secret>" {
  for s in "${SECRETS[@]}"; do
    run probe "${s}" 'redaction::run run echo "${S}" "x: ${S}"'
    no_leak "${s}" "${output}"
  done
}

@test "run without a stream filter masks the secret in the ▶ line" {
  for s in "${SECRETS[@]}"; do
    run probe "${s}" 'run echo "${S}" "x: ${S}" >/dev/null'
    no_leak "${s}" "${output}"
  done
}

@test "retry's failure path and _on_err mask the secret in the printed command" {
  for s in "${SECRETS[@]}"; do
    run probe "${s}" 'redaction::run run false "${S}" "x: ${S}"'
    no_leak "${s}" "${output}"
  done
}

@test "a plain argument keeps %q quoting; a masked one is single-quoted" {
  run probe 'FAKE$SENT inel' 'run echo "a b" "x: ${S}" >/dev/null'
  [[ "${output}" == *"echo a\\ b 'x: ***'"* ]]
}

@test "the banner's command line masks the secret" {
  for s in "${SECRETS[@]}"; do
    run probe "${s}" 'ORRERY_BANNER=group; argv=("${S}" "x: ${S}"); redaction::run run_banner t'
    no_leak "${s}" "${output}"
  done
}
