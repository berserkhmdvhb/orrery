#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# talos_endpoint (scripts/lib/common.sh): where talosctl connects. Laptop: the node IP. ovh: the load balancer's Talos listener of that node.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  LIB="${ROOT}/scripts/lib/common.sh"
  export HOME="${BATS_TEST_TMPDIR}/home"
  SD="${HOME}/.local/state/orrery/ovh"
  mkdir -p "${SD}"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES ORRERY_ENV
  T="${BATS_TEST_TMPDIR}/t.sh"
}

mk() {
  printf '#!/bin/bash\nsource "%s"\n%s\n' "${LIB}" "$1" >"${T}"
  chmod +x "${T}"
}

endpoints() {
  printf '{"api_address":"198.51.100.7","nodes":{"orrery-ovh-cp1":{"talos_port":50001,"private_mac":"x"},"orrery-ovh-cp2":{"talos_port":50002,"private_mac":"x"},"orrery-ovh-cp3":{"talos_port":50003,"private_mac":"x"}}}\n' >"${SD}/endpoints.json"
}

@test "laptop: talos_endpoint prints the IP unchanged" {
  mk 'talos_endpoint 10.231.0.11'
  run "${T}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "10.231.0.11" ]
}

@test "ovh: talos_endpoint maps a private IP to the load balancer and the node's port" {
  endpoints
  mk 'talos_endpoint 10.232.0.12'
  ORRERY_ENV=ovh run "${T}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "198.51.100.7:50002" ]
}

@test "ovh: talos_endpoint without endpoints.json says to run machines-up, and prints no address" {
  mk 'talos_endpoint 10.232.0.12'
  ORRERY_ENV=ovh run -1 "${T}"
  [[ "${output}" == *"make machines-up"* ]]
}

@test "ovh: talos_endpoint dies for an IP that is not in the hosts file" {
  endpoints
  mk 'talos_endpoint 10.232.0.99'
  ORRERY_ENV=ovh run -1 "${T}"
  [[ "${output}" == *"10.232.0.99"* ]]
  [[ "${output}" != *"198.51.100.7"* ]]
}

@test "ovh: talos_endpoint dies when the node has no talos_port" {
  printf '{"api_address":"198.51.100.7","nodes":{}}\n' >"${SD}/endpoints.json"
  mk 'talos_endpoint 10.232.0.12'
  ORRERY_ENV=ovh run -1 "${T}"
  [[ "${output}" != *"198.51.100.7"* ]]
}

@test "ovh: run prints the load balancer address as <api> and still runs the real value" {
  endpoints
  mk 'run sh -c "printf %s \"\$1\" >\"'"${BATS_TEST_TMPDIR}"'/got\"" x 198.51.100.7:50001'
  ORRERY_ENV=ovh run -0 "${T}"
  [[ "${output}" == *"<api>:50001"* ]]
  [[ "${output}" != *"198.51.100.7"* ]]
  [ "$(cat "${BATS_TEST_TMPDIR}/got")" = "198.51.100.7:50001" ]
}

@test "laptop: run prints its command unchanged" {
  mk 'run echo 198.51.100.7:50001'
  run -0 "${T}"
  [[ "${output}" == *"▶ echo 198.51.100.7:50001"* ]]
}

# Every --endpoints argument of a script goes through talos_endpoint, directly or by a variable assigned from it (a bare node IP is
# unreachable on OVHcloud: decision 10).
@test "static: every --endpoints argument comes from talos_endpoint" {
  cd "${ROOT}"
  local f bad=0 n=0 line arg var
  for f in scripts/*.sh scripts/lib/*.sh; do
    case "${f}" in scripts/ovh-*.sh | scripts/lib/common.sh) continue ;; esac
    while IFS= read -r line; do
      n=$((n + 1))
      arg="${line#*--endpoints }"
      if [[ "${arg}" == '"$(talos_endpoint '* ]]; then continue; fi
      if [[ "${arg}" =~ ^\"\$\{([a-z_]+)\}\" ]]; then
        var="${BASH_REMATCH[1]}"
        grep -qE "${var}=\\\$\\(talos_endpoint " "${f}" && continue
      fi
      echo "${f}: ${line}" >&2
      bad=1
    done < <(grep -h -o -e '--endpoints .*' "${f}" || true)
  done
  [ "${n}" -ge 20 ]
  [ "${bad}" -eq 0 ]
}

@test "run and print_command both print through _print_cmd, with the load balancer address masked in both" {
  endpoints
  mk "$(sed -n '/^print_command() {/,/^}/p' "${ROOT}/scripts/certs.sh")"'
_print_cmd() { printf "PC:%s\n" "$(_redact_api "$*")"; }
run true 198.51.100.7:50001
print_command true 198.51.100.7:50001'
  ORRERY_ENV=ovh run -0 "${T}"
  [ "$(grep -c '^PC:' <<<"${output}")" -eq 2 ]
  [[ "${output}" != *"198.51.100.7"* ]]
  [[ "${output}" == *"PC:true <api>:50001"* ]]
}

@test "print_command prints a command as run does: masked, quoted" {
  endpoints
  mk "$(sed -n '/^print_command() {/,/^}/p' "${ROOT}/scripts/certs.sh")"'
run true "a b" 198.51.100.7:50001
print_command true "a b" 198.51.100.7:50001'
  ORRERY_ENV=ovh run -0 "${T}"
  [ "$(grep -c '▶ true a\\ b <api>:50001' <<<"${output}")" -eq 2 ]
  [[ "${output}" != *"198.51.100.7"* ]]
}
