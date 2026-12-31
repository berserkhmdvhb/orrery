# AGENTS.md

Instructions for every coding agent (and person) changing this repository. orrery is a Talos/Kubernetes learning lab: bash scripts under `scripts/` drive libvirt VMs on the laptop (`ORRERY_ENV=local`, the default) or OVHcloud (`ORRERY_ENV=ovh`); bats tests under `tests/` check them with stub tools.

## Commands (the ones you can't guess)

Run every check below inside a memory cap (rule 1):

```bash
cap() { systemd-run --user --scope --quiet -p MemoryMax=6G -p MemorySwapMax=0 "$@"; }
cap make tools          # the pinned tools into .tools/bin
cap make scripts-check        # shellcheck, shfmt, bats, versions
cap make check          # every gate (some need tofu or the network)
BATS_TEST_TIMEOUT=60 cap .tools/bin/bats tests/<file>.bats   # one file, as it is; a test over 60 s fails instead of hanging
```

## Mandatory rules (each with a why)

1. **Every local check run is memory-capped** (Lodestar shell standard C11). On 2026-12-13 an uncapped `make scripts-check` grew one shellcheck process to 17.4 GiB and the laptop ran out of memory. A run the cap kills is a finding: find the file with a capped `shellcheck -x` per file. Never rerun it uncapped.
2. **No file in `scripts/lib/` shares its name with a script in `scripts/` or `scripts/check/`** (standard S92). `.shellcheckrc` has `source-path=SCRIPTDIR`, so a `# shellcheck source=` directive resolves from the top-level script's directory. A clash points it at the script, which sources the library again, an endless cycle (the 2026-12-13 incident). `tests/redact.bats` enforces it ("no file name in scripts/lib/ equals a file name in scripts/ or scripts/check/").
3. **Per-environment paths come only from `scripts/lib/common.sh`** (`orrery_state_dir`, `orrery_nodes_file`, `orrery_hosts_file`, `orrery_endpoints_file`, `orrery_secrets_bundle`, `orrery_state_root`, `orrery_config_dir`, and the credential files `orrery_ovh_openstack_env_file`, `orrery_ovh_owner_file`, `orrery_backup_s3_file`), and local-only scripts call `need_local`. Four live stops in step 7 were a missed per-environment input. `tests/env-contract.bats` enforces both.
4. **Tests make no live calls.** Use the stubs in `tests/stubs/`; a new stub goes in a per-test directory, put on `PATH` only through `stub_path` (`load lib/stub-path`; `tests/stub-path.bats` enforces it); a shared stub only gains opt-in variables, off by default. Fixtures with secret-shaped names (`backup-s3.env`, `ovh-openstack.env`, `ovh.env`) live under the test's own `HOME` in `BATS_TEST_TMPDIR`, never in `~/.config`.
5. **Secrets are never printed and never travel in argv.** Values go by stdin or the environment; a loader registers each secret with `redaction::add` (`scripts/lib/redaction.sh`); printing goes through the masked `▶` printer (`_print_cmd`) and `redaction::run`. For a command you run by hand: `… 2>&1 | scripts/redact.sh`.
6. **A behaviour change carries its docs in the same PR:** `docs/operations/` (the runbook and a `troubleshooting.md` entry for any new message) and a `records/findings.md` entry naming the PR.
7. **Existing tests change only with a reason in the PR body** (standard C01). `tests/golden/*.calls` change only in a commit of their own.
8. **Names follow `NAMING.md`** (the Lodestar naming convention). New names follow it now; `make scripts-check` fails on a name that breaks it; an exception needs a line with its reason in `tools/naming-exceptions.txt`. The 2026-12-13 inventory found one concept under two or three names (`mask`, `redact` and `scrub`; `-ovh` suffixes and `ovh/` folders), and an agent copies whatever pattern it sees first.

## Ask first

- Any target that changes a lab (`make up`, `down`, `start`, `stop`, the upgrade, rotate, recover and restore targets), and any call to OVHcloud.
- Merging a change under `gitops/`: Argo CD applies it to the lab.

## Never

- Commit a secret, an ID, a home address or a domain: the repository is public.
- Run lab commands while someone is using the lab.
- Lift the memory cap to get a check through.

## Where depth lives

- `docs/operations/README.md`: every runbook by task.
- `NAMING.md`: how every kind of name is written, and the names still to move.
- `docs/operations/scripts.md`: script conventions, environments, the library table.
- `docs/operations/troubleshooting.md`: every message and what to do.
- `records/findings.md`: what went wrong, why, and the fix.
