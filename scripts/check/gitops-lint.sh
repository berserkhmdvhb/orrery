#!/usr/bin/env bash
# kubeconform -strict over the rendered gitops/apps chart, gitops/cilium-config, gitops/gateway, gitops/policies, gitops/monitors and gitops/root.yaml, and every
# chart-backed Application rendered from its locked archive and valueFiles; then the collector configs and the StatefulSet PVC
# retention (check/render.sh).
# Usage: scripts/check/gitops-lint.sh [-q]
# Environment: none of its own (DRY_RUN and NO_COLOR are shared)
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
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
  2. gitops/cilium-config, gitops/coredns, gitops/gateway, gitops/monitors and gitops/root.yaml with kubeconform -strict
  3. every chart-backed Application rendered from its locked archive and valueFiles (scripts/addons.sh render-apps), then
     kubeconform (the CustomResourceDefinition kind itself has no schema in either location: it is skipped, the CRs are checked)
  4. the collector configs validated with the pinned otelcol binaries and the StatefulSet PVC retention checked (check/render.sh)
  5. kyverno test over gitops/policies/tests (the cases that need no network), with a floor on the number of results
  6. the same for ORRERY_ENV=ovh, each with its own floors (steps 1 to 3), then ovh_checks: no L2 announcement policy or pool, a Gateway with
     no static address, and Cilium's ovh render without L2 and with the Gateway on the host network
  7. render_checks: replicas and PodDisruptionBudgets in the rendered Kyverno and CloudNativePG charts (and the coredns PDB)
Then scripts/openbao-render.sh --check: gitops/openbao/generated is what gitops/openbao/projects.yaml gives.
One ✓ or ✗ line per step, then the result line.

Examples:
  make gitops-lint
EOS
  help_common
}
parse_args "$@"
need_cmd helm kubeconform kyverno yq

cd "${REPO_ROOT}"
# The CRDs catalog is pinned to a full commit so the schemas cannot change under the check.
CRDS_CATALOG_SHA=b47880ea17febcd167ee477066b2dee882a5c37a
# The schemas are cached in .tools/kubeconform-cache (kubeconform has no cache by default and fetches every schema on every run), and the
# built-in kinds are checked against the cluster's Kubernetes version (v1.36.7 has its directory in yannh/kubernetes-json-schema), so
# the check does not move with the schema repository's default version.
kube_version="$(tr -d '[:space:]' <image/kubernetes-version)"
kube_version="${kube_version#v}"
mkdir -p .tools/kubeconform-cache
# A schema that did not come is asked for again, 3 tries in all; those that came are in the cache. Only a run that ends with 0 is a pass, so
# a schema that never comes, and a resource that is wrong, still fail.
conform() {
  local out rc try
  for try in 1 2 3; do
    rc=0
    out="$(conform_once "$@" 2>&1)" || rc=$?
    if [[ "${rc}" -eq 0 || "${try}" -eq 3 || "${out}" != *"failed downloading schema"* ]]; then break; fi
    info "a schema did not come (try ${try} of 3): again in $((try * 10))s"
    sleep "$((try * 10))"
  done
  printf '%s\n' "${out}"
  return "${rc}"
}
conform_once() {
  kubeconform -strict -summary -cache .tools/kubeconform-cache -kubernetes-version "${kube_version}" -schema-location default \
    -ignore-filename-pattern '/projects\.yaml$' -schema-location "https://raw.githubusercontent.com/datreeio/CRDs-catalog/${CRDS_CATALOG_SHA}/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" "$@"
}
# The floors: the fewest resources kubeconform must find in each step. A render that silently shrinks (or a file kubeconform ignores:
# it reads only *.yaml, *.yml and *.json, and says "0 resource found in 0 file") then fails instead of passing on nothing.
# To update after a deliberate change, read the real counts from the ✓ lines of `make gitops-lint` (22, 44 and 460 on 2026-12-12, after Velero came in; the 460 holds the 94 CRDs kubeconform skips)
# and set the floors to them.
FLOOR_APPS=22
FLOOR_DIRS=57
FLOOR_RENDER=460
FLOOR_POLICY_TESTS=16
# ovh's own floors: the same apps (cilium-config's Application stays, pointing at a directory with no manifest), the directories without gitops/cilium-config (2 resources),
# and the same chart-backed renders (nothing differs on ovh yet).
FLOOR_OVH_APPS=22
FLOOR_OVH_DIRS=55
FLOOR_OVH_RENDER=460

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

# signer_check APP POLICY: a release of the template from 6.0.0 on is admitted only if an attestor of the image rule names its
# tag and the rule uses that attestor; without it the Pods of a new chart version are refused.
signer_check() {
  local v name
  v="$(yq '.spec.sources[] | select(has("chart")) | .targetRevision' "$1")"
  [[ "${v}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    fail "image signer: no chart version found in $1"
    return 0
  }
  if [[ "${v%%.*}" -lt 6 ]]; then
    pass "image signer: chart ${v} is signed by the template's own workflow"
    return 0
  fi
  name="$(v="refs/tags/v${v}" yq '.spec.attestors[] | select(.cosign.keyless.additionalExtensions.githubWorkflowRef == strenv(v)) | .name' "$2")"
  if [[ -n "${name}" ]] && yq '.spec.validations[0].expression' "$2" | grep -qE "attestors\.${name}([^A-Za-z0-9_]|$)"; then
    pass "image signer: the rule's attestor ${name} names v${v}, the release of the chart"
  else
    fail "image signer: chart ${v}, but no attestor that the image rule uses has githubWorkflowRef refs/tags/v${v} ($2)"
  fi
}

run_banner "gitops-lint"
banner "gitops-lint" "kubeconform and the render checks"
# The renders go through files with a .yaml suffix, not stdin. Measured on the same render of the 258 resources: kubeconform read
# from stdin reported Errors: 1 (a CRD "did not find expected key") on most runs; read from a file path it reported Errors: 0.
a="$(mktemp --suffix=.yaml)"
cleanup_add "${a}"
apps_chart() { run_read helm template apps gitops/apps --set repoURL=https://example.invalid/repo.git >"${a}" && conform "${a}"; }
step_check "gitops/apps (rendered)" "${FLOOR_APPS}" apps_chart
step_check "gitops/cilium-config, gitops/coredns, gitops/gateway, gitops/policies, gitops/app-db, gitops/app-extra, gitops/cnpg-extra, gitops/barman-cloud-extra, gitops/openbao, gitops/external-secrets, gitops/velero-extra, gitops/monitors, gitops/root.yaml" "${FLOOR_DIRS}" conform gitops/cilium-config gitops/coredns gitops/gateway/*.yaml gitops/policies/*.yaml gitops/app-db gitops/app-extra gitops/cnpg-extra gitops/barman-cloud-extra gitops/openbao gitops/external-secrets gitops/velero-extra gitops/monitors gitops/root.yaml

signer_check gitops/apps/templates/app.yaml gitops/policies/app-images.yaml

t="$(mktemp --suffix=.yaml)"
cleanup_add "${t}"
# when_rendered MARKER LABEL CMD...: the checks that read the chart render run only when it succeeded (MARKER exists, made by the render step);
# when it failed, ONE ✗ line per group instead of a line per item that all say "found nothing" (the cause is the render's own error above).
when_rendered() {
  local marker="$1" label="$2"
  shift 2
  if [[ -e "${marker}" ]]; then
    "$@"
  else
    fail "${label}: not checked, the chart render failed (see above)"
  fi
}
cleanup_add "${t}.ok"
rendered_apps() {
  "${here}/../addons.sh" render-apps >"${t}" || return
  : >"${t}.ok"
  conform -skip CustomResourceDefinition "${t}"
}
step_check "every chart-backed Application (locked archive, valueFiles)" "${FLOOR_RENDER}" rendered_apps
# render_checks FILE...: assertions on the rendered charts that the values files alone cannot prove (they need the network, so they run
# here and not in make check). FILE... are the render of every chart-backed Application plus the directory manifests that hold the
# other PodDisruptionBudgets. Each wrong thing is named; the step passes only when nothing is wrong.
render_checks() {
  local bad=() v
  # want DESCRIPTION EXPECTED QUERY: the first value the query selects must equal EXPECTED.
  want() {
    v="$(yq "$3" "${files[@]}" 2>/dev/null | grep -v '^---$' | head -n 1 || true)"
    [[ "${v}" == "$2" || ("$2" == nothing && -z "${v}") ]] || bad+=("$1: expected $2, found ${v:-nothing}")
  }
  local files=("$@") d
  want "the Kyverno admission controller's replicas" 3 'select(.kind == "Deployment" and .metadata.name == "kyverno-admission-controller") | .spec.replicas'
  want "the Kyverno admission controller's PodDisruptionBudget minAvailable" 1 'select(.kind == "PodDisruptionBudget" and .metadata.name == "kyverno-admission-controller") | .spec.minAvailable'
  # A hard spread, one admission Pod per node: in the capture S5 (records/0003-upgrades.md) two of the three sat on the rebooted node, so two
  # of the three kyverno-svc endpoints went stale and the fail-closed webhook (ivpol.validate.kyverno.svc-fail) timed out for 10 s.
  want "the Kyverno admission controller's topology spread" 1/kubernetes.io/hostname/DoNotSchedule 'select(.kind == "Deployment" and .metadata.name == "kyverno-admission-controller") | .spec.template.spec.topologySpreadConstraints[0] | .maxSkew + "/" + .topologyKey + "/" + .whenUnsatisfiable'
  # matchLabelKeys: [pod-template-hash]: a spread is checked only when a Pod is scheduled, and without the key the old ReplicaSet's Pods count
  # and skew where the new ones land (the sync at fefa201 ended cp1, cp1, cp3, and a restart cp1, cp1, cp2; records/0003-upgrades.md).
  # Every hard spread on a Deployment carries it.
  want "the Kyverno admission controller's spread counts only the Pods of one ReplicaSet (matchLabelKeys)" pod-template-hash 'select(.kind == "Deployment" and .metadata.name == "kyverno-admission-controller") | .spec.template.spec.topologySpreadConstraints[0].matchLabelKeys[0] // "none"'
  want "the Kyverno admission controller's spread selects its own Pods" admission-controller 'select(.kind == "Deployment" and .metadata.name == "kyverno-admission-controller") | .spec.template.spec.topologySpreadConstraints[0].labelSelector.matchLabels["app.kubernetes.io/component"]'
  for d in background cleanup reports; do
    want "the Kyverno ${d} controller's replicas" 1 "select(.kind == \"Deployment\" and .metadata.name == \"kyverno-${d}-controller\") | .spec.replicas"
  done
  want "the CloudNativePG operator's replicas" 2 'select(.kind == "Deployment" and .metadata.name == "cnpg-cloudnative-pg") | .spec.replicas'
  # The Barman Cloud plugin: two replicas on different nodes (while no plugin answers, the operator stops reconciling the Cluster, failover
  # included; troubleshooting.md, measured in Task 8), a PDB whose selector is on the Pods, and both images pinned by digest: the sidecar is injected into
  # every database Pod, so a tag there would be refused by the image policy of namespace app (a mismatch of digests is tests/gitops.bats').
  want "the Barman Cloud plugin's replicas" 2 'select(.kind == "Deployment" and .metadata.name == "plugin-barman-cloud") | .spec.replicas'
  want "the Barman Cloud plugin's topology spread" 1/kubernetes.io/hostname/DoNotSchedule 'select(.kind == "Deployment" and .metadata.name == "plugin-barman-cloud") | .spec.template.spec.topologySpreadConstraints[0] | .maxSkew + "/" + .topologyKey + "/" + .whenUnsatisfiable'
  want "the PodDisruptionBudget plugin-barman-cloud minAvailable" 1 'select(.kind == "PodDisruptionBudget" and .metadata.name == "plugin-barman-cloud") | .spec.minAvailable'
  for d in app.kubernetes.io/name app.kubernetes.io/instance; do
    want "the label ${d} of the plugin Pods matches its PodDisruptionBudget selector" \
      "$(yq "select(.kind == \"PodDisruptionBudget\" and .metadata.name == \"plugin-barman-cloud\") | .spec.selector.matchLabels[\"${d}\"]" "${files[@]}" 2>/dev/null | grep -v '^---$' | head -n 1 || true)" \
      "select(.kind == \"Deployment\" and .metadata.name == \"plugin-barman-cloud\") | .spec.template.metadata.labels[\"${d}\"]"
  done
  local img n
  for img in "the plugin image:select(.kind == \"Deployment\" and .metadata.name == \"plugin-barman-cloud\") | .spec.template.spec.containers[].image" \
    'the plugin sidecar image:select(.kind == "ConfigMap" and .metadata.name == "plugin-barman-cloud-config") | .data.SIDECAR_IMAGE'; do
    n=0
    while IFS= read -r v; do
      [[ -n "${v}" && "${v}" != --- ]] || continue
      n=$((n + 1))
      [[ "${v}" =~ @sha256:[0-9a-f]{64}$ ]] || bad+=("${img%%:*} ${v} is not pinned by @sha256: and 64 hex digits")
    done < <(yq "${img#*:}" "${files[@]}" 2>/dev/null || true)
    [[ "${n}" -gt 0 ]] || bad+=("${img%%:*}: not found in the render (is the Application barman-cloud rendered?)")
  done
  want "the PodDisruptionBudget cnpg-cloudnative-pg" cnpg-cloudnative-pg 'select(.kind == "PodDisruptionBudget" and .metadata.name == "cnpg-cloudnative-pg") | .metadata.name'
  want "the PodDisruptionBudget coredns" coredns 'select(.kind == "PodDisruptionBudget" and .metadata.name == "coredns") | .metadata.name'
  # the operator PDB selects the Pods by the chart's selector labels: they must be on the Deployment's Pods
  for d in app.kubernetes.io/name app.kubernetes.io/instance; do
    want "the label ${d} of the operator Pods matches its PodDisruptionBudget selector" \
      "$(yq "select(.kind == \"PodDisruptionBudget\" and .metadata.name == \"cnpg-cloudnative-pg\") | .spec.selector.matchLabels[\"${d}\"]" "${files[@]}" 2>/dev/null | grep -v '^---$' | head -n 1 || true)" \
      "select(.kind == \"Deployment\" and .metadata.name == \"cnpg-cloudnative-pg\") | .spec.template.metadata.labels[\"${d}\"]"
  done
  # Memory requests that match use, and limits above the peak (records/0003-upgrades.md, "Requests match reality"): the request is 1.1 x the p95,
  # rounded up to 16 MiB (the p95 of the RSS since the 24 h review, records/0004-sizing.md, "The 24 h review"; Prometheus: of its working set; before it, of the working
  # set), the limit max(peak x 1.5, the old limit).
  # Prometheus is a custom resource (the operator makes its StatefulSet); the rest are the charts' workloads.
  want "Prometheus's memory request" 1408Mi 'select(.kind == "Prometheus") | .spec.resources.requests.memory'
  want "Prometheus's memory limit" 2096Mi 'select(.kind == "Prometheus") | .spec.resources.limits.memory'
  local kind name ctr req lim
  while read -r kind name ctr req lim; do
    for d in requests:"${req}" limits:"${lim}"; do
      want "the memory ${d%%:*} of ${name}/${ctr}" "${d#*:}" \
        "select(.kind == \"${kind}\" and .metadata.name == \"${name}\") | .spec.template.spec.containers[] | select(.name == \"${ctr}\") | .resources.${d%%:*}.memory"
    done
  done <<'ROWS'
StatefulSet argocd-application-controller application-controller 656Mi 1552Mi
Deployment monitoring-grafana grafana 768Mi 1056Mi
DaemonSet otel-agent-agent opentelemetry-collector 496Mi 704Mi
Deployment otel-cluster opentelemetry-collector 256Mi 344Mi
StatefulSet loki loki 448Mi 600Mi
Deployment cert-manager-cainjector cert-manager-cainjector 128Mi 192Mi
DaemonSet longhorn-manager longhorn-manager 272Mi null
Deployment plugin-barman-cloud barman-cloud 64Mi 128Mi
ROWS
  # The template app (resources named app-your-service-name-*, from the render of the Application app)
  local app='select(.metadata.name | test("^app-your-service-name"))' img n=0
  while IFS= read -r img; do
    [[ -n "${img}" && "${img}" != --- ]] || continue
    n=$((n + 1))
    [[ "${img}" =~ @sha256:[0-9a-f]{64}$ ]] || bad+=("the app's image ${img} is not pinned by @sha256: and 64 hex digits")
  done < <(yq "${app} | .. | select(has(\"image\")) | .image" "${files[@]}" 2>/dev/null || true)
  [[ "${n}" -gt 0 ]] || bad+=("the app's render has no image at all (is the Application app rendered?)")
  want "the app's backend replicas" 2 "${app} | select(.kind == \"Deployment\" and .metadata.labels[\"app.kubernetes.io/component\"] == \"backend\") | .spec.replicas"
  want "the app's frontend replicas" 2 "${app} | select(.kind == \"Deployment\" and .metadata.labels[\"app.kubernetes.io/component\"] == \"frontend\") | .spec.replicas"
  for d in backend frontend; do
    want "the app's ${d} PodDisruptionBudget minAvailable" 1 "${app} | select(.kind == \"PodDisruptionBudget\" and .metadata.name == \"app-your-service-name-${d}\") | .spec.minAvailable"
  done
  want "the app's HTTPRoute parent" orrery-gateway/gateway-system/https "${app} | select(.kind == \"HTTPRoute\") | .spec.parentRefs[0] | .name + \"/\" + .namespace + \"/\" + .sectionName"
  want "the app's HTTPRoute host" app.orrery.test "${app} | select(.kind == \"HTTPRoute\") | .spec.hostnames[0]"
  want "the app's ServiceMonitor" ServiceMonitor "${app} | select(.kind == \"ServiceMonitor\") | .kind"
  for d in HorizontalPodAutoscaler ExternalSecret; do
    want "the app's ${d} (none expected)" nothing "${app} | select(.kind == \"${d}\") | .kind"
  done
  # Under Argo CD the release revision never moves, so a Job named by it (<release>-migrate-r1) could not be changed by an upgrade.
  want "the app's migration Job is named by its content (migration.jobName: checksum)" true "${app} | select(.kind == \"Job\") | .metadata.name | test(\"^app-your-service-name-migrate-c[0-9a-f]{8}$\")"
  want "the app's migration Job has no time limit" nothing "${app} | select(.kind == \"Job\") | .spec.ttlSecondsAfterFinished // \"\""
  # The deletion guard (docs/operations/deletion-guard.md): every CRD of Argo CD and Kyverno carries its label. A chart can take the label from a
  # value per subchart, so only the render shows a CRD that was missed.
  local unlabelled
  unlabelled="$(yq -N 'select(.kind == "CustomResourceDefinition") | select(.metadata.name | test("(argoproj\.io|kyverno\.io|wgpolicyk8s\.io)$")) | select(.metadata.labels["lodestar-platform.github.io/protected"] != "true") | .metadata.name' "${files[@]}" 2>/dev/null || true)"
  [[ -z "${unlabelled}" ]] || bad+=("CRDs without the deletion guard's label: ${unlabelled//$'\n'/ }")
  if [[ "${#bad[@]}" -eq 0 ]]; then
    pass "rendered charts: Kyverno admission 3 replicas with a PDB, the other controllers 1, the operator 2 replicas, the coredns and operator PDBs, and the app: images by digest, 2 and 2 replicas, a PDB each, the route, the migration Job's name and no time limit"
  else
    for d in "${bad[@]}"; do fail "rendered charts: ${d}"; done
  fi
}
# velero_checks FILE...: what the Velero render must and must not hold (decision 9A: cluster objects only, to a location made at run time).
# No BackupStorageLocation or VolumeSnapshotLocation (the endpoint holds the account ID and the path the build id: `up` makes the location),
# no node agent, no 0.0.0.0/0 anywhere, the daily Schedule (72 h, no volume snapshots, the location r2) and both images by digest.
velero_checks() {
  local bad=() v k n img
  local files=("$@")
  q() { yq "$1" "${files[@]}" 2>/dev/null | grep -v '^---$' | head -n 1 || true; }
  for k in BackupStorageLocation VolumeSnapshotLocation; do
    [[ -z "$(q "select(.kind == \"${k}\") | .metadata.name")" ]] || bad+=("a ${k} is in git: it is made at run time")
  done
  if grep -q '0\.0\.0\.0/0' "${files[@]}"; then bad+=("the render holds 0.0.0.0/0"); fi
  [[ -z "$(q 'select(.kind == "DaemonSet" and .metadata.name == "node-agent") | .metadata.name')" ]] || bad+=("a node agent is rendered")
  v="$(q 'select(.kind == "Schedule") | .metadata.name')"
  [[ -n "${v}" ]] || bad+=("no Schedule is rendered")
  v="$(q 'select(.kind == "Schedule") | .spec.template.ttl + "/" + (.spec.template.snapshotVolumes | tostring) + "/" + .spec.template.storageLocation')"
  [[ -z "${v}" || "${v}" == 72h/false/r2 ]] || bad+=("the Schedule's ttl/snapshotVolumes/storageLocation: expected 72h/false/r2, found ${v}")
  v="$(q 'select(.kind == "Deployment" and .metadata.name == "velero") | .spec.template.spec.containers[0].resources.requests.memory')"
  [[ "${v}" == 96Mi ]] || bad+=("the memory request of velero/velero: expected 96Mi, found ${v:-nothing}")
  n=0
  while IFS= read -r img; do
    [[ -n "${img}" && "${img}" != --- ]] || continue
    n=$((n + 1))
    [[ "${img}" =~ @sha256:[0-9a-f]{64}$ ]] || bad+=("the Velero image ${img} is not pinned by @sha256: and 64 hex digits")
  done < <(yq 'select(.kind == "Deployment" and .metadata.name == "velero") | (.spec.template.spec.initContainers[].image, .spec.template.spec.containers[].image)' "${files[@]}" 2>/dev/null || true)
  [[ "${n}" -ge 2 ]] || bad+=("fewer than two Velero images found (the server and the AWS plugin)")
  if [[ "${#bad[@]}" -eq 0 ]]; then
    pass "velero: no BackupStorageLocation or VolumeSnapshotLocation in git, no node agent, no 0.0.0.0/0, the daily Schedule (72h, no volume snapshots, location r2), both images by digest"
  else
    for v in "${bad[@]}"; do fail "velero: ${v}"; done
  fi
}
# secret_store_checks FILE...: what the chart secret-store must give namespaces monitoring and velero (gitops/values/*-secret-store.yaml).
# The chart writes no namespace (Argo CD puts its objects into the Application's), which tells its objects from the other add-ons' ones
# but not the two apart: both are read together, sorted.
secret_store_checks() {
  local bad=() v
  local files=("$@")
  q() { yq -N "$1" "${files[@]}" 2>/dev/null | LC_ALL=C sort | paste -sd, - || true; }
  local store='select(.kind == "SecretStore" and .metadata.namespace == null)'
  local want='openbao https://openbao-active.openbao.svc:8200 platform app-'
  v="$(q "${store} | .metadata.name + \" \" + .spec.provider.vault.server + \" \" + .spec.provider.vault.path + \" \" + .spec.provider.vault.auth.kubernetes.role")"
  [[ "${v}" == "${want}monitoring,${want}velero" ]] ||
    bad+=("each SecretStore's name, server, path and role: expected ${want}monitoring,${want}velero, found ${v:-nothing}")
  v="$(q "${store} | .spec.provider.vault.caProvider | .type + \" \" + .name + \" \" + .key")"
  [[ "${v}" == "ConfigMap openbao-ca ca.crt,ConfigMap openbao-ca ca.crt" ]] || bad+=("OpenBao's CA: expected ConfigMap openbao-ca ca.crt in both stores, found ${v:-nothing}")
  v="$(q 'select(.kind == "ServiceAccount" and .metadata.name == "external-secrets" and .metadata.namespace == null) | .automountServiceAccountToken')"
  [[ "${v}" == false,false ]] || bad+=("the ServiceAccounts external-secrets: expected two with automountServiceAccountToken false, found ${v:-nothing}")
  if [[ "${#bad[@]}" -eq 0 ]]; then
    pass "secret-store: the stores openbao with roles app-monitoring and app-velero on platform, OpenBao's CA checked, the ServiceAccounts without a mounted token"
  else
    for v in "${bad[@]}"; do fail "secret-store: ${v}"; done
  fi
}
# openbao_checks FILE...: what the rendered OpenBao chart and gitops/openbao must hold. Each wrong thing is named.
openbao_checks() {
  local bad=() v img n=0
  local files=("$@")
  q() { yq "$1" "${files[@]}" 2>/dev/null | grep -v '^---$' || true; }
  local sts='select(.kind == "StatefulSet" and .metadata.name == "openbao")'
  local pod="${sts} | .spec.template.spec"
  [[ "$(q "${sts} | .spec.podManagementPolicy")" == Parallel ]] || bad+=("podManagementPolicy is not Parallel")
  v="$(q "${pod} | .initContainers[]? | select(.name == \"first-start\") | .volumeMounts[] | select(.name == \"data\") | .readOnly")"
  [[ "${v}" == true ]] || bad+=("no init container first-start that mounts data read-only")
  [[ "$(q "${sts} | .spec.replicas")" == 3 ]] || bad+=("three replicas: the StatefulSet does not have 3")
  [[ "$(q "${pod} | .affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution[0].topologyKey")" == kubernetes.io/hostname ]] ||
    bad+=("one per node: no required anti-affinity by node")
  [[ "$(q 'select(.kind == "PodDisruptionBudget" and .metadata.name == "openbao") | .spec.maxUnavailable')" == 1 ]] ||
    bad+=("a disruption budget of 1 is missing")
  v="$(q 'select(.kind == "Ingress" or .kind == "HTTPRoute" or .kind == "TLSRoute" or .kind == "Route" or .kind == "MutatingWebhookConfiguration") | select(.metadata.namespace == "openbao" or (.metadata.name | test("openbao"))) | .kind')"
  [[ -z "${v}" ]] || bad+=("no Ingress, route or injector: found ${v//$'\n'/ }")
  while IFS= read -r img; do
    [[ -n "${img}" ]] || continue
    n=$((n + 1))
    [[ "${img}" =~ @sha256:[0-9a-f]{64}$ ]] || bad+=("the image ${img} is not pinned by digest")
  done < <(q "${pod} | (.initContainers[]?.image, .containers[].image)")
  [[ "${n}" -gt 0 ]] || bad+=("no image by digest: no container found")
  [[ "$(q "${pod} | .securityContext.runAsNonRoot")" == true && "$(q "${pod} | .securityContext.seccompProfile.type")" == RuntimeDefault ]] ||
    bad+=("restricted: the Pod does not set runAsNonRoot and the RuntimeDefault seccomp profile")
  v="$(q "${pod} | (.initContainers[]?, .containers[]) | select(.securityContext.allowPrivilegeEscalation != false or .securityContext.capabilities.drop[0] != \"ALL\") | .name")"
  [[ -z "${v}" ]] || bad+=("restricted: privilege escalation or capabilities in ${v//$'\n'/ }")
  [[ -z "$(q "${pod} | select(.hostNetwork == true or .hostPID == true) | .hostNetwork")" ]] || bad+=("restricted: the Pod uses the host's namespaces")
  v="$(q 'select(.kind == "ConfigMap" and .metadata.name == "openbao-config") | .data["extraconfig-from-values.hcl"]')"
  [[ "$(grep -c '^ *audit ' <<<"${v}")" == 1 && "${v}" == *'file_path = "stdout"'* ]] || bad+=("one audit device to standard output is missing")
  [[ "${v}" == *tls_cert_file* && "${v}" != *tls_disable* ]] || bad+=("tls: a listener without a certificate, or tls_disable")
  [[ "${v}" == *'ui = false'* ]] || bad+=("ui = false is missing")
  [[ -z "$(q "${pod} | .containers[].args[] | select(test(\"server -dev\"))")" ]] || bad+=("a development server")
  [[ "$(q 'select(.kind == "ConfigMap" and .metadata.name == "openbao-config") | .data["extraconfig-from-values.hcl"]')" != *'initialize "'* ]] ||
    bad+=("initialize: every replica would read the block and could make a store of its own")
  if [[ "${#bad[@]}" -eq 0 ]]; then
    pass "openbao: 3 replicas, one per node, budget 1, no Ingress or route, images by digest, restricted, TLS, one audit device to stdout"
  else
    for v in "${bad[@]}"; do fail "openbao: ${v}"; done
  fi
}
# external_secrets_checks FILE...: what the rendered External Secrets chart must hold. Each wrong thing is named.
external_secrets_checks() {
  local bad=() v img k
  local files=("$@")
  q() { yq "$1" "${files[@]}" 2>/dev/null | grep -v '^---$' || true; }
  # FILE... is the render of every add-on: only the operator's own objects are read
  local crd='select(.kind == "CustomResourceDefinition") | select(.metadata.name | test("external-secrets\\.io$"))'
  local role='select(.kind == "ClusterRole") | select(.metadata.name | test("^external-secrets"))'
  local dep='select(.kind == "Deployment" and .metadata.namespace == "external-secrets")'
  local pod="${dep} | .spec.template.spec"
  [[ "$(q "${dep} | .metadata.name" | grep -c .)" -eq 2 ]] || bad+=("two Deployments (controller, webhook) are not there")
  [[ -z "$(q "${dep} | select(.spec.replicas != 1) | .metadata.name")" ]] || bad+=("replicas: a Deployment does not have 1")
  while IFS= read -r img; do
    [[ -z "${img}" || "${img}" =~ :v2\.15\.0@sha256:[0-9a-f]{64}$ ]] || bad+=("the image ${img} is not v2.15.0 pinned by digest")
  done < <(q "${pod} | (.initContainers[]?.image, .containers[].image)")
  v="$(q "${pod} | (.initContainers[]?, .containers[]) | select(.securityContext.runAsNonRoot != true or .securityContext.seccompProfile.type != \"RuntimeDefault\" or .securityContext.allowPrivilegeEscalation != false or .securityContext.capabilities.drop[0] != \"ALL\") | .name")"
  [[ -z "${v}" ]] || bad+=("restricted: ${v//$'\n'/ }")
  v="$(q "${pod} | (.initContainers[]?, .containers[]) | select(.securityContext.readOnlyRootFilesystem != true) | .name")"
  [[ -z "${v}" ]] || bad+=("no read-only root filesystem: ${v//$'\n'/ }")
  v="$(q "select(.kind == \"Deployment\" and .metadata.name == \"external-secrets\") | .spec.template.spec.containers[0].args[]")"
  for k in cluster-store cluster-external-secret cluster-push-secret push-secret; do
    grep -qxF -- "--enable-${k}-reconciler=false" <<<"${v}" || bad+=("the ${k} reconciler is not switched off")
  done
  v="$(q "${crd} | .metadata.name")"
  for k in clustersecretstores clusterexternalsecrets clusterpushsecrets pushsecrets; do
    ! grep -qxF "${k}.external-secrets.io" <<<"${v}" || bad+=("the CRD ${k}.external-secrets.io is installed")
  done
  ! grep -qxF clustergenerators.generators.external-secrets.io <<<"${v}" || bad+=("the CRD clustergenerators.generators.external-secrets.io is installed")
  grep -qxF externalsecrets.external-secrets.io <<<"${v}" || bad+=("the CRD externalsecrets.external-secrets.io is missing")
  [[ -z "$(q "${crd} | select(.metadata.annotations[\"helm.sh/resource-policy\"] != \"keep\") | .metadata.name")" ]] ||
    bad+=("a CRD without helm.sh/resource-policy keep would go with the Application")
  # a star reaches what no line of this check names
  local own='select(.kind == "ClusterRole" or .kind == "Role") | select(.metadata.name | test("^external-secrets"))'
  v="$(q "${own} | select([.rules[] | (.resources[], .verbs[]) | select(test(\"[*]\"))] | length > 0) | .metadata.name")"
  for k in ${v}; do bad+=("a star in ${k}'s resources or verbs"); done
  # who may do what with Secrets: the controller, with these verbs, and nobody else
  v="$(q "${own} | .metadata.name as \$n | .rules[] | select(.resources[] == \"secrets\") | \$n + \":\" + (.verbs | sort | join(\",\"))" | sort | tr '\n' ' ')"
  [[ "${v}" == "external-secrets-controller:create,delete,get,list,patch,update,watch " ]] ||
    bad+=("verbs on secrets: expected the controller's create,delete,get,list,patch,update,watch only, found ${v:-nothing}")
  [[ "$(q 'select(.kind == "Certificate" and .metadata.namespace == "external-secrets") | .spec.secretName')" == external-secrets-webhook ]] ||
    bad+=("the webhook's certificate is not a Certificate of cert-manager")
  for k in secretstore-validate externalsecret-validate; do
    [[ "$(q "select(.kind == \"ValidatingWebhookConfiguration\" and .metadata.name == \"${k}\") | .metadata.annotations[\"cert-manager.io/inject-ca-from\"]")" == external-secrets/external-secrets-webhook ]] ||
      bad+=("${k} does not get its CA from cert-manager")
  done
  [[ -z "$(q "${role} | .rules[].resources[] | select(. == \"serviceaccounts/token\")")" ]] ||
    bad+=("a ClusterRole may make a token for every ServiceAccount")
  v="$(q "${role}"' | .rules[].resources[] | select(. == "clustersecretstores*" or . == "clusterexternalsecrets*" or . == "clusterpushsecrets*" or . == "pushsecrets*" or . == "clustergenerators")' | sort -u)"
  [[ -z "${v}" ]] || bad+=("rights on cluster-wide kinds or push: ${v//$'\n'/ }")
  [[ -z "$(q "${role}"' | select(.metadata.labels["rbac.authorization.k8s.io/aggregate-to-view"] == "true" or .metadata.labels["rbac.authorization.k8s.io/aggregate-to-edit"] == "true" or .metadata.labels["rbac.authorization.k8s.io/aggregate-to-admin"] == "true") | .metadata.name')" ]] ||
    bad+=("a ClusterRole aggregates into view, edit or admin")
  [[ -z "$(q 'select(.kind == "PodDisruptionBudget" and .metadata.namespace == "external-secrets") | .metadata.name')" ]] ||
    bad+=("a disruption budget with one replica blocks a drain")
  if [[ "${#bad[@]}" -eq 0 ]]; then
    pass "external-secrets: 2 Deployments of 1, images by digest, restricted, read-only, no cluster-wide kind, push or star, CRDs kept, Secrets for the controller only, the webhook's certificate from cert-manager"
  else
    for v in "${bad[@]}"; do fail "external-secrets: ${v}"; done
  fi
}
# policy_tests DIR FLOOR: kyverno test over DIR; every case must pass, and at least FLOOR of them must have run.
policy_tests() {
  local dir="$1" floor="$2" out n
  if ! out="$(kyverno test "${dir}" 2>&1)"; then
    printf '%s\n' "${out}" >&2
    fail "kyverno test ${dir}"
    return 0
  fi
  n="$(sed -nE 's/^Test Summary: ([0-9]+) tests? passed and 0 tests? failed.*/\1/p' <<<"${out}" | tail -n 1)"
  if [[ -z "${n}" ]]; then
    printf '%s\n' "${out}" >&2
    fail "kyverno test ${dir}: no test summary to read"
  elif [[ "${n}" -lt "${floor}" ]]; then
    fail "kyverno test ${dir}: ${n} tests ran, at least ${floor} expected"
  else
    pass "${n} kyverno tests passed (${dir})"
  fi
}
# ovh: the same steps with ORRERY_ENV=ovh and its own floors, then what must not be there. The local L2 pool and policy and the Gateway's
# static address are not read on ovh (gitops/cilium-config/ovh holds no manifest, gitops/gateway/ovh/gateway.yaml has no spec.addresses).
ovh_apps_chart() { run_read helm template apps gitops/apps --set repoURL=https://example.invalid/repo.git --set env=ovh >"${a}" && conform "${a}"; }
step_check "ovh: gitops/apps (rendered)" "${FLOOR_OVH_APPS}" ovh_apps_chart
step_check "ovh: gitops/coredns, gitops/gateway/ovh, gitops/policies, gitops/app-db, gitops/app-extra, gitops/cnpg-extra, gitops/barman-cloud-extra, gitops/openbao, gitops/external-secrets, gitops/velero-extra, gitops/monitors, gitops/root.yaml" "${FLOOR_OVH_DIRS}" conform gitops/coredns gitops/gateway/ovh gitops/policies/*.yaml gitops/app-db gitops/app-extra gitops/cnpg-extra gitops/barman-cloud-extra gitops/openbao gitops/external-secrets gitops/velero-extra gitops/monitors gitops/root.yaml
o="$(mktemp --suffix=.yaml)"
cleanup_add "${o}"
cleanup_add "${o}.ok"
ovh_rendered_apps() {
  ORRERY_ENV=ovh "${here}/../addons.sh" render-apps >"${o}" || return
  : >"${o}.ok"
  conform -skip CustomResourceDefinition "${o}"
}
step_check "ovh: every chart-backed Application (locked archive, valueFiles)" "${FLOOR_OVH_RENDER}" ovh_rendered_apps
# ovh_checks FILE...: the Application directory gitops/cilium-config/ovh holds no manifest, no CiliumL2AnnouncementPolicy, no CiliumLoadBalancerIPPool, a Gateway with no static address, and Cilium's ovh render without L2
# announcements and with the Gateway on the host network.
# The first two arguments are the render's marker and the render; without the marker the render is not read, one line says so, and the rest still runs.
ovh_checks() {
  local bad=() k marker="$1" files
  files=("${@:3}")
  if [[ -e "${marker}" ]]; then
    files=("$2" "${files[@]}")
  else
    bad+=("render checks: not checked, the chart render failed (see above)")
  fi
  [[ -z "$(ls gitops/cilium-config/ovh/*.y*ml gitops/cilium-config/ovh/*.json 2>/dev/null)" ]] || bad+=("gitops/cilium-config/ovh holds a manifest")
  for k in CiliumL2AnnouncementPolicy CiliumLoadBalancerIPPool; do
    if yq "select(.kind == \"${k}\") | .kind" "${files[@]}" 2>/dev/null | grep -v '^---$' | grep -q .; then bad+=("a ${k} is in the ovh render"); fi
  done
  [[ "$(yq 'select(.kind == "Gateway") | .metadata.name' "${files[@]}" 2>/dev/null | grep -vc '^---$')" -ge 1 ]] || bad+=("the ovh render has no Gateway")
  if yq 'select(.kind == "Gateway") | .spec.addresses | select(. != null) | .[0].value' "${files[@]}" 2>/dev/null | grep -v '^---$' | grep -q .; then bad+=("the ovh Gateway has a static address"); fi
  cm() { yq -N 'select(.kind == "ConfigMap" and .metadata.name == "cilium-config") | .data["'"$1"'"]' talos/manifests/cilium.ovh.yaml; }
  [[ "$(cm enable-l2-announcements)" != true ]] || bad+=("talos/manifests/cilium.ovh.yaml enables L2 announcements")
  [[ "$(cm gateway-api-hostnetwork-enabled)" == true ]] || bad+=("talos/manifests/cilium.ovh.yaml does not run the Gateway on the host network")
  if [[ "${#bad[@]}" -eq 0 ]]; then
    pass "ovh: no L2 announcement policy or pool, a Gateway with no static address, Cilium with host-network Gateway mode and no L2"
  else
    for k in "${bad[@]}"; do fail "ovh: ${k}"; done
  fi
}
ovh_checks "${o}.ok" "${o}" gitops/gateway/ovh/gateway.yaml talos/manifests/cilium.ovh.yaml

policy_tests gitops/policies/tests "${FLOOR_POLICY_TESTS}"
openbao_files_check() {
  if "${here}/../openbao-render.sh" --check -q; then pass "openbao: gitops/openbao/generated is what projects.yaml gives"; else fail "openbao: the generated files are not up to date (see above)"; fi
}
openbao_files_check
when_rendered "${t}.ok" velero velero_checks "${t}"
when_rendered "${t}.ok" secret-store secret_store_checks "${t}"
when_rendered "${t}.ok" openbao openbao_checks "${t}" gitops/openbao/*.yaml
when_rendered "${t}.ok" external-secrets external_secrets_checks "${t}"
when_rendered "${t}.ok" "rendered charts" render_checks "${t}" gitops/cilium-config/*.yaml gitops/coredns/*.yaml gitops/cnpg-extra/*.yaml gitops/barman-cloud-extra/*.yaml
# Every container of every shipped workload has a memory request or is on the allowlist (capacity/no-memory-request.tsv); the allowlist may not
# hold a line that matches nothing.
requests_check() {
  if "${here}/requests.sh" --strict "${t}" talos/manifests/cilium.yaml gitops/*/*.yaml; then pass "memory and CPU requests (every container, or the allowlists)"; else fail "memory and CPU requests (see above)"; fi
}
render_script_check() {
  if "${here}/render.sh" "${t}"; then pass "collector configs and StatefulSet retention"; else fail "collector configs and StatefulSet retention (see above)"; fi
}
when_rendered "${t}.ok" "memory and CPU requests (memory allowlist, CPU allowlist)" requests_check
when_rendered "${t}.ok" "collector configs and StatefulSet retention" render_script_check
summary
