# Quality gates. Tools live in ./.tools (make tools); `make check` uses only those binaries.
# Nothing here touches libvirt or real state: init is always -backend=false and tests use mocks.
SHELL := /bin/bash
.DEFAULT_GOAL := help

export PATH := $(CURDIR)/.tools/bin:$(PATH)
export TF_PLUGIN_CACHE_DIR := $(CURDIR)/.tools/tf-plugin-cache
# One run id per make invocation (a sub-make inherits it) and the goals as typed, for the scripts' banner (scripts/lib/common.sh, run_banner).
ifeq ($(origin ORRERY_RUN_ID),undefined)
ORRERY_RUN_ID := $(shell od -An -N3 -tx1 /dev/urandom | tr -d ' \n')
endif
ORRERY_MAKE_TARGET ?= $(MAKECMDGOALS)
export ORRERY_RUN_ID ORRERY_MAKE_TARGET
# Renamed names (hardening task 10c): the old name still works, with a one-line warning, until RENAMES_END (scripts/lib/common.sh sets the
# same date; tests/renames.bats checks that the two match). The warning prints once per run: the marker is exported, so a sub-make and the scripts stay quiet.
# $(call renamed_var,OLD,NEW) after the patterns: OLD given and NEW not -> NEW takes its value, with the warning; both, differing -> exit 2.
# $(eval $(call renamed_target,OLD,NEW)): make OLD prints the warning and runs make NEW; `make help` lists OLD under "Renamed".
# renames:begin
RENAMES_END := 2027-01-15
export ORRERY_RENAMES_WARNED
renamed_warn = $(if $(findstring :$(1):,$(ORRERY_RENAMES_WARNED)),,$(shell printf '%s\n' '⚠ $(1) is now $(2); $(1) stops working on $(RENAMES_END)' >&2)$(eval ORRERY_RENAMES_WARNED := $(ORRERY_RENAMES_WARNED):$(1):))
define renamed_var
ifneq ($$($(1)),)
ifneq ($$($(2)),)
ifneq ($$($(1)),$$($(2)))
$$(error ✗ $(1) and $(2) are both set, to different values; set only $(2))
endif
endif
$$(call renamed_warn,$(1),$(2))
ifeq ($$($(2)),)
$(2) := $$($(1))
endif
endif
endef
RENAMED_TARGETS :=
define renamed_target
RENAMED_TARGETS += $(1)
$$(eval .PHONY: $(1))
$(1):
	@printf '%s\n' '⚠ make $(1) is now make $(2); make $(1) stops working on $(RENAMES_END)' >&2
	@$$(MAKE) --no-print-directory $(2)
endef
# renames:end

$(eval $(call renamed_var,NODES,NODES_FILE))
# make up NODES_FILE=<file> (and machines-up, cluster-up, down and their parts) builds from another nodes file; unset, nodes.json.
ifdef NODES_FILE
export ORRERY_NODES_FILE := $(abspath $(NODES_FILE))
endif

# make up UPGRADE_START=1 builds from the older pins of image/upgrade-start (the upgrade exercise's start); the main pins are not touched.
ifdef UPGRADE_START
export ORRERY_PINS_DIR := $(CURDIR)/image/upgrade-start
endif

.PHONY: help tools secrets actions scripts rules tofu check addons-verify addons-lock render-cilium render-check gitops-lint gitops-keygen gitops-up gitops-down gitops-status backup-keygen etcd-snapshot etcd-offsite etcd-offsite-fetch etcd-recover certs talos-bundle talos-secrets-check talos-secrets-import certs-rotate certs-restart talosconfig-regain ca-cert probe writer writer-verify admission-check upgrade-talos upgrade-k8s reboot capacity host-watch host-report image ovh-image ovh-firewall ovh-allowlist-check ovh-check machines-up machines-down cluster-up cluster-down up down stop start status naming-sync state-move

help:
	@printf 'Available Makefile commands:\n'
	@printf '  %-14s %s\n' \
	  help "List these commands (the default)" \
	  tools "Install the pinned toolchain into ./.tools" \
	  secrets "gitleaks over the git history" \
	  actions "actionlint and zizmor (offline) over .github/" \
	  scripts "shellcheck and shfmt over scripts/ and the bats files, bats tests/, check/versions.sh, then the names gate in report-only mode (check/names.sh --report)" \
	  rules "promtool check rules over every PrometheusRule in gitops/monitors" \
	  tofu "tofu fmt, validate and test per root" \
	  check "Run all the gates above" \
	  addons-verify "Pull each chart and check it against addons/charts.lock (needs network)" \
	  addons-lock "Pull charts with no lock line and append their sha256 to addons/charts.lock" \
	  render-cilium "Re-render talos/manifests/cilium.yaml from addons/cilium (needs network)" \
	  render-check "Fail when talos/manifests/cilium.yaml is stale (needs network)" \
	  gitops-lint "kubeconform -strict over the rendered gitops/apps chart, gitops/cilium-config, gitops/gateway, gitops/policies, gitops/monitors and gitops/root.yaml, and every chart-backed Application rendered from its locked archive and valueFiles, then kyverno test over gitops/policies/tests, then the collector configs validated with the pinned otelcol binaries and the StatefulSet PVC retention checked (needs network)" \
	  gitops-keygen "Write the read-only Argo CD deploy key pair to ~/.config/orrery (never overwrites)" \
	  gitops-up "Install Argo CD, create the repository Secret, apply the root Application, wait for Synced and Healthy" \
	  gitops-down "Ask to confirm, then delete the root Application, then Argo CD and its namespace" \
	  gitops-status "List the Argo CD Applications" \
	  backup-keygen "Write the age key that encrypts etcd snapshots to ~/.config/orrery (never overwrites)" \
	  etcd-snapshot "Take an etcd snapshot, encrypted with age, into ~/.local/state/orrery/<env>/etcd; prints its path" \
	  etcd-offsite "Take a fresh etcd snapshot, encrypt it with age, upload it to the R2 bucket under orrery/<build id>/etcd/ and keep the newest 7 (prints names and sizes only)" \
	  etcd-offsite-fetch "Download the newest (or NAME=<UTC time>.db.age) off-site etcd copy, decrypt it, print its etcdutl status table, delete both (BUILD=<id> when the cluster is gone, DIR= where, ARGS=--keep keeps the plaintext)" \
	  etcd-recover "Ask to confirm, then reset etcd on every control plane and recover it from a snapshot (make etcd-recover FILE=<.db.age>)" \
	  certs "Read-only: each certificate's subject, issue date and expiry (✗ under CERT_MIN_DAYS, default 30); never a key or a body" \
	  talos-bundle "Write the Talos secrets bundle (the CAs) from a control plane, age-encrypted, to ~/.config/orrery/<env>/talos-secrets.yaml.age" \
	  talos-secrets-check "Read-only, no live call: does this environment's bundle hold the CA of this environment's talosconfig? (✓ or ✗; never prints a key or certificate)" \
	  talos-secrets-import "Ask to confirm, then replace talos_machine_secrets.this in the talos root's state with the bundle" \
	  certs-rotate "Ask to confirm, then rotate the Talos and Kubernetes CAs, restart the Pods that use the API, re-import the bundle, and apply the talos root's plan only if it passes the gate" \
	  certs-restart "Ask to confirm, then restart the Pods that started before SINCE (RFC3339 UTC; default: the API serving certificate's notBefore) and use the API's token" \
	  talosconfig-regain "Ask to confirm, then make a new talosconfig from the encrypted bundle (refuses when one exists)" \
	  ca-cert "Write the lab CA certificate (public only) to ~/.local/state/orrery/<env>/orrery-ca.crt" \
	  probe "Send five requests a second through the Gateway for DURATION seconds and show each second (make probe DURATION=300)" \
	  writer "Insert five rows a second into the app database from a Pod for DURATION seconds and show each second; AVOID=<nodes, space separated> keeps it off those nodes (make writer DURATION=300)" \
	  writer-verify "Read-only: count the acknowledged writes of a writer run that the table lacks (make writer-verify FILE=<.acks>)" \
	  admission-check "Five server-side dry runs to namespace app, each naming the rule that decides it: three refused (allowlist, allowlist, signature), the template backend by tag and by digest admitted; nothing is created" \
	  upgrade-talos "Upgrade Talos node by node, drained, one at a time (make upgrade-talos VERSION=v1.14.7)" \
	  reboot "Reboot one node, drained, the database primary moved off first (make reboot NODE=orrery-cp1)" \
	  capacity "Read-only: allocatable, requests and use per node; do all requests fit with any one node down? (needs the cluster)" \
	  host-watch "Sample the laptop's memory, swap, pressure and VM memory every 5 s until Ctrl-C (make host-watch INTERVAL=5 OUT=file)" \
	  host-report "Read-only: the laptop's budget for the VMs from a watch file (make host-report FILE=... MARGIN=10 SCRATCH=8)" \
	  upgrade-k8s "Upgrade Kubernetes with talosctl upgrade-k8s, after a dry run (make upgrade-k8s VERSION=v1.36.7)" \
	  image "Fetch the Talos image into the cache, pinned by sha256" \
	  ovh-image "Upload the Talos image for OVHcloud once (ORRERY_ENV=ovh make ovh-image): the factory's openstack-amd64.raw.xz, pinned by sha256; prints the image name and ID" \
	  ovh-firewall "ORRERY_ENV=ovh: re-read ovh.env, plan, refuse unless only load balancer listeners change, then apply that plan (asks to confirm)" \
	  ovh-allowlist-check "ORRERY_ENV=ovh, before the first servers: apply the network and load balancer without servers, then prove from here that the listeners answer you and stay silent for 192.0.2.1/32; restores your addresses (asks to confirm)" \
	  ovh-check "ORRERY_ENV=ovh, read-only: count what the OVHcloud project still holds per region and type; exit 1 if anything billable remains (make ovh-check ARGS=--keep-image allows the Talos image)" \
	  machines-up "Preflight, then tofu apply the libvirt machines, or the OVHcloud ones with ORRERY_ENV=ovh (asks to confirm; ORRERY_OVH_SECURITY_GROUP_ENABLED=0 skips the orrery-private group)" \
	  machines-down "Ask to confirm, then tofu destroy the libvirt machines (ORRERY_ENV=ovh: the OVHcloud ones)" \
	  cluster-up "tofu apply the Talos cluster, then write talosconfig and kubeconfig (asks to confirm)" \
	  cluster-down "Ask to confirm, then tofu destroy the Talos cluster state and remove those two files" \
	  up "machines-up, then cluster-up (make up UPGRADE_START=1 builds from the older pins of image/upgrade-start)" \
	  down "Ask once to confirm, then cluster-down and machines-down" \
	  stop "Shut the node VMs down (forced power-off after a timeout)" \
	  start "Start the node VMs that are not running (preflight first)" \
	  status "List the orrery- domains and any leftover networks, pools and volumes" \
	  naming-sync "Copy the shared naming convention from lodestar-platform/.github (FROM=<file or URL> for another source)" \
	  state-move "Move local's state and the Talos secrets bundles to the per-environment layout (~/.local/state/orrery/local, ~/.config/orrery/<env>/); DRY_RUN=1 prints the moves and runs none"
	@$(if $(RENAMED_TARGETS),printf '\nRenamed (until $(RENAMES_END)): %s\n' '$(RENAMED_TARGETS)')

tools:
	@scripts/check/tools.sh install

secrets:
	@.tools/bin/gitleaks git --redact --no-banner .

actions:
	@scripts/check/actions.sh

scripts:
	@scripts/check/scripts.sh
	@scripts/check/names.sh --report

rules:
	@scripts/check/rules.sh

tofu:
	@scripts/check/tofu.sh

check: secrets actions scripts rules tofu

addons-verify:
	@scripts/addons.sh verify

addons-lock:
	@scripts/addons.sh lock

render-cilium:
	@scripts/addons.sh render-cilium

render-check:
	@scripts/addons.sh render-check

gitops-lint:
	@scripts/check/gitops-lint.sh

gitops-keygen:
	@scripts/gitops.sh keygen

gitops-up:
	@scripts/gitops.sh up

gitops-down:
	@scripts/gitops.sh down

gitops-status:
	@scripts/gitops.sh status

# The key outside the repository, then snapshots encrypted to it; etcd-recover asks to confirm (ORRERY_YES=1 answers, in the environment).
# FILE is not quoted: an empty one reaches the script as a missing argument, which prints the usage and exits 2.
backup-keygen:
	@scripts/backup-key.sh keygen

etcd-snapshot:
	@scripts/etcd.sh snapshot

etcd-offsite:
	@scripts/etcd-offsite.sh

etcd-offsite-fetch:
	@scripts/etcd-offsite.sh fetch $(NAME) $(if $(BUILD),--build $(BUILD)) $(if $(DIR),--to $(DIR)) $(ARGS)

etcd-recover:
	@scripts/etcd.sh recover $(FILE)

# Certificates: certs only reads; the others ask to confirm (ORRERY_YES=1 answers) and need the backup key (make backup-keygen).
certs:
	@scripts/certs.sh check

talos-bundle:
	@scripts/certs.sh bundle

talos-secrets-check:
	@scripts/certs.sh check-bundle

talos-secrets-import:
	@scripts/certs.sh import

certs-rotate:
	@scripts/certs.sh rotate

certs-restart:
	@scripts/certs.sh restart $(if $(SINCE),--since $(SINCE))

talosconfig-regain:
	@scripts/certs.sh regain

ca-cert:
	@scripts/ca.sh export

probe:
	@scripts/probe.sh run "$(DURATION)"

writer:
	@scripts/writer.sh run "$(DURATION)" $(addprefix --avoid ,$(AVOID))

writer-verify:
	@scripts/writer.sh verify "$(FILE)"

# Five server-side dry runs of a Pod to `app`: nothing is created (records/0011-refused-images.md).
admission-check:
	@scripts/drill.sh images

# VERSION is not quoted: an empty one reaches the script as a missing argument, which prints the usage and exits 2.
upgrade-talos:
	@scripts/upgrade.sh talos $(VERSION)

upgrade-k8s:
	@scripts/upgrade.sh kubernetes $(VERSION)

# The planned reboot of one node, drained: make reboot NODE=orrery-cp1. NODE is not quoted, as VERSION above.
reboot:
	@scripts/nodes.sh reboot $(NODE)

# Read-only: what the nodes can hold, and whether the requests fit with any one node down.
capacity:
	@scripts/capacity.sh

# Read-only: sample the host while a lab runs, then report the budget (docs/operations/operate.md, "Measure the host's budget").
host-watch:
	@scripts/host.sh watch$(if $(INTERVAL), --interval $(INTERVAL))$(if $(OUT), --out $(OUT))

host-report:
	@test -n "$(FILE)" || { echo "usage: make host-report FILE=<watch file> [MARGIN=<GiB>] [SCRATCH=<GiB>]" >&2; exit 2; }
	@scripts/host.sh report "$(FILE)"$(if $(MARGIN), --margin-gib $(MARGIN))$(if $(SCRATCH), --scratch-gib $(SCRATCH))

image:
	@scripts/image.sh

# Needs ~/.config/orrery/ovh-openstack.env (mode 600) and the openstack CLI of make tools; uploads once, reuses after.
ovh-image:
	@scripts/ovh-image.sh

# Your address changed: ORRERY_ENV=ovh make ovh-firewall applies the new OWNER_CIDRS of ovh.env to the listeners, and refuses any other change.
ovh-firewall:
	@scripts/ovh-firewall.sh

# Once, before the first servers: ORRERY_ENV=ovh make ovh-allowlist-check proves the load balancer enforces the allow-list (needs the ovh files; no servers are made).
ovh-allowlist-check:
	@scripts/ovh-allowlist-check.sh

# After a teardown: ORRERY_ENV=ovh make ovh-check lists what the project still holds (read-only); ARGS=--keep-image allows the Talos image.
ovh-check:
	@scripts/ovh-check.sh $(ARGS)

# machines-down, cluster-down and down ask you to type yes (ORRERY_YES=1 answers); tofu asks its own confirmation: no -auto-approve.
machines-up:
	@scripts/machines.sh up

machines-down:
	@scripts/machines.sh down

cluster-up:
	@scripts/cluster.sh up

cluster-down:
	@scripts/cluster.sh down

up:
	@$(MAKE) --no-print-directory machines-up
	@$(MAKE) --no-print-directory cluster-up

down:
	@scripts/down.sh

stop:
	@scripts/stop.sh

start:
	@scripts/start.sh

status:
	@scripts/status.sh

# make naming-sync [FROM=<file or URL>]: refresh the shared part of NAMING.md.
naming-sync:
	@scripts/naming-sync.sh $(if $(FROM),--from "$(FROM)")

# One-off: the old layout (local's files at the root of ~/.local/state/orrery) moves into the per-environment one. Run DRY_RUN=1 make state-move first.
state-move:
	@scripts/state.sh move
