#!/usr/bin/env bash
# Make the Talos disk image: schematic -> ID -> qcow2 download, pinned by sha256.
# Usage: scripts/image.sh [fetch]
# Environment: ORRERY_IMAGE_DIR, ORRERY_PINS_DIR, ORRERY_CACHE_DIR
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 124 a wait ran out, 127 a tool is missing
# stdout: data: fetch
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'EOS'
image.sh: make the Talos disk image: schematic -> ID -> qcow2 download, pinned by sha256.

Usage: scripts/image.sh [fetch]
       scripts/image.sh -h

fetch (the default, so a call with no verb still works) downloads the image. stdout: the image path only (make machines-up reads it). Progress and notices go to stderr. A cached file whose sha256 matches
image/image.sha256 is reused; a download that differs from the pin is refused. image/talos-version and image/schematic.yaml
say what to fetch; image/schematic.id and image/image.sha256 are written on the first run and when the schematic changes.
With ORRERY_PINS_DIR (make up UPGRADE_START=1) talos-version and image.sha256 are read from, and written to, that directory.

Environment:
  ORRERY_IMAGE_DIR  the image/ directory (default: <repo>/image)
  ORRERY_PINS_DIR   the directory of talos-version and image.sha256 (default: the image/ directory)
  ORRERY_CACHE_DIR  where the qcow2 is cached (default: ${XDG_CACHE_HOME:-~/.cache}/orrery)
Examples:
  scripts/image.sh fetch
  img=$(scripts/image.sh) && echo "$img"
EOS
  help_common
}
parse_args "$@"
[[ ${#args[@]} -eq 0 || (${#args[@]} -eq 1 && "${args[0]}" == fetch) ]] || usage_error "unexpected argument: ${args[0]} (the only subcommand is fetch)"
# S36: the image is for the local KVM host, which is x86-64 Linux; anything else is refused before a download
host_os=$(uname -s) host_arch=$(uname -m)
[[ "${host_os}" == Linux && "${host_arch}" == x86_64 ]] || die "image.sh builds the image for the local KVM host and needs Linux x86_64; this host is ${host_os} ${host_arch}" 2
need_cmd curl python3 sha256sum

repo="${REPO_ROOT}"
dir=${ORRERY_IMAGE_DIR:-${repo}/image}
pins=${ORRERY_PINS_DIR:-${dir}}
cache=${ORRERY_CACHE_DIR:-${XDG_CACHE_HOME:-${HOME}/.cache}/orrery}
base=https://factory.talos.dev
curl_flags=(--fail --silent --show-error --proto '=https' --proto-redir '=https')

run_banner "image"
banner "image" "Talos disk image"
version=$(tr -d '[:space:]' <"${pins}/talos-version")

step "schematic ID from the factory"
reply=$(run_read curl "${curl_flags[@]}" --connect-timeout 10 --max-time 60 -X POST --data-binary "@${dir}/schematic.yaml" "${base}/schematics")
id=$(printf '%s' "${reply}" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["id"])')
[[ "${id}" =~ ^[0-9a-f]{64}$ ]] || die "refusing: the factory returned no valid schematic ID"

old_id=""
[ ! -f "${dir}/schematic.id" ] || old_id=$(tr -d '[:space:]' <"${dir}/schematic.id")
record_id() {
  [ "${old_id}" != "${id}" ] || return 0
  [ -z "${old_id}" ] || info "schematic ID changed from ${old_id} to ${id}"
  printf '%s\n' "${id}" >"${dir}/schematic.id"
}

name="talos-${id}-${version}-metal-amd64.qcow2"
image="${cache}/${name}"
pin_file="${pins}/image.sha256"
pin="" old_name=""
if [ -f "${pin_file}" ]; then
  read -r pin old_name <"${pin_file}" || true
  [ "${old_name}" = "${name}" ] || pin=""
fi

sum_of() { sha256sum "$1" | cut -d' ' -f1; }

if [ -n "${pin}" ] && [ -f "${image}" ] && [ "$(sum_of "${image}")" = "${pin}" ]; then
  info "reusing cached ${name}"
  record_id
  printf '%s\n' "${image}"
  summary "image ready: ${name}"
  exit 0
fi

run mkdir -p "${cache}" && run chmod 700 "${cache}"
part="${image}.part"
cleanup_add "${part}"
step "downloading ${name}"
run curl "${curl_flags[@]}" --connect-timeout 10 --max-time 1800 --speed-limit 10240 --speed-time 60 --location -o "${part}" "${base}/image/${id}/${version}/metal-amd64.qcow2"
# -n: the download above was only printed, so there is nothing to check, pin or move
if dry; then
  summary "dry run: ${name} was not downloaded"
  exit 0
fi
got=$(sum_of "${part}")

# standard S63: the factory publishes no checksum; the pin is committed after the first download and every later run is verified
if [ -n "${pin}" ]; then
  if [ "${got}" != "${pin}" ]; then
    die "sha256 mismatch for ${name}: pinned ${pin}, downloaded ${got}"
  fi
else
  if [ -n "${old_name}" ]; then
    info "pin changed from ${old_name} to ${name}"
  else
    info "recording first pin for ${name}"
  fi
  printf '%s  %s\n' "${got}" "${name}" >"${pin_file}"
fi
record_id
mv "${part}" "${image}"
printf '%s\n' "${image}"
summary "image ready: ${name}"
