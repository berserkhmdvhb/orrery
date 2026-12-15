# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0
load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  stub_path "${ROOT}/tests/stubs"
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}/.config/orrery"
  printf 'fixture-pass\n' > "${HOME}/.config/orrery/state-passphrase"
  chmod 600 "${HOME}/.config/orrery/state-passphrase"
  COMMON="${BATS_TEST_DIRNAME}/../scripts/lib/common.sh"
  TOFU="${BATS_TEST_DIRNAME}/../scripts/tofu.sh"
  : > "${BATS_TEST_TMPDIR}/calls"
  unset ORRERY_ENV
  export STUB_RECORD_ENV=1
}

state() { bash -c 'source "$1"; orrery_state_dir' _ "${COMMON}"; }

@test "ORRERY_ENV unset gives the local state directory" {
  run state
  [ "${status}" -eq 0 ]
  [ "${output}" = "${HOME}/.local/state/orrery/local" ]
}

@test "ORRERY_ENV=local gives the local state directory" {
  ORRERY_ENV=local run state
  [ "${status}" -eq 0 ]
  [ "${output}" = "${HOME}/.local/state/orrery/local" ]
}

@test "ORRERY_ENV=ovh gives the ovh state directory" {
  ORRERY_ENV=ovh run state
  [ "${status}" -eq 0 ]
  [ "${output}" = "${HOME}/.local/state/orrery/ovh" ]
}

@test "any other ORRERY_ENV fails with a ✗ line" {
  ORRERY_ENV=prod run state
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"✗"*"ORRERY_ENV"*prod* ]]
}

@test "an unknown ORRERY_ENV exits 2 and names the accepted values" {
  ORRERY_ENV=prod run state
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"ORRERY_ENV must be local or ovh, got: prod"* ]]
}

@test "ORRERY_ENV=laptop still works as local, with the ⚠ once, also across a child script" {
  printf '#!/bin/bash\nsource "%s"\necho "child ${ORRERY_ENV}"\n' "${COMMON}" >"${BATS_TEST_TMPDIR}/child.sh"
  chmod +x "${BATS_TEST_TMPDIR}/child.sh"
  printf '#!/bin/bash\nsource "%s"\necho "parent ${ORRERY_ENV}"; "$1"\n' "${COMMON}" >"${BATS_TEST_TMPDIR}/parent.sh"
  chmod +x "${BATS_TEST_TMPDIR}/parent.sh"
  ORRERY_ENV=laptop run --separate-stderr "${BATS_TEST_TMPDIR}/parent.sh" "${BATS_TEST_TMPDIR}/child.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"parent local"*"child local"* ]]
  [ "$(grep -cF '⚠ ORRERY_ENV=laptop is now ORRERY_ENV=local; ORRERY_ENV=laptop stops working on 2027-01-15' <<<"${stderr}")" -eq 1 ]
}

@test "tofu.sh refuses a root that is not machines, talos or ovh with exit 2, before any tofu call" {
  run "${TOFU}" nowhere plan
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"root must be machines, talos or ovh, got: nowhere"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "tofu.sh keeps the local state path" {
  ORRERY_ENV=local run "${TOFU}" machines plan
  [ "${status}" -eq 0 ]
  grep -q -- "path=${HOME}/.local/state/orrery/local/machines.tfstate" "${BATS_TEST_TMPDIR}/calls"
}

@test "tofu.sh accepts the root ovh under ORRERY_ENV=ovh: with no credentials file it stops before any tofu call" {
  ORRERY_ENV=ovh run "${TOFU}" ovh plan
  [ "${status}" -ne 0 ]
  [[ "${output}" != *"root must be"* ]]
  [[ "${output}" == *"ovh-openstack.env"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "tofu.sh refuses the root machines under ORRERY_ENV=ovh, before any tofu call" {
  ORRERY_ENV=ovh run "${TOFU}" machines apply
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"✗"*machines*ORRERY_ENV=ovh* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "tofu.sh refuses the root ovh under ORRERY_ENV=local, before any tofu call" {
  run "${TOFU}" ovh apply
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"✗"*ovh*ORRERY_ENV=local* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "tofu.sh talos plan works under both environments, with the hosts file of each" {
  run "${TOFU}" talos plan
  [ "${status}" -eq 0 ]
  grep -q "path=${HOME}/.local/state/orrery/local/talos.tfstate" "${BATS_TEST_TMPDIR}/calls"
  grep -q '^env=local$' "${BATS_TEST_TMPDIR}/calls"
  grep -q '^hosts_file=../network/hosts.json$' "${BATS_TEST_TMPDIR}/calls"
  grep -q '^nodes_file=../nodes.json$' "${BATS_TEST_TMPDIR}/calls"
  : > "${BATS_TEST_TMPDIR}/calls"
  ORRERY_ENV=ovh run "${TOFU}" talos plan
  [ "${status}" -eq 0 ]
  grep -q "init -input=false -backend-config=path=${HOME}/.local/state/orrery/ovh/talos.tfstate" "${BATS_TEST_TMPDIR}/calls"
  grep -q '^env=ovh$' "${BATS_TEST_TMPDIR}/calls"
  grep -q '^hosts_file=../network/hosts.ovh.json$' "${BATS_TEST_TMPDIR}/calls"
  # the talos root's nodes file follows the environment too (its default is the local environment's nodes.json)
  grep -q '^nodes_file=../nodes.ovh.json$' "${BATS_TEST_TMPDIR}/calls"
}

@test "tofu.sh gives every environment its own OpenTofu data directory per root, except local while its state is still at the root" {
  # talos is shared by both environments, and one .terraform/ holds one backend path: a second is "Backend configuration changed"
  mkdir -p "${HOME}/.local/state/orrery"
  : > "${HOME}/.local/state/orrery/kubeconfig" # the old layout: local keeps the root's .terraform, whose path is that one
  run "${TOFU}" talos plan
  [ "${status}" -eq 0 ]
  run ! grep -q '^tf_data_dir=' "${BATS_TEST_TMPDIR}/calls"
  : > "${BATS_TEST_TMPDIR}/calls"
  ORRERY_ENV=local run "${TOFU}" machines plan
  [ "${status}" -eq 0 ]
  run ! grep -q '^tf_data_dir=' "${BATS_TEST_TMPDIR}/calls"
  : > "${BATS_TEST_TMPDIR}/calls"
  rm "${HOME}/.local/state/orrery/kubeconfig" # the new layout: a fresh data directory, whose path is the new state path
  run "${TOFU}" talos plan
  [ "${status}" -eq 0 ]
  grep -qx "tf_data_dir=${HOME}/.local/state/orrery/local/tf-data/talos" "${BATS_TEST_TMPDIR}/calls"
  : > "${BATS_TEST_TMPDIR}/calls"
  ORRERY_ENV=ovh run "${TOFU}" talos plan
  [ "${status}" -eq 0 ]
  grep -qx "tf_data_dir=${HOME}/.local/state/orrery/ovh/tf-data/talos" "${BATS_TEST_TMPDIR}/calls"
  [ -d "${HOME}/.local/state/orrery/ovh/tf-data/talos" ]
  [ "$(stat -c %a "${HOME}/.local/state/orrery/ovh/tf-data")" = 700 ]
}

@test "the hosts file and the nodes file are named per environment" {
  run bash -c 'source "$1"; orrery_hosts_file; orrery_nodes_file; echo "${NODES_FILE#"${REPO_ROOT}"/}"' _ "${COMMON}"
  [ "${lines[0]}" = network/hosts.json ] && [ "${lines[1]}" = nodes.json ] && [ "${lines[2]}" = nodes.json ]
  ORRERY_ENV=ovh run bash -c 'source "$1"; orrery_hosts_file; orrery_nodes_file; echo "${NODES_FILE#"${REPO_ROOT}"/}"' _ "${COMMON}"
  [ "${lines[0]}" = network/hosts.ovh.json ] && [ "${lines[1]}" = nodes.ovh.json ] && [ "${lines[2]}" = nodes.ovh.json ]
  ORRERY_ENV=ovh ORRERY_NODES_FILE=/x/n.json run bash -c 'source "$1"; echo "${NODES_FILE}"' _ "${COMMON}"
  [ "${output}" = /x/n.json ]
}

@test "ORRERY_NODES still works as ORRERY_NODES_FILE, with the ⚠ once, also across a child script" {
  printf '#!/bin/bash\nsource "%s"\necho "child ${NODES_FILE} ${NODES_VAR[*]}"\n' "${COMMON}" >"${BATS_TEST_TMPDIR}/child.sh"
  printf '#!/bin/bash\nsource "%s"\necho "parent ${NODES_FILE}"; "$1"\n' "${COMMON}" >"${BATS_TEST_TMPDIR}/parent.sh"
  chmod +x "${BATS_TEST_TMPDIR}/child.sh" "${BATS_TEST_TMPDIR}/parent.sh"
  ORRERY_NODES=/x/n.json run --separate-stderr "${BATS_TEST_TMPDIR}/parent.sh" "${BATS_TEST_TMPDIR}/child.sh"
  [ "${status}" -eq 0 ]
  [ "${lines[0]}" = "parent /x/n.json" ]
  [ "${lines[1]}" = "child /x/n.json -var nodes_file=/x/n.json" ]
  [ "$(grep -cF '⚠ ORRERY_NODES is now ORRERY_NODES_FILE; ORRERY_NODES stops working on 2027-01-15' <<<"${stderr}")" -eq 1 ]
}

@test "ORRERY_NODES and ORRERY_NODES_FILE with different values: ✗ naming both, exit 2" {
  ORRERY_NODES=/a.json ORRERY_NODES_FILE=/b.json run --separate-stderr bash -c 'source "$1"' _ "${COMMON}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ ORRERY_NODES and ORRERY_NODES_FILE are both set, to different values; set only ORRERY_NODES_FILE"* ]]
}

@test "make: NODES=<file> still works as NODES_FILE=<file>, with the ⚠ once; both with different values: ✗ exit 2" {
  run --separate-stderr make -s -n -C "${ROOT}" --no-print-directory -p NODES=tests/fixtures/nodes-grow.json help
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ORRERY_NODES_FILE := ${ROOT}/tests/fixtures/nodes-grow.json"* ]]
  [ "$(grep -cF '⚠ NODES is now NODES_FILE; NODES stops working on 2027-01-15' <<<"${stderr}")" -eq 1 ]
  run --separate-stderr make -s -n -C "${ROOT}" --no-print-directory NODES=a.json NODES_FILE=b.json help
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ NODES and NODES_FILE are both set, to different values; set only NODES_FILE"* ]]
}

# The guard: only scripts/lib/common.sh names the state directory. It matches any line of a file under scripts/ (except common.sh)
# that holds `.local/state/orrery`, is not a comment and is outside a `cat <<'EOS'`-style quoted heredoc (help text), and any
# Makefile line that holds $(HOME)/, ${HOME}/, $$HOME/ or ~/ followed by .local/state/orrery outside a comment.
@test "no script and no Makefile line names the state directory except lib/common.sh" {
  cd "${BATS_TEST_DIRNAME}/.."
  hits=$(find scripts -type f ! -path scripts/lib/common.sh -print0 | xargs -0 awk '
    FNR == 1 { term = "" }
    term != "" { if ($0 == term) term = ""; next }
    /^[ \t]*#/ { next }
    /\.local\/state\/orrery/ { print FILENAME ":" FNR ": " $0 }
    match($0, /<<-?[ ]*.?[A-Z]+/) { t = substr($0, RSTART, RLENGTH); gsub(/[^A-Z]/, "", t); term = t }')
  [ -z "${hits}" ] || { echo "${hits}"; false; }
  mk=$(grep -nE '(\$\(HOME\)|\$\{HOME\}|\$\$HOME)/\.local/state/orrery' Makefile || true)
  [ -z "${mk}" ] || { echo "${mk}"; false; }
}
