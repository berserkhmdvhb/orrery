#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# scripts/openbao-key.sh with a stub kubectl and a stub age: no cluster, no real key. The stub age "encrypts" by reversing the base64 of
# its input behind the age header, so the tests can tell the kept copy from the plain key.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  S="${ROOT}/scripts/openbao-key.sh"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_ENV ORRERY_BANNER_SHOWN ORRERY_RUN_ID ORRERY_MAKE_TARGET
  export HOME="${BATS_TEST_TMPDIR}/home" TMPDIR="${BATS_TEST_TMPDIR}/tmp" XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run" ORRERY_BANNER=off
  export STUB_STORE="${BATS_TEST_TMPDIR}/store" ORRERY_KUBECONFIG_FILE="${BATS_TEST_TMPDIR}/kubeconfig"
  CALLS="${BATS_TEST_TMPDIR}/calls"
  COPY="${HOME}/.config/orrery/local/openbao-unseal.key.age"
  mkdir -p "${HOME}/.config/orrery" "${TMPDIR}" "${XDG_RUNTIME_DIR}" "${STUB_STORE}" "${BATS_TEST_TMPDIR}/bin"
  chmod 700 "${XDG_RUNTIME_DIR}"
  : >"${ORRERY_KUBECONFIG_FILE}"
  : >"${CALLS}"
  printf 'made-up identity\n' >"${HOME}/.config/orrery/backup-age.key"
  chmod 600 "${HOME}/.config/orrery/backup-age.key"
  cat >"${BATS_TEST_TMPDIR}/bin/kubectl" <<'EOS'
#!/bin/bash
printf 'kubectl %s\n' "$*" >>"${BATS_TEST_TMPDIR}/calls"
case " $* " in
  *" get secret openbao-unseal "*) [[ ! -f "${STUB_STORE}/secret" ]] || echo secret/openbao-unseal ;;
  *" create -f - "*)
    [[ -z "${STUB_CREATE_FAILS:-}" ]] || { cat >/dev/null; echo "stub: forbidden" >&2; exit 1; }
    cat >"${STUB_STORE}/secret" ;;
  *" apply "*) cat >>"${STUB_STORE}/applied" ;;
esac
EOS
  cat >"${BATS_TEST_TMPDIR}/bin/age" <<'EOS'
#!/bin/bash
printf 'age %s\n' "$*" >>"${BATS_TEST_TMPDIR}/calls"
# what the run log's registrations file and the temporary folders hold while age runs
[[ -z "${ORRERY_LOG_REGS:-}" ]] || { cat "${ORRERY_LOG_REGS}"; find "${TMPDIR}" "${XDG_RUNTIME_DIR}" -type f -exec cat {} +; echo looked; } >>"${BATS_TEST_TMPDIR}/seen" 2>/dev/null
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
  printf '#!/bin/bash\nprintf "age-keygen %%s\\n" "$*" >>"${BATS_TEST_TMPDIR}/calls"\necho age1madeuprecipient\n' >"${BATS_TEST_TMPDIR}/bin/age-keygen"
  chmod +x "${BATS_TEST_TMPDIR}/bin/"*
  stub_path "${BATS_TEST_TMPDIR}/bin"
}

# key: the base64 key in the Secret the stub received.
key() { yq -r '.data.key' "${STUB_STORE}/secret"; }
# leaked KEY: the key (or its bytes in hex) in the script's output or in an argument list. $1 is read before any other run.
no_leak() {
  local k=$1 hex
  hex=$(base64 -d <<<"${k}" | od -An -tx1 | tr -d ' \n')
  [[ "${output}" != *"${k}"* && "${output}" != *"${hex}"* ]] || return 1
  ! grep -qF -e "${k}" -e "${hex}" "${CALLS}"
}

@test "create puts 32 bytes into the Secret openbao-unseal and keeps an encrypted copy" {
  run "${S}" create
  [ "${status}" -eq 0 ] || {
    echo "${output}"
    false
  }
  [ "$(key | base64 -d | wc -c)" -eq 32 ]
  [ "$(yq -r '.metadata.name + " " + .metadata.namespace + " " + (.immutable | tostring)' "${STUB_STORE}/secret")" = "openbao-unseal openbao true" ]
  # in no Velero backup: a backup would hold the key beside the data it opens
  [ "$(yq -r '.metadata.labels["velero.io/exclude-from-backup"]' "${STUB_STORE}/secret")" = true ]
  [ "$(stat -c %a "${COPY}")" = 600 ]
  [ "$(head -n 1 "${COPY}")" = age-encryption.org/v1 ]
  no_leak "$(key)"
  # the only files that hold the key are the stand-in Secret: nothing plain outlives the command
  [ -z "$(grep -rlF -- "$(key)" "${HOME}" "${TMPDIR}" "${XDG_RUNTIME_DIR}" || true)" ]
}

@test "the value is in no output and no argument list, with -v and after a failed create" {
  STUB_CREATE_FAILS=1 run "${S}" -v create
  [ "${status}" -ne 0 ]
  [[ "${output}" == *restore* ]]
  k=$(tail -n +2 "${COPY}" | rev)
  [ "${#k}" -eq 44 ]
  no_leak "${k}"
}

@test "the key reaches no registrations file and no temporary file, in create and in restore" {
  export ORRERY_LOG_REGS="${BATS_TEST_TMPDIR}/regs"
  : >"${ORRERY_LOG_REGS}"
  "${S}" create
  k=$(key)
  [ "${#k}" -eq 44 ]
  rm "${STUB_STORE}/secret"
  "${S}" restore
  grep -q looked "${BATS_TEST_TMPDIR}/seen"
  run ! grep -qF -- "${k}" "${BATS_TEST_TMPDIR}/seen" "${ORRERY_LOG_REGS}"
}

@test "a second create refuses and changes nothing" {
  "${S}" create
  cp "${COPY}" "${BATS_TEST_TMPDIR}/copy.before"
  cp "${STUB_STORE}/secret" "${BATS_TEST_TMPDIR}/secret.before"
  run "${S}" create
  [ "${status}" -eq 2 ]
  cmp "${COPY}" "${BATS_TEST_TMPDIR}/copy.before"
  cmp "${STUB_STORE}/secret" "${BATS_TEST_TMPDIR}/secret.before"
  no_leak "$(key)"
}

@test "create with only the copy left refuses, makes no new key and names restore" {
  "${S}" create
  rm "${STUB_STORE}/secret"
  cp "${COPY}" "${BATS_TEST_TMPDIR}/copy.before"
  run "${S}" create
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"openbao-key.sh restore"* ]]
  cmp "${COPY}" "${BATS_TEST_TMPDIR}/copy.before"
  [ ! -e "${STUB_STORE}/secret" ]
}

@test "create refuses when the Secret exists and no copy does" {
  : >"${STUB_STORE}/secret"
  run "${S}" create
  [ "${status}" -eq 2 ]
  [ ! -e "${COPY}" ]
}

@test "restore brings back the same bytes" {
  "${S}" create
  before=$(key)
  rm "${STUB_STORE}/secret"
  run "${S}" restore
  [ "${status}" -eq 0 ] || {
    echo "${output}"
    false
  }
  no_leak "${before}"
  [ "$(key)" = "${before}" ]
}

@test "restore refuses without a copy, over an existing Secret, and a copy that is not 32 bytes" {
  run "${S}" restore
  [ "${status}" -eq 2 ]
  "${S}" create
  run "${S}" restore
  [ "${status}" -eq 2 ]
  rm "${STUB_STORE}/secret"
  {
    echo age-encryption.org/v1
    printf short | base64 -w0 | rev
  } >"${COPY}"
  run "${S}" restore
  [ "${status}" -eq 1 ]
  [ ! -e "${STUB_STORE}/secret" ]
}

@test "there is no show" {
  run "${S}" show
  [ "${status}" -eq 2 ]
}
