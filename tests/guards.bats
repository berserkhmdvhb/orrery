#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# The guards of scripts/lib/common.sh (docs/operations/scripts.md): a second source, root, missing variables, an unsafe secret file and an API
# that does not answer each stop a script early with one ✗ line and exit 2, before it does anything.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  LIB="${ROOT}/scripts/lib/common.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}/.local/state/orrery/local"
  T="${BATS_TEST_TMPDIR}/t.sh"
  F="${HOME}/secret"
}

# mk BODY: a scratch script that sources the library, then runs BODY.
mk() {
  printf '#!/bin/bash\nsource "%s"\n%s\n' "${LIB}" "$1" > "${T}"
  chmod +x "${T}"
}

# stub_dir NAME BODY: a per-test stub (NAME) in front of the shared ones.
stub_dir() {
  mkdir -p "${BATS_TEST_TMPDIR}/s"
  printf '#!/bin/bash\n%s\n' "$2" > "${BATS_TEST_TMPDIR}/s/$1"
  chmod +x "${BATS_TEST_TMPDIR}/s/$1"
  stub_path "${BATS_TEST_TMPDIR}/s"
}

@test "sourcing the library twice is a no-op, and a child script still loads its own copy" {
  mk 'info() { echo changed; }
source "'"${LIB}"'"
info
bash -c "source \"'"${LIB}"'\"; type -t ok"'
  run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == $'changed\nfunction' ]]
}

@test "refuse_root: a root uid is refused with one line and exit 2" {
  mk '_uid() { echo 0; }
refuse_root
echo ran'
  run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ orrery never needs root; run it as your user"* ]]
  [[ "${output}" != *ran* ]]
}

@test "refuse_root: another uid passes" {
  mk '_uid() { echo 1000; }
refuse_root
echo ran'
  run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == ran ]]
}

@test "need_lab refuses root, and a script that does not call it (every scripts/check/ script) is not stopped" {
  mk '_uid() { echo 0; }
need_lab cluster'
  run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"orrery never needs root"* ]]
  mk '_uid() { echo 0; }
echo ran'
  run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  run grep -rn 'need_lab\|refuse_root' "${ROOT}"/scripts/check/
  [ "${status}" -eq 1 ]
}

@test "need_secret_file: a missing file is refused, with its hint" {
  mk 'need_secret_file "$1" "make something"'
  run --separate-stderr "${T}" "${F}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ ~/secret is missing (make something)"* ]]
}

@test "need_secret_file: a symlink is refused, even to a good file" {
  printf x > "${F}.real"
  chmod 600 "${F}.real"
  ln -s "${F}.real" "${F}"
  mk 'need_secret_file "$1"'
  run --separate-stderr "${T}" "${F}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ ~/secret is a symlink"* ]]
}

@test "need_secret_file: a directory is refused" {
  mkdir -m 700 "${F}"
  mk 'need_secret_file "$1"'
  run --separate-stderr "${T}" "${F}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ ~/secret is not a regular file"* ]]
}

@test "need_secret_file: mode 644 is refused; 600 and 400 pass" {
  printf x > "${F}"
  mk 'need_secret_file "$1"'
  chmod 644 "${F}"
  run --separate-stderr "${T}" "${F}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ ~/secret must have mode 600 (run: chmod 600 ~/secret)"* ]]
  chmod 600 "${F}"
  run "${T}" "${F}"
  [ "${status}" -eq 0 ]
  chmod 400 "${F}"
  run "${T}" "${F}"
  [ "${status}" -eq 0 ]
}

@test "need_secret_file: a file of another owner is refused (stat is stubbed here; no real ownership changes)" {
  printf x > "${F}"
  chmod 600 "${F}"
  stub_dir stat 'echo "$((UID + 1)) 600"'
  mk 'need_secret_file "$1"'
  run --separate-stderr "${T}" "${F}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ ~/secret is owned by another user"* ]]
}

@test "need_cluster: a kubectl that fails gives one ✗ naming the kubeconfig and make status, exit 2" {
  stub_dir kubectl 'echo "$*" >> "$BATS_TEST_TMPDIR/kcalls"; exit 1'
  mk 'need_cluster
echo ran'
  run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ the Kubernetes API does not answer (kubeconfig ~/.local/state/orrery/local/kubeconfig); run make status"* ]]
  [[ "${output}" != *ran* ]]
  [[ "$(cat "${BATS_TEST_TMPDIR}/kcalls")" == "--kubeconfig ${HOME}/.local/state/orrery/local/kubeconfig --request-timeout=10s get --raw /readyz" ]]
}

@test "need_cluster: an answering API passes; ORRERY_ENV=ovh and a given path pick their kubeconfig" {
  stub_dir kubectl 'echo "$*" >> "$BATS_TEST_TMPDIR/kcalls"'
  mk 'need_cluster; need_cluster "$1"'
  ORRERY_ENV=ovh run "${T}" /given/kubeconfig
  [ "${status}" -eq 0 ]
  [[ "$(sed -n 1p "${BATS_TEST_TMPDIR}/kcalls")" == "--kubeconfig ${HOME}/.local/state/orrery/ovh/kubeconfig "* ]]
  [[ "$(sed -n 2p "${BATS_TEST_TMPDIR}/kcalls")" == "--kubeconfig /given/kubeconfig "* ]]
}

@test "need_secret_file: every message shows the path as ~/..., never the expanded home directory" {
  mk 'need_secret_file "$1"'
  run --separate-stderr "${T}" "${F}"
  [[ "${stderr}" == *"✗ ~/secret is missing"* && "${stderr}" != *"${HOME}"* ]]
  printf x > "${F}.real"
  ln -s "${F}.real" "${F}"
  run --separate-stderr "${T}" "${F}"
  [[ "${stderr}" == *"✗ ~/secret is a symlink"* && "${stderr}" != *"${HOME}"* ]]
  rm "${F}"
  mkdir "${F}"
  run --separate-stderr "${T}" "${F}"
  [[ "${stderr}" == *"✗ ~/secret is not a regular file"* && "${stderr}" != *"${HOME}"* ]]
  rmdir "${F}"
  printf x > "${F}"
  chmod 644 "${F}"
  run --separate-stderr "${T}" "${F}"
  [[ "${stderr}" == *"✗ ~/secret must have mode 600 (run: chmod 600 ~/secret)"* && "${stderr}" != *"${HOME}"* ]]
  chmod 600 "${F}"
  stub_dir stat 'echo "$((UID + 1)) 600"'
  run --separate-stderr "${T}" "${F}"
  [[ "${stderr}" == *"✗ ~/secret is owned by another user"* && "${stderr}" != *"${HOME}"* ]]
}

# --- usability: a stopped lab ---

# lab_virsh BODY: a per-test virsh that prints BODY for `list`.
lab_virsh() {
  stub_dir kubectl 'exit 1'
  stub_dir virsh "$(printf 'cat <<EOF\n%s\nEOF' "$1")"
}

@test "need_cluster: a lab with every node shut off says so and names make start" {
  lab_virsh ' Id   Name         State
-------------------------------
 -    orrery-cp1   shut off
 -    orrery-w1    shut off
 -    orrery-w2    shut off'
  mk 'need_cluster'
  run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ the lab is stopped (3 of 3 nodes shut off): run make start"* ]]
  [[ "${stderr}" != *"run make status"* ]]
}

@test "need_cluster: some nodes shut off are counted, and make start is named" {
  lab_virsh ' Id   Name         State
-------------------------------
 1    orrery-cp1   running
 -    orrery-w1    shut off
 -    orrery-w2    shut off'
  mk 'need_cluster'
  run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ the Kubernetes API does not answer (2 of 3 nodes shut off): run make start"* ]]
}

@test "need_cluster: every node running, or a virsh that fails, keeps the message about make status" {
  lab_virsh ' Id   Name         State
-------------------------------
 1    orrery-cp1   running
 2    orrery-w1    running'
  mk 'need_cluster'
  run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ the Kubernetes API does not answer (kubeconfig ~/.local/state/orrery/local/kubeconfig); run make status"* ]]
  stub_dir virsh 'echo "error: failed to connect" >&2; exit 1'
  run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"run make status"* ]]
}

@test "need_cluster: ORRERY_ENV=ovh never reads libvirt" {
  lab_virsh ' -    orrery-cp1   shut off'
  mk 'need_cluster'
  ORRERY_ENV=ovh run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"run make status"* && "${stderr}" != *"lab is stopped"* ]]
}

# --- every script that calls the cluster checks it first ---

# cluster_scan SCRIPT: one line per unit (the top level, and each cmd_* function) whose first cluster call has no need_cluster before it in the
# unit: "unit:line". Heredocs, comment lines and the offline forms (helm template or pull, kustomize, --dry-run=client) are not calls.
cluster_scan() {
  awk -v pat='"\\$\\{(KC|KCW|CNPG)\\[@\\]\\}"|kubectl-cnpg[[:space:]]|(^|[;&|(]|\\$\\()[[:space:]]*(run[[:space:]]+)?(kubectl|helm)[[:space:]]+[a-z-]' '
    BEGIN { unit = "top" }
    hd != "" { if ($0 == hd) hd = ""; next }
    match($0, /<<-?[ ]*["\047]?[A-Z_]+/) { h = substr($0, RSTART, RLENGTH); gsub(/<<-?[ ]*["\047]?/, "", h); hd = h }
    /^[[:space:]]*#/ { next }
    /^cmd_[a-z_]+\(\) \{/ { unit = $1; sub(/\(\)/, "", unit); next }
    /^[A-Za-z_:][A-Za-z0-9_:]*\(\) \{.*\}$/ { next }
    /^[A-Za-z_:][A-Za-z0-9_:]*\(\) \{( #.*)?$/ { unit = "fn"; next }
    /^[A-Z_]+=\(/ { next }
    /^\}$/ { unit = "top"; next }
    unit == "fn" { next }
    /need_cluster/ { guarded[unit] = 1 }
    $0 ~ pat && !/helm (template|pull)|kustomize|--dry-run=client/ && !(unit in bad) && !guarded[unit] { bad[unit] = NR }
    END { for (u in bad) print u ":" bad[u] }' "$1"
}

@test "every script that calls the cluster checks it first: need_cluster before the first kubectl, helm or kubectl-cnpg call" {
  # script (or script:unit) -> why it has no guard before its cluster calls
  declare -A exempt=(
    [cluster.sh]="brings the API up: it waits for /readyz itself, with its own timeout"
    [status.sh]="a report: a stopped lab or a missing kubeconfig is an info line, never a refusal"
    [etcd.sh]="its only kubectl call is the wait after recover, where the API is down by design; snapshot talks to Talos only"
    [gitops.sh:cmd_up]="runs right after cluster-up and waits for /readyz itself (TIMEOUT), with its own message"
    [certs.sh:cmd_restart]="guarded in the restart subcommand; rotate calls it after rotate-ca, when the API has just restarted and a refusal would leave the rotation half done (rotate-ca itself needs a live Talos API: it fails first on a stopped lab)"
  )
  local s name u bad="" missing=""
  for s in "${ROOT}"/scripts/*.sh; do
    name="$(basename "${s}")"
    # every script that has a cluster call anywhere has a need_cluster line, or is exempt
    if grep -qE '"\$\{(KC|KCW|CNPG)\[@\]\}"|kubectl-cnpg --kubeconfig' "${s}" && ! grep -q 'need_cluster' "${s}" && [[ -z "${exempt[${name}]:-}" ]]; then
      missing+=" ${name}"
    fi
    while IFS= read -r u; do
      [[ -n "${u}" ]] || continue
      [[ -n "${exempt[${name}]:-}" || -n "${exempt[${name}:${u%%:*}]:-}" ]] || bad+=" ${name}:${u}"
    done < <(cluster_scan "${s}")
  done
  [[ -z "${missing}" ]] || { echo "no need_cluster at all in:${missing}"; return 1; }
  [[ -z "${bad}" ]] || { echo "a cluster call before need_cluster (script:unit:line):${bad}"; return 1; }
}

# --- every external tool call is shown: through run (a write, ▶) or run_read (a read, ▷) ---

# direct_tool_scan FILE: one line "line: text" per direct call of curl, virsh, talosctl, kubectl (kubectl-cnpg), tofu, openstack, helm or qemu-img, or of
# a tool array (KC, KCW, CNPG, TALOSCTL, probe, tf) or ORRERY_VIRSH, that (retry is not a wrapper: `retry -- tool` is a direct call) does not go through run or run_read; and per `run_read ... 2>/dev/null` (the redirect would hide
# the ▷ line: use run_read --discard-stderr). Comments, heredocs, need_cmd and command -v lines and the definitions of the arrays are not calls.
direct_tool_scan() {
  awk -v tools='curl|virsh|talosctl|kubectl|kubectl-cnpg|tofu|openstack|helm|qemu-img' -v arrays='KC|KCW|CNPG|TALOSCTL|probe|tf' '
    BEGIN {
      tool_re = "(^|[;&|`{!]|\\$\\(|[ \t](then|do|else|--))[ \t]*(env[ \t]+[A-Za-z_]+=[^ \t]+[ \t]+)?(with_libvirt_group[ \t]+)?(" tools ")([ \t]|$)"
      arr_re = "\"\\$\\{((" arrays ")\\[@\\]|ORRERY_VIRSH:-virsh)\\}\""
      wrap_re = "(^|[^A-Za-z_])(run|run_read)[ \t]+(--discard-stderr[ \t]+)?$"
    }
    hd != "" { if ($0 == hd) hd = ""; next }
    match($0, /<<-?[ ]*["\047]?[A-Z_0-9]+/) { h = substr($0, RSTART, RLENGTH); gsub(/<<-?[ ]*["\047]?/, "", h); hd = h }
    /^[[:space:]]*#/ { next }
    /need_cmd|command -v/ { next }
    /^[[:space:]]*((local|readonly|declare)[[:space:]]+-a[[:space:]]+)?[A-Za-z_]+=\(/ { next }
    {
      line = $0
      sub(/[ \t]#.*/, "", line)
      bad = 0
      if (line ~ /run_read[^|;&]*2>\/dev\/null/) bad = 1
      if (line ~ tool_re) bad = 1
      rest = line
      pre = ""
      while (match(rest, arr_re)) {
        pre = pre substr(rest, 1, RSTART - 1)
        if (pre !~ wrap_re) bad = 1
        pre = pre substr(rest, RSTART, RLENGTH)
        rest = substr(rest, RSTART + RLENGTH)
      }
      if (bad) print FNR ": " $0
    }' "$1"
}

@test "every call to an external tool is shown: through run or the read wrapper, or listed with its reason" {
  # path under scripts/ -> why its direct calls stay (a whole file: every call in it)
  declare -A exempt=(
    [virt.sh]="the virsh wrapper itself: its callers show the call, through run or run_read"
    [addons.sh]="S95b: not converted yet"
    [capacity.sh]="S95b: not converted yet"
    [ca.sh]="S95b: not converted yet"
    [certs.sh]="S95b: not converted yet"
    [cluster.sh]="S95b: not converted yet"
    [drill.sh]="S95b: not converted yet"
    [etcd-offsite.sh]="S95b: not converted yet"
    [etcd.sh]="S95b: not converted yet"
    [gitops.sh]="S95b: not converted yet"
    [naming-sync.sh]="S95b: not converted yet"
    [nodes.sh]="S95b: not converted yet"
    [ovh-check.sh]="S95b: not converted yet"
    [ovh-image.sh]="S95b: not converted yet"
    [ovh-preflight.sh]="S95b: not converted yet"
    [probe.sh]="S95b: not converted yet"
    [tofu.sh]="S95b: not converted yet"
    [upgrade.sh]="S95b: not converted yet"
    [writer.sh]="S95b: not converted yet"
    [lib/post.sh]="S95b: not converted yet"
    [lib/rolling.sh]="S95b: not converted yet"
    [check/tools.sh]="S95b: not converted yet"
    [check/gitops-lint.sh]="S95b: not converted yet"
  )
  local s name bad="" stale="" out arr
  # every array whose elements start with a tool is one of the scanned names
  while IFS= read -r arr; do
    [[ "${arr}" =~ ^(KC|KCW|CNPG|TALOSCTL|probe)$ ]] || { echo "the tool array ${arr} is not in direct_tool_scan's list"; return 1; }
  done < <(grep -hoE '[A-Za-z_]+=\((kubectl|kubectl-cnpg|talosctl|tofu|virsh|openstack|helm|curl|qemu-img)[ )]' "${ROOT}"/scripts/*.sh "${ROOT}"/scripts/lib/*.sh "${ROOT}"/scripts/check/*.sh | sed 's/=(.*//' | sort -u)
  for s in "${ROOT}"/scripts/*.sh "${ROOT}"/scripts/lib/*.sh "${ROOT}"/scripts/check/*.sh; do
    name="${s#"${ROOT}"/scripts/}"
    out="$(direct_tool_scan "${s}")"
    if [[ -n "${exempt[${name}]:-}" ]]; then
      [[ -n "${out}" ]] || stale+=" ${name}"
    elif [[ -n "${out}" ]]; then
      bad+="${s#"${ROOT}"/}:"$'\n'"${out}"$'\n'
    fi
  done
  [[ -z "${stale}" ]] || { echo "an exception without a direct call (remove it):${stale}"; return 1; }
  [[ -z "${bad}" ]] || { echo "a tool call that is neither run nor run_read (line: text):"; echo "${bad}"; return 1; }
}
