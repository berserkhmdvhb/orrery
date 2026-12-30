#!/usr/bin/env bash
# Drills of the learning cluster. `check-images` checks that the admission policy of namespace `app` refuses what it must: five server-side
# dry runs of a Pod, nothing is created (a dry run never pulls an image either, so the images need not exist or be pullable).
# Usage: scripts/drill.sh check-images
# Environment: ORRERY_SIGNATURE_CASE_DIGEST
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'EOS2'
drill.sh: drills of the learning cluster (a lab script: it needs the cluster).

Usage: scripts/drill.sh check-images
       scripts/drill.sh -h

  check-images  send five server-side dry runs of a Pod to namespace app (kubectl create --dry-run=server; nothing is created), and name the
          layer of the policy app-images that decides each one:
            1. an unsigned public image (busybox 1.37.0) by digest                   refused by the allowlist
            2. Kyverno's own image (signed by another identity) by digest            refused by the allowlist; the identity rule
                                                                                      is not reached
            3. a digest inside the template's path, signed by a main-branch build   refused by the signature rule
               (ORRERY_SIGNATURE_CASE_DIGEST=sha256:... names another; set empty to skip the case, printed with its reason)
            4. the template's backend by tag (backend:latest)                        admitted, and the returned object's image is
                                                                                      pinned to @sha256: (mutateDigest)
            5. the template's backend by the digest in its live Deployment           admitted
          Each ✓ line names the rule that decided it, matched to the stable part of Kyverno's message; ✗ names the case and gives the
          answer. A refusal by the other rule, or for another reason (Pod Security), is a ✗. Exit 1 on any ✗.

The old subcommand `images` works until 2027-01-15, with a ⚠.
Needs ~/.local/state/orrery/<env>/kubeconfig. DRY_RUN=1 prints the five commands (the ▶ lines) and sends none (the digests are placeholders).
Environment:
  ORRERY_SIGNATURE_CASE_DIGEST  sha256:<64 hex> of an image without a release signature (default: the committed one); empty skips the case
Examples:
  make drill-check-images
EOS2
  help_common
}
parse_args "$@"
set -- "${args[@]}"
case "${1:-}" in
  check-images | images)
    [[ "$1" != images ]] || renamed_warn images check-images
    [[ $# -eq 1 ]] || usage_error "check-images takes no argument"
    ;;
  '') usage_error "a subcommand is required: check-images" ;;
  *) usage_error "unknown subcommand: $1" ;;
esac
need_cmd kubectl
need_lab cluster
KUBECONFIG_FILE="$(orrery_state_dir)/kubeconfig"
readonly KUBECONFIG_FILE
# Every tool this script starts uses the orrery cluster, whatever the caller's environment holds.
export KUBECONFIG="${KUBECONFIG_FILE}"
use_kubeconfig "${KUBECONFIG_FILE}"
ns=app
# A small public image, by digest: busybox 1.37.0's index (read from Docker Hub 2026-12-10). Not allowlisted, not the template's.
unsigned='busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec'
tmpl=ghcr.io/lodestar-platform/fullstack_template/backend
# A real build of the template's path whose signature is from the template's own reusable-build.yml at refs/heads/main, not a release tag (found 2026-12-10 with
# `cosign tree` and the anonymous tags list: tag 0.0.0-main-e52985f). Policy rule 2 wants a release tag, so this digest is refused by it.
# Empty (ORRERY_SIGNATURE_CASE_DIGEST=) skips the case. Without a digest in the path that lacks a release signature, the rule can only be
# exercised by publishing one to the owner's registry.
sigdigest="${ORRERY_SIGNATURE_CASE_DIGEST-sha256:00314c82686b85c59a4a0ae5d491d42e33fe8fcdf493c93551871f6174c867aa}"
[[ -z "${sigdigest}" || "${sigdigest}" =~ ^sha256:[0-9a-f]{64}$ ]] || usage_error "ORRERY_SIGNATURE_CASE_DIGEST must be sha256:<64 hex> or empty"
# The stable parts of Kyverno 1.20's two refusals: the allowlist rule and the signature rule of the policy app-images.
r_allow='must be in the allowlist of the policy app-images'
r_sig="carry a valid keyless signature of the template's build"

backend='ghcr.io/lodestar-platform/fullstack_template/backend@sha256:placeholder'
kyverno='reg.kyverno.io/kyverno/kyverno@sha256:placeholder'
if ! dry; then
  need_cluster
  # The template's backend as the live Deployment spells it; Kyverno's image as its admission Pod runs it (the Deployment has the tag).
  backend="$(run_read "${KC[@]}" get deploy -n "${ns}" -l app.kubernetes.io/component=backend -o jsonpath='{.items[0].spec.template.spec.containers[0].image}')"
  [[ "${backend}" =~ ^[a-z0-9./_-]+@sha256:[0-9a-f]{64}$ ]] || die "cannot read the backend image (with a digest) from the Deployment in ${ns}"
  kyverno="$(run_read "${KC[@]}" get pods -n kyverno -l app.kubernetes.io/component=admission-controller -o jsonpath='{.items[0].status.containerStatuses[0].imageID}')"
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

# check WHAT IMAGE KIND: one dry run, and ✓ or ✗ against the expectation. KIND: allowlist or signature (refused by that rule), admitted, or
# pinned (admitted, and the returned object's image carries @sha256:). The dry run prints the returned image (-o jsonpath).
check() {
  local what=$1 image=$2 kind=$3 out='' rc=0 rule='' other=''
  if dry; then
    run "${KC[@]}" create --dry-run=server -o jsonpath='{.spec.containers[0].image}' -f - <<<"$(manifest "${image}")"
    return 0
  fi
  out="$(run_read "${KC[@]}" create --dry-run=server -o jsonpath='{.spec.containers[0].image}' -f - 2>&1 <<<"$(manifest "${image}")")" || rc=$?
  out="${out//$'\n'/ }"
  case "${kind}" in
    allowlist) rule=${r_allow} other=${r_sig} ;;
    signature) rule=${r_sig} other=${r_allow} ;;
  esac
  if [[ -n "${rule}" ]]; then
    if ((rc == 0)); then
      fail "${what} was admitted: ${out}"
    elif [[ "${out}" == *"${rule}"* ]]; then
      pass "${what} is refused by the ${kind} rule${5:+ ($5)}: ${out}"
    elif [[ "${out}" == *"${other}"* ]]; then
      fail "${what} was refused by the other rule, not the ${kind} rule: ${out}"
    else
      fail "${what} was refused for another reason: ${out}"
    fi
  elif ((rc != 0)); then
    fail "${what} was refused: ${out}"
  elif [[ "${kind}" == pinned && ! "${out}" =~ @sha256:[0-9a-f]{64} ]]; then
    fail "${what} was admitted but its image is not pinned to a digest: ${out}"
  else
    pass "${what} is admitted${4:+ (${4})}: ${out}"
  fi
}

run_banner "drill check-images"
banner "drill check-images" "server-side dry runs to ${ns}"
check "an unsigned public image by digest" "${unsigned}" allowlist "" ""
check "Kyverno's own image (signed by another identity) by digest" "${kyverno}" allowlist "" "the identity rule is not reached"
if [[ -n "${sigdigest}" ]]; then
  check "a digest of the template's path signed by a main-branch build" "${tmpl}@${sigdigest}" signature "" ""
else
  info "– skipped: a digest inside the template's path that the signature rule refuses; none is set; it needs a digest in that path without a release signature (a main-branch build qualifies), and publishing one to the owner's registry needs their approval"
fi
check "the template's backend by tag" "${tmpl}:latest" pinned "mutateDigest pinned it" ""
check "the template's backend by digest" "${backend}" admitted "" ""
if dry; then summary "dry run: nothing sent"; else summary; fi
