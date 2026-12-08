#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# A node shutdown gives ordinary Pods shutdownGracePeriod - shutdownGracePeriodCriticalPods; the database primary must finish its smart
# plus fast shutdown inside that, or the node powers off with the primary still Running and Ready in the API (records/03-upgrades.md).

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  K="${ROOT}/talos/patches/kubelet.yaml"
}

secs() { tr -d 's' <<< "$1"; }

@test "the kubelet's shutdown settings are explicit: 30s for the node, 10s of it for critical Pods" {
  [ "$(yq 'select(.kind == "KubeletConfig") | .config.shutdownGracePeriod' "${K}")" = 30s ]
  [ "$(yq 'select(.kind == "KubeletConfig") | .config.shutdownGracePeriodCriticalPods' "${K}")" = 10s ]
}

@test "smartShutdownTimeout is set on the app-db Cluster" {
  [[ "$(yq 'select(.kind == "Cluster") | .spec.smartShutdownTimeout' "${ROOT}/gitops/app-db/cluster.yaml")" =~ ^[0-9]+$ ]]
}

@test "smartShutdownTimeout plus 10 s of margin fits in shutdownGracePeriod minus shutdownGracePeriodCriticalPods" {
  smart=$(yq 'select(.kind == "Cluster") | .spec.smartShutdownTimeout' "${ROOT}/gitops/app-db/cluster.yaml")
  grace=$(secs "$(yq 'select(.kind == "KubeletConfig") | .config.shutdownGracePeriod' "${K}")")
  crit=$(secs "$(yq 'select(.kind == "KubeletConfig") | .config.shutdownGracePeriodCriticalPods' "${K}")")
  [ $((smart + 10)) -le $((grace - crit)) ]
}

@test "stopDelay leaves room for the fast shutdown after the smart one (stopDelay is at least smartShutdownTimeout + 15 s, the docs' minimum)" {
  smart=$(yq 'select(.kind == "Cluster") | .spec.smartShutdownTimeout' "${ROOT}/gitops/app-db/cluster.yaml")
  stop=$(yq 'select(.kind == "Cluster") | .spec.stopDelay // 1800' "${ROOT}/gitops/app-db/cluster.yaml")
  [ "${stop}" -ge $((smart + 15)) ]
}
