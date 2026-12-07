#!/usr/bin/env bash
# The talosctl and kubectl pins must equal image/talos-version and image/kubernetes-version.
# image/kubernetes-version must also be in Talos v1.14's supported range (below).
# Usage: scripts/check-versions.sh [PINS_FILE [KUBERNETES_VERSION_FILE]]   exit 0 when all agree, 1 naming the problem.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PINS="${1:-$ROOT/tools/pins.tsv}"
K8S_FILE="${2:-$ROOT/image/kubernetes-version}"
# Kubernetes minors Talos v1.14 supports: 1.33 to 1.37 (https://docs.siderolabs.com/talos/v1.14/getting-started/support-matrix).
K8S_MIN=33 K8S_MAX=37

rc=0
check() { # tool version-file
  local want got
  want="$(tr -d '[:space:]' < "$ROOT/image/$2")"
  [[ "$2" != kubernetes-version ]] || want="$(tr -d '[:space:]' < "$K8S_FILE")"
  got="$(awk -F'\t' -v n="$1" '!/^#/ && $1==n {print $2; exit}' "$PINS")"
  if [[ "$got" != "$want" ]]; then
    echo "$1: pin is '${got:-missing}', image/$2 says '$want'" >&2
    rc=1
  fi
}

check talosctl talos-version
check kubectl kubernetes-version
k8s="$(tr -d '[:space:]' < "$K8S_FILE")"
minor="${k8s#v1.}"; minor="${minor%%.*}"
if [[ ! "$k8s" =~ ^v1\.[0-9]+\.[0-9]+$ || "$minor" -lt "$K8S_MIN" || "$minor" -gt "$K8S_MAX" ]]; then
  echo "image/kubernetes-version '$k8s' is outside Talos v1.14's supported range v1.$K8S_MIN to v1.$K8S_MAX" >&2
  rc=1
fi
exit "$rc"
