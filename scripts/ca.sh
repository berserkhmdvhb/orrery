#!/usr/bin/env bash
# The lab CA's public certificate, from the cluster to a file the host can trust.
# The CA (gitops/gateway/ca.yaml) lives only in the cluster, so every install makes a new one: export it again after each gitops-up.
# Only the certificate is read: the Secret's ca.crt key (tls.crt when ca.crt is empty), never tls.key.
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'EOS'
ca.sh: export the lab CA certificate (a lab script: it needs the cluster and refuses to run in CI).

Usage: scripts/ca.sh [-q] export
       scripts/ca.sh -h

  export   write the public CA certificate (Secret cert-manager/orrery-ca, key ca.crt) to
           ~/.local/state/orrery/orrery-ca.crt (ORRERY_ENV=ovh: ~/.local/state/orrery/ovh), mode 644, through a temporary file and a rename; never the key

Environment:
  ORRERY_KUBECONFIG  the kubeconfig (default ~/.local/state/orrery/kubeconfig (ORRERY_ENV=ovh: ~/.local/state/orrery/ovh))
Examples:
  make ca-cert
  curl --cacert ~/.local/state/orrery/orrery-ca.crt https://app.orrery.test/
EOS
  help_common
}
parse_args "$@"
set -- "${ARGS[@]}"
[[ "${1:-}" == export ]] || usage_error "a subcommand is required: export"
[[ $# -eq 1 ]] || usage_error "no arguments expected after export"
require_lab cluster
need_cmd kubectl base64

KUBECONFIG_FILE="${ORRERY_KUBECONFIG:-$(orrery_state_dir)/kubeconfig}"
OUT="$(orrery_state_dir)/orrery-ca.crt"

# secret_key KEY: the base64 value of one key of the CA Secret, decoded (the certificate, which is public).
secret_key() {
  kubectl --kubeconfig "${KUBECONFIG_FILE}" -n cert-manager get secret orrery-ca -o "jsonpath={.data.$1}" | base64 -d
}

run_banner "ca export"
banner "ca export" "the lab CA certificate"
mkdir -p "$(dirname "${OUT}")"
tmp="$(mktemp "${OUT}.XXXXXX")"
cleanup_add "${tmp}"
secret_key 'ca\.crt' >"${tmp}" || die "cannot read the Secret cert-manager/orrery-ca (is the gateway Application Synced?)"
[[ -s "${tmp}" ]] || secret_key 'tls\.crt' >"${tmp}" || die "cannot read the Secret cert-manager/orrery-ca"
[[ -s "${tmp}" ]] || die "the Secret cert-manager/orrery-ca holds no certificate yet (is the gateway Application Healthy?)"
[[ "$(head -n 1 "${tmp}")" == "-----BEGIN CERTIFICATE-----" ]] || die "the Secret's data is not a PEM certificate"
if grep -q 'PRIVATE KEY' "${tmp}"; then die "the data holds a private key: nothing written"; fi
chmod 644 "${tmp}"
mv -f "${tmp}" "${OUT}"
pass "wrote the CA certificate to ${OUT}"
summary
