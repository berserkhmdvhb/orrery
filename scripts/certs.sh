#!/usr/bin/env bash
# The cluster's certificates: their dates, the encrypted secrets bundle (the CAs), a CA rotation, and a new talosconfig from the bundle.
# The bundle exists in plaintext only under $XDG_RUNTIME_DIR (a per-user tmpfs) and is removed on every exit.
# Usage: scripts/certs.sh [-q] check [--min-days N]
# Environment: CERT_MIN_DAYS, ORRERY_CERT_TIMEOUT_SECONDS, ORRERY_CERT_RESTART_POLL_SECONDS, XDG_RUNTIME_DIR, ORRERY_BREAK_GLASS
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 124 a wait ran out, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
use_lib post
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  cat <<'EOS'
certs.sh: certificate dates, the encrypted Talos secrets bundle, CA rotation, and a lost talosconfig (a lab script: it declines to run in CI).

Usage: scripts/certs.sh [-q] check [--min-days N]
       scripts/certs.sh [-q] bundle
       scripts/certs.sh [-q] check-bundle
       scripts/certs.sh [-q] import
       scripts/certs.sh [-q] rotate
       scripts/certs.sh [-q] restart [--since TIME]
       scripts/certs.sh [-q] regain
       scripts/certs.sh -h

check    read-only. One line per certificate: its subject, its issue date and time, its expiry date and the days left (✓), or ✗ when fewer than N days (--min-days N, default 30) are left, and exit 1 if any is ✗. The Talos CA and client certificate (the talosconfig's current context), the
         Kubernetes CA and client certificate (the kubeconfig), and the API server's serving certificate (openssl s_client to the
         kubeconfig's server). A key field is never read; no certificate's body is printed.
bundle   write ~/.config/orrery/<env>/talos-secrets.yaml.age (mode 600) from the machine config of the first control plane that answers
         (talosctl get machineconfig v1alpha1 -o yaml, its .spec, then talosctl gen secrets --from-controlplane-config; it is checked for
         14 non-empty fields and for a certs.os.crt equal to the talosconfig's CA before anything is written), age-encrypted to the recipient
         of ~/.config/orrery/backup-age.key (make backup-keygen). A bundle already there is kept as <bundle>.prev. Never
         read from the tofu state. make cluster-up runs it. Each environment has its own bundle: one never writes the other's.
check-bundle  read-only, no live call. Decrypts this environment's bundle under $XDG_RUNTIME_DIR and compares its certs.os.crt with the CA of
         this environment's talosconfig: ✓ when they are the same, else ✗ (exit 1); also ✗ naming a missing bundle, talosconfig or key.
         Prints no key or certificate; the plaintext is removed on every exit. make talos-secrets-check.
import   put the bundle into the talos root's state: copy the state file to talos.tfstate.pre-import, decrypt the bundle, then
         tofu state rm and tofu import of talos_machine_secrets.this. Break-glass: asks to confirm (ORRERY_BREAK_GLASS=talos-secrets-import). If the import fails after the state rm, the state
         has no machine secrets: do not plan or apply the talos root; run it again, or restore talos.tfstate.pre-import.
rotate   talosctl rotate-ca for the Talos and Kubernetes CAs on every control plane: checks the key, the runtime directory, the state file and
         that the talosconfig answers, keeps talosconfig.pre-rotate and kubeconfig.pre-rotate (mode 600), rotates (its output holds CA keys:
         it goes to a private file, and only a ✓, or on failure its last lines without keys, certificates or base64, are shown), installs the
         new talosconfig and fetches the kubeconfig again. Then restart (below), bundle and import, and a tofu plan of the talos root saved
         in $XDG_RUNTIME_DIR. A gate reads that plan (addresses and actions only): talos_machine_secrets.this no-op; talos_machine_bootstrap.this
         no-op or an update of client_configuration only; talos_machine_configuration_apply.this[*] no-op or update; talos_cluster_kubeconfig.this
         no-op, update or replace; data sources read. Anything else is ✗, naming it, and nothing is applied. Inside the gate it prints the
         counts, asks to confirm, applies that exact saved plan, and `tofu.sh talos verify --strict` (a second plan) must show no changes. Break-glass: asks to confirm first, and again
         before the apply (ORRERY_BREAK_GLASS=certs-rotate answers both).
restart  restart what holds the old Kubernetes CA in memory: every Pod in phase Running that mounts a service-account token and whose
         containers all started before TIME (--since, RFC3339 UTC; default: the notBefore of the API server's serving certificate; rotate passes
         its own start). Skipped, with the reason listed: static Pods, Longhorn InstanceManager/EngineImage/ShareManager Pods, completed Job Pods,
         Pods with no owner. In order: Cilium, its operator, CoreDNS, the rest of kube-system; kyverno; every other owner by
         namespace; the CloudNativePG Clusters last (their operator is restarted by then). Each owner once:
         kubectl rollout restart and rollout status for a Deployment, DaemonSet or StatefulSet nobody owns; one Pod at a time, each replacement
         ready, for one an operator owns (Prometheus); kubectl cnpg restart for a CloudNativePG Cluster, then until it is healthy. Afterwards a
         Pod still older than TIME is ✗. Asks to confirm.
regain   a new talosconfig from the bundle (talosctl gen config orrery https://<vip>:6443 --with-secrets), its endpoints (talos_endpoint of each control plane) and node set,
         checked with talosctl version, then installed with mode 600. Refuses when a talosconfig exists (move it away first). Asks to confirm.

Needs ~/.local/state/orrery/<env>/talosconfig and kubeconfig (not regain). DRY_RUN=1 prints the commands that change something (the ▶ lines)
and runs none; reads still run.

Environment:
  CERT_MIN_DAYS  the old name of --min-days: works until 2027-01-15, with a ⚠
  ORRERY_CERT_TIMEOUT_SECONDS   seconds the API server may take to answer check (default 10)
  ORRERY_CERT_RESTART_POLL_SECONDS  seconds between polls of restart (default 5)
  XDG_RUNTIME_DIR  the per-user tmpfs where the plaintext lives (required by bundle, import, rotate, regain and check-bundle)
  ORRERY_YES=1   answer the confirmation (not of `rotate` and `import`: they are break-glass)
  ORRERY_BREAK_GLASS=certs-rotate | talos-secrets-import   answer the confirmation of `rotate` or `import` (the name of its make target)
Examples:
  make certs-check
  make talos-secrets-export
  make certs-rotate
  make certs-restart SINCE=2026-12-10T09:30:00Z
  make talosconfig-regain
EOS
  help_common
}
parse_args "$@"
# renamed in task 10c: the old name works until RENAMES_END, with a ⚠
env_rename CERT_TIMEOUT ORRERY_CERT_TIMEOUT_SECONDS
set -- "${args[@]}"
sub="${1:-}"
case "${sub}" in
  check)
    min_days=''
    if [[ $# -eq 3 && "$2" == --min-days ]]; then
      min_days="$3"
      [[ "${min_days}" =~ ^[0-9]+$ ]] || usage_error "--min-days takes a whole number of days"
    elif [[ $# -ne 1 ]]; then
      usage_error "check takes only --min-days N"
    fi
    ;;
  bundle | check-bundle | import | rotate | regain) [[ $# -eq 1 ]] || usage_error "${sub} takes no argument" ;;
  restart)
    since=""
    if [[ $# -eq 3 && "$2" == --since ]]; then
      since="$3"
      [[ "${since}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || usage_error "--since takes an RFC3339 UTC time like 2026-12-10T09:30:00Z"
    elif [[ $# -ne 1 ]]; then
      usage_error "restart takes only --since TIME"
    fi
    ;;
  '') usage_error "a subcommand is required" ;;
  *) usage_error "unknown subcommand: $1" ;;
esac
# CERT_MIN_DAYS was the value of --min-days until 2027-01-15; the other subcommands do not read it.
if [[ "${sub}" == check ]]; then
  env_rename CERT_MIN_DAYS min_days --min-days
  export -n min_days
  [[ "${min_days}" =~ ^[0-9]*$ ]] || usage_error "--min-days takes a whole number of days"
  min_days="${min_days:-30}"
fi
need_lab cluster
[[ "${sub}" != rotate ]] || run_log_start certs-rotate

state_dir=$(orrery_state_dir)
conf_dir="${HOME}/.config/orrery"
readonly TALOSCONFIG_FILE="${state_dir}/talosconfig"
readonly KUBECONFIG_FILE="${state_dir}/kubeconfig"
# kubectl plugins (kubectl-cnpg) shell out to a plain kubectl, which ignores --kubeconfig: no tool may fall back to the default cluster.
export KUBECONFIG="${KUBECONFIG_FILE}" TALOSCONFIG="${TALOSCONFIG_FILE}"
STATE_FILE="${state_dir}/talos.tfstate"
readonly BACKUP_KEY_FILE="${conf_dir}/backup-age.key"
BUNDLE=$(orrery_secrets_bundle)
readonly -a TALOSCTL=(talosctl --talosconfig "${TALOSCONFIG_FILE}")
use_kubeconfig "${KUBECONFIG_FILE}"

# The plaintext (a private directory under $XDG_RUNTIME_DIR) and the temporary names next to their targets are removed on EXIT, INT and TERM.
plaintext_dir="" part_file="" rotate_dir=""
remove_plaintext() { rm -rf -- "${plaintext_dir:-}" "${part_file:-}"; }
# remove_all_plaintext: also the directory of rotate (the rotate-ca output and the saved plan), which lives across bundle and import.
remove_all_plaintext() {
  remove_plaintext
  rm -rf -- "${rotate_dir:-}"
}
exit_hook_add remove_all_plaintext

# decline TEXT: one ✗ line, the result line, exit 1: nothing has changed yet.
decline() {
  fail "$1"
  summary
}
# copy_private SRC DST: a copy of SRC with mode 600, made as a temporary file next to DST (umask 077) and renamed over it, so a reader never sees a
# half-written file or a wider mode (S52).
copy_private() {
  local t
  t=$(umask 077 && mktemp "${2}.XXXXXX") || return 1
  if cp -p -- "$1" "${t}" && chmod 600 "${t}" && mv -- "${t}" "$2"; then return 0; fi
  rm -f -- "${t}"
  return 1
}
# print_command CMD...: print "▶ CMD..." for a command whose redirection run cannot carry.
print_command() { _print_cmd "$@"; }

# --- check ------------------------------------------------------------------------------------------------------------------
# report NAME: a certificate (PEM) on stdin: one ✓ or ✗ line with its subject, issue date, expiry date and days left. Nothing else of it is printed.
report() {
  local name="$1" min="${min_days}" out subj start end days line
  if ! out=$(openssl x509 -noout -subject -startdate -enddate 2>/dev/null) || [[ -z "${out}" ]]; then
    fail "${name}: no certificate to read"
    return 0
  fi
  subj=$(sed -n 's/^subject= *//p' <<<"${out}")
  start=$(sed -n 's/^notBefore=//p' <<<"${out}")
  end=$(sed -n 's/^notAfter=//p' <<<"${out}")
  days=$((($(date -d "${end}" +%s) - $(date +%s)) / 86400))
  line="${name}: ${subj}, issued $(date -u -d "${start}" '+%F %H:%M') UTC, not after $(date -u -d "${end}" +%F) (${days} days)"
  if [[ "${days}" -lt "${min}" ]]; then
    fail "${line}"
  else
    pass "${line}"
  fi
}
# b64_report NAME VALUE: VALUE is the base64 of a certificate, as a config file holds it.
b64_report() {
  if [[ -z "$2" || "$2" == null ]]; then
    fail "$1: not found in the config file"
  else
    report "$1" < <(base64 -d <<<"$2" 2>/dev/null || true)
  fi
}
# kube_hostport: host:port of the API server in the kubeconfig.
kube_hostport() {
  local server
  server=$(yq -r '.clusters[0].cluster.server' "${KUBECONFIG_FILE}")
  server="${server#*://}"
  printf '%s' "${server%%/*}"
}
cmd_check() {
  need_cmd yq openssl base64 timeout
  need_file "${TALOSCONFIG_FILE}"
  need_file "${KUBECONFIG_FILE}"
  # Only the certificate fields are read: never key or client-key-data.
  # shellcheck disable=SC2016 # a yq variable, not a shell one
  local q='.context as $c | .contexts[$c].'
  b64_report "Talos CA" "$(yq -r "${q}ca" "${TALOSCONFIG_FILE}")"
  b64_report "Talos client certificate" "$(yq -r "${q}crt" "${TALOSCONFIG_FILE}")"
  b64_report "Kubernetes CA" "$(yq -r '.clusters[0].cluster."certificate-authority-data"' "${KUBECONFIG_FILE}")"
  b64_report "Kubernetes client certificate" "$(yq -r '.users[0].user."client-certificate-data"' "${KUBECONFIG_FILE}")"
  local hostport host
  hostport=$(kube_hostport)
  host="${hostport%%:*}"
  report "API server serving certificate" < <(timeout "${ORRERY_CERT_TIMEOUT_SECONDS:-10}" openssl s_client -connect "${hostport}" -servername "${host}" </dev/null 2>/dev/null || true)
  summary
}

# --- shared by the rest -----------------------------------------------------------------------------------------------------
# load_nodes: cps (names), ips (their addresses) and csv, from nodes.json and the address plan, as etcd.sh does.
load_nodes() {
  need_cmd yq
  mapfile -t cps < <(yq -r 'to_entries[] | select(.value.role == "controlplane") | .key' "${NODES_FILE}")
  [[ ${#cps[@]} -gt 0 ]] || decline "${NODES_FILE} has no control plane"
  ips=()
  local n ip
  for n in "${cps[@]}"; do
    ip=$(yq -r '.[] | select(.name == "'"${n}"'") | .ip' "${HOSTS_FILE}")
    [[ -n "${ip}" ]] || decline "${n} is not in ${HOSTS_FILE}"
    ips+=("${ip}")
  done
  csv=$(
    IFS=,
    printf '%s' "${ips[*]}"
  )
}
# first_cp: the first control plane, in nodes.json order, that answers talosctl version with the talosconfig: FIRST_NAME, FIRST_IP.
first_cp() {
  local i ep
  for i in "${!ips[@]}"; do
    ep=$(talos_endpoint "${ips[i]}")
    if run_read "${TALOSCTL[@]}" --nodes "${ips[i]}" --endpoints "${ep}" version >/dev/null 2>&1; then
      FIRST_NAME="${cps[i]}" FIRST_IP="${ips[i]}"
      ok "the talosconfig is accepted by ${FIRST_NAME}"
      return 0
    fi
  done
  decline "no control plane answers talosctl version with ${TALOSCONFIG_FILE} (${cps[*]}): nothing was changed"
}
need_key() {
  [[ -f "${BACKUP_KEY_FILE}" ]] || decline "${BACKUP_KEY_FILE} is missing: run make backup-keygen"
  need_secret_file "${BACKUP_KEY_FILE}"
}
need_runtime() {
  [[ -n "${XDG_RUNTIME_DIR:-}" && -d "${XDG_RUNTIME_DIR}" ]] || decline "XDG_RUNTIME_DIR is unset or not a directory: the bundle is plaintext, and it never goes anywhere but a per-user tmpfs"
}
need_bundle() {
  [[ -f "${BUNDLE}" ]] || decline "${BUNDLE} is missing: make talos-secrets-export writes it from the running cluster"
  need_secret_file "${BUNDLE}"
}

# --- bundle -----------------------------------------------------------------------------------------------------------------
# fingerprint B64: the sha256 fingerprint of the certificate a config file holds as base64 (public; empty when it is not one).
fingerprint() { base64 -d <<<"$1" 2>/dev/null | openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2 || true; }
# bundle_ca_matches: certs.os.crt of ${plaintext_dir}/secrets.yaml has the fingerprint of the talosconfig's CA.
bundle_ca_matches() {
  local a b
  a=$(fingerprint "$(yq -r '.certs.os.crt' "${plaintext_dir}/secrets.yaml")")
  # shellcheck disable=SC2016 # a yq variable
  b=$(fingerprint "$(yq -r '.context as $c | .contexts[$c].ca' "${TALOSCONFIG_FILE}")")
  [[ -n "${a}" && "${a}" == "${b}" ]]
}
# check_bundle: the plaintext bundle holds the 14 fields, each a non-empty string, and its certs.os.crt is the talosconfig's CA. Names a field,
# never a value; on any mismatch nothing is written.
check_bundle() {
  local f bad=""
  for f in cluster.id cluster.secret secrets.bootstraptoken secrets.secretboxencryptionsecret trustdinfo.token certs.etcd.crt certs.etcd.key \
    certs.k8s.crt certs.k8s.key certs.k8saggregator.crt certs.k8saggregator.key certs.k8sserviceaccount.key certs.os.crt certs.os.key; do
    [[ "$(yq -r ".${f} | (tag == \"!!str\") and (length > 0)" "${plaintext_dir}/secrets.yaml" 2>/dev/null)" == true ]] || bad="${bad:+${bad}, }${f} is missing or empty"
  done
  if [[ -z "${bad}" ]]; then
    bundle_ca_matches || bad="certs.os.crt is not the talosconfig's CA"
  fi
  [[ -z "${bad}" ]] && return 0
  remove_plaintext
  plaintext_dir=""
  decline "the bundle made from ${FIRST_NAME} is incomplete or does not match the talosconfig's CA: nothing was written (${bad})"
}
cmd_bundle() {
  need_cmd talosctl age age-keygen yq
  need_key
  need_runtime
  need_file "${TALOSCONFIG_FILE}"
  load_nodes
  first_cp
  local recipient
  recipient=$(age-keygen -y "${BACKUP_KEY_FILE}")
  plaintext_dir=$(mktemp -d "${XDG_RUNTIME_DIR}/orrery-certs.XXXXXX")
  step "the machine config of ${FIRST_NAME}, then the secrets bundle from it"
  local ep
  ep=$(talos_endpoint "${FIRST_IP}")
  # not wrapped: printed here (▶) with its pipe, and the output goes to a private file, which run cannot do
  print_command "${TALOSCTL[@]}" --nodes "${FIRST_IP}" --endpoints "${ep}" get machineconfig v1alpha1 -o yaml "|" yq -r .spec ">" "${plaintext_dir}/machine.yaml"
  # not wrapped: printed by the print_command above
  if ! dry; then (umask 077 && "${TALOSCTL[@]}" --nodes "${FIRST_IP}" --endpoints "${ep}" get machineconfig v1alpha1 -o yaml | yq -r '.spec' >"${plaintext_dir}/machine.yaml"); fi
  run talosctl gen secrets --from-controlplane-config "${plaintext_dir}/machine.yaml" -o "${plaintext_dir}/secrets.yaml"
  dry || check_bundle
  step "encrypt"
  (umask 077 && mkdir -p "${BUNDLE%/*}")
  if dry; then part_file="${BUNDLE}.part"; else part_file=$(mktemp "${BUNDLE%/*}/.${BUNDLE##*/}.XXXXXX"); fi
  run age -r "${recipient}" -o "${part_file}" "${plaintext_dir}/secrets.yaml"
  run chmod 600 "${part_file}"
  if [[ -f "${BUNDLE}" ]]; then
    run copy_private "${BUNDLE}" "${BUNDLE}.prev"
  fi
  run mv -- "${part_file}" "${BUNDLE}"
  part_file=""
  remove_plaintext
  plaintext_dir=""
  ok "$(display_path "${BUNDLE}") written (mode 600), the plaintext removed"
}

# --- check-bundle -----------------------------------------------------------------------------------------------------------
# cmd_check_bundle: read-only and offline: does this environment's bundle hold the CA of this environment's talosconfig?
cmd_check_bundle() {
  need_cmd age yq openssl base64
  [[ -f "${BUNDLE}" ]] || decline "${BUNDLE} is missing: ORRERY_ENV=${ORRERY_ENV} make talos-secrets-export writes it from the running cluster"
  need_secret_file "${BUNDLE}"
  [[ -f "${TALOSCONFIG_FILE}" ]] || decline "${TALOSCONFIG_FILE} is missing: there is no CA to compare the bundle with"
  [[ -f "${BACKUP_KEY_FILE}" ]] || decline "${BACKUP_KEY_FILE} is missing: run make backup-keygen"
  need_runtime
  plaintext_dir=$(mktemp -d "${XDG_RUNTIME_DIR}/orrery-certs.XXXXXX")
  if ! (umask 077 && age -d -i "${BACKUP_KEY_FILE}" -o "${plaintext_dir}/secrets.yaml" "${BUNDLE}" >/dev/null 2>&1); then
    decline "${BUNDLE} cannot be decrypted with ${BACKUP_KEY_FILE}"
  fi
  if bundle_ca_matches; then
    pass "the bundle $(display_path "${BUNDLE}") belongs to the ${ORRERY_ENV} cluster (its CA is the talosconfig's)"
  else
    fail "the bundle $(display_path "${BUNDLE}") does not belong to the ${ORRERY_ENV} cluster (its CA is not the talosconfig's)"
  fi
  remove_plaintext
  plaintext_dir=""
  summary
}

# --- import -----------------------------------------------------------------------------------------------------------------
cmd_import() {
  need_cmd age
  need_key
  need_runtime
  need_bundle
  [[ -f "${STATE_FILE}" ]] || decline "${STATE_FILE} is missing: there is no talos state to put the secrets into"
  step "a copy of the encrypted state, then the bundle into the talos root"
  run copy_private "${STATE_FILE}" "${STATE_FILE}.pre-import"
  plaintext_dir=$(mktemp -d "${XDG_RUNTIME_DIR}/orrery-certs.XXXXXX")
  run age -d -i "${BACKUP_KEY_FILE}" -o "${plaintext_dir}/secrets.yaml" "${BUNDLE}"
  run "${here}/tofu.sh" talos state rm talos_machine_secrets.this
  if ! run "${here}/tofu.sh" talos import "${NODES_VAR[@]}" talos_machine_secrets.this "${plaintext_dir}/secrets.yaml"; then
    remove_plaintext
    plaintext_dir=""
    decline "the state has no machine secrets now: do not plan or apply the talos root; run make talos-secrets-import again, or restore ${STATE_FILE}.pre-import"
  fi
  remove_plaintext
  plaintext_dir=""
  ok "the bundle is imported into the talos root's state, the plaintext removed"
}

# --- rotate -----------------------------------------------------------------------------------------------------------------
# redact_cert_output FILE: what is safe to show of a command's output: no key or certificate lines, no PEM markers, no run of 40 or more base64
# characters; at most the last 20 lines.
redact_cert_output() {
  { grep -vE '^[[:space:]]*(crt|key|ca|cert|client-key|client-certificate|certificate-authority-data|client-key-data|client-certificate-data):|-----(BEGIN|END)' "$1" || true; } |
    sed -E 's/[A-Za-z0-9+\/=]{40,}/<redacted>/g' | tail -n 20
}
# The plan gate: jq over `tofu show -json`. It prints one line per resource change: OK or BAD, the address and the actions (names only, never a
# value), and one CNT line per action word that changes something.
# shellcheck disable=SC2016 # jq variables
GATE_JQ='
def changed: (.change.before // {}) as $b | (.change.after // {}) as $a | (.change.after_unknown // {}) as $u
  | ([$b, $a] | map(keys) | add | unique) | map(select(($b[.] != $a[.]) or ($u[.] == true)));
.resource_changes[]? | . as $r | $r.change.actions as $a
  | (if $a == ["no-op"] or ($r.mode == "data" and $a == ["read"]) then true
     elif $r.address == "talos_machine_secrets.this" then false
     elif $r.address == "talos_machine_bootstrap.this" then ($a == ["update"] and ($r | changed) == ["client_configuration"])
     elif ($r.address | test("^talos_machine_configuration_apply\\.this(\\[.*\\])?$")) then $a == ["update"]
     elif $r.address == "talos_cluster_kubeconfig.this" then ($a == ["update"] or $a == ["delete", "create"] or $a == ["create", "delete"])
     else false end) as $ok
  | "\(if $ok then "OK" else "BAD" end)\t\($r.address)\t\($a | join(","))",
    ($a[] | select(IN("create", "update", "delete")) | "CNT\t\(.)")
'
# headers FILE-TEXT: the resource header lines of a plan, never an attribute value.
cmd_rotate() {
  need_cmd talosctl age age-keygen yq tofu jq kubectl kubectl-cnpg
  # Everything the steps after rotate-ca need is checked first: a rotated cluster with the old CAs in the bundle and the state is the failure to avoid.
  need_key
  need_runtime
  need_file "${TALOSCONFIG_FILE}"
  need_file "${KUBECONFIG_FILE}"
  [[ -f "${STATE_FILE}" ]] || decline "${STATE_FILE} is missing: there is no talos state to put the new secrets into; nothing was changed"
  load_nodes
  first_cp
  local rotate_start rc=0 ep
  ep=$(talos_endpoint "${FIRST_IP}")
  rotate_dir=$(mktemp -d "${XDG_RUNTIME_DIR}/orrery-certs.XXXXXX")
  step "keep the old configs (the drill proves they are refused, then deletes them)"
  run copy_private "${TALOSCONFIG_FILE}" "${TALOSCONFIG_FILE}.pre-rotate"
  run copy_private "${KUBECONFIG_FILE}" "${KUBECONFIG_FILE}.pre-rotate"
  step "rotate the Talos and Kubernetes CAs (rotate-ca prints CA keys: its output goes to a private file and is never shown)"
  # not wrapped: printed here (▶) and its output goes to a private file (it holds CA keys), which run cannot do
  print_command "${TALOSCTL[@]}" --nodes "${FIRST_IP}" --endpoints "${ep}" rotate-ca --dry-run=false --talos=true --kubernetes=true \
    --with-docs=false --with-examples=false --control-plane-nodes "${csv}" --output "${state_dir}/talosconfig.new" ">" "${rotate_dir}/rotate-ca.out" "2>&1"
  if ! dry; then
    # not wrapped: printed by the print_command above
    (umask 077 && "${TALOSCTL[@]}" --nodes "${FIRST_IP}" --endpoints "${ep}" rotate-ca --dry-run=false --talos=true --kubernetes=true \
      --with-docs=false --with-examples=false --control-plane-nodes "${csv}" --output "${state_dir}/talosconfig.new" >"${rotate_dir}/rotate-ca.out" 2>&1) || rc=$?
  fi
  if [[ "${rc}" -ne 0 ]]; then
    fail "talosctl rotate-ca failed; nothing after it ran. $(display_path "${TALOSCONFIG_FILE}").pre-rotate and $(display_path "${KUBECONFIG_FILE}").pre-rotate are the configs from before. If $(display_path "${state_dir}")/talosconfig.new exists, the cluster may accept only it now: try talosctl --talosconfig $(display_path "${state_dir}")/talosconfig.new version before running rotate again. Its last output lines, without keys and certificates:"
    redact_cert_output "${rotate_dir}/rotate-ca.out" | sed 's/^/  /' >&2
    summary
  fi
  ok "talosctl rotate-ca finished (its output, which holds CA keys, was not printed)"
  # After rotate-ca: a Pod that restarted during the rotation, before kube-root-ca.crt held the final CA, must be restarted too.
  rotate_start=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  run mv -- "${state_dir}/talosconfig.new" "${TALOSCONFIG_FILE}"
  run chmod 600 "${TALOSCONFIG_FILE}"
  step "fetch the kubeconfig again (the Kubernetes CA changed)"
  part_file="${KUBECONFIG_FILE}.part"
  (umask 077 && run "${TALOSCTL[@]}" --nodes "${FIRST_IP}" --endpoints "${ep}" kubeconfig --force --merge=false "${part_file}")
  run chmod 600 "${part_file}"
  run mv -- "${part_file}" "${KUBECONFIG_FILE}"
  part_file=""
  ok "the CAs are rotated; the new talosconfig and kubeconfig are in place"
  # The in-cluster clients first: Pods started before the rotation keep the old CA in memory. A later step that stops leaves a healed cluster.
  cmd_restart "${rotate_start}"
  cmd_bundle
  cmd_import
  step "plan of the talos root, saved in the runtime directory; it applies only if it passes the gate"
  local plan="${rotate_dir}/talos.plan"
  print_command "${here}/tofu.sh" talos plan -input=false -no-color "-out=${plan}" "${NODES_VAR[@]}"
  if dry; then
    summary "dry run: nothing was changed"
    exit 0
  fi
  "${here}/tofu.sh" talos plan -input=false -no-color "-out=${plan}" "${NODES_VAR[@]}" >/dev/null 2>&1 || decline "tofu plan of the talos root failed (its output is not printed)"
  local gate bad add chg del
  gate=$("${here}/tofu.sh" talos show -json "${plan}" 2>/dev/null | jq -r "${GATE_JQ}") || decline "the saved plan of the talos root cannot be read (its content is not printed)"
  bad=$(awk -F'\t' '$1 == "BAD" {print "  " $2 " would " $3}' <<<"${gate}")
  add=$(grep -c $'^CNT\tcreate$' <<<"${gate}" || true)
  chg=$(grep -c $'^CNT\tupdate$' <<<"${gate}" || true)
  del=$(grep -c $'^CNT\tdelete$' <<<"${gate}" || true)
  if [[ -n "${bad}" ]]; then
    fail "talos plan after the rotation is outside the gate (${add} to add, ${chg} to change, ${del} to destroy); nothing was applied. Not allowed:"
    printf '%s\n' "${bad}" >&2
    summary
  fi
  pass "talos plan after the rotation: ${add} to add, ${chg} to change, ${del} to destroy"
  if [[ "${add}${chg}${del}" != 000 ]]; then
    info "This applies the saved plan of the talos root (${add} to add, ${chg} to change, ${del} to destroy), all inside the gate."
    confirm_break_glass certs-rotate # the same operation: ORRERY_BREAK_GLASS=certs-rotate answers both asks
    run "${here}/tofu.sh" talos apply "${plan}"
    run "${here}/tofu.sh" talos verify --strict "${NODES_VAR[@]}" # rotation insists on a clean second plan: a change is ✗
  fi
  summary "the CAs are rotated, the Pods restarted, the bundle re-imported and the talos root applied"
}

# --- restart ----------------------------------------------------------------------------------------------------------------
# serving_since: the notBefore of the API server's serving certificate, as an RFC3339 UTC time (the default of restart --since).
serving_since() {
  local hostport nb
  hostport=$(kube_hostport)
  nb=$(timeout "${ORRERY_CERT_TIMEOUT_SECONDS:-10}" openssl s_client -connect "${hostport}" -servername "${hostport%%:*}" </dev/null 2>/dev/null | openssl x509 -noout -startdate 2>/dev/null | sed -n 's/^notBefore=//p' || true)
  [[ -n "${nb}" ]] || decline "the API server's serving certificate cannot be read: give --since TIME"
  date -u -d "${nb}" +%Y-%m-%dT%H:%M:%SZ
}
# The Pods to restart: every Pod in phase Running that mounts a projected service-account token and whose containers all started before
# $since, with its owner worked out. Lines: SKIP<TAB>ns/pod<TAB>reason, and RESTART<TAB>ns<TAB>kind<TAB>name<TAB>mode<TAB>pods, one per owner,
# in the order of the restarts: kube-system (Cilium, its operator, CoreDNS, the rest), kyverno (its admission controller may refuse new Pods
# while it holds the old CA), every other owner by namespace, kind and name, and the CNPG Clusters last (their operator, restarted before, carries out the restart).
# shellcheck disable=SC2016 # jq variables
RESTART_JQ='
($wl[0].items | map({key: "\(.kind)/\(.metadata.namespace)/\(.metadata.name)", value: .}) | from_entries) as $w
| def owner: (.metadata.ownerReferences // [])[0];
def token: any(.spec.volumes[]?; (.projected.sources[]? | has("serviceAccountToken")));
def starts: [.status.containerStatuses[]? | .state.running.startedAt // empty];
def stale: (.status.phase == "Running") and (starts | length > 0) and all(starts[]; . < $since);
def lhowner($k; $ns; $n): (($w["\($k)/\($ns)/\($n)"].metadata.ownerReferences // [])[0]) | if . != null and (.apiVersion | startswith("longhorn.io/")) then . else null end;
def hasowner($k; $ns; $n): (($w["\($k)/\($ns)/\($n)"].metadata.ownerReferences // []) | length) > 0;
[.items[] | select(.metadata.deletionTimestamp == null) | select(token) | select(stale or .status.phase != "Running") | . as $p | ($p | owner) as $o | $p.metadata.namespace as $ns
   | (if $o == null then {skip: "no owner (nothing recreates a bare Pod)"}
      elif $o.kind == "Node" then {skip: "static (mirror) Pod owned by a Node"}
      elif $p.status.phase != "Running" then {skip: "not running (phase \($p.status.phase))"}
      elif ($o.kind | IN("InstanceManager", "EngineImage", "ShareManager")) then {skip: "owned by the Longhorn \($o.kind) \($o.name): it hosts volume engines, and the longhorn-manager restart covers it"}
      elif $o.kind == "Job" then {skip: "owned by a Job"}
      elif $o.kind == "Cluster" and ($o.apiVersion | startswith("postgresql.cnpg.io/")) then {kind: "Cluster", name: $o.name, mode: "cnpg"}
      elif ($o.kind | IN("DaemonSet", "StatefulSet")) and (lhowner($o.kind; $ns; $o.name) != null) then
        {skip: "managed by Longhorn'"'"'s \(lhowner($o.kind; $ns; $o.name).kind) \(lhowner($o.kind; $ns; $o.name).name)"}
      elif ($o.kind | IN("DaemonSet", "StatefulSet")) then {kind: $o.kind, name: $o.name, mode: (if hasowner($o.kind; $ns; $o.name) then "delete" else "rollout" end)}
      elif $o.kind == "ReplicaSet" then
        ((($w["ReplicaSet/\($ns)/\($o.name)"].metadata.ownerReferences // [])[0]) // null) as $d
        | if $d != null and $d.kind == "Deployment" and (lhowner("Deployment"; $ns; $d.name) != null) then
            {skip: "managed by Longhorn'"'"'s \(lhowner("Deployment"; $ns; $d.name).kind) \(lhowner("Deployment"; $ns; $d.name).name)"}
          elif $d != null and $d.kind == "Deployment" then {kind: "Deployment", name: $d.name, mode: (if hasowner("Deployment"; $ns; $d.name) then "delete" else "rollout" end)}
          else {skip: "ReplicaSet without a Deployment"} end
      else {skip: "owner kind \($o.kind) has no restart mechanism here"} end) + {ns: $ns, pod: $p.metadata.name}] as $all
| ($all[] | select(.skip) | "SKIP\t\(.ns)/\(.pod)\t\(.skip)"),
  ($all | map(select(.skip | not)) | group_by([.ns, .kind, .name])
   | map({ns: .[0].ns, kind: .[0].kind, name: .[0].name, mode: .[0].mode, pods: (map(.pod) | sort | join(","))})
   | sort_by([(if .ns == "kube-system" then 0 elif .ns == "kyverno" then 1 elif .mode == "cnpg" then 3 else 2 end),
              (if .ns == "kube-system" then ({"cilium": 0, "cilium-operator": 1, "coredns": 2}[.name] // 3) else 0 end), .ns, .kind, .name])
   | .[] | "RESTART\t\(.ns)\t\(.kind)\t\(.name)\t\(.mode)\t\(.pods)")
'
restart_plan() { # SINCE
  local pods wl
  pods=$(run_read "${KC[@]}" get pods -A -o json) || return 1
  wl=$(run_read "${KC[@]}" get deployments,replicasets,daemonsets,statefulsets -A -o json) || return 1
  jq -r --arg since "$1" --slurpfile wl <(printf '%s' "${wl}") "${RESTART_JQ}" <<<"${pods}"
}
# cnpg_healthy NS NAME SINCE: every instance Pod restarted, Ready, and the Cluster reports healthy with all its instances ready.
cnpg_healthy() {
  # read in order (process substitutions would race, and the call log would follow)
  local pods cluster
  pods=$(run_read "${KC[@]}" -n "$1" get pods -l "cnpg.io/cluster=$2" -o json) || return 1
  cluster=$(run_read "${KC[@]}" -n "$1" get cluster.postgresql.cnpg.io "$2" -o json) || return 1
  jq -e -s --arg since "$3" '
    .[0] as $p | .[1] as $c
    | ($c.status.phase == "Cluster in healthy state") and ($c.status.readyInstances == $c.spec.instances)
      and (($p.items | length) == $c.spec.instances)
      and all($p.items[]; ([.status.containerStatuses[]? | .state.running.startedAt // empty] | (length > 0 and all(.[]; . >= $since)))
              and ([.status.conditions[]? | select(.type == "Ready") | .status] == ["True"]))' \
    <(printf '%s' "${pods}") <(printf '%s' "${cluster}") >/dev/null
}
# cmd_restart SINCE: restart what holds the old Kubernetes CA in memory, owner by owner, in order. A step that fails is a ✗ and the next owner goes on.
cmd_restart() {
  local since="$1" plan line kind lk ns name mode pods pod deadline after
  need_cmd kubectl kubectl-cnpg jq
  need_file "${KUBECONFIG_FILE}"
  step "restart the Pods that started before ${since} and use the API's service-account token"
  plan=$(restart_plan "${since}") || {
    fail "the Pods and workloads of the cluster cannot be read with $(display_path "${KUBECONFIG_FILE}"): nothing was restarted"
    return 0
  }
  while IFS=$'\t' read -r kind ns name mode pods; do
    case "${kind}" in
      SKIP) info "skipped ${ns}: ${name}" ;;
    esac
  done < <(awk -F'\t' '$1 == "SKIP"' <<<"${plan}")
  while IFS=$'\t' read -r line ns kind name mode pods; do
    [[ "${line}" == RESTART ]] || continue
    lk="${kind,,}"
    case "${mode}" in
      rollout)
        run "${KC[@]}" -n "${ns}" rollout restart "${lk}/${name}"
        run "${KCW[@]}" -n "${ns}" rollout status "${lk}/${name}" --timeout=5m || fail "${lk}/${name} in ${ns}: the rollout did not finish"
        ;;
      delete)
        # Owned by an operator (Prometheus, Alertmanager): a rollout restart would fight it. One Pod at a time, each replacement Ready first.
        for pod in ${pods//,/ }; do
          run "${KCW[@]}" -n "${ns}" delete pod "${pod}" --wait=true
          if [[ "${lk}" == statefulset ]]; then
            run "${KCW[@]}" -n "${ns}" wait --for=create "pod/${pod}" --timeout=5m || fail "${pod} in ${ns}: no replacement appeared"
            run "${KCW[@]}" -n "${ns}" wait --for=condition=Ready "pod/${pod}" --timeout=5m || fail "${pod} in ${ns}: the replacement is not Ready"
          else
            run "${KCW[@]}" -n "${ns}" rollout status "${lk}/${name}" --timeout=5m || fail "${lk}/${name} in ${ns}: the rollout did not finish"
          fi
        done
        ;;
      cnpg)
        # CloudNativePG 1.30.2 (gitops/values/cnpg.yaml): `kubectl cnpg restart CLUSTER` is a rolling restart, replicas first, then the primary
        # by switchover. https://cloudnative-pg.io/documentation/1.30/kubectl-plugin/#restart (rolling updates: .../rolling_update/)
        run kubectl-cnpg --kubeconfig "${KUBECONFIG_FILE}" restart "${name}" -n "${ns}"
        if ! dry; then
          deadline=$((SECONDS + 600))
          until cnpg_healthy "${ns}" "${name}" "${since}"; do
            if [[ "${SECONDS}" -ge "${deadline}" ]]; then
              fail "Cluster ${name} in ${ns} is not healthy with every instance restarted and ready after 10 minutes"
              break
            fi
            sleep "${ORRERY_CERT_RESTART_POLL_SECONDS:-5}"
          done
        fi
        ;;
    esac
  done < <(awk -F'\t' '$1 == "RESTART"' <<<"${plan}")
  dry && return 0
  after=$(restart_plan "${since}" | awk -F'\t' '$1 == "RESTART" {print $6}' | tr ',\n' ' ' || true)
  if [[ -n "${after// /}" ]]; then
    fail "Pods still older than ${since} after the restarts: ${after}"
  else
    ok "no Pod that uses the API's token is older than ${since}"
  fi
}

# --- regain -----------------------------------------------------------------------------------------------------------------
cmd_regain() {
  need_cmd talosctl age yq
  need_key
  need_runtime
  need_bundle
  load_nodes
  local vip
  vip=$(sed -n '/^variable "vip"/,/^}/p' "${REPO_ROOT}/talos/variables.tf" | sed -n 's/^ *default *= *"\([^"]*\)".*/\1/p')
  [[ -n "${vip}" ]] || decline "no default for the vip variable in talos/variables.tf"
  plaintext_dir=$(mktemp -d "${XDG_RUNTIME_DIR}/orrery-certs.XXXXXX")
  step "decrypt the bundle, make a talosconfig from it"
  run age -d -i "${BACKUP_KEY_FILE}" -o "${plaintext_dir}/secrets.yaml" "${BUNDLE}"
  run talosctl gen config orrery "https://${vip}:6443" --with-secrets "${plaintext_dir}/secrets.yaml" -t talosconfig -o "${plaintext_dir}/talosconfig"
  local eps=() ip
  for ip in "${ips[@]}"; do eps+=("$(talos_endpoint "${ip}")"); done
  run talosctl --talosconfig "${plaintext_dir}/talosconfig" config endpoint "${eps[@]}"
  run talosctl --talosconfig "${plaintext_dir}/talosconfig" config node "${ips[0]}"
  step "the new talosconfig must be accepted by a control plane before it is installed (a node may be down: they are tried in order)"
  local i ep answered=""
  for i in "${!ips[@]}"; do
    ep=$(talos_endpoint "${ips[i]}")
    if run talosctl --talosconfig "${plaintext_dir}/talosconfig" --nodes "${ips[i]}" --endpoints "${ep}" version >/dev/null 2>&1; then
      answered="${cps[i]}"
      break
    fi
  done
  if [[ -z "${answered}" ]]; then
    remove_plaintext
    plaintext_dir=""
    decline "the talosconfig made from the bundle is refused by every control plane (${cps[*]}): nothing was installed"
  fi
  ok "${answered} accepts the new talosconfig"
  part_file="${TALOSCONFIG_FILE}.part"
  (umask 077 && run cp -- "${plaintext_dir}/talosconfig" "${part_file}")
  run mv -- "${part_file}" "${TALOSCONFIG_FILE}"
  part_file=""
  run chmod 600 "${TALOSCONFIG_FILE}"
  remove_plaintext
  plaintext_dir=""
  ok "$(display_path "${TALOSCONFIG_FILE}") is installed (mode 600), the plaintext removed"
}

# --- main -------------------------------------------------------------------------------------------------------------------
run_banner "certs ${sub}"
[[ "${sub}" != rotate ]] || env_lock certs-rotate
banner "certs ${sub}"
case "${sub}" in
  check)
    cmd_check
    ;;
  bundle)
    cmd_bundle
    if ! dry; then
      step "post-check: the bundle just written belongs to this cluster (check-bundle)"
      post::talos_bundle || summary
    fi
    summary "the secrets bundle is written"
    ;;
  check-bundle) cmd_check_bundle ;;
  import)
    info "This replaces talos_machine_secrets.this in the talos root's state with the bundle (the state is copied to talos.tfstate.pre-import first)."
    confirm_break_glass talos-secrets-import
    cmd_import
    summary "the bundle is imported"
    ;;
  restart)
    need_cluster "${KUBECONFIG_FILE}"
    [[ -n "${since}" ]] || since=$(serving_since)
    confirm "This restarts every workload whose Pods started before ${since} and use the API's service-account token (Cilium, CoreDNS, Argo CD, the monitoring stack, the database operator and others, one owner at a time)."
    cmd_restart "${since}"
    summary "the API clients are restarted"
    ;;
  rotate)
    info "This rotates the Talos and Kubernetes CAs of the cluster: every talosconfig and kubeconfig made before it stops working."
    confirm_break_glass certs-rotate
    cmd_rotate
    ;;
  regain)
    [[ ! -e "${TALOSCONFIG_FILE}" ]] || decline "${TALOSCONFIG_FILE} exists: move it away first"
    confirm "This makes a new talosconfig from the encrypted bundle and installs it at ${TALOSCONFIG_FILE}."
    cmd_regain
    summary "a new talosconfig is installed"
    ;;
esac
