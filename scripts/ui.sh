#!/usr/bin/env bash
# The lab's web UIs in one command: `open` port-forwards each one on 127.0.0.1 and keeps it alive until Ctrl-C; `list` prints the table.
# It reads the cluster only through kubectl port-forward and opens no browser. Stdout is for people: the table and one line per UI.
# Usage: scripts/ui.sh open [NAME...] | scripts/ui.sh list
# Environment: ORRERY_ENV (local, the default, or ovh), ORRERY_UI_READY_SECONDS (default 20), ORRERY_UI_BACKOFF_SECONDS (default "1 2 5"), ORRERY_UI_NAMES (the names open takes when it is given none), NO_COLOR
# Exit codes: 0 done, 1 a UI could not be opened, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'EOS'
ui.sh: reach the lab's web UIs in one command (a lab script: it needs the cluster).

Usage: scripts/ui.sh open [NAME...]
       scripts/ui.sh list
       scripts/ui.sh -h

  open   port-forward each named UI (no NAME: the default ones) on 127.0.0.1 only, wait until it answers, print one line per UI, then stay in the
         foreground until Ctrl-C. A port held by a port-forward of the same Service is reused (and left running at exit); a port held by anything
         else is a ✗ and that UI is skipped. A forward that stops is restarted after 1 s, 2 s, then 5 s; the 4th stop in 60 s gives up on it.
         A forward that stops because its pod is not running yet (Pending, or no Ready pod: a lab just started) is not counted: it prints
         ⏳ and waits up to 10 min for the pod to be Ready (kubectl wait), then forwards again; a pod still not Ready then is a ✗ naming it
         and the read-only command that shows why.
         Ctrl-C (or TERM or HUP) stops the forwards this run started, and nothing else (exit 130, 143 or 129). No browser is opened.
         Exit 1 when a UI could not be opened.
  list   print the table: name, URL, whether the port is open now (and what holds it), what the UI is for and how to sign in. Starts nothing.

Names: grafana prometheus alertmanager argocd hubble longhorn (the default set), loki tempo (APIs, by name only).
Never prints a password or a Secret value: only the file or Secret name that holds it.

Environment:
  ORRERY_ENV                  local (the default) or ovh: picks the kubeconfig
  ORRERY_UI_READY_SECONDS     how long a UI may take to answer (default 20)
  ORRERY_UI_BACKOFF_SECONDS   the waits before each of the three restarts (default "1 2 5")
  ORRERY_UI_NAMES             the names open takes when it is given none (make ui-open UI="grafana prometheus" sets it)
Examples:
  make ui-open
  make ui-open UI="grafana prometheus"
  scripts/ui.sh list
EOS
  help_common
}
parse_args "$@"
set -- ${args[@]+"${args[@]}"}
[[ $# -gt 0 ]] || usage_error "a subcommand is needed: open or list"
cmd=$1
shift

# name|namespace|Service|local port|remote port|scheme|default|what it is for
UI_ROWS=(
  "grafana|monitoring|monitoring-grafana|3000|80|http|yes|logs, traces, dashboards"
  "prometheus|monitoring|monitoring-kube-prometheus-prometheus|9090|9090|http|yes|metrics and targets"
  "alertmanager|monitoring|monitoring-kube-prometheus-alertmanager|9093|9093|http|yes|alerts"
  "argocd|argocd|argocd-server|8080|443|https|yes|apps, sync and health"
  "hubble|kube-system|hubble-ui|12000|80|http|yes|network flows"
  "longhorn|longhorn-system|longhorn-frontend|8081|80|http|yes|volumes, replicas, backups"
  "loki|monitoring|loki|3100|3100|http|no|log API"
  "tempo|monitoring|tempo|3200|3200|http|no|trace API"
)

# ui_signin NAME: how to sign in, as a path or a Secret name (never a value).
ui_signin() {
  case $1 in
    grafana) printf 'admin, password in %s' "$(display_path "$(orrery_config_dir)/grafana-admin-password")" ;;
    argocd) printf 'admin, password in the Secret argocd-initial-admin-secret (operate.md)' ;;
    *) ;;
  esac
}

# ui_row NAME: sets name ns svc lport rport scheme default purpose from the table; 1 when NAME is not in it.
ui_row() {
  local row
  for row in "${UI_ROWS[@]}"; do
    IFS='|' read -r name ns svc lport rport scheme default purpose <<<"${row}"
    [[ "${name}" != "$1" ]] || return 0
  done
  return 1
}

# port_holder PORT: HELD (0 or 1), HOLDER_PID and HOLDER_NAME of what listens on PORT.
port_holder() {
  local line
  HELD=0 HOLDER_PID='' HOLDER_NAME=''
  line=$(run_read ss -ltnpH "sport = :$1") || die "${G_FAIL} ss could not list the listening ports"
  [[ -n "${line}" ]] || return 0
  HELD=1
  # shellcheck disable=SC2016 # the literal text of ss's users:(("name",pid=N,...)) column
  if [[ "${line}" =~ \(\(\"([^\"]*)\",pid=([0-9]+) ]]; then
    HOLDER_NAME=${BASH_REMATCH[1]} HOLDER_PID=${BASH_REMATCH[2]}
  else
    HOLDER_NAME='another process'
  fi
}

# same_forward PID NAMESPACE SERVICE LOCAL:REMOTE KUBECONFIG: PID is a kubectl port-forward of that namespace, Service and ports, on that kubeconfig
# (read from /proc/PID/cmdline): a forward of another environment's cluster is not this one.
same_forward() {
  local -a a=()
  local i t kc=0 pf=0 sv=0 nsm=0 pm=0 km=0
  [[ "$1" =~ ^[0-9]+$ && -r "/proc/$1/cmdline" ]] || return 1
  mapfile -d '' -t a <"/proc/$1/cmdline" 2>/dev/null || return 1
  for ((i = 0; i < ${#a[@]}; i++)); do
    t=${a[i]}
    [[ "${t##*/}" != kubectl ]] || kc=1
    [[ "${t}" != port-forward ]] || pf=1
    [[ "${t}" != "svc/$3" && "${t}" != "service/$3" ]] || sv=1
    [[ "${t}" != "$4" ]] || pm=1
    [[ "${t}" != "--kubeconfig=$5" ]] || km=1
    [[ "${t}" != --kubeconfig || "${a[i + 1]:-}" != "$5" ]] || km=1
    [[ "${t}" != "--namespace=$2" ]] || nsm=1
    [[ ("${t}" != -n && "${t}" != --namespace) || "${a[i + 1]:-}" != "$2" ]] || nsm=1
  done
  [[ "${kc}${pf}${sv}${nsm}${pm}${km}" == 111111 ]]
}

ui_url() { printf '%s://127.0.0.1:%s' "${scheme}" "${lport}"; }

ui_list() {
  data_script
  need_cmd ss
  local row state sign
  printf '%-13s %-24s %-34s %-24s %s\n' NAME URL PORT FOR 'SIGN IN'
  for row in "${UI_ROWS[@]}"; do
    ui_row "${row%%|*}"
    port_holder "${lport}"
    if [[ "${HELD}" == 0 ]]; then
      state=free
    elif same_forward "${HOLDER_PID}" "${ns}" "${svc}" "${lport}:${rport}" "$(orrery_state_dir)/kubeconfig"; then
      state="open: kubectl port-forward (pid ${HOLDER_PID})"
    else
      state="in use by ${HOLDER_NAME}${HOLDER_PID:+ (pid ${HOLDER_PID})}"
    fi
    sign=$(ui_signin "${name}")
    printf '%-13s %-24s %-34s %-24s %s\n' "${name}" "$(ui_url)" "${state}" "${purpose}$([[ "${default}" == yes ]] || printf ' (by name)')" "${sign:-none}"
  done
  printf 'make ui-open starts the default UIs; make ui-open UI="grafana prometheus" only those (docs/operations/uis.md).\n'
}

# --- open ------------------------------------------------------------------------------------------------------------------------
UI_WAIT_SECONDS=600 # how long a pod that is not running yet may take to be Ready
declare -A M_PID=() M_STATE=() M_DEADLINE=() M_NEXT=() M_UP=() M_RESTARTS=() M_NS=() M_SVC=() M_LPORT=() M_RPORT=() M_SCHEME=() M_LINE=() M_SEL=() M_WAITED=()
ui_order=()
tmp=''

# say_ok TEXT / say_fail TEXT: a ✓ or ✗ result line on stdout, counted for the result line.
say_ok() {
  _PASS=$((_PASS + 1))
  printf '%s%s%s %s\n' "${C_GRN}" "${G_OK}" "${C_OFF}" "$*"
}
say_fail() {
  _FAIL=$((_FAIL + 1))
  printf '%s%s %s%s\n' "${C_RED}" "${G_FAIL}" "$*" "${C_OFF}"
}

start_forward() {
  local n=$1
  local -a argv=("${KCW[@]}" -n "${M_NS[${n}]}" port-forward --address 127.0.0.1 "svc/${M_SVC[${n}]}" "${M_LPORT[${n}]}:${M_RPORT[${n}]}")
  ! is_on ORRERY_VERBOSE || _print_line "${G_READ}" "${argv[@]}" >&"${_VERBOSE_FD}"
  "${argv[@]}" >"${tmp}/${n}.log" 2>&1 </dev/null &
  M_PID[${n}]=$!
  M_STATE[${n}]=starting
}

stop_forward() {
  local pid=${M_PID[$1]:-}
  [[ -n "${pid}" ]] || return 0
  kill "${pid}" 2>/dev/null || :
  wait "${pid}" 2>/dev/null || :
  M_PID[$1]=''
}

# stop_all: the exit hook; ends the forwards this run started, by PID.
stop_all() {
  local n pids=()
  for n in ${ui_order[@]+"${ui_order[@]}"}; do
    [[ -z "${M_PID[${n}]:-}" ]] || {
      kill "${M_PID[${n}]}" 2>/dev/null || :
      pids+=("${M_PID[${n}]}")
    }
  done
  wait ${pids[@]+"${pids[@]}"} 2>/dev/null || :
}

last_output() { { tail -n 1 "${tmp}/$1.log" 2>/dev/null || :; } | redaction::stream; }

answers() {
  local n=$1 k=()
  [[ "${M_SCHEME[${n}]}" != https ]] || k=(-k)
  run_read curl -sS -o /dev/null --max-time 3 ${k[@]+"${k[@]}"} "${M_SCHEME[${n}]}://127.0.0.1:${M_LPORT[${n}]}" >/dev/null 2>&1
}

give_up() {
  say_fail "$1: $2"
  stop_forward "$1"
  M_STATE[$1]=failed
}

# is_pod_not_running TEXT: the port-forward's last output says the pod it needs is not running (kubectl: "unable to forward port because pod is not
# running. Current status=Pending"), or has no pod or endpoint at all.
is_pod_not_running() {
  case $1 in
    *"Current status="* | *"pod is not running"* | *"no endpoints available"* | *"does not have a running pod"*) return 0 ;;
  esac
  return 1
}

# begin_wait NAME: start the bounded wait for the Ready pod behind NAME's Service (kubectl wait on its selector, in the background like the forwards).
begin_wait() {
  local n=$1 sel
  # shellcheck disable=SC2016 # a Go template for kubectl, not a shell expansion
  sel=$(run_read "${KC[@]}" -n "${M_NS[${n}]}" get "svc/${M_SVC[${n}]}" -o go-template='{{range $k, $v := .spec.selector}}{{$k}}={{$v}},{{end}}' 2>/dev/null) || sel=''
  sel=${sel%,}
  if [[ -z "${sel}" ]]; then
    say_fail "${n}: the pod is not running and the Service ${M_SVC[${n}]} has no selector to wait on: kubectl -n ${M_NS[${n}]} get pods"
    M_STATE[${n}]=failed
    return 0
  fi
  M_SEL[${n}]=${sel}
  printf '%s %s: the pod is still starting; waiting up to %s min\n' "${G_WAIT}" "${n}" "$((UI_WAIT_SECONDS / 60))"
  local -a argv=("${KCW[@]}" -n "${M_NS[${n}]}" wait --for=condition=Ready pod -l "${sel}" "--field-selector=status.phase!=Failed,status.phase!=Succeeded" "--timeout=${UI_WAIT_SECONDS}s")
  ! is_on ORRERY_VERBOSE || _print_line "${G_READ}" "${argv[@]}" >&"${_VERBOSE_FD}"
  "${argv[@]}" >"${tmp}/${n}.wait.log" 2>&1 </dev/null &
  M_PID[${n}]=$!
  M_STATE[${n}]=waiting
}

# wait_failed NAME: the wait ended without a Ready pod: a ✗ naming the pod and the read-only command that shows why.
wait_failed() {
  local n=$1 pod
  pod=$(run_read "${KC[@]}" -n "${M_NS[${n}]}" get pods -l "${M_SEL[${n}]}" --field-selector=status.phase!=Failed,status.phase!=Succeeded -o name 2>/dev/null | head -n 1) || pod=''
  if [[ -n "${pod}" ]]; then
    say_fail "${n}: ${pod} was not Ready in $((UI_WAIT_SECONDS / 60)) min: kubectl -n ${M_NS[${n}]} describe ${pod}"
  else
    say_fail "${n}: no pod with ${M_SEL[${n}]} was Ready in $((UI_WAIT_SECONDS / 60)) min: kubectl -n ${M_NS[${n}]} get pods -l ${M_SEL[${n}]}"
  fi
  { tail -n 5 "${tmp}/${n}.wait.log" 2>/dev/null || :; } | redaction::stream | sed 's/^/    /'
  M_STATE[${n}]=failed
}

# died NAME: its kubectl ended: restart it after the backoff, or give up on the 4th stop in 60 s.
died() {
  local n=$1 t recent=() delays out
  read -r -a delays <<<"${ORRERY_UI_BACKOFF_SECONDS:-1 2 5}"
  wait "${M_PID[${n}]}" 2>/dev/null || :
  M_PID[${n}]=''
  # a wait that ended well and was followed by the same failure before the UI answered is a restart like any other (it bounds the cycle)
  if is_pod_not_running "$(last_output "${n}")" && [[ "${M_WAITED[${n}]:-0}" != 1 ]]; then
    begin_wait "${n}"
    return 0
  fi
  for t in ${M_RESTARTS[${n}]:-}; do
    [[ $((SECONDS - t)) -ge 60 ]] || recent+=("${t}")
  done
  if [[ ${#recent[@]} -ge 3 ]]; then
    out=$(last_output "${n}")
    say_fail "${n}: the port-forward keeps stopping (3 restarts in 60 s)${out:+; last output: ${out}}"
    M_STATE[${n}]=failed
    return 0
  fi
  alert "${n}: the port-forward stopped; restarting"
  recent+=("${SECONDS}")
  M_RESTARTS[${n}]="${recent[*]}"
  M_NEXT[${n}]=$((SECONDS + ${delays[${#recent[@]} - 1]:-5}))
  M_STATE[${n}]=backoff
}

ui_open() {
  local n kc row ready line sign any_active rc
  local -a names=() sel=("$@")
  # make ui-open UI="..." hands the names over in ORRERY_UI_NAMES; they are split on spaces only, never run
  [[ ${#sel[@]} -gt 0 || -z "${ORRERY_UI_NAMES:-}" ]] || read -r -a sel <<<"${ORRERY_UI_NAMES}"
  if [[ ${#sel[@]} -eq 0 ]]; then
    for row in "${UI_ROWS[@]}"; do
      ui_row "${row%%|*}"
      [[ "${default}" != yes ]] || names+=("${name}")
    done
  else
    for n in "${sel[@]}"; do
      ui_row "${n}" || die "unknown UI: ${n}; the names are: $(printf '%s ' "${UI_ROWS[@]%%|*}")" 2
    done
    names=("${sel[@]}")
  fi
  ready=${ORRERY_UI_READY_SECONDS:-20}
  [[ "${ready}" =~ ^[1-9][0-9]*$ ]] || usage_error "ORRERY_UI_READY_SECONDS must be a positive integer"
  need_cmd kubectl ss curl
  kc="$(orrery_state_dir)/kubeconfig"
  [[ -f "${kc}" ]] || die "${G_FAIL} the kubeconfig is missing ($(display_path "${kc}")): is the cluster up? (make status)" 2
  use_kubeconfig "${kc}"
  need_cluster "${kc}"
  run_banner "ui"
  tmp=$(make_private_dir)
  cleanup_add "${tmp}"
  exit_hook_add stop_all
  for n in "${names[@]}"; do
    ui_row "${n}"
    port_holder "${lport}"
    if [[ "${HELD}" == 1 ]]; then
      if same_forward "${HOLDER_PID}" "${ns}" "${svc}" "${lport}:${rport}" "$(orrery_state_dir)/kubeconfig"; then
        say_ok "${n} already open: $(ui_url)"
      else
        say_fail "${n}: port ${lport} is in use by ${HOLDER_NAME}${HOLDER_PID:+ (pid ${HOLDER_PID})}"
      fi
      continue
    fi
    ui_order+=("${n}")
    M_NS[${n}]=${ns} M_SVC[${n}]=${svc} M_LPORT[${n}]=${lport} M_RPORT[${n}]=${rport} M_SCHEME[${n}]=${scheme}
    sign=$(ui_signin "${n}")
    printf -v line '%-12s %-23s %s' "${n}" "$(ui_url)" "${purpose}${sign:+; ${sign}}"
    M_LINE[${n}]=${line}
    M_DEADLINE[${n}]=$((SECONDS + ready))
    M_UP[${n}]=0
    start_forward "${n}"
  done
  [[ ${#ui_order[@]} -eq 0 ]] || info "Ctrl-C stops the forwards this run started (and no others)"
  while :; do
    any_active=0
    for n in ${ui_order[@]+"${ui_order[@]}"}; do
      case ${M_STATE[${n}]} in
        failed) continue ;;
        waiting)
          any_active=1
          if ! kill -0 "${M_PID[${n}]}" 2>/dev/null; then
            rc=0
            wait "${M_PID[${n}]}" 2>/dev/null || rc=$?
            M_PID[${n}]=''
            if [[ "${rc}" -eq 0 ]]; then
              M_DEADLINE[${n}]=$((SECONDS + ready))
              M_WAITED[${n}]=1
              start_forward "${n}"
            else
              wait_failed "${n}"
            fi
          fi
          ;;
        backoff)
          any_active=1
          if [[ "${M_UP[${n}]}" == 0 && "${SECONDS}" -ge "${M_DEADLINE[${n}]}" ]]; then
            give_up "${n}" "never answered within ${ready} s"
          elif [[ "${SECONDS}" -ge "${M_NEXT[${n}]}" ]]; then
            start_forward "${n}"
          fi
          ;;
        *)
          any_active=1
          if ! kill -0 "${M_PID[${n}]}" 2>/dev/null; then
            died "${n}"
          elif [[ "${M_UP[${n}]}" == 0 ]]; then
            if answers "${n}"; then
              M_UP[${n}]=1 M_STATE[${n}]=up M_WAITED[${n}]=0
              say_ok "${M_LINE[${n}]}"
            elif [[ "${SECONDS}" -ge "${M_DEADLINE[${n}]}" ]]; then
              row=$(last_output "${n}")
              give_up "${n}" "never answered within ${ready} s${row:+; last output: ${row}}"
            fi
          fi
          ;;
      esac
    done
    [[ "${any_active}" == 1 ]] || break
    sleep 0.5
  done
  summary "nothing to keep running"
}

case "${cmd}" in
  list)
    [[ $# -eq 0 ]] || usage_error "list takes no arguments, got: $*"
    ui_list
    ;;
  open) ui_open "$@" ;;
  *) usage_error "unknown subcommand: ${cmd} (open or list)" ;;
esac
