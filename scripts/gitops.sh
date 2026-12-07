#!/usr/bin/env bash
# Argo CD: installed once from here, then it manages itself and the add-ons from this repository.
#
# Usage: scripts/gitops.sh keygen   write the read-only deploy key pair (ed25519, mode 600); never overwrites
#        scripts/gitops.sh up       install Argo CD, create the repository Secret, apply the root Application, wait
#        scripts/gitops.sh down     delete the root Application (cascade), wait for the children, then Argo CD and its namespace
#        scripts/gitops.sh status   list the Applications
#
# Why Argo CD is installed with `helm template | kubectl apply --server-side`, not `helm install`: a Helm release that
# Argo CD never updates would mislead `helm list` and invite a `helm upgrade` that fights Argo CD. The field manager is
# `argocd-controller`, the one Argo CD's own server-side-apply syncs use (ArgoCDSSAManager in argo-cd common/common.go,
# and docs/user-guide/sync-options.md, v3.6.3), so Argo CD takes over the objects without a field conflict.
# The repository URL has the owner's login in it, so it is never committed: `up` reads `git remote get-url origin`,
# turns it into the SSH form and hands it to the root Application as a helm parameter.
#
# Grafana's admin password lives in ~/.config/orrery/grafana-admin-password: `up` creates it when missing (random, mode 600,
# never printed) and turns it into the Secret grafana-admin in namespace monitoring, through stdin like the repository Secret.
#
# Env: GITOPS_REVISION (git revision Argo CD follows, default main), GITOPS_TIMEOUT (seconds to wait, default 600),
#      GITOPS_POLL (seconds between checks, default 5); the tests also set GITOPS_ROOT, ORRERY_KUBECONFIG, ORRERY_DEPLOY_KEY,
#      ORRERY_GRAFANA_PASSWORD_FILE.
set -Eeuo pipefail

ROOT="${GITOPS_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
KEY="${ORRERY_DEPLOY_KEY:-$HOME/.config/orrery/argocd-deploy-key}"
GRAFANA_PW="${ORRERY_GRAFANA_PASSWORD_FILE:-$HOME/.config/orrery/grafana-admin-password}"
KUBECONFIG_FILE="${ORRERY_KUBECONFIG:-$HOME/.local/state/orrery/kubeconfig}"
REVISION="${GITOPS_REVISION:-main}"
TIMEOUT="${GITOPS_TIMEOUT:-600}"
POLL="${GITOPS_POLL:-5}"
NS=argocd
FIELD_MANAGER=argocd-controller
ARGO_APP="$ROOT/gitops/apps/templates/argocd.yaml"
VALUES="$ROOT/gitops/values/argocd.yaml"
# Namespaces that `down` removes at the end; later add-ons append theirs.
NAMESPACES=(argocd longhorn-system monitoring)

WORK=""
trap '[[ -z "$WORK" ]] || rm -r "$WORK"' EXIT

die() { echo "gitops: $*" >&2; exit 1; }
k() { kubectl --kubeconfig "$KUBECONFIG_FILE" "$@"; }

need_kubeconfig() { [[ -f "$KUBECONFIG_FILE" ]] || die "kubeconfig $KUBECONFIG_FILE is missing (run: make up)"; }

# The chart reference of Argo CD itself, read from its Application: "<repo-url> <chart> <version>".
chart_ref() { yq '.spec.sources[] | select(.chart) | .repoURL + " " + .chart + " " + .targetRevision' "$ARGO_APP"; }

# fetch_chart: pull Argo CD's chart archive and check it against addons/charts.lock; dies (before anything is applied)
# on a missing lock line or a sha256 mismatch. Sets ARCHIVE.
fetch_chart() {
  local url chart ver
  read -r url chart ver < <(chart_ref)
  WORK="$(mktemp -d)"
  ARCHIVE="$(ADDONS_ROOT="$ROOT" "$(dirname "${BASH_SOURCE[0]}")/addons.sh" fetch "$url" "$chart" "$ver" "$WORK")" || exit 1
}

# argocd_render: the same render Argo CD makes (release argocd, namespace argocd, the values in this repository),
# from the verified archive.
argocd_render() {
  helm template argocd "$ARCHIVE" --namespace "$NS" \
    --kube-version "$(tr -d '[:space:]' < "$ROOT/image/kubernetes-version")" -f "$VALUES"
}

# apply_ssa: server-side apply, so no last-applied-configuration annotation is written (the repository Secret holds
# the deploy key). Our own field manager: Argo CD's apply of the same objects later is not a conflict.
apply_ssa() { k apply --server-side --field-manager=orrery-gitops -f -; }
# apply_ssa_force: only for the AppProjects. argocd-server creates the `default` project at startup and owns its spec
# fields, so taking it over (restricted) needs --force-conflicts.
apply_ssa_force() { k apply --server-side --force-conflicts --field-manager=orrery-gitops -f -; }

# ssh_url: git@github.com:<owner>/<repo>.git from whatever form origin has.
ssh_url() {
  local u p
  u="$(git -C "$ROOT" remote get-url origin)" || die "no origin remote in $ROOT"
  case "$u" in
    git@github.com:*) p="${u#git@github.com:}" ;;
    ssh://git@github.com/*) p="${u#ssh://git@github.com/}" ;;
    https://github.com/*) p="${u#https://github.com/}" ;;
    *) die "origin is not a github.com URL" ;;
  esac
  echo "git@github.com:${p%.git}.git"
}

check_key() {
  [[ -f "$KEY" ]] || die "deploy key $KEY is missing (run: make gitops-keygen)"
  [[ "$(stat -c %a "$KEY")" == 600 ]] || die "deploy key $KEY must have mode 600 (run: chmod 600 $KEY)"
}

# check_grafana_pw: the password file must be mode 600; a missing one is created (random 32 bytes, base64, no newline,
# never printed). Its directory is made mode 700 when it has to be created.
check_grafana_pw() {
  if [[ ! -e "$GRAFANA_PW" ]]; then
    (umask 077; mkdir -p "$(dirname "$GRAFANA_PW")"; head -c 32 /dev/urandom | base64 -w0 > "$GRAFANA_PW")
    echo "gitops: created $GRAFANA_PW (mode 600)"
  fi
  [[ "$(stat -c %a "$GRAFANA_PW")" == 600 ]] || die "grafana password file $GRAFANA_PW must have mode 600 (run: chmod 600 $GRAFANA_PW)"
}

# monitoring_namespace and grafana_secret, built on stdout. The password is base64-encoded straight from the file:
# never in argv, a variable or a temp file. The namespace carries the label the monitoring Application sets as well
# (node-exporter needs host access), so the Secret has a place to live before the Application syncs.
monitoring_namespace() {
  printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: monitoring\n  labels:\n    pod-security.kubernetes.io/enforce: privileged\n'
}
grafana_secret() {
  cat <<'EOS'
apiVersion: v1
kind: Secret
metadata:
  name: grafana-admin
  namespace: monitoring
type: Opaque
data:
  admin-user: YWRtaW4=
EOS
  printf '  admin-password: '
  tr -d '\n' < "$GRAFANA_PW" | base64 -w0
  echo
}

# Application names we expect: root and one per template.
expected_apps() { { echo root; local f; for f in "$ROOT"/gitops/apps/templates/*.yaml; do yq 'select(.kind == "Application") | .metadata.name' "$f"; done; } | grep -v -e '^---$' -e '^$' | sort -u; }

apps() { k -n "$NS" get applications -o jsonpath='{range .items[*]}{.metadata.name} {.status.sync.status} {.status.health.status}{"\n"}{end}'; }

# not_ready: print each expected Application that is missing or is not Synced and Healthy, as "name (sync/health)".
not_ready() {
  local have n s h
  have="$(apps)"
  while read -r n; do
    read -r _ s h < <(grep -E "^$n " <<< "$have" || echo "$n missing missing")
    [[ "$s" == Synced && "$h" == Healthy ]] || echo "$n (${s:-unknown}/${h:-unknown})"
  done < <(expected_apps)
}

cmd_keygen() {
  [[ ! -e "$KEY" && ! -e "$KEY.pub" ]] || die "$KEY already exists; not overwriting it"
  (umask 077; mkdir -p "$(dirname "$KEY")"; ssh-keygen -q -t ed25519 -N '' -C orrery-argocd -f "$KEY")
  chmod 600 "$KEY"
  echo "gitops: wrote $KEY (mode 600) and $KEY.pub; add the public key to the repository as a read-only deploy key (docs/operations/setup.md)"
}

# repo_secret: the repository Secret, built on stdout. The key is base64-encoded straight from the file: it is never in
# argv, a variable or a temp file.
repo_secret() {
  cat <<EOS
apiVersion: v1
kind: Secret
metadata:
  name: repo-orrery
  namespace: $NS
  labels:
    argocd.argoproj.io/secret-type: repository
type: Opaque
stringData:
  type: git
  url: "$1"
data:
EOS
  printf '  sshPrivateKey: '
  base64 -w0 < "$KEY"
  echo
}

cmd_up() {
  check_key
  check_grafana_pw
  need_kubeconfig
  local url root
  url="$(ssh_url)"
  # make up can return before the API server answers.
  local api_deadline=$((SECONDS + TIMEOUT))
  until k get --raw /readyz >/dev/null 2>&1; do
    [[ "$SECONDS" -lt "$api_deadline" ]] || die "the API server did not answer /readyz within ${TIMEOUT}s (is the cluster up? see docs/operations/troubleshooting.md)"
    sleep "$POLL"
  done
  fetch_chart
  echo "gitops: installing Argo CD $(chart_ref | cut -d' ' -f3), following revision $REVISION"
  printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n' "$NS" | apply_ssa
  argocd_render | k apply --server-side --field-manager="$FIELD_MANAGER" -f -
  k wait --for=condition=Established --timeout="${TIMEOUT}s" crd/applications.argoproj.io
  k -n "$NS" rollout status statefulset/argocd-application-controller --timeout="${TIMEOUT}s"
  k -n "$NS" rollout status deployment --timeout="${TIMEOUT}s" argocd-server argocd-repo-server
  repo_secret "$url" | apply_ssa
  monitoring_namespace | apply_ssa
  grafana_secret | apply_ssa
  # The AppProjects first: the root Application is in the platform project, which must exist before it.
  helm template root "$ROOT/gitops/apps" --show-only templates/projects.yaml \
    --set-string "repoURL=$url" --set-string "targetRevision=$REVISION" | apply_ssa_force
  root="$(U="$url" R="$REVISION" yq '
    .spec.source.repoURL = strenv(U) | .spec.source.targetRevision = strenv(R) |
    .spec.source.helm.parameters = [{"name": "repoURL", "value": strenv(U)}, {"name": "targetRevision", "value": strenv(R)}]' "$ROOT/gitops/root.yaml")"
  apply_ssa <<< "$root"
  local deadline=$((SECONDS + TIMEOUT)) bad
  while :; do
    bad="$(not_ready)"
    [[ -n "$bad" ]] || { echo "gitops: every Application is Synced and Healthy"; return 0; }
    [[ "$SECONDS" -lt "$deadline" ]] || break
    sleep "$POLL"
  done
  echo "gitops: not Synced and Healthy after ${TIMEOUT}s:" >&2
  echo "  ${bad//$'\n'/$'\n  '}" >&2
  return 1
}

cmd_down() {
  need_kubeconfig
  fetch_chart
  # Every read and check comes first; nothing is changed until all of them pass.
  # Empty output means Longhorn was never installed. A failed read (API or network) stops here.
  local crd="" flag="" fin=""
  crd="$(k get crd settings.longhorn.io --ignore-not-found -o name)" || die "cannot read the Longhorn CRD; not deleting anything"
  if [[ -n "$crd" ]]; then
    flag="$(k -n longhorn-system get settings.longhorn.io deleting-confirmation-flag --ignore-not-found -o name)" \
      || die "cannot read the Longhorn setting deleting-confirmation-flag; not deleting anything"
  fi
  if [[ -n "$flag" ]]; then
    # Argo CD runs Longhorn's PreDelete uninstall Job only if the Application carries its pre-delete finalizer.
    fin="$(k -n "$NS" get application longhorn --ignore-not-found -o jsonpath='{.metadata.finalizers}')" \
      || die "cannot read the longhorn Application; not deleting anything"
    [[ -z "$fin" || "$fin" == *'"pre-delete-finalizer.argocd.argoproj.io"'* ]] \
      || die "Longhorn's uninstall hook is not armed: the longhorn Application lacks pre-delete-finalizer.argocd.argoproj.io; not changing or deleting anything (docs/operations/troubleshooting.md, 'root OutOfSync right after an app gains a pre-delete finalizer')"
  fi
  # Longhorn's uninstall Job fails unless this setting is true.
  if [[ -n "$flag" ]]; then
    k -n longhorn-system patch settings.longhorn.io deleting-confirmation-flag --type=merge -p '{"value":"true"}'
  else
    echo "gitops: longhorn is not installed (no deleting-confirmation-flag setting); skipping the flag"
  fi
  k -n "$NS" delete application root --ignore-not-found --cascade=foreground --timeout="${TIMEOUT}s"
  # The children go with the root; argocd has no finalizer, so its resources stay.
  local deadline=$((SECONDS + TIMEOUT)) left
  while :; do
    left="$(apps | awk '$1 != "argocd" {print $1}')"
    [[ -z "$left" ]] || [[ "$SECONDS" -ge "$deadline" ]] || { sleep "$POLL"; continue; }
    break
  done
  if [[ -n "$left" ]]; then
    echo "gitops: Applications still there after ${TIMEOUT}s: $(echo "$left" | tr '\n' ' ')" >&2
    return 1
  fi
  # Volume users are gone with root; a PV of the Longhorn CSI driver (any class) that remains would hold its namespace in Terminating.
  local pvs
  pvs="$(k get pv -o jsonpath='{range .items[?(@.spec.csi.driver=="driver.longhorn.io")]}{.metadata.name} claim={.spec.claimRef.namespace}/{.spec.claimRef.name} phase={.status.phase} finalizers={.metadata.finalizers}{"\n"}{end}')" \
    || die "cannot list the PersistentVolumes; not deleting anything more"
  if [[ -n "$pvs" ]]; then
    echo "gitops: PersistentVolumes of class longhorn remain after root was deleted:" >&2
    echo "  ${pvs//$'\n'/$'\n  '}" >&2
    die "stopping before the namespaces; see docs/operations/troubleshooting.md, 'a longhorn PV remains after root is deleted'"
  fi
  k -n "$NS" delete application argocd --ignore-not-found
  # The projects outlive the Applications (Delete=false): root is in platform, and needs it to finish deleting.
  k -n "$NS" delete appproject platform default --ignore-not-found
  argocd_render | k delete --ignore-not-found -f -
  local n
  for n in "${NAMESPACES[@]}"; do
    k delete namespace "$n" --ignore-not-found --timeout="${TIMEOUT}s" || ns_stuck "$n"
  done
  # The chart keeps its CRDs (helm.sh/resource-policy: keep) and the uninstall Job leaves them; they go last, and only these.
  local crds all
  all="$(k get crd -o name)" || die "cannot list the CRDs; the *.longhorn.io CRDs may remain"
  mapfile -t crds < <(grep -E '\.longhorn\.io$' <<< "$all" || true)
  if [[ "${#crds[@]}" -gt 0 ]]; then k delete "${crds[@]}" --ignore-not-found --timeout="${TIMEOUT}s"; fi
}

# ns_stuck NAMESPACE: print why a namespace does not finish deleting (names only, never Secret data), then die.
ns_stuck() {
  local n="$1" r
  echo "gitops: namespace $n did not finish deleting within ${TIMEOUT}s. Conditions:" >&2
  k get namespace "$n" -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.message}{"\n"}{end}' >&2 || true
  echo "gitops: resources still holding finalizers in $n:" >&2
  for r in $(k api-resources --verbs=list --namespaced -o name 2>/dev/null | grep -v '^secrets$'); do
    k -n "$n" get "$r" --ignore-not-found -o jsonpath='{range .items[?(@.metadata.finalizers)]}{.kind}/{.metadata.name} {.metadata.finalizers}{"\n"}{end}' 2>/dev/null || true
  done >&2
  die "stopping; see docs/operations/troubleshooting.md, 'longhorn-system stuck Terminating after gitops-down'. Do not remove finalizers first."
}

cmd_status() {
  need_kubeconfig
  k -n "$NS" get applications
}

case "${1:-}" in
  keygen) cmd_keygen ;;
  up) cmd_up ;;
  down) cmd_down ;;
  status) cmd_status ;;
  *) die "usage: gitops.sh keygen | up | down | status" ;;
esac
