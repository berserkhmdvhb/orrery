#!/bin/bash
# Shared helpers. Source this file; do not run it.

# Run CMD directly when the session is in the libvirt group, else through `sg libvirt -c`.
with_libvirt_group() {
  if id -nG | tr ' ' '\n' | grep -qx libvirt; then
    "$@"
  else
    local cmd
    cmd=$(printf '%q ' "$@")
    sg libvirt -c "$cmd"
  fi
}
