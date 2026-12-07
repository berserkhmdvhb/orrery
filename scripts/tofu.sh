#!/bin/bash
# tofu.sh ROOT TOFU-ARGS...: init with the state outside the repo, then run the command.
# The state passphrase goes in the environment only (never argv, never echoed).
# The init output goes to stderr, so `output -raw` can be redirected into a file.
# Runs through the libvirt group, because the libvirt provider needs the socket.
set -euo pipefail
umask 077
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
source "$here/lib.sh"

die() { printf 'tofu.sh: %s\n' "$*" >&2; exit 1; }

[ $# -ge 2 ] || die "usage: tofu.sh ROOT TOFU-ARGS..."
root=$1
shift
case $root in machines | talos) ;; *) die "root must be machines or talos, got: $root" ;; esac

# An installed tofu on PATH wins; otherwise the pinned one from `make tools`.
command -v tofu > /dev/null || PATH=$here/../.tools/bin:$PATH
command -v tofu > /dev/null || die "tofu not found; run make tools"

pass_file=$HOME/.config/orrery/state-passphrase
[ -f "$pass_file" ] || die "$pass_file is missing; create it as the README says"
[ "$(stat -c %a "$pass_file")" = 600 ] || die "$pass_file must have mode 600"
TF_VAR_state_passphrase=$(< "$pass_file")
export TF_VAR_state_passphrase

state_dir=$HOME/.local/state/orrery
mkdir -p "$state_dir"
chmod 700 "$state_dir"

tofu=$(command -v tofu)
with_libvirt_group "$tofu" -chdir="$here/../$root" init -input=false \
  -backend-config="path=$state_dir/$root.tfstate" >&2
with_libvirt_group "$tofu" -chdir="$here/../$root" "$@"
