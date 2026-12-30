#!/usr/bin/env bash
# Argo CD: installed once from here, then it manages itself and the add-ons from this repository.
#
# Why Argo CD is installed with `helm template | kubectl apply --server-side`, not `helm install`: a Helm release that
# Argo CD never updates would mislead `helm list` and invite a `helm upgrade` that fights Argo CD. The field manager is
# `argocd-controller`, the one Argo CD's own server-side-apply syncs use (ArgoCDSSAManager in argo-cd common/common.go,
# and docs/user-guide/sync-options.md, v3.6.3), so Argo CD takes over the objects without a field conflict.
# The repository URL has the owner's login in it, so it is never committed: `up` reads `git remote get-url origin`,
# turns it into the SSH form and hands it to the root Application as a helm parameter.
#
#
# The lab's own Secrets (grafana-admin, app-db-credentials, app-secrets, app-db-backup-s3, velero-r2-credentials,
# alertmanager-telegram) are made by
# External Secrets from OpenBao. `up` waits for an active OpenBao, then `scripts/openbao.sh seed` publishes OpenBao's CA to the
# namespaces and writes the values the store lacks, from the live Secrets, else the files, else at random. It never replaces one.
# The repository Secret, the unseal key and the snapshot job's R2 keys never come from OpenBao.
# The alert bot's token and chat number live in ~/.config/orrery/telegram.env, the same kind of file (docs/operations/alerts.md): optional, and
# without it no alert is sent to Telegram.
#
# The database's backups go to Cloudflare R2 through the Barman Cloud plugin. Their credentials live in ~/.config/orrery/backup-s3.env
# (mode 600; NAME=value lines S3_ENDPOINT, S3_BUCKET, S3_ACCESS_KEY_ID, S3_SECRET_ACCESS_KEY; read as text, never sourced). When it
# exists, `up` makes the ObjectStore app-db-r2 in namespace app and Velero's BackupStorageLocation from it, after the root Application (the
# plugin Application brings the ObjectStore CRD), through stdin, never printed; its keys reach OpenBao as above. Without it `up` says so: the Cluster archives WAL
# through that ObjectStore, so archiving fails until the file exists and `up` has run.
#
# Usage: scripts/gitops.sh [-q] keygen | up [--revision REV] | down | status
# Environment: GITOPS_REVISION, ORRERY_GITOPS_TIMEOUT_SECONDS, ORRERY_GITOPS_POLL_SECONDS, ORRERY_GITOPS_NUDGE_SECONDS, ORRERY_GITOPS_DNS_TIMEOUT_SECONDS, ORRERY_GITOPS_DIR, ORRERY_KUBECONFIG_FILE, ORRERY_DEPLOY_KEY_FILE, ORRERY_GRAFANA_PASSWORD_FILE, ORRERY_BACKUP_S3_FILE, ORRERY_TELEGRAM_FILE, ORRERY_OPENBAO_SH, ORRERY_OPENBAO_CA_SH
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 124 a wait ran out, 127 a tool is missing
# OpenBao's unseal key is made by `make openbao-keygen`, never by `up`, which refuses to start with neither the Secret openbao-unseal nor the
# kept copy, and warns when only the copy is missing: the Secrets above need OpenBao. `up` puts the Secret openbao-unseal back if a rebuild lost it (scripts/openbao-key.sh restore).
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
use_lib post
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  cat <<'EOS'
gitops.sh: Argo CD, installed once from here, then it manages itself and the add-ons from this repository (a lab script: it
needs the cluster and refuses to run in CI).

Usage: scripts/gitops.sh [-q] keygen | up [--revision REV] | down | status
       scripts/gitops.sh -h

Subcommands:
  keygen   write the read-only deploy key pair (ed25519, mode 600) to ~/.config/orrery; never overwrites
  up       (--revision REV: the git revision Argo CD follows, default main) install Argo CD, create the repository Secret, apply the root Application, write
           into OpenBao the lab's own values it lacks (openbao.sh seed), set up its certificate authority with the root CA of
           make openbao-ca-keygen (openbao-ca.sh install), make the ObjectStore when ~/.config/orrery/backup-s3.env exists,
           wait for Synced and Healthy and for the ExternalSecrets
  down     ask to confirm, then delete the root Application (cascade), wait for the children, then Argo CD and its namespace.
           With the deletion guard installed the confirmation is break-glass (type gitops-down, or ORRERY_BREAK_GLASS=gitops-down):
           down then removes the guard's bindings first (docs/operations/deletion-guard.md)
  status   list the Applications

DRY_RUN=1 prints each command that changes the cluster (the ▶ lines) and runs none of them; the reads still run, and `up` and
`down` do not wait. `down` asks you to type yes (ORRERY_YES=1 answers for an unattended run); with the deletion guard it is break-glass (above).

Environment:
  GITOPS_REVISION   the old name of --revision: works until 2027-01-15, with a ⚠
  ORRERY_GITOPS_TIMEOUT_SECONDS    seconds to wait (default 1200)
  ORRERY_GITOPS_POLL_SECONDS       seconds between checks (default 5)
  ORRERY_GITOPS_NUDGE_SECONDS      seconds before an ExternalSecret that is not Ready is told to read again (default 30)
  ORRERY_GITOPS_DNS_TIMEOUT_SECONDS  seconds to wait for a ready kube-dns endpoint after gitops/coredns is applied (default 120)
  ORRERY_YES=1      answer the confirmation of `down` (not the break-glass one)
  For the tests: ORRERY_GITOPS_DIR, ORRERY_KUBECONFIG_FILE, ORRERY_DEPLOY_KEY_FILE, ORRERY_GRAFANA_PASSWORD_FILE, ORRERY_BACKUP_S3_FILE, ORRERY_TELEGRAM_FILE, ORRERY_OPENBAO_SH, ORRERY_OPENBAO_CA_SH
Examples:
  make gitops-keygen
  make gitops-up REVISION=my-branch
  ORRERY_BREAK_GLASS=gitops-down make gitops-down   (with the deletion guard; without it: ORRERY_YES=1)
EOS
  help_common
}
parse_args "$@"
# renamed in task 10c: the old name works until RENAMES_END, with a ⚠
env_rename GITOPS_TIMEOUT ORRERY_GITOPS_TIMEOUT_SECONDS
env_rename GITOPS_DNS_TIMEOUT ORRERY_GITOPS_DNS_TIMEOUT_SECONDS

GITOPS_DIR="${ORRERY_GITOPS_DIR:-${REPO_ROOT}}"
readonly GITOPS_DIR
readonly DEPLOY_KEY_FILE="${ORRERY_DEPLOY_KEY_FILE:-${HOME}/.config/orrery/argocd-deploy-key}"
GRAFANA_PW="${ORRERY_GRAFANA_PASSWORD_FILE:-${HOME}/.config/orrery/grafana-admin-password}"
backup_s3_file="$(orrery_backup_s3_file)"
readonly backup_s3_file
telegram_file="$(orrery_telegram_file)"
readonly telegram_file
KUBECONFIG_FILE="${ORRERY_KUBECONFIG_FILE:-$(orrery_state_dir)/kubeconfig}"
revision=main
TIMEOUT="${ORRERY_GITOPS_TIMEOUT_SECONDS:-1200}"
POLL="${ORRERY_GITOPS_POLL_SECONDS:-5}"
NUDGE_EVERY="${ORRERY_GITOPS_NUDGE_SECONDS:-30}"
readonly NAMESPACE=argocd
FIELD_MANAGER=argocd-controller
ARGO_APP="${GITOPS_DIR}/gitops/apps/templates/argocd.yaml"
VALUES="${GITOPS_DIR}/gitops/values/argocd.yaml"
# Namespaces that `down` removes at the end; later add-ons append theirs. app goes before kyverno: its Pods are deleted while
# Kyverno's webhook (which covers only Pod CREATE and UPDATE) is still there to answer.
NAMESPACES=(argocd longhorn-system monitoring cert-manager gateway-system app cnpg-system velero kyverno openbao external-secrets deletion-guard)
# The CRD groups `up` installs through the add-ons (Longhorn, kube-prometheus-stack, cert-manager, External Secrets): `down` removes them, last.
# (The regexes match a group by its suffix, so cert-manager.io also covers acme.cert-manager.io.)
CRD_GROUPS=(longhorn.io monitoring.coreos.com cert-manager.io acme.cert-manager.io kyverno.io policies.kyverno.io reports.kyverno.io wgpolicyk8s.io postgresql.cnpg.io barmancloud.cnpg.io velero.io external-secrets.io generators.external-secrets.io)
CRD_RE='\.(longhorn\.io|monitoring\.coreos\.com|cert-manager\.io|kyverno\.io|wgpolicyk8s\.io|postgresql\.cnpg\.io|barmancloud\.cnpg\.io|velero\.io|external-secrets\.io)$'
# The final check also covers Argo CD's own CRDs: the render delete removes them, and it must have.
CHECK_GROUPS=(longhorn.io monitoring.coreos.com cert-manager.io acme.cert-manager.io kyverno.io policies.kyverno.io reports.kyverno.io wgpolicyk8s.io postgresql.cnpg.io barmancloud.cnpg.io velero.io external-secrets.io generators.external-secrets.io argoproj.io)
CHECK_RE='\.(longhorn\.io|monitoring\.coreos\.com|cert-manager\.io|kyverno\.io|wgpolicyk8s\.io|postgresql\.cnpg\.io|barmancloud\.cnpg\.io|velero\.io|external-secrets\.io|argoproj\.io)$'
# The names of the add-ons' admission webhook configurations: the final check fails on any that remains (a webhook left behind
# without its Service refuses every later create of the resources it covers). Read from the live cluster (Task 2): cert-manager-webhook
# (validating and mutating), longhorn-webhook-validator and longhorn-webhook-mutator; and Kyverno's seven validating and three mutating
# configurations, all named kyverno-*-webhook-cfg (listed live, Task 3); CloudNativePG's cnpg-validating-webhook-configuration and
# cnpg-mutating-webhook-configuration (from its chart's templates; to be confirmed on the live cluster); External Secrets' externalsecret-validate
# and secretstore-validate (its chart's templates). Later add-ons extend it.
WEBHOOK_RE='cert-manager|longhorn-webhook|kyverno|cnpg|externalsecret-validate|secretstore-validate'

openbao_copy="$(orrery_openbao_key_file)"
readonly openbao_copy
backup_identity="$(orrery_config_dir)/backup-age.key"
readonly backup_identity
use_kubeconfig "${KUBECONFIG_FILE}"
# k: a read. kc: a call that changes something: printed (▶) and run; under DRY_RUN a piped manifest is drained and nothing runs.
# kcw: the same for a verb that waits (wait, rollout status, delete, which waits for the object to go): no request timeout, the verb has its own --timeout.
k() { run_read "${KC[@]}" "$@"; }
run_kubectl() {
  local -n _argv="$1"
  shift
  run "${_argv[@]}" "$@" || return $?
  if dry && [[ " $* " == *" -f - "* ]]; then cat >/dev/null; fi
}
kc() { run_kubectl KC "$@"; }
kcw() { run_kubectl KCW "$@"; }

need_kubeconfig() { need_file "${KUBECONFIG_FILE}" "" "run: make up"; }

# The chart reference of Argo CD itself, read from its Application: "<repo-url> <chart> <version>".
chart_ref() { yq '.spec.sources[] | select(.chart) | .repoURL + " " + .chart + " " + .targetRevision' "${ARGO_APP}"; }

# fetch_chart: pull Argo CD's chart archive and check it against addons/charts.lock; dies (before anything is applied)
# on a missing lock line or a sha256 mismatch. Sets ARCHIVE.
fetch_chart() {
  local url chart ver
  read -r url chart ver < <(chart_ref)
  # standard S52: a chart archive can pass 100 MB, so it stays under TMPDIR, not in the small $XDG_RUNTIME_DIR tmpfs
  WORK="$(make_private_dir "${TMPDIR:-/tmp}")"
  cleanup_add "${WORK}"
  ARCHIVE="$("${here}/addons.sh" --repo-root "${GITOPS_DIR}" fetch "${url}" "${chart}" "${ver}" "${WORK}")" || exit 1
}

# argocd_render: the same render Argo CD makes (release argocd, namespace argocd, the values in this repository),
# from the verified archive.
argocd_render() {
  run_read helm template argocd "${ARCHIVE}" --namespace "${NAMESPACE}" \
    --kube-version "$(tr -d '[:space:]' <"${GITOPS_DIR}/image/kubernetes-version")" -f "${VALUES}"
}

# apply_ssa: server-side apply, so no last-applied-configuration annotation is written (the repository Secret holds
# the deploy key). Our own field manager: Argo CD's apply of the same objects later is not a conflict.
apply_ssa() { kc apply --server-side --field-manager=orrery-gitops -f -; }
# apply_ssa_force: only for the AppProjects. argocd-server creates the `default` project at startup and owns its spec
# fields, so taking it over (restricted) needs --force-conflicts.
apply_ssa_force() { kc apply --server-side --force-conflicts --field-manager=orrery-gitops -f -; }

# ssh_url: git@github.com:<owner>/<repo>.git from whatever form origin has.
ssh_url() {
  local u p
  u="$(git -C "${GITOPS_DIR}" remote get-url origin)" || die "no origin remote in ${GITOPS_DIR}"
  case "${u}" in
    git@github.com:*) p="${u#git@github.com:}" ;;
    ssh://git@github.com/*) p="${u#ssh://git@github.com/}" ;;
    https://github.com/*) p="${u#https://github.com/}" ;;
    *) die "origin is not a github.com URL" ;;
  esac
  echo "git@github.com:${p%.git}.git"
}

check_key() { need_secret_file "${DEPLOY_KEY_FILE}" "the deploy key; run: make gitops-keygen"; }

# check_grafana_pw: the password file, when it exists, must be mode 600 (openbao.sh seed makes it when it needs a new password).
check_grafana_pw() {
  [[ ! -e "${GRAFANA_PW}" ]] || need_secret_file "${GRAFANA_PW}" "the Grafana admin password file"
}

# app_namespace: the namespace app, with the labels the policies Application sets as well (restricted Pod Security), so the Secrets
# have a place to live before that Application syncs; Argo CD adopts it.
app_namespace() {
  printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: app\n  labels:\n'
  printf '    pod-security.kubernetes.io/%s: restricted\n' enforce audit warn
}

# backup_objectstore: see the header. The file is read line by line as NAME=value (an optional pair of quotes around the value is
# dropped), never sourced, so nothing in it runs. The values stay in the associative array BK and in the environment of the one yq
# command that needs each; they reach kubectl on stdin only, and what kubectl prints back is masked before it is shown.
BACKUP_CRD=objectstores.barmancloud.cnpg.io
# apply_masked: apply_ssa with its output held back and every value of the file replaced by *** in it; shown on failure and under DRY_RUN.
apply_masked() {
  local out rc=0 v
  out="$(apply_ssa 2>&1)" || rc=$?
  for v in "${BK[@]}"; do out="${out//"${v}"/***}"; done
  if [[ "${rc}" -ne 0 ]] || dry; then printf '%s\n' "${out}" >&2; fi
  return "${rc}"
}
# The ObjectStore, field by field as the CRD of plugin v0.16.0 has them (tests/fixtures/schemas/objectstore_v1.json, kubeconform -strict).
# The two AWS_* variables are the plugin docs' workaround for S3-compatible stores (web/docs/object_stores.md, "checksum"): without them
# the SDK's default checksums are refused by R2. The sidecar runs in every instance Pod, so it gets requests and a memory limit like every
# long-running container (records/0004-sizing.md). Measured in the restore drill of 2026-12-10 (records/0010-point-in-time-restore.md): steady
# about 52 MiB with page cache; peak 175 MiB on the standby that ran the base backup (cgroup memory.peak: Prometheus's 30 s scrape missed
# it); CPU p95 7m, bursts about 100m (no CPU limit). Request = 1.1 x the steady figure, rounded up; the limit is 2.9x the peak, because the
# peak was measured on a tiny database. Re-measure when the database grows.
# The archive path holds the build id (the first 8 characters of the kube-system UID, which changes only when the cluster is rebuilt):
# a new app-db after `make down` and `make up` would meet the previous build's WAL under one fixed path, and CloudNativePG and the
# plugin refuse a first WAL into a non-empty archive ("Expected empty archive"). Never skip that check
# (cnpg.io/skipEmptyWalArchiveCheck) and never delete in the bucket: older builds' paths stay, for restores.
backup_objectstore_yaml() {
  S3_ENDPOINT="${BK[S3_ENDPOINT]}" S3_BUCKET="${BK[S3_BUCKET]}" BUILD_ID="${build_id}" yq -n '
    .apiVersion = "barmancloud.cnpg.io/v1" | .kind = "ObjectStore" | .metadata.name = "app-db-r2" | .metadata.namespace = "app" |
    .spec.retentionPolicy = "7d" |
    .spec.configuration.destinationPath = "s3://" + strenv(S3_BUCKET) + "/orrery/" + strenv(BUILD_ID) |
    .spec.configuration.endpointURL = strenv(S3_ENDPOINT) |
    .spec.configuration.s3Credentials.accessKeyId = {"name": "app-db-backup-s3", "key": "ACCESS_KEY_ID"} |
    .spec.configuration.s3Credentials.secretAccessKey = {"name": "app-db-backup-s3", "key": "ACCESS_SECRET_KEY"} |
    .spec.configuration.s3Credentials.region = {"name": "app-db-backup-s3", "key": "REGION"} |
    .spec.configuration.wal.compression = "gzip" | .spec.configuration.data.compression = "gzip" |
    .spec.instanceSidecarConfiguration.resources = {"requests": {"cpu": "10m", "memory": "64Mi"}, "limits": {"memory": "512Mi"}} |
    .spec.instanceSidecarConfiguration.env = [
      {"name": "AWS_REQUEST_CHECKSUM_CALCULATION", "value": "when_required"},
      {"name": "AWS_RESPONSE_CHECKSUM_VALIDATION", "value": "when_required"}]'
}
# backup_velero: Velero's side of the same file (step 7): the BackupStorageLocation r2 in namespace velero, at <bucket>/orrery/<build id>/velero. Not in git (the endpoint holds the account ID, the path the
# build id). The Application velero brings the namespace and the CRD, so this waits for the CRD, as backup_objectstore does for its own.
# checksumAlgorithm "": the AWS plugin (v1.14.5, object_store.go: validChecksumAlg accepts "") defaults to CRC32 and attaches it to every upload,
# which R2 refuses; an empty value attaches none. Needs BK and build_id.
VELERO_CRD=backupstoragelocations.velero.io
velero_location_yaml() {
  S3_ENDPOINT="${BK[S3_ENDPOINT]}" S3_BUCKET="${BK[S3_BUCKET]}" BUILD_ID="${build_id}" yq -n '
    .apiVersion = "velero.io/v1" | .kind = "BackupStorageLocation" | .metadata.name = "r2" | .metadata.namespace = "velero" |
    .spec.provider = "aws" | .spec.default = true | .spec.accessMode = "ReadWrite" |
    .spec.objectStorage.bucket = strenv(S3_BUCKET) | .spec.objectStorage.prefix = "orrery/" + strenv(BUILD_ID) + "/velero" |
    .spec.credential = {"name": "velero-r2-credentials", "key": "cloud"} |
    .spec.config = {"region": "auto", "s3ForcePathStyle": "true", "s3Url": strenv(S3_ENDPOINT), "checksumAlgorithm": ""}'
}
backup_velero() {
  if ! dry; then
    local deadline=$((SECONDS + TIMEOUT))
    until [[ -n "$(k get crd "${VELERO_CRD}" --ignore-not-found -o name)" ]]; do
      [[ "${SECONDS}" -lt "${deadline}" ]] ||
        die "the CRD ${VELERO_CRD} did not appear within ${TIMEOUT}s: the velero Application brings it (kubectl -n argocd get application velero); run up again once it is Synced to make the location"
      nudge_due
      sleep "${POLL}"
    done
    kcw wait --for=condition=Established --timeout="${TIMEOUT}s" "crd/${VELERO_CRD}"
  fi
  step "making the BackupStorageLocation r2 in namespace velero from ${backup_s3_file} (not printed)"
  velero_location_yaml | apply_masked
  ok "made the BackupStorageLocation r2 (<bucket>/orrery/${build_id}/velero) in namespace velero (not printed)"
}
backup_objectstore() {
  if [[ ! -e "${backup_s3_file}" ]]; then
    info "${G_WARN} $(display_path "${backup_s3_file}") does not exist: no ObjectStore is made and no R2 key goes into OpenBao, so WAL archiving will fail until the file exists and up has run again (docs/operations/build.md)"
    return 0
  fi
  need_secret_file "${backup_s3_file}" "the R2 credentials for the database backups"
  backup_read
  build_id="$(k get namespace kube-system -o jsonpath='{.metadata.uid}')" || die "could not read the kube-system namespace UID, the source of the build id in the backup path"
  build_id="${build_id:0:8}"
  [[ -n "${build_id}" ]] || die "the kube-system namespace UID is empty, so there is no build id for the backup path (s3://<bucket>/orrery/<build id>)"
  info "backup build id ${build_id}: WAL and base backups go to <bucket>/orrery/${build_id}"
  step "making the ObjectStore app-db-r2 from ${backup_s3_file} (not printed)"
  app_namespace | apply_ssa
  if ! dry; then
    local deadline=$((SECONDS + TIMEOUT))
    until [[ -n "$(k get crd "${BACKUP_CRD}" --ignore-not-found -o name)" ]]; do
      [[ "${SECONDS}" -lt "${deadline}" ]] ||
        die "the CRD ${BACKUP_CRD} did not appear within ${TIMEOUT}s: the barman-cloud Application brings it (kubectl -n argocd get application barman-cloud). Run up again once the Application is Synced to make the ObjectStore"
      nudge_due
      sleep "${POLL}"
    done
    kcw wait --for=condition=Established --timeout="${TIMEOUT}s" "crd/${BACKUP_CRD}"
  fi
  backup_objectstore_yaml | apply_masked
  ok "made the ObjectStore app-db-r2 in namespace app (not printed)"
  backup_velero
}

# need_openbao_key: without an unseal key OpenBao cannot start, and the lab's own Secrets come from it: up stops before it changes anything.
# The Secret openbao-unseal in the cluster is enough; else the kept copy is put back later (openbao_key).
need_openbao_key() {
  local have
  [[ ! -e "${openbao_copy}" ]] || return 0
  have="$(k -n openbao get secret openbao-unseal --ignore-not-found -o name)" || die "cannot read the namespace openbao"
  [[ -n "${have}" ]] ||
    die "OpenBao has no unseal key: the lab's own Secrets come from OpenBao. Make one with make openbao-keygen (or bring back your copy), then run up again (docs/operations/openbao.md). Nothing was applied"
  info "${G_WARN} the unseal key is in the cluster, but its kept copy $(display_path "${openbao_copy}") is missing: if this cluster is lost, no snapshot of OpenBao can be opened. Bring your copy back (docs/operations/openbao.md)"
}

# openbao_key: the unseal Secret, put back from the kept copy when a rebuild lost it (before the root Application, so the Pods start).
openbao_key() {
  local have
  have="$(k -n openbao get secret openbao-unseal --ignore-not-found -o name)" || die "cannot read the namespace openbao"
  [[ -z "${have}" ]] || return 0
  if dry; then
    info "DRY_RUN: would put the kept unseal key back (scripts/openbao-key.sh restore)"
    return 0
  fi
  ORRERY_ENV="${ORRERY_ENV}" ORRERY_KUBECONFIG_FILE="${KUBECONFIG_FILE}" "${here}/openbao-key.sh" restore || die "the unseal key was not put back"
}

# check_s3_files: the two bucket files are read and checked before anything is applied, so up never stops half way for them. OpenBao's
# bucket must not be the database backups' bucket: its lock would refuse the deletions of the backup scripts.
check_s3_files() {
  local db='' file endpoint
  if [[ -e "${backup_s3_file}" ]]; then
    need_secret_file "${backup_s3_file}" "the R2 credentials for the database backups"
    backup_read
    endpoint="${BK[S3_ENDPOINT],,}"
    db="${endpoint%/} ${BK[S3_BUCKET]}"
  fi
  file="$(orrery_openbao_snapshot_s3_file)"
  [[ -e "${file}" ]] || return 0
  need_secret_file "${file}" "the R2 credentials for OpenBao's snapshots"
  need_secret_file "${backup_identity}" "make backup-keygen, or your copy from the password manager"
  need_cmd age-keygen
  backup_read "${file}"
  age-keygen -y "${backup_identity}" >/dev/null || die "cannot read the recipient of $(display_path "${backup_identity}")"
  endpoint="${BK[S3_ENDPOINT],,}"
  [[ "${endpoint%/} ${BK[S3_BUCKET]}" != "${db}" ]] ||
    die "$(display_path "${file}") names the same bucket at the same endpoint as $(display_path "${backup_s3_file}") (not shown): give OpenBao a bucket of its own (docs/operations/openbao.md, \"Set up the bucket\"). Nothing was applied"
}

# openbao_snapshot_secret: the Secret openbao/openbao-snapshot-s3 for the CronJob openbao-snapshot, from the owner's file (read as
# NAME=value, never sourced) with the build id and the public recipient of backup-age.key. The private key never leaves this computer.
openbao_snapshot_secret() {
  local file identity="${backup_identity}" recipient
  file="$(orrery_openbao_snapshot_s3_file)"
  if [[ ! -e "${file}" ]]; then
    info "${G_WARN} $(display_path "${file}") does not exist: no Secret openbao-snapshot-s3 is made, so no snapshot of OpenBao leaves the cluster and the alert OpenBaoSnapshotMissing fires (docs/operations/openbao.md, \"Snapshots\")"
    return 0
  fi
  need_secret_file "${file}" "the R2 credentials for OpenBao's snapshots"
  need_secret_file "${identity}" "make backup-keygen, or your copy from the password manager"
  need_cmd age-keygen
  backup_read "${file}"
  recipient="$(age-keygen -y "${identity}")" || die "cannot read the recipient of $(display_path "${identity}")"
  build_id="$(k get namespace kube-system -o jsonpath='{.metadata.uid}')" || die "could not read the kube-system namespace UID, the source of the build id in the snapshot path"
  build_id="${build_id:0:8}"
  [[ -n "${build_id}" ]] || die "the kube-system namespace UID is empty, so there is no build id for the snapshot path"
  printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: openbao\n  labels:\n    pod-security.kubernetes.io/enforce: restricted\n' | apply_ssa
  S3_ENDPOINT="${BK[S3_ENDPOINT]}" S3_BUCKET="${BK[S3_BUCKET]}" S3_ACCESS_KEY_ID="${BK[S3_ACCESS_KEY_ID]}" S3_SECRET_ACCESS_KEY="${BK[S3_SECRET_ACCESS_KEY]}" \
    BUILD_ID="${build_id}" AGE_RECIPIENT="${recipient}" yq -n '
    .apiVersion = "v1" | .kind = "Secret" | .metadata.name = "openbao-snapshot-s3" | .metadata.namespace = "openbao" | .type = "Opaque" |
    .metadata.labels["velero.io/exclude-from-backup"] = "true" |
    .stringData.S3_ENDPOINT = strenv(S3_ENDPOINT) | .stringData.S3_BUCKET = strenv(S3_BUCKET) |
    .stringData.S3_ACCESS_KEY_ID = strenv(S3_ACCESS_KEY_ID) | .stringData.S3_SECRET_ACCESS_KEY = strenv(S3_SECRET_ACCESS_KEY) |
    .stringData.BUILD_ID = strenv(BUILD_ID) | .stringData.AGE_RECIPIENT = strenv(AGE_RECIPIENT)' | apply_masked
  ok "made the Secret openbao/openbao-snapshot-s3 (not printed): snapshots go to <bucket>/openbao/${build_id}/"
}

# check_openbao_ca: the root CA's two files, before anything is applied. The Gateway's certificate comes from OpenBao, so without the root
# the Gateway would never get one: up stops, as it does with the key alone. The certificate alone is right for a key that is kept away:
# install says when it needs it.
check_openbao_ca() {
  local half
  [[ -e "$(orrery_openbao_ca_cert_file)" || -e "$(orrery_openbao_ca_key_file)" ]] ||
    die "there is no root CA on this computer, and the Gateway's certificate comes from it through OpenBao: make openbao-ca-keygen (or bring back your copies), then run up again (docs/operations/openbao.md). Nothing was applied" 2
  half="$(orrery_openbao_ca_half)" || return 0
  [[ -e "$(orrery_openbao_ca_cert_file)" ]] || die "${half}. Nothing was applied" 2
  info "${G_WARN} only the root certificate is here. If you keep its key away on purpose, a running cluster needs nothing; a new or rebuilt one needs the key now. Else ${half}"
}

# openbao_authority: scripts/openbao-ca.sh install, so OpenBao can sign the lab's certificates. The issuer orrery-ca becomes Ready with it,
# and the Gateway gets its certificate.
openbao_authority() {
  if dry; then
    info "DRY_RUN: would set up OpenBao's certificate authority (scripts/openbao-ca.sh install)"
    return 0
  fi
  ORRERY_ENV="${ORRERY_ENV}" ORRERY_KUBECONFIG_FILE="${KUBECONFIG_FILE}" "${ORRERY_OPENBAO_CA_SH:-${here}/openbao-ca.sh}" install ||
    die "OpenBao's certificate authority was not set up (see above); run make openbao-ca-install after the cause is fixed"
}

# openbao_values: wait for an active OpenBao, then openbao.sh seed publishes its CA and writes what the store lacks. It runs right after
# the root Application: the Applications that need the Secrets wait for them, and root waits for those Applications.
openbao_values() {
  if dry; then
    info "DRY_RUN: would publish OpenBao's CA and write the values OpenBao lacks (scripts/openbao.sh seed)"
    return 0
  fi
  step "waiting for an active OpenBao (up to ${TIMEOUT}s)"
  local deadline=$((SECONDS + TIMEOUT))
  until [[ -n "$(k -n openbao get pods -l openbao-active=true -o name 2>/dev/null)" && -n "$(k -n openbao get secret openbao-tls --ignore-not-found -o name 2>/dev/null)" ]]; do
    [[ "${SECONDS}" -lt "${deadline}" ]] ||
      die "no active OpenBao after ${TIMEOUT}s (sealed or absent? kubectl -n openbao get pods): no value was written; run up again once it is active"
    sleep "${POLL}"
  done
  ORRERY_ENV="${ORRERY_ENV}" ORRERY_KUBECONFIG_FILE="${KUBECONFIG_FILE}" ORRERY_GRAFANA_PASSWORD_FILE="${GRAFANA_PW}" ORRERY_BACKUP_S3_FILE="${backup_s3_file}" ORRERY_TELEGRAM_FILE="${telegram_file}" \
    "${ORRERY_OPENBAO_SH:-${here}/openbao.sh}" seed || die "the values were not written into OpenBao (see above); the existing Secrets are unchanged"
}

# protect_openbao_claims: the deletion guard's label on OpenBao's volume claims. The StatefulSet's claim template cannot take it without
# replacing the StatefulSet, so it goes on the claims themselves, on every run: a claim made since the last one gets it then.
protect_openbao_claims() {
  local out
  if ! out="$(kc -n openbao label persistentvolumeclaims -l app.kubernetes.io/name=openbao lodestar-platform.github.io/protected=true --overwrite)"; then
    warn "OpenBao's claims are not labelled as protected; run up again (docs/operations/deletion-guard.md)"
  elif [[ -n "${out}" ]]; then
    printf '%s\n' "${out}"
  else
    dry || warn "no volume claim of OpenBao was found, so none is labelled as protected (docs/operations/deletion-guard.md)"
  fi
}

# The ExternalSecrets up waits for, as namespace/name. The two of R2 and the alert bot's only with the file that holds their values.
expected_secrets() {
  printf '%s\n' monitoring/grafana-admin app/app-db-credentials app/app-secrets
  [[ ! -e "${backup_s3_file}" ]] || printf '%s\n' app/app-db-backup-s3 velero/velero-r2-credentials
  [[ ! -e "${telegram_file}" ]] || printf '%s\n' monitoring/alertmanager-telegram
}
# secrets_not_ready: each expected ExternalSecret that is not Ready, as "namespace/name".
secrets_not_ready() {
  local have n
  have="$(k get externalsecrets.external-secrets.io -A --ignore-not-found -o 'jsonpath={range .items[*]}{.metadata.namespace}/{.metadata.name} {.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null)" || have=''
  while read -r n; do
    grep -qxF "${n} True" <<<"${have}" || echo "${n}"
  done < <(expected_secrets)
}
# nudge_secrets NAMESPACE/NAME...: External Secrets backs off for minutes after a failed read; a new annotation makes it read now.
nudge_secrets() {
  local n
  for n in "$@"; do
    kc -n "${n%/*}" annotate secretstore.external-secrets.io openbao "orrery/force-sync=${SECONDS}" --overwrite >/dev/null 2>&1 || true
    kc -n "${n%/*}" annotate externalsecret.external-secrets.io "${n#*/}" "force-sync=${SECONDS}" --overwrite >/dev/null 2>&1 || true
  done
}
# nudge_due: at most every NUDGE_EVERY seconds, those that are not Ready again. One nudge can come before its store is Ready, and is then lost.
nudged=0
nudge_due() {
  ((SECONDS - nudged >= NUDGE_EVERY)) || return 0
  nudged="${SECONDS}"
  # shellcheck disable=SC2046 # the names hold no space
  nudge_secrets $(secrets_not_ready)
}

# Application names we expect: root and one per template.
expected_apps() { {
  echo root
  local f
  for f in "${GITOPS_DIR}"/gitops/apps/templates/*.yaml; do yq 'select(.kind == "Application") | .metadata.name' "${f}"; done
} | grep -v -e '^---$' -e '^$' | sort -u; }

apps() { k -n "${NAMESPACE}" get applications -o jsonpath='{range .items[*]}{.metadata.name} {.status.sync.status} {.status.health.status}{"\n"}{end}'; }

# not_ready: print each expected Application that is missing or is not Synced and Healthy, as "name (sync/health)".
not_ready() {
  local have n s h
  have="$(apps)"
  while read -r n; do
    read -r _ s h < <(grep -E "^${n} " <<<"${have}" || echo "${n} missing missing")
    [[ "${s}" == Synced && "${h}" == Healthy ]] || echo "${n} (${s:-unknown}/${h:-unknown})"
  done < <(expected_apps)
}

cmd_keygen() {
  [[ ! -e "${DEPLOY_KEY_FILE}" && ! -e "${DEPLOY_KEY_FILE}.pub" ]] || die "$(display_path "${DEPLOY_KEY_FILE}") already exists; not overwriting it"
  run_banner "gitops keygen"
  banner "gitops keygen" "the read-only deploy key"
  need_cmd ssh-keygen
  (
    umask 077
    dry || mkdir -p "$(dirname "${DEPLOY_KEY_FILE}")"
    run ssh-keygen -q -t ed25519 -N '' -C orrery-argocd -f "${DEPLOY_KEY_FILE}"
  )
  dry || chmod 600 "${DEPLOY_KEY_FILE}"
  ok "wrote $(display_path "${DEPLOY_KEY_FILE}") (mode 600) and $(display_path "${DEPLOY_KEY_FILE}").pub; add the public key to the repository as a read-only deploy key (docs/operations/setup.md)"
  summary "deploy key written"
}

# repo_secret: the repository Secret, built on stdout. The key is base64-encoded straight from the file: it is never in
# argv, a variable or a temp file.
repo_secret() {
  cat <<EOS
apiVersion: v1
kind: Secret
metadata:
  name: repo-orrery
  namespace: ${NAMESPACE}
  labels:
    argocd.argoproj.io/secret-type: repository
type: Opaque
stringData:
  type: git
  url: "$1"
data:
EOS
  printf '  sshPrivateKey: '
  base64 -w0 <"${DEPLOY_KEY_FILE}"
  echo
}

# bootstrap_coredns: a fresh cluster has no CoreDNS (Talos's coreDNS is disabled, gitops/coredns owns it), and Argo CD's repo-server cannot
# resolve github.com without it, so Argo CD could never deploy it. When the Deployment is missing, apply gitops/coredns once with Argo CD's own
# server-side apply field manager (argocd-controller: argo-cd v3.6.3 common/common.go ArgoCDSSAManager, used by controller/sync.go), so the
# Application coredns adopts the objects without a conflict. When it exists nothing is changed and nothing is printed.
bootstrap_coredns() {
  local have wait_s="${ORRERY_GITOPS_DNS_TIMEOUT_SECONDS:-120}" deadline ready
  have="$(k -n kube-system get deployment coredns --ignore-not-found -o name)" || die "cannot read the CoreDNS Deployment"
  [[ -z "${have}" ]] || return 0
  step "bootstrapping CoreDNS from gitops/coredns: a fresh cluster has none, and Argo CD cannot reach the repository without DNS"
  kc apply --server-side --field-manager="${FIELD_MANAGER}" -f "${GITOPS_DIR}/gitops/coredns/"
  dry && return 0
  deadline=$((SECONDS + wait_s))
  while :; do
    ready="$(k -n kube-system get endpointslices -l kubernetes.io/service-name=kube-dns -o jsonpath='{range .items[*].endpoints[*]}{.conditions.ready}{"\n"}{end}' | grep -c '^true$' || true)"
    [[ "${ready:-0}" -ge 1 ]] && break
    if [[ "${SECONDS}" -ge "${deadline}" ]]; then
      err "${G_FAIL} no ready kube-dns endpoint ${wait_s}s after applying gitops/coredns (kubectl -n kube-system get pods -l k8s-app=kube-dns)"
      exit 1
    fi
    sleep "${POLL}"
  done
  ok "bootstrapped CoreDNS: ${ready} ready kube-dns endpoint(s); Argo CD adopts the objects through the coredns Application"
}

# export_ca: the CA certificates to the state dir, by scripts/ca.sh export (the same code as make ca-export), once the issuer exists: a rebuild
# makes a new CA, so the file from the last build would fail every client. Under DRY_RUN it only says so.
export_ca() {
  k get clusterissuer orrery-ca >/dev/null 2>&1 || {
    info "no ClusterIssuer orrery-ca yet: the CA file is not refreshed (make ca-export, once the gateway Application is Healthy)"
    return 0
  }
  if dry; then
    info "DRY_RUN: would write the CA certificates (scripts/ca.sh export)"
    return 0
  fi
  ORRERY_ENV="${ORRERY_ENV}" ORRERY_KUBECONFIG_FILE="${KUBECONFIG_FILE}" "${here}/ca.sh" export || warn "the CA file was not refreshed: run make ca-export"
}

cmd_up() {
  run_banner "gitops up"
  env_lock gitops-up
  banner "gitops up" "Argo CD, then the root Application (revision ${revision})"
  check_key
  check_grafana_pw
  check_s3_files
  check_openbao_ca
  need_kubeconfig
  local url root
  url="$(ssh_url)"
  # make up can return before the API server answers.
  local api_deadline=$((SECONDS + TIMEOUT))
  until k get --raw /readyz >/dev/null 2>&1; do
    [[ "${SECONDS}" -lt "${api_deadline}" ]] || die "the API server did not answer /readyz within ${TIMEOUT}s (is the cluster up? see docs/operations/troubleshooting.md)"
    sleep "${POLL}"
  done
  need_openbao_key
  bootstrap_coredns
  fetch_chart
  step "installing Argo CD $(chart_ref | cut -d' ' -f3), following revision ${revision}"
  printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n' "${NAMESPACE}" | apply_ssa
  argocd_render | kc apply --server-side --field-manager="${FIELD_MANAGER}" -f -
  kcw wait --for=condition=Established --timeout="${TIMEOUT}s" crd/applications.argoproj.io
  kcw -n "${NAMESPACE}" rollout status statefulset/argocd-application-controller --timeout="${TIMEOUT}s"
  kcw -n "${NAMESPACE}" rollout status deployment --timeout="${TIMEOUT}s" argocd-server argocd-repo-server
  repo_secret "${url}" | apply_ssa
  openbao_key
  # The AppProjects first: the root Application is in the platform project, which must exist before it.
  run_read helm template root "${GITOPS_DIR}/gitops/apps" --show-only templates/projects.yaml \
    --set-string "repoURL=${url}" --set-string "targetRevision=${revision}" | apply_ssa_force
  root="$(U="${url}" R="${revision}" E="${ORRERY_ENV}" yq '
    .spec.source.repoURL = strenv(U) | .spec.source.targetRevision = strenv(R) |
    .spec.source.helm.parameters = [{"name": "repoURL", "value": strenv(U)}, {"name": "targetRevision", "value": strenv(R)}, {"name": "env", "value": strenv(E)}]' "${GITOPS_DIR}/gitops/root.yaml")"
  apply_ssa <<<"${root}"
  openbao_values
  protect_openbao_claims
  openbao_authority
  # at once: External Secrets backs off after its failed reads, and the later add-ons wait for these Secrets
  # shellcheck disable=SC2046 # the names hold no space
  dry || nudge_secrets $(expected_secrets)
  nudged="${SECONDS}"
  backup_objectstore
  openbao_snapshot_secret
  local deadline=$((SECONDS + TIMEOUT)) bad unread
  if dry; then
    summary "DRY_RUN: nothing was applied, so nothing to wait for"
    return 0
  fi
  step "waiting for every Application to be Synced and Healthy and every ExternalSecret Ready (up to ${TIMEOUT}s)"
  while :; do
    bad="$(not_ready)"
    unread="$(secrets_not_ready)"
    [[ -z "${unread}" ]] || nudge_due
    [[ -z "${unread}" ]] || bad+="${bad:+$'\n'}ExternalSecret ${unread//$'\n'/$'\n'ExternalSecret }"
    [[ -n "${bad}" ]] || {
      ok "every Application is Synced and Healthy"
      step "post-check: the root Application synced the revision the remote shows"
      post::gitops_up "${url}" "${revision}" "${DEPLOY_KEY_FILE}" || summary
      export_ca
      summary "Argo CD is up and every Application is Synced and Healthy"
      return 0
    }
    [[ "${SECONDS}" -lt "${deadline}" ]] || break
    sleep "${POLL}"
  done
  err "not Synced and Healthy after ${TIMEOUT}s:"
  echo "  ${bad//$'\n'/$'\n  '}" >&2
  exit 1
}

# remove_external_secrets: the ExternalSecrets and stores go first, while the operator that may hold finalizers on them still runs. Their
# Secrets stay (Orphan, Retain) until their namespaces go. Argo CD would write them again, so root's and its children's automated sync
# goes first. Every step only warns: the teardown of an unhealthy cluster still ends.
remove_external_secrets() {
  local crd app
  crd="$(k get crd externalsecrets.external-secrets.io --ignore-not-found -o name)" || die "cannot read the CRDs; not deleting anything"
  [[ -n "${crd}" ]] || return 0
  for app in root monitoring velero app-db app; do
    [[ -z "$(k -n "${NAMESPACE}" get application "${app}" --ignore-not-found -o name)" ]] ||
      kc -n "${NAMESPACE}" patch application "${app}" --type=merge -p '{"spec":{"syncPolicy":{"automated":null}}}' || warn "could not stop the sync of ${app}"
  done
  kcw delete externalsecrets.external-secrets.io,secretstores.external-secrets.io --all -A --ignore-not-found --timeout=60s && return 0
  # The operator or its webhook does not answer: a finalizer would hold the namespace for ever, and the webhook refuses every delete.
  # The finalizer only deletes Secrets of a deletionPolicy we do not use, so taking it away leaves every Secret as it is.
  warn "not every ExternalSecret and SecretStore was deleted (is external-secrets running?): removing the webhook and their finalizers"
  kc delete validatingwebhookconfiguration externalsecret-validate secretstore-validate --ignore-not-found --wait=false || warn "the webhook configurations stay"
  local left ns kind name
  left="$(k get externalsecrets.external-secrets.io,secretstores.external-secrets.io -A -o 'jsonpath={range .items[*]}{.metadata.namespace} {.kind} {.metadata.name}{"\n"}{end}')" ||
    warn "cannot list the ExternalSecrets and SecretStores"
  while read -r ns kind name; do
    [[ -n "${name}" ]] || continue
    kc -n "${ns}" patch "${kind,,}.external-secrets.io" "${name}" --type=merge -p '{"metadata":{"finalizers":null}}' || warn "could not patch ${ns}/${name}"
  done <<<"${left}"
  kcw delete externalsecrets.external-secrets.io,secretstores.external-secrets.io --all -A --ignore-not-found --timeout=60s ||
    warn "some ExternalSecrets or SecretStores are left; they go with their namespaces"
}

# The deletion guard (docs/operations/deletion-guard.md) refuses every deletion that `down` makes. protection_found asks for its bindings.
GUARD_BINDINGS=(deletion-guard-protect deletion-guard-approval deletion-guard-switches deletion-guard-namespaces)
protection_found() { k get validatingadmissionpolicybindings "${GUARD_BINDINGS[@]}" --ignore-not-found -o name; }

# lift_protection: stop the syncs that would put the bindings back, remove them, and wait until the API server has noticed (it takes a
# few seconds). Nothing is protected from here until `up` runs again.
lift_protection() {
  local app
  step "removing the deletion guard's bindings (nothing is protected until make gitops-up)"
  for app in root deletion-guard; do
    [[ -z "$(k -n "${NAMESPACE}" get application "${app}" --ignore-not-found -o name)" ]] ||
      kc -n "${NAMESPACE}" patch application "${app}" --type=merge -p '{"spec":{"syncPolicy":{"automated":null}}}' || die "could not stop the sync of ${app}; nothing was deleted"
  done
  kcw delete validatingadmissionpolicybindings "${GUARD_BINDINGS[@]}" --ignore-not-found --timeout="${TIMEOUT}s"
  dry && return 0
  local deadline=$((SECONDS + TIMEOUT))
  until k -n "${NAMESPACE}" delete application root --ignore-not-found --dry-run=server >/dev/null 2>&1; do
    [[ "${SECONDS}" -lt "${deadline}" ]] ||
      die "the deletion guard still refuses after ${TIMEOUT}s; nothing was deleted (docs/operations/deletion-guard.md)"
    sleep "${POLL}"
  done
}

cmd_down() {
  need_kubeconfig
  run_banner "gitops down"
  env_lock gitops-down
  banner "gitops down" "Argo CD, the add-ons and the Longhorn volumes"
  need_cluster "${KUBECONFIG_FILE}"
  local guard what="This deletes every Application, the Longhorn volumes (their data) and the namespaces ${NAMESPACES[*]}."
  guard="$(protection_found)" || die "cannot look for the deletion guard; not deleting anything"
  if [[ -n "${guard}" ]]; then
    info "${what}"
    info "${G_WARN} the deletion guard protects them: going on removes its bindings first (docs/operations/deletion-guard.md)"
    confirm_break_glass gitops-down
  else
    confirm "${what}"
  fi
  fetch_chart
  # Every read and check comes first; nothing is changed until all of them pass.
  # Empty output means Longhorn was never installed. A failed read (API or network) stops here.
  local crd="" flag="" fin=""
  crd="$(k get crd settings.longhorn.io --ignore-not-found -o name)" || die "cannot read the Longhorn CRD; not deleting anything"
  if [[ -n "${crd}" ]]; then
    flag="$(k -n longhorn-system get settings.longhorn.io deleting-confirmation-flag --ignore-not-found -o name)" ||
      die "cannot read the Longhorn setting deleting-confirmation-flag; not deleting anything"
  fi
  if [[ -n "${flag}" ]]; then
    # Argo CD runs Longhorn's PreDelete uninstall Job only if the Application carries its pre-delete finalizer.
    fin="$(k -n "${NAMESPACE}" get application longhorn --ignore-not-found -o jsonpath='{.metadata.finalizers}')" ||
      die "cannot read the longhorn Application; not deleting anything"
    [[ -z "${fin}" || "${fin}" == *'"pre-delete-finalizer.argocd.argoproj.io"'* ]] ||
      die "Longhorn's uninstall hook is not armed: the longhorn Application lacks pre-delete-finalizer.argocd.argoproj.io; not changing or deleting anything (docs/operations/troubleshooting.md, 'root OutOfSync right after an app gains a pre-delete finalizer')"
  fi
  [[ -z "${guard}" ]] || lift_protection
  # Longhorn's uninstall Job fails unless this setting is true.
  if [[ -n "${flag}" ]]; then
    kc -n longhorn-system patch settings.longhorn.io deleting-confirmation-flag --type=merge -p '{"value":"true"}'
  else
    info "longhorn is not installed (no deleting-confirmation-flag setting); skipping the flag"
  fi
  remove_external_secrets
  kcw -n "${NAMESPACE}" delete application root --ignore-not-found --cascade=foreground --timeout="${TIMEOUT}s"
  # The children go with the root; argocd has no finalizer, so its resources stay.
  local deadline=$((SECONDS + TIMEOUT)) left=""
  step "waiting for the child Applications to be deleted (up to ${TIMEOUT}s)"
  while ! dry; do
    left="$(apps | awk '$1 != "argocd" {print $1}')"
    [[ -z "${left}" ]] || [[ "${SECONDS}" -ge "${deadline}" ]] || {
      sleep "${POLL}"
      continue
    }
    break
  done
  if [[ -n "${left}" ]]; then
    err "Applications still there after ${TIMEOUT}s: $(echo "${left}" | tr '\n' ' ')"
    exit 1
  fi
  # Volume users are gone with root (the database's PVCs go with its Cluster, before the operator and Longhorn); a PV of the Longhorn CSI driver (any class, longhorn-single included) that remains would hold its namespace in Terminating.
  local pvs
  pvs="$(k get pv -o jsonpath='{range .items[?(@.spec.csi.driver=="driver.longhorn.io")]}{.metadata.name} claim={.spec.claimRef.namespace}/{.spec.claimRef.name} phase={.status.phase} finalizers={.metadata.finalizers}{"\n"}{end}')" ||
    die "cannot list the PersistentVolumes; not deleting anything more"
  if [[ -n "${pvs}" ]]; then
    err "PersistentVolumes of class longhorn remain after root was deleted:"
    echo "  ${pvs//$'\n'/$'\n  '}" >&2
    die "stopping before the namespaces; see docs/operations/troubleshooting.md, 'a longhorn PV remains after root is deleted'"
  fi
  kcw -n "${NAMESPACE}" delete application argocd --ignore-not-found
  # The projects outlive the Applications (Delete=false): root is in platform, and needs it to finish deleting.
  kcw -n "${NAMESPACE}" delete appproject platform default apps --ignore-not-found
  argocd_render | kcw delete --ignore-not-found -f -
  local n
  for n in "${NAMESPACES[@]}"; do
    kcw delete namespace "${n}" --ignore-not-found --timeout="${TIMEOUT}s" || namespace_stuck "${n}"
  done
  orphan_webhooks
  # The charts keep their CRDs (helm.sh/resource-policy: keep, which Argo CD maps to Delete=false) and Longhorn's uninstall Job
  # leaves them; they go last, and only those of the groups gitops-up installs (Argo CD's own go with the render delete).
  local crds all left groups
  all="$(k get crd -o name)" || die "cannot list the CRDs; the CRDs of ${CRD_GROUPS[*]} may remain"
  mapfile -t crds < <(grep -E "${CRD_RE}" <<<"${all}" || true)
  if [[ "${#crds[@]}" -gt 0 ]]; then kcw delete "${crds[@]}" --ignore-not-found --timeout="${TIMEOUT}s"; fi
  if ! dry; then
    # List first: a failed listing must not read as "nothing left".
    all="$(k get crd -o name)" || die "cannot list the CRDs for the final check; the CRDs of ${CRD_GROUPS[*]} may remain"
    left="$(grep -E "${CHECK_RE}" <<<"${all}" || true)"
    if [[ -n "${left}" ]]; then
      fail "CRDs remain: ${left//$'\n'/ }"
    else
      groups="$(printf '%s, ' "${CHECK_GROUPS[@]:0:${#CHECK_GROUPS[@]}-1}")"
      pass "no CRD of ${groups%, } or ${CHECK_GROUPS[-1]} remains"
    fi
    # Same for the webhook configurations: one listing of each kind, and a failed listing must not read as "nothing left".
    local vw mw wh
    vw="$(k get validatingwebhookconfigurations -o name)" || die "cannot list the validating webhook configurations for the final check; those matching ${WEBHOOK_RE} may remain"
    mw="$(k get mutatingwebhookconfigurations -o name)" || die "cannot list the mutating webhook configurations for the final check; those matching ${WEBHOOK_RE} may remain"
    wh="$(grep -E "${WEBHOOK_RE}" <<<"${vw}"$'\n'"${mw}" || true)"
    if [[ -n "${wh}" ]]; then
      fail "webhook configurations remain: ${wh//$'\n'/ }"
    else
      pass "no webhook configuration matching ${WEBHOOK_RE} remains"
    fi
  fi
  summary "Argo CD, the add-ons and their CRDs are gone"
}

# orphan_webhooks: a webhook configuration whose Service was in a namespace this command just deleted is orphaned, and with failurePolicy
# Fail it would block the API. A controller still running can register its configurations again after the chart's pre-delete hook
# removed them (seen live: kyverno-cleanup-validating-webhook-cfg and kyverno-ttl-validating-webhook-cfg); Kyverno's uninstall page
# says to delete the leftovers (https://kyverno.io/docs/installation/methods/#uninstalling-kyverno). Each is named with its creation time
# (the race shows in the output). One whose Service namespace still exists is never touched. A failed delete is only a warning here:
# the final check lists what is left and fails. Under DRY_RUN nothing is deleted.
orphan_webhooks() {
  local kind out name ts nss ns hit
  for kind in validatingwebhookconfiguration mutatingwebhookconfiguration; do
    out="$(k get "${kind}s" -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.metadata.creationTimestamp}{"\t"}{range .webhooks[*]}{.clientConfig.service.namespace}{" "}{end}{"\n"}{end}')" ||
      die "cannot list the ${kind}s to look for orphans; those whose Service is in ${NAMESPACES[*]} may remain"
    while IFS=$'\t' read -r name ts nss; do
      [[ -n "${name}" ]] || continue
      hit=""
      for ns in ${nss}; do
        if [[ " ${NAMESPACES[*]} " == *" ${ns} "* ]]; then hit="${ns}"; fi
      done
      [[ -n "${hit}" ]] || continue
      if dry; then
        info "${G_WARN} DRY_RUN: would delete the orphaned ${kind} ${name} (created ${ts}; its Service namespace ${hit} is deleted)"
      else
        info "${G_WARN} deleting the orphaned ${kind} ${name} (created ${ts}; its Service namespace ${hit} is deleted)"
        kcw delete "${kind}" "${name}" --ignore-not-found || warn "could not delete ${name}; the final check will fail on it"
      fi
    done <<<"${out}"
  done
}

# namespace_stuck NAMESPACE: print why a namespace does not finish deleting (names only, never Secret data), then die.
namespace_stuck() {
  local n="$1" r
  err "namespace ${n} did not finish deleting within ${TIMEOUT}s. Conditions:"
  k get namespace "${n}" -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.message}{"\n"}{end}' >&2 || true
  err "resources still holding finalizers in ${n}:"
  for r in $(k api-resources --verbs=list --namespaced -o name 2>/dev/null | grep -v '^secrets$'); do
    k -n "${n}" get "${r}" --ignore-not-found -o jsonpath='{range .items[?(@.metadata.finalizers)]}{.kind}/{.metadata.name} {.metadata.finalizers}{"\n"}{end}' 2>/dev/null || true
  done >&2
  die "stopping; see docs/operations/troubleshooting.md, 'longhorn-system stuck Terminating after gitops-down'. Do not remove finalizers first."
}

cmd_status() {
  need_kubeconfig
  run_banner "gitops status"
  banner "gitops status"
  need_cluster "${KUBECONFIG_FILE}"
  k -n "${NAMESPACE}" get applications
  summary "listed the Applications"
}

set -- "${args[@]}"
sub="${1:-}"
case "${sub}" in
  keygen) cmd_keygen ;;
  up | down | status)
    if [[ "${sub}" == up ]]; then
      rev=''
      if [[ $# -eq 3 && "$2" == --revision ]]; then rev="$3"; elif [[ $# -ne 1 ]]; then usage_error "up takes only --revision REV"; fi
      [[ $# -ne 3 || -n "${rev}" ]] || usage_error "--revision needs a git revision"
      # GITOPS_REVISION was the value of --revision until 2027-01-15.
      env_rename GITOPS_REVISION rev --revision
      export -n rev
      revision="${rev:-main}"
    fi
    need_lab cluster
    [[ "${sub}" == status ]] || run_log_start "gitops-${sub}"
    "cmd_${sub}"
    ;;
  '') usage_error "a subcommand is required" ;;
  *) usage_error "unknown subcommand: ${sub}" ;;
esac
