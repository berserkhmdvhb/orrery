# AGENTS.md

Instructions for every coding agent (and person) who changes this repository.

## What this is

orrery is a Talos and Kubernetes learning lab. Bash scripts under `scripts/` drive libvirt VMs on the laptop
(`ORRERY_ENV=local`, the default) or OVHcloud (`ORRERY_ENV=ovh`). Argo CD applies `gitops/` to the lab. bats tests under
`tests/` check the scripts with stub tools. The repository is public; change it by pull request.

## Where to read

| Task | Read |
|---|---|
| any operation | [docs/operations/README.md](docs/operations/README.md) |
| the lab from nothing | [docs/operations/end-to-end.md](docs/operations/end-to-end.md) |
| something is broken | [debug.md](docs/operations/debug.md), then [troubleshooting.md](docs/operations/troubleshooting.md) |
| write or change a script, its tests, its environment or library functions | [scripts.md](docs/operations/scripts.md) |
| OpenBao | [docs/operations/openbao.md](docs/operations/openbao.md) |
| what went wrong, why, and the fix | [records/findings.md](records/findings.md) |
| what lies where | [README.md](README.md) |
| a name | [NAMING.md](NAMING.md) |

## Commands

Run every check inside a memory cap:

```bash
cap() { systemd-run --user --scope --quiet -p MemoryMax=6G -p MemorySwapMax=0 "$@"; }
cap make tools             # once: the pinned tools into .tools/bin (needs the network)
cap make scripts-check     # shellcheck, shfmt, ruff, mypy, bats, versions, names
cap make docs-check        # the Markdown pages: links, commands and paths
cap make docs-style-check  # how they are written (needs Docker)
cap make check             # all of these, and the secret, workflow, rule and tofu checks (needs Docker; partly the network)
cap make addons-verify cilium-check gitops-lint gitops-scan   # after a change under gitops/ or addons/ (needs the network)
BATS_TEST_TIMEOUT=60 cap .tools/bin/bats tests/<file>.bats   # one file; a test over 60 s fails instead of hanging
```

## Always

- **Cap the memory of every local check run.** An uncapped shellcheck once took 17 GiB of the laptop
  ([finding](records/findings.md#a-library-and-a-script-with-one-name-made-shellcheck-follow-a-source-cycle-until-the-laptop-ran-out-of-memory)).
  A run that the cap kills is a finding: find the file with a capped `shellcheck -x` per file. Never rerun it uncapped.
- **Give no file in `scripts/lib/` the name of a script** in `scripts/` or `scripts/check/`: shellcheck then follows
  a source cycle without end. `tests/redact.bats` checks it.
- **Take per-environment paths only from the functions of `scripts/lib/common.sh`**
  ([the library](docs/operations/scripts.md#the-library)), and call `need_local` in a local-only script. A missed input
  stopped live runs
  ([finding](records/findings.md#a-laptop-only-script-ran-under-orrery_envovh-and-one-wrapper-after-another-lacked-an-environment-input)).
  `tests/env-contract.bats` checks the paths, and `need_local` in the scripts it lists: add a new local-only script there.
- **Make no live call in a test** ([how to stub](docs/operations/scripts.md#tests)).
- **Never print a secret or pass it in argv.** Pass it by stdin or the environment. A loader registers it with
  `redaction::add`; output goes through `redaction::run`. For a command you run by hand: `… 2>&1 | scripts/redact.sh`
  ([redaction](docs/operations/scripts.md#redaction)).
- **Change the docs with the behaviour,** in the same pull request: the runbook under `docs/operations/`, a
  `troubleshooting.md` entry for each new message, and a `records/findings.md` entry that names the pull request.
- **Change an existing test only with a reason** in the pull request. Change `tests/golden/*.calls` only in a commit of
  its own.
- **Name new things by `NAMING.md`.** People and agents copy the pattern they see first
  ([finding](records/findings.md#names-drifted-because-nothing-checked-them)). `make scripts-check` fails on a broken
  name; an exception needs a line with its reason in `tools/naming-exceptions.txt`.

## Ask first

- Any target that changes a lab (`make up`, `down`, `start`, `stop`, the upgrade, rotate, recover and restore targets), and any call to OVHcloud.
- Merging a change under `gitops/`: Argo CD applies it to the lab.

## Never

- Commit a secret, an ID, a home address or a domain: the repository is public.
- Run lab commands while someone is using the lab.
- Lift the memory cap to get a check through.
