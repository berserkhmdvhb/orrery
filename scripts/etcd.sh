#!/usr/bin/env bash
# Encrypted etcd snapshots, and recovery from one. A snapshot holds every Secret of the cluster: it exists in plaintext only under
# $XDG_RUNTIME_DIR (a per-user tmpfs) and is removed on every exit.
# Usage: scripts/etcd.sh [-q] snapshot
# Environment: ORRERY_BREAK_GLASS, ORRERY_NODE_TIMEOUT_SECONDS, ORRERY_NODE_POLL_SECONDS, XDG_RUNTIME_DIR
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 124 a wait ran out, 127 a tool is missing
# stdout: data: snapshot
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'EOS'
etcd.sh: take an encrypted etcd snapshot, or recover the cluster from one (a lab script: it declines to run in CI).

Usage: scripts/etcd.sh [-q] snapshot
       scripts/etcd.sh [-q] recover --snapshot-file FILE
       scripts/etcd.sh -h

snapshot       talosctl etcd snapshot of the first control plane (in nodes.json order) whose etcd answers, into a private directory under $XDG_RUNTIME_DIR, age-encrypted to the
               recipient of ~/.config/orrery/backup-age.key (make backup-keygen), written as
               ~/.local/state/orrery/<env>/etcd/<UTC yyyymmddThhmmssZ>.db.age (mode 600, through a temporary name and a rename, so a failure
               never leaves a half-written file). The plaintext is removed on every exit. It prints the path on stdout.
recover --snapshot-file FILE   FILE is a .db.age from snapshot (the old positional FILE works until 2027-01-15, with a ⚠). It refuses (✗, nothing changed) when FILE is missing, unreadable or not an age file,
               when the key is missing, or when XDG_RUNTIME_DIR is not a directory. It asks you to type yes, then, in this order:
                 1. decrypt FILE into $XDG_RUNTIME_DIR (only here is the key read);
                 2. talosctl reset --system-labels-to-wipe EPHEMERAL --graceful=false --reboot --wait=false on every control plane
                    of nodes.json: the etcd data goes, the machine config, the data disk (Longhorn) and any user disk stay;
                 3. wait until every control plane is back with its etcd service waiting to be bootstrapped;
                 4. talosctl bootstrap --recover-from=<the plaintext> on the first control plane, and on no other node;
                 5. wait until etcd has one member per control plane and answers on each, then until every Node is Ready;
                 6. remove the plaintext.
               The data is the snapshot's moment: what was created after it is gone.

Neither the snapshot's bytes nor the key are ever printed. Needs ~/.local/state/orrery/<env>/talosconfig and kubeconfig. DRY_RUN=1 prints the
commands that change something (the ▶ lines), runs none and does not wait.

Environment:
  ORRERY_BREAK_GLASS=etcd-recover  answer the confirmation of `recover` (ORRERY_YES=1 does not: it wipes etcd)
  ORRERY_NODE_TIMEOUT_SECONDS seconds each wait may take before it fails (default 900)
  ORRERY_NODE_POLL_SECONDS    seconds between polls (default 5)
  XDG_RUNTIME_DIR             the per-user tmpfs for the plaintext (required, a directory)
Examples:
  make etcd-snapshot
  make etcd-recover SNAPSHOT_FILE=~/.local/state/orrery/local/etcd/20261209T120000Z.db.age
EOS
  help_common
}
parse_args "$@"
set -- "${args[@]}"
sub="${1:-}"
case "${sub}" in
  snapshot) [[ $# -eq 1 ]] || usage_error "snapshot takes no argument" ;;
  recover)
    if [[ $# -eq 3 && "$2" == --snapshot-file ]]; then
      set -- recover "$3"
    else
      [[ $# -ge 2 ]] || usage_error "recover needs --snapshot-file FILE (with make: SNAPSHOT_FILE=FILE)"
      [[ $# -eq 2 && "$2" != -* ]] || usage_error "recover takes --snapshot-file FILE"
      renamed_warn "recover FILE" "recover --snapshot-file FILE"
    fi
    ;;
  '') usage_error "a subcommand is required" ;;
  *) usage_error "unknown subcommand: $1" ;;
esac
file="$(expand_home "${2:-}")"
if [[ "${sub}" == snapshot ]]; then need_lab cluster; else need_lab; fi
[[ "${sub}" != recover ]] || run_log_start etcd-recover

state_dir=$(orrery_state_dir)
readonly BACKUP_KEY_FILE="${HOME}/.config/orrery/backup-age.key"
outdir="${state_dir}/etcd"
use_kubeconfig "${state_dir}/kubeconfig"
readonly -a TALOSCTL=(talosctl --talosconfig "${state_dir}/talosconfig")
timeout="${ORRERY_NODE_TIMEOUT_SECONDS:-900}"
poll="${ORRERY_NODE_POLL_SECONDS:-5}"

# decline TEXT: one ✗ line, the result line, exit 1: nothing has changed yet.
decline() {
  fail "$1"
  summary
}
# wait_for DESCRIPTION CMD...: poll CMD until it succeeds, for at most ORRERY_NODE_TIMEOUT_SECONDS seconds.
wait_for() {
  local what="$1" deadline=$((SECONDS + timeout))
  shift
  dry && return 0
  until "$@"; do
    [[ "${SECONDS}" -lt "${deadline}" ]] || die "timed out after ${timeout}s waiting until ${what}" 124
    sleep "${poll}"
  done
  ok "${what}"
}

# The plaintext: a private directory or file under $XDG_RUNTIME_DIR, removed on every exit, INT, TERM and HUP (the exit hook below). The temporary
# name of the encrypted file is removed the same way, so a failure leaves no half-written .db.age.
plaintext_path="" part_file=""
remove_plaintext() { rm -rf -- "${plaintext_path:-}" "${part_file:-}"; }
exit_hook_add remove_plaintext

run_banner "etcd ${sub}"
[[ "${sub}" != recover ]] || env_lock etcd-recover
banner "etcd ${sub}" "${file}"
[[ -f "${BACKUP_KEY_FILE}" ]] || decline "${BACKUP_KEY_FILE} is missing: run make backup-keygen"
need_secret_file "${BACKUP_KEY_FILE}"
[[ -n "${XDG_RUNTIME_DIR:-}" && -d "${XDG_RUNTIME_DIR}" ]] || decline "XDG_RUNTIME_DIR is unset or not a directory: a snapshot is plaintext, and it never goes anywhere but a per-user tmpfs"
need_cmd talosctl age age-keygen yq

# The control planes of nodes.json, in file order, and their addresses from the address plan.
mapfile -t cps < <(yq -r 'to_entries[] | select(.value.role == "controlplane") | .key' "${NODES_FILE}")
[[ ${#cps[@]} -gt 0 ]] || decline "${NODES_FILE} has no control plane"
ips=()
for n in "${cps[@]}"; do
  ip=$(N="${n}" yq -r '.[] | select(.name == strenv(N)) | .ip' "${HOSTS_FILE}")
  [[ -n "${ip}" ]] || decline "${n} is not in ${HOSTS_FILE}"
  ips+=("${ip}")
done
first="${ips[0]}"

if [[ "${sub}" == snapshot ]]; then
  # The first control plane, in nodes.json order, whose etcd answers (one node down does not block a snapshot).
  src="" src_ip=""
  for i in "${!ips[@]}"; do
    ep=$(talos_endpoint "${ips[i]}")
    if run_read "${TALOSCTL[@]}" --nodes "${ips[i]}" --endpoints "${ep}" etcd status >/dev/null 2>&1; then
      src="${cps[i]}" src_ip="${ips[i]}"
      break
    fi
  done
  [[ -n "${src}" ]] || decline "no control plane answers etcd status (${cps[*]}): nothing was written"
  ok "etcd answers on ${src}: the snapshot comes from it"
  # The recipient is derived from the key; it is not printed.
  recipient=$(age-keygen -y "${BACKUP_KEY_FILE}")
  out="${outdir}/$(date -u +%Y%m%dT%H%M%SZ).db.age"
  (umask 077 && mkdir -p "${outdir}")
  plaintext_path=$(mktemp -d "${XDG_RUNTIME_DIR}/orrery-etcd.XXXXXX")
  part_file=$(mktemp "${outdir}/.snapshot.XXXXXX")
  step "snapshot of ${src}"
  ep=$(talos_endpoint "${src_ip}")
  run "${TALOSCTL[@]}" --nodes "${src_ip}" --endpoints "${ep}" etcd snapshot "${plaintext_path}/snapshot.db"
  dry && summary "dry run: nothing was written"
  step "encrypt"
  age -r "${recipient}" -o "${part_file}" "${plaintext_path}/snapshot.db"
  chmod 600 "${part_file}"
  mv -- "${part_file}" "${out}"
  part_file=""
  remove_plaintext
  plaintext_path=""
  ok "snapshot encrypted (mode 600), the plaintext removed"
  printf '%s\n' "${out}"
  summary "etcd snapshot written"
  exit 0
fi

# --- recover ---------------------------------------------------------------------------------------------------------------
[[ -f "${file}" ]] || decline "${file} is not a file"
[[ -r "${file}" ]] || decline "${file} is not readable"
[[ "$(head -c 21 "${file}" | tr -d '\0')" == "age-encryption.org/v1" ]] || decline "${file} is not an age file (it does not start with the age header): recover takes a .db.age from make etcd-snapshot"
total=$(yq -r 'length' "${NODES_FILE}")

info "This wipes etcd on ${cps[*]} and restores it from ${file}: whatever was created in the cluster after the snapshot is lost."
confirm_break_glass etcd-recover # ORRERY_YES=1 does not answer it

plaintext_path=$(mktemp "${XDG_RUNTIME_DIR}/orrery-etcd.XXXXXX")
step "decrypt into the runtime directory"
run age -d -i "${BACKUP_KEY_FILE}" -o "${plaintext_path}" "${file}"

step "reset EPHEMERAL (etcd's data) on every control plane; the data disk and the machine config stay"
for ip in "${ips[@]}"; do
  ep=$(talos_endpoint "${ip}")
  run "${TALOSCTL[@]}" --nodes "${ip}" --endpoints "${ep}" reset --system-labels-to-wipe EPHEMERAL --graceful=false --reboot --wait=false
done

# etcd_waiting IP: the node answers and its etcd service waits to be bootstrapped.
etcd_waiting() {
  local s ep
  ep=$(talos_endpoint "$1")
  s=$(retry --attempts 1 --timeout 30 -- run_read "${TALOSCTL[@]}" --nodes "$1" --endpoints "${ep}" service etcd) || return 1
  grep -qE 'STATE[: ]+(Preparing|Waiting)' <<<"${s}"
}
for i in "${!ips[@]}"; do
  wait_for "${cps[i]} is back and its etcd waits to be bootstrapped" etcd_waiting "${ips[i]}"
done

step "bootstrap etcd from the snapshot on ${cps[0]}, and on no other node"
ep=$(talos_endpoint "${first}")
run "${TALOSCTL[@]}" --nodes "${first}" --endpoints "${ep}" bootstrap --recover-from "${plaintext_path}"

# etcd_healthy: every control plane is a member exactly once, no member is a learner (Talos adds a joining member as a learner, then
# promotes it), and each control plane answers. Columns of `etcd members`: NODE ID HOSTNAME PEER URLS CLIENT URLS LEARNER; the URLs hold no
# spaces, so the hostname is field 3 and the learner flag the last field of each row after the header.
etcd_healthy() {
  local m ip rows n ep
  ep=$(talos_endpoint "${first}")
  rows=$(retry --attempts 1 --timeout 30 -- run_read "${TALOSCTL[@]}" --nodes "${first}" --endpoints "${ep}" etcd members | awk 'NR > 1 && NF {print $3, $NF}') || return 1
  [[ "$(wc -l <<<"${rows}")" -eq "${#cps[@]}" ]] || return 1
  for m in "${cps[@]}"; do
    n=$(grep -cx "${m} false" <<<"${rows}" || true)
    [[ "${n}" -eq 1 ]] || return 1
  done
  for ip in "${ips[@]}"; do
    ep=$(talos_endpoint "${ip}")
    retry --attempts 1 --timeout 30 -- run_read "${TALOSCTL[@]}" --nodes "${ip}" --endpoints "${ep}" etcd status >/dev/null 2>&1 || return 1
  done
}
# nodes_ready: every Node of nodes.json reports Ready.
nodes_ready() {
  local r
  r=$(retry --attempts 1 --timeout 30 -- run_read "${KC[@]}" get nodes -o jsonpath='{range .items[*]}{range .status.conditions[?(@.type=="Ready")]}{.status}{"\n"}{end}{end}') || return 1
  [[ "$(grep -cx True <<<"${r}" || true)" -eq "${total}" ]]
}
wait_for "etcd has ${#ips[@]} members, none a learner, and every one answers" etcd_healthy
wait_for "every one of the ${total} Nodes is Ready" nodes_ready

remove_plaintext
plaintext_path=""
ok "the plaintext is removed"
summary "etcd is recovered from ${file}; check that every Application is Synced and Healthy (make gitops-status)"
