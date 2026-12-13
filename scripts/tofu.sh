#!/usr/bin/env bash
# tofu.sh ROOT TOFU-ARGS...: init with the state outside the repo, then run the command.
set -Eeuo pipefail
umask 077
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# shellcheck source=lib/ovh-env.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/ovh-env.sh"
data_script # stdout can be `output -raw`, and the callers print their own banner
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() {
  cat <<'EOS'
tofu.sh: run OpenTofu in the machines/, talos/ or ovh/ root with its state outside the repository.

Usage: scripts/tofu.sh ROOT TOFU-ARGS...      ROOT is machines, talos or ovh
       scripts/tofu.sh -h

It runs `tofu init` first (the init output goes to stderr, so `output -raw` can be redirected into a file), then
`tofu -chdir=ROOT TOFU-ARGS`. The state passphrase goes in the environment only (never argv, never echoed); it is read from
~/.config/orrery/state-passphrase, which must exist with mode 600. The state is ~/.local/state/orrery/ROOT.tfstate
(~/.local/state/orrery/ovh/ROOT.tfstate with ORRERY_ENV=ovh). It runs
through the libvirt group, because the libvirt provider needs the socket (the ovh root does not). The ovh root also reads the
credentials file (the OS_* keys; TF_VAR_region is OS_REGION_NAME) and the owner file (OWNER_CIDRS, as TF_VAR_owner_cidrs): as data,
and a failure names the key or the line, never a value. On ovh the output of init, validate, plan, apply and destroy is masked
(docs/operations/scripts.md, Redaction); output, show and anything with -json keep stdout as it is. apply and destroy ask tofu's own confirmation:
there is no -auto-approve here.

Environment:
  ORRERY_ENV         laptop (default) or ovh: the state directory (and, for talos, TF_VAR_env)
  TF_VAR_image_path  the Talos image (machines apply; destroy takes a placeholder)
  ORRERY_OVH_OPENSTACK_ENV  the OVHcloud credentials file (default ~/.config/orrery/ovh-openstack.env), the ovh root only
  ORRERY_OVH_ENV     the owner file with OWNER_CIDRS (default ~/.config/orrery/ovh.env), the ovh root only
  OVH_SECURITY_GROUP on (default) or off, the ovh root only: TF_VAR_private_security_group true or false. Off makes no orrery-private group; the ports get the project's default group. Anything else is exit 2
  TF_VAR_image_id    the Glance image (the ovh root; machines.sh gets it from scripts/ovh-image.sh)
  ORRERY_PINS_DIR    the directory of the Talos and Kubernetes pins (make up UPGRADE_START=1); tofu gets it as TF_VAR_pins_dir
Examples:
  scripts/tofu.sh machines plan
  scripts/tofu.sh talos output -raw kubeconfig > ~/.local/state/orrery/kubeconfig   (ORRERY_ENV=ovh: ~/.local/state/orrery/ovh/kubeconfig)
EOS
  help_common
}
# Only a leading option is read here: everything after ROOT belongs to tofu.
parse_args "$@"
set -- "${ARGS[@]}"
[ $# -ge 2 ] || usage_error "ROOT and TOFU-ARGS are required"
root=$1
shift
case ${root} in machines | talos | ovh) ;; *) die "root must be machines, talos or ovh, got: ${root}" ;; esac
# A root belongs to one environment (the machines of the laptop would land in the ovh state directory): talos serves both.
case "${root}:${ORRERY_ENV}" in machines:laptop | talos:* | ovh:ovh) ;; *) {
  fail "root ${root} does not belong to ORRERY_ENV=${ORRERY_ENV} (machines: laptop, ovh: ovh, talos: either)"
  summary
} ;; esac
[[ -d "${here}/../${root}" ]] || {
  fail "the root directory ${here}/../${root} does not exist"
  summary
}

# An installed tofu on PATH wins; otherwise the pinned one from `make tools`.
command -v tofu >/dev/null || PATH=${here}/../.tools/bin:${PATH}
need_cmd tofu

# The ovh root: the credentials and the owner's addresses, read at script level (a failure exits this shell), never printed.
if [[ "${root}" == ovh ]]; then
  ovh_env_load "$(orrery_ovh_openstack_env_file)"
  ovh_owner_cidrs_load "$(orrery_ovh_owner_file)"
  ovh_security_group_load
  # shellcheck disable=SC2154 # OS_REGION_NAME comes from ovh_env_load
  export TF_VAR_region="${OS_REGION_NAME}"
fi

pass_file=${HOME}/.config/orrery/state-passphrase
need_secret_file "${pass_file}" "create it as the README says"
TF_VAR_state_passphrase=$(<"${pass_file}")
export TF_VAR_state_passphrase
[[ -z "${ORRERY_PINS_DIR:-}" ]] || export TF_VAR_pins_dir="${ORRERY_PINS_DIR}"

state_dir=$(orrery_state_dir)
TF_VAR_hosts_file="../$(orrery_hosts_file)"
export TF_VAR_env="${ORRERY_ENV}" TF_VAR_hosts_file # relative to the talos root: the laptop value is the variable default
# The nodes file of the environment, for every root (relative to it). The talos root is shared, and its default is the laptop's
# nodes.json: without this, talos under ovh keyed the ovh hosts by the laptop names ("Invalid index"). make up NODES=<file>
# still wins: NODES_VAR passes -var nodes_file, which OpenTofu ranks above TF_VAR_.
TF_VAR_nodes_file="../$(orrery_nodes_file)"
export TF_VAR_nodes_file
# talos under ovh: the file machines.sh up wrote (the API address, the Talos listener ports, the private MACs).
if [[ "${root}:${ORRERY_ENV}" == talos:ovh ]]; then
  TF_VAR_endpoints_file="$(orrery_endpoints_file)"
  export TF_VAR_endpoints_file
fi
mkdir -p "${state_dir}"
chmod 700 "${state_dir}"
# Each environment but the laptop keeps its own OpenTofu data directory, inside its state directory. The talos root is shared, and
# one .terraform/ holds one backend path: initializing it for a second path stops with "Backend configuration changed". Never
# -reconfigure instead: it would follow any wrong path into an empty state (for talos, new cluster secrets). The laptop keeps the
# root's own .terraform/, unchanged.
if [[ "${ORRERY_ENV:-laptop}" != laptop ]]; then
  export TF_DATA_DIR="${state_dir}/tf-data/${root}"
  mkdir -p "${TF_DATA_DIR}"
  chmod 700 "${state_dir}/tf-data"
fi

tofu=$(command -v tofu)
# The libvirt provider needs the socket; the openstack one does not.
if [[ "${root}" == ovh ]]; then tf=("${tofu}"); else tf=(with_libvirt_group "${tofu}"); fi
# The ovh root's plans and errors carry the owner's addresses, the project and URLs: its init and the commands people read run through
# run_redacted (lib/redaction.sh). Data keeps stdout byte for byte (output, show, state, anything with -json) and only stderr is masked.
# The laptop roots run as they did.
_run_tf() { # STDOUT-FILTERED CMD...: 1 masks stdout too (the laptop: nothing is masked)
  # shellcheck disable=SC2034 # read by run_redacted
  local REDACT_STDOUT="$1"
  shift
  if [[ "${root}" == ovh ]]; then
    local rc=0
    run_redacted "$@" || rc=$?
    [[ "${rc}" == 0 ]] || die "tofu failed (exit ${rc})" "${rc}"
  else
    "$@"
  fi
}
[[ "${root}" != ovh ]] || _redact_api_load
_run_tf 1 "${tf[@]}" -chdir="${here}/../${root}" init -input=false \
  -backend-config="path=${state_dir}/${root}.tfstate" >&2
text=0
case "$1" in init | validate | plan | apply | destroy) [[ " $* " == *" -json "* ]] || text=1 ;; esac
# An apply or destroy in flight: its state and the saved plan it applies outlive any cleanup (the library's exit path honours cleanup_keep).
case "$1" in apply | destroy) cleanup_keep "${state_dir}/${root}.tfstate" && { [[ ! -f "${!#}" ]] || cleanup_keep "${!#}"; } ;; esac
_run_tf "${text}" "${tf[@]}" -chdir="${here}/../${root}" "$@"
