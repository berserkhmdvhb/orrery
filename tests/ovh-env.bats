# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# scripts/lib/ovh-env.sh: ovh_env::load reads the credentials file as data, never as shell.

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

load() { bash -c 'source "$1"; ovh_env::load "$2"' _ "${LIB}" "$1"; }

@test "a good file exports the eight keys and prints nothing" {
  run bash -c 'source "$1"; ovh_env::load "$2" && printf "%s|%s|%s\n" "$OS_AUTH_URL" "$OS_PASSWORD" "$OS_REGION_NAME"' _ "${LIB}" "${F}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "https://auth.example.invalid/v3|s3cr3t-pw-VALUE|GRA11" ]
}

@test "the keys are exported to child processes" {
  run bash -c 'source "$1"; ovh_env::load "$2" && env | grep -c "^OS_"' _ "${LIB}" "${F}"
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

@test "a line that is not NAME=value fails naming the line only" {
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
  run bash -c 'source "$1"; (ovh_env::load "$2") 2>/dev/null || true; echo "[${OS_USERNAME:-}]"' _ "${LIB}" "${F}"
  [ "${output}" = "[]" ]
}

@test "a \$(...) value is taken literally and never evaluated" {
  grep -v '^OS_USERNAME=' "${F}" > "${F}.2" && mv "${F}.2" "${F}" && chmod 600 "${F}"
  printf 'OS_USERNAME=$(touch %s/marker)\n' "${BATS_TEST_TMPDIR}" >> "${F}"
  run bash -c 'source "$1"; ovh_env::load "$2" && printf "%s" "$OS_USERNAME"' _ "${LIB}" "${F}"
  [ "${status}" -eq 0 ]
  [ ! -e "${BATS_TEST_TMPDIR}/marker" ]
  [ "${output}" = "\$(touch ${BATS_TEST_TMPDIR}/marker)" ]
}

@test "quotes and backticks are kept as they are" {
  grep -v '^OS_PASSWORD=' "${F}" > "${F}.2" && mv "${F}.2" "${F}" && chmod 600 "${F}"
  printf 'OS_PASSWORD="a`b`$HOME"\n' >> "${F}"
  run bash -c 'source "$1"; ovh_env::load "$2" && printf "%s" "$OS_PASSWORD"' _ "${LIB}" "${F}"
  [ "${output}" = '"a`b`$HOME"' ]
}

# ovh_env::load_owner_cidrs FILE: OWNER_CIDRS of ovh.env, as data, validated, exported as TF_VAR_owner_cidrs (a JSON list).

owner_setup() {
  O="${BATS_TEST_TMPDIR}/owner.env"
  printf '# the home address\nOWNER_CIDRS=192.0.2.7/32,198.51.100.0/24, 2001:db8:1::/64\n' > "${O}"
  chmod 600 "${O}"
}
owner() { bash -c 'source "$1"; ovh_env::load_owner_cidrs "$2" && printf "%s" "${TF_VAR_owner_cidrs}"' _ "${LIB}" "$1"; }

@test "owner cidrs: a good file gives a JSON list" {
  owner_setup
  run owner "${O}"
  [ "${status}" -eq 0 ]
  [ "${output}" = '["192.0.2.7/32","198.51.100.0/24","2001:db8:1::/64"]' ]
}

@test "owner cidrs: the variable reaches child processes and nothing is printed" {
  owner_setup
  run bash -c 'source "$1"; ovh_env::load_owner_cidrs "$2" && env | grep -c "^TF_VAR_owner_cidrs="' _ "${LIB}" "${O}"
  [ "${output}" = 1 ]
}

@test "owner cidrs: a missing file or mode 644 fails" {
  owner_setup
  run owner "${BATS_TEST_TMPDIR}/nope"
  [ "${status}" -ne 0 ]
  chmod 644 "${O}"
  run owner "${O}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"mode 600"* ]]
}

@test "owner cidrs: a missing or empty OWNER_CIDRS fails naming the key" {
  owner_setup
  printf '# nothing\n' > "${O}"
  run owner "${O}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"OWNER_CIDRS"* ]]
  printf 'OWNER_CIDRS=\n' > "${O}"
  run owner "${O}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"OWNER_CIDRS"* ]]
}

@test "owner cidrs: a repeated key, another key or a malformed line fails without the value" {
  owner_setup
  printf 'OWNER_CIDRS=203.0.113.9/32\n' >> "${O}"
  run owner "${O}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"OWNER_CIDRS"* && "${output}" != *"203.0.113.9"* && "${output}" != *"192.0.2.7"* ]]
  printf 'OWNER_CIDRS=203.0.113.9/32\nOS_PASSWORD=leaky\n' > "${O}"
  run owner "${O}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"OS_PASSWORD"* && "${output}" != *"leaky"* && "${output}" != *"203.0.113.9"* ]]
  printf 'export OWNER_CIDRS=203.0.113.9/32\n' > "${O}"
  run owner "${O}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"line 1"* && "${output}" != *"203.0.113.9"* ]]
}

@test "owner cidrs: the world and anything broad is refused, the value never printed" {
  owner_setup
  for v in 0.0.0.0/0 ::/0 10.0.0.0/8 203.0.113.0/23 2001:db8::/32 2001:db8::/55 192.0.2.7 not-a-cidr 192.0.2.256/32 '192.0.2.7/32,' ',192.0.2.7/32' '192.0.2.7/32,,192.0.2.8/32' '$(touch x)/32'; do
    printf 'OWNER_CIDRS=%s\n' "${v}" > "${O}"
    run owner "${O}"
    [ "${status}" -ne 0 ] || { echo "accepted: entry ${v}"; false; }
    [[ "${output}" == *"OWNER_CIDRS"* ]]
    [[ "${output}" != *"${v}"* ]] || { echo "printed the value ${v}"; false; }
  done
}

@test "owner cidrs: the limits are accepted: IPv4 /24 and /32, IPv6 /56 and /128" {
  owner_setup
  printf 'OWNER_CIDRS=203.0.113.0/24,203.0.113.5/32,2001:db8:0:100::/56,2001:db8::1/128\n' > "${O}"
  run owner "${O}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *'2001:db8:0:100::/56'* ]]
}

@test "owner cidrs: nothing is exported when the file is refused" {
  owner_setup
  printf 'OWNER_CIDRS=0.0.0.0/0\n' > "${O}"
  run bash -c 'source "$1"; (ovh_env::load_owner_cidrs "$2") 2>/dev/null || true; echo "[${TF_VAR_owner_cidrs:-}]"' _ "${LIB}" "${O}"
  [ "${output}" = "[]" ]
}

@test "owner cidrs: a value with \$(...) is data, never run" {
  owner_setup
  printf 'OWNER_CIDRS=$(touch %s/marker)\n' "${BATS_TEST_TMPDIR}" > "${O}"
  run owner "${O}"
  [ "${status}" -ne 0 ]
  [ ! -e "${BATS_TEST_TMPDIR}/marker" ]
}
