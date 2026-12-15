#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016,SC2030,SC2031,SC2088 # BATS_* are bats's; single quotes hold script text

# scripts/writer.sh: run --duration-seconds N applies a Pod that inserts five rows a second, reads its log and prints a line per second; check --acks-file FILE
# counts the acknowledged numbers missing from the table. kubectl, kubectl-cnpg and psql are the stubs of tests/stubs/writer: nothing
# here touches a cluster. The stub log has fixed timestamps (1700000000 is 22:13:20 UTC), so the lines are exact.

bats_require_minimum_version 1.5.0

URI='SENTINEL-pw-123'
RID='20261210t101500z-ab12'

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  W="${ROOT}/scripts/writer.sh"
  stub_path "${ROOT}/tests/stubs/writer"
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}/.local/state/orrery/local"
  : > "${HOME}/.local/state/orrery/local/kubeconfig"
  : > "${BATS_TEST_TMPDIR}/calls"
  export NO_COLOR=1 TZ=UTC STUB_URI="${URI}" PGPASSWORD="${URI}"
  export STUB_LOG="${BATS_TEST_TMPDIR}/log"
  unset CI GITHUB_ACTIONS DRY_RUN
  export ORRERY_WRITER_GRACE_SECONDS=0 # a stub log that ends early is not retried for 30 s
  # Second 0: 5 acks. Second 1: 2 acks, 3 fails. Second 2: nothing. Second 3: 5 acks. Second 4 is past a 4 s window; the line of second 7
  # is the one that closes it (a second is final once a line 3 s later has arrived).
  cat > "${STUB_LOG}" <<'EOS'
ack 1 1700000000.010
ack 2 1700000000.210
ack 3 1700000000.410
ack 4 1700000000.610
ack 5 1700000000.810
ack 6 1700000001.010
ack 7 1700000001.210
fail 8 1700000001.410
fail 9 1700000001.610
fail 10 1700000001.810
ack 11 1700000003.010
ack 12 1700000003.210
ack 13 1700000003.410
ack 14 1700000003.610
ack 15 1700000003.810
ack 16 1700000004.010
ack 17 1700000007.010
EOS
}

acks_file() { ls "${HOME}"/.local/state/orrery/local/drills/writer-*.acks; }

# --- usage -------------------------------------------------------------------------------------------------------------------

@test "-h and --help print the usage and exit 0" {
  run "${W}" -h
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Usage: scripts/writer.sh run --duration-seconds N"* && "${output}" == *"check --acks-file FILE"* ]]
  run "${W}" --help
  [ "${status}" -eq 0 ]
}

@test "a missing, zero, non-numeric or too large --duration-seconds is a usage error, exit 2, and nothing runs" {
  local a
  for a in "" 0 abc 3601 -5 1.5; do
    if [[ -z "${a}" ]]; then run -2 "${W}" run; else run -2 "${W}" run --duration-seconds "${a}"; fi
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"Usage: scripts/writer.sh"* ]]
  done
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "3600 is the largest --duration-seconds" {
  DRY_RUN=1 run "${W}" run --duration-seconds 3600
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"--duration-seconds must be"* ]]
}

@test "make writer-run without DURATION_SECONDS prints the usage and exits 2; the targets are in make help" {
  run make -C "${ROOT}" writer-run
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"Usage: scripts/writer.sh"* ]]
  run make -C "${ROOT}" writer-check
  [ "${status}" -eq 2 ]
  run make -C "${ROOT}" -n writer-run DURATION_SECONDS=30
  [[ "${output}" == *"scripts/writer.sh run"*"--duration-seconds \"30\""* ]]
  run make -C "${ROOT}" -n writer-check ACKS_FILE=x.acks
  [[ "${output}" == *"scripts/writer.sh check"*"--acks-file \"x.acks\""* ]]
  run make -C "${ROOT}" help
  [[ "${output}" == *"writer-run "* && "${output}" == *"writer-check"* ]]
}

# --- run ---------------------------------------------------------------------------------------------------------------------

@test "run prints a line per second: 5 acks is ✓ 5/5, 2 acks ✗ 2/5, a second with none ✗ 0/5" {
  run -1 "${W}" run --duration-seconds 4
  [[ "${output}" == *"✓ 22:13:20 5/5"* ]]
  [[ "${output}" == *"✗ 22:13:21 2/5"* ]]
  [[ "${output}" == *"✗ 22:13:22 0/5"* ]]
  [[ "${output}" == *"✓ 22:13:23 5/5"* ]]
  [[ "${output}" != *"22:13:24"* ]]
}

@test "the result line has the acknowledged and failed counts and the longest failed run with its start" {
  run -1 "${W}" run --duration-seconds 4
  [[ "${output}" == *"✗ 12 acknowledged, 3 failed; longest failed run 2 s from 22:13:21"* ]]
}

@test "a clean run ends ✓ and exits 0" {
  printf 'ack 1 1700000000.000\nack 2 1700000000.200\nack 3 1700000000.400\nack 4 1700000000.600\nack 5 1700000000.800\nack 6 1700000004.000\n' > "${STUB_LOG}"
  run "${W}" run --duration-seconds 1
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ 22:13:20 5/5"* ]]
  [[ "${output}" == *"✓ 5 acknowledged, 0 failed; longest failed run 0 s"* ]]
}

@test "lines that are not ack or fail are never printed" {
  printf 'FATAL password authentication failed for user app\nack 1 1700000000.000\n' > "${STUB_LOG}"
  run -1 "${W}" run --duration-seconds 1
  [[ "${output}" != *"FATAL"* ]]
}

@test "the acks file: the run id first, then the acknowledged numbers, mode 600, and its path is printed" {
  run -1 "${W}" run --duration-seconds 4
  f="$(acks_file)"
  [ "$(stat -c %a "${f}")" = 600 ]
  [[ "$(head -n 1 "${f}")" =~ ^[0-9]{8}t[0-9]{6}z-[0-9a-f]{4}$ ]]
  [ "$(tail -n +2 "${f}" | paste -sd' ')" = "1 2 3 4 5 6 7 11 12 13 14 15" ]
  [[ "${output}" == *"${f}"* ]]
  [[ "${f}" == *"writer-$(head -n 1 "${f}").acks" ]]
}

@test "the Pod: name, namespace, label, the allowlisted image, restricted securityContext, limits and the libpq variables" {
  run -1 "${W}" run --duration-seconds 4
  m="${BATS_TEST_TMPDIR}/manifest"
  id="$(head -n 1 "$(acks_file)")"
  [ "$(yq '.kind' "${m}")" = Pod ]
  [ "$(yq '.metadata.name' "${m}")" = "writer-${id}" ]
  [ "$(yq '.metadata.namespace' "${m}")" = app ]
  [ "$(yq '.metadata.labels["orrery.io/db-client"]' "${m}")" = true ]
  [ "$(yq '.spec.automountServiceAccountToken' "${m}")" = false ]
  [ "$(yq '.spec.restartPolicy' "${m}")" = Never ]
  [ "$(yq '.spec.securityContext.runAsNonRoot' "${m}")" = true ]
  [ "$(yq '.spec.securityContext.seccompProfile.type' "${m}")" = RuntimeDefault ]
  [ "$(yq '.spec.containers[0].securityContext.allowPrivilegeEscalation' "${m}")" = false ]
  [ "$(yq '.spec.containers[0].securityContext.readOnlyRootFilesystem' "${m}")" = true ]
  [ "$(yq '.spec.containers[0].securityContext.capabilities.drop[0]' "${m}")" = ALL ]
  [ "$(yq '.spec.containers[0].securityContext.runAsUser' "${m}")" -gt 0 ]
  [ "$(yq '.spec.containers[0].resources.requests | keys | join(",")' "${m}")" = cpu,memory ]
  [ "$(yq '.spec.containers[0].resources.limits | keys | join(",")' "${m}")" = cpu,memory ]
  e='.spec.containers[0].env'
  [ "$(yq "${e}[] | select(.name == \"PGHOST\") | .value" "${m}")" = app-db-rw ]
  [ "$(yq "${e}[] | select(.name == \"PGPORT\") | .value" "${m}")" = 5432 ]
  [ "$(yq "${e}[] | select(.name == \"PGDATABASE\") | .value" "${m}")" = service_template ]
  [ "$(yq "${e}[] | select(.name == \"PGSSLMODE\") | .value" "${m}")" = require ]
  [ "$(yq "${e}[] | select(.name == \"PGCONNECT_TIMEOUT\") | .value" "${m}")" = 1 ]
  for k in "PGUSER username" "PGPASSWORD password"; do
    [ "$(yq "${e}[] | select(.name == \"${k% *}\") | .valueFrom.secretKeyRef.name" "${m}")" = app-db-credentials ]
    [ "$(yq "${e}[] | select(.name == \"${k% *}\") | .valueFrom.secretKeyRef.key" "${m}")" = "${k#* }" ]
    [ "$(yq "${e}[] | select(.name == \"${k% *}\") | has(\"value\")" "${m}")" = false ]
  done
  [ "$(yq "${e}[] | select(.name == \"PGURI\") | .name" "${m}")" = "" ]
}

@test "the Pod's image is the Cluster's imageName, allowed by the app-images policy, which accepts the manifest" {
  run -1 "${W}" run --duration-seconds 4
  img="$(yq '.spec.containers[0].image' "${BATS_TEST_TMPDIR}/manifest")"
  [[ "${img}" =~ ^ghcr.io/cloudnative-pg/postgresql:[^@]+@sha256:[0-9a-f]{64}$ ]]
  grep -qF "'repository': '${img%@*}'" "${ROOT}/gitops/policies/app-images.yaml"
  grep -qF "'digest': '${img#*@}'" "${ROOT}/gitops/policies/app-images.yaml"
  run kyverno apply "${ROOT}/gitops/policies/app-images.yaml" --resource "${BATS_TEST_TMPDIR}/manifest"
  [[ "${output}" == *"pass: 1, fail: 0"* ]]
}

@test "the script applies the Pod, waits for Running, follows its log with --kubeconfig, and deletes the Pod at the end" {
  run -1 "${W}" run --duration-seconds 4
  kc="${HOME}/.local/state/orrery/local/kubeconfig"
  grep -q "^kubectl --kubeconfig ${kc} --request-timeout=30s apply -f -" "${BATS_TEST_TMPDIR}/calls"
  grep -q "^kubectl --kubeconfig ${kc} .*get pod writer-" "${BATS_TEST_TMPDIR}/calls"
  grep -q "^kubectl --kubeconfig ${kc} .*logs -f .*writer-" "${BATS_TEST_TMPDIR}/calls"
  [ "$(grep -c '^kubectl' "${BATS_TEST_TMPDIR}/calls")" -eq "$(grep -c "^kubectl --kubeconfig ${kc} " "${BATS_TEST_TMPDIR}/calls")" ]
  tail -n 1 "${BATS_TEST_TMPDIR}/calls" | grep -q "delete pod writer-.* -n app"
}

@test "the password never appears in the output or the files, and no Secret is read" {
  run -1 "${W}" run --duration-seconds 4
  [[ "${output}" != *SENTINEL* ]]
  run ! grep -rq SENTINEL "${HOME}" "${BATS_TEST_TMPDIR}/manifest" "${BATS_TEST_TMPDIR}/calls"
  run ! grep -qiE 'get secret' "${BATS_TEST_TMPDIR}/calls"
}

@test "a TERM during the run deletes the Pod and exits 143" {
  STUB_LOG_HANG=1 "${W}" run --duration-seconds 30 > "${BATS_TEST_TMPDIR}/out" 2>&1 &
  pid=$!
  for _ in $(seq 100); do grep -q ' logs ' "${BATS_TEST_TMPDIR}/calls" && break; sleep 0.1; done
  kill -TERM "${pid}"
  rc=0
  wait "${pid}" || rc=$?
  [ "${rc}" -eq 143 ]
  grep -q 'delete pod writer-' "${BATS_TEST_TMPDIR}/calls"
}

@test "DRY_RUN=1 prints the commands and starts nothing" {
  DRY_RUN=1 run "${W}" run --duration-seconds 4
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"apply"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

# --- the loop inside the Pod -------------------------------------------------------------------------------------------------

@test "the container's loop prints ack or fail with the row number and a unix time with milliseconds, and never the password" {
  run -1 "${W}" run --duration-seconds 4
  [ "$(yq '.spec.containers[0].command[0]' "${BATS_TEST_TMPDIR}/manifest")" = sh ]
  yq '.spec.containers[0].args[0]' "${BATS_TEST_TMPDIR}/manifest" > "${BATS_TEST_TMPDIR}/loop.sh"
  : > "${BATS_TEST_TMPDIR}/psql-calls"
  RUN="${RID}" PGHOST=h STUB_PSQL_FAIL="2" run timeout 2 sh "${BATS_TEST_TMPDIR}/loop.sh"
  # The loop is open, so the lines of two attempts may come in either order: look at them by number.
  mapfile -t got < <(grep -E '^(ack|fail) ' <<< "${output}" | sort -k2 -n)
  [[ "${got[0]}" =~ ^ack\ 1\ [0-9]{10}\.[0-9]{3}$ ]]
  [[ "${got[1]}" =~ ^fail\ 2\ [0-9]{10}\.[0-9]{3}$ ]]
  [[ "${got[2]}" =~ ^ack\ 3\  ]]
  # Paced, not a busy loop: 2 s at 5 a second is 10 lines, and a busy loop prints hundreds. The open loop launches the attempts
  # it missed after a stall at once, so a loaded runner can show a few more; 20 still catches a loop that is not paced.
  [ "${#got[@]}" -le 20 ]
  [[ "${output}" != *SENTINEL* ]]
  grep -q 'create table if not exists writer_drill (run text not null, n bigint not null, at timestamptz not null default now(), primary key (run, n))' "${BATS_TEST_TMPDIR}/psql-calls"
  grep -q "insert into writer_drill (run, n) values ('${RID}', 1)" "${BATS_TEST_TMPDIR}/psql-calls"
}

# --- verify ------------------------------------------------------------------------------------------------------------------

mkacks() { { echo "${RID}"; seq "$1" "$2"; } > "${BATS_TEST_TMPDIR}/w.acks"; }

@test "check: nothing missing is ✓ and exit 0, by a read-only query in the cluster" {
  mkacks 1 5
  seq 1 5 > "${BATS_TEST_TMPDIR}/present"
  STUB_PRESENT="${BATS_TEST_TMPDIR}/present" run "${W}" check --acks-file "${BATS_TEST_TMPDIR}/w.acks"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ all 5 acknowledged writes are in the table"* ]]
  grep -q "^kubectl --kubeconfig ${HOME}/.local/state/orrery/local/kubeconfig exec -n app app-db-1 -c postgres -- psql -d service_template -qAt -c select n from writer_drill where run = '${RID}'" "${BATS_TEST_TMPDIR}/calls"
  run ! grep -q kubectl-cnpg "${BATS_TEST_TMPDIR}/calls"
  run ! grep -qiE 'insert|update|delete|drop|alter|truncate' "${BATS_TEST_TMPDIR}/calls"
}

@test "check: 3 missing is ✗, names them, exit 1" {
  mkacks 1 6
  printf '1\n3\n5\n' > "${BATS_TEST_TMPDIR}/present"
  STUB_PRESENT="${BATS_TEST_TMPDIR}/present" run -1 "${W}" check --acks-file "${BATS_TEST_TMPDIR}/w.acks"
  [[ "${output}" == *"✗ 3 of 6 acknowledged writes are missing"* ]]
  [[ "${output}" == *"2 4 6"* ]]
}

@test "check names at most the first 10 missing numbers" {
  mkacks 1 20
  : > "${BATS_TEST_TMPDIR}/present"
  STUB_PRESENT="${BATS_TEST_TMPDIR}/present" run -1 "${W}" check --acks-file "${BATS_TEST_TMPDIR}/w.acks"
  [[ "${output}" == *"✗ 20 of 20 acknowledged writes are missing"* ]]
  [[ "${output}" == *"1 2 3 4 5 6 7 8 9 10"* ]]
  [[ "${output}" != *" 11"* ]]
}

@test "check: a missing file, no argument, or a file that is not a writer acks file is refused before any query" {
  run -2 "${W}" check
  run -1 "${W}" check --acks-file "${BATS_TEST_TMPDIR}/nope"
  printf 'x; drop table writer_drill\n1\n' > "${BATS_TEST_TMPDIR}/bad"
  run -2 "${W}" check --acks-file "${BATS_TEST_TMPDIR}/bad"
  printf '%s\n1; drop\n' "${RID}" > "${BATS_TEST_TMPDIR}/bad"
  run -2 "${W}" check --acks-file "${BATS_TEST_TMPDIR}/bad"
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

# --- --avoid-nodes -----------------------------------------------------------------------------------------------------------------

@test "without --avoid-nodes the Pod has no affinity" {
  run -1 "${W}" run --duration-seconds 4
  [ "$(yq '.spec | has("affinity")' "${BATS_TEST_TMPDIR}/manifest")" = false ]
}

@test "--avoid-nodes A,B becomes a required nodeAffinity NotIn on kubernetes.io/hostname" {
  run -1 "${W}" run --duration-seconds 4 --avoid-nodes orrery-w1,orrery-cp2
  t='.spec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0]'
  [ "$(yq "${t}.key" "${BATS_TEST_TMPDIR}/manifest")" = kubernetes.io/hostname ]
  [ "$(yq "${t}.operator" "${BATS_TEST_TMPDIR}/manifest")" = NotIn ]
  [ "$(yq "${t}.values | join(\",\")" "${BATS_TEST_TMPDIR}/manifest")" = orrery-w1,orrery-cp2 ]
}

@test "after the Pod runs, the node it landed on is reported" {
  STUB_NODE=orrery-w3 run -1 "${W}" run --duration-seconds 4
  [[ "${output}" == *"the writer runs on orrery-w3"* ]]
}

@test "a node name that is not a DNS-1123 name, or a lone --avoid-nodes, is a usage error, exit 2, and nothing runs" {
  local a
  for a in 'Bad_Name' '-x' 'a b' 'x;y' ''; do
    run -2 "${W}" run --duration-seconds 4 --avoid-nodes "${a}"
    [[ "${output}" == *"Usage: scripts/writer.sh"* ]]
  done
  run -2 "${W}" run --duration-seconds 4 --avoid-nodes
  run -2 "${W}" run --duration-seconds 4 --bogus x
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "make writer-run passes AVOID_NODES as --avoid-nodes, comma separated" {
  run make -C "${ROOT}" -n writer-run DURATION_SECONDS=30 AVOID_NODES=n1,n2
  [[ "${output}" == *'--avoid-nodes "n1,n2"'* ]]
}

# --- a log stream that ends early --------------------------------------------------------------------------------------------

@test "a stream that ends mid-window is resumed with --since-time: no double count, one warning, continuous lines" {
  # Stream 1 ends after second 1's fail 8; stream 2 repeats lines 6-8 (second 1) and goes on to the end.
  sed -n '1,9p' "${STUB_LOG}" > "${BATS_TEST_TMPDIR}/log1"
  sed -n '6,17p' "${STUB_LOG}" > "${BATS_TEST_TMPDIR}/log2"
  STUB_LOG="${BATS_TEST_TMPDIR}/log1" STUB_LOG2="${BATS_TEST_TMPDIR}/log2" run -1 "${W}" run --duration-seconds 4
  [[ "${output}" == *"✓ 22:13:20 5/5"* && "${output}" == *"✗ 22:13:21 2/5"* && "${output}" == *"✗ 22:13:22 0/5"* && "${output}" == *"✓ 22:13:23 5/5"* ]]
  [[ "${output}" == *"✗ 12 acknowledged, 3 failed; longest failed run 2 s from 22:13:21"* ]]
  [ "$(grep -c 'log stream reconnected at' <<< "${output}")" -eq 1 ]
  grep -q 'logs -f writer-.* --since-time=2023-11-14T22:13:18Z' "${BATS_TEST_TMPDIR}/calls"
  [ "$(tail -n +2 "$(acks_file)" | paste -sd' ')" = "1 2 3 4 5 6 7 11 12 13 14 15" ]
}

@test "a stream that never comes back: the warning says where the log ended, the result is still printed" {
  sed -n '1,9p' "${STUB_LOG}" > "${BATS_TEST_TMPDIR}/log1"
  STUB_LOG="${BATS_TEST_TMPDIR}/log1" run -1 "${W}" run --duration-seconds 4
  [[ "${output}" == *"the log ended after 2 s of 4"* ]]
  [[ "${output}" == *"✗ 7 acknowledged, 2 failed;"* ]]
}

# --- the Cluster's bootstrap secret, and a Pod that does not start ---------------------------------------------------------------

@test "a Cluster without a bootstrap secret name gives ✗ and no Pod; so does one that cannot be read" {
  STUB_CLUSTER_EMPTY=1 run -1 "${W}" run --duration-seconds 4
  [[ "${output}" == *"cannot read the Cluster app-db's bootstrap secret"* ]]
  run ! grep -q 'apply' "${BATS_TEST_TMPDIR}/calls"
  STUB_CLUSTER_FAILS=1 run -1 "${W}" run --duration-seconds 4
  [[ "${output}" == *"cannot read the Cluster app-db's bootstrap secret"* ]]
  run ! grep -qE 'apply|delete' "${BATS_TEST_TMPDIR}/calls"
}

@test "check uses the Cluster's database" {
  mkacks 1 2
  seq 1 2 > "${BATS_TEST_TMPDIR}/present"
  STUB_PRESENT="${BATS_TEST_TMPDIR}/present" run "${W}" check --acks-file "${BATS_TEST_TMPDIR}/w.acks"
  grep -q -- ' -c postgres -- psql -d service_template -qAt' "${BATS_TEST_TMPDIR}/calls"
}

@test "a Pod stuck in CreateContainerConfigError gives ✗ with the reason, the message and its events, and the Pod is deleted" {
  cat > "${BATS_TEST_TMPDIR}/pod.json" <<'EOS'
{"spec":{"nodeName":"node-x"},"status":{"phase":"Pending","containerStatuses":[{"state":{"waiting":{"reason":"CreateContainerConfigError","message":"secret \"nope\" not found"}}}]}}
EOS
  cat > "${BATS_TEST_TMPDIR}/events.json" <<'EOS'
{"items":[{"reason":"Scheduled","message":"assigned to node-x"},{"reason":"Pulled","message":"image present"},{"reason":"Failed","message":"Error: secret \"nope\" not found"},{"reason":"Failed","message":"again"}]}
EOS
  STUB_POD="${BATS_TEST_TMPDIR}/pod.json" STUB_EVENTS="${BATS_TEST_TMPDIR}/events.json" run -1 "${W}" run --duration-seconds 4
  [[ "${output}" == *"✗"*"Pending"*"CreateContainerConfigError"*'secret "nope" not found'* ]]
  [[ "${output}" == *"Failed: again"* && "${output}" == *"Pulled: image present"* && "${output}" != *"assigned to node-x"* ]]
  grep -q 'delete pod writer-' "${BATS_TEST_TMPDIR}/calls"
  run ! grep -q ' logs ' "${BATS_TEST_TMPDIR}/calls"
}

# --- timestamps by the schedule, setup failures, a clock without milliseconds ------------------------------------------------

# runloop SECONDS: the container's script, extracted from the manifest, run for that long with the stubs.
runloop() {
  run -1 "${W}" run --duration-seconds 4
  yq '.spec.containers[0].args[0]' "${BATS_TEST_TMPDIR}/manifest" > "${BATS_TEST_TMPDIR}/loop.sh"
  RUN="${RID}" PGHOST=h run timeout "$1" sh "${BATS_TEST_TMPDIR}/loop.sh"
}
msof() { local t=${1#* }; t=${t#* }; echo $((10#${t%.*} * 1000 + 10#${t#*.})); }

@test "the loop stamps each attempt with its scheduled start: exactly 200 ms apart, attempt n at start + 200 (n-1)" {
  runloop 1.6
  [ "${#lines[@]}" -ge 6 ]
  mapfile -t sorted < <(printf '%s\n' "${lines[@]}" | grep -E '^(ack|fail) ' | sort -k2 -n)
  local i
  for ((i = 1; i < ${#sorted[@]}; i++)); do
    [ $(($(msof "${sorted[i]}") - $(msof "${sorted[i - 1]}"))) -eq 200 ]
  done
}

@test "the loop is open: a stalled attempt does not delay the next, whose line comes before the stalled one's" {
  # The window is generous: the stalled insert is killed by the loop's own `timeout` and its fail line comes about a second after its start, which a
  # loaded runner can push past a 3 s window (the line was then missing). The assertions are on scheduled stamps and order, not on elapsed time.
  STUB_PSQL_SLOW=2 runloop 10
  [[ "${lines[0]}" == "ack 1 "* && "${lines[1]}" == "ack 3 "* ]]
  fail2="$(grep '^fail 2 ' <<< "${output}")"
  ack3="$(grep '^ack 3 ' <<< "${output}")"
  [ $(($(msof "${ack3}") - $(msof "${fail2}"))) -eq 200 ]
  [ "$(grep -n '^fail 2 ' <<< "${output}" | cut -d: -f1)" -gt 5 ]
}

@test "the loop's setup failures are logged as setup-fail with psql's first stderr line, minus anything after password=" {
  STUB_PSQL_SETUP_FAIL=1 runloop 2.5
  [[ "${lines[0]}" == "setup-fail psql: error: connection to server failed: FATAL: bad " ]]
  [[ "${output}" != *hunter2* && "${output}" != *"second line"* ]]
  [ "$(grep -c '^setup-fail' <<< "${output}")" -ge 2 ]
}

@test "a date without milliseconds: the loop prints error clock and exits 3" {
  mkdir -p "${BATS_TEST_TMPDIR}/nodate"
  printf '#!/bin/sh\ncase "$*" in *3N*) echo ;; *) exec /usr/bin/date "$@" ;; esac\n' > "${BATS_TEST_TMPDIR}/nodate/date"
  chmod +x "${BATS_TEST_TMPDIR}/nodate/date"
  run -1 "${W}" run --duration-seconds 4
  yq '.spec.containers[0].args[0]' "${BATS_TEST_TMPDIR}/manifest" > "${BATS_TEST_TMPDIR}/loop.sh"
  RUN="${RID}" PATH="${BATS_TEST_TMPDIR}/nodate:${PATH}" run timeout 5 sh "${BATS_TEST_TMPDIR}/loop.sh"
  [ "${status}" -eq 3 ]
  [ "${output}" = "error clock" ]
}

@test "the client: error clock gives ✗ the writer image's date has no milliseconds, exit 1, the Pod deleted" {
  echo 'error clock' > "${STUB_LOG}"
  run -1 "${W}" run --duration-seconds 4
  [[ "${output}" == *"✗ the writer image's date has no milliseconds"* ]]
  grep -q 'delete pod writer-' "${BATS_TEST_TMPDIR}/calls"
}

@test "the client: each distinct setup-fail message is a warning once; with no ack or fail line the ✗ names the last" {
  printf 'setup-fail connection refused\nsetup-fail connection refused\nsetup-fail no pg_hba.conf entry\nsetup-fail no pg_hba.conf entry\n' > "${STUB_LOG}"
  run -1 "${W}" run --duration-seconds 4
  [ "$(grep -c 'setup-fail: connection refused' <<< "${output}")" -eq 1 ]
  [ "$(grep -c 'setup-fail: no pg_hba.conf entry' <<< "${output}")" -eq 2 ]
  [[ "${output}" == *"✗"*"no ack or fail line"*"no pg_hba.conf entry"* ]]
}

@test "the client: a steady schedule at any phase is 5/5 in every whole second; a partial first second is not counted" {
  awk 'BEGIN { for (i = 1; i <= 36; i++) printf "ack %d %.3f\n", i, 1700000000.987 + (i - 1) * 0.2 }' > "${STUB_LOG}"
  run "${W}" run --duration-seconds 2
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ 22:13:21 5/5"* && "${output}" == *"✓ 22:13:22 5/5"* && "${output}" != *"✗"* && "${output}" != *"22:13:20"* ]]
}

@test "the client: a log follower that ends with exit 124 is not reported as a failed command" {
  STUB_LOGS_RC=124 run -1 "${W}" run --duration-seconds 4
  [[ "${output}" != *"command failed"* ]]
}

# --- an open loop: lines arrive out of order ----------------------------------------------------------------------------------

@test "the client: a late line is counted in its own second, across a second boundary" {
  printf 'ack %d 17000000%s\n' 1 00.000 2 00.200 3 00.400 4 00.600 6 01.000 7 01.200 5 00.800 8 01.400 9 01.600 10 01.800 \
    11 02.000 12 02.200 13 02.400 14 02.600 15 02.800 40 06.000 > "${STUB_LOG}"
  run "${W}" run --duration-seconds 3
  [ "${status}" -eq 0 ]
  [ "$(grep -c '^✓ 22:13:2[012] 5/5$' <<< "${output}")" -eq 3 ]
  [[ "${output}" == *"✓ 15 acknowledged, 0 failed"* ]]
}

@test "the client: attempts that take 300 ms or 450 ms alternately still give 5/5 in every second" {
  awk 'BEGIN { for (i = 1; i <= 40; i++) { t = 1700000000 + (i - 1) * 0.2; d = (i % 2) ? 0.45 : 0.1; printf "%.3f ack %d %.3f\n", t + d, i, t } }' |
    sort -n | cut -d' ' -f2- > "${STUB_LOG}"
  echo 'ack 99 1700000010.000' >> "${STUB_LOG}"
  run "${W}" run --duration-seconds 7
  [ "${status}" -eq 0 ]
  [ "$(grep -c '^✓ .* 5/5$' <<< "${output}")" -eq 7 ]
  [[ "${output}" != *"✗"* ]]
}

@test "the client: a 3 s outage is ✗ for those seconds and the longest failed run says so" {
  awk 'BEGIN { for (i = 1; i <= 40; i++) printf "%s %d %.3f\n", (i >= 11 && i <= 25) ? "fail" : "ack", i, 1700000000 + (i - 1) * 0.2 }' > "${STUB_LOG}"
  echo 'ack 99 1700000011.000' >> "${STUB_LOG}"
  run -1 "${W}" run --duration-seconds 8
  [ "$(grep -c '^✗ 22:13:2[234] 0/5$' <<< "${output}")" -eq 3 ]
  [[ "${output}" == *"✗ 25 acknowledged, 15 failed; longest failed run 3 s from 22:13:22"* ]]
}

@test "the client: a resume that repeats lines out of order does not double-count" {
  sed -n '1,9p' "${STUB_LOG}" > "${BATS_TEST_TMPDIR}/log1"
  { sed -n '8p;6p;9p;7p' "${STUB_LOG}"; sed -n '10,17p' "${STUB_LOG}"; } > "${BATS_TEST_TMPDIR}/log2"
  STUB_LOG="${BATS_TEST_TMPDIR}/log1" STUB_LOG2="${BATS_TEST_TMPDIR}/log2" run -1 "${W}" run --duration-seconds 4
  [[ "${output}" == *"✗ 12 acknowledged, 3 failed; longest failed run 2 s from 22:13:21"* ]]
  [ "$(tail -n +2 "$(acks_file)" | sort -n | uniq -d | wc -l)" -eq 0 ]
}

# --- verify without kubectl-cnpg; no child tool uses the default kubeconfig ---------------------------------------------------

@test "check reads the table with kubectl exec on the primary, as the postgres user (no password), and never calls kubectl-cnpg" {
  mkacks 1 2
  seq 1 2 > "${BATS_TEST_TMPDIR}/present"
  STUB_PRESENT="${BATS_TEST_TMPDIR}/present" run "${W}" check --acks-file "${BATS_TEST_TMPDIR}/w.acks"
  [ "${status}" -eq 0 ]
  grep -q 'get cluster.postgresql.cnpg.io app-db -n app -o jsonpath={.status.currentPrimary}' "${BATS_TEST_TMPDIR}/calls"
  run ! grep -qE 'kubectl-cnpg|PGPASSWORD|password' "${BATS_TEST_TMPDIR}/calls"
}

@test "check with a run id that is not a run id is ✗ and exit 2, before any query" {
  printf "20261210t101500z-ab12'; drop table x; --\n1\n" > "${BATS_TEST_TMPDIR}/bad"
  run -2 "${W}" check --acks-file "${BATS_TEST_TMPDIR}/bad"
  [[ "${output}" == *"✗"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "KUBECONFIG is the orrery kubeconfig for every call, whatever the caller had" {
  KUBECONFIG=/some/other/cluster run -1 "${W}" run --duration-seconds 4
  [ -s "${BATS_TEST_TMPDIR}/kenv" ]
  [ "$(sort -u "${BATS_TEST_TMPDIR}/kenv")" = "${HOME}/.local/state/orrery/local/kubeconfig" ]
}

@test "the Pod has room for about 13 psql processes: memory request 64Mi, limit 192Mi, cpu limit 500m" {
  run -1 "${W}" run --duration-seconds 4
  m="${BATS_TEST_TMPDIR}/manifest"
  [ "$(yq '.spec.containers[0].resources.requests.memory' "${m}")" = 64Mi ]
  [ "$(yq '.spec.containers[0].resources.limits.memory' "${m}")" = 192Mi ]
  [ "$(yq '.spec.containers[0].resources.limits.cpu' "${m}")" = 500m ]
}

# --- the old forms, until 2027-01-15 (hardening task 10c3): each works and prints its ⚠ once ---------------------------------------------

# warned TEXT: how many lines of stderr hold the ⚠ for TEXT.
warned() { grep -cF -- "⚠ $1 is now " <<< "${stderr}" || true; }

@test "the old positional SECONDS and --avoid NODE (repeatable) still work, each with the ⚠ once" {
  unset ORRERY_RENAMES_WARNED
  run --separate-stderr -1 "${W}" run 4 --avoid orrery-w1 --avoid orrery-cp2
  [ "$(warned 'run SECONDS')" -eq 1 ]
  [ "$(warned '--avoid')" -eq 1 ]
  [ "$(yq '.spec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0].values | join(",")' "${BATS_TEST_TMPDIR}/manifest")" = orrery-w1,orrery-cp2 ]
}

@test "the old sub-command verify FILE still works as check --acks-file FILE, with the ⚠ once each" {
  unset ORRERY_RENAMES_WARNED
  mkacks 1 5
  seq 1 5 > "${BATS_TEST_TMPDIR}/present"
  STUB_PRESENT="${BATS_TEST_TMPDIR}/present" run --separate-stderr "${W}" verify "${BATS_TEST_TMPDIR}/w.acks"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ all 5 acknowledged writes are in the table"* ]]
  [ "$(warned 'verify')" -eq 1 ]
  [ "$(warned 'verify FILE')" -eq 1 ]
}

@test "the old sub-command verify with --acks-file still works, with the ⚠ for verify once" {
  unset ORRERY_RENAMES_WARNED
  mkacks 1 5
  seq 1 5 > "${BATS_TEST_TMPDIR}/present"
  STUB_PRESENT="${BATS_TEST_TMPDIR}/present" run --separate-stderr "${W}" verify --acks-file "${BATS_TEST_TMPDIR}/w.acks"
  [ "${status}" -eq 0 ]
  [ "$(warned 'verify')" -eq 1 ]
}

@test "the old make variables DURATION, AVOID (spaces) and FILE, and the old targets, still work, each with the ⚠ once" {
  run --separate-stderr make -C "${ROOT}" -n writer DURATION=30 AVOID="n1 n2"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *'--duration-seconds "30"'*'--avoid-nodes "n1,n2"'* ]]
  [ "$(grep -cF '⚠ make writer is now make writer-run' <<< "${output}")" -eq 1 ]
  [ "$(warned 'DURATION')" -eq 1 ]
  [ "$(warned 'AVOID')" -eq 1 ]
  run --separate-stderr make -C "${ROOT}" -n writer-verify FILE=x.acks
  [ "${status}" -eq 0 ]
  [[ "${output}" == *'--acks-file "x.acks"'* ]]
  [ "$(grep -cF '⚠ make writer-verify is now make writer-check' <<< "${output}")" -eq 1 ]
  [ "$(warned 'FILE')" -eq 1 ]
}

# --- usability: the make variable, the newest file, a literal ~ -------------------------------------------------------------

@test "check without --acks-file names the make variable and the newest acks file, or says there is none yet" {
  run -2 --separate-stderr "${W}" check
  [[ "${stderr}" == *"check needs --acks-file FILE (with make: ACKS_FILE=FILE); none yet in ~/.local/state/orrery/local/drills"* ]]
  mkdir -p "${HOME}/.local/state/orrery/local/drills"
  d="${HOME}/.local/state/orrery/local/drills"
  : > "${d}/writer-20261210t101500z-aaaa.acks"
  : > "${d}/writer-20261211t101500z-bbbb.acks"
  touch -d '2026-12-10 10:00:00' "${d}/writer-20261211t101500z-bbbb.acks"
  touch -d '2026-12-11 10:00:00' "${d}/writer-20261210t101500z-aaaa.acks"
  run -2 --separate-stderr "${W}" check
  [[ "${stderr}" == *"check needs --acks-file FILE (with make: ACKS_FILE=FILE); the newest is ~/.local/state/orrery/local/drills/writer-20261210t101500z-aaaa.acks"* ]]
  [[ "${stderr}" != *"Common options:"* ]]
}

@test 'a file argument given as a literal ~/path is read from \$HOME' {
  mkacks 1 5
  seq 1 5 > "${BATS_TEST_TMPDIR}/present"
  cp "${BATS_TEST_TMPDIR}/w.acks" "${HOME}/w.acks"
  STUB_PRESENT="${BATS_TEST_TMPDIR}/present" run "${W}" check --acks-file '~/w.acks'
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ all 5 acknowledged writes are in the table"* ]]
}
