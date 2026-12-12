#!/usr/bin/env bash
# The Talos OpenStack image for OVHcloud: the factory's openstack-amd64.raw.xz, pinned by sha256, uploaded once to Glance.
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# shellcheck source=lib/ovh-env.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/ovh-env.sh"

usage() {
  cat <<'EOS'
ovh-image.sh: make the Talos image for OVHcloud: the Image Factory's openstack-amd64.raw.xz for this repo's schematic and Talos
version, pinned by sha256, decompressed and uploaded as a private raw image.

Usage: scripts/ovh-image.sh
       scripts/ovh-image.sh -h

stdout: the image name and ID, on one line (name, a space, ID). Progress goes to stderr. The image is named
orrery-talos-<version>-<first 12 of the schematic ID> and carries the properties orrery=lab, talos=<version> and
schematic=<first 12>. An active private image with those three properties is reused: then nothing is downloaded or uploaded.
The download is checked against image/openstack.sha256 (written on the first run, as image.sh does); a mismatch is refused.
The decompressed raw disk (about 4 GiB) is deleted after the upload. Nothing here prints a credential.

Environment:
  ORRERY_OVH_OPENSTACK_ENV  the credentials file, mode 600 (default: ~/.config/orrery/ovh-openstack.env)
  ORRERY_IMAGE_DIR          the image/ directory (default: <repo>/image)
  ORRERY_CACHE_DIR          where downloads are cached (default: ${XDG_CACHE_HOME:-~/.cache}/orrery)
Examples:
  ORRERY_ENV=ovh make ovh-image
  scripts/ovh-image.sh
EOS
  help_common
}
parse_args "$@"
need_cmd curl sha256sum xz openstack

dir=${ORRERY_IMAGE_DIR:-${ORRERY_ROOT}/image}
cache=${ORRERY_CACHE_DIR:-${XDG_CACHE_HOME:-${HOME}/.cache}/orrery}
base=https://factory.talos.dev
curl_flags=(--fail --silent --show-error --proto '=https' --proto-redir '=https')

banner "ovh-image" "Talos image for OVHcloud"
ovh_env_load "${ORRERY_OVH_OPENSTACK_ENV:-${HOME}/.config/orrery/ovh-openstack.env}"

version=$(tr -d '[:space:]' <"${dir}/talos-version")
id=$(tr -d '[:space:]' <"${dir}/schematic.id")
[[ "${id}" =~ ^[0-9a-f]{64}$ ]] || die "image/schematic.id is not a schematic ID; run make image first"
short=${id:0:12}
name="orrery-talos-${version}-${short}"
props=(--property orrery=lab --property "talos=${version}" --property "schematic=${short}")

step "looking for ${name}"
found=$(openstack image list --private --status active "${props[@]}" -f value -c ID | head -n 1)
if [[ -n "${found}" ]]; then
  info "reusing ${name}"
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

mkdir -p "${cache}" && chmod 700 "${cache}"
if [[ -n "${pin}" && -f "${xz_file}" && "$(sum_of "${xz_file}")" = "${pin}" ]]; then
  info "reusing cached ${file}"
else
  part="${xz_file}.part"
  cleanup_add "${part}"
  step "downloading ${file}"
  curl "${curl_flags[@]}" --location -o "${part}" "${base}/image/${id}/${version}/openstack-amd64.raw.xz"
  got=$(sum_of "${part}")
  if [[ -n "${pin}" ]]; then
    [[ "${got}" = "${pin}" ]] || die "sha256 mismatch for ${file}: pinned ${pin}, downloaded ${got}"
  else
    info "recording first pin for ${file}"
    printf '%s  %s\n' "${got}" "${file}" >"${pin_file}"
  fi
  mv "${part}" "${xz_file}"
fi

cleanup_add "${raw}.part" "${raw}"
step "decompressing to ${raw}"
xz -dc "${xz_file}" >"${raw}.part"
mv "${raw}.part" "${raw}"
step "uploading ${name}"
new=$(openstack image create --private --disk-format raw --container-format bare --file "${raw}" "${props[@]}" -f value -c id "${name}")
rm -f "${raw}"
printf '%s %s\n' "${name}" "${new}"
summary "image uploaded: ${name}"
