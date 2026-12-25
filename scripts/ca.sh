#!/usr/bin/env bash
# The CA certificates a client of the Gateway needs, in one file the host can trust.
# The lab CA (gitops/gateway/ca.yaml) lives only in the cluster, so every install makes a new one: export again after each gitops-up.
# Only certificates are read: a Secret's ca.crt or tls.crt, never tls.key.
# Usage: scripts/ca.sh [-q] export
# Environment: ORRERY_KUBECONFIG_FILE
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'EOS'
ca.sh: export the CA certificates of the Gateway (a lab script: it needs the cluster and refuses to run in CI).

Usage: scripts/ca.sh [-q] export
       scripts/ca.sh -h

  export   write the public CA certificates to ~/.local/state/orrery/<env>/orrery-ca.crt, mode 644, through a temporary file and a
           rename; never a key: the lab CA (Secret cert-manager/orrery-ca) and, when it exists, the root of OpenBao's CA
           (~/.config/orrery/<env>/openbao-ca-root.crt). With that root, the lab CA is left out as soon as it signs nothing but
           OpenBao's own certificate. The last line says which certificates the file holds

Environment:
  ORRERY_KUBECONFIG_FILE  the kubeconfig (default ~/.local/state/orrery/<env>/kubeconfig)
Examples:
  make ca-export
  curl --cacert ~/.local/state/orrery/local/orrery-ca.crt https://app.orrery.test/
EOS
  help_common
}
parse_args "$@"
set -- "${args[@]}"
[[ "${1:-}" == export ]] || usage_error "a subcommand is required: export"
[[ $# -eq 1 ]] || usage_error "no arguments expected after export"
need_lab cluster
need_cmd kubectl base64 openssl

KUBECONFIG_FILE="${ORRERY_KUBECONFIG_FILE:-$(orrery_state_dir)/kubeconfig}"
OUT="$(orrery_state_dir)/orrery-ca.crt"
need_cluster "${KUBECONFIG_FILE}"
use_kubeconfig "${KUBECONFIG_FILE}"

# secret_key KEY: the base64 value of one key of the CA Secret, decoded (the certificate, which is public).
secret_key() {
  run_read "${KC[@]}" -n cert-manager get secret orrery-ca -o "jsonpath={.data.$1}" | base64 -d
}

# lab_ca_in_use LAB: does the lab CA (the PEM file LAB) sign the certificate of any Certificate but its own and OpenBao's? Also yes when
# the issuer orrery-ca names it (the next certificate comes from it), and for a Certificate whose Secret is not there yet: leaving the lab
# CA out too early breaks clients, keeping it does not.
lab_ca_in_use() {
  local list namespace secret leaf issuer
  issuer=$(run_read "${KC[@]}" get clusterissuer orrery-ca -o 'jsonpath={.spec.ca.secretName}') ||
    die "cannot read the ClusterIssuer orrery-ca; nothing written"
  [[ -z "${issuer}" ]] || return 0
  list=$(run_read "${KC[@]}" get certificates.cert-manager.io -A -o 'jsonpath={range .items[*]}{.metadata.namespace} {.spec.secretName}{"\n"}{end}') ||
    die "cannot list the Certificates; nothing written"
  while read -r namespace secret; do
    case "${namespace}/${secret}" in / | cert-manager/orrery-ca | openbao/openbao-tls) continue ;; esac
    leaf=$(run_read "${KC[@]}" -n "${namespace}" get secret "${secret}" --ignore-not-found -o 'jsonpath={.data.tls\.crt}' | base64 -d) ||
      die "cannot read the Secret ${namespace}/${secret}; nothing written"
    [[ -n "${leaf}" ]] || return 0
    ! openssl verify -no-CApath -no-CAstore -no_check_time -CAfile "$1" <(printf '%s\n' "${leaf}") >/dev/null 2>&1 || return 0
  done <<<"${list}"
  return 1
}

# name_of FILE: the common name of the certificate in the PEM file FILE.
name_of() {
  local subject
  subject=$(openssl x509 -noout -subject -nameopt multiline -in "$1" 2>/dev/null) && sed -n 's/^ *commonName *= //p' <<<"${subject}"
}

run_banner "ca export"
banner "ca export" "the CA certificates that clients of the Gateway trust"
mkdir -p "$(dirname "${OUT}")"
tmp="$(mktemp "${OUT}.XXXXXX")"
cleanup_add "${tmp}"
secret_key 'ca\.crt' >"${tmp}" || die "cannot read the Secret cert-manager/orrery-ca (is the gateway Application Synced?)"
[[ -s "${tmp}" ]] || secret_key 'tls\.crt' >"${tmp}" || die "cannot read the Secret cert-manager/orrery-ca"
[[ -s "${tmp}" ]] || die "the Secret cert-manager/orrery-ca holds no certificate yet (is the gateway Application Healthy?)"
names=("$(name_of "${tmp}")") || die "the Secret's data is not a PEM certificate"
root="$(orrery_openbao_ca_cert_file)"
if [[ -f "${root}" ]]; then
  if ! lab_ca_in_use "${tmp}"; then
    info "${names[0]} is left out: it signs only OpenBao's own certificate now"
    names=()
    : >"${tmp}"
  fi
  names+=("$(name_of "${root}")") || die "$(display_path "${root}") is not a PEM certificate"
  printf '%s\n' "$(<"${root}")" >>"${tmp}"
fi
if grep -q 'PRIVATE KEY' "${tmp}"; then die "the data holds a private key: nothing written"; fi
chmod 644 "${tmp}"
mv -f "${tmp}" "${OUT}"
if [[ ${#names[@]} == 1 ]]; then what="1 CA certificate (${names[0]})"; else what="2 CA certificates (${names[0]}; ${names[1]})"; fi
pass "wrote ${what} to ${OUT}"
summary
