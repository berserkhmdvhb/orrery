#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# Memory requests that match use (records/03-upgrades.md, "Requests match reality"). The G2 reboot of 2026-12-08 stalled cp2 because
# the scheduler had packed it by requests that understated real use by gigabytes (the Cilium agent asked for 0 and used 1.6 GiB,
# kube-apiserver asked for 512Mi and used 1.7 GiB). The rule: a container whose steady working set differs from its request by more than
# 25 % and 100 MiB gets, as its request, the p95 of its working set over the lab's history (the G2 window left out), rounded up to 64 MiB;
# a limit becomes max(peak x 1.5, the current limit), rounded up to 8 MiB, and is never lowered. This file holds the values that are not in a
# chart render: the Talos control plane pods, the Cilium render and the Longhorn CSI sidecars (gitops-lint's render_checks holds the rest).

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
}

cpmem() { yq "select(.kind == \"$1\") | .resources.requests.memory" "${ROOT}/talos/patches/controlplane.yaml"; }

@test "kube-apiserver requests 1728Mi (p95 1712Mi over the lab's history), through the KubeAPIServerConfig document" {
  [ "$(cpmem KubeAPIServerConfig)" = 1728Mi ]
}

@test "kube-controller-manager requests 128Mi (p95 124Mi), through its document" {
  [ "$(cpmem KubeControllerManagerConfig)" = 128Mi ]
}

@test "the control plane documents keep Talos's default CPU request (only memory is set)" {
  [ "$(yq 'select(.kind == "KubeAPIServerConfig") | .resources.requests.cpu' "${ROOT}/talos/patches/controlplane.yaml")" = null ]
}
