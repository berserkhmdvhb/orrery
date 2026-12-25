#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016,SC2030,SC2031 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# scripts/openbao-ca.sh: the root CA on this computer and the intermediate CA inside OpenBao. Real openssl, a stub age (as in
# openbao-key.bats), the stand-in OpenBao (tests/stubs/openbao/openbao_server.py) and a stub kubectl. No cluster, no real key.

load lib/stub-path

setup_file() {
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj /CN=stub -addext subjectAltName=IP:127.0.0.1 \
    -keyout "${BATS_FILE_TMPDIR}/tls.key" -out "${BATS_FILE_TMPDIR}/tls.crt" 2>/dev/null
}

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  S="${ROOT}/scripts/openbao-ca.sh"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_ENV ORRERY_YES ORRERY_BANNER_SHOWN ORRERY_RUN_ID ORRERY_MAKE_TARGET
  export HOME="${BATS_TEST_TMPDIR}/home" TMPDIR="${BATS_TEST_TMPDIR}/tmp" XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run" ORRERY_BANNER=off
  export STUB_BAO_DIR="${BATS_TEST_TMPDIR}/bao" STUB_BAO_CERT_FILE="${BATS_FILE_TMPDIR}/tls.crt" STUB_BAO_KEY_FILE="${BATS_FILE_TMPDIR}/tls.key"
  export STUB_SERVER="${BATS_TEST_DIRNAME}/stubs/openbao/openbao_server.py"
  export ORRERY_KUBECONFIG_FILE="${BATS_TEST_TMPDIR}/kubeconfig"
  ARGS="${BATS_TEST_TMPDIR}/args"
  export ARGS
  CA_KEY="${HOME}/.config/orrery/local/openbao-ca-root.key.age"
  CA_CRT="${HOME}/.config/orrery/local/openbao-ca-root.crt"
  local bin="${BATS_TEST_TMPDIR}/bin" tool
  mkdir -p "${HOME}/.config/orrery" "${TMPDIR}" "${XDG_RUNTIME_DIR}" "${STUB_BAO_DIR}" "${bin}"
  chmod 700 "${XDG_RUNTIME_DIR}"
  : >"${ORRERY_KUBECONFIG_FILE}"
  : >"${ARGS}"
  printf 'made-up identity\n' >"${HOME}/.config/orrery/backup-age.key"
  chmod 600 "${HOME}/.config/orrery/backup-age.key"
  cat >"${bin}/kubectl" <<EOS
#!/bin/bash
printf 'kubectl %s\n' "\$*" >>"\${ARGS}"
case " \$* " in
  *" get --raw /readyz "*) echo ok ;;
  *" get configmap openbao-ca "*) cat "${BATS_FILE_TMPDIR}/tls.crt" ;;
  *" get secret orrery-gateway-tls "*) base64 -w0 "${BATS_FILE_TMPDIR}/tls.crt" ;;
  *" create token bao-admin "*) echo stub.service-account.jwt ;;
  *" port-forward "*) exec python3 -I "${STUB_SERVER}" ;;
  *) echo "kubectl stub: unexpected: \$*" >&2; exit 1 ;;
esac
EOS
  export SEEN="${BATS_TEST_TMPDIR}/seen"
  printf '#!/bin/bash\n[[ -z "${ORRERY_LOG_REGS:-}" ]] || { cat "${ORRERY_LOG_REGS}"; find "${TMPDIR}" "${XDG_RUNTIME_DIR}" -type f -exec cat {} +; } >>"${SEEN}" 2>/dev/null\n' >"${bin}/watch-files"
  cat >"${bin}/age" <<'EOS'
#!/bin/bash
printf 'age %s\n' "$*" >>"${ARGS}"
watch-files
out='' mode=enc in=''
while (($#)); do
  case $1 in -o) out=$2; shift ;; -d) mode=dec ;; -i | -r) shift ;; -*) ;; *) in=$1 ;; esac
  shift
done
if [[ ${mode} == enc ]]; then
  { echo age-encryption.org/v1; base64 -w0 | rev; } >"${out:-/dev/stdout}"
else
  tail -n +2 "${in}" | rev | base64 -d
fi
EOS
  printf '#!/bin/bash\necho age1madeuprecipient\n' >"${bin}/age-keygen"
  chmod +x "${bin}/"*
  # openssl, curl and jq record their arguments, then run for real
  for tool in openssl curl jq mv; do
    printf '#!/bin/bash\nprintf "%s %%s\\n" "$*" >>"${ARGS}"\n[[ %s != openssl ]] || watch-files\nexec %q "$@"\n' "${tool}" "${tool}" "$(command -v "${tool}")" >"${bin}/${tool}"
    chmod +x "${bin}/${tool}"
  done
  stub_path "${bin}"
}

teardown() {
  # only a server this test's run started
  [[ ! -f "${STUB_BAO_DIR:-/nonexistent}/server.pid" ]] || ! grep -q openbao_server "/proc/$(<"${STUB_BAO_DIR}/server.pid")/cmdline" 2>/dev/null ||
    kill "$(<"${STUB_BAO_DIR}/server.pid")" 2>/dev/null || true
}

ok() {
  [ "${status}" -eq 0 ] || {
    echo "${output}"
    false
  }
}
# root_key: the decrypted root key (the stub age's format).
root_key() { tail -n +2 "${CA_KEY}" | rev | base64 -d; }
# no_leak OUTPUT: no line of the root key in the output, an argument list, or a file.
no_leak() {
  local needle
  needle=$(root_key | sed -n 2p)
  [[ ${#needle} -ge 32 ]] || return 1
  [[ "$1" != *"${needle}"* ]] || return 1
  ! grep -qF -- "${needle}" "${ARGS}" || return 1
  [ -z "$(grep -rlF -- "${needle}" "${HOME}" "${TMPDIR}" "${XDG_RUNTIME_DIR}" "${STUB_BAO_DIR}" || true)" ]
}
x509() { openssl x509 -noout "$@"; }
# half_made: the message for one of the two files alone.
half_made() {
  [[ "${output}" == *"put back your copy of"* && "${output}" == *"a create was cut off and nothing was signed: move "*"and run make openbao-ca-keygen again"* ]] || {
    echo "${output}"
    false
  }
}
posts() { grep '^POST ' "${STUB_BAO_DIR}/requests" | grep -vE '^POST auth/(kubernetes/login|token/revoke-self)$' || true; }
# issuer: the certificate of the default issuer of the stand-in.
issuer() { jq -r .certificate "${STUB_BAO_DIR}/pki/issuers/$(<"${STUB_BAO_DIR}/pki/default").json"; }
issuer_count() { find "${STUB_BAO_DIR}/pki/issuers" -name '*.json' | wc -l; }
made() {
  "${S}" create >/dev/null 2>&1
  "${S}" install >/dev/null 2>&1
}

@test "the root key is created offline, encrypted with age, and never reaches the cluster" {
  run "${S}" create
  ok
  [ "$(stat -c %a "${CA_KEY}")" = 600 ]
  [ "$(head -n 1 "${CA_KEY}")" = age-encryption.org/v1 ]
  # no cluster call, and no other file under the config folder
  run ! grep -q '^kubectl' "${ARGS}"
  [ "$(cd "${HOME}/.config/orrery/local" && echo *)" = "openbao-ca-root.crt openbao-ca-root.key.age" ]
  x509 -in "${CA_CRT}" -text >"${BATS_TEST_TMPDIR}/text"
  grep -q 'CA:TRUE, pathlen:1' "${BATS_TEST_TMPDIR}/text"
  grep -q 'ASN1 OID: prime256v1' "${BATS_TEST_TMPDIR}/text"
  grep -q 'Certificate Sign, CRL Sign' "${BATS_TEST_TMPDIR}/text"
  # 10 years
  x509 -in "${CA_CRT}" -checkend $((3649 * 86400))
  run ! openssl x509 -noout -in "${CA_CRT}" -checkend $((3653 * 86400))
  # the key belongs to the certificate
  [ "$(root_key | openssl pkey -pubout)" = "$(x509 -in "${CA_CRT}" -pubkey)" ]
  no_leak ""
}

@test "a second create refuses when either file exists, and changes nothing" {
  "${S}" create
  cp "${CA_KEY}" "${BATS_TEST_TMPDIR}/key.before"
  cp "${CA_CRT}" "${BATS_TEST_TMPDIR}/crt.before"
  run "${S}" -v create
  [ "${status}" -eq 2 ]
  no_leak "${output}"
  cmp "${CA_KEY}" "${BATS_TEST_TMPDIR}/key.before"
  cmp "${CA_CRT}" "${BATS_TEST_TMPDIR}/crt.before"
  rm "${CA_CRT}"
  run "${S}" create
  [ "${status}" -eq 2 ]
  half_made
  [ ! -e "${CA_CRT}" ]
  cmp "${CA_KEY}" "${BATS_TEST_TMPDIR}/key.before"
  mv "${CA_KEY}" "${BATS_TEST_TMPDIR}/key.away"
  cp "${BATS_TEST_TMPDIR}/crt.before" "${CA_CRT}"
  run "${S}" create
  [ "${status}" -eq 2 ]
  half_made
  [ ! -e "${CA_KEY}" ]
}

@test "install without the root files stops and names the command, before any call" {
  run "${S}" install
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"make openbao-ca-keygen"* ]]
  [ ! -s "${ARGS}" ]
}

@test "create keeps the certificate before the key, so a cut-off run leaves no key without one" {
  "${S}" create
  [ "$(grep '^mv ' "${ARGS}" | sed 's/.*openbao-ca-root\.//' | tr '\n' ' ')" = "crt key.age " ]
}

@test "install with only the key says what to do, before any call" {
  "${S}" create
  rm "${CA_CRT}"
  : >"${ARGS}"
  run "${S}" install
  [ "${status}" -eq 2 ]
  half_made
  run ! grep -q '^kubectl' "${ARGS}"
}

@test "with the key offline, install writes what needs no signature and status reads; a new intermediate asks for the key first" {
  "${S}" create
  run "${S}" install
  ok
  mv "${CA_KEY}" "${BATS_TEST_TMPDIR}/key.away"
  mv "${HOME}/.config/orrery/backup-age.key" "${BATS_TEST_TMPDIR}/identity.away"
  run "${S}" install
  ok
  [[ "${output}" == *"nothing to write"* ]]
  run "${S}" status
  ok
  : >"${STUB_BAO_DIR}/requests"
  run "${S}" install --renew
  [ "${status}" -eq 2 ]
  half_made
  [[ "${output}" == *"scripts/openbao-ca.sh install --renew"* ]]
  run ! grep -q 'pki/intermediate' "${STUB_BAO_DIR}/requests"
}

@test "with only the certificate and no intermediate, install stops before OpenBao makes a key" {
  "${S}" create
  rm "${CA_KEY}"
  run "${S}" install
  [ "${status}" -eq 2 ]
  half_made
  [[ "${output}" == *"make openbao-ca-install"* ]]
  run ! grep -q 'pki/intermediate' "${STUB_BAO_DIR}/requests"
}

@test "the root key reaches no registrations file and no temporary file while create and install run; the token is in no file that stays" {
  export ORRERY_LOG_REGS="${BATS_TEST_TMPDIR}/regs"
  : >"${ORRERY_LOG_REGS}"
  run "${S}" create
  ok
  run "${S}" install
  ok
  needle=$(root_key | sed -n 2p)
  [ "${#needle}" -ge 32 ]
  # the watcher did look while the tools ran: it saw the registered login
  grep -q 'stub.service-account.jwt' "${SEEN}"
  run ! grep -qF -- "${needle}" "${SEEN}" "${ORRERY_LOG_REGS}"
  # the registrations file is the run log's own, removed with it; nothing else holds a token
  [ -z "$(grep -rl -e 's\.stub-admin-token' "${HOME}" "${TMPDIR}" "${XDG_RUNTIME_DIR}" || true)" ]
}

@test "the root carries the name constraints itself: an intermediate without them still cannot name another domain, an address or a mailbox" {
  "${S}" create
  x509 -in "${CA_CRT}" -text >"${BATS_TEST_TMPDIR}/text"
  grep -q 'Name Constraints: critical' "${BATS_TEST_TMPDIR}/text"
  [ "$(sed -n '/Name Constraints/,/Signature Algorithm/p' "${BATS_TEST_TMPDIR}/text" | grep -E 'DNS:|IP:|email:|DirName' | tr -d ' ' | tr '\n' ' ')" = \
    "DNS:orrery.test email:orrery.invalid IP:0.0.0.0/0.0.0.0 IP:0:0:0:0:0:0:0:0/0:0:0:0:0:0:0:0 " ]
  run ! grep -q 'Extended Key Usage' "${BATS_TEST_TMPDIR}/text"
  local d="${BATS_TEST_TMPDIR}/nc" san
  mkdir "${d}"
  root_key >"${d}/root.key"
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=free -keyout "${d}/int.key" -out "${d}/int.csr" 2>/dev/null
  openssl x509 -req -in "${d}/int.csr" -CA "${CA_CRT}" -CAkey "${d}/root.key" -set_serial 9 -days 30 \
    -extfile <(echo 'basicConstraints=critical,CA:TRUE') -out "${d}/int.crt" 2>/dev/null
  rm "${d}/root.key"
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj / -keyout "${d}/leaf.key" -out "${d}/leaf.csr" 2>/dev/null
  for san in DNS:x.orrery.test DNS:example.com IP:10.0.0.1 email:x@orrery.test; do
    openssl x509 -req -in "${d}/leaf.csr" -CA "${d}/int.crt" -CAkey "${d}/int.key" -set_serial 10 -days 10 \
      -extfile <(echo "subjectAltName=${san}") -out "${d}/leaf.crt" 2>/dev/null
    run openssl verify -CAfile "${CA_CRT}" -untrusted "${d}/int.crt" "${d}/leaf.crt"
    if [[ "${san}" == DNS:x.orrery.test ]]; then
      ok
    else
      [[ "${status}" -ne 0 && "${output}" == *"subtree violation"* ]] || { echo "${san}: ${output}"; false; }
    fi
  done
}

@test "create and install wait for no other run: they refuse while one holds the lock" {
  "${S}" create
  local state="${HOME}/.local/state/orrery/local"
  mkdir -p "${state}"
  run flock "${state}/.lock" "${S}" install
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"another orrery run holds"* ]]
  run ! grep -q 'pki' "${STUB_BAO_DIR}/requests"
  rm "${CA_KEY}" "${CA_CRT}"
  run flock "${state}/.lock" "${S}" create
  [ "${status}" -eq 2 ]
  [ ! -e "${CA_CRT}" ]
}

@test "a CSR with another key type or a bad signature is not signed" {
  "${S}" create
  STUB_CSR_CURVE=P-384 run "${S}" install
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"not signed"* ]]
  STUB_CSR_BAD_SIGNATURE=1 run "${S}" install
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"not signed"* ]]
  run ! grep -q 'pki/intermediate/set-signed' "${STUB_BAO_DIR}/requests"
}

@test "a CSR with a bad signature is not signed with an openssl that exits 0 for it (before 3.1)" {
  "${S}" create
  # without the stub dir: setup's own openssl is there, and a wrapper around itself would never end
  local real
  real="$(PATH="${PATH#"${BATS_TEST_TMPDIR}/bin:"}" command -v openssl)"
  [[ -n "${real}" && "${real}" != "${BATS_TEST_TMPDIR}"/* ]]
  cat >"${BATS_TEST_TMPDIR}/bin/openssl" <<EOF
#!/usr/bin/env bash
"${real}" "\$@"
rc=\$?
[[ "\$1 \$*" != "req "*" -verify"* ]] || exit 0
exit "\${rc}"
EOF
  chmod +x "${BATS_TEST_TMPDIR}/bin/openssl"
  STUB_CSR_BAD_SIGNATURE=1 run "${S}" install
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"is not signed"* ]]
  run ! grep -q 'pki/intermediate/set-signed' "${STUB_BAO_DIR}/requests"
  # and a good request still passes with it
  "${S}" install
}

@test "another certificate read back than the signed one stops the install, and it does not become the default" {
  "${S}" create
  STUB_WRONG_READBACK=1 run "${S}" install
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"is not the signed intermediate"* ]]
  run ! grep -q '^POST pki/config/issuers' "${STUB_BAO_DIR}/requests"
}

@test "install resets the fields of the role that somebody widened by hand" {
  made
  local role="${STUB_BAO_DIR}/pki/role.json"
  jq '.issuer_ref = "other" | .ext_key_usage = ["ClientAuth"] | .ext_key_usage_oids = ["1.3.6.1.5.5.7.3.2"] | .not_after = "2040-01-01T00:00:00Z" |
    .allowed_serial_numbers = ["x"] | .policy_identifiers = ["1.2.3"] | .cn_validations = ["email", "hostname"]' "${role}" >"${role}.new"
  cat "${role}.new" >"${role}"
  : >"${STUB_BAO_DIR}/requests"
  run "${S}" install
  ok
  [ "$(posts)" = "POST pki/roles/orrery-gateway" ]
  [ "$(jq -c '[.issuer_ref, .ext_key_usage, .ext_key_usage_oids, .not_after, .allowed_serial_numbers, .policy_identifiers, .cn_validations]' "${role}")" = \
    '["default",[],[],"",[],[],["hostname"]]' ]
}

@test "the intermediate may sign only names inside the cluster's domain, for at most 90 days" {
  "${S}" create
  run "${S}" install
  ok
  no_leak "${output}"
  issuer >"${BATS_TEST_TMPDIR}/int.crt"
  openssl verify -CAfile "${CA_CRT}" "${BATS_TEST_TMPDIR}/int.crt"
  x509 -in "${BATS_TEST_TMPDIR}/int.crt" -text >"${BATS_TEST_TMPDIR}/text"
  grep -q 'CA:TRUE, pathlen:0' "${BATS_TEST_TMPDIR}/text"
  grep -A1 'Extended Key Usage' "${BATS_TEST_TMPDIR}/text" | grep -qx ' *TLS Web Server Authentication'
  grep -q 'Name Constraints: critical' "${BATS_TEST_TMPDIR}/text"
  [ "$(sed -n '/Name Constraints/,/Signature Algorithm/p' "${BATS_TEST_TMPDIR}/text" | grep -E 'DNS:|IP:|email:' | tr -d ' ' | tr '\n' ' ')" = \
    "DNS:orrery.test email:orrery.invalid IP:0.0.0.0/0.0.0.0 IP:0:0:0:0:0:0:0:0/0:0:0:0:0:0:0:0 " ]
  # 2 years
  x509 -in "${BATS_TEST_TMPDIR}/int.crt" -checkend $((729 * 86400))
  run ! openssl x509 -noout -in "${BATS_TEST_TMPDIR}/int.crt" -checkend $((731 * 86400))
  run jq -r '[.allowed_domains == ["orrery.test"], .allow_bare_domains, .allow_subdomains, .allow_wildcard_certificates, (.allow_any_name | not),
    (.allow_glob_domains | not), (.allow_ip_sans | not), (.allow_localhost | not), .server_flag, (.client_flag | not), .key_type == "ec",
    .key_bits == 256, .max_ttl == 7776000, .not_after_bound == "forbid", .not_before_bound == "forbid", .allowed_uri_sans == [],
    .allowed_other_sans == []] | all' "${STUB_BAO_DIR}/pki/role.json"
  [ "${output}" = true ]
  [ "$(<"${STUB_BAO_DIR}/pki/max_lease_ttl")" = 7776000 ]
  [ "$(<"${STUB_BAO_DIR}/pki/policy")" = 'path "pki/sign/orrery-gateway" { capabilities = ["update"] }' ]
  run jq -r '[.bound_service_account_names == ["openbao-issuer"], .bound_service_account_namespaces == ["cert-manager"],
    .audience == "vault://orrery-ca", .token_policies == ["issuer-cert-manager"], .token_no_default_policy, .token_ttl == 600] | all' "${STUB_BAO_DIR}/pki/authrole.json"
  [ "${output}" = true ]
}

@test "install twice changes nothing" {
  made
  : >"${STUB_BAO_DIR}/requests"
  run "${S}" install
  ok
  [ -z "$(posts)" ]
  [[ "${output}" == *"nothing to write"* ]]
  [ "$(issuer_count)" = 2 ]
}

@test "install writes again only what differs" {
  made
  printf 'path "pki/*" { capabilities = ["update"] }' >"${STUB_BAO_DIR}/pki/policy"
  : >"${STUB_BAO_DIR}/requests"
  run "${S}" install
  ok
  [ "$(posts)" = "POST sys/policies/acl/issuer-cert-manager" ]
}

@test "a CSR with another name, or one that asks for extensions, is not signed" {
  "${S}" create
  STUB_CSR_CN='other CA' run "${S}" install
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"not signed"* ]]
  STUB_CSR_SAN='DNS:example.com' run "${S}" install
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"not signed"* ]]
  run ! grep -q 'pki/intermediate/set-signed' "${STUB_BAO_DIR}/requests"
  run ! grep -q '^openssl x509 -req' "${ARGS}"
}

@test "install --renew makes a second issuer, the default, and the old one stays" {
  made
  old=$(<"${STUB_BAO_DIR}/pki/default")
  run "${S}" install --renew
  ok
  [ "$(<"${STUB_BAO_DIR}/pki/default")" != "${old}" ]
  [ -f "${STUB_BAO_DIR}/pki/issuers/${old}.json" ]
  # two intermediates and the root
  [ "$(issuer_count)" = 3 ]
}

@test "status shows root, intermediate and leaf, and exits 0" {
  made
  run "${S}" status
  ok
  [[ "${output}" == *"root: "*"ends "* ]]
  [[ "${output}" == *"intermediate (default): "*"ends "* ]]
  [[ "${output}" == *"leaf gateway-system/orrery-gateway-tls: "*"ends "* ]]
}

@test "status exits 1 without an intermediate, and when it has under 120 days left" {
  "${S}" create
  run "${S}" status
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"no intermediate"* ]]
  "${S}" install
  # an intermediate of the same root with 100 days left
  root_key >"${BATS_TEST_TMPDIR}/k"
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=short -keyout /dev/null -out "${BATS_TEST_TMPDIR}/csr" 2>/dev/null
  openssl x509 -req -in "${BATS_TEST_TMPDIR}/csr" -CA "${CA_CRT}" -CAkey "${BATS_TEST_TMPDIR}/k" -set_serial 7 -days 100 \
    -extfile <(echo 'basicConstraints=critical,CA:TRUE') -out "${BATS_TEST_TMPDIR}/short.crt" 2>/dev/null
  rm "${BATS_TEST_TMPDIR}/k"
  jq -n --rawfile c "${BATS_TEST_TMPDIR}/short.crt" '{key_id: "short", certificate: $c}' >"${STUB_BAO_DIR}/pki/issuers/$(<"${STUB_BAO_DIR}/pki/default").json"
  run "${S}" status
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"under 120 days"* ]]
}

@test "DRY_RUN writes and calls nothing" {
  DRY_RUN=1 run "${S}" create
  ok
  [ ! -e "${CA_KEY}" ]
  "${S}" create
  : >"${ARGS}"
  DRY_RUN=1 run "${S}" install
  ok
  run ! grep -q '^kubectl' "${ARGS}"
}
