#!/usr/bin/env bash
# OpenBao's unseal key: 32 random bytes in the Secret openbao/openbao-unseal, and an age-encrypted copy outside the cluster.
# Usage: scripts/openbao-key.sh [-q] [-v] [-n] create | restore
# Environment: ORRERY_KUBECONFIG_FILE
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'EOS'
openbao-key.sh: the key that unseals OpenBao (a lab script: it needs the cluster and refuses to run in CI).

Usage: scripts/openbao-key.sh [-q] [-v] [-n] create | restore
       scripts/openbao-key.sh -h

create   make 32 random bytes, keep them age-encrypted (to the recipient of ~/.config/orrery/backup-age.key) in
         ~/.config/orrery/<env>/openbao-unseal.key.age (mode 600), and put them into the Secret openbao/openbao-unseal. It makes the
         namespace openbao if needed. It refuses when the Secret or the copy exists: a second key would lock the store out.
restore  put the kept key back into the Secret, after a rebuild. It refuses when the Secret exists.

There is no show: the value is never printed, never an argument of a command and never in a plain file. Keep a copy of the encrypted
file and of backup-age.key off this computer: without the key the store's data, and every snapshot of it, cannot be opened.

Environment:
  ORRERY_KUBECONFIG_FILE  the kubeconfig (default ~/.local/state/orrery/<env>/kubeconfig)
Examples:
  make openbao-keygen
  make openbao-key-restore
EOS
  help_common
}
parse_args "$@"
set -- "${args[@]}"
case "${1:-}" in
  create | restore) [[ $# -eq 1 ]] || usage_error "$1 takes no argument" ;;
  '') usage_error "a subcommand is required: create or restore" ;;
  *) usage_error "unknown subcommand: $1 (create or restore)" ;;
esac
cmd=$1
need_lab cluster
need_cmd kubectl age base64

KUBECONFIG_FILE="${ORRERY_KUBECONFIG_FILE:-$(orrery_state_dir)/kubeconfig}"
COPY="$(orrery_openbao_key_file)"
IDENTITY="$(orrery_config_dir)/backup-age.key"
readonly NAMESPACE=openbao SECRET=openbao-unseal

run_banner "openbao key ${cmd}"
banner "openbao key ${cmd}" "the unseal key of OpenBao"
need_cluster "${KUBECONFIG_FILE}"
use_kubeconfig "${KUBECONFIG_FILE}"
need_secret_file "${IDENTITY}" "make backup-keygen, or your copy from the password manager"
have=$(run_read "${KC[@]}" -n "${NAMESPACE}" get secret "${SECRET}" --ignore-not-found -o name) ||
  die "cannot read the namespace ${NAMESPACE}; nothing was changed"

# kept_key: the kept copy, decrypted, as base64 on stdout.
kept_key() { age -d -i "${IDENTITY}" "${COPY}" | base64 -w0; }
# is_key VALUE: the base64 of exactly 32 bytes.
is_key() { [[ "$1" =~ ^[A-Za-z0-9+/]{43}=$ ]]; }
namespace_manifest() {
  printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n  labels:\n    pod-security.kubernetes.io/enforce: restricted\n' "${NAMESPACE}"
}
# put_secret VALUE: the Secret from the base64 value. printf is a builtin: the value goes through a pipe, into no argument list.
put_secret() {
  run "${KC[@]}" apply --server-side --field-manager=orrery-gitops -f - < <(namespace_manifest)
  # never in a Velero backup: it would lie beside the data it opens
  printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: %s\n  namespace: %s\n  labels:\n    velero.io/exclude-from-backup: "true"\nimmutable: true\ntype: Opaque\ndata:\n  key: %s\n' \
    "${SECRET}" "${NAMESPACE}" "$1" | run "${KC[@]}" create -f -
}

if [[ "${cmd}" == create ]]; then
  [[ ! -e "${COPY}" ]] || _refuse "$(display_path "${COPY}") exists: no new key is made. To put the kept key into the cluster: scripts/openbao-key.sh restore"
  [[ -z "${have}" ]] || _refuse "the Secret ${NAMESPACE}/${SECRET} exists and $(display_path "${COPY}") does not: not replacing a key that may be in use"
  need_cmd age-keygen
  if dry; then
    summary "DRY_RUN: would write $(display_path "${COPY}") and the Secret ${NAMESPACE}/${SECRET}"
    exit 0
  fi
  recipient=$(age-keygen -y "${IDENTITY}") || die "cannot read the recipient of $(display_path "${IDENTITY}")"
  value=$(head -c 32 /dev/urandom | base64 -w0)
  is_key "${value}" || die "could not read 32 random bytes"
  # not registered for masking: nothing prints it, and under a run log the registration would write it to a file
  # the copy first: a Secret without a copy would be a key that a lost cluster takes with it
  (umask 077 && mkdir -p "$(dirname "${COPY}")")
  part="${COPY}.part"
  cleanup_add "${part}"
  (umask 077 && printf '%s' "${value}" | base64 -d | age -r "${recipient}" -o "${part}") || die "age could not encrypt the key; nothing was kept"
  chmod 600 "${part}"
  mv "${part}" "${COPY}"
  [[ "$(kept_key)" == "${value}" ]] || {
    rm -f "${COPY}"
    die "the encrypted copy does not decrypt to the key (is backup-age.key the right one?); nothing was kept"
  }
  put_secret "${value}" || die "the Secret was not made; the key is kept: run scripts/openbao-key.sh restore"
  pass "made the Secret ${NAMESPACE}/${SECRET} and kept $(display_path "${COPY}"); copy that file off this computer"
else
  [[ -f "${COPY}" ]] || _refuse "$(display_path "${COPY}") is missing: put your copy of it there, or for a new store: make openbao-keygen"
  [[ -z "${have}" ]] || _refuse "the Secret ${NAMESPACE}/${SECRET} exists: not replacing it"
  if dry; then
    summary "DRY_RUN: would put the kept key into the Secret ${NAMESPACE}/${SECRET}"
    exit 0
  fi
  value=$(kept_key) || die "cannot decrypt $(display_path "${COPY}") (is backup-age.key the key it was made with?)"
  is_key "${value}" || die "$(display_path "${COPY}") does not hold 32 bytes; nothing was changed"
  put_secret "${value}" || die "the Secret was not made"
  pass "put the kept key into the Secret ${NAMESPACE}/${SECRET}"
fi
summary
