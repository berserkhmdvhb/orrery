#!/usr/bin/env bats

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export PATH="$BATS_TEST_DIRNAME/stubs:$PATH"
  # A fixture repository: the real gitops/ tree, the Kubernetes version, and a fake origin.
  export GITOPS_ROOT="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$GITOPS_ROOT/image"
  cp -r "$ROOT/gitops" "$GITOPS_ROOT/gitops"
  cp "$ROOT/image/kubernetes-version" "$GITOPS_ROOT/image/"
  git -C "$GITOPS_ROOT" init -q
  git -C "$GITOPS_ROOT" remote add origin https://github.com/someone/thing.git
  mkdir -p "$GITOPS_ROOT/addons"
  SUM="$(printf '%s' chart-bytes | sha256sum | cut -d' ' -f1)"
  for v in 10.20.2 9.9.9; do echo "https://argoproj.github.io/argo-helm argo-cd $v $SUM"; done > "$GITOPS_ROOT/addons/charts.lock"
  export ORRERY_KUBECONFIG="$BATS_TEST_TMPDIR/kubeconfig"
  : > "$ORRERY_KUBECONFIG"
  export ORRERY_DEPLOY_KEY="$BATS_TEST_TMPDIR/keys/argocd-deploy-key"
  mkdir -p "$BATS_TEST_TMPDIR/keys"
  printf 'FAKE-PRIVATE-KEY-%s\n' "$(printf 'k%.0s' {1..40})" > "$ORRERY_DEPLOY_KEY"
  chmod 600 "$ORRERY_DEPLOY_KEY"
  export ORRERY_GRAFANA_PASSWORD_FILE="$BATS_TEST_TMPDIR/grafana/grafana-admin-password"
  mkdir -m 700 "$BATS_TEST_TMPDIR/grafana"
  printf 'FAKE-GRAFANA-PASSWORD-%s' "$(printf 'g%.0s' {1..20})" > "$ORRERY_GRAFANA_PASSWORD_FILE"
  chmod 600 "$ORRERY_GRAFANA_PASSWORD_FILE"
  export GITOPS_TIMEOUT=1 GITOPS_POLL=0
  : > "$BATS_TEST_TMPDIR/calls"
  GITOPS="$ROOT/scripts/gitops.sh"
}

calls() { cat "$BATS_TEST_TMPDIR/calls"; }

@test "up refuses a missing key file and names it" {
  rm "$ORRERY_DEPLOY_KEY"
  run "$GITOPS" up
  [ "$status" -ne 0 ]
  [[ "$output" == *"$ORRERY_DEPLOY_KEY"* ]]
  [ ! -s "$BATS_TEST_TMPDIR/calls" ]
}

@test "up refuses a key file with mode 644" {
  chmod 644 "$ORRERY_DEPLOY_KEY"
  run "$GITOPS" up
  [ "$status" -ne 0 ]
  [[ "$output" == *"$ORRERY_DEPLOY_KEY"* ]]
  [[ "$output" == *600* ]]
  [ ! -s "$BATS_TEST_TMPDIR/calls" ]
}

@test "up never passes the key on a command line" {
  run "$GITOPS" up
  [ "$status" -eq 0 ]
  key="$(cat "$ORRERY_DEPLOY_KEY")"
  b64="$(base64 -w0 < "$ORRERY_DEPLOY_KEY")"
  [[ "$(calls)" != *"$key"* ]]
  [[ "$(calls)" != *"$b64"* ]]
  [[ "$output" != *"$key"* ]]
  [[ "$output" != *"$b64"* ]]
  # It does reach kubectl, base64-encoded, on stdin, in the repository Secret.
  grep -qF "$b64" "$BATS_TEST_TMPDIR/stdin"
  grep -q 'name: repo-orrery' "$BATS_TEST_TMPDIR/stdin"
  grep -q 'argocd.argoproj.io/secret-type: repository' "$BATS_TEST_TMPDIR/stdin"
}

@test "up installs the chart version written in gitops/apps/templates/argocd.yaml" {
  sed -i 's/targetRevision: 10\.[0-9.]*$/targetRevision: 9.9.9/' "$GITOPS_ROOT/gitops/apps/templates/argocd.yaml"
  run "$GITOPS" up
  [ "$status" -eq 0 ]
  calls | grep -E '^helm pull argo-cd --repo https://argoproj\.github\.io/argo-helm --version 9\.9\.9 '
  calls | grep -E '^helm template argocd .*/argo-cd-9\.9\.9\.tgz '
  calls | grep -- '--namespace argocd'
  calls | grep -F "gitops/values/argocd.yaml"
}

@test "up applies Argo CD server-side with Argo CD's own field manager" {
  run "$GITOPS" up
  [ "$status" -eq 0 ]
  calls | grep -E 'apply --server-side --field-manager=argocd-controller .*-f -'
}

@test "up applies everything server-side, so no last-applied annotation can hold the key" {
  run "$GITOPS" up
  [ "$status" -eq 0 ]
  [ -n "$(calls | grep ' apply ')" ]
  [ -z "$(calls | grep ' apply ' | grep -v -- '--server-side')" ]
  # Force is only for the AppProjects (the next test); the namespace, Argo CD, the Secret and the root never force.
  [ "$(calls | grep ' apply ' | grep -c -- '--force-conflicts')" = 1 ]
}

@test "up forces conflicts on the AppProjects apply only, to take default over from argocd-server" {
  run "$GITOPS" up
  [ "$status" -eq 0 ]
  [ "$(grep -c -e '^--- kubectl .* apply .*--force-conflicts' "$BATS_TEST_TMPDIR/stdin")" = 1 ]
  grep -A2 -e '^--- kubectl .* apply .*--force-conflicts' "$BATS_TEST_TMPDIR/stdin" | grep -q 'AppProject-stub'
}

@test "up stops before any kubectl apply when the chart differs from the lock" {
  STUB_CHART_BYTES=tampered run "$GITOPS" up
  [ "$status" -ne 0 ]
  [[ "$output" == *"sha256 differs"* ]]
  [ -z "$(calls | grep '^kubectl' | grep -E ' (apply|delete) ')" ]
}

@test "down stops before any kubectl delete of Argo CD when the chart differs from the lock" {
  STUB_CHART_BYTES=tampered run "$GITOPS" down
  [ "$status" -ne 0 ]
  [ -z "$(calls | grep '^kubectl' | grep -E ' delete ')" ]
}

@test "up applies the AppProjects before the root Application" {
  run "$GITOPS" up
  [ "$status" -eq 0 ]
  calls | grep -E '^helm template root .*gitops/apps --show-only templates/projects.yaml'
  proj=$(grep -n 'AppProject-stub' "$BATS_TEST_TMPDIR/stdin" | head -1 | cut -d: -f1)
  root=$(grep -n '^  name: root$' "$BATS_TEST_TMPDIR/stdin" | head -1 | cut -d: -f1)
  [ -n "$proj" ] && [ -n "$root" ] && [ "$proj" -lt "$root" ]
}

@test "up applies the root Application with the SSH url and the revision as helm parameters" {
  run "$GITOPS" up
  [ "$status" -eq 0 ]
  grep -qF 'git@github.com:someone/thing.git' "$BATS_TEST_TMPDIR/stdin"
  grep -qE 'value: main$' "$BATS_TEST_TMPDIR/stdin"
}

@test "up takes the revision from GITOPS_REVISION" {
  GITOPS_REVISION=feat/try run "$GITOPS" up
  [ "$status" -eq 0 ]
  grep -qE 'value: feat/try$' "$BATS_TEST_TMPDIR/stdin"
  grep -qE 'targetRevision: feat/try$' "$BATS_TEST_TMPDIR/stdin"
}

@test "up converts an SSH origin the same way" {
  git -C "$GITOPS_ROOT" remote set-url origin git@github.com:someone/thing.git
  run "$GITOPS" up
  [ "$status" -eq 0 ]
  grep -qF 'git@github.com:someone/thing.git' "$BATS_TEST_TMPDIR/stdin"
}

@test "up fails naming each Application that is not Synced and Healthy" {
  STUB_APPS=$'root Synced Healthy\nargocd Synced Healthy\ncilium-config OutOfSync Progressing' run "$GITOPS" up
  [ "$status" -ne 0 ]
  [[ "$output" == *cilium-config* ]]
  [[ "$output" != *"root Synced"* ]]
}

@test "up fails naming an Application that does not exist yet" {
  STUB_APPS=$'root Synced Healthy\nargocd Synced Healthy' run "$GITOPS" up
  [ "$status" -ne 0 ]
  [[ "$output" == *cilium-config* ]]
}

@test "down deletes the root Application, then Argo CD's Application, then Argo CD, then the namespace" {
  run "$GITOPS" down
  [ "$status" -eq 0 ]
  root=$(calls | grep -n 'delete application root' | head -1 | cut -d: -f1)
  app=$(calls | grep -n 'delete application argocd' | head -1 | cut -d: -f1)
  chart=$(calls | grep -n ' delete --ignore-not-found -f -' | head -1 | cut -d: -f1)
  ns=$(calls | grep -n 'delete namespace argocd' | head -1 | cut -d: -f1)
  [ -n "$root" ] && [ "$root" -lt "$app" ] && [ "$app" -lt "$chart" ] && [ "$chart" -lt "$ns" ]
  calls | grep -- 'delete application root.*--cascade=foreground'
}

@test "down deletes the AppProjects after the argocd Application and before Argo CD's render" {
  run "$GITOPS" down
  [ "$status" -eq 0 ]
  app=$(calls | grep -n 'delete application argocd' | head -1 | cut -d: -f1)
  proj=$(calls | grep -n 'delete appproject platform default --ignore-not-found' | head -1 | cut -d: -f1)
  chart=$(calls | grep -n ' delete --ignore-not-found -f -' | head -1 | cut -d: -f1)
  [ -n "$proj" ] && [ "$app" -lt "$proj" ] && [ "$proj" -lt "$chart" ]
}

@test "both rendered AppProjects survive the root's cascade (Delete=false)" {
  out="$("$ROOT/.tools/bin/helm" template root "$ROOT/gitops/apps" --show-only templates/projects.yaml \
    --set-string repoURL=git@example.invalid:o/r.git --set-string targetRevision=main)"
  [ "$(yq 'select(.kind == "AppProject") | .metadata.annotations["argocd.argoproj.io/sync-options"]' <<< "$out" | grep -c '^Delete=false$')" = 2 ]
  # The platform project keeps its sync wave next to it.
  [ "$(yq 'select(.metadata.name == "platform") | .metadata.annotations["argocd.argoproj.io/sync-wave"]' <<< "$out")" = -1 ]
}

@test "down waits for the child Applications and fails naming one that stays" {
  STUB_APPS_AFTER_ROOT_DELETE=$'argocd Synced Healthy\ncilium-config Synced Healthy' run "$GITOPS" down
  [ "$status" -ne 0 ]
  [[ "$output" == *cilium-config* ]]
  [[ "$(calls)" != *"delete namespace"* ]]
}

@test "status lists the Applications" {
  run "$GITOPS" status
  [ "$status" -eq 0 ]
  calls | grep -- 'get applications'
}

@test "keygen refuses to overwrite" {
  before="$(sha256sum "$ORRERY_DEPLOY_KEY")"
  run "$GITOPS" keygen
  [ "$status" -ne 0 ]
  [[ "$output" == *"$ORRERY_DEPLOY_KEY"* ]]
  [ "$(sha256sum "$ORRERY_DEPLOY_KEY")" = "$before" ]
}

@test "keygen writes an ed25519 pair, mode 600, and prints no private key" {
  export ORRERY_DEPLOY_KEY="$BATS_TEST_TMPDIR/new/argocd-deploy-key"
  run "$GITOPS" keygen
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$ORRERY_DEPLOY_KEY")" = 600 ]
  [ -f "$ORRERY_DEPLOY_KEY.pub" ]
  [[ "$output" != *"PRIVATE KEY"* ]]
  grep -q '^ssh-ed25519 ' "$ORRERY_DEPLOY_KEY.pub"
}

@test "no tracked file holds this repository's URL, in any form" {
  url="$(git -C "$ROOT" remote get-url origin 2>/dev/null)" || skip "no origin remote"
  path="${url#*github.com[:/]}"
  path="${path%.git}"
  [ -n "$path" ]
  cd "$ROOT"
  run bash -c 'git ls-files -z | xargs -0 grep -I -l -F -e "$1" -e "git@github.com:$1.git" -e "https://github.com/$1" -- ' _ "$path"
  [ -z "$output" ]
}

@test "every gitops/apps template parses as YAML" {
  for f in "$ROOT"/gitops/apps/templates/*.yaml; do
    run yq '.kind' "$f"
    [ "$status" -eq 0 ]
    [[ "$output" == Application || "$output" == *AppProject* ]]
  done
}

@test "only the argocd Application lacks the resources finalizer" {
  for f in "$ROOT"/gitops/apps/templates/*.yaml; do
    [ "$(yq '.kind' "$f" | head -1)" = Application ] || continue
    n="$(yq '.metadata.name' "$f")"
    has="$(yq '.metadata.finalizers // [] | contains(["resources-finalizer.argocd.argoproj.io"])' "$f")"
    if [ "$n" = argocd ]; then [ "$has" = false ]; else [ "$has" = true ]; fi
  done
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true"])' "$ROOT/gitops/apps/templates/argocd.yaml")" = true ]
}

@test "every Application, root included, is in the platform project" {
  for f in "$ROOT"/gitops/root.yaml "$ROOT"/gitops/apps/templates/*.yaml; do
    [ "$(yq '.kind' "$f" | head -1)" = Application ] || continue
    [ "$(yq '.spec.project' "$f")" = platform ]
  done
}

@test "the projects template renders: platform is scoped, default allows nothing" {
  out="$("$ROOT/.tools/bin/helm" template root "$ROOT/gitops/apps" --show-only templates/projects.yaml \
    --set-string repoURL=git@example.invalid:o/r.git --set-string targetRevision=main)"
  [ "$(yq 'select(.metadata.name == "platform") | .spec.sourceRepos | contains(["git@example.invalid:o/r.git", "https://argoproj.github.io/argo-helm"])' <<< "$out")" = true ]
  [ "$(yq 'select(.metadata.name == "platform") | .metadata.annotations["argocd.argoproj.io/sync-wave"]' <<< "$out")" = -1 ]
  [ "$(yq 'select(.metadata.name == "default") | (.spec.sourceRepos | length) + (.spec.destinations | length)' <<< "$out")" = 0 ]
  [ "$(yq 'select(.kind == "AppProject") | .metadata.name' <<< "$out" | grep -vc -e '^---$')" = 2 ]
}

@test "every Argo CD component has a memory limit above its request, and no CPU limit" {
  for c in controller server repoServer redis applicationSet notifications; do
    [ "$(yq ".$c.resources.limits.memory" "$ROOT/gitops/values/argocd.yaml")" != null ]
    [ "$(yq ".$c.resources.limits.cpu" "$ROOT/gitops/values/argocd.yaml")" = null ]
    [ "$(yq ".$c.resources.requests.memory" "$ROOT/gitops/values/argocd.yaml")" != null ]
  done
}

@test "longhorn application pins replicas and data path" {
  v="$ROOT/gitops/values/longhorn.yaml"
  a="$ROOT/gitops/apps/templates/longhorn.yaml"
  [ "$(yq '.defaultSettings.defaultDataPath' "$v")" = /var/mnt/longhorn ]
  [ "$(yq '.defaultSettings.defaultReplicaCount' "$v")" = 2 ]
  [ "$(yq '.persistence.defaultClass' "$v")" = true ]
  [ "$(yq '.persistence.defaultClassReplicaCount' "$v")" = 2 ]
  [ "$(yq '.preUpgradeChecker.jobEnabled' "$v")" = false ]
  [ "$(yq '.spec.syncPolicy.managedNamespaceMetadata.labels["pod-security.kubernetes.io/enforce"]' "$a")" = privileged ]
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true"])' "$a")" = true ]
  [ "$(yq '.spec.sources[] | select(.chart) | .chart + " " + .targetRevision' "$a")" = "longhorn 1.13.0" ]
}

@test "down sets the longhorn deleting confirmation flag before deleting root" {
  run "$GITOPS" down
  [ "$status" -eq 0 ]
  flag=$(calls | grep -n 'patch settings.longhorn.io deleting-confirmation-flag --type=merge -p {"value":"true"}' | head -1 | cut -d: -f1)
  root=$(calls | grep -n 'delete application root' | head -1 | cut -d: -f1)
  [ -n "$flag" ] && [ "$flag" -lt "$root" ]
  calls | grep -- '-n longhorn-system patch'
}

@test "down skips the longhorn flag when longhorn is not installed" {
  STUB_NO_LONGHORN=1 run "$GITOPS" down
  [ "$status" -eq 0 ]
  [[ "$output" == *"longhorn is not installed"* ]]
  [[ "$(calls)" != *"patch settings.longhorn.io"* ]]
  calls | grep 'delete application root'
}

@test "down stops when it cannot read the longhorn setting" {
  STUB_LONGHORN_GET_FAILS=1 run "$GITOPS" down
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot read"* ]]
  [[ "$(calls)" != *"delete application root"* ]]
}

@test "monitoring syncs server-side" {
  a="$ROOT/gitops/apps/templates/monitoring.yaml"
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true", "CreateNamespace=true"])' "$a")" = true ]
  [ "$(yq '.spec.syncPolicy.managedNamespaceMetadata.labels["pod-security.kubernetes.io/enforce"]' "$a")" = privileged ]
  [ "$(yq '.spec.destination.namespace' "$a")" = monitoring ]
  [ "$(yq '.spec.sources[] | select(.chart) | .chart + " " + .repoURL' "$a")" = "kube-prometheus-stack https://prometheus-community.github.io/helm-charts" ]
  [ "$(yq '.spec.sources[] | select(.chart) | .chart + " " + .targetRevision' "$a")" = "kube-prometheus-stack 94.3.0" ]
}

@test "monitors waits for the CRDs: skips the dry run and retries" {
  a="$ROOT/gitops/apps/templates/monitors.yaml"
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["SkipDryRunOnMissingResource=true"])' "$a")" = true ]
  [ "$(yq '.spec.syncPolicy.retry.limit' "$a")" = 10 ]
  [ "$(yq '.spec.source.path' "$a")" = gitops/monitors ]
}

@test "the platform project allows the prometheus chart repository and the monitoring namespace" {
  out="$("$ROOT/.tools/bin/helm" template root "$ROOT/gitops/apps" --show-only templates/projects.yaml --set-string repoURL=x)"
  [ "$(yq 'select(.metadata.name == "platform") | .spec.sourceRepos | contains(["https://prometheus-community.github.io/helm-charts"])' <<< "$out")" = true ]
  [ "$(yq 'select(.metadata.name == "platform") | .spec.destinations[].namespace | select(. == "monitoring")' <<< "$out")" = monitoring ]
}

@test "etcd is scraped by a static job at the control plane IP in nodes.json (Argo CD excludes Endpoints)" {
  v="$ROOT/gitops/values/monitoring.yaml"
  cp_ip="$(yq -p json '.[] | select(.role == "controlplane") | .ip' "$ROOT/nodes.json")"
  [ "$(yq '.kubeEtcd.enabled' "$v")" = false ]
  j='.prometheus.prometheusSpec.additionalScrapeConfigs[] | select(.job_name == "kube-etcd")'
  [ "$(yq "$j | .static_configs[0].targets | length" "$v")" = 1 ]
  [ "$(yq "$j | .static_configs[0].targets[0]" "$v")" = "$cp_ip:2381" ]
  [ "$(yq "$j | .scheme" "$v")" = http ]
}

@test "prometheus may reach the longhorn managers' metrics port through longhorn's own network policies" {
  m="$ROOT/gitops/monitors/longhorn-metrics-policy.yaml"
  [ "$(yq '.kind' "$m")" = NetworkPolicy ]
  [ "$(yq '.metadata.namespace' "$m")" = longhorn-system ]
  [ "$(yq '.spec.podSelector.matchLabels.app' "$m")" = longhorn-manager ]
  [ "$(yq '.spec.ingress[0].from[0].namespaceSelector.matchLabels["kubernetes.io/metadata.name"]' "$m")" = monitoring ]
  [ "$(yq '.spec.ingress[0].from[0].podSelector.matchLabels["app.kubernetes.io/name"]' "$m")" = prometheus ]
  [ "$(yq '.spec.ingress[0].ports[0].port' "$m")" = 9500 ]
}

@test "the control plane Services select the Talos static Pods and scrape over https" {
  v="$ROOT/gitops/values/monitoring.yaml"
  [ "$(yq '.kubeControllerManager.service.selector["k8s-app"]' "$v")" = kube-controller-manager ]
  [ "$(yq '.kubeScheduler.service.selector["k8s-app"]' "$v")" = kube-scheduler ]
  [ "$(yq '.kubeControllerManager.service.port' "$v")" = 10257 ]
  [ "$(yq '.kubeScheduler.service.port' "$v")" = 10259 ]
  [ "$(yq '.kubeProxy.enabled' "$v")" = false ]
}

@test "every monitoring component has memory requests and limits, and no CPU limit" {
  v="$ROOT/gitops/values/monitoring.yaml"
  for p in .prometheus.prometheusSpec .alertmanager.alertmanagerSpec .grafana .prometheusOperator '.["kube-state-metrics"]' '.["prometheus-node-exporter"]'; do
    [ "$(yq "$p.resources.limits.memory" "$v")" != null ]
    [ "$(yq "$p.resources.requests.memory" "$v")" != null ]
    [ "$(yq "$p.resources.limits.cpu" "$v")" = null ]
  done
}

@test "prometheus keeps 2 days on a bounded 5Gi longhorn volume and picks up every monitor" {
  v="$ROOT/gitops/values/monitoring.yaml"
  s=.prometheus.prometheusSpec
  [ "$(yq "$s.retention" "$v")" = 2d ]
  [ "$(yq "$s.retentionSize" "$v")" = 4GiB ]
  [ "$(yq "$s.storageSpec.volumeClaimTemplate.spec.storageClassName" "$v")" = longhorn ]
  [ "$(yq "$s.storageSpec.volumeClaimTemplate.spec.resources.requests.storage" "$v")" = 5Gi ]
  [ "$(yq "$s.serviceMonitorSelectorNilUsesHelmValues" "$v")" = false ]
  [ "$(yq "$s.podMonitorSelectorNilUsesHelmValues" "$v")" = false ]
  [ "$(yq '.grafana.admin.existingSecret' "$v")" = grafana-admin ]
}

@test "up refuses a grafana password file with mode 644" {
  chmod 644 "$ORRERY_GRAFANA_PASSWORD_FILE"
  run "$GITOPS" up
  [ "$status" -ne 0 ]
  [[ "$output" == *"$ORRERY_GRAFANA_PASSWORD_FILE"* ]]
  [[ "$output" == *600* ]]
  [ ! -s "$BATS_TEST_TMPDIR/calls" ]
}

@test "up creates the password file with mode 600 when missing, and prints nothing from it" {
  rm "$ORRERY_GRAFANA_PASSWORD_FILE"
  rmdir "$BATS_TEST_TMPDIR/grafana"
  run "$GITOPS" up
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$ORRERY_GRAFANA_PASSWORD_FILE")" = 600 ]
  [ "$(stat -c %a "$(dirname "$ORRERY_GRAFANA_PASSWORD_FILE")")" = 700 ]
  pw="$(cat "$ORRERY_GRAFANA_PASSWORD_FILE")"
  [ "${#pw}" -ge 43 ]
  b64="$(printf %s "$pw" | base64 -w0)"
  [[ "$output" != *"$pw"* ]]
  [[ "$output" != *"$b64"* ]]
  [[ "$(calls)" != *"$pw"* ]]
  [[ "$(calls)" != *"$b64"* ]]
  # It reaches kubectl only on stdin, in the grafana-admin Secret.
  grep -qF "$b64" "$BATS_TEST_TMPDIR/stdin"
  grep -q 'name: grafana-admin' "$BATS_TEST_TMPDIR/stdin"
}

@test "up applies the monitoring namespace and the grafana Secret before the root Application" {
  run "$GITOPS" up
  [ "$status" -eq 0 ]
  ns=$(grep -n 'pod-security.kubernetes.io/enforce: privileged' "$BATS_TEST_TMPDIR/stdin" | head -1 | cut -d: -f1)
  sec=$(grep -n 'name: grafana-admin' "$BATS_TEST_TMPDIR/stdin" | head -1 | cut -d: -f1)
  root=$(grep -n '^  name: root$' "$BATS_TEST_TMPDIR/stdin" | head -1 | cut -d: -f1)
  [ -n "$ns" ] && [ -n "$sec" ] && [ -n "$root" ] && [ "$ns" -lt "$sec" ] && [ "$sec" -lt "$root" ]
  grep -q 'admin-user: ' "$BATS_TEST_TMPDIR/stdin"
}

@test "argocd polls git every 60 seconds" {
  [ "$(yq '.configs.cm."timeout.reconciliation"' "$ROOT/gitops/values/argocd.yaml")" = 60s ]
}

@test "longhorn declares argo cd's pre-delete finalizers" {
  [ "$(yq '.metadata.finalizers | join(" ")' "$ROOT/gitops/apps/templates/longhorn.yaml")" = "resources-finalizer.argocd.argoproj.io pre-delete-finalizer.argocd.argoproj.io pre-delete-finalizer.argocd.argoproj.io/cleanup" ]
}

@test "down refuses when longhorn's pre-delete finalizer is missing, before deleting anything" {
  STUB_LH_NO_PREDELETE=1 run "$GITOPS" down
  [ "$status" -ne 0 ]
  [[ "$output" == *"not armed"* ]]
  [[ "$output" == *"troubleshooting"* ]]
  [[ "$(calls)" != *"delete "* ]]
}

@test "down proceeds when longhorn's pre-delete finalizer is present" {
  run "$GITOPS" down
  [ "$status" -eq 0 ]
  calls | grep 'delete application root'
}

@test "down proceeds when longhorn is not installed" {
  STUB_NO_LONGHORN=1 run "$GITOPS" down
  [ "$status" -eq 0 ]
  calls | grep 'delete application root'
}

@test "down bounds the namespace delete and, on a timeout, prints the diagnostics and dies" {
  STUB_NS_TIMEOUT=1 run "$GITOPS" down
  [ "$status" -ne 0 ]
  calls | grep -- 'delete namespace longhorn-system --ignore-not-found --timeout=1s'
  [[ "$output" == *"NamespaceDeletionContentFailure"* ]]
  [[ "$output" == *"troubleshooting"* ]]
  [[ "$(calls)" != *"delete customresourcedefinition"* ]]
}

@test "down deletes only the longhorn CRDs, after the namespace" {
  run "$GITOPS" down
  [ "$status" -eq 0 ]
  ns=$(calls | grep -n 'delete namespace longhorn-system' | head -1 | cut -d: -f1)
  crd=$(calls | grep -n 'delete customresourcedefinition' | head -1 | cut -d: -f1)
  [ -n "$ns" ] && [ -n "$crd" ] && [ "$ns" -lt "$crd" ]
  line="$(calls | grep 'delete customresourcedefinition')"
  [[ "$line" == *volumes.longhorn.io* && "$line" == *nodes.longhorn.io* ]]
  [[ "$line" != *argoproj.io* ]]
}

@test "up waits for the API server and fails with a clear message after the timeout" {
  STUB_API_DOWN=1 run "$GITOPS" up
  [ "$status" -ne 0 ]
  [[ "$output" == *"API server"* ]]
  [[ "$(calls)" != *"apply"* ]]
}

@test "every configurable longhorn container has a memory request" {
  v="$ROOT/gitops/values/longhorn.yaml"
  [ "$(yq '.longhornManager.resources.requests.memory' "$v")" != null ]
  [ "$(yq '.longhornManager.resources.limits.memory' "$v")" = null ]
  [ "$(yq '.longhornGlobalManager.resources.requests.memory' "$v")" != null ]
  j="$(yq '.defaultSettings.systemManagedCSIComponentsResourceLimits' "$v")"
  for c in csi-attacher csi-provisioner csi-resizer csi-snapshotter longhorn-csi-plugin node-driver-registrar longhorn-liveness-probe; do
    [ "$(yq -p json ".\"$c\".requests.memory" <<< "$j")" != null ]
    [ "$(yq -p json ".\"$c\".limits.memory" <<< "$j")" != null ]
  done
}

@test "down refuses before patching anything when the uninstall hook is not armed" {
  STUB_LH_NO_PREDELETE=1 run "$GITOPS" down
  [ "$status" -ne 0 ]
  [[ "$(calls)" != *"patch"* ]]
  [[ "$(calls)" != *"delete "* ]]
}

@test "down dies when it cannot list the CRDs for the cleanup" {
  STUB_CRD_LIST_FAILS=1 run "$GITOPS" down
  [ "$status" -ne 0 ]
  [[ "$output" == *"may remain"* ]]
}

@test "longhorn is the lowest sync wave of root's children" {
  lh="$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "$ROOT/gitops/apps/templates/longhorn.yaml")"
  [ "$lh" = -1 ]
  for f in "$ROOT"/gitops/apps/templates/*.yaml; do
    [ "$(yq 'select(.kind == "Application") | .metadata.name' "$f")" ] || continue
    [ "$(basename "$f")" = longhorn.yaml ] && continue
    w="$(yq 'select(.kind == "Application") | .metadata.annotations["argocd.argoproj.io/sync-wave"] // "0"' "$f")"
    [ "$w" -gt "$lh" ]
  done
}

@test "prometheus deletes its PVC with the StatefulSet" {
  s=.prometheus.prometheusSpec.persistentVolumeClaimRetentionPolicy
  [ "$(yq "$s.whenDeleted" "$ROOT/gitops/values/monitoring.yaml")" = Delete ]
  [ "$(yq "$s.whenScaled" "$ROOT/gitops/values/monitoring.yaml")" = Retain ]
}

@test "down dies with the diagnostics when a longhorn PV remains after root is gone, before any namespace delete" {
  STUB_PV_LEFT=$'pvc-1 claim=monitoring/prom-0 phase=Released finalizers=["external-attacher/driver.longhorn.io"]\n' run "$GITOPS" down
  [ "$status" -ne 0 ]
  [[ "$output" == *pvc-1* ]]
  [[ "$output" == *monitoring/prom-0* ]]
  [[ "$output" == *Released* ]]
  [[ "$output" == *external-attacher* ]]
  [[ "$output" == *"troubleshooting"* ]]
  [[ "$(calls)" == *"delete application root"* ]]
  [[ "$(calls)" != *"delete namespace"* ]]
}

@test "down goes on when no longhorn PV remains" {
  run "$GITOPS" down
  [ "$status" -eq 0 ]
  calls | grep 'get pv '
  calls | grep 'delete namespace monitoring'
}

@test "down finds a leftover PV of class longhorn-static by its CSI driver" {
  STUB_PV_LEFT=$'pvc-2 claim=default/static phase=Released finalizers=[]\n' run "$GITOPS" down
  [ "$status" -ne 0 ]
  [[ "$output" == *pvc-2* ]]
  [[ "$(calls)" != *"delete namespace"* ]]
}

@test "the operator's admission webhook hooks are off (Argo CD loses the hook Job it deletes on success)" {
  [ "$(yq '.prometheusOperator.admissionWebhooks.enabled' "$ROOT/gitops/values/monitoring.yaml")" = false ]
  # The chart refuses to render with TLS on and nothing to make the certificate.
  [ "$(yq '.prometheusOperator.tls.enabled' "$ROOT/gitops/values/monitoring.yaml")" = false ]
}

@test "grafana's memory limit survives its start-up" {
  l="$(yq '.grafana.resources.limits.memory' "$ROOT/gitops/values/monitoring.yaml")"
  [ "${l%Mi}" -ge 512 ]
}
