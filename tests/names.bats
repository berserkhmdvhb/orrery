#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0
load lib/stub-path

# scripts/check/names.sh, the names gate (NAMING.md section 17, convention 2.0.0), and scripts/naming-sync.sh. Each test builds a scratch git repository in BATS_TEST_TMPDIR, copies scripts/ and
# NAMING.md into it (so REPO_ROOT is the scratch repository) and tracks only the files the test names: the gate reads git ls-files.
# One violating tree is reported and one conforming tree is not, per rule; then the exceptions file and the two modes.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  R="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${R}" "${BATS_TEST_TMPDIR}/bin"
  stub_path "${BATS_TEST_TMPDIR}/bin"
  cp -r "${ROOT}/scripts" "${R}/scripts"
  cp "${ROOT}/NAMING.md" "${R}/NAMING.md"
  git -C "${R}" init -q
  git -C "${R}" config user.name "names test"
  git -C "${R}" config user.email "names@example.invalid"
  export NO_COLOR=1
  unset CI GITHUB_ACTIONS DRY_RUN
}

# put FILE [TEXT]: write the file in the scratch repository and track it.
put() {
  mkdir -p "$(dirname "${R}/$1")"
  printf '%s\n' "${2:-x}" >"${R}/$1"
  git -C "${R}" add -- "$1"
}
gate() { run --separate-stderr "${R}/scripts/check/names.sh" "$@"; }
# hit RULE SUBJECT: the output has a violation line for the rule and the subject.
hit() { [[ $'\n'"${output}" == *$'\n'"names: $1 $2: "* ]]; }
miss() { ! hit "$1" "$2"; }

# --- the modes ---------------------------------------------------------------------------------------------------------------------
@test "a conforming tree: no violation, exit 0 in both modes" {
  put scripts/probe-it.sh
  put README.md
  put docs/operations/teardown.md
  gate
  [ "${status}" -eq 0 ]
  grep -qx 'names: 0 violations, 0 excepted (blocking)' <<<"${output}"
  gate --report
  [ "${status}" -eq 0 ]
}

@test "--report lists the violations and exits 0; without it the gate exits 1" {
  put docs/Bad_Name.md
  gate --report
  [ "${status}" -eq 0 ]
  hit N2.4 docs/Bad_Name.md
  grep -qx 'names: 1 violations, 0 excepted (report only)' <<<"${output}"
  gate
  [ "${status}" -eq 1 ]
  hit N2.4 docs/Bad_Name.md
}

@test "--help follows help_common and an unknown option exits 2" {
  gate --help
  [ "${status}" -eq 0 ]
  grep -q '^Usage: scripts/check/names.sh \[--report\]' <<<"${output}"
  grep -q '^Common options:' <<<"${output}"
  gate --nope
  [ "${status}" -eq 2 ]
}

@test "only the tracked files are read" {
  mkdir -p "${R}/scripts"
  : >"${R}/scripts/Untracked_Name.sh"
  gate
  [ "${status}" -eq 0 ]
}

# --- N2.4, N2.6, N2.7 and N2.8 ---------------------------------------------------------------------------------------------------
@test "N2.4: the case by extension; the ecosystem forms are built in" {
  put scripts/foo_bar.sh
  put tests/FooBar.bats
  put docs/Some-Doc.md
  put data/Camel.json
  put machines/Main.tf
  put scripts/foo-bar.py
  put records/TEMPLATE.md
  put scripts/kebab-ok.sh
  put tests/kebab-ok.bats
  put docs/some-doc.md
  put scripts/snake_ok.py
  put README.md
  git -C "${R}" add -- NAMING.md
  put CHANGELOG.md
  put docs/operations/README.md
  put Makefile
  put .gitignore
  put addons/cilium/Chart.yaml
  put gitops/values.prod.yaml
  put talos/cilium.tftest.hcl
  put 'records/12-node-pressure.md'
  put 'docs/2026-12-13-some-plan.md'
  gate --report
  for f in scripts/foo_bar.sh tests/FooBar.bats docs/Some-Doc.md data/Camel.json machines/Main.tf scripts/foo-bar.py records/TEMPLATE.md; do hit N2.4 "${f}"; done
  for f in scripts/kebab-ok.sh tests/kebab-ok.bats docs/some-doc.md scripts/snake_ok.py README.md NAMING.md CHANGELOG.md docs/operations/README.md Makefile .gitignore addons/cilium/Chart.yaml gitops/values.prod.yaml talos/cilium.tftest.hcl records/12-node-pressure.md docs/2026-12-13-some-plan.md; do miss N2.4 "${f}"; done
}

@test "N2.7 and N2.8: -ovh before the extension is reported (a program: ovh-<name>.sh); <name>.<env>.<ext> and a directory are not" {
  put nodes-ovh.json
  put network/hosts-laptop.json
  put scripts/preflight-ovh.sh
  put nodes.ovh.json
  put talos/patches/ovh/cluster.yaml
  put scripts/ovh-check.sh
  gate --report
  hit N2.7 nodes-ovh.json
  hit N2.7 network/hosts-laptop.json
  hit N2.8 scripts/preflight-ovh.sh
  miss N2.7 scripts/preflight-ovh.sh
  grep -q 'N2.8 scripts/preflight-ovh.sh: a program for one environment puts it first: ovh-<name>.sh' <<<"${output}"
  miss N2.7 nodes.ovh.json
  miss N2.7 talos/patches/ovh/cluster.yaml
  miss N2.7 scripts/ovh-check.sh
  miss N2.8 scripts/ovh-check.sh
}

@test "N2.6: a sequenced doc under records/ or docs/adr/ has exactly four digits and a dash" {
  put records/12-node-pressure.md
  put docs/adr/123-bar.md
  put docs/adr/00123-x.md
  put records/0012-node-pressure.md
  put records/findings.md
  put docs/adr/2026-12-13-dated.md
  put docs/12-elsewhere.md
  gate --report
  hit N2.6 records/12-node-pressure.md
  hit N2.6 docs/adr/123-bar.md
  hit N2.6 docs/adr/00123-x.md
  miss N2.6 records/0012-node-pressure.md
  miss N2.6 records/findings.md
  miss N2.6 docs/adr/2026-12-13-dated.md
  miss N2.6 docs/12-elsewhere.md
}

# --- N4.1 and N4.3 ----------------------------------------------------------------------------------------------------------------
@test "N4.1: a make target starts with an area word or is a whole-system verb" {
  printf '%s\n' '.PHONY: help up gitops-up etcd-offsite-fetch test-unit frob etcd-snapshot Bad_Target verify fetch host-watch upgrade-talos scripts unit-test' \
    'up:' $'\t@true' 'gitops-up:' $'\t@true' 'frob:' $'\t@true' 'etcd-snapshot:' $'\t@true' 'Bad_Target:' $'\t@true' >"${R}/Makefile"
  git -C "${R}" add -- Makefile
  gate --report
  hit N4.1 Makefile:frob
  hit N4.1 Makefile:Bad_Target
  hit N4.1 Makefile:verify
  hit N4.1 Makefile:fetch
  hit N4.1 Makefile:scripts
  hit N4.1 Makefile:upgrade-talos
  hit N4.1 Makefile:unit-test
  miss N4.1 Makefile:etcd-snapshot
  miss N4.1 Makefile:host-watch
  miss N4.1 Makefile:up
  miss N4.1 Makefile:gitops-up
  miss N4.1 Makefile:etcd-offsite-fetch
  miss N4.1 Makefile:help
}

@test "N4.1: the first segment of scripts/*.sh and scripts/check/*.sh is an area word or a whole-system verb; lib and .py are not read" {
  put scripts/gitops.sh
  put scripts/up.sh
  put scripts/check/render.sh
  git -C "${R}" add -- scripts/check/names.sh
  put scripts/frob.sh
  put scripts/check/odd-thing.sh
  put scripts/redact.sh
  put scripts/lib/frob-lib.sh
  put scripts/frob_tool.py
  gate --report
  hit N4.1 scripts/frob.sh
  hit N4.1 scripts/check/odd-thing.sh
  hit N4.1 scripts/redact.sh
  miss N4.1 scripts/gitops.sh
  miss N4.1 scripts/up.sh
  miss N4.1 scripts/check/render.sh
  miss N4.1 scripts/check/names.sh
  miss N4.1 scripts/lib/frob-lib.sh
  miss N4.1 scripts/frob_tool.py
}

@test "N4.1: without an 'Area words:' line the gate exits 2" {
  sed -i '/^Area words:/d' "${R}/NAMING.md"
  gate --report
  [ "${status}" -eq 2 ]
  grep -q 'Area words:' <<<"${stderr}"
}

@test "N4.3: test-<suite> is reported, <suite>-test is not" {
  printf '%s\n' '.PHONY: test-unit unit-test' >"${R}/Makefile"
  git -C "${R}" add -- Makefile
  gate --report
  hit N4.3 Makefile:test-unit
  miss N4.3 Makefile:unit-test
}

# --- N8.2 ----------------------------------------------------------------------------------------------------------------------------
@test "N8.2: workflow file names and job ids are kebab-case; ci-ok is named CI OK" {
  put .github/workflows/Bad_Name.yml $'name: x\njobs:\n  Build_It:\n    name: y\n  plan-apps:\n    name: z'
  put .github/workflows/ci.yml $'name: CI\njobs:\n  ci-ok:\n    name: CI passes'
  gate --report
  hit N8.2 .github/workflows/Bad_Name.yml
  hit N8.2 .github/workflows/Bad_Name.yml:Build_It
  miss N8.2 .github/workflows/Bad_Name.yml:plan-apps
  hit N8.2 .github/workflows/ci.yml:ci-ok
}

@test "N8.2: a conforming ci.yml is clean, and a ci.yml without ci-ok is reported" {
  put .github/workflows/ci.yml $'name: CI\njobs:\n  build:\n    name: Build\n  ci-ok:\n    name: CI OK\n    needs: [build]'
  gate --report
  [ "${status}" -eq 0 ]
  miss N8.2 .github/workflows/ci.yml:ci-ok
  put .github/workflows/ci.yml $'name: CI\njobs:\n  build:\n    name: Build'
  gate --report
  hit N8.2 .github/workflows/ci.yml:ci-ok
}

# --- N3.3, N3.4, N3.6 and N3.8 ------------------------------------------------------------------------------------------------------
@test "N3.3: a name under a prefix a tool reserves is reported unless it is documented" {
  put scripts/a.sh "$(
    cat <<'EOS'
: "${HELM_THING:=x}"
TF_LOG=1 cmd
TF_VAR_x=1 tofu plan
TF_WEIRD=1 tofu plan
export KUBECONFIG=/x
EOS
  )"
  gate --report
  hit N3.3 scripts/a.sh:HELM_THING
  hit N3.3 scripts/a.sh:TF_WEIRD
  miss N3.3 scripts/a.sh:TF_LOG
  miss N3.3 scripts/a.sh:TF_VAR_x
  miss N3.3 scripts/a.sh:KUBECONFIG
}

@test "N3.4 (1): a name we export or default needs ORRERY_; the documented and shared names pass; here-documents are skipped" {
  put scripts/a.sh "$(
    cat <<'EOS'
export FOO_BAR=1
export ORRERY_OK=1 DRY_RUN=1 KUBECONFIG=/x
PLAIN_GLOBAL=1
cat <<'EOT'
export IN_HEREDOC=1
EOT
local_var=1
EOS
  )"
  put Makefile $'export MAKE_KNOB := 1\nexport TF_PLUGIN_CACHE_DIR := x\nMAKE_DEFAULT ?= 1\nup:\n\t@true'
  gate --report
  hit N3.4 scripts/a.sh:FOO_BAR
  miss N3.4 scripts/a.sh:ORRERY_OK
  miss N3.4 scripts/a.sh:DRY_RUN
  miss N3.4 scripts/a.sh:PLAIN_GLOBAL
  miss N3.4 scripts/a.sh:IN_HEREDOC
  hit N3.4 Makefile:MAKE_KNOB
  hit N3.4 Makefile:MAKE_DEFAULT
  miss N3.4 Makefile:TF_PLUGIN_CACHE_DIR
}

@test "N3.4 (2): a prefix on a tool call is plumbing and is skipped; a prefix on one of our scripts is an interface and is reported" {
  put scripts/a.sh "$(
    cat <<'EOS'
OTHER_NAME=1 cmd
YQ_VAR=1 yq x
OURS_VAR=1 "${here}/addons.sh" x
OURS_TWO=1 scripts/x.sh
OURS_THREE=1 "${ROOT}/scripts/x.sh"
echo "x"; LATE_NAME=1 cmd
EOS
  )"
  put Makefile $'up:\n\t@SHARED_X=1 cmd\n\t@SHARED_Y=1 scripts/x.sh'
  gate --report
  miss N3.4 scripts/a.sh:OTHER_NAME
  miss N3.4 scripts/a.sh:LATE_NAME
  miss N3.4 scripts/a.sh:YQ_VAR
  hit N3.4 scripts/a.sh:OURS_VAR
  hit N3.4 scripts/a.sh:OURS_TWO
  hit N3.4 scripts/a.sh:OURS_THREE
  miss N3.4 Makefile:SHARED_X
  hit N3.4 Makefile:SHARED_Y
}

@test "N3.4 (3): a workflow env name is reported only when a script reads it" {
  put scripts/reader.sh 'echo "${WF_READ}"'
  put .github/workflows/w.yml $'jobs:\n  a:\n    steps:\n      - run: x\n        env:\n          WF_VAR: 1\n          WF_READ: 1\n          ORRERY_WF: 1\n        name: n'
  gate --report
  miss N3.4 .github/workflows/w.yml:WF_VAR
  hit N3.4 .github/workflows/w.yml:WF_READ
  miss N3.4 .github/workflows/w.yml:ORRERY_WF
}

@test "N3.8 and N3.6: an environment name ending _TIMEOUT, or ENABLE_ / DISABLE_ / _ENABLE / _ON, is reported; NO_COLOR and _SECONDS, _ENABLED are not" {
  put scripts/e.sh "$(
    cat <<'EOS'
export ORRERY_WAIT_TIMEOUT=1
export ORRERY_WAIT_TIMEOUT_SECONDS=1
export ORRERY_ENABLE_FOO=1
export ORRERY_DISABLE_BAR=1
export ORRERY_FOO_ON=1
export ORRERY_FOO_ENABLE=1
export ORRERY_FOO_ENABLED=1
export NO_COLOR=1
EOS
  )"
  gate --report
  hit N3.8 scripts/e.sh:ORRERY_WAIT_TIMEOUT
  hit N3.6 scripts/e.sh:ORRERY_ENABLE_FOO
  hit N3.6 scripts/e.sh:ORRERY_DISABLE_BAR
  hit N3.6 scripts/e.sh:ORRERY_FOO_ON
  hit N3.6 scripts/e.sh:ORRERY_FOO_ENABLE
  miss N3.8 scripts/e.sh:ORRERY_WAIT_TIMEOUT_SECONDS
  miss N3.6 scripts/e.sh:ORRERY_FOO_ENABLED
  miss N3.6 scripts/e.sh:NO_COLOR
}

@test "N3.4 (4): a read written with a default or test form of an UPPER name nobody assigns is reported; assigned, tool and platform names are not" {
  put scripts/a.sh "$(
    cat <<'EOS'
a="${READ_DEFAULT:-x}"
b="${READ_UNSET-x}"
c="${READ_REQUIRED:?set it}"
d="${READ_ALT:+x}"
e="${READ_ASSIGN:=x}"
[[ -n "${READ_TEST}" ]] && echo yes
[[ -z "${READ_ZTEST:-}" ]] && echo no
f="${ORRERY_FINE:-x}"
g="${KUBECONFIG:-x}${HOME:-x}${XDG_STATE_HOME:-x}${GITHUB_SHA:-x}${TF_VAR_a:-x}${BATS_TMPDIR:-x}${OS_AUTH_URL:-x}${CI:-}${LC_ALL:-}${NO_COLOR:-}"
OWN_ASSIGNED=1
h="${OWN_ASSIGNED:-x}${COMMON_ASSIGNED:-x}"
SELF_DEFAULT="${SELF_DEFAULT:-x}"
cat <<'EOT'
${IN_HEREDOC:-x}
EOT
# ${IN_COMMENT:-x}
EOS
  )"
  printf 'COMMON_ASSIGNED=1\n' >>"${R}/scripts/lib/common.sh"
  git -C "${R}" add -- scripts/lib/common.sh
  gate --report
  hit N3.4 scripts/a.sh:READ_DEFAULT
  hit N3.4 scripts/a.sh:READ_UNSET
  hit N3.4 scripts/a.sh:READ_REQUIRED
  hit N3.4 scripts/a.sh:READ_ALT
  hit N3.4 scripts/a.sh:READ_ASSIGN
  hit N3.4 scripts/a.sh:READ_TEST
  hit N3.4 scripts/a.sh:READ_ZTEST
  hit N3.4 scripts/a.sh:SELF_DEFAULT
  miss N3.4 scripts/a.sh:ORRERY_FINE
  miss N3.4 scripts/a.sh:KUBECONFIG
  miss N3.4 scripts/a.sh:HOME
  miss N3.4 scripts/a.sh:XDG_STATE_HOME
  miss N3.4 scripts/a.sh:GITHUB_SHA
  miss N3.4 scripts/a.sh:TF_VAR_a
  miss N3.4 scripts/a.sh:BATS_TMPDIR
  miss N3.4 scripts/a.sh:OS_AUTH_URL
  miss N3.4 scripts/a.sh:CI
  miss N3.4 scripts/a.sh:LC_ALL
  miss N3.4 scripts/a.sh:NO_COLOR
  miss N3.4 scripts/a.sh:OWN_ASSIGNED
  miss N3.4 scripts/a.sh:COMMON_ASSIGNED
  miss N3.4 scripts/a.sh:IN_HEREDOC
  miss N3.4 scripts/a.sh:IN_COMMENT
}

@test "N3.8: an environment read whose default is a whole number ends in a unit; other defaults and the units are not reported" {
  put scripts/n.sh "$(
    cat <<'EOS'
a="${ORRERY_WAIT:-30}"
b="${ORRERY_WAIT_SECONDS:-30}"
c="${ORRERY_AGE_DAYS:-3}${ORRERY_FREE_GIB:-4}${ORRERY_RAM_MIB:-5}${ORRERY_FILL_PERCENT:-6}${ORRERY_RESTORE_TRIES:-7}${ORRERY_ROW_COUNT:-8}"
d="${ORRERY_NAME:-abc}${ORRERY_PATH:-${HOME}/x}${ORRERY_EMPTY:-}"
e="${ORRERY_SWITCH_ENABLED:-1}"
f="${ORRERY_NUM-12}"
EOS
  )"
  gate --report
  hit N3.8 scripts/n.sh:ORRERY_WAIT
  hit N3.8 scripts/n.sh:ORRERY_NUM
  miss N3.8 scripts/n.sh:ORRERY_WAIT_SECONDS
  miss N3.8 scripts/n.sh:ORRERY_AGE_DAYS
  miss N3.8 scripts/n.sh:ORRERY_FREE_GIB
  miss N3.8 scripts/n.sh:ORRERY_RAM_MIB
  miss N3.8 scripts/n.sh:ORRERY_FILL_PERCENT
  miss N3.8 scripts/n.sh:ORRERY_RESTORE_TRIES
  miss N3.8 scripts/n.sh:ORRERY_ROW_COUNT
  miss N3.8 scripts/n.sh:ORRERY_NAME
  miss N3.8 scripts/n.sh:ORRERY_PATH
  miss N3.8 scripts/n.sh:ORRERY_EMPTY
  miss N3.8 scripts/n.sh:ORRERY_SWITCH_ENABLED
}

# --- N5.3, N5.4, N5.5 and N1 ---------------------------------------------------------------------------------------------------------
@test "N5.4 and N5.5 (old names): do_ and require_ functions, KC and KCFG" {
  put scripts/b.sh "$(
    cat <<'EOS'
do_thing() { :; }
cmd_thing() { :; }
require_it() { :; }
need_it() { :; }
KC=/x
KCFG+=(a)
KEEP=1
EOS
  )"
  gate --report
  hit N5.4 scripts/b.sh:do_thing
  hit N5.4 scripts/b.sh:require_it
  miss N5.4 scripts/b.sh:cmd_thing
  miss N5.4 scripts/b.sh:need_it
  hit N5.5 scripts/b.sh:KC
  hit N5.5 scripts/b.sh:KCFG
  miss N5.5 scripts/b.sh:KEEP
}

@test "N5.5: KEY=value inside a quoted message is not an assignment, a bare KEY=1 twice still is" {
  put scripts/c.sh $'echo "KEY=value is wrong"\ndie "KC=x is not a name"'
  put scripts/d.sh $'KEY=1\nKEY=2'
  gate --report
  miss N5.5 scripts/c.sh:KEY
  miss N5.5 scripts/c.sh:KC
  hit N5.5 scripts/d.sh:KEY
}

@test "N5.3: a library function is <lib>::<name> or _<lib>::<name>, the lib being the stem with - as _; common.sh stays flat" {
  put scripts/lib/my-lib.sh $'my_lib::public() { :; }\n_my_lib::private() { :; }\nbad_name() { :; }\n_hidden() { :; }\nother_lib::x() { :; }'
  printf 'flat_fn() { :; }\n' >>"${R}/scripts/lib/common.sh"
  git -C "${R}" add -- scripts/lib/common.sh
  gate --report
  hit N5.3 scripts/lib/my-lib.sh:bad_name
  hit N5.3 scripts/lib/my-lib.sh:_hidden
  hit N5.3 scripts/lib/my-lib.sh:other_lib::x
  miss N5.3 scripts/lib/my-lib.sh:my_lib::public
  miss N5.3 scripts/lib/my-lib.sh:_my_lib::private
  miss N5.3 scripts/lib/common.sh:flat_fn
}

@test "N5.5: a global assigned twice, or of one or two letters, is reported; a constant, a local and a one-command prefix are not" {
  put scripts/b.sh "$(
    cat <<'EOS'
COUNT=1
COUNT=2
LIST=()
LIST+=(a)
AB=1
ONCE=1
readonly CONST=1
local LOC=1
local LOC=2
PFX=1 cmd
PFX=2 cmd
cat <<'EOT'
HD=1
HD=2
EOT
EOS
  )"
  gate --report
  hit N5.5 scripts/b.sh:COUNT
  hit N5.5 scripts/b.sh:LIST
  hit N5.5 scripts/b.sh:AB
  grep -q 'N5.5 scripts/b.sh:COUNT: a global that changes is lower_snake' <<<"${output}"
  miss N5.5 scripts/b.sh:ONCE
  miss N5.5 scripts/b.sh:CONST
  miss N5.5 scripts/b.sh:LOC
  miss N5.5 scripts/b.sh:PFX
  miss N5.5 scripts/b.sh:HD
}

@test "N1: a Not word of the table, in a function, file or target; verify and teardown (a Write word and a docs category) are not" {
  put scripts/d.sh $'scrub_all() { :; }\nmask() { :; }\nverify_sig() { :; }'
  put scripts/scrub-it.sh
  put docs/operations/teardown.md
  printf '%s\n' 'teardown:' $'\t@true' >"${R}/Makefile"
  git -C "${R}" add -- Makefile
  gate --report
  hit N1 scripts/d.sh:scrub_all
  hit N1 scripts/d.sh:mask
  miss N1 scripts/d.sh:verify_sig
  hit N1 scripts/scrub-it.sh
  miss N1 docs/operations/teardown.md
  hit N1 Makefile:teardown
}

@test "N1: the runbook categories of N10.1 are not reported, a teardown make target and a 'Not' word in another doc still are; 'as target names' scopes create, delete and teardown to targets" {
  put docs/operations/setup.md
  put docs/operations/teardown.md
  put docs/operations/deploy.md
  put docs/setup.md
  put scripts/h.sh $'delete_it() { :; }\nsetup_it() { :; }'
  printf '%s\n' 'teardown:' $'\t@true' >"${R}/Makefile"
  git -C "${R}" add -- Makefile
  gate --report
  miss N1 docs/operations/setup.md
  miss N1 docs/operations/teardown.md
  miss N1 docs/operations/deploy.md
  hit N1 docs/setup.md
  hit N1 Makefile:teardown
  hit N1 scripts/h.sh:setup_it
  miss N1 scripts/h.sh:delete_it
}

@test "N1: a lowercase entry is a whole segment, an UPPER_SNAKE entry a whole variable name, other entries are not machine-checked" {
  put scripts/g.sh $'get_it() { :; }\nbudget() { :; }\nROOT=1\nMY_ROOT=1\nPROJECT_ROOT=1\nPREFIX_ROOT=1\nexempt_fn() { :; }'
  sed -i 's/^| test double |/| a widget | `frob` | `gizmo`, `<X>_zed`, `has space`, `PROJECT_ROOT` (except `exempt`) |\n| test double |/' "${R}/NAMING.md"
  gate --report
  hit N1 scripts/g.sh:get_it
  miss N1 scripts/g.sh:budget
  hit N1 scripts/g.sh:ROOT
  miss N1 scripts/g.sh:MY_ROOT
  hit N1 scripts/g.sh:PROJECT_ROOT
  miss N1 scripts/g.sh:PREFIX_ROOT
  miss N1 scripts/g.sh:exempt_fn
  put scripts/zed-run.sh
  put scripts/space-run.sh
  put scripts/gizmo-run.sh
  gate --report
  hit N1 scripts/gizmo-run.sh
  miss N1 scripts/zed-run.sh
  miss N1 scripts/space-run.sh
}

@test "N1: the word list follows the table in NAMING.md" {
  put scripts/gizmo-run.sh
  put scripts/e.sh 'doohickey_x() { :; }'
  gate --report
  miss N1 scripts/gizmo-run.sh
  miss N1 scripts/e.sh:doohickey_x
  sed -i 's/^| test double |/| a widget | `frob` | `gizmo`, `doohickey` |\n| test double |/' "${R}/NAMING.md"
  gate --report
  hit N1 scripts/gizmo-run.sh
  hit N1 scripts/e.sh:doohickey_x
}

# --- N6.1, N7.3, N11.4 --------------------------------------------------------------------------------------------------------------------
@test "N6.1: OpenTofu identifiers are snake_case" {
  put machines/main.tf "$(
    cat <<'EOS'
resource "libvirt_volume" "Data-Disk" {}
resource "libvirt_network" "this" {}
data "talos_x" "my-data" {}
variable "node_count" {}
variable "nodeCount" {}
output "out-put" {}
module "state-backend" {}
locals {
  good_one = 1
  bad-one  = { inner-key = 1 }
}
EOS
  )"
  gate --report
  hit N6.1 'machines/main.tf:resource.libvirt_volume.Data-Disk'
  hit N6.1 'machines/main.tf:data.talos_x.my-data'
  hit N6.1 machines/main.tf:variable.nodeCount
  hit N6.1 machines/main.tf:output.out-put
  hit N6.1 machines/main.tf:module.state-backend
  hit N6.1 machines/main.tf:locals.bad-one
  miss N6.1 machines/main.tf:resource.libvirt_network.this
  miss N6.1 machines/main.tf:variable.node_count
  miss N6.1 machines/main.tf:locals.good_one
  miss N6.1 machines/main.tf:locals.inner-key
}

@test "N7.3: our own label prefix is lodestar-platform.github.io/; upstream prefixes are not ours" {
  put gitops/x.yaml $'metadata:\n  labels:\n    orrery.io/role: a\n    lodestar-platform.github.io/role: b\n    app.kubernetes.io/name: c\n    cilium.io/policy: d\n    argocd.argoproj.io/sync: e'
  gate --report
  hit N7.3 gitops/x.yaml:orrery.io/role
  miss N7.3 gitops/x.yaml:lodestar-platform.github.io/role
  miss N7.3 gitops/x.yaml:app.kubernetes.io/name
  miss N7.3 gitops/x.yaml:cilium.io/policy
  miss N7.3 gitops/x.yaml:argocd.argoproj.io/sync
}

@test "N11.4: fixture cases are pass- and fail-, not ok, bad, fits and the like" {
  put tests/fixtures/capacity/fits/nodes.json
  put tests/fixtures/requests/ok.yaml
  put tests/fixtures/requests/bad.yaml
  put tests/fixtures/capacity/pass-fits/nodes.json
  put tests/fixtures/requests/fail-no-limits.yaml
  gate --report
  hit N11.4 tests/fixtures/capacity/fits
  hit N11.4 tests/fixtures/requests/ok.yaml
  hit N11.4 tests/fixtures/requests/bad.yaml
  miss N11.4 tests/fixtures/capacity/pass-fits
  miss N11.4 tests/fixtures/requests/fail-no-limits.yaml
}

@test "N3.8, N6.3 and N6.6: OpenTofu variable names, and where the blocks live" {
  put machines/variables.tf $'variable "boot_timeout" {}\nvariable "boot_timeout_seconds" {}\nvariable "enable_x" {}\nvariable "x_enabled" {}'
  put machines/versions.tf 'terraform {}'
  put talos/terraform.tf 'terraform {}'
  put talos/main.tf $'variable "stray" {}\noutput "stray_out" {}'
  put talos/outputs.tf 'output "fine" {}'
  gate --report
  hit N3.8 machines/variables.tf:variable.boot_timeout
  hit N6.3 machines/variables.tf:variable.enable_x
  miss N3.8 machines/variables.tf:variable.boot_timeout_seconds
  miss N6.3 machines/variables.tf:variable.x_enabled
  miss N6.6 machines/variables.tf:variable.x_enabled
  hit N6.6 machines/versions.tf
  miss N6.6 talos/terraform.tf
  hit N6.6 talos/main.tf:variable.stray
  hit N6.6 talos/main.tf:output.stray_out
  miss N6.6 talos/outputs.tf:output.fine
}

# --- N17 and naming-sync -------------------------------------------------------------------------------------------------------------
@test "N17: an untouched shared part passes; an edit by hand, or a missing line 1, is reported" {
  gate --report
  miss N17 NAMING.md
  sed -i 's/The ecosystem wins/The ecosystem loses/' "${R}/NAMING.md"
  gate --report
  hit N17 NAMING.md
  grep -q "shared part was edited by hand; run make naming-sync" <<<"${output}"
  cp "${ROOT}/NAMING.md" "${R}/NAMING.md"
  sed -i 1d "${R}/NAMING.md"
  gate --report
  hit N17 NAMING.md
}

# source SRC VERSION: a source file in the planning shape (no line 1 header, a **Version X.Y.Z** line) with a new shared body.
planning_source() {
  printf '%s\n' '# Lodestar naming convention' '' "**Version $2**, approved" '' '<!-- naming:shared:start -->' '' '## How to read it' '' 'a new body' '' '<!-- naming:shared:end -->' '' '## 18. This repository' >"$1"
}
sync() { run --separate-stderr "${R}/scripts/naming-sync.sh" "$@"; }

@test "naming-sync --check: the same shared part exits 0; a different one exits 1 naming both versions and changes nothing" {
  cp "${R}/NAMING.md" "${BATS_TEST_TMPDIR}/same.md"
  sync --check --from "${BATS_TEST_TMPDIR}/same.md"
  [ "${status}" -eq 0 ]
  # The fake source's version is one no real convention has, and the current one is read from line 1, so a version bump never breaks this test.
  local cur
  cur=$(sed -n '1s/^<!-- lodestar-naming \([0-9.]*\) .*/\1/p' "${R}/NAMING.md")
  [ -n "${cur}" ]
  planning_source "${BATS_TEST_TMPDIR}/new.md" 9.9.0
  cp "${R}/NAMING.md" "${BATS_TEST_TMPDIR}/before.md"
  sync --check --from "${BATS_TEST_TMPDIR}/new.md"
  [ "${status}" -eq 1 ]
  grep -q -F "${cur}" <<<"${stderr}"
  grep -q '9.9.0' <<<"${stderr}"
  cmp "${R}/NAMING.md" "${BATS_TEST_TMPDIR}/before.md"
}

@test "naming-sync: a source without both markers exits 2" {
  printf '%s\n' '# no markers' '<!-- naming:shared:start -->' >"${BATS_TEST_TMPDIR}/bad.md"
  sync --from "${BATS_TEST_TMPDIR}/bad.md"
  [ "${status}" -eq 2 ]
  sync --check --from "${BATS_TEST_TMPDIR}/bad.md"
  [ "${status}" -eq 2 ]
}

@test "naming-sync: it replaces the shared part, keeps this repository's section, rewrites line 1, and the gate accepts the result" {
  planning_source "${BATS_TEST_TMPDIR}/new.md" 9.9.0
  sync --from "${BATS_TEST_TMPDIR}/new.md"
  [ "${status}" -eq 0 ]
  grep -qx 'a new body' "${R}/NAMING.md"
  run ! grep -q 'The ecosystem wins' "${R}/NAMING.md"
  grep -qx '## This repository' "${R}/NAMING.md"
  grep -q '^Area words:' "${R}/NAMING.md"
  want="$(printf '%s\n' '' '## How to read it' '' 'a new body' '' | sha256sum | cut -d' ' -f1)"
  [ "$(head -n 1 "${R}/NAMING.md")" = "<!-- lodestar-naming 9.9.0 sha256=${want} -->" ]
  sync --check --from "${BATS_TEST_TMPDIR}/new.md"
  [ "${status}" -eq 0 ]
  gate --report
  miss N17 NAMING.md
}

@test "naming-sync: -h follows help_common; make naming-sync passes FROM as --from" {
  sync --help
  [ "${status}" -eq 0 ]
  grep -q '^Usage: scripts/naming-sync.sh \[--from FILE|URL\] \[--check\]' <<<"${output}"
  grep -q '^Common options:' <<<"${output}"
  run make -n -C "${ROOT}" naming-sync FROM=/some/file.md
  [ "${status}" -eq 0 ]
  grep -qF 'scripts/naming-sync.sh --from "/some/file.md"' <<<"${output}"
  run make -n -C "${ROOT}" naming-sync "FROM=/some dir/file.md"
  grep -qF 'scripts/naming-sync.sh --from "/some dir/file.md"' <<<"${output}"
  run make -n -C "${ROOT}" naming-sync
  grep -qx '.*scripts/naming-sync.sh ' <<<"${output}" || grep -q 'scripts/naming-sync.sh *$' <<<"${output}"
}

# --- the exceptions file -----------------------------------------------------------------------------------------------------------
@test "exceptions: a match (exact or glob) silences the violation, comments and blank lines are allowed" {
  put docs/Foo_bar.md
  put docs/Foo_baz.md
  put tools/naming-exceptions.txt $'# a comment\n\nN2.4 docs/Foo_bar.md  # upstream name, not ours\nN2.4 docs/Foo_b*.md  # a glob'
  gate
  [ "${status}" -eq 0 ]
  grep -qx 'names: 0 violations, 2 excepted (blocking)' <<<"${output}"
}

@test "exceptions: a rule must match too" {
  put docs/Foo_bar.md
  put tools/naming-exceptions.txt 'N2.7 docs/Foo_bar.md  # wrong rule'
  gate --report
  [ "${status}" -eq 1 ]
  hit N2.4 docs/Foo_bar.md
  grep -q 'stale exception, N2.7 docs/Foo_bar.md matches no violation' <<<"${stderr}"
}

@test "exceptions: a stale line exits 1, in both modes" {
  put scripts/probe-it.sh
  put tools/naming-exceptions.txt 'N2.4 scripts/gone.sh  # was renamed'
  gate
  [ "${status}" -eq 1 ]
  grep -q 'tools/naming-exceptions.txt:1: stale exception' <<<"${stderr}"
  gate --report
  [ "${status}" -eq 1 ]
}

@test "exceptions: a line without a reason, or without a subject, is malformed and exits 1, in both modes" {
  put docs/Foo_bar.md
  put tools/naming-exceptions.txt $'N2.4 docs/Foo_bar.md\nN2.4  # no subject\nN2.4 docs/Foo_bar.md #'
  gate --report
  [ "${status}" -eq 1 ]
  grep -q 'naming-exceptions.txt:1: malformed' <<<"${stderr}"
  grep -q 'naming-exceptions.txt:2: malformed' <<<"${stderr}"
  grep -q 'naming-exceptions.txt:3: malformed' <<<"${stderr}"
  gate
  [ "${status}" -eq 1 ]
}

@test "the gate prints no expanded home path" {
  put scripts/probe-it.sh
  gate --report
  [ "${status}" -eq 0 ]
  run ! grep -qF "${HOME}" <<<"${output}${stderr}"
}

@test "make scripts-check runs the names gate in blocking mode" {
  cd "${BATS_TEST_DIRNAME}/.."
  run make -n scripts-check
  [ "${status}" -eq 0 ]
  grep -qx 'scripts/check/names.sh' <<<"${output}"
  run ! grep -q 'names.sh --report' <<<"${output}"
}

@test "N5.2: a function in a script is snake_case; N5.6: a long option is kebab-case" {
  put scripts/f.sh "$(
    cat <<'EOS'
doThing() { :; }
do_other_thing() { :; }
_private_one() { :; }
function Bad_Mix() { :; }
EOS
  )"
  put scripts/g.sh "$(
    cat <<'EOS'
script_opt() {
  case "$1" in
    --good-option) : ;;
    --bad_option | -b) : ;;
    --badOption=*) : ;;
    --ok-too|--Also) : ;;
    --) : ;;
    *) return 1 ;;
  esac
}
EOS
  )"
  put scripts/check/h.sh $'fine_check() { :; }\ncheckIt() { :; }'
  gate --report
  hit N5.2 scripts/f.sh:doThing
  hit N5.2 scripts/f.sh:Bad_Mix
  hit N5.2 scripts/check/h.sh:checkIt
  miss N5.2 scripts/f.sh:_private_one
  miss N5.2 scripts/check/h.sh:fine_check
  hit N5.6 scripts/g.sh:--bad_option
  hit N5.6 scripts/g.sh:--badOption
  hit N5.6 scripts/g.sh:--Also
  miss N5.6 scripts/g.sh:--good-option
  miss N5.6 scripts/g.sh:--ok-too
  miss N5.6 scripts/g.sh:--
}
