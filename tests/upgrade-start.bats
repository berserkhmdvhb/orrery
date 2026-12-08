#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# The upgrade exercise starts from older pins (image/upgrade-start/), so the main pins never change: `make up UPGRADE_START=1` builds
# from them. They must stay behind the main pins, or the exercise has nothing to upgrade to.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  START="${ROOT}/image/upgrade-start"
  # shellcheck disable=SC2329 # used by the tests
  v() { tr -d '[:space:]' < "$1"; }
}

@test "the start pins exist: a Talos version, a Kubernetes version and an image sha256 for the same schematic" {
  [ -s "${START}/talos-version" ] && [ -s "${START}/kubernetes-version" ] && [ -s "${START}/image.sha256" ]
  read -r sum name < "${START}/image.sha256"
  [[ "${sum}" =~ ^[0-9a-f]{64}$ ]]
  [ "${name}" = "talos-$(v "${ROOT}/image/schematic.id")-$(v "${START}/talos-version")-metal-amd64.qcow2" ]
}

@test "the start Kubernetes is exactly one minor below the main pin" {
  s=$(v "${START}/kubernetes-version")
  m=$(v "${ROOT}/image/kubernetes-version")
  [[ "${s}" =~ ^v1\.([0-9]+)\.[0-9]+$ ]]
  smin=${BASH_REMATCH[1]}
  [[ "${m}" =~ ^v1\.([0-9]+)\.[0-9]+$ ]]
  [ "${smin}" -eq $((BASH_REMATCH[1] - 1)) ]
}

@test "the start Talos is behind the main pin: the same minor at a lower patch, or the previous minor" {
  s=$(v "${START}/talos-version")
  m=$(v "${ROOT}/image/talos-version")
  [[ "${s}" =~ ^v1\.([0-9]+)\.([0-9]+)$ ]]
  smin=${BASH_REMATCH[1]} spatch=${BASH_REMATCH[2]}
  [[ "${m}" =~ ^v1\.([0-9]+)\.([0-9]+)$ ]]
  [ "${smin}" -eq $((BASH_REMATCH[1] - 1)) ] || { [ "${smin}" -eq "${BASH_REMATCH[1]}" ] && [ "${spatch}" -lt "${BASH_REMATCH[2]}" ]; }
}

@test "make up UPGRADE_START=1 points ORRERY_PINS_DIR at image/upgrade-start; without it the variable is not set" {
  run make -C "${ROOT}" -pn UPGRADE_START=1 up
  [[ "${output}" == *"ORRERY_PINS_DIR := ${ROOT}/image/upgrade-start"* ]]
  run make -C "${ROOT}" -pn up
  [[ "${output}" != *"ORRERY_PINS_DIR :="* ]]
}
