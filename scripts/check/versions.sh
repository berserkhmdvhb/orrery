#!/usr/bin/env bash
# The talosctl and kubectl pins must equal image/talos-version and image/kubernetes-version.
# image/kubernetes-version must also be in Talos v1.14's supported range (below).
# Usage: scripts/check/versions.sh [-q] [PINS_FILE [KUBERNETES_VERSION_FILE]]
# Environment: none of its own (DRY_RUN and NO_COLOR are shared)
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused
set -Eeuo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

usage() {
  cat <<'EOS'
versions.sh: do the pinned talosctl and kubectl equal the versions the image and the cluster use? A check script (CI runs it).

Usage: scripts/check/versions.sh [-q] [PINS_FILE [KUBERNETES_VERSION_FILE]]
       scripts/check/versions.sh -h

Three checks, one ✓ or ✗ line each, then the result line:
  1. the talosctl pin in tools/pins.tsv equals image/talos-version
  2. the kubectl pin equals image/kubernetes-version
  3. image/kubernetes-version is in the range Talos v1.14 supports (v1.33 to v1.37)
Exit 0 when all agree, 1 naming the problem.

Examples:
  make scripts-check
  scripts/check/versions.sh -q
EOS
  help_common
}
parse_args "$@"
set -- "${args[@]}"

PINS="${1:-${REPO_ROOT}/tools/pins.tsv}"
K8S_FILE="${2:-${REPO_ROOT}/image/kubernetes-version}"
# Kubernetes minors Talos v1.14 supports: 1.33 to 1.37 (https://docs.siderolabs.com/talos/v1.14/getting-started/support-matrix).
K8S_MIN=33 K8S_MAX=37

banner "versions" "tool pins against the image versions"
check() { # tool version-file
  local want got
  want="$(tr -d '[:space:]' <"${REPO_ROOT}/image/$2")"
  [[ "$2" != kubernetes-version ]] || want="$(tr -d '[:space:]' <"${K8S_FILE}")"
  got="$(awk -F'\t' -v n="$1" '!/^#/ && $1==n {print $2; exit}' "${PINS}")"
  if [[ "${got}" != "${want}" ]]; then
    fail "$1: pin is '${got:-missing}', image/$2 says '${want}'"
  else
    pass "$1 pin ${got} equals image/$2"
  fi
}

check talosctl talos-version
check kubectl kubernetes-version
k8s="$(tr -d '[:space:]' <"${K8S_FILE}")"
minor="${k8s#v1.}"
minor="${minor%%.*}"
if [[ ! "${k8s}" =~ ^v1\.[0-9]+\.[0-9]+$ || "${minor}" -lt "${K8S_MIN}" || "${minor}" -gt "${K8S_MAX}" ]]; then
  fail "image/kubernetes-version '${k8s}' is outside Talos v1.14's supported range v1.${K8S_MIN} to v1.${K8S_MAX}"
else
  pass "image/kubernetes-version ${k8s} is inside Talos v1.14's supported range v1.${K8S_MIN} to v1.${K8S_MAX}"
fi
summary
