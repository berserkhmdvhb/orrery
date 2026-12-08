#!/usr/bin/env bash
# tofu.sh ROOT TOFU-ARGS...: init with the state outside the repo, then run the command.
set -Eeuo pipefail
umask 077
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
data_script # stdout can be `output -raw`, and the callers print their own banner
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() {
  cat <<'EOS'
tofu.sh: run OpenTofu in the machines/ or talos/ root with its state outside the repository.

Usage: scripts/tofu.sh ROOT TOFU-ARGS...      ROOT is machines or talos
       scripts/tofu.sh -h

It runs `tofu init` first (the init output goes to stderr, so `output -raw` can be redirected into a file), then
`tofu -chdir=ROOT TOFU-ARGS`. The state passphrase goes in the environment only (never argv, never echoed); it is read from
~/.config/orrery/state-passphrase, which must exist with mode 600. The state is ~/.local/state/orrery/ROOT.tfstate. It runs
through the libvirt group, because the libvirt provider needs the socket. apply and destroy ask tofu's own confirmation:
there is no -auto-approve here.

Environment:
  TF_VAR_image_path  the Talos image (machines apply; destroy takes a placeholder)
  ORRERY_PINS_DIR    the directory of the Talos and Kubernetes pins (make up UPGRADE_START=1); tofu gets it as TF_VAR_pins_dir
Examples:
  scripts/tofu.sh machines plan
  scripts/tofu.sh talos output -raw kubeconfig > ~/.local/state/orrery/kubeconfig
EOS
  help_common
}
# Only a leading option is read here: everything after ROOT belongs to tofu.
parse_args "$@"
set -- "${ARGS[@]}"
[ $# -ge 2 ] || usage_error "ROOT and TOFU-ARGS are required"
root=$1
shift
case ${root} in machines | talos) ;; *) die "root must be machines or talos, got: ${root}" ;; esac

# An installed tofu on PATH wins; otherwise the pinned one from `make tools`.
command -v tofu >/dev/null || PATH=${here}/../.tools/bin:${PATH}
need_cmd tofu

pass_file=${HOME}/.config/orrery/state-passphrase
need_file "${pass_file}" 600 "create it as the README says"
TF_VAR_state_passphrase=$(<"${pass_file}")
export TF_VAR_state_passphrase
[[ -z "${ORRERY_PINS_DIR:-}" ]] || export TF_VAR_pins_dir="${ORRERY_PINS_DIR}"

state_dir=${HOME}/.local/state/orrery
mkdir -p "${state_dir}"
chmod 700 "${state_dir}"

tofu=$(command -v tofu)
with_libvirt_group "${tofu}" -chdir="${here}/../${root}" init -input=false \
  -backend-config="path=${state_dir}/${root}.tfstate" >&2
with_libvirt_group "${tofu}" -chdir="${here}/../${root}" "$@"
