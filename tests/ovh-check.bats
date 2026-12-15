# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0

# scripts/ovh-check.sh: the project holds nothing billable, with openstack stubbed (tests/stubs/openstack).

PROJECT=0123abcd4567ef890123abcd4567ef89

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  # the real CLI of make tools must never win over the stub
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  SCRIPT="${BATS_TEST_DIRNAME}/../scripts/ovh-check.sh"
  export ORRERY_ENV=ovh
  unset CI GITHUB_ACTIONS ORRERY_OVH_CHECK_REGIONS
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}"
  export ORRERY_OVH_OPENSTACK_ENV_FILE="${BATS_TEST_TMPDIR}/ovh.env"
  cat > "${ORRERY_OVH_OPENSTACK_ENV_FILE}" <<EOS
OS_AUTH_URL=https://auth.example.invalid/v3
OS_IDENTITY_API_VERSION=3
OS_USER_DOMAIN_NAME=Default
OS_PROJECT_DOMAIN_NAME=Default
OS_PROJECT_ID=${PROJECT}
OS_USERNAME=user-fixture-1
OS_PASSWORD=s3cr3t-pw-VALUE
OS_REGION_NAME=DE1
EOS
  chmod 600 "${ORRERY_OVH_OPENSTACK_ENV_FILE}"
  : > "${BATS_TEST_TMPDIR}/calls"
}

@test "an empty project: a count of 0 per type, then ✓" {
  run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"✓"* ]]
  [[ "${stderr}" == *"servers in DE1: 0"* ]]
  [[ "${stderr}" != *"✗"* ]]
}

@test "the checks need ORRERY_ENV=ovh" {
  ORRERY_ENV=local run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"ORRERY_ENV=ovh"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "it refuses in CI" {
  CI=true run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 2 ]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "a leftover volume is a ✗ naming volumes" {
  STUB_OS_VOLUME="aaaaaaaa-1111-2222-3333-444444444444" run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗"*"volumes"*"DE1"* ]]
}

@test "a leftover floating IP is a ✗ naming floating IPs" {
  STUB_OS_FIP="bbbbbbbb-1111-2222-3333-444444444444" run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗"*"floating IPs"*"DE1"* ]]
}

@test "a leftover router is a ✗ naming routers" {
  STUB_OS_ROUTER="cccccccc-1111-2222-3333-444444444444" run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗"*"routers"*"DE1"* ]]
}

@test "a leftover server, snapshot or load balancer fails too" {
  STUB_OS_SERVER="d1" run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 1 ]
  STUB_OS_SNAPSHOT="d1" run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 1 ]
  STUB_OS_LB="d1" run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 1 ]
}

@test "free resources are listed but pass: networks, subnet ports, security groups, server groups" {
  STUB_OS_NETWORK=$'n1\nn2' STUB_OS_PORT="p1" STUB_OS_SERVERGROUP="g1" STUB_OS_SECGROUP='[{"ID":"s1","Name":"orrery-nodes"}]' run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"networks in DE1: 2"* ]]
  [[ "${stderr}" == *"security groups in DE1: 1"* ]]
}

@test "the security group named default alone is empty" {
  STUB_OS_SECGROUP='[{"ID":"s0","Name":"default"}]' run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"security groups in DE1: 0"* ]]
}

@test "an image alone is a ✗, and ✓ with --keep-image" {
  STUB_OS_LIST="eeeeeeee-1111-2222-3333-444444444444" run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗"*"images"* ]]
  STUB_OS_LIST="eeeeeeee-1111-2222-3333-444444444444" run --separate-stderr "${SCRIPT}" --keep-image
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"images in DE1: 1"* ]]
}

@test "a failing list call is a ✗ naming the type and region, never a 0" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs" # a retried command fails here on purpose: no real pauses
  STUB_OS_FAILCMD="volume list" run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗"*"volumes"*"DE1"*"could not"* ]]
  [[ "${stderr}" != *"volumes in DE1: 0"* ]]
}

@test "every list failing is a ✗ too (an outage is not an empty project)" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs" # a retried command fails here on purpose: no real pauses
  STUB_OS_FAIL=1 run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" != *"✓ 1"* ]]
}

@test "two regions: the credentials' region and GRA11, each listed once, each with its own OS_REGION_NAME" {
  run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q -- "^region=DE1 server list" "${BATS_TEST_TMPDIR}/region-calls"
  grep -q -- "^region=GRA11 server list" "${BATS_TEST_TMPDIR}/region-calls"
  [[ "${stderr}" == *"servers in GRA11: 0"* ]]
}

@test "a leftover only in GRA11 fails" {
  STUB_OS_SERVER_GRA11="d1" run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗"*"servers"*"GRA11"* ]]
}

@test "GRA11 as the credentials' region is checked once" {
  sed -i 's/^OS_REGION_NAME=.*/OS_REGION_NAME=GRA11/' "${ORRERY_OVH_OPENSTACK_ENV_FILE}"
  run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(grep -c -- "server list" "${BATS_TEST_TMPDIR}/calls")" -eq 1 ]
}

@test "ORRERY_OVH_CHECK_REGIONS overrides the list" {
  ORRERY_OVH_CHECK_REGIONS="BHS5 SBG5" STUB_OS_CATALOG='[{"Type":"compute","Endpoints":[{"region":"BHS5"},{"region":"SBG5"}]}]' run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q -- "^region=BHS5 server list" "${BATS_TEST_TMPDIR}/region-calls"
  grep -q -- "^region=SBG5 server list" "${BATS_TEST_TMPDIR}/region-calls"
  run ! grep -q -- "^region=DE1 server list" "${BATS_TEST_TMPDIR}/region-calls"
}

@test "it only lists: no create, delete, set or show" {
  STUB_OS_SERVER="d1" run --separate-stderr "${SCRIPT}"
  run ! grep -E " (create|delete|set|unset|add|remove|show) " "${BATS_TEST_TMPDIR}/calls"
  grep -q -- "network list .*--project" "${BATS_TEST_TMPDIR}/calls"
  grep -q -- "port list .*--project" "${BATS_TEST_TMPDIR}/calls"
}

@test "the output never holds an IP, an ID, a name, the project ID or the user" {
  STUB_OS_SERVER="11111111-aaaa-bbbb-cccc-dddddddddddd" STUB_OS_FIP="203.0.113.77" STUB_OS_ROUTER="22222222-aaaa-bbbb-cccc-dddddddddddd" \
    STUB_OS_VOLUME="33333333-aaaa-bbbb-cccc-dddddddddddd" STUB_OS_LIST="44444444-aaaa-bbbb-cccc-dddddddddddd" \
    STUB_OS_SECGROUP='[{"ID":"55555555-aaaa-bbbb-cccc-dddddddddddd","Name":"orrery-secret-name"}]' run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 1 ]
  all="${output}${stderr}"
  for v in 11111111 22222222 33333333 44444444 55555555 203.0.113 orrery-secret-name "${PROJECT}" user-fixture s3cr3t; do
    [[ "${all}" != *"${v}"* ]] || { echo "leaked: ${v}"; false; }
  done
}

@test "GRA11 not in the catalog: a note and ✓, no list call there" {
  STUB_OS_CATALOG='[{"Name":"nova","Type":"compute","Endpoints":[{"region":"DE1"}]}]' run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"GRA11: not enabled in this project (no compute endpoint), nothing can exist there"* ]]
  run ! grep -q -- "^region=GRA11 server list" "${BATS_TEST_TMPDIR}/region-calls"
}

@test "both regions in the catalog: both are checked" {
  run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q -- "^region=DE1 server list" "${BATS_TEST_TMPDIR}/region-calls"
  grep -q -- "^region=GRA11 server list" "${BATS_TEST_TMPDIR}/region-calls"
}

@test "the catalog's formatted-string Endpoints shape and region_id are read too" {
  STUB_OS_CATALOG='[{"Type":"compute","Endpoints":"DE1\n  public: https://x.invalid\nGRA11\n  public: https://y.invalid\n"}]' run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q -- "^region=GRA11 server list" "${BATS_TEST_TMPDIR}/region-calls"
  : > "${BATS_TEST_TMPDIR}/region-calls"
  STUB_OS_CATALOG='[{"Type":"compute","Endpoints":[{"region_id":"DE1"}]}]' run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 0 ]
  run ! grep -q -- "^region=GRA11 server list" "${BATS_TEST_TMPDIR}/region-calls"
}

@test "a failing catalog call is a ✗ and lists nothing" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs" # a retried command fails here on purpose: no real pauses
  STUB_OS_FAILCMD="catalog list" run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗"*"service catalog"* ]]
  run ! grep -q "server list" "${BATS_TEST_TMPDIR}/calls"
}

@test "an unparsable catalog, or one with no compute endpoint, is a ✗" {
  STUB_OS_CATALOG='not json' run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 1 ]
  STUB_OS_CATALOG='[{"Type":"image","Endpoints":[{"region":"DE1"}]}]' run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 1 ]
}

@test "OS_REGION_NAME missing from the catalog is a ✗" {
  STUB_OS_CATALOG='[{"Type":"compute","Endpoints":[{"region":"GRA11"}]}]' run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ DE1"*"no compute endpoint"* ]]
}

@test "subnets are listed, free, with --project" {
  STUB_OS_SUBNET="s1" run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"subnets in DE1: 1"* ]]
  grep -q -- "subnet list .*--project" "${BATS_TEST_TMPDIR}/calls"
}

@test "the script never passes --os-region-name, the region is set per call in the environment" {
  run ! grep -rn -- --os-region-name "${ROOT}/scripts"
  run --separate-stderr "${SCRIPT}"
  [ "${status}" -eq 0 ]
  run ! grep -q -- --os-region-name "${BATS_TEST_TMPDIR}/calls"
  [ "$(grep -c '^region=GRA11 server list' "${BATS_TEST_TMPDIR}/region-calls")" -gt 0 ]
}

@test "the stub fails --os-region-name for a region other than OS_REGION_NAME, like the real client" {
  OS_REGION_NAME=DE1 run --separate-stderr openstack --os-region-name GRA11 server list
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"Region GRA11 is not a valid region name for cloud envvars. Valid choices are DE1."* ]]
}

@test "with -v every openstack read is a ▷ line (the API address shown as <api>); without -v none" {
  mkdir -p "${HOME}/.local/state/orrery/ovh"
  printf '{"api_address":"203.0.113.7","nodes":{}}\n' >"${HOME}/.local/state/orrery/ovh/endpoints.json"
  run --separate-stderr "${SCRIPT}" -v
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"▷ openstack server list "* ]]
  [[ "${stderr}" == *"▷ openstack catalog list "* ]]
  [[ "${stderr}" != *203.0.113.7* ]]
  run --separate-stderr "${SCRIPT}"
  [[ "${stderr}" != *"▷"* ]]
}
