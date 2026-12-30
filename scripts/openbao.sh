#!/usr/bin/env bash
# Writes values into OpenBao without showing them, lists them, fills in the lab's own, and logs a person in: with a short token, or in an emergency with a root token.
# Usage: scripts/openbao.sh [-q] [-v] [-n] [-y] login | put | list | rotate | copy-from-google | seed | recovery-keygen | recover
# Environment: ORRERY_KUBECONFIG_FILE, ORRERY_YES, ORRERY_BREAK_GLASS, ORRERY_GRAFANA_PASSWORD_FILE, ORRERY_BACKUP_S3_FILE, ORRERY_TELEGRAM_FILE
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing; login and recover: the command's own
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# A trace would print a value or a token, and allexport would put each into the environment of every tool.
set +x +a
export -n SHELLOPTS BASHOPTS # exported, a shell among the tools (gcloud starts as one) would trace too
# The caller's own variables of these names are dropped: an exported one would stay exported with our content.
unset token value_b64 typed typed_again reply reply_code jwt recovery_key otp nonce verify_nonce random encoded out source_digest probe pad
token='' value_b64='' reply='' reply_code='' recovery_key='' jwt='' otp='' encoded=''

usage() {
  cat <<'EOS'
openbao.sh: the values in OpenBao, written and never shown (a lab script: it needs the cluster and refuses to run in CI).

Usage: scripts/openbao.sh [-q] [-v] [-n] [-y] login [-- CMD...]
       scripts/openbao.sh [-y] put PATH
       scripts/openbao.sh list PATH
       scripts/openbao.sh [-y] rotate PATH [--length N]
       scripts/openbao.sh [-y] copy-from-google NAME PATH [--project ID]
       scripts/openbao.sh seed
       scripts/openbao.sh recovery-keygen
       scripts/openbao.sh recover [-- CMD...]
       scripts/openbao.sh -h

PATH is apps/<service>/<env>/<key> or platform/<name>/<key>: each part ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$, at most 40 characters. Each
path holds one value, in the field `value` (what External Secrets reads: property value).

login    run CMD, or a shell on a terminal, with BAO_ADDR, BAO_CACERT and BAO_TOKEN (the administrator) in its environment only.
         Every program started there gets the token. It is revoked when the command or the shell ends.
put      on a terminal: type the value twice, not echoed; the typed newline is not part of it. Otherwise standard input, byte for
         byte, a final newline included (printf %s, not echo). The value must be text (UTF-8, no NUL byte). Never an argument.
list     names and versions under PATH (apps, apps/<service>, apps/<service>/<env>, or one key). No command reads a value out.
rotate   write a new random value: N characters of A-Z a-z 0-9 (--length, 16 to 4096, default 40).
copy-from-google
         the latest version of the Google Secret Manager secret NAME, through your gcloud, by a pipe; then compared by SHA-256.
         --project names the project (default: gcloud's own).
seed     what make gitops-up runs: publish OpenBao's CA as the ConfigMap openbao-ca in openbao, monitoring, velero and app, and write
         the lab's own values (Grafana's password, the database password, STATS_PASS, the R2 keys, the alert bot's token and chat
         number) where OpenBao has none: the live
         Secret's, else the file's, else (passwords only) a new random one. A value in OpenBao is never replaced; a file that differs
         from it is named, with the command that replaces it.
recovery-keygen
         once, after the first install: make OpenBao's recovery key (one share) and keep it age-encrypted (to the recipient of
         ~/.config/orrery/backup-age.key) in ~/.config/orrery/<env>/openbao-recovery.key.age. It refuses a second time.
recover  break glass, for a broken Kubernetes login: make a root token from the kept recovery key, run CMD or a shell with it, and
         revoke it. Needs generate-root opened first (docs/operations/openbao.md, "Break glass"). Confirm: openbao-recover.

put, rotate and copy-from-google ask before they replace a value (-y or ORRERY_YES=1 answers; needed without a terminal), and write
with check-and-set: a change in between is refused. The token lives in this process and in a mode-700 directory, and is revoked at
the end, after an error and after a signal; the script says so only when OpenBao then refused the token.

Environment:
  ORRERY_KUBECONFIG_FILE  the kubeconfig (default ~/.local/state/orrery/<env>/kubeconfig)
  ORRERY_YES=1            replace without asking (never answers recover)
  ORRERY_BREAK_GLASS      openbao-recover confirms recover without a terminal
  ORRERY_GRAFANA_PASSWORD_FILE  seed: Grafana's password (default ~/.config/orrery/grafana-admin-password)
  ORRERY_BACKUP_S3_FILE         seed: the R2 keys (default ~/.config/orrery/backup-s3.env)
  ORRERY_TELEGRAM_FILE          seed: the alert bot's token and chat number (default ~/.config/orrery/telegram.env)
Examples:
  make openbao-login
  scripts/openbao.sh put apps/shop/dev/api-key
  printf %s "$(openssl rand -hex 32)" | scripts/openbao.sh put platform/alerts/webhook-key
EOS
  help_common
}

parse_args "$@"
set -- "${args[@]}"
cmd=${1:-}
[[ $# -eq 0 ]] || shift

# --- arguments: nothing is called and nothing is repeated before they pass ---------------------------------------------------
# No refusal shows the refused word: it may be a value, typed where it does not belong.
readonly NAME_RE='[a-z0-9]([a-z0-9-]*[a-z0-9])?'
readonly PATH_HELP='PATH is apps/<service>/<env>/<key> or platform/<name>/<key> (lowercase letters, digits and inner hyphens, at most 40 per part)'
# need_path PATH: a full key path; sets mount and rel.
need_path() {
  local LC_ALL=C part
  local -a parts
  [[ "$1" =~ ^(apps/${NAME_RE}/${NAME_RE}|platform/${NAME_RE})/${NAME_RE}$ ]] || usage_error "${PATH_HELP}"
  IFS=/ read -r -a parts <<<"$1"
  for part in "${parts[@]}"; do [[ ${#part} -le 40 ]] || usage_error "${PATH_HELP}"; done
  mount=${1%%/*} rel=${1#*/}
}
never_an_argument="a value is never an argument: type it at the prompt or pipe it in (if you just typed a value here, it is in your shell history: rotate it)"

mount='' rel='' secret_path='' length=40 google_name='' project=''
command=()
case "${cmd}" in
  login | recover)
    if [[ $# -gt 0 ]]; then
      [[ "$1" == -- && $# -gt 1 ]] || usage_error "${cmd} takes only -- followed by a command"
      shift
      command=("$@")
    elif [[ ! -t 0 ]]; then
      usage_error "${cmd} without a command needs a terminal"
    fi
    ;;
  put)
    [[ $# -eq 1 ]] || usage_error "put takes PATH only; ${never_an_argument}"
    need_path "$1"
    secret_path=$1
    ;;
  list)
    [[ $# -eq 1 ]] || usage_error "list takes PATH only"
    secret_path=${1%/}
    [[ "${secret_path}" =~ ^(apps(/${NAME_RE}){0,3}|platform(/${NAME_RE}){0,2})$ ]] || usage_error "list takes apps, platform, or a path under them"
    mount=${secret_path%%/*} rel=${secret_path#"${mount}"}
    rel=${rel#/}
    ;;
  rotate)
    [[ $# -eq 1 || ($# -eq 3 && "$2" == --length) ]] || usage_error "rotate takes PATH and --length N; ${never_an_argument}"
    need_path "$1"
    secret_path=$1
    if [[ $# -eq 3 ]]; then
      [[ "$3" =~ ^[1-9][0-9]{1,3}$ && "$3" -ge 16 && "$3" -le 4096 ]] || usage_error "--length is a number from 16 to 4096"
      length=$3
    fi
    ;;
  copy-from-google)
    [[ $# -eq 2 || ($# -eq 4 && "$3" == --project) ]] || usage_error "copy-from-google takes NAME PATH and --project ID; ${never_an_argument}"
    [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]{0,254}$ ]] || usage_error "NAME is a Secret Manager secret name (letters, digits, _ and -)"
    google_name=$1
    need_path "$2"
    secret_path=$2
    if [[ $# -eq 4 ]]; then
      [[ "$4" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] || usage_error "--project takes a Google Cloud project id"
      project=$4
    fi
    ;;
  recovery-keygen)
    [[ $# -eq 0 ]] || usage_error "recovery-keygen takes no argument"
    ;;
  seed)
    [[ $# -eq 0 ]] || usage_error "seed takes no argument"
    ;;
  '') usage_error "a subcommand is required" ;;
  *) usage_error "unknown subcommand" ;;
esac

need_lab cluster
need_cmd kubectl curl jq base64 iconv setsid sha256sum od
KUBECONFIG_FILE="${ORRERY_KUBECONFIG_FILE:-$(orrery_state_dir)/kubeconfig}"
RECOVERY_COPY="$(orrery_openbao_recovery_file)"
IDENTITY="$(orrery_config_dir)/backup-age.key"
readonly NAMESPACE=openbao FIELD=value

run_banner "openbao ${cmd}"
if dry && [[ "${cmd}" != list ]]; then
  summary "DRY_RUN: ${cmd} would change or log in to OpenBao: nothing was called"
  exit 0
fi

# --- the session: a port-forward, the CA and a token, all gone at the end ----------------------------------------------------
work='' addr='' pf_pid='' tty_state='' root_attempt=0 root_unknown=0 closed=0
# bao_curl METHOD PATH ARG...: one HTTPS request to the port-forward, checked against the cluster's CA; no proxy and no ~/.curlrc.
bao_curl() {
  local method=$1 path=$2
  shift 2
  ! is_on ORRERY_VERBOSE || info "request: ${method} ${path}"
  # not wrapped: the line above shows the request; the command itself holds only pipe and file names
  curl -q -sS --noproxy '*' --proto '=https' --cacert "${work}/ca.crt" --connect-timeout 10 --max-time 30 -X "${method}" "$@" "${addr}/v1/${path}"
}
# api METHOD PATH [PRODUCER...]: one request; PRODUCER's output is the body, by a pipe. Sets reply_code and reply. The token goes in a
# header read from a pipe: no argument list holds it, or a value.
api() {
  local method=$1 path=$2 out
  shift 2
  reply='' reply_code=000
  if [[ $# -gt 0 ]]; then
    out=$("$@" | bao_curl "${method}" "${path}" -w '\n%{http_code}' -H @<(printf 'X-Vault-Token: %s\n' "${token}") --data-binary @-) || return 1
  else
    out=$(bao_curl "${method}" "${path}" -w '\n%{http_code}' -H @<(printf 'X-Vault-Token: %s\n' "${token}")) || return 1
  fi
  reply_code=${out##*$'\n'}
  reply=${out%$'\n'*}
}
# field QUERY: from the last reply.
field() { printf '%s' "${reply}" | jq -r "$1"; }
# refused WHAT: die with the status only: the server's text can repeat what was sent.
refused() { die "${1}: OpenBao answered ${reply_code}; nothing was written"; }
# held_post PATH PRODUCER...: a request that makes a token, or answers with one. The answer goes to ${work}/answer, and INT, TERM and
# HUP are ignored until curl is done (--max-time bounds it): a signal must not lose a token that the server has made. The script's own
# traps run after it, and the exit path finds the token in that file. Sets reply_code, 000 without an answer.
held_post() {
  local path=$1
  shift
  rm -f "${work}/answer"
  reply_code=$(
    trap '' INT TERM HUP
    "$@" | bao_curl POST "${path}" -o "${work}/answer" -w '%{http_code}' --data-binary @-
  ) || reply_code=000
}
# token_answer PATH FILTER PRODUCER...: the token of such an answer, into token.
token_answer() {
  local path=$1 filter=$2
  shift 2
  held_post "${path}" "$@"
  [[ "${reply_code}" == 200 ]] || die "${path}: OpenBao answered ${reply_code}"
  token=$(jq -r "${filter} // empty" "${work}/answer")
  rm -f "${work}/answer"
  [[ -n "${token}" ]] || die "${path}: the answer holds no token"
  redaction::add "${token}"
}
# decode_locally: token from generate-root's answer, as sys/decode-token decodes it: base64 without padding of the token XOR the
# one-time password. For the exit path, where a further request may not get through.
decode_locally() {
  local LC_ALL=C pad=${encoded} i number hex char
  local -a bytes
  while ((${#pad} % 4)); do pad+='='; done
  mapfile -t bytes < <(printf '%s' "${pad}" | base64 -d 2>/dev/null | od -An -v -tu1 -w1 | tr -d ' ')
  [[ ${#bytes[@]} -gt 0 && ${#bytes[@]} -eq ${#otp} ]] || return 1
  for ((i = 0; i < ${#otp}; i++)); do
    printf -v number '%d' "'${otp:i:1}"
    printf -v hex '%02x' "$((bytes[i] ^ number))"
    printf -v char '%b' "\\x${hex}"
    token+=${char}
  done
}

# start_forward: a port-forward to the active replica on a free port; sets pf_pid and addr. Status 1 (with kubectl's words) without one.
start_forward() {
  local i port=''
  : >"${work}/port-forward.log" # read below, maybe before the port-forward's shell has made it
  # Its own session: a Ctrl-C at the terminal would else end it before the token is revoked through it. The signals that the exit path
  # ignores are given back to it, or it could not be stopped.
  (
    trap - INT TERM HUP
    # not wrapped: it stays in the background until stop_forward
    exec setsid "${KCW[@]}" -n "${NAMESPACE}" port-forward --address 127.0.0.1 svc/openbao-active :8200
  ) >"${work}/port-forward.log" 2>&1 </dev/null &
  pf_pid=$!
  for ((i = 0; i < 150; i++)); do
    port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "${work}/port-forward.log" | head -n 1)
    [[ -z "${port}" ]] || break
    kill -0 "${pf_pid}" 2>/dev/null || break
    sleep 0.1
  done
  [[ -n "${port}" ]] || {
    cat "${work}/port-forward.log" >&2
    return 1
  }
  addr="https://127.0.0.1:${port}"
}
stop_forward() {
  [[ -n "${pf_pid}" ]] || return 0
  kill "${pf_pid}" 2>/dev/null || true
  wait "${pf_pid}" 2>/dev/null || true
  pf_pid=''
}

connect() {
  need_cluster "${KUBECONFIG_FILE}"
  use_kubeconfig "${KUBECONFIG_FILE}"
  orrery_tmpdir work
  exit_hook_add close_session
  if [[ "${cmd}" == seed ]]; then
    read_tls_ca >"${work}/ca.crt"
  else
    run_read "${KC[@]}" -n "${NAMESPACE}" get configmap openbao-ca -o 'jsonpath={.data.ca\.crt}' >"${work}/ca.crt" ||
      die "cannot read the ConfigMap ${NAMESPACE}/openbao-ca (make gitops-up publishes it)"
  fi
  start_forward || die "no port-forward to ${NAMESPACE}/openbao-active: is a replica active, or is OpenBao sealed or absent? (kubectl -n ${NAMESPACE} get pods)"
}
# read_tls_ca: the lab CA's public certificate from OpenBao's certificate Secret; only the ca.crt field is read.
read_tls_ca() {
  local ca
  ca="$(run_read "${KC[@]}" -n "${NAMESPACE}" get secret openbao-tls -o 'jsonpath={.data.ca\.crt}' | base64 -d)" || die "cannot read the CA of the Secret ${NAMESPACE}/openbao-tls"
  [[ "${ca}" == "-----BEGIN CERTIFICATE-----"* && "${ca}" != *"PRIVATE KEY"* ]] || die "the ca.crt of ${NAMESPACE}/openbao-tls is not a certificate"
  printf '%s\n' "${ca}"
}

# revoked: revoke the token and ask OpenBao about it; 0 only when it refuses it.
revoked() {
  api POST auth/token/revoke-self || true
  api GET auth/token/lookup-self || true
  [[ "${reply_code}" == 403 ]]
}
# close_session: restore the terminal, revoke the token (and say so only when OpenBao then refuses it), stop the port-forward. Runs at
# the end and again from the exit path after an error or a signal; the second time does nothing. A further signal does not cut it off.
# Status 1: a token may still be valid.
close_session() {
  trap '' INT TERM HUP
  [[ "${closed}" == 0 ]] || return 0
  closed=1
  local rc=0
  [[ -z "${tty_state}" ]] || stty "${tty_state}" 2>/dev/null || true
  # a signal or an error came between an answer with a token and reading it, or before it was decoded
  if [[ -z "${token}" && -s "${work}/answer" ]]; then
    token=$(jq -r '.auth.client_token // .data.token // empty' "${work}/answer" 2>/dev/null) || token=''
    [[ -n "${encoded}" ]] || encoded=$(jq -r '.encoded_token // empty' "${work}/answer" 2>/dev/null) || encoded=''
  fi
  [[ -n "${token}" || -z "${encoded}" ]] || decode_locally || token=''
  [[ -z "${token}" ]] || root_unknown=0
  if [[ "${root_attempt}" == 1 ]]; then
    api DELETE sys/generate-root/attempt || true
  fi
  if [[ -n "${token}" ]]; then
    # a port-forward ends with its Pod: one more, to whichever replica is active now
    if revoked || { stop_forward && start_forward && revoked; }; then
      info "the token is revoked (checked: OpenBao refuses it now)"
    else
      warn "the token is NOT revoked, or OpenBao did not say (${reply_code}): an administrator's ends within an hour; a root token does not end: docs/operations/troubleshooting.md, \"OpenBao: a root token may be left\""
      rc=1
    fi
    token='' encoded='' otp=''
  fi
  if [[ "${root_unknown}" == 1 ]]; then
    warn "a root token may exist that nobody holds: it does not end by itself. Find and revoke it now: docs/operations/troubleshooting.md, \"OpenBao: a root token may be left\""
    rc=1
  fi
  stop_forward
  return "${rc}"
}

# login_body: the ServiceAccount token from stdin of jq.
login_body() { printf '%s' "${jwt}" | jq -Rs '{role: "bao-admin", jwt: rtrimstr("\n")}'; }
log_in() {
  jwt=$(run_read "${KC[@]}" -n "${NAMESPACE}" create token bao-admin --audience=openbao --duration=10m) ||
    die "Kubernetes gave no token for the ServiceAccount ${NAMESPACE}/bao-admin"
  redaction::add "${jwt}"
  token_answer auth/kubernetes/login .auth.client_token login_body
  jwt=''
}

# run_with_token: the command, or a shell, with the token in its environment.
run_with_token() {
  local rc=0 what=command
  [[ ${#command[@]} -gt 0 ]] || { command=("${SHELL:-/bin/bash}") what=shell; }
  warn "the ${what} has the token in BAO_TOKEN, with BAO_ADDR and BAO_CACERT: every program started there gets it. It is revoked when the ${what} ends${1}"
  (
    export BAO_ADDR="${addr}" BAO_CACERT="${work}/ca.crt" BAO_TOKEN="${token}"
    "${command[@]}"
  ) || rc=$?
  close_session || exit 1
  _SUMMARIZED=1
  exit "${rc}"
}

# --- values ------------------------------------------------------------------------------------------------------------------
decoded() { printf '%s' "${value_b64}" | base64 -d; }
digest() { sha256sum | cut -d ' ' -f 1; }
# need_text: the value in value_b64 is UTF-8 without a NUL byte, and not empty (what a JSON string carries unchanged).
need_text() {
  [[ -n "${value_b64}" ]] || die "the value is empty; nothing was written"
  if ! decoded | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1 || [[ "$(decoded | tr -d '\0' | base64 -w0)" != "${value_b64}" ]]; then
    die "the value is not text (UTF-8 without a NUL byte): encode it first, for example with base64; nothing was written" 2
  fi
}
# type_value: two entries at the terminal, not echoed. A terminal cuts a typed line at 4095 bytes without a word, so a long one is refused.
type_value() {
  local typed='' typed_again=''
  tty_state=$(stty -g)
  stty -echo # before the prompt shows, and until both are read: read -s alone leaves a moment in which typing shows
  _prompt 'Value (not shown): '
  IFS= read -rs typed || typed=''
  printf '\n' >&2
  _prompt 'The same again: '
  IFS= read -rs typed_again || typed_again=''
  printf '\n' >&2
  stty "${tty_state}"
  [[ "${typed}" == "${typed_again}" ]] || die "the two entries differ; nothing was written"
  local LC_ALL=C
  [[ ${#typed} -lt 4000 ]] || die "too long to type: pipe it in; nothing was written"
  value_b64=$(printf '%s' "${typed}" | base64 -w0)
}

version=0
# ask_replace: sets version (0: nothing there) and asks before a value is replaced.
ask_replace() {
  api GET "${mount}/metadata/${rel}" || die "OpenBao did not answer"
  case "${reply_code}" in
    404) version=0 ;;
    200)
      version=$(field '.data.current_version')
      confirm "${secret_path} holds version ${version} (written $(field '.data.updated_time')). Replace it with a new one?"
      ;;
    *) refused "cannot read the versions of ${secret_path}" ;;
  esac
}
# jq gets only ASCII: reading raw text, jq 1.8.1 breaks a character that lies across byte 4096.
write_body() {
  printf '%s' "${value_b64}" | jq -Rs --argjson cas "${version}" --arg field "${FIELD}" '{options: {cas: $cas}, data: {($field): @base64d}}'
}
write_value() {
  api POST "${mount}/data/${rel}" write_body || die "OpenBao did not answer: the value may or may not be written (scripts/openbao.sh list ${secret_path})"
  if [[ "${reply_code}" == 400 && "${reply}" == *check-and-set* ]]; then
    die "${secret_path} changed in between (it is no longer at version ${version}); nothing was written"
  fi
  [[ "${reply_code}" == 200 ]] || refused "writing ${secret_path}"
  version=$(field '.data.version')
  pass "wrote ${secret_path}, version ${version}"
}

# read_google: the payload into value_b64, byte for byte: get(payload.data) prints it URL-safe base64. gcloud's own log files and HTTP
# log are off: both could hold it.
read_google() {
  local -a gcloud_cmd=(gcloud secrets versions access latest "--secret=${google_name}" '--format=get(payload.data)' --verbosity=error --no-log-http)
  [[ -z "${project}" ]] || gcloud_cmd+=("--project=${project}")
  value_b64=$(CLOUDSDK_CORE_DISABLE_FILE_LOGGING=1 run_read "${gcloud_cmd[@]}" </dev/null | tr '_-' '/+' | tr -d '\n') ||
    die "gcloud could not read the secret ${google_name}; nothing was written"
  while ((${#value_b64} % 4)); do value_b64+='='; done
  value_b64=$(decoded | base64 -w0) || die "gcloud's answer is not base64; nothing was written"
}

list_values() {
  api GET "${mount}/metadata/${rel}?list=true" || die "OpenBao did not answer"
  local prefix="${mount}/${rel:+${rel}/}" name
  local -a names
  if [[ "${reply_code}" == 404 ]]; then
    api GET "${mount}/metadata/${rel}" || die "OpenBao did not answer"
    [[ -n "${rel}" && "${reply_code}" == 200 ]] || die "nothing under ${secret_path}"
    printf '%s version %s\n' "${secret_path}" "$(field '.data.current_version')"
    return 0
  fi
  [[ "${reply_code}" == 200 ]] || refused "listing ${secret_path}"
  mapfile -t names < <(field '.data.keys[]')
  for name in "${names[@]}"; do
    name=${name//[^[:print:]]/}
    if [[ "${name}" =~ ^${NAME_RE}$ ]]; then
      api GET "${mount}/metadata/${rel:+${rel}/}${name}" || die "OpenBao did not answer"
      printf '%s%s version %s\n' "${prefix}" "${name}" "$(field '.data.current_version // "?"')"
    else
      printf '%s%s\n' "${prefix}" "${name}"
    fi
  done
}

# --- seed: the lab's own values ----------------------------------------------------------------------------------------------
# Every value is base64 from the moment it is read: in a variable of this shell only, never in an argument list or a file (Grafana's
# password file excepted, which is where its owner reads it).
# The paths, in the order they are written. The ExternalSecrets of gitops/ read exactly these.
readonly SEED_PATHS=(platform/monitoring/grafana-admin-password platform/velero/access-key-id platform/velero/secret-access-key
  platform/monitoring/telegram-bot-token platform/monitoring/telegram-chat-id
  apps/app/local/db-password apps/app/local/stats-pass apps/app/local/backup-access-key-id apps/app/local/backup-secret-access-key)
declare -A live_value=() file_value=() source_of=()
# live NAMESPACE SECRET KEY: the key of the live Secret as base64, empty when there is none.
live() {
  run_read "${KC[@]}" -n "$1" get secret "$2" --ignore-not-found -o "jsonpath={.data.$3}" || die "cannot read the Secret $1/$2; nothing was written"
}
b64_of() { printf '%s' "$1" | base64 -w0; }
# cloud_line NAME: that line of the AWS credentials file in the base64 given on stdin, as base64.
cloud_line() { base64 -d | sed -n "s/^$1=//p" | tr -d '\n' | base64 -w0; }
read_sources() {
  local grafana db app_db cloud
  live_value['platform/monitoring/grafana-admin-password']=$(live monitoring grafana-admin admin-password)
  db=$(live app app-db-credentials password)
  app_db=$(live app app-secrets DB_PASSWORD)
  [[ -z "${db}" || -z "${app_db}" || "${db}" == "${app_db}" ]] ||
    die "the Secrets app-db-credentials and app-secrets in namespace app hold different database passwords; nothing was written (make them equal, then run again)"
  live_value['apps/app/local/db-password']=${db:-${app_db}}
  live_value['apps/app/local/stats-pass']=$(live app app-secrets STATS_PASS)
  live_value['apps/app/local/backup-access-key-id']=$(live app app-db-backup-s3 ACCESS_KEY_ID)
  live_value['apps/app/local/backup-secret-access-key']=$(live app app-db-backup-s3 ACCESS_SECRET_KEY)
  live_value['platform/monitoring/telegram-bot-token']=$(live monitoring alertmanager-telegram bot-token)
  live_value['platform/monitoring/telegram-chat-id']=$(live monitoring alertmanager-telegram chat-id)
  cloud=$(live velero velero-r2-credentials cloud)
  live_value['platform/velero/access-key-id']=$(printf '%s' "${cloud}" | cloud_line aws_access_key_id)
  live_value['platform/velero/secret-access-key']=$(printf '%s' "${cloud}" | cloud_line aws_secret_access_key)
  if [[ -e "${grafana_file}" ]]; then
    need_secret_file "${grafana_file}" "the Grafana admin password file"
    grafana=$(tr -d '\n' <"${grafana_file}" | base64 -w0)
    file_value['platform/monitoring/grafana-admin-password']=${grafana}
  fi
  if [[ -e "${s3_file}" ]]; then
    backup_read "${s3_file}"
    file_value['platform/velero/access-key-id']=$(b64_of "${BK[S3_ACCESS_KEY_ID]}")
    file_value['platform/velero/secret-access-key']=$(b64_of "${BK[S3_SECRET_ACCESS_KEY]}")
    file_value['apps/app/local/backup-access-key-id']=${file_value['platform/velero/access-key-id']}
    file_value['apps/app/local/backup-secret-access-key']=${file_value['platform/velero/secret-access-key']}
    unset BK
  fi
  if [[ -e "${telegram_file}" ]]; then
    telegram_read
    file_value['platform/monitoring/telegram-bot-token']=$(b64_of "${BK[TELEGRAM_BOT_TOKEN]}")
    file_value['platform/monitoring/telegram-chat-id']=$(b64_of "${BK[TELEGRAM_CHAT_ID]}")
    unset BK
  fi
}
# stored_value PATH: sets value_b64 to what OpenBao holds, empty when it holds nothing.
stored_value() {
  api GET "${1%%/*}/data/${1#*/}" || die "OpenBao did not answer; nothing was written"
  case "${reply_code}" in
    404) value_b64='' ;;
    200) value_b64=$(printf '%s' "${reply}" | jq -r --arg field "${FIELD}" '.data.data[$field] // "" | @base64') ;;
    *) refused "cannot read $1" ;;
  esac
  reply=''
}
# new_value PATH: a random value for a password nobody holds yet; empty for what only its owner can give (the R2 keys).
new_value() {
  case $1 in
    apps/app/local/db-password | apps/app/local/stats-pass) head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n' | base64 -w0 ;;
    platform/monitoring/grafana-admin-password)
      (
        umask 077
        mkdir -p "$(dirname "${grafana_file}")"
        head -c 32 /dev/urandom | base64 -w0 >"${grafana_file}"
      ) || die "cannot write $(display_path "${grafana_file}")"
      base64 -w0 <"${grafana_file}"
      ;;
    *) ;;
  esac
}
# replace_hint PATH: the command that puts the file's value into OpenBao. -y: without a terminal (a pipe) nothing else answers.
# It names the environment, or a paste after a run on another lab would change the default one.
replace_hint() {
  if [[ "$1" == platform/monitoring/grafana-admin-password ]]; then
    printf "tr -d '\\\\n' <%s | ORRERY_ENV=%s scripts/openbao.sh -y put %s" "$(display_path "${grafana_file}")" "${ORRERY_ENV}" "$1"
  else
    local name=S3_ACCESS_KEY_ID
    case $1 in
      *secret-access-key) name=S3_SECRET_ACCESS_KEY ;;
      */telegram-bot-token) name=TELEGRAM_BOT_TOKEN ;;
      */telegram-chat-id) name=TELEGRAM_CHAT_ID ;;
    esac
    printf 'ORRERY_ENV=%s scripts/openbao.sh -y put %s   (type the value of %s)' "${ORRERY_ENV}" "$1" "${name}"
  fi
}
# publish_ca: the namespaces the stores live in, with the labels their Applications set too, and the CA as a ConfigMap in each.
publish_ca() {
  local ns ca
  ca=$(<"${work}/ca.crt")
  {
    printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: monitoring\n  labels:\n    pod-security.kubernetes.io/enforce: privileged\n'
    printf -- '---\napiVersion: v1\nkind: Namespace\nmetadata:\n  name: velero\n  labels:\n    pod-security.kubernetes.io/enforce: restricted\n'
    printf -- '---\napiVersion: v1\nkind: Namespace\nmetadata:\n  name: app\n  labels:\n'
    printf '    pod-security.kubernetes.io/%s: restricted\n' enforce audit warn
    for ns in openbao monitoring velero app; do
      printf -- '---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: openbao-ca\n  namespace: %s\ndata:\n  ca.crt: |\n' "${ns}"
      printf '%s\n' "${ca}" | sed 's/^/    /'
    done
  } | run "${KC[@]}" apply --server-side --field-manager=orrery-gitops -f - || die "OpenBao's CA was not published; no value was written"
  pass "published OpenBao's CA: ConfigMap openbao-ca in openbao, monitoring, velero and app"
}
seed() {
  local path written=0 skipped=() no_bot=()
  local -a missing=()
  need_cluster "${KUBECONFIG_FILE}"
  use_kubeconfig "${KUBECONFIG_FILE}"
  read_sources
  connect
  log_in
  # every path is read before the first write, so a refusal changes nothing
  for path in "${SEED_PATHS[@]}"; do
    stored_value "${path}"
    if [[ -z "${value_b64}" ]]; then
      missing+=("${path}")
    elif [[ -n "${file_value[${path}]:-}" && "${file_value[${path}]}" != "${value_b64}" ]]; then
      warn "${path}: the file's value differs from OpenBao's, and OpenBao's is used. To replace it: $(replace_hint "${path}")"
    fi
  done
  publish_ca
  for path in "${missing[@]}"; do
    value_b64=${live_value[${path}]:-}
    source_of[${path}]='the live Secret'
    if [[ -z "${value_b64}" ]]; then
      value_b64=${file_value[${path}]:-}
      source_of[${path}]='the file'
    fi
    if [[ -z "${value_b64}" ]]; then
      value_b64=$(new_value "${path}")
      source_of[${path}]='new, random'
    fi
    if [[ -z "${value_b64}" ]]; then
      if [[ "${path}" == */telegram-* ]]; then no_bot+=("${path}"); else skipped+=("${path}"); fi
      continue
    fi
    need_text
    # check-and-set 0: written only while there is nothing
    version=0 secret_path=${path} mount=${path%%/*} rel=${path#*/}
    write_value
    info "${path}: taken from ${source_of[${path}]}"
    written=$((written + 1))
  done
  value_b64='' live_value=() file_value=()
  [[ ${#skipped[@]} -eq 0 ]] ||
    warn "$(display_path "${s3_file}") does not exist and no live Secret holds them: not written: ${skipped[*]}. Their ExternalSecrets stay not ready until the file exists and up has run again"
  [[ ${#no_bot[@]} -eq 0 ]] ||
    info "$(display_path "${telegram_file}") does not exist: not written: ${no_bot[*]}. Alerts are not sent to Telegram (docs/operations/alerts.md)"
  pass "OpenBao has the lab's own values (${written} written now)"
}

# --- the recovery key -----------------------------------------------------------------------------------------------------
# recovery_shares: how many recovery keys the store says it has (0: none).
recovery_shares() {
  api GET sys/seal-status || die "OpenBao did not answer"
  [[ "${reply_code}" == 200 ]] || die "cannot read the seal status (${reply_code})"
  field '.t'
}
new_key_body() { printf '{"secret_shares": 1, "secret_threshold": 1, "require_verification": true}'; }
verify_body() { printf '%s\n%s' "${verify_nonce}" "${recovery_key}" | jq -Rs 'split("\n") | {nonce: .[0], key: .[1]}'; }
make_recovery_key() {
  local recipient part="${RECOVERY_COPY}.part" probe verify_nonce shares
  recipient=$(age-keygen -y "${IDENTITY}") || die "cannot read the recipient of $(display_path "${IDENTITY}")"
  (umask 077 && mkdir -p "$(dirname "${RECOVERY_COPY}")")
  cleanup_add "${part}"
  # age and the folder must work before OpenBao is asked for a key
  (umask 077 && printf 'probe' | age -r "${recipient}" -o "${part}") || die "age could not write beside $(display_path "${RECOVERY_COPY}"); OpenBao was not asked"
  probe=$(age -d -i "${IDENTITY}" "${part}") && [[ "${probe}" == probe ]] ||
    die "what age encrypts does not decrypt with $(display_path "${IDENTITY}"); OpenBao was not asked"
  connect
  log_in
  shares=$(recovery_shares)
  if [[ -e "${RECOVERY_COPY}" ]]; then
    [[ "${shares}" != 0 ]] || _refuse "$(display_path "${RECOVERY_COPY}") holds a key this OpenBao does not use (of an earlier store, or of a stopped run): move the file away and run again"
    _refuse "$(display_path "${RECOVERY_COPY}") exists: no second recovery key is made"
  fi
  [[ "${shares}" == 0 ]] || _refuse "this OpenBao has a recovery key and $(display_path "${RECOVERY_COPY}") is missing: put your copy of it there; a new key would need the old one"
  # an attempt that was never verified (a stopped run) is dropped: it never counted
  api DELETE sys/rotate/recovery/init || die "OpenBao did not answer"
  api POST sys/rotate/recovery/init new_key_body || die "OpenBao did not answer"
  [[ "${reply_code}" == 200 ]] || die "OpenBao made no recovery key (${reply_code})"
  recovery_key=$(field '.data.keys_base64[0] // empty')
  verify_nonce=$(field '.data.verification_nonce // empty')
  reply=''
  [[ -n "${recovery_key}" && -n "${verify_nonce}" ]] || die "the answer holds no key to verify; OpenBao uses none of it"
  redaction::add "${recovery_key}"
  # not in use until it is verified, so a copy that fails here loses nothing
  rm -f "${part}"
  (umask 077 && printf '%s' "${recovery_key}" | age -r "${recipient}" -o "${part}") || die "age could not encrypt the recovery key; OpenBao uses none"
  chmod 600 "${part}"
  [[ "$(age -d -i "${IDENTITY}" "${part}")" == "${recovery_key}" ]] || die "the encrypted copy does not decrypt to the key; OpenBao uses none"
  mv "${part}" "${RECOVERY_COPY}"
  api POST sys/rotate/recovery/verify verify_body || true
  recovery_key=''
  local answer=${reply_code}
  # the copy goes only when OpenBao clearly refused and says it has no key; else it may be the only copy of the key in use
  if [[ "${answer}" == 4?? ]]; then
    shares=$(recovery_shares)
    [[ "${shares}" != 0 ]] || {
      rm -f "${RECOVERY_COPY}"
      die "OpenBao did not take the key into use; the copy of it was removed: run it again"
    }
  fi
  shares=''
  [[ "${answer}" != 200 ]] || shares=$(recovery_shares)
  [[ "${shares}" == 1 ]] ||
    die "the key may or may not be in use (no clear answer to the verification: ${answer}); its copy is kept: $(display_path "${RECOVERY_COPY}"). Find out: kubectl -n ${NAMESPACE} exec openbao-0 -c openbao -- bao status. Total Recovery Shares 1: this is its copy. 0: move the file away and run make openbao-recovery-keygen again"
  pass "OpenBao has a recovery key (one share); its encrypted copy is $(display_path "${RECOVERY_COPY}"): copy that file off this computer"
}

root_start_body() { printf '{}'; }
root_key_body() { printf '%s\n%s' "${nonce}" "${recovery_key}" | jq -Rs 'split("\n") | {nonce: .[0], key: .[1]}'; }
decode_body() { printf '%s\n%s' "${encoded}" "${otp}" | jq -Rs 'split("\n") | {encoded_token: .[0], otp: .[1]}'; }
make_root_token() {
  local nonce
  api GET sys/generate-root/attempt || die "OpenBao did not answer"
  [[ "${reply_code}" != 405 ]] || die "generate-root is closed on this OpenBao: open it first (docs/operations/openbao.md, \"Break glass\")"
  [[ "${reply_code}" == 200 ]] || die "cannot read the state of generate-root (${reply_code})"
  # an attempt left open (a stopped run) cannot be finished: its one-time password is gone
  [[ "$(field '.started')" != true ]] || api DELETE sys/generate-root/attempt || die "OpenBao did not answer"
  recovery_key=$(age -d -i "${IDENTITY}" "${RECOVERY_COPY}") || die "cannot decrypt $(display_path "${RECOVERY_COPY}") (is backup-age.key the key it was made with?)"
  redaction::add "${recovery_key}"
  root_attempt=1
  api POST sys/generate-root/attempt root_start_body || die "OpenBao did not answer"
  [[ "${reply_code}" == 200 ]] || die "generate-root did not start (${reply_code})"
  nonce=$(field '.nonce') otp=$(field '.otp')
  # from here until the token is in this script, the server may have made one
  root_unknown=1
  held_post sys/generate-root/update root_key_body
  recovery_key=''
  if [[ "${reply_code}" == 4?? ]]; then
    root_unknown=0
    die "OpenBao refused the kept recovery key (${reply_code})"
  fi
  [[ "${reply_code}" == 200 ]] || die "generate-root: OpenBao answered ${reply_code}"
  encoded=$(jq -r '.encoded_token // empty' "${work}/answer")
  [[ -n "${encoded}" ]] || die "the answer to the recovery key holds no token"
  root_attempt=0 root_unknown=0
  rm -f "${work}/answer"
  token_answer sys/decode-token .data.token decode_body
  encoded='' otp='' reply=''
}

# --- the subcommands ------------------------------------------------------------------------------------------------------
case "${cmd}" in
  login)
    connect
    log_in
    run_with_token " (1 hour at most)."
    ;;
  recover)
    need_cmd age
    need_secret_file "${IDENTITY}" "your copy from the password manager"
    need_secret_file "${RECOVERY_COPY}" "your copy of it; make openbao-recovery-keygen made it"
    confirm_break_glass openbao-recover
    connect
    make_root_token
    run_with_token ". It is a ROOT token: nothing is refused to it, and it has no end of its own."
    ;;
  seed)
    grafana_file="${ORRERY_GRAFANA_PASSWORD_FILE:-$(orrery_config_dir)/grafana-admin-password}"
    s3_file="$(orrery_backup_s3_file)"
    telegram_file="$(orrery_telegram_file)"
    seed
    ;;
  recovery-keygen)
    need_cmd age age-keygen
    need_secret_file "${IDENTITY}" "make backup-keygen, or your copy from the password manager"
    make_recovery_key
    ;;
  put)
    # standard input is read first, so no tool can take a part of it
    if [[ ! -t 0 ]]; then
      value_b64=$(base64 -w0)
      need_text
    fi
    connect
    log_in
    ask_replace
    if [[ -t 0 ]]; then
      type_value
      need_text
    fi
    write_value
    ;;
  list)
    connect
    log_in
    list_values
    ;;
  rotate)
    connect
    log_in
    ask_replace
    random=''
    while ((${#random} < length)); do random+=$(head -c 512 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9'); done
    value_b64=$(printf '%s' "${random:0:length}" | base64 -w0)
    random=''
    write_value
    info "now whatever uses it must follow: External Secrets copies it at its next refresh; a Pod that reads it at start needs a restart; a password that another system holds (a database, a provider) must be set there too, or logins fail"
    ;;
  copy-from-google)
    need_cmd gcloud
    connect
    log_in
    ask_replace
    read_google
    need_text
    source_digest=$(decoded | digest)
    write_value
    api GET "${mount}/data/${rel}?version=${version}" || die "OpenBao did not answer: the copy is written but not compared"
    [[ "${reply_code}" == 200 ]] || die "cannot read ${secret_path} back (${reply_code}): the copy is written but not compared"
    [[ "$(printf '%s' "${reply}" | jq -r --arg field "${FIELD}" '.data.data[$field] | @base64' | base64 -d | digest)" == "${source_digest}" ]] ||
      die "${secret_path} version ${version} does not have the SHA-256 of Google's secret ${google_name}"
    reply=''
    pass "${secret_path} version ${version} and Google's secret ${google_name} have the same SHA-256"
    ;;
esac
value_b64=''
close_session || exit 1
summary
