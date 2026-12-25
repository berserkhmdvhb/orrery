#!/usr/bin/env bash
# The lab's certificate authority in two levels: a root kept on this computer, and an intermediate whose key OpenBao makes and keeps.
# Usage: scripts/openbao-ca.sh [-q] [-v] [-n] create | install [--renew] | status | reissue
# Environment: ORRERY_KUBECONFIG_FILE, ORRERY_REISSUE_TIMEOUT_SECONDS
# Exit codes: 0 done, 1 failed or the intermediate ends soon, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# A trace would print the root key or the token, and allexport would put each into the environment of every tool.
set +x +a
export -n SHELLOPTS BASHOPTS
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  cat <<'EOS'
openbao-ca.sh: the certificate authority of OpenBao (a lab script: it needs the cluster for all but create, and refuses to run in CI).

Usage: scripts/openbao-ca.sh [-q] [-v] [-n] create | install [--renew] | status | reissue
       scripts/openbao-ca.sh -h

create   on this computer only: make the root CA (ECDSA P-256, 10 years, one level below it). Its certificate goes to
         ~/.config/orrery/<env>/openbao-ca-root.crt, its key age-encrypted (to the recipient of ~/.config/orrery/backup-age.key)
         to openbao-ca-root.key.age beside it (mode 600). It refuses when either file exists. The root carries the same name
         constraints as the intermediate below.
install  set OpenBao up to sign the lab's certificates, and write only what is missing or differs: the pki engine; an
         intermediate CA (the key is made inside OpenBao; its request is checked and signed here with the root; 2 years, no CA
         below it, server use, names under orrery.test only, no IP address, no mailbox); the role orrery-gateway (90 days at
         most); and the policy and login issuer-cert-manager for cert-manager.
         --renew makes a second intermediate and signs with it from now on; the old one stays.
status   the dates of the root, the intermediates and the Gateway's certificate, who signed that one, and whether it comes from
         OpenBao. It exits 1 when there is no intermediate or the one in use has under 120 days left.
reissue  have cert-manager make the Gateway's certificate again, now, with a new key, and check it: the signer is the one the
         ClusterIssuer orrery-ca names (OpenBao's intermediate; after the way back, the lab CA), and it verifies against that CA.
         cert-manager does not do this by itself when only the issuer changed. It stops before it changes anything when the issuer
         is not Ready. The old certificate is served until the new one is there. Running it again makes one more.

The key of the root is needed only when an intermediate is signed: install with nothing to sign, and status, need only the
root's certificate. So the key and backup-age.key may be kept off this computer.

The key of the root is never printed, never an argument of a command, never in a plain file and never in the cluster. install and
status log in as the administrator (scripts/openbao.sh login) and revoke the token at the end.

Environment:
  ORRERY_KUBECONFIG_FILE  the kubeconfig (default ~/.local/state/orrery/<env>/kubeconfig)
  ORRERY_REISSUE_TIMEOUT_SECONDS  seconds reissue waits for the new certificate (default 120)
Exit codes:
  0    done
  1    something failed, or status: no intermediate, or it ends within 120 days
  2    misuse, or a guard refused (a file exists or is missing)
  127  a tool is missing
Examples:
  make openbao-ca-keygen
  make openbao-ca-install
  make openbao-ca-status
  make openbao-ca-reissue
EOS
  help_common
}
parse_args "$@"
set -- "${args[@]}"
# `session install|status` is this script again, run by `openbao.sh login` with the token in its environment.
inside=''
if [[ "${1:-}" == session ]]; then
  inside=1
  shift
fi
renew=''
case "${1:-}" in
  create | status | reissue) [[ $# -eq 1 ]] || usage_error "$1 takes no argument" ;;
  install)
    [[ $# -eq 1 || ($# -eq 2 && "$2" == --renew) ]] || usage_error "install takes only --renew"
    [[ $# -eq 1 ]] || renew=1
    ;;
  '') usage_error "a subcommand is required: create, install, status or reissue" ;;
  *) usage_error "unknown subcommand: $1 (create, install, status or reissue)" ;;
esac
cmd=$1
need_lab cluster
need_cmd openssl base64

ROOT_KEY="$(orrery_openbao_ca_key_file)"
ROOT_CERT="$(orrery_openbao_ca_cert_file)"
IDENTITY="$(orrery_config_dir)/backup-age.key"
readonly DOMAIN=orrery.test ROLE=orrery-gateway POLICY=issuer-cert-manager
# 90 days, the longest certificate; 2 years, the intermediate; 10 years, the root
readonly LEAF_SECONDS=7776000 INTERMEDIATE_DAYS=730 ROOT_DAYS=3650 WARN_DAYS=120

# root_key: the root key, decrypted, on stdout. It is never registered for masking: nothing prints it, and under a run log the
# registration would write it to a file.
root_key() { age -d -i "${IDENTITY}" "${ROOT_KEY}"; }
# The names a certificate of this CA may hold, checked by whoever verifies it. The one mailbox host is a made-up one: it closes
# mailbox names, which OpenBao's role cannot refuse.
readonly NAME_CONSTRAINTS="nameConstraints=critical,permitted;DNS:${DOMAIN},permitted;email:orrery.invalid,excluded;IP:0.0.0.0/0.0.0.0,excluded;IP:0:0:0:0:0:0:0:0/0:0:0:0:0:0:0:0"

# --- create: on this computer only ---------------------------------------------------------------------------------------------
create() {
  local key recipient cert_part="${ROOT_CERT}.part" key_part="${ROOT_KEY}.part" config half
  if half=$(orrery_openbao_ca_half); then _refuse "${half}"; fi
  [[ ! -e "${ROOT_KEY}" && ! -e "${ROOT_CERT}" ]] ||
    _refuse "$(display_path "${ROOT_KEY}") or $(display_path "${ROOT_CERT}") exists: no second root is made"
  need_cmd age age-keygen
  need_secret_file "${IDENTITY}" "make backup-keygen, or your copy from the password manager"
  if dry; then
    summary "DRY_RUN: would write $(display_path "${ROOT_KEY}") and $(display_path "${ROOT_CERT}")"
    exit 0
  fi
  env_lock openbao-ca-create
  recipient=$(age-keygen -y "${IDENTITY}") || die "cannot read the recipient of $(display_path "${IDENTITY}")"
  key=$(openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256) || die "openssl made no key; nothing was kept"
  (umask 077 && mkdir -p "$(dirname "${ROOT_KEY}")")
  cleanup_add "${key_part}" "${cert_part}"
  # printf is a builtin: the key goes through pipes, into no argument list and no plain file
  (umask 077 && printf '%s\n' "${key}" | age -r "${recipient}" -o "${key_part}") || die "age could not encrypt the key; nothing was kept"
  chmod 600 "${key_part}"
  [[ "$(age -d -i "${IDENTITY}" "${key_part}")" == "${key}" ]] ||
    die "the encrypted copy does not decrypt to the key (is backup-age.key the right one?); nothing was kept"
  config=$'[req]\ndistinguished_name=dn\n[dn]\n[ca]\nbasicConstraints=critical,CA:TRUE,pathlen:1\nkeyUsage=critical,keyCertSign,cRLSign\nsubjectKeyIdentifier=hash'$'\n'"${NAME_CONSTRAINTS}"
  openssl req -x509 -new -key <(printf '%s\n' "${key}") -days "${ROOT_DAYS}" -subj "/CN=orrery OpenBao root CA (${ORRERY_ENV})" \
    -config <(printf '%s\n' "${config}") -extensions ca -out "${cert_part}" || die "openssl made no certificate; nothing was kept"
  chmod 644 "${cert_part}"
  # the certificate first: a run cut off here leaves a certificate and no key, never a key that looks like a whole root
  mv "${cert_part}" "${ROOT_CERT}"
  mv "${key_part}" "${ROOT_KEY}"
  pass "made the root CA: $(display_path "${ROOT_CERT}") and its encrypted key $(display_path "${ROOT_KEY}"); copy both off this computer"
}

# --- inside the session: OpenBao's API with the administrator's token ------------------------------------------------------------
code='' reply='' token='' written=0
# api METHOD PATH [BODY]: one request; sets code and reply. The body holds no secret; it and the token go in by pipes.
api() {
  local out data=()
  [[ $# -lt 3 ]] || data=(--data-binary @-)
  ! is_on ORRERY_VERBOSE || info "request: $1 $2"
  # not wrapped: ORRERY_VERBOSE shows the request above; the command holds only pipes and file names
  out=$(printf '%s' "${3:-}" | curl -q -sS --noproxy '*' --proto '=https' --cacert "${BAO_CACERT}" --connect-timeout 10 --max-time 30 \
    -X "$1" -H @<(printf 'X-Vault-Token: %s\n' "${token}") "${data[@]}" -w '\n%{http_code}' "${BAO_ADDR}/v1/$2") ||
    die "OpenBao did not answer ($1 $2); run the command again"
  code=${out##*$'\n'}
  reply=${out%$'\n'*}
}
# read_at PATH: a GET; status 0 with the reply, 1 when there is nothing there.
read_at() {
  api GET "$1"
  case "${code}" in
    200) ;;
    404) return 1 ;;
    *) die "cannot read $1: OpenBao answered ${code}" ;;
  esac
}
# write WHAT PATH BODY: a POST, and one line that says what was written.
write() {
  api POST "$2" "$3"
  [[ "${code}" == 200 || "${code}" == 204 ]] || die "writing $1: OpenBao answered ${code}: $(jq -c '.errors // empty' <<<"${reply}")"
  written=$((written + 1))
  info "wrote $1"
}
# same WANT: every field of the JSON WANT has that value in the last reply's data.
same() { jq -e --argjson want "$1" '.data as $have | $want | to_entries | all(.value == $have[.key])' <<<"${reply}" >/dev/null; }
# ensure WHAT PATH BODY [WANT]: write BODY to PATH when PATH does not hold WANT (default: BODY).
ensure() {
  if read_at "$2" && same "${4:-$3}"; then return 0; fi
  write "$1" "$2" "$3"
}

# ends CERT: notAfter of the PEM certificate, as `2027-01-02 03:04:05Z` (sorts as text).
ends() { local out && out=$(openssl x509 -noout -enddate -dateopt iso_8601 <<<"$1") && printf '%s\n' "${out#notAfter=}"; }
# under_root CERT: CERT is valid under the root now.
under_root() { openssl verify -CAfile "${ROOT_CERT}" <(printf '%s\n' "$1") >/dev/null 2>&1; }

# our_issuers: ids, default_id and newest: the intermediate of this root (with a key in OpenBao, still valid) that ends last.
our_issuers() {
  local id cert end last=''
  default_id='' newest=''
  read_at pki/config/issuers && default_id=$(jq -r '.data.default // ""' <<<"${reply}")
  ids=()
  api GET 'pki/issuers?list=true'
  case "${code}" in
    200) mapfile -t ids < <(jq -r '.data.keys[]' <<<"${reply}") ;;
    404) ;;
    *) die "cannot list the issuers: OpenBao answered ${code}" ;;
  esac
  for id in "${ids[@]}"; do
    read_at "pki/issuer/${id}" || die "cannot read the issuer ${id}"
    [[ -n "$(jq -r '.data.key_id // ""' <<<"${reply}")" ]] || continue
    cert=$(jq -r '.data.certificate' <<<"${reply}")
    under_root "${cert}" || continue
    end=$(ends "${cert}")
    if [[ "${end}" > "${last}" ]]; then last=${end} newest=${id}; fi
  done
}

# make_intermediate: the key is made inside OpenBao; only its request comes out. It is checked, signed with the root, given back,
# read again and verified. Sets newest.
make_intermediate() {
  local cn="orrery OpenBao intermediate CA (${ORRERY_ENV})" csr key_id subject text signature cert key extensions serial got
  local again='make openbao-ca-install'
  [[ -z "${renew}" ]] || again='scripts/openbao-ca.sh install --renew'
  # the root key, and only now: asked for, decrypted and matched with the certificate before OpenBao makes a key
  [[ -f "${ROOT_KEY}" ]] ||
    _refuse "a new intermediate is needed and the root key is not here: $(orrery_openbao_ca_half). Then run: ${again}"
  need_cmd age
  need_secret_file "${IDENTITY}" "your copy from the password manager"
  key=$(root_key) || die "cannot decrypt $(display_path "${ROOT_KEY}") (is backup-age.key the key it was made with?)"
  [[ "$(openssl pkey -pubout < <(printf '%s\n' "${key}"))" == "$(openssl x509 -noout -pubkey -in "${ROOT_CERT}")" ]] ||
    die "$(display_path "${ROOT_KEY}") is not the key of $(display_path "${ROOT_CERT}"); nothing was signed"
  openssl x509 -noout -in "${ROOT_CERT}" -checkend $((INTERMEDIATE_DAYS * 86400)) >/dev/null ||
    die "the root ends before a new intermediate would (docs/operations/openbao.md, \"A new root\"); nothing was signed"
  api POST pki/intermediate/generate/internal "$(jq -n --arg cn "${cn}" '{common_name: $cn, key_type: "ec", key_bits: 256}')"
  [[ "${code}" == 200 ]] || die "OpenBao made no key: ${code}"
  csr=$(jq -r '.data.csr' <<<"${reply}")
  key_id=$(jq -r '.data.key_id' <<<"${reply}")
  subject=$(openssl req -noout -subject -nameopt RFC2253 <<<"${csr}") || die "OpenBao's request is not a CSR; it is not signed"
  text=$(openssl req -noout -text <<<"${csr}")
  # the words count, not the exit code: openssl 3.0 exits 0 for a bad signature
  signature=$(openssl req -noout -verify <<<"${csr}" 2>&1) || true
  if [[ "${subject}" != "subject=CN=${cn}" || "${text}" != *'ASN1 OID: prime256v1'* || "${text}" == *'X509v3 '* ||
    "$(grep -c 'BEGIN CERTIFICATE REQUEST' <<<"${csr}")" != 1 || "${signature}" != *'verify OK'* ]]; then
    die "OpenBao's request is not the one asked for (name, key, extensions or signature): it is not signed"
  fi
  # every extension comes from here: none is taken from the request
  extensions="basicConstraints=critical,CA:TRUE,pathlen:0
keyUsage=critical,keyCertSign,cRLSign
extendedKeyUsage=serverAuth
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
${NAME_CONSTRAINTS}"
  serial=$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')
  cert=$(openssl x509 -req -CA "${ROOT_CERT}" -CAkey <(printf '%s\n' "${key}") -set_serial "0x${serial}" -days "${INTERMEDIATE_DAYS}" \
    -extfile <(printf '%s\n' "${extensions}") <<<"${csr}" 2>/dev/null) || die "openssl did not sign the request with the root"
  key=''
  under_root "${cert}" || die "the signed intermediate does not verify against the root; OpenBao got nothing"
  # the root with it, so a certificate's chain ends at the root (cert-manager puts that into ca.crt)
  write "the intermediate CA" pki/intermediate/set-signed "$(printf '%s\n%s\n' "${cert}" "$(<"${ROOT_CERT}")" | jq -Rs '{certificate: .}')"
  newest=$(jq -r --arg key "${key_id}" '.data.mapping | to_entries[] | select(.value == $key) | .key' <<<"${reply}")
  [[ -n "${newest}" ]] || die "OpenBao did not take the intermediate for its key"
  read_at "pki/issuer/${newest}" || die "cannot read the new intermediate back"
  got=$(jq -r '.data.certificate' <<<"${reply}")
  if [[ "$(openssl x509 -noout -fingerprint -sha256 <<<"${got}")" != "$(openssl x509 -noout -fingerprint -sha256 <<<"${cert}")" ]] ||
    ! under_root "${got}"; then
    die "what OpenBao holds is not the signed intermediate, or does not verify against the root"
  fi
}

install() {
  local ids default_id newest role auth policy
  env_lock openbao-ca-install
  read_at sys/mounts || die "cannot list the engines"
  jq -e '.data["pki/"]' <<<"${reply}" >/dev/null || write "the pki engine" sys/mounts/pki '{"type":"pki"}'
  # without it the engine cuts every certificate to 32 days
  ensure "the engine's longest lifetime (90 days)" sys/mounts/pki/tune "{\"max_lease_ttl\": ${LEAF_SECONDS}}"
  our_issuers
  if [[ -n "${renew}" || -z "${newest}" ]]; then make_intermediate; fi
  [[ "${default_id}" == "${newest}" ]] ||
    write "the default issuer" pki/config/issuers "$(jq -n --arg id "${newest}" '{default: $id}')"
  # not_after_bound and not_before_bound: a request could otherwise name its own end, past max_ttl
  role=$(jq -n --arg domain "${DOMAIN}" --argjson ttl "${LEAF_SECONDS}" '{allowed_domains: [$domain], allow_bare_domains: true,
    allow_subdomains: true, allow_wildcard_certificates: true, allow_glob_domains: false, allow_any_name: false,
    allow_ip_sans: false, allow_localhost: false, allowed_uri_sans: [], allowed_other_sans: [], enforce_hostnames: true,
    require_cn: false, server_flag: true, client_flag: false, code_signing_flag: false, email_protection_flag: false,
    key_type: "ec", key_bits: 256, ttl: $ttl, max_ttl: $ttl, not_after_bound: "forbid", not_before_bound: "forbid",
    cn_validations: ["hostname"], issuer_ref: "default", ext_key_usage: [], ext_key_usage_oids: [], not_after: "",
    allowed_serial_numbers: [], policy_identifiers: []}')
  ensure "the role ${ROLE}" "pki/roles/${ROLE}" "${role}"
  policy="path \"pki/sign/${ROLE}\" { capabilities = [\"update\"] }"
  ensure "the policy ${POLICY}" "sys/policies/acl/${POLICY}" "$(jq -n --arg p "${policy}" '{policy: $p}')"
  # the audience cert-manager 1.21 puts into the token of a ClusterIssuer: vault://<its name>
  auth=$(jq -n --arg policy "${POLICY}" '{bound_service_account_names: ["openbao-issuer"], bound_service_account_namespaces: ["cert-manager"],
    bound_service_account_namespace_selector: "", audience: "vault://orrery-ca", token_policies: [$policy], token_no_default_policy: true, token_ttl: 600, token_max_ttl: 600}')
  ensure "the login ${POLICY}" "auth/kubernetes/role/${POLICY}" "${auth}"
  if [[ "${written}" == 0 ]]; then
    pass "OpenBao signs for ${DOMAIN}: nothing to write"
  else
    pass "OpenBao signs for ${DOMAIN} (${written} written now)"
  fi
}

# --- the Gateway's certificate ----------------------------------------------------------------------------------------------------
# gateway_chain: tls.crt of its Secret: the certificate, then the intermediate when OpenBao signed it. Empty without the Secret.
gateway_chain() {
  run_read "${KC[@]}" -n gateway-system get secret orrery-gateway-tls --ignore-not-found -o 'jsonpath={.data.tls\.crt}' | base64 -d ||
    die "cannot read the Secret gateway-system/orrery-gateway-tls"
}
# signer CHAIN: the name of the CA that signed the first certificate of CHAIN.
signer() { openssl x509 -noout -issuer -nameopt RFC2253 <<<"$1" | sed 's/^issuer=//'; }
# chains_to CA_FILE CHAIN: a client that trusts only CA_FILE accepts CHAIN for the lab's domain, now.
chains_to() {
  openssl verify -no-CApath -no-CAstore -CAfile "$1" -untrusted <(printf '%s\n' "$2") -verify_hostname "${DOMAIN}" \
    <(printf '%s\n' "$2") >/dev/null 2>&1
}

# reissue: see the help. The condition Issuing is what cert-manager's own `cmctl renew` sets; its controller does the rest.
reissue() {
  local issuer ca want ready chain now before revision issuing failed deadline
  local cert=(-n gateway-system get certificates.cert-manager.io orrery-gateway-tls -o json)
  issuer=$(run_read "${KC[@]}" get clusterissuers.cert-manager.io orrery-ca -o json) || die "cannot read the ClusterIssuer orrery-ca"
  # a Ready that is older than the last change of the issuer says nothing about it
  ready=$(jq -r '.metadata.generation as $g | [.status.conditions[]? | select(.type == "Ready")][0] |
    if . == null or (.observedGeneration // 0) != $g then "not looked at yet" elif .status == "True" then "yes" else .message end' <<<"${issuer}")
  [[ "${ready}" == yes ]] ||
    die "the ClusterIssuer orrery-ca is not Ready: ${ready}. Nothing was changed; the Gateway keeps its certificate (docs/operations/troubleshooting.md, 'A certificate is not Ready')"
  if jq -e '.spec.vault' <<<"${issuer}" >/dev/null; then
    ca=${ROOT_CERT} want="CN=orrery OpenBao intermediate CA (${ORRERY_ENV})"
  else
    ca=$(make_private_dir)
    cleanup_add "${ca}"
    ca+=/lab-ca.crt
    run_read "${KC[@]}" -n cert-manager get secret orrery-ca -o 'jsonpath={.data.tls\.crt}' | base64 -d >"${ca}" || die "cannot read the Secret cert-manager/orrery-ca"
    want=$(openssl x509 -noout -subject -nameopt RFC2253 -in "${ca}" | sed 's/^subject=//') || die "the Secret cert-manager/orrery-ca holds no certificate"
  fi
  if dry; then
    summary "DRY_RUN: would make the Gateway's certificate again, signed by ${want}"
    exit 0
  fi
  env_lock openbao-ca-reissue
  now=$(run_read "${KC[@]}" "${cert[@]}") || die "cannot read the Certificate gateway-system/orrery-gateway-tls"
  before=$(jq -r '.status.revision // 0' <<<"${now}")
  issuing='any(.status.conditions[]?; .type == "Issuing" and .status == "True")'
  if jq -e "${issuing}" <<<"${now}" >/dev/null; then
    info "cert-manager is already making a new one: waiting for it"
  else
    run "${KC[@]}" -n gateway-system patch certificates.cert-manager.io orrery-gateway-tls --subresource=status --type=merge \
      --patch-file /dev/stdin >/dev/null < <(jq -c --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
      {metadata: {resourceVersion: .metadata.resourceVersion}, status: {conditions: ([.status.conditions[]? | select(.type != "Issuing")] + [{type: "Issuing", status: "True",
        reason: "ManuallyTriggered", message: "asked for by openbao-ca.sh reissue", lastTransitionTime: $at, observedGeneration: .metadata.generation}])}}' <<<"${now}") ||
      die "cert-manager was not asked for a new certificate; nothing was changed. Run the command again"
  fi
  deadline=$((SECONDS + ${ORRERY_REISSUE_TIMEOUT_SECONDS:-120}))
  while :; do
    now=$(run_read "${KC[@]}" "${cert[@]}") || now='{}'
    revision=$(jq -r '.status.revision // 0' <<<"${now}")
    [[ "${revision}" -le "${before}" ]] || break
    failed=$(jq -r '[.status.conditions[]? | select(.type == "Issuing" and .status == "False")][0].message // ""' <<<"${now}")
    [[ -z "${failed}" ]] || die "the certificate could not be made: ${failed}. The Gateway keeps the old one"
    [[ "${SECONDS}" -lt "${deadline}" ]] ||
      die "no new certificate after ${ORRERY_REISSUE_TIMEOUT_SECONDS:-120}s. The Gateway keeps the old one: kubectl -n gateway-system describe certificaterequest"
    sleep 1
  done
  chain=$(gateway_chain)
  dated "leaf gateway-system/orrery-gateway-tls" "${chain}"
  if [[ "$(signer "${chain}")" == "${want}" ]]; then pass "signed by ${want}"; else fail "signed by $(signer "${chain}"), not by ${want}"; fi
  if chains_to "${ca}" "${chain}"; then
    pass "it verifies for ${DOMAIN} against $(openssl x509 -noout -subject -nameopt RFC2253 -in "${ca}" | sed 's/^subject=//')"
  else
    fail "it does not verify for ${DOMAIN} against $(display_path "${ca}")"
  fi
}

# dated NAME CERT: one line with the certificate's dates.
dated() {
  local from
  from=$(openssl x509 -noout -startdate -dateopt iso_8601 <<<"$2")
  printf '%s: from %s, ends %s\n' "$1" "${from#notBefore=}" "$(ends "$2")"
}
status() {
  local ids default_id newest id cert leaf bad=''
  dated root "$(<"${ROOT_CERT}")"
  read_at sys/mounts || die "cannot list the engines"
  ids=() default_id=''
  if jq -e '.data["pki/"]' <<<"${reply}" >/dev/null; then our_issuers; fi
  for id in "${ids[@]}"; do
    read_at "pki/issuer/${id}" || die "cannot read the issuer ${id}"
    [[ -n "$(jq -r '.data.key_id // ""' <<<"${reply}")" ]] || continue
    cert=$(jq -r '.data.certificate' <<<"${reply}")
    if [[ "${id}" != "${default_id}" ]]; then
      dated "intermediate (old, ${id})" "${cert}"
      continue
    fi
    dated "intermediate (default)" "${cert}"
    bad=no
    openssl x509 -noout -checkend $((WARN_DAYS * 86400)) <<<"${cert}" >/dev/null || bad=soon
  done
  leaf=$(gateway_chain)
  if [[ -n "${leaf}" ]]; then
    dated "leaf gateway-system/orrery-gateway-tls" "${leaf}"
    printf '  signed by %s\n' "$(signer "${leaf}")"
    if chains_to "${ROOT_CERT}" "${leaf}"; then
      printf "  it comes from OpenBao\n"
    else
      printf "  it does not come from OpenBao\n"
    fi
  else
    info "no certificate in the Secret gateway-system/orrery-gateway-tls"
  fi
  case "${bad}" in
    no) pass "the intermediate has over ${WARN_DAYS} days left" ;;
    soon) fail "the intermediate has under ${WARN_DAYS} days left: make openbao-ca-install, then scripts/openbao-ca.sh install --renew" ;;
    *) fail "there is no intermediate in use: make openbao-ca-install" ;;
  esac
}

# --- the subcommands ------------------------------------------------------------------------------------------------------------
run_banner "openbao ca ${cmd}"
if [[ "${cmd}" == create ]]; then
  create
  summary
  exit 0
fi
# the files are asked for before anything is called
if [[ ! -f "${ROOT_CERT}" ]]; then
  if half=$(orrery_openbao_ca_half); then _refuse "${half}"; fi
  _refuse "$(display_path "${ROOT_CERT}") is missing: make openbao-ca-keygen (or put your copy there)"
fi
need_cmd kubectl curl jq od
KUBECONFIG_FILE="${ORRERY_KUBECONFIG_FILE:-$(orrery_state_dir)/kubeconfig}"
if [[ "${cmd}" == reissue ]]; then
  [[ -z "${inside}" ]] || usage_error "session is not run by hand"
  need_cluster "${KUBECONFIG_FILE}"
  use_kubeconfig "${KUBECONFIG_FILE}"
  reissue
  summary
  exit 0
fi
if [[ -z "${inside}" ]]; then
  if dry; then
    summary "DRY_RUN: ${cmd} would log in to OpenBao: nothing was called"
    exit 0
  fi
  exec "${here}/openbao.sh" login -- "${here}/openbao-ca.sh" session "${cmd}" ${renew:+--renew}
fi
[[ -n "${BAO_TOKEN:-}" && -n "${BAO_ADDR:-}" && -n "${BAO_CACERT:-}" ]] || usage_error "session is not run by hand"
# out of the environment: openssl, age and jq do not need it
token=${BAO_TOKEN}
unset BAO_TOKEN
redaction::add "${token}"
need_cluster "${KUBECONFIG_FILE}"
use_kubeconfig "${KUBECONFIG_FILE}"
"${cmd}"
summary
