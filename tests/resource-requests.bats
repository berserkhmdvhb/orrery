#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# Memory requests that match use (records/0003-upgrades.md, "Requests match reality"). The G2 reboot of 2026-12-08 stalled cp2 because
# the scheduler had packed it by requests that understated real use by gigabytes (the Cilium agent asked for 0 and used 1.6 GiB,
# kube-apiserver asked for 512Mi and used 1.7 GiB). The rule: a container whose steady working set differs from its request by more than
# 25 % and 100 MiB gets, as its request, the p95 of its working set over the lab's history (the G2 window left out), rounded up to 64 MiB;
# a limit becomes max(peak x 1.5, the current limit), rounded up to 8 MiB, and is never lowered. This file holds the values that are not in a
# chart render: the Talos control plane pods, the Cilium render and the Longhorn CSI sidecars (gitops-lint's render_checks holds the rest).

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
}

cpmem() { yq "select(.kind == \"$1\") | .resources.requests.memory" "${ROOT}/talos/patches/controlplane.yaml"; }

@test "kube-apiserver requests 1936Mi (D2 p95 1749.8Mi on cp1), through the KubeAPIServerConfig document" {
  [ "$(cpmem KubeAPIServerConfig)" = 1936Mi ]
}

@test "kube-controller-manager requests 192Mi (C2 p95 173Mi), through its document" {
  [ "$(cpmem KubeControllerManagerConfig)" = 192Mi ]
}

@test "kube-scheduler requests 96Mi (C2 p95 79Mi), through its document" {
  [ "$(cpmem KubeSchedulerConfig)" = 96Mi ]
}

@test "the control plane documents keep Talos's default CPU request (only memory is set)" {
  [ "$(yq 'select(.kind == "KubeAPIServerConfig") | .resources.requests.cpu' "${ROOT}/talos/patches/controlplane.yaml")" = null ]
}

# The rendered Cilium (talos/manifests/cilium.yaml, from addons/cilium/values.yaml): the chart sets no resources for the agent and the
# operator. No limit on either: an OOM kill of the agent takes the node's networking down with it, and its BPF maps are charged to its
# cgroup (the chart's own commented example for the agent suggests 4Gi; values.yaml `resources`, Cilium 1.20.5).
ciliumres() { yq "select(.kind == \"$1\" and .metadata.name == \"$2\") | .spec.template.spec.containers[] | select(.name == \"$3\") | .resources$4" "${ROOT}/talos/manifests/cilium.yaml"; }

@test "the Cilium agent requests 544Mi (p95 492Mi) and has no limit" {
  [ "$(ciliumres DaemonSet cilium cilium-agent .requests.memory)" = 544Mi ]
  [ "$(ciliumres DaemonSet cilium cilium-agent .limits)" = null ]
}

# CPU: the Gateway's data path (cilium-envoy) had no CPU request, so under cgroup v2 it got the minimum cpu.weight and starved when a drain's
# reschedule wave saturated its node (records/0003-upgrades.md, "The Gateway's CPU"). Requests are the p95 of the A runs' CPU use, rounded up to 50m; the agent's has been 1.1 x its 24 h p95, rounded up to 5 m, since the 24 h review (records/0004-sizing.md).
@test "cilium-envoy requests 50m of CPU and 112Mi (p95 98Mi), the agent 210m (its 24 h CPU p95 186 m x 1.1, rounded up to 5 m)" {
  [ "$(ciliumres DaemonSet cilium-envoy cilium-envoy .requests.cpu)" = 50m ]
  [ "$(ciliumres DaemonSet cilium-envoy cilium-envoy .requests.memory)" = 112Mi ]
  [ "$(ciliumres DaemonSet cilium cilium-agent .requests.cpu)" = 210m ]
  [ "$(ciliumres DaemonSet cilium cilium-agent .requests.memory)" = 544Mi ]
}

@test "the Cilium operator requests 192Mi and 10m (D p95 170Mi, CPU p95 6.7m) and has no limit" {
  [ "$(ciliumres Deployment cilium-operator cilium-operator .requests.memory)" = 192Mi ]
  [ "$(ciliumres Deployment cilium-operator cilium-operator .requests.cpu)" = 10m ]
  [ "$(ciliumres Deployment cilium-operator cilium-operator .limits)" = null ]
}

# Longhorn's CSI sidecars (gitops/values/longhorn.yaml, a JSON setting): memory and CPU requests, and limits = max(peak x 1.5 rounded up to
# 16 MiB, the old limit), from the 24 h Prometheus figures of phase B (task 2b).
csi() { yq ".defaultSettings.systemManagedCSIComponentsResourceLimits | from_json | .[\"$1\"].$2" "${ROOT}/gitops/values/longhorn.yaml"; }

@test "the CSI sidecars' limits: attacher 128Mi, provisioner 128Mi, resizer 128Mi, snapshotter 128Mi, registrar 32Mi, liveness probe 48Mi, plugin 68Mi (never lowered)" {
  [ "$(csi csi-attacher limits.memory)" = 128Mi ]
  [ "$(csi csi-provisioner limits.memory)" = 128Mi ]
  [ "$(csi csi-resizer limits.memory)" = 128Mi ]
  [ "$(csi csi-snapshotter limits.memory)" = 128Mi ]
  [ "$(csi node-driver-registrar limits.memory)" = 32Mi ]
  [ "$(csi longhorn-liveness-probe limits.memory)" = 48Mi ]
  [ "$(csi longhorn-csi-plugin limits.memory)" = 68Mi ]
}

@test "the CSI sidecars whose p95 was above their request got 1.1 x p95: attacher, provisioner, resizer and snapshotter 96Mi (C2), liveness probe 48Mi, registrar 32Mi; every sidecar has a 5m CPU request" {
  for c in csi-attacher csi-provisioner csi-resizer csi-snapshotter; do
    [ "$(csi "${c}" requests.memory)" = 96Mi ]
  done
  [ "$(csi longhorn-liveness-probe requests.memory)" = 48Mi ]
  [ "$(csi node-driver-registrar requests.memory)" = 32Mi ]
  for c in csi-attacher csi-provisioner csi-resizer csi-snapshotter longhorn-csi-plugin node-driver-registrar longhorn-liveness-probe; do
    [ "$(csi "${c}" requests.cpu)" = 5m ]
  done
}
