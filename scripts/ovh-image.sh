#!/usr/bin/env bash
# The Talos OpenStack image for OVHcloud: the factory's openstack-amd64.raw.xz, pinned by sha256, uploaded once to Glance.
# Usage: scripts/ovh-image.sh
# Environment: ORRERY_OVH_OPENSTACK_ENV_FILE, ORRERY_IMAGE_DIR, ORRERY_CACHE_DIR
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 124 a wait ran out, 127 a tool is missing
# stdout: data
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
use_lib ovh-env

usage() {
  cat <<'EOS'
ovh-image.sh: make the Talos image for OVHcloud: the Image Factory's openstack-amd64.raw.xz for this repo's schematic and Talos
version, pinned by sha256, decompressed and uploaded as a private raw image.

Usage: scripts/ovh-image.sh
       scripts/ovh-image.sh -h

stdout: the image name and ID, on one line (name, a space, ID). Progress goes to stderr. The image is named
orrery-talos-<version>-<first 12 of the schematic ID> and carries the properties orrery=lab, talos=<version> and
schematic=<first 12>, plus hw_qemu_guest_agent=yes (read back after every run: ✗ and exit 1 unless it is yes;
an existing image without it gets it set). An active private image with those three properties is reused: then nothing is downloaded or uploaded.
The download is checked against image/openstack.sha256 (written on the first run, as image.sh does); a mismatch is refused.
The decompressed raw disk (about 4 GiB) is deleted after the upload. Nothing here prints a credential.

Environment:
  ORRERY_OVH_OPENSTACK_ENV_FILE  the credentials file, mode 600 (default: ~/.config/orrery/ovh-openstack.env)
  ORRERY_IMAGE_DIR          the image/ directory (default: <repo>/image)
  ORRERY_CACHE_DIR          where downloads are cached (default: ${XDG_CACHE_HOME:-~/.cache}/orrery)
Examples:
  ORRERY_ENV=ovh make ovh-image
  scripts/ovh-image.sh
EOS
  help_common
}
# standard S36: uploads a guest image to OVH; the host's architecture does not matter
parse_args "$@"
need_cmd curl sha256sum xz openstack jq

dir=${ORRERY_IMAGE_DIR:-${REPO_ROOT}/image}
cache=${ORRERY_CACHE_DIR:-${XDG_CACHE_HOME:-${HOME}/.cache}/orrery}
base=https://factory.talos.dev
curl_flags=(--fail --silent --show-error --proto '=https' --proto-redir '=https')

run_banner "ovh-image"
banner "ovh-image" "Talos image for OVHcloud"
ovh_env::load "$(orrery_ovh_openstack_env_file)"

version=$(tr -d '[:space:]' <"${dir}/talos-version")
id=$(tr -d '[:space:]' <"${dir}/schematic.id")
[[ "${id}" =~ ^[0-9a-f]{64}$ ]] || die "image/schematic.id is not a schematic ID; run make image-fetch first"
short=${id:0:12}
name="orrery-talos-${version}-${short}"
props=(--property orrery=lab --property "talos=${version}" --property "schematic=${short}")
# The schematic has the qemu-guest-agent extension, which waits for /dev/virtio-ports/org.qemu.guest_agent.0. Nova adds that channel only
# when the Glance image has hw_qemu_guest_agent=yes; without it the boot sequence times out after about 70 minutes and Talos reboots.
agent=hw_qemu_guest_agent=yes
# agent_prop ID: the image's hw_qemu_guest_agent, read back; "" when absent or unparseable. properties is an object (new clients) or one
# string like "a='b', hw_qemu_guest_agent='yes'" (old ones): only the exact key=value counts, so nothing unclear reads as yes.
agent_prop() {
  retry --discard-stderr --timeout 60 -- run_read openstack image show "$1" -f json -c properties | jq -r '
    .properties as $p
    | if ($p | type) == "object" then ($p.hw_qemu_guest_agent // "" | tostring)
      elif ($p | type) == "string" then (if ($p | test("(^|[, ])hw_qemu_guest_agent=\u0027?yes\u0027?(,|$)")) then "yes" else "" end)
      else "" end' 2>/dev/null || true
}
# agent_ready ID: the post-check: the property read back (the result, not the command's exit code).
agent_ready() {
  [[ "$(agent_prop "$1")" == yes ]] || {
    fail "image $1: hw_qemu_guest_agent is not 'yes': the nodes would not get the guest-agent channel"
    exit 1
  }
  ok "image $1 has ${agent}"
}

step "looking for ${name}"
found=$(retry --discard-stderr --timeout 60 -- run_read openstack image list --private --status active "${props[@]}" -f value -c ID | head -n 1)
if [[ -n "${found}" ]]; then
  info "reusing ${name}"
  if [[ "$(agent_prop "${found}")" != yes ]]; then
    info "setting ${agent} on ${found} (Nova adds the guest-agent channel only for it)"
    run openstack image set --property "${agent}" "${found}"
    # the property is only read back after a real set
    if dry; then
      summary "dry run: ${name} was not changed"
      exit 0
    fi
  fi
  agent_ready "${found}"
  printf '%s %s\n' "${name}" "${found}"
  summary "image ready: ${name}"
  exit 0
fi

file="talos-${id}-${version}-openstack-amd64.raw.xz"
xz_file="${cache}/${file}"
raw="${cache}/${file%.xz}"
pin_file="${dir}/openstack.sha256"
pin="" old_name=""
if [[ -f "${pin_file}" ]]; then
  read -r pin old_name <"${pin_file}" || true
  [[ "${old_name}" = "${file}" ]] || pin=""
fi
sum_of() { sha256sum "$1" | cut -d' ' -f1; }

run mkdir -p "${cache}" && run chmod 700 "${cache}"
if [[ -n "${pin}" && -f "${xz_file}" && "$(sum_of "${xz_file}")" = "${pin}" ]]; then
  info "reusing cached ${file}"
else
  part="${xz_file}.part"
  cleanup_add "${part}"
  step "downloading ${file}"
  run curl "${curl_flags[@]}" --connect-timeout 10 --max-time 1800 --speed-limit 10240 --speed-time 60 --location -o "${part}" "${base}/image/${id}/${version}/openstack-amd64.raw.xz"
  if dry; then
    info "dry run: ${file} was not downloaded"
  else
    got=$(sum_of "${part}")
    # standard S63: the factory publishes no checksum; the pin is committed after the first download and every later run is verified
    if [[ -n "${pin}" ]]; then
      [[ "${got}" = "${pin}" ]] || die "sha256 mismatch for ${file}: pinned ${pin}, downloaded ${got}"
    else
      info "recording first pin for ${file}"
      printf '%s  %s\n' "${got}" "${file}" >"${pin_file}"
    fi
    mv "${part}" "${xz_file}"
  fi
fi

cleanup_add "${raw}.part" "${raw}"
step "decompressing to ${raw}"
if dry; then
  info "dry run: ${file} was not decompressed"
else
  xz -dc "${xz_file}" >"${raw}.part"
  mv "${raw}.part" "${raw}"
fi
step "uploading ${name}"
new=$(run openstack image create --private --disk-format raw --container-format bare --file "${raw}" "${props[@]}" --property "${agent}" -f value -c id "${name}")
if dry; then
  summary "dry run: ${name} was not uploaded"
  exit 0
fi
rm -f "${raw}"
agent_ready "${new}"
printf '%s %s\n' "${name}" "${new}"
summary "image uploaded: ${name}"
