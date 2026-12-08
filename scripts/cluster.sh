#!/usr/bin/env bash
# The Talos cluster: tofu apply and the two client files (up); tofu destroy and removing them (down).
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() {
  cat <<'EOS'
cluster.sh: the Talos cluster on the machines (a lab script: it needs libvirt and refuses to run in CI).

Usage: scripts/cluster.sh [-q] up | down
       scripts/cluster.sh -h

Subcommands:
  up     `tofu apply` of talos/ (tofu asks its own confirmation), then write ~/.local/state/orrery/talosconfig and kubeconfig
         through a file, mode 600, never to the terminal
  down   ask to confirm, then `tofu destroy` of talos/ and remove those two files

DRY_RUN=1 prints the commands (the ▶ lines) and runs none of them; no file is written. `down` asks you to type yes
(ORRERY_YES=1 answers for an unattended run).

Environment:
  ORRERY_YES=1  answer the confirmation of `down`
Examples:
  make cluster-up
  ORRERY_YES=1 make cluster-down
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

state_dir="${HOME}/.local/state/orrery"
if [[ "${sub}" == up ]]; then
  banner "cluster up" "tofu apply of the Talos cluster, then the client files"
  step "tofu apply (talos)"
  run "${here}/tofu.sh" talos apply
  step "writing the client files (mode 600)"
  for f in talosconfig kubeconfig; do
    if dry; then
      run "${here}/tofu.sh" talos output -raw "${f}"
    else
      (umask 077 && run "${here}/tofu.sh" talos output -raw "${f}" >"${state_dir}/${f}")
    fi
  done
  run chmod 600 "${state_dir}/talosconfig" "${state_dir}/kubeconfig"
  ok "wrote ${state_dir}/talosconfig and ${state_dir}/kubeconfig (mode 600)"
  summary "the cluster is up"
else
  banner "cluster down" "tofu destroy of the Talos cluster state"
  confirm "This destroys the Talos cluster state and removes talosconfig and kubeconfig; the VMs stay."
  run "${here}/tofu.sh" talos destroy
  run rm -f "${state_dir}/talosconfig" "${state_dir}/kubeconfig"
  summary "the cluster state is destroyed"
fi
