#!/usr/bin/env bash
# The age key that encrypts the etcd snapshots (scripts/etcd.sh). It lives outside the repository, in ~/.config/orrery.
# Usage: scripts/backup-key.sh [-q] keygen
# Environment: none of its own (DRY_RUN and NO_COLOR are shared)
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

readonly BACKUP_KEY_FILE="${HOME}/.config/orrery/backup-age.key"

usage() {
  cat <<'EOS'
backup-key.sh: create the age key that encrypts etcd snapshots.

Usage: scripts/backup-key.sh [-q] keygen
       scripts/backup-key.sh -h

keygen   write ~/.config/orrery/backup-age.key (mode 600) with age-keygen. It never overwrites an existing key: losing the key makes
         every snapshot encrypted to it unreadable, so a second run refuses and says so. Neither the key nor its public recipient is
         printed. Keep a copy of the key outside this computer (a password manager, an encrypted USB stick): a snapshot is only as
         recoverable as its key ("A restore must work without the machine it came from").

Examples:
  make backup-keygen
EOS
  help_common
}
parse_args "$@"
set -- "${args[@]}"
case "${1:-}" in
  keygen) [[ $# -eq 1 ]] || usage_error "keygen takes no argument" ;;
  '') usage_error "a subcommand is required" ;;
  *) usage_error "unknown subcommand: $1" ;;
esac

run_banner "backup keygen"
banner "backup keygen" "the age key for etcd snapshots"
[[ ! -e "${BACKUP_KEY_FILE}" ]] || die "$(display_path "${BACKUP_KEY_FILE}") already exists; not overwriting it"
need_cmd age-keygen
(
  umask 077
  dry || mkdir -p "$(dirname "${BACKUP_KEY_FILE}")"
  # age-keygen prints the public key on stderr: it is dropped, and so is nothing else that matters (a failure is the exit status).
  printf '%s%s%s age-keygen -o %s\n' "${C_DIM}" "${G_RUN}" "${C_OFF}" "${BACKUP_KEY_FILE}" >&2
  dry || age-keygen -o "${BACKUP_KEY_FILE}" >/dev/null 2>&1 || exit $?
) || {
  rc=$?
  rm -f -- "${BACKUP_KEY_FILE}"
  fail "age-keygen failed (exit ${rc}); nothing was written"
  summary
}
dry || chmod 600 "${BACKUP_KEY_FILE}"
dry || need_secret_file "${BACKUP_KEY_FILE}"
ok "wrote $(display_path "${BACKUP_KEY_FILE}") (mode 600); copy it somewhere off this computer, then run: make etcd-snapshot"
summary "backup key written"
