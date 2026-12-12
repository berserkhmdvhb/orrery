# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0

# scripts/ovh-image.sh: the Talos OpenStack image for OVHcloud, with curl and openstack stubbed.

ID=$(printf 'ab%.0s' {1..32})
P12=${ID:0:12}
NAME="orrery-talos-v1.14.7-${P12}"
FILE="talos-${ID}-v1.14.7-openstack-amd64.raw.xz"

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  export PATH="${BATS_TEST_DIRNAME}/stubs:${ROOT}/.tools/bin:${PATH}"
  SCRIPT="${BATS_TEST_DIRNAME}/../scripts/ovh-image.sh"
  export ORRERY_ENV=ovh
  export HOME="${BATS_TEST_TMPDIR}/home"
  export ORRERY_IMAGE_DIR="${BATS_TEST_TMPDIR}/image"
  export ORRERY_CACHE_DIR="${BATS_TEST_TMPDIR}/cache"
  export ORRERY_OVH_OPENSTACK_ENV="${BATS_TEST_TMPDIR}/ovh.env"
  mkdir -p "${ORRERY_IMAGE_DIR}" "${HOME}"
  printf '%s\n' "${ID}" > "${ORRERY_IMAGE_DIR}/schematic.id"
  printf 'v1.14.7\n' > "${ORRERY_IMAGE_DIR}/talos-version"
  printf 'rawdisk-content' | xz > "${BATS_TEST_TMPDIR}/served.xz"
  export STUB_CURL_FILE="${BATS_TEST_TMPDIR}/served.xz"
  SUM=$(sha256sum "${STUB_CURL_FILE}" | cut -d' ' -f1)
  printf '%s  %s\n' "${SUM}" "${FILE}" > "${ORRERY_IMAGE_DIR}/openstack.sha256"
  cat > "${ORRERY_OVH_OPENSTACK_ENV}" <<'EOS'
OS_AUTH_URL=https://auth.example.invalid/v3
OS_IDENTITY_API_VERSION=3
OS_USER_DOMAIN_NAME=Default
OS_PROJECT_DOMAIN_NAME=Default
OS_PROJECT_ID=abc123
OS_USERNAME=user-1
OS_PASSWORD=s3cr3t-pw-VALUE
OS_REGION_NAME=GRA11
EOS
  chmod 600 "${ORRERY_OVH_OPENSTACK_ENV}"
  : > "${BATS_TEST_TMPDIR}/calls"
  : > "${BATS_TEST_TMPDIR}/downloads"
}

@test "no image yet: downloads the openstack raw.xz, uploads the raw disk, prints name and ID only" {
  run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "${NAME} 11111111-2222-3333-4444-555555555555" ]
  grep -q "GET https://factory.talos.dev/image/${ID}/v1.14.7/openstack-amd64.raw.xz" "${BATS_TEST_TMPDIR}/downloads"
  grep -q -- "image create --private --disk-format raw --container-format bare" "${BATS_TEST_TMPDIR}/calls"
  grep -q -- "--property orrery=lab --property talos=v1.14.7 --property schematic=${P12}" "${BATS_TEST_TMPDIR}/calls"
  [ "$(cat "${BATS_TEST_TMPDIR}/uploaded")" = rawdisk-content ]
  [ -f "${ORRERY_CACHE_DIR}/${FILE}" ]
}

@test "the decompressed raw is deleted after the upload" {
  run "${SCRIPT}"
  [ "${status}" -eq 0 ]
  raw=$(cat "${BATS_TEST_TMPDIR}/uploaded-from")
  [ -n "${raw}" ]
  [ ! -e "${raw}" ]
  [[ "${raw}" == "${ORRERY_CACHE_DIR}"/* ]]
}

@test "the list asks for private, active images with the three properties" {
  run "${SCRIPT}"
  grep -q -- "image list --private --status active --property orrery=lab --property talos=v1.14.7 --property schematic=${P12}" "${BATS_TEST_TMPDIR}/calls"
}

@test "an active image with the properties is reused: no download, no upload" {
  STUB_OS_LIST="99999999-aaaa-bbbb-cccc-dddddddddddd" run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "${NAME} 99999999-aaaa-bbbb-cccc-dddddddddddd" ]
  [ ! -s "${BATS_TEST_TMPDIR}/downloads" ]
  [ "$(grep -c "image create" "${BATS_TEST_TMPDIR}/calls")" = 0 ]
  [[ "${stderr}" == *"reusing"* ]]
}

@test "a sha256 mismatch fails, names both sums, uploads nothing and leaves no partial file" {
  printf '%s  %s\n' "$(printf 'x' | sha256sum | cut -d' ' -f1)" "${FILE}" > "${ORRERY_IMAGE_DIR}/openstack.sha256"
  run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"sha256 mismatch"* ]]
  [[ "${stderr}" == *"${SUM}"* ]]
  [ -z "${output}" ]
  [ "$(grep -c "image create" "${BATS_TEST_TMPDIR}/calls")" = 0 ]
  [ -z "$(ls -A "${ORRERY_CACHE_DIR}")" ]
}

@test "no pin yet: the first run records it" {
  rm "${ORRERY_IMAGE_DIR}/openstack.sha256"
  run "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(cat "${ORRERY_IMAGE_DIR}/openstack.sha256")" = "${SUM}  ${FILE}" ]
}

@test "a cached file that matches the pin is not downloaded again" {
  run "${SCRIPT}"
  : > "${BATS_TEST_TMPDIR}/downloads"
  run "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ ! -s "${BATS_TEST_TMPDIR}/downloads" ]
}

@test "the credentials reach openstack, and the password is in no output or call" {
  run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q "OS_USERNAME=user-1 OS_REGION_NAME=GRA11 password_set=yes" "${BATS_TEST_TMPDIR}/os-env"
  [[ "${output}${stderr}" != *"s3cr3t-pw-VALUE"* ]]
  [ "$(grep -c "s3cr3t-pw-VALUE" "${BATS_TEST_TMPDIR}/calls")" = 0 ]
}

@test "an openstack failure does not print the password either" {
  STUB_OS_FAIL=1 run --separate-stderr "${SCRIPT}"
  [ "${status}" -ne 0 ]
  [[ "${output}${stderr}" != *"s3cr3t-pw-VALUE"* ]]
}

@test "a credentials file with mode 644 is refused before any call" {
  chmod 644 "${ORRERY_OVH_OPENSTACK_ENV}"
  run --separate-stderr "${SCRIPT}"
  [ "${status}" -ne 0 ]
  [[ "${stderr}" == *"mode 600"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "the default credentials path is under HOME/.config/orrery" {
  unset ORRERY_OVH_OPENSTACK_ENV
  run --separate-stderr "${SCRIPT}"
  [ "${status}" -ne 0 ]
  [[ "${stderr}" == *"${HOME}/.config/orrery/ovh-openstack.env"* ]]
}

@test "-h exits 0" {
  run "${SCRIPT}" -h
  [ "${status}" -eq 0 ]
}
