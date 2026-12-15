#!/usr/bin/env bash
# naming-sync.sh: copy the shared part of the Lodestar naming convention into NAMING.md, or check that it is the same.
# Usage: scripts/naming-sync.sh [--from FILE|URL] [--check]
# Environment: none of its own (DRY_RUN and NO_COLOR are shared)
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'EOS'
naming-sync.sh: copy the shared naming convention from lodestar-platform/.github into NAMING.md (the part between the naming:shared markers).

Usage: scripts/naming-sync.sh [--from FILE|URL] [--check]
       scripts/naming-sync.sh -h

  --from FILE|URL  the source (default: https://raw.githubusercontent.com/lodestar-platform/.github/main/NAMING.md, fetched with curl)
  --check          change nothing; exit 1 when NAMING.md's shared part differs from the source's, naming the two versions

Without --check it replaces NAMING.md's shared part and rewrites line 1 (`<!-- lodestar-naming X.Y.Z sha256=<hex> -->`). The version comes
from the source's line 1 or, for the planning file, from its `**Version X.Y.Z**`. A source without both markers exits 2.

Examples:
  scripts/naming-sync.sh --check
  scripts/naming-sync.sh --from ../planning/naming-convention-2.0.0.md
EOS
  help_common
}
from_source="https://raw.githubusercontent.com/lodestar-platform/.github/main/NAMING.md"
check_only=0
script_opt() {
  case "$1" in
    --check) check_only=1 ;;
    *) return 1 ;;
  esac
}
# --from takes a value, which parse_args cannot hand to script_opt: take it out first
rest=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --from)
      [[ $# -ge 2 ]] || usage_error "--from needs a file or a URL"
      from_source=$(expand_home "$2")
      shift 2
      ;;
    --from=*)
      from_source=$(expand_home "${1#--from=}")
      shift
      ;;
    *)
      rest+=("$1")
      shift
      ;;
  esac
done
parse_args ${rest[@]+"${rest[@]}"}
[[ ${#args[@]} -eq 0 ]] || usage_error "unexpected argument: ${args[0]}"
need_cmd awk sha256sum

NAMING="${REPO_ROOT}/NAMING.md"
[[ -f "${NAMING}" ]] || die "NAMING.md is missing" 2
run_banner "naming-sync"

work="$(make_private_dir)"
cleanup_add "${work}"
src="${work}/source.md"
if [[ "${from_source}" == http://* || "${from_source}" == https://* ]]; then
  need_cmd curl
  run_read curl -fsSL --max-time 30 -o "${src}" "${from_source}" || die "could not fetch ${from_source}" 1
else
  [[ -f "${from_source}" ]] || die "$(display_path "${from_source}") is not a file" 2
  cp "${from_source}" "${src}"
fi

readonly START='<!-- naming:shared:start -->'
readonly END='<!-- naming:shared:end -->'
# shared_of FILE: the lines from the start marker to the end marker, markers included; empty unless both markers are there once.
shared_of() {
  awk -v s="${START}" -v e="${END}" '
    $0 == s && !on && !done { on = 1 }
    on { print }
    $0 == e && on { on = 0; done = 1 }
    END { if (on) exit 3 }
  ' "$1"
}
shared_hash() { sed '1d;$d' | sha256sum | cut -d' ' -f1; }
new_shared="$(shared_of "${src}")" || new_shared=""
[[ -n "${new_shared}" && "${new_shared##*$'\n'}" == "${END}" ]] || die "$(display_path "${from_source}") has no naming:shared start and end markers" 2
# the version: line 1 of a copy, else the planning file's **Version X.Y.Z**
version="$(sed -n '1s/^<!-- lodestar-naming \([0-9][0-9.]*\) sha256=.*$/\1/p' "${src}")"
[[ -n "${version}" ]] || version="$(sed -n 's/^\*\*Version \([0-9][0-9.]*\)\*\*.*$/\1/p' "${src}" | head -n 1)"
[[ -n "${version}" ]] || die "$(display_path "${from_source}") names no version (line 1 or **Version X.Y.Z**)" 2
old_shared="$(shared_of "${NAMING}")" || old_shared=""
[[ -n "${old_shared}" ]] || die "NAMING.md has no naming:shared start and end markers" 2
old_version="$(sed -n '1s/^<!-- lodestar-naming \([0-9][0-9.]*\) sha256=.*$/\1/p' "${NAMING}")"
old_version="${old_version:-unknown}"

if [[ "${check_only}" == 1 ]]; then
  if [[ "${old_shared}" == "${new_shared}" ]]; then
    pass "NAMING.md's shared part is the source's (version ${version})"
  else
    fail "NAMING.md's shared part (version ${old_version}) differs from the source's (version ${version}); run make naming-sync"
  fi
  summary
  exit 0
fi

sha="$(printf '%s\n' "${new_shared}" | shared_hash)"
out="${work}/NAMING.md"
{
  printf '<!-- lodestar-naming %s sha256=%s -->\n' "${version}" "${sha}"
  # the repository's own lines: after line 1 up to the start marker, then after the end marker
  awk -v s="${START}" 'NR > 1 && $0 == s { exit } NR > 1 { print }' "${NAMING}"
  printf '%s\n' "${new_shared}"
  awk -v e="${END}" 'on { print } $0 == e { on = 1 }' "${NAMING}"
} >"${out}"
cat "${out}" >"${NAMING}"
pass "NAMING.md's shared part is now version ${version} (was ${old_version})"
summary
