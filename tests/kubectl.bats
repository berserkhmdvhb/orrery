#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# Every kubectl call goes through KC (30 s request timeout) or KCW (no request timeout, for the verbs that wait), both made by use_kubeconfig in
# scripts/lib/common.sh (docs/operations/scripts.md, kubectl).

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  # a call is a kubectl in command position: not in a comment or a message (a hint after a colon or a bracket), not the arrays' definitions
  BARE='(^|\$\(|\|[[:space:]]*|&&[[:space:]]*|(^|[[:space:]])run[[:space:]]+|timeout[[:space:]]+[^[:space:]]+[[:space:]]+)kubectl[[:space:]]'
  LONG='(wait|rollout status|drain|logs|exec|port-forward|delete)'
}

# scan_bare DIR: the lines that call kubectl, or the old KUBECTL array, outside the definitions of KC and KCW
scan_bare() {
  grep -rnE --include='*.sh' "${BARE}|KUBECTL\[" "$1" | grep -vE ':[0-9]+:[[:space:]]*#' | grep -vE '(local -a )?KCW?=\(kubectl ' || true
}
# scan_waits DIR: a KCW call without a verb that waits, and a KC call with one (delete waits unless --wait=false)
scan_waits() {
  local f='\$\{KCW\[@\]\}|(^|[^[:alnum:]_])kcw[[:space:]]' k='\$\{KC\[@\]\}|(^|[^[:alnum:]_])kc[[:space:]]'
  grep -rnE --include='*.sh' "${f}" "$1" | grep -vE ':[0-9]+:[[:space:]]*#|kcw\(\)|run_kubectl' | grep -vE "[[:space:]]${LONG}[[:space:]]" | sed 's/^/KCW without a waiting verb: /' || true
  grep -rnE --include='*.sh' "${k}" "$1" | grep -vE ':[0-9]+:[[:space:]]*#|kc\(\)|run_kubectl' |
    grep -E "[[:space:]](wait|rollout status|drain|logs|exec|port-forward)[[:space:]]|[[:space:]]delete[[:space:]]" | grep -v -e '--wait=false' | sed 's/^/KC with a waiting verb: /' || true
}

@test "every kubectl call goes through KC or KCW: no bare kubectl and no KUBECTL array" {
  run scan_bare "${ROOT}/scripts"
  [ -z "${output}" ]
}

@test "KCW carries only the verbs that wait, and KC none of them" {
  run scan_waits "${ROOT}/scripts"
  [ -z "${output}" ]
}

@test "the scans see a bare kubectl, a KCW get and a KC wait" {
  mkdir -p "${BATS_TEST_TMPDIR}/bad"
  cat >"${BATS_TEST_TMPDIR}/bad/a.sh" <<'EOS'
x=$(kubectl get nodes)
run kubectl --kubeconfig f drain n
"${KUBECTL[@]}" get pods
"${KCW[@]}" get nodes
"${KC[@]}" -n a wait --for=create pod/p
"${KC[@]}" delete pod p --wait=false
"${KCW[@]}" delete pod p
# kubectl get nodes, "${KCW[@]}" get
die "hint (kubectl -n a get b)"
KC=(kubectl --kubeconfig "$1" --request-timeout=30s)
EOS
  run scan_bare "${BATS_TEST_TMPDIR}/bad"
  [ "$(wc -l <<<"${output}")" -eq 3 ]
  run scan_waits "${BATS_TEST_TMPDIR}/bad"
  [[ "${output}" == *'KCW without a waiting verb: '*'get nodes'* ]]
  [[ "${output}" == *'KC with a waiting verb: '*'wait --for=create'* ]]
  [ "$(wc -l <<<"${output}")" -eq 2 ]
}

@test "use_kubeconfig: KC has the 30 s request timeout, KCW has none, both the kubeconfig" {
  run bash -c 'source "$1"; use_kubeconfig /k/config; printf "%s\n" "${KC[*]}" "${KCW[*]}"' _ "${ROOT}/scripts/lib/common.sh"
  [ "${lines[0]}" = "kubectl --kubeconfig /k/config --request-timeout=30s" ]
  [ "${lines[1]}" = "kubectl --kubeconfig /k/config" ]
}
