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
  export ORRERY_KUBECONFIG="$BATS_TEST_TMPDIR/kubeconfig"
  : > "$ORRERY_KUBECONFIG"
  export ORRERY_DEPLOY_KEY="$BATS_TEST_TMPDIR/keys/argocd-deploy-key"
  mkdir -p "$BATS_TEST_TMPDIR/keys"
  printf 'FAKE-PRIVATE-KEY-%s\n' "$(printf 'k%.0s' {1..40})" > "$ORRERY_DEPLOY_KEY"
  chmod 600 "$ORRERY_DEPLOY_KEY"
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
  calls | grep -E '^helm template argocd argo-cd --repo https://argoproj\.github\.io/argo-helm --version 9\.9\.9 '
  calls | grep -- '--namespace argocd'
  calls | grep -F "gitops/values/argocd.yaml"
}

@test "up applies Argo CD server-side with Argo CD's own field manager" {
  run "$GITOPS" up
  [ "$status" -eq 0 ]
  calls | grep -E 'apply --server-side --field-manager=argocd-controller .*-f -'
}

@test "up applies the root Application with the SSH url and the revision as helm parameters" {
  run "$GITOPS" up
  [ "$status" -eq 0 ]
  grep -qF 'git@github.com:someone/thing.git' "$BATS_TEST_TMPDIR/stdin"
  grep -qE 'value: main$' "$BATS_TEST_TMPDIR/stdin"
  [[ "$(calls)" != *"git@github.com"* ]]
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
  chart=$(calls | grep -n 'kubectl delete --ignore-not-found -f -' | head -1 | cut -d: -f1)
  ns=$(calls | grep -n 'delete namespace argocd' | head -1 | cut -d: -f1)
  [ -n "$root" ] && [ "$root" -lt "$app" ] && [ "$app" -lt "$chart" ] && [ "$chart" -lt "$ns" ]
  calls | grep -- 'delete application root.*--cascade=foreground'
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
    [ "$output" = Application ]
  done
}

@test "only the argocd Application lacks the resources finalizer" {
  for f in "$ROOT"/gitops/apps/templates/*.yaml; do
    n="$(yq '.metadata.name' "$f")"
    has="$(yq '.metadata.finalizers // [] | contains(["resources-finalizer.argocd.argoproj.io"])' "$f")"
    if [ "$n" = argocd ]; then [ "$has" = false ]; else [ "$has" = true ]; fi
  done
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true"])' "$ROOT/gitops/apps/templates/argocd.yaml")" = true ]
}
