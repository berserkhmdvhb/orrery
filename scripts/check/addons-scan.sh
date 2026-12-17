#!/usr/bin/env bash
# grype over the third-party images the lab runs (the local and ovh add-on renders, the Cilium manifests, the Talos installer). Advisory: findings are ⚠, not ✗.
# Usage: scripts/check/addons-scan.sh [-q]
# Environment: ORRERY_TOOLS_DIR
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 124 a wait ran out, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  cat <<'EOS'
addons-scan.sh: grype over the images the lab runs. A check script (CI runs it weekly, through `make addons-scan`; it needs network for the chart
pulls, the vulnerability DB and the image layers).

Usage: scripts/check/addons-scan.sh [-q]
       scripts/check/addons-scan.sh -h

The image list is what the lab's manifests and Talos name, from four sources, each counted: (1) every `image:` and `imageName:` (CloudNativePG) of the chart
render of the Applications (scripts/addons.sh render-apps) for local and ovh and of the committed Cilium manifests (talos/manifests/cilium*.yaml); (2) the
images they name in container args and command (a flag with "image" in its name, or any registry-qualified reference: `--engine-image=...`,
`--prometheus-config-reloader=...`), in an env value whose name has IMAGE (`CSI_ATTACHER_IMAGE`) and in a ConfigMap key with "image" in its name; (3) the plain
manifests under gitops/; (4) the Talos images: the installer and talos images of image/schematic.id and image/talos-version, and `talosctl image default
--k8s-version <image/kubernetes-version>` (offline). Deduplicated, the list is .tools/cache/grype/images.txt. Not covered: images an operator starts from a
reference compiled into it, which no manifest names (compare with the running lab: docs/operations/scripts.md, "addons-scan.sh"). Skipped, with the counts
printed: the images the template builds (the registry/repository pairs under `images:` in gitops/values/app.yaml; its own CI scans them) and the images only a
Helm test hook names (Argo CD never runs one; other hooks stay). Each image is scanned as it is in its registry (`registry:`, no docker), by the digest it
carries or, for a tag, the one grype reports.
The vulnerability DB is not pinned (it is current facts); `grype db update` fetches it into .tools/cache/grype/db, retried. Layers are unpacked under
.tools/cache/grype/tmp (never /tmp, a RAM disk), emptied after each image. The JSON reports are .tools/cache/grype/report-<image>.json.
One table of critical and high findings per image; a finding never fails the run. It fails, before any scan, on a render that fails or is empty, an empty list, or the renders or Talos source under its floor (FLOOR_RENDERS, FLOOR_TALOS); then on a DB that
cannot be fetched, an image that cannot be pulled, a report that is missing or has no matches list, and a crash.

Environment:
  ORRERY_TOOLS_DIR  where make tools installed the pins (default ./.tools)
Examples:
  make addons-scan
EOS
  help_common
}
parse_args "$@"
need_cmd grype jq yq talosctl

cd "${REPO_ROOT}"
run_banner "addons-scan"
banner "addons-scan" "grype over the third-party images the lab runs (advisory)"

tools_dir="${ORRERY_TOOLS_DIR:-${REPO_ROOT}/.tools}"
cache="${tools_dir}/cache/grype"
# The floors, per source: the fewest third-party images a source must give. A render that shrank, or a pattern that matched nothing, then fails before any scan
# instead of scanning what is left. They catch an empty or collapsed source, not a partial one (a render that lost one chart still clears them): only a second,
# independent list of what the lab runs says which image is missing, and the cluster is not read here (scripts.md, "addons-scan.sh", has the read-only
# comparison for the owner). The smaller sources (gitops/ manifests, args/env/ConfigMaps) have none.
FLOOR_RENDERS=30 # 37 measured on 2026-12-16 (image: and imageName: of both renders and the Cilium manifests)
FLOOR_TALOS=8    # 12 measured on 2026-12-16 (installer, talos, and talosctl image default)
mkdir -p "${cache}/db" "${cache}/tmp"
# grype keeps its DB here; its image layers go through TMPDIR (no setting of its own): both on disk, never /tmp (a 31 GB RAM disk).
export GRYPE_DB_CACHE_DIR="${cache}/db" TMPDIR="${cache}/tmp" GRYPE_CHECK_FOR_APP_UPDATE=false
cleanup_add "${cache}/tmp"
rm -f "${cache}"/report-*.json

# image_refs: the image references in the YAML on stdin: `image:` and `imageName:` (CloudNativePG).
image_refs() {
  grep -hoE "^[[:space:]-]*(image|imageName):[[:space:]]*[\"']?[^\"'[:space:]]+" | sed -E "s/^[[:space:]-]*[A-Za-z_]+:[[:space:]]*[\"']?//" || true
}

# extra_refs: the images a manifest names in another way, from the JSON of the YAML on stdin. Generic, not per chart:
#  - a container's args or command: the value of a flag whose name has "image" (`--engine-image=x` or `--engine-image x`), or any value that is an image
#    reference with a registry host (`--prometheus-config-reloader=quay.io/...:v...`);
#  - the value of an env entry whose name has IMAGE (Longhorn's CSI_ATTACHER_IMAGE);
#  - a ConfigMap data key with "image" in its name (the barman-cloud SIDECAR_IMAGE).
# A candidate counts only when it looks like an image reference (name with a :tag or an @sha256 digest): `Always`, `IfNotPresent` and `true` do not.
extra_refs() {
  yq -o=json -I0 '.' | jq -r '
    def ref: type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._/-]*(:[A-Za-z0-9_][A-Za-z0-9._-]*(@sha256:[0-9a-f]{64})?|@sha256:[0-9a-f]{64})$");
    def hostref: ref and test("^[^/]*[.:][^/]*/");
    def argrefs:
      map(select(type == "string")) as $a
      | range(0; $a | length) as $i | $a[$i] as $v
      | ($v | capture("^-{1,2}(?<f>[^=]+)=(?<x>.*)$") // null) as $m
      | if $m != null then (if ($m.f | test("image"; "i")) then $m.x else ($m.x | select(hostref)) end)
        elif ($v | test("^-{1,2}[^=]*image[^=]*$"; "i")) then ($a[$i + 1] // empty)
        else ($v | select(hostref)) end;
    ( (.. | objects | (.args?, .command?) | arrays | argrefs),
      (.. | objects | select((.name | type) == "string" and (.name | test("image"; "i"))) | .value?),
      (select(.kind? == "ConfigMap") | (.data // {}) | to_entries[] | select(.key | test("image"; "i")) | .value) )
    | select(ref)'
}

# refs ENV: the image references of ENV's render, one per line (the ones only a Helm test hook names go to ${hook_refs}); the extra ones to ${cache}/src-extra.txt.
# Argo CD never runs a Helm test hook (other hooks it maps to sync hooks, so they stay). A render that fails or is empty sets list_failed.
refs() {
  local env="$1" render="${cache}/render-$1.yaml" notest='(.metadata.annotations["helm.sh/hook"] // "") | test("test")'
  if ! ORRERY_ENV="${env}" "${here}/../addons.sh" render-apps >"${render}" || [[ ! -s "${render}" ]]; then
    fail "${env}: the chart render failed or is empty (see above); nothing is scanned"
    list_failed=1
    return 0
  fi
  yq "select(${notest} | not)" "${render}" >"${render}.kept"
  yq "select(${notest})" "${render}" >"${render}.hook"
  image_refs <"${render}.kept"
  extra_refs <"${render}.kept" >>"${cache}/src-extra.txt"
  image_refs <"${render}.hook" >>"${hook_refs}"
  extra_refs <"${render}.hook" >>"${hook_refs}"
  rm -f "${render}.kept" "${render}.hook"
}

# the image list, into ${cache}/images.txt; the counts per source and the skipped ones in the variables below
list_images() {
  local own="${cache}/template-repos.txt" schematic tver kv src ref repo hit talos_images
  hook_refs="${cache}/hook-refs.txt"
  : >"${hook_refs}"
  : >"${cache}/src-extra.txt"
  {
    refs local
    refs ovh
    cat talos/manifests/cilium*.yaml | image_refs
  } >"${cache}/src-renders.txt"
  cat talos/manifests/cilium*.yaml | extra_refs >>"${cache}/src-extra.txt"
  [[ "${list_failed}" == 0 ]] || return 0
  # the plain manifests under gitops/ (not the chart values, not the policy tests); the CloudNativePG Cluster and its restore template name theirs in imageName
  { grep -rhE --exclude-dir=values --exclude-dir=tests '^[[:space:]-]*(image|imageName):' gitops | image_refs; } >"${cache}/src-gitops.txt" || true
  schematic="$(tr -d '[:space:]' <image/schematic.id)"
  tver="$(tr -d '[:space:]' <image/talos-version)"
  kv="$(tr -d '[:space:]' <image/kubernetes-version)"
  # offline and deterministic: talosctl prints the images of its own pinned version (versions.sh keeps the pin equal to image/talos-version) for the pinned Kubernetes
  if ! talos_images="$(run_read talosctl image default --k8s-version "${kv}")"; then
    fail "talosctl image default failed (run make tools); nothing is scanned"
    list_failed=1
    return 0
  fi
  {
    echo "factory.talos.dev/installer/${schematic}:${tver}"
    echo "ghcr.io/siderolabs/talos:${tver}"
    [[ -z "${talos_images}" ]] || echo "${talos_images}"
  } >"${cache}/src-talos.txt"
  # the template's own images: registry/repository of each entry under images: in gitops/values/app.yaml
  yq '.images[] | .registry + "/" + .repository' gitops/values/app.yaml >"${own}"
  : >"${cache}/skipped-template.txt"
  for src in renders extra gitops talos; do
    sort -u -o "${cache}/src-${src}.txt" "${cache}/src-${src}.txt"
    : >"${cache}/third-${src}.txt"
    while IFS= read -r ref; do
      hit=0
      while IFS= read -r repo; do
        [[ -n "${repo}" && ("${ref}" == "${repo}@"* || "${ref}" == "${repo}:"* || "${ref}" == "${repo}") ]] && hit=1
      done <"${own}"
      if [[ "${hit}" == 1 ]]; then echo "${ref}" >>"${cache}/skipped-template.txt"; else echo "${ref}" >>"${cache}/third-${src}.txt"; fi
    done <"${cache}/src-${src}.txt"
  done
  sort -u "${cache}"/third-*.txt >"${cache}/images.txt"
  skipped_template="$(sort -u "${cache}/skipped-template.txt" | wc -l)"
  # a test hook's image counts only when no other resource names it
  skipped_hooks="$(sort -u "${hook_refs}" | grep -cvxFf "${cache}/images.txt" -f "${cache}/skipped-template.txt" || true)"
  skipped=$((skipped_template + skipped_hooks))
  n_renders="$(wc -l <"${cache}/third-renders.txt")"
  n_extra="$(wc -l <"${cache}/third-extra.txt")"
  n_gitops="$(wc -l <"${cache}/third-gitops.txt")"
  n_talos="$(wc -l <"${cache}/third-talos.txt")"
}

# one_image REF: scan REF in its registry, write its report, print its table line (and the ⚠ when it has critical or high findings).
one_image() {
  local ref="$1" slug report log rc=0 line crit high med low dig
  slug="$(tr -c 'A-Za-z0-9._\n-' '_' <<<"${ref}")"
  report="${cache}/report-${slug}.json"
  log="${cache}/scan-${slug}.log"
  retry --attempts 2 --delay 10 --timeout 900 --label "grype ${ref%%@*}" -- run_read grype "registry:${ref}" --output json --file "${report}" >"${log}" 2>&1 || rc=$?
  rm -rf "${cache}/tmp"
  mkdir -p "${cache}/tmp"
  if ((rc != 0)); then
    tail -n 10 "${log}" >&2
    fail "${ref}: grype could not scan it (exit ${rc}; the log is ${log})"
    return 0
  fi
  if ! line="$(jq -e -r '[.matches | group_by(.vulnerability.id) | .[] | .[0].vulnerability.severity] as $s
      | [($s | map(select(. == "Critical")) | length), ($s | map(select(. == "High")) | length), ($s | map(select(. == "Medium")) | length),
         ($s | map(select(. == "Low" or . == "Negligible" or . == "Unknown")) | length), (.source.target.manifestDigest // .source.target.imageID // "unknown")] | @tsv' "${report}" 2>/dev/null)"; then
    fail "${ref}: grype wrote no report with a matches list (the log is ${log})"
    return 0
  fi
  IFS=$'\t' read -r crit high med low dig <<<"${line}"
  TOTAL_CRIT=$((TOTAL_CRIT + crit))
  TOTAL_HIGH=$((TOTAL_HIGH + high))
  scanned=$((scanned + 1))
  printf '%8s %5s %s %s\n' "${crit}" "${high}" "${ref%%@*}" "${dig}" >>"${cache}/table.txt"
  if ((crit + high > 0)); then
    alert "${ref%%@*}: ${crit} critical, ${high} high (${med} medium, ${low} low or unknown)"
  else
    pass "${ref%%@*}: no critical or high finding (${med} medium, ${low} low or unknown)"
  fi
}

skipped=0 skipped_template=0 skipped_hooks=0 n_renders=0 n_extra=0 n_gitops=0 list_failed=0 n_talos=0 hook_refs="" scanned=0 TOTAL_CRIT=0 TOTAL_HIGH=0
step "image list"
list_images
n=0
[[ "${list_failed}" == 1 ]] || n="$(wc -l <"${cache}/images.txt")"
if [[ "${list_failed}" == 1 ]]; then
  : # the ✗ line above names the environment or talosctl; no scan
elif ((n == 0)); then
  fail "the image list is empty (0 images); nothing is scanned"
elif ((n_renders < FLOOR_RENDERS)); then
  fail "the renders gave ${n_renders} third-party images, at least ${FLOOR_RENDERS} expected (a render that shrank, or a pattern that matched nothing); nothing is scanned"
elif ((n_talos < FLOOR_TALOS)); then
  fail "talosctl gave ${n_talos} Talos images, at least ${FLOOR_TALOS} expected; nothing is scanned"
else
  pass "${n} third-party images to scan ($(display_path "${cache}")/images.txt): from the renders ${n_renders}, from args, env and ConfigMaps ${n_extra}, from gitops/ manifests ${n_gitops}, Talos system ${n_talos} (a ref in two sources counts in each)"
  pass "skipped ${skipped}: ${skipped_template} built by the template (its own CI scans them), ${skipped_hooks} Helm test hook (Argo CD never runs one)"
  step "vulnerability DB"
  db_rc=0
  retry --attempts 3 --delay 10 --timeout 600 --label "grype db update" -- run_read grype db update || db_rc=$?
  if ((db_rc != 0)); then
    fail "the grype vulnerability DB could not be fetched (exit ${db_rc}; network, or the DB listing)"
  else
    pass "vulnerability DB in $(display_path "${cache}")/db"
    export GRYPE_DB_AUTO_UPDATE=false
    step "scan"
    : >"${cache}/table.txt"
    while IFS= read -r ref; do one_image "${ref}"; done <"${cache}/images.txt"
    if ((scanned > 0)); then
      step "table"
      {
        printf '%8s %5s %s\n' CRITICAL HIGH "IMAGE DIGEST"
        sort -k1,1nr -k2,2nr "${cache}/table.txt"
        printf '%8s %5s %s images scanned, %s skipped\n' "${TOTAL_CRIT}" "${TOTAL_HIGH}" "${scanned}" "${skipped}"
      } >&2
      ((TOTAL_CRIT + TOTAL_HIGH == 0)) || alert "${TOTAL_CRIT} critical and ${TOTAL_HIGH} high findings over ${scanned} images (advisory; reports in $(display_path "${cache}")/report-*.json)"
    fi
  fi
fi
rm -rf "${cache}/tmp"
summary
