#!/usr/bin/env bash
# A database write loop: five inserts a second from a Pod in `app`, a line per second, a result line, and a check that no acknowledged
# write was lost. It measures what a database client sees while a node dies, as probe.sh does for an HTTP client.
# It never reads the database Secret: the Pod does, through secretKeyRef. Stdout is the data (the per-second lines and the result).
# Usage: scripts/writer.sh run --duration-seconds N [--avoid-nodes NODE,NODE]
# Environment: ORRERY_WRITER_GRACE_SECONDS
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 124 a wait ran out, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'EOS'
writer.sh: insert numbered rows into the app database from a Pod and show which fail (a lab script: it needs the cluster).

Usage: scripts/writer.sh run --duration-seconds N [--avoid-nodes NODE,NODE]
       scripts/writer.sh check --acks-file FILE
       scripts/writer.sh -h

  run          start the Pod writer-<run id> in namespace app (label orrery.io/db-client=true, the Cluster app-db's own image (its imageName);
               PGUSER and PGPASSWORD come by secretKeyRef from the Cluster app-db's bootstrap Secret, PGHOST is its -rw Service)
               and follow its log for N seconds (--duration-seconds, 1 to 3600). A Pod that is not Running in 60 s, or whose container waits with an
               error reason, ends the run with its phase, the reason, the message and its last 3 events.
               The Pod starts one insert every 200 ms (the next at once after a slow one), one psql process each, and logs
               `ack N <unix time>` once psql has returned success after the commit, or `fail N <unix time>`.
               One line per second of the log's clock:
                 ✓ 22:13:20 5/5
                 ✗ 22:13:21 2/5
               then the result line: acknowledged, failed, and the longest run of failed seconds with its start. Exit 1 on any failed
               insert or short second. The Pod is deleted when the run ends, and on INT and TERM.
               The acknowledged numbers are saved, the run id on the first line, to
               ~/.local/state/orrery/<env>/drills/writer-<run id>.acks (mode 600); its path is the last line.
               --avoid-nodes A,B (comma separated) keeps the Pod off those nodes (required nodeAffinity, hostname NotIn): the node a drill
               powers off must not hold the writer. The node it landed on is reported once it runs.
               If the log stream ends before the window does (an API outage), it is resumed with --since-time every 2 s, up to
               30 s after the window; lines already seen are skipped. ORRERY_WRITER_GRACE_SECONDS (default 30) is that extra time in seconds.
  check        read the run id and the numbers from the --acks-file FILE, count how many are missing from the table writer_drill
               (a read-only query on the primary, through kubectl exec), and name the first 10. Exit 0 when none is missing, else 1.
The old forms work until 2027-01-15, with a ⚠: the positional SECONDS, --avoid NODE (repeatable), the subcommand verify and the positional FILE.

Needs ~/.local/state/orrery/<env>/kubeconfig. DRY_RUN=1 prints the commands that change something (the ▶ lines).
Environment:
  ORRERY_WRITER_GRACE_SECONDS  seconds after the window that late lines are still read (default 30)
Examples:
  make writer-run DURATION_SECONDS=300
  make writer-run DURATION_SECONDS=300 AVOID_NODES=node-a,node-b
  make writer-check ACKS_FILE=~/.local/state/orrery/local/drills/writer-20261210t101500z-ab12.acks
EOS
  help_common
}
parse_args "$@"
set -- "${args[@]}"
sub="${1:-}"
# check_needs_file: check without a file: the option, the make variable and the newest acks file of this environment (a glob and ls -t, never find).
check_needs_file() {
  local dir newest
  dir="$(orrery_state_dir)/drills"
  # shellcheck disable=SC2012 # a glob of names this script wrote; ls -t sorts them by time
  newest=$(ls -t -- "${dir}"/writer-*.acks 2>/dev/null | head -n 1) || newest=''
  if [[ -n "${newest}" ]]; then newest="the newest is $(display_path "${newest}")"; else newest="none yet in $(display_path "${dir}")"; fi
  usage_error "check needs --acks-file FILE (with make: ACKS_FILE=FILE); ${newest}"
}
# add_avoid NAME: one node name to keep the Pod off (a DNS-1123 name).
avoid=()
add_avoid() {
  [[ ${#1} -le 253 && "$1" =~ ^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$ ]] || usage_error "--avoid-nodes: ${1:-(empty)} is not a DNS-1123 node name"
  avoid+=("$1")
}
case "${sub}" in
  run)
    shift
    secs='' list=() node=''
    if [[ $# -ge 1 && "$1" != -* ]]; then
      renamed_warn "run SECONDS" "run --duration-seconds SECONDS"
      secs=$1
      shift
    fi
    while [[ $# -gt 0 ]]; do
      [[ $# -ge 2 ]] || usage_error "unexpected argument: $1 (the options are --duration-seconds N and --avoid-nodes A,B, each with a value)"
      case $1 in
        --duration-seconds) secs=$2 ;;
        --avoid-nodes)
          [[ -n "$2" ]] || usage_error "--avoid-nodes needs node names, comma separated"
          IFS=, read -r -a list <<<"$2"
          for node in ${list[@]+"${list[@]}"}; do add_avoid "${node}"; done
          ;;
        --avoid)
          renamed_warn --avoid --avoid-nodes
          add_avoid "$2"
          ;;
        *) usage_error "unexpected argument: $1 (the options are --duration-seconds N and --avoid-nodes A,B)" ;;
      esac
      shift 2
    done
    [[ -n "${secs}" ]] || usage_error "run needs --duration-seconds N (with make: DURATION_SECONDS=N)"
    [[ "${secs}" =~ ^[1-9][0-9]{0,3}$ && "${secs}" -le 3600 ]] || usage_error "--duration-seconds must be a positive integer, at most 3600"
    ;;
  check | verify)
    [[ "${sub}" != verify ]] || renamed_warn verify check
    if [[ $# -eq 3 && "$2" == --acks-file ]]; then
      file=$3
    else
      [[ $# -ge 2 ]] || check_needs_file
      [[ $# -eq 2 && "$2" != -* ]] || usage_error "check needs --acks-file FILE (with make: ACKS_FILE=FILE)"
      renamed_warn "verify FILE" "check --acks-file FILE"
      file=$2
    fi
    [[ -n "${file}" ]] || check_needs_file
    file=$(expand_home "${file}")
    sub=check
    ;;
  '') usage_error "a subcommand is required: run --duration-seconds N, or check --acks-file FILE" ;;
  *) usage_error "unknown subcommand: ${sub}" ;;
esac
need_cmd kubectl
need_lab cluster
state_dir=$(orrery_state_dir)
readonly KUBECONFIG_FILE="${state_dir}/kubeconfig"
use_kubeconfig "${KUBECONFIG_FILE}"
# Every tool this script starts uses the orrery cluster, whatever the caller's environment holds.
export KUBECONFIG="${KUBECONFIG_FILE}"
ns=app

# cluster_conf: the bootstrap Secret's name, the database and the image of the Cluster app-db (dry: placeholders, nothing is read).
bootstrap_secret='' database='' image=''
cluster_conf() {
  local out=''
  if dry; then
    bootstrap_secret=bootstrap-secret database=app image=cluster-image
    return 0
  fi
  out="$(run_read "${KC[@]}" get cluster.postgresql.cnpg.io app-db -n "${ns}" \
    -o jsonpath='{.spec.bootstrap.initdb.secret.name}|{.spec.bootstrap.initdb.database}|{.spec.imageName}' 2>/dev/null)" || out=''
  IFS='|' read -r bootstrap_secret database image <<<"${out}" || true
  database=${database:-app} # CloudNativePG's default database
  [[ "${bootstrap_secret}" =~ ^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$ && "${database}" =~ ^[A-Za-z0-9_]+$ && "${image}" =~ ^[a-z0-9][a-zA-Z0-9./_:@-]*$ ]] ||
    die "cannot read the Cluster app-db's bootstrap secret"
}

if [[ "${sub}" == check ]]; then
  need_cmd sort comm
  [[ -f "${file}" ]] || die "${file} is missing"
  need_file "${KUBECONFIG_FILE}"
  mapfile -t lines <"${file}"
  run_id=${lines[0]:-}
  [[ "${run_id}" =~ ^[0-9]{8}t[0-9]{6}z-[0-9a-f]{4}$ ]] || die "${file} is not a writer acks file: its first line is not a run id" 2
  acked=("${lines[@]:1}")
  ((${#acked[@]} > 0)) || die "${file} holds no acknowledged numbers" 2
  for n in "${acked[@]}"; do
    [[ "${n}" =~ ^[0-9]+$ ]] || die "${file} is not a writer acks file: a line is not a number" 2
  done
  need_cluster "${KUBECONFIG_FILE}"
  cluster_conf
  dir="$(make_private_dir)"
  cleanup_add "${dir}"
  # Read-only: the numbers the table holds for this run, read on the primary through its local socket (the postgres user, no password).
  # The comparison is done here, so the query stays one fixed line. (kubectl-cnpg psql is not used: it runs a plain kubectl.)
  primary="$(run_read "${KC[@]}" get cluster.postgresql.cnpg.io app-db -n "${ns}" -o jsonpath='{.status.currentPrimary}')"
  [[ "${primary}" =~ ^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$ ]] || die "${G_FAIL} cannot read the primary of the Cluster app-db"
  present="$(run_read "${KCW[@]}" exec -n "${ns}" "${primary}" -c postgres -- psql -d "${database}" -qAt \
    -c "select n from writer_drill where run = '${run_id}'")"
  printf '%s\n' "${acked[@]}" | LC_ALL=C sort -u >"${dir}/acked"
  { [[ -z "${present}" ]] || printf '%s\n' "${present}"; } | LC_ALL=C sort -u >"${dir}/present"
  mapfile -t missing < <(LC_ALL=C comm -23 "${dir}/acked" "${dir}/present" | sort -n)
  total=$(wc -l <"${dir}/acked")
  _SUMMARIZED=1
  if ((${#missing[@]} == 0)); then
    printf '%s all %s acknowledged writes are in the table\n' "${G_OK}" "${total}"
    exit 0
  fi
  more=''
  ((${#missing[@]} <= 10)) || more=' ...'
  printf '%s %s of %s acknowledged writes are missing: %s%s\n' "${G_FAIL}" "${#missing[@]}" "${total}" "${missing[*]:0:10}" "${more}"
  exit 1
fi

grace=${ORRERY_WRITER_GRACE_SECONDS:-30}
need_cmd timeout date od jq
need_file "${KUBECONFIG_FILE}"
dry || need_cluster "${KUBECONFIG_FILE}"
run_id="$(date -u +%Y%m%dt%H%M%Sz)-$(od -An -N2 -tx1 /dev/urandom | tr -d ' \n')"
pod="writer-${run_id}"
acks="${state_dir}/drills/writer-${run_id}.acks"
# The image is the database's own (the Cluster's imageName: Debian, GNU coreutils, psql), read by cluster_conf; app-images allows it for `app`.
# (The allowlisted `postgres` image has a busybox date with no milliseconds.)

# What the Pod runs (POSIX sh). One psql process per insert, so a broken connection never hides a lost write; `ack` is printed only
# after psql returned success. PGCONNECT_TIMEOUT=1 (libpq treats less than 2 as 2), statement_timeout 1 s on the server, and `timeout`
# bounds a psql whose server went away mid-insert. The loop is open: each attempt is started in the background at its scheduled time,
# whether or not the earlier ones are done (a closed loop would slow down in an outage and hide it); at most about 13 run at once. Each
# line is stamped with the attempt's scheduled start, so a healthy second always holds 5 attempts; the create table is retried for 30 s, each failure logged. Its output is discarded: only ack and fail lines reach the log, never the password.
read -r -d '' loop <<'EOS' || true
case "$(date +%3N)" in [0-9][0-9][0-9]) ;; *) echo "error clock"; exit 3 ;; esac
ms() { date +%s%3N; }
fmt() { printf '%d.%03d' $(($1 / 1000)) $(($1 % 1000)); }
q() { PGOPTIONS='-c statement_timeout=1000' timeout -k 1 1.5 psql -X -q -c "$1" >/dev/null 2>&1; }
# attempt N START: one insert; its line carries the scheduled start. A short single echo is one atomic write on the pipe.
attempt() { if q "insert into writer_drill (run, n) values ('$RUN', $1)"; then echo "ack $1 $(fmt "$2")"; else echo "fail $1 $(fmt "$2")"; fi; }
end=$(($(date +%s) + 30))
until err=$(timeout -k 1 5 psql -X -q -c 'create table if not exists writer_drill (run text not null, n bigint not null, at timestamptz not null default now(), primary key (run, n))' 2>&1 >/dev/null); do
  echo "setup-fail $(printf '%s\n' "$err" | head -n 1 | sed 's/password=.*//' | cut -c1-200)"
  [ "$(date +%s)" -lt "$end" ] || { echo "error setup"; exit 4; }
  sleep 1
done
trap 'stop=1' TERM INT
n=0
next=$(ms)
while [ -z "$stop" ]; do
  n=$((n + 1))
  attempt "$n" "$next" &
  next=$((next + 200))
  cur=$(ms)
  if [ "$next" -gt "$cur" ]; then sleep "$(printf '0.%03d' $((next - cur)))"; elif [ $((cur - next)) -gt 1000 ]; then next=$cur; fi
done
wait
EOS

affinity=''
if ((${#avoid[@]} > 0)); then
  affinity="  affinity:
    nodeAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
        nodeSelectorTerms:
          - matchExpressions:
              - key: kubernetes.io/hostname
                operator: NotIn
                values: [$(
    IFS=,
    printf '%s' "${avoid[*]}"
  )]
"
fi
body="          ${loop//$'\n'/$'\n          '}" # the loop, indented under `args: - |`
manifest() {
  cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${pod}
  namespace: ${ns}
  labels:
    orrery.io/db-client: "true"
spec:
  restartPolicy: Never
${affinity}  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: writer
      image: ${image}
      command: [sh, -c]
      args:
        - |
${body}
      env:
        - name: RUN
          value: "${run_id}"
        - name: HOME
          value: /tmp
        - {name: PGHOST, value: app-db-rw}
        - {name: PGPORT, value: "5432"}
        - {name: PGDATABASE, value: ${database}}
        - name: PGUSER
          valueFrom:
            secretKeyRef:
              name: ${bootstrap_secret}
              key: username
        - name: PGPASSWORD
          valueFrom:
            secretKeyRef:
              name: ${bootstrap_secret}
              key: password
        - {name: PGSSLMODE, value: require}
        - {name: PGCONNECT_TIMEOUT, value: "1"}
      securityContext:
        runAsUser: 999
        runAsGroup: 999
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: [ALL]
      resources:
        requests: {cpu: 10m, memory: 64Mi}
        limits: {cpu: 500m, memory: 192Mi}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - name: tmp
      emptyDir: {sizeLimit: 16Mi}
EOF
}

started=0
# shellcheck disable=SC2329 # called by the exit hook below
pod_delete() {
  [[ "${started}" == 1 ]] || return 0
  started=0
  run "${KC[@]}" delete pod "${pod}" -n "${ns}" --ignore-not-found --wait=false || true
}
exit_hook_add pod_delete

cluster_conf
run_banner "writer"
banner "writer" "run ${run_id}, ${secs} s"
started=1
run "${KC[@]}" apply -f - <<<"$(manifest)"
if dry; then
  started=0
  summary "dry run: nothing started"
  exit 0
fi
step "wait for ${pod} to run (60 s)"
pod_json='{}'
# pod_failed PHASE REASON: why the Pod did not start (its waiting message and last 3 events), then exit 1; the trap deletes the Pod.
pod_failed() {
  local msg ev
  msg="$(jq -r '.status.containerStatuses[0].state.waiting.message // ""' <<<"${pod_json}" | tr '\n' ' ')"
  ev="$(run_read "${KC[@]}" get events -n "${ns}" --field-selector "involvedObject.name=${pod}" -o json 2>/dev/null |
    jq -r '.items | sort_by(.lastTimestamp // .eventTime // "") | .[-3:][] | "  \(.reason): \(.message)"')" || ev=''
  err "${G_FAIL} ${pod} did not start: phase ${1:-unknown}, ${2:-no waiting reason}${msg:+: ${msg}}"
  [[ -z "${ev}" ]] || printf 'last events:\n%s\n' "${ev}" >&2
  _SUMMARIZED=1
  exit 1
}
wait_deadline=$((EPOCHSECONDS + 60))
while :; do
  pod_json="$(run_read "${KC[@]}" get pod "${pod}" -n "${ns}" -o json 2>/dev/null)" || pod_json='{}'
  IFS=$'\t' read -r phase reason <<<"$(jq -r '[.status.phase // "", (.status.containerStatuses[0].state.waiting.reason // "")] | @tsv' <<<"${pod_json}")"
  case "${reason:-}" in '' | ContainerCreating | PodInitializing) ;; *) pod_failed "${phase}" "${reason}" ;; esac
  case "${phase}" in
    Running) break ;;
    Failed | Succeeded) pod_failed "${phase}" "" ;;
  esac
  ((EPOCHSECONDS < wait_deadline)) || pod_failed "${phase}" ""
  sleep 2
done
node="$(jq -r '.spec.nodeName // "an unknown node"' <<<"${pod_json}")"
info "the writer runs on ${node}"

mkdir -p "${state_dir}/drills"
(umask 077 && printf '%s\n' "${run_id}" >"${acks}")
chmod 600 "${acks}"
info "following ${pod} for ${secs} s; the acknowledged numbers go to ${acks}"

total_ack=0 total_fail=0 cur='' t0='' latest=0 maxs='' bad=0 run_len=0 longest=0 run_start='' longest_start=''
declare -A acks_in=() seen_n=() seen_setup=()
# emit_second: the line of second ${cur}, and the failed-run tally.
emit_second() {
  local stamp a=${acks_in[${cur}]:-0}
  printf -v stamp '%(%H:%M:%S)T' "${cur}"
  if ((a >= 5)); then
    printf '%s %s 5/5\n' "${G_OK}" "${stamp}"
    run_len=0
  else
    printf '%s %s %s/5\n' "${G_FAIL}" "${stamp}" "${a}"
    bad=1
    ((run_len > 0)) || run_start=${stamp}
    run_len=$((run_len + 1))
    if ((run_len > longest)); then
      longest=${run_len}
      longest_start=${run_start}
    fi
  fi
}

# The loop is open, so lines arrive out of order (an attempt that fails after 1.5 s is logged after later ones): each line is counted
# in the second of its own stamp, and second S is printed once a line of S+3 has arrived (no attempt takes that long), or at the end.
# The first line opens the window; a first second that starts late holds fewer than 5 attempts, so the window then starts at the
# next one (the schedule is 200 ms apart, so attempt N of a start is known from any line). A line of t0+SECONDS+3 closes it. Anything
# else in the log is ignored, never printed. A stream that ends before then (the API server moved) is resumed from 3 s before the
# latest stamp, every 2 s until the deadline; numbers already seen are skipped.
last_setup='' reconnects=0 window_closed=0 since=''
deadline=$((EPOCHSECONDS + secs + grace))
while ((window_closed == 0 && EPOCHSECONDS < deadline)); do
  logs_args=(-f "${pod}" -n "${ns}")
  if ((reconnects > 0)); then
    printf -v stamp '%(%H:%M:%S)T' "${EPOCHSECONDS}"
    warn "log stream reconnected at ${stamp}"
  fi
  [[ -z "${since}" ]] || logs_args+=("--since-time=${since}")
  while read -r kind n ts; do
    if [[ "${kind}" == error && "${n}" == clock ]]; then die "${G_FAIL} the writer image's date has no milliseconds"; fi
    if [[ "${kind}" == setup-fail ]]; then
      last_setup="${n} ${ts}"
      [[ -n "${seen_setup[${last_setup}]:-}" ]] || warn "setup-fail: ${last_setup}"
      seen_setup[${last_setup}]=1
      continue
    fi
    [[ "${kind}" =~ ^(ack|fail)$ && "${n}" =~ ^[0-9]+$ && "${ts}" =~ ^[0-9]+\.[0-9]{3}$ ]] || continue
    [[ -z "${seen_n[${n}]:-}" ]] || continue
    s=${ts%.*}
    if [[ -z "${t0}" ]]; then
      first=$((10#${s} * 1000 + 10#${ts#*.} - (n - 1) * 200)) # the stamp of attempt 1
      t0=$((first / 1000))
      ((first % 1000 < 200)) || t0=$((t0 + 1))
      cur=${t0}
    fi
    ((s <= latest)) || latest=${s}
    if ((s >= t0 + secs)); then
      if ((latest >= t0 + secs + 3)); then
        window_closed=1
        break
      fi
      continue
    fi
    seen_n[${n}]=1
    if [[ "${kind}" == ack ]]; then
      total_ack=$((total_ack + 1))
      printf '%s\n' "${n}" >>"${acks}"
      ((s < t0)) || acks_in[${s}]=$((${acks_in[${s}]:-0} + 1))
    else
      total_fail=$((total_fail + 1))
    fi
    ((s < t0)) || [[ -n "${maxs}" && "${maxs}" -ge "${s}" ]] || maxs=${s}
    while ((cur + 3 <= latest && cur < t0 + secs)); do
      emit_second
      cur=$((cur + 1))
    done
  done < <(run_read timeout $((deadline - EPOCHSECONDS > 1 ? deadline - EPOCHSECONDS : 1)) "${KCW[@]}" logs "${logs_args[@]}" 2>/dev/null || true)
  ((window_closed == 0)) || break
  [[ "${latest}" == 0 ]] || TZ=UTC printf -v since '%(%Y-%m-%dT%H:%M:%SZ)T' "$((latest - 3))"
  ((EPOCHSECONDS + 2 < deadline)) || break
  sleep 2
  reconnects=$((reconnects + 1))
done
[[ -n "${maxs}" ]] || die "${G_FAIL} the log of ${pod} held no ack or fail line${last_setup:+; the last setup-fail: ${last_setup}}"
while ((cur <= maxs)); do
  emit_second
  cur=$((cur + 1))
done
((maxs - t0 + 1 >= secs)) || warn "the log ended after $((maxs - t0 + 1)) s of ${secs}"

_SUMMARIZED=1
if ((total_fail > 0 || bad == 1)); then
  printf '%s %s acknowledged, %s failed; longest failed run %s s from %s\n' "${G_FAIL}" "${total_ack}" "${total_fail}" "${longest}" "${longest_start:-none}"
  rc=1
else
  printf '%s %s acknowledged, 0 failed; longest failed run 0 s\n' "${G_OK}" "${total_ack}"
  rc=0
fi
printf 'acknowledged numbers: %s\n' "${acks}"
exit "${rc}"
