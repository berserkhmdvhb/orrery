#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016,SC2030,SC2031 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# scripts/ui.sh: `open` port-forwards the lab's web UIs on 127.0.0.1 and keeps them alive; `list` prints the table and starts nothing.
# Stubs (per-test bin, through stub_path): kubectl (port-forward: records a line, then waits for TERM; STUB_EXITS=N makes the first N runs
# of the port STUB_EXIT_PORT end at once), ss (answers from the file `ports`: "<port> <pid> <name>" per line, nothing machine-wide),
# curl (answers 0, except for the ports in STUB_CURL_FAIL) and xdg-open (must never be called).
# Every background process is started by a test and ended by its PID in teardown.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  T="${BATS_TEST_TMPDIR}"
  export HOME="${T}/home"
  KC_LOCAL="${HOME}/.local/state/orrery/local/kubeconfig"
  KC_OVH="${HOME}/.local/state/orrery/ovh/kubeconfig"
  mkdir -p "${HOME}/.config/orrery" "$(dirname "${KC_LOCAL}")" "$(dirname "${KC_OVH}")" "${T}/bin"
  printf 'fixture: kubeconfig-token-xyz\n' | tee "${KC_LOCAL}" >"${KC_OVH}"
  printf 'fixture-grafana-pw-5521\n' >"${HOME}/.config/orrery/grafana-admin-password"
  : >"${T}/ports" && : >"${T}/pids" && : >"${T}/kubectl.calls"
  cat >"${T}/bin/kubectl" <<'EOS'
#!/bin/bash
case "$*" in *"get --raw /readyz"*) exit 0 ;; esac
# the wait for a pod that is not running yet: wait ends at once with STUB_WAIT_RC (default 0); the Service's selector and its pod are read
case "$*" in *" wait "*)
  printf '%s\n' "$*" >> "${BATS_TEST_TMPDIR}/wait.calls"
  [ "${STUB_WAIT_RC:-0}" -eq 0 ] || echo "error: timed out waiting for the condition on pods/ui-0" >&2
  exit "${STUB_WAIT_RC:-0}" ;; esac
case "$*" in *" get svc/"*) echo "app=ui,"; exit 0 ;; *" get pods "*) echo "pod/ui-0"; exit 0 ;; esac
printf '%s\n' "$*" >> "${BATS_TEST_TMPDIR}/kubectl.calls"
printf '%s\n' "$$ $*" >> "${BATS_TEST_TMPDIR}/stub.pids"
spec="${!#}"
lport="${spec%%:*}"
if [ "${lport}" = "${STUB_EXIT_PORT:-}" ]; then
  echo x >> "${BATS_TEST_TMPDIR}/runs.${lport}"
  if [ "$(wc -l < "${BATS_TEST_TMPDIR}/runs.${lport}")" -le "${STUB_EXITS:-0}" ]; then
    echo "${STUB_EXIT_MSG:-error: lost connection to pod}" >&2
    exit 1
  fi
fi
trap 'exit 0' TERM
while :; do sleep 0.2; done
EOS
  cat >"${T}/bin/ss" <<'EOS'
#!/bin/bash
port="${!#}"
port="${port##*:}"
while read -r p pid name; do
  [ "${p}" = "${port}" ] || continue
  printf 'LISTEN 0 4096 127.0.0.1:%s 0.0.0.0:* users:(("%s",pid=%s,fd=8))\n' "${p}" "${name}" "${pid}"
done < "${BATS_TEST_TMPDIR}/ports"
exit 0
EOS
  cat >"${T}/bin/curl" <<'EOS'
#!/bin/bash
printf '%s\n' "$*" >> "${BATS_TEST_TMPDIR}/curl.calls"
for p in ${STUB_CURL_FAIL:-}; do
  case "${!#}" in *":${p}"*) echo "curl: (7) Failed to connect" >&2; exit 7 ;; esac
done
exit 0
EOS
  cat >"${T}/bin/xdg-open" <<'EOS'
#!/bin/bash
echo "$*" >> "${BATS_TEST_TMPDIR}/xdg-open.calls"
EOS
  chmod +x "${T}/bin/"*
  stub_path "${T}/bin"
  export NO_COLOR=1 ORRERY_BANNER=off ORRERY_UI_READY_SECONDS=20 ORRERY_UI_BACKOFF_SECONDS="0 0 0"
  unset CI GITHUB_ACTIONS ORRERY_ENV ORRERY_RENAMES_WARNED ORRERY_VERBOSE DRY_RUN NAME
  OUT="${T}/out"
  UI_PID=''
}

teardown() {
  local p
  # a PID is ended only while it runs and its command line is this test's own (a stub of this directory, the script, or the test's sleep)
  for p in ${UI_PID} $(awk '{print $1}' "${T}/stub.pids" 2>/dev/null) $(cat "${T}/held.pids" 2>/dev/null); do
    kill -0 "${p}" 2>/dev/null || continue
    tr '\0' ' ' <"/proc/${p}/cmdline" 2>/dev/null | grep -qF -e "${T}/bin/" -e "${ROOT}/scripts/ui.sh" -e "sleep 300" || continue
    kill "${p}" 2>/dev/null || true
  done 2>/dev/null
  for p in ${UI_PID}; do wait "${p}" 2>/dev/null || true; done
}

# start_ui ARGS...: ui.sh in the background (its output in ${OUT}), the PID in UI_PID.
start_ui() {
  "${ROOT}/scripts/ui.sh" "$@" >"${OUT}" 2>&1 3>&- </dev/null &
  UI_PID=$!
}

# wait_for PATTERN [COUNT]: the output holds COUNT (default 1) lines matching PATTERN; up to 30 s.
wait_for() {
  local i
  for ((i = 0; i < 300; i++)); do
    [ "$(grep -c -- "$1" "${OUT}")" -ge "${2:-1}" ] && return 0
    sleep 0.1
  done
  echo "never saw: $1"
  cat "${OUT}"
  return 1
}

# stop_ui SIGNAL: send it to the script and wait; the exit status is in ui_rc.
stop_ui() {
  ui_rc=0
  kill -s "${1:-TERM}" "${UI_PID}"
  wait "${UI_PID}" || ui_rc=$?
}

# gone PID...: each of them has ended; up to 30 s.
gone() {
  local p i
  for p in "$@"; do
    for ((i = 0; i < 300; i++)); do
      kill -0 "${p}" 2>/dev/null || continue 2
      sleep 0.1
    done
    echo "still running: ${p}"
    return 1
  done
}

# holder PORT SERVICE NAMESPACE [KUBECONFIG]: a stub kubectl port-forward the test started; it holds PORT in the ss stub's file.
holder() {
  "${T}/bin/kubectl" --kubeconfig "${4:-${KC_LOCAL}}" -n "$3" port-forward --address 127.0.0.1 "svc/$2" "$1:80" 3>&- &
  H_PID=$!
  echo "${H_PID}" >>"${T}/held.pids"
  printf '%s %s kubectl\n' "$1" "${H_PID}" >>"${T}/ports"
  for _ in $(seq 100); do [ -s "${T}/stub.pids" ] && break; sleep 0.1; done
  : >"${T}/kubectl.calls"
}

stub_pids_of() { grep -F "$1" "${T}/stub.pids" | awk '{print $1}'; }

@test "list: every UI, its URL, what it is for and how to sign in; it starts nothing" {
  run "${ROOT}/scripts/ui.sh" list
  [ "${status}" -eq 0 ]
  for n in grafana prometheus alertmanager argocd hubble longhorn loki tempo; do [[ "${output}" == *"${n}"* ]]; done
  [[ "${output}" == *"http://127.0.0.1:3000"* ]]
  [[ "${output}" == *"https://127.0.0.1:8080"* ]]
  [[ "${output}" == *"http://127.0.0.1:8081"* ]]
  [[ "${output}" == *"~/.config/orrery/grafana-admin-password"* ]]
  [[ "${output}" == *"argocd-initial-admin-secret"* ]]
  [[ "${output}" == *"free"* ]]
  [ ! -s "${T}/kubectl.calls" ]
  [ ! -e "${T}/curl.calls" ]
}

@test "list shows what holds a port that is open" {
  sleep 300 3>&- &
  echo $! >"${T}/held.pids"
  printf '9090 %s sleep\n' "$!" >"${T}/ports"
  run "${ROOT}/scripts/ui.sh" list
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"sleep (pid $(cat "${T}/held.pids"))"* ]]
}

@test "-v shows the read commands (▷)" {
  run "${ROOT}/scripts/ui.sh" -v list
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"▷ ss -ltnpH"* ]]
}

@test "open with no NAME: the six default UIs, each with its namespace, Service, ports and 127.0.0.1; no browser" {
  start_ui open
  wait_for '^✓ ' 6
  for want in \
    "-n monitoring port-forward --address 127.0.0.1 svc/monitoring-grafana 3000:80" \
    "-n monitoring port-forward --address 127.0.0.1 svc/monitoring-kube-prometheus-prometheus 9090:9090" \
    "-n monitoring port-forward --address 127.0.0.1 svc/monitoring-kube-prometheus-alertmanager 9093:9093" \
    "-n argocd port-forward --address 127.0.0.1 svc/argocd-server 8080:443" \
    "-n kube-system port-forward --address 127.0.0.1 svc/hubble-ui 12000:80" \
    "-n longhorn-system port-forward --address 127.0.0.1 svc/longhorn-frontend 8081:80"; do
    grep -qF -- "--kubeconfig ${KC_LOCAL} ${want}" "${T}/kubectl.calls" || { echo "missing: ${want}"; cat "${T}/kubectl.calls"; false; }
  done
  [ "$(wc -l <"${T}/kubectl.calls")" -eq 6 ]
  run ! grep -q 'svc/loki\|svc/tempo' "${T}/kubectl.calls"
  grep -q 'grafana .*http://127.0.0.1:3000 .*logs, traces, dashboards; admin, password in ~/.config/orrery/grafana-admin-password' "${OUT}"
  grep -- ' -k ' "${T}/curl.calls" | grep -q 'https://127.0.0.1:8080'
  [ ! -e "${T}/xdg-open.calls" ]
  stop_ui TERM
  [ "${ui_rc}" -eq 143 ]
}

@test "TERM stops every forward this run started, by PID, and exits 143; HUP exits 129" {
  start_ui open
  wait_for '^✓ ' 6
  # shellcheck disable=SC2046
  pids=$(awk '{print $1}' "${T}/stub.pids")
  [ "$(wc -w <<<"${pids}")" -eq 6 ]
  stop_ui TERM
  [ "${ui_rc}" -eq 143 ]
  # shellcheck disable=SC2086
  gone ${pids}
  : >"${T}/stub.pids"
  start_ui open grafana
  wait_for '^✓ ' 1
  stop_ui HUP
  [ "${ui_rc}" -eq 129 ]
  gone "$(awk '{print $1}' "${T}/stub.pids")"
}

@test "Ctrl-C (INT) exits 130 and every forward this run started is gone" {
  env --default-signal=INT setsid "${ROOT}/scripts/ui.sh" open >"${OUT}" 2>&1 3>&- </dev/null &
  UI_PID=$!
  wait_for '^✓ ' 6
  pids=$(awk '{print $1}' "${T}/stub.pids")
  [ "$(wc -w <<<"${pids}")" -eq 6 ]
  ui_rc=0
  kill -INT -- "-${UI_PID}"
  wait "${UI_PID}" || ui_rc=$?
  [ "${ui_rc}" -eq 130 ]
  # shellcheck disable=SC2086
  gone ${pids}
}

@test "ORRERY_ENV=ovh uses the ovh kubeconfig" {
  ORRERY_ENV=ovh start_ui open grafana
  wait_for '^✓ grafana'
  grep -qF -- "--kubeconfig ${KC_OVH} -n monitoring" "${T}/kubectl.calls"
  stop_ui TERM
  [ "${ui_rc}" -eq 143 ]
}

@test "NAME=grafana opens grafana only; two names open two" {
  start_ui open grafana
  wait_for '^✓ grafana'
  [ "$(wc -l <"${T}/kubectl.calls")" -eq 1 ]
  stop_ui TERM
  : >"${T}/kubectl.calls"
  start_ui open grafana prometheus
  wait_for '^✓ ' 2
  [ "$(wc -l <"${T}/kubectl.calls")" -eq 2 ]
  stop_ui TERM
}

@test "NAME=loki opens the log API, by name" {
  start_ui open loki
  wait_for '^✓ loki'
  grep -qF -- '-n monitoring port-forward --address 127.0.0.1 svc/loki 3100:3100' "${T}/kubectl.calls"
  [ "$(wc -l <"${T}/kubectl.calls")" -eq 1 ]
  stop_ui TERM
}

@test "an unknown NAME exits 2 and lists the valid names; nothing starts, even beside a valid one" {
  run "${ROOT}/scripts/ui.sh" open grafana bogus
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"bogus"* ]]
  [[ "${output}" == *"grafana prometheus alertmanager argocd hubble longhorn loki tempo"* ]]
  [ ! -s "${T}/kubectl.calls" ]
}

@test "a port held by a port-forward of the same Service: already open, not started, not stopped at exit" {
  holder 3000 monitoring-grafana monitoring
  start_ui open grafana prometheus
  wait_for '^✓ prometheus'
  grep -q '^✓ grafana already open: http://127.0.0.1:3000' "${OUT}"
  [ "$(wc -l <"${T}/kubectl.calls")" -eq 1 ]
  run ! grep -q 'monitoring-grafana' "${T}/kubectl.calls"
  prom=$(stub_pids_of monitoring-kube-prometheus-prometheus)
  stop_ui TERM
  [ "${ui_rc}" -eq 143 ]
  gone "${prom}"
  kill -0 "${H_PID}"
}

@test "a port held by a forward of another cluster (another kubeconfig) is in use, not reused" {
  holder 3000 monitoring-grafana monitoring "${KC_LOCAL}"
  ORRERY_ENV=ovh run "${ROOT}/scripts/ui.sh" open grafana
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ grafana: port 3000 is in use by kubectl (pid ${H_PID})"* ]]
  [[ "${output}" != *"already open"* ]]
  [ ! -s "${T}/kubectl.calls" ]
  run "${ROOT}/scripts/ui.sh" open grafana
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ grafana already open"* ]]
}

@test "a port held by a forward of the same Service on other ports is in use, not reused" {
  "${T}/bin/kubectl" --kubeconfig "${KC_LOCAL}" -n monitoring port-forward --address 127.0.0.1 svc/monitoring-grafana 3000:3000 3>&- &
  H_PID=$!
  echo "${H_PID}" >"${T}/held.pids"
  printf '3000 %s kubectl\n' "${H_PID}" >"${T}/ports"
  run "${ROOT}/scripts/ui.sh" open grafana
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ grafana: port 3000 is in use by kubectl"* ]]
}

@test "only reused forwards: nothing to keep alive, exit 0 at once" {
  holder 3000 monitoring-grafana monitoring
  run "${ROOT}/scripts/ui.sh" open grafana
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ grafana already open"* ]]
  [ ! -s "${T}/kubectl.calls" ]
  kill -0 "${H_PID}"
}

@test "a port held by another Service's forward is in use, not reused" {
  holder 3000 monitoring-something-else monitoring
  run "${ROOT}/scripts/ui.sh" open grafana
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ grafana: port 3000 is in use by kubectl (pid ${H_PID})"* ]]
  [ ! -s "${T}/kubectl.calls" ]
}

@test "a port held by another process: ✗, that UI is skipped, the others open, exit 1 when none can" {
  sleep 300 3>&- &
  other=$!
  echo "${other}" >"${T}/held.pids"
  printf '3000 %s sleep\n' "${other}" >"${T}/ports"
  run "${ROOT}/scripts/ui.sh" open grafana
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ grafana: port 3000 is in use by sleep (pid ${other})"* ]]
  [ ! -s "${T}/kubectl.calls" ]
  start_ui open grafana prometheus
  wait_for '^✓ prometheus'
  grep -q '^✗ grafana: port 3000 is in use by sleep' "${OUT}"
  [ "$(wc -l <"${T}/kubectl.calls")" -eq 1 ]
  stop_ui TERM
  kill -0 "${other}"
}

@test "a forward that ends once is restarted, with one ⚠ line" {
  STUB_EXIT_PORT=3000 STUB_EXITS=1 start_ui open grafana
  wait_for '⚠ grafana: the port-forward stopped; restarting'
  wait_for '^✓ grafana'
  for _ in $(seq 100); do [ "$(wc -l <"${T}/kubectl.calls")" -ge 2 ] && break; sleep 0.1; done
  [ "$(grep -c '⚠ grafana: the port-forward stopped; restarting' "${OUT}")" -eq 1 ]
  [ "$(wc -l <"${T}/kubectl.calls")" -eq 2 ]
  stop_ui TERM
}

@test "a forward whose pod is Pending prints ⏳, waits for Ready (bounded), then forwards, with no restart ⚠" {
  STUB_EXIT_PORT=3000 STUB_EXITS=1 STUB_EXIT_MSG='error: unable to forward port because pod is not running. Current status=Pending' start_ui open grafana
  wait_for '^⏳ grafana: the pod is still starting; waiting up to 10 min$'
  wait_for '^✓ grafana'
  grep -q -- '-n monitoring wait --for=condition=Ready pod -l app=ui --field-selector=status.phase!=Failed,status.phase!=Succeeded --timeout=600s' "${T}/wait.calls"
  [ "$(grep -c '⏳ grafana' "${OUT}")" -eq 1 ]
  run ! grep -q 'port-forward stopped; restarting' "${OUT}"
  stop_ui TERM
}

@test "a wait that ends well but is followed by the same failure counts as a restart: the cycle ends in ✗, exit 1" {
  STUB_EXIT_PORT=3000 STUB_EXITS=99 STUB_EXIT_MSG='error: unable to forward port because pod is not running. Current status=Pending' start_ui open grafana
  wait_for '^✗ grafana: the port-forward keeps stopping (3 restarts in 60 s)'
  ui_rc=0
  wait "${UI_PID}" || ui_rc=$?
  [ "${ui_rc}" -eq 1 ]
  [ "$(grep -c '⏳ grafana' "${OUT}")" -eq 1 ]
  [ "$(wc -l <"${T}/wait.calls")" -eq 1 ]
}

@test "a pod still not Ready when the wait ends is a ✗ naming the pod and the read-only command; the other UIs stay" {
  STUB_WAIT_RC=1 STUB_EXIT_PORT=3000 STUB_EXITS=1 STUB_EXIT_MSG='error: unable to forward port because pod is not running. Current status=Pending' start_ui open grafana prometheus
  wait_for '^✗ grafana: pod/ui-0 was not Ready in 10 min: kubectl -n monitoring describe pod/ui-0$'
  wait_for '^    error: timed out waiting for the condition on pods/ui-0$'
  wait_for '^✓ prometheus'
  stop_ui TERM
}

@test "a forward that ends 4 times: 3 restarts, then ✗ with its last output; the others keep running" {
  STUB_EXIT_PORT=3000 STUB_EXITS=4 start_ui open grafana prometheus
  wait_for '^✗ grafana'
  grep -q '✗ grafana.*lost connection to pod' "${OUT}"
  [ "$(grep -c '⚠ grafana: the port-forward stopped; restarting' "${OUT}")" -eq 3 ]
  [ "$(grep -c 'port 3000\|:3000:80\|3000:80' "${T}/kubectl.calls")" -eq 4 ]
  grep -q '^✓ prometheus' "${OUT}"
  prom=$(stub_pids_of monitoring-kube-prometheus-prometheus)
  kill -0 "${prom}"
  stop_ui TERM
}

@test "a UI that never answers is ✗ and stopped; the others stay" {
  ORRERY_UI_READY_SECONDS=5 STUB_CURL_FAIL=9090 start_ui open grafana prometheus
  wait_for '^✗ prometheus'
  [ "$(grep -n '^✓ grafana' "${OUT}" | head -n1 | cut -d: -f1)" -lt "$(grep -n '^✗ prometheus' "${OUT}" | head -n1 | cut -d: -f1)" ]
  prom=$(stub_pids_of monitoring-kube-prometheus-prometheus)
  gone "${prom}"
  graf=$(stub_pids_of monitoring-grafana)
  kill -0 "${graf}"
  stop_ui TERM
  [ "${ui_rc}" -eq 143 ]
}

@test "no password, Secret value or token in any output; only the file path and the Secret name" {
  run "${ROOT}/scripts/ui.sh" list
  [ "${status}" -eq 0 ]
  [[ "${output}" != *fixture-grafana-pw-5521* && "${output}" != *kubeconfig-token-xyz* ]]
  start_ui open
  wait_for '^✓ ' 6
  stop_ui TERM
  run ! grep -q 'fixture-grafana-pw-5521\|kubeconfig-token-xyz' "${OUT}"
}

@test "-h prints the usage; a missing or unknown subcommand is a usage error (2)" {
  run "${ROOT}/scripts/ui.sh" -h
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Usage: scripts/ui.sh"* ]]
  run "${ROOT}/scripts/ui.sh"
  [ "${status}" -eq 2 ]
  run "${ROOT}/scripts/ui.sh" frobnicate
  [ "${status}" -eq 2 ]
}

@test "open without a kubeconfig refuses (2), pointing at make status" {
  rm "${KC_LOCAL}"
  run "${ROOT}/scripts/ui.sh" open grafana
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"kubeconfig is missing"* ]]
}

# make_ui ARGS...: make with the stubs ahead of everything. PATH on make's command line beats the Makefile's own PATH line, which would put
# .tools/bin (a real kubectl and talosctl) first. ORRERY_UI_READY_SECONDS=x makes the script refuse before any tool call, even if the order of
# its guards changed. The first assertions prove no real tool is reachable ahead of the stubs.
make_ui() {
  [ "$(command -v kubectl)" = "${T}/bin/kubectl" ] || { echo "kubectl is not the stub: $(command -v kubectl)"; return 1; }
  [ "$(command -v curl)" = "${T}/bin/curl" ] || { echo "curl is not the stub: $(command -v curl)"; return 1; }
  [ "$(command -v xdg-open)" = "${T}/bin/xdg-open" ] || { echo "xdg-open is not the stub"; return 1; }
  ORRERY_UI_READY_SECONDS=x make -C "${ROOT}" "PATH=${PATH}" "$@"
}

@test "make ui-open UI=...: the names reach the script in the environment; make ui-list runs list" {
  run make_ui ui-open UI=bogus
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"unknown UI: bogus"* ]]
  run make_ui ui-open UI=grafana
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"ORRERY_UI_READY_SECONDS must be a positive integer"* ]]
  run make_ui ui-list
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"argocd-initial-admin-secret"* ]]
  [ ! -s "${T}/kubectl.calls" ]
}

@test "make ui-open: a UI value with shell syntax is never run, it is an unknown UI (2)" {
  run make_ui ui-open UI="\`touch ${T}/marker1\`"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"unknown UI"* ]]
  run make_ui ui-open UI='$$(touch '"${T}"'/marker2)'
  [ "${status}" -eq 2 ]
  run make_ui ui-open UI="x; touch ${T}/marker3"
  [ "${status}" -eq 2 ]
  [ ! -e "${T}/marker1" ] && [ ! -e "${T}/marker2" ] && [ ! -e "${T}/marker3" ]
  [ ! -s "${T}/kubectl.calls" ]
}

@test "NAME still means SNAPSHOT_NAME: make's old-name warning is unchanged" {
  run make -C "${ROOT}" -n ui-list NAME=x
  [[ "${output}" == *"NAME is now SNAPSHOT_NAME"* ]]
}
