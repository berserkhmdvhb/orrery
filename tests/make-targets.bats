#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# Task 10c3: the make targets and the values a person gives them follow NAMING.md N4 (<area>-<verb>, the script's long option in UPPER_SNAKE),
# and every old name works until 2027-01-15 with one ⚠ line. `make -n` prints the recipes without running them (the alias's own line included,
# as text; a sub-make line still runs, with -n). The script-side options each have their test in the script's own file.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  unset CI GITHUB_ACTIONS ORRERY_RENAMES_WARNED UPGRADE_START KEEP KEEP_IMAGE ARGS
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}"
}

# old:new:the recipe the new target runs
TARGETS=(
  'scripts:scripts-check:scripts/check/scripts.sh'
  'tofu:tofu-check:scripts/check/tofu.sh'
  'actions:actions-check:scripts/check/actions.sh'
  'secrets:secrets-check:gitleaks'
  'rules:rules-check:scripts/check/rules.sh'
  'certs:certs-check:scripts/certs.sh check'
  'capacity:capacity-check:scripts/capacity.sh'
  'image:image-fetch:scripts/image.sh fetch'
  'probe:probe-run:scripts/probe.sh run'
  'writer:writer-run:scripts/writer.sh run'
  'writer-verify:writer-check:scripts/writer.sh check'
  'reboot:nodes-reboot:scripts/nodes.sh reboot'
  'upgrade-talos:talos-upgrade:scripts/upgrade.sh talos'
  'upgrade-k8s:k8s-upgrade:scripts/upgrade.sh kubernetes'
  'ca-cert:ca-export:scripts/ca.sh export'
  'render-cilium:cilium-render:scripts/addons.sh render-cilium'
  'render-check:cilium-check:scripts/addons.sh render-check'
  'admission-check:drill-check-images:scripts/drill.sh check-images'
  'etcd-offsite:etcd-offsite-backup:scripts/etcd-offsite.sh backup'
  'talos-bundle:talos-secrets-export:scripts/certs.sh bundle'
)

@test "every old target prints the ⚠ once and runs the new one" {
  local t old new recipe
  for t in "${TARGETS[@]}"; do
    old=${t%%:*} recipe=${t#*:*:} new=${t#*:} new=${new%%:*}
    run make -C "${ROOT}" -n "${old}"
    [ "${status}" -eq 0 ] || { echo "make ${old}: ${output}"; false; }
    [ "$(grep -cF "⚠ make ${old} is now make ${new}; make ${old} stops working on 2027-01-15" <<<"${output}")" -eq 1 ] || { echo "make ${old}: ${output}"; false; }
    [[ "${output}" == *"${recipe}"* ]] || { echo "make ${old}: ${output}"; false; }
    run make -C "${ROOT}" -n "${new}"
    [ "${status}" -eq 0 ]
    [[ "${output}" != *"⚠"* ]]
  done
}

@test "make help lists every target of .PHONY with a help line, and the old targets under Renamed" {
  local n t phony
  run make -C "${ROOT}" help
  [ "${status}" -eq 0 ]
  # one .PHONY line for each group; every target of the file is in one of them, once
  read -r -a phony <<<"$(sed -n 's/^\.PHONY: //p' "${ROOT}/Makefile" | tr '\n' ' ')"
  [ "${#phony[@]}" -ge 70 ]
  [ "$(printf '%s\n' "${phony[@]}" | sort)" = "$(grep -oE '^[a-z][a-z0-9-]*:' "${ROOT}/Makefile" | tr -d : | sort -u)" ]
  for n in "${phony[@]}"; do
    grep -qE "^  ${n} +[^ ]" <<<"${output}" || { echo "no help line for ${n}"; false; }
  done
  renamed=$(grep '^Renamed (until 2027-01-15):' <<<"${output}")
  [ -n "${renamed}" ]
  for t in "${TARGETS[@]}"; do [[ " ${renamed} " == *" ${t%%:*} "* ]] || { echo "${t%%:*} is not listed as renamed"; false; }; done
}

@test "make help fits on a screen: every line of the list is at most 100 characters, in groups" {
  run make --no-print-directory -C "${ROOT}" help
  [ "$(grep -c '^[A-Z]' <<<"${output}")" -ge 10 ]
  awk '!/^Renamed/ && length > 100 { print; long = 1 } END { exit long }' <<<"${output}"
}

@test "make help TARGET= explains one command, and an unknown one is exit 2" {
  run make --no-print-directory -C "${ROOT}" help TARGET=etcd-offsite-fetch
  [ "${status}" -eq 0 ]
  [[ "${lines[0]}" == "etcd-offsite-fetch: "* && "${output}" == *"KEEP=1"* && "${output}" != *"etcd-recover"* ]]
  run --separate-stderr make --no-print-directory -C "${ROOT}" help TARGET=nope
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"no target of that name"* ]]
  # a value of the environment is no option, and a shell never sees the text
  TARGET=etcd-recover run make --no-print-directory -C "${ROOT}" help
  [[ "${output}" == "Available Makefile commands:"* ]]
  run make --no-print-directory -C "${ROOT}" help TARGET='$(touch x)`touch x`"; touch x'
  [ "${status}" -eq 2 ]
  [ ! -e "${ROOT}/x" ]
}

@test "make help is the default goal" {
  run make --no-print-directory -C "${ROOT}"
  [[ "${output}" == "Available Makefile commands:"* ]]
}

@test "the old bare gate names are gone from check: it runs every gate under the new names" {
  run make -C "${ROOT}" -n check
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"⚠"* ]]
  for n in gitleaks scripts/check/actions.sh scripts/check/scripts.sh scripts/check/rules.sh scripts/check/tofu.sh; do [[ "${output}" == *"${n}"* ]]; done
}

@test "a make variable is the script's long option: values reach the script as options, never through the environment" {
  run make -C "${ROOT}" -n probe-run DURATION_SECONDS=30 HOST=h.test CA_CERT_FILE=/ca.crt ADDRESS=192.0.2.7
  [[ "${output}" == *'scripts/probe.sh run --duration-seconds "30" --host "h.test" --ca-cert-file "/ca.crt" --address "192.0.2.7"'* ]]
  run make -C "${ROOT}" -n host-report WATCH_FILE=w.tsv MARGIN_GIB=8 SCRATCH_GIB=2
  [[ "${output}" == *'scripts/host.sh report --watch-file "w.tsv" --margin-gib "8" --scratch-gib "2"'* ]]
  run make -C "${ROOT}" -n host-watch INTERVAL_SECONDS=5 OUTPUT_FILE=f.tsv
  [[ "${output}" == *'scripts/host.sh watch --interval-seconds "5" --output-file "f.tsv"'* ]]
  run make -C "${ROOT}" -n etcd-offsite-fetch SNAPSHOT_NAME=20261201T000000Z.db.age BUILD_ID=deadbeef OUTPUT_DIR=/x KEEP=1
  [[ "${output}" == *'--snapshot-name "20261201T000000Z.db.age" --build-id "deadbeef" --output-dir "/x" --keep'* ]]
  run make -C "${ROOT}" -n certs-check MIN_DAYS=9
  [[ "${output}" == *'scripts/certs.sh check --min-days "9"'* ]]
  run make -C "${ROOT}" -n gitops-up REVISION=feat/x
  [[ "${output}" == *'scripts/gitops.sh up --revision "feat/x"'* ]]
  run make -C "${ROOT}" -n etcd-recover SNAPSHOT_FILE=s.db.age
  [[ "${output}" == *'scripts/etcd.sh recover --snapshot-file "s.db.age"'* ]]
  run make -C "${ROOT}" -n writer-run DURATION_SECONDS=30 AVOID_NODES=a,b
  [[ "${output}" == *'scripts/writer.sh run --duration-seconds "30" --avoid-nodes "a,b"'* ]]
  run make -C "${ROOT}" -n talos-upgrade TO_VERSION=v1.14.7
  [[ "${output}" == *'scripts/upgrade.sh talos --to-version "v1.14.7"'* ]]
  run make -C "${ROOT}" -n ovh-check KEEP_IMAGE=1
  [[ "${output}" == *'scripts/ovh-check.sh --keep-image'* ]]
}

@test "the old per-target variables work as the new ones, each with the ⚠ once (the ones of the scripts' own tests aside)" {
  run --separate-stderr make -C "${ROOT}" -n probe DURATION=30 PROBE_HOST=h.test PROBE_CACERT=/ca.crt PROBE_ADDR=192.0.2.7
  [ "${status}" -eq 0 ]
  [[ "${output}" == *'--duration-seconds "30" --host "h.test" --ca-cert-file "/ca.crt" --address "192.0.2.7"'* ]]
  local v
  for v in DURATION:DURATION_SECONDS PROBE_HOST:HOST PROBE_CACERT:CA_CERT_FILE PROBE_ADDR:ADDRESS; do
    [ "$(grep -cF "⚠ ${v%%:*} is now ${v#*:}; ${v%%:*} stops working on 2027-01-15" <<<"${stderr}")" -eq 1 ]
  done
  run --separate-stderr make -C "${ROOT}" -n ovh-check ARGS=--keep-image
  [[ "${output}" == *'scripts/ovh-check.sh --keep-image'* ]]
  [ "$(grep -cF '⚠ ARGS=--keep-image is now KEEP_IMAGE=1; ARGS=--keep-image stops working on 2027-01-15' <<<"${stderr}")" -eq 1 ]
}

@test "an old and a new variable with different values stop make: exit 2, naming both" {
  run --separate-stderr make -C "${ROOT}" -n probe-run DURATION=30 DURATION_SECONDS=40
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ DURATION and DURATION_SECONDS are both set, to different values; set only DURATION_SECONDS"* ]]
}

@test "the old AVOID, with spaces, becomes AVOID_NODES with commas" {
  run --separate-stderr make -C "${ROOT}" -n writer-run DURATION_SECONDS=30 AVOID="n1 n2"
  [[ "${output}" == *'--avoid-nodes "n1,n2"'* ]]
}

@test "N3.5: UPGRADE_START reads 1, true, yes and on as on, and 0, false, no, off and empty as off; anything else stops with exit 2" {
  local v
  for v in 1 true yes on; do
    run make -C "${ROOT}" -pn help UPGRADE_START="${v}"
    grep -q '^ORRERY_PINS_DIR := .*/image/upgrade-start$' <<<"${output}" || { echo "UPGRADE_START=${v} is off"; false; }
  done
  for v in 0 false no off ''; do
    run make -C "${ROOT}" -pn help UPGRADE_START="${v}"
    ! grep -q '^ORRERY_PINS_DIR :=' <<<"${output}" || { echo "UPGRADE_START=${v} is on"; false; }
  done
  run --separate-stderr make -C "${ROOT}" -n up UPGRADE_START=maybe
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ UPGRADE_START=maybe: use 1 or 0"* ]]
}

@test "N3.5: KEEP and KEEP_IMAGE read the same values" {
  run make -C "${ROOT}" -n etcd-offsite-fetch KEEP=0
  [[ "${output}" != *"--keep"* ]]
  run make -C "${ROOT}" -n etcd-offsite-fetch KEEP=yes
  [[ "${output}" == *"--keep"* ]]
  run make -C "${ROOT}" -n ovh-check KEEP_IMAGE=off
  [[ "${output}" != *"--keep-image"* ]]
  run --separate-stderr make -C "${ROOT}" -n ovh-check KEEP_IMAGE=2
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ KEEP_IMAGE=2: use 1 or 0"* ]]
}

@test "a per-target variable counts only on the command line: exported values pass no option and print no ⚠" {
  export NAME=x FILE=f VERSION=v1 HOST=h DURATION_SECONDS=9 DURATION=8 DIR=/d OUT=o KEEP=1 KEEP_IMAGE=1 ADDRESS=a AVOID=n1 \
    PROBE_HOST=ph GITOPS_REVISION=gr CERT_MIN_DAYS=3 REVISION=r MIN_DAYS=4 ARGS=--keep TO_VERSION=v2 NODE=n INTERVAL=5
  run --separate-stderr make -C "${ROOT}" -n probe-run writer-run writer-check etcd-recover etcd-offsite-fetch host-report host-watch \
    talos-upgrade nodes-reboot gitops-up certs-check ovh-check
  [ "${status}" -eq 0 ]
  [[ "${stderr}" != *"⚠"* ]]
  [[ "${output}" != *"--duration-seconds \"9\""* && "${output}" != *"--host"* && "${output}" != *"--snapshot-name"* && "${output}" != *"--to-version \"v"* ]]
  [[ "${output}" != *"--keep"* && "${output}" != *"--revision"* && "${output}" != *"--min-days"* && "${output}" != *"--acks-file \"f\""* && "${output}" != *"--node"* ]]
}

@test "the same values on the command line are passed" {
  run make -C "${ROOT}" -n probe-run DURATION_SECONDS=9 HOST=h
  [[ "${output}" == *'--duration-seconds "9" --host "h"'* ]]
  run make -C "${ROOT}" -n etcd-offsite-fetch NAME=20261201T000000Z.db.age
  [[ "${output}" == *'--snapshot-name "20261201T000000Z.db.age"'* ]]
  run --separate-stderr make -C "${ROOT}" -n talos-upgrade VERSION=v1
  [[ "${output}" == *'--to-version "v1"'* ]]
  [[ "${stderr}" == *"⚠ VERSION is now TO_VERSION"* ]]
}
