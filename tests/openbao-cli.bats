#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016,SC2030,SC2031 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# scripts/openbao.sh against a stand-in OpenBao (tests/stubs/openbao/openbao_server.py): the real curl over TLS, a stub kubectl whose
# port-forward is the server, a stub age and a stub gcloud. No cluster, no cloud, no real value. Every tool that could get a value is
# wrapped to record its arguments and its environment.

load lib/stub-path

# SENTINEL: a part of every made-up value; it must be in no output, argument list, environment of a tool or file outside the stand-in.
SENTINEL='SENTINEL-value-7f3a'

setup_file() {
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj /CN=stub -addext subjectAltName=IP:127.0.0.1 \
    -keyout "${BATS_FILE_TMPDIR}/tls.key" -out "${BATS_FILE_TMPDIR}/tls.crt" 2>/dev/null
}

setup() {
  env --default-signal=INT true 2>/dev/null || skip "env --default-signal is missing (coreutils 8.31+)"
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  S="${ROOT}/scripts/openbao.sh"
  DRIVE="${BATS_TEST_DIRNAME}/stubs/openbao/pty_drive.py"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_ENV ORRERY_YES ORRERY_BREAK_GLASS ORRERY_BANNER_SHOWN ORRERY_RUN_ID ORRERY_MAKE_TARGET
  export HOME="${BATS_TEST_TMPDIR}/home" TMPDIR="${BATS_TEST_TMPDIR}/tmp" XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run" ORRERY_BANNER=off
  export STUB_BAO_DIR="${BATS_TEST_TMPDIR}/bao" STUB_BAO_CERT_FILE="${BATS_FILE_TMPDIR}/tls.crt" STUB_BAO_KEY_FILE="${BATS_FILE_TMPDIR}/tls.key"
  export STUB_SERVER="${BATS_TEST_DIRNAME}/stubs/openbao/openbao_server.py"
  export ORRERY_KUBECONFIG_FILE="${BATS_TEST_TMPDIR}/kubeconfig"
  ARGS="${BATS_TEST_TMPDIR}/args" ENVS="${BATS_TEST_TMPDIR}/envs"
  COPY="${HOME}/.config/orrery/local/openbao-recovery.key.age"
  local bin="${BATS_TEST_TMPDIR}/bin" t real
  mkdir -p "${HOME}/.config/orrery" "${TMPDIR}" "${XDG_RUNTIME_DIR}" "${STUB_BAO_DIR}" "${bin}"
  chmod 700 "${XDG_RUNTIME_DIR}"
  : >"${ORRERY_KUBECONFIG_FILE}"
  : >"${ARGS}"
  : >"${ENVS}"
  printf 'made-up identity\n' >"${HOME}/.config/orrery/backup-age.key"
  chmod 600 "${HOME}/.config/orrery/backup-age.key"
  for t in curl jq base64 iconv sha256sum tr head stty setsid; do
    real=$(command -v "${t}")
    printf '#!/bin/bash\nprintf "%%s %%s\\n" %s "$*" >>"%s"\n/usr/bin/env >>"%s"\nexec %s "$@"\n' "${t}" "${ARGS}" "${ENVS}" "${real}" >"${bin}/${t}"
  done
  cat >"${bin}/kubectl" <<EOS
#!/bin/bash
printf 'kubectl %s\n' "\$*" >>"${ARGS}"
/usr/bin/env >>"${ENVS}"
case " \$* " in
  *" get --raw /readyz "*) echo ok ;;
  *" get configmap openbao-ca "*) cat "\${STUB_CA_FILE:-${BATS_FILE_TMPDIR}/tls.crt}" ;;
  *" create token bao-admin "*) echo stub.service-account.jwt ;;
  *" port-forward "*)
    [[ ! -e "\${STUB_BAO_DIR}/no-port-forward" ]] || { echo "error: stub: no pod" >&2; exit 1; }
    exec python3 -I "${STUB_SERVER}" ;;
  *) echo "kubectl stub: unexpected: \$*" >&2; exit 1 ;;
esac
EOS
  cat >"${bin}/age" <<'EOS'
#!/bin/bash
printf 'age %s\n' "$*" >>"${BATS_TEST_TMPDIR}/args"
/usr/bin/env >>"${BATS_TEST_TMPDIR}/envs"
out='' mode=enc in=''
while (($#)); do
  case $1 in -o) out=$2; shift ;; -d) mode=dec ;; -i | -r) shift ;; -*) ;; *) in=$1 ;; esac
  shift
done
if [[ ${mode} == enc ]]; then
  [[ -z "${STUB_AGE_FAILS:-}" ]] || { cat >/dev/null; exit 1; }
  { echo age-encryption.org/v1; /usr/bin/base64 -w0 | rev; } >"${out:-/dev/stdout}"
else
  tail -n +2 "${in}" | rev | /usr/bin/base64 -d
fi
EOS
  printf '#!/bin/bash\necho age1madeuprecipient\n' >"${bin}/age-keygen"
  cat >"${bin}/gcloud" <<'EOS'
#!/bin/bash
printf 'gcloud %s\n' "$*" >>"${BATS_TEST_TMPDIR}/args"
/usr/bin/env >>"${BATS_TEST_TMPDIR}/envs"
[[ -z "${STUB_GCLOUD_FAILS:-}" ]] || { echo "ERROR: stub: not found" >&2; exit 1; }
# the payload as gcloud's get(payload.data) prints it: URL-safe base64
/usr/bin/base64 -w0 "${STUB_GCLOUD_FILE}" | /usr/bin/tr '+/' '-_'
echo
EOS
  chmod +x "${bin}/"*
  stub_path "${bin}"
}

teardown() {
  # only a server this test's run started
  [[ ! -f "${STUB_BAO_DIR:-/nonexistent}/server.pid" ]] || ! server_runs || kill "$(<"${STUB_BAO_DIR}/server.pid")" 2>/dev/null || true
}

server_runs() { grep -q openbao_server "/proc/$(<"${STUB_BAO_DIR}/server.pid")/cmdline" 2>/dev/null; }
value_file() { printf '%s/kv/%s/%s\n' "${STUB_BAO_DIR}" "$1" "$2"; }
# seed PATH VALUE [VERSION]: a value that is already there.
seed() {
  local mount=${1%%/*}
  mkdir -p "$(dirname "$(value_file "${mount}" "${1#*/}/x")")"
  printf '%s' "$2" >"$(value_file "${mount}" "${1#*/}/${3:-1}")"
}
# all_revoked: at least one token was issued, none is left, the port-forward is gone and no temporary file is left.
all_revoked() {
  [ -s "${STUB_BAO_DIR}/issued" ] || { echo "no token was issued"; return 1; }
  [ -z "$(tr -d '[:space:]' <"${STUB_BAO_DIR}/tokens")" ] || { echo "a token is still valid: $(<"${STUB_BAO_DIR}/tokens")"; return 1; }
  local i
  for ((i = 0; i < 50; i++)); do server_runs || break; sleep 0.1; done
  ! server_runs || { echo "the port-forward still runs"; return 1; }
  [ -z "$(ls -A "${XDG_RUNTIME_DIR}")" ] || { echo "left: $(ls -AR "${XDG_RUNTIME_DIR}")"; return 1; }
}
# no_leak TEXT: neither a value nor a token in TEXT (the command's output), an argument list, a tool's environment or a file the run left.
no_leak() {
  local text=$1 pattern
  for pattern in "${SENTINEL}" "$(printf '%s' "${SENTINEL}" | /usr/bin/base64 -w0 | cut -c1-20)" s.stub-admin-token s.stub-root-token stub.service-account.jwt stub-otp-0123; do
    [[ "${text}" != *"${pattern}"* ]] || { echo "in the output: ${pattern}"; return 1; }
    ! grep -qF -- "${pattern}" "${ARGS}" || { echo "in an argument list: ${pattern}"; return 1; }
    # BAO_TOKEN is how login hands the token to its own command
    ! grep -v '^BAO_TOKEN=' "${ENVS}" | grep -qF -- "${pattern}" || { echo "in an environment: ${pattern}"; return 1; }
    ! grep -rqF -- "${pattern}" "${HOME}" "${TMPDIR}" "${XDG_RUNTIME_DIR}" || { echo "in a file: ${pattern}"; return 1; }
  done
}
hostile_value() {
  printf -- '-n %s "double" '\''single'\'' $HOME `id` \\ back\n\ttab\r\n' "${SENTINEL}"
  head -c 4096 /dev/zero | /usr/bin/tr '\0' a
  printf 'ü\n\n'
}

# --- put: what arrives, and where a value may come from ----------------------------------------------------------------------------

@test "a value with a newline, a quote, a leading dash and 4 kB arrives unchanged from standard input, the final newlines too" {
  hostile_value >"${BATS_TEST_TMPDIR}/in"
  run "${S}" put apps/shop/dev/api-key <"${BATS_TEST_TMPDIR}/in"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  cmp "${BATS_TEST_TMPDIR}/in" "$(value_file apps shop/dev/api-key/1)"
  no_leak "${output}"
  all_revoked
}

@test "without a final newline none is added; platform paths work" {
  printf 'x-%s' "${SENTINEL}" | "${S}" put platform/alerts/webhook
  [ "$(cat "$(value_file platform alerts/webhook/1)")" = "x-${SENTINEL}" ]
  [ "$(stat -c %s "$(value_file platform alerts/webhook/1)")" -eq $((${#SENTINEL} + 2)) ]
}

@test "at the prompt: typed twice, not echoed, and the typed newline is not part of the value" {
  run python3 -I "${DRIVE}" 'Value (not shown)' "-p ${SENTINEL} \"q\" \\n " 'same again' "-p ${SENTINEL} \"q\" \\n " -- "${S}" put apps/shop/dev/api-key
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  printf '%s' "-p ${SENTINEL} \"q\" \\n " | cmp - "$(value_file apps shop/dev/api-key/1)"
  no_leak "${output}"
  all_revoked
}

@test "two different entries, or an empty one, write nothing" {
  run python3 -I "${DRIVE}" 'Value (not shown)' "${SENTINEL}-a" 'same again' "${SENTINEL}-b" -- "${S}" put apps/shop/dev/api-key
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"differ"* ]]
  [ ! -e "$(value_file apps shop/dev/api-key/1)" ]
  no_leak "${output}"
  all_revoked
  run "${S}" put apps/shop/dev/api-key </dev/null
  [ "${status}" -eq 1 ]
  [ ! -e "$(value_file apps shop/dev/api-key/1)" ]
}

@test "a value that is not text (a NUL byte, or not UTF-8) is refused, nothing written" {
  run bash -c 'printf "a\0b" | "$1" put apps/shop/dev/api-key' _ "${S}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *base64* ]]
  run bash -c 'printf "a\377b" | "$1" put apps/shop/dev/api-key' _ "${S}"
  [ "${status}" -eq 2 ]
  [ ! -e "$(value_file apps shop/dev/api-key/1)" ]
}

@test "a value as an argument is refused with exit 2, is not repeated, and nothing is called" {
  for args in "put apps/shop/dev/api-key ${SENTINEL}" "put apps/shop/dev/api-key --value=${SENTINEL}" "put ${SENTINEL}" \
    "rotate apps/shop/dev/api-key ${SENTINEL}" "copy-from-google name apps/shop/dev/api-key ${SENTINEL}" "${SENTINEL}" "list ${SENTINEL^^}"; do
    # shellcheck disable=SC2086 # the words are the arguments
    ORRERY_BANNER=box run "${S}" ${args}
    [ "${status}" -eq 2 ] || { echo "${args}: ${status}"; false; }
    [[ "${output}" != *"${SENTINEL}"* && "${output}" != *"${SENTINEL^^}"* ]] || { echo "${args}: repeated"; false; }
  done
  [ ! -s "${ARGS}" ]
}

@test "paths outside apps/<service>/<env>/<key> and platform/<name>/<key> are refused before anything is called" {
  local long
  long=$(printf 'a%.0s' {1..41})
  for p in apps/shop/dev apps/shop/dev/key/more platform/x platform/x/y/z secret/a/b/c apps/data/shop/dev/key apps/Shop/dev/key \
    apps/shop/../key apps/shop/dev/key/ /apps/shop/dev/key apps//dev/key apps/shop/dev/-key apps/shop/dev/key- "apps/shop/dev/k y" \
    $'apps/shop/dev/key\nx' "apps/shop/dev/${long}" 'apps/shop/dev/k?version=1' 'apps/shop/dev/%2e%2e' ''; do
    for c in put rotate; do
      run "${S}" "${c}" "${p}" <<<"v"
      [ "${status}" -eq 2 ] || { echo "${c} ${p@Q}: ${status}"; false; }
    done
    run "${S}" copy-from-google name "${p}"
    [ "${status}" -eq 2 ] || { echo "copy ${p@Q}: ${status}"; false; }
  done
  [ ! -s "${ARGS}" ]
}

# --- put on an existing key ---------------------------------------------------------------------------------------------------------

@test "put on an existing key shows the version it replaces and asks; yes writes the next version" {
  seed apps/shop/dev/api-key old 1
  seed apps/shop/dev/api-key old2 2
  run python3 -I "${DRIVE}" 'Type yes' yes 'Value (not shown)' "${SENTINEL}" 'same again' "${SENTINEL}" -- "${S}" put apps/shop/dev/api-key
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"version 2"* ]]
  [ "$(cat "$(value_file apps shop/dev/api-key/3)")" = "${SENTINEL}" ]
  no_leak "${output}"
}

@test "a refused answer changes nothing" {
  seed apps/shop/dev/api-key old
  run python3 -I "${DRIVE}" 'Type yes' no -- "${S}" put apps/shop/dev/api-key
  [ "${status}" -eq 1 ]
  [ ! -e "$(value_file apps shop/dev/api-key/2)" ]
  run ! grep -q '^POST apps/data' "${STUB_BAO_DIR}/requests"
  all_revoked
}

@test "without a terminal an existing key needs -y or ORRERY_YES=1" {
  seed apps/shop/dev/api-key old
  run "${S}" put apps/shop/dev/api-key <<<"${SENTINEL}"
  [ "${status}" -eq 2 ]
  [ ! -e "$(value_file apps shop/dev/api-key/2)" ]
  all_revoked
  run "${S}" -y put apps/shop/dev/api-key <<<"${SENTINEL}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(cat "$(value_file apps shop/dev/api-key/2)")" = "${SENTINEL}" ]
}

@test "a change in between is refused by check-and-set" {
  seed apps/shop/dev/api-key old
  STUB_BUMP='GET apps/metadata' run "${S}" -y put apps/shop/dev/api-key <<<"${SENTINEL}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"changed in between"* ]]
  [ "$(cat "$(value_file apps shop/dev/api-key/2)")" = "changed in between" ]
  [ ! -e "$(value_file apps shop/dev/api-key/3)" ]
  no_leak "${output}"
  all_revoked
}

# --- nothing shows ------------------------------------------------------------------------------------------------------------------

@test "no command shows a value or a token: --verbose, --dry-run, bash -x, bash -v, after an error that echoes the request" {
  local all=''
  for cmd in "put apps/shop/dev/api-key" "rotate apps/shop/dev/api-key" "copy-from-google g-name apps/shop/dev/api-key" "list apps/shop/dev"; do
    printf '%s' "${SENTINEL}" >"${BATS_TEST_TMPDIR}/value"
    export STUB_GCLOUD_FILE="${BATS_TEST_TMPDIR}/value"
    for how in "" -v -n x; do
      if [[ "${how}" == x ]]; then
        # shellcheck disable=SC2086 # the words are the arguments
        run env SHELLOPTS=xtrace:verbose bash -xv "${S}" -y -v ${cmd} <"${BATS_TEST_TMPDIR}/value"
      else
        # shellcheck disable=SC2086
        run "${S}" -y ${how} ${cmd} <"${BATS_TEST_TMPDIR}/value"
      fi
      [ "${status}" -eq 0 ] || { echo "${how} ${cmd}: ${output}"; false; }
      all+="${output}"
    done
    rm "${BATS_TEST_TMPDIR}/value"
  done
  # what rotate wrote, in the plain, -v and bash -x runs above: it is in no output, argument list or environment
  local f random count=0
  for f in "${STUB_BAO_DIR}"/kv/apps/shop/dev/api-key/*; do
    random=$(<"${f}")
    [[ "${random}" =~ ^[A-Za-z0-9]{40}$ ]] || continue
    count=$((count + 1))
    [[ "${all}" != *"${random}"* ]]
    run ! grep -qF -- "${random}" "${ARGS}" "${ENVS}"
  done
  [ "${count}" -ge 3 ]
  STUB_FAIL='POST apps/data' run bash -x "${S}" -v -y put apps/shop/dev/api-key <<<"${SENTINEL}"
  [ "${status}" -eq 1 ]
  all+="${output}"
  STUB_FAIL='POST auth/kubernetes/login' run bash -x "${S}" -v list apps
  [ "${status}" -eq 1 ]
  all+="${output}"
  rm -rf "${STUB_BAO_DIR}/kv"
  no_leak "${all}"
  all_revoked
}

@test "a variable of the caller that is named like one of the script's does not carry the value into a tool's environment" {
  run env b64=x token=x v1=x v2=x value=x reply=x out=x jwt=x key=x "${S}" put apps/shop/dev/api-key <<<"${SENTINEL}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  no_leak "${output}"
  run env -u x SHELLOPTS=allexport "${S}" -y put apps/shop/dev/api-key <<<"${SENTINEL}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  no_leak "${output}"
}

# tree_args PID: the arguments of PID and everything under it, as ps shows them (other tests run beside this one).
tree_args() {
  ps -eww -o pid=,ppid=,args= | awk -v root="$1" '
    { pid[NR] = $1; parent[NR] = $2; line[NR] = $0 }
    END {
      inside[root] = 1
      for (again = 1; again; ) { again = 0; for (i = 1; i <= NR; i++) if (inside[parent[i]] && !inside[pid[i]]) { inside[pid[i]] = 1; again = 1 } }
      for (i = 1; i <= NR; i++) if (inside[pid[i]]) print line[i]
    }'
}

@test "the process list never shows a value or a token, sampled while the command waits" {
  printf '%s' "${SENTINEL}" >"${BATS_TEST_TMPDIR}/value"
  STUB_PAUSE='POST apps/data' STUB_PAUSE_SECONDS=2 "${S}" put apps/shop/dev/api-key <"${BATS_TEST_TMPDIR}/value" >"${BATS_TEST_TMPDIR}/out" 2>&1 &
  local pid=$! n=0
  while kill -0 "${pid}" 2>/dev/null; do
    tree_args "${pid}" >"${BATS_TEST_TMPDIR}/ps"
    if [[ -e "${STUB_BAO_DIR}/paused" ]]; then
      n=$((n + 1))
      grep -q 'curl .*apps/data/shop' "${BATS_TEST_TMPDIR}/ps" && : >"${BATS_TEST_TMPDIR}/saw-curl"
    fi
    run ! grep -qaE -e "${SENTINEL}|s\.stub-admin-token|stub\.service-account\.jwt" "${BATS_TEST_TMPDIR}/ps"
    sleep 0.05
  done
  wait "${pid}"
  [ "${n}" -gt 0 ]
  [ -e "${BATS_TEST_TMPDIR}/saw-curl" ]
}

# --- the token and its end ----------------------------------------------------------------------------------------------------------

@test "the token is revoked after success and after an error" {
  run "${S}" list apps
  all_revoked
  STUB_FAIL='GET apps/metadata' run "${S}" put apps/shop/dev/api-key <<<"v"
  [ "${status}" -eq 1 ]
  all_revoked
}

@test "a revocation that fails is said and is an error, never claimed" {
  STUB_FAIL='POST auth/token/revoke-self' run "${S}" put apps/shop/dev/api-key <<<"v"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"NOT revoked"* ]]
  [[ "${output}" != *"token is revoked"* ]]
}

# run_signalled SIG PAUSE-AT CMD...: start CMD in its own process group (as a terminal would have it), send SIG to the group when the
# server pauses at PAUSE-AT, wait; the status is in RC, the output in OUT. SIG `only:NAME` goes to the script alone: for a pause on an
# answer that holds a token (a signal to the group ends curl too, and then nobody has that token; it ends by itself).
run_signalled() {
  local sig=$1 at=$2 i
  shift 2
  STUB_PAUSE="${at}" STUB_PAUSE_SECONDS=3 setsid env --default-signal=INT,TERM,HUP "$@" >"${BATS_TEST_TMPDIR}/out" 2>&1 <<<"${SENTINEL}" &
  local pid=$!
  for ((i = 0; i < 100; i++)); do
    [[ -e "${STUB_BAO_DIR}/paused" ]] && break
    sleep 0.1
  done
  [[ -e "${STUB_BAO_DIR}/paused" && "${pid}" -gt 1 ]] || { cat "${BATS_TEST_TMPDIR}/out"; return 1; }
  if [[ "${sig}" == only:* ]]; then kill -"${sig#only:}" "${pid}"; else kill -"${sig}" -- "-${pid}"; fi
  RC=0
  wait "${pid}" || RC=$?
  OUT=$(<"${BATS_TEST_TMPDIR}/out")
}

@test "INT, TERM and HUP during a write: the token is revoked, the port-forward stopped, the files removed" {
  for pair in INT:130 TERM:143 HUP:129; do
    rm -f "${STUB_BAO_DIR}/paused"
    run_signalled "${pair%:*}" 'POST apps/data' "${S}" -y put apps/shop/dev/api-key
    [ "${RC}" -eq "${pair#*:}" ] || { echo "${pair}: ${RC} ${OUT}"; false; }
    [[ "${OUT}" == *"token is revoked"* ]] || { echo "${OUT}"; false; }
    all_revoked
  done
}

@test "a signal while the login's answer is on the way: that token is revoked too" {
  run_signalled only:TERM 'POST auth/kubernetes/login' "${S}" list apps
  [ "${RC}" -eq 143 ] || { echo "${OUT}"; false; }
  all_revoked
}

@test "login runs the command with the address, the CA and the token in its environment only, and revokes the token" {
  run "${S}" login -- bash -c 'curl -sS --cacert "$BAO_CACERT" -o /dev/null -w "%{http_code} " -H @<(printf "X-Vault-Token: %s" "$BAO_TOKEN") "$BAO_ADDR/v1/auth/token/lookup-self"; [[ $BAO_ADDR == https://127.0.0.1:* ]] && echo ran; exit 7'
  [ "${status}" -eq 7 ] || { echo "${output}"; false; }
  [[ "${output}" == *"200 ran"* ]]
  [[ "${output}" == *BAO_TOKEN* ]]
  [[ "${output}" == *"token is revoked"* ]]
  [[ "${output}" != *s.stub-admin-token* ]]
  run ! grep -q s.stub-admin "${ARGS}"
  all_revoked
  grep -q 'create token bao-admin --audience=openbao --duration=10m' "${ARGS}"
}

@test "login removes its token at the end, also after Ctrl-C and TERM" {
  for pair in INT:130 TERM:143; do
    rm -f "${STUB_BAO_DIR}/paused"
    run_signalled "${pair%:*}" 'GET auth/token/lookup-self' "${S}" login -- bash -c 'curl -sS -o /dev/null --cacert "$BAO_CACERT" -H @<(printf "X-Vault-Token: %s" "$BAO_TOKEN") "$BAO_ADDR/v1/auth/token/lookup-self"'
    [ "${RC}" -eq "${pair#*:}" ] || { echo "${pair}: ${RC} ${OUT}"; false; }
    all_revoked
  done
}

@test "login without a command and without a terminal is refused before a token is made" {
  run "${S}" login </dev/null
  [ "${status}" -eq 2 ]
  [ ! -s "${ARGS}" ]
}

@test "output cut off by a closed pipe still revokes the token" {
  local i
  for ((i = 0; i < 30; i++)); do seed "apps/shop/dev/key-${i}" v; done
  run bash -c '"$1" list apps/shop/dev | head -n 1' _ "${S}"
  for ((i = 0; i < 100; i++)); do [[ -s "${STUB_BAO_DIR}/tokens" ]] || break; sleep 0.1; done
  all_revoked
}

# --- list, rotate, copy-from-google -------------------------------------------------------------------------------------------------

@test "list shows names and versions, never values; a folder, a key, nothing" {
  seed apps/shop/dev/api-key "${SENTINEL}" 1
  seed apps/shop/dev/api-key "${SENTINEL}" 2
  seed apps/shop/dev/db-password "${SENTINEL}"
  run --separate-stderr "${S}" list apps/shop/dev
  [ "${status}" -eq 0 ]
  [ "${lines[0]}" = "apps/shop/dev/api-key version 2" ]
  [ "${lines[1]}" = "apps/shop/dev/db-password version 1" ]
  run --separate-stderr "${S}" list apps
  [ "${output}" = "apps/shop/" ]
  run --separate-stderr "${S}" list apps/shop/dev/api-key
  [ "${output}" = "apps/shop/dev/api-key version 2" ]
  run "${S}" list apps/nope
  [ "${status}" -eq 1 ]
  run ! grep -q '/data/' "${STUB_BAO_DIR}/requests"
  run "${S}" get apps/shop/dev/api-key
  [ "${status}" -eq 2 ]
}

@test "rotate writes a new random value of letters and digits, 40 long or --length; it asks like put and says what must follow" {
  run "${S}" rotate apps/shop/dev/api-key
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  first=$(<"$(value_file apps shop/dev/api-key/1)")
  [[ "${first}" =~ ^[A-Za-z0-9]{40}$ ]]
  [[ "${output}" == *restart* ]]
  [[ "${output}" != *"${first}"* ]]
  run "${S}" rotate apps/shop/dev/api-key
  [ "${status}" -eq 2 ]
  run "${S}" -y rotate apps/shop/dev/api-key --length 64
  second=$(<"$(value_file apps shop/dev/api-key/2)")
  [[ "${second}" =~ ^[A-Za-z0-9]{64}$ && "${second:0:40}" != "${first}" ]]
  run ! grep -qF -e "${first}" -e "${second}" "${ARGS}" "${ENVS}"
  for n in 15 4097 x ''; do
    run "${S}" rotate apps/shop/dev/other --length "${n}"
    [ "${status}" -eq 2 ]
  done
}

@test "copy-from-google writes the bytes, compares by hash and keeps them off arguments, files and the screen (stub gcloud)" {
  hostile_value >"${BATS_TEST_TMPDIR}/google"
  export STUB_GCLOUD_FILE="${BATS_TEST_TMPDIR}/google"
  run "${S}" copy-from-google shop_dev-api-key apps/shop/dev/api-key
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  cmp "${STUB_GCLOUD_FILE}" "$(value_file apps shop/dev/api-key/1)"
  [[ "${output}" == *"same SHA-256"* ]]
  grep -q '^gcloud secrets versions access latest --secret=shop_dev-api-key ' "${ARGS}"
  rm "${STUB_GCLOUD_FILE}"
  no_leak "${output}"
  all_revoked
}

@test "copy-from-google: a copy that reads back differently is an error, never called the same" {
  printf '%s' "${SENTINEL}" >"${BATS_TEST_TMPDIR}/google"
  STUB_MANGLE=1 STUB_GCLOUD_FILE="${BATS_TEST_TMPDIR}/google" run "${S}" copy-from-google name apps/shop/dev/api-key
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"does not have the SHA-256"* && "${output}" != *"same SHA-256"* ]]
  all_revoked
}

@test "copy-from-google: gcloud's failure writes nothing; a refused answer does not read Google at all; bad names are refused" {
  STUB_GCLOUD_FAILS=1 STUB_GCLOUD_FILE=/dev/null run "${S}" copy-from-google nope apps/shop/dev/api-key
  [ "${status}" -eq 1 ]
  [ ! -e "$(value_file apps shop/dev/api-key/1)" ]
  all_revoked
  seed apps/shop/dev/api-key old
  : >"${ARGS}"
  run python3 -I "${DRIVE}" 'Type yes' no -- "${S}" copy-from-google name apps/shop/dev/api-key
  [ "${status}" -eq 1 ]
  run ! grep -q '^gcloud' "${ARGS}"
  for n in '-x' 'a b' 'a/b' ''; do
    run "${S}" copy-from-google "${n}" apps/shop/dev/api-key
    [ "${status}" -eq 2 ]
  done
}

# --- break glass --------------------------------------------------------------------------------------------------------------------

@test "recovery-keygen keeps one encrypted share, takes it into use only after the copy reads back, and never shows it" {
  run "${S}" recovery-keygen
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  key=$(<"${STUB_BAO_DIR}/recovery-key")
  [ "$(stat -c %a "${COPY}")" = 600 ]
  [ "$(tail -n +2 "${COPY}" | rev | /usr/bin/base64 -d)" = "${key}" ]
  [[ "${output}" != *"${key}"* ]]
  run ! grep -qF -- "${key}" "${ARGS}" "${ENVS}"
  [ -z "$(grep -rlF -- "${key}" "${HOME}" "${TMPDIR}" "${XDG_RUNTIME_DIR}" || true)" ]
  all_revoked
}

@test "a second recovery-keygen is refused and changes nothing, with the copy, or with a key and no copy" {
  "${S}" recovery-keygen
  cp "${COPY}" "${BATS_TEST_TMPDIR}/before"
  : >"${STUB_BAO_DIR}/requests"
  run "${S}" -y recovery-keygen
  [ "${status}" -eq 2 ]
  cmp "${COPY}" "${BATS_TEST_TMPDIR}/before"
  run ! grep -qE '^(POST|DELETE) sys/rotate' "${STUB_BAO_DIR}/requests"
  rm "${COPY}"
  run "${S}" recovery-keygen
  [ "${status}" -eq 2 ]
  [ ! -e "${COPY}" ]
  run ! grep -qE '^(POST|DELETE) sys/rotate' "${STUB_BAO_DIR}/requests"
  all_revoked
}

@test "recovery-keygen: a copy that cannot be written means OpenBao gets no new key" {
  STUB_AGE_FAILS=1 run "${S}" recovery-keygen
  [ "${status}" -eq 1 ]
  [ ! -e "${COPY}" ]
  [ ! -e "${STUB_BAO_DIR}/recovery-key" ]
  [ ! -e "${STUB_BAO_DIR}/recovery-pending" ]
}

@test "recovery-keygen: a verification that fails removes the copy of the key that never counted" {
  STUB_FAIL='POST sys/rotate/recovery/verify' STUB_FAIL_STATUS=400 run "${S}" recovery-keygen
  [ "${status}" -eq 1 ]
  [ ! -e "${COPY}" ]
  [ ! -e "${STUB_BAO_DIR}/recovery-key" ]
  all_revoked
}

@test "recover: break-glass confirm, a root token from the kept key without a Kubernetes login, revoked and checked dead at the end" {
  "${S}" recovery-keygen
  : >"${STUB_BAO_DIR}/issued"
  : >"${ARGS}"
  run "${S}" -y recover -- true </dev/null
  [ "${status}" -eq 2 ]
  [[ "${output}" == *ORRERY_BREAK_GLASS=openbao-recover* ]]
  [ ! -s "${ARGS}" ]
  export STUB_ROOT_ENABLED=1 ORRERY_BREAK_GLASS=openbao-recover
  run "${S}" -v recover -- bash -c 'curl -sS --cacert "$BAO_CACERT" -o /dev/null -w "%{http_code} root-ran" -H @<(printf "X-Vault-Token: %s" "$BAO_TOKEN") "$BAO_ADDR/v1/auth/token/lookup-self"'
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"200 root-ran"* ]]
  [[ "${output}" == *"token is revoked"* ]]
  grep -q s.stub-root "${STUB_BAO_DIR}/issued"
  run ! grep -q 'create token' "${ARGS}"
  all_revoked
  key=$(<"${STUB_BAO_DIR}/recovery-key")
  [[ "${output}" != *"${key}"* && "${output}" != *s.stub-root* ]]
  run ! grep -qF -e "${key}" -e s.stub-root "${ARGS}"
  run_signalled only:TERM 'POST sys/decode-token' "${S}" recover -- true
  [ "${RC}" -eq 143 ] || { echo "${OUT}"; false; }
  all_revoked
}

@test "recover says how to open generate-root when it is closed, and without the kept copy it refuses" {
  export ORRERY_BREAK_GLASS=openbao-recover
  run "${S}" recover -- true
  [ "${status}" -eq 2 ]
  "${S}" recovery-keygen
  run "${S}" recover -- true
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Break glass"* ]]
}

# --- review round 1 -------------------------------------------------------------------------------------------------------------

@test "a multi-byte character across byte 4096 arrives unchanged, by put and from Google, and compares the same" {
  { head -c 4094 /dev/zero | /usr/bin/tr '\0' a; printf 'ü'; } >"${BATS_TEST_TMPDIR}/in"
  "${S}" put apps/shop/dev/api-key <"${BATS_TEST_TMPDIR}/in"
  cmp "${BATS_TEST_TMPDIR}/in" "$(value_file apps shop/dev/api-key/1)"
  STUB_GCLOUD_FILE="${BATS_TEST_TMPDIR}/in" run "${S}" -y copy-from-google name apps/shop/dev/api-key
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  cmp "${BATS_TEST_TMPDIR}/in" "$(value_file apps shop/dev/api-key/2)"
}

# root_ready: a kept recovery key, generate-root open, nothing issued yet.
root_ready() {
  "${S}" recovery-keygen
  : >"${STUB_BAO_DIR}/issued"
  export STUB_ROOT_ENABLED=1 ORRERY_BREAK_GLASS=openbao-recover
}

@test "a signal while generate-root answers, to the group or the script alone, leaves no root token" {
  root_ready
  for at in update decode-token; do
    for sig in INT:130 TERM:143 HUP:129 only:TERM:143; do
      rm -f "${STUB_BAO_DIR}/paused"
      : >"${STUB_BAO_DIR}/issued"
      run_signalled "${sig%:*}" "POST sys/$([[ ${at} == update ]] && echo generate-root/update || echo decode-token)" "${S}" recover -- true
      [ "${RC}" -eq "${sig##*:}" ] || { echo "${at} ${sig}: ${RC} ${OUT}"; false; }
      grep -q s.stub-root "${STUB_BAO_DIR}/issued"
      all_revoked || { echo "${at} ${sig}: ${OUT}"; false; }
      [[ "${OUT}" == *"token is revoked"* ]]
    done
  done
}

@test "a group signal while the login is answered leaves no token" {
  run_signalled TERM 'POST auth/kubernetes/login' "${S}" list apps
  [ "${RC}" -eq 143 ] || { echo "${OUT}"; false; }
  all_revoked
}

@test "a failing decode-token still ends with the root token revoked" {
  root_ready
  STUB_FAIL='POST sys/decode-token' run "${S}" recover -- true
  [ "${status}" -eq 1 ]
  grep -q s.stub-root "${STUB_BAO_DIR}/issued"
  all_revoked
  [[ "${output}" == *"token is revoked"* && "${output}" != *s.stub-root* && "${output}" != *stub-otp* ]]
}

@test "when generate-root's last answer is lost or unclear, it warns that a root token may exist; a refusal does not" {
  root_ready
  STUB_DROP='POST sys/generate-root/update' run "${S}" recover -- true
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"root token may exist"* && "${output}" == *"troubleshooting.md"* ]] || { echo "${output}"; false; }
  [[ "${output}" != *"token is revoked"* ]]
  STUB_FAIL='POST sys/generate-root/update' run "${S}" recover -- true
  [[ "${output}" == *"root token may exist"* ]]
  STUB_FAIL='POST sys/generate-root/update' STUB_FAIL_STATUS=400 run "${S}" recover -- true
  [ "${status}" -eq 1 ]
  [[ "${output}" != *"root token may exist"* ]]
}

@test "a signal during the revocation does not stop it" {
  seed apps/shop/dev/api-key v # the command succeeds, so the revocation is its own last step, not the exit path's
  for sig in INT TERM HUP; do
    rm -f "${STUB_BAO_DIR}/paused"
    run_signalled "${sig}" 'POST auth/token/revoke-self' "${S}" list apps
    all_revoked || { echo "${sig}: ${RC} ${OUT}"; false; }
    [[ "${OUT}" == *"token is revoked"* ]]
  done
}

@test "recovery-keygen keeps the copy when the verification gives no clear refusal, and says how to find out" {
  STUB_FAIL='POST sys/rotate/recovery/verify' run "${S}" recovery-keygen
  [ "${status}" -eq 1 ]
  [ -e "${COPY}" ]
  [[ "${output}" == *"may or may not be in use"* && "${output}" == *"bao status"* ]] || { echo "${output}"; false; }
  rm "${COPY}"
  STUB_DROP='POST sys/rotate/recovery/verify' run "${S}" recovery-keygen
  [ "${status}" -eq 1 ]
  [ "$(tail -n +2 "${COPY}" | rev | /usr/bin/base64 -d)" = "$(<"${STUB_BAO_DIR}/recovery-key")" ]
  [[ "${output}" == *"may or may not be in use"* ]]
  all_revoked
}

@test "another CA in the ConfigMap: it fails and no request arrives" {
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj /CN=other -addext subjectAltName=IP:127.0.0.1 \
    -keyout "${BATS_TEST_TMPDIR}/other.key" -out "${BATS_TEST_TMPDIR}/other.crt" 2>/dev/null
  STUB_CA_FILE="${BATS_TEST_TMPDIR}/other.crt" run "${S}" put apps/shop/dev/api-key <<<"v"
  [ "${status}" -eq 1 ]
  [ ! -e "${STUB_BAO_DIR}/requests" ]
}

@test "a port-forward that died is started once more to revoke; if that fails too, it says NOT revoked" {
  run "${S}" login -- bash -c 'kill "$(<"${STUB_BAO_DIR}/server.pid")"; sleep 0.5'
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"token is revoked"* ]]
  all_revoked
  run "${S}" login -- bash -c ': >"${STUB_BAO_DIR}/no-port-forward"; kill "$(<"${STUB_BAO_DIR}/server.pid")"; sleep 0.5'
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"NOT revoked"* && "${output}" != *"token is revoked"* ]] || { echo "${output}"; false; }
  [ -z "$(ls -A "${XDG_RUNTIME_DIR}")" ]
}

@test "a caller's exported random, encoded or out does not carry a new value or a root token into a tool's environment" {
  run env random=x encoded=x out=x otp=x "${S}" rotate apps/shop/dev/api-key
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  run ! grep -qF -- "$(<"$(value_file apps shop/dev/api-key/1)")" "${ARGS}" "${ENVS}"
  root_ready
  : >"${ENVS}"
  run env random=x encoded=x out=x otp=x "${S}" recover -- true
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  run ! grep -qE '^(encoded|out|otp)=.{8}' "${ENVS}"
}

@test "Ctrl-C at the no-echo prompt leaves the terminal echoing" {
  run python3 -I "${DRIVE}" 'Value (not shown)' $'\x03' -- /bin/bash -c 'trap : INT; "$0" put apps/shop/dev/api-key; echo "status $?"; /usr/bin/stty -a' "${S}"
  [[ "${output}" == *"status 130"* ]] || { echo "${output}"; false; }
  local shown="${output//$'\r'/ }"
  shown=" ${shown//$'\n'/ } "
  [[ "${shown}" == *" echo "* && "${shown}" != *" -echo "* ]] || { echo "${output}"; false; }
  all_revoked
}
