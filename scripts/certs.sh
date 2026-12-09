#!/usr/bin/env bash
# The cluster's certificates: their dates, the encrypted secrets bundle (the CAs), a CA rotation, and a new talosconfig from the bundle.
# The bundle exists in plaintext only under $XDG_RUNTIME_DIR (a per-user tmpfs) and is removed on every exit.
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  cat <<'EOS'
certs.sh: certificate dates, the encrypted Talos secrets bundle, CA rotation, and a lost talosconfig (a lab script: it declines to run in CI).

Usage: scripts/certs.sh [-q] check
       scripts/certs.sh [-q] bundle
       scripts/certs.sh [-q] import
       scripts/certs.sh [-q] rotate
       scripts/certs.sh [-q] regain
       scripts/certs.sh -h

check    read-only. One line per certificate: its subject, its expiry date and the days left (✓), or ✗ when fewer than CERT_MIN_DAYS
         (default 30) are left, and exit 1 if any is ✗. The Talos CA and client certificate (the talosconfig's current context), the
         Kubernetes CA and client certificate (the kubeconfig), and the API server's serving certificate (openssl s_client to the
         kubeconfig's server). A key field is never read; no certificate's body is printed.
bundle   write ~/.config/orrery/talos-secrets.yaml.age (mode 600) from the machine config of the first control plane that answers
         (talosctl get machineconfig v1alpha1 -o yaml, its .spec, then talosctl gen secrets --from-controlplane-config; it is checked for
         14 non-empty fields and for a certs.os.crt equal to the talosconfig's CA before anything is written), age-encrypted to the recipient
         of ~/.config/orrery/backup-age.key (make backup-keygen). A bundle already there is kept as talos-secrets.yaml.age.prev. Never
         read from the tofu state. make cluster-up runs it.
import   put the bundle into the talos root's state: copy the state file to talos.tfstate.pre-import, decrypt the bundle, then
         tofu state rm and tofu import of talos_machine_secrets.this. Asks to confirm. If the import fails after the state rm, the state
         has no machine secrets: do not plan or apply the talos root; run it again, or restore talos.tfstate.pre-import.
rotate   talosctl rotate-ca for the Talos and Kubernetes CAs on every control plane: checks that the talosconfig answers, keeps
         talosconfig.pre-rotate and kubeconfig.pre-rotate (mode 600), rotates, installs the new talosconfig, fetches the kubeconfig
         again, then runs bundle and import and a tofu plan of the talos root (✓ with 0 changes). It never applies. Asks to confirm.
regain   a new talosconfig from the bundle (talosctl gen config orrery https://<vip>:6443 --with-secrets), its endpoints and node set,
         checked with talosctl version, then installed with mode 600. Refuses when a talosconfig exists (move it away first). Asks to confirm.

Needs ~/.local/state/orrery/talosconfig and kubeconfig (not regain). DRY_RUN=1 prints the commands that change something (the ▶ lines)
and runs none; reads still run.

Environment:
  CERT_MIN_DAYS  days left below which check says ✗ (default 30)
  CERT_TIMEOUT   seconds the API server may take to answer check (default 10)
  ORRERY_YES=1   answer the confirmation
Examples:
  make certs
  make talos-bundle
  make certs-rotate
  make talosconfig-regain
EOS
  help_common
}
parse_args "$@"
set -- "${ARGS[@]}"
sub="${1:-}"
case "${sub}" in
  check | bundle | import | rotate | regain) [[ $# -eq 1 ]] || usage_error "${sub} takes no argument" ;;
  '') usage_error "a subcommand is required" ;;
  *) usage_error "unknown subcommand: $1" ;;
esac
require_lab cluster

state_dir="${HOME}/.local/state/orrery"
conf_dir="${HOME}/.config/orrery"
TCFG="${state_dir}/talosconfig"
KCFG="${state_dir}/kubeconfig"
STATE_FILE="${state_dir}/talos.tfstate"
KEY="${conf_dir}/backup-age.key"
BUNDLE="${conf_dir}/talos-secrets.yaml.age"
TC=(talosctl --talosconfig "${TCFG}")

# The plaintext (a private directory under $XDG_RUNTIME_DIR) and the temporary names next to their targets are removed on EXIT, INT and TERM.
PLAIN="" PART=""
scrub() { rm -rf -- "${PLAIN:-}" "${PART:-}"; }
trap 'scrub; _on_exit' EXIT
trap 'scrub; exit 130' INT
trap 'scrub; exit 143' TERM

# decline TEXT: one ✗ line, the result line, exit 1: nothing has changed yet.
decline() {
  fail "$1"
  summary
}
# show CMD...: print "▶ CMD..." for a command whose redirection run cannot carry.
show() {
  local s
  s="$(printf '%q ' "$@")"
  [[ "${QUIET}" == 1 ]] || printf '%s▶%s %s\n' "${C_DIM}" "${C_OFF}" "${s% }" >&2
}

# --- check ------------------------------------------------------------------------------------------------------------------
# report NAME: a certificate (PEM) on stdin: one ✓ or ✗ line with its subject, expiry date and days left. Nothing else of it is printed.
report() {
  local name="$1" min="${CERT_MIN_DAYS:-30}" out subj end days
  if ! out=$(openssl x509 -noout -subject -enddate 2>/dev/null) || [[ -z "${out}" ]]; then
    fail "${name}: no certificate to read"
    return 0
  fi
  subj=$(sed -n 's/^subject= *//p' <<<"${out}")
  end=$(sed -n 's/^notAfter=//p' <<<"${out}")
  days=$((($(date -d "${end}" +%s) - $(date +%s)) / 86400))
  if [[ "${days}" -lt "${min}" ]]; then
    fail "${name}: ${subj}, not after $(date -u -d "${end}" +%F) (${days} days)"
  else
    pass "${name}: ${subj}, not after $(date -u -d "${end}" +%F) (${days} days)"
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
do_check() {
  need_cmd yq openssl base64 timeout
  need_file "${TCFG}"
  need_file "${KCFG}"
  # Only the certificate fields are read: never key or client-key-data.
  # shellcheck disable=SC2016 # a yq variable, not a shell one
  local q='.context as $c | .contexts[$c].'
  b64_report "Talos CA" "$(yq -r "${q}ca" "${TCFG}")"
  b64_report "Talos client certificate" "$(yq -r "${q}crt" "${TCFG}")"
  b64_report "Kubernetes CA" "$(yq -r '.clusters[0].cluster."certificate-authority-data"' "${KCFG}")"
  b64_report "Kubernetes client certificate" "$(yq -r '.users[0].user."client-certificate-data"' "${KCFG}")"
  local server hostport host
  server=$(yq -r '.clusters[0].cluster.server' "${KCFG}")
  hostport="${server#*://}"
  hostport="${hostport%%/*}"
  host="${hostport%%:*}"
  report "API server serving certificate" < <(timeout "${CERT_TIMEOUT:-10}" openssl s_client -connect "${hostport}" -servername "${host}" </dev/null 2>/dev/null || true)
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
    ip=$(yq -r '.[] | select(.name == "'"${n}"'") | .ip' "${ORRERY_ROOT}/network/hosts.json")
    [[ -n "${ip}" ]] || decline "${n} is not in network/hosts.json"
    ips+=("${ip}")
  done
  csv=$(
    IFS=,
    printf '%s' "${ips[*]}"
  )
}
# first_cp: the first control plane, in nodes.json order, that answers talosctl version with the talosconfig: FIRST_NAME, FIRST_IP.
first_cp() {
  local i
  for i in "${!ips[@]}"; do
    if "${TC[@]}" --nodes "${ips[i]}" --endpoints "${ips[i]}" version >/dev/null 2>&1; then
      FIRST_NAME="${cps[i]}" FIRST_IP="${ips[i]}"
      ok "the talosconfig is accepted by ${FIRST_NAME}"
      return 0
    fi
  done
  decline "no control plane answers talosctl version with ${TCFG} (${cps[*]}): nothing was changed"
}
need_key() {
  [[ -f "${KEY}" ]] || decline "${KEY} is missing: run make backup-keygen"
  [[ "$(stat -c %a "${KEY}")" == 600 ]] || decline "${KEY} must have mode 600 (run: chmod 600 ${KEY})"
}
need_runtime() {
  [[ -n "${XDG_RUNTIME_DIR:-}" && -d "${XDG_RUNTIME_DIR}" ]] || decline "XDG_RUNTIME_DIR is unset or not a directory: the bundle is plaintext, and it never goes anywhere but a per-user tmpfs"
}
need_bundle() { [[ -f "${BUNDLE}" ]] || decline "${BUNDLE} is missing: make talos-bundle writes it from the running cluster"; }

# --- bundle -----------------------------------------------------------------------------------------------------------------
# fingerprint B64: the sha256 fingerprint of the certificate a config file holds as base64 (public; empty when it is not one).
fingerprint() { base64 -d <<<"$1" 2>/dev/null | openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2 || true; }
# check_bundle: the plaintext bundle holds the 14 fields, each a non-empty string, and its certs.os.crt is the talosconfig's CA. Names a field,
# never a value; on any mismatch nothing is written.
check_bundle() {
  local f bad="" a b
  for f in cluster.id cluster.secret secrets.bootstraptoken secrets.secretboxencryptionsecret trustdinfo.token certs.etcd.crt certs.etcd.key \
    certs.k8s.crt certs.k8s.key certs.k8saggregator.crt certs.k8saggregator.key certs.k8sserviceaccount.key certs.os.crt certs.os.key; do
    [[ "$(yq -r ".${f} | (tag == \"!!str\") and (length > 0)" "${PLAIN}/secrets.yaml" 2>/dev/null)" == true ]] || bad="${bad:+${bad}, }${f} is missing or empty"
  done
  if [[ -z "${bad}" ]]; then
    a=$(fingerprint "$(yq -r '.certs.os.crt' "${PLAIN}/secrets.yaml")")
    # shellcheck disable=SC2016 # a yq variable
    b=$(fingerprint "$(yq -r '.context as $c | .contexts[$c].ca' "${TCFG}")")
    [[ -n "${a}" && "${a}" == "${b}" ]] || bad="certs.os.crt is not the talosconfig's CA"
  fi
  [[ -z "${bad}" ]] && return 0
  scrub
  PLAIN=""
  decline "the bundle made from ${FIRST_NAME} is incomplete or does not match the talosconfig's CA: nothing was written (${bad})"
}
do_bundle() {
  need_cmd talosctl age age-keygen yq
  need_key
  need_runtime
  need_file "${TCFG}"
  load_nodes
  first_cp
  local recipient
  recipient=$(age-keygen -y "${KEY}")
  PLAIN=$(mktemp -d "${XDG_RUNTIME_DIR}/orrery-certs.XXXXXX")
  step "the machine config of ${FIRST_NAME}, then the secrets bundle from it"
  show "${TC[@]}" --nodes "${FIRST_IP}" --endpoints "${FIRST_IP}" get machineconfig v1alpha1 -o yaml "|" yq -r .spec ">" "${PLAIN}/machine.yaml"
  if ! dry; then (umask 077 && "${TC[@]}" --nodes "${FIRST_IP}" --endpoints "${FIRST_IP}" get machineconfig v1alpha1 -o yaml | yq -r '.spec' >"${PLAIN}/machine.yaml"); fi
  run talosctl gen secrets --from-controlplane-config "${PLAIN}/machine.yaml" -o "${PLAIN}/secrets.yaml"
  dry || check_bundle
  step "encrypt"
  (umask 077 && mkdir -p "${conf_dir}")
  if dry; then PART="${BUNDLE}.part"; else PART=$(mktemp "${conf_dir}/.talos-secrets.XXXXXX"); fi
  run age -r "${recipient}" -o "${PART}" "${PLAIN}/secrets.yaml"
  run chmod 600 "${PART}"
  if [[ -f "${BUNDLE}" ]]; then
    run cp -p -- "${BUNDLE}" "${BUNDLE}.prev"
    run chmod 600 "${BUNDLE}.prev"
  fi
  run mv -- "${PART}" "${BUNDLE}"
  PART=""
  scrub
  PLAIN=""
  ok "${BUNDLE} written (mode 600), the plaintext removed"
}

# --- import -----------------------------------------------------------------------------------------------------------------
do_import() {
  need_cmd age
  need_key
  need_runtime
  need_bundle
  [[ -f "${STATE_FILE}" ]] || decline "${STATE_FILE} is missing: there is no talos state to put the secrets into"
  step "a copy of the encrypted state, then the bundle into the talos root"
  run cp -p -- "${STATE_FILE}" "${STATE_FILE}.pre-import"
  run chmod 600 "${STATE_FILE}.pre-import"
  PLAIN=$(mktemp -d "${XDG_RUNTIME_DIR}/orrery-certs.XXXXXX")
  run age -d -i "${KEY}" -o "${PLAIN}/secrets.yaml" "${BUNDLE}"
  run "${here}/tofu.sh" talos state rm talos_machine_secrets.this
  if ! run "${here}/tofu.sh" talos import "${NODES_VAR[@]}" talos_machine_secrets.this "${PLAIN}/secrets.yaml"; then
    scrub
    PLAIN=""
    decline "the state has no machine secrets now: do not plan or apply the talos root; run make talos-secrets-import again, or restore ${STATE_FILE}.pre-import"
  fi
  scrub
  PLAIN=""
  ok "the bundle is imported into the talos root's state, the plaintext removed"
}

# --- rotate -----------------------------------------------------------------------------------------------------------------
do_rotate() {
  need_cmd talosctl age age-keygen yq tofu
  # Everything the steps after rotate-ca need is checked first: a rotated cluster with the old CAs in the bundle and the state is the failure to avoid.
  need_key
  need_runtime
  need_file "${TCFG}"
  need_file "${KCFG}"
  [[ -f "${STATE_FILE}" ]] || decline "${STATE_FILE} is missing: there is no talos state to put the new secrets into; nothing was changed"
  load_nodes
  first_cp
  step "keep the old configs (the drill proves they are refused, then deletes them)"
  run cp -p -- "${TCFG}" "${TCFG}.pre-rotate"
  run cp -p -- "${KCFG}" "${KCFG}.pre-rotate"
  run chmod 600 "${TCFG}.pre-rotate" "${KCFG}.pre-rotate"
  step "rotate the Talos and Kubernetes CAs"
  if ! (umask 077 && run "${TC[@]}" --nodes "${FIRST_IP}" --endpoints "${FIRST_IP}" rotate-ca --dry-run=false --talos=true --kubernetes=true \
    --with-docs=false --with-examples=false --control-plane-nodes "${csv}" --output "${state_dir}/talosconfig.new"); then
    decline "talosctl rotate-ca failed; nothing after it ran. ${TCFG}.pre-rotate and ${KCFG}.pre-rotate are the configs from before. If ${state_dir}/talosconfig.new exists, the cluster may accept only it now: try talosctl --talosconfig ${state_dir}/talosconfig.new version before running rotate again."
  fi
  run mv -- "${state_dir}/talosconfig.new" "${TCFG}"
  run chmod 600 "${TCFG}"
  step "fetch the kubeconfig again (the Kubernetes CA changed)"
  (umask 077 && run "${TC[@]}" --nodes "${FIRST_IP}" --endpoints "${FIRST_IP}" kubeconfig --force --merge=false "${KCFG}")
  run chmod 600 "${KCFG}"
  ok "the CAs are rotated; the new talosconfig and kubeconfig are in place"
  do_bundle
  do_import
  step "plan of the talos root (never applied here)"
  show "${here}/tofu.sh" talos plan -input=false -no-color "${NODES_VAR[@]}"
  if dry; then
    summary "dry run: nothing was changed"
    exit 0
  fi
  local out line add chg del
  out=$("${here}/tofu.sh" talos plan -input=false -no-color "${NODES_VAR[@]}" 2>&1) || decline "tofu plan of the talos root failed (its output is not printed)"
  if grep -q '^No changes' <<<"${out}"; then
    add=0 chg=0 del=0
  elif grep -qE '^Plan: [0-9]+ to add' <<<"${out}"; then
    line=$(grep -E '^Plan: [0-9]+ to add' <<<"${out}")
    add=$(sed -n 's/^Plan: \([0-9]*\) to add.*/\1/p' <<<"${line}")
    chg=$(sed -n 's/.* \([0-9]*\) to change.*/\1/p' <<<"${line}")
    del=$(sed -n 's/.* \([0-9]*\) to destroy.*/\1/p' <<<"${line}")
    [[ -n "${add}" && -n "${chg}" && -n "${del}" ]] || decline "the plan of the talos root is not understood: do not apply; read it by hand"
  elif grep -q '^Changes to Outputs' <<<"${out}"; then
    decline "talos plan after the rotation: no resource changes, but outputs change"
  else
    decline "the plan of the talos root is not understood: do not apply; read it by hand"
  fi
  if [[ "${add}${chg}${del}" == 000 ]]; then
    pass "talos plan after the rotation: ${add} to add, ${chg} to change, ${del} to destroy"
  else
    fail "talos plan after the rotation: ${add} to add, ${chg} to change, ${del} to destroy"
    # Only the resource header lines, never an attribute value: the drill needs to see which resources change.
    grep -E '^ *# .*(will be |must be replaced)' <<<"${out}" | sed 's/^ *//; s/^/  /' >&2 || true
  fi
  summary "the CAs are rotated and the bundle is re-imported"
}

# --- regain -----------------------------------------------------------------------------------------------------------------
do_regain() {
  need_cmd talosctl age yq
  need_key
  need_runtime
  need_bundle
  load_nodes
  local vip
  vip=$(sed -n '/^variable "vip"/,/^}/p' "${ORRERY_ROOT}/talos/variables.tf" | sed -n 's/^ *default *= *"\([^"]*\)".*/\1/p')
  [[ -n "${vip}" ]] || decline "no default for the vip variable in talos/variables.tf"
  PLAIN=$(mktemp -d "${XDG_RUNTIME_DIR}/orrery-certs.XXXXXX")
  step "decrypt the bundle, make a talosconfig from it"
  run age -d -i "${KEY}" -o "${PLAIN}/secrets.yaml" "${BUNDLE}"
  run talosctl gen config orrery "https://${vip}:6443" --with-secrets "${PLAIN}/secrets.yaml" -t talosconfig -o "${PLAIN}/talosconfig"
  run talosctl --talosconfig "${PLAIN}/talosconfig" config endpoint "${ips[@]}"
  run talosctl --talosconfig "${PLAIN}/talosconfig" config node "${ips[0]}"
  step "the new talosconfig must be accepted by a control plane before it is installed (a node may be down: they are tried in order)"
  local i answered=""
  for i in "${!ips[@]}"; do
    if run talosctl --talosconfig "${PLAIN}/talosconfig" --nodes "${ips[i]}" --endpoints "${ips[i]}" version >/dev/null 2>&1; then
      answered="${cps[i]}"
      break
    fi
  done
  if [[ -z "${answered}" ]]; then
    scrub
    PLAIN=""
    decline "the talosconfig made from the bundle is refused by every control plane (${cps[*]}): nothing was installed"
  fi
  ok "${answered} accepts the new talosconfig"
  PART="${TCFG}.part"
  (umask 077 && run cp -- "${PLAIN}/talosconfig" "${PART}")
  run mv -- "${PART}" "${TCFG}"
  PART=""
  run chmod 600 "${TCFG}"
  scrub
  PLAIN=""
  ok "${TCFG} is installed (mode 600), the plaintext removed"
}

# --- main -------------------------------------------------------------------------------------------------------------------
banner "certs ${sub}"
case "${sub}" in
  check)
    do_check
    ;;
  bundle)
    do_bundle
    summary "the secrets bundle is written"
    ;;
  import)
    confirm "This replaces talos_machine_secrets.this in the talos root's state with the bundle (the state is copied to talos.tfstate.pre-import first)."
    do_import
    summary "the bundle is imported"
    ;;
  rotate)
    confirm "This rotates the Talos and Kubernetes CAs of the cluster: every talosconfig and kubeconfig made before it stops working."
    do_rotate
    ;;
  regain)
    [[ ! -e "${TCFG}" ]] || decline "${TCFG} exists: move it away first"
    confirm "This makes a new talosconfig from the encrypted bundle and installs it at ${TCFG}."
    do_regain
    summary "a new talosconfig is installed"
    ;;
esac
