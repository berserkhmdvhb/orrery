#!/usr/bin/env bash
# kubeconform -strict over the rendered gitops/apps chart, gitops/cilium-config, gitops/monitors and gitops/root.yaml, and every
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
  2. gitops/cilium-config, gitops/monitors and gitops/root.yaml with kubeconform -strict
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
conform() {
  kubeconform -strict -summary -schema-location default \
    -schema-location "https://raw.githubusercontent.com/datreeio/CRDs-catalog/${CRDS_CATALOG_SHA}/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" "$@"
}
# step_check LABEL CMD...: the output shows only when the step fails; the last line is kubeconform's summary.
step_check() {
  local label="$1" out
  shift
  if out="$("$@" 2>&1)"; then
    pass "${label}: $(tail -n 1 <<<"${out}")"
  else
    printf '%s\n' "${out}" >&2
    fail "${label}"
  fi
}

banner "gitops-lint" "kubeconform and the render checks"
apps_chart() { helm template apps gitops/apps --set repoURL=https://example.invalid/repo.git | conform -; }
step_check "gitops/apps (rendered)" apps_chart
step_check "gitops/cilium-config, gitops/monitors, gitops/root.yaml" conform gitops/cilium-config gitops/monitors gitops/root.yaml

t="$(mktemp)"
cleanup_add "${t}"
rendered_apps() {
  "${here}/../addons.sh" render-apps >"${t}" && conform -skip CustomResourceDefinition - <"${t}"
}
step_check "every chart-backed Application (locked archive, valueFiles)" rendered_apps
if "${here}/render.sh" "${t}"; then pass "collector configs and StatefulSet retention"; else fail "collector configs and StatefulSet retention (see above)"; fi
summary
