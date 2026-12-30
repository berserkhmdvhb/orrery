#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016,SC2153 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# scripts/gitops.sh and gitops/: monitoring, logs and traces (Task 6c), cert-manager and the Gateway, and the down checks for their CRDs and webhooks.
# The fixture is tests/lib/gitops-fixture.bash.

load lib/stub-path
load lib/gitops-fixture

@test "monitoring syncs server-side" {
  a="${ROOT}/gitops/apps/templates/monitoring.yaml"
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true", "CreateNamespace=true"])' "${a}")" = true ]
  [ "$(yq '.spec.syncPolicy.managedNamespaceMetadata.labels["pod-security.kubernetes.io/enforce"]' "${a}")" = privileged ]
  [ "$(yq '.spec.destination.namespace' "${a}")" = monitoring ]
  [ "$(yq '.spec.sources[0] | .chart + " " + .repoURL' "${a}")" = "kube-prometheus-stack https://prometheus-community.github.io/helm-charts" ]
  [ "$(yq '.spec.sources[0] | .chart + " " + .targetRevision' "${a}")" = "kube-prometheus-stack 94.3.0" ]
}

@test "monitors waits for the CRDs: skips the dry run and retries" {
  a="${ROOT}/gitops/apps/templates/monitors.yaml"
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["SkipDryRunOnMissingResource=true"])' "${a}")" = true ]
  [ "$(yq '.spec.syncPolicy.retry.limit' "${a}")" = 10 ]
  [ "$(yq '.spec.source.path' "${a}")" = gitops/monitors ]
}

@test "the platform project allows the prometheus chart repository and the monitoring namespace" {
  out="$("${ROOT}/.tools/bin/helm" template root "${ROOT}/gitops/apps" --show-only templates/projects.yaml --set-string repoURL=x)"
  [ "$(yq 'select(.metadata.name == "platform") | .spec.sourceRepos | contains(["https://prometheus-community.github.io/helm-charts"])' <<< "${out}")" = true ]
  [ "$(yq 'select(.metadata.name == "platform") | .spec.destinations[].namespace | select(. == "monitoring")' <<< "${out}")" = monitoring ]
}

@test "monitoring's store comes from the chart secret-store 1.0.0: the last source, locked, its own values file" {
  a="${ROOT}/gitops/apps/templates/monitoring.yaml"
  [ "$(yq '.spec.sources[-1] | .repoURL + " " + .chart + " " + .targetRevision + " " + .helm.releaseName' "${a}")" = "ghcr.io/lodestar-platform/charts secret-store 1.0.0 secret-store" ]
  [ "$(yq '.spec.sources[-1].helm.valueFiles[0]' "${a}")" = '$values/gitops/values/monitoring-secret-store.yaml' ]
  [ "$(yq -o=json -I=0 '.' "${ROOT}/gitops/values/monitoring-secret-store.yaml")" = '{"kind":"openbao","openbao":{"path":"platform","role":"app-monitoring"}}' ]
  grep -qE '^oci://ghcr\.io/lodestar-platform/charts secret-store 1\.0\.0 [0-9a-f]{64}$' "${ROOT}/addons/charts.lock"
}

@test "etcd is scraped by a static job at the control plane IPs in nodes.json (Argo CD excludes Endpoints)" {
  v="${ROOT}/gitops/values/monitoring.yaml"
  cp_ips="$(python3 -I -c 'import json, sys; h = {x["name"]: x["ip"] for x in json.load(open(sys.argv[2]))}; print(json.dumps([h[k] + ":2381" for k, n in json.load(open(sys.argv[1])).items() if n["role"] == "controlplane"], separators=(",", ":")))' "${ROOT}/nodes.json" "${ROOT}/network/hosts.json")"
  [ "$(yq '.kubeEtcd.enabled' "${v}")" = false ]
  j='.prometheus.prometheusSpec.additionalScrapeConfigs[] | select(.job_name == "kube-etcd")'
  [ "$(yq -o json -I0 "${j} | .static_configs[0].targets" "${v}")" = "${cp_ips}" ]
  [ "$(yq "${j} | .scheme" "${v}")" = http ]
}

@test "prometheus may reach the longhorn managers' metrics port through longhorn's own network policies" {
  m="${ROOT}/gitops/monitors/longhorn-metrics-policy.yaml"
  [ "$(yq '.kind' "${m}")" = NetworkPolicy ]
  [ "$(yq '.metadata.namespace' "${m}")" = longhorn-system ]
  [ "$(yq '.spec.podSelector.matchLabels.app' "${m}")" = longhorn-manager ]
  [ "$(yq '.spec.ingress[0].from[0].namespaceSelector.matchLabels["kubernetes.io/metadata.name"]' "${m}")" = monitoring ]
  [ "$(yq '.spec.ingress[0].from[0].podSelector.matchLabels["app.kubernetes.io/name"]' "${m}")" = prometheus ]
  [ "$(yq '.spec.ingress[0].ports[0].port' "${m}")" = 9500 ]
}

@test "the control plane Services select the Talos static Pods and scrape over https" {
  v="${ROOT}/gitops/values/monitoring.yaml"
  [ "$(yq '.kubeControllerManager.service.selector["k8s-app"]' "${v}")" = kube-controller-manager ]
  [ "$(yq '.kubeScheduler.service.selector["k8s-app"]' "${v}")" = kube-scheduler ]
  [ "$(yq '.kubeControllerManager.service.port' "${v}")" = 10257 ]
  [ "$(yq '.kubeScheduler.service.port' "${v}")" = 10259 ]
  [ "$(yq '.kubeProxy.enabled' "${v}")" = false ]
}

@test "every monitoring component has memory requests and limits, and no CPU limit" {
  v="${ROOT}/gitops/values/monitoring.yaml"
  for p in .prometheus.prometheusSpec .alertmanager.alertmanagerSpec .grafana .prometheusOperator '.["kube-state-metrics"]' '.["prometheus-node-exporter"]'; do
    [ "$(yq "${p}.resources.limits.memory" "${v}")" != null ]
    [ "$(yq "${p}.resources.requests.memory" "${v}")" != null ]
    [ "$(yq "${p}.resources.limits.cpu" "${v}")" = null ]
  done
}

@test "prometheus keeps 2 days on a bounded 5Gi longhorn volume and picks up every monitor" {
  v="${ROOT}/gitops/values/monitoring.yaml"
  s=.prometheus.prometheusSpec
  [ "$(yq "${s}.retention" "${v}")" = 2d ]
  [ "$(yq "${s}.retentionSize" "${v}")" = 4GiB ]
  [ "$(yq "${s}.storageSpec.volumeClaimTemplate.spec.storageClassName" "${v}")" = longhorn ]
  [ "$(yq "${s}.storageSpec.volumeClaimTemplate.spec.resources.requests.storage" "${v}")" = 5Gi ]
  [ "$(yq "${s}.serviceMonitorSelectorNilUsesHelmValues" "${v}")" = false ]
  [ "$(yq "${s}.podMonitorSelectorNilUsesHelmValues" "${v}")" = false ]
  [ "$(yq '.grafana.admin.existingSecret' "${v}")" = grafana-admin ]
}

@test "up refuses a grafana password file with mode 644" {
  chmod 644 "${ORRERY_GRAFANA_PASSWORD_FILE}"
  run "${GITOPS}" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"${ORRERY_GRAFANA_PASSWORD_FILE}"* ]]
  [[ "${output}" == *600* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "up makes no grafana password file and no Secret of its own: openbao.sh seed does, only when OpenBao needs a new one" {
  rm "${ORRERY_GRAFANA_PASSWORD_FILE}"
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [ ! -e "${ORRERY_GRAFANA_PASSWORD_FILE}" ]
  run ! grep -q 'name: grafana-admin' "${BATS_TEST_TMPDIR}/stdin"
}

@test "argocd polls git every 60 seconds" {
  [ "$(yq '.configs.cm."timeout.reconciliation"' "${ROOT}/gitops/values/argocd.yaml")" = 60s ]
}

@test "longhorn declares argo cd's pre-delete finalizers" {
  [ "$(yq '.metadata.finalizers | join(" ")' "${ROOT}/gitops/apps/templates/longhorn.yaml")" = "resources-finalizer.argocd.argoproj.io pre-delete-finalizer.argocd.argoproj.io pre-delete-finalizer.argocd.argoproj.io/cleanup" ]
}

@test "down refuses when longhorn's pre-delete finalizer is missing, before deleting anything" {
  STUB_LH_NO_PREDELETE=1 run "${GITOPS}" down
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"not armed"* ]]
  [[ "${output}" == *"troubleshooting"* ]]
  [[ "$(calls)" != *"delete "* ]]
}

@test "down proceeds when longhorn's pre-delete finalizer is present" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  calls | grep 'delete application root'
}

@test "down proceeds when longhorn is not installed" {
  STUB_NO_LONGHORN=1 run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  calls | grep 'delete application root'
}

@test "down bounds the namespace delete and, on a timeout, prints the diagnostics and dies" {
  STUB_NS_TIMEOUT=1 run "${GITOPS}" down
  [ "${status}" -ne 0 ]
  calls | grep -- 'delete namespace longhorn-system --ignore-not-found --timeout=1s'
  [[ "${output}" == *"NamespaceDeletionContentFailure"* ]]
  [[ "${output}" == *"troubleshooting"* ]]
  [[ "$(calls)" != *"delete customresourcedefinition"* ]]
}

@test "down deletes the CRDs of longhorn.io and monitoring.coreos.com only, after the namespaces" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  ns=$(calls | grep -n 'delete namespace longhorn-system' | head -1 | cut -d: -f1)
  crd=$(calls | grep -n 'delete customresourcedefinition' | head -1 | cut -d: -f1)
  [ -n "${ns}" ] && [ -n "${crd}" ] && [ "${ns}" -lt "${crd}" ]
  line="$(calls | grep 'delete customresourcedefinition')"
  [[ "${line}" == *volumes.longhorn.io* && "${line}" == *nodes.longhorn.io* ]]
  [[ "${line}" == *prometheuses.monitoring.coreos.com* && "${line}" == *servicemonitors.monitoring.coreos.com* ]]
  [[ "${line}" != *argoproj.io* ]]
}

@test "down ends with a check that no CRD of the owned groups remains" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ no CRD of longhorn.io, monitoring.coreos.com, cert-manager.io, acme.cert-manager.io, kyverno.io, policies.kyverno.io, reports.kyverno.io, wgpolicyk8s.io, postgresql.cnpg.io, barmancloud.cnpg.io, velero.io, external-secrets.io, generators.external-secrets.io or argoproj.io remains"* ]]
}

@test "down fails, naming what is left, when a CRD of an owned group remains" {
  STUB_CRD_REMAIN=1 run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*volumes.longhorn.io* ]]
  [[ "${output}" == *prometheuses.monitoring.coreos.com* ]]
}

@test "down never says no CRD remains when the final listing fails" {
  STUB_CRD_FINAL_FAILS=1 run "${GITOPS}" down
  [ "${status}" -ne 0 ]
  [[ "${output}" != *"✓ no CRD"* ]]
  [[ "${output}" == *"✗"* || "${output}" == *"cannot list"* ]]
}

@test "the final check names every group it checked, Argo CD's own included" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ no CRD of longhorn.io, monitoring.coreos.com, cert-manager.io, acme.cert-manager.io, kyverno.io, policies.kyverno.io, reports.kyverno.io, wgpolicyk8s.io, postgresql.cnpg.io, barmancloud.cnpg.io, velero.io, external-secrets.io, generators.external-secrets.io or argoproj.io remains"* ]]
  STUB_CRD_REMAIN=1 run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *applications.argoproj.io* ]]
}

@test "argocd-cm restores the health check of the Application kind (Argo CD docs, health.md: Argocd App)" {
  lua="$(yq '.configs.cm["resource.customizations.health.argoproj.io_Application"]' "${ROOT}/gitops/values/argocd.yaml")"
  [[ "${lua}" == *"hs.status = obj.status.health.status"* ]]
  [[ "${lua}" == *"return hs"* ]]
}

@test "every Application has an explicit sync wave, and each is the wave its dependencies need" {
  declare -A want=([longhorn]=-1 [argocd]=0 [cilium-config]=0 [coredns]=-2 [monitoring]=0 [external-secrets]=0 [loki]=0 [tempo]=0 [otel-agent]=0 [otel-cluster]=0 [monitors]=1 [cert-manager]=0 [gateway]=0 [kyverno]=0 [policies]=1 [cnpg]=0 [barman-cloud]=1 [app-db]=2 [velero]=1 [app]=3 [openbao]=0 [deletion-guard]=0)
  n=0
  for f in "${ROOT}"/gitops/apps/templates/*.yaml; do
    [ "$(yq '.kind' "${f}" | head -1)" = Application ] || continue
    name="$(yq '.metadata.name' "${f}")"
    wave="$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${f}")"
    [ "${wave}" != null ] || { echo "${name} has no sync wave"; return 1; }
    [ "${wave}" = "${want[${name}]:-unlisted}" ] || { echo "${name}: wave ${wave}, expected ${want[${name}]:-unlisted}"; return 1; }
    n=$((n + 1))
  done
  [ "${n}" -eq "${#want[@]}" ]
}

@test "up waits for the API server and fails with a clear message after the timeout" {
  STUB_API_DOWN=1 run "${GITOPS}" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"API server"* ]]
  [[ "$(calls)" != *"apply"* ]]
}

@test "every configurable longhorn container has a memory request" {
  v="${ROOT}/gitops/values/longhorn.yaml"
  [ "$(yq '.longhornManager.resources.requests.memory' "${v}")" != null ]
  [ "$(yq '.longhornManager.resources.limits.memory' "${v}")" = null ]
  [ "$(yq '.longhornGlobalManager.resources.requests.memory' "${v}")" != null ]
  j="$(yq '.defaultSettings.systemManagedCSIComponentsResourceLimits' "${v}")"
  for c in csi-attacher csi-provisioner csi-resizer csi-snapshotter longhorn-csi-plugin node-driver-registrar longhorn-liveness-probe; do
    [ "$(yq -p json ".\"${c}\".requests.memory" <<< "${j}")" != null ]
    [ "$(yq -p json ".\"${c}\".limits.memory" <<< "${j}")" != null ]
  done
}

@test "down refuses before patching anything when the uninstall hook is not armed" {
  STUB_LH_NO_PREDELETE=1 run "${GITOPS}" down
  [ "${status}" -ne 0 ]
  [[ "$(calls)" != *"patch"* ]]
  [[ "$(calls)" != *"delete "* ]]
}

@test "down dies when it cannot list the CRDs for the cleanup" {
  STUB_CRD_LIST_FAILS=1 run "${GITOPS}" down
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"may remain"* ]]
}

@test "longhorn is the lowest sync wave of root's children after coredns" {
  lh="$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${ROOT}/gitops/apps/templates/longhorn.yaml")"
  [ "${lh}" = -1 ]
  for f in "${ROOT}"/gitops/apps/templates/*.yaml; do
    [ "$(yq 'select(.kind == "Application") | .metadata.name' "${f}")" ] || continue
    [ "$(basename "${f}")" = longhorn.yaml ] && continue
    [ "$(basename "${f}")" = coredns.yaml ] && continue
    w="$(yq 'select(.kind == "Application") | .metadata.annotations["argocd.argoproj.io/sync-wave"] // "0"' "${f}")"
    [ "${w}" -gt "${lh}" ]
  done
}

@test "coredns has the lowest sync wave of root's children, so it is deleted last (Argo CD needs DNS to reach its repo-server)" {
  cd_w="$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${ROOT}/gitops/apps/templates/coredns.yaml")"
  n=0
  for f in "${ROOT}"/gitops/apps/templates/*.yaml; do
    [ "$(yq 'select(.kind == "Application") | .metadata.name' "${f}")" ] || continue
    [ "$(basename "${f}")" = coredns.yaml ] && continue
    w="$(yq 'select(.kind == "Application") | .metadata.annotations["argocd.argoproj.io/sync-wave"] // "0"' "${f}")"
    [ "${cd_w}" -lt "${w}" ] || { echo "coredns wave ${cd_w} is not below $(basename "${f}") wave ${w}"; return 1; }
    n=$((n + 1))
  done
  [ "${n}" -gt 0 ]
}

@test "prometheus deletes its PVC with the StatefulSet" {
  s=.prometheus.prometheusSpec.persistentVolumeClaimRetentionPolicy
  [ "$(yq "${s}.whenDeleted" "${ROOT}/gitops/values/monitoring.yaml")" = Delete ]
  [ "$(yq "${s}.whenScaled" "${ROOT}/gitops/values/monitoring.yaml")" = Retain ]
}

@test "down dies with the diagnostics when a longhorn PV remains after root is gone, before any namespace delete" {
  STUB_PV_LEFT=$'pvc-1 claim=monitoring/prom-0 phase=Released finalizers=["external-attacher/driver.longhorn.io"]\n' run "${GITOPS}" down
  [ "${status}" -ne 0 ]
  [[ "${output}" == *pvc-1* ]]
  [[ "${output}" == *monitoring/prom-0* ]]
  [[ "${output}" == *Released* ]]
  [[ "${output}" == *external-attacher* ]]
  [[ "${output}" == *"troubleshooting"* ]]
  [[ "$(calls)" == *"delete application root"* ]]
  [[ "$(calls)" != *"delete namespace"* ]]
}

@test "down goes on when no longhorn PV remains" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  calls | grep 'get pv '
  calls | grep 'delete namespace monitoring'
}

@test "down finds a leftover PV of class longhorn-static by its CSI driver" {
  STUB_PV_LEFT=$'pvc-2 claim=default/static phase=Released finalizers=[]\n' run "${GITOPS}" down
  [ "${status}" -ne 0 ]
  [[ "${output}" == *pvc-2* ]]
  [[ "$(calls)" != *"delete namespace"* ]]
}

@test "the operator's admission webhook hooks are off (Argo CD loses the hook Job it deletes on success)" {
  [ "$(yq '.prometheusOperator.admissionWebhooks.enabled' "${ROOT}/gitops/values/monitoring.yaml")" = false ]
  # The chart refuses to render with TLS on and nothing to make the certificate.
  [ "$(yq '.prometheusOperator.tls.enabled' "${ROOT}/gitops/values/monitoring.yaml")" = false ]
}

@test "grafana's memory limit survives its start-up" {
  l="$(yq '.grafana.resources.limits.memory' "${ROOT}/gitops/values/monitoring.yaml")"
  [ "${l%Mi}" -ge 512 ]
}

# --- Task 6c: logs and traces (the OpenTelemetry Collector, Loki and Tempo) ---

@test "loki has no caches, gateway or canary" {
  v="${ROOT}/gitops/values/loki.yaml"
  [ "$(yq '.deploymentMode' "${v}")" = Monolithic ]
  for k in .gateway .chunksCache .resultsCache .lokiCanary .test; do
    [ "$(yq "${k}.enabled" "${v}")" = false ]
  done
  # The rules sidecar (a ClusterRole that reads every Secret and ConfigMap) is off too.
  [ "$(yq '.singleBinary.sidecar' "${v}")" = false ]
  [ "$(yq '.sidecar.rules.enabled' "${v}")" = false ]
  [ "$(yq '.rbac.namespaced' "${v}")" = true ]
  [ "$(yq '.singleBinary.podDisruptionBudget.enabled' "${v}")" = false ]
}

@test "loki keeps 48 hours on a 5Gi longhorn volume, one tenant, schema v13 with tsdb" {
  v="${ROOT}/gitops/values/loki.yaml"
  [ "$(yq '.loki.auth_enabled' "${v}")" = false ]
  [ "$(yq '.loki.limits_config.retention_period' "${v}")" = 48h ]
  [ "$(yq '.loki.compactor.retention_enabled' "${v}")" = true ]
  [ "$(yq '.loki.schemaConfig.configs[0].schema' "${v}")" = v13 ]
  [ "$(yq '.loki.schemaConfig.configs[0].store' "${v}")" = tsdb ]
  [ "$(yq '.loki.storage.type' "${v}")" = filesystem ]
  [ "$(yq '.singleBinary.replicas' "${v}")" = 1 ]
  [ "$(yq '.singleBinary.persistence.size' "${v}")" = 5Gi ]
  [ "$(yq '.singleBinary.persistence.storageClass' "${v}")" = longhorn ]
}

@test "tempo keeps 48 hours on a 5Gi longhorn volume, with OTLP gRPC in" {
  v="${ROOT}/gitops/values/tempo.yaml"
  [ "$(yq '.tempo.retention' "${v}")" = 48h ]
  [ "$(yq '.persistence.enabled' "${v}")" = true ]
  [ "$(yq '.persistence.size' "${v}")" = 5Gi ]
  [ "$(yq '.persistence.storageClassName' "${v}")" = longhorn ]
  # the chart's own OTLP gRPC receiver (0.0.0.0:4317) is not overridden, and the agents export to it (next test but one)
  [ "$(yq '.tempo.receivers.otlp.protocols.grpc' "${v}")" = null ]
}

@test "every observability container has a memory request and limit, and no CPU limit" {
  d="${ROOT}/gitops/values"
  for p in "otel-agent.yaml .resources" "otel-cluster.yaml .resources" "loki.yaml .singleBinary.resources" "tempo.yaml .tempo.resources"; do
    # shellcheck disable=SC2086 # the word is "file path": two arguments
    set -- ${p}
    [ "$(yq "$2.requests.memory" "${d}/$1")" != null ]
    [ "$(yq "$2.limits.memory" "${d}/$1")" != null ]
    [ "$(yq "$2.limits.cpu" "${d}/$1")" = null ]
  done
  # No other container in these charts: loki's rules sidecar and tempo-query are off.
  [ "$(yq '.singleBinary.sidecar' "${d}/loki.yaml")" = false ]
  [ "$(yq '.tempoQuery.enabled' "${d}/tempo.yaml")" = false ]
}

@test "the events receiver runs in exactly one replica, and the agent has none" {
  c="${ROOT}/gitops/values/otel-cluster.yaml"
  a="${ROOT}/gitops/values/otel-agent.yaml"
  [ "$(yq '.mode' "${c}")" = deployment ]
  [ "$(yq '.replicaCount' "${c}")" = 1 ]
  [ "$(yq '.autoscaling.enabled' "${c}")" = false ]
  [ "$(yq '.config.receivers.k8s_objects.objects[0].name' "${c}")" = events ]
  [ "$(yq '.config.receivers.k8s_objects.objects[0].mode' "${c}")" = watch ]
  [ "$(yq '.mode' "${a}")" = daemonset ]
  [[ "$(yq '.config.receivers | keys | join(" ")' "${a}")" != *k8s_objects* ]]
  [ "$(yq '.config.receivers | has("k8s_objects") or has("k8sobjects")' "${a}")" = false ]
}

@test "the cluster collector's RBAC is get, list and watch on events only (nothing there needs pods)" {
  c="${ROOT}/gitops/values/otel-cluster.yaml"
  [ "$(yq '.clusterRole.create' "${c}")" = true ]
  [ "$(yq '[.clusterRole.rules[].verbs[]] | unique | join(",")' "${c}")" = "get,list,watch" ]
  [ "$(yq '[.clusterRole.rules[].resources[]] | unique | join(",")' "${c}")" = "events" ]
  # no preset adds rules of its own
  [ "$(yq '.presets' "${c}")" = null ]
}

@test "the agent's RBAC is get, list and watch on pods only" {
  a="${ROOT}/gitops/values/otel-agent.yaml"
  [ "$(yq '.clusterRole.create' "${a}")" = true ]
  [ "$(yq '[.clusterRole.rules[].verbs[]] | unique | join(",")' "${a}")" = "get,list,watch" ]
  [ "$(yq '[.clusterRole.rules[].resources[]] | unique | join(",")' "${a}")" = "pods" ]
}

@test "the agent is read-only: no capabilities, read-only root and /var/log/pods, no privilege escalation" {
  a="${ROOT}/gitops/values/otel-agent.yaml"
  [ "$(yq '.securityContext.readOnlyRootFilesystem' "${a}")" = true ]
  [ "$(yq '.securityContext.allowPrivilegeEscalation' "${a}")" = false ]
  [ "$(yq '.securityContext.capabilities.drop | join(",")' "${a}")" = ALL ]
  [ "$(yq '.securityContext.capabilities.add' "${a}")" = null ]
  [ "$(yq '.securityContext.privileged' "${a}")" = null ]
  # two host paths: /var/log/pods read-only, and the checkpoint directory (the only writable mount)
  [ "$(yq '.extraVolumes | length' "${a}")" = 2 ]
  [ "$(yq '.extraVolumes[] | select(.name == "varlogpods") | .hostPath.path' "${a}")" = /var/log/pods ]
  [ "$(yq '.extraVolumeMounts[] | select(.mountPath == "/var/log/pods") | .readOnly' "${a}")" = true ]
  [ "$(yq '.extraVolumeMounts | map(select(.readOnly != true)) | length' "${a}")" = 1 ]
  [ "$(yq '.extraVolumeMounts[] | select(.readOnly != true) | .mountPath' "${a}")" = /var/lib/otel-agent ]
  [ "$(yq '.presets' "${a}")" = null ]
}

@test "the agent listens for Talos on 127.0.0.1 only, at the ports the Talos patches send to" {
  a="${ROOT}/gitops/values/otel-agent.yaml"
  l="${ROOT}/talos/patches/logging.yaml"
  [ "$(yq '.hostNetwork' "${a}")" = true ]
  [ "$(yq '.dnsPolicy' "${a}")" = ClusterFirstWithHostNet ]
  svc="$(yq '.config.receivers["tcp_log/talos_service"].listen_address' "${a}")"
  krn="$(yq '.config.receivers["tcp_log/talos_kernel"].listen_address' "${a}")"
  [[ "${svc}" == 127.0.0.1:* && "${krn}" == 127.0.0.1:* && "${svc}" != "${krn}" ]]
  [ "$(yq 'select(.machine) | .machine.logging.destinations[0].endpoint' "${l}")" = "tcp://${svc}/" ]
  [ "$(yq 'select(.machine) | .machine.logging.destinations[0].format' "${l}")" = json_lines ]
  [ "$(yq 'select(.kind == "KmsgLogConfig") | .url' "${l}")" = "tcp://${krn}/" ]
  # the OTLP receivers are on the node IP, from the downward API
  [ "$(yq '.extraEnvs[] | select(.name == "HOST_IP") | .valueFrom.fieldRef.fieldPath' "${a}")" = status.hostIP ]
  [ "$(yq '.config.receivers.otlp.protocols.grpc.endpoint' "${a}")" = '${env:HOST_IP}:4317' ]
  [ "$(yq '.config.receivers.otlp.protocols.http.endpoint' "${a}")" = '${env:HOST_IP}:4318' ]
}

@test "loki and tempo delete their PVCs with their StatefulSets" {
  [ "$(yq '.singleBinary.persistence.enableStatefulSetAutoDeletePVC' "${ROOT}/gitops/values/loki.yaml")" = true ]
  [ "$(yq '.singleBinary.persistence.whenDeleted' "${ROOT}/gitops/values/loki.yaml")" = Delete ]
  [ "$(yq '.persistence.enableStatefulSetAutoDeletePVC' "${ROOT}/gitops/values/tempo.yaml")" = true ]
}

@test "grafana links trace ids to tempo and traces to loki" {
  v="${ROOT}/gitops/values/monitoring.yaml"
  l='.grafana.additionalDataSources[] | select(.name == "Loki")'
  t='.grafana.additionalDataSources[] | select(.name == "Tempo")'
  [ "$(yq "${l} | .type" "${v}")" = loki ]
  [ "$(yq "${t} | .type" "${v}")" = tempo ]
  [ "$(yq "${l} | .url" "${v}")" = http://loki.monitoring.svc:3100 ]
  [ "$(yq "${t} | .url" "${v}")" = http://tempo.monitoring.svc:3200 ]
  lu="$(yq "${l} | .uid" "${v}")"
  tu="$(yq "${t} | .uid" "${v}")"
  [ "${lu}" != null ] && [ "${tu}" != null ] && [ "${lu}" != "${tu}" ]
  [ "$(yq "${l} | .jsonData.derivedFields[0].datasourceUid" "${v}")" = "${tu}" ]
  [ "$(yq "${l} | .jsonData.derivedFields[0].name" "${v}")" = trace_id ]
  [ "$(yq "${t} | .jsonData.tracesToLogsV2.datasourceUid" "${v}")" = "${lu}" ]
  # Grafana expands $VAR in provisioning files: a literal ${__value.raw} must be written $${__value.raw}
  [ "$(yq "${l} | .jsonData.derivedFields[0].url" "${v}")" = '$${__value.raw}' ]
}

@test "the platform project allows the opentelemetry and grafana-community chart repositories" {
  out="$("${ROOT}/.tools/bin/helm" template root "${ROOT}/gitops/apps" --show-only templates/projects.yaml --set-string repoURL=x)"
  [ "$(yq 'select(.metadata.name == "platform") | .spec.sourceRepos | contains(["https://open-telemetry.github.io/opentelemetry-helm-charts", "https://grafana-community.github.io/helm-charts"])' <<< "${out}")" = true ]
}

@test "the four observability Applications are multi-source, in monitoring, after longhorn's wave" {
  for n in otel-agent otel-cluster loki tempo; do
    a="${ROOT}/gitops/apps/templates/${n}.yaml"
    [ "$(yq '.metadata.name' "${a}")" = "${n}" ]
    [ "$(yq '.spec.destination.namespace' "${a}")" = monitoring ]
    [ "$(yq '.spec.sources[] | select(.ref == "values") | .ref' "${a}")" = values ]
    [ "$(yq '.spec.sources[] | select(.chart) | .helm.valueFiles[0]' "${a}")" = "\$values/gitops/values/${n}.yaml" ]
    [ "$(yq '.spec.sources[] | select(.chart) | .helm.releaseName' "${a}")" = "${n}" ]
    [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true"])' "${a}")" = true ]
    [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"] // "0"' "${a}")" -gt -1 ]
  done
  [ "$(yq '.spec.sources[] | select(.chart) | .chart + " " + .targetRevision' "${ROOT}/gitops/apps/templates/loki.yaml")" = "loki 21.6.4" ]
  [ "$(yq '.spec.sources[] | select(.chart) | .chart + " " + .targetRevision' "${ROOT}/gitops/apps/templates/tempo.yaml")" = "tempo 3.2.1" ]
  [ "$(yq '.spec.sources[] | select(.chart) | .chart + " " + .targetRevision' "${ROOT}/gitops/apps/templates/otel-agent.yaml")" = "opentelemetry-collector 0.184.1" ]
  [ "$(yq '.spec.sources[] | select(.chart) | .chart + " " + .targetRevision' "${ROOT}/gitops/apps/templates/otel-cluster.yaml")" = "opentelemetry-collector 0.184.1" ]
}

@test "the collectors send logs to loki's OTLP endpoint and spans to tempo, and the log alerts exist" {
  a="${ROOT}/gitops/values/otel-agent.yaml"
  c="${ROOT}/gitops/values/otel-cluster.yaml"
  [ "$(yq '.config.exporters.otlp_http.endpoint' "${a}")" = http://loki.monitoring.svc:3100/otlp ]
  [ "$(yq '.config.exporters.otlp_http.endpoint' "${c}")" = http://loki.monitoring.svc:3100/otlp ]
  [ "$(yq '.config.exporters.otlp_grpc.endpoint' "${a}")" = tempo.monitoring.svc:4317 ]
  [ "$(yq '.config.service.pipelines.metrics' "${a}")" = null ]
  r="${ROOT}/gitops/monitors/observability-rules.yaml"
  [ "$(yq '[select(.kind == "PrometheusRule") | .spec.groups[].rules[].alert] | sort | join(",")' "${r}")" = "LogExportFailing,LogPipelineSilent" ]
}

@test "the agent keeps its log offsets across restarts: file_storage on a hostPath, used by file_log from the beginning" {
  a="${ROOT}/gitops/values/otel-agent.yaml"
  [ "$(yq '.config.extensions.file_storage.directory' "${a}")" = /var/lib/otel-agent ]
  [ "$(yq '.config.service.extensions | contains(["file_storage", "health_check"])' "${a}")" = true ]
  [ "$(yq '.config.receivers.file_log.storage' "${a}")" = file_storage ]
  [ "$(yq '.config.receivers.file_log.start_at' "${a}")" = beginning ]
  [ "$(yq '.extraVolumes[] | select(.hostPath.path == "/var/lib/otel-agent") | .hostPath.type' "${a}")" = DirectoryOrCreate ]
}

@test "prometheus loads our PrometheusRules too (no Helm release label on them)" {
  [ "$(yq '.prometheus.prometheusSpec.ruleSelectorNilUsesHelmValues' "${ROOT}/gitops/values/monitoring.yaml")" = false ]
}

@test "argo cd's application controller survives the first sync of every add-on: limit of at least 1Gi" {
  l="$(yq '.controller.resources.limits.memory' "${ROOT}/gitops/values/argocd.yaml")"
  # in MiB: 1Gi was the floor; the limit is now 1528Mi (reboot test G2: a working set of 1015Mi under DNS retries)
  if [[ "${l}" == *Gi ]]; then l=$((${l%Gi} * 1024)); else l="${l%Mi}"; fi
  [ "${l}" -ge 1024 ]
}

@test "the agent's memory fits its measured working set (up to 223Mi with file cache)" {
  a="${ROOT}/gitops/values/otel-agent.yaml"
  r="$(yq '.resources.requests.memory' "${a}")"; l="$(yq '.resources.limits.memory' "${a}")"
  [ "${r%Mi}" -ge 240 ]
  [ "${l%Mi}" -ge 448 ]
}

@test "cert-manager is wave 0 from the jetstack OCI chart, with the restricted namespace labels, and the gateway is wave 0, with OpenBao" {
  a="${ROOT}/gitops/apps/templates/cert-manager.yaml"
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${a}")" = 0 ]
  [ "$(yq '.spec.sources[] | select(.chart) | .chart + " " + .repoURL + " " + .targetRevision' "${a}")" = "cert-manager quay.io/jetstack/charts v1.21.3" ]
  [ "$(yq '.spec.destination.namespace' "${a}")" = cert-manager ]
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true", "CreateNamespace=true"])' "${a}")" = true ]
  [ "$(yq '.spec.syncPolicy.managedNamespaceMetadata.labels["pod-security.kubernetes.io/enforce"]' "${a}")" = restricted ]
  g="${ROOT}/gitops/apps/templates/gateway.yaml"
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${g}")" = 0 ]
  [ "$(yq '.spec.source.path' "${g}")" = 'gitops/gateway{{ if eq .Values.env "ovh" }}/ovh{{ end }}' ]
}

@test "cert-manager: CRDs from the chart, no startup check Job, one replica each, a ServiceMonitor, memory requests and limits and no CPU limit" {
  v="${ROOT}/gitops/values/cert-manager.yaml"
  [ "$(yq '.crds.enabled' "${v}")" = true ]
  [ "$(yq '.startupapicheck.enabled' "${v}")" = false ]
  [ "$(yq '.replicaCount' "${v}")" = 1 ]
  [ "$(yq '.webhook.replicaCount' "${v}")" = 1 ]
  [ "$(yq '.cainjector.replicaCount' "${v}")" = 1 ]
  [ "$(yq '.prometheus.servicemonitor.enabled' "${v}")" = true ]
  for c in .resources .webhook.resources .cainjector.resources; do
    [ "$(yq "${c}.requests.memory" "${v}")" != null ]
    [ "$(yq "${c}.limits.memory" "${v}")" != null ]
    [ "$(yq "${c}.limits.cpu" "${v}")" = null ]
  done
}

@test "the platform project allows the jetstack chart and the cert-manager and gateway-system namespaces" {
  out="$("${ROOT}/.tools/bin/helm" template root "${ROOT}/gitops/apps" --show-only templates/projects.yaml --set-string repoURL=x)"
  [ "$(yq 'select(.metadata.name == "platform") | .spec.sourceRepos | contains(["quay.io/jetstack/charts"])' <<< "${out}")" = true ]
  [ "$(yq 'select(.metadata.name == "platform") | .spec.destinations[].namespace | select(. == "cert-manager")' <<< "${out}")" = cert-manager ]
  [ "$(yq 'select(.metadata.name == "platform") | .spec.destinations[].namespace | select(. == "gateway-system")' <<< "${out}")" = gateway-system ]
}

@test "the Gateway: class cilium, 10.231.0.210, an https listener with a certificate and an http listener" {
  f="${ROOT}/gitops/gateway/gateway.yaml"
  [ "$(yq 'select(.kind == "Gateway") | .metadata.namespace + "/" + .metadata.name' "${f}")" = gateway-system/orrery-gateway ]
  [ "$(yq 'select(.kind == "Gateway") | .spec.gatewayClassName' "${f}")" = cilium ]
  [ "$(yq 'select(.kind == "Gateway") | .spec.addresses[0].type + " " + .spec.addresses[0].value' "${f}")" = "IPAddress 10.231.0.210" ]
  [ "$(yq 'select(.kind == "Gateway") | .spec.listeners[] | select(.name == "https") | .port' "${f}")" = 443 ]
  [ "$(yq 'select(.kind == "Gateway") | .spec.listeners[] | select(.name == "https") | .hostname' "${f}")" = '*.orrery.test' ]
  [ "$(yq 'select(.kind == "Gateway") | .spec.listeners[] | select(.name == "https") | .tls.mode' "${f}")" = Terminate ]
  [ "$(yq 'select(.kind == "Gateway") | .spec.listeners[] | select(.name == "https") | .tls.certificateRefs[0].name' "${f}")" = orrery-gateway-tls ]
  [ "$(yq 'select(.kind == "Gateway") | .spec.listeners[] | select(.name == "http") | .port' "${f}")" = 80 ]
  [ "$(yq 'select(.kind == "Gateway") | .spec.listeners[] | select(.name == "http") | .hostname' "${f}")" = '*.orrery.test' ]
}

@test "the Gateway accepts routes only from the app and gateway-system namespaces" {
  f="${ROOT}/gitops/gateway/gateway.yaml"
  for l in https http; do
    [ "$(yq "select(.kind == \"Gateway\") | .spec.listeners[] | select(.name == \"${l}\") | .allowedRoutes.namespaces.from" "${f}")" = Selector ]
    [ "$(yq "select(.kind == \"Gateway\") | .spec.listeners[] | select(.name == \"${l}\") | .allowedRoutes.namespaces.selector.matchExpressions[0].key" "${f}")" = kubernetes.io/metadata.name ]
    [ "$(yq "select(.kind == \"Gateway\") | .spec.listeners[] | select(.name == \"${l}\") | .allowedRoutes.namespaces.selector.matchExpressions[0].values | join(\",\")" "${f}")" = app,gateway-system ]
  done
}

@test "the http listener redirects everything to https with a 301" {
  f="${ROOT}/gitops/gateway/gateway.yaml"
  [ "$(yq 'select(.kind == "HTTPRoute") | .metadata.name + " " + .metadata.namespace' "${f}")" = "https-redirect gateway-system" ]
  [ "$(yq 'select(.kind == "HTTPRoute") | .spec.parentRefs[0].name + " " + .spec.parentRefs[0].sectionName' "${f}")" = "orrery-gateway http" ]
  [ "$(yq 'select(.kind == "HTTPRoute") | .spec.rules[0].filters[0].requestRedirect.scheme' "${f}")" = https ]
  [ "$(yq 'select(.kind == "HTTPRoute") | .spec.rules[0].filters[0].requestRedirect.statusCode' "${f}")" = 301 ]
}

@test "the lab CA: a self-signed issuer signs a 10-year ECDSA CA in cert-manager" {
  f="${ROOT}/gitops/gateway/ca.yaml"
  [ "$(yq 'select(.kind == "ClusterIssuer" and .metadata.name == "orrery-selfsigned") | .spec | has("selfSigned")' "${f}")" = true ]
  c='select(.kind == "Certificate" and .metadata.name == "orrery-ca")'
  [ "$(yq "${c} | .metadata.namespace + \" \" + .spec.secretName + \" \" + .spec.isCA" "${f}")" = "cert-manager orrery-ca true" ]
  [ "$(yq "${c} | .spec.privateKey.algorithm + \" \" + .spec.privateKey.size" "${f}")" = "ECDSA 256" ]
  [ "$(yq "${c} | .spec.duration" "${f}")" = 87600h ]
  [ "$(yq "${c} | .spec.issuerRef.name" "${f}")" = orrery-selfsigned ]
}

@test "the issuer orrery-ca signs through OpenBao: one path, a short token of one ServiceAccount, no stored secret, OpenBao's CA checked" {
  for f in "${ROOT}/gitops/gateway/ca.yaml" "${ROOT}/gitops/gateway/ovh/ca.yaml"; do
    [ "$(yq 'select(.kind == "ClusterIssuer" and .metadata.name == "orrery-ca") | .spec | to_json(0)' "${f}")" = \
      '{"vault":{"server":"https://openbao-active.openbao.svc:8200","path":"pki/sign/orrery-gateway","caBundleSecretRef":{"name":"orrery-ca","key":"tls.crt"},"auth":{"kubernetes":{"mountPath":"/v1/auth/kubernetes","role":"issuer-cert-manager","serviceAccountRef":{"name":"openbao-issuer"}}}}}' ]
  done
  # the name it calls is in OpenBao's certificate
  yq '.spec.dnsNames[]' "${ROOT}/gitops/openbao/certificate.yaml" | grep -qx openbao-active.openbao.svc
  # the path, the role and the ServiceAccount are the ones openbao-ca.sh writes
  grep -q 'ROLE=orrery-gateway POLICY=issuer-cert-manager' "${ROOT}/scripts/openbao-ca.sh"
  grep -qF 'bound_service_account_names: ["openbao-issuer"], bound_service_account_namespaces: ["cert-manager"]' "${ROOT}/scripts/openbao-ca.sh"
}

@test "OpenBao lets cert-manager's controller in on 8200, and no other Pod of its namespace" {
  got="$(yq 'select(.kind == "NetworkPolicy") | .spec.ingress[] | select(.from[].namespaceSelector.matchLabels["kubernetes.io/metadata.name"] == "cert-manager") |
    ([.from[] | select(.namespaceSelector.matchLabels["kubernetes.io/metadata.name"] == "cert-manager") | .podSelector.matchLabels] | to_json(0)) + " " + (.ports | to_json(0))' "${ROOT}/gitops/openbao/network-policy.yaml")"
  [ "${got}" = '[{"app.kubernetes.io/name":"cert-manager"}] [{"protocol":"TCP","port":8200}]' ]
}

@test "the Gateway's certificate: *.orrery.test and orrery.test from orrery-ca, 90 days, renewed 30 days before expiry" {
  f="${ROOT}/gitops/gateway/gateway.yaml"
  c='select(.kind == "Certificate" and .metadata.name == "orrery-gateway-tls")'
  [ "$(yq "${c} | .metadata.namespace + \" \" + .spec.secretName" "${f}")" = "gateway-system orrery-gateway-tls" ]
  [ "$(yq "${c} | .spec.dnsNames | join(\",\")" "${f}")" = '*.orrery.test,orrery.test' ]
  [ "$(yq "${c} | .spec.issuerRef.kind + \" \" + .spec.issuerRef.name" "${f}")" = "ClusterIssuer orrery-ca" ]
  [ "$(yq "${c} | .spec.duration + \" \" + .spec.renewBefore" "${f}")" = "2160h 720h" ]
}

@test "the certificate and its issuers are created in order: the CA before its issuer, both before the Gateway's certificate" {
  w() { yq "select(.kind == \"$1\" and .metadata.name == \"$2\") | .metadata.annotations[\"argocd.argoproj.io/sync-wave\"]" "${ROOT}/gitops/gateway/$3.yaml"; }
  [ "$(w ClusterIssuer orrery-selfsigned ca)" -lt "$(w Certificate orrery-ca ca)" ]
  [ "$(w Certificate orrery-ca ca)" -lt "$(w ClusterIssuer orrery-ca ca)" ]
  [ "$(w ClusterIssuer orrery-ca ca)" -lt "$(w Certificate orrery-gateway-tls gateway)" ]
  [ "$(w Namespace gateway-system gateway)" -lt "$(w Certificate orrery-gateway-tls gateway)" ]
}

@test "down removes the cert-manager and gateway-system namespaces and sweeps the cert-manager.io CRDs" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  calls | grep -q 'delete namespace cert-manager '
  calls | grep -q 'delete namespace gateway-system '
  line="$(calls | grep 'delete customresourcedefinition')"
  [[ "${line}" == *certificates.cert-manager.io* && "${line}" == *challenges.acme.cert-manager.io* ]]
}

@test "down ends with a check that no cert-manager webhook configuration remains, from one listing of each kind" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ no webhook configuration matching cert-manager|longhorn-webhook|kyverno|cnpg|externalsecret-validate|secretstore-validate remains"* ]]
  [ "$(calls | grep -c 'get validatingwebhookconfigurations -o name')" -eq 1 ]
  [ "$(calls | grep -c 'get mutatingwebhookconfigurations -o name')" -eq 1 ]
}

@test "down fails, naming it, when a cert-manager webhook configuration remains" {
  STUB_WEBHOOK_REMAIN=cert-manager-webhook run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*cert-manager-webhook* ]]
  [[ "${output}" != *"✓ no webhook configuration"* ]]
}

@test "down also fails on Longhorn's webhook configurations, which the live cluster lists (WEBHOOK_RE names every add-on's)" {
  STUB_WEBHOOK_REMAIN=longhorn-webhook-validator run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*longhorn-webhook-validator* ]]
  grep -q "^WEBHOOK_RE='cert-manager|longhorn-webhook|kyverno|cnpg|externalsecret-validate|secretstore-validate'$" "${ROOT}/scripts/gitops.sh"
}

@test "down never says no webhook configuration remains when the listing fails" {
  STUB_WEBHOOK_LIST_FAILS=1 run "${GITOPS}" down
  [ "${status}" -ne 0 ]
  [[ "${output}" != *"✓ no webhook configuration"* ]]
  [[ "${output}" == *"cannot list"* ]]
}

@test "down deletes an orphaned webhook configuration (its Service namespace was deleted), with a warning line naming it and its creation time" {
  STUB_WH_ROWS='kyverno-ttl-validating-webhook-cfg\t2026-12-08T09:50:00Z\tkyverno ' run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"⚠ deleting the orphaned validatingwebhookconfiguration kyverno-ttl-validating-webhook-cfg (created 2026-12-08T09:50:00Z"* ]]
  calls | grep -q 'delete validatingwebhookconfiguration kyverno-ttl-validating-webhook-cfg --ignore-not-found'
  [[ "${output}" == *"✓ no webhook configuration"* ]]
}

@test "down keeps a webhook configuration whose Service namespace still exists" {
  STUB_WH_ROWS='kyverno-live-validating-webhook-cfg\t2026-12-08T09:50:00Z\tkube-system ' run "${GITOPS}" down
  [[ "${output}" != *"⚠"* ]]
  [ "$(calls | grep -c 'delete validatingwebhookconfiguration')" -eq 0 ]
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*kyverno-live-validating-webhook-cfg* ]]
}

@test "down fails its final check when the delete of an orphan fails" {
  STUB_WH_DELETE_FAILS=1 STUB_WH_ROWS='kyverno-ttl-validating-webhook-cfg\t2026-12-08T09:50:00Z\tkyverno ' run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"could not delete kyverno-ttl-validating-webhook-cfg"* ]]
  [[ "${output}" == *"✗ webhook configurations remain"*kyverno-ttl-validating-webhook-cfg* ]]
}

@test "down under DRY_RUN lists the orphans and deletes nothing" {
  DRY_RUN=1 STUB_WH_ROWS='kyverno-ttl-validating-webhook-cfg\t2026-12-08T09:50:00Z\tkyverno ' run "${GITOPS}" down
  [[ "${output}" == *"⚠ DRY_RUN: would delete the orphaned validatingwebhookconfiguration kyverno-ttl-validating-webhook-cfg"* ]]
  [ "$(calls | grep -c 'delete validatingwebhookconfiguration')" -eq 0 ]
}

@test "down removes the namespace external-secrets and sweeps its CRDs, and its webhook configurations count" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  calls | grep -q 'delete namespace external-secrets '
  line="$(calls | grep 'delete customresourcedefinition')"
  [[ "${line}" == *externalsecrets.external-secrets.io* && "${line}" == *passwords.generators.external-secrets.io* ]]
  [[ "${output}" == *"external-secrets.io, generators.external-secrets.io"* ]]
}

@test "OpenBao's own certificate doesn't come from OpenBao: a second issuer of the lab CA signs it" {
  for f in "${ROOT}/gitops/gateway/ca.yaml" "${ROOT}/gitops/gateway/ovh/ca.yaml"; do
    [ "$(yq 'select(.kind == "ClusterIssuer" and .metadata.name == "orrery-bootstrap-ca") | .spec | to_json(0)' "${f}")" = '{"ca":{"secretName":"orrery-ca"}}' ]
  done
  [ "$(yq '.spec.issuerRef.name' "${ROOT}/gitops/openbao/certificate.yaml")" = orrery-bootstrap-ca ]
}

@test "OpenBao's certificate is applied before OpenBao, so a refused first try is tried again and not waited for" {
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${ROOT}/gitops/openbao/certificate.yaml")" = "-1" ]
}

@test "the Gateway and every Certificate keep their names" {
  local got
  got=$(for f in gateway/ca.yaml gateway/gateway.yaml openbao/certificate.yaml; do
    yq -N 'select(.kind == "Certificate" or .kind == "Gateway") | .kind + " " + .metadata.namespace + "/" + .metadata.name + " " + (.spec.secretName // "-")' "${ROOT}/gitops/${f}"
  done | sort)
  [ "${got}" = "Certificate cert-manager/orrery-ca orrery-ca
Certificate gateway-system/orrery-gateway-tls orrery-gateway-tls
Certificate openbao/openbao-tls openbao-tls
Gateway gateway-system/orrery-gateway -" ]
}

@test "cert-manager may ask a token for the ServiceAccount openbao-issuer, and for no other" {
  for f in "${ROOT}/gitops/gateway/ca.yaml" "${ROOT}/gitops/gateway/ovh/ca.yaml"; do
    [ "$(yq -N 'select(.kind == "ServiceAccount") | .metadata.namespace + "/" + .metadata.name + " " + (.automountServiceAccountToken | tostring)' "${f}")" = "cert-manager/openbao-issuer false" ]
    [ "$(yq -N 'select(.kind == "Role") | .metadata.namespace + " " + (.rules | to_json(0))' "${f}")" = \
      'cert-manager [{"apiGroups":[""],"resources":["serviceaccounts/token"],"resourceNames":["openbao-issuer"],"verbs":["create"]}]' ]
    [ "$(yq -N 'select(.kind == "RoleBinding") | .roleRef.name + " " + (.subjects | to_json(0))' "${f}")" = \
      'openbao-issuer-token [{"kind":"ServiceAccount","name":"cert-manager","namespace":"cert-manager"}]' ]
  done
}

@test "the weekly pki check reads without a login, warns 120 days ahead, and fails without an engine" {
  f="${ROOT}/gitops/openbao/pki-check.yaml"
  [ "$(yq '.kind + " " + .metadata.name + " " + .spec.jobTemplate.spec.template.metadata.labels["app.kubernetes.io/name"]' "${f}")" = "CronJob openbao-pki-check bao-config" ]
  [ "$(yq '.spec.jobTemplate.spec.template.spec.automountServiceAccountToken' "${f}")" = false ]
  run ! grep -q 'serviceAccountToken:' "${f}"
  script="$(yq '.spec.jobTemplate.spec.template.spec.containers[0].args[0]' "${f}")"
  [[ "${script}" == *'"intermediate_expiry_warning":"120d"'* ]]
  # the script itself, with a stand-in bao: 0 and 2 pass, 3 and 4 fail, another error fails, a missing engine too
  local bin="${BATS_TEST_TMPDIR}/pki-bin" run_it pair
  mkdir -p "${bin}"
  printf '#!/bin/sh\necho "${STUB_HC_SAYS:-ok}"\nexit "${STUB_HC_CODE:-0}"\n' >"${bin}/bao"
  chmod +x "${bin}/bao"
  run_it="${script//\/tmp\//${BATS_TEST_TMPDIR}/}"
  for pair in 0:0 2:0 3:1 4:1 1:1; do
    STUB_HC_CODE=${pair%:*} PATH="${bin}:${PATH}" run sh -c "${run_it}"
    [ "${status}" -eq "${pair#*:}" ] || { echo "${pair}: ${status} ${output}"; false; }
  done
  STUB_HC_CODE=1 STUB_HC_SAYS='detection of PKI mount failed: Code: 403. permission denied' PATH="${bin}:${PATH}" run sh -c "${run_it}"
  [ "${status}" -eq 1 ]
}
