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

The image list is every `image:` of the chart render of the Applications (scripts/addons.sh render-apps) for local and ovh, of the committed Cilium
manifests (talos/manifests/cilium*.yaml), and the Talos installer image (image/schematic.id, image/talos-version), deduplicated. The images the
template builds (the registry/repository pairs under `images:` in gitops/values/app.yaml) are skipped: the template's own CI scans them; the count is
printed. Each image is scanned as it is in its registry (`registry:`, no docker), by the digest it carries or, for a tag, the one grype reports.
The vulnerability DB is not pinned (it is current facts); `grype db update` fetches it into .tools/cache/grype/db, retried. Layers are unpacked under
.tools/cache/grype/tmp (never /tmp, a RAM disk), emptied after each image. The JSON reports are .tools/cache/grype/report-<image>.json.
One table of critical and high findings per image; a finding never fails the run. It fails on an empty image list or one under the floor, a DB that
cannot be fetched, an image that cannot be pulled, a report that is missing or has no matches list, and a crash.

Environment:
  ORRERY_TOOLS_DIR  where make tools installed the pins (default ./.tools)
Examples:
  make addons-scan
EOS
  help_common
}
parse_args "$@"
need_cmd grype jq yq

cd "${REPO_ROOT}"
run_banner "addons-scan"
banner "addons-scan" "grype over the third-party images the lab runs (advisory)"

tools_dir="${ORRERY_TOOLS_DIR:-${REPO_ROOT}/.tools}"
cache="${tools_dir}/cache/grype"
# The floor: the fewest third-party images one run must find. A render that shrank, or a pattern that matched nothing, then fails instead of scanning nothing.
# 39 measured on 2026-12-16 (2 skipped); the floor catches an empty or partial render, not a chart bump.
FLOOR_IMAGES=10
mkdir -p "${cache}/db" "${cache}/tmp"
# grype keeps its DB here; its image layers go through TMPDIR (no setting of its own): both on disk, never /tmp (a 31 GB RAM disk).
export GRYPE_DB_CACHE_DIR="${cache}/db" TMPDIR="${cache}/tmp" GRYPE_CHECK_FOR_APP_UPDATE=false
cleanup_add "${cache}/tmp"
rm -f "${cache}"/report-*.json

# refs ENV: the image references of ENV's render, one per line.
refs() {
  local env="$1" render="${cache}/render-$1.yaml"
  if ! ORRERY_ENV="${env}" "${here}/../addons.sh" render-apps >"${render}" || [[ ! -s "${render}" ]]; then
    fail "${env}: the chart render failed or is empty (see above)"
    return 0
  fi
  grep -hoE '^[[:space:]-]*image:[[:space:]]*["'"'"']?[^"'"'"'[:space:]]+' "${render}" | sed -E 's/^[[:space:]-]*image:[[:space:]]*["'"'"']?//' || true
}

# the image list, into ${cache}/images.txt, and the skipped count into ${skipped}
list_images() {
  local all="${cache}/all-refs.txt" own="${cache}/template-repos.txt" schematic tver
  : >"${all}"
  refs local >>"${all}"
  refs ovh >>"${all}"
  grep -hoE '^[[:space:]-]*image:[[:space:]]*["'"'"']?[^"'"'"'[:space:]]+' talos/manifests/cilium*.yaml | sed -E 's/^[[:space:]-]*image:[[:space:]]*["'"'"']?//' >>"${all}" || true
  schematic="$(tr -d '[:space:]' <image/schematic.id)"
  tver="$(tr -d '[:space:]' <image/talos-version)"
  echo "factory.talos.dev/installer/${schematic}:${tver}" >>"${all}"
  sort -u -o "${all}" "${all}"
  # the template's own images: registry/repository of each entry under images: in gitops/values/app.yaml
  yq '.images[] | .registry + "/" + .repository' gitops/values/app.yaml >"${own}"
  skipped=0
  : >"${cache}/images.txt"
  local ref repo hit
  while IFS= read -r ref; do
    hit=0
    while IFS= read -r repo; do
      [[ -n "${repo}" && ("${ref}" == "${repo}@"* || "${ref}" == "${repo}:"* || "${ref}" == "${repo}") ]] && hit=1
    done <"${own}"
    if [[ "${hit}" == 1 ]]; then skipped=$((skipped + 1)); else echo "${ref}" >>"${cache}/images.txt"; fi
  done <"${all}"
}

# one_image REF: scan REF in its registry, write its report, print its table line (and the ⚠ when it has critical or high findings).
one_image() {
  local ref="$1" slug report log rc=0 line crit high med low dig
  slug="$(tr -c 'A-Za-z0-9._\n-' '_' <<<"${ref}")"
  report="${cache}/report-${slug}.json"
  log="${cache}/scan-${slug}.log"
  retry --attempts 2 --delay 10 --timeout 900 --label "grype ${ref%%@*}" -- grype "registry:${ref}" --output json --file "${report}" >"${log}" 2>&1 || rc=$?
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

skipped=0 scanned=0 TOTAL_CRIT=0 TOTAL_HIGH=0
step "image list"
list_images
n="$(wc -l <"${cache}/images.txt")"
if ((n == 0)); then
  fail "the image list is empty (0 images)"
elif ((n < FLOOR_IMAGES)); then
  fail "found ${n} third-party images, at least ${FLOOR_IMAGES} expected (a render that shrank, or a pattern that matched nothing)"
else
  pass "${n} third-party images to scan; ${skipped} skipped (the template's own images, scanned by the template's CI)"
  step "vulnerability DB"
  db_rc=0
  retry --attempts 3 --delay 10 --timeout 600 --label "grype db update" -- run_read grype db update || db_rc=$?
  if ((db_rc != 0)); then
    fail "the grype vulnerability DB could not be fetched (exit ${db_rc}; network, or the DB listing)"
  else
    pass "vulnerability DB in ${cache}/db"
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
      ((TOTAL_CRIT + TOTAL_HIGH == 0)) || alert "${TOTAL_CRIT} critical and ${TOTAL_HIGH} high findings over ${scanned} images (advisory; reports in ${cache}/report-*.json)"
    fi
  fi
fi
rm -rf "${cache}/tmp"
summary
