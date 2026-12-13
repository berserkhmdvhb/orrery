# NAMING.md

How names are written in orrery: files, variables, make targets, functions, OpenTofu, Kubernetes, GitHub, tests. It is the Lodestar naming convention, version 1, approved by the owner on 2026-12-13. Sections 0 to 13 are shared word for word with every Lodestar repository; "This repository" is orrery's own.

## This repository

- **Prefix:** every knob the scripts read from the environment starts with `ORRERY_` (E4). `DRY_RUN` and `NO_COLOR` are the two shared bare names.
- **Environments:** `laptop` (the default) and `ovh`, chosen by `ORRERY_ENV`.
- **System name** in cloud resource names and tags: `orrery`.
- **Our own Kubernetes label prefix:** `lodestar-platform.github.io/` (K3).
- **New names follow this file now.** Existing names that differ move in hardening Task 10, after Task 9. Until then, do not copy these patterns:
  - `do_<verb>` handlers (use `cmd_<verb>`);
  - `mask` and `scrub` (use `redact`);
  - one- and two-letter globals (`KC`, `KCFG`, `TC`);
  - `require_lab` and `require_laptop` (they become `need_*`);
  - `-ovh` file suffixes (use `.ovh.`);
  - `ORRERY_NODES` (it becomes `ORRERY_NODES_FILE`);
  - fixture cases `ok` and `bad` (use `pass-` and `fail-`);
  - the namespace `gateway-system`, the label prefix `orrery.io/` and the tag `orrery=lab` (they change at the next rebuild).
- **Exceptions:** `tools/naming-exceptions.txt`, which comes with the names check. Upstream names are never exceptions; they are not ours (see "How to read it").

## How to read it

- **The ecosystem wins.** When a language, tool or platform defines a name form
  (PEP 8, HCL identifiers, Kubernetes DNS names, Helm's best practices, GitHub's
  community files), we follow it. These rules fill the gaps and pick one form
  where the ecosystem allows several. So `pins-refresh.sh` beside
  `pins_refresh.py` is correct, not drift.
- **Upstream names are not ours.** A chart's values keys, an upstream
  namespace, a tool's environment variable, an upstream image tag keep their
  form.
- **One concept, one word** (section 1). Most of the drift the inventory found
  was one concept under two or three words.
- **New names follow it now.** Existing names move per the rename plan, by risk
  class: internal names freely, interfaces with a deprecation alias, OpenTofu
  addresses with `moved` blocks, live names only at a rebuild or with the
  owner's go.

## 0. Case forms

| Form | Used for |
|---|---|
| `kebab-case` | file and directory names (except Python), make targets, CLI flags, Kubernetes object names, workflow files, branch slugs, GitHub repository names, cloud resource names |
| `snake_case` | Python files, functions and variables; shell functions and local variables; OpenTofu identifiers; `tftest` run names |
| `UPPER_SNAKE` | environment variables, make variables, shell globals and constants, GitHub secrets and variables |
| `camelCase` | Helm values keys, JSON/YAML keys of our own config read by JavaScript |
| `PascalCase` | Python classes, test classes, Astro/React components |

Directory names: one lowercase word when one word says it, else kebab-case.

## 1. Glossary: one concept, one word

| Concept | Write | Not |
|---|---|---|
| deployment environment | `env` in names (`ORRERY_ENV`, `DEPLOY_ENV`); values `laptop`, `ovh`, `dev`, `qa`, `prod`, `preview` | `stage`, `ENV_NAME`, `HELM_ENV`, `GKE_SETUP_ENV`, `production` (decided: `prod`) |
| take secrets out of output | `redact` (`redact_add`, `redact.sh`, `REDACT_*`) | `mask`, `scrub` (GitHub's own `::add-mask::` keeps its name) |
| create / destroy the whole thing | `up` / `down` | `create`, `delete`, `teardown` as target names |
| power on / off, keep the disks | `start` / `stop` | `boot`, `halt` |
| read-only gate, non-zero on failure | `check` | `verify`, `validate`, `test` for the same thing |
| cryptographic proof (signature, digest, checksum) | `verify` | `check` |
| read-only report | `status` | `info`, `show` |
| compute a change / make it | `plan` / `apply` | `diff`, `deploy` for the same step |
| fill templates | `render` | `generate`, `template` |
| format / lint / test | `fmt` / `lint` / `test` | `format`, `style` |
| Kubernetes namespace | `namespace` (`NAMESPACE`) | `ns`, `NS` outside kubectl flags |
| kubeconfig / talosconfig file | `kubeconfig`, `talosconfig` (`KUBECONFIG_FILE`) | `KC`, `KCFG`, `TC` |
| repository root | `REPO_ROOT` (shell), `ORRERY_ROOT` where the prefix rule applies | `ROOT`, `PROJECT_ROOT` |
| test double | stub (`tests/stubs/`, `STUB_*`) | `fake`, `mock` for the same thing |

Allowed abbreviations, nothing else: API, CA, CD, CI, CIDR, CPU, DB, DNS, GCP,
GIB, GKE, ID, IP, JSON, K8S (`k8s` in names), KMS, OIDC, OTEL, OVH, PR, R2, RSS,
S3, SA, SBOM, SHA, TLS, TTL, URL, UTC, VEX, WIF, YAML. Spell out the rest:
`coverage`, not `cov`.

## 2. Repositories, directories, files

| # | Rule | Example |
|---|---|---|
| R1 | GitHub repository names: lowercase kebab-case | `deploy`, `fullstack-template` (decided) |
| R2 | The local clone folder is named after the repository it holds, one rule for all (decided) | `lodestar-infra`, `lodestar-deploy` |
| R3 | Directory names: one lowercase word, else kebab-case | `gitops`, `docs-site` |
| R4 | File names follow their language: shell, YAML, Markdown, JSON, HCL, `.mjs`/`.ts` modules, workflows: kebab-case; Python: snake_case; components: PascalCase | `ovh-check.sh`, `safe_extract.py`, `Diagram.astro` |
| R5 | Root files GitHub or agents look for: UPPERCASE; every other doc: lowercase kebab-case | `README.md`, `CODE_OF_CONDUCT.md`, `AGENTS.md`, `NAMING.md`; `roadmap-supply-chain.md` |
| R6 | Sequenced docs: ADRs `NNNN-<slug>.md`, records `NN-<slug>.md`, dated documents `YYYY-MM-DD-<slug>.md` | `0035-kind-default-local-cluster.md` |
| R7 | Environment variants: one file → `<name>.<env>.<ext>`; a set of files → a directory `<area>/<env>/`. The base file has no environment part | `values.prod.yaml`, `nodes.ovh.json`, `talos/patches/ovh/` |
| R8 | Sourced shell libraries live in `scripts/lib/` with plain names, never the name of a script (shell standard S92) | `scripts/lib/redaction.sh` |
| R9 | A leading `_` only where the tool gives it meaning | Helm `_helpers.tpl` |

## 3. Environment variables and settings

| # | Rule | Example |
|---|---|---|
| E1 | `UPPER_SNAKE` | `ORRERY_ENV` |
| E2 | A name a tool or platform defines keeps its form and its meaning | `KUBECONFIG`, `OS_REGION_NAME`, `GH_REPO`, `NO_COLOR`, `CI` |
| E3 | Never invent a name under a prefix a tool reserves: `ACTIONS_`, `AWS_`, `BATS_`, `CLOUDSDK_`, `DOCKER_`, `GH_`, `GIT_`, `GITHUB_`, `GOOGLE_`, `HELM_`, `KUBE`, `LC_`, `MISE_`, `NPM_CONFIG_`, `OS_`, `OTEL_`, `RUNNER_`, `TF_`, `UV_`, `XDG_` | Helm reads `HELM_MAX_HISTORY`; ours must not sit beside it as `HELM_HISTORY_MAX` |
| E4 | A knob a repository's scripts read from the environment carries a prefix: the repository's (orrery: `ORRERY_`) or, where the repository has none (the template becomes the adopter's project), an area prefix (`DEPLOY_`, `KIND_`, `DB_`, `EDGE_`). Two shared run-mode knobs keep the same bare name in every repository: `DRY_RUN`, `NO_COLOR` | `ORRERY_NODES_FILE`, `DEPLOY_ENV` |
| E5 | Booleans: write `1`. Read `1`, `true`, `yes`, `on` as on; `0`, `false`, `no`, `off`, empty or unset as off; anything else exits 2 naming the variable. GitHub variables and workflow inputs: `true` / `false` | `DRY_RUN=1`, `vars.DEPLOY_ENABLED == 'true'` |
| E6 | Boolean names are positive. Feature switches: `<FEATURE>_ENABLED`. Per-run modes: an imperative or adjective. No `_ON`, `_ENABLE`, `DISABLE_` (except the standard `NO_COLOR`) | `PREVIEW_ENABLED`, `DELETE_IMAGE=1` |
| E7 | Enumerations: lowercase words, the accepted set in the docs and the error message | `ORRERY_BANNER=box\|plain\|group\|off` |
| E8 | Suffixes: `_FILE` a file path, `_DIR` a directory, `_URL`, `_ID`, `_SA`, `_HOST`, `_PORT`. A number names its unit (`_SECONDS`, `_DAYS`, `_GIB`, `_PERCENT`); `_TIMEOUT` alone means whole seconds | `ORRERY_MIN_FREE_GIB`, `PREVIEW_TTL_DAYS` |
| E9 | A list is plural, one value singular | `TRUSTED_PROXY_CIDRS` |
| E10 | A value that is not secret is a variable, never a secret, and lives in one place only | `TRUSTED_PROXY_CIDRS` as a variable |

## 4. Make

| # | Rule | Example |
|---|---|---|
| M1 | Targets: kebab-case `<area>-<verb>[-<variant>]`; whole-system verbs stand alone | `gitops-up`, `etcd-offsite-fetch`; `up`, `down`, `status`, `check`, `tools`, `help` |
| M2 | `make <area>-<verb>` runs `scripts/<area>.sh <verb>`; a target that cannot follow it says what it runs in `make help` | `make machines-up` → `scripts/machines.sh up` |
| M3 | `test` runs every suite, `test-<suite>` one; `check` runs every gate, `<area>-check` one | `test-unit`, `test-kind-migration`; `render-check` |
| M4 | A variable a person passes (`make x NAME=value`) is `UPPER_SNAKE`, has the same name and meaning as the environment variable the script reads, and is listed in `make help` | `make down DELETE_IMAGE=1` |
| M5 | Every target a person runs has a help line | `## Create the VMs` |

## 5. Shell

The Lodestar shell standard governs shell code; these are its naming rules in
one place.

| # | Rule | Example |
|---|---|---|
| S-N1 | Script files kebab-case; one script per area with verb subcommands rather than one script per verb | `scripts/gitops.sh up` |
| S-N2 | Functions snake_case, verb first. Library-private: a leading `_`. A library's public functions start with its area word | `redact_add`, `run_log_start`, `_log_base` |
| S-N3 | Subcommand handlers `cmd_<verb>`; guards that exit `need_<thing>`; tests that return 0/1 `is_<x>` / `has_<x>` | `cmd_down`, `need_cluster`, `is_laptop` |
| S-N4 | Locals: lowercase snake_case, declared `local`. Globals and constants: `UPPER_SNAKE`, `readonly` when they never change. No global of one or two letters | `local node`, `readonly KUBECONFIG_FILE` |
| S-N5 | Exit codes are the shell standard's table: 0 done; 1 failed; 2 misuse or refusal before any change; 3 policy refusal; above 3 script-specific and listed in its header; 124 timeout; 127 missing tool; 129, 130, 143 signals | |
| S-N6 | Library knobs carry `LIB_` where the repository has no prefix of its own, the repository prefix where it has one | `LIB_ASCII`, `ORRERY_ASCII` |

## 6. OpenTofu

| # | Rule | Example |
|---|---|---|
| T1 | Identifiers snake_case (the HashiCorp style guide) | `node_checks` |
| T2 | A resource or data source is `this` when the module has one of that type; otherwise a singular role noun that does not repeat the type | `libvirt_network.this`, `libvirt_volume.data` |
| T3 | Variables: nouns; `_file` / `_dir` for paths; booleans `enable_<feature>`; numbers name their unit | `image_file`, `enable_security_group` |
| T4 | Outputs snake_case. Values that feed GitHub settings come out as one map output `github_variables` whose keys are the GitHub names | `github_variables["GCP_PROJECT_ID"]` |
| T5 | Module directories `modules/<provider>-<thing>`; module calls snake_case | `modules/gcp-state-backend`, `module "state_backend"` |
| T6 | Cloud resource names: lowercase kebab-case `<system>-<role>[-<n>]`, with `-<env>` after the system when one account holds more than one environment; a per-node child is `<node>-<role>` | `orrery-net`, `cp-1-data` |
| T7 | Labels and tags: `system=<system>`, `env=<env>`, `managed-by=opentofu` | replaces `orrery=lab` |
| T8 | Test files `<root or module>.tftest.hcl`; run names snake_case (HCL needs identifiers) | `gcp-state-backend.tftest.hcl` |

## 7. Kubernetes and Helm

| # | Rule | Example |
|---|---|---|
| K1 | Object names: DNS-1123 lowercase kebab-case, `<app>-<component>` | `app-db`, `app-db-credentials` |
| K2 | Namespaces: a third-party component installs into its upstream documented namespace; our own namespaces are one role noun | `cert-manager`, `argocd`, `longhorn-system`, `cnpg-system`; `app`, `monitoring`, `gateway` |
| K3 | Labels: the recommended `app.kubernetes.io/{name,instance,component,part-of,managed-by,version}`; our own keys under a prefix we control (decided) | `lodestar-platform.github.io/db-client` |
| K4 | Charts kebab-case; values keys camelCase; Argo CD Application name = Helm release name = the file stem in `gitops/apps/templates/`; a release name an upstream chart requires is a listed exception | `barman-cloud` |
| K5 | Secrets `<app>-<purpose>` | `app-db-credentials` |

## 8. GitHub

| # | Rule | Example |
|---|---|---|
| G1 | Workflow files kebab-case; called workflows `reusable-<name>.yml`; `name:` in sentence case, the same words as the file stem (acronyms in capitals) | `pins-drift.yml` → "Pins drift" |
| G2 | Job ids kebab-case; jobs per root or environment always carry its suffix; the required gate job is `ci-ok` named "CI OK" in every repository | `plan-apps`, `plan-prod`, `plan-github` |
| G3 | Step names in sentence case, imperative | "Install OpenTofu" |
| G4 | Secrets and variables `UPPER_SNAKE` `<PROVIDER>_<SCOPE>_<THING>`; one name per concept in every repository | `GCP_PROJECT_ID`, `GCP_APPS_APPLIER_SA` |
| G5 | Deployment environments are named with the glossary's environment values; approval-only environments `<action>-<target>` | `dev`, `qa`, `prod`, `preview`; `apply-apps`, `release` |
| G6 | Branch `main`; work branches `<type>/<slug>` with a Conventional Commits type and a kebab-case slug, no task numbers | `feat/guards` |
| G7 | Release tags `v<MAJOR>.<MINOR>.<PATCH>` | `v4.5.2` |
| G8 | Labels kebab-case; composite actions `.github/actions/<verb>-<noun>` | `breaking-change`, `setup-backend` |

## 9. Images and versions

| # | Rule | Example |
|---|---|---|
| I1 | Our images `ghcr.io/<org>/<repo>/<component>` | `…/backend` |
| I2 | Our tags `v<semver>`, deployed by digest; upstream images keep their tags and are always pinned `@sha256:` | |
| I3 | Version files hold one line and are named `<thing>-version`; tool pins live in `tools/pins.tsv` | `image/talos-version` |

## 10. Docs

| # | Rule | Example |
|---|---|---|
| D-N1 | Runbooks under `docs/operations/`, one file per category: `setup`, `deploy`, `operate`, `debug`, `teardown`, `troubleshooting` | `docs/operations/operate.md` |
| D-N2 | Headings in sentence case; numbered only in procedures read in order | `## Restore a snapshot` |
| D-N3 | A README's first heading is the repository's GitHub name | `# deploy` |
| D-N4 | `.md` unless the page imports components (`.mdx`) | |

## 11. Tests

| # | Rule | Example |
|---|---|---|
| X1 | File names follow the runner: `test_*.py`, `<area>.bats`, `*.test.mjs` / `*.test.ts` unit, `*.spec.ts` Playwright, `<root>.tftest.hcl`, helm-unittest `*_test.yaml`, promtool `*.test.yaml` | |
| X2 | One `tests/` tree per repository or package, one subdirectory per suite; tests sit beside the code only where the framework expects it | `tests/unit/`, `tests/e2e/`, `tests/python/` |
| X3 | Titles are a sentence that starts with the subject; Python `test_<subject>_<behaviour>` | `"down refuses when the API does not answer"` |
| X4 | Fixtures `tests/fixtures/<area>/<case>/` with cases `pass-<case>` / `fail-<case>`; goldens `tests/golden/<script>-<scenario>.<kind>`; stubs `tests/stubs/<tool>`; stub knobs `STUB_*` | `tests/fixtures/requests/fail-no-limits/` |

## 12. Files written at run time

| # | Rule | Example |
|---|---|---|
| F1 | Times are UTC (shell standard S93): `YYYYMMDDTHHMMSSZ` in file names, `YYYY-MM-DD HH:MM:SSZ` for people | `20261213T101500Z-3fa9c1-down.log` |
| F2 | Per-user files under the XDG directories, named by system then environment | `~/.local/state/orrery/ovh/`, `~/.config/orrery/` |
| F3 | Run logs `<UTC>-<run id>-<target>.log`; the run id is six lowercase hex digits | |

## 13. How it is enforced

Each repository's `make check` gains a names gate (orrery
`scripts/check/names.sh`, infra adds tflint's `terraform_naming_convention`,
the template a pytest). It checks what a machine can: file-name case by
extension; make target, workflow file and job id forms; reserved prefixes and
the glossary's "Not" words in new names; OpenTofu snake_case; our own label
prefix. Every exception sits in `tools/naming-exceptions.txt` with its reason,
and the gate fails on an exception that no longer matches anything.
