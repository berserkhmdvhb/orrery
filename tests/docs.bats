#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# The runbooks cannot drift: every link and anchor resolves, every `make` target and `scripts/` path they name exists, every
# script they name answers -h, and every record has the sections of records/template.md. tests/docs_check.py does the reading;
# the negative tests run it on a copy of the docs with one fault added.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  export PATH="${ROOT}/.tools/bin:${PATH}"
  CHECK=(python3 -I "${ROOT}/tests/docs_check.py")
}

# copy: a throwaway tree with the docs, the records, the Makefile and the script names, for the negative tests.
copy() {
  C="${BATS_TEST_TMPDIR}/copy"
  mkdir -p "${C}"
  cp -r "${ROOT}/README.md" "${ROOT}/LICENSE" "${ROOT}/Makefile" "${ROOT}/docs" "${ROOT}/records" "${C}/"
  ln -s "${ROOT}/scripts" "${C}/scripts"
}

@test "every relative link and anchor in the runbooks resolves" {
  run "${CHECK[@]}" "${ROOT}" links
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "every make target the runbooks name exists in the Makefile" {
  run "${CHECK[@]}" "${ROOT}" targets
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "every scripts/ path the runbooks name exists" {
  run "${CHECK[@]}" "${ROOT}" scripts
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "every script the runbooks name answers -h with exit 0" {
  while read -r s; do
    # skipped by path, not by mode (tests/script-headers.bats checks the execute bit): the skeleton (tests/skeleton.bats runs it with bash -h) and the
    # libraries other than common.sh (sourced, never run)
    case ${s} in scripts/scripts-skeleton.sh | scripts/lib/ovh-env.sh | scripts/lib/post.sh | scripts/lib/redaction.sh | scripts/lib/rolling.sh) continue ;; esac
    run "${ROOT}/${s}" -h
    [ "${status}" -eq 0 ] || { echo "${s} -h exited ${status}"; false; }
  done < <("${CHECK[@]}" "${ROOT}" scripts-named)
}

@test "every record has the sections of records/template.md" {
  run "${CHECK[@]}" "${ROOT}" records
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "a broken relative link fails" {
  copy
  printf '\nSee [nothing](no-such-page.md).\n' >> "${C}/docs/operations/setup.md"
  run "${CHECK[@]}" "${C}" links
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"broken link no-such-page.md"* ]]
}

@test "a broken anchor fails" {
  copy
  printf '\nSee [nothing](build.md#no-such-heading).\n' >> "${C}/docs/operations/setup.md"
  run "${CHECK[@]}" "${C}" links
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"broken anchor build.md#no-such-heading"* ]]
}

@test "a link inside a code block or code span is not checked" {
  copy
  printf '\n`[x](gone.md)`\n\n```\n[y](gone.md)\n```\n' >> "${C}/docs/operations/setup.md"
  run "${CHECK[@]}" "${C}" links
  [ "${status}" -eq 0 ]
}

@test "an unknown make target fails" {
  copy
  printf '\nRun `make no-such-target` now.\n' >> "${C}/docs/operations/setup.md"
  run "${CHECK[@]}" "${C}" targets
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"unknown make target no-such-target"* ]]
}

@test "a missing scripts/ path fails" {
  copy
  printf '\nRun `scripts/no-such.sh` now.\n' >> "${C}/docs/operations/setup.md"
  run "${CHECK[@]}" "${C}" scripts
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"no such path scripts/no-such.sh"* ]]
}

@test "a record missing a TEMPLATE section fails" {
  copy
  grep -v '^## What to remember' "${C}/records/data-disk.md" > "${C}/records/x.md"
  mv "${C}/records/x.md" "${C}/records/data-disk.md"
  run "${CHECK[@]}" "${C}" records
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"data-disk.md: missing section What to remember"* ]]
}

# `kubectl get backup` is Longhorn's backups.longhorn.io on this cluster, not CloudNativePG's (records/0010-point-in-time-restore.md).
@test "no runbook, record or restore template line runs kubectl with a bare backup or backups resource" {
  run "${CHECK[@]}" "${ROOT}" kubectl-names
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "a bare backup resource word fails, in every form: after the verb and flags, in a comma list, as backup/NAME, in the restore template; the full names pass" {
  copy
  # the real files are fixed in the tree; keep only the fixtures in the copy
  rm -f "${C}/records/0010-point-in-time-restore.md"
  mkdir -p "${C}/gitops/app-db/restore"
  {
    echo '```'
    echo 'kubectl --kubeconfig "$K" -n app get backup app-db-manual-1 -w'
    echo 'kubectl -n app get objectstore,scheduledbackup,backup'
    echo 'kubectl -n app delete backups x'
    echo 'kubectl -n app wait --for=condition=Ready backup/x'
    echo 'kubectl -n app describe backup x'
    echo '```'
  } > "${C}/docs/operations/setup.md"
  echo '# kubectl -n app get backup x' > "${C}/gitops/app-db/restore/t.tmpl"
  run "${CHECK[@]}" "${C}" kubectl-names
  [ "${status}" -eq 1 ]
  [ "$(grep -c 'bare resource word' <<< "${output}")" = 6 ]
  [[ "${output}" == *"t.tmpl:1"* ]]
  {
    echo 'prose: kubectl get backup is wrong, and not a command here'
    echo '```'
    echo 'kubectl -n app get backups.postgresql.cnpg.io x'
    echo 'kubectl -n longhorn-system get objectstores.barmancloud.cnpg.io,backups.longhorn.io'
    echo 'kubectl -n app get pods, then the backup Pod'
    echo '```'
  } > "${C}/docs/operations/setup.md"
  : > "${C}/gitops/app-db/restore/t.tmpl"
  run "${CHECK[@]}" "${C}" kubectl-names
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

# S88: the library table of docs/operations/scripts.md and the functions of scripts/lib/*.sh say the same. Public: not starting with _, and for
# name::sub, a sub not starting with _. A row's names are the first word of each code span in its first cell that is written as a function
# (lower case); G_OK, REPO_ROOT and the like are variables and are not compared.
@test "every public library function has a scripts.md row, and every row names a function that exists" {
  defined=$(grep -hoE '^ *[a-z_][A-Za-z0-9_]*(::[A-Za-z0-9_]+)?\(\) *\{' "${ROOT}"/scripts/lib/*.sh | sed -E 's/^ +//; s/\(\).*//' | grep -vE '^_|::_' | sort -u)
  [ -n "${defined}" ]
  rows=$(awk '/^## The library$/ { f = 1; next } /^## / { f = 0 } f && /^\| `/ { sub(/^\| /, ""); sub(/ \| .*/, ""); print }' "${ROOT}/docs/operations/scripts.md" \
    | grep -oE '`[^`]+`' | tr -d '`' | awk '{ print $1 }' | grep -E '^[a-z_][a-z0-9_]*(::[a-z_][a-z0-9_]*)?$' | sort -u)
  [ -n "${rows}" ]
  missing=$(comm -23 <(echo "${defined}") <(echo "${rows}"))
  extra=$(comm -13 <(echo "${defined}") <(echo "${rows}"))
  [ -z "${missing}${extra}" ] || { echo "no row for: ${missing//$'\n'/ }"; echo "row without a function: ${extra//$'\n'/ }"; false; }
}
