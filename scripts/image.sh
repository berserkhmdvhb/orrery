#!/bin/bash
# Make the Talos disk image: schematic -> ID -> qcow2 download, pinned by sha256.
# stdout: the image path only. Progress and notices go to stderr.
set -euo pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
dir=${ORRERY_IMAGE_DIR:-$repo/image}
cache=${ORRERY_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/orrery}
base=https://factory.talos.dev
curl_flags=(--fail --silent --show-error --proto '=https' --proto-redir '=https')

say() { printf 'image: %s\n' "$*" >&2; }

version=$(tr -d '[:space:]' < "$dir/talos-version")

reply=$(curl "${curl_flags[@]}" -X POST --data-binary "@$dir/schematic.yaml" "$base/schematics")
id=$(printf '%s' "$reply" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["id"])')
[[ "$id" =~ ^[0-9a-f]{64}$ ]] || { say "refusing: the factory returned no valid schematic ID"; exit 1; }

old_id=""
[ ! -f "$dir/schematic.id" ] || old_id=$(tr -d '[:space:]' < "$dir/schematic.id")
record_id() {
  [ "$old_id" != "$id" ] || return 0
  [ -z "$old_id" ] || say "schematic ID changed from $old_id to $id"
  printf '%s\n' "$id" > "$dir/schematic.id"
}

name="talos-$id-$version-metal-amd64.qcow2"
image="$cache/$name"
pin_file="$dir/image.sha256"
pin="" old_name=""
if [ -f "$pin_file" ]; then
  read -r pin old_name < "$pin_file" || true
  [ "$old_name" = "$name" ] || pin=""
fi

sum_of() { sha256sum "$1" | cut -d' ' -f1; }

if [ -n "$pin" ] && [ -f "$image" ] && [ "$(sum_of "$image")" = "$pin" ]; then
  say "reusing cached $name"
  record_id
  printf '%s\n' "$image"
  exit 0
fi

mkdir -p "$cache" && chmod 700 "$cache"
part="$image.part"
trap 'rm -f "$part"' EXIT
say "downloading $name"
curl "${curl_flags[@]}" --location -o "$part" "$base/image/$id/$version/metal-amd64.qcow2"
got=$(sum_of "$part")

if [ -n "$pin" ]; then
  if [ "$got" != "$pin" ]; then
    say "sha256 mismatch for $name: pinned $pin, downloaded $got"
    exit 1
  fi
else
  if [ -n "$old_name" ]; then
    say "pin changed from $old_name to $name"
  else
    say "recording first pin for $name"
  fi
  printf '%s  %s\n' "$got" "$name" > "$pin_file"
fi
record_id
mv "$part" "$image"
printf '%s\n' "$image"
