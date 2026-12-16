#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# retry in scripts/lib/common.sh: an idempotent read, tried again with a timeout per try (docs/operations/scripts.md, Retries).

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  LIB="${ROOT}/scripts/lib/common.sh"
  STUBS="${BATS_TEST_TMPDIR}/stubs"
  mkdir -p "${STUBS}"
  # sleep records its argument and returns at once
  printf '#!/bin/bash\necho "$1" >> "%s/sleeps"\n' "${BATS_TEST_TMPDIR}" >"${STUBS}/sleep"
  chmod +x "${STUBS}/sleep"
  # flaky N: fails the first N runs (counted in a file), then prints ok
  printf '#!/bin/bash\nn=$(( $(cat "%s/n" 2>/dev/null || echo 0) + 1 )); echo $n > "%s/n"\n[ "$n" -gt "$1" ] && echo ok && exit 0\necho "boom secret-arg-$2" >&2; exit "${3:-7}"\n' "${BATS_TEST_TMPDIR}" "${BATS_TEST_TMPDIR}" >"${STUBS}/flaky"
  chmod +x "${STUBS}/flaky"
  stub_path "${STUBS}"
  unset CI GITHUB_ACTIONS NO_COLOR
  T="${BATS_TEST_TMPDIR}/t.sh"
}

# mk BODY: a scratch script that sources the library, then runs BODY.
mk() {
  printf '#!/bin/bash\nsource "%s"\n%s\n' "${LIB}" "$1" >"${T}"
  chmod +x "${T}"
}

@test "retry: success on the second attempt, with one warning and one pause" {
  mk 'retry --timeout 5 -- flaky 1 x'
  run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  [ "${output}" = ok ]
  [[ "${stderr}" == *"⚠ flaky failed (exit 7), attempt 2 of 3 in 10s"* ]]
  [ "$(cat "${BATS_TEST_TMPDIR}/n")" -eq 2 ]
  [ "$(cat "${BATS_TEST_TMPDIR}/sleeps")" = 10 ]
}

@test "retry --label: the warning names the label, not the command" {
  mk 'retry --label "the probe of node-a" --timeout 5 -- flaky 1 x'
  run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"⚠ the probe of node-a failed (exit 7), attempt 2 of 3 in 10s"* ]]
  [[ "${stderr}" != *"flaky failed"* ]]
}

@test "retry: three failures return the last status, and the warning never shows an argument" {
  mk 'v=ARGVAL
retry --timeout 5 -- flaky 9 "${v}" 5'
  run --separate-stderr "${T}"
  [ "${status}" -eq 5 ]
  [ "$(cat "${BATS_TEST_TMPDIR}/n")" -eq 3 ]
  [[ "${stderr}" == *"attempt 3 of 3 in 20s"* ]]
  # the command's own stderr has the argument; the warning lines and the ERR line (source text) do not
  [ "$(grep -c 'ARGVAL' <<<"${stderr}")" -eq 3 ]
  [ "$(grep '⚠' <<<"${stderr}" | grep -c 'ARGVAL')" -eq 0 ]
}

@test "retry: the pauses are 10, then 20" {
  mk 'retry --timeout 5 -- flaky 9 x || true'
  run "${T}"
  [ "$(paste -sd, "${BATS_TEST_TMPDIR}/sleeps")" = 10,20 ]
}

@test "retry: the pause doubles and stops at 60" {
  mk 'retry --attempts 6 --delay 25 --timeout 5 -- flaky 9 x || true'
  run "${T}"
  [ "$(paste -sd, "${BATS_TEST_TMPDIR}/sleeps")" = 25,50,60,60,60 ]
}

@test "retry: --attempts 1 runs once and does not pause" {
  mk 'retry --attempts 1 --timeout 5 -- flaky 9 x 3'
  run --separate-stderr "${T}"
  [ "${status}" -eq 3 ]
  [ ! -e "${BATS_TEST_TMPDIR}/sleeps" ]
  [[ "${stderr}" != *"⚠"* ]]
}

@test "retry: a hanging command gives 124 within the timeout plus 10 s" {
  # the real sleep, by path: the sleep stub is first on PATH
  printf '#!/bin/bash\nexec /bin/sleep 30\n' >"${STUBS}/hang"
  chmod +x "${STUBS}/hang"
  mk 'retry --attempts 1 --timeout 1 -- hang'
  SECONDS=0
  run "${T}"
  [ "${status}" -eq 124 ]
  [ "${SECONDS}" -lt 12 ]
}

@test "retry: --timeout is required" {
  mk 'retry -- flaky 0 x'
  run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"--timeout is required"* ]]
}

@test "retry: --discard-stderr drops the command's stderr and keeps the warning" {
  mk 'retry --discard-stderr --timeout 5 -- flaky 1 x'
  run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"⚠ flaky failed"* ]]
  [[ "${stderr}" != *boom* ]]
}

# scan_retry DIR: every `retry ... -- WORDS` line (and `tf_retry SECONDS WORDS`, tofu.sh's seam) in DIR's scripts: prints each that wraps a
# write verb or a shell. Comment lines are not code.
scan_retry() {
  local line words first w
  while IFS= read -r line; do
    words=${line#*retry*-- }
    [[ "${line}" != *tf_retry* || "${line}" == *"retry --"* ]] || words=${line#*tf_retry * }
    first=${words%% *}
    case "${first}" in bash | sh | eval) echo "shell wrapped: ${line}" ;; esac
    for w in ${words}; do
      case "${w}" in apply | create | set | delete | destroy | upgrade | reboot | apply-config | patch) echo "write verb ${w}: ${line}" ;; esac
    done
  done < <(grep -rhE '(^|[^[:alnum:]_-])retry .*-- |tf_retry [0-9]' "$1" --include='*.sh' | grep -v '^ *#')
}

@test "retry: Ctrl-C reaches the command at once" {
  mk 'trap "exit 130" INT
retry --attempts 1 --timeout 30 -- /bin/sleep 20'
  PATH=/usr/bin:/bin env --default-signal=INT setsid "${T}" &
  pid=$!
  /bin/sleep 1
  SECONDS=0
  kill -INT -- "-${pid}"
  rc=0
  wait "${pid}" || rc=$?
  [ "${rc}" -eq 130 ]
  [ "${SECONDS}" -lt 5 ]
}

@test "retry: a missing command and an interrupted one are not retried" {
  mk 'retry --timeout 5 -- no-such-command-xyz || echo "rc=$?"; retry --timeout 5 -- flaky 9 x 130 || echo "rc=$?"'
  run --separate-stderr "${T}"
  [[ "${output}" == *"rc=127"*"rc=130"* ]]
  [ "$(cat "${BATS_TEST_TMPDIR}/n")" -eq 1 ]
  [ ! -e "${BATS_TEST_TMPDIR}/sleeps" ]
  [[ "${stderr}" != *"⚠"* ]]
}

@test "retry: a number that is not a whole number of 1 or more is exit 2" {
  mk 'retry --attempts 0 --timeout 5 -- true'
  run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"--attempts needs a whole number of 1 or more"* ]]
}

@test "retry: a failing call under the ERR trap shows its source text, never its values and never return" {
  mk 'sentinel=SENTINEL-value-123
retry --attempts 1 --timeout 5 -- flaky 9 "${sentinel}" 7 --flag=2'
  run --separate-stderr "${T}"
  [ "${status}" -eq 7 ]
  [[ "${stderr}" == *'command failed (exit 7): retry --attempts 1 --timeout 5 -- flaky 9 "${sentinel}" 7 --flag=2'* ]]
  # the stub's own stderr names the value once; the ERR line must not
  [ "$(grep -c 'SENTINEL-value-123' <<<"${stderr}")" -eq 1 ]
  [[ "${stderr}" != *"return"* ]]
  mk 'v=SENTINEL-value-123
retry --timeout 5 -- no-such-command-xyz "${v}"'
  run -127 --separate-stderr "${T}"
  [ "${status}" -eq 127 ]
  [[ "${stderr}" == *'command failed (exit 127): retry --timeout 5 -- no-such-command-xyz "${v}"'* ]]
  [[ "${stderr}" != *"SENTINEL"* && "${stderr}" != *"return"* ]]
}

@test "retry never wraps a non-idempotent command" {
  run scan_retry "${ROOT}/scripts"
  [ -z "${output}" ]
}

@test "retry never wraps a non-idempotent command: the scan sees a write verb, a shell and a tofu apply" {
  mkdir -p "${BATS_TEST_TMPDIR}/bad"
  cat >"${BATS_TEST_TMPDIR}/bad/a.sh" <<'EOS'
x=$(retry --timeout 5 -- openstack server delete a)
retry --timeout 5 -- bash -c 'true'
_run_tf 1 tf_retry 300 -chdir=d apply plan
retry --timeout 5 -- openstack image show a
# retry --timeout 5 -- openstack server delete b
EOS
  run scan_retry "${BATS_TEST_TMPDIR}/bad"
  [[ "${output}" == *"write verb delete: x=$(retry --timeout 5 -- openstack server delete a)"* ]]
  [[ "${output}" == *"shell wrapped: retry --timeout 5 -- bash -c 'true'"* ]]
  [[ "${output}" == *"write verb apply: _run_tf 1 tf_retry 300"* ]]
  [ "$(wc -l <<<"${output}")" -eq 3 ]
}

# --- the call sites ---------------------------------------------------------------------------------------------------------------

# tofu_env: what scripts/tofu.sh needs, with the real stubs behind the sleep stub of setup
tofu_env() {
  stub_path "${BATS_TEST_DIRNAME}/stubs" "${STUBS}"
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}/.config/orrery"
  printf 'fixture-pass\n' >"${HOME}/.config/orrery/state-passphrase"
  chmod 600 "${HOME}/.config/orrery/state-passphrase"
  : >"${BATS_TEST_TMPDIR}/calls"
}
tofu_calls() { grep -c "^tofu .* $1\( \|\$\)" "${BATS_TEST_TMPDIR}/calls" || true; }

@test "tofu.sh retries init: three tries, pauses of 10 and 20 s, exit 1" {
  tofu_env
  STUB_FAIL_ARGS=' init ' run "${ROOT}/scripts/tofu.sh" machines plan
  [ "${status}" -eq 1 ]
  [ "$(tofu_calls init)" -eq 3 ]
  [ "$(paste -sd, "${BATS_TEST_TMPDIR}/sleeps")" = 10,20 ]
}

@test "tofu.sh retries plan, show and output (the commands people read), each three tries" {
  tofu_env
  for c in plan show output; do
    : >"${BATS_TEST_TMPDIR}/calls"
    STUB_FAIL_ARGS=" ${c} " run "${ROOT}/scripts/tofu.sh" machines "${c}"
    [ "${status}" -eq 1 ]
    [ "$(tofu_calls "${c}")" -eq 3 ]
  done
}

@test "tofu.sh does not retry validate, state or a saved plan's apply" {
  tofu_env
  : >"${BATS_TEST_TMPDIR}/plan"
  for c in validate state apply; do
    : >"${BATS_TEST_TMPDIR}/calls"
    extra=()
    [[ "${c}" != apply ]] || extra=("${BATS_TEST_TMPDIR}/plan")
    STUB_FAIL_ARGS=" ${c} " run "${ROOT}/scripts/tofu.sh" machines "${c}" ${extra[@]+"${extra[@]}"}
    [ "${status}" -eq 1 ]
    [ "$(tofu_calls "${c}")" -eq 1 ]
  done
  [ ! -e "${BATS_TEST_TMPDIR}/sleeps" ]
}

@test "tofu.sh destroy: a failing plan -destroy is retried three times, and nothing is applied" {
  tofu_env
  STUB_FAIL_ARGS=' plan ' ORRERY_YES=1 run "${ROOT}/scripts/tofu.sh" machines destroy
  [ "${status}" -eq 1 ]
  [ "$(tofu_calls plan)" -eq 3 ]
  [ "$(grep -c '^tofu .* plan .*-destroy' "${BATS_TEST_TMPDIR}/calls")" -eq 3 ]
  [ "$(tofu_calls apply)" -eq 0 ]
}

@test "tofu.sh apply flow: a failing apply runs once, and the plan before it ran once" {
  tofu_env
  STUB_PLAN_JSON='{"resource_changes":[{"address":"a.b","change":{"actions":["create"]}}]}' STUB_FAIL_APPLY=1 ORRERY_YES=1 \
    run "${ROOT}/scripts/tofu.sh" machines apply
  [ "${status}" -eq 1 ]
  [ "$(tofu_calls plan)" -eq 1 ]
  [ "$(tofu_calls apply)" -eq 1 ]
  [ ! -e "${BATS_TEST_TMPDIR}/sleeps" ]
}

@test "ovh-check retries a failing list: three tries of the same call, then the ✗" {
  stub_path "${BATS_TEST_DIRNAME}/stubs" "${STUBS}"
  export HOME="${BATS_TEST_TMPDIR}/home" ORRERY_ENV=ovh
  mkdir -p "${HOME}"
  export ORRERY_OVH_OPENSTACK_ENV_FILE="${BATS_TEST_TMPDIR}/ovh.env"
  printf 'OS_AUTH_URL=https://auth.example.invalid/v3\nOS_IDENTITY_API_VERSION=3\nOS_USER_DOMAIN_NAME=Default\nOS_PROJECT_DOMAIN_NAME=Default\nOS_PROJECT_ID=0123abcd4567ef890123abcd4567ef89\nOS_USERNAME=user-fixture-1\nOS_PASSWORD=s3cr3t-pw-VALUE\nOS_REGION_NAME=DE1\n' >"${ORRERY_OVH_OPENSTACK_ENV_FILE}"
  chmod 600 "${ORRERY_OVH_OPENSTACK_ENV_FILE}"
  : >"${BATS_TEST_TMPDIR}/calls"
  STUB_OS_FAILCMD="volume list" run --separate-stderr "${ROOT}/scripts/ovh-check.sh"
  [ "${status}" -eq 1 ]
  [ "$(grep -c '^region=DE1 volume list' "${BATS_TEST_TMPDIR}/region-calls")" -eq 3 ]
  [[ "${stderr}" == *"⚠ openstack failed (exit 1), attempt 2 of 3 in 10s"* ]]
  [[ "${stderr}" != *"list failed"* ]]
}

@test "tofu.sh apply flow: a plan that fails once and then works shows one retry warning before the summary" {
  tofu_env
  mkdir -p "${BATS_TEST_TMPDIR}/flaky"
  printf '#!/bin/bash\n[ "$1" = "-chdir=x" ] || true\ncase " $* " in *" plan "*) n=$(( $(cat "%s/pn" 2>/dev/null || echo 0) + 1 )); echo $n > "%s/pn"; [ "$n" -gt 1 ] || { echo "Error: boom" >&2; exit 1; } ;; esac\nexec "%s/stubs/tofu" "$@"\n' "${BATS_TEST_TMPDIR}" "${BATS_TEST_TMPDIR}" "${BATS_TEST_DIRNAME}" >"${BATS_TEST_TMPDIR}/flaky/tofu"
  chmod +x "${BATS_TEST_TMPDIR}/flaky/tofu"
  stub_path "${BATS_TEST_TMPDIR}/flaky" "${BATS_TEST_DIRNAME}/stubs" "${STUBS}"
  STUB_PLAN_JSON='{"resource_changes":[{"address":"a.b","change":{"actions":["create"]}}]}' ORRERY_YES=1 \
    run --separate-stderr "${ROOT}/scripts/tofu.sh" machines apply
  [ "${status}" -eq 0 ]
  [ "$(grep -c '⚠' <<<"${stderr}")" -eq 1 ]
  [[ "${stderr}" != *"boom"* ]]
  [[ "${stderr}" == *"⚠ tofu failed (exit 1), attempt 2 of 3 in 10s"*"1 changes"* ]]
}
