#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016,SC2030,SC2031 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# scripts/openbao.sh seed: the lab's own values go into OpenBao, only where the store has none, and OpenBao's CA to the namespaces that
# read it. Against the stand-in OpenBao (tests/stubs/openbao/openbao_server.py) and a stub kubectl. No cluster, no real value.

load lib/stub-path

SENTINEL='SENTINEL-value-7f3a'
setup_file() {
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj /CN=stub -addext subjectAltName=IP:127.0.0.1 \
    -keyout "${BATS_FILE_TMPDIR}/tls.key" -out "${BATS_FILE_TMPDIR}/tls.crt" 2>/dev/null
}

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  S="${ROOT}/scripts/openbao.sh"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_ENV ORRERY_YES ORRERY_BANNER_SHOWN ORRERY_RUN_ID ORRERY_MAKE_TARGET
  export HOME="${BATS_TEST_TMPDIR}/home" TMPDIR="${BATS_TEST_TMPDIR}/tmp" XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run" ORRERY_BANNER=off
  export STUB_BAO_DIR="${BATS_TEST_TMPDIR}/bao" STUB_BAO_CERT_FILE="${BATS_FILE_TMPDIR}/tls.crt" STUB_BAO_KEY_FILE="${BATS_FILE_TMPDIR}/tls.key"
  export STUB_SERVER="${BATS_TEST_DIRNAME}/stubs/openbao/openbao_server.py" STUB_LIVE="${BATS_TEST_TMPDIR}/live"
  export ORRERY_KUBECONFIG_FILE="${BATS_TEST_TMPDIR}/kubeconfig"
  export ORRERY_GRAFANA_PASSWORD_FILE="${BATS_TEST_TMPDIR}/pw/grafana-admin-password"
  export ORRERY_BACKUP_S3_FILE="${BATS_TEST_TMPDIR}/pw/backup-s3.env"
  export ORRERY_TELEGRAM_FILE="${BATS_TEST_TMPDIR}/pw/telegram.env"
  ARGS="${BATS_TEST_TMPDIR}/args" APPLIED="${BATS_TEST_TMPDIR}/applied"
  export ARGS APPLIED
  local bin="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${HOME}" "${TMPDIR}" "${XDG_RUNTIME_DIR}" "${STUB_BAO_DIR}" "${STUB_LIVE}" "${bin}" "${BATS_TEST_TMPDIR}/pw"
  chmod 700 "${XDG_RUNTIME_DIR}"
  : >"${ORRERY_KUBECONFIG_FILE}"
  : >"${ARGS}"
  : >"${APPLIED}"
  cat >"${bin}/kubectl" <<EOS
#!/bin/bash
printf 'kubectl %s\n' "\$*" >>"\${ARGS}"
case " \$* " in
  *" get --raw /readyz "*) echo ok ;;
  *" get configmap openbao-ca "*) cat "${BATS_FILE_TMPDIR}/tls.crt" ;;
  *" get secret openbao-tls "*) base64 -w0 "${BATS_FILE_TMPDIR}/tls.crt" ;;
  *" get secret "*)
    all="\$*" ns='' name=''
    key=\${all##*.data.}
    key=\${key%\\}}
    while ((\$#)); do
      case \$1 in -n) ns=\$2; shift ;; secret) name=\$2; shift ;; esac
      shift
    done
    [[ ! -e "\${STUB_LIVE}/\${ns}.\${name}.\${key}" ]] || base64 -w0 "\${STUB_LIVE}/\${ns}.\${name}.\${key}" ;;
  *" apply "*) cat >>"\${APPLIED}"; echo --- >>"\${APPLIED}" ;;
  *" create token bao-admin "*) echo stub.service-account.jwt ;;
  *" port-forward "*)
    [[ ! -e "\${STUB_BAO_DIR}/no-port-forward" ]] || { echo "error: stub: no pod" >&2; exit 1; }
    exec python3 -I "${STUB_SERVER}" ;;
  *) echo "kubectl stub: unexpected: \$*" >&2; exit 1 ;;
esac
EOS
  chmod +x "${bin}/kubectl"
  # curl and jq record their arguments too, then run for real
  local tool
  for tool in curl jq; do
    printf '#!/bin/bash\nprintf "%s %%s\\n" "$*" >>"${ARGS}"\nexec %q "$@"\n' "${tool}" "$(command -v "${tool}")" >"${bin}/${tool}"
    chmod +x "${bin}/${tool}"
  done
  stub_path "${bin}"
}

teardown() {
  # only a server this test's run started
  [[ ! -f "${STUB_BAO_DIR:-/nonexistent}/server.pid" ]] || ! grep -q openbao_server "/proc/$(<"${STUB_BAO_DIR}/server.pid")/cmdline" 2>/dev/null ||
    kill "$(<"${STUB_BAO_DIR}/server.pid")" 2>/dev/null || true
}

live() { printf '%s' "$2" >"${STUB_LIVE}/$1"; }
stored() { cat "${STUB_BAO_DIR}/kv/$1/1"; }
in_store() { mkdir -p "${STUB_BAO_DIR}/kv/$1" && printf '%s' "$2" >"${STUB_BAO_DIR}/kv/$1/1"; }
files() {
  printf '%s' "file-grafana-${SENTINEL}" >"${ORRERY_GRAFANA_PASSWORD_FILE}"
  printf 'S3_ENDPOINT=https://e.example.invalid\nS3_BUCKET=b\nS3_ACCESS_KEY_ID=file-id-%s\nS3_SECRET_ACCESS_KEY="file-key-%s"\n' "${SENTINEL}" "${SENTINEL}" >"${ORRERY_BACKUP_S3_FILE}"
  printf 'TELEGRAM_BOT_TOKEN=file-bot-%s\nTELEGRAM_CHAT_ID=file-chat-%s\n' "${SENTINEL}" "${SENTINEL}" >"${ORRERY_TELEGRAM_FILE}"
  chmod 600 "${ORRERY_GRAFANA_PASSWORD_FILE}" "${ORRERY_BACKUP_S3_FILE}" "${ORRERY_TELEGRAM_FILE}"
}
live_secrets() {
  live monitoring.grafana-admin.admin-password "live-grafana-${SENTINEL}"
  live monitoring.alertmanager-telegram.bot-token "live-bot-${SENTINEL}"
  live monitoring.alertmanager-telegram.chat-id "live-chat-${SENTINEL}"
  live app.app-db-credentials.password "live-db-${SENTINEL}"
  live app.app-secrets.DB_PASSWORD "live-db-${SENTINEL}"
  live app.app-secrets.STATS_PASS "live-stats-${SENTINEL}"
  live app.app-db-backup-s3.ACCESS_KEY_ID "live-id-${SENTINEL}"
  live app.app-db-backup-s3.ACCESS_SECRET_KEY "live-key-${SENTINEL}"
  live velero.velero-r2-credentials.cloud "$(printf '[default]\naws_access_key_id=velero-id-%s\naws_secret_access_key=velero-key-%s' "${SENTINEL}" "${SENTINEL}")"
}
nothing_written() { [ ! -d "${STUB_BAO_DIR}/kv" ] && [ ! -s "${APPLIED}" ]; }
# no_leak OUTPUT: no value of a file, a live Secret or the store, plain or base64, in the output, in the arguments of kubectl, curl and
# jq, in what kubectl got on standard input, or in a file left behind.
no_leak() {
  local f v i out="${BATS_TEST_TMPDIR}/output" needles="${BATS_TEST_TMPDIR}/needles"
  printf '%s\n' "$1" >"${out}"
  {
    printf '%s\n' "${SENTINEL}"
    # base64 of the marker at each of the three offsets it can have inside a longer value
    for i in '' x xx; do
      v=$(printf '%s%s' "${i}" "${SENTINEL}" | base64 -w0)
      printf '%s\n' "${v:4:16}"
    done
    # every whole value, random ones included, and its base64
    while IFS= read -r f; do
      v=$(<"${f}")
      ((${#v} >= 16)) && [[ "${v}" != *$'\n'* ]] || continue
      printf '%s\n' "${v}"
      printf '%s' "${v}" | base64 -w0 | tr -d '=' && echo
    done < <(find "${STUB_LIVE}" "${STUB_BAO_DIR}/kv" -type f 2>/dev/null)
  } >"${needles}"
  ! grep -qF -f "${needles}" "${out}" || { echo "a value in the output"; return 1; }
  ! grep -qF -f "${needles}" "${ARGS}" || { echo "a value in an argument list"; return 1; }
  ! grep -qF -f "${needles}" "${APPLIED}" || { echo "a value in an applied manifest"; return 1; }
  ! grep -rqF -f "${needles}" "${TMPDIR}" "${XDG_RUNTIME_DIR}" "${HOME}" || { echo "a value left in a file"; return 1; }
}

@test "seed takes the live Secrets' values, one database password, before the files'" {
  files
  live_secrets
  run "${S}" seed
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(stored platform/monitoring/grafana-admin-password)" = "live-grafana-${SENTINEL}" ]
  [ "$(stored platform/monitoring/telegram-bot-token)" = "live-bot-${SENTINEL}" ]
  [ "$(stored platform/monitoring/telegram-chat-id)" = "live-chat-${SENTINEL}" ]
  [ "$(stored apps/app/local/db-password)" = "live-db-${SENTINEL}" ]
  [ "$(stored apps/app/local/stats-pass)" = "live-stats-${SENTINEL}" ]
  [ "$(stored apps/app/local/backup-access-key-id)" = "live-id-${SENTINEL}" ]
  [ "$(stored apps/app/local/backup-secret-access-key)" = "live-key-${SENTINEL}" ]
  [ "$(stored platform/velero/access-key-id)" = "velero-id-${SENTINEL}" ]
  [ "$(stored platform/velero/secret-access-key)" = "velero-key-${SENTINEL}" ]
  no_leak "${output}"
}

@test "seed on an empty cluster takes the files', else makes random values, and keeps a made Grafana password in its file" {
  run "${S}" seed
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "$(stored apps/app/local/db-password)" =~ ^[0-9a-f]{48}$ ]]
  [[ "$(stored apps/app/local/stats-pass)" =~ ^[0-9a-f]{48}$ ]]
  [ "$(stored platform/monitoring/grafana-admin-password)" = "$(cat "${ORRERY_GRAFANA_PASSWORD_FILE}")" ]
  [ "$(stat -c %a "${ORRERY_GRAFANA_PASSWORD_FILE}")" = 600 ]
  # no backup file: no key is invented
  [ ! -e "${STUB_BAO_DIR}/kv/platform/velero" ]
  [ ! -e "${STUB_BAO_DIR}/kv/apps/app/local/backup-access-key-id" ]
  [[ "${output}" == *"backup-s3.env does not exist"* ]]
  # no bot file: no token and no number are invented
  [ ! -e "${STUB_BAO_DIR}/kv/platform/monitoring/telegram-bot-token" ]
  [ ! -e "${STUB_BAO_DIR}/kv/platform/monitoring/telegram-chat-id" ]
  [[ "${output}" == *"telegram.env does not exist"* ]]
  no_leak "${output}"
}

@test "seed never replaces a value; a file that differs is named with the command, no value shown; a second run writes nothing" {
  files
  in_store platform/monitoring/grafana-admin-password "store-grafana-${SENTINEL}"
  run "${S}" seed
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(stored platform/monitoring/grafana-admin-password)" = "store-grafana-${SENTINEL}" ]
  [[ "${output}" == *"platform/monitoring/grafana-admin-password"*"differs"*"ORRERY_ENV=local scripts/openbao.sh -y put platform/monitoring/grafana-admin-password"* ]]
  [ "$(stored platform/velero/access-key-id)" = "file-id-${SENTINEL}" ]
  no_leak "${output}"
  : >"${STUB_BAO_DIR}/requests"
  run "${S}" seed
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  run ! grep -q '^POST apps/\|^POST platform/' "${STUB_BAO_DIR}/requests"
  [ -z "$(find "${STUB_BAO_DIR}/kv" -type f ! -name 1)" ]
}

@test "the commands seed prints for a differing file replace the value when they are run without a terminal" {
  files
  in_store platform/monitoring/grafana-admin-password "store-grafana-${SENTINEL}"
  in_store platform/velero/access-key-id "store-id-${SENTINEL}"
  run "${S}" seed
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  local seeded="${output}" line cmd
  line=$(grep 'grafana-admin-password: the file' <<<"${seeded}")
  cmd=${line#*To replace it: }
  run bash -c "cd '${ROOT}' && ${cmd}" </dev/null
  [ "${status}" -eq 0 ] || { echo "${cmd}"; echo "${output}"; false; }
  [ "$(cat "${STUB_BAO_DIR}/kv/platform/monitoring/grafana-admin-password/2")" = "file-grafana-${SENTINEL}" ]
  line=$(grep 'platform/velero/access-key-id: the file' <<<"${seeded}")
  cmd=${line#*To replace it: }
  run bash -c "cd '${ROOT}' && printf typed-value | ${cmd%%   (*}"
  [ "${status}" -eq 0 ] || { echo "${cmd}"; echo "${output}"; false; }
  [ "$(cat "${STUB_BAO_DIR}/kv/platform/velero/access-key-id/2")" = typed-value ]
}

@test "seed publishes the CA to openbao, monitoring, velero and app, and makes no Secret" {
  run "${S}" seed
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(yq 'select(.kind == "ConfigMap") | .metadata.namespace + "/" + .metadata.name' "${APPLIED}" | grep -v '^---' | sort | tr '\n' ' ')" = "app/openbao-ca monitoring/openbao-ca openbao/openbao-ca velero/openbao-ca " ]
  grep -q 'BEGIN CERTIFICATE' "${APPLIED}"
  run ! grep -q 'kind: Secret' "${APPLIED}"
}

@test "seed changes nothing without an active OpenBao, or when the login is refused" {
  files
  live_secrets
  touch "${STUB_BAO_DIR}/no-port-forward"
  run "${S}" seed
  [ "${status}" -ne 0 ]
  [[ "${output}" == *sealed* ]] || { echo "${output}"; false; }
  nothing_written
  rm "${STUB_BAO_DIR}/no-port-forward"
  STUB_FAIL='POST auth/kubernetes/login' STUB_FAIL_STATUS=403 run "${S}" seed
  [ "${status}" -ne 0 ]
  [[ "${output}" == *403* ]]
  nothing_written
  no_leak "${output}"
}

@test "seed stops, writing nothing, when the two database Secrets hold different passwords" {
  live app.app-db-credentials.password "one-${SENTINEL}"
  live app.app-secrets.DB_PASSWORD "two-${SENTINEL}"
  run "${S}" seed
  [ "${status}" -ne 0 ]
  [[ "${output}" == *app-db-credentials*app-secrets* ]]
  nothing_written
  no_leak "${output}"
}
