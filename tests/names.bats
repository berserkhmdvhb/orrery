#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0
load lib/stub-path

# scripts/check/names.sh, the names gate (NAMING.md section 13). Each test builds a scratch git repository in BATS_TEST_TMPDIR, copies scripts/ and
# NAMING.md into it (so ORRERY_ROOT is the scratch repository) and tracks only the files the test names: the gate reads git ls-files.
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
  put scripts/good-name.sh
  put README.md
  put docs/operations/teardown.md
  gate
  [ "${status}" -eq 0 ]
  grep -qx 'names: 0 violations, 0 excepted (blocking)' <<<"${output}"
  gate --report
  [ "${status}" -eq 0 ]
}

@test "--report lists the violations and exits 0; without it the gate exits 1" {
  put scripts/Bad_Name.sh
  gate --report
  [ "${status}" -eq 0 ]
  hit R4 scripts/Bad_Name.sh
  grep -qx 'names: 1 violations, 0 excepted (report only)' <<<"${output}"
  gate
  [ "${status}" -eq 1 ]
  hit R4 scripts/Bad_Name.sh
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

# --- R4 and R7 ---------------------------------------------------------------------------------------------------------------------
@test "R4: the case by extension; the ecosystem forms are built in" {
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
  put NAMING.md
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
  for f in scripts/foo_bar.sh tests/FooBar.bats docs/Some-Doc.md data/Camel.json machines/Main.tf scripts/foo-bar.py records/TEMPLATE.md; do hit R4 "${f}"; done
  for f in scripts/kebab-ok.sh tests/kebab-ok.bats docs/some-doc.md scripts/snake_ok.py README.md NAMING.md CHANGELOG.md docs/operations/README.md Makefile .gitignore addons/cilium/Chart.yaml gitops/values.prod.yaml talos/cilium.tftest.hcl records/12-node-pressure.md docs/2026-12-13-some-plan.md; do miss R4 "${f}"; done
}

@test "R7: -ovh and -laptop before the extension are reported; <name>.<env>.<ext> and a directory are not" {
  put nodes-ovh.json
  put network/hosts-laptop.json
  put scripts/preflight-ovh.sh
  put nodes.ovh.json
  put talos/patches/ovh/cluster.yaml
  put scripts/ovh-check.sh
  gate --report
  hit R7 nodes-ovh.json
  hit R7 network/hosts-laptop.json
  hit R7 scripts/preflight-ovh.sh
  miss R7 nodes.ovh.json
  miss R7 talos/patches/ovh/cluster.yaml
  miss R7 scripts/ovh-check.sh
}

# --- M1 ----------------------------------------------------------------------------------------------------------------------------
@test "M1: a make target is two or more kebab-case segments, or a whole-system verb" {
  printf '%s\n' '.PHONY: help up gitops-up etcd-offsite-fetch test-unit frob etcd-snapshot Bad_Target verify fetch host-watch' \
    'up:' $'\t@true' 'gitops-up:' $'\t@true' 'frob:' $'\t@true' 'etcd-snapshot:' $'\t@true' 'Bad_Target:' $'\t@true' >"${R}/Makefile"
  git -C "${R}" add -- Makefile
  gate --report
  hit M1 Makefile:frob
  hit M1 Makefile:Bad_Target
  hit M1 Makefile:verify
  hit M1 Makefile:fetch
  miss M1 Makefile:etcd-snapshot
  miss M1 Makefile:host-watch
  miss M1 Makefile:up
  miss M1 Makefile:gitops-up
  miss M1 Makefile:etcd-offsite-fetch
  miss M1 Makefile:test-unit
  miss M1 Makefile:help
}

# --- G2 ----------------------------------------------------------------------------------------------------------------------------
@test "G2: workflow file names and job ids are kebab-case; ci-ok is named CI OK" {
  put .github/workflows/Bad_Name.yml $'name: x\njobs:\n  Build_It:\n    name: y\n  plan-apps:\n    name: z'
  put .github/workflows/ci.yml $'name: CI\njobs:\n  ci-ok:\n    name: CI passes'
  gate --report
  hit G2 .github/workflows/Bad_Name.yml
  hit G2 .github/workflows/Bad_Name.yml:Build_It
  miss G2 .github/workflows/Bad_Name.yml:plan-apps
  hit G2 .github/workflows/ci.yml:ci-ok
}

@test "G2: a conforming ci.yml is clean, and a ci.yml without ci-ok is reported" {
  put .github/workflows/ci.yml $'name: CI\njobs:\n  build:\n    name: Build\n  ci-ok:\n    name: CI OK\n    needs: [build]'
  gate --report
  [ "${status}" -eq 0 ]
  miss G2 .github/workflows/ci.yml:ci-ok
  put .github/workflows/ci.yml $'name: CI\njobs:\n  build:\n    name: Build'
  gate --report
  hit G2 .github/workflows/ci.yml:ci-ok
}

# --- E3 and E4 ---------------------------------------------------------------------------------------------------------------------
@test "E3 and E4: exported, defaulted and inline names (E4 skips a prefix on a tool); documented and ORRERY_ names pass; here-documents are skipped" {
  put scripts/a.sh "$(
    cat <<'EOS'
export FOO_BAR=1
: "${HELM_THING:=x}"
TF_LOG=1 cmd
TF_VAR_x=1 tofu plan
TF_WEIRD=1 tofu plan
export ORRERY_OK=1 DRY_RUN=1 KUBECONFIG=/x
OTHER_NAME=1 cmd
YQ_VAR=1 yq x
OURS_VAR=1 "${here}/addons.sh" x
OURS_TWO=1 scripts/x.sh
OURS_THREE=1 "${ROOT}/scripts/x.sh"
PLAIN_GLOBAL=1
cat <<'EOT'
export IN_HEREDOC=1
EOT
echo "x"; LATE_NAME=1 cmd
local_var=1
EOS
  )"
  put Makefile $'export MAKE_KNOB := 1\nexport TF_PLUGIN_CACHE_DIR := x\nMAKE_DEFAULT ?= 1\nup:\n\t@SHARED_X=1 cmd\n\t@SHARED_Y=1 scripts/x.sh'
  put scripts/reader.sh 'echo "${WF_READ}"'
  put .github/workflows/w.yml $'jobs:\n  a:\n    steps:\n      - run: x\n        env:\n          WF_VAR: 1\n          WF_READ: 1\n          ORRERY_WF: 1\n        name: n'
  gate --report
  hit E4 scripts/a.sh:FOO_BAR
  hit E3 scripts/a.sh:HELM_THING
  hit E3 scripts/a.sh:TF_WEIRD
  miss E4 scripts/a.sh:OTHER_NAME
  miss E4 scripts/a.sh:LATE_NAME
  miss E4 scripts/a.sh:YQ_VAR
  hit E4 scripts/a.sh:OURS_VAR
  hit E4 scripts/a.sh:OURS_TWO
  hit E4 scripts/a.sh:OURS_THREE
  miss E3 scripts/a.sh:TF_LOG
  miss E3 scripts/a.sh:TF_VAR_x
  miss E4 scripts/a.sh:ORRERY_OK
  miss E4 scripts/a.sh:DRY_RUN
  miss E3 scripts/a.sh:KUBECONFIG
  miss E4 scripts/a.sh:PLAIN_GLOBAL
  miss E4 scripts/a.sh:IN_HEREDOC
  hit E4 Makefile:MAKE_KNOB
  hit E4 Makefile:MAKE_DEFAULT
  miss E4 Makefile:SHARED_X
  hit E4 Makefile:SHARED_Y
  miss E3 Makefile:TF_PLUGIN_CACHE_DIR
  miss E4 .github/workflows/w.yml:WF_VAR
  hit E4 .github/workflows/w.yml:WF_READ
  miss E4 .github/workflows/w.yml:ORRERY_WF
}

# --- S-N and GLOSSARY ----------------------------------------------------------------------------------------------------------------
@test "S-N3, S-N4 and S-N2: do_ and require_ functions, old globals, a private library function without _" {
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
  put scripts/lib/zeta.sh $'helper_only() { :; }\n_private() { :; }\nshared_fn() { :; }'
  put scripts/c.sh 'shared_fn'
  gate --report
  hit S-N3 scripts/b.sh:do_thing
  hit S-N3 scripts/b.sh:require_it
  miss S-N3 scripts/b.sh:cmd_thing
  miss S-N3 scripts/b.sh:need_it
  hit S-N4 scripts/b.sh:KC
  hit S-N4 scripts/b.sh:KCFG
  miss S-N4 scripts/b.sh:KEEP
  hit S-N2 scripts/lib/zeta.sh:helper_only
  miss S-N2 scripts/lib/zeta.sh:_private
  miss S-N2 scripts/lib/zeta.sh:shared_fn
}

@test "GLOSSARY: a Not word in a function, file or target; verify and teardown (a Write word and a docs category) are not" {
  put scripts/d.sh $'scrub_all() { :; }\nmask() { :; }\nverify_sig() { :; }'
  put scripts/scrub-it.sh
  put docs/operations/teardown.md
  printf '%s\n' 'teardown:' $'\t@true' >"${R}/Makefile"
  git -C "${R}" add -- Makefile
  gate --report
  hit GLOSSARY scripts/d.sh:scrub_all
  hit GLOSSARY scripts/d.sh:mask
  miss GLOSSARY scripts/d.sh:verify_sig
  hit GLOSSARY scripts/scrub-it.sh
  miss GLOSSARY docs/operations/teardown.md
  hit GLOSSARY Makefile:teardown
}

@test "GLOSSARY: the word list follows the table in NAMING.md" {
  put scripts/gizmo-run.sh
  put scripts/e.sh 'doohickey_x() { :; }'
  gate --report
  miss GLOSSARY scripts/gizmo-run.sh
  miss GLOSSARY scripts/e.sh:doohickey_x
  sed -i 's/^| test double |/| a widget | `frob` | `gizmo`, `doohickey` |\n| test double |/' "${R}/NAMING.md"
  gate --report
  hit GLOSSARY scripts/gizmo-run.sh
  hit GLOSSARY scripts/e.sh:doohickey_x
}

# --- T1, K3, X4 --------------------------------------------------------------------------------------------------------------------
@test "T1: OpenTofu identifiers are snake_case" {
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
  hit T1 'machines/main.tf:resource.libvirt_volume.Data-Disk'
  hit T1 'machines/main.tf:data.talos_x.my-data'
  hit T1 machines/main.tf:variable.nodeCount
  hit T1 machines/main.tf:output.out-put
  hit T1 machines/main.tf:module.state-backend
  hit T1 machines/main.tf:locals.bad-one
  miss T1 machines/main.tf:resource.libvirt_network.this
  miss T1 machines/main.tf:variable.node_count
  miss T1 machines/main.tf:locals.good_one
  miss T1 machines/main.tf:locals.inner-key
}

@test "K3: our own label prefix is lodestar-platform.github.io/; upstream prefixes are not ours" {
  put gitops/x.yaml $'metadata:\n  labels:\n    orrery.io/role: a\n    lodestar-platform.github.io/role: b\n    app.kubernetes.io/name: c\n    cilium.io/policy: d\n    argocd.argoproj.io/sync: e'
  gate --report
  hit K3 gitops/x.yaml:orrery.io/role
  miss K3 gitops/x.yaml:lodestar-platform.github.io/role
  miss K3 gitops/x.yaml:app.kubernetes.io/name
  miss K3 gitops/x.yaml:cilium.io/policy
  miss K3 gitops/x.yaml:argocd.argoproj.io/sync
}

@test "X4: fixture cases are pass- and fail-, not ok, bad, fits and the like" {
  put tests/fixtures/capacity/fits/nodes.json
  put tests/fixtures/requests/ok.yaml
  put tests/fixtures/requests/bad.yaml
  put tests/fixtures/capacity/pass-fits/nodes.json
  put tests/fixtures/requests/fail-no-limits.yaml
  gate --report
  hit X4 tests/fixtures/capacity/fits
  hit X4 tests/fixtures/requests/ok.yaml
  hit X4 tests/fixtures/requests/bad.yaml
  miss X4 tests/fixtures/capacity/pass-fits
  miss X4 tests/fixtures/requests/fail-no-limits.yaml
}

# --- the exceptions file -----------------------------------------------------------------------------------------------------------
@test "exceptions: a match (exact or glob) silences the violation, comments and blank lines are allowed" {
  put scripts/Foo_bar.sh
  put scripts/Foo_baz.sh
  put tools/naming-exceptions.txt $'# a comment\n\nR4 scripts/Foo_bar.sh  # upstream name, not ours\nR4 scripts/Foo_b*.sh  # a glob'
  gate
  [ "${status}" -eq 0 ]
  grep -qx 'names: 0 violations, 2 excepted (blocking)' <<<"${output}"
}

@test "exceptions: a rule must match too" {
  put scripts/Foo_bar.sh
  put tools/naming-exceptions.txt 'R7 scripts/Foo_bar.sh  # wrong rule'
  gate --report
  [ "${status}" -eq 1 ]
  hit R4 scripts/Foo_bar.sh
  grep -q 'stale exception, R7 scripts/Foo_bar.sh matches no violation' <<<"${stderr}"
}

@test "exceptions: a stale line exits 1, in both modes" {
  put scripts/good-name.sh
  put tools/naming-exceptions.txt 'R4 scripts/gone.sh  # was renamed'
  gate
  [ "${status}" -eq 1 ]
  grep -q 'tools/naming-exceptions.txt:1: stale exception' <<<"${stderr}"
  gate --report
  [ "${status}" -eq 1 ]
}

@test "exceptions: a line without a reason, or without a subject, is malformed and exits 1, in both modes" {
  put scripts/Foo_bar.sh
  put tools/naming-exceptions.txt $'R4 scripts/Foo_bar.sh\nR4  # no subject\nR4 scripts/Foo_bar.sh #'
  gate --report
  [ "${status}" -eq 1 ]
  grep -q 'naming-exceptions.txt:1: malformed' <<<"${stderr}"
  grep -q 'naming-exceptions.txt:2: malformed' <<<"${stderr}"
  grep -q 'naming-exceptions.txt:3: malformed' <<<"${stderr}"
  gate
  [ "${status}" -eq 1 ]
}

@test "the gate prints no expanded home path" {
  put scripts/good-name.sh
  gate --report
  [ "${status}" -eq 0 ]
  run ! grep -qF "${HOME}" <<<"${output}${stderr}"
}
