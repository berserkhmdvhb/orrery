#!/usr/bin/env bash
# tofu.sh ROOT TOFU-ARGS...: init with the state outside the repo, then run the command.
# Usage: scripts/tofu.sh ROOT TOFU-ARGS...      ROOT is machines, talos or ovh
# Environment: ORRERY_OVH_OPENSTACK_ENV_FILE, ORRERY_OVH_ENV_FILE, ORRERY_OVH_SECURITY_GROUP_ENABLED, ORRERY_PINS_DIR
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 124 a wait ran out, 127 a tool is missing
# stdout: data: output, show -json
set -Eeuo pipefail
umask 077
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
use_lib ovh-env
data_script # stdout can be `output -raw`, and the callers print their own banner
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() {
  cat <<'EOS'
tofu.sh: run OpenTofu in the machines/, talos/ or ovh/ root with its state outside the repository.

Usage: scripts/tofu.sh ROOT TOFU-ARGS...      ROOT is machines, talos or ovh
       scripts/tofu.sh ROOT apply|destroy [-var ...]     plan, summary, confirm, apply that plan (below)
       scripts/tofu.sh ROOT apply PLAN-FILE              apply a saved plan as it is
       scripts/tofu.sh ROOT verify [--strict] [PLAN-ARGS...]  a second plan after an apply: no change is the proof (below)
       scripts/tofu.sh -h

It runs `tofu init` first (the init output goes to stderr, so `output -raw` can be redirected into a file), then
`tofu -chdir=ROOT TOFU-ARGS`. The state passphrase goes in the environment only (never argv, never echoed); it is read from
~/.config/orrery/state-passphrase, which must exist with mode 600. The state is ~/.local/state/orrery/<env>/ROOT.tfstate
(<env> is local or ovh). It runs
through the libvirt group, because the libvirt provider needs the socket (the ovh root does not). The ovh root also reads the
credentials file (the OS_* keys; TF_VAR_region is OS_REGION_NAME) and the owner file (OWNER_CIDRS, as TF_VAR_owner_cidrs): as data,
and a failure names the key or the line, never a value. On ovh the output of init, validate, plan, apply and destroy is masked
(docs/operations/scripts.md, Redaction); output, show and anything with -json keep stdout as it is.

apply and destroy run from a saved plan, and tofu never asks its own question (there is no -auto-approve either). Without a plan file as the last
argument: `tofu plan [-destroy] ARGS... -out=<private dir>/plan`, one line per change (+ create, ~ update, - destroy, -/+ replace, then the address; > move, < import, ! forget
for a moved, imported or forgotten resource, a move or import beside an update joins its line; never a value) and a count, then orrery's own confirm ("apply these N changes to ROOT (ENV)?": ORRERY_YES=1 answers; with no terminal and no
ORRERY_YES it is exit 2), then `tofu apply <dir>/plan` (the -var arguments went to the plan only). A plan with no change prints so and stops, with no
prompt. If the state changed between the plan and the apply: `✗ the state changed since the plan; run the target again`, exit 1. The directory is
removed at exit. After the apply the same plan runs again with the same arguments (the verify step), and it must show no changes. With a plan file as the last argument (machines.sh, ovh-firewall.sh, certs.sh made it and asked), it is applied as it is, and its caller runs `verify` with the arguments it planned with.
verify: `tofu plan -input=false -no-color PLAN-ARGS... -out=<private dir>/verify`. No change: `✓ a second plan shows no changes`. Changes on machines or ovh: `✗ applied, but a second plan still shows changes (ROOT)`, one line per
address, exit 1. On talos the same text is a ⚠ with exit 0, until the timed rebuild proves its second plan clean; `verify --strict` (first argument after verify, never sent to tofu; certs.sh rotate uses it) makes it a ✗ with exit 1 on any root. A plan that fails: `✗ the second plan failed (ROOT)`, exit 1. DRY_RUN=1 skips it.

Environment:
  ORRERY_ENV         local (default) or ovh: the state directory (and, for talos, TF_VAR_env)
  TF_VAR_image_file  the Talos image (machines apply; destroy takes a placeholder)
  ORRERY_OVH_OPENSTACK_ENV_FILE  the OVHcloud credentials file (default ~/.config/orrery/ovh-openstack.env), the ovh root only
  ORRERY_OVH_ENV_FILE     the owner file with OWNER_CIDRS (default ~/.config/orrery/ovh.env), the ovh root only
  ORRERY_OVH_SECURITY_GROUP_ENABLED  1 (default) or 0, the ovh root only: TF_VAR_security_group_enabled true or false. 0 makes no orrery-private group; the ports get the project's default group. Anything else is exit 2
  TF_VAR_image_id    the Glance image (the ovh root; machines.sh gets it from scripts/ovh-image.sh)
  ORRERY_PINS_DIR    the directory of the Talos and Kubernetes pins (make up UPGRADE_START=1); tofu gets it as TF_VAR_pins_dir
Examples:
  scripts/tofu.sh machines plan
  ORRERY_YES=1 scripts/tofu.sh talos apply
  scripts/tofu.sh talos output -raw kubeconfig > ~/.local/state/orrery/<env>/kubeconfig
EOS
  help_common
}
# Only a leading option is read here: everything after ROOT belongs to tofu.
parse_args "$@"
set -- "${args[@]}"
[ $# -ge 2 ] || usage_error "ROOT and TOFU-ARGS are required"
root=$1
shift
case ${root} in machines | talos | ovh) ;; *) die "root must be machines, talos or ovh, got: ${root}" 2 ;; esac
# A root belongs to one environment (the machines of local would land in the ovh state directory): talos serves both.
case "${root}:${ORRERY_ENV}" in machines:local | talos:* | ovh:ovh) ;; *) {
  fail_usage "root ${root} does not belong to ORRERY_ENV=${ORRERY_ENV} (machines: local, ovh: ovh, talos: either)" "$([[ "${root}" == ovh ]] && echo ovh || echo local)"
} ;; esac
[[ -d "${here}/../${root}" ]] || {
  fail "the root directory ${here}/../${root} does not exist"
  summary
}

# verify under DRY_RUN plans nothing: it ends before the first tofu call.
if [[ "$1" == verify ]] && dry; then
  quiet=0
  info "verify skipped (DRY_RUN)"
  exit 0
fi

# An installed tofu on PATH wins; otherwise the pinned one from `make tools`.
command -v tofu >/dev/null || PATH=${here}/../.tools/bin:${PATH}
need_cmd tofu

# The ovh root: the credentials and the owner's addresses, read at script level (a failure exits this shell), never printed.
if [[ "${root}" == ovh ]]; then
  ovh_env::load "$(orrery_ovh_openstack_env_file)"
  ovh_env::load_owner_cidrs "$(orrery_ovh_owner_file)"
  ovh_env::load_security_group
  # shellcheck disable=SC2154 # OS_REGION_NAME comes from ovh_env::load
  export TF_VAR_region="${OS_REGION_NAME}"
fi

pass_file=${HOME}/.config/orrery/state-passphrase
need_secret_file "${pass_file}" "create it as the README says"
TF_VAR_state_passphrase=$(<"${pass_file}")
export TF_VAR_state_passphrase
[[ -z "${ORRERY_PINS_DIR:-}" ]] || export TF_VAR_pins_dir="${ORRERY_PINS_DIR}"

state_dir=$(orrery_state_dir)
TF_VAR_hosts_file="../$(orrery_hosts_file)"
export TF_VAR_env="${ORRERY_ENV}" TF_VAR_hosts_file # relative to the talos root: the local value is the variable default
# The nodes file of the environment, for every root (relative to it). The talos root is shared, and its default is local's
# nodes.json: without this, talos under ovh keyed the ovh hosts by the local names ("Invalid index"). make up NODES_FILE=<file>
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
# Each environment but local keeps its own OpenTofu data directory, inside its state directory. The talos root is shared, and
# one .terraform/ holds one backend path: initializing it for a second path stops with "Backend configuration changed". Never
# -reconfigure instead: it would follow any wrong path into an empty state (for talos, new cluster secrets). Local, while its state is
# still at the root of ~/.local/state/orrery (before make state-move), keeps the root's own .terraform/, whose backend path is that one.
if [[ "${ORRERY_ENV:-local}" != local || "${_STATE_LEGACY}" != 1 ]]; then
  export TF_DATA_DIR="${state_dir}/tf-data/${root}"
  mkdir -p "${TF_DATA_DIR}"
  chmod 700 "${state_dir}/tf-data"
fi

tofu=$(command -v tofu)
# The libvirt provider needs the socket; the openstack one does not.
if [[ "${root}" == ovh ]]; then tf=("${tofu}"); else tf=(with_libvirt_group "${tofu}"); fi
# The ovh root's plans and errors carry the owner's addresses, the project and URLs: its init and the commands people read run through
# redaction::run (lib/redaction.sh). Data keeps stdout byte for byte (output, show, state, anything with -json) and only stderr is masked.
# The local roots run as they did.
_run_tf() { # STDOUT-FILTERED CMD...: 1 masks stdout too, 0 only stderr (local: nothing is masked)
  local stdout_filtered="$1" only=()
  shift
  [[ "${stdout_filtered}" == 1 ]] || only=(--stderr-only)
  if [[ "${root}" == ovh ]]; then
    local rc=0
    redaction::run ${only[@]+"${only[@]}"} "$@" || rc=$?
    [[ "${rc}" == 0 ]] || die "tofu failed (exit ${rc})" "${rc}"
  else
    "$@"
  fi
}
# tf_retry SECONDS TOFU-ARGS...: the tofu command line (an external command: tofu, or sg for the libvirt group), retried by `retry`. It is
# what _run_tf runs for the idempotent reads, so each try's output goes through the same masking and the apply never comes here.
tf_retry() {
  local secs="$1"
  shift
  if [[ "${root}" == ovh || " $(id -nG) " == *" libvirt "* ]]; then
    retry --timeout "${secs}" -- run_read "${tofu}" "$@"
  else
    retry --timeout "${secs}" -- run_read sg libvirt -c "$(printf '%q ' "${tofu}" "$@")"
  fi
}
[[ "${root}" != ovh ]] || _redaction::api_load
_run_tf 1 tf_retry 300 -chdir="${here}/../${root}" init -input=false \
  -backend-config="path=${state_dir}/${root}.tfstate" >&2
text=0
case "$1" in init | validate | plan | apply | destroy) [[ " $* " == *" -json "* ]] || text=1 ;; esac

# plan_changes NAME DIR FAIL-TEXT PLAN-ARGS...: `tofu plan PLAN-ARGS -out=DIR/NAME`, then show -json, then DIR/changes: one line per change, the sign, the action,
# the address, never a value. Shared by apply_flow (NAME plan) and verify_step (NAME verify). The plan's own text carries values: it is read only
# when the plan failed, and then through the redaction (FAIL-TEXT is the message that follows it; its %s is the exit status).
plan_changes() {
  local name="$1" dir="$2" failtext="$3" rc=0 msg
  shift 3
  need_cmd jq
  tf_retry 900 -chdir="${here}/../${root}" plan "$@" "-out=${dir}/${name}" >"${dir}/${name}.out" 2>&1 || rc=$?
  if [[ "${rc}" != 0 ]]; then
    redaction::stream <"${dir}/${name}.out" >&2
    # shellcheck disable=SC2059 # FAIL-TEXT is the format: its %s, if any, is the exit status
    printf -v msg "${failtext}" "${rc}"
    die "${msg}" "${rc}"
  fi
  # the retry warnings of a plan that worked in the end (only lines of exactly retry's shape; the rest of the plan's text stays unread)
  grep -E "^${_ME}: ${G_WARN} [^ ]+ failed \(exit [0-9]+\), attempt [0-9]+ of [0-9]+ in [0-9]+s\$" "${dir}/${name}.out" >&2 || true
  _run_tf 0 tf_retry 120 -chdir="${here}/../${root}" show -json "${dir}/${name}" >"${dir}/${name}.json" || die "could not read the plan (tofu show -json)"
  # An output change is named by its output.
  jq -r --arg arrow "${G_ARROW}" '
    def sign: if . == ["create"] then "+ create" elif . == ["update"] then "~ update" elif . == ["delete"] then "- destroy"
      elif . == ["delete", "create"] or . == ["create", "delete"] then "-/+ replace" elif . == ["forget"] then "! forget" else "? " + join(",") end;
    def idle: . == ["no-op"] or . == ["read"];
    ((.resource_changes // [])[]
      | . as $c
      | (($c.previous_address // $c.change.previous_address) as $p | if $p != null and $p != $c.address then $p else null end) as $moved
      | ($c.change.importing != null) as $imp
      | select(($c.change.actions | idle | not) or $moved != null or $imp)
      | if ($c.change.actions | idle) then
          (if $imp then "< import\t\($c.address)" else "> move\t\($moved) \($arrow) \($c.address)" end)
        else "\($c.change.actions | sign)\t\($c.address)" + (if $moved != null then " (moved from \($moved))" else "" end) + (if $imp then " (imported)" else "" end) end),
    ((.output_changes // {}) | to_entries[] | select(.value.actions != ["no-op"]) | "\(.value.actions | sign)\toutput.\(.key)")' "${dir}/${name}.json" >"${dir}/changes" ||
    die "could not read the plan (tofu show -json)"
}

# verify_step [--strict] PLAN-ARGS...: a second plan with the same arguments as the first, read back after an apply. No change is the proof; a change on machines
# or ovh is ✗ (exit 1), on talos ⚠ (exit 0; --strict makes it ✗ too) until the timed rebuild proves the talos root's second plan clean (R7-5).
verify_step() {
  local vdir text strict=0
  [[ "${1:-}" != --strict ]] || {
    strict=1
    shift
  }
  quiet=0 # data_script silenced the ✓ and info lines, and this flow talks to the person
  if dry; then
    info "verify skipped (DRY_RUN)"
    return 0
  fi
  orrery_tmpdir vdir
  plan_changes verify "${vdir}" "${G_FAIL} the second plan failed (${root})" "$@"
  if [[ ! -s "${vdir}/changes" ]]; then
    pass "a second plan shows no changes (${root})"
    return 0
  fi
  text="applied, but a second plan still shows changes (${root})"
  if [[ "${root}" == talos && "${strict}" == 0 ]]; then
    alert "${text}; talos reports this until the timed rebuild proves its second plan clean"
  else
    fail "${text}"
  fi
  sed 's/\t/  /; s/^/  /' "${vdir}/changes" | redaction::stream >&2
  [[ "${root}" == talos && "${strict}" == 0 ]] || exit 1
}

# apply_flow ACTION ARGS...: the saved-plan flow of apply and destroy (see usage). ARGS (the -var options) reach the plan, never the apply.
apply_flow() {
  local action="$1" dir plan_args=(-input=false -no-color) n_create n_update n_destroy n_replace n_move n_import n_forget n_other extra n_total rc=0
  shift
  quiet=0 # data_script silenced the ✓ and info lines, and this flow talks to the person (stdout stays data)
  [[ "${action}" != destroy ]] || plan_args+=(-destroy)
  orrery_tmpdir dir
  plan_changes plan "${dir}" "tofu plan failed (exit %s); nothing was applied" "${plan_args[@]}" "$@"
  n_total=$(wc -l <"${dir}/changes")
  if [[ "${n_total}" == 0 ]]; then
    ok "No changes: the infrastructure of ${root} already matches the configuration"
    return 0
  fi
  n_create=$(grep -c '^+ ' "${dir}/changes" || true)
  n_update=$(grep -c '^~ ' "${dir}/changes" || true)
  n_destroy=$(grep -c '^- ' "${dir}/changes" || true)
  n_replace=$(grep -c '^-/+ ' "${dir}/changes" || true)
  n_move=$(grep -c '^> ' "${dir}/changes" || true)
  n_import=$(grep -c '^< ' "${dir}/changes" || true)
  n_forget=$(grep -c '^! ' "${dir}/changes" || true)
  n_other=$((n_total - n_create - n_update - n_destroy - n_replace - n_move - n_import - n_forget))
  extra=''
  [[ "${n_move}" == 0 ]] || extra+=", ${n_move} to move"
  [[ "${n_import}" == 0 ]] || extra+=", ${n_import} to import"
  [[ "${n_forget}" == 0 ]] || extra+=", ${n_forget} to forget"
  [[ "${n_other}" == 0 ]] || extra+=", ${n_other} other"
  { sed 's/\t/  /' "${dir}/changes" && printf '%s changes: %s to create, %s to update, %s to destroy, %s to replace%s\n' "${n_total}" "${n_create}" "${n_update}" "${n_destroy}" "${n_replace}" "${extra}"; } |
    redaction::stream >&2
  confirm "apply these ${n_total} changes to ${root} ($(orrery_env_label))?"
  # The output goes to the terminal and to a file: a stale plan is the one failure that has its own message.
  { _run_tf 1 run "${tf[@]}" -chdir="${here}/../${root}" apply "${dir}/plan" 2>&1 | tee "${dir}/apply.out"; } || rc=$?
  if [[ "${rc}" != 0 ]]; then
    ! grep -q 'Saved plan is stale' "${dir}/apply.out" || die "${G_FAIL} the state changed since the plan; run the target again"
    die "tofu apply failed (exit ${rc})" "${rc}"
  fi
  verify_step "${plan_args[@]}" "$@"
}
if [[ "$1" == verify ]]; then
  shift
  if [[ "${1:-}" == --strict ]]; then
    shift
    verify_step --strict -input=false -no-color "$@"
  else
    verify_step -input=false -no-color "$@"
  fi
elif [[ "$1" == apply || "$1" == destroy ]] && ! { [[ $# -gt 1 ]] && [[ -f "${!#}" ]]; }; then
  apply_flow "$@"
else
  # init, plan, show and output only read (or write a plan file): they are retried, with a timeout each; the rest runs as it is.
  case "$1" in
    init) secs=300 ;;
    plan) secs=900 ;;
    show | output) secs=120 ;;
    *) secs="" ;;
  esac
  if [[ -n "${secs}" ]]; then
    _run_tf "${text}" tf_retry "${secs}" -chdir="${here}/../${root}" "$@"
  else
    quiet=0 # data_script silenced the ▶ line, and this is a command that changes or checks something
    _run_tf "${text}" run "${tf[@]}" -chdir="${here}/../${root}" "$@"
  fi
fi
