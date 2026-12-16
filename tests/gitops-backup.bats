#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016,SC2153 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# scripts/gitops.sh and gitops/: the backups (Barman Cloud plugin, Velero), the banner and the old variable names.
# The fixture is tests/lib/gitops-fixture.bash.

load lib/stub-path
load lib/gitops-fixture

# Backups to Cloudflare R2 through the Barman Cloud plugin (task 7). The ObjectStore and its Secret are made by `up` from the owner's
# file, never in git (the endpoint holds the account ID); the values below are unique sentinels that must never be printed or in argv.
S_DOMAIN=cloudflarestorage # spelled in parts: the no-account-host test below greps every tracked file, this one included
S_ENDPOINT="https://SENTINELacct4f1b.r2.${S_DOMAIN}.com"
S_BUCKET="sentinel-bucket-7c1e"
S_KEYID="SENTINELKEYID5d2b"
S_SECRET="SENTINELSECRET8a40"

backup_file() {
  mkdir -p "${BATS_TEST_TMPDIR}/backup"
  cat > "${ORRERY_BACKUP_S3_FILE}" <<EOS
# a comment, and a blank line below
S3_ENDPOINT=${S_ENDPOINT}

S3_BUCKET="${S_BUCKET}"
S3_ACCESS_KEY_ID=${S_KEYID}
S3_SECRET_ACCESS_KEY='${S_SECRET}'
EOS
  chmod 600 "${ORRERY_BACKUP_S3_FILE}"
}

backup_docs() {
  sed 's/^--- kubectl.*/---/' "${BATS_TEST_TMPDIR}/stdin" > "${BATS_TEST_TMPDIR}/docs.yaml"
}

@test "up without the backup file warns with ⚠, says archiving fails until it exists, and creates neither the Secret nor the ObjectStore" {
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"⚠"*"backup-s3.env"* ]]
  [[ "${output}" == *"archiving will fail until the file exists"* ]]
  [ -z "$(grep 'app-db-backup-s3\|ObjectStore' "${BATS_TEST_TMPDIR}/stdin" || true)" ]
}

@test "up with the backup file creates the Secret app-db-backup-s3 and the ObjectStore app-db-r2 in namespace app, server-side" {
  backup_file
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  backup_docs
  d="${BATS_TEST_TMPDIR}/docs.yaml"
  [ "$(yq 'select(.kind == "Secret" and .metadata.name == "app-db-backup-s3") | .metadata.namespace' "${d}")" = app ]
  [ "$(yq 'select(.metadata.name == "app-db-backup-s3") | .stringData.ACCESS_KEY_ID' "${d}")" = "${S_KEYID}" ]
  [ "$(yq 'select(.metadata.name == "app-db-backup-s3") | .stringData.ACCESS_SECRET_KEY' "${d}")" = "${S_SECRET}" ]
  [ "$(yq 'select(.metadata.name == "app-db-backup-s3") | .stringData.REGION' "${d}")" = auto ]
  [ "$(yq 'select(.kind == "ObjectStore") | .apiVersion + " " + .metadata.name + " " + .metadata.namespace' "${d}")" = "barmancloud.cnpg.io/v1 app-db-r2 app" ]
  # every apply of the file's values is server-side: no last-applied annotation can hold them
  [ -z "$(calls | grep ' apply ' | grep -v -- '--server-side' || true)" ]
}

@test "up with the backup file: not one value of the file in the output or in kubectl's argv (they reach kubectl on stdin only)" {
  backup_file
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  for v in "${S_ENDPOINT}" "${S_BUCKET}" "${S_KEYID}" "${S_SECRET}" "${S_ENDPOINT#https://}"; do
    [[ "${output}" != *"${v}"* ]]
    [[ "$(calls)" != *"${v}"* ]]
  done
  # and they did reach kubectl, on stdin
  grep -qF "${S_SECRET}" "${BATS_TEST_TMPDIR}/stdin"
  grep -qF "${S_ENDPOINT}" "${BATS_TEST_TMPDIR}/stdin"
}

@test "up refuses a backup file with mode 644, naming it, and prints no value" {
  backup_file
  chmod 644 "${ORRERY_BACKUP_S3_FILE}"
  run "${GITOPS}" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"${ORRERY_BACKUP_S3_FILE}"*600* ]]
  for v in "${S_ENDPOINT}" "${S_BUCKET}" "${S_KEYID}" "${S_SECRET}"; do [[ "${output}" != *"${v}"* ]]; done
}

@test "up names a key missing from the backup file, and prints no value" {
  backup_file
  sed -i '/S3_BUCKET/d' "${ORRERY_BACKUP_S3_FILE}"
  run "${GITOPS}" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *S3_BUCKET* ]]
  for v in "${S_ENDPOINT}" "${S_KEYID}" "${S_SECRET}"; do [[ "${output}" != *"${v}"* ]]; done
}

@test "up does not execute the backup file: it is read as KEY=value lines, never sourced" {
  backup_file
  printf 'S3_BUCKET=$(touch %s/pwned)\n' "${BATS_TEST_TMPDIR}" >> "${ORRERY_BACKUP_S3_FILE}"
  run "${GITOPS}" up
  [ ! -e "${BATS_TEST_TMPDIR}/pwned" ]
}

@test "up fails naming the plugin's CRD when it never appears, and creates no ObjectStore" {
  backup_file
  STUB_NO_OBJECTSTORE_CRD=1 run "${GITOPS}" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *objectstores.barmancloud.cnpg.io* ]]
  [ -z "$(grep 'kind: ObjectStore' "${BATS_TEST_TMPDIR}/stdin" || true)" ]
}

@test "the ObjectStore path ends in /orrery/ and the first 8 characters of the kube-system UID, and up prints that build id" {
  backup_file
  STUB_KS_UID=abcdef12-3456-7890-abcd-ef1234567890 run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  backup_docs
  [ "$(yq 'select(.kind == "ObjectStore") | .spec.configuration.destinationPath' "${BATS_TEST_TMPDIR}/docs.yaml")" = "s3://${S_BUCKET}/orrery/abcdef12" ]
  [[ "${output}" == *"build id abcdef12"* ]]
}

@test "up fails with a clear message and makes no ObjectStore when the kube-system UID is empty" {
  backup_file
  STUB_KS_UID='' run "${GITOPS}" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"kube-system"*"UID"* ]]
  [ -z "$(grep 'kind: ObjectStore' "${BATS_TEST_TMPDIR}/stdin" || true)" ]
}

@test "up applies the ObjectStore after the root Application, so the plugin Application can bring its CRD" {
  backup_file
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  s="${BATS_TEST_TMPDIR}/stdin"
  root=$(grep -n '^  name: root$' "${s}" | head -1 | cut -d: -f1)
  os=$(grep -n '^kind: ObjectStore' "${s}" | head -1 | cut -d: -f1)
  [ -n "${root}" ] && [ -n "${os}" ] && [ "${root}" -lt "${os}" ]
}

@test "up under DRY_RUN with the backup file prints no value of it" {
  backup_file
  DRY_RUN=1 run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  for v in "${S_ENDPOINT}" "${S_BUCKET}" "${S_KEYID}" "${S_SECRET}"; do [[ "${output}" != *"${v}"* ]]; done
}

@test "the ObjectStore passes kubeconform -strict against the v0.16.0 schema, so an unknown or misspelled field fails" {
  backup_file
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  backup_docs
  yq 'select(.kind == "ObjectStore")' "${BATS_TEST_TMPDIR}/docs.yaml" > "${BATS_TEST_TMPDIR}/os.yaml"
  sch=(-strict -summary -schema-location "${ROOT}/tests/fixtures/schemas/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json")
  run kubeconform "${sch[@]}" "${BATS_TEST_TMPDIR}/os.yaml"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Valid: 1"* ]]
  yq -i '.spec.configuration.s3Credentails = .spec.configuration.s3Credentials' "${BATS_TEST_TMPDIR}/os.yaml"
  run kubeconform "${sch[@]}" "${BATS_TEST_TMPDIR}/os.yaml"
  [ "${status}" -ne 0 ]
}

@test "the ObjectStore: S3 credentials from the Secret, region from it, gzip WAL and data, 7 days, the checksum workaround for S3-compatible stores" {
  backup_file
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  backup_docs
  o="$(yq 'select(.kind == "ObjectStore")' "${BATS_TEST_TMPDIR}/docs.yaml")"
  c='.spec.configuration'
  [ "$(yq "${c}.destinationPath" <<< "${o}")" = "s3://${S_BUCKET}/orrery/9f3c2a1b" ]
  [ "$(yq "${c}.endpointURL" <<< "${o}")" = "${S_ENDPOINT}" ]
  [ "$(yq "${c}.s3Credentials.accessKeyId | .name + \" \" + .key" <<< "${o}")" = "app-db-backup-s3 ACCESS_KEY_ID" ]
  [ "$(yq "${c}.s3Credentials.secretAccessKey | .name + \" \" + .key" <<< "${o}")" = "app-db-backup-s3 ACCESS_SECRET_KEY" ]
  [ "$(yq "${c}.s3Credentials.region | .name + \" \" + .key" <<< "${o}")" = "app-db-backup-s3 REGION" ]
  [ "$(yq "${c}.wal.compression + \" \" + ${c}.data.compression" <<< "${o}")" = "gzip gzip" ]
  [ "$(yq '.spec.retentionPolicy' <<< "${o}")" = 7d ]
  [ "$(yq '.spec.instanceSidecarConfiguration.env | map(.name + "=" + .value) | join(" ")' <<< "${o}")" = "AWS_REQUEST_CHECKSUM_CALCULATION=when_required AWS_RESPONSE_CHECKSUM_VALIDATION=when_required" ]
  # The sidecar runs in every instance Pod: it gets requests and a memory limit like every long-running container (records/0004-sizing.md).
  [ "$(yq -o=json -I=0 '.spec.instanceSidecarConfiguration.resources' <<< "${o}")" = '{"requests":{"cpu":"10m","memory":"64Mi"},"limits":{"memory":"512Mi"}}' ]
}

@test "barman-cloud is wave 1 (after cert-manager and cnpg, before app-db), the plugin chart 0.9.0 in cnpg-system, locked" {
  a="${ROOT}/gitops/apps/templates/barman-cloud.yaml"
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${a}")" = 1 ]
  [ "$(yq '.spec.sources[0].repoURL + " " + .spec.sources[0].chart + " " + .spec.sources[0].targetRevision' "${a}")" = "https://cloudnative-pg.github.io/charts plugin-barman-cloud 0.9.0" ]
  [ "$(yq '.spec.sources[0].helm.valueFiles[0]' "${a}")" = '$values/gitops/values/barman-cloud.yaml' ]
  [ "$(yq '.spec.destination.namespace + " " + .spec.project' "${a}")" = "cnpg-system platform" ]
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true"])' "${a}")" = true ]
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${ROOT}/gitops/apps/templates/cnpg.yaml")" -lt 1 ]
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${ROOT}/gitops/apps/templates/cert-manager.yaml")" -lt 1 ]
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${ROOT}/gitops/apps/templates/app-db.yaml")" -gt 1 ]
  grep -qE '^https://cloudnative-pg\.github\.io/charts plugin-barman-cloud 0\.9\.0 [0-9a-f]{64}$' "${ROOT}/addons/charts.lock"
}

@test "barman-cloud: two plugin replicas spread over the hostnames (hard), a PDB of minAvailable 1 from gitops/barman-cloud-extra whose selector is the chart's selector labels, as a third source" {
  v="${ROOT}/gitops/values/barman-cloud.yaml"
  [ "$(yq '.replicaCount' "${v}")" = 2 ]
  [ "$(yq '.topologySpreadConstraints | length' "${v}")" = 1 ]
  [ "$(yq '.topologySpreadConstraints[0] | .maxSkew + " " + .topologyKey + " " + .whenUnsatisfiable' "${v}")" = "1 kubernetes.io/hostname DoNotSchedule" ]
  a="${ROOT}/gitops/apps/templates/barman-cloud.yaml"
  [ "$(yq '.spec.sources | length' "${a}")" = 3 ]
  [ "$(yq '.spec.sources[2].path' "${a}")" = gitops/barman-cloud-extra ]
  f="${ROOT}/gitops/barman-cloud-extra/plugin-pdb.yaml"
  [ "$(yq '.kind + " " + .metadata.namespace + " " + .spec.minAvailable' "${f}")" = "PodDisruptionBudget cnpg-system 1" ]
  sel='.matchLabels | to_entries | sort_by(.key) | map(.key + "=" + .value) | join(",")'
  [ "$(yq ".spec.selector | ${sel}" "${f}")" = "app.kubernetes.io/instance=plugin-barman-cloud,app.kubernetes.io/name=plugin-barman-cloud" ]
  # the spread selects the same Pods as the PDB
  [ "$(yq ".topologySpreadConstraints[0].labelSelector | ${sel}" "${v}")" = "$(yq ".spec.selector | ${sel}" "${f}")" ]
  # the PDB selector against the Pods of the pinned chart's Deployment is checked by gitops-lint (render_checks), which has the chart
}

@test "barman-cloud values: both plugin images by digest, and the sidecar image is in the image policy's allowlist (the operator injects it into the instance Pods)" {
  v="${ROOT}/gitops/values/barman-cloud.yaml"
  [[ "$(yq '.image.tag' "${v}")" == v0.16.0@sha256:* ]]
  side="$(yq '.sidecarImage.tag' "${v}")"
  [[ "${side}" =~ ^v0\.16\.0@sha256:[0-9a-f]{64}$ ]]
  e="$(yq '.spec.variables[] | select(.name == "allowed") | .expression' "${ROOT}/gitops/policies/app-images.yaml")"
  [[ "${e}" == *"'repository': 'ghcr.io/cloudnative-pg/plugin-barman-cloud-sidecar:${side%@*}'"* ]]
  [[ "${e}" == *"'digest': '${side#*@}'"* ]]
  [ "$(yq '.resources.requests.memory' "${v}")" != null ]
}

@test "the egress policy for R2: toFQDNs matchPattern on 443 only, DNS visible to Cilium's proxy, the instances only" {
  f="${ROOT}/gitops/app-db/backup-network-policy.yaml"
  [ "$(yq '.apiVersion + " " + .kind + " " + .metadata.namespace' "${f}")" = "cilium.io/v2 CiliumNetworkPolicy app" ]
  [ "$(yq '.spec.endpointSelector.matchLabels["cnpg.io/cluster"]' "${f}")" = app-db ]
  [ "$(yq '[.spec.egress[].toFQDNs[]?.matchPattern] | join(",")' "${f}")" = "*.r2.cloudflarestorage.com" ]
  [ "$(yq '[.spec.egress[] | select(.toFQDNs) | .toPorts[].ports[] | .port + "/" + .protocol] | join(",")' "${f}")" = "443/TCP" ]
  # no matchName and no other FQDN key: nothing but the pattern
  [ "$(yq '[.spec.egress[].toFQDNs[]? | keys[]] | unique | join(",")' "${f}")" = matchPattern ]
  # the DNS rule that lets Cilium see the lookups, to kube-dns only
  [ "$(yq '.spec.egress[] | select(.toPorts[].rules.dns) | .toEndpoints[0].matchLabels["k8s-app"]' "${f}")" = kube-dns ]
  [ "$(yq '.spec.egress[].toPorts[].rules.dns[].matchPattern' "${f}")" = "*" ]
  # it opens nothing else: no CIDR, no entity
  [ "$(yq '[.spec.egress[] | keys[]] | unique | sort | join(",")' "${f}")" = "toEndpoints,toFQDNs,toPorts" ]
}

@test "no tracked file holds an r2.cloudflarestorage.com host with an account part" {
  cd "${ROOT}"
  run bash -c "git ls-files -z | xargs -0 grep -nIE '[0-9A-Za-z-]+\\.(eu\\.|fedramp\\.)?r2\\.cloudflarestorage\\.com' || true"
  [ -z "${output}" ]
}

@test "the kyverno cases for the plugin's sidecar: allowed at its digest, refused at another" {
  k="${ROOT}/gitops/policies/tests/kyverno-test.yaml"
  [ "$(yq '[.results[] | select(.resources[0] | test("^sidecar-"))] | length' "${k}")" = 2 ]
}

@test "down sweeps the barmancloud.cnpg.io CRDs and its final check covers them" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  [[ "$(calls | grep 'delete customresourcedefinition')" == *objectstores.barmancloud.cnpg.io* ]]
  STUB_CRD_REMAIN=1 run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *objectstores.barmancloud.cnpg.io* ]]
}

@test "the Cluster app-db archives WAL through the barman-cloud plugin, from the ObjectStore app-db-r2" {
  f="${ROOT}/gitops/app-db/cluster.yaml"
  [ "$(yq '.spec.plugins | length' "${f}")" = 1 ]
  [ "$(yq '.spec.plugins[0] | .name + " " + .isWALArchiver + " " + .parameters.barmanObjectName' "${f}")" = "barman-cloud.cloudnative-pg.io true app-db-r2" ]
  # the in-tree barmanObjectStore is deprecated in 1.30 and must not be set beside the plugin
  [ "$(yq '.spec.backup // "none"' "${f}")" = none ]
}

@test "the ScheduledBackup app-db-daily: method plugin, daily, the plugin named, owned by itself" {
  f="${ROOT}/gitops/app-db/scheduled-backup.yaml"
  [ "$(yq '.apiVersion + " " + .kind + " " + .metadata.name + " " + .metadata.namespace' "${f}")" = "postgresql.cnpg.io/v1 ScheduledBackup app-db-daily app" ]
  [ "$(yq '.spec.cluster.name + " " + .spec.method + " " + .spec.pluginConfiguration.name + " " + .spec.backupOwnerReference' "${f}")" = "app-db plugin barman-cloud.cloudnative-pg.io self" ]
  # CloudNativePG's cron has six fields (seconds first), and runs once a day: a number in each of the first three, a star for the rest
  [[ "$(yq '.spec.schedule' "${f}")" =~ ^[0-9]+\ [0-9]+\ [0-9]+\ \*\ \*\ \*$ ]]
}

@test "the restore template: a new Cluster app-db-restore recovering to a target time from app-db-r2 through the plugin, with no WAL archiver, and not synced by Argo CD" {
  f="${ROOT}/gitops/app-db/restore/cluster-restore.yaml.tmpl"
  [ -z "$(ls "${ROOT}"/gitops/app-db/restore/*.yaml 2>/dev/null || true)" ]
  # the Application reads gitops/app-db without recursing, and the template is not a .yaml
  [ "$(yq '.spec.source.directory.recurse // "no"' "${ROOT}/gitops/apps/templates/app-db.yaml")" = no ]
  c="$(yq 'select(.kind == "Cluster")' "${f}")"
  [ "$(yq '.metadata.name + " " + .metadata.namespace' <<< "${c}")" = "app-db-restore app" ]
  [ "$(yq '.spec.bootstrap.recovery.recoveryTarget.targetTime' <<< "${c}")" = __TARGET_TIME__ ]
  [ "$(yq '.spec.bootstrap.recovery.source' <<< "${c}")" = origin ]
  [ "$(yq '.spec.externalClusters[0] | .name + " " + .plugin.name + " " + .plugin.parameters.barmanObjectName + " " + .plugin.parameters.serverName' <<< "${c}")" = "origin barman-cloud.cloudnative-pg.io app-db-r2 app-db" ]
  # it must not archive into the source's path (plugin-barman-cloud issue #411)
  [ "$(yq '.spec.plugins // "none"' <<< "${c}")" = none ]
  [ -z "$(grep 'isWALArchiver' "${f}" || true)" ]
  [ "$(yq '.spec.imageName' <<< "${c}")" = "$(yq '.spec.imageName' "${ROOT}/gitops/app-db/cluster.yaml")" ]
  # the same egress as the database's, for its own Pods
  [ "$(yq -N 'select(.kind == "CiliumNetworkPolicy") | [.spec.egress[].toFQDNs[]?.matchPattern] | join(",")' "${f}" | grep .)" = "*.r2.cloudflarestorage.com" ]
}

@test "the restore template's policies select app-db-restore only, and open nothing that app-db's own policies do not (API server, DNS with the proxy rule, R2 on 443, the operator's 8000)" {
  f="${ROOT}/gitops/app-db/restore/cluster-restore.yaml.tmpl"
  p="$(yq -N 'select(.kind == "CiliumNetworkPolicy")' "${f}")"
  [ "$(yq '.spec.endpointSelector.matchLabels["cnpg.io/cluster"]' <<< "${p}")" = app-db-restore ]
  # the egress is the union of app-db's two Cilium policies: nothing else
  [ "$(yq '[.spec.egress[] | keys[]] | unique | sort | join(",")' <<< "${p}")" = "toEndpoints,toEntities,toFQDNs,toPorts" ]
  [ "$(yq '[.spec.egress[].toEntities[]?] | join(",")' <<< "${p}")" = kube-apiserver ]
  [ "$(yq -N '[.spec.egress[].toFQDNs[]?] | .[0]' <<< "${p}")" = "$(yq '[.spec.egress[].toFQDNs[]?] | .[0]' "${ROOT}/gitops/app-db/backup-network-policy.yaml")" ]
  [ "$(yq '[.spec.egress[] | select(.toFQDNs) | .toPorts[].ports[] | .port + "/" + .protocol] | join(",")' <<< "${p}")" = "443/TCP" ]
  [ "$(yq '.spec.egress[] | select(.toPorts[].rules.dns) | .toEndpoints[0].matchLabels["k8s-app"]' <<< "${p}")" = kube-dns ]
  [ "$(yq '.spec.egress[].toPorts[].rules.dns[].matchPattern' <<< "${p}")" = "*" ]
  # the ingress: the API server and the operator, on 8000 only, as app-db allows them (no clients, no Prometheus)
  [ "$(yq '[.spec.ingress[].toPorts[].ports[] | .port + "/" + .protocol] | unique | join(",")' <<< "${p}")" = "8000/TCP" ]
  [ "$(yq '[.spec.ingress[] | keys[]] | unique | sort | join(",")' <<< "${p}")" = "fromEndpoints,fromEntities,toPorts" ]
  [ "$(yq '.spec.ingress[].fromEntities[]?' <<< "${p}")" = kube-apiserver ]
  [ "$(yq '[.spec.ingress[].fromEndpoints[]?.matchLabels["k8s:io.kubernetes.pod.namespace"]] | join(",")' <<< "${p}")" = cnpg-system ]
  # the policy is removed with the Cluster: the runbook deletes both
  grep -q 'delete ciliumnetworkpolicy app-db-restore' "${ROOT}/docs/operations/operate.md"
}

# Velero (task 8 of step 7): the chart and its values are in git; the BackupStorageLocation r2 and its Secret are made by `up` from the same
# file as the ObjectStore, after the chart's CRD is there, and are never printed or in argv.
velero_docs() { sed 's/^--- kubectl.*/---/' "${BATS_TEST_TMPDIR}/stdin" > "${BATS_TEST_TMPDIR}/docs.yaml"; }

@test "up with the backup file makes the Secret velero-r2-credentials (an AWS credentials file under the key cloud) and the BackupStorageLocation r2 in namespace velero" {
  backup_file
  STUB_KS_UID=abcdef12-3456-7890-abcd-ef1234567890 run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  velero_docs
  d="${BATS_TEST_TMPDIR}/docs.yaml"
  [ "$(yq 'select(.kind == "Secret" and .metadata.name == "velero-r2-credentials") | .metadata.namespace' "${d}")" = velero ]
  [ "$(yq 'select(.metadata.name == "velero-r2-credentials") | .stringData.cloud' "${d}")" = "$(printf '[default]\naws_access_key_id=%s\naws_secret_access_key=%s' "${S_KEYID}" "${S_SECRET}")" ]
  b="$(yq 'select(.kind == "BackupStorageLocation")' "${d}")"
  [ "$(yq '.apiVersion + " " + .metadata.name + " " + .metadata.namespace + " " + .spec.provider + " " + .spec.default' <<< "${b}")" = "velero.io/v1 r2 velero aws true" ]
  [ "$(yq '.spec.objectStorage.bucket + " " + .spec.objectStorage.prefix' <<< "${b}")" = "${S_BUCKET} orrery/abcdef12/velero" ]
  [ "$(yq '.spec.credential.name + " " + .spec.credential.key' <<< "${b}")" = "velero-r2-credentials cloud" ]
  [ "$(yq '.spec.config.region + " " + .spec.config.s3ForcePathStyle + " " + .spec.config.s3Url' <<< "${b}")" = "auto true ${S_ENDPOINT}" ]
  # an empty checksumAlgorithm: the plugin's default (CRC32) checksums break on R2
  [ "$(yq '.spec.config | has("checksumAlgorithm")' <<< "${b}")" = true ]
  [ "$(yq '.spec.config.checksumAlgorithm' <<< "${b}")" = "" ]
  [ -z "$(calls | grep ' apply ' | grep -v -- '--server-side' || true)" ]
}

@test "up: not one value of the backup file is in the output or in kubectl's argv when it makes the Velero location" {
  backup_file
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  for v in "${S_ENDPOINT}" "${S_BUCKET}" "${S_KEYID}" "${S_SECRET}" "${S_ENDPOINT#https://}"; do
    [[ "${output}" != *"${v}"* ]]
    [[ "$(calls)" != *"${v}"* ]]
  done
  [[ "${output}" == *"velero"* ]]
}

@test "up waits for the BackupStorageLocation CRD before it makes the location, and names it when it never appears" {
  backup_file
  STUB_NO_VELERO_CRD=1 run "${GITOPS}" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *backupstoragelocations.velero.io* ]]
  [ -z "$(grep 'kind: BackupStorageLocation' "${BATS_TEST_TMPDIR}/stdin" || true)" ]
  [ -z "$(grep 'velero-r2-credentials' "${BATS_TEST_TMPDIR}/stdin" || true)" ]
}

@test "up without the backup file makes no Velero location and no credentials" {
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [ -z "$(grep 'BackupStorageLocation\|velero-r2-credentials' "${BATS_TEST_TMPDIR}/stdin" || true)" ]
}

@test "velero is wave 1, chart 12.2.5 from the vmware-tanzu repository in namespace velero (restricted), locked, in the platform project" {
  a="${ROOT}/gitops/apps/templates/velero.yaml"
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${a}")" = 1 ]
  [ "$(yq '.spec.sources[0].repoURL + " " + .spec.sources[0].chart + " " + .spec.sources[0].targetRevision' "${a}")" = "https://vmware-tanzu.github.io/helm-charts velero 12.2.5" ]
  [ "$(yq '.spec.destination.namespace + " " + .spec.project' "${a}")" = "velero platform" ]
  [ "$(yq '.spec.syncPolicy.managedNamespaceMetadata.labels["pod-security.kubernetes.io/enforce"]' "${a}")" = restricted ]
  grep -qE '^https://vmware-tanzu\.github\.io/helm-charts velero 12\.2\.5 [0-9a-f]{64}$' "${ROOT}/addons/charts.lock"
  p="${ROOT}/gitops/apps/templates/projects.yaml"
  grep -q 'https://vmware-tanzu.github.io/helm-charts' "${p}"
  [ "$(grep -c '^      namespace: velero$' "${p}")" = 1 ]
}

@test "velero values: both images by digest, the AWS plugin as an init container, the credentials Secret named, and the pinned plugin is the 1.14 line" {
  v="${ROOT}/gitops/values/velero.yaml"
  [[ "$(yq '.image.tag' "${v}")" =~ ^v1\.18\.[0-9]+@sha256:[0-9a-f]{64}$ ]]
  [[ "$(yq '.initContainers[0].image' "${v}")" =~ ^docker\.io/velero/velero-plugin-for-aws:v1\.14\.[0-9]+@sha256:[0-9a-f]{64}$ ]]
  [ "$(yq '.credentials.existingSecret' "${v}")" = velero-r2-credentials ]
  [ "$(yq '.initContainers[0].resources.requests.memory' "${v}")" = 32Mi ]
}

@test "down removes the velero namespace and sweeps the velero.io CRDs, and its final check covers them" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  [[ "$(calls | grep 'delete namespace velero')" == *velero* ]]
  [[ "$(calls | grep 'delete customresourcedefinition')" == *backupstoragelocations.velero.io* ]]
  STUB_CRD_REMAIN=1 run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *backupstoragelocations.velero.io* ]]
}

# banner_first OUTPUT: the banner's first line comes before the first ▶ line of the merged output (a bare ! does not fail a bats test)
banner_first() {
  local b a
  local out="$1"
  b=$(grep -n "^orrery · " <<<"${out}" | head -1 | cut -d: -f1)
  a=$(grep -n "▶" <<<"${out}" | head -1 | cut -d: -f1)
  [ -n "${b}" ] && [ -n "${a}" ] && [ "${b}" -lt "${a}" ]
}

@test "the banner comes before the first ▶ line: gitops.sh up and down" {
  unset ORRERY_BANNER_SHOWN # set when this run is itself under make scripts-check
  run "${GITOPS}" up
  banner_first "${output}"
  run "${GITOPS}" down
  banner_first "${output}"
}

@test "the old GITOPS_TIMEOUT still works as ORRERY_GITOPS_TIMEOUT_SECONDS, with the ⚠ once" {
  unset ORRERY_GITOPS_TIMEOUT_SECONDS
  GITOPS_TIMEOUT=77 run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"(up to 77s)"* ]]
  [ "$(grep -cF '⚠ GITOPS_TIMEOUT is now ORRERY_GITOPS_TIMEOUT_SECONDS; GITOPS_TIMEOUT stops working on 2027-01-15' <<<"${output}")" -eq 1 ]
}

@test "the old GITOPS_DNS_TIMEOUT still works as ORRERY_GITOPS_DNS_TIMEOUT_SECONDS, with the ⚠ once" {
  STUB_NO_COREDNS=1 STUB_DNS_NOT_READY=1 GITOPS_DNS_TIMEOUT=1 run "${GITOPS}" up
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*"kube-dns"* ]]
  [ "$(grep -cF '⚠ GITOPS_DNS_TIMEOUT is now ORRERY_GITOPS_DNS_TIMEOUT_SECONDS; GITOPS_DNS_TIMEOUT stops working on 2027-01-15' <<<"${output}")" -eq 1 ]
}

@test "the old GITOPS_REVISION still works as --revision, with the ⚠ once; both with different values stop the run, exit 2" {
  unset ORRERY_RENAMES_WARNED
  GITOPS_REVISION=feat/try run --separate-stderr "${GITOPS}" up
  [ "${status}" -eq 0 ]
  grep -qE 'targetRevision: feat/try$' "${BATS_TEST_TMPDIR}/stdin"
  [ "$(grep -cF '⚠ GITOPS_REVISION is now --revision; GITOPS_REVISION stops working on 2027-01-15' <<<"${stderr}")" -eq 1 ]
  unset ORRERY_RENAMES_WARNED
  GITOPS_REVISION=a run --separate-stderr "${GITOPS}" up --revision b
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"GITOPS_REVISION and --revision are both set, to different values; set only --revision"* ]]
  run --separate-stderr make -C "${ROOT}" -n gitops-up GITOPS_REVISION=feat/x
  [[ "${output}" == *'scripts/gitops.sh up --revision "feat/x"'* ]]
  [ "$(grep -cF '⚠ GITOPS_REVISION is now REVISION' <<<"${stderr}")" -eq 1 ]
}

# The generated database password (the `pw` of the heredoc in create_app_secrets) never reaches a command line: a stub `od` in this test's own
# directory makes the random bytes a sentinel, and the stubs record every argv in `calls` and every `-f -` stdin in `stdin`.
@test "gitops.sh up never passes the DB password in argv: no SENTINEL in any stub's recorded argv" {
  mkdir -p "${BATS_TEST_TMPDIR}/od"
  printf '#!/bin/bash\ncat >/dev/null\nprintf "%%s\\n" SENTINEL-DB-PASSWORD\n' >"${BATS_TEST_TMPDIR}/od/od"
  chmod +x "${BATS_TEST_TMPDIR}/od/od"
  stub_path "${BATS_TEST_TMPDIR}/od" "${BATS_TEST_DIRNAME}/stubs/git" "${BATS_TEST_DIRNAME}/stubs"
  run "${GITOPS}" up
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  # the Secrets were created, so the sentinel did go somewhere: to kubectl, on stdin
  grep -q 'DB_PASSWORD: SENTINEL-DB-PASSWORD' "${BATS_TEST_TMPDIR}/stdin"
  grep -q 'password: SENTINEL-DB-PASSWORD' "${BATS_TEST_TMPDIR}/stdin"
  # and never to a command line, nor to the terminal
  if grep -q 'SENTINEL' "${BATS_TEST_TMPDIR}/calls"; then
    grep 'SENTINEL' "${BATS_TEST_TMPDIR}/calls"
    false
  fi
  [[ "${output}" != *SENTINEL* ]]
}
