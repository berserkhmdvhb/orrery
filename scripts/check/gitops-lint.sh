#!/usr/bin/env bash
# kubeconform -strict over the rendered gitops/apps chart, gitops/cilium-config, gitops/gateway, gitops/monitors and gitops/root.yaml, and every
# chart-backed Application rendered from its locked archive and valueFiles; then the collector configs and the StatefulSet PVC
# retention (check/render.sh).
set -Eeuo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  cat <<'EOS'
gitops-lint.sh: kubeconform and the render checks over everything Argo CD will apply. A check script (CI runs it through
`make gitops-lint`; it needs network for the schemas and the locked charts).

Usage: scripts/check/gitops-lint.sh [-q]
       scripts/check/gitops-lint.sh -h

  1. gitops/apps rendered with helm template, then kubeconform -strict
  2. gitops/cilium-config, gitops/gateway, gitops/monitors and gitops/root.yaml with kubeconform -strict
  3. every chart-backed Application rendered from its locked archive and valueFiles (scripts/addons.sh render-apps), then
     kubeconform (the CustomResourceDefinition kind itself has no schema in either location: it is skipped, the CRs are checked)
  4. the collector configs validated with the pinned otelcol binaries and the StatefulSet PVC retention checked (check/render.sh)
One ✓ or ✗ line per step, then the result line.

Examples:
  make gitops-lint
EOS
  help_common
}
parse_args "$@"
need_cmd helm kubeconform yq

cd "${ORRERY_ROOT}"
# The CRDs catalog is pinned to a full commit so the schemas cannot change under the check.
CRDS_CATALOG_SHA=b47880ea17febcd167ee477066b2dee882a5c37a
# The schemas are cached in .tools/kubeconform-cache (kubeconform has no cache by default and fetches every schema on every run), and the
# built-in kinds are checked against the cluster's Kubernetes version (v1.36.7 has its directory in yannh/kubernetes-json-schema), so
# the check does not move with the schema repository's default version.
kube_version="$(tr -d '[:space:]' <image/kubernetes-version)"
kube_version="${kube_version#v}"
mkdir -p .tools/kubeconform-cache
conform() {
  kubeconform -strict -summary -cache .tools/kubeconform-cache -kubernetes-version "${kube_version}" -schema-location default \
    -schema-location "https://raw.githubusercontent.com/datreeio/CRDs-catalog/${CRDS_CATALOG_SHA}/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" "$@"
}
# The floors: the fewest resources kubeconform must find in each step. A render that silently shrinks (or a file kubeconform ignores:
# it reads only *.yaml, *.yml and *.json, and says "0 resource found in 0 file") then fails instead of passing on nothing.
# To update after a deliberate change, read the real counts from the ✓ lines of `make gitops-lint` (13, 20 and 305 on 2026-12-08; the 305 holds the 47 CRDs kubeconform skips)
# and set the floors to them.
FLOOR_APPS=13
FLOOR_DIRS=20
FLOOR_RENDER=305

# step_check LABEL FLOOR CMD...: the output shows only when the step fails; the last line is kubeconform's summary, and the count in it
# must be at least FLOOR.
step_check() {
  local label="$1" floor="$2" out n
  shift 2
  if ! out="$("$@" 2>&1)"; then
    printf '%s\n' "${out}" >&2
    fail "${label}"
    return 0
  fi
  n="$(sed -nE 's/^Summary: ([0-9]+) resources? found.*/\1/p' <<<"${out}" | tail -n 1)"
  if [[ -z "${n}" ]]; then
    printf '%s\n' "${out}" >&2
    fail "${label}: no kubeconform summary to read"
  elif [[ "${n}" -lt "${floor}" ]]; then
    printf '%s\n' "${out}" >&2
    fail "${label}: kubeconform found ${n} resources, at least ${floor} expected (a render that shrank, or files it ignored)"
  else
    pass "${label}: $(tail -n 1 <<<"${out}")"
  fi
}

banner "gitops-lint" "kubeconform and the render checks"
# The renders go through files with a .yaml suffix, not stdin. Measured on the same render of the 258 resources: kubeconform read
# from stdin reported Errors: 1 (a CRD "did not find expected key") on most runs; read from a file path it reported Errors: 0.
a="$(mktemp --suffix=.yaml)"
cleanup_add "${a}"
apps_chart() { helm template apps gitops/apps --set repoURL=https://example.invalid/repo.git >"${a}" && conform "${a}"; }
step_check "gitops/apps (rendered)" "${FLOOR_APPS}" apps_chart
step_check "gitops/cilium-config, gitops/gateway, gitops/monitors, gitops/root.yaml" "${FLOOR_DIRS}" conform gitops/cilium-config gitops/gateway gitops/monitors gitops/root.yaml

t="$(mktemp --suffix=.yaml)"
cleanup_add "${t}"
rendered_apps() {
  "${here}/../addons.sh" render-apps >"${t}" && conform -skip CustomResourceDefinition "${t}"
}
step_check "every chart-backed Application (locked archive, valueFiles)" "${FLOOR_RENDER}" rendered_apps
if "${here}/render.sh" "${t}"; then pass "collector configs and StatefulSet retention"; else fail "collector configs and StatefulSet retention (see above)"; fi
summary
