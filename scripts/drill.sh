#!/usr/bin/env bash
# Drills of the learning cluster. `images` checks that the admission policy of namespace `app` refuses what it must: four server-side
# dry runs of a Pod, nothing is created (a dry run never pulls an image either, so the images need not exist or be pullable).
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'EOS2'
drill.sh: drills of the learning cluster (a lab script: it needs the cluster).

Usage: scripts/drill.sh images
       scripts/drill.sh -h

  images  send four server-side dry runs of a Pod to namespace app (kubectl create --dry-run=server; nothing is created):
            1. an unsigned image (busybox 1.37.0) by digest          must be refused
            2. an image signed by another identity (Kyverno's own, the digest its admission Pod runs) by digest
                                                                      must be refused
            3. an image by tag (busybox:1.37.0)                       must be refused
            4. the template's backend by the digest in its live Deployment   must be admitted
          ✓ when 1 to 3 are refused with the policy app-images' allowlist message and 4 is admitted; ✗ naming the case otherwise, with
          the answer received. Exit 1 on any ✗. The cases 1 to 3 all end in the allowlist rule: only an image of the template's repository
          reaches the signature rule, so an image of another identity is refused one step earlier, by the allowlist.

Needs ~/.local/state/orrery/kubeconfig. DRY_RUN=1 prints the four commands (the ▶ lines) and sends none (the digests are placeholders).
Examples:
  make admission-check
EOS2
  help_common
}
parse_args "$@"
set -- "${ARGS[@]}"
case "${1:-}" in
  images) [[ $# -eq 1 ]] || usage_error "images takes no argument" ;;
  '') usage_error "a subcommand is required: images" ;;
  *) usage_error "unknown subcommand: $1" ;;
esac
need_cmd kubectl
require_lab cluster
KCFG="${HOME}/.local/state/orrery/kubeconfig"
# Every tool this script starts uses the orrery cluster, whatever the caller's environment holds.
export KUBECONFIG="${KCFG}"
KC=(kubectl --kubeconfig "${KCFG}")
ns=app
# A small public image, by digest: busybox 1.37.0's index (read from Docker Hub 2026-12-10). Not allowlisted, not the template's.
unsigned='busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec'
tagged='busybox:1.37.0'
reason='must be in the allowlist of the policy app-images' # the stable part of the refusal, as Kyverno 1.20 words it

backend='ghcr.io/lodestar-platform/fullstack_template/backend@sha256:placeholder'
kyverno='reg.kyverno.io/kyverno/kyverno@sha256:placeholder'
if ! dry; then
  # The template's backend as the live Deployment spells it; Kyverno's image as its admission Pod runs it (the Deployment has the tag).
  backend="$("${KC[@]}" get deploy -n "${ns}" -l app.kubernetes.io/component=backend -o jsonpath='{.items[0].spec.template.spec.containers[0].image}')"
  [[ "${backend}" =~ ^[a-z0-9./_-]+@sha256:[0-9a-f]{64}$ ]] || die "cannot read the backend image (with a digest) from the Deployment in ${ns}"
  kyverno="$("${KC[@]}" get pods -n kyverno -l app.kubernetes.io/component=admission-controller -o jsonpath='{.items[0].status.containerStatuses[0].imageID}')"
  kyverno="${kyverno#docker-pullable://}"
  [[ "${kyverno}" =~ ^[a-z0-9./_-]+@sha256:[0-9a-f]{64}$ ]] || die "cannot read the digest of Kyverno's image from its admission Pod"
fi

# manifest IMAGE: a Pod that meets the restricted Pod Security level, so that only the image policy can refuse it.
manifest() {
  cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: admission-check
  namespace: ${ns}
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: c
      image: $1
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: [ALL]
EOF
}

# check WHAT IMAGE refused|admitted: one dry run, and ✓ or ✗ against the expectation.
check() {
  local what=$1 image=$2 want=$3 out='' rc=0
  if dry; then
    run "${KC[@]}" create --dry-run=server -f - <<<"$(manifest "${image}")"
    return 0
  fi
  out="$("${KC[@]}" create --dry-run=server -f - 2>&1 <<<"$(manifest "${image}")")" || rc=$?
  out="${out//$'\n'/ }"
  if [[ "${want}" == refused ]]; then
    if ((rc == 0)); then
      fail "${what} was admitted: ${out}"
    elif [[ "${out}" == *"${reason}"* ]]; then
      pass "${what} is refused: ${out}"
    else
      fail "${what} was refused for another reason: ${out}"
    fi
  elif ((rc == 0)); then
    pass "${what} is admitted: ${out}"
  else
    fail "${what} was refused: ${out}"
  fi
}

banner "drill images" "server-side dry runs to ${ns}"
check "an unsigned image by digest" "${unsigned}" refused
check "an image signed by another identity (Kyverno's own) by digest" "${kyverno}" refused
check "an image by tag" "${tagged}" refused
check "the template's backend by digest" "${backend}" admitted
if dry; then summary "dry run: nothing sent"; else summary; fi
