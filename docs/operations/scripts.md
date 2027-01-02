# The scripts: one library, one convention

Every script under `scripts/` sources `scripts/lib/common.sh` and behaves the same way. Read this page once; the
runbooks then show only what is specific to a step.

What each script is for, in one line each: [scripts/README.md](../../scripts/README.md).

## Layout

| Directory | What | Runs in CI |
|---|---|---|
| `scripts/lib/` | `common.sh`, the library (it sources `redaction.sh`, the redaction library); `post.sh`, the post-checks (below). Source them; run directly they only say so. | n/a |
| `scripts/check/` | The check scripts: `tools`, `versions`, `rules`, `render`, `actions`, `scripts`, `names`, `tofu`, `gitops-lint`, `gitops-scan`, `addons-scan`. CI calls them only through the same `make` targets you run locally, so the two cannot drift. They never call `need_lab`. | yes |
| `scripts/` (lab) | `machines`, `cluster`, `down`, `stop`, `start`, `status`, `gitops`, `nodes`, `upgrade`, `capacity`, `etcd`, `etcd-offsite` (`backup`, the default, and `fetch`: `make etcd-offsite-fetch SNAPSHOT_NAME= BUILD_ID= OUTPUT_DIR= KEEP=1`), `certs`, `writer`, `state` (`move`: the one-off move to the per-environment layout). They need libvirt and the VMs (gitops and writer: the cluster). They call `need_lab`, which exits 2 under `CI` or `GITHUB_ACTIONS=true`, and when `qemu:///system` is not reachable (not with `ORRERY_ENV=ovh`: there is no libvirt, so only the CI refusal stays). | never |
| `scripts/` (helpers) | `host` (read-only: reads /proc), `addons` (verify and render-check run in CI), `image`, `ovh-image`, `ovh-firewall`, `ovh-allowlist-check`, `ovh-check`, `preflight`, `ovh-preflight`, `tofu`, `virt`, `openbao-render` (CI: `--check`; [openbao.md](openbao.md#add-a-service)), `openbao` (`make openbao-login`, `openbao-recovery-keygen`, `openbao-recover`; put, list, rotate and copy-from-google are called by name: [openbao.md](openbao.md#write-a-secret)), `openbao-apply` (POSIX sh: the config job runs it in the cluster), `openbao-snapshot` (POSIX sh: the snapshot job runs it in the cluster), `openbao-restore` (`make openbao-restore-fetch`, `openbao-restore`: [openbao.md](openbao.md#restore)), `openbao-rehearsal` (`make openbao-canary`, `openbao-rehearsal`: [openbao.md](openbao.md#the-quarterly-rehearsal)), `openbao-ca` (`make openbao-ca-keygen`, `openbao-ca-install`, `openbao-ca-status`, `openbao-ca-reissue`; `install --renew` is called by name: [openbao.md](openbao.md#the-certificate-authority)), `openbao-trial` (its own throwaway kind cluster: [operate.md](operate.md#try-openbao-on-a-throwaway-cluster); with `--lab`, one namespace of the environment's cluster: [operate.md](operate.md#try-openbao-on-the-lab)), `redact` (a filter for people: see Redaction). Called by the others. | partly |

`scripts/scripts-skeleton.sh` is the template of a new script (see [Writing a script](#writing-a-script)); it has no execute bit and no make target runs it.

`make help` lists the commands by group, one line each; `make help TARGET=<name>` explains one, with the values it takes. Both come from
the comments of the `Makefile` (`##@` a group, `##` the line of a command, `#` its details), read by `scripts/lib/make-help.awk`.

## What every script does

- **`-h` / `--help`** prints the description, usage, subcommands and options, the environment, examples and the exit codes, and exits 0.
  A usage error (an unknown option or subcommand, a missing or bad argument) prints three parts to stderr and exits 2: `<script>: <message>`, the `Usage:` block of that script's own `-h` (`usage_synopsis`), and `Run <script as invoked> -h for the full help.` Never the whole help. A required option that is missing says its make variable too (`check needs --acks-file FILE (with make: ACKS_FILE=FILE)`).
- **A banner, steps, a result line.** Presentation goes to stderr, so a script's stdout stays data (`image.sh` prints only the image path).
  The result line is `✓ 3 checks passed (0s)`, `✗ 1 of 3 checks failed (0s)`, or `✓ <what was done> (12s)`. A script that dies
  still ends with `✗ <name> failed (exit N, Ns)`. Silence is never success: a check prints one `✓` or `✗` line for each thing it compared.
- **A run banner** (`run_banner TITLE`) opens every script a make target runs, except a `data_script`, on stderr: what runs, where
  (environment, the OVHcloud region once loaded, `branch@sha (clean|dirty)`), when (UTC, with the run id) and the command
  (`command: make status → scripts/status.sh --check`, repo-relative, masked like the `▶` lines, cut with `…` at 60 columns).
  Three forms: a 60-column box on a terminal, a `::group::orrery · <title>` line followed by the facts uncut under `GITHUB_ACTIONS`, plain lines otherwise.
  One header per run: a script started by one that showed it (same run id, `ORRERY_BANNER_SHOWN`) prints one `── orrery · <title> · <command>` line instead; on ovh the region is read from the credentials file (`OS_REGION_NAME` only).
  `ORRERY_BANNER=box|plain|group` forces a form; `ORRERY_BANNER=off` prints none and is for the tests only. The run id
  (`ORRERY_RUN_ID`, six hex characters) is made once per `make` invocation (and by a script run outside make) and inherited by every
  child script; the `Makefile` also exports `ORRERY_MAKE_TARGET` (the goals as typed). `-q` prints no banner. The banner's command line and the error line of a failed command show a path under the repository as `scripts/...`, like the `▷` and `▶` lines.
- **A run log** (`run_log_start TARGET`) is written by every mutating target and nothing else: `machines.sh up|down`, `cluster.sh up|down`,
  `down.sh`, `gitops.sh up|down`, `certs.sh rotate`, `etcd.sh recover`, `upgrade.sh` and `nodes.sh` (so `make up` writes two logs, machines and
  cluster, with one run id). It starts right after the arguments are checked and never in a `data_script`. Stdout and stderr both still reach the
  terminal as before; a copy goes to `<state dir>/logs/<yyyymmddThhmmssZ>-<run id>-<target>.log` (`~/.local/state/orrery/local/logs/`, or `.../ovh/logs/`),
  directory mode 700, file mode 600, every line with a UTC time (`HH:MM:SSZ`) and masked like `redaction::stream`, colour codes dropped. The two streams
  can interleave at line granularity. The last line, on the terminal and in the file, is `log: ~/.local/state/orrery/local/logs/<name>` (`display_path`
  writes `~/...`, never the expanded home). The newest 30 logs are kept. `ORRERY_LOG_ENABLED=0` writes none. A child script of a logging run writes into the
  same log (`ORRERY_LOG_ACTIVE`) and opens no second one; a state directory that cannot be written is a warning, not a failure.
  Secrets: a value registered with `redaction::add` (or the API address) at any point of the run, also by a child script, is masked from its next line on.
  The logger reads them from a registrations file in the run's private directory (`orrery-run.XXXXXX`, mode 700, the file mode 600). The directory is
  under `$XDG_RUNTIME_DIR` when that is a directory of yours with mode 700 (a user-only tmpfs, cleared at logout), otherwise under `${TMPDIR:-/tmp}`.
  The file holds the values in plain text, from the start of the run until its exit path removes the directory, also after exit 1 and on SIGINT (exit 130).
  A run killed by SIGKILL (or the OOM killer) skips every trap and leaves the directory, with its values, until the next orrery run that starts a log
  (it removes the directories of dead runs: yours, not symlinks, with a `pid` file naming a process that is gone; any other directory is left alone) or
  until logout (`$XDG_RUNTIME_DIR`) or reboot (`/tmp`). No value is on a command line or in an environment.
  At the end of a run the shell waits for the log's filters to drain, at most 5 s each: a background process the run started that keeps stdout or stderr
  open (a port-forward left running) makes the run's last line, `log: ...`, appear up to a few seconds late, and the filter is then stopped, so the last lines of that
  process's output may be missing from the log.
- **`-q`** keeps only the failures and the result line.
- **Every external tool call is shown.** `curl`, `virsh`, `talosctl`, `kubectl`, `tofu`, `openstack`, `helm` and `qemu-img` (and the arrays `KC`, `KCW`, `CNPG`, `TALOSCTL`) go through `run` (a write, `▶`) or `run_read` (a read, `▷`, printed only with `-v`); a call that does neither fails `tests/guards.bats` ("every call to an external tool is shown"), unless it is listed there with its reason. The `▷` line goes to a saved copy of the script's stderr (`_VERBOSE_FD`, refreshed by `parse_args`, `stamp_output` and `run_log_start`), so `run_read cmd 2>/dev/null` and `x=$(run_read cmd 2>&1)` work as written: the line shows (timestamped under `-t`, in the run log) and a capture never holds it. A read inside `retry` is `retry ... -- run_read tool ...` (each attempt prints its own line); a write is never retried: `retry ... -- run tool ...` is refused (exit 2). `retry` prints the `▷` line itself, for each try, and gives `timeout` the bare command (timeout cannot run a shell function). Every script is converted: the guard lists only `virt.sh` (the wrapper itself), and a call that run cannot wrap (its output goes to a private file, as in `certs.sh`) is marked with a `# not wrapped: REASON` comment on the line before it.
- **Commands that change something are printed first**, with `▶`, quoted so you can paste them:
  `▶ kubectl --kubeconfig /home/you/.local/state/orrery/local/kubeconfig delete namespace monitoring --ignore-not-found --timeout=600s`.
  Secrets never travel in argv (they go by stdin or the environment), so every printed line is safe to share.
- **Strict mode** (`set -Eeuo pipefail`) and an ERR trap that prints `file:line: command failed (exit N): <command>`. The file and line are those of the first frame outside `scripts/lib/`; a command that failed inside `run` shows the expanded argv (quoted and masked like its `▶` line), never the source text `"$@"`.
- **Leading flags** (`parse_args`): `-v`/`--verbose` (`ORRERY_VERBOSE=1`; `V=1 make <target>` or `make <target> V=1`, because `make <target> -v` is make's own `--version`: it prints make's version and runs nothing; `-q -v` together is a usage error; `-q` alone wins over `ORRERY_VERBOSE=1` from the environment), `-n`/`--dry-run` (`DRY_RUN=1`), `-y`/`--yes` (`ORRERY_YES=1`; it never answers a break-glass operation: that exits 2 and names `ORRERY_BREAK_GLASS`) and `-t`/`--timestamps` (`ORRERY_TS=1`, which only sets the variable). Each is exported, so a child script sees it. `-h` of every script lists them (`help_common`).
  They are leading options only: in `script.sh sub -n` the `-n` is left to the script. `-h` of a script does not list them yet (task 9b adds them with the call sites).
- **Timestamps** (`-t` or `ORRERY_TS=1`): from `run_log_start`, or `start_output` in a script without a log, every terminal line starts with the UTC time `HH:MM:SSZ`, the closing `log:` line too. A child script of the run does not stamp again (`ORRERY_TS_ACTIVE`). The filters are waited for at exit (after the run log's closing, at most 5 s each), so the last lines are out before the script returns. While the output is stamped, `confirm` and `confirm_break_glass` write their prompt to `/dev/tty`, because the line filter holds back a partial line. Off by default.
- **Glyphs** come from variables, never literals: `G_OK` (`✓`), `G_FAIL` (`✗`), `G_WARN` (`⚠`), `G_RUN` (`▶`), `G_READ` (`▷`), `G_ELLIPSIS` (`…`), `G_DOT` (`·`), `G_ARROW` (`→`), `G_DASH` (`─`) and the box `G_BOX_TL`, `G_BOX_TR`, `G_BOX_BL`, `G_BOX_BR`, `G_BOX_H`, `G_BOX_V` (`╔╗╚╝═║`).
  They are ASCII (`ok`, `x`, `!`, `>`, `-` for the dot and dash, `->`, `...`, and `+-|` for the box) when `ORRERY_ASCII=1`, or when `LC_ALL`, else `LC_CTYPE`, else `LANG` is set and does not name UTF-8 (`C`, `POSIX`); with all three unset they are UTF-8. The tests run under `LC_ALL=C.UTF-8` (`tests/lib/stub-path.bash`).
- **A step table** (S26) before the closing line of a script that called `step`: `steps:` then one line per step, its name (cut at 48 characters) and its seconds (to the next step, or to the result line), 60 columns at most:

  ```
  steps:
    build the machines                                   41s
    wait for the nodes                                  118s
  ✓ 2 checks passed (161s)
  ```

  Under `GITHUB_ACTIONS` it sits in its own `::group::steps`. Not under `-q`, in a `data_script`, or without a `step`. A child script prints its own. A run that dies prints it before `✗ <name> failed`.
- **Bash 5 or newer.** The first statements of `common.sh` refuse an older bash: `orrery needs bash 5 or newer (found 4.4.20); install it with your package manager`, exit 2 (macOS ships 3.2: `brew install bash`).
- **Colour** only on a terminal, never with `NO_COLOR` or `TERM=dumb`. Under `GITHUB_ACTIONS=true` a banner opens a `::group::`,
  the summary closes it, and errors are `::error::` lines (`die`, `err` and `fail` print the annotation only, not the `✗` line as well).

## Environment and exit codes

| Variable | Effect |
|---|---|
| `DRY_RUN=1` | Print each command that would change something (the `▶` lines) and run none of them. **Reads still run** (kubectl get, `helm pull`, the preflight's checks are read-only): a dry run needs the cluster for `gitops`, and `gitops up` and `down` do not wait. `cluster.sh up` writes no file. |
| `ORRERY_VERBOSE=1` | Also print each read command (the `▷` lines), masked; `-v`, `V=1 make <target>` and `make <target> V=1` set it; the `▷` and `▶` lines show a path under the repository as `scripts/...`. `-q -v` together: a usage error, exit 2; `-q` alone turns an environment `ORRERY_VERBOSE=1` off for the run. |
| `ORRERY_YES=1` | Answers `confirm` for an unattended run. It does not answer a break-glass operation (see Confirmations). |
| `ORRERY_BREAK_GLASS=OP` | Answers `confirm_break_glass OP`, and only that operation: `etcd-recover`, `certs-rotate`, `talos-secrets-import`, `openbao-recover` or `gitops-down` (only with the deletion guard installed). |
| `NO_COLOR=1` | No colour. |
| `ORRERY_TS=1` | Stamp every terminal line with the UTC time (`HH:MM:SSZ`); `-t` sets it. Applied by `run_log_start` or `start_output`, never by `parse_args`. |
| `ORRERY_ASCII=1` | ASCII glyphs (`ok`, `x`, `!`, `>`, `+-\|`, `...`) in place of the UTF-8 ones. They are ASCII too under a locale that names no UTF-8 (`LC_ALL=C`). |
| `ORRERY_ENV` | The environment: `local` (the default, with it unset) or `ovh`; `laptop` is accepted as `local` with a `⚠` until 2027-01-15; any other value fails with a `✗` line naming the accepted ones, exit 2. A script run under the wrong environment is refused with exit 2 as well (a misuse, not a failure): `virt.sh`, `stop.sh`, `start.sh` and `state.sh move` under `ovh`; `ovh-check.sh`, `ovh-allowlist-check.sh` and `ovh-firewall.sh` under `local`; `tofu.sh machines` under `ovh` and `tofu.sh ovh` under `local`. It picks the state directory and the machines root (see below). |

### Environments

`orrery_state_dir` and `orrery_machines_root` (in `scripts/lib/common.sh`) hold what differs. Kubeconfig, talosconfig, the tofu state and saved plans live in the state directory. `scripts/tofu.sh` takes the roots `machines`, `talos` and `ovh`; `tofu.sh` also gives the talos root `TF_VAR_env`, and every root the environment's nodes file as `TF_VAR_nodes_file` (`nodes.json` for local, `nodes.ovh.json` on ovh; `make up NODES_FILE=<file>` still wins). Under `ORRERY_ENV=ovh`, and for local in the per-environment layout, it sets `TF_DATA_DIR` to `<state directory>/tf-data/<root>`, so the ovh environment keeps its own OpenTofu data directory. The `talos` root is shared, and one `.terraform/` holds only one backend path. Local keeps each root's own `.terraform/` only while its state is still at the root of `~/.local/state/orrery` (before `make state-move`); in the per-environment layout it has its own, like ovh. For the `ovh` root it also reads, as data and at script level, the credentials file (`ORRERY_OVH_OPENSTACK_ENV_FILE`) and the owner file (`ORRERY_OVH_ENV_FILE`, see below), exports `TF_VAR_region` (from `OS_REGION_NAME`) and `TF_VAR_owner_cidrs` (a JSON list), and runs tofu without the libvirt group; nothing prints these values.

| `ORRERY_ENV` | State directory | Machines root |
|---|---|---|
| `local` (default) | `~/.local/state/orrery/local` | `machines/` |
| `ovh` | `~/.local/state/orrery/ovh` | `ovh/` |

`orrery_secrets_bundle` names the age-encrypted Talos secrets bundle of the environment's cluster: `~/.config/orrery/local/talos-secrets.yaml.age` for local, `~/.config/orrery/ovh/talos-secrets.yaml.age` on `ovh`. Until `make state-move` has moved them, the old files (`~/.config/orrery/talos-secrets.yaml.age`, `talos-secrets-ovh.yaml.age`) are used, with a `⚠` once per run; the same holds for local's state at the root of `~/.local/state/orrery`. Each cluster has its own file, so one environment never writes, rotates or imports the other's. `scripts/certs.sh check-bundle` (`make talos-secrets-check`) is read-only and offline: it decrypts the environment's bundle in `$XDG_RUNTIME_DIR`, compares its `certs.os.crt` with the CA of the environment's talosconfig, prints one `✓` or `✗` line (never a key or certificate), and removes the plaintext on every exit. A test in `tests/certs.bats` fails when a script outside `lib/common.sh` names the bundle as a path.

```bash
make up                      # local, as always
ORRERY_ENV=ovh scripts/machines.sh up        # the ovh root, state in ~/.local/state/orrery/ovh
ORRERY_ENV=ovh scripts/tofu.sh talos plan    # tofu state ~/.local/state/orrery/ovh/talos.tfstate
ORRERY_ENV=ovh scripts/cluster.sh up         # talosconfig and kubeconfig in ~/.local/state/orrery/ovh
```

`scripts/cluster.sh up` runs its checks (after `wait_ready`: `post::talos_versions`, then `post::check_talos_services`, both in `scripts/lib/post.sh`) and then the post-check `post::cluster_up`. `post::check_talos_services`: on every node `talosctl get services -o json` must show every Talos service running and healthy (or with no health check). It polls until all pass or `ORRERY_SERVICES_TIMEOUT_SECONDS` (default 300 s), then prints one `✗` per bad service with the node name, the service and its state, and the hint `talosctl --nodes <ip> services`, and exits 1. Kubernetes can show Ready while a Talos service never starts.

Every per-environment value (state directory, machines root, address plan, nodes file, secrets bundle, endpoints file, the words for what `machines down` destroys, the environment's label) comes from one function in `lib/common.sh`; no other script names those files. A local-only script (`virt.sh`, `stop.sh`, `start.sh`) calls `need_local` and exits 2 under `ORRERY_ENV=ovh`; `status.sh` serves both (on ovh it branches before `need_local` and reads OpenStack, never libvirt). `tests/env-contract.bats` enforces both: a static scan for the file names, a run of each local-only script under ovh, a scan for libvirt wording in messages ovh can print, and a dry-run matrix of `down`, `cluster` and `machines down` in both environments.

Every script takes its state directory from `orrery_state_dir`, so all of them (nodes, upgrade, etcd, gitops, ca, ...) follow `ORRERY_ENV`; the address plan and the nodes file come from `orrery_hosts_file` and `orrery_nodes_file` (`network/hosts.json` and `nodes.json`; with `ovh`, `network/hosts.ovh.json` and `nodes.ovh.json`; the ovh address plan has no `mac`, OpenStack assigns it, and every reader uses only `name` and `ip`). `tofu.sh` refuses a root of the other environment (`machines` needs `local`, `ovh` needs `ovh`, `talos` takes both), before it calls tofu.

| Exit | Meaning |
|---|---|
| 0 | success |
| 1 | the operation or a check failed; also, you typed something other than `yes` at a confirmation |
| 2 | misuse (unknown option or subcommand); a lab script refused (CI, no libvirt); a guard stopped it (root, an unsafe secret file, an API that does not answer); `confirm` with no terminal and no `ORRERY_YES`; a break-glass operation with no terminal and no `ORRERY_BREAK_GLASS=<operation>` |
| 3 | a policy refused the request: it is understood and the rules say no (`ovh-firewall.sh` when the plan changes more than the load balancer listeners), nothing was changed; `refuse_policy` prints `✗ <reason>`, the result line, and exits 3 |
| 124 | a wait ran out of time (`timed out after Ns waiting until ...` in `etcd.sh`, `nodes.sh` and `upgrade.sh`, the L2 handoff, and `cluster.sh up`: the API, the nodes, the Talos services); a `retry` that gave up on its time limit returns 124 as well (the status of the last try) |
| 127 | a required tool is missing (`make tools`) |
| 129, 130, 143 | stopped by HUP, INT (Ctrl-C) or TERM: one `✗ <script> stopped by SIG<NAME> (exit N, Ns)` line, then the exit path |

## Signals and the exit path

The library installs the only EXIT, INT, TERM and HUP traps (`common.sh`). A script never sets its own: it calls `exit_hook_add` (a static test in `tests/signals.bats` fails on any other `trap` in `scripts/`, except `host.sh watch`, whose loop-local INT and TERM trap puts the library's back, and the one line inside the writer's in-Pod script). On a signal, and on every exit, in this order:

1. the exit hooks, in the order added, each seeing the run's status in `$?` (`rolling::left_cordoned` names a node left cordoned; `remove_plaintext` removes plaintext; the allow-list check restores your real addresses);
2. the closing line (`✗ <script> failed (exit N, Ns)` on a failure that is not a signal), then the run log's closing line and flush, and the log's private directory is removed;
3. the cleanup registry (`cleanup_add`), except `cleanup_keep` paths.

The exit status is always the run's own, saved on entry; no hook changes it. INT, TERM and HUP are ignored while this runs, so a second Ctrl-C cannot cut a restore short. Bash runs a trap only when the foreground command ends: a signal sent to the script alone (not the whole process group) takes effect after the current child exits. SIGKILL skips all of it.

## Guards

A guard stops a script early with one `✗` line and exit 2, before it does anything. Sourcing `common.sh` a second time is a no-op (`_ORRERY_COMMON_SOURCED`, not exported, so a child script still loads its own copy).

| Guard | Stops when | Message |
|---|---|---|
| `refuse_root` (in `need_lab`) | the uid is 0 | `orrery never needs root; run it as your user` |
| `need_secret_file` | missing, a symlink, not a regular file, owned by another user, or looser than mode 600 | `<file> is missing (<hint>)`, `is a symlink`, `is not a regular file`, `is owned by another user`, `must have mode 600 (run: chmod 600 <file>)` |
| `need_cluster` | `/readyz` does not answer within 10 s | `the Kubernetes API does not answer (kubeconfig <path>); run make status`; on a local lab whose VMs are shut off: `the lab is stopped (3 of 3 nodes shut off): run make start`, or `the Kubernetes API does not answer (1 of 3 nodes shut off): run make start` |

Every script that calls the cluster runs `need_cluster` before its first call (`approve-delete.sh`, `capacity.sh`, `ca.sh`, `drill.sh`, `etcd-offsite.sh`, `certs.sh restart`, `gitops.sh down` and `status`, `nodes.sh`, `upgrade.sh`, `writer.sh`); the exceptions are `cluster.sh` and `gitops.sh up` (they wait for the API themselves), `status.sh` (a report), `etcd.sh` (Talos only, apart from the wait after recover) and `certs.sh rotate` (its first step needs a live Talos API; a refusal after rotate-ca would leave the rotation half done).

`tests/guards.bats` holds the tests (the signals in `tests/signals.bats`); each message has a [troubleshooting](troubleshooting.md) entry.

## The run lock

One mutating run per environment. `env_lock TARGET` (`common.sh`) takes a non-blocking `flock` on `~/.local/state/orrery/local/.lock` (`.../orrery/ovh/.lock` on ovh), mode 600; the holder writes `pid=N target=T run=ID started=UTC` into it. It comes after `run_log_start` and `run_banner`, so a refused run still shows its banner and leaves a log that names the holder. Callers: `machines.sh up` and `down`, `cluster.sh up` and `down`, `down.sh`, `gitops.sh up` and `down`, `certs.sh rotate`, `etcd.sh recover`, `upgrade.sh`, `nodes.sh`, `openbao-ca.sh create`, `install` and `reissue`, `openbao-rehearsal.sh run` and `openbao-trial.sh` (their cluster names and the trial's namespace are fixed). Read-only targets never take it.

- **Refusal:** a second run prints one `✗ another orrery run holds the <environment> lock: pid=... target=... run=... started=... (~/.local/state/orrery/local/.lock)` line and exits 2 (`details not written yet` when the file is still empty). When that pid is gone it adds that a child of that run may still be running, with the `ps` command to find it: the lock descriptor is inherited on purpose, so an orphaned `tofu` or `talosctl` keeps the lock while it may still write state.
- **Release:** the lock goes when the last process that holds the descriptor ends, SIGKILL included. The file is never deleted, so a new holder cannot race a removal.
- **Child scripts:** a script that a locking script starts, inside the same run (`down.sh` runs `cluster.sh` and `machines.sh`), does not refuse: the holder exports `ORRERY_LOCK_HELD=<run id>` and a script whose `ORRERY_RUN_ID` equals it skips the lock, as `ORRERY_BANNER_SHOWN` does for the banner.
- **`DRY_RUN=1`** takes no lock (it changes nothing).
- **`flock`** is in util-linux (installed on every Linux this lab runs on); a missing one exits 127 with `flock not found; install util-linux (it ships flock)`.

`tests/lock.bats` holds the tests; the refusal has a [troubleshooting](troubleshooting.md) entry.

## Confirmations

`confirm` asks you to type `yes`. These ask, and nothing else does:

| Command | Asks about |
|---|---|
| `make down` | once, for the cluster state and the machines (`down.sh` then answers the two it calls) |
| `make machines-down`, `make cluster-down` | each on its own |
| `make gitops-down` | deleting every Application and the Longhorn volumes; it then removes every CRD of the add-ons and checks that none of their groups or `argoproj.io` is left, and that no add-on webhook configuration remains. With the [deletion guard](deletion-guard.md) installed it is **break-glass** (`gitops-down`): `ORRERY_YES=1` does not answer |
| `scripts/openbao-trial.sh --lab` (`make openbao-trial-lab`) | creating the namespace `openbao-trial` with the trial in it, and deleting it at the end; `ORRERY_YES=1` answers |
| `scripts/openbao.sh put`, `rotate`, `copy-from-google` | replacing a value that is already there; `ORRERY_YES=1` or `-y` answers. A new path is written without asking; `seed` writes only new paths and so never asks |
| `scripts/openbao-rehearsal.sh canary`, `run` (`make openbao-canary`, `openbao-rehearsal`) | replacing the canary; restoring the named snapshot into a new throwaway cluster; `ORRERY_YES=1` or `-y` answers |
| `scripts/openbao.sh recover` (`make openbao-recover`) | making a root token of OpenBao from the recovery key. **Break-glass** (`openbao-recover`): `ORRERY_YES=1` does not answer |
| `scripts/nodes.sh remove NODE` | taking the node out of the cluster (cordon, database, Longhorn, drain, etcd, delete); `ORRERY_YES=1` answers |
| `scripts/nodes.sh reboot --node NODE` (`make nodes-reboot NODE=`) | the planned reboot: drain, primary off the node, reboot, wait, uncordon; `ORRERY_YES=1` answers |
| `scripts/upgrade.sh talos --to-version VERSION`, `kubernetes --to-version VERSION` | upgrading every node (Talos, one at a time, drained) or the cluster's Kubernetes; `ORRERY_YES=1` answers |
| `scripts/etcd.sh recover --snapshot-file FILE` (`make etcd-recover SNAPSHOT_FILE=`) | wiping etcd on every control plane and restoring it from an encrypted snapshot. **Break-glass** (`etcd-recover`): `ORRERY_YES=1` does not answer |
| `scripts/certs.sh import`, `rotate`, `restart`, `regain` (`make talos-secrets-import`, `certs-rotate`, `certs-restart SINCE=`, `talosconfig-regain`) | replacing the talos root's machine secrets in its state with the bundle; rotating the Talos and Kubernetes CAs (every older talosconfig and kubeconfig stops working), restarting the Pods that hold the old CA, and applying the talos root's plan when it passes the gate (rotate-ca's output holds CA keys and is never shown); restarting those Pods alone; installing a talosconfig made from the bundle. `check` (`make certs-check`) and `check-bundle` (`make talos-secrets-check`) only read and `bundle` (`make talos-secrets-export`, also run by `cluster-up`) only writes the encrypted bundle: neither asks. `ORRERY_YES=1` answers `restart` and `regain`. `import` is **break-glass** (`talos-secrets-import`) and `rotate` is **break-glass** (`certs-rotate`, asked again before the plan's apply): `ORRERY_YES=1` does not answer them. |
| `scripts/approve-delete.sh` (`make approve-delete`) | the deletion guard's approval of one deletion ([deletion-guard.md](deletion-guard.md)): the object's name is typed on a terminal; `ORRERY_YES=1` does not answer it. It deletes nothing itself. |
| `make stop` | only when a graceful shutdown timed out: it names the machines still running and says a forced power-off loses what the guests have not synced (etcd and Longhorn writes). Once per group (workers, then the control plane). A graceful stop never asks. |

With no terminal and no `ORRERY_YES=1` it refuses with exit 2 and changes nothing. Unattended: `ORRERY_YES=1 make gitops-down`, and
`ORRERY_BREAK_GLASS=gitops-down make gitops-down` when the deletion guard is installed.
`ORRERY_YES=1` answers every `confirm`, and OpenTofu never asks its own question (see "The apply flow"), so an unattended `ORRERY_YES=1 make up` needs no `yes |` pipe: a pipe would answer any prompt, an unexpected one included. `tests/saved-plan.bats` fails when a script, doc or the Makefile pipes `yes` into a command (`records/` is history).

**Break-glass.** Four operations can destroy what a rebuild cannot give back, or give full power over it: `openbao-recover` (`openbao.sh recover`: a root token of OpenBao), `etcd-recover` (`etcd.sh recover`: wipes etcd on every control plane), `certs-rotate` (`certs.sh rotate`: replaces the CAs) and `talos-secrets-import` (`certs.sh import`: replaces the talos root's machine secrets in its state; a `.pre-import` copy is kept). Each is named after its make target, and `confirm_break_glass OP` asks for it by name: type `OP` on a terminal, or set `ORRERY_BREAK_GLASS=OP` (exactly) for an unattended run. `ORRERY_YES=1` does not answer it, `-y` will not either, and no script calls any of the four. Refused: `✗ OP is a break-glass operation: ... set ORRERY_BREAK_GLASS=OP`, exit 2, nothing changed. `gitops.sh down` with the [deletion guard](deletion-guard.md) installed is the fifth, `gitops-down`, since it removes the guard first. Without the guard it, like the `machines` and `cluster` destroys, stays a normal `confirm`: teardown is the lab's routine lifecycle, and their text names what is deleted.

### The apply flow

`scripts/tofu.sh ROOT apply|destroy [ARGS...]` (callers: `machines.sh`, `cluster.sh`, `down.sh`) runs from a saved plan:

1. `tofu plan [-destroy] -input=false -no-color ARGS... -out=<dir>/plan`, where `<dir>` is an `orrery_tmpdir` (mode 700, removed at exit, also after a signal). The plan's own text carries values: it is read only when the plan failed, and then through the redaction.
2. `tofu show -json` of that plan: one line per change (`+ create`, `~ update`, `- destroy`, `-/+ replace`, then the address; `> move <old address> → <address>` for a `moved` block, `< import <address>` for an `import` block, `! forget <address>`; a move or import that comes with an update is that update's line, ending `(moved from <old address>)` or `(imported)`) and a count line (`, N to move`, `, N to import`, `, N to forget` and `, N other` when not zero; each line is counted once, so the parts add up). A plan of only moves or imports is a change: it is listed, asked about and applied. Never a value; on ovh the lines go through the redaction too.
3. No change: `✓ No changes`, no question, no apply.
4. Otherwise `confirm "apply these N changes to <root> (<environment>)?"`. A caller that has asked already (`down.sh`, `machines.sh down`, `cluster.sh down`) passes `ORRERY_YES=1` on that one call, so a person is asked once.
5. `tofu apply <dir>/plan`, without the `-var` arguments (they went to the plan). `✗ the state changed since the plan; run the target again` (exit 1) when tofu says `Saved plan is stale`.

6. The verify step: `tofu plan -input=false -no-color [-destroy] ARGS... -out=<dir>/verify`, with the same arguments as step 1, then the same change list. A command's exit code is not proof that it did its work, so the apply is read back: `✓ a second plan shows no changes (<root>)`. Changes on `machines` or `ovh`: `✗ applied, but a second plan still shows changes (<root>)`, one line per address (through the redaction), exit 1. On `talos` the same text is a `⚠` (exit 0) until the timed rebuild shows the talos root's second plan is clean. A verify plan that fails is `✗ the second plan failed (<root>)`, exit 1. `DRY_RUN=1` skips it (`verify skipped (DRY_RUN)`). `verify --strict` (the first argument after `verify`, never sent to tofu) makes changes a `✗` with exit 1 on any root, talos included; its one user is `certs.sh rotate`, which has always insisted on a clean second plan. After a "No changes" plan or an apply that failed there is no verify.

When the last argument is an existing regular file (a saved plan that `machines.sh up`, `ovh-firewall.sh`, `ovh-allowlist-check.sh` or `certs.sh rotate` made and asked about), `tofu.sh` passes it straight to `tofu apply`, and the caller then runs `tofu.sh ROOT verify` with the arguments it planned with (one array holds them, so the two cannot differ). `tofu.sh ROOT verify [ARGS...]` is also a command of its own. `tofu.sh` takes no lock itself: its callers hold it.

## Every target checks its outcome

A target that changes something reads the result back before it says it is done: a command's exit code is not proof. The checks are the functions of `scripts/lib/post.sh` (`post::<target>`); each prints `✓`, `✗` or `⚠` lines, only reads (kubectl through `KC`, `talosctl` and the port probe through `retry` with a time limit), returns 1 on a `✗` and never calls `exit`. The target runs its check last, before its closing line; a `✗` ends the target with exit 1. `DRY_RUN=1` runs none of them. `make status` runs the same parts (below).

| Target | What it reads back | Message on failure |
|---|---|---|
| `machines-up`, laptop | every VM of the nodes file runs (`virt.sh list --all`) and its Talos port 50000 answers (`retry`, `ORRERY_TALOS_PORT_TRIES`, default 8 tries) | `✗ <node> is shut off, not running`, `✗ <node> (<ip>) does not answer on the Talos port 50000` |
| `cluster-up` | every node Ready (`post::nodes_ready`), every node on the pinned Talos version (`post::talos_versions`), every Talos service running (`post::talos_services`, one read) | `✗ <node> is not Ready`, `✗ <node> runs Talos <tag>, older than the pin`, `✗ <node>: <service> is not running` |
| `gitops-up` | the wait of `gitops.sh` (`ORRERY_GITOPS_TIMEOUT_SECONDS`, default 1200) is the outcome check; then the root Application's synced revision equals `git ls-remote <repo> <revision>` | `✗ the root Application synced <sha>, but <revision> of <repo> is <sha>`; `⚠ cannot read <revision> of <repo> (git ls-remote)` when the remote cannot be read (never a `✗`) |
| `talos-bundle` (`certs.sh bundle`, also run by `cluster-up`) | `certs.sh check-bundle` on the file just written | `✗ the bundle was written but does not match the talosconfig's CA` |
| `machines-down`, laptop | no orrery domain, volume, pool or network is left (`status.sh --check`, the read-back `make down` has always used) | `✗ the lab is not fully gone` after the `⚠ leftover` lines |
| `machines-up`, ovh | every server of the nodes file ACTIVE (`post::servers_active`); every member of the Talos listener pools `orrery-api-<port>` ONLINE (`post::pools_online`; the ports come from `endpoints.json`, read up to `ORRERY_POOL_TRIES` times, default 30, `ORRERY_POOL_DELAY_SECONDS` seconds apart, default 10, because the members stay OFFLINE until Talos answers); no server has a port on Ext-Net (`post::no_ext_net_port`; the network's name is read from `ovh/main.tf`) | `✗ <node> is SHUTOFF, not ACTIVE`, `✗ pool <pool>: member <member> (port 50000) is <state>, not ONLINE`, `✗ <node> has a port on Ext-Net` |
| `machines-down`, ovh | no `orrery-` server, volume, port, load balancer, router or network is left in the region, and no floating IP carries the tag `orrery=lab` that `ovh/main.tf` sets (`post::resources_gone`); images are not counted. A floating IP has no name, so the tag is the only way to tell it | `✗ <kind> <name> is left in <region>`, `✗ <n> floating IP tagged orrery=lab is left in <region>: it costs money until released` |
| an apply through the apply flow, or a saved-plan apply | `tofu.sh ROOT verify` (above) | `✗ applied, but a second plan still shows changes` |

`ORRERY_PORT_PROBE` replaces the port probe command (the tests; it is called as `<command> <ip> 50000`).

`post::machines_up` and `post::machines_down` choose the laptop's or ovh's check by `ORRERY_ENV`, so the callers do not change. `cluster-up` and `gitops-up` run the same checks on ovh: `talosctl` goes through `talos_endpoint` (the load balancer's listener of the first control plane), and the node and host lists are the ovh nodes and hosts files.

**What an ovh line may show.** A resource by its name only: never an ID, a fixed or floating address, a CIDR or an endpoint (the region's name may be shown). A Talos service hint on ovh therefore reads `talosctl --nodes <ip of NODE> -e <api>:PORT services`. Every openstack read runs after `ovh_env::load` (never `source`), through `retry --attempts 1 --timeout 60 --discard-stderr --label ...`; a read that fails is a `✗` of its check and the next check still runs.

### The health section of `make status`

On ovh `status.sh` reads the OpenStack project instead of libvirt (it needs `openstack` and `jq`; it still refuses CI). In order: `post::servers_active`, `post::pools_online` (one read), then, when `talosconfig`, `kubeconfig` and `endpoints.json` exist, `post::talos_services`, `post::nodes_ready`, `post::apps_synced` (a missing file is the info line `no health section: <file> is missing`, with no talosctl or kubectl call), and last `post::image_agent` (the Talos image `orrery-talos-<version>-<schematic>` has `hw_qemu_guest_agent=yes`). No `orrery-` server in the region is the info line `no lab in the region (make up builds one)`, no ACTIVE server is `the lab is not running: no server is ACTIVE (make machines-up brings it back)`; neither calls talosctl or kubectl. `status.sh --check` on ovh is `post::machines_down` (the `machines-down` row) and exits 1 when anything is left.

After the lab report (not under `--check`, the teardown read-back), `status.sh` runs the same parts, in this order: `post::talos_services`, then `post::api_answers` (one `/readyz` read; when the API server does not answer, one `✗ the Kubernetes API server is not answering yet, though the machines are running` and the three that follow are skipped; the line has no age, since neither `virsh list` nor OpenStack calls give the start time), `post::nodes_ready`, `post::apps_synced` (each Argo CD Application Synced and Healthy; a `✗` names each one that is not; no readable Application is a `⚠`, since `gitops-up` may not have run), `post::pods_ready` (every Pod Running and Ready, or Succeeded; the Pods that are not are a `⚠` while the newest node's Ready condition `lastTransitionTime`, which a stop and start renews and `creationTimestamp` does not, is under 15 minutes old, and a `✗` after that, or when that time cannot be read (a node clock ahead of this one gives a negative age, also unreadable); no listed Pod is a `✗`; a `Failed` Pod is a separate `⚠ failed pods (kept for their logs; their controllers made new ones)`, never a `✗` and never waited for by `start.sh`). `start.sh` waits after a start with the same reads (`ORRERY_START_TIMEOUT_SECONDS`, 900 by default, is a test seam refused outside bats) and ends with a `⚠`, exit 0, on a timeout. It runs only when a node runs and `talosconfig` and `kubeconfig` exist. A lab that is not defined gets `no health section: no lab is defined (make up builds one)`, a stopped lab `the lab is stopped: start it with make start to check its health`, and a missing client file `no health section: <path> is missing (make cluster-up writes it)`: none of the three calls talosctl or kubectl, so nothing waits on a stopped VM. Without `--check` the exit is 1 when a health check fails; the lab report's own lines (a defined lab, a missing network or pool) never fail it.

## PATH

`common.sh` puts `<repo>/.tools/bin` first on `PATH` unless it is already there (the Makefile puts it first too). So
`scripts/status.sh --check`, run directly, uses the pinned `kubectl`, `tofu` and the rest, not a system copy. Run `make tools` once.

## The library

| Function | What it does |
|---|---|
| `info`, `ok`, `warn`, `err` | One line to stderr with the script's name. |
| `die MSG [CODE]` | `err`, then exit (1; 2 for misuse; 127 for a missing tool). |
| `banner TITLE [SUB]` | A heading. |
| `step TEXT` | The `==>` heading; the name and start time go into the step table (see "A step table"). |
| `start_output` | Applies `ORRERY_TS=1`: stamps stdout and stderr with the UTC time. `run_log_start` calls it; a script without a run log calls it itself, after `parse_args`. Once per run. |
| `stamp_output` | The stamping itself (the line filter); `start_output` decides when. |
| `use_lib NAME` | Sources the library `NAME` of `scripts/lib/` (`ovh-env`, `post`, `redaction`, `rolling`); an unknown name exits 2. Every script loads a library other than `common.sh` only through it (`use_lib post`, never a `source` line; `tests/use-lib.bats` checks). A library that sources another library, and a script in `scripts/check/` (it sources only `common.sh`), keep their own `source` line. |
| `G_OK`, `G_FAIL`, `G_WARN`, `G_RUN`, `G_READ`, `G_ELLIPSIS`, `G_DOT`, `G_ARROW`, `G_DASH`, `G_BOX_*` | The glyph variables (see "Glyphs"), `readonly`. |
| `run_banner TITLE` | The run's header: what, where, when, command (see "A run banner"). Once per script, after the arguments are checked. |
| `run CMD...` | Print `▶ CMD...`, then run it; under `DRY_RUN=1` only print. `dry` is true under `DRY_RUN=1`. |
| `run_read CMD...` | A read: with `-v` print `▷ CMD...` (masked like `▶`) to the saved stderr, then run it, also under `DRY_RUN=1`; same argv and exit status. |
| `is_on NAME [DEFAULT]` | The reader of every boolean setting (`DRY_RUN`, `ORRERY_YES`, `ORRERY_LOG_ENABLED`, `ORRERY_OVH_SECURITY_GROUP_ENABLED`): returns 0 for `1`, `true`, `yes` and `on`, and 1 for `0`, `false`, `no`, `off`, empty or unset (unset is DEFAULT when given). Anything else prints `✗ NAME=<value>: use 1 or 0` and exits 2 (see troubleshooting). So `DRY_RUN=0` is off. |
| `need_cmd NAME...` | A missing tool exits 127 with `run make tools`. |
| `need_file PATH [MODE [HINT]]` | The file exists and, if given, has that mode. A PATH that still starts with a literal `~` adds `(the shell did not expand ~: use $HOME)` to the missing message. |
| `expand_home PATH` | Prints PATH with a leading `~/` as `$HOME/` and a lone `~` as `$HOME`; any other path (`~user` included) unchanged. Every option or argument that takes a file or directory reads its value through it (`--acks-file`, `--snapshot-file`, `--watch-file`, `--output-file`, `--output-dir`, `--ca-cert-file`, `--repo-root`, `--from`), because zsh passes `NAME=~/x` unexpanded. |
| `usage_synopsis` | The `Usage:` block of the script's own `-h` (the line starting `Usage:` to the first blank line); `usage_error` prints it. |
| `refuse_root` | `✗ orrery never needs root; run it as your user`, exit 2. `need_lab` calls it, so every lab script has it; `scripts/check/*` (CI may run them as root) never does. The uid comes from `_uid`, which a test stubs. |
| `need_secret_file PATH [HINT]` | Exit 2 unless PATH exists, is a regular file (not a symlink, not a directory), is owned by you and has mode 600 or stricter; the `✗` names the rule. Never reads the file. Callers: `ovh_env::load`, `ovh_env::load_owner_cidrs`, `backup_read`, `gitops.sh` (deploy key, Grafana password, R2 file), `openbao.sh seed` (Grafana password), `etcd-offsite.sh`, `etcd.sh` and `certs.sh` (the age key), `certs.sh` (the bundle), `backup-key.sh` (after it writes the key), `tofu.sh` (the state passphrase, by path only). |
| `need_cluster [KUBECONFIG]` | `kubectl --kubeconfig <it> --request-timeout=10s get --raw /readyz`; on failure `✗ the Kubernetes API does not answer (kubeconfig ~/...); run make status`, exit 2. With `ORRERY_ENV=local` and virsh reachable it first reads the VM states (`virt.sh list --all`, read-only, as `status.sh` does): some nodes shut off, `run make start` instead. The environment's kubeconfig unless one is given. Callers: `gitops.sh down` and `status` (`up` waits for the API itself), `nodes.sh`, `upgrade.sh`, `writer.sh` (not under `DRY_RUN=1` for `run`). `probe.sh` does not use the API and `etcd.sh` talks to Talos, so neither calls it. |
| `env_lock TARGET` | The run lock of a mutating target (see "The run lock"): exit 2 when another run holds it. |
| `confirm PROMPT` | Type `yes`; `ORRERY_YES=1` answers; no terminal and no `ORRERY_YES`: exit 2; any other answer: exit 1. |
| `confirm_break_glass OP` | The confirmation of a break-glass operation (see Confirmations): `ORRERY_BREAK_GLASS=OP` (exact) or typing `OP` on a terminal. `ORRERY_YES=1` and `-y` do not answer it. Otherwise `✗ OP is a break-glass operation: ...set ORRERY_BREAK_GLASS=OP`, exit 2; a wrong name typed: exit 1. |
| `refuse_policy MSG` | `✗ MSG`, the result line (`1 of 1 check failed`), exit 3. For a refusal by rule, not a failure and not misuse. |
| `orrery_tmpdir VAR` | A private directory (mode 700) in `$XDG_RUNTIME_DIR`, else the state directory, named `orrery-XXXXXX`; its path goes into VAR (not stdout, so the cleanup is registered in this shell) and the exit path removes it. `tofu.sh` keeps its saved plan there. |
| `make_private_dir [BASE]` | A new directory, mode 700, printed on stdout: `umask 077` in a subshell (never a global umask), then `mktemp -d` under BASE, by default `$XDG_RUNTIME_DIR`, else `$TMPDIR`, else `/tmp`. The caller registers the removal with `cleanup_add`. `$XDG_RUNTIME_DIR` is a small RAM-backed tmpfs, so a directory that can hold a large file (a download, a snapshot copy, an archive) passes `"${TMPDIR:-/tmp}"` as BASE and says why in a `# standard S52:` comment: `etcd-offsite.sh`, `addons.sh`, `gitops.sh` and `check/tools.sh`. Every other `mktemp -d` site uses the default; `certs.sh` and `etcd.sh` keep their plaintext directories under `$XDG_RUNTIME_DIR` itself (required there). |
| `need_lab [cluster]` | Refuse (exit 2) under CI or when libvirt is not reachable; `cluster` skips the libvirt check. |
| `fail_usage MESSAGE [ENV]` | `fail MESSAGE`, with ENV the line `run it as: ORRERY_ENV=<ENV> make <target>` (the target the banner shows; without make, the script call with its arguments), then the result line `✗ refused (exit 2, Ns)` (never `N of M checks failed`), then exit 2 (not 1). `need_local` prints the same line with `ORRERY_ENV=local`. For a usage-class refusal that reports like a check: `ovh-check.sh`, `ovh-allowlist-check.sh` and `tofu.sh` under the wrong `ORRERY_ENV`. |
| `need_local [HINT]` | A local-only script refuses `ORRERY_ENV=ovh`: `✗ <script> works on the local environment only` (and HINT), exit 2. Call it before `need_lab`. |
| `renamed_warn OLD NEW` | The line `⚠ OLD is now NEW; OLD stops working on 2027-01-15` (`RENAMES_END`), once per run: a marker, `ORRERY_RENAMES_WARNED`, is exported, so a child script and a sub-make stay quiet. A parser calls it for a renamed option or subcommand: `--old) renamed_warn --old --new; ...`. |
| `env_rename OLD NEW` | OLD set and NEW not: exports NEW with OLD's value, with the `⚠`. Both set to different values: one `✗ OLD and NEW are both set, to different values; set only NEW` line, exit 2. |
| `orrery_state_root`, `orrery_config_dir`, `orrery_bundle_in ENV`, `orrery_legacy_bundle ENV` | `~/.local/state/orrery` (holds every environment's state folder), `~/.config/orrery`, the bundle of ENV in its folder, and where it was before the per-environment layout. Used by `state.sh`. |
| `orrery_openbao_ca_key_file`, `orrery_openbao_ca_cert_file` | The root CA of OpenBao's intermediate: the age-encrypted key `~/.config/orrery/<env>/openbao-ca-root.key.age` and the certificate `openbao-ca-root.crt` beside it. Used by `openbao-ca.sh`, `ca.sh` and `gitops.sh`. |
| `orrery_openbao_ca_half` | When only one of the root CA's two files exists, prints what to do about it; status 1 when both or none do. Used by `openbao-ca.sh` and `gitops.sh`. |
| `orrery_openbao_recovery_file` | The age-encrypted copy of OpenBao's recovery key, `~/.config/orrery/<env>/openbao-recovery.key.age`. Used by `openbao.sh`. |
| `orrery_openbao_canary_file` | The SHA-256 of the canary of the restore rehearsal, `~/.local/state/orrery/<env>/openbao-canary.sha256`. Used by `openbao-rehearsal.sh`. |
| `orrery_openbao_key_file` | The age-encrypted copy of OpenBao's unseal key, `~/.config/orrery/<env>/openbao-unseal.key.age`. Used by `openbao-key.sh` and `gitops.sh`. |
| `orrery_openbao_snapshot_s3_file` | The bucket and upload key of OpenBao's snapshots, `~/.config/orrery/openbao-snapshot-s3.env` (override `ORRERY_OPENBAO_SNAPSHOT_S3_FILE`). Used by `gitops.sh` and `redact.sh`. |
| `orrery_openbao_restore_s3_file` | The same bucket with the read-only key, `~/.config/orrery/openbao-restore-s3.env` (override `ORRERY_OPENBAO_RESTORE_S3_FILE`). Used by `openbao-restore.sh` and `redact.sh`. |
| `orrery_endpoints_file` | The path of `endpoints.json` in the environment's state directory (written by `machines.sh up` on ovh). |
| `orrery_ovh_openstack_env_file`, `orrery_ovh_owner_file`, `orrery_backup_s3_file`, `orrery_telegram_file` | The path of the OVHcloud credentials file, the owner file (`OWNER_CIDRS`) the R2 file and the alert bot's file (`ORRERY_TELEGRAM_FILE`, else `~/.config/orrery/telegram.env`): the override (`ORRERY_OVH_OPENSTACK_ENV_FILE`, `ORRERY_OVH_ENV_FILE`, `ORRERY_BACKUP_S3_FILE`) or `~/.config/orrery/ovh-openstack.env`, `ovh.env`, `backup-s3.env`. `tofu.sh`, `ovh-check.sh`, `ovh-preflight.sh`, `ovh-image.sh`, `etcd-offsite.sh`, `gitops.sh` and `redact.sh` all read them here. |
| `orrery_machines_desc` | What `machines down` destroys, for a confirmation: the libvirt VMs, their disks and the network; on ovh the OVHcloud servers, volumes, load balancer, router and network. |
| `orrery_env_label` | `local` or `ovh`. |
| `redaction::add VALUE...` | Register literal values to hide (`lib/redaction.sh`). Empty values and values shorter than 4 characters are ignored; a value with newlines is registered line by line. |
| `redaction::stream` | stdin to stdout with every registered value replaced by `***`, longest first (see Redaction). |
| `redaction::run [--stderr-only] CMD...` | Run CMD with stderr, and stdout too unless `--stderr-only`, through `redaction::stream`. Returns CMD's exit status, and only after both filters have flushed. |
| `cleanup_add PATH...` | The exit path removes each path, whatever the exit, last of all (after the exit hooks and the run log's closing). |
| `cleanup_keep PATH...` | Exempts a path from the cleanup; a registered directory that holds it stays too. For a script that must leave a path for you to inspect. |
| `exit_hook_add CMD` | Runs CMD (a function name or a command line) at every exit and on INT, TERM and HUP, in the order added, before the run log's closing line and the cleanup. It sees `$?` as the run's own status; its own status is dropped. The scripts' scrub, `rolling::left_cordoned`, the writer's Pod delete and the allow-list restore are exit hooks. |
| `write_private FILE CMD...` | CMD's stdout becomes FILE (mode 600), atomically: a temp file in the same directory, renamed only when CMD (every stage of a pipeline) succeeded; on failure the old FILE stays, or none. Returns 1 on failure. |
| `pass TEXT`, `fail TEXT`, `summary [TEXT]` | The `✓`/`✗` lines (under Actions `fail` prints the `::error::` line only), and the result line with the time taken (exit 1 if any `fail`). |
| `alert TEXT` | One `⚠ TEXT` line (yellow, no script-name prefix); not counted by `summary`. `status.sh` uses it for leftovers and a missing lab network or pool. |
| `parse_args "$@"` | The leading `-h`, `-q`, `-v`/`--verbose`, `-n`/`--dry-run`, `-y`/`--yes` and `-t`/`--timestamps`; other leading options go to the script's `script_opt`; the rest is in the array `args`. |
| `REPO_ROOT` | The repository root, worked out from `common.sh`'s own location: `readonly`, never exported, never read from the environment. `scripts/addons.sh` takes `--repo-root DIR` (tests, and `gitops.sh`) instead. |
| `library_direct_run USAGE_FUNCTION "$@"` | What a library does when it is run instead of sourced: `-h` prints its `<library>::usage` and exits 0; anything else says it is a library and exits 2. |
| `talos_endpoint IP` | Where talosctl connects for the node at IP; assign it first: `ep=$(talos_endpoint "${ip}")`, then `--nodes "${ip}" --endpoints "${ep}"`. Laptop: the IP. `ovh`: `<api_address>:<talos_port>` from `endpoints.json` (see below). |
| `with_libvirt_group CMD...` | Run directly in the libvirt group, else through `sg libvirt -c`. |
| `retry [--attempts N] [--delay S] [--discard-stderr] --timeout S -- CMD...` | Run an idempotent read up to N times (default 3), each try under `timeout --kill-after=10 S`; `--timeout` is required. The pause starts at S seconds (default 10), doubles and stops at 60. Between tries it prints `⚠ <command name> failed (exit N), attempt 2 of 3 in 10s` to stderr (the name only, never an argument). It returns the last try's status, so a try that timed out gives 124. `--discard-stderr` drops CMD's own stderr (a caller's `2>/dev/null` would hide the warning too). CMD may start with `run_read` (its `▷` line per try); `run` is refused (exit 2). See Retries. |
| `use_kubeconfig FILE` | Sets the two kubectl arrays every call goes through (see "kubectl"): `KC` and `KCW`, both with `--kubeconfig FILE`. |
| `run_log_start TARGET` | The run log of a mutating target (see "A run log"). |
| `data_script` | For scripts whose stdout is data or that run in loops (`virt.sh`): no banner, no result line. |
| `dry` | True under `DRY_RUN=1` (`is_on DRY_RUN`); a script skips its read-backs with `dry \|\| ...`. |
| `display_path PATH` | PATH as a repo-relative path, or `~/...` under `$HOME`, else unchanged; prints on stdout. Every message that names a state or config path uses it (S93: a message never shows the expanded home directory; the `▶` lines keep the real path, because they show the command that runs). |
| `help_common` | The tail of every script's `-h`: the common options, environment and exit codes (S11). Prints on stdout; each `usage` ends with it. |
| `usage_error MESSAGE` | `✗ MESSAGE`, the script's `Usage:` block (`usage_synopsis`) and `Run <script> -h for the full help.` on stderr; exit 2. |
| `backup_read [FILE]` | Reads the R2 file (FILE, by default `orrery_backup_s3_file`; `need_secret_file` first) into the array `BK` (emptied first: one file never fills a gap in another), line by line as `NAME=value`, never sourced (an optional pair of quotes around a value is dropped). `die` (exit 1) on a line that is not `NAME=value`, a key left out or empty, or an endpoint not starting `https://`; the message never shows a value. Callers: `gitops.sh`, `etcd-offsite.sh`, `openbao-restore.sh`, `redact.sh`. |
| `telegram_read` | Reads the alert bot's file (`orrery_telegram_file`) into `BK` the same way: registers both values with `redaction::add`, `die` when `TELEGRAM_BOT_TOKEN` or `TELEGRAM_CHAT_ID` is missing. |
| `orrery_nodes_file`, `orrery_hosts_file`, `orrery_machines_root`, `orrery_state_dir`, `orrery_secrets_bundle` | The per-environment paths, defined once per `ORRERY_ENV` and printed on stdout: the nodes file and the address plan (repo-relative: `nodes.json`, `network/hosts.json`; ovh: `nodes.ovh.json`, `network/hosts.ovh.json`), the tofu root of the machines (`machines` or `ovh`), the state directory (see "Environments") and the age-encrypted Talos secrets bundle. The only place these names are spelled (AGENTS.md, "Always"). |
| `usage`, `ovh_env::usage`, `post::usage`, `rolling::usage`, `redaction::usage` | A library's own `-h` text, printed when the library is run instead of sourced (`library_direct_run`). |
| `orrery_machines_desc`, `orrery_env_label` | Defined once per `ORRERY_ENV` (local: the libvirt VMs, their disks and the network, and `local`; ovh: the OVHcloud servers, volumes, load balancer, router and network, and `ovh`). Print on stdout. |
| `ovh_env::load FILE` | Reads the OVHcloud credentials file as data (mode 600, the eight `OS_*` keys, each once, none empty) and exports the keys; registers the password, user name, project ID and auth URL with `redaction::add`. A failure names the key or line number, never a value: exit 1 (`die`). Nothing is exported unless the whole file is valid. |
| `ovh_env::load_owner_cidrs FILE` | Reads `OWNER_CIDRS` (comma separated) from the owner file as data and exports `TF_VAR_owner_cidrs` as a JSON list; registers every address. IPv4 from `/24`, IPv6 from `/56`; `0.0.0.0/0`, `::/0` and anything broader is refused with `die` (exit 1), naming the entry's position, never the value. |
| `ovh_env::load_security_group` | Reads `ORRERY_OVH_SECURITY_GROUP_ENABLED` (1, the default, or 0) and exports `TF_VAR_security_group_enabled` as `true` or `false`; the old `OVH_SECURITY_GROUP=on\|off` works with a `⚠`. Another value: exit 2. |
| `ovh_env::plan DIR [TOFU-ARGS...]` | `tofu.sh ovh plan -out` into `DIR/plan`, then `show -json` into `DIR/plan.json`. Returns 1 when either fails; never reads a failed plan as "no changes". |
| `ovh_env::plan_listeners_only DIR [TOFU-ARGS...]` | `ovh_env::plan`, then the guard: every change must be a load balancer listener. Prints the address and actions of each, never a value; `ovh_plan_changes` holds the count. Returns 0, or 1 after a `✗` for each other change; exit 1 (`die`) when the plan or its JSON cannot be read. |
| `post::nodes_ready`, `post::talos_versions`, `post::talos_services`, `post::apps_synced`, `post::api_answers`, `post::pods_ready`, `post::talos_bundle`, `post::cluster_up`, `post::gitops_up URL REVISION [KEYFILE]` | The read-backs of the lab (see "Every target checks its outcome"). Each prints `✓`/`✗`/`⚠` lines, only reads, and returns 1 after a `✗`; none exits, so a caller runs several. `cluster_up` runs the first three and reports each; `gitops_up` compares the root Application's synced revision with `git ls-remote`; `apps_synced` says `⚠` when Argo CD is not installed yet. |
| `post::check_talos_services` | Polls the Talos services of every node until all run or `ORRERY_SERVICES_TIMEOUT_SECONDS` (default 300) passes; then names each bad service and exits 124. The one `post::` function that waits and exits (`cluster.sh up`). |
| `post::machines_up`, `post::machines_down` | The read-back of `machines-up` and `machines-down`, chosen by `ORRERY_ENV`: libvirt's (`virt.sh list --all`, the Talos port, `status.sh --check`) or ovh's (the three below, `post::resources_gone`). Return 1 after a `✗`. |
| `post::servers_active`, `post::pools_online [TRIES]`, `post::no_ext_net_port`, `post::resources_gone`, `post::image_agent` | The ovh read-backs: every server ACTIVE; every Talos listener pool member ONLINE (up to TRIES reads, `ORRERY_POOL_DELAY_SECONDS` apart); no server port on Ext-Net; nothing named `orrery-` left in the region and no tagged floating IP; the image has `hw_qemu_guest_agent=yes`. Return 1 after a `✗`. |
| `rolling::nodes_table`, `rolling::load_cluster`, `rolling::ip_of NODE`, `rolling::via NODE` | The caller's view of the cluster for a rolling change (`upgrade.sh`, `nodes.sh`): the Nodes table (`name ip Ready kubelet-version`), the variables `table`, `cps` and `order`, a node's address, and a control plane other than NODE (NODE itself when it is the only one). Reads only. |
| `rolling::precheck_cluster` | Nothing changes unless every node is Ready, every etcd member answers and every Argo CD Application is Healthy; otherwise the caller's `decline`. |
| `rolling::switch_primary NODE` | When the database primary is on NODE, promotes a ready instance elsewhere and waits until it is primary, `<db>-rw` points at it and the Cluster is healthy. `die` (exit 1) when no instance elsewhere can take over. |
| `rolling::l2_handoff NODE` | Labels NODE `orrery.lab/maintenance` and waits (at most `ORRERY_L2_TIMEOUT_SECONDS`, default 30) until each L2 announcement lease it held has another holder; `die` (exit 1) on timeout. |
| `rolling::left_cordoned` | An exit hook: when the run stopped after its drain, says which node is left cordoned or labelled and how to resume. Returns the run's status. |
| `rolling::roll_node NODE STEP WAITING EXTRA ACTION` | The per-node sequence: switch the primary, hand off the L2 announcement, drain, `ACTION IP ENDPOINT`, wait until the node is Ready and etcd healthy and `EXTRA IP ENDPOINT` passes, uncordon, remove the label. |

`talos_endpoint` exists because the OVHcloud nodes have only a private address (decision 10): from your computer the only way to a node is the load balancer, one Talos listener port per node (`50001` for the first, and so on). On `ovh` it finds the node by its private IP in `network/hosts.ovh.json` and reads `api_address` and that node's `talos_port` from `endpoints.json` in the state directory, so every `talosctl` call is `-e <api_address>:<port> -n <private IP>` (the form proved in Task 4b; `-n` may name another node, as apid proxies). A missing `endpoints.json` stops with "run ORRERY_ENV=ovh make machines-up first"; no message shows its content. `run` (and `show` in `certs.sh`) print the address as `<api>` on `ovh`, while the command runs with the real value. `tests/talos-endpoint.bats` fails any `--endpoints` that does not come from `talos_endpoint`.

## Retries

`retry` (`lib/common.sh`) repeats a call that can be repeated, with a timeout on every try. Its warning names the command's base name, or `--label TEXT` when given (the Talos port probe uses it: `the Talos port probe of orrery-cp1`; a label never holds an address or a secret). The calls that use it: `tofu.sh` `init` (300 s), `plan` including `plan -destroy` (900 s), `show` and `output` (120 s), through its `tf_retry`; the OpenStack reads of `ovh-preflight.sh`, `ovh-check.sh` and `ovh-image.sh` (list and show; 60 s); and the `talosctl` and `kubectl` reads inside the waits of `etcd.sh`, `upgrade.sh`, `lib/rolling.sh` and `cluster.sh` (30 s, one try: the wait already polls, so a failed read is the answer "not yet").

- **Retried:** a read, or a step whose repeat changes nothing: `tofu init`, `plan`, `show`, `output`; `openstack ... show|list|issue`, `quota show`, `limits show`; `talosctl ... version|get|etcd status|etcd members|service`. In the saved-plan flow only the `plan` and `show -json` steps are retried.
- **Never retried:** `tofu apply` and `destroy`, `openstack ... create|set|delete`, `kubectl apply|delete|patch`, and `talosctl apply-config|upgrade|reboot`. A failed apply prints the make target to run again, which plans again; repeating a destroy plans what is left. The allow-list restore keeps its own loop (`ORRERY_ALLOWLIST_RESTORE_TRIES`), which plans again on each try and has no timeout, because a killed apply can leave the state lock held.
- **curl time limits** (not `retry`: a download is not an idempotent read to repeat). `image.sh` and `ovh-image.sh` pass `--connect-timeout 10 --max-time 1800 --speed-limit 10240 --speed-time 60` on the image download (30 minutes at most, and an abort below 10 KiB/s for 60 s), and `image.sh` passes `--connect-timeout 10 --max-time 60` on the schematic POST. Exit 28 is a timeout: see the troubleshooting entry. `probe.sh` (`--max-time 1`) and `naming-sync.sh` (`--max-time 30`) have their own limits; `addons.sh` `fetch_sha` (the Gateway API CRD file) passes `--connect-timeout 10 --max-time 120` beside its `--retry 5 --retry-all-errors` (curl applies the 120 s to each try), and `check/tools.sh` passes `--connect-timeout 10 --max-time 300 --retry 3 --retry-delay 5 --retry-connrefused` on each tool download (curl's own retry, not `retry`: it repeats only a timeout or an HTTP 408, 429, 500, 502, 503 or 504, honours `Retry-After`, and fails a 404 at once; no `--retry-all-errors`; the sha256 check after the download stays the only trust). A connection reset is not in curl's list: `tools.sh` wraps the call in a loop of at most 3 attempts, 5 s apart (`sleep`, which `tests/stubs/nosleep` replaces), that repeats only on curl exit 35, 52 or 56, prints `⚠ download of <tool> reset (curl exit N), attempt K of 3` for each repeat, and fails at once on any other exit; the final failure names the attempts. Worst case, each tool takes about an hour (3 attempts × curl's 4 tries × the 300 s `--max-time`), though a real reset fails in seconds. A partial file from a failed try is overwritten by the next (`-o`) and never reaches the sha256 check unless a try succeeds.
- **External commands only:** `timeout` cannot run a shell function, so `retry` never wraps one. The one form it takes is `retry … -- run_read CMD…`: `retry` does `run_read`'s job itself (the `▷` line with `-v`, once per try) and gives `timeout` the bare CMD. `retry … -- run CMD…` is refused with exit 2: a write is never retried. In `tofu.sh` the retried thing is the `tofu` command line (or `sg libvirt -c` around it), run by `_run_tf`, so every try's output goes through the same masking.
- **A missing thing is retried too:** `openstack flavor show` of a flavor that does not exist fails the same way as a dropped connection, so it takes the three tries (30 s of pauses) before the `✗`.
- `tests/retry.bats` checks the helper, and that no `retry` line in `scripts/` wraps an apply, create, set, delete, destroy, upgrade, reboot, apply-config or patch, or a `bash`, `sh` or `eval`.

## kubectl

Every kubectl call in `scripts/` goes through one of two arrays, made by `use_kubeconfig FILE` (`lib/common.sh`); a bare `kubectl` is a test failure (`tests/kubectl.bats`).

- **`KC`**: `kubectl --kubeconfig FILE --request-timeout=30s`, for a short call: `get`, `get --raw`, `apply`, `patch`, `label`, `cordon`, `uncordon`, `create --dry-run=server`, `delete --wait=false`. The API server must answer each request within 30 s.
- **`KCW`**: the same without a request timeout, for a verb that waits: `wait`, `rollout status`, `drain`, `logs -f`, `exec`, and `delete` (it waits for the object to go). The verb carries its own `--timeout`. The request timeout would cut a watch off after 30 s, and the verb would fail while the cluster is still working.
- **A read inside a wait** (a poll of a `wait_for`, an `until` loop) is `retry --attempts 1 --timeout 30 -- "${KC[@]}" ...`: one try, killed after 30 s, so a hung API server counts as "not yet" and the wait's own deadline ends it.
- **`need_cluster`** keeps its own 10 s probe (`/readyz`).
- `gitops.sh` wraps them as `k` (a read, `KC`), `kc` (a change, `KC`, printed with ▶) and `kcw` (a waiting verb, `KCW`).
- `kubectl-cnpg` is not covered: it is a plugin that starts a plain `kubectl` of its own (see the note in `certs.sh`).

## Renamed names

Task 10c renames the names a person types. Every old name keeps working until **2027-01-15** (`RENAMES_END` in `scripts/lib/common.sh` and in the `Makefile`; `tests/renames.bats` checks they match). It prints one line per run, `⚠ <old> is now <new>; <old> stops working on 2027-01-15`, and then works as the new name. If the old and the new name are both set to different values, the run stops with exit 2 and one `✗` line naming both. See the troubleshooting entries "`⚠ <name> is now <name>`" and "`✗ <name> and <name> are both set`". Each task of 10c adds its rows.

| Old | New | Until |
|---|---|---|
| `ORRERY_ENV=laptop` | `ORRERY_ENV=local` | 2027-01-15 |
| `ORRERY_NODES` | `ORRERY_NODES_FILE` | 2027-01-15 |
| `make up NODES=<file>` (and the other targets that take it) | `NODES_FILE=<file>` | 2027-01-15 |
| `~/.local/state/orrery/<files>` (local's state at the root) | `~/.local/state/orrery/local/` (`make state-move`) | 2027-01-15 |
| `~/.config/orrery/talos-secrets.yaml.age`, `talos-secrets-ovh.yaml.age` | `~/.config/orrery/local/talos-secrets.yaml.age`, `~/.config/orrery/ovh/talos-secrets.yaml.age` (`make state-move`) | 2027-01-15 |
| `GITOPS_TIMEOUT` | `ORRERY_GITOPS_TIMEOUT_SECONDS` | 2027-01-15 |
| `GITOPS_DNS_TIMEOUT` | `ORRERY_GITOPS_DNS_TIMEOUT_SECONDS` | 2027-01-15 |
| `CERT_TIMEOUT` | `ORRERY_CERT_TIMEOUT_SECONDS` | 2027-01-15 |
| `ORRERY_STOP_TIMEOUT` | `ORRERY_STOP_TIMEOUT_SECONDS` | 2027-01-15 |
| `ORRERY_READY_TIMEOUT` | `ORRERY_READY_TIMEOUT_SECONDS` | 2027-01-15 |
| `ORRERY_SERVICES_TIMEOUT` | `ORRERY_SERVICES_TIMEOUT_SECONDS` | 2027-01-15 |
| `ORRERY_L2_TIMEOUT` | `ORRERY_L2_TIMEOUT_SECONDS` | 2027-01-15 |
| `ORRERY_ALLOWLIST_SETTLE` | `ORRERY_ALLOWLIST_SETTLE_SECONDS` | 2027-01-15 |
| `ORRERY_ALLOWLIST_PAUSE` | `ORRERY_ALLOWLIST_PAUSE_SECONDS` | 2027-01-15 |
| `ORRERY_ALLOWLIST_RESTORE_PAUSE` | `ORRERY_ALLOWLIST_RESTORE_PAUSE_SECONDS` | 2027-01-15 |
| `ORRERY_HOST_TMP` | `ORRERY_HOST_TMP_DIR` | 2027-01-15 |
| `ORRERY_OVH_OPENSTACK_ENV` | `ORRERY_OVH_OPENSTACK_ENV_FILE` | 2027-01-15 |
| `ORRERY_OVH_ENV` | `ORRERY_OVH_ENV_FILE` | 2027-01-15 |
| `ORRERY_LOG` | `ORRERY_LOG_ENABLED` | 2027-01-15 |
| `OVH_SECURITY_GROUP=on` or `off` | `ORRERY_OVH_SECURITY_GROUP_ENABLED=1` or `0` | 2027-01-15 |
| `scripts` (target) | `scripts-check` | 2027-01-15 |
| `tofu` (target) | `tofu-check` | 2027-01-15 |
| `actions` (target) | `actions-check` | 2027-01-15 |
| `secrets` (target) | `secrets-check` | 2027-01-15 |
| `rules` (target) | `rules-check` | 2027-01-15 |
| `certs` (target) | `certs-check` | 2027-01-15 |
| `capacity` (target) | `capacity-check` | 2027-01-15 |
| `image` (target) | `image-fetch` | 2027-01-15 |
| `probe` (target) | `probe-run` | 2027-01-15 |
| `writer` (target) | `writer-run` | 2027-01-15 |
| `writer-verify` (target) | `writer-check` | 2027-01-15 |
| `reboot` (target) | `nodes-reboot` | 2027-01-15 |
| `upgrade-talos` (target) | `talos-upgrade` | 2027-01-15 |
| `upgrade-k8s` (target) | `k8s-upgrade` | 2027-01-15 |
| `ca-cert` (target) | `ca-export` | 2027-01-15 |
| `render-cilium` (target) | `cilium-render` | 2027-01-15 |
| `render-check` (target) | `cilium-check` | 2027-01-15 |
| `admission-check` (target) | `drill-check-images` | 2027-01-15 |
| `etcd-offsite` (target) | `etcd-offsite-backup` | 2027-01-15 |
| `talos-bundle` (target) | `talos-secrets-export` | 2027-01-15 |
| `DURATION=` | `DURATION_SECONDS=` (`--duration-seconds`; probe-run, writer-run) | 2027-01-15 |
| `AVOID="a b"` | `AVOID_NODES=a,b` (`--avoid-nodes`; comma separated) | 2027-01-15 |
| `FILE=` of etcd-recover | `SNAPSHOT_FILE=` (`--snapshot-file`) | 2027-01-15 |
| `FILE=` of writer-check (was writer-verify) | `ACKS_FILE=` (`--acks-file`) | 2027-01-15 |
| `FILE=` of host-report | `WATCH_FILE=` (`--watch-file`) | 2027-01-15 |
| `BUILD=`, `DIR=`, `NAME=` of etcd-offsite-fetch | `BUILD_ID=`, `OUTPUT_DIR=`, `SNAPSHOT_NAME=` (`--build-id`, `--output-dir`, `--snapshot-name`) | 2027-01-15 |
| `ARGS=--keep` of etcd-offsite-fetch | `KEEP=1` (`--keep`) | 2027-01-15 |
| `ARGS=--keep-image` of ovh-check | `KEEP_IMAGE=1` (`--keep-image`) | 2027-01-15 |
| `INTERVAL=`, `OUT=` of host-watch | `INTERVAL_SECONDS=`, `OUTPUT_FILE=` (`--interval-seconds`, `--output-file`) | 2027-01-15 |
| `MARGIN=`, `SCRATCH=` of host-report | `MARGIN_GIB=`, `SCRATCH_GIB=` | 2027-01-15 |
| `VERSION=` of talos-upgrade and k8s-upgrade | `TO_VERSION=` (`--to-version`) | 2027-01-15 |
| `CERT_MIN_DAYS` (environment) | `MIN_DAYS=` (`certs.sh check --min-days`) | 2027-01-15 |
| `PROBE_HOST`, `PROBE_CACERT`, `PROBE_ADDR` (environment) | `HOST=`, `CA_CERT_FILE=`, `ADDRESS=` (`probe.sh run --host`, `--ca-cert-file`, `--address`) | 2027-01-15 |
| `GITOPS_REVISION` (environment) | `REVISION=` (`gitops.sh up --revision`) | 2027-01-15 |
| `scripts/writer.sh verify FILE` | `scripts/writer.sh check --acks-file FILE` | 2027-01-15 |
| `scripts/writer.sh run SECONDS --avoid NODE` | `scripts/writer.sh run --duration-seconds N --avoid-nodes A,B` | 2027-01-15 |
| `scripts/drill.sh images` | `scripts/drill.sh check-images` | 2027-01-15 |
| `scripts/probe.sh run SECONDS` | `scripts/probe.sh run --duration-seconds N` | 2027-01-15 |
| `scripts/upgrade.sh talos VERSION`, `kubernetes VERSION` | `scripts/upgrade.sh talos --to-version VERSION`, `kubernetes --to-version VERSION` | 2027-01-15 |
| `scripts/nodes.sh reboot NODE` | `scripts/nodes.sh reboot --node NODE` | 2027-01-15 |
| `scripts/etcd.sh recover FILE` | `scripts/etcd.sh recover --snapshot-file FILE` | 2027-01-15 |
| `scripts/etcd-offsite.sh fetch NAME --build ID --to DIR` | `scripts/etcd-offsite.sh fetch --snapshot-name NAME --build-id ID --output-dir DIR` | 2027-01-15 |
| `scripts/host.sh watch --interval S --out FILE`, `report FILE` | `scripts/host.sh watch --interval-seconds S --output-file FILE`, `report --watch-file FILE` | 2027-01-15 |

### Make variables count only on the command line

A value for one target (`DURATION_SECONDS`, `NAME`, `FILE`, `HOST`, `KEEP`, ...) counts only when it is given on the `make` command line, as `make probe-run DURATION_SECONDS=300`. GNU make imports every environment variable as a make variable, so an exported `NAME` or `HOST` (some shells and tools export them) would otherwise become an option or trigger an old-name alias without anyone asking. An environment value of these variables, old names included, is ignored by `make`. The run-wide settings (`ORRERY_*`, `DRY_RUN`) are environment settings and are not affected. Run a script directly and its old environment names (`PROBE_HOST`, `GITOPS_REVISION`, `CERT_MIN_DAYS`) still work with the ⚠ until the date above.

## Redaction

What a person reads (a terminal, a pasted log) must not hold the owner's addresses, the OVHcloud project, the account or the R2 keys. `lib/redaction.sh` keeps a list of registered values and masks them; it is modelled on Lodestar's `lib-redact.sh`.

- **What is registered.** `ovh_env::load`: the password, user name, project ID and auth URL. `ovh_env::load_owner_cidrs`: each owner CIDR and its bare address. `backup_read`: the endpoint (and its host), bucket and both keys. `talos_endpoint` and `_redact_api`: the load balancer's address, shown as `<api>`. The list lives in an unexported shell array and reaches awk only as an environment assignment on the awk command itself, so no child process (tofu, openstack, kubectl) inherits it and no command line shows it.
- **What is masked.** Every registered value becomes `***`, longest first, by literal match (no regular expressions). A value that starts or ends with a digit is not matched inside a longer number: `10.0.0.1` leaves `10.0.0.11` and `110.0.0.1` alone. Under `ORRERY_ENV=ovh` a UUID becomes `<id>`. Versions (`v1.36.7`), ports and durations pass.
- **Where it runs.** `tofu.sh` under ovh: `init`, `validate`, `plan`, `apply` and `destroy` run through `redaction::run`, stdout and stderr; with `-json` anywhere, and for `output`, `show` and every other subcommand, only stderr is masked, because stdout is data (`output -raw kubeconfig` must stay byte for byte). `_on_err` masks the failing command's text. The `▶` line, the ERR line and the banner mask each argument raw first, then quote it (`_quote_argv`): a masked argument is single-quoted, so a secret with a space, `$` or a quote cannot slip past in its escaped form. `ovh-preflight.sh`, `ovh-check.sh` and `ovh-image.sh` print only counts, names and data and do not change. The laptop roots are not masked.
- **The data-channel rule.** Never put a stdout that another command or a file reads through a masking filter. Use `redaction::run --stderr-only`.
- **By hand.** `scripts/redact.sh` reads stdin and writes it masked, loading what the current environment's scripts register (the R2 file; under ovh also the credentials file, the owner file and the API address): `kubectl ... 2>&1 | scripts/redact.sh`. A file it cannot find is named on stderr (`not loaded`); its values are then not masked. The filter prints no `⚠` of its own (a renamed-name warning the piped script printed shows once, not twice); its errors still print.
- **A limit.** Output with no newline (tofu's `Enter a value:` prompt) appears only when the line ends, because the filter works by lines.
- **Tests.** `tests/redact.bats` registers `SENTINEL-...` values from fixtures under the test's own `HOME` and fails when one reaches stdout or stderr of `tofu.sh ovh plan|apply`, `_on_err` or `scripts/redact.sh`; it also checks that a child of `redaction::run` cannot see the list and that no script redefines a library function.

## Writing a script

Start from `scripts/scripts-skeleton.sh` (no execute bit, run by no make target): a script that writes one line to a file in the state directory and reads it back, with each convention below once and a comment naming its standard rule. Copy it, rename it by `NAMING.md` (an area word first), and delete what you do not need. `DRY_RUN=1 scripts/scripts-skeleton.sh` shows it on either environment; `tests/skeleton.bats` runs it. `.editorconfig` carries the indentation `shfmt -i 2 -ci` expects (`tests/skeleton.bats` checks that the two agree).

1. **Source the library:** `source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"` after `set -Eeuo pipefail`, then `use_lib NAME` for any other library; the header states the purpose, then three lines, `# Usage:`, `# Environment:` and `# Exit codes:` ([the header](#the-header-and-the-data-line)); `usage` ends with `help_common`, and `parse_args "$@"` reads the shared flags ([what every script does](#what-every-script-does), [the library](#the-library)).
2. **Every per-environment value from a `common.sh` function** (`orrery_state_dir`, `orrery_nodes_file`, `orrery_endpoints_file` and the others, AGENTS.md "Always"), and `need_local` for a laptop-only script ([environments](#environments), [guards](#guards)).
3. **Guards first:** `need_cmd` for each tool, `need_local` or `need_lab`, `need_file` and `need_secret_file` for inputs, `need_cluster` before the first call to the API (every script that reaches the cluster runs it first, after the argument parse and the environment guards, so `-h` and usage errors still work with the lab down; `tests/guards.bats` scans for it, with a short list of reasoned exceptions); then `run_banner` and, for a script that changes state, `env_lock TARGET` ([guards](#guards), [the run lock](#the-run-lock)). There is no `need_env`: a required variable is checked by hand with a `✗` line and exit 2.
4. **Stdout is data or for people:** a script whose stdout is data calls `data_script` (no banner, no result line) and is never redacted; every other script prints for people on stderr ([what every script does](#what-every-script-does)).
5. **Output that can hold secrets goes through `redaction::run`** (or `redaction::stream`); a loader registers each secret with `redaction::add`, and nothing secret travels in argv (AGENTS.md, "Always") ([redaction](#redaction)).
6. **`retry` only for an idempotent read**, always with `--timeout`, and `--label TEXT` to name the call in the warning; never around an apply, create, delete or patch ([retries](#retries)).
7. **A tofu apply goes through the saved-plan flow** (plan, show, confirm, apply that plan) ([the apply flow](#the-apply-flow)).
8. **Data loss asks `confirm_break_glass OP`**; `confirm` is for the other destructive steps ([confirmations](#confirmations)).
9. **A post-check reads the outcome back**, not the exit code: a `post::` function from `scripts/lib/post.sh` where one exists (or one of your own, snake_case, as the skeleton does), a `✓` or `✗` line each, then `summary` ([every target checks its outcome](#every-target-checks-its-outcome)).
10. **Tests first** (`tests/<name>.bats`): stubs only, put on `PATH` through `stub_path`, `HOME` in `BATS_TEST_TMPDIR`, no live call ([tests](#tests)); a sentinel value for each secret, an entry for each environment, and the failing case; the new name passes `scripts/check/names.sh` ([tests](#tests), [the names gate](#the-names-gate)).
11. **Docs and runbooks in the same PR:** the runbook, a [troubleshooting](troubleshooting.md) entry for each new message, a `records/findings.md` entry (AGENTS.md, "Always"); run every check inside the memory cap (AGENTS.md, "Always").

### The header and the data line

Every script in `scripts/` and `scripts/check/` starts with its purpose and then three lines, as `scripts/scripts-skeleton.sh` shows:

```
# Usage: scripts/scripts-skeleton.sh [-q]
# Environment: ORRERY_EXAMPLE_FILE, ORRERY_EXAMPLE_SECONDS
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
```

`# Environment:` names the variables of the script's own (not `DRY_RUN`, `NO_COLOR`, `ORRERY_YES`, `ORRERY_TS` or `ORRERY_ENV`, which every script shares); `# Exit codes:` the codes it can end with, a child's included, each a number followed by words with no digit. The `-h` text carries the same facts: the same names in its `Environment:` section (the first word of each indented line) and every code it names for the script itself. `tests/script-headers.bats` compares the two, so a variable added to one without the other fails. A library has no `-h` and no such lines: it carries `# shellcheck shell=bash` and one purpose line, and it has no execute bit (sourced, never executed; the test checks the bit and the git index mode 100644, not an exact mode, which a checkout takes from the umask; `common.sh` is executable on purpose, to refuse a direct run).

A script whose stdout is data says so in a fourth line: `# stdout: data` (all of it) or `# stdout: data: fetch, render-apps` (those subcommands), for `image.sh`, `ovh-image.sh`, `virt.sh`, `tofu.sh`, `addons.sh` and `etcd.sh`. These scripts do not call `data_script` (it would silence their progress lines); their progress goes to stderr and stdout holds the data only. `tests/script-headers.bats` parses the line and checks each named subcommand against `-h`. `probe.sh` and `host.sh` are for people and have no line.

**Deviations from the Lodestar shell standard** carry a `# standard SNN: <reason>` comment at the code they excuse: `virt.sh` parses its own options (S11: a virsh wrapper; only `-c` is allowed before the subcommand); `image.sh` and `ovh-image.sh` trust the first download of the image (S63: the factory publishes no checksum; the pin is committed after the first download and every later run is verified); `ovh-image.sh` has no host check (S36: it uploads a guest image, so the host's architecture does not matter).

**The host check (S36).** `image.sh` builds the image for the local KVM host, so it needs `uname -s` = `Linux` and `uname -m` = `x86_64`; on anything else it exits 2 with `image.sh builds the image for the local KVM host and needs Linux x86_64; this host is <os> <arch>`, before any download. `-h` does not need it.

**Temporary files (S52).** No script sets a global `umask`. A private directory comes from `make_private_dir` (library table). A secret output of `certs.sh` (the bundle, its `.prev`, the `.pre-import` and `.pre-rotate` copies, the talosconfig, the kubeconfig) is written to a temporary name next to its target with `umask 077` and renamed into place, with mode 600, so a reader never sees a half-written file.

## Tests

`make scripts-check` runs shellcheck (`.shellcheckrc`: `external-sources`, `require-variable-braces`, `check-unassigned-uppercase`) over `scripts/**/*.sh`
and `tests/*.bats`, `shfmt -d -i 2 -ci` over the scripts, `ruff check` and `ruff format --check` (`ruff.toml`: rule sets E, F, W, I, B, UP and S, Python 3.13) and
`mypy --strict` (`mypy.ini`) over `scripts/*.py` and `tests/*.py`, `bats tests/` and `scripts/check/versions.sh`. `make scripts-fmt` (`scripts/check/scripts-fmt.sh`) applies the fixes ruff offers
(`ruff check --fix`, `ruff format`); mypy findings need a hand edit. Both tools are pinned (`make tools`: ruff by sha256, mypy from `tools/requirements/mypy.txt`).
No Python file under `scripts/` and `tests/` is exit 2, never a pass. A `# noqa: <rule>` needs its reason on the same line (`scripts/safe_extract.py` has one, S202). `tests/check-python.bats` runs the two steps
with the real tools over a copy of the files. The Python files carry type hints only: behaviour is guarded by `tests/compare-configs.bats` and `tests/docs.bats`. `tests/characterization.bats`
compares the stub call log of `gitops up/down`, `stop`, `start` and `down` with `tests/golden/`: a refactor may change how a script talks to you,
not which commands it runs. Change a golden file only in a commit of its own, with the reason in the message.

**No live calls.** A test uses the stubs in `tests/stubs/`. A new stub goes in a per-test directory, put on `PATH` only through `stub_path` (`load lib/stub-path`; `tests/stub-path.bats` checks it). A shared stub only gains opt-in variables, off by default. Fixtures with secret-shaped names (`backup-s3.env`, `ovh-openstack.env`, `ovh.env`) live under the test's own `HOME` in `BATS_TEST_TMPDIR`, never in `~/.config`.

**Parallel run.** The bats step runs `BATS_JOBS` test files at once (`bats --jobs N --parallel-binary-name rush --no-parallelize-within-files`; `rush` is a pinned tool, `make tools`). The default is the number of cores (`getconf _NPROCESSORS_ONLN`), so a 2-core CI runner uses 2 jobs; a value that is not a positive integer is exit 2. The result line names the job count (`✓ bats tests/ (24 jobs)`).

```
make scripts-check BATS_JOBS=1        # serial, as before; needs no rush
make scripts-check BATS_JOBS=4        # 4 files at once
```

`BATS_JOBS` is run-wide: give it in the environment (`BATS_JOBS=1 make scripts-check`) or on the `make` line; empty means the default. One file, as the Makefile's `PATH` has it:

```
PATH="$PWD/.tools/bin:$PATH" BATS_TEST_TIMEOUT=60 .tools/bin/bats tests/<file>.bats
```

A file that cannot run beside others (a fixed port, a wall-clock bound a busy machine breaks) carries `# bats file_tags=serial` after its first line. Then `scripts.sh` runs everything else with `--filter-tags '!serial'` in parallel, and the tagged files in a second, serial pass; both count toward the one `bats tests/` line. Prefer fixing the test (a path under `BATS_TEST_TMPDIR`, a stubbed `sleep`: `tests/stubs/nosleep`); no file is tagged today.

The bats step runs without the run-wide settings of the caller (`ORRERY_VERBOSE` from `V=1`, `ORRERY_ENV`, `ORRERY_YES`, `ORRERY_NODES_FILE`, `ORRERY_PINS_DIR`, `DRY_RUN`), and `tests/setup_suite.bash` unsets every `ORRERY_*`, `DRY_RUN` and `NO_COLOR` for a bats run by hand. `GITHUB_ACTIONS` and `CI` are unset by `setup_suite.bash` as well; `scripts.sh` leaves them as they are. `tests/gitops*.bats` share `tests/lib/gitops-fixture.bash`.

### The names gate

`scripts/check/names.sh` reports the names that break `NAMING.md`, reading the tracked files (`git ls-files`). `make scripts-check` runs it after the other checks, as `names.sh`: the gate blocks, so any violation exits 1 and fails `make scripts-check` and the CI "Scripts" job. `names.sh --report` lists the violations and exits 0 (for listing only). A stale or malformed exception line fails in both modes.

One line per violation on stdout, `names: <RULE> <subject>: <why>`, then `names: N violations, M excepted (mode)`. The subject is a path, `path:name` or `Makefile:target`, never a line number. The rule ids are those of `NAMING.md` (convention 2.1.0). The area words come from its `Area words:` line (a missing line exits 2). The rules:

| Rule | What it reports |
|---|---|
| N1 | a "Not" word of the glossary (section 1, read from the table). A lowercase entry matches a whole `_`, `-` or `::` segment (or run of segments) of a function name, file stem or make target; an UPPER_SNAKE entry matches a whole variable name; an entry with `<...>` or a space is not machine-checked; text in parentheses is not an entry; the six runbook file names of N10.1 (`docs/operations/{setup,deploy,operate,debug,teardown,troubleshooting}.md`) are skipped; a cell saying "as target names" scopes all its words to make targets |
| N2.4 | a `.sh`, `.bats`, `.md`, `.yaml`, `.yml`, `.json`, `.tf`, `.tftest.hcl` file name that is not kebab-case, a `.py` that is not snake_case (the ecosystem forms are built in) |
| N2.6 | a Markdown file under `records/` or `docs/adr/` whose name starts with digits but not exactly four digits and `-` |
| N2.7, N2.8 | `-ovh` or `-laptop` before the extension: a data file is `<name>.<env>.<ext>` (N2.7); a `.sh` or `.py` program puts the environment first, `ovh-<name>.sh` (N2.8) |
| N3.3, N3.4 | an environment variable we assign under a prefix a tool reserves (N3.3: every form, `NAME=value cmd` included), or without `ORRERY_` (N3.4: `export`, `: "${NAME:=...}"`, `NAME=value` in front of one of our scripts, Makefile `export` and `?=`, a read `${NAME:-x}`, `${NAME-x}`, `${NAME:?x}`, `${NAME:+x}`, `${NAME:=x}` or `[[ -n\|-z "${NAME}" ]]` of a name neither that file nor `common.sh` assigns (the tools' and platform's `KUBECONFIG`, `HOME`, `XDG_*`, `GITHUB_*`, `TF_*`, `BATS_*`, `LC_*`, `OS_*` and the like are skipped), and a workflow `env:` name some script reads; `NAME=value yq ...` is plumbing for that call and is skipped); the tools' own names are a list in the gate |
| N3.6, N3.8 | in N3.4's scope: a name starting `ENABLE_` or `DISABLE_` (after `ORRERY_`) or ending `_ENABLE` or `_ON` (N3.6); a name ending `_TIMEOUT`, the unit is missing (N3.8); a read whose default is a whole number must end in `_SECONDS`, `_DAYS`, `_GIB`, `_MIB`, `_PERCENT`, `_TRIES` or `_COUNT` (N3.8). An OpenTofu variable ending `_timeout` is N3.8 too |
| N4.1 | a make target whose first segment is not an area word, a bare target that is not a whole-system verb (`help`, `tools`, `up`, `down`, `start`, `stop`, `check`, `status`, `plan`, `apply`, `render`, `fmt`, `lint`, `test`), or a `scripts/*.sh` or `scripts/check/*.sh` file stem whose first segment is neither (not `scripts/lib/`, not `.py`) |
| N4.3 | a target `test-<suite>`; the form is `<suite>-test` |
| N5.2 | in a script of `scripts/` or `scripts/check/` (and `scripts/lib/common.sh`), a function whose name is not `^_?[a-z][a-z0-9_]*$` (snake_case) |
| N5.3 | in `scripts/lib/<stem>.sh` other than `common.sh` (the flat core), a function that is not `<lib>::<name>` or `_<lib>::<name>`, `<lib>` being the stem with `-` written `_` |
| N5.4 | `do_*` and `require_*` functions (`cmd_<verb>` and `need_<thing>`) |
| N5.5 | an UPPER_SNAKE name assigned at two or more places in one file (bare `NAME=` or `NAME+=`; `local`, `readonly`, `export` and one-command prefixes do not count): "a global that changes is lower_snake"; an UPPER_SNAKE global of one or two letters; the old names `KC`, `KCFG`, `TC`, `PLAIN`, `KEY`, `BACKUP_S3`, `ORRERY_ROOT` |
| N5.6 | a long option in a `case` pattern of a script (`--name)`, `-h \| --name=*)`) that is not kebab-case, `--[a-z0-9]+(-[a-z0-9]+)*`; short options are not read, and neither is a `case` written on one line (option parsing here is always one pattern per line) |
| N6.1 | an OpenTofu `resource`, `data`, `variable`, `output`, `module` or `locals` name that is not snake_case |
| N6.3, N6.6 | a variable starting `enable_` (N6.3); a `versions.tf`, a `variable` block outside `variables.tf` or an `output` block outside `outputs.tf` (N6.6) |
| N7.3 | a label or annotation key under our own prefix other than `lodestar-platform.github.io/` |
| N8.2 | a workflow file or job id that is not kebab-case; `ci.yml` without the job `ci-ok` named "CI OK" |
| N11.4 | a fixture case under `tests/fixtures/` named `ok`, `bad`, `allow`, `allowance`, `fits`, `nofit` or `off-use` |
| N17 | the shared part of `NAMING.md` no longer matches the sha256 in its line 1 ("edited by hand; run make naming-sync"), or line 1 is missing or malformed |

Review-only (not machine-checked): the keys of data files (N0), "verb first" in a function name (N5.2), what a verb means (`verify` only for cryptography), `this` and the role nouns (N6.2), N5.1, N5.5's "locals are declared `local`" and constants being `readonly`, N5.6's short-letter meanings and N5.7.

#### naming-sync

`scripts/naming-sync.sh [--from FILE|URL] [--check]` (`make naming-sync [FROM=<file or URL>]`) copies the shared part of the convention (between the `naming:shared` markers) into `NAMING.md` and rewrites line 1, `<!-- lodestar-naming X.Y.Z sha256=<hex> -->`: the sha256 is that of the lines strictly between the markers. The default source is `https://raw.githubusercontent.com/lodestar-platform/.github/main/NAMING.md` (`curl -fsSL --max-time 30`); the version is the source's line 1 or its `**Version X.Y.Z**`. With `--check` it changes nothing and exits 1 when the two shared parts differ, naming both versions. A source without both markers exits 2. Never edit the shared part by hand: N17 fails.

`tools/naming-exceptions.txt` holds the accepted names, one `<RULE> <subject-glob>  # <reason>` per line; blank lines and lines starting with `#` are allowed. A line without a reason is malformed and a line that matches no violation is stale: both exit 1, in either mode. `tests/names.bats` covers every rule with one violating and one conforming scratch repository, the exceptions file and both modes.

## Conformance

The Lodestar shell standard (draft 6, 2026-12-14) has 60 S-rules. This table maps each to what holds it; `tests/shell-standard.bats` (S90) checks that every named test exists in its file and that every rule of the standard has a row. A rule held by `review` is a judgement the named person makes in the PR; the CI cannot read wording. `tests/shell-standard.bats` also holds the rules that can be read off the scripts and were tested nowhere else (S01, S03, S05, S12, S40, S54, S80, S82, S85, S94). The C-rules are not in the table: AGENTS.md ("Always") and the PR checklist hold them.

| Rule | How it is held | Test, or who checks |
|---|---|---|
| S01 | test | `shell-standard.bats: S01: every script starts with #!/usr/bin/env bash; a library has no shebang and starts with # shellcheck shell=bash, or says why in a standard S01 comment` |
| S02 | test | `script-headers.bats: every script has a header of Usage, Environment and Exit codes lines` `script-headers.bats: every script's header names the same variables and exit codes as its -h` |
| S03 | test | `shell-standard.bats: S03: every script sets set -Eeuo pipefail, or says why in a standard S03 comment` |
| S04 | test | `use-lib.bats: no script in scripts/ sources a library other than common.sh directly: it uses use_lib (S04)` `guards.bats: sourcing the library twice is a no-op, and a child script still loads its own copy` |
| S05 | test | `shell-standard.bats: S05: a library run instead of sourced says it is a library and exits 2; -h exits 0 (common.sh: tests/common.bats)` `common.bats: the library is executable as a script: -h says it is a library` `glyphs.bats: bash check: _bash_ok 4 refuses with exit 2 and the message, _bash_ok 5 accepts` |
| S06 | review | the author and the reviewer: one subcommand set per resource, a flat script for one action |
| S07 | test | `redact.bats: no script redefines a library function` `common.bats: every script sources lib/common.sh and defines no die, refuse, bad or say of its own` |
| S10 | test | `common.bats: every script answers -h with its usage and exit 0` `common.bats: every script answers an unknown option with the usage on stderr and exit 2` |
| S11 | test | `flags.bats: -h of every script names -n/--dry-run, -y/--yes (never break-glass) and -t/--timestamps (R9a-11)` `flags.bats: -n, -y and -t export DRY_RUN, ORRERY_YES and ORRERY_TS to a child script` |
| S12 | test | `shell-standard.bats: S12: no script calls getopt, which is not portable to macOS (getopts, the builtin, is fine)` |
| S20 | test | `script-headers.bats: a data script says which subcommands write data to stdout` |
| S21 | test | `glyphs.bats: no script prints a bare glyph: every ✓ ✗ ⚠ ▶ outside common.sh comes from a G_ variable or a printer` `glyphs.bats: glyphs: ORRERY_ASCII=1 gives the ASCII set under UTF-8` |
| S22 | test | `common.bats: a non-terminal gets no escape codes` `common.bats: NO_COLOR=1 prints no escape codes, even on a terminal` `common.bats: TERM=dumb prints no escape codes, even on a terminal` |
| S23 | test | `common.bats: with GITHUB_ACTIONS=true, die prints an ::error:: line` `common.bats: with GITHUB_ACTIONS=true, a banner opens a group and the summary closes it` |
| S24 | test | `banner.bats: plain form: title, environment with git state, UTC time with run id, command; all on stderr` `banner.bats: no script that declares data_script calls run_banner on its data path` |
| S25 | test | `guards.bats: every call to an external tool is shown: through run or the read wrapper, or listed with its reason` `common.bats: run quotes its arguments so the printed line can be pasted` |
| S26 | test | `steps.bats: the table lists each step with its duration, before the result line, which stays last` `common.bats: a script that dies still ends with a result line` |
| S27 | test | `flags.bats: start_output with ORRERY_TS=1 stamps stdout and stderr; without it nothing changes` |
| S28 | review | the reviewer: a ✗ line names the fix; every new message has a troubleshooting.md entry (AGENTS.md, "Always") |
| S30 | test | `common.bats: need_cmd exits 127 and says make tools` |
| S31 | review | the reviewer: the library has no need_env; a required variable is checked by hand with a ✗ line and exit 2 ("Writing a script", item 3) |
| S32 | test | `guards.bats: need_secret_file: mode 644 is refused; 600 and 400 pass` `guards.bats: need_secret_file: a symlink is refused, even to a good file` |
| S33 | test | `guards.bats: refuse_root: a root uid is refused with one line and exit 2` `guards.bats: need_lab refuses root, and a script that does not call it (every scripts/check/ script) is not stopped` |
| S34 | test | `guards.bats: every script that calls the cluster checks it first: need_cluster before the first kubectl, helm or kubectl-cnpg call` |
| S35 | test | `env-contract.bats: no per-environment file name outside lib/common.sh` |
| S36 | test | `image.bats: image.sh refuses a host that is not x86-64 Linux: exit 2, naming what it found and what it needs, nothing downloaded` |
| S40 | test | `shell-standard.bats: S40: env files are read as data: every source line of a script names a library of scripts/lib/` `redact.bats: a child of redaction::run does not see the registered values in its environment or its command line` |
| S41 | test | `common.bats: confirm refuses with no terminal and no ORRERY_YES, naming the variable` `common.bats: ORRERY_YES=1 answers confirm` |
| S42 | test | `common.bats: confirm_break_glass: ORRERY_YES=1 alone exits 2 naming ORRERY_BREAK_GLASS and the operation; a wrong name exits 2` `flags.bats: -y does not answer a break-glass operation: exit 2, naming ORRERY_BREAK_GLASS` |
| S43 | test | `flags.bats: -n makes run print the command and skip it` `common.bats: DRY_RUN=1 prints the command and does not run it` |
| S44 | test | `saved-plan.bats: no terminal and no ORRERY_YES: exit 2 after the summary, nothing applied` `saved-plan.bats: a stale plan: exit 1 with the message, once` `saved-plan.bats: no script, doc or Makefile line pipes yes into a command (records/ is history and excluded)` |
| S45 | test | `common.bats: refuse_policy: ✗ the message, the result line, exit 3` |
| S46 | test | `lock.bats: the mutating targets call env_lock after run_banner, and no read-only script does` `lock.bats: DRY_RUN=1 takes no lock` |
| S50 | test | `common.bats: the error trap names the file, the line and the failed command` `signals.bats: a failing plain command names its own file:line and text` |
| S51 | test | `signals.bats: no script sets an EXIT, INT, TERM or HUP trap except the allow-list` `signals.bats: cleanup_keep: a registered directory goes, except what it holds that is kept (the kept path and its parents stay)` |
| S52 | test | `certs.bats: temp directories are private and certs outputs keep their modes` `common.bats: orrery_tmpdir: a private directory under XDG_RUNTIME_DIR (else the state directory), removed at exit` |
| S53 | test | `retry.bats: retry never wraps a non-idempotent command` `retry.bats: retry never wraps a non-idempotent command: the scan sees a write verb, a shell and a tofu apply` |
| S54 | test | `shell-standard.bats: S54: every curl call a script runs has --max-time` `kubectl.bats: use_kubeconfig: KC has the 30 s request timeout, KCW has none, both the kubeconfig` |
| S55 | test | `script-headers.bats: every script's header names the same variables and exit codes as its -h` `env-contract.bats: every wrong-environment refusal exits 2` |
| S60 | review | the reviewer: a change reads its inputs, tools, reachability and current state first (the guards of "Writing a script", item 3) |
| S61 | test | `post.bats: post::cluster_up: reads all three, so one ✗ does not hide another` `post.bats: post::nodes_ready: every node of the nodes file is Ready` |
| S62 | test | `status.bats: a clean host reports no leftovers and exits 0 with --check` |
| S63 | test | `tools.bats: a checksum mismatch refuses, names the tool, and installs nothing` `image.bats: a sha256 mismatch deletes the download and exits 1, naming both sums` |
| S70 | test | `runlog.bats: the log exists: mode 600 in a 700 directory, named <UTC time>-<run id>-<target>, every line with a UTC time` `runlog.bats: the newest 30 logs are kept` |
| S71 | test | `redact.bats: longest first: abcd and abcdefgh registered, xabcdefghx becomes x***x` `redact.bats: the digit rule: 10.0.0.1 leaves 10.0.0.11 and 110.0.0.1 alone` |
| S72 | test | `redact.bats: scripts/redact.sh masks everything the ovh scripts register, and the API address` |
| S80 | test | `shell-standard.bats: S80: .shellcheckrc enables require-variable-braces and check-unassigned-uppercase` `check-scripts.bats: scripts.sh: every step passes: six ✓ lines in order, the result line, exit 0` |
| S81 | test | `skeleton.bats: .editorconfig agrees with the shfmt flags scripts/check/scripts.sh passes` |
| S82 | test | `shell-standard.bats: S82: every script is named by a bats file` |
| S83 | test | `runlog.bats: a value registered before the log starts, after it starts and by a child script is masked in the log, the private dir and TMPDIR hold no SENTINEL after` `redact.bats: tofu.sh ovh plan and apply: no registered value reaches stdout or stderr, the stub's data lines are masked` |
| S84 | test | `characterization.bats: gitops up: kubectl, helm calls and manifests` `characterization.bats: cluster up: tofu apply, then the two client files, then the encrypted secrets bundle` |
| S85 | test | `shell-standard.bats: S85: CI runs the lint and the tests through make scripts-check, after make tools installs the pinned tools` `tools.bats: a pin without a sha256 is refused` |
| S88 | test | `docs.bats: every public library function has a scripts.md row, and every row names a function that exists` |
| S89 | test | `skeleton.bats: -h exits 0 and the usage names its environment variables and exit codes` `skeleton.bats: the skeleton shows each convention of Task 9 once, citing its rule: header (S02), flags (S11), glyph printer (S21), use_lib (S04), make_private_dir (S52), step (S26), fail_usage (C07)` |
| S90 | test | `shell-standard.bats: S90: every rule in the conformance table names a test that exists, and every S-rule of the standard has a row` |
| S91 | test | `shell-standard.bats: S91: every '# standard SNN:' comment names a rule and a reason, and appears in the deviations list` |
| S92 | test | `redact.bats: no file name in scripts/lib/ equals a file name in scripts/ or scripts/check/` |
| S93 | test | `paths-display.bats: no message names the test HOME: paths print as ~/…` |
| S94 | test | `stub-path.bats: no bats file puts a stubs dir on PATH by hand` `shell-standard.bats: S94: the suite runs every test under a per-test timeout of at least 60 s` |
| S95 | test | `guards.bats: every call to an external tool is shown: through run or the read wrapper, or listed with its reason` `verbose.bats: with -v every read prints a masked ▷ line on stderr before it runs` `guards.bats: every # not wrapped: marker in scripts/ gives its reason` |

## Deviations

A deviation from the standard carries a comment `# standard SNN: reason` next to the code (S91). `tests/shell-standard.bats` compares the comments in `scripts/` with this list, both ways, so a new deviation needs a row here.

| File | Rule | Reason |
|---|---|---|
| `scripts/lib/common.sh` | S01 | run directly on purpose (`-h` says it is a library), so it keeps its shebang and its execute bit |
| `scripts/openbao-apply.sh` | S01 | it runs in the Pod of the config job, on the OpenBao image, which has a POSIX sh and no bash |
| `scripts/openbao-apply.sh` | S03 | POSIX sh has no pipefail and no ERR trap; every command whose failure counts is checked by itself |
| `scripts/openbao-snapshot.sh` | S01 | it runs in the Pods of the snapshot job, on images that have a POSIX sh and no bash |
| `scripts/openbao-snapshot.sh` | S03 | POSIX sh has no pipefail and no ERR trap; every command whose failure counts is checked by itself |
| `scripts/virt.sh` | S11 | a virsh wrapper; only `-c` is allowed before the subcommand |
| `scripts/addons.sh` | S52 | a chart archive can pass 100 MB, so it stays under `TMPDIR`, not in the small `$XDG_RUNTIME_DIR` tmpfs |
| `scripts/etcd-offsite.sh` | S52 | the snapshot copy can be large, so it stays under `TMPDIR`, not in the small `$XDG_RUNTIME_DIR` tmpfs |
| `scripts/gitops.sh` | S52 | a chart archive can pass 100 MB, so it stays under `TMPDIR`, not in the small `$XDG_RUNTIME_DIR` tmpfs |
| `scripts/check/tools.sh` | S52 | a tool archive can pass 100 MB, so it stays under `TMPDIR`, not in the small `$XDG_RUNTIME_DIR` tmpfs |
| `scripts/image.sh` | S63 | the factory publishes no checksum; the pin is committed after the first download and every later run is verified |
| `scripts/ovh-image.sh` | S63 | the factory publishes no checksum; the pin is committed after the first download and every later run is verified |
| `scripts/ovh-image.sh` | S36 | uploads a guest image to OVH; the host's architecture does not matter |

## What the output looks like

From a real run (2026-12-08; paths shortened). `make status` on a clean host:

```
══ status ══
what orrery has in libvirt
✓ no orrery- domains
✓ no orrery- leftovers
✓ 2 checks passed (0s)
```

On a lab that is defined (running or shut off) `make status` prints the lab, not leftovers:

```
✓ the lab is defined: 3 nodes (3 shut off)
✓ its network, pool and 7 volumes are present
```

An `orrery-` volume no node owns is `⚠ leftover volume: NAME`; a missing network or pool is `⚠ the lab's network orrery-net is missing`. With no domain, each leftover is one line: `⚠ leftover network: orrery-net (active)`, `⚠ leftover pool: orrery-pool (inactive)`, `⚠ leftover volume: orrery-cp-1-data`. `alert TEXT` (`lib/common.sh`) prints these `⚠` lines.

`make stop`:

```
══ stop ══
node VMs, workers first
▶ .../scripts/virt.sh shutdown orrery-cp1
▶ .../scripts/virt.sh shutdown orrery-cp2
Domain 'orrery-cp2' is being shutdown
stop.sh: ✓ orrery-cp1 is off
stop.sh: ✓ orrery-cp2 is off
▶ .../scripts/virt.sh shutdown orrery-cp1
stop.sh: ✓ orrery-cp1 is off
✓ every node is off (63s)
```

`make gitops-down` with no terminal and no `ORRERY_YES` (exit 2, nothing changed; the ten Applications were still there):

```
══ gitops down ══
Argo CD, the add-ons and the Longhorn volumes
gitops.sh: This deletes every Application, the Longhorn volumes (their data) and the namespaces argocd longhorn-system monitoring cert-manager gateway-system app cnpg-system kyverno. Refusing without a terminal: set ORRERY_YES=1 to confirm unattended.
✗ gitops.sh failed (exit 2, 0s)
```

`ORRERY_YES=1 make down`:

```
══ down ══
down.sh: ORRERY_YES=1: confirmed: This destroys the Talos cluster state and the libvirt machines (the VMs, their disks and the network).
══ cluster down ══
▶ .../scripts/tofu.sh talos destroy
Destroy complete! Resources: 7 destroyed.
▶ rm -f ~/.local/state/orrery/local/talosconfig ~/.local/state/orrery/local/kubeconfig
✓ the cluster state is destroyed (2s)
══ machines down ══
▶ .../scripts/tofu.sh machines destroy
Destroy complete! Resources: 13 destroyed.
✓ the machines are destroyed (6s)
✓ the lab is down (8s)
```

`-h` exits 0 and an unknown option exits 2 on every script under `scripts/` and `scripts/check/` (and on every `lib/*.sh`, which says it is a library).

## `ovh-image.sh` and `lib/ovh-env.sh` (OVHcloud, step 7, built, live checks pending)

`scripts/ovh-image.sh` (`ORRERY_ENV=ovh make ovh-image`) makes the Talos image for OVHcloud. It downloads the Image Factory's `openstack-amd64.raw.xz` for `image/schematic.id` and `image/talos-version` (about 226 MiB; 4.1 GiB decompressed), checks it against `image/openstack.sha256` (written on the first run, a mismatch refused), decompresses it into the image cache and uploads it with `openstack image create --private --disk-format raw --container-format bare`. The image is named `orrery-talos-<version>-<first 12 of the schematic ID>` and has the properties `orrery=lab`, `talos=<version>` and `schematic=<first 12>`. An active private image with those three properties is reused, with no download and no upload. The image also gets `hw_qemu_guest_agent=yes` (Nova adds the guest-agent channel to a server only for it; the schematic's qemu-guest-agent extension waits for that channel): at create, and with `openstack image set` on a reused image that lacks it. After a create or a reuse the script reads the property back (`openstack image show -c properties`) and prints `✓`, or `✗` and exits 1 when it is not `yes`. Nova copies image properties when a server is created, so servers made from an image without it must be recreated. The decompressed raw is deleted after the upload. stdout is the image name and ID on one line; the rest goes to stderr.

`scripts/lib/ovh-env.sh` holds `ovh_env::load FILE`, which reads the credentials file, `${ORRERY_OVH_OPENSTACK_ENV_FILE:-~/.config/orrery/ovh-openstack.env}` (mode 600). It is read as data, never sourced: exactly the keys `OS_AUTH_URL`, `OS_IDENTITY_API_VERSION`, `OS_USER_DOMAIN_NAME`, `OS_PROJECT_DOMAIN_NAME`, `OS_PROJECT_ID`, `OS_USERNAME`, `OS_PASSWORD` and `OS_REGION_NAME`, each once and non-empty; blank lines and `#` lines are allowed; a value is literal (no quotes stripped, nothing expanded). A failure names the key or the line number, never a value.

## The `ovh/` root and its scripts (OVHcloud, step 7, built, live checks pending)

`ovh/` is the OpenTofu root of the OVHcloud machines (provider `openstack` 3.5.1, the same state encryption as `machines/`, lock file committed). It makes the network `orrery-net` (subnet `10.232.0.0/24`, DHCP pool `.100-.200`), the router `orrery-gw` (external gateway `Ext-Net`; it takes OVHcloud's default size S, the QoS policy `small_router`, and the check `gateway_is_small` confirms it; the root sets no policy because OVHcloud refuses one on create), the security group `orrery-private` (everything from the subnet and the Pod CIDR, `pod-cidr`), the anti-affinity group `orrery-cp`, three servers `orrery-ovh-cp1..3` (flavor `b3-16`, one port each on `orrery-net` with the fixed private IPs `10.232.0.11-13` and the Pod CIDR as an allowed address pair, a 20 GB data volume each), and the load balancer `orrery-api` (flavor `small`, a floating IP). The nodes have no public address and no `Ext-Net` port. The subnet hands out the OVHcloud resolver `213.186.33.99` as DNS. The load balancer has six TCP listeners, all with `allowed_cidrs` = `OWNER_CIDRS` and a TCP health monitor each: 6443, 80 and 443, each to a pool of the three nodes; and 50001, 50002 and 50003, each to a pool of one member, one node's private IP on port 50000 (the nodes in sorted name order: `orrery-ovh-cp1` is 50001). Neutron's default egress rules stay. Outputs `nodes` (private IP, private MAC, `talos_port`, `data_volume_id`) and `api_address` are sensitive.

Two switches. `var.security_group_enabled` (default `true`) is set by `ORRERY_OVH_SECURITY_GROUP_ENABLED=1|0` (default `1`) through `scripts/tofu.sh`, for the ovh root only (`ovh_env::load_security_group` in `scripts/lib/ovh-env.sh`; any other value exits 2). Off makes no security group, and the ports do not set `security_group_ids`, so Neutron gives them the project's default group. `var.servers_enabled` (default `true`) false makes only the network, subnet, router, router interface, load balancer, floating IP, listeners, pools and monitors: no server group, port, server, volume, attachment or member. `make ovh-allowlist-check` uses it.

`ovh_env::load_owner_cidrs FILE` (in `scripts/lib/ovh-env.sh`) reads the owner file, `${ORRERY_OVH_ENV_FILE:-~/.config/orrery/ovh.env}` (mode 600): one key, `OWNER_CIDRS=<cidr>,<cidr>,...`, set once. Each entry is an IPv4 CIDR from /24 to /32 or an IPv6 CIDR from /56 to /128; `0.0.0.0/0`, `::/0` and anything broader is refused. A failure names the key, the line or the entry's position, never the value (it is your home address). `var.owner_cidrs` has no default and checks the same rule.

`scripts/ovh-preflight.sh` (run by `machines.sh up` with `ORRERY_ENV=ovh`, instead of the libvirt preflight) reads only: the credentials file and the owner file are valid; `openstack token issue` then proves the credentials work (a failure is one `✗ OpenStack authentication failed (check the credentials file)`, exit 1, no further check; the token and openstack's stderr are never printed); flavor `b3-16`, load balancer flavor `small`, QoS policy `small_router` and network `Ext-Net` exist; the free quota (`openstack limits show --absolute`, max minus used) holds the servers still missing, 4 cores and 16384 MB of RAM each (3 instances, 12 cores and 49152 MB when none exist): the nodes of the nodes file with no server of that name in `openstack server list --name '^orrery-ovh-'`, because the servers that exist are already in the quota's "in use" (a rerun of `make up` with the machines up needs 0, and the line says `need 0 (3 of 3 servers exist)`). An `orrery-ovh-*` server outside the nodes file adds no need and is a `⚠` (the apply leaves it alone); a server list that cannot be read is a `✗`. With `ORRERY_OVH_SECURITY_GROUP_ENABLED=1` the network quota (`openstack quota show --network --usage -f json`) has room for 1 security group and 4 rules: a limit of -1, or limit minus in use at least the need; otherwise a `✗` that names `ORRERY_OVH_SECURITY_GROUP_ENABLED=0` and the quota request. With `0` a `⚠` line says the private ports use the project's default group. The Octavia quota (`openstack loadbalancer quota show <project>`, the project ID from the credentials file, never printed) allows 6 listeners, 6 pools, 6 health monitors and 12 members: too few is a `✗`; a quota the user cannot read, or a key not in the answer, is a `⚠`. A `✗` line names what is missing or short.

`machines.sh up` (ovh): preflight, then `ovh-image.sh` (an existing image is reused; its ID is `TF_VAR_image_id`), a plan with no libvirt guard, the plan's summary line, the confirmation, the apply of exactly that plan, then `endpoints.json` (`{"api_address": <floating IP>, "nodes": {<name>: {"talos_port", "private_mac"}}}`, mode 600, in the state directory; not printed). `machines.sh down` destroys the ovh root and removes `endpoints.json`.

`scripts/ovh-firewall.sh` (`ORRERY_ENV=ovh make ovh-firewall`) is for a changed address: edit `OWNER_CIDRS` in `ovh.env`, then run it. It plans, lists the changed resource addresses and actions (never a value), refuses unless every change is an `openstack_lb_listener_v2` (a refusal is `refuse_policy`: exit 3, and a run under `ORRERY_ENV=local` is a misuse: exit 2; a security group rule change is refused; the guard is `ovh_env::plan_listeners_only` in `scripts/lib/ovh-env.sh`, shared with `ovh-allowlist-check`), never runs `ovh-image.sh` (it passes a placeholder image ID, which the servers ignore, so no image is downloaded or uploaded), asks to confirm and applies exactly that saved plan. With no state the plan would create everything and is refused. With no change it says so and exits 0.

`ORRERY_ENV=ovh make up` renders the ovh machine configs in the `talos/` root (`scripts/tofu.sh` sets `TF_VAR_env=ovh` and `TF_VAR_endpoints_file` to the state directory's `endpoints.json`). They are local's configs apart from the network, the disks and the endpoint:

- **Endpoint:** `cluster.controlPlane.endpoint` is `https://<api_address>:6443` (the load balancer's floating IP), and the address is in the API server's `certExtraSANs`. No `Layer2VIPConfig`. The Talos API's certificate carries it too (`machine.certSANs`, in `talos/patches/ovh/controlplane.yaml`; `talosctl validate --mode cloud` accepts it). The maintenance-mode apply and the bootstrap use endpoint `<api_address>:<talos_port>` and node = the node's private IP. The talosconfig's endpoints are the three `<api_address>:5000N` and its node is the first node's private IP. `talosctl` reaches no node directly: the node must be named by its private IP, and `-n <address>:<port>` is refused once the node is configured. In-cluster addresses are the private ones. KubePrism stays on (port 7445): the load balancer admits only your addresses, so in-cluster clients cannot use the floating IP.
- **Network** (`talos/patches/ovh/network.yaml`, rendered per node): no interface names. One `LinkAliasConfig` picks the private link by the node's `private_mac`, with one `DHCPv4Config` at the default route metric. There is no public link: egress leaves through the router `orrery-gw`. The kubelet node IP (`KubeNodeConfig`) and etcd's advertised subnet are `10.232.0.0/24`.
- **Disks:** `install_disk` is `/dev/vda` for ovh too: OVHcloud's boot disk is virtio. On 2026-12-12, `talosctl get disks --insecure` showed `/dev/vda` (100 GiB, the system disk) and `/dev/vdb` (20 GiB) on all three nodes. Override it with `TF_VAR_install_disk`. Longhorn's disk is `disk.size == <data_disk_gib>u * GiB && !system_disk` (20 from `nodes.ovh.json`), with no volume IDs.
- **Outputs:** `talosconfig`, `kubeconfig` and `endpoint` are sensitive; no other output holds the API address or a MAC.

### `ovh-allowlist-check.sh` (OVHcloud, step 7)

`scripts/ovh-allowlist-check.sh` (`ORRERY_ENV=ovh make ovh-allowlist-check`) proves that the load balancer's allow-list works before any server exists. It refuses unless `ORRERY_ENV=ovh` and in CI. In order: the preflight; one confirmation (`ORRERY_YES=1` answers); `tofu apply` with `servers_enabled=false` (a plan that deletes anything is refused); a connect to every listener port (6443, 80, 443, 50001, 50002, 50003) on the floating IP, which must answer (connected, or refused); the apply of `owner_cidrs = ["192.0.2.1/32"]` through the same listeners-only guard as `ovh-firewall` (the value goes through a temporary owner file, mode 600, that both the plan and the apply read through `ORRERY_OVH_ENV_FILE`; a saved plan's apply refuses another input), then reads every listener's `allowed_cidrs` back from the state (a failed apply or a listener not holding `192.0.2.1/32` is `phase 3 is not proven`, never a verdict), after which every port must stay silent for 5 s; then your real `OWNER_CIDRS` again, read back (no listener may still hold only `192.0.2.1/32`), after which every port must answer. The restore runs on every way out once phase 3 began (an exit hook). A port that answers under `192.0.2.1/32` exits 1 with `OVHcloud does not enforce the load balancer's allow-list: do not create servers.` The connect is `timeout 5 bash -c 'exec 3<>/dev/tcp/<host>/<port>'`; exit 124 is silent and any other result is answered. `ORRERY_ALLOWLIST_CONNECT` replaces it in tests. A just-attached floating IP takes a few seconds to route, so in the two answer phases a port that does not answer is retried until one deadline per phase: `ORRERY_ALLOWLIST_SETTLE_SECONDS` seconds (default 120), with `ORRERY_ALLOWLIST_PAUSE_SECONDS` seconds between tries (default 5); both are non-negative integers (else exit 2). The silent phase stays single-shot. The restore (phase 4 and the exit hook) is retried too, because one transient network or DNS error must not fail a run whose state is fine: `ORRERY_ALLOWLIST_RESTORE_TRIES` tries (a positive integer, default 3) with `ORRERY_ALLOWLIST_RESTORE_PAUSE_SECONDS` seconds between them (non-negative, default 15); the phase 3 apply is never retried. It prints one `✓` or `✗` per port and phase, never the floating IP or your addresses, and never runs the image script (the image ID is a placeholder). See [build.md](build.md#8b-ovhcloud-the-machines-and-the-cluster-step-7) and [troubleshooting.md](troubleshooting.md#ovh-allow-list-check-a-port-answered-under-19202132).

### The add-ons and the app on ovh (OVHcloud, step 7, built, live checks pending)

- **Cilium.** Talos installs it from a pinned render, so the ovh differences are an overlay, not an Argo CD value file: `addons/cilium/values.ovh.yaml` is merged over `values.yaml` and rendered to `talos/manifests/cilium.ovh.yaml` (`make cilium-render` writes both renders, `make cilium-check` fails when either is stale; the chart lock is shared). The overlay turns L2 announcements off (there is no L2 network), puts the Gateway's Envoy on the host network (`gatewayAPI.hostNetwork.enabled`) and lets it bind 80 and 443 (`envoy.securityContext.capabilities.keepCapNetBindService` and `NET_BIND_SERVICE`). Native routing and WireGuard are local's. `talos/main.tf` takes `cilium.ovh.yaml` when `ORRERY_ENV=ovh`; the laptop's render and Talos configs do not change. The load balancer forwards TCP 80 and 443 to the nodes' ports 80 and 443.
- **The environment in gitops.** `scripts/gitops.sh up` writes `ORRERY_ENV` into the root Application as the helm parameter `env` (default `local`); the apps chart passes it on. Each chart-backed Application reads `gitops/values/<app>.yaml`, then `gitops/values/<env>/<app>.yaml` (`ignoreMissingValueFiles: true`). `gitops/values/ovh/` holds no value file today (its README says why).
- **Local-only manifests.** On ovh the `cilium-config` Application reads `gitops/cilium-config/ovh` (no manifest: no LB-IPAM pool, no L2 policy) and the `gateway` Application reads `gitops/gateway/ovh/gateway.yaml` (local's `gateway.yaml` minus `spec.addresses`; `tests/ovh-gitops.bats` fails when the two differ in anything else).
- **`probe.sh`.** With `ORRERY_ENV=ovh` the address is `api_address` of `~/.local/state/orrery/ovh/endpoints.json` (the load balancer's floating IP), port 443, host `app.orrery.test` through `curl --resolve`; the address is never printed. `PROBE_ADDR` still overrides it.
- **Chart downloads.** `addons.sh` pulls every chart with `helm pull` through `retry` (3 tries, 120 s each; the Gateway API file keeps its curl retries). A pull that fails every try prints `<chart> <version>: download failed from <url> after 3 tries` and stops that chart at once: no checksum is read from a missing archive. `gitops-lint.sh` then prints one `✗ <group>: not checked, the chart render failed (see above)` line for each group that reads the render, not one line per item.
- **`gitops-lint.sh`.** It renders both environments, each with its own floors (local 21, 44, 439; ovh 21, 42, 439), then checks that ovh has no `CiliumL2AnnouncementPolicy`, no `CiliumLoadBalancerIPPool` and a Gateway with no static address, and that `cilium.ovh.yaml` has no L2 and the host-network Gateway.

### `ovh-check.sh` (OVHcloud, step 7)

`scripts/ovh-check.sh` (`ORRERY_ENV=ovh make ovh-check [KEEP_IMAGE=1]`) is the empty check after a teardown. It refuses unless `ORRERY_ENV=ovh` and in CI. It loads the credentials file and runs read-only `openstack --os-region-name R <type> list` calls in the file's region and GRA11, only those with a compute endpoint in `openstack catalog list -f json` (either shape of Endpoints; a candidate not in the catalog is a note, the file's own region missing or an unreadable catalog is a `✗`) (override: `ORRERY_OVH_CHECK_REGIONS`, space separated): `server`, `volume`, `volume snapshot`, `floating ip`, `loadbalancer`, `router`, `image --private` (all billable), `network` and `port` (with `--project` of the project: Ext-Net is not the project's), `subnet` (free, with `--project`), `security group` (without `default`) and `server group` (free). One line per region and type with its count, never an address, ID, name or project ID; exit 1 when a billable type has a resource (images are allowed with `--keep-image`) or when a list call fails (a `✗` naming the type and region, never a 0). See [teardown.md](teardown.md#ovhcloud-teardown-and-the-empty-check).

- **`gitops-scan.sh`.** Kubescape (NSA and MITRE) over each environment's `addons.sh render-apps` and the plain manifests under `gitops/`. It runs offline: the control artifacts are the pins `kubescape-nsa`, `kubescape-mitre` and `kubescape-inputs` (regolibrary release files; `tools.sh` installs them like a binary and links nothing), re-verified by sha256 and copied to `.tools/cache/kubescape/artifacts` (`controls-inputs.json` is the `settings.postureControlInputs` object of `default_config_inputs`), with `--keep-local` and `--fail-on-degraded-config`. The gate: a failed control of high or critical severity (the report's own `severity` field, which matches the `scoreFactor` bands: 9 and up critical, 7 and 8 high) on a resource that no exception covers is a `✗` line each (environment, control, resource) and exit 1; kubescape marks a covered resource `subStatus: w/exceptions`. Medium and low are `⚠` lines and exit 0. `gitops/kubescape-exceptions.json` is kubescape's `postureExceptionPolicy` list (it ignores the extra fields) with a `reason` and a `reviewBy` (YYYY-MM-DD) on every entry: a `reviewBy` within 30 days is a `⚠` naming the entry, a past one is `✗`. Each entry names exactly one control and literal kind, namespace (required unless the kind is cluster-scoped) and name (strings; letters, digits, `_`, `-`, `:` and an escaped `\\.`; `.*` only in the C-0270 entry; kubescape reads them as full, case-sensitive regular expressions, checked 2026-12-17); an entry that no report applied is a `⚠`. The gate fails closed: a report without `results`, or a failed control whose severity is not critical, high, medium or low, is `✗`. Today's date is `date -u +%F`; `ORRERY_TODAY` replaces it only under bats (refused with exit 2 elsewhere). A failed render, a missing or altered artifact, an exception without a `reason` or `reviewBy`, a crash, no JSON, a missing framework or fewer than `FLOOR_RESOURCES` (150; 209 measured on 2026-12-16) resources fail. After both scans it names every binding to a role the render does not define: each ClusterRoleBinding or RoleBinding in the render and the plain manifests under `gitops/` (the same objects as the kubescape scan: the check gets the very paths kubescape gets) whose `roleRef` is a ClusterRole that none of them defines (a built-in one such as `cluster-admin`, `view` or `system:*`, which has no rendered rules for kubescape) is matched, subject by subject, by (role, kind, namespace, name) against `gitops/builtin-role-bindings.json` (a flat array; `role`, `kind`, `namespace` for a ServiceAccount only, `name`, `reason`, `reviewBy`; every value literal). A pair that is missing is `✗`, naming the role, the subject and the binding; an entry that neither render binds is a `⚠` (stale); a malformed entry is `✗`; `reviewBy` follows the exceptions' rules. The render is read with `yq` (`need_cmd yq`; a missing tool fails); the items of `List`, `ClusterRoleList`, `ClusterRoleBindingList` and `RoleBindingList` documents count. It never passes on nothing: per environment, no ClusterRole or no binding in the scanned objects is `✗`, and so is a chart render alone (`render-<env>.yaml`) with none (the plain manifests do not stand in for it); a duplicate entry is `✗`. The `✓` line prints what was found: `N bindings to roles the scanned objects don't define, each named with a reason (local L, ovh O)`.
- **`addons-scan.sh`.** Advisory grype over the images the lab's manifests and Talos name, from four sources, each counted in the output: the renders (`image:` and `imageName:` of each environment's `addons.sh render-apps` and of `talos/manifests/cilium*.yaml`); the images they name in another way (container `args` and `command`: the value of a flag with `image` in its name, as `--engine-image=x` or `--engine-image x`, or any registry-qualified reference; an env value whose name has `IMAGE`, as Longhorn's `CSI_ATTACHER_IMAGE`; a ConfigMap key with `image` in its name; only what looks like an image reference counts, so `--image-pull-policy=Always` and `IMAGE_PULL_POLICY: IfNotPresent` do not); the plain manifests under `gitops/` (not `values/`, not the policy `tests/`); and the Talos system images (the installer `factory.talos.dev/installer/<image/schematic.id>:<image/talos-version>`, `ghcr.io/siderolabs/talos`, and `talosctl image default --k8s-version <image/kubernetes-version>`, which is offline). Skipped, with the counts printed: the template's images (the `registry/repository` pairs under `images:` in `gitops/values/app.yaml`, matched by repository, never by a tag list) and the images only a Helm test hook names (`helm.sh/hook` containing `test`; Argo CD never runs those, other hooks stay). Each image is scanned with `grype registry:<ref>` (no docker). The grype binary is a pin; its vulnerability DB is not (current facts): `grype db update` through `retry` fills `.tools/cache/grype/db` (`GRYPE_DB_CACHE_DIR`, about 3.6 GB), and the scans run with `GRYPE_DB_AUTO_UPDATE=false`. Grype has no temp-dir setting: image layers go through `TMPDIR`, set to `.tools/cache/grype/tmp` (disk, never the `/tmp` RAM disk) and emptied after each image. The deduplicated list is `.tools/cache/grype/images.txt`. Findings are `⚠` lines and a table, exit 0. It fails, before the DB fetch and any scan, on a render that fails or is empty (naming the environment), a failing `talosctl image default`, an empty list (every image skipped), the renders under `FLOOR_RENDERS` (30; 37 measured on 2026-12-16) or Talos under `FLOOR_TALOS` (8; 12 measured); then on a DB that cannot be fetched, an image that cannot be pulled, a report with no `matches` list and a crash. The floors catch an empty or collapsed source, not a partial one. **What it cannot see:** an operator that starts pods from an image compiled into it, named by no manifest. To compare the scanned list with what the running lab runs (read-only, the owner runs it):

  ```
  kubectl --kubeconfig "$HOME/.local/state/orrery/local/kubeconfig" get pods -A -o jsonpath='{range .items[*]}{range .spec.initContainers[*]}{.image}{"\n"}{end}{range .spec.containers[*]}{.image}{"\n"}{end}{end}' | sort -u | diff - <(sort -u .tools/cache/grype/images.txt)
  ```

  A `<` line is an image the lab runs and the scan does not name (add its source); a `>` line is scanned but not running now (an optional or paused component, the template's images are `<` lines on purpose: they are skipped). `images.yml` runs the scan weekly, on a PR that changes `addons/charts.lock`, `gitops/`, `.github/workflows/images.yml` or `scripts/check/addons-scan.sh`, and by hand; it is not in `CI OK`.
