# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0

# The moved blocks of the OpenTofu roots (NAMING.md N6.2, scripts hardening task 10d): in every moved.tf, each `from` is no longer
# declared in its root and each `to` is, so a typo in an address fails here instead of in the first real plan.

# problems ROOT-DIR: one line per bad block address, "<root>: <address> <what is wrong>"; nothing when the root is right.
problems() {
  local dir="$1" f decl
  [[ -f "${dir}/moved.tf" ]] || return 0
  decl=$(cat "${dir}"/*.tf | sed -nE 's/^resource +"([a-z0-9_]+)" +"([a-z0-9_]+)".*/\1.\2/p; s/^data +"([a-z0-9_]+)" +"([a-z0-9_]+)".*/data.\1.\2/p')
  while read -r kind addr; do
    if [[ "${kind}" == from ]] && grep -qxF "${addr}" <<< "${decl}"; then
      printf '%s: %s is the from of a moved block but is still declared\n' "${dir##*/}" "${addr}"
    elif [[ "${kind}" == to ]] && ! grep -qxF "${addr}" <<< "${decl}"; then
      printf '%s: %s is the to of a moved block but is not declared\n' "${dir##*/}" "${addr}"
    fi
  done < <(sed -nE 's/^[[:space:]]*(from|to)[[:space:]]*=[[:space:]]*([^[:space:]]+).*/\1 \2/p' "${dir}/moved.tf")
  f=$(grep -cE '^moved[[:space:]]*\{' "${dir}/moved.tf" || true)
  [[ "${f}" -gt 0 ]] || printf '%s: moved.tf holds no moved block\n' "${dir##*/}"
}

@test "every moved block: from is not declared, to is declared (machines, ovh, talos)" {
  local out="" root
  for root in machines ovh talos; do
    [[ -f "${BATS_TEST_DIRNAME}/../${root}/moved.tf" ]] || { out+="${root}: no moved.tf"$'\n'; continue; }
    out+=$(problems "${BATS_TEST_DIRNAME}/../${root}")
  done
  [ -z "${out}" ] || { printf '%s\n' "${out}"; false; }
}

@test "the check fails with the root and the address: a from still declared, a to that is not" {
  mkdir "${BATS_TEST_TMPDIR}/demo"
  printf 'resource "t_a" "this" {}\nresource "t_b" "old" {}\ndata "t_d" "this" {}\n' > "${BATS_TEST_TMPDIR}/demo/main.tf"
  printf 'moved {\n  from = t_b.old\n  to   = t_b.thsi\n}\nmoved {\n  from = t_a.x\n  to   = data.t_d.this\n}\n' > "${BATS_TEST_TMPDIR}/demo/moved.tf"
  run problems "${BATS_TEST_TMPDIR}/demo"
  [[ "${output}" == *"demo: t_b.old is the from of a moved block but is still declared"* ]]
  [[ "${output}" == *"demo: t_b.thsi is the to of a moved block but is not declared"* ]]
  [[ "${output}" != *"data.t_d.this"* ]]
  [[ "${output}" != *"t_a.x"* ]]
}
