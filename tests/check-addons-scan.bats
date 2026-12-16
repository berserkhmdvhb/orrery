#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0
load lib/stub-path

# scripts/check/addons-scan.sh. Each test copies scripts/ into its own directory with its own image/, gitops/ and talos/ files; the stubs are
# grype (appends its argv, TMPDIR and GRYPE_DB_CACHE_DIR to $STUB_CALLS; `db update` exits $STUB_RC_DB; a scan fails for the image in $STUB_PULL_FAIL,
# else writes $STUB_GRYPE_JSON, or a report with one critical, to --file), scripts/addons.sh (render-apps prints $STUB_IMAGES images and the
# template's backend image, or fails with $STUB_RENDER_FAIL) and sleep (so a retry does not wait). The real grype never runs.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  T="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${T}/image" "${T}/gitops/values" "${T}/talos/manifests" "${BATS_TEST_TMPDIR}/bin"
  cp -r "${ROOT}/scripts" "${T}/scripts"
  cat > "${T}/scripts/addons.sh" <<'EOS'
#!/usr/bin/env bash
[[ -z "${STUB_RENDER_FAIL:-}" ]] || exit 1
for i in $(seq 1 "${STUB_IMAGES:-11}"); do printf '        image: "registry.example/vendor/img%s:v1"\n' "${i}"; done
printf '        - image: ghcr.io/lodestar-platform/fullstack_template/backend@sha256:aaaa\n'
EOS
  chmod +x "${T}/scripts/addons.sh"
  printf 'abc123\n' > "${T}/image/schematic.id"
  printf 'v9.9.9\n' > "${T}/image/talos-version"
  printf '        image: "quay.io/cilium/cilium:v1@sha256:bbbb"\n' > "${T}/talos/manifests/cilium.yaml"
  printf 'images:\n  backend:\n    registry: ghcr.io\n    repository: lodestar-platform/fullstack_template/backend\n  frontend:\n    registry: ghcr.io\n    repository: lodestar-platform/fullstack_template/frontend\n' > "${T}/gitops/values/app.yaml"
  cat > "${BATS_TEST_TMPDIR}/bin/grype" <<'EOS'
#!/usr/bin/env bash
printf '%s TMPDIR=%s DB=%s\n' "$*" "${TMPDIR}" "${GRYPE_DB_CACHE_DIR}" >> "${STUB_CALLS}"
if [[ "$1" == db ]]; then echo "stub grype db" >&2; exit "${STUB_RC_DB:-0}"; fi
ref="${1#registry:}"
while [[ $# -gt 0 ]]; do [[ "$1" != --file ]] || out="$2"; shift; done
if [[ -n "${STUB_PULL_FAIL:-}" && "${ref}" == *"${STUB_PULL_FAIL}"* ]]; then echo "stub grype: pull failed for ${ref}" >&2; exit 1; fi
if [[ -n "${STUB_GRYPE_JSON:-}" ]]; then cp "${STUB_GRYPE_JSON}" "${out}"
else printf '{"matches":[{"vulnerability":{"id":"CVE-1","severity":"Critical"}},{"vulnerability":{"id":"CVE-1","severity":"Critical"}},{"vulnerability":{"id":"CVE-2","severity":"Low"}}],"source":{"target":{"manifestDigest":"sha256:dddd"}}}\n' > "${out}"; fi
exit "${STUB_RC_GRYPE:-0}"
EOS
  printf '#!/usr/bin/env bash\nexit 0\n' > "${BATS_TEST_TMPDIR}/bin/sleep"
  chmod +x "${BATS_TEST_TMPDIR}/bin/grype" "${BATS_TEST_TMPDIR}/bin/sleep"
  stub_path "${BATS_TEST_TMPDIR}/bin"
  export STUB_CALLS="${BATS_TEST_TMPDIR}/calls"
  : > "${STUB_CALLS}"
  unset CI GITHUB_ACTIONS DRY_RUN STUB_RC_DB STUB_RC_GRYPE STUB_GRYPE_JSON STUB_PULL_FAIL STUB_RENDER_FAIL STUB_IMAGES
  export NO_COLOR=1 TMPDIR="${BATS_TEST_TMPDIR}" ORRERY_TOOLS_DIR="${T}/.tools"
}

@test "addons-scan.sh: 13 images, the template's skipped and counted, one table with critical and high per image, exit 0 on findings" {
  run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 0 ]
  grep -qx '✓ 13 third-party images to scan; 1 skipped (the template'"'"'s own images, scanned by the template'"'"'s CI)' <<<"${stderr}"
  grep -qx '⚠ registry.example/vendor/img1:v1: 1 critical, 0 high (0 medium, 1 low or unknown)' <<<"${stderr}"
  grep -qxF '⚠ 13 critical and 0 high findings over 13 images (advisory; reports in '"${T}"'/.tools/cache/grype/report-*.json)' <<<"${stderr}"
  grep -q 'CRITICAL  HIGH IMAGE DIGEST' <<<"${stderr}"
  grep -q 'factory.talos.dev/installer/abc123:v9.9.9 sha256:dddd' <<<"${stderr}"
  [ "$(grep -c '^registry:' "${STUB_CALLS}")" -eq 13 ]
}

@test "addons-scan.sh: the template's image is never scanned, matched by repository" {
  run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 0 ]
  run ! grep -q 'fullstack_template' "${STUB_CALLS}"
}

@test "addons-scan.sh: each image is scanned from its registry, the DB and the layers stay under .tools/cache/grype, not /tmp" {
  run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 0 ]
  grep -q "^registry:quay.io/cilium/cilium:v1@sha256:bbbb --output json --file ${T}/.tools/cache/grype/report-quay.io_cilium_cilium_v1_sha256_bbbb.json TMPDIR=${T}/.tools/cache/grype/tmp DB=${T}/.tools/cache/grype/db$" "${STUB_CALLS}"
  [ "$(grep -c '^db update ' "${STUB_CALLS}")" -eq 1 ]
  [ ! -e "${T}/.tools/cache/grype/tmp" ] || [ -z "$(ls -A "${T}/.tools/cache/grype/tmp")" ]
  [ -f "${T}/.tools/cache/grype/report-quay.io_cilium_cilium_v1_sha256_bbbb.json" ]
}

@test "addons-scan.sh: no critical or high finding is a ✓ line and no ⚠ total" {
  printf '{"matches":[],"source":{"target":{"manifestDigest":"sha256:eeee"}}}\n' > "${BATS_TEST_TMPDIR}/clean.json"
  STUB_GRYPE_JSON="${BATS_TEST_TMPDIR}/clean.json" run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 0 ]
  grep -qx '✓ registry.example/vendor/img1:v1: no critical or high finding (0 medium, 0 low or unknown)' <<<"${stderr}"
  run ! grep -q 'critical and' <<<"${stderr}"
}

@test "addons-scan.sh: a render that fails fails the step, naming the environment, and nothing is scanned" {
  STUB_RENDER_FAIL=1 run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ local: the chart render failed or is empty (see above)' <<<"${stderr}"
  [ ! -s "${STUB_CALLS}" ]
}

@test "addons-scan.sh: fewer images than the floor fails and says how many" {
  STUB_IMAGES=2 run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ found 4 third-party images, at least 10 expected (a render that shrank, or a pattern that matched nothing)' <<<"${stderr}"
  [ ! -s "${STUB_CALLS}" ]
}

@test "addons-scan.sh: an empty image list fails with its count" {
  rm "${T}/talos/manifests/cilium.yaml"
  : > "${T}/scripts/addons.sh"
  run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *'✗ local: the chart render failed or is empty (see above)'* ]]
}

@test "addons-scan.sh: a DB that cannot be fetched fails in one line and scans nothing" {
  STUB_RC_DB=1 run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ the grype vulnerability DB could not be fetched (exit 1; network, or the DB listing)' <<<"${stderr}"
  [ "$(grep -c '^db update ' "${STUB_CALLS}")" -eq 3 ]
  run ! grep -q '^registry:' "${STUB_CALLS}"
}

@test "addons-scan.sh: an image that cannot be pulled fails, naming it, and the others are still scanned" {
  STUB_PULL_FAIL=img3 run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"stub grype: pull failed for registry.example/vendor/img3:v1"* ]]
  [[ "${stderr}" == *"✗ registry.example/vendor/img3:v1: grype could not scan it (exit 1; the log is "* ]]
  grep -q 'registry.example/vendor/img4:v1' "${STUB_CALLS}"
}

@test "addons-scan.sh: a crash that wrote no report fails" {
  STUB_RC_GRYPE=3 run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ registry.example/vendor/img1:v1: grype could not scan it (exit 3"* ]]
}

@test "addons-scan.sh: a report that is not JSON, or has no matches list, fails" {
  printf '{"source":{}}\n' > "${BATS_TEST_TMPDIR}/nomatches.json"
  STUB_GRYPE_JSON="${BATS_TEST_TMPDIR}/nomatches.json" run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ registry.example/vendor/img1:v1: grype wrote no report with a matches list (the log is "* ]]
  : > "${BATS_TEST_TMPDIR}/empty.json"
  STUB_GRYPE_JSON="${BATS_TEST_TMPDIR}/empty.json" run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"grype wrote no report with a matches list"* ]]
}

@test "addons-scan.sh: grype missing: exit 127 naming it" {
  rm "${BATS_TEST_TMPDIR}/bin/grype"
  PATH="${BATS_TEST_TMPDIR}/bin:/usr/bin:/bin" run -127 --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [[ "${stderr}" == *grype* ]]
}
