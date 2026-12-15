#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016,SC2030,SC2031 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# scripts/certs.sh: certificate dates (check), the encrypted secrets bundle (bundle), its re-import into the talos root's state (import), CA
# rotation (rotate) and a new talosconfig from the bundle (regain), with stubs for talosctl, age, tofu and openssl (tests/stubs/certs).
# The certificates of `check` are made here, with the real openssl, in the test's own directory: none is committed. The stub `get machineconfig` returns a
# resource whose .spec holds SENTINEL-NOT-A-KEY-4b1e. Review Focus 5: when age, talosctl or tofu fail, the stubbed $XDG_RUNTIME_DIR is empty
# afterwards, no temporary file is left next to the bundle, and the sentinel is in neither stdout nor stderr. The call sequences of rotate and
# regain are pinned by tests/golden/certs-rotate.calls and certs-regain.calls.

SENTINEL="SENTINEL-NOT-A-KEY-4b1e"

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  CERTS="${ROOT}/scripts/certs.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs/certs" "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS DRY_RUN NO_COLOR CERT_MIN_DAYS
  export ORRERY_YES=1 ORRERY_BREAK_GLASS=certs-rotate ORRERY_VIRSH="${BATS_TEST_DIRNAME}/stubs/virsh"
  export ORRERY_NODES_FILE="${BATS_TEST_DIRNAME}/fixtures/nodes-etcd.json"
  export HOME="${BATS_TEST_TMPDIR}/home"
  export XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run"
  STATE="${HOME}/.local/state/orrery/local"
  CONF="${HOME}/.config/orrery"
  KEY="${CONF}/backup-age.key"
  BUNDLE="${CONF}/local/talos-secrets.yaml.age"
  mkdir -p "${STATE}" "${CONF}/local" "${XDG_RUNTIME_DIR}"
  chmod 700 "${XDG_RUNTIME_DIR}"
  printf '# created: stub\nAGE-SECRET-KEY-STUBSECRET\n' > "${KEY}"
  printf 'fixture-pass\n' > "${CONF}/state-passphrase"
  chmod 600 "${KEY}" "${CONF}/state-passphrase"
  # a test-time CA: the bundle the stub `gen secrets` writes carries it as certs.os.crt, and the fixture talosconfig as its ca
  "${BATS_TEST_DIRNAME}/stubs/certs/mkca" "${BATS_TEST_TMPDIR}/os"
  export STUB_OS_CA="${BATS_TEST_TMPDIR}/os/os-ca.crt"
  cp "${BATS_TEST_TMPDIR}/os/talosconfig" "${STATE}/talosconfig"
  printf 'old kubeconfig\n' > "${STATE}/kubeconfig"
  printf 'encrypted tfstate stand-in\n' > "${STATE}/talos.tfstate"
  chmod 600 "${STATE}/talosconfig" "${STATE}/kubeconfig" "${STATE}/talos.tfstate"
  printf 'age-encryption.org/v1\n-> X25519 stub\nOLDCIPHERTEXT\n' > "${BUNDLE}"
  chmod 600 "${BUNDLE}"
  : > "${BATS_TEST_TMPDIR}/calls"
}

calls() { cat "${BATS_TEST_TMPDIR}/calls"; }
norm() {
  sed -e "s#${XDG_RUNTIME_DIR}/orrery-certs\.[A-Za-z0-9]*#<PLAIN>#g" -e "s#${CONF}/[a-z]*/\.talos-secrets[a-z.-]*\.[A-Za-z0-9]\{6\}#<PART>#g" \
    -e "s#${BATS_TEST_TMPDIR}#<TMP>#g" -e "s#${ROOT}#<REPO>#g" -e "s#/run/orrery-[A-Za-z0-9]\{6\}/#/run/orrery-X/#g" # the verify plan's own directory
}
golden() {
  local f="${BATS_TEST_DIRNAME}/golden/$1"
  if [ -n "${UPDATE_GOLDEN:-}" ]; then norm > "${f}"; return 0; fi
  norm | diff -u "${f}" -
}
# (A bare `! cmd` in a test body never fails it, so the negations are functions.)
no_call() { ! calls | grep -qE "$@"; }
lacks() { ! grep -q "$@"; }
no_plaintext() { [ -z "$(ls -A "${XDG_RUNTIME_DIR}")" ]; }
no_leftover() { [ -z "$(find "${CONF}" "${STATE}" -name '.talos-secrets.*' -o -name '*.part')" ]; }
no_sentinel() { [[ "${output}" != *"${SENTINEL}"* ]]; }
# a failed run leaves no plaintext and no temporary file, and prints no secret
clean_failure() { [ "${status}" -ne 0 ]; no_plaintext; no_leftover; no_sentinel; }
# run_with VAR CMD...: run CMD with VAR=1 in the environment, into status and output (run would only keep the last of several in a loop)
run_with() {
  local v="$1"
  shift
  env "${v}=1" "$@" > "${BATS_TEST_TMPDIR}/out" 2>&1 && status=0 || status=$?
  output="$(cat "${BATS_TEST_TMPDIR}/out")"
  echo "${v}: ${output}"
}
vip() { sed -n '/^variable "vip"/,/^}/p' "${ROOT}/talos/variables.tf" | sed -n 's/^ *default *= *"\([^"]*\)".*/\1/p'; }

# mkcerts: a Talos CA, a Talos client certificate (10 days), a Kubernetes CA, a client certificate and the API server's serving certificate
# (400 days each), a fixture talosconfig and kubeconfig, and the base64 of each certificate in B64[]. Keys stay in the test's directory.
mkcerts() {
  local d="${BATS_TEST_TMPDIR}/pki" n days spec
  mkdir -p "${d}"
  B64=()
  for spec in talos-ca:400 talos-client:10 k8s-ca:400 k8s-client:400 k8s-serving:400; do
    n="${spec%%:*}" days="${spec##*:}"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days "${days}" -subj "/CN=${n}" -keyout "${d}/${n}.key" -out "${d}/${n}.crt" 2> /dev/null
    B64+=("$(base64 -w0 < "${d}/${n}.crt")")
  done
  printf 'context: orrery\ncontexts:\n  orrery:\n    endpoints: [10.231.0.11]\n    ca: %s\n    crt: %s\n    key: %s\n' \
    "${B64[0]}" "${B64[1]}" "$(printf '%s' "${SENTINEL}" | base64 -w0)" > "${STATE}/talosconfig"
  printf 'apiVersion: v1\nclusters:\n- name: orrery\n  cluster:\n    server: https://%s:6443\n    certificate-authority-data: %s\nusers:\n- name: admin\n  user:\n    client-certificate-data: %s\n    client-key-data: %s\n' \
    "$(vip)" "${B64[2]}" "${B64[3]}" "$(printf '%s' "${SENTINEL}" | base64 -w0)" > "${STATE}/kubeconfig"
  export STUB_SERVING_CERT="${d}/k8s-serving.crt"
}

# --- check ------------------------------------------------------------------------------------------------------------------

@test "check: one line per certificate, ✗ for the one expiring in 10 days, ✓ for the rest, exit 1" {
  mkcerts
  run "${CERTS}" check
  echo "${output}"
  [ "${status}" -eq 1 ]
  [ "$(grep -c '^✗ talos-client' <<< "${output}")" -eq 0 ]
  [ "$(grep -c '✗ .*talos-client.*, not after ' <<< "${output}")" -eq 1 ]
  [ "$(grep -c '✓ .*, not after ' <<< "${output}")" -eq 4 ]
  [ "$(grep -c '✗ .*, not after ' <<< "${output}")" -eq 1 ]
  for n in talos-ca k8s-ca k8s-client k8s-serving; do grep -qE "✓ .*${n}.*, not after .* \(39[0-9]|40[0-9] days\)" <<< "${output}"; done
  grep -qE '✗ .*talos-client.*, not after .* \((9|10) days\)' <<< "${output}"
  calls | grep -q "^openssl s_client .*$(vip):6443"
}

@test "check: every line gives the issue date and time (notBefore) in UTC before the expiry" {
  mkcerts
  run "${CERTS}" check
  [ "$(grep -cE '^(✓|✗) .*, issued [0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2} UTC, not after [0-9]{4}-[0-9]{2}-[0-9]{2} \(' <<< "${output}")" -eq 5 ]
  local nb
  nb=$(openssl x509 -noout -startdate -in "${BATS_TEST_TMPDIR}/pki/talos-ca.crt" | sed 's/^notBefore=//')
  [[ "${output}" == *"talos-ca, issued $(date -u -d "${nb}" '+%F %H:%M') UTC, not after "* ]]
}

@test "check: no line holds BEGIN, a key, or a 40-character run of any certificate's base64" {
  mkcerts
  run "${CERTS}" check
  [ "${status}" -eq 1 ]
  [[ "${output}" != *BEGIN* ]]
  no_sentinel
  [[ "${output}" != *"$(printf '%s' "${SENTINEL}" | base64 -w0)"* ]]
  local b i
  for b in "${B64[@]}"; do
    for ((i = 0; i + 40 <= ${#b}; i += 1)); do
      [[ "${output}" != *"${b:i:40}"* ]]
    done
  done
}

@test "check: exit 0 when every certificate is further out than --min-days" {
  mkcerts
  run "${CERTS}" check --min-days 5
  [ "${status}" -eq 0 ]
  [ "$(grep -c '✓ .*, not after ' <<< "${output}")" -eq 5 ]
}

@test "check: an unreachable API server fails fast with 'no certificate to read', the others still report" {
  mkcerts
  STUB_SERVING_HANGS=1 ORRERY_CERT_TIMEOUT_SECONDS=1 run "${CERTS}" check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ API server serving certificate: no certificate to read"* ]]
  [ "$(grep -c '✓ .*, not after ' <<< "${output}")" -eq 3 ]
}

@test "check is read-only: no confirmation, no call that changes anything" {
  mkcerts
  unset ORRERY_YES
  run "${CERTS}" check
  [ "${status}" -eq 1 ]
  no_call '^(age|tofu|talosctl) '
}

# --- bundle -----------------------------------------------------------------------------------------------------------------

@test "bundle: the machine config of a control plane, a secrets bundle from it, age to the recipient, a 600 file, no plaintext left" {
  # the post-check decrypts the bundle it wrote and compares its CA with the talosconfig's
  post_plain
  run "${CERTS}" bundle
  echo "${output}"
  [ "${status}" -eq 0 ]
  [ "$(head -n 1 "${BUNDLE}")" = "age-encryption.org/v1" ]
  [ "$(stat -c %a "${BUNDLE}")" = 600 ]
  no_plaintext
  no_leftover
  no_sentinel
  calls | grep -q "^talosctl --talosconfig ${STATE}/talosconfig --nodes 10.231.0.11 --endpoints 10.231.0.11 get machineconfig v1alpha1 -o yaml"
  calls | grep -q '^talosctl gen secrets --from-controlplane-config '
  calls | grep -q '^age -r age1stubrecipient -o '
  [ "$(calls | grep -c '^age -d')" -eq 1 ] # only the post-check's: the bundle is never decrypted to be written
}

@test "bundle: ends with check-bundle on the file it wrote, after the write and before the closing line" {
  post_plain
  run "${CERTS}" bundle
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"written (mode 600), the plaintext removed"*"post-check: the bundle just written belongs to this cluster"*"belongs to the local cluster (its CA is the talosconfig's)"*"the secrets bundle is written"* ]]
}

@test "bundle: a bundle whose CA is not the talosconfig's ends with ✗ and exit 1, and names the fix" {
  "${BATS_TEST_DIRNAME}/stubs/certs/mkca" "${BATS_TEST_TMPDIR}/other"
  plain_bundle "${BATS_TEST_TMPDIR}/other/os-ca.crt" "${BATS_TEST_TMPDIR}/plain.yaml"
  STUB_AGE_PLAIN="${BATS_TEST_TMPDIR}/plain.yaml" run "${CERTS}" bundle
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ the bundle was written but does not match the talosconfig's CA: make talos-secrets-check shows why; make talos-secrets-export writes it again"* ]]
  [[ "${output}" != *"the secrets bundle is written"* ]]
  no_plaintext
}

@test "bundle under DRY_RUN=1 runs no post-check" {
  DRY_RUN=1 run "${CERTS}" bundle
  [[ "${output}" != *"post-check:"* ]]
  no_call '^age -d'
}

@test "bundle keeps the previous bundle as .prev with mode 600" {
  # the post-check decrypts the bundle it wrote and compares its CA with the talosconfig's
  post_plain
  run "${CERTS}" bundle
  [ "${status}" -eq 0 ]
  [ "$(stat -c %a "${BUNDLE}.prev")" = 600 ]
  grep -q OLDCIPHERTEXT "${BUNDLE}.prev"
  lacks OLDCIPHERTEXT "${BUNDLE}"
}

@test "bundle refuses without the backup key: ✗ with the hint, exit 1, nothing read" {
  rm "${KEY}"
  run "${CERTS}" bundle
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*"make backup-keygen"* ]]
  no_call '^(talosctl|age) '
  grep -q OLDCIPHERTEXT "${BUNDLE}"
}

BUNDLE_FIELDS="cluster.id cluster.secret secrets.bootstraptoken secrets.secretboxencryptionsecret trustdinfo.token certs.etcd.crt certs.etcd.key
  certs.k8s.crt certs.k8s.key certs.k8saggregator.crt certs.k8saggregator.key certs.k8sserviceaccount.key certs.os.crt certs.os.key"

@test "bundle: each of the 14 fields missing is ✗ naming the field, nothing written, no plaintext, no secret" {
  local f
  for f in ${BUNDLE_FIELDS}; do
    STUB_GEN_MISSING="${f}" run "${CERTS}" bundle
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"✗ the bundle made from orrery-cp1 is incomplete or does not match the talosconfig's CA: nothing was written"* ]]
    [[ "${output}" == *"${f}"* ]]
    no_plaintext
    no_leftover
    no_sentinel
    no_call '^age -r'
    grep -q OLDCIPHERTEXT "${BUNDLE}"
    [ ! -e "${BUNDLE}.prev" ]
  done
}

@test "bundle: a certs.os.crt that is not the talosconfig's CA is ✗, nothing written, no plaintext" {
  "${BATS_TEST_DIRNAME}/stubs/certs/mkca" "${BATS_TEST_TMPDIR}/other"
  STUB_OS_CA="${BATS_TEST_TMPDIR}/other/os-ca.crt" run "${CERTS}" bundle
  echo "${output}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ the bundle made from orrery-cp1 is incomplete or does not match the talosconfig's CA: nothing was written"* ]]
  [[ "${output}" == *"certs.os.crt"* ]]
  no_plaintext
  no_leftover
  no_sentinel
  no_call '^age -r'
  grep -q OLDCIPHERTEXT "${BUNDLE}"
}

@test "bundle: a failing age, gen secrets or read leaves no plaintext, no temporary file, no new bundle, and prints no secret" {
  local f
  for f in STUB_AGE_FAILS STUB_GEN_FAILS STUB_READ_FAILS; do
    run_with "${f}" "${CERTS}" bundle
    clean_failure
    grep -q OLDCIPHERTEXT "${BUNDLE}"
    [ ! -e "${BUNDLE}.prev" ]
  done
}

# --- import -----------------------------------------------------------------------------------------------------------------

@test "import: a copy of the state as .pre-import (600), decrypt, state rm, import from the plaintext, the plaintext removed" {
  ORRERY_BREAK_GLASS=talos-secrets-import run "${CERTS}" import
  echo "${output}"
  [ "${status}" -eq 0 ]
  cmp "${STATE}/talos.tfstate" "${STATE}/talos.tfstate.pre-import"
  [ "$(stat -c %a "${STATE}/talos.tfstate.pre-import")" = 600 ]
  no_plaintext
  no_sentinel
  [ "$(calls | grep -c '^tofu .* state rm talos_machine_secrets.this$')" -eq 1 ]
  calls | grep -q "^tofu .* import .*talos_machine_secrets.this ${XDG_RUNTIME_DIR}/orrery-certs\..*/secrets.yaml$"
  rm_at=$(calls | grep -n ' state rm ' | cut -d: -f1)
  import_at=$(calls | grep -n ' import ' | cut -d: -f1)
  [ "${rm_at}" -lt "${import_at}" ]
}

@test "import: a failing tofu import after state rm says ✗ do not plan or apply, names .pre-import, exits 1, leaves no plaintext" {
  STUB_IMPORT_FAILS=1 ORRERY_BREAK_GLASS=talos-secrets-import run "${CERTS}" import
  echo "${output}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ the state has no machine secrets now: do not plan or apply the talos root"* ]]
  [[ "${output}" == *"make talos-secrets-import"* && "${output}" == *"talos.tfstate.pre-import"* ]]
  [ -f "${STATE}/talos.tfstate.pre-import" ]
  no_plaintext
  no_sentinel
}

@test "import: a failing decrypt stops before the state is touched" {
  STUB_AGE_FAILS=1 ORRERY_BREAK_GLASS=talos-secrets-import run "${CERTS}" import
  clean_failure
  no_call ' state rm '
  no_call ' import '
}

# --- regain -----------------------------------------------------------------------------------------------------------------

@test "regain: gen config from the bundle for the VIP, endpoints and node set, version checked, then installed with mode 600" {
  mv "${STATE}/talosconfig" "${BATS_TEST_TMPDIR}/lost"
  run "${CERTS}" regain
  echo "${output}"
  [ "${status}" -eq 0 ]
  [ -f "${STATE}/talosconfig" ]
  [ "$(stat -c %a "${STATE}/talosconfig")" = 600 ]
  no_plaintext
  no_leftover
  no_sentinel
  calls | grep -q "^talosctl gen config orrery https://$(vip):6443 --with-secrets ${XDG_RUNTIME_DIR}/orrery-certs\..*/secrets.yaml -t talosconfig -o "
  calls | grep -q -- ' config endpoint 10.231.0.11 10.231.0.12 10.231.0.13$'
  calls | grep -q -- ' config node 10.231.0.11$'
}

@test "regain refuses when the talosconfig exists, and changes nothing" {
  before=$(sha256sum "${STATE}/talosconfig")
  run "${CERTS}" regain
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"move it away first"* ]]
  [ "$(sha256sum "${STATE}/talosconfig")" = "${before}" ]
  no_call '^(talosctl|age) '
}

@test "regain: a failing age, gen config or version with the new config installs no talosconfig, leaves no plaintext, prints no secret" {
  local f
  mv "${STATE}/talosconfig" "${BATS_TEST_TMPDIR}/lost"
  for f in STUB_AGE_FAILS STUB_GENCFG_FAILS STUB_NEWCONFIG_VERSION_FAILS; do
    run_with "${f}" "${CERTS}" regain
    clean_failure
    [ ! -e "${STATE}/talosconfig" ]
  done
}

@test "regain: when the first control plane refuses the new talosconfig and the second answers, the file is installed" {
  mv "${STATE}/talosconfig" "${BATS_TEST_TMPDIR}/lost"
  STUB_NEWCONFIG_VERSION_FAILS_ON=10.231.0.11 run "${CERTS}" regain
  echo "${output}"
  [ "${status}" -eq 0 ]
  [ -f "${STATE}/talosconfig" ]
  [ "$(stat -c %a "${STATE}/talosconfig")" = 600 ]
  calls | grep -q -- '--nodes 10.231.0.12 --endpoints 10.231.0.12 version'
  no_call -- '--nodes 10.231.0.13 '
  no_plaintext
}

# --- rotate -----------------------------------------------------------------------------------------------------------------

@test "rotate: pre-rotate copies (600), rotate-ca with --dry-run=false and --output, new configs in place (600), bundle, import, a plan with no changes" {
  run "${CERTS}" rotate
  echo "${output}"
  [ "${status}" -eq 0 ]
  local f
  for f in talosconfig kubeconfig; do
    [ "$(stat -c %a "${STATE}/${f}.pre-rotate")" = 600 ]
    [ "$(stat -c %a "${STATE}/${f}")" = 600 ]
  done
  grep -q "OLD-${SENTINEL}" "${STATE}/talosconfig.pre-rotate"
  [ "$(cat "${STATE}/kubeconfig.pre-rotate")" = "old kubeconfig" ]
  [ "$(cat "${STATE}/kubeconfig")" = "new kubeconfig" ]
  lacks "OLD-" "${STATE}/talosconfig"
  [ ! -e "${STATE}/talosconfig.new" ]
  no_plaintext
  no_leftover
  no_sentinel
  calls | grep -q -- "rotate-ca --dry-run=false --talos=true --kubernetes=true --with-docs=false --with-examples=false --control-plane-nodes 10.231.0.11,10.231.0.12,10.231.0.13 --output ${STATE}/talosconfig.new"
  [ "$(head -n 1 "${BUNDLE}")" = "age-encryption.org/v1" ]
  lacks OLDCIPHERTEXT "${BUNDLE}"
  [[ "${output}" == *"✓ "*"0 to add, 0 to change, 0 to destroy"* ]]
  no_call ' apply '
}

@test "rotate refuses when the current talosconfig does not answer, before anything changes" {
  STUB_VERSION_FAILS=1 run "${CERTS}" rotate
  [ "${status}" -ne 0 ]
  [ ! -e "${STATE}/talosconfig.pre-rotate" ]
  no_call 'rotate-ca'
}

@test "rotate: a failing rotate-ca, age, gen secrets or tofu import leaves no plaintext, no temporary file, and prints no secret" {
  local f
  for f in STUB_ROTATE_FAILS STUB_AGE_FAILS STUB_GEN_FAILS STUB_IMPORT_FAILS; do
    run_with "${f}" "${CERTS}" rotate
    clean_failure
    rm -f "${STATE:?}/talosconfig.pre-rotate" "${STATE:?}/kubeconfig.pre-rotate" "${STATE:?}/talosconfig.new"
  done
}

@test "rotate: DRY_RUN=1 prints the rotate-ca command and runs none that changes anything" {
  DRY_RUN=1 run "${CERTS}" rotate
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"▶ "*"rotate-ca --dry-run=false"* ]]
  no_call 'rotate-ca'
  no_call '^(age|tofu) '
  [ ! -e "${STATE}/talosconfig.pre-rotate" ]
}

@test "rotate declines without the backup key, before rotate-ca or any copy" {
  rm "${KEY}"
  run "${CERTS}" rotate
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"make backup-keygen"* ]]
  no_call 'rotate-ca'
  [ ! -e "${STATE}/talosconfig.pre-rotate" ]
}

@test "rotate declines without the talos state file, and without a runtime directory, before rotate-ca" {
  rm "${STATE}/talos.tfstate"
  run "${CERTS}" rotate
  [ "${status}" -eq 1 ]
  no_call 'rotate-ca'
  touch "${STATE}/talos.tfstate"
  XDG_RUNTIME_DIR=/nonexistent run "${CERTS}" rotate
  [ "${status}" -eq 1 ]
  no_call 'rotate-ca'
}

@test "rotate: a failing rotate-ca ends with ✗ naming the .pre-rotate files and talosconfig.new, and runs no bundle, no import" {
  STUB_ROTATE_FAILS=1 run "${CERTS}" rotate
  echo "${output}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ talosctl rotate-ca failed; nothing after it ran."* ]]
  [[ "${output}" == *"~/.local/state/orrery/local/talosconfig.pre-rotate and ~/.local/state/orrery/local/kubeconfig.pre-rotate"* ]]
  [[ "${output}" == *"talosctl --talosconfig ~/.local/state/orrery/local/talosconfig.new version"* ]]
  no_call '^(age|tofu) '
  no_call ' (kubeconfig|get) '
  no_sentinel
}

@test "rotate fetches the kubeconfig under umask 077" {
  run "${CERTS}" rotate
  [ "${status}" -eq 0 ]
  [ "$(cat "${BATS_TEST_TMPDIR}/umask.kubeconfig")" = 0077 ]
}

# --- rotate: rotate-ca's output, the plan gate, the exact-plan apply ---------------------------------------------------------

FX="${BATS_TEST_DIRNAME}/fixtures/certs"
B64S() { printf '%s' "${SENTINEL}" | base64 -w0; }

@test "rotate: rotate-ca's stdout (it prints CA keys) never reaches the terminal, on success; one ✓ line instead" {
  run "${CERTS}" rotate
  echo "${output}"
  [ "${status}" -eq 0 ]
  no_sentinel
  [[ "${output}" != *"$(B64S)"* && "${output}" != *"generating new Talos CA"* && "${output}" != *BEGIN* ]]
  [[ "${output}" == *"✓ talosctl rotate-ca finished"* ]]
  no_plaintext
}

@test "rotate: a failing rotate-ca shows its last lines with key and certificate lines and base64 runs removed, the error line kept" {
  STUB_ROTATE_FAILS=1 run "${CERTS}" rotate
  echo "${output}"
  [ "${status}" -eq 1 ]
  no_sentinel
  [[ "${output}" != *"$(B64S)"* ]]
  [[ "${output}" != *"crt:"* && "${output}" != *"client-key:"* && "${output}" != *"key: |"* ]]
  [[ "${output}" == *"error: rotate-ca failed"* ]]
  [[ "${output}" == *"<redacted>"* ]]
  no_plaintext
}

gate() { # FIXTURE: rotate with that plan JSON
  STUB_PLAN_JSON_FILE="${FX}/plan-$1.json" run "${CERTS}" rotate
  echo "${output}"
}
applied() { calls | grep -q '^tofu .* apply '; }
not_applied() { ! applied; }

@test "plan gate: the allowed changes pass, are counted, applied as the exact saved plan, and the second plan is clean" {
  gate allowed
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ talos plan after the rotation: 1 to add, 2 to change, 1 to destroy"* ]]
  applied
  calls | grep -q "^tofu .* apply ${XDG_RUNTIME_DIR}/orrery-certs\..*/talos.plan$"
  calls | grep -q "^tofu .* show -json ${XDG_RUNTIME_DIR}/orrery-certs\..*/talos.plan$"
  calls | grep -q "^tofu .* plan .*-out=${XDG_RUNTIME_DIR}/orrery-certs\..*/talos.plan"
  [ "$(calls | grep -c '^tofu .* plan ')" -eq 2 ] # the gate's plan and the verify plan
  no_plaintext
}

@test "plan gate: after the apply, a verify plan of the talos root runs with the plan's arguments" {
  gate allowed
  [ "${status}" -eq 0 ]
  [ "$(calls | grep -n '^tofu .* apply ' | head -1 | cut -d: -f1)" -lt "$(calls | grep -n '^tofu .* plan .*-out=.*/verify' | head -1 | cut -d: -f1)" ]
  calls | grep -q '^tofu .* plan -input=false -no-color .*-out=.*/verify'
}

@test "plan gate: no changes at all is ✓ and nothing is applied" {
  gate noop
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ talos plan after the rotation: 0 to add, 0 to change, 0 to destroy"* ]]
  not_applied
}

@test "plan gate: an updated talos_machine_secrets.this fails, names it, and applies nothing" {
  gate secrets-updated
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*"talos_machine_secrets.this"*"update"* ]]
  [[ "${output}" != *v1.3* && "${output}" != *v1.14.7* ]]
  not_applied
}

@test "plan gate: a bootstrap update that changes another attribute than client_configuration fails" {
  gate bootstrap-other
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*"talos_machine_bootstrap.this"* ]]
  not_applied
}

@test "plan gate: a replaced machine configuration apply fails" {
  gate apply-replaced
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*"talos_machine_configuration_apply.this[\"orrery-cp1\"]"*"delete,create"* ]]
  not_applied
}

@test "plan gate: an unknown resource fails" {
  gate unknown
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*"libvirt_domain.extra"*"create"* ]]
  not_applied
}

@test "plan gate: a second plan that is not clean is ✗ (verify --strict), with the addresses only" {
  STUB_VERIFY_PLAN_JSON='{"resource_changes":[{"address":"talos_machine_configuration_apply.this[\"orrery-cp1\"]","type":"x","change":{"actions":["update"],"after":{"machine_configuration":"ATTR-VALUE-9f2c"}}}]}' gate allowed
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ applied, but a second plan still shows changes (talos)"* ]]
  [[ "${output}" == *'talos_machine_configuration_apply.this["orrery-cp1"]'* ]]
  [[ "${output}" != *ATTR-VALUE* ]]
  applied
}

@test "talos/main.tf: talos_machine_secrets.this ignores talos_version (the import sets v1.3)" {
  sed -n '/^resource "talos_machine_secrets" "this"/,/^}/p' "${ROOT}/talos/main.tf" | grep -q 'ignore_changes *= *\[talos_version\]'
}

# --- restart ----------------------------------------------------------------------------------------------------------------

SINCE=2026-06-01T00:00:00Z
restart() { run "${CERTS}" restart --since "${SINCE}"; echo "${output}"; }
order() { # TEXT1 TEXT2: the first call matching TEXT1 comes before the first matching TEXT2
  local a b
  a=$(calls | grep -nF -- "$1" | head -1 | cut -d: -f1)
  b=$(calls | grep -nF -- "$2" | head -1 | cut -d: -f1)
  [ -n "${a}" ] && [ -n "${b}" ] && [ "${a}" -lt "${b}" ]
}

@test "restart: Cilium, CoreDNS, the rest of kube-system, then the other namespaces in name order; each owner once" {
  restart
  [ "${status}" -eq 0 ]
  order 'rollout restart daemonset/cilium' 'rollout restart deployment/cilium-operator'
  order 'rollout restart deployment/cilium-operator' 'rollout restart deployment/coredns'
  order 'rollout restart deployment/coredns' 'rollout restart deployment/snapshot-controller'
  order 'rollout restart deployment/snapshot-controller' 'rollout restart deployment/argocd-server'
  order 'rollout restart deployment/argocd-server' 'rollout restart statefulset/argocd-application-controller'
  order 'rollout restart statefulset/argocd-application-controller' 'delete pod prometheus-monitoring-prometheus-0'
  order 'delete pod prometheus-monitoring-prometheus-0' 'kubectl-cnpg'
  [ "$(calls | grep -c 'rollout restart deployment/coredns')" -eq 1 ]
  [ "$(calls | grep -c '^kubectl-cnpg .*restart app-db')" -eq 1 ]
  calls | grep -q -- '^kubectl-cnpg --kubeconfig .* restart app-db -n app'
  calls | grep -q -- 'rollout status daemonset/cilium .*--timeout=5m'
}

@test "restart: kube-system, then kyverno, then the other owners, then the CNPG Clusters last (their operator is restarted by then)" {
  restart
  [ "${status}" -eq 0 ]
  order 'rollout restart deployment/snapshot-controller' 'rollout restart deployment/kyverno-admission-controller'
  order 'rollout restart deployment/kyverno-admission-controller' 'rollout restart deployment/argocd-server'
  order 'rollout restart deployment/argocd-server' 'rollout restart deployment/cnpg-cloudnative-pg'
  order 'rollout restart deployment/cnpg-cloudnative-pg' 'kubectl-cnpg'
  order 'delete pod prometheus-monitoring-prometheus-0' 'kubectl-cnpg'
}

@test "restart: an operator-owned StatefulSet is restarted by deleting its Pod and waiting, never by a rollout" {
  restart
  calls | grep -q -- 'delete pod prometheus-monitoring-prometheus-0'
  no_call 'rollout restart statefulset/prometheus'
  order 'delete pod prometheus-monitoring-prometheus-0' 'wait --for=condition=Ready pod/prometheus-monitoring-prometheus-0'
}

@test "restart: static, Longhorn, Job, ownerless, fresh and token-less Pods are left alone, and the skips are listed with their reasons" {
  restart
  [ "${status}" -eq 0 ]
  no_call 'instance-manager|migrate|bare-pod|fresh|kube-apiserver|no-token|notoken'
  [[ "${output}" == *"kube-system/kube-apiserver-orrery-cp1"*"static"* ]]
  [[ "${output}" == *"longhorn-system/instance-manager-abc"*"Longhorn"* ]]
  [[ "${output}" == *"default/migrate-xyz"*"not running (phase Succeeded)"* ]]
  [[ "${output}" != *"completed Pod"* ]]
  no_call 'engine-image'
  [[ "${output}" == *"longhorn-system/engine-image-ei-abc"*"managed by Longhorn's EngineImage ei-abc"* ]]
  [[ "${output}" == *"default/bare-pod"*"no owner"* ]]
}

@test "restart: a terminating Pod is ignored, in the selection and in the after-check" {
  restart
  [ "${status}" -eq 0 ]
  no_call 'only-terminating'
  [ "$(calls | grep -c 'rollout restart deployment/coredns')" -eq 1 ]
  [[ "${output}" != *"coredns-old-term"* ]]
}

@test "rotate takes the since time after rotate-ca has returned, not before it starts" {
  STUB_ROTATE_SLEEP=1 run "${CERTS}" rotate
  [ "${status}" -eq 0 ]
  since=$(sed -n 's/.*started before \([0-9TZ:-]*\) and.*/\1/p' <<< "${output}" | head -1)
  end=$(cat "${BATS_TEST_TMPDIR}/rotate-ca.end")
  [ -n "${since}" ]
  [[ ! "${since}" < "${end}" ]]
}

@test "restart: a failing rollout status is ✗ and a non-zero exit" {
  STUB_ROLLOUT_FAILS=1 run "${CERTS}" restart --since "${SINCE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*"daemonset/cilium"* ]]
}

@test "restart: a Pod still older than --since after the restarts is ✗, named" {
  STUB_STILL_STALE=1 run "${CERTS}" restart --since "${SINCE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*"coredns-5c-aaa"* ]]
}

@test "restart without --since uses the notBefore of the API server's serving certificate" {
  mkcerts
  run "${CERTS}" restart
  echo "${output}"
  [ "${status}" -eq 0 ]
  calls | grep -q 'openssl s_client'
  calls | grep -q 'rollout restart daemonset/cilium'
}

@test "restart: a --since that is not RFC3339 UTC exits 2; it asks to confirm; it refuses under CI" {
  run "${CERTS}" restart --since yesterday
  [ "${status}" -eq 2 ]
  unset ORRERY_YES
  run "${CERTS}" restart --since "${SINCE}" < /dev/null
  [ "${status}" -eq 2 ]
  no_call 'rollout restart'
  CI=true run "${CERTS}" restart --since "${SINCE}"
  [ "${status}" -eq 2 ]
}

@test "rotate restarts the API clients right after the kubeconfig is fetched, before the bundle" {
  run "${CERTS}" rotate
  [ "${status}" -eq 0 ]
  order ' kubeconfig --force' 'rollout restart daemonset/cilium'
  order 'rollout restart daemonset/cilium' 'get machineconfig'
}

@test "golden: the call sequence of restart" {
  run "${CERTS}" restart --since "${SINCE}"
  [ "${status}" -eq 0 ]
  golden certs-restart.calls < "${BATS_TEST_TMPDIR}/calls"
}

# --- goldens ----------------------------------------------------------------------------------------------------------------

@test "golden: the call sequence of rotate (with the allowed changes applied)" {
  export STUB_PLAN_JSON_FILE="${ROOT}/tests/fixtures/certs/plan-allowed.json"
  run "${CERTS}" rotate
  [ "${status}" -eq 0 ]
  golden certs-rotate.calls < "${BATS_TEST_TMPDIR}/calls"
}

@test "golden: the call sequence of regain" {
  mv "${STATE}/talosconfig" "${BATS_TEST_TMPDIR}/lost"
  run "${CERTS}" regain
  [ "${status}" -eq 0 ]
  golden certs-regain.calls < "${BATS_TEST_TMPDIR}/calls"
}

# --- one bundle per environment ---------------------------------------------------------------------------------------------

# ovh_env: the ovh environment's fixtures: its own state directory, talosconfig (its own CA), endpoints.json and nodes file.
ovh_env() {
  export ORRERY_ENV=ovh
  unset ORRERY_NODES_FILE
  OSTATE="${HOME}/.local/state/orrery/ovh"
  OBUNDLE="${CONF}/ovh/talos-secrets.yaml.age"
  mkdir -p "${OSTATE}" "${CONF}/ovh"
  "${BATS_TEST_DIRNAME}/stubs/certs/mkca" "${BATS_TEST_TMPDIR}/ovhca"
  cp "${BATS_TEST_TMPDIR}/ovhca/talosconfig" "${OSTATE}/talosconfig"
  chmod 600 "${OSTATE}/talosconfig"
  printf '{"api_address": "203.0.113.9", "nodes": {"orrery-ovh-cp1": {"talos_port": 50001}, "orrery-ovh-cp2": {"talos_port": 50002}, "orrery-ovh-cp3": {"talos_port": 50003}}}\n' > "${OSTATE}/endpoints.json"
  export STUB_OS_CA="${BATS_TEST_TMPDIR}/ovhca/os-ca.crt"
}
secrets_bundle() { bash -c 'source "$1"; orrery_secrets_bundle' _ "${ROOT}/scripts/lib/common.sh"; }
# post_plain: STUB_AGE_PLAIN is a bundle holding the CA of the talosconfig in use (STUB_OS_CA), for the post-check of `bundle`.
post_plain() { plain_bundle "${STUB_OS_CA}" "${BATS_TEST_TMPDIR}/plain.yaml" && export STUB_AGE_PLAIN="${BATS_TEST_TMPDIR}/plain.yaml"; }
# plain_bundle CA OUT: a decrypted bundle whose certs.os.crt is the CA file (base64), as STUB_AGE_PLAIN.
plain_bundle() { printf 'certs:\n  os:\n    crt: %s\n    key: SENTINEL-NOT-A-KEY-4b1e\n' "$(base64 -w0 < "$1")" > "$2"; }

@test "orrery_secrets_bundle: the local path when unset or local, the ovh path under ovh, ✗ for any other value" {
  run secrets_bundle
  [ "${status}" -eq 0 ]
  [ "${output}" = "${CONF}/local/talos-secrets.yaml.age" ]
  ORRERY_ENV=local run secrets_bundle
  [ "${output}" = "${CONF}/local/talos-secrets.yaml.age" ]
  ORRERY_ENV=ovh run secrets_bundle
  [ "${output}" = "${CONF}/ovh/talos-secrets.yaml.age" ]
  ORRERY_ENV=prod run secrets_bundle
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"✗"*"ORRERY_ENV"*prod* ]]
}

@test "bundle under ovh writes its own file and leaves the local environment's bundle byte-identical, with no .prev" {
  ovh_env
  # the post-check decrypts the bundle it wrote and compares its CA with the talosconfig's
  post_plain
  cp -p "${BUNDLE}" "${BATS_TEST_TMPDIR}/local.before"
  run "${CERTS}" bundle
  echo "${output}"
  [ "${status}" -eq 0 ]
  [ "$(head -n 1 "${OBUNDLE}")" = "age-encryption.org/v1" ]
  [ "$(stat -c %a "${OBUNDLE}")" = 600 ]
  cmp "${BUNDLE}" "${BATS_TEST_TMPDIR}/local.before"
  [ ! -e "${BUNDLE}.prev" ]
  no_plaintext
}

@test "bundle on local leaves an ovh bundle untouched, with no ovh .prev" {
  # the post-check decrypts the bundle it wrote and compares its CA with the talosconfig's
  post_plain
  mkdir -p "${CONF}/ovh"
  printf 'OVHCIPHERTEXT\n' > "${CONF}/ovh/talos-secrets.yaml.age"
  cp -p "${CONF}/ovh/talos-secrets.yaml.age" "${BATS_TEST_TMPDIR}/ovh.before"
  run "${CERTS}" bundle
  [ "${status}" -eq 0 ]
  cmp "${CONF}/ovh/talos-secrets.yaml.age" "${BATS_TEST_TMPDIR}/ovh.before"
  [ ! -e "${CONF}/ovh/talos-secrets.yaml.age.prev" ]
}

@test "import under ovh decrypts only the ovh bundle; on local only the local environment's" {
  ovh_env
  printf 'age-encryption.org/v1\nOVHCIPHERTEXT\n' > "${OBUNDLE}"
  chmod 600 "${OBUNDLE}"
  printf 'encrypted tfstate stand-in\n' > "${OSTATE}/talos.tfstate"
  ORRERY_BREAK_GLASS=talos-secrets-import run "${CERTS}" import
  echo "${output}"
  [ "${status}" -eq 0 ]
  calls | grep -q "^age -d -i ${KEY} -o .* ${OBUNDLE}$"
  no_call "local/talos-secrets.yaml.age"
}

@test "regain under ovh sets the talos_endpoint endpoints, never the private IPs; local keeps the private IPs" {
  ovh_env
  printf 'age-encryption.org/v1\nOVHCIPHERTEXT\n' > "${OBUNDLE}"
  chmod 600 "${OBUNDLE}"
  rm "${OSTATE}/talosconfig"
  run "${CERTS}" regain
  echo "${output}"
  [ "${status}" -eq 0 ]
  calls | grep -q -- ' config endpoint 203.0.113.9:50001 203.0.113.9:50002 203.0.113.9:50003$'
  no_call 'config endpoint .*10\.232\.'
  calls | grep -q "^age -d -i ${KEY} -o .* ${OBUNDLE}$"
}

# --- check-bundle -----------------------------------------------------------------------------------------------------------

@test "check-bundle: ✓ when the bundle's CA is the talosconfig's, and nothing secret is printed or left" {
  plain_bundle "${STUB_OS_CA}" "${BATS_TEST_TMPDIR}/plain.yaml"
  STUB_AGE_PLAIN="${BATS_TEST_TMPDIR}/plain.yaml" run "${CERTS}" check-bundle
  echo "${output}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ the bundle ~/.config/orrery/local/talos-secrets.yaml.age belongs to the local cluster (its CA is the talosconfig's)"* ]]
  no_plaintext
  no_sentinel
  [[ "${output}" != *BEGIN* ]]
}

@test "check-bundle under ovh: ✓ for the ovh bundle, ✗ exit 1 for the local environment's CA in it" {
  ovh_env
  printf 'age-encryption.org/v1\nOVHCIPHERTEXT\n' > "${OBUNDLE}"
  chmod 600 "${OBUNDLE}"
  plain_bundle "${STUB_OS_CA}" "${BATS_TEST_TMPDIR}/plain.yaml"
  STUB_AGE_PLAIN="${BATS_TEST_TMPDIR}/plain.yaml" run "${CERTS}" check-bundle
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ the bundle ~/.config/orrery/ovh/talos-secrets.yaml.age belongs to the ovh cluster"* ]]
  plain_bundle "${BATS_TEST_TMPDIR}/os/os-ca.crt" "${BATS_TEST_TMPDIR}/other.yaml"
  STUB_AGE_PLAIN="${BATS_TEST_TMPDIR}/other.yaml" run "${CERTS}" check-bundle
  echo "${output}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ the bundle ~/.config/orrery/ovh/talos-secrets.yaml.age does not belong to the ovh cluster"* ]]
  no_plaintext
  no_sentinel
  [[ "${output}" != *BEGIN* ]]
}

@test "check-bundle: a missing bundle, talosconfig or key is ✗ naming the file, exit 1, nothing left" {
  plain_bundle "${STUB_OS_CA}" "${BATS_TEST_TMPDIR}/plain.yaml"
  export STUB_AGE_PLAIN="${BATS_TEST_TMPDIR}/plain.yaml"
  local f
  for f in "${BUNDLE}" "${STATE}/talosconfig" "${KEY}"; do
    mv "${f}" "${f}.gone"
    run "${CERTS}" check-bundle
    echo "${f}: ${output}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"✗"*"${f}"* ]]
    no_plaintext
    no_sentinel
    [[ "${output}" != *BEGIN* ]]
    mv "${f}.gone" "${f}"
  done
}

@test "check-bundle: a failing decrypt is ✗, nothing left" {
  STUB_AGE_FAILS=1 run "${CERTS}" check-bundle
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"* ]]
  no_plaintext
  no_sentinel
}

@test "no script names talos-secrets as a path except lib/common.sh (help text and comments may)" {
  cd "${BATS_TEST_DIRNAME}/.."
  hits=$(find scripts -type f ! -path scripts/lib/common.sh -print0 | xargs -0 awk '
    FNR == 1 { term = "" }
    term != "" { if ($0 == term) term = ""; next }
    /^[ \t]*#/ { next }
    /talos-secrets(-[a-z]+)?\.yaml/ { print FILENAME ":" FNR ": " $0 }
    match($0, /<<-?[ ]*.?[A-Z]+/) { t = substr($0, RSTART, RLENGTH); gsub(/[^A-Z]/, "", t); term = t }')
  [ -z "${hits}" ] || { echo "${hits}"; false; }
}

# --- refusals and usage -----------------------------------------------------------------------------------------------------

@test "rotate, import and regain refuse without a confirmation (exit 2) and change nothing" {
  unset ORRERY_YES ORRERY_BREAK_GLASS
  mv "${STATE}/talosconfig" "${BATS_TEST_TMPDIR}/lost"
  local s
  for s in rotate import regain; do
    run "${CERTS}" "${s}" < /dev/null
    echo "${s}: ${output}"
    [ "${status}" -eq 2 ]
    no_call '^(age|tofu) '
    no_call ' (rotate-ca|gen|kubeconfig) '
    [ ! -e "${STATE}/talosconfig" ]
  done
}

@test "rotate and import are break-glass: ORRERY_YES=1 alone or a wrong name exits 2 naming ORRERY_BREAK_GLASS; only each one's own name passes" {
  local s
  for s in rotate import; do
    ORRERY_BREAK_GLASS='' ORRERY_YES=1 run "${CERTS}" "${s}" < /dev/null
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"ORRERY_BREAK_GLASS="* ]]
    ORRERY_BREAK_GLASS=wrong ORRERY_YES=1 run "${CERTS}" "${s}" < /dev/null
    [ "${status}" -eq 2 ]
    no_call '^(age|tofu) '
  done
  # the other operation's name does not answer this one
  ORRERY_BREAK_GLASS=certs-rotate run "${CERTS}" import < /dev/null
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"ORRERY_BREAK_GLASS=talos-secrets-import"* ]]
  ORRERY_BREAK_GLASS=talos-secrets-import run "${CERTS}" rotate < /dev/null
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"ORRERY_BREAK_GLASS=certs-rotate"* ]]
  no_call ' rotate-ca '
}

@test "rotate, import, regain, bundle and check refuse under CI=true (exit 2)" {
  local s
  for s in rotate import regain bundle check; do
    CI=true run "${CERTS}" "${s}"
    echo "${s}: ${output}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"lab script"* ]]
  done
  no_call '^(age|tofu|talosctl) '
}

@test "certs.sh: -h exits 0, an unknown subcommand and a missing one exit 2" {
  run "${CERTS}" -h
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Usage: scripts/certs.sh"* ]]
  run "${CERTS}" frobnicate
  [ "${status}" -eq 2 ]
  run "${CERTS}"
  [ "${status}" -eq 2 ]
}

@test "restart: kubectl-cnpg, which shells out to a plain kubectl, sees the orrery KUBECONFIG and TALOSCONFIG, not the caller's" {
  KUBECONFIG=/some/other/cluster TALOSCONFIG=/some/other/talos restart
  [ "${status}" -eq 0 ]
  [ "$(sort -u "${BATS_TEST_TMPDIR}/cnpg-env")" = "KUBECONFIG=${HOME}/.local/state/orrery/local/kubeconfig TALOSCONFIG=${HOME}/.local/state/orrery/local/talosconfig" ]
}

@test "the old CERT_TIMEOUT still works as ORRERY_CERT_TIMEOUT_SECONDS, with the ⚠ once" {
  mkcerts
  STUB_SERVING_HANGS=1 CERT_TIMEOUT=1 run "${CERTS}" check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ API server serving certificate: no certificate to read"* ]]
  [ "$(grep -cF '⚠ CERT_TIMEOUT is now ORRERY_CERT_TIMEOUT_SECONDS; CERT_TIMEOUT stops working on 2027-01-15' <<<"${output}")" -eq 1 ]
}

@test "the old CERT_MIN_DAYS still works as --min-days, with the ⚠ once; make certs and CERT_MIN_DAYS too" {
  unset ORRERY_RENAMES_WARNED
  mkcerts
  CERT_MIN_DAYS=5 run --separate-stderr "${CERTS}" check
  [ "${status}" -eq 0 ]
  [ "$(grep -c '✓ .*, not after ' <<< "${output}${stderr}")" -eq 5 ]
  [ "$(grep -cF '⚠ CERT_MIN_DAYS is now --min-days; CERT_MIN_DAYS stops working on 2027-01-15' <<<"${stderr}")" -eq 1 ]
  CERT_MIN_DAYS=5 run --separate-stderr "${CERTS}" check --min-days 6
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"CERT_MIN_DAYS and --min-days are both set, to different values; set only --min-days"* ]]
  run --separate-stderr make -C "${ROOT}" -n certs CERT_MIN_DAYS=9
  [[ "${output}" == *'scripts/certs.sh check --min-days "9"'* ]]
  [ "$(grep -cF '⚠ make certs is now make certs-check' <<<"${output}")" -eq 1 ]
  [ "$(grep -cF '⚠ CERT_MIN_DAYS is now MIN_DAYS' <<<"${stderr}")" -eq 1 ]
}

@test "plan gate: a plan holding only moved resources (no-op with previous_address) is no change: passes, applies nothing" {
  gate moves-only
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ talos plan after the rotation: 0 to add, 0 to change, 0 to destroy"* ]]
  not_applied
}

# --- S52: private temporary directories, outputs through a temporary name ---------------------------------------------------

@test "temp directories are private and certs outputs keep their modes" {
  local lib="${ROOT}/scripts/lib/common.sh" d f
  # the helper: mode 700, under XDG_RUNTIME_DIR when it is set, else under TMPDIR, else /tmp; a base argument wins; no global umask change
  d="$(XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR}" bash -c 'source "$1"; umask >"$2"; make_private_dir' _ "${lib}" "${BATS_TEST_TMPDIR}/umask.after")"
  [[ "${d}" == "${XDG_RUNTIME_DIR}/"* ]]
  [ "$(stat -c %a "${d}")" = 700 ]
  [ "$(cat "${BATS_TEST_TMPDIR}/umask.after")" = "$(umask)" ]
  mkdir "${BATS_TEST_TMPDIR}/tmp"
  d="$(env -u XDG_RUNTIME_DIR TMPDIR="${BATS_TEST_TMPDIR}/tmp" bash -c 'source "$1"; make_private_dir' _ "${lib}")"
  [[ "${d}" == "${BATS_TEST_TMPDIR}/tmp/"* ]]
  [ "$(stat -c %a "${d}")" = 700 ]
  d="$(XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR}" TMPDIR="${BATS_TEST_TMPDIR}/tmp" bash -c 'source "$1"; make_private_dir "$TMPDIR"' _ "${lib}")"
  [[ "${d}" == "${BATS_TEST_TMPDIR}/tmp/"* ]]
  # certs.sh: every output is mode 600, and the kubeconfig is written through a temporary name (never the final path) and renamed
  run "${CERTS}" rotate
  echo "${output}"
  [ "${status}" -eq 0 ]
  for f in "${BUNDLE}" "${BUNDLE}.prev" "${STATE}/talos.tfstate.pre-import" "${STATE}/talosconfig" "${STATE}/kubeconfig" \
    "${STATE}/talosconfig.pre-rotate" "${STATE}/kubeconfig.pre-rotate"; do
    [ "$(stat -c %a "${f}")" = 600 ] || { echo "${f}: $(stat -c %a "${f}")"; false; }
  done
  [ "$(stat -c %a "${BUNDLE%/*}")" = 700 ]
  calls | grep -q -- "kubeconfig --force --merge=false ${STATE}/kubeconfig\.part\$"
  no_call -- "kubeconfig --force --merge=false ${STATE}/kubeconfig\$"
  no_leftover
}
