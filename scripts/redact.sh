#!/usr/bin/env bash
# redact.sh: stdin to stdout with the values a person must not read masked (docs/operations/scripts.md, Redaction).
# Usage: kubectl ... 2>&1 | scripts/redact.sh
# Environment: none of its own (DRY_RUN and NO_COLOR are shared)
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused
set -Eeuo pipefail
# A filter prints no ⚠ of its own: the script piped into it already printed each one (common.sh: renamed_warn, _layout_warn).
_renames_quiet=1
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
use_lib ovh-env
data_script

usage() {
  cat <<'EOS'
redact.sh: copy stdin to stdout with every value the scripts register as secret replaced by ***, UUIDs by <id> (ORRERY_ENV=ovh)
and the load balancer's address by <api>. For commands you run by hand:

Usage: kubectl ... 2>&1 | scripts/redact.sh
       scripts/redact.sh -h

It reads, as data, what the current environment's scripts read: the R2 file (ORRERY_BACKUP_S3_FILE, default
~/.config/orrery/backup-s3.env), OpenBao's two bucket files (openbao-snapshot-s3.env and openbao-restore-s3.env) and the alert bot's telegram.env (when they exist) and, with ORRERY_ENV=ovh, the credentials file (ORRERY_OVH_OPENSTACK_ENV_FILE), the owner file
(ORRERY_OVH_ENV_FILE) and the API address in endpoints.json. A file that is missing is named on stderr ("not loaded") and its values
are not masked: check that line before you paste anything. Nothing it prints holds a value.
EOS
  help_common
}
parse_args "$@"

# load FILE CMD...: run the loader on FILE when the file exists; a missing file is a warning.
load() {
  local f="$1"
  shift
  if [[ -f "${f}" ]]; then "$@" "${f}"; else warn "not loaded: ${f} is missing, so its values are not masked"; fi
}
backup_s3_file="$(orrery_backup_s3_file)"
readonly backup_s3_file
if [[ -f "${backup_s3_file}" ]]; then backup_read; else warn "not loaded: $(display_path "${backup_s3_file}") is missing, so its values are not masked"; fi
# The alert bot's file and OpenBao's snapshot files, when they exist (without a word when they do not: most machines have none)
[[ ! -f "$(orrery_telegram_file)" ]] || telegram_read
for f in "$(orrery_openbao_snapshot_s3_file)" "$(orrery_openbao_restore_s3_file)"; do
  [[ ! -f "${f}" ]] || backup_read "${f}"
done
if [[ "${ORRERY_ENV}" == ovh ]]; then
  load "$(orrery_ovh_openstack_env_file)" ovh_env::load
  load "$(orrery_ovh_owner_file)" ovh_env::load_owner_cidrs
  _redaction::api_load
fi
redaction::stream
