#!/usr/bin/env bash
# redact.sh: stdin to stdout with the values a person must not read masked (docs/operations/scripts.md, Redaction).
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# shellcheck source=lib/ovh-env.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/ovh-env.sh"
data_script

usage() {
  cat <<'EOS'
redact.sh: copy stdin to stdout with every value the scripts register as secret replaced by ***, UUIDs by <id> (ORRERY_ENV=ovh)
and the load balancer's address by <api>. For commands you run by hand:

Usage: kubectl ... 2>&1 | scripts/redact.sh
       scripts/redact.sh -h

It reads, as data, what the current environment's scripts read: the R2 file (ORRERY_BACKUP_S3_FILE, default
~/.config/orrery/backup-s3.env) and, with ORRERY_ENV=ovh, the credentials file (ORRERY_OVH_OPENSTACK_ENV), the owner file
(ORRERY_OVH_ENV) and the API address in endpoints.json. A file that is missing is named on stderr ("not loaded") and its values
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
BACKUP_S3="${ORRERY_BACKUP_S3_FILE:-${HOME}/.config/orrery/backup-s3.env}"
if [[ -f "${BACKUP_S3}" ]]; then backup_read; else warn "not loaded: ${BACKUP_S3} is missing, so its values are not masked"; fi
if [[ "${ORRERY_ENV}" == ovh ]]; then
  load "${ORRERY_OVH_OPENSTACK_ENV:-${HOME}/.config/orrery/ovh-openstack.env}" ovh_env_load
  load "${ORRERY_OVH_ENV:-${HOME}/.config/orrery/ovh.env}" ovh_owner_cidrs_load
  _redact_api_load
fi
redact_stream
