#!/bin/sh
# Makes OpenBao's app- policies and Kubernetes roles equal the generated files, or with --check says where they differ.
# Usage: openbao-apply.sh [--check] FILES_DIR TOKEN_FILE ROLE
# Environment: BAO_ADDR, BAO_CACERT
# Exit codes: 0 done, 1 a difference (--check) or a change failed, 2 misuse, or something could not be read and nothing was changed
# standard S01: it runs in the Pod of the config job, on the OpenBao image, which has a POSIX sh and no bash
# standard S03: POSIX sh has no pipefail and no ERR trap; every command whose failure counts is checked by itself
set -eu
set +x # a trace would print the token
umask 077

usage() {
  cat <<'EOS'
openbao-apply.sh: what the config job of gitops/openbao/config-job.yaml runs in the cluster.

Usage: openbao-apply.sh [--check] FILES_DIR TOKEN_FILE ROLE
       openbao-apply.sh -h

It also makes the policy and the role bao-snapshot from bao-snapshot.policy, .role and .readback, and never removes them.

It logs in as ROLE with the ServiceAccount token in TOKEN_FILE (the Job: bao-config; the CronJob: bao-config-check, which can only
read) and makes the policies and Kubernetes roles named
app-* equal the files in FILES_DIR (scripts/openbao-render.sh): it writes what is missing or differs, and removes the app- policies
and roles that have no file. It touches no other policy or role, and no value under apps/ or platform/. A role that differs is
deleted and written again, so no field of the old one stays. Each written role is read back: one that does not read as expected
(a field this OpenBao has and the files do not know) stops it with exit 1 before the next role.

All files are read first: a missing folder or index, a count that differs or a file that cannot be read stops it with no change.
An index with count 0 removes every app- policy and role.

--check  change nothing; print one line per difference and exit 1 (the weekly CronJob).

Environment:
  BAO_ADDR    OpenBao's address
  BAO_CACERT  the CA of its certificate
Exit codes:
  0    done, or no difference
  1    --check: a difference; otherwise a change failed (run it again)
  2    misuse, or something could not be read; nothing was changed
EOS
}
check=0
case "${1:-}" in
  -h | --help)
    usage
    exit 0
    ;;
  --check)
    check=1
    shift
    ;;
  -*)
    {
      echo "openbao-apply: unknown option: $1"
      echo "Usage: openbao-apply.sh [--check] FILES_DIR TOKEN_FILE ROLE"
      echo "Run $0 -h for the full help."
    } >&2
    exit 2
    ;;
esac
if [ $# -ne 3 ]; then
  usage >&2
  exit 2
fi
files=$1
jwt=$2
role=$3

work=$(mktemp -d)
logged_in=0
cleanup() {
  [ "${logged_in}" = 0 ] || bao token revoke -self </dev/null >/dev/null 2>&1 || true
  rm -rf "${work}"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# stop MESSAGE: something could not be read, before any change.
stop() {
  echo "openbao-apply: $1; nothing was changed" >&2
  exit 2
}

# --- the files, all of them, before anything else: copied, so what is applied is what was read ---
[ -d "${files}" ] || stop "the folder ${files} is missing"
cat "${files}/index" >"${work}/index" || stop "cannot read ${files}/index"
first=$(head -n 1 "${work}/index")
case "${first}" in
  "count "*) count=${first#count } ;;
  *) stop "${files}/index does not start with the count" ;;
esac
case "${count}" in
  '' | *[!0-9]*) stop "${files}/index does not start with the count" ;;
esac
sed 1d "${work}/index" >"${work}/names"
[ "$(grep -c '' "${work}/names" || true)" -eq "${count}" ] || stop "${files}/index says ${count} names and lists another number"
[ "$(sort -u "${work}/names" | grep -c '' || true)" -eq "${count}" ] || stop "${files}/index lists a name twice"
while read -r name <&3; do
  case "${name}" in
    *[!a-z0-9-]*) stop "${files}/index: ${name} is not an app- name" ;;
    app-?*) ;;
    *) stop "${files}/index: '${name}' is not an app- name" ;;
  esac
  for kind in hcl role.json expect; do
    cat "${files}/${name}.${kind}" >"${work}/${name}.${kind}" || stop "cannot read ${files}/${name}.${kind}"
    [ -s "${work}/${name}.${kind}" ] || stop "${files}/${name}.${kind} is empty"
  done
done 3<"${work}/names"
for kind in hcl role.json expect; do
  set -- "${files}"/*."${kind}"
  [ -e "$1" ] || set --
  [ $# -eq "${count}" ] || stop "${files} holds $# ${kind} files and the index says ${count}"
done

# The snapshot job's login has a fixed name and its own keys: it is made and compared like the others, and never removed.
if [ -e "${files}/bao-snapshot.policy" ]; then
  for pair in policy:hcl role:role.json readback:expect; do
    cat "${files}/bao-snapshot.${pair%:*}" >"${work}/bao-snapshot.${pair#*:}" || stop "cannot read ${files}/bao-snapshot.${pair%:*}"
    [ -s "${work}/bao-snapshot.${pair#*:}" ] || stop "${files}/bao-snapshot.${pair%:*} is empty"
  done
  echo bao-snapshot >>"${work}/names"
fi

# --- OpenBao ---
[ -r "${jwt}" ] || stop "cannot read ${jwt}"
BAO_TOKEN=$(bao write -field=token auth/kubernetes/login role="${role}" jwt=@"${jwt}" </dev/null) || stop "the login as ${role} failed"
export BAO_TOKEN
logged_in=1

# list PATH FILE: the names under PATH into FILE. The role's own name (its policy has the same) must be among them: that shows the answer was read right.
list() {
  bao list -format=json "$1" </dev/null >"${work}/json" || stop "cannot list $1"
  sed -n 's/^ *"\(.*\)",\{0,1\}$/\1/p' "${work}/json" >"$2"
  grep -qxF -- "${role}" "$2" || stop "the list of $1 does not show ${role}"
}
# listed NAME FILE
listed() { grep -qxF -- "$1" "$2"; }
list sys/policies/acl "${work}/live.policies"
list auth/kubernetes/role "${work}/live.roles"

# role_read NAME: the role's whole data object into live, without spaces and newlines: any field that is not the expected one differs.
role_read() {
  bao read -format=json "auth/kubernetes/role/$1" </dev/null >"${work}/json" || return 1
  live=$(sed -n '/^  "data": {$/,/^  },\{0,1\}$/p' "${work}/json" | sed '1s/.*/{/; $s/.*/}/' | tr -d ' \n')
}
# role_expected NAME: the same from the files.
role_expected() { tr -d ' \n' <"${work}/$1.expect"; }

# --- compare: everything is read before the first change ---
: >"${work}/write.policies"
: >"${work}/write.roles"
: >"${work}/differences"
while read -r name <&3; do
  if ! listed "${name}" "${work}/live.policies"; then
    echo "${name}" >>"${work}/write.policies"
    echo "policy ${name}: missing" >>"${work}/differences"
  else
    live=$(bao policy read "${name}" </dev/null) || stop "cannot read the policy ${name}"
    if [ "${live}" != "$(cat "${work}/${name}.hcl")" ]; then
      echo "${name}" >>"${work}/write.policies"
      echo "policy ${name}: differs" >>"${work}/differences"
    fi
  fi
  if ! listed "${name}" "${work}/live.roles"; then
    echo "${name}" >>"${work}/write.roles"
    echo "role ${name}: missing" >>"${work}/differences"
  else
    role_read "${name}" || stop "cannot read the role ${name}"
    if [ "${live}" != "$(role_expected "${name}")" ]; then
      echo "${name}" >>"${work}/write.roles"
      echo "role ${name}: differs" >>"${work}/differences"
    fi
  fi
done 3<"${work}/names"
for kind in roles policies; do
  grep '^app-' "${work}/live.${kind}" >"${work}/app" || true
  : >"${work}/remove.${kind}"
  while read -r name <&3; do
    listed "${name}" "${work}/names" && continue
    echo "${name}" >>"${work}/remove.${kind}"
    case "${kind}" in
      roles) echo "role ${name}: has no file" >>"${work}/differences" ;;
      *) echo "policy ${name}: has no file" >>"${work}/differences" ;;
    esac
  done 3<"${work}/app"
done

if [ "${check}" = 1 ]; then
  [ -s "${work}/differences" ] || exit 0
  cat "${work}/differences"
  exit 1
fi

# --- change: policies before the roles that name them; roles removed before their policies ---
failed() {
  echo "openbao-apply: $1 failed; run it again" >&2
  exit 1
}
while read -r name <&3; do
  bao policy write "${name}" - <"${work}/${name}.hcl" >/dev/null || failed "writing the policy ${name}"
  echo "policy ${name}: written"
done 3<"${work}/write.policies"
while read -r name <&3; do
  # a write keeps the fields it does not name, so a role that differs is deleted first
  if listed "${name}" "${work}/live.roles"; then
    bao delete "auth/kubernetes/role/${name}" </dev/null >/dev/null || failed "deleting the role ${name}"
  fi
  bao write "auth/kubernetes/role/${name}" - <"${work}/${name}.role.json" >/dev/null || failed "writing the role ${name}"
  role_read "${name}" || failed "reading back the role ${name}"
  if [ "${live}" != "$(role_expected "${name}")" ]; then
    echo "openbao-apply: the role ${name} reads back differently: update expect_role in scripts/openbao-render.sh" >&2
    exit 1
  fi
  echo "role ${name}: written"
done 3<"${work}/write.roles"
while read -r name <&3; do
  bao delete "auth/kubernetes/role/${name}" </dev/null >/dev/null || failed "removing the role ${name}"
  echo "role ${name}: removed"
done 3<"${work}/remove.roles"
while read -r name <&3; do
  bao policy delete "${name}" </dev/null >/dev/null || failed "removing the policy ${name}"
  echo "policy ${name}: removed"
done 3<"${work}/remove.policies"
