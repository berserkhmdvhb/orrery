#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154 # BATS_* are bats's

bats_require_minimum_version 1.5.0

# The pins of the workflows.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
}

@test "every workflow names an action by commit, and the shared baseline by a final tag" {
  local shared='lodestar-platform/pipelines/\.github/workflows/reusable-baseline\.yml' bad
  bad="$(grep -hE '^[[:space:]]*(- )?uses: ' "${ROOT}"/.github/workflows/*.yml |
    grep -vE "uses: ([A-Za-z0-9_./-]+@[0-9a-f]{40} # v[0-9]+(\.[0-9]+)*|${shared}@v[0-9]+\.[0-9]+\.[0-9]+)$" || true)"
  [ -z "${bad}" ] || { echo "${bad}"; false; }
  grep -qE "uses: ${shared}@v" "${ROOT}/.github/workflows/ci.yml"
}
