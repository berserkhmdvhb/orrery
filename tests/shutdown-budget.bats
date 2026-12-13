#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# Node shutdown order (records/0003-upgrades.md): the kubelet stops Pods in groups by priority, each group after the one before has
# terminated (or its time ran out). The database (priority 0) must stop BEFORE Longhorn (longhorn-critical, 1000000000): when the
# Longhorn instance manager stops first, the database's volume returns I/O errors or stalls for the whole window, the primary never
# terminates, and the node powers off with it Running and Ready in the API. Seen live: a 96 s outage, 20:57 on 2026-12-08.
# Kubernetes v1.36.7 pkg/kubelet/nodeshutdown/nodeshutdown_manager.go: groupByPriority (a Pod falls in the group with the greatest priority
# not above its own; below the lowest entry: the lowest group), killPods (groups from low to high priority), and
# pkg/kubelet/apis/config/validation/validation.go:200 (shutdownGracePeriodByPodPriority excludes shutdownGracePeriod and
# shutdownGracePeriodCriticalPods).

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  K="${ROOT}/talos/patches/kubelet.yaml"
  DB="${ROOT}/gitops/app-db/cluster.yaml"
  # The PriorityClasses the cluster's workloads use. The first two are built in; longhorn-critical is the Longhorn chart's own
  # (1.13.0, docs "Priority Class"), its value read live.
  declare -gA PC=([system-node-critical]=2000001000 [system-cluster-critical]=2000000000 [longhorn-critical]=1000000000)
}

secs() { tr -d 's' <<< "$1"; }
smart() { yq 'select(.kind == "Cluster") | .spec.smartShutdownTimeout' "${DB}"; }
# tiers: "priority seconds" per line, from low to high priority.
tiers() { yq -r 'select(.kind == "KubeletConfig") | .config.shutdownGracePeriodByPodPriority[] | (.priority | tostring) + " " + (.shutdownGracePeriodSeconds | tostring)' "${K}" | sort -n; }
# tier_of PRIORITY: the priority of the tier a Pod of that priority falls in (the kubelet's groupByPriority).
tier_of() { tiers | awk -v p="$1" 'BEGIN {t = ""} NR == 1 {t = $1} $1 <= p {t = $1} END {print t}'; }
grace_of() { tiers | awk -v t="$1" '$1 == t {print $2}'; }

@test "the old settings are off: shutdownGracePeriod and shutdownGracePeriodCriticalPods are 0s (the tiers exclude them; Talos fills in 30s and 10s only when they are absent)" {
  [ "$(yq 'select(.kind == "KubeletConfig") | .config.shutdownGracePeriod' "${K}")" = 0s ]
  [ "$(yq 'select(.kind == "KubeletConfig") | .config.shutdownGracePeriodCriticalPods' "${K}")" = 0s ]
}

@test "the tiers are 0:20s, longhorn-critical:10s, system-cluster-critical:5s, system-node-critical:10s" {
  [ "$(tiers | tr '\n' ',')" = "0 20,1000000000 10,2000000000 5,2000001000 10," ]
}

@test "smartShutdownTimeout plus 10 s of margin fits in the tier of priority 0, where the database runs" {
  [ -z "$(yq 'select(.kind == "Cluster") | .spec.priorityClassName // ""' "${DB}")" ]
  [ $(($(smart) + 10)) -le "$(grace_of "$(tier_of 0)")" ]
}

@test "stopDelay leaves room for the fast shutdown after the smart one (at least smartShutdownTimeout + 15 s, the docs' minimum)" {
  stop=$(yq 'select(.kind == "Cluster") | .spec.stopDelay // 1800' "${DB}")
  [ "${stop}" -ge $(($(smart) + 15)) ]
}

@test "the longhorn-critical tier sits above the database's tier, so Longhorn stops after the database" {
  [ "$(tier_of "${PC[longhorn-critical]}")" -gt "$(tier_of 0)" ]
}

@test "the sum of the tiers stays under the Talos cap: logind's InhibitDelayMax is 40 x 30 s (Talos v1.14.7 internal/pkg/logind/logind.go)" {
  sum=$(tiers | awk '{s += $2} END {print s}')
  [ "${sum}" -le 1200 ]
}

@test "every PriorityClass that gitops/ or the rendered Cilium gives to a workload maps to a tier" {
  while read -r name; do
    [ -n "${PC[${name}]:-}" ] || { echo "PriorityClass ${name} is not in this test's table: add it, and a tier for it"; return 1; }
    [ -n "$(tier_of "${PC[${name}]}")" ]
  done < <(grep -rhoE 'priorityClassName: *[A-Za-z0-9._-]+' "${ROOT}/gitops" "${ROOT}/talos/manifests" | awk '{print $2}' | sort -u)
}

@test "each class of the table has a tier of its own (a Pod of that priority is not in a lower group)" {
  for n in "${!PC[@]}"; do [ "$(tier_of "${PC[${n}]}")" = "${PC[${n}]}" ] || { echo "${n}: ${PC[${n}]} has no tier"; return 1; }; done
}
