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
  mkdir -p "${T}/gitops/coredns" "${T}/gitops/values" "${T}/gitops/policies/tests"
  printf 'spec:\n  containers:\n    - image: registry.example/gitops/coredns:v1\n' > "${T}/gitops/coredns/deployment.yaml"
  printf 'image:\n  tag: v1\n' > "${T}/gitops/values/x.yaml"
  printf 'spec:\n  containers:\n    - image: registry.example/fixture/not-scanned:v1\n' > "${T}/gitops/policies/tests/pod.yaml"
  printf 'v1.2.3\n' > "${T}/image/kubernetes-version"
  cp -r "${ROOT}/scripts" "${T}/scripts"
  cat > "${T}/scripts/addons.sh" <<'EOS'
#!/usr/bin/env bash
[[ -z "${STUB_RENDER_FAIL:-}" || ( "${STUB_RENDER_FAIL}" != 1 && "${STUB_RENDER_FAIL}" != "${ORRERY_ENV}" ) ]] || exit 1
for i in $(seq 1 "${STUB_IMAGES:-31}"); do printf -- '---\nkind: Pod\nspec:\n  containers:\n    - name: c\n      image: "registry.example/vendor/img%s:v1"\n' "${i}"; done
printf -- '---\nkind: Pod\nspec:\n  containers:\n    - image: ghcr.io/lodestar-platform/fullstack_template/backend@sha256:aaaa\n'
printf -- '---\nkind: Pod\nmetadata:\n  annotations:\n    "helm.sh/hook": test-success\nspec:\n  containers:\n    - image: registry.example/tests/bats:v1\n'
printf -- '---\nkind: Pod\nmetadata:\n  annotations:\n    "helm.sh/hook": pre-install\nspec:\n  containers:\n    - image: registry.example/hooks/pre:v1\n'
printf -- '---\nkind: Cluster\nspec:\n  imageName: registry.example/db/postgres:16\n'
cat <<'EOY'
---
kind: Deployment
spec:
  template:
    spec:
      containers:
        - name: operator
          args:
            - --prometheus-config-reloader=registry.example/prom/config-reloader:v1
            - --acme-http01-solver-image=registry.example/acme/solver:v1
            - --image-pull-policy=Always
            - --log-level=info
          env:
            - name: CSI_ATTACHER_IMAGE
              value: registry.example/csi/attacher:v1
            - name: IMAGE_PULL_POLICY
              value: IfNotPresent
        - name: manager
          command: [longhorn-manager]
          args: ["-d", "daemon", "--engine-image", "longhornio/longhorn-engine:v1", "--instance-manager-image=longhornio/longhorn-instance-manager:v1"]
---
kind: ConfigMap
data:
  SIDECAR_IMAGE: "registry.example/cm/sidecar:v1@sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
  OTHER: "registry.example/cm/not-an-image-key:v1"
EOY
EOS
  chmod +x "${T}/scripts/addons.sh"
  printf 'abc123\n' > "${T}/image/schematic.id"
  printf 'v9.9.9\n' > "${T}/image/talos-version"
  printf '        image: "quay.io/cilium/cilium:v1@sha256:bbbb"\n' > "${T}/talos/manifests/cilium.yaml"
  cp "${T}/talos/manifests/cilium.yaml" "${T}/talos/manifests/cilium.ovh.yaml"
  printf 'images:\n  backend:\n    registry: ghcr.io\n    repository: lodestar-platform/fullstack_template/backend\n  frontend:\n    registry: ghcr.io\n    repository: lodestar-platform/fullstack_template/frontend\n' > "${T}/gitops/values/app.yaml"
  cat > "${BATS_TEST_TMPDIR}/bin/grype" <<'EOS'
#!/usr/bin/env bash
touch "${STUB_CALLS}.grype-called"
printf '%s TMPDIR=%s DB=%s\n' "$*" "${TMPDIR}" "${GRYPE_DB_CACHE_DIR}" >> "${STUB_CALLS}"
if [[ "$1" == db ]]; then echo "stub grype db" >&2; exit "${STUB_RC_DB:-0}"; fi
ref="${1#registry:}"
while [[ $# -gt 0 ]]; do [[ "$1" != --file ]] || out="$2"; shift; done
if [[ -n "${STUB_PULL_FAIL:-}" && "${ref}" == *"${STUB_PULL_FAIL}"* ]]; then echo "stub grype: pull failed for ${ref}" >&2; exit 1; fi
if [[ -n "${STUB_GRYPE_JSON:-}" ]]; then cp "${STUB_GRYPE_JSON}" "${out}"
else printf '{"matches":[{"vulnerability":{"id":"CVE-1","severity":"Critical"}},{"vulnerability":{"id":"CVE-1","severity":"Critical"}},{"vulnerability":{"id":"CVE-2","severity":"Low"}}],"source":{"target":{"manifestDigest":"sha256:dddd"}}}\n' > "${out}"; fi
exit "${STUB_RC_GRYPE:-0}"
EOS
  printf '#!/usr/bin/env bash\nprintf "talosctl %%s\\n" "$*" >> "${STUB_CALLS}"\n[[ -z "${STUB_RC_TALOSCTL:-}" ]] || exit "${STUB_RC_TALOSCTL}"\nfor i in $(seq 1 "${STUB_TALOS:-6}"); do echo "registry.example/talos/img${i}:v1"; done\n' > "${BATS_TEST_TMPDIR}/bin/talosctl"
  printf '#!/usr/bin/env bash\nexit 0\n' > "${BATS_TEST_TMPDIR}/bin/sleep"
  chmod +x "${BATS_TEST_TMPDIR}/bin/talosctl" "${BATS_TEST_TMPDIR}/bin/grype" "${BATS_TEST_TMPDIR}/bin/sleep"
  stub_path "${BATS_TEST_TMPDIR}/bin"
  export STUB_CALLS="${BATS_TEST_TMPDIR}/calls"
  : > "${STUB_CALLS}"
  unset CI GITHUB_ACTIONS DRY_RUN STUB_RC_TALOSCTL STUB_RC_DB STUB_RC_GRYPE STUB_GRYPE_JSON STUB_PULL_FAIL STUB_RENDER_FAIL STUB_IMAGES
  export NO_COLOR=1 TMPDIR="${BATS_TEST_TMPDIR}" ORRERY_TOOLS_DIR="${T}/.tools"
}

@test "addons-scan.sh: 49 images, the template's and a test hook skipped and counted, one table with critical and high per image, exit 0 on findings" {
  run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 0 ]
  grep -qxF "✓ 49 third-party images to scan (${T}/.tools/cache/grype/images.txt): from the renders 34, from args, env and ConfigMaps 6, from gitops/ manifests 1, Talos system 8 (a ref in two sources counts in each)" <<<"${stderr}"
  grep -qx '✓ skipped 2: 1 built by the template (its own CI scans them), 1 Helm test hook (Argo CD never runs one)' <<<"${stderr}"
  grep -qx '⚠ registry.example/vendor/img1:v1: 1 critical, 0 high (0 medium, 1 low or unknown)' <<<"${stderr}"
  grep -qxF '⚠ 49 critical and 0 high findings over 49 images (advisory; reports in '"${T}"'/.tools/cache/grype/report-*.json)' <<<"${stderr}"
  grep -q 'CRITICAL  HIGH IMAGE DIGEST' <<<"${stderr}"
  grep -q 'factory.talos.dev/installer/abc123:v9.9.9 sha256:dddd' <<<"${stderr}"
  [ "$(grep -c '^registry:' "${STUB_CALLS}")" -eq 49 ]
}

@test "addons-scan.sh: the template's image is never scanned, matched by repository" {
  run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 0 ]
  run ! grep -q 'fullstack_template' "${STUB_CALLS}"
}

@test "addons-scan.sh: a Helm test hook's image is skipped and counted; another hook's image is scanned" {
  run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 0 ]
  run ! grep -q 'registry.example/tests/bats' "${STUB_CALLS}"
  grep -q '^registry:registry.example/hooks/pre:v1 ' "${STUB_CALLS}"
}

@test "addons-scan.sh: an imageName (CloudNativePG) and a plain manifest under gitops/ are scanned, a policy test fixture is not" {
  run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 0 ]
  grep -q '^registry:registry.example/db/postgres:16 ' "${STUB_CALLS}"
  grep -q '^registry:registry.example/gitops/coredns:v1 ' "${STUB_CALLS}"
  run ! grep -q 'fixture/not-scanned' "${STUB_CALLS}"
}

@test "addons-scan.sh: the Talos images come from talosctl for the pinned Kubernetes version, plus the installer and talos images" {
  run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 0 ]
  grep -qx 'talosctl image default --k8s-version v1.2.3' "${STUB_CALLS}"
  grep -q '^registry:registry.example/talos/img1:v1 ' "${STUB_CALLS}"
  grep -q '^registry:ghcr.io/siderolabs/talos:v9.9.9 ' "${STUB_CALLS}"
  grep -q '^registry:factory.talos.dev/installer/abc123:v9.9.9 ' "${STUB_CALLS}"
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

@test "addons-scan.sh: the ovh render failing stops the run too, naming ovh, grype never called" {
  STUB_RENDER_FAIL=ovh run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ ovh: the chart render failed or is empty (see above); nothing is scanned' <<<"${stderr}"
  [ ! -e "${STUB_CALLS}.grype-called" ]
}

@test "addons-scan.sh: a render that fails exits 1 naming the environment, before the DB fetch: grype is never called" {
  STUB_RENDER_FAIL=1 run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ local: the chart render failed or is empty (see above); nothing is scanned' <<<"${stderr}"
  [ ! -e "${STUB_CALLS}.grype-called" ]
}

@test "addons-scan.sh: a renders count under its floor fails naming the source, the count and the floor, and grype is never called" {
  STUB_IMAGES=5 run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ the renders gave 8 third-party images, at least 30 expected (a render that shrank, or a pattern that matched nothing); nothing is scanned' <<<"${stderr}"
  [ ! -e "${STUB_CALLS}.grype-called" ]
}

@test "addons-scan.sh: a Talos count under its floor fails naming it, and grype is never called" {
  STUB_TALOS=1 run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ talosctl gave 3 Talos images, at least 8 expected; nothing is scanned' <<<"${stderr}"
  [ ! -e "${STUB_CALLS}.grype-called" ]
}

@test "addons-scan.sh: a container arg, an env value and a ConfigMap key that name an image are scanned (config reloader, engine image, CSI env, acme solver, sidecar)" {
  run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 0 ]
  for r in registry.example/prom/config-reloader:v1 longhornio/longhorn-engine:v1 longhornio/longhorn-instance-manager:v1 registry.example/csi/attacher:v1 registry.example/acme/solver:v1 'registry.example/cm/sidecar:v1@sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc'; do
    grep -qF "registry:${r} " "${STUB_CALLS}" || { echo "not scanned: ${r}"; false; }
  done
}

@test "addons-scan.sh: image-pull-policy args, IMAGE_PULL_POLICY env and a ConfigMap key without image in its name are not images" {
  run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 0 ]
  run ! grep -qE 'registry:(Always|IfNotPresent|info)|not-an-image-key' "${STUB_CALLS}"
}

@test "addons-scan.sh: every source succeeds but every ref is the template's: 0 images left, exit 1 with the empty-list line, grype never called" {
  rm "${T}/gitops/coredns/deployment.yaml"
  printf '        image: "ghcr.io/lodestar-platform/fullstack_template/backend@sha256:bbbb"\n' > "${T}/talos/manifests/cilium.yaml"
  cp "${T}/talos/manifests/cilium.yaml" "${T}/talos/manifests/cilium.ovh.yaml"
  printf '#!/usr/bin/env bash\nprintf -- "---\\nkind: Pod\\nspec:\\n  containers:\\n    - image: ghcr.io/lodestar-platform/fullstack_template/backend@sha256:aaaa\\n"\n' > "${T}/scripts/addons.sh"
  printf 'images:\n  backend:\n    registry: ghcr.io\n    repository: lodestar-platform/fullstack_template/backend\n  installer:\n    registry: factory.talos.dev\n    repository: installer/abc123\n  talos:\n    registry: ghcr.io\n    repository: siderolabs/talos\n' > "${T}/gitops/values/app.yaml"
  STUB_TALOS=0 run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ the image list is empty (0 images); nothing is scanned' <<<"${stderr}"
  [ ! -e "${STUB_CALLS}.grype-called" ]
}

@test "addons-scan.sh: a failing talosctl image default fails with its own line before the DB fetch, grype never called" {
  STUB_RC_TALOSCTL=1 run --separate-stderr "${T}/scripts/check/addons-scan.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ talosctl image default failed (run make tools); nothing is scanned' <<<"${stderr}"
  [ ! -e "${STUB_CALLS}.grype-called" ]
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
