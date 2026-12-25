#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154 # BATS_TEST_DIRNAME is bats's
# What keeps one store that cannot read from stopping root's sync: the health Argo CD gives it, and root's retry.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="${BATS_TEST_DIRNAME}/.."
  PATH="${ROOT}/.tools/bin:${PATH}"
}

@test "Argo CD calls an ExternalSecret and a SecretStore Healthy, so one that is not ready never holds back a sync wave" {
  for k in ExternalSecret SecretStore; do
    lua="$(yq ".configs.cm[\"resource.customizations.health.external-secrets.io_${k}\"]" "${ROOT}/gitops/values/argocd.yaml")"
    [[ "${lua}" == *'hs.status = "Healthy"'* ]]
  done
}

@test "a ClusterIssuer that asks OpenBao is Healthy for Argo CD, whatever its Ready says; any other one still shows its Ready" {
  lua="$(yq '.configs.cm["resource.customizations.health.cert-manager.io_ClusterIssuer"]' "${ROOT}/gitops/values/argocd.yaml")"
  [[ "${lua}" == *'if obj.spec.vault ~= nil then'*'hs.status = "Healthy"'*'return hs'*'if condition.status == "True" then'*'hs.status = "Healthy"'*'elseif condition.status == "False" then'*'hs.status = "Degraded"'* ]]
}

@test "root retries a failed sync with the newest commit, a bounded number of times, with backoff" {
  r() { yq ".spec.syncPolicy.retry$1" "${ROOT}/gitops/root.yaml"; }
  [ "$(r .limit)" = 10 ]
  [ "$(r .refresh)" = true ]
  [ "$(r .backoff.duration) $(r .backoff.factor) $(r .backoff.maxDuration)" = "30s 2 5m" ]
}
