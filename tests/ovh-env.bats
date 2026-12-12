# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# scripts/lib/ovh-env.sh: ovh_env_load reads the credentials file as data, never as shell.

setup() {
  LIB="${BATS_TEST_DIRNAME}/../scripts/lib/ovh-env.sh"
  F="${BATS_TEST_TMPDIR}/ovh.env"
  good > "${F}"
  chmod 600 "${F}"
}

good() {
  cat <<'EOS'
# a comment

OS_AUTH_URL=https://auth.example.invalid/v3
OS_IDENTITY_API_VERSION=3
OS_USER_DOMAIN_NAME=Default
OS_PROJECT_DOMAIN_NAME=Default
OS_PROJECT_ID=abc123
OS_USERNAME=user-1
OS_PASSWORD=s3cr3t-pw-VALUE
OS_REGION_NAME=GRA11
EOS
}

load() { bash -c 'source "$1"; ovh_env_load "$2"' _ "${LIB}" "$1"; }

@test "a good file exports the eight keys and prints nothing" {
  run bash -c 'source "$1"; ovh_env_load "$2" && printf "%s|%s|%s\n" "$OS_AUTH_URL" "$OS_PASSWORD" "$OS_REGION_NAME"' _ "${LIB}" "${F}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "https://auth.example.invalid/v3|s3cr3t-pw-VALUE|GRA11" ]
}

@test "the keys are exported to child processes" {
  run bash -c 'source "$1"; ovh_env_load "$2" && env | grep -c "^OS_"' _ "${LIB}" "${F}"
  [ "${output}" = 8 ]
}

@test "a missing file fails" {
  run load "${BATS_TEST_TMPDIR}/nope"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"missing"* ]]
}

@test "mode 644 fails" {
  chmod 644 "${F}"
  run load "${F}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"mode 600"* ]]
  [[ "${output}" != *"s3cr3t"* ]]
}

@test "an unknown key fails naming the key and the line, not the value" {
  printf 'OS_EXTRA=leaky-value\n' >> "${F}"
  run load "${F}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"OS_EXTRA"* ]]
  [[ "${output}" == *"line 11"* ]]
  [[ "${output}" != *"leaky-value"* ]]
}

@test "a line that is not KEY=value fails naming the line only" {
  printf 'export OS_FOO=top-secret-text\n' >> "${F}"
  run load "${F}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"line 11"* ]]
  [[ "${output}" != *"top-secret-text"* ]]
}

@test "a repeated key fails naming the key" {
  printf 'OS_USERNAME=other\n' >> "${F}"
  run load "${F}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"OS_USERNAME"* ]]
  [[ "${output}" != *"other"* ]]
}

@test "a missing key fails naming it" {
  grep -v '^OS_PROJECT_ID=' "${F}" > "${F}.2" && mv "${F}.2" "${F}" && chmod 600 "${F}"
  run load "${F}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"OS_PROJECT_ID"* ]]
}

@test "nothing is exported when the file is refused" {
  printf 'OS_EXTRA=x\n' >> "${F}"
  run bash -c 'source "$1"; (ovh_env_load "$2") 2>/dev/null || true; echo "[${OS_USERNAME:-}]"' _ "${LIB}" "${F}"
  [ "${output}" = "[]" ]
}

@test "a \$(...) value is taken literally and never evaluated" {
  grep -v '^OS_USERNAME=' "${F}" > "${F}.2" && mv "${F}.2" "${F}" && chmod 600 "${F}"
  printf 'OS_USERNAME=$(touch %s/marker)\n' "${BATS_TEST_TMPDIR}" >> "${F}"
  run bash -c 'source "$1"; ovh_env_load "$2" && printf "%s" "$OS_USERNAME"' _ "${LIB}" "${F}"
  [ "${status}" -eq 0 ]
  [ ! -e "${BATS_TEST_TMPDIR}/marker" ]
  [ "${output}" = "\$(touch ${BATS_TEST_TMPDIR}/marker)" ]
}

@test "quotes and backticks are kept as they are" {
  grep -v '^OS_PASSWORD=' "${F}" > "${F}.2" && mv "${F}.2" "${F}" && chmod 600 "${F}"
  printf 'OS_PASSWORD="a`b`$HOME"\n' >> "${F}"
  run bash -c 'source "$1"; ovh_env_load "$2" && printf "%s" "$OS_PASSWORD"' _ "${LIB}" "${F}"
  [ "${output}" = '"a`b`$HOME"' ]
}
