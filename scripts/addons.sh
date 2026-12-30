#!/usr/bin/env bash
# Chart lock for the add-ons: addons/charts.lock pins each chart archive by sha256.
#
#
# An OCI chart is a repo URL starting oci://; an Argo CD OCI source has no scheme (registry/path) and is read as oci://.
# Lock line: <repo-url> <chart> <version> <sha256>, one per line, sorted; '#' comments are kept.
# Chart references: addons/cilium/Chart.yaml (dependencies) and gitops/apps/*.yaml and gitops/apps/templates/*.yaml
# (spec.source, or any entry of spec.sources, with a chart).
# A release file (the Gateway API CRDs, version in addons/gateway-api/version) is locked as <file-url> gateway-api <version> <sha256>.
# Usage: scripts/addons.sh [--repo-root DIR] [-q] SUBCOMMAND
# Environment: none of its own (DRY_RUN and NO_COLOR are shared)
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 124 a wait ran out, 127 a tool is missing
# stdout: data: fetch, render-apps
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'EOS'
addons.sh: the chart lock for the add-ons: addons/charts.lock pins each chart archive by sha256.

Usage: scripts/addons.sh [--repo-root DIR] [-q] SUBCOMMAND
       scripts/addons.sh -h

Subcommands:
  verify         every reference has a lock line whose sha256 matches the pulled archive, and our own charts (the template's and
                 those of lodestar-platform/charts) carry their release workflow's signature (needs network; CI runs it)
  lock           pull each reference that has no lock line and append its line (never rewrites one)
  fetch URL CHART VERSION DIR
                 pull one chart archive, check it against the lock, copy it to DIR and print its path on stdout
                 (exit 1 on a missing lock line or a sha256 mismatch); used by gitops.sh
  render-apps    helm template of every chart-backed Application in the rendered gitops/apps chart, on stdout: the locked
                 archive, the Application's release name, namespace and valueFiles (a $values/ prefix means this repository);
                 for the environment ORRERY_ENV (local, or ovh: values/ovh/<app>.yaml is read when it exists);
                 exit 1 on any failure (used by make gitops-lint)
  render-cilium  write talos/manifests/cilium.yaml: the Gateway API CRDs, then helm template of addons/cilium (chart and CRD
                 file checked against the lock first); and talos/manifests/cilium.ovh.yaml, the same with addons/cilium/values.ovh.yaml
                 over values.yaml
  render-check   exit 1 with a diff summary when a committed render (local or ovh) is stale (needs network; CI runs it)

An OCI chart is a repo URL starting oci://; an Argo CD OCI source has no scheme (registry/path) and is read as oci://.
Lock line: <repo-url> <chart> <version> <sha256>, one per line, sorted; '#' comments are kept. fetch and render-apps print data
on stdout, so they print no banner and no result line.

Options:
  --repo-root DIR  the repository root (tests, and gitops.sh; default: this repository)
Examples:
  make addons-verify
  scripts/addons.sh lock
  DRY_RUN=1 scripts/addons.sh render-cilium
EOS
  help_common
}
# --repo-root takes a value, which parse_args cannot hand to script_opt: take it out first
repo_root="${REPO_ROOT}"
rest=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo-root)
      [[ $# -ge 2 ]] || usage_error "--repo-root needs a directory"
      repo_root=$(expand_home "$2")
      shift 2
      ;;
    --repo-root=*)
      repo_root=$(expand_home "${1#--repo-root=}")
      shift
      ;;
    *)
      rest+=("$1")
      shift
      ;;
  esac
done
parse_args ${rest[@]+"${rest[@]}"}
set -- "${args[@]}"

LOCK="${repo_root}/addons/charts.lock"
tmp_dir=""
# tmp: a fresh temp directory in $tmp_dir, removed at exit.
tmp() {
  # standard S52: a chart archive can pass 100 MB, so it stays under TMPDIR, not in the small $XDG_RUNTIME_DIR tmpfs
  tmp_dir="$(make_private_dir "${TMPDIR:-/tmp}")"
  cleanup_add "${tmp_dir}"
}

gateway_url() { echo "https://github.com/kubernetes-sigs/gateway-api/releases/download/$1/standard-install.yaml"; }

# refs: print "<repo-url> <chart> <version>" for every chart reference, sorted and unique.
refs() {
  local f
  {
    f="${repo_root}/addons/cilium/Chart.yaml"
    if [[ -f "${f}" ]]; then
      yq '.dependencies[]? | .repository + " " + .name + " " + .version' "${f}"
    fi
    f="${repo_root}/addons/gateway-api/version"
    if [[ -f "${f}" ]]; then
      echo "$(gateway_url "$(tr -d '[:space:]' <"${f}")") gateway-api $(tr -d '[:space:]' <"${f}")"
    fi
    shopt -s nullglob
    for f in "${repo_root}"/gitops/apps/*.yaml "${repo_root}"/gitops/apps/templates/*.yaml; do
      yq '(select(.spec.source.chart) | .spec.source | .repoURL + " " + .chart + " " + .targetRevision),
          (.spec.sources[]? | select(.chart) | .repoURL + " " + .chart + " " + .targetRevision)' "${f}"
    done
  } | sed -E 's#^([^:/ ]+/)#oci://\1#' | sort -u
}

# pull_chart URL NAME VERSION DIR HELM_ARG...: helm pull HELM_ARG... --version VERSION --destination DIR (the argument order is the recorded call), retried (a dropped connection is transient), nothing else retried.
# On a final failure: one clear line and a non-zero return, so the caller never reads a missing archive. helm's output goes to stdout.
pull_chart() {
  local url="$1" name="$2" ver="$3" dir="$4" tries=3
  shift 4
  retry --attempts "${tries}" --timeout 120 --label "helm pull ${name}" -- run_read helm pull "$@" --version "${ver}" --destination "${dir}" ||
    {
      err "${name} ${ver}: download failed from ${url} after ${tries} tries"
      return 1
    }
}

# fetch_sha URL NAME VERSION: sha256 of the artifact, left in $tmp_dir/NAME-VERSION/. A repository URL means a pulled
# chart archive (NAME-VERSION.tgz); a release-file URL (the Gateway API CRDs) means a downloaded NAME-VERSION.yaml.
fetch_sha() {
  local url="$1" name="$2" ver="$3" dir
  dir="${tmp_dir}/${name}-${ver}"
  mkdir -p "${dir}"
  case "${url}" in
    https://*/releases/download/*)
      run_read curl --fail --silent --show-error --location --connect-timeout 10 --max-time 120 --retry 5 --retry-all-errors -o "${dir}/${name}-${ver}.yaml" "${url}" || return
      sha256sum "${dir}/${name}-${ver}.yaml" | cut -d' ' -f1
      return
      ;;
    oci://*)
      pull_chart "${url}" "${name}" "${ver}" "${dir}" "${url%/}/${name}" >"${dir}/pull.out" || return
      sed -n 's/^Digest: //p' "${dir}/pull.out" >"${dir}/digest"
      ;;
    *) pull_chart "${url}" "${name}" "${ver}" "${dir}" "${name}" --repo "${url}" >/dev/null || return ;;
  esac
  sha256sum "${dir}/${name}-${ver}.tgz" | cut -d' ' -f1
}

locked_sha() { # URL NAME VERSION: the sha256 in the lock, empty when there is no line
  [[ -f "${LOCK}" ]] || return 0
  awk -v k="$1 $2 $3" '!/^#/ && NF==4 && $1" "$2" "$3==k {print $4; exit}' "${LOCK}"
}

# Our own charts are signed keyless by their release workflows: check the signature of the pulled digest on every verify.
TEMPLATE_CHARTS="oci://ghcr.io/lodestar-platform/fullstack_template/charts"
# The charts of the repository lodestar-platform/charts, released by the shared workflow of pipelines.
SHARED_CHARTS="oci://ghcr.io/lodestar-platform/charts"
verify_signature() { # URL NAME VERSION: cosign verify of the digest helm pulled
  local ref err signer
  ref="${1#oci://}/$2@$(tr -d '[:space:]' <"${tmp_dir}/$2-$3/digest")"
  # Since template 6.0.0 the shared workflow of pipelines releases its chart, before that the template's own did. The source
  # repository and its tag are named for both.
  signer=(--certificate-identity-regexp '^https://github.com/lodestar-platform/(fullstack_template/\.github/workflows/reusable-(build|chart-release)|pipelines/\.github/workflows/reusable-chart-release)\.yml@refs/tags/v[0-9]+\.[0-9]+\.[0-9]+$'
    --certificate-github-workflow-repository lodestar-platform/fullstack_template --certificate-github-workflow-ref "refs/tags/v$3")
  # Every repository that calls the shared workflow signs with the same identity, so the source repository and its tag are named too.
  [[ "$1" != "${SHARED_CHARTS}" ]] ||
    signer=(--certificate-identity-regexp '^https://github.com/lodestar-platform/pipelines/\.github/workflows/reusable-chart-release\.yml@refs/tags/v[0-9]+\.[0-9]+\.[0-9]+$'
      --certificate-github-workflow-repository lodestar-platform/charts --certificate-github-workflow-ref "refs/tags/$2-v$3")
  if err=$(cosign verify "${ref}" "${signer[@]}" \
    --certificate-oidc-issuer https://token.actions.githubusercontent.com 2>&1 >/dev/null); then
    pass "$2 $3 signature verifies (${ref##*@})"
  else
    fail "$2 $3 cosign verify failed for ${ref}: $(tail -n 1 <<<"${err}")"
  fi
}

cmd_verify() {
  local list url name ver want got
  run_banner "addons verify"
  banner "addons verify" "each chart reference against addons/charts.lock"
  list="$(refs)"
  if [[ -z "${list}" ]]; then
    info "no chart references"
    summary "no chart references"
    return 0
  fi
  tmp
  while read -r url name ver; do
    want="$(locked_sha "${url}" "${name}" "${ver}")"
    if [[ -z "${want}" ]]; then
      fail "${name} ${ver} has no line in addons/charts.lock"
      continue
    fi
    got="$(fetch_sha "${url}" "${name}" "${ver}")" || {
      fail "${name} ${ver} was not fetched (see above)"
      continue
    }
    if [[ "${got}" != "${want}" ]]; then
      fail "${name} ${ver} sha256 differs from the lock (lock ${want}, pulled ${got})"
    else
      pass "${name} ${ver} matches the lock"
      case "${url}" in "${TEMPLATE_CHARTS}" | "${SHARED_CHARTS}") verify_signature "${url}" "${name}" "${ver}" ;; esac
    fi
  done <<<"${list}"
  summary
}

cmd_lock() {
  local list url name ver new="" got
  run_banner "addons lock"
  banner "addons lock" "append a lock line for each reference that has none"
  list="$(refs)"
  if [[ -z "${list}" ]]; then
    info "no chart references"
    summary "no chart references"
    return 0
  fi
  tmp
  while read -r url name ver; do
    [[ -z "$(locked_sha "${url}" "${name}" "${ver}")" ]] || continue
    got="$(fetch_sha "${url}" "${name}" "${ver}")" || exit 1
    new+="${url} ${name} ${ver} ${got}"$'\n'
    ok "locked ${name} ${ver}"
  done <<<"${list}"
  [[ -n "${new}" ]] || {
    summary "lock is up to date"
    return 0
  }
  dry || mkdir -p "$(dirname "${LOCK}")"
  dry || touch "${LOCK}"
  {
    grep '^#' "${LOCK}" || true
    {
      grep -v '^#' "${LOCK}" || true
      printf '%s' "${new}"
    } | sed '/^$/d' | sort -u
  } >"${tmp_dir}/lock"
  run cp "${tmp_dir}/lock" "${LOCK}"
  summary "lock updated"
}

# fetch_locked URL NAME VERSION: fetch an artifact and insist that its sha256 is the locked one.
fetch_locked() {
  local want got
  want="$(locked_sha "$1" "$2" "$3")"
  [[ -n "${want}" ]] || die "$2 $3 has no line in addons/charts.lock (run: scripts/addons.sh lock)"
  got="$(fetch_sha "$1" "$2" "$3")" || exit 1
  [[ "${got}" == "${want}" ]] || die "$2 $3 sha256 differs from the lock (lock ${want}, fetched ${got})"
}

cmd_fetch() {
  local url="${1:?url}" name="${2:?chart}" ver="${3:?version}" dir="${4:?dir}"
  tmp
  fetch_locked "${url}" "${name}" "${ver}"
  mkdir -p "${dir}"
  cp "${tmp_dir}/${name}-${ver}/${name}-${ver}.tgz" "${dir}/"
  echo "${dir}/${name}-${ver}.tgz"
}

# render_apps: one render per Application source with a chart, read from the rendered apps chart, never from a second list.
cmd_render_apps() {
  local apps kv i n url chart ver rel ns f
  local -a vals
  tmp
  apps="${tmp_dir}/apps.yaml"
  run_read helm template apps "${repo_root}/gitops/apps" --set repoURL=https://example.invalid/repo.git --set "env=${ORRERY_ENV}" >"${apps}"
  kv="$(tr -d '[:space:]' <"${repo_root}/image/kubernetes-version")"
  # shellcheck disable=SC2016
  while IFS=$'\t' read -r n i url chart ver rel ns; do
    # An Argo CD OCI source has no scheme (registry/path); the lock holds it as oci:// (see refs).
    [[ "${url}" == *://* ]] || url="oci://${url}"
    fetch_locked "${url}" "${chart}" "${ver}"
    vals=()
    while read -r f; do
      [[ -z "${f}" ]] && continue
      if [[ "${f}" == '$values/'* ]]; then
        # the environment's file may be missing (ignoreMissingValueFiles in the Application); any other missing file is an error
        [[ "${f}" != */values/"${ORRERY_ENV}"/* || -f "${repo_root}/${f#\$values/}" ]] || continue
        vals+=(-f "${repo_root}/${f#\$values/}")
      else # no $values/ prefix: a file inside the chart (the template's values.production.yaml), as Argo CD reads it
        tar -xzOf "${tmp_dir}/${chart}-${ver}/${chart}-${ver}.tgz" "${chart}/${f}" >"${tmp_dir}/${chart}-${ver}/${f##*/}" || die "${f} is not in ${chart} ${ver}"
        vals+=(-f "${tmp_dir}/${chart}-${ver}/${f##*/}")
      fi
    done < <(N="${n}" I="${i}" yq 'select(.kind == "Application" and .metadata.name == strenv(N)) | (.spec.sources // [.spec.source])[env(I)].helm.valueFiles[]?' "${apps}")
    echo "---"
    run_read helm template "${rel}" "${tmp_dir}/${chart}-${ver}/${chart}-${ver}.tgz" --namespace "${ns}" --kube-version "${kv}" --include-crds "${vals[@]}" ||
      die "helm template of ${n} (${chart} ${ver}) failed"
  done < <(yq 'select(.kind == "Application") | .metadata.name as $n | .spec.destination.namespace as $ns | (.spec.sources // [.spec.source]) | to_entries | .[] | select(.value.chart) | [$n, .key, .value.repoURL, .value.chart, .value.targetRevision, (.value.helm.releaseName // $n), $ns] | @tsv' "${apps}" | grep -v -e '^---$' -e '^$')
}

# render_to OUT [ENV]: the Gateway API CRDs, then Cilium rendered from the wrapper chart with the pinned helm. With ENV=ovh,
# addons/cilium/values.ovh.yaml is layered over values.yaml.
render_to() {
  local out="$1" env="${2:-local}" cu cn cv gv w kv note=''
  cv="$(yq '.dependencies[] | select(.name == "cilium") | .version' "${repo_root}/addons/cilium/Chart.yaml")"
  cu="$(yq '.dependencies[] | select(.name == "cilium") | .repository' "${repo_root}/addons/cilium/Chart.yaml")"
  cn=cilium
  gv="$(tr -d '[:space:]' <"${repo_root}/addons/gateway-api/version")"
  kv="$(tr -d '[:space:]' <"${repo_root}/image/kubernetes-version")"
  fetch_locked "${cu}" "${cn}" "${cv}"
  fetch_locked "$(gateway_url "${gv}")" gateway-api "${gv}"
  w="${tmp_dir}/wrapper-${env}"
  mkdir -p "${w}/charts"
  cp "${repo_root}/addons/cilium/Chart.yaml" "${repo_root}/addons/cilium/values.yaml" "${w}/"
  if [[ "${env}" == ovh ]]; then
    # Merged into the wrapper's own values.yaml, not given as -f: helm keeps the chart's null defaults (debug.verbose, ...) as empty strings
    # when a values file is passed, and the render would differ from the local render in more than the overlay.
    # shellcheck disable=SC2016
    yq eval-all '. as $i ireduce ({}; . * $i)' "${repo_root}/addons/cilium/values.yaml" "${repo_root}/addons/cilium/values.ovh.yaml" >"${w}/values.yaml"
    note=", addons/cilium/values.ovh.yaml over values.yaml"
  fi
  cp "${tmp_dir}/${cn}-${cv}/${cn}-${cv}.tgz" "${w}/charts/"
  {
    echo "# Generated by scripts/addons.sh render-cilium: Gateway API ${gv} CRDs, then Cilium ${cv}${note}. Do not edit."
    cat "${tmp_dir}/gateway-api-${gv}/gateway-api-${gv}.yaml"
    echo "---"
    run_read helm template cilium "${w}" --namespace kube-system --kube-version "${kv}"
  } >"${out}"
}

# The renders: the local one always; ovh's when addons/cilium/values.ovh.yaml exists.
render_files() {
  echo "talos/manifests/cilium.yaml local"
  if [[ -f "${repo_root}/addons/cilium/values.ovh.yaml" ]]; then echo "talos/manifests/cilium.ovh.yaml ovh"; fi
}

cmd_render_cilium() {
  local f env
  run_banner "addons render-cilium"
  banner "addons render-cilium" "talos/manifests/cilium.yaml, and cilium.ovh.yaml when addons/cilium/values.ovh.yaml exists"
  tmp
  dry || mkdir -p "${repo_root}/talos/manifests"
  while read -r f env; do
    render_to "${tmp_dir}/render-${env}.yaml" "${env}"
    run cp "${tmp_dir}/render-${env}.yaml" "${repo_root}/${f}"
    ok "wrote ${f}"
  done < <(render_files)
  summary
}

cmd_render_check() {
  local f env
  run_banner "addons render-check"
  banner "addons render-check" "the committed Cilium renders against fresh ones"
  tmp
  while read -r f env; do
    [[ -f "${repo_root}/${f}" ]] || die "${f} is missing (run: scripts/addons.sh render-cilium)"
    render_to "${tmp_dir}/render-${env}.yaml" "${env}"
    if ! diff -u "${repo_root}/${f}" "${tmp_dir}/render-${env}.yaml" >"${tmp_dir}/diff-${env}"; then
      fail "${f} is stale: $(grep -c '^+[^+]' "${tmp_dir}/diff-${env}") lines added, $(grep -c '^-[^-]' "${tmp_dir}/diff-${env}") removed; run: scripts/addons.sh render-cilium"
      head -n 40 "${tmp_dir}/diff-${env}" >&2
    else
      pass "${f} is up to date"
    fi
  done < <(render_files)
  summary
}

sub="${1:-}"
case "${sub}" in
  verify) cmd_verify ;;
  lock) cmd_lock ;;
  fetch)
    data_script
    shift
    cmd_fetch "$@"
    ;;
  render-apps)
    data_script
    cmd_render_apps
    ;;
  render-cilium) cmd_render_cilium ;;
  render-check) cmd_render_check ;;
  '') usage_error "a subcommand is required" ;;
  *) usage_error "unknown subcommand: ${sub}" ;;
esac
