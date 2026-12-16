# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0
ID1=$(printf 'ab%.0s' {1..32})
ID2=$(printf 'cd%.0s' {1..32})
NAME1="talos-${ID1}-v1.14.7-metal-amd64.qcow2"

load lib/stub-path

setup() {
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  IMAGE="${BATS_TEST_DIRNAME}/../scripts/image.sh"
  export ORRERY_IMAGE_DIR="${BATS_TEST_TMPDIR}/image"
  export ORRERY_CACHE_DIR="${BATS_TEST_TMPDIR}/cache"
  mkdir -p "${ORRERY_IMAGE_DIR}"
  cp "${BATS_TEST_DIRNAME}/../image/schematic.yaml" "${ORRERY_IMAGE_DIR}/"
  printf 'v1.14.7\n' > "${ORRERY_IMAGE_DIR}/talos-version"
  : > "${BATS_TEST_TMPDIR}/calls"
  : > "${BATS_TEST_TMPDIR}/downloads"
}

sum_of() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }

@test "first run writes schematic.id and image.sha256, and prints the image path" {
  run --separate-stderr "${IMAGE}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "${ORRERY_CACHE_DIR}/${NAME1}" ]
  [ "$(cat "${ORRERY_IMAGE_DIR}/schematic.id")" = "${ID1}" ]
  [ "$(cat "${ORRERY_IMAGE_DIR}/image.sha256")" = "$(sum_of fake-image-bytes)  ${NAME1}" ]
  [ "$(cat "${output}")" = fake-image-bytes ]
  [ "$(stat -c %a "${ORRERY_CACHE_DIR}")" = 700 ]
  grep -q -- '--data-binary @.*schematic.yaml https://factory.talos.dev/schematics' "${BATS_TEST_TMPDIR}/calls"
  grep -q "factory.talos.dev/image/${ID1}/v1.14.7/metal-amd64.qcow2" "${BATS_TEST_TMPDIR}/downloads"
  [ ! -e "${ORRERY_CACHE_DIR}/${NAME1}.part" ]
}

@test "a later run with a matching sha256 reuses the cached file without downloading" {
  run "${IMAGE}"
  [ "${status}" -eq 0 ]
  : > "${BATS_TEST_TMPDIR}/downloads"
  run --separate-stderr "${IMAGE}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "${ORRERY_CACHE_DIR}/${NAME1}" ]
  [[ "${stderr}" == *"reusing"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/downloads" ]
}

@test "a sha256 mismatch deletes the download and exits 1, naming both sums" {
  printf '%s  %s\n' "$(sum_of fake-image-bytes)" "${NAME1}" > "${ORRERY_IMAGE_DIR}/image.sha256"
  STUB_IMAGE_BYTES=other-bytes run --separate-stderr "${IMAGE}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"$(sum_of fake-image-bytes)"* ]]
  [[ "${stderr}" == *"$(sum_of other-bytes)"* ]]
  [ -z "$(ls -A "${ORRERY_CACHE_DIR}")" ]
  [ -z "${output}" ]
}

@test "a schematic ID that differs from schematic.id updates it and says so" {
  run "${IMAGE}"
  [ "${status}" -eq 0 ]
  STUB_SCHEMATIC_ID=${ID2} run --separate-stderr "${IMAGE}"
  [ "${status}" -eq 0 ]
  [ "$(cat "${ORRERY_IMAGE_DIR}/schematic.id")" = "${ID2}" ]
  [[ "${stderr}" == *"schematic ID changed"* ]]
  [[ "${stderr}" == *"pin changed"*"${NAME1}"*"talos-${ID2}-v1.14.7-metal-amd64.qcow2"* ]]
  [ "${output}" = "${ORRERY_CACHE_DIR}/talos-${ID2}-v1.14.7-metal-amd64.qcow2" ]
}

@test "a schematic reply that is not a 64-hex ID is refused" {
  STUB_SCHEMATIC_ID=nothex run "${IMAGE}"
  [ "${status}" -eq 1 ]
  [ ! -e "${ORRERY_IMAGE_DIR}/schematic.id" ]
}

@test "a cached file that does not match the pin is downloaded again" {
  run "${IMAGE}"
  printf 'tampered' > "${ORRERY_CACHE_DIR}/${NAME1}"
  : > "${BATS_TEST_TMPDIR}/downloads"
  run "${IMAGE}"
  [ "${status}" -eq 0 ]
  [ -s "${BATS_TEST_TMPDIR}/downloads" ]
  [ "$(cat "${ORRERY_CACHE_DIR}/${NAME1}")" = fake-image-bytes ]
}

@test "a failed download leaves no .part file" {
  STUB_CURL_FAIL=1 run "${IMAGE}"
  [ "${status}" -ne 0 ]
  [ -z "$(ls -A "${ORRERY_CACHE_DIR}" 2>/dev/null)" ]
}

@test "a failed download leaves schematic.id and image.sha256 unchanged" {
  run "${IMAGE}"
  [ "${status}" -eq 0 ]
  cp "${ORRERY_IMAGE_DIR}/schematic.id" "${BATS_TEST_TMPDIR}/id.before"
  cp "${ORRERY_IMAGE_DIR}/image.sha256" "${BATS_TEST_TMPDIR}/sha.before"
  STUB_SCHEMATIC_ID=${ID2} STUB_CURL_FAIL_GET=1 run "${IMAGE}"
  [ "${status}" -ne 0 ]
  cmp "${ORRERY_IMAGE_DIR}/schematic.id" "${BATS_TEST_TMPDIR}/id.before"
  cmp "${ORRERY_IMAGE_DIR}/image.sha256" "${BATS_TEST_TMPDIR}/sha.before"
  [ ! -e "${ORRERY_CACHE_DIR}/talos-${ID2}-v1.14.7-metal-amd64.qcow2.part" ]
}

@test "ORRERY_PINS_DIR: the version and the sha256 pin come from that directory, the schematic stays in the image directory" {
  pins="${BATS_TEST_TMPDIR}/pins"
  mkdir -p "${pins}"
  printf 'v1.14.6\n' > "${pins}/talos-version"
  ORRERY_PINS_DIR="${pins}" run --separate-stderr "${IMAGE}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "${ORRERY_CACHE_DIR}/talos-${ID1}-v1.14.6-metal-amd64.qcow2" ]
  grep -q "factory.talos.dev/image/${ID1}/v1.14.6/metal-amd64.qcow2" "${BATS_TEST_TMPDIR}/downloads"
  [ "$(cat "${pins}/image.sha256")" = "$(sum_of fake-image-bytes)  talos-${ID1}-v1.14.6-metal-amd64.qcow2" ]
  [ ! -e "${ORRERY_IMAGE_DIR}/image.sha256" ]
  [ "$(cat "${ORRERY_IMAGE_DIR}/schematic.id")" = "${ID1}" ]
}

@test "ORRERY_PINS_DIR: a download that differs from that directory's sha256 is refused" {
  pins="${BATS_TEST_TMPDIR}/pins"
  mkdir -p "${pins}"
  printf 'v1.14.6\n' > "${pins}/talos-version"
  printf '%s  %s\n' "$(sum_of fake-image-bytes)" "talos-${ID1}-v1.14.6-metal-amd64.qcow2" > "${pins}/image.sha256"
  ORRERY_PINS_DIR="${pins}" STUB_IMAGE_BYTES=other-bytes run --separate-stderr "${IMAGE}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"sha256 mismatch"* ]]
}

@test "the subcommand fetch is the same as no verb; make image prints the ⚠ once and runs image-fetch" {
  run --separate-stderr "${IMAGE}" fetch
  [ "${status}" -eq 0 ]
  [ "${output}" = "${ORRERY_CACHE_DIR}/${NAME1}" ]
  run --separate-stderr "${IMAGE}" bogus
  [ "${status}" -eq 2 ]
  run make -C "${BATS_TEST_DIRNAME}/.." -n image
  [ "$(grep -cF '⚠ make image is now make image-fetch' <<<"${output}")" -eq 1 ]
  [[ "${output}" == *"scripts/image.sh fetch"* ]]
}

@test "curl time limits: the schematic POST has 10 s to connect and 60 s in all" {
  run --separate-stderr "${IMAGE}"
  [ "${status}" -eq 0 ]
  grep -qF -- 'curl --fail --silent --show-error --proto =https --proto-redir =https --connect-timeout 10 --max-time 60 -X POST ' "${BATS_TEST_TMPDIR}/calls"
}

@test "curl time limits: the image download has 10 s to connect, 1800 s in all, and aborts below 10 KiB/s for 60 s" {
  run --separate-stderr "${IMAGE}"
  [ "${status}" -eq 0 ]
  grep -qF -- 'curl --fail --silent --show-error --proto =https --proto-redir =https --connect-timeout 10 --max-time 1800 --speed-limit 10240 --speed-time 60 --location -o ' "${BATS_TEST_TMPDIR}/calls"
}

# standard S36: image.sh builds a local KVM image, so it needs an x86-64 Linux host. The uname stub lives in this test's own directory.
uname_stub() {
  mkdir -p "${BATS_TEST_TMPDIR}/uname"
  printf '#!/bin/bash\ncase "$1" in -s) echo "%s" ;; -m) echo "%s" ;; *) echo "%s" ;; esac\n' "$1" "$2" "$1" >"${BATS_TEST_TMPDIR}/uname/uname"
  chmod +x "${BATS_TEST_TMPDIR}/uname/uname"
  stub_path "${BATS_TEST_TMPDIR}/uname" "${BATS_TEST_DIRNAME}/stubs"
}

@test "image.sh refuses a host that is not x86-64 Linux: exit 2, naming what it found and what it needs, nothing downloaded" {
  local os arch
  for pair in "Linux aarch64" "Darwin x86_64" "Darwin arm64"; do
    read -r os arch <<<"${pair}"
    uname_stub "${os}" "${arch}"
    run --separate-stderr "${IMAGE}"
    [ "${status}" -eq 2 ] || { echo "${pair}: ${status}"; false; }
    [[ "${stderr}" == *"${os} ${arch}"* && "${stderr}" == *"Linux x86_64"* ]] || { echo "${pair}: ${stderr}"; false; }
    [ ! -s "${BATS_TEST_TMPDIR}/downloads" ]
  done
}

@test "image.sh -h does not need an x86-64 Linux host" {
  uname_stub Darwin arm64
  run "${IMAGE}" -h
  [ "${status}" -eq 0 ]
}

@test "image.sh runs on a host that says Linux x86_64" {
  uname_stub Linux x86_64
  run --separate-stderr "${IMAGE}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "${ORRERY_CACHE_DIR}/${NAME1}" ]
}
