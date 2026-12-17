# shellcheck shell=bats disable=SC2154,SC2016,SC2030,SC2031 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0
# The post-checks of ORRERY_ENV=ovh (scripts/lib/post.sh), `make status` and `status.sh --check` on ovh. Stubs only (openstack, talosctl, kubectl, git,
# tofu): the credentials fixture lives under the test's own HOME. No fixture ID and no fixture address may appear in any output (R7d-2).

load lib/stub-path

PROJECT=0123abcd4567ef890123abcd4567ef89
API=198.51.100.7
# every ID and address of every fixture, and the credential values: substrings, so a prefix covers a family (the server IDs a1b2c3d4-...-0000000000a1 to b9, the *-fixture-id- IDs)
FIXTURE_SECRETS=(a1b2c3d4-0000-4000-8000-0000000000 port-fixture-id vol-fixture-id lb-fixture-id router-fixture-id net-fixture-id fip-fixture-id member-fixture-id- 11111111-2222-3333-4444-555555555555
  "${API}" 10.232.0.11 10.232.0.12 10.232.0.13 203.0.113.9 203.0.113.77 "${PROJECT}" s3cr3t-pw-VALUE user-fixture-1 auth.example.invalid)

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  stub_path "${BATS_TEST_DIRNAME}/stubs/git" "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES
  export ORRERY_ENV=ovh HOME="${BATS_TEST_TMPDIR}/home"
  STATE="${HOME}/.local/state/orrery/ovh"
  mkdir -p "${STATE}" "${HOME}/.config/orrery"
  cat >"${HOME}/.config/orrery/ovh-openstack.env" <<EOS
OS_AUTH_URL=https://auth.example.invalid/v3
OS_IDENTITY_API_VERSION=3
OS_USER_DOMAIN_NAME=Default
OS_PROJECT_DOMAIN_NAME=Default
OS_PROJECT_ID=${PROJECT}
OS_USERNAME=user-fixture-1
OS_PASSWORD=s3cr3t-pw-VALUE
OS_REGION_NAME=DE1
EOS
  chmod 600 "${HOME}/.config/orrery/ovh-openstack.env"
  printf '{"api_address":"%s","nodes":{"orrery-ovh-cp1":{"talos_port":50001,"private_mac":"x"},"orrery-ovh-cp2":{"talos_port":50002,"private_mac":"x"},"orrery-ovh-cp3":{"talos_port":50003,"private_mac":"x"}}}\n' "${API}" >"${STATE}/endpoints.json"
  : >"${STATE}/talosconfig"
  : >"${STATE}/kubeconfig"
  export ORRERY_NODES_FILE="${ROOT}/nodes.ovh.json" ORRERY_POOL_DELAY_SECONDS=0
  printf '#!/usr/bin/env bash\nset -Eeuo pipefail\nsource "%s/scripts/lib/common.sh"\nsource "%s/scripts/lib/post.sh"\nuse_kubeconfig "%s/kubeconfig"\nrc=0\n"$@" || rc=$?\necho "rc=${rc}"\n' "${ROOT}" "${ROOT}" "${STATE}" >"${BATS_TEST_TMPDIR}/harness.sh"
  chmod +x "${BATS_TEST_TMPDIR}/harness.sh"
  : >"${BATS_TEST_TMPDIR}/calls"
  STUB_OS_SERVER="$(servers ACTIVE ACTIVE ACTIVE)"
  STUB_OS_MEMBERS_50001="$(members 50001 ONLINE 1)"
  STUB_OS_MEMBERS_50002="$(members 50002 ONLINE 2)"
  STUB_OS_MEMBERS_50003="$(members 50003 ONLINE 3)"
  export STUB_OS_SERVER STUB_OS_MEMBERS_50001 STUB_OS_MEMBERS_50002 STUB_OS_MEMBERS_50003
  export STUB_OS_AGENT=yes STUB_OS_PORT='[]'
}

# R7d-2, structural: every `run` of a test appends its output to ${BATS_TEST_TMPDIR}/printed, and teardown fails the test when a fixture ID or address is in it
eval "_bats_run() $(declare -f run | tail -n +2)"
run() {
  local rc=0
  _bats_run "$@" || rc=$?
  printf '%s\n' "${output}" >>"${BATS_TEST_TMPDIR}/printed"
  return "${rc}"
}
teardown() {
  local s
  [[ -f "${BATS_TEST_TMPDIR}/printed" ]] || return 0
  for s in "${FIXTURE_SECRETS[@]}"; do
    if grep -qF -- "${s}" "${BATS_TEST_TMPDIR}/printed"; then
      echo "R7d-2: the output of this test holds the fixture value ${s}"
      return 1
    fi
  done
}

post() { "${BATS_TEST_TMPDIR}/harness.sh" "$@"; }
calls() { cat "${BATS_TEST_TMPDIR}/calls"; }
# servers S1 S2 S3: the `server list -f json` of the three nodes with those states
servers() { printf '[{"Name":"orrery-ovh-cp1","Status":"%s","ID":"a1b2c3d4-0000-4000-8000-0000000000a1"},{"Name":"orrery-ovh-cp2","Status":"%s","ID":"a1b2c3d4-0000-4000-8000-0000000000a2"},{"Name":"orrery-ovh-cp3","Status":"%s","ID":"a1b2c3d4-0000-4000-8000-0000000000a3"}]' "$@"; }
# members PORT STATUS N: the one member of the pool orrery-api-PORT (the node N), with its fixed address as the real client prints it
members() { printf '[{"id":"member-fixture-id-%s","name":"orrery-api-%s-orrery-ovh-cp%s","operating_status":"%s","protocol_port":50000,"address":"10.232.0.1%s"}]' "$1" "$1" "$3" "$2" "$3"; }
# clean_region: nothing of the lab in the region (the other tests start with a running lab)
clean_region() { export STUB_OS_SERVER='[]' STUB_OS_PORT='[]'; }
# no_secrets: the output holds no fixture ID, address or credential (R7d-2)
no_secrets() {
  local s
  for s in "${FIXTURE_SECRETS[@]}"; do
    [[ "${output}" != *"${s}"* ]] || {
      echo "the output holds ${s}: ${output}"
      return 1
    }
  done
}
# a hand-made line of the calls, for the R7d-10 test
only_reads() { ! calls | grep -E '^openstack .*(create|delete|set|add|remove) ' ; }

@test "the R7d-2 guard sees every run of a test" {
  run echo first-output
  run post post::servers_active
  [[ "$(cat "${BATS_TEST_TMPDIR}/printed")" == *first-output*"✓ every server is ACTIVE (3)"* ]]
}

# --- every server of the nodes file is ACTIVE ------------------------------------------------------------------------------------

@test "post::servers_active: three ACTIVE servers pass" {
  run post post::servers_active
  [[ "${output}" == *"✓ every server is ACTIVE (3)"* ]]
  [[ "${output}" == *"rc=0" ]]
  no_secrets
}

@test "post::servers_active: a SHUTOFF server and a missing one are each a ✗ naming it" {
  STUB_OS_SERVER='[{"Name":"orrery-ovh-cp1","Status":"ACTIVE","ID":"a1b2c3d4-0000-4000-8000-0000000000a1"},{"Name":"orrery-ovh-cp2","Status":"SHUTOFF","ID":"a1b2c3d4-0000-4000-8000-0000000000a2"}]' run post post::servers_active
  [[ "${output}" == *"✗ orrery-ovh-cp2 is SHUTOFF, not ACTIVE: openstack server show orrery-ovh-cp2 says why; make machines-up again brings a missing one back"* ]]
  [[ "${output}" == *"✗ orrery-ovh-cp3 is not found, not ACTIVE: "* ]]
  [[ "${output}" != *"✗ orrery-ovh-cp1"* ]]
  [[ "${output}" == *"rc=1" ]]
  no_secrets
}

@test "post::servers_active: a server list that cannot be read is a ✗, never a ✓" {
  STUB_OS_FAILCMD="server list" run post post::servers_active
  [[ "${output}" == *"✗ the servers cannot be listed (openstack server list): make status"* ]]
  [[ "${output}" != *"✓"* ]]
  [[ "${output}" == *"rc=1" ]]
  STUB_OS_SERVER='not json' run post post::servers_active
  [[ "${output}" == *"✗ the servers cannot be listed"* ]]
  [[ "${output}" == *"rc=1" ]]
}

# --- every member of the Talos listener pools is ONLINE ------------------------------------------------------------------------

@test "post::pools_online: each member is a ✓ line naming the pool, the member and its port, with no address" {
  run post post::pools_online
  [[ "${output}" == *"✓ pool orrery-api-50001: member orrery-api-50001-orrery-ovh-cp1 (port 50000) is ONLINE"* ]]
  [[ "${output}" == *"✓ pool orrery-api-50003: member orrery-api-50003-orrery-ovh-cp3 (port 50000) is ONLINE"* ]]
  [[ "${output}" == *"rc=0" ]]
  no_secrets
  calls | grep -qxF 'openstack loadbalancer member list orrery-api-50002 -f json'
}

@test "post::pools_online: a member that is not ONLINE is a ✗ naming pool, member and port" {
  STUB_OS_MEMBERS_50002="$(members 50002 ERROR 2)" run post post::pools_online
  [[ "${output}" == *"✗ pool orrery-api-50002: member orrery-api-50002-orrery-ovh-cp2 (port 50000) is ERROR, not ONLINE: "* ]]
  [[ "${output}" == *"✓ pool orrery-api-50001: member"* ]]
  [[ "${output}" == *"rc=1" ]]
  no_secrets
}

@test "post::pools_online: a pool with no member, and a pool that cannot be read, are each a ✗, and the next pool is still read" {
  STUB_OS_MEMBERS_50001='[]' run post post::pools_online
  [[ "${output}" == *"✗ pool orrery-api-50001 has no member: make machines-up creates them"* ]]
  [[ "${output}" == *"✓ pool orrery-api-50003: member"* ]]
  [[ "${output}" == *"rc=1" ]]
  STUB_OS_FAILCMD="loadbalancer member list" run post post::pools_online
  [[ "${output}" == *"✗ the members of pool orrery-api-50001 cannot be listed (openstack loadbalancer member list)"* ]]
  [[ "${output}" == *"✗ the members of pool orrery-api-50003 cannot be listed"* ]]
  [[ "${output}" != *"✓"* ]]
}

@test "post::pools_online: a member that comes ONLINE within the tries passes, and nothing is printed for the tries before" {
  # the second read answers ONLINE: the stub is told by a file
  printf '#!/bin/bash\nn=$(cat "$BATS_TEST_TMPDIR/n" 2>/dev/null || echo 0); echo $((n+1)) > "$BATS_TEST_TMPDIR/n"\nif [ "$n" -lt 1 ]; then echo "[{\\"name\\":\\"orrery-api-50001-orrery-ovh-cp1\\",\\"operating_status\\":\\"OFFLINE\\",\\"protocol_port\\":50000}]"; else echo "[{\\"name\\":\\"orrery-api-50001-orrery-ovh-cp1\\",\\"operating_status\\":\\"ONLINE\\",\\"protocol_port\\":50000}]"; fi\n' >"${BATS_TEST_TMPDIR}/m"
  chmod +x "${BATS_TEST_TMPDIR}/m"
  mkdir -p "${BATS_TEST_TMPDIR}/os"
  printf '#!/bin/bash\ncase " $* " in *" loadbalancer member list orrery-api-50001 "*) exec "%s/m" ;; esac\nexec "%s/stubs/openstack" "$@"\n' "${BATS_TEST_TMPDIR}" "${BATS_TEST_DIRNAME}" >"${BATS_TEST_TMPDIR}/os/openstack"
  chmod +x "${BATS_TEST_TMPDIR}/os/openstack"
  PATH="${BATS_TEST_TMPDIR}/os:${PATH}" run post post::pools_online 3
  [[ "${output}" == *"✓ pool orrery-api-50001: member orrery-api-50001-orrery-ovh-cp1 (port 50000) is ONLINE"* ]]
  [[ "${output}" != *"OFFLINE"* ]]
  [[ "${output}" == *"rc=0" ]]
}

@test "post::pools_online: the endpoints file is where the listener ports come from; without it a ✗, no ✓" {
  rm "${STATE}/endpoints.json"
  run post post::pools_online
  [[ "${output}" == *"✗ the Talos listener ports cannot be read from "*"endpoints.json: make machines-up writes it"* ]]
  [[ "${output}" != *"✓"* ]]
  [[ "${output}" == *"rc=1" ]]
}

# --- no server has a port on Ext-Net -----------------------------------------------------------------------------------------

@test "post::no_ext_net_port: no port passes, and the network's name is the root's, passed to openstack" {
  run post post::no_ext_net_port
  [[ "${output}" == *"✓ no server has a port on Ext-Net (3)"* ]]
  [[ "${output}" == *"rc=0" ]]
  calls | grep -qxF 'openstack port list --server orrery-ovh-cp2 --network Ext-Net -f json'
}

@test "post::no_ext_net_port: a server with a port on Ext-Net is a ✗ naming it, and a port list that fails is a ✗ too" {
  STUB_OS_EXTNET="orrery-ovh-cp2" run post post::no_ext_net_port
  [[ "${output}" == *"✗ orrery-ovh-cp2 has a port on Ext-Net: "* ]]
  [[ "${output}" != *"✗ orrery-ovh-cp1"* ]]
  [[ "${output}" == *"rc=1" ]]
  no_secrets
  STUB_OS_FAILCMD="port list" run post post::no_ext_net_port
  [[ "${output}" == *"✗ the ports of orrery-ovh-cp1 cannot be listed (openstack port list)"* ]]
  [[ "${output}" == *"✗ the ports of orrery-ovh-cp3 cannot be listed"* ]]
  [[ "${output}" != *"✓"* ]]
}

@test "ovh/main.tf: the names post.sh relies on (Ext-Net, the pools, the floating IP's tag) are still there" {
  grep -qE 'name +=.*"orrery-api-\$\{each\.key\}"' "${ROOT}/ovh/main.tf"
  awk '/resource "openstack_networking_floatingip_v2"/ {f = 1} f && /tags +=/ {print; exit}' "${ROOT}/ovh/main.tf" | grep -qF 'local.tags'
  grep -qF 'tags        = ["orrery=lab"]' "${ROOT}/ovh/main.tf"
}

# --- machines-up on ovh chooses the three, and reads all of them ----------------------------------------------------------------------

@test "post::machines_up on ovh: the three checks, no virsh, no port probe" {
  run post post::machines_up
  [[ "${output}" == *"✓ every server is ACTIVE (3)"*"✓ pool orrery-api-50001"*"✓ no server has a port on Ext-Net (3)"* ]]
  [[ "${output}" == *"rc=0" ]]
  [[ "$(calls)" != *virsh* ]]
  only_reads
  no_secrets
}

@test "post::machines_up on ovh: a failing check does not hide the next one" {
  STUB_OS_SERVER="$(servers ACTIVE SHUTOFF ACTIVE)" STUB_OS_MEMBERS_50003="$(members 50003 OFFLINE 3)" STUB_OS_EXTNET=orrery-ovh-cp1 run post post::machines_up
  [[ "${output}" == *"✗ orrery-ovh-cp2 is SHUTOFF"* ]]
  [[ "${output}" == *"✗ pool orrery-api-50003: member orrery-api-50003-orrery-ovh-cp3 (port 50000) is OFFLINE, not ONLINE"* ]]
  [[ "${output}" == *"✗ orrery-ovh-cp1 has a port on Ext-Net"* ]]
  [[ "${output}" == *"rc=1" ]]
  no_secrets
}

@test "the ovh checks need the nodes: an unreadable node list is a ✗ and no openstack call" {
  ORRERY_NODES_FILE="${BATS_TEST_TMPDIR}/missing.json" run post post::machines_up
  [[ "${output}" == *"✗ the node list cannot be read from "*"missing.json and network/hosts.ovh.json: make machines-up writes them"* ]]
  [[ "${output}" != *"✓"* ]]
  [[ "${output}" == *"rc=1" ]]
  [[ "$(calls)" != *openstack* ]]
}

# --- machines-down on ovh -------------------------------------------------------------------------------------------------------

@test "post::machines_down on ovh: nothing left passes, floating IPs are asked by the tag, images are not counted" {
  clean_region
  run post post::machines_down
  [[ "${output}" == *"✓ nothing of orrery is left in DE1 (servers, volumes, ports, load balancers, routers, networks, floating IPs)"* ]]
  [[ "${output}" == *"rc=0" ]]
  calls | grep -qxF 'openstack floating ip list --tags orrery=lab -f json'
  [[ "$(calls)" != *"image list"* ]]
  [[ "$(calls)" != *"status.sh"* && "$(calls)" != *"virsh"* ]]
}

@test "post::machines_down on ovh: each kind left is a ✗ naming its name, and only an orrery- name counts" {
  STUB_OS_SERVER='[{"Name":"orrery-ovh-cp1","Status":"ACTIVE","ID":"a1b2c3d4-0000-4000-8000-0000000000a1"},{"Name":"someone-elses","Status":"ACTIVE","ID":"a1b2c3d4-0000-4000-8000-0000000000b9"}]' \
    STUB_OS_VOLUME='[{"ID":"vol-fixture-id","Name":"orrery-ovh-cp1-data","Status":"available","Size":20}]' \
    STUB_OS_PORT='[{"ID":"port-fixture-id","Name":"orrery-ovh-cp1-private","Status":"DOWN"},{"ID":"port-fixture-id-2","Name":"","Status":"DOWN"}]' \
    STUB_OS_LB='[{"id":"lb-fixture-id","name":"orrery-api","operating_status":"ONLINE"}]' \
    STUB_OS_ROUTER='[{"ID":"router-fixture-id","Name":"orrery-gw","Status":"ACTIVE"}]' \
    STUB_OS_NETWORK='[{"ID":"net-fixture-id","Name":"orrery-net","Subnets":""}]' run post post::machines_down
  [[ "${output}" == *"✗ server orrery-ovh-cp1 is left in DE1: "* ]]
  [[ "${output}" == *"✗ volume orrery-ovh-cp1-data is left in DE1: "* ]]
  [[ "${output}" == *"✗ port orrery-ovh-cp1-private is left in DE1: "* ]]
  [[ "${output}" == *"✗ load balancer orrery-api is left in DE1: "* ]]
  [[ "${output}" == *"✗ router orrery-gw is left in DE1: "* ]]
  [[ "${output}" == *"✗ network orrery-net is left in DE1: "* ]]
  [[ "${output}" != *someone-elses* && "${output}" != *"✓"* ]]
  [[ "${output}" == *"rc=1" ]]
  no_secrets
  [[ "${output}" != *vol-fixture-id* && "${output}" != *lb-fixture-id* ]]
}

@test "post::machines_down on ovh: a tagged floating IP left is a ✗ with a count and no address" {
  clean_region
  STUB_OS_FIP='[{"ID":"fip-fixture-id","Floating IP Address":"203.0.113.9","Port":null}]' run post post::machines_down
  [[ "${output}" == *"✗ 1 floating IP tagged orrery=lab is left in DE1: it costs money until released"* ]]
  [[ "${output}" == *"rc=1" ]]
  no_secrets
}

@test "post::machines_down on ovh: a list that fails is a ✗, never clean, and the others are still read" {
  clean_region
  STUB_OS_FAILCMD="volume list" run post post::machines_down
  [[ "${output}" == *"✗ the volumes in DE1 cannot be listed (openstack volume list), so they are not known to be gone"* ]]
  [[ "${output}" != *"✓"* ]]
  [[ "${output}" == *"rc=1" ]]
  calls | grep -qF 'openstack network list'
  calls | grep -qF 'openstack floating ip list'
}

@test "every openstack read of post.sh goes through retry with a time limit, one try, stderr discarded and a label" {
  [ "$(grep -c -- '-- run_read openstack ' "${ROOT}/scripts/lib/post.sh")" -eq 1 ]
  grep -qF 'retry --attempts 1 --timeout 60 --discard-stderr --label "${label}" -- run_read openstack "$@"' "${ROOT}/scripts/lib/post.sh"
}

# --- the image ----------------------------------------------------------------------------------------------------------------

@test "post::image_agent: hw_qemu_guest_agent=yes passes" {
  run post post::image_agent
  [[ "${output}" == *"✓ the image orrery-talos-"*" has hw_qemu_guest_agent=yes"* ]]
  [[ "${output}" == *"rc=0" ]]
  calls | grep -qE '^openstack image show orrery-talos-[^ ]+ -f json -c properties$'
}

@test "post::image_agent: a missing or a wrong property is a ✗ naming the image and the runbook's fix" {
  STUB_OS_PROPS_FORM=none run post post::image_agent
  [[ "${output}" == *"✗ the image orrery-talos-"*" does not have hw_qemu_guest_agent=yes: the nodes get no guest-agent channel and reboot about every 70 minutes; ORRERY_ENV=ovh make ovh-image sets it, then make down and make up recreate the servers"* ]]
  [[ "${output}" == *"rc=1" ]]
  STUB_OS_AGENT=no run post post::image_agent
  [[ "${output}" == *"✗ the image orrery-talos-"* ]]
  [[ "${output}" == *"rc=1" ]]
}

@test "post::image_agent: an image that cannot be read is a ✗" {
  STUB_OS_FAILCMD="image show" run post post::image_agent
  [[ "${output}" == *"✗ the image orrery-talos-"*" cannot be read (openstack image show)"* ]]
  [[ "${output}" == *"rc=1" ]]
}

# --- cluster-up and gitops-up on ovh: T7c's checks run there through talos_endpoint --------------------------------------------------

@test "post::cluster_up on ovh: talosctl goes to each node's load balancer listener, and nothing prints an address" {
  run post post::cluster_up
  [[ "${output}" == *"✓ every node is Ready (3)"* ]]
  [[ "${output}" == *"✓ every node runs Talos "* ]]
  [[ "${output}" == *"✓ every Talos service runs on 3 nodes"* ]]
  [[ "${output}" == *"rc=0" ]]
  calls | grep -qE '^talosctl .*--nodes 10\.232\.0\.11 --endpoints 198\.51\.100\.7:50001 version$'
  calls | grep -qE '^talosctl .*--nodes 10\.232\.0\.13 --endpoints 198\.51\.100\.7:50001 get services'
  no_secrets
}

@test "post::cluster_up on ovh: a stuck service is a ✗ naming the node, with no private address and the endpoint masked" {
  STUB_NODES_STATUS="orrery-ovh-cp2=False" STUB_SVC_BAD="10.232.0.12=ext-qemu-guest-agent=down" run post post::cluster_up
  [[ "${output}" == *"✗ orrery-ovh-cp2 is not Ready (False)"* ]]
  [[ "${output}" == *"✗ orrery-ovh-cp2: ext-qemu-guest-agent is not running; the last event: talosctl --nodes <ip of orrery-ovh-cp2> -e <api>:50001 services"* || "${output}" == *"✗ orrery-ovh-cp2: ext-qemu-guest-agent is not running; the last event: talosctl --nodes <ip of orrery-ovh-cp2> -e <api>:50002 services"* ]]
  [[ "${output}" == *"rc=1" ]]
  no_secrets
}

@test "post::gitops_up on ovh: the root Application's revision is compared with the remote's" {
  run post post::gitops_up git@github.com:someone/thing.git main
  [[ "${output}" == *"the root Application is synced to main of git@github.com:someone/thing.git (0123456789ab)"* ]]
  [[ "${output}" == *"rc=0" ]]
  STUB_LSREMOTE_SHA=fedcba9876543210fedcba9876543210fedcba98 run post post::gitops_up git@github.com:someone/thing.git main
  [[ "${output}" == *"✗ the root Application synced 0123456789ab, but main of git@github.com:someone/thing.git is fedcba987654"* ]]
  [[ "${output}" == *"rc=1" ]]
  no_secrets
}

# --- status.sh on ovh ---------------------------------------------------------------------------------------------------------------

@test "status on ovh: the servers, the members, the Talos services, the nodes, the Applications and the image, in that order, exit 0" {
  run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ every server is ACTIVE (3)"*"✓ pool orrery-api-50001: member"*"✓ every Talos service runs on 3 nodes"*"✓ every node is Ready (3)"*"✓ every Argo CD Application is Synced and Healthy"*"✓ the image orrery-talos-"* ]]
  [[ "${output}" != *"✗"* ]]
  [[ "$(calls)" != *virsh* ]]
  no_secrets
}

@test "status on ovh: an API server that does not answer is one ✗ (env-neutral), and the node, Application and pod reads are skipped" {
  STUB_API_DOWN=1 run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ the Kubernetes API server is not answering yet, though the machines are running"* ]]
  [[ "${output}" == *"✓ every Talos service runs on 3 nodes"* ]]
  [[ "$(calls)" != *"get nodes"* && "$(calls)" != *"get pods"* && "$(calls)" != *"get applications"* ]]
}

@test "status on ovh: the pods are checked after the Applications" {
  run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ every Argo CD Application is Synced and Healthy"*"✓ every pod is Running and Ready, or Succeeded (3)"* ]]
}

@test "status on ovh: one member not ONLINE is a ✗ naming it, and the exit is 1" {
  STUB_OS_MEMBERS_50002="$(members 50002 OFFLINE 2)" run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ pool orrery-api-50002: member orrery-api-50002-orrery-ovh-cp2 (port 50000) is OFFLINE, not ONLINE"* ]]
  [[ "${output}" == *"✓ every node is Ready (3)"* ]]
  no_secrets
}

@test "status on ovh: one SHUTOFF server is a ✗, exit 1, and the rest is still checked" {
  STUB_OS_SERVER="$(servers ACTIVE ACTIVE SHUTOFF)" run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ orrery-ovh-cp3 is SHUTOFF, not ACTIVE"* ]]
  [[ "${output}" == *"✓ every node is Ready (3)"* ]]
  no_secrets
}

@test "status on ovh: no lab in the region is one info line, exit 0, and no talosctl, kubectl or image call" {
  STUB_OS_SERVER='[]' run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"no lab in the region (make up builds one)"* ]]
  [[ "${output}" != *"✗"* ]]
  [[ "$(calls)" != *talosctl* && "$(calls)" != *kubectl* && "$(calls)" != *"image show"* ]]
  STUB_OS_SERVER='[{"Name":"someone-elses","Status":"ACTIVE","ID":"a1b2c3d4-0000-4000-8000-0000000000b9"}]' run "${ROOT}/scripts/status.sh"
  [[ "${output}" == *"no lab in the region (make up builds one)"* ]]
}

@test "status on ovh: a lab with no ACTIVE server says it is not running, exit 0, no talosctl or kubectl call" {
  STUB_OS_SERVER="$(servers SHUTOFF SHUTOFF SHUTOFF)" run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"the lab is not running: no server is ACTIVE (make machines-up brings it back)"* ]]
  [[ "${output}" != *"✗"* ]]
  [[ "$(calls)" != *talosctl* && "$(calls)" != *kubectl* ]]
}

@test "status on ovh: a missing talosconfig or kubeconfig is the info line of the laptop, and no talosctl or kubectl call" {
  rm "${STATE}/talosconfig"
  run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"no health section: "*"talosconfig is missing (make cluster-up writes it)"* ]]
  [[ "$(calls)" != *talosctl* && "$(calls)" != *kubectl* ]]
  : >"${STATE}/talosconfig"
  rm "${STATE}/kubeconfig"
  run "${ROOT}/scripts/status.sh"
  [[ "${output}" == *"no health section: "*"kubeconfig is missing (make cluster-up writes it)"* ]]
  [[ "$(calls)" != *kubectl* ]]
}

@test "status on ovh: a guest-agent property that is absent is a ✗ and exit 1" {
  STUB_OS_PROPS_FORM=none run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ the image orrery-talos-"*" does not have hw_qemu_guest_agent=yes"* ]]
  [[ "${output}" == *"✓ every node is Ready (3)"* ]]
}

@test "status on ovh: a server list that cannot be read is a ✗ and exit 1, not a lab-less region" {
  STUB_OS_FAILCMD="server list" run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ the servers cannot be listed"* ]]
  [[ "${output}" != *"no lab in the region"* ]]
}

@test "status --check on ovh: one volume left is a ✗ and exit 1; nothing left is exit 0, with no talosctl or kubectl call" {
  clean_region
  STUB_OS_VOLUME='[{"ID":"vol-fixture-id","Name":"orrery-ovh-cp1-data","Status":"available","Size":20}]' run "${ROOT}/scripts/status.sh" --check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ volume orrery-ovh-cp1-data is left in DE1"* ]]
  [[ "${output}" != *"use --check"* ]]
  no_secrets
  [[ "${output}" != *vol-fixture-id* ]]
  run "${ROOT}/scripts/status.sh" --check
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ nothing of orrery is left in DE1"* ]]
  [[ "${output}" != *"use --check"* ]]
  [[ "$(calls)" != *talosctl* && "$(calls)" != *kubectl* && "$(calls)" != *virsh* ]]
}

@test "status on ovh refuses in CI and never reads the credentials as a script" {
  CI=true run "${ROOT}/scripts/status.sh"
  [ "${status}" -ne 0 ]
  [[ "$(calls)" != *openstack* ]]
  printf 'OS_PROJECT_ID=x; touch %s/pwned\n' "${BATS_TEST_TMPDIR}" >"${HOME}/.config/orrery/ovh-openstack.env"
  run "${ROOT}/scripts/status.sh"
  [ ! -e "${BATS_TEST_TMPDIR}/pwned" ]
}

# --- machines.sh on ovh runs the read-back last ---------------------------------------------------------------------------------------

lab_env() {
  export ORRERY_YES=1
  printf '#!/bin/bash\necho preflight >> "$BATS_TEST_TMPDIR/calls"\n' >"${BATS_TEST_TMPDIR}/preflight"
  printf '#!/bin/bash\necho image >> "$BATS_TEST_TMPDIR/calls"\necho "orrery-talos-v1-abc 11111111-2222-3333-4444-555555555555"\n' >"${BATS_TEST_TMPDIR}/image"
  chmod +x "${BATS_TEST_TMPDIR}/preflight" "${BATS_TEST_TMPDIR}/image"
  export ORRERY_PREFLIGHT_FILE="${BATS_TEST_TMPDIR}/preflight" ORRERY_IMAGE_FILE="${BATS_TEST_TMPDIR}/image"
  printf 'OWNER_CIDRS=203.0.113.77/32\n' >"${HOME}/.config/orrery/ovh.env"
  chmod 600 "${HOME}/.config/orrery/ovh.env"
  printf 'fixture-pass\n' >"${HOME}/.config/orrery/state-passphrase"
  chmod 600 "${HOME}/.config/orrery/state-passphrase"
}

@test "machines.sh up on ovh: the read-back comes after the verify plan and the endpoints file, and a ✗ ends the run" {
  lab_env
  export STUB_API_JSON='"198.51.100.7"' STUB_NODES_JSON='{"orrery-ovh-cp1":{"talos_port":50001,"private_mac":"x"},"orrery-ovh-cp2":{"talos_port":50002,"private_mac":"x"},"orrery-ovh-cp3":{"talos_port":50003,"private_mac":"x"}}'
  ORRERY_POOL_TRIES=1 run "${ROOT}/scripts/machines.sh" up
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"every server is ACTIVE (3)"*"no server has a port on Ext-Net (3)"*"the machines are up"* ]]
  v=$(calls | grep -n 'plan .*/verify$' | cut -d: -f1)
  l=$(calls | grep -n '^openstack server list' | tail -1 | cut -d: -f1)
  [ "${v}" -lt "${l}" ]
  no_secrets
  STUB_OS_SERVER="$(servers ACTIVE SHUTOFF ACTIVE)" ORRERY_POOL_TRIES=1 run "${ROOT}/scripts/machines.sh" up
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ orrery-ovh-cp2 is SHUTOFF"* ]]
  [[ "${output}" != *"the machines are up"* ]]
}

@test "machines.sh down on ovh: something left after the destroy ends the run with ✗ and exit 1; nothing left passes" {
  lab_env
  clean_region
  STUB_OS_NETWORK='[{"ID":"net-fixture-id","Name":"orrery-net","Subnets":""}]' run "${ROOT}/scripts/machines.sh" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ network orrery-net is left in DE1"* ]]
  [[ "${output}" != *"the machines are destroyed"* ]]
  run "${ROOT}/scripts/machines.sh" down
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ nothing of orrery is left in DE1"*"the machines are destroyed"* ]]
  no_secrets
}
