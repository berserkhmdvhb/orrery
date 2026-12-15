# shellcheck shell=bats disable=SC2154,SC2016,SC2030,SC2031,SC2089,SC2090 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0

# The ovh root's scripts (tofu.sh, machines.sh, ovh-preflight.sh, ovh-firewall.sh) with tofu and openstack stubbed, and the
# files of the ovh root. The real openstack CLI never answers: the stubs come first and .tools/bin is by absolute path.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES
  export ORRERY_ENV=ovh
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}/.config/orrery" "${HOME}/.local/state/orrery/local"
  printf 'fixture-pass\n' > "${HOME}/.config/orrery/state-passphrase"
  chmod 600 "${HOME}/.config/orrery/state-passphrase"
  export ORRERY_OVH_OPENSTACK_ENV_FILE="${BATS_TEST_TMPDIR}/ovh-openstack.env" ORRERY_OVH_ENV_FILE="${BATS_TEST_TMPDIR}/ovh.env"
  cat > "${ORRERY_OVH_OPENSTACK_ENV_FILE}" <<'EOS'
OS_AUTH_URL=https://auth.example.invalid/v3
OS_IDENTITY_API_VERSION=3
OS_USER_DOMAIN_NAME=Default
OS_PROJECT_DOMAIN_NAME=Default
OS_PROJECT_ID=abc123
OS_USERNAME=user-1
OS_PASSWORD=s3cr3t-pw-VALUE
OS_REGION_NAME=GRA11
EOS
  printf 'OWNER_CIDRS=192.0.2.7/32,198.51.100.0/24\n' > "${ORRERY_OVH_ENV_FILE}"
  chmod 600 "${ORRERY_OVH_OPENSTACK_ENV_FILE}" "${ORRERY_OVH_ENV_FILE}"
  printf '#!/bin/bash\necho preflight "$*" >> "$BATS_TEST_TMPDIR/calls"\n' > "${BATS_TEST_TMPDIR}/preflight"
  printf '#!/bin/bash\necho image >> "$BATS_TEST_TMPDIR/calls"\necho "orrery-talos-v1-abc 11111111-2222-3333-4444-555555555555"\n' > "${BATS_TEST_TMPDIR}/image"
  chmod +x "${BATS_TEST_TMPDIR}/preflight" "${BATS_TEST_TMPDIR}/image"
  export ORRERY_PREFLIGHT_FILE="${BATS_TEST_TMPDIR}/preflight" ORRERY_IMAGE_FILE="${BATS_TEST_TMPDIR}/image"
  : > "${BATS_TEST_TMPDIR}/calls"
}

calls() { cat "${BATS_TEST_TMPDIR}/calls"; }
# absent PATTERN: no recorded call matches (a bare ! does not fail a bats test)
absent() { if grep -qE "$1" "${BATS_TEST_TMPDIR}/calls"; then echo "unexpected call: $1"; return 1; fi; }
nodes_json() { printf '{"orrery-ovh-cp1":{"private_ip":"10.232.0.11","talos_port":50001,"private_mac":"fa:16:3e:00:00:01","data_volume_id":"v1"},"orrery-ovh-cp2":{"private_ip":"10.232.0.12","talos_port":50002,"private_mac":"fa:16:3e:00:00:02","data_volume_id":"v2"}}'; }

# --- tofu.sh with the ovh root ---------------------------------------------------------------------------------------

@test "tofu.sh ovh: the region and the owner list come from the files, the state is the ovh one, libvirt is not used" {
  run "${ROOT}/scripts/tofu.sh" ovh plan
  [ "${status}" -eq 0 ]
  grep -q "init -input=false -backend-config=path=${HOME}/.local/state/orrery/ovh/ovh.tfstate" "${BATS_TEST_TMPDIR}/calls"
  grep -q '^region=GRA11 owner_cidrs=\["192.0.2.7/32","198.51.100.0/24"\] image_id=$' "${BATS_TEST_TMPDIR}/ovh-tfenv"
  absent '^sg '
  [[ "${output}" != *"192.0.2.7"* && "${output}" != *"s3cr3t"* ]]
}

@test "tofu.sh ovh: ORRERY_OVH_SECURITY_GROUP_ENABLED 1 (the default) and 0 become TF_VAR_security_group_enabled true and false" {
  run "${ROOT}/scripts/tofu.sh" ovh plan
  [ "${status}" -eq 0 ]
  grep -qx 'security_group_enabled=true' "${BATS_TEST_TMPDIR}/ovh-tfenv"
  : > "${BATS_TEST_TMPDIR}/ovh-tfenv"
  ORRERY_OVH_SECURITY_GROUP_ENABLED=0 run "${ROOT}/scripts/tofu.sh" ovh plan
  [ "${status}" -eq 0 ]
  grep -qx 'security_group_enabled=false' "${BATS_TEST_TMPDIR}/ovh-tfenv"
  : > "${BATS_TEST_TMPDIR}/ovh-tfenv"
  ORRERY_OVH_SECURITY_GROUP_ENABLED=1 run "${ROOT}/scripts/tofu.sh" ovh plan
  grep -qx 'security_group_enabled=true' "${BATS_TEST_TMPDIR}/ovh-tfenv"
}

@test "tofu.sh ovh: any other ORRERY_OVH_SECURITY_GROUP_ENABLED value exits 2 with is_on's message, before tofu runs" {
  for v in maybe 2 ON Off; do
    ORRERY_OVH_SECURITY_GROUP_ENABLED="${v}" run "${ROOT}/scripts/tofu.sh" ovh plan
    [ "${status}" -eq 2 ] || { echo "value '${v}' gave ${status}"; false; }
    [[ "${output}" == *"✗ ORRERY_OVH_SECURITY_GROUP_ENABLED=${v}: use 1 or 0"* ]]
  done
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "tofu.sh ovh: the old OVH_SECURITY_GROUP=on|off still works as 1|0, with the ⚠ once; another old value exits 2 before tofu runs" {
  OVH_SECURITY_GROUP=off run --separate-stderr "${ROOT}/scripts/tofu.sh" ovh plan
  [ "${status}" -eq 0 ]
  grep -qx 'security_group_enabled=false' "${BATS_TEST_TMPDIR}/ovh-tfenv"
  [ "$(grep -cF '⚠ OVH_SECURITY_GROUP is now ORRERY_OVH_SECURITY_GROUP_ENABLED; OVH_SECURITY_GROUP stops working on 2027-01-15' <<<"${stderr}")" -eq 1 ]
  : > "${BATS_TEST_TMPDIR}/ovh-tfenv"
  OVH_SECURITY_GROUP=on run --separate-stderr "${ROOT}/scripts/tofu.sh" ovh plan
  [ "${status}" -eq 0 ]
  grep -qx 'security_group_enabled=true' "${BATS_TEST_TMPDIR}/ovh-tfenv"
  : > "${BATS_TEST_TMPDIR}/calls"
  OVH_SECURITY_GROUP=1 run "${ROOT}/scripts/tofu.sh" ovh plan
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"OVH_SECURITY_GROUP must be on or off"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "tofu.sh ovh: the old and the new security group switch set to different values exit 2 naming both" {
  OVH_SECURITY_GROUP=off ORRERY_OVH_SECURITY_GROUP_ENABLED=1 run "${ROOT}/scripts/tofu.sh" ovh plan
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"✗ OVH_SECURITY_GROUP and ORRERY_OVH_SECURITY_GROUP_ENABLED are both set, to different values; set only ORRERY_OVH_SECURITY_GROUP_ENABLED"* ]]
}

@test "tofu.sh: the local roots never see the security group switch" {
  ORRERY_ENV=local ORRERY_OVH_SECURITY_GROUP_ENABLED=0 run "${ROOT}/scripts/tofu.sh" machines plan
  [ "${status}" -eq 0 ]
  ORRERY_ENV=local ORRERY_OVH_SECURITY_GROUP_ENABLED=nonsense run "${ROOT}/scripts/tofu.sh" machines plan
  [ "${status}" -eq 0 ]
  [ ! -e "${BATS_TEST_TMPDIR}/ovh-tfenv" ]
  ORRERY_OVH_SECURITY_GROUP_ENABLED=0 STUB_RECORD_ENV=1 run "${ROOT}/scripts/tofu.sh" talos plan
  [ "${status}" -eq 0 ]
  absent 'security_group_enabled'
}

@test "tofu.sh ovh: a missing or malformed owner file or credentials file stops before tofu, without a value" {
  rm "${ORRERY_OVH_ENV_FILE}"
  run "${ROOT}/scripts/tofu.sh" ovh plan
  [ "${status}" -ne 0 ]
  printf 'OWNER_CIDRS=0.0.0.0/0\n' > "${ORRERY_OVH_ENV_FILE}"
  chmod 600 "${ORRERY_OVH_ENV_FILE}"
  run "${ROOT}/scripts/tofu.sh" ovh plan
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"OWNER_CIDRS"* ]]
  printf 'OWNER_CIDRS=192.0.2.7/32\n' > "${ORRERY_OVH_ENV_FILE}"
  chmod 600 "${ORRERY_OVH_ENV_FILE}"
  chmod 644 "${ORRERY_OVH_OPENSTACK_ENV_FILE}"
  run "${ROOT}/scripts/tofu.sh" ovh plan
  [ "${status}" -ne 0 ]
  [[ "${output}" != *"s3cr3t"* && "${output}" != *"192.0.2.7"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "tofu.sh talos under ovh does not need the ovh files" {
  rm "${ORRERY_OVH_ENV_FILE}" "${ORRERY_OVH_OPENSTACK_ENV_FILE}"
  run "${ROOT}/scripts/tofu.sh" talos plan
  [ "${status}" -eq 0 ]
  [ ! -e "${BATS_TEST_TMPDIR}/ovh-tfenv" ]
}

@test "tofu.sh talos under ovh points endpoints_file at the state directory's endpoints.json; local gets none" {
  STUB_RECORD_ENV=1 run "${ROOT}/scripts/tofu.sh" talos plan
  [ "${status}" -eq 0 ]
  calls | grep -qx "endpoints_file=${HOME}/.local/state/orrery/ovh/endpoints.json"
  : > "${BATS_TEST_TMPDIR}/calls"
  ORRERY_ENV=local STUB_RECORD_ENV=1 run "${ROOT}/scripts/tofu.sh" talos plan
  [ "${status}" -eq 0 ]
  absent '^endpoints_file='
}

# --- machines.sh with ovh --------------------------------------------------------------------------------------------

@test "machines.sh up ovh: preflight, the image, the plan, the apply of that plan, then endpoints.json (mode 600), printing no address" {
  STUB_NODES_JSON="$(nodes_json)"
  STUB_API_JSON='"198.51.100.9"'
  export STUB_NODES_JSON STUB_API_JSON
  # the read-back at the end of up (T7d) reads the servers and the Talos pools of the two nodes this test's endpoints file holds
  export STUB_OS_SERVER='[{"Name":"orrery-ovh-cp1","Status":"ACTIVE"},{"Name":"orrery-ovh-cp2","Status":"ACTIVE"},{"Name":"orrery-ovh-cp3","Status":"ACTIVE"}]'
  export STUB_OS_MEMBERS_50001='[{"name":"m1","operating_status":"ONLINE","protocol_port":50000}]' STUB_OS_MEMBERS_50002='[{"name":"m2","operating_status":"ONLINE","protocol_port":50000}]'
  ORRERY_YES=1 run "${ROOT}/scripts/machines.sh" up
  [ "${status}" -eq 0 ]
  [ "$(calls | grep -n '^preflight' | cut -d: -f1)" -lt "$(calls | grep -n '^image$' | cut -d: -f1)" ]
  calls | grep -q 'ovh plan -input=false -out='
  calls | grep -Eq 'ovh apply .*/plan$'
  absent 'machines'
  grep -q 'image_id=11111111-2222-3333-4444-555555555555$' "${BATS_TEST_TMPDIR}/ovh-tfenv"
  f="${HOME}/.local/state/orrery/ovh/endpoints.json"
  [ "$(stat -c %a "${f}")" = 600 ]
  [ "$(jq -c . "${f}")" = '{"api_address":"198.51.100.9","nodes":{"orrery-ovh-cp1":{"talos_port":50001,"private_mac":"fa:16:3e:00:00:01"},"orrery-ovh-cp2":{"talos_port":50002,"private_mac":"fa:16:3e:00:00:02"}}}' ]
  [[ "${output}" != *"10.232.0.1"* && "${output}" != *"198.51.100"* && "${output}" != *"fa:16:3e"* && "${output}" != *"192.0.2.7"* ]]
}

# state_files DIR: the files in DIR except tofu.sh's tf-data directory, the run logs (logs/) and the run lock (.lock)
state_files() { find "$1" -mindepth 1 -maxdepth 1 ! -name tf-data ! -name logs ! -name .lock -printf '%f\n'; }

@test "machines.sh up ovh: a failing tofu output keeps the previous endpoints.json byte for byte (mode 600)" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs" # a retried command fails here on purpose: no real pauses
  STUB_NODES_JSON="$(nodes_json)"
  export STUB_NODES_JSON STUB_API_JSON='"198.51.100.9"'
  d="${HOME}/.local/state/orrery/ovh"
  mkdir -p "${d}"
  printf 'OLD-ENDPOINTS\n' > "${d}/endpoints.json"
  chmod 600 "${d}/endpoints.json"
  for a in 'output -json api_address' 'output -json nodes'; do
    STUB_FAIL_ARGS="${a}" ORRERY_YES=1 run "${ROOT}/scripts/machines.sh" up
    [ "${status}" -ne 0 ]
    [ "$(cat "${d}/endpoints.json")" = OLD-ENDPOINTS ]
    [ "$(stat -c %a "${d}/endpoints.json")" = 600 ]
    [ "$(state_files "${d}")" = endpoints.json ]
  done
}

@test "machines.sh up ovh: a failing tofu output with no previous file leaves no endpoints.json and no temp file" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs" # a retried command fails here on purpose: no real pauses
  STUB_NODES_JSON="$(nodes_json)"
  export STUB_NODES_JSON STUB_API_JSON='"198.51.100.9"'
  d="${HOME}/.local/state/orrery/ovh"
  mkdir -p "${d}"
  for a in 'output -json api_address' 'output -json nodes'; do
    STUB_FAIL_ARGS="${a}" ORRERY_YES=1 run "${ROOT}/scripts/machines.sh" up
    [ "${status}" -ne 0 ]
    [ -z "$(state_files "${d}")" ]
  done
}

@test "machines.sh up ovh refuses under CI but needs no libvirt socket" {
  CI=true run "${ROOT}/scripts/machines.sh" up
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"CI"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "machines.sh up ovh: a failing preflight stops before the image and tofu" {
  printf '#!/bin/bash\nexit 1\n' > "${BATS_TEST_TMPDIR}/preflight"
  run "${ROOT}/scripts/machines.sh" up
  [ "${status}" -ne 0 ]
  absent '^image$'
  absent '^tofu'
}

@test "machines.sh up ovh runs scripts/ovh-preflight.sh by default" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs" # a retried command fails here on purpose: no real pauses
  unset ORRERY_PREFLIGHT_FILE
  STUB_OS_MISSING="b3-16" run "${ROOT}/scripts/machines.sh" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"b3-16"* ]]
  absent '^image$'
}

@test "machines.sh down ovh destroys the ovh root with a placeholder image and removes endpoints.json" {
  printf '{}' > "${HOME}/.local/state/orrery/ovh/endpoints.json" 2>/dev/null || { mkdir -p "${HOME}/.local/state/orrery/ovh"; printf '{}' > "${HOME}/.local/state/orrery/ovh/endpoints.json"; }
  STUB_PLAN_JSON='{"resource_changes":[{"address":"stub_thing.this","type":"stub_thing","change":{"actions":["delete"]}}]}' ORRERY_YES=1 run "${ROOT}/scripts/machines.sh" down
  [ "${status}" -eq 0 ]
  calls | grep -q 'ovh plan .*-destroy'
  calls | grep -q 'ovh apply .*/plan$'
  grep -q 'image_id=destroy-placeholder' "${BATS_TEST_TMPDIR}/ovh-tfenv"
  [ ! -e "${HOME}/.local/state/orrery/ovh/endpoints.json" ]
}

@test "need_lab with ORRERY_ENV=ovh refuses in CI and skips the libvirt socket check" {
  run bash -c 'source "$1"; need_lab' _ "${ROOT}/scripts/lib/common.sh"
  [ "${status}" -eq 0 ]
  CI=true run bash -c 'source "$1"; need_lab' _ "${ROOT}/scripts/lib/common.sh"
  [ "${status}" -eq 2 ]
  GITHUB_ACTIONS=true run bash -c 'source "$1"; need_lab' _ "${ROOT}/scripts/lib/common.sh"
  [ "${status}" -eq 2 ]
}

# --- ovh-preflight.sh ------------------------------------------------------------------------------------------------

@test "ovh-preflight: everything present and the quota free passes, with read-only calls only" {
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -eq 0 ]
  [ -z "$(calls | grep '^openstack' | grep -Ev '^openstack (token issue|flavor show|loadbalancer flavor show|network qos policy show|network show|limits show|server list|quota show|loadbalancer quota show) ' || true)" ]
  calls | grep -q '^openstack flavor show b3-16 '
  calls | grep -q '^openstack loadbalancer flavor show small '
  calls | grep -q '^openstack network qos policy show small_router '
  calls | grep -q '^openstack network show Ext-Net '
  calls | grep -q '^openstack limits show --absolute -f json'
  [[ "${output}" != *"s3cr3t"* && "${output}" != *"192.0.2.7"* ]]
}

@test "ovh-preflight: each missing thing is named and fails" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs" # a retried command fails here on purpose: no real pauses
  for m in b3-16 small small_router Ext-Net; do
    STUB_OS_MISSING="${m}" run "${ROOT}/scripts/ovh-preflight.sh"
    [ "${status}" -ne 0 ] || { echo "passed without ${m}"; false; }
    [[ "${output}" == *"${m}"* ]]
  done
}

@test "ovh-preflight: the real snake_case limits (the default fixture) pass, with the free quota shown" {
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"free instances: 8"* && "${output}" == *"free cores: 34"* && "${output}" == *"free RAM (MB): 92160"* ]]
}

@test "ovh-preflight: the camelCase limits of older clients are read too" {
  export STUB_OS_LIMITS='[{"Name":"maxTotalInstances","Value":3},{"Name":"totalInstancesUsed","Value":0},{"Name":"maxTotalCores","Value":12},{"Name":"totalCoresUsed","Value":0},{"Name":"maxTotalRAMSize","Value":49152},{"Name":"totalRAMUsed","Value":0}]'
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -eq 0 ]
}

@test "ovh-preflight: a short quota names what is short" {
  export STUB_OS_LIMITS='[{"Name":"max_total_instances","Value":10},{"Name":"total_instances_used","Value":8},{"Name":"max_total_cores","Value":40},{"Name":"total_cores_used","Value":30},{"Name":"max_total_ram_size","Value":128000},{"Name":"total_ram_used","Value":100000}]'
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"instances"* && "${output}" == *"cores"* && "${output}" == *"RAM"* && "${output}" == *"short"* ]]
}

@test "ovh-preflight: a limit found under neither name is a could-not-be-read ✗, never a 0" {
  export STUB_OS_LIMITS='[{"Name":"max_total_instances","Value":8},{"Name":"total_instances_used","Value":0},{"Name":"max_total_cores","Value":34},{"Name":"total_cores_used","Value":0},{"Name":"total_ram_used","Value":0}]'
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"the quota RAM (MB) could not be read (no max_total_ram_size or maxTotalRAMSize in \`openstack limits show --absolute\`)"* ]]
  [[ "${output}" != *"short: 0"* ]]
}

@test "ovh-preflight: a max of -1 is unlimited and passes" {
  export STUB_OS_LIMITS='[{"Name":"max_total_instances","Value":-1},{"Name":"total_instances_used","Value":5},{"Name":"max_total_cores","Value":-1},{"Name":"total_cores_used","Value":5},{"Name":"max_total_ram_size","Value":-1},{"Name":"total_ram_used","Value":5}]'
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -eq 0 ]
}

# a limits fixture: free instances, cores and RAM (MB) as max minus used
limits_free() { printf '[{"Name":"max_total_instances","Value":%s},{"Name":"total_instances_used","Value":0},{"Name":"max_total_cores","Value":%s},{"Name":"total_cores_used","Value":0},{"Name":"max_total_ram_size","Value":%s},{"Name":"total_ram_used","Value":0}]' "$1" "$2" "$3"; }

@test "ovh-preflight: servers that all exist need no room: free RAM below the full need passes, and the line says so" {
  export STUB_OS_SERVER=$'orrery-ovh-cp1\norrery-ovh-cp2\norrery-ovh-cp3'
  STUB_OS_LIMITS="$(limits_free 0 0 44160)"; export STUB_OS_LIMITS
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"free RAM (MB): 44160, need 0 (3 of 3 servers exist)"* ]]
  [[ "${output}" == *"free instances: 0, need 0 (3 of 3 servers exist)"* && "${output}" == *"free cores: 0, need 0 (3 of 3 servers exist)"* ]]
  calls | grep -q "^openstack server list --name \^orrery-ovh- -f value -c Name"
}

@test "ovh-preflight: one server exists: the need is two servers' worth, both sides of the boundary" {
  export STUB_OS_SERVER="orrery-ovh-cp2"
  STUB_OS_LIMITS="$(limits_free 2 8 32768)"; export STUB_OS_LIMITS
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"free RAM (MB): 32768, need 32768 (1 of 3 servers exist)"* && "${output}" == *"free instances: 2, need 2 (1 of 3 servers exist)"* && "${output}" == *"free cores: 8, need 8 (1 of 3 servers exist)"* ]]
  STUB_OS_LIMITS="$(limits_free 1 7 32767)"; export STUB_OS_LIMITS
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"free RAM (MB) is short: 32767, need 32768 (1 of 3 servers exist)"* && "${output}" == *"free instances is short: 1, need 2 (1 of 3 servers exist)"* && "${output}" == *"free cores is short: 7, need 8 (1 of 3 servers exist)"* ]]
}

@test "ovh-preflight: no server exists: the full need and today's wording" {
  export STUB_OS_SERVER=""
  STUB_OS_LIMITS="$(limits_free 3 12 49151)"; export STUB_OS_LIMITS
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"free RAM (MB) is short: 49151, need 49152"* && "${output}" != *"servers exist"* ]]
  STUB_OS_LIMITS="$(limits_free 3 12 49152)"; export STUB_OS_LIMITS
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"free RAM (MB): 49152, at least 49152"* && "${output}" != *"servers exist"* ]]
}

@test "ovh-preflight: a server list that cannot be read is a failure, never 'none exist'" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs" # a retried command fails here on purpose: no real pauses
  STUB_OS_FAILCMD="server list" run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"✗"*"server"* ]]
}

@test "ovh-preflight: an orrery-ovh server outside the nodes file is a warning naming it, and adds no need" {
  export STUB_OS_SERVER=$'orrery-ovh-cp1\norrery-ovh-cp2\norrery-ovh-cp3\norrery-ovh-old'
  STUB_OS_LIMITS="$(limits_free 0 0 0)"; export STUB_OS_LIMITS
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"warning:"*"orrery-ovh-old"* && "${output}" == *"need 0 (3 of 3 servers exist)"* ]]
}

@test "ovh-preflight: the security group quota has room (1 group, 4 rules), shown" {
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -eq 0 ]
  calls | grep -q '^openstack quota show --network --usage -f json'
  [[ "${output}" == *"security groups"* && "${output}" == *"security group rules"* ]]
}

@test "ovh-preflight: a security group quota with no room is a failure naming ORRERY_OVH_SECURITY_GROUP_ENABLED=0 and the quota request" {
  # the live answer of the project: limits 0 with 1 group and 20 rules in use
  export STUB_OS_NETQUOTA='[{"Resource":"security_group_rules","Limit":0,"In Use":20,"Reserved":0},{"Resource":"security_groups","Limit":0,"In Use":1,"Reserved":0}]'
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"ORRERY_OVH_SECURITY_GROUP_ENABLED=0"* && "${output}" == *"quota request"* ]]
}

@test "ovh-preflight: one group too few, or three rules too few, is not room; -1 is unlimited" {
  export STUB_OS_NETQUOTA='[{"Resource":"security_group_rules","Limit":100,"In Use":20,"Reserved":0},{"Resource":"security_groups","Limit":1,"In Use":1,"Reserved":0}]'
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -ne 0 ]
  export STUB_OS_NETQUOTA='[{"Resource":"security_group_rules","Limit":23,"In Use":20,"Reserved":0},{"Resource":"security_groups","Limit":10,"In Use":1,"Reserved":0}]'
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -ne 0 ]
  export STUB_OS_NETQUOTA='[{"Resource":"security_group_rules","Limit":24,"In Use":20,"Reserved":0},{"Resource":"security_groups","Limit":2,"In Use":1,"Reserved":0}]'
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -eq 0 ]
  export STUB_OS_NETQUOTA='[{"Resource":"security_group_rules","Limit":-1,"In Use":20,"Reserved":0},{"Resource":"security_groups","Limit":-1,"In Use":1,"Reserved":0}]'
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -eq 0 ]
}

@test "ovh-preflight: ORRERY_OVH_SECURITY_GROUP_ENABLED=0 skips the quota with a warning that the project's default group is used" {
  export STUB_OS_NETQUOTA='[{"Resource":"security_group_rules","Limit":0,"In Use":20,"Reserved":0},{"Resource":"security_groups","Limit":0,"In Use":1,"Reserved":0}]'
  ORRERY_OVH_SECURITY_GROUP_ENABLED=0 run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"warning:"* && "${output}" == *"default group"* ]]
  absent '^openstack quota show'
}

@test "ovh-preflight: a bad ORRERY_OVH_SECURITY_GROUP_ENABLED value exits 2 before any openstack call" {
  ORRERY_OVH_SECURITY_GROUP_ENABLED=maybe run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"use 1 or 0"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "ovh-preflight: the Octavia quota is read for the project (never printed) and enough passes" {
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -eq 0 ]
  calls | grep -q '^openstack loadbalancer quota show abc123 -f json'
  [[ "${output}" == *"listeners"* && "${output}" == *"members"* && "${output}" != *"abc123"* ]]
}

@test "ovh-preflight: too few Octavia listeners, pools, health monitors or members fail, each named; -1 is unlimited" {
  export STUB_OS_LBQUOTA='{"listener":5,"pool":5,"member":11,"healthmonitor":5}'
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"listeners"* && "${output}" == *"pools"* && "${output}" == *"health monitors"* && "${output}" == *"members"* && "${output}" == *"short"* ]]
  export STUB_OS_LBQUOTA='{"listeners":6,"pools":6,"members":12,"health_monitors":6}'
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -eq 0 ]
  export STUB_OS_LBQUOTA='{"listener":-1,"pool":-1,"member":-1,"healthmonitor":-1}'
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -eq 0 ]
}

@test "ovh-preflight: an unreadable Octavia quota (a command error, or a missing key) is a warning, not a failure" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs" # a retried command fails here on purpose: no real pauses
  STUB_OS_FAILCMD="loadbalancer quota show" run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"warning:"* && "${output}" == *"Octavia"* ]]
  export STUB_OS_LBQUOTA='{"listeners":50,"pools":50,"members":250}'
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"warning:"* && "${output}" == *"health monitors"* ]]
}

@test "ovh-preflight: a missing or malformed credentials file fails before any openstack call" {
  chmod 644 "${ORRERY_OVH_OPENSTACK_ENV_FILE}"
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -ne 0 ]
  rm "${ORRERY_OVH_OPENSTACK_ENV_FILE}"
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -ne 0 ]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "ovh-preflight: a missing OWNER_CIDRS fails before any openstack call" {
  printf '# nothing\n' > "${ORRERY_OVH_ENV_FILE}"
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"OWNER_CIDRS"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

# --- ovh-firewall.sh -------------------------------------------------------------------------------------------------

rc() { jq -cn --arg a "$1" --arg t "$2" --arg c "$3" '{address: $a, type: $t, change: {actions: [$c]}}'; }
plan_of() { local IFS=,; printf '{"resource_changes":[%s]}' "$*"; }

@test "ovh-firewall: no changes says so, exits 0 and applies nothing" {
  export STUB_PLAN_JSON='{"resource_changes":[{"address":"openstack_lb_member_v2.this[\"80-orrery-ovh-cp1\"]","type":"openstack_lb_member_v2","change":{"actions":["no-op"]}}]}'
  ORRERY_YES=1 run "${ROOT}/scripts/ovh-firewall.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"no changes"* ]]
  absent ' apply'
}

@test "ovh-firewall never runs the image script: a placeholder image ID goes to tofu" {
  export STUB_PLAN_JSON='{"resource_changes":[]}'
  ORRERY_YES=1 run "${ROOT}/scripts/ovh-firewall.sh"
  [ "${status}" -eq 0 ]
  absent '^image$'
  grep -q 'image_id=unchanged-placeholder$' "${BATS_TEST_TMPDIR}/ovh-tfenv"
}

@test "ovh-firewall: listener changes apply exactly the saved plan" {
  export STUB_PLAN_JSON
  STUB_PLAN_JSON=$(plan_of "$(rc 'openstack_lb_listener_v2.this["80"]' openstack_lb_listener_v2 update)" "$(rc 'openstack_lb_listener_v2.this["6443"]' openstack_lb_listener_v2 update)" "$(rc 'openstack_compute_instance_v2.this["a"]' openstack_compute_instance_v2 no-op)")
  ORRERY_YES=1 run "${ROOT}/scripts/ovh-firewall.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *'openstack_lb_listener_v2.this["80"]'* ]]
  calls | grep -q 'ovh plan -input=false -out=\(.*\)/plan'
  plan=$(calls | grep -o 'ovh plan -input=false -out=[^ ]*' | head -1 | sed 's/.*-out=//')
  calls | grep -q "ovh apply ${plan}\$"
  [ "$(calls | grep -c 'ovh apply')" = 1 ]
  grep -q 'region=GRA11 owner_cidrs=' "${BATS_TEST_TMPDIR}/ovh-tfenv"
}

@test "ovh-firewall: after the apply, a verify plan of the ovh root runs; changes in it are exit 1" {
  export STUB_PLAN_JSON
  STUB_PLAN_JSON=$(plan_of "$(rc 'openstack_lb_listener_v2.this["80"]' openstack_lb_listener_v2 update)")
  ORRERY_YES=1 run "${ROOT}/scripts/ovh-firewall.sh"
  [ "${status}" -eq 0 ]
  [ "$(calls | grep -n 'ovh apply' | cut -d: -f1)" -lt "$(calls | grep -n 'ovh plan .*-out=.*/verify' | cut -d: -f1)" ]
  STUB_VERIFY_PLAN_JSON="${STUB_PLAN_JSON}" ORRERY_YES=1 run "${ROOT}/scripts/ovh-firewall.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"applied, but a second plan still shows changes (ovh)"* ]]
}

@test "ovh-firewall: no changes means no apply and no verify plan" {
  export STUB_PLAN_JSON='{"resource_changes":[]}'
  ORRERY_YES=1 run "${ROOT}/scripts/ovh-firewall.sh"
  [ "${status}" -eq 0 ]
  absent '/verify'
}

@test "ovh-firewall: a security group rule change is refused now (the nodes have no public rules)" {
  export STUB_PLAN_JSON
  STUB_PLAN_JSON=$(plan_of "$(rc 'openstack_lb_listener_v2.this["80"]' openstack_lb_listener_v2 update)" "$(rc 'openstack_networking_secgroup_rule_v2.this["x"]' openstack_networking_secgroup_rule_v2 update)")
  ORRERY_YES=1 run "${ROOT}/scripts/ovh-firewall.sh"
  [ "${status}" -eq 3 ]
  [[ "${output}" == *'openstack_networking_secgroup_rule_v2.this["x"]'* ]]
  absent ' apply'
}

@test "ovh-firewall: any other resource type in the plan is refused, naming the address and the action only" {
  export STUB_PLAN_JSON
  STUB_PLAN_JSON=$(plan_of "$(rc 'openstack_lb_listener_v2.this["80"]' openstack_lb_listener_v2 update)" "$(rc 'openstack_compute_instance_v2.this["orrery-ovh-cp1"]' openstack_compute_instance_v2 delete)")
  ORRERY_YES=1 run "${ROOT}/scripts/ovh-firewall.sh"
  [ "${status}" -eq 3 ]
  [[ "${output}" == *'openstack_compute_instance_v2.this["orrery-ovh-cp1"]'* && "${output}" == *delete* ]]
  [[ "${output}" != *"192.0.2.7"* ]]
  absent ' apply'
}

@test "ovh-firewall: an unreadable plan is refused" {
  export STUB_PLAN_JSON='not json'
  ORRERY_YES=1 run "${ROOT}/scripts/ovh-firewall.sh"
  [ "${status}" -ne 0 ]
  absent ' apply'
}

@test "ovh-firewall: without ORRERY_YES and without a terminal it applies nothing" {
  export STUB_PLAN_JSON
  STUB_PLAN_JSON=$(plan_of "$(rc 'openstack_lb_listener_v2.this["80"]' openstack_lb_listener_v2 update)")
  run "${ROOT}/scripts/ovh-firewall.sh" < /dev/null
  [ "${status}" -ne 0 ]
  absent ' apply'
}

@test "ovh-firewall: only under ORRERY_ENV=ovh" {
  ORRERY_ENV=local run "${ROOT}/scripts/ovh-firewall.sh"
  [ "${status}" -eq 2 ]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

# --- the files of the ovh root ---------------------------------------------------------------------------------------

@test "hosts.ovh.json: three names, fixed IPs in 10.232.0.0/24, no mac; nodes.ovh.json has the same names" {
  [ "$(jq -c '[.[] | [.name, .ip]]' "${ROOT}/network/hosts.ovh.json")" = '[["orrery-ovh-cp1","10.232.0.11"],["orrery-ovh-cp2","10.232.0.12"],["orrery-ovh-cp3","10.232.0.13"]]' ]
  [ "$(jq '[.[] | has("mac")] | any' "${ROOT}/network/hosts.ovh.json")" = false ]
  [ "$(jq -c 'keys' "${ROOT}/nodes.ovh.json")" = '["orrery-ovh-cp1","orrery-ovh-cp2","orrery-ovh-cp3"]' ]
  [ "$(jq '[.[] | .role] | unique' -c "${ROOT}/nodes.ovh.json")" = '["controlplane"]' ]
}

@test "every reader of the hosts file uses only name and ip, so the missing mac is harmless" {
  run grep -rnE '\.mac\b|"mac"|\[\.\]\.mac|h\.mac' "${ROOT}/scripts" "${ROOT}/talos" "${ROOT}/ovh/main.tf" "${ROOT}/ovh/outputs.tf"
  [ "${status}" -eq 1 ]
}

@test "the ovh root has no world address and owner_cidrs reaches only the listeners" {
  run grep -rnE '0\.0\.0\.0/0|::/0' "${ROOT}/ovh/main.tf" "${ROOT}/ovh/outputs.tf"
  [ "${status}" -eq 1 ]
  users=$(awk '/^resource / { r = $2 " " $3 } /owner_cidrs/ && r != "" { print r }' "${ROOT}/ovh/main.tf" | sort -u | tr -d '"' | paste -sd,)
  [ "${users}" = "openstack_lb_listener_v2 this" ]
}

@test "the ovh lock file is committed with the same platforms as machines/" {
  [ -f "${ROOT}/ovh/.terraform.lock.hcl" ]
  grep -q 'provider "registry.opentofu.org/terraform-provider-openstack/openstack"' "${ROOT}/ovh/.terraform.lock.hcl"
  [ "$(grep -c '"h1:' "${ROOT}/ovh/.terraform.lock.hcl")" -eq "$(grep -c '"h1:' "${ROOT}/machines/.terraform.lock.hcl")" ]
}

@test "main.tf: the floating IP waits for the router interface, servers ignore image changes, ports follow the hosts, volumes are classic" {
  awk '/^resource "openstack_networking_floatingip_v2"/,/^}/' "${ROOT}/ovh/main.tf" | grep -q 'depends_on = \[openstack_networking_router_interface_v2.this\]'
  awk '/^resource "openstack_compute_instance_v2"/,/^}/' "${ROOT}/ovh/main.tf" | grep -q 'ignore_changes = \[image_id\]'
  [ "$(awk '/^resource "openstack_networking_port_v2"/,/^}/' "${ROOT}/ovh/main.tf" | grep -c 'for_each *= local.servers')" = 1 ]
  awk '/^resource "openstack_blockstorage_volume_v3"/,/^}/' "${ROOT}/ovh/main.tf" | grep -q 'volume_type *= "classic"'
}

@test "main.tf: no Ext-Net port, no orrery-public group, one network block per server, DNS from OVHcloud's resolver" {
  [ "$(grep -c 'resource "openstack_networking_port_v2"' "${ROOT}/ovh/main.tf")" = 1 ]
  run grep -Eq 'orrery-public|-public"|public_ip|secgroup_v2" "public"' "${ROOT}/ovh/main.tf" "${ROOT}/ovh/outputs.tf"
  [ "${status}" -eq 1 ]
  [ "$(awk '/^resource "openstack_compute_instance_v2"/,/^}/' "${ROOT}/ovh/main.tf" | grep -c '^  network {')" = 1 ]
  grep -q 'dns_nameservers *= \["213.186.33.99"\]' "${ROOT}/ovh/main.tf"
}

@test "ovh root: the router sets no QoS policy (OVHcloud refuses one with 403) and a check compares it with small_router" {
  if grep -qE '^[[:space:]]*external_qos_policy_id[[:space:]]*=' "${ROOT}/ovh/main.tf"; then return 1; fi
  grep -q 'check "gateway_is_small"' "${ROOT}/ovh/main.tf"
  grep -q 'openstack_networking_router_v2.this.external_qos_policy_id == data.openstack_networking_qos_policy_v2.this.id' "${ROOT}/ovh/main.tf"
}

@test "ovh-preflight: a failing token issue is one x line, exit 1, no openstack stderr, no other check" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs" # a retried command fails here on purpose: no real pauses
  STUB_OS_AUTH_FAIL=1 run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -eq 1 ]
  [ "$(grep '✗' <<<"${output}" | grep -vc ' of [0-9]* ')" -eq 1 ]
  [[ "${output}" == *"✗ OpenStack authentication failed (check the credentials file)"* ]]
  [[ "${output}" != *"STUB-AUTH-ERR"* ]]
  [ -z "$(grep -v 'token issue' "${BATS_TEST_TMPDIR}/calls" | grep '^openstack' || true)" ]
}

@test "ovh-preflight: the token is checked first and never printed" {
  run "${ROOT}/scripts/ovh-preflight.sh"
  [ "${status}" -eq 0 ]
  [ "$(grep '^openstack' "${BATS_TEST_TMPDIR}/calls" | head -n 1)" = "openstack token issue -f value -c id" ]
  [[ "${output}" != *"SENTINEL-TOKEN-0d"* ]]
}

# banner_first OUTPUT: the banner's first line comes before the first ▶ line of the merged output (a bare ! does not fail a bats test)
banner_first() {
  local b a
  local out="$1"
  b=$(grep -n "^orrery · " <<<"${out}" | head -1 | cut -d: -f1)
  a=$(grep -n "▶" <<<"${out}" | head -1 | cut -d: -f1)
  [ -n "${b}" ] && [ -n "${a}" ] && [ "${b}" -lt "${a}" ]
}

@test "ovh: machines.sh up prints the banner before the first ▶ line, with the credentials file's region and no secret" {
  unset ORRERY_BANNER_SHOWN # set when this run is itself under make scripts-check
  ORRERY_BANNER=plain ORRERY_YES=1 run "${ROOT}/scripts/machines.sh" up
  banner_first "${output}"
  [[ "${output}" == *"environment ovh · region GRA11 · "* ]]
  [[ "${output}" != *"s3cr3t"* ]]
}
