#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# Reserves for the node's own daemons (records/0003-upgrades.md, the cp2 stall of 2026-12-08): with no kubeReserved the scheduler can fill a
# node to its allocatable, and the container runtime and the kubelet then compete with the Pods for the last memory.
# Kubernetes "Reserve Compute Resources for System Daemons" (kubeReserved for the Kubernetes system daemons, systemReserved for the OS).
# Talos v1.14.7 fills systemReserved with 50m / 512Mi on a control plane only when the key is absent (kubelet_spec.go:378-390,
# constants.go:426-439) and sets no kubeReserved; setting any systemReserved key replaces the whole map, so every key is written out.

setup() {
  K="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)/talos/patches/kubelet.yaml"
}

cfg() { yq "select(.kind == \"KubeletConfig\") | .config.$1" "${K}"; }

@test "kubeReserved holds 200m of CPU and 768Mi of memory for the container runtime and the kubelet" {
  [ "$(cfg kubeReserved.cpu)" = 200m ]
  [ "$(cfg kubeReserved.memory)" = 768Mi ]
}

@test "systemReserved is written out in full: 100m, 512Mi, 100 PIDs and 256Mi of ephemeral storage" {
  [ "$(cfg systemReserved.cpu)" = 100m ]
  [ "$(cfg systemReserved.memory)" = 512Mi ]
  [ "$(cfg systemReserved.pid)" = 100 ]
  [ "$(cfg 'systemReserved["ephemeral-storage"]')" = 256Mi ]
}

@test "the eviction thresholds are not set here (they belong to the node-pressure task)" {
  [ "$(cfg evictionHard)" = null ]
  [ "$(cfg evictionSoft)" = null ]
}
