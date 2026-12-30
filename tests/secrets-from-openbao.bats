#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# The lab's own six Secrets come from OpenBao: their stores and ExternalSecrets, the start order, and what never goes into the store.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  G="${ROOT}/gitops"
  ALL="${BATS_TEST_TMPDIR}/all.yaml"
  # every document that may hold a store or an ExternalSecret: the directories and the chart values' extra manifests
  { yq '.' "${G}/app-db/external-secrets.yaml" "${G}/app-extra/external-secrets.yaml" "${G}/velero-extra/external-secrets.yaml"
    echo ---
    yq '.extraManifests[] | split_doc' "${G}/values/monitoring.yaml"; } >"${ALL}" 2>/dev/null || true
}
es() { yq "select(.kind == \"ExternalSecret\" and .metadata.name == \"$1\") | $2" "${ALL}"; }
keys() { es "$1" '[.spec.data[].secretKey] + (.spec.target.template.data // {} | keys) | unique | sort | join(",")'; }

@test "six ExternalSecrets give the six Secrets, with their names, keys and types" {
  [ "$(yq 'select(.kind == "ExternalSecret") | .metadata.namespace + "/" + .metadata.name' "${ALL}" | grep -v '^---' | sort | tr '\n' ' ')" = "app/app-db-backup-s3 app/app-db-credentials app/app-secrets monitoring/alertmanager-telegram monitoring/grafana-admin velero/velero-r2-credentials " ]
  [ "$(keys alertmanager-telegram)" = bot-token,chat-id ]
  [ "$(keys grafana-admin)" = admin-password,admin-user ]
  [ "$(keys app-db-credentials)" = password,username ]
  [ "$(keys app-secrets)" = DB_PASSWORD,DB_USER,STATS_PASS ]
  [ "$(es app-db-backup-s3 '.spec.target.template.data | keys | sort | join(",")')" = ACCESS_KEY_ID,ACCESS_SECRET_KEY,REGION ]
  [ "$(es velero-r2-credentials '.spec.target.template.data | keys | join(",")')" = cloud ]
  [ "$(es app-db-credentials '.spec.target.template.type')" = kubernetes.io/basic-auth ]
  [ "$(es app-db-credentials '.spec.data[] | select(.secretKey == "password") | .remoteRef.key')" = "$(es app-secrets '.spec.data[] | select(.secretKey == "DB_PASSWORD") | .remoteRef.key')" ]
}

@test "every ExternalSecret keeps its Secret: creationPolicy Orphan, deletionPolicy Retain, no label or annotation copied" {
  [ "$(yq 'select(.kind == "ExternalSecret") | .spec.target.creationPolicy + " " + .spec.target.deletionPolicy' "${ALL}" | grep -c '^Orphan Retain$')" = 6 ]
  [ "$(yq 'select(.kind == "ExternalSecret") | .spec.target.template.metadata | tag + (length | tostring)' "${ALL}" | grep -c '^!!map0$')" = 6 ]
}

@test "each namespace has one store per mount, with its own role and OpenBao's CA from the ConfigMap openbao-ca" {
  [ "$(yq 'select(.kind == "SecretStore") | .metadata.namespace + " " + .spec.provider.vault.path + " " + .spec.provider.vault.auth.kubernetes.role' "${ALL}" | grep -v '^---' | sort | tr '\n' ,)" = "app apps app-app-local," ]
  [ "$(yq 'select(.kind == "SecretStore") | .spec.provider.vault.caProvider | .type + " " + .name + " " + .key' "${ALL}" | grep -c '^ConfigMap openbao-ca ca.crt$')" = 1 ]
  # the stores of monitoring and velero are the chart secret-store's, from these values: the CA and the server are its defaults (gitops-lint reads the render)
  [ "$(yq -o=json -I=0 '.' "${G}/values/monitoring-secret-store.yaml")" = '{"kind":"openbao","openbao":{"path":"platform","role":"app-monitoring"}}' ]
  [ "$(yq -o=json -I=0 '.' "${G}/values/velero-secret-store.yaml")" = '{"kind":"openbao","openbao":{"path":"platform","role":"app-velero"}}' ]
}

@test "no store or ExternalSecret names the repository key, the unseal key, the snapshot credentials or the age key" {
  [ "$(grep -c '^kind: ExternalSecret$' "${ALL}")" = 6 ]
  run ! grep -rnE 'repo-orrery|openbao-unseal|openbao-snapshot-s3|backup-age' "${ALL}"
}

@test "sync waves: openbao and gateway in 0 with monitoring, then velero, app-db, app; the StorageClass longhorn-single is in gitops/openbao" {
  w() { yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${G}/apps/templates/$1.yaml"; }
  [ "$(w openbao) $(w gateway) $(w external-secrets) $(w monitoring) $(w velero) $(w app-db) $(w app)" = "0 0 0 0 1 2 3" ]
  [ "$(yq '.metadata.name' "${G}/openbao/storageclass.yaml")" = longhorn-single ]
  for a in openbao gateway; do
    [ "$(yq '.spec.syncPolicy.syncOptions | contains(["SkipDryRunOnMissingResource=true"])' "${G}/apps/templates/${a}.yaml")" = true ]
  done
}

@test "a store that is not ready and an ExternalSecret that is not ready each have an alert" {
  [ "$(yq 'select(.kind == "PrometheusRule") | .spec.groups[].rules[].alert' "${G}/monitors/external-secrets-rules.yaml" | grep -c 'NotReady$')" = 2 ]
}
