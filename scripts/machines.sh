#!/usr/bin/env bash
# The libvirt machines: preflight, the image, then tofu apply (up); tofu destroy (down).
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() {
  cat <<'EOS'
machines.sh: the libvirt machines of the lab (a lab script: it needs libvirt and refuses to run in CI).

Usage: scripts/machines.sh [-q] up | down
       scripts/machines.sh -h

Subcommands:
  up     the preflight, then the Talos image (cached, pinned by sha256), then `tofu apply` of machines/ (tofu asks its own
         confirmation: there is no -auto-approve)
  down   ask to confirm, then `tofu destroy` of machines/ (image_path is only read when creating the base volume, so destroy
         gets a placeholder and downloads nothing)

DRY_RUN=1 prints the commands (the ▶ lines) and runs none of them. `down` asks you to type yes (ORRERY_YES=1 answers).

Environment:
  ORRERY_YES=1       answer the confirmation of `down`
  ORRERY_NODES       the nodes file (make up NODES=<file>; default nodes.json): tofu gets -var nodes_file=<file>
  ORRERY_PREFLIGHT   the preflight script (tests; default scripts/preflight.sh)
  ORRERY_IMAGE       the image script (tests; default scripts/image.sh)
Examples:
  make machines-up
  ORRERY_YES=1 make machines-down
EOS
  help_common
}
parse_args "$@"
set -- "${ARGS[@]}"
sub="${1:-}"
[[ $# -le 1 ]] || usage_error "one subcommand expected, got: $*"
case "${sub}" in
  up | down) ;;
  '') usage_error "a subcommand is required" ;;
  *) usage_error "unknown subcommand: ${sub}" ;;
esac
require_lab

if [[ "${sub}" == up ]]; then
  banner "machines up" "preflight, image, tofu apply"
  step "preflight"
  run "${ORRERY_PREFLIGHT:-${here}/preflight.sh}"
  step "image"
  img="$(run "${ORRERY_IMAGE:-${here}/image.sh}")"
  : "${img:=<image path>}"
  step "tofu apply (machines)"
  export TF_VAR_image_path="${img}"
  run "${here}/tofu.sh" machines apply "${NODES_VAR[@]}"
  summary "the machines are up"
else
  banner "machines down" "tofu destroy of the libvirt machines"
  confirm "This destroys the libvirt machines: the VMs, their disks (the Longhorn data disks included), the network and the pool."
  export TF_VAR_image_path=/nonexistent/destroy-placeholder.qcow2
  run "${here}/tofu.sh" machines destroy "${NODES_VAR[@]}"
  summary "the machines are destroyed"
fi
