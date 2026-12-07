#!/usr/bin/env bash
# The talosctl and kubectl pins must equal image/talos-version and image/kubernetes-version.
# Usage: scripts/check-versions.sh [PINS_FILE]   exit 0 when they agree, 1 naming the mismatching tool.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PINS="${1:-$ROOT/tools/pins.tsv}"

rc=0
check() { # tool version-file
  local want got
  want="$(tr -d '[:space:]' < "$ROOT/image/$2")"
  got="$(awk -F'\t' -v n="$1" '!/^#/ && $1==n {print $2; exit}' "$PINS")"
  if [[ "$got" != "$want" ]]; then
    echo "$1: pin is '${got:-missing}', image/$2 says '$want'" >&2
    rc=1
  fi
}

check talosctl talos-version
check kubectl kubernetes-version
exit "$rc"
