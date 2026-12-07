#!/usr/bin/env bash
# Chart lock for the add-ons: addons/charts.lock pins each chart archive by sha256.
#
# Usage: scripts/addons.sh verify   every chart reference has a lock line whose sha256 matches the pulled archive
#        scripts/addons.sh lock     pull each chart that has no lock line and append its line (never rewrites one)
#
# An OCI chart is a repo URL starting oci://; an Argo CD OCI source has no scheme (registry/path) and is read as oci://.
# Lock line: <repo-url> <chart> <version> <sha256>, one per line, sorted; '#' comments are kept.
# Chart references: addons/cilium/Chart.yaml (dependencies) and gitops/apps/*.yaml (spec.source with a chart).
# Env override (used by the tests): ADDONS_ROOT.
set -Eeuo pipefail

ROOT="${ADDONS_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
LOCK="$ROOT/addons/charts.lock"
TMP=""

die() { echo "addons: $*" >&2; exit 1; }
trap 'rm -rf "${TMP:-}"' EXIT

# refs: print "<repo-url> <chart> <version>" for every chart reference, sorted and unique.
refs() {
  local f
  {
    f="$ROOT/addons/cilium/Chart.yaml"
    if [[ -f "$f" ]]; then
      yq '.dependencies[]? | .repository + " " + .name + " " + .version' "$f"
    fi
    shopt -s nullglob
    for f in "$ROOT"/gitops/apps/*.yaml; do
      yq 'select(.spec.source.chart) | .spec.source.repoURL + " " + .spec.source.chart + " " + .spec.source.targetRevision' "$f"
    done
  } | sed -E 's#^([^:/ ]+/)#oci://\1#' | sort -u
}

# fetch_sha URL NAME VERSION: sha256 of the artifact. A repository URL means a pulled chart archive;
# a later kind (a release-file URL, e.g. the Gateway API CRDs) gets its own case branch.
fetch_sha() {
  local url="$1" name="$2" ver="$3" dir
  dir="$TMP/$name-$ver"
  mkdir -p "$dir"
  case "$url" in
    oci://*) helm pull "${url%/}/$name" --version "$ver" --destination "$dir" >/dev/null ;;
    *) helm pull "$name" --repo "$url" --version "$ver" --destination "$dir" >/dev/null ;;
  esac
  sha256sum "$dir/$name-$ver.tgz" | cut -d' ' -f1
}

locked_sha() { # URL NAME VERSION: the sha256 in the lock, empty when there is no line
  [[ -f "$LOCK" ]] || return 0
  awk -v k="$1 $2 $3" '!/^#/ && NF==4 && $1" "$2" "$3==k {print $4; exit}' "$LOCK"
}

cmd_verify() {
  local list url name ver want got rc=0
  list="$(refs)"
  if [[ -z "$list" ]]; then echo "addons: no chart references"; return 0; fi
  TMP="$(mktemp -d)"
  while read -r url name ver; do
    want="$(locked_sha "$url" "$name" "$ver")"
    if [[ -z "$want" ]]; then
      echo "addons: $name $ver has no line in addons/charts.lock" >&2; rc=1; continue
    fi
    got="$(fetch_sha "$url" "$name" "$ver")"
    if [[ "$got" != "$want" ]]; then
      echo "addons: $name $ver sha256 differs from the lock (lock $want, pulled $got)" >&2; rc=1
    fi
  done <<< "$list"
  [[ "$rc" -eq 0 ]] && echo "addons: all chart references match the lock"
  return "$rc"
}

cmd_lock() {
  local list url name ver new=""
  list="$(refs)"
  if [[ -z "$list" ]]; then echo "addons: no chart references"; return 0; fi
  TMP="$(mktemp -d)"
  while read -r url name ver; do
    [[ -z "$(locked_sha "$url" "$name" "$ver")" ]] || continue
    new+="$url $name $ver $(fetch_sha "$url" "$name" "$ver")"$'\n'
    echo "addons: locked $name $ver"
  done <<< "$list"
  [[ -n "$new" ]] || { echo "addons: lock is up to date"; return 0; }
  mkdir -p "$(dirname "$LOCK")"
  touch "$LOCK"
  { grep '^#' "$LOCK" || true; { grep -v '^#' "$LOCK" || true; printf '%s' "$new"; } | sed '/^$/d' | sort -u; } > "$TMP/lock"
  cp "$TMP/lock" "$LOCK"
}

case "${1:-}" in
  verify) cmd_verify ;;
  lock) cmd_lock ;;
  *) die "usage: addons.sh verify | lock" ;;
esac
