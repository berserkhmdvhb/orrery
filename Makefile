# The commands of this repository. `make help` lists them by group; `make help TARGET=<name>` explains one.
#
# In this file: 1 settings, 2 the values a command takes, 3 old names (until RENAMES_END, then section 3 goes), 4 switches for a whole run,
# 5 the commands. Above each command stands its line for `make help` (##), then its details (#).
# The tools live in ./.tools (make tools). The gates touch no machine and no real state: tofu runs with -backend=false and with mocks.

# ==================================================================================================================================
# 1. Settings
# ==================================================================================================================================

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

# A switch that a person sets (N3.5): 1, true, yes, on are on; 0, false, no, off and empty are off; anything else stops with exit 2.
# $(call is_on,NAME) is 1 when NAME is on and empty when it is off.
is_on = $(if $(filter 1 true yes on,$($(1))),1,$(if $(filter-out 0 false no off,$($(1))),$(error ✗ $(1)=$($(1)): use 1 or 0)))

# ==================================================================================================================================
# 2. The values a command takes
# ==================================================================================================================================

# A value for one command counts only on the make command line (make certs-check MIN_DAYS=60). GNU make imports every environment variable,
# so an exported NAME, FILE or HOST would silently become an option: an environment value is blanked here. The old PROBE_HOST, GITOPS_REVISION
# and CERT_MIN_DAYS are blanked too: a script reads those itself.
# Not in the list: the ORRERY_* settings, DRY_RUN and V. They hold for the whole run, from the environment or the command line.
PER_TARGET_VARS := NODES_FILE NODES UPGRADE_START DURATION_SECONDS DURATION AVOID_NODES AVOID TO_VERSION VERSION NODE SINCE FROM \
  BUILD_ID BUILD OUTPUT_DIR DIR SNAPSHOT_NAME NAME INTERVAL_SECONDS INTERVAL OUTPUT_FILE OUT MARGIN_GIB MARGIN SCRATCH_GIB SCRATCH \
  KIND NAMESPACE MIN_DAYS CERT_MIN_DAYS HOST PROBE_HOST CA_CERT_FILE PROBE_CACERT ADDRESS PROBE_ADDR REVISION GITOPS_REVISION \
  FILE SNAPSHOT_FILE ACKS_FILE WATCH_FILE ARGS KEEP KEEP_IMAGE UI TARGET
$(foreach v,$(PER_TARGET_VARS),$(if $(filter environment,$(origin $(v))),$(eval $(v) :=)))

# ==================================================================================================================================
# 3. Old names, which work until RENAMES_END with one line of warning
# ==================================================================================================================================

# scripts/lib/common.sh sets the same date; tests/renames.bats checks that the two match. The warning prints once per run: the marker is
# exported, so a sub-make and the scripts stay quiet.
# $(call renamed_var,OLD,NEW): OLD given and NEW not: NEW takes its value, with the warning; both, and they differ: exit 2.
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

# The old values. The new name is the script's long option in UPPER_SNAKE (N4.4).
comma := ,
space := $(subst ,, )
$(eval $(call renamed_var,NODES,NODES_FILE))
$(eval $(call renamed_var,DURATION,DURATION_SECONDS))
$(eval $(call renamed_var,AVOID,AVOID_NODES))
$(eval $(call renamed_var,VERSION,TO_VERSION))
$(eval $(call renamed_var,BUILD,BUILD_ID))
$(eval $(call renamed_var,DIR,OUTPUT_DIR))
# NAME is also the object of approve-delete: the old name counts for every other target
$(if $(filter approve-delete,$(MAKECMDGOALS)),,$(eval $(call renamed_var,NAME,SNAPSHOT_NAME)))
$(eval $(call renamed_var,INTERVAL,INTERVAL_SECONDS))
$(eval $(call renamed_var,OUT,OUTPUT_FILE))
$(eval $(call renamed_var,MARGIN,MARGIN_GIB))
$(eval $(call renamed_var,SCRATCH,SCRATCH_GIB))
$(eval $(call renamed_var,CERT_MIN_DAYS,MIN_DAYS))
$(eval $(call renamed_var,PROBE_HOST,HOST))
$(eval $(call renamed_var,PROBE_CACERT,CA_CERT_FILE))
$(eval $(call renamed_var,PROBE_ADDR,ADDRESS))
$(eval $(call renamed_var,GITOPS_REVISION,REVISION))
# FILE meant a different file for each target: it is renamed only for the target asked for.
$(if $(filter etcd-recover,$(MAKECMDGOALS)),$(eval $(call renamed_var,FILE,SNAPSHOT_FILE)))
$(if $(filter writer-check,$(MAKECMDGOALS)),$(eval $(call renamed_var,FILE,ACKS_FILE)))
$(if $(filter host-report,$(MAKECMDGOALS)),$(eval $(call renamed_var,FILE,WATCH_FILE)))
# ARGS carried one option: --keep (etcd-offsite-fetch) or --keep-image (ovh-check).
ifneq ($(filter --keep,$(ARGS)),)
$(call renamed_warn,ARGS=--keep,KEEP=1)
ifeq ($(KEEP),)
KEEP := 1
endif
endif
ifneq ($(filter --keep-image,$(ARGS)),)
$(call renamed_warn,ARGS=--keep-image,KEEP_IMAGE=1)
ifeq ($(KEEP_IMAGE),)
KEEP_IMAGE := 1
endif
endif
# AVOID_NODES is comma separated (N3.9); the old AVOID, with spaces, is converted.
AVOID_NODES := $(subst $(space),$(comma),$(strip $(AVOID_NODES)))

# The old commands.
$(eval $(call renamed_target,secrets,secrets-check))
$(eval $(call renamed_target,actions,actions-check))
$(eval $(call renamed_target,scripts,scripts-check))
$(eval $(call renamed_target,rules,rules-check))
$(eval $(call renamed_target,tofu,tofu-check))
$(eval $(call renamed_target,render-cilium,cilium-render))
$(eval $(call renamed_target,render-check,cilium-check))
$(eval $(call renamed_target,etcd-offsite,etcd-offsite-backup))
$(eval $(call renamed_target,certs,certs-check))
$(eval $(call renamed_target,talos-bundle,talos-secrets-export))
$(eval $(call renamed_target,ca-cert,ca-export))
$(eval $(call renamed_target,probe,probe-run))
$(eval $(call renamed_target,writer,writer-run))
$(eval $(call renamed_target,writer-verify,writer-check))
$(eval $(call renamed_target,admission-check,drill-check-images))
$(eval $(call renamed_target,upgrade-talos,talos-upgrade))
$(eval $(call renamed_target,upgrade-k8s,k8s-upgrade))
$(eval $(call renamed_target,reboot,nodes-reboot))
$(eval $(call renamed_target,capacity,capacity-check))
$(eval $(call renamed_target,image,image-fetch))

# ==================================================================================================================================
# 4. Switches for a whole run
# ==================================================================================================================================

# NODES_FILE=<file> builds from another nodes file (up, machines-up, cluster-up, down and their parts); unset, nodes.json.
ifdef NODES_FILE
export ORRERY_NODES_FILE := $(abspath $(NODES_FILE))
endif

# make up UPGRADE_START=1 builds from the older pins of image/upgrade-start (the upgrade exercise's start); the main pins are not touched.
ifneq ($(call is_on,UPGRADE_START),)
export ORRERY_PINS_DIR := $(CURDIR)/image/upgrade-start
endif

# V=1 make <target> and make <target> V=1 (V is run-wide, like ORRERY_* and DRY_RUN) run the script with ORRERY_VERBOSE=1: it prints each read command too (the ▷ lines), masked.
ifneq ($(call is_on,V),)
export ORRERY_VERBOSE := 1
endif

# ==================================================================================================================================
# 5. The commands
# ==================================================================================================================================

# ----------------------------------------------------------------------------------------------------------------------------------
##@ Start here
.PHONY: help tools check

## Show this list; make help TARGET=<name> explains one command
# TARGET=<name> prints the text above that command in this file.
help: export ORRERY_HELP_TARGET = $(TARGET)
help:
	@awk -v renamed='$(strip $(RENAMED_TARGETS))' -v until='$(RENAMES_END)' -f scripts/lib/make-help.awk $(firstword $(MAKEFILE_LIST))

## Install the pinned tools into ./.tools
tools:
	@scripts/check/tools.sh install

## Run every gate of the next group
check: secrets-check actions-check scripts-check docs-check docs-style-check rules-check tofu-check

# ----------------------------------------------------------------------------------------------------------------------------------
##@ Gates: what CI runs for every change
.PHONY: secrets-check actions-check scripts-check docs-check docs-style-check rules-check tofu-check

## Look for secrets in the git history
# gitleaks over the git history
secrets-check:
	@.tools/bin/gitleaks git --redact --no-banner .

## Lint the GitHub workflows
# actionlint and zizmor (offline) over .github/
actions-check:
	@scripts/check/actions.sh

## Lint, type-check and test the scripts, then check the names
# shellcheck and shfmt over scripts/ and the bats files, ruff (lint and format) and mypy --strict over the Python files, bats tests/
# in parallel (BATS_JOBS=n files at a time, default the core count; BATS_JOBS=1 is serial), check/versions.sh, then the names gate
# (check/names.sh; a violation fails)
scripts-check:
	@scripts/check/scripts.sh
	@scripts/check/names.sh

## Check the links and the shape of the Markdown pages
# Check the Markdown pages (tools/docs-check.json) and that the copied checker is unedited
# tools/docs_check.py and tools/naming_copy.py are sealed copies from the organization's .github repository.
# The rules head, index and places are off in tools/docs-check.json (JSON holds no comment): on with the folders.
docs-check:
	@python3 -I tools/naming_copy.py check tools/docs_check.py
	@python3 -I tools/naming_copy.py check tools/naming_copy.py
	@python3 -I tools/docs_check.py

# markdownlint-cli2 v0.25.0. Nothing updates this pin by itself: take the digest of the new version from Docker Hub.
MARKDOWNLINT_IMAGE := davidanson/markdownlint-cli2@sha256:b08223e17462fa15145e5ec429cd965cda4f9bc006ead6cd4dacc7de1a4edb06

## Check the Markdown style (needs Docker)
# Check how the Markdown pages are written (markdownlint, in a container; needs Docker)
# The container reads the checkout and nothing else: no network, no write access, no rights.
docs-style-check:
	@command -v docker >/dev/null || { echo "docs-style-check needs Docker" >&2; exit 127; }
	@docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
	  -v "$(CURDIR):/workdir:ro" $(MARKDOWNLINT_IMAGE) '**/*.md'

## Check the alert rules
# promtool check rules over every PrometheusRule in gitops/monitors
rules-check:
	@scripts/check/rules.sh

## Format, validate, test and scan the OpenTofu files
# tofu fmt, validate and test per root, then checkov (no network) over the OpenTofu files
tofu-check:
	@scripts/check/tofu.sh

# ----------------------------------------------------------------------------------------------------------------------------------
##@ More checks (need the network)
.PHONY: gitops-lint addons-verify cilium-check gitops-scan addons-scan

## Check every rendered manifest, policy and collector config
# kubeconform -strict over the rendered gitops/apps chart, gitops/cilium-config, gitops/gateway, gitops/policies, gitops/monitors
# and gitops/root.yaml, and every chart-backed Application rendered from its locked archive and valueFiles, then kyverno test over
# gitops/policies/tests, then the collector configs validated with the pinned otelcol binaries and the StatefulSet PVC retention
# checked (needs network)
gitops-lint:
	@scripts/check/gitops-lint.sh

## Compare each chart with addons/charts.lock
# Pull each chart and check it against addons/charts.lock (needs network)
addons-verify:
	@scripts/addons.sh verify

## Fail when the rendered Cilium manifest is stale
# Runs scripts/addons.sh render-check: fail when talos/manifests/cilium.yaml is stale (needs network)
cilium-check:
	@scripts/addons.sh render-check

## Advisory: score the manifests with Kubescape
# Advisory: kubescape (NSA and MITRE, pinned artifacts, offline) over the rendered chart-backed Applications and the plain manifests
# under gitops/, local and ovh; one line per framework with its score and failed controls by severity, the JSON reports in
# .tools/cache/kubescape (the chart pulls need network)
gitops-scan:
	@scripts/check/gitops-scan.sh

## Advisory: list the vulnerabilities of the images the lab runs
# Advisory: grype over the third-party images the lab runs (the local and ovh renders, the Cilium manifests, the Talos installer;
# the template's own images are skipped), each straight from its registry; a table of critical and high findings per image, the JSON
# reports in .tools/cache/grype (needs network; fetches the vulnerability DB)
addons-scan:
	@scripts/check/addons-scan.sh

# ----------------------------------------------------------------------------------------------------------------------------------
##@ Fix and update files of this repository
.PHONY: scripts-fmt cilium-render addons-lock naming-sync

## Apply the Python fixes that scripts-check asks for
# Runs scripts/check/scripts-fmt.sh: ruff check --fix and ruff format over scripts/*.py and tests/*.py (the fixes scripts-check asks
# for)
scripts-fmt:
	@scripts/check/scripts-fmt.sh

## Render the Cilium manifest again
# Runs scripts/addons.sh render-cilium: re-render talos/manifests/cilium.yaml from addons/cilium (needs network)
cilium-render:
	@scripts/addons.sh render-cilium

## Add the checksums of new charts to addons/charts.lock
# Pull charts with no lock line and append their sha256 to addons/charts.lock
addons-lock:
	@scripts/addons.sh lock

## Update the shared part of NAMING.md
# Copy the shared naming convention from lodestar-platform/.github (FROM=<file or URL> for another source)
# make naming-sync [FROM=<file or URL>]: refresh the shared part of NAMING.md.
naming-sync:
	@scripts/naming-sync.sh $(if $(FROM),--from "$(FROM)")

# ----------------------------------------------------------------------------------------------------------------------------------
##@ The lab: make it, stop it, look at it
.PHONY: up down start stop status capacity-check machines-up machines-down cluster-up cluster-down image-fetch state-move

## Make the machines, then the cluster (asks)
# machines-up, then cluster-up (make up UPGRADE_START=1 builds from the older pins of image/upgrade-start)
up:
	@$(MAKE) --no-print-directory machines-up
	@$(MAKE) --no-print-directory cluster-up

## Delete the cluster and the machines (asks)
# Ask once to confirm, then cluster-down and machines-down
down:
	@scripts/down.sh

## Start the machines that are not running
# Start the node VMs that are not running (preflight first)
start:
	@scripts/start.sh

## Shut the machines down
# Shut the node VMs down (forced power-off after a timeout)
stop:
	@scripts/stop.sh

## Show the machines and the health of the lab
# List the orrery- domains and any leftover networks, pools and volumes, then check the health of the lab (ORRERY_ENV=ovh: the
# OpenStack project instead)
status:
	@scripts/status.sh

## Show whether everything still fits with one node down
# Read-only: allocatable, requests and use per node; do all requests fit with any one node down? (needs the cluster)
# Read-only: what the nodes can hold, and whether the requests fit with any one node down.
capacity-check:
	@scripts/capacity.sh

## Only the machines (asks)
# Preflight, then tofu apply the libvirt machines, or the OVHcloud ones with ORRERY_ENV=ovh (asks to confirm;
# ORRERY_OVH_SECURITY_GROUP_ENABLED=0 skips the orrery-private group)
# machines-down, cluster-down and down ask you to type yes (ORRERY_YES=1 answers); tofu never asks: its applies run from a saved
# plan (no -auto-approve, no yes pipe).
machines-up:
	@scripts/machines.sh up

## Delete the machines (asks)
# Ask to confirm, then tofu destroy the libvirt machines (ORRERY_ENV=ovh: the OVHcloud ones)
machines-down:
	@scripts/machines.sh down

## Only the cluster, on machines that run (asks)
# tofu apply the Talos cluster, then write talosconfig and kubeconfig (asks to confirm)
cluster-up:
	@scripts/cluster.sh up

## Delete the cluster, keep the machines (asks)
# Ask to confirm, then tofu destroy the Talos cluster state and remove those two files
cluster-down:
	@scripts/cluster.sh down

## Download the pinned Talos image
# Fetch the Talos image into the cache, pinned by sha256
image-fetch:
	@scripts/image.sh fetch

## One-off: move old state files to the layout per environment
# Move local's state and the Talos secrets bundles to the per-environment layout (~/.local/state/orrery/local,
# ~/.config/orrery/<env>/); DRY_RUN=1 prints the moves and runs none
# One-off: the old layout (local's files at the root of ~/.local/state/orrery) moves into the per-environment one. Run DRY_RUN=1
# make state-move first.
state-move:
	@scripts/state.sh move

# ----------------------------------------------------------------------------------------------------------------------------------
##@ Argo CD and the web pages
.PHONY: gitops-up gitops-status gitops-down gitops-keygen approve-delete ui-open ui-list

## Install Argo CD and wait until everything is healthy
# Install Argo CD, create the repository Secret, apply the root Application, wait for Synced and Healthy (REVISION=<git revision>
# for another branch, default main)
gitops-up:
	@scripts/gitops.sh up $(if $(REVISION),--revision "$(REVISION)")

## List the Applications
# List the Argo CD Applications
gitops-status:
	@scripts/gitops.sh status

## Remove Argo CD (asks)
# Ask to confirm (break-glass with the deletion guard installed, whose bindings it then removes), then delete the root Application,
# then Argo CD and its namespace
gitops-down:
	@scripts/gitops.sh down

## Make the read-only deploy key
# Write the read-only Argo CD deploy key pair to ~/.config/orrery (never overwrites)
gitops-keygen:
	@scripts/gitops.sh keygen

## Allow the deletion of one protected object; deletes nothing
# Runs scripts/approve-delete.sh KIND NAME [NAMESPACE] (KIND=, NAME=, NAMESPACE=): let one object that the deletion guard protects
# be deleted; it never deletes (docs/operations/deletion-guard.md)
# The deletion guard's approval of one object; the script never deletes (docs/operations/deletion-guard.md).
approve-delete:
	@scripts/approve-delete.sh '$(if $(KIND),$(KIND),$(error ✗ KIND= is missing))' '$(if $(NAME),$(NAME),$(error ✗ NAME= is missing))'$(if $(NAMESPACE), '$(NAMESPACE)')

## Open the web pages of the lab on this computer, until Ctrl-C
# Port-forward the lab's web UIs on 127.0.0.1 and keep them until Ctrl-C: grafana prometheus alertmanager argocd hubble longhorn
# (UI="grafana prometheus" only those; loki and tempo, the APIs, by name); reuses a port-forward already open
# make ui-open [UI="grafana prometheus"], make ui-list: the lab's web UIs (scripts/ui.sh). The names reach the script in the
# environment
# (ORRERY_UI_NAMES), never in the recipe's text: a shell never sees them.
ui-open: export ORRERY_UI_NAMES = $(UI)
ui-open:
	@scripts/ui.sh open

## Show the web pages, their addresses and how to sign in
# Read-only: the table of the UIs with their URLs, what holds each port now, what each is for and how to sign in; starts nothing
ui-list:
	@scripts/ui.sh list

# ----------------------------------------------------------------------------------------------------------------------------------
##@ Upgrades and reboots
.PHONY: talos-upgrade k8s-upgrade nodes-reboot

## Upgrade Talos, one node at a time
# Runs scripts/upgrade.sh talos: upgrade Talos node by node, drained, one at a time (make talos-upgrade TO_VERSION=v1.14.7)
talos-upgrade:
	@scripts/upgrade.sh talos $(if $(TO_VERSION),--to-version "$(TO_VERSION)")

## Upgrade Kubernetes, after a dry run
# Runs scripts/upgrade.sh kubernetes: upgrade Kubernetes with talosctl upgrade-k8s, after a dry run (make k8s-upgrade
# TO_VERSION=v1.36.7)
k8s-upgrade:
	@scripts/upgrade.sh kubernetes $(if $(TO_VERSION),--to-version "$(TO_VERSION)")

## Reboot one node, drained first
# Reboot one node, drained, the database primary moved off first (make nodes-reboot NODE=orrery-cp1)
# The planned reboot of one node, drained: make nodes-reboot NODE=orrery-cp1.
nodes-reboot:
	@scripts/nodes.sh reboot $(if $(NODE),--node "$(NODE)")

# ----------------------------------------------------------------------------------------------------------------------------------
##@ Backups of etcd
.PHONY: backup-keygen etcd-snapshot etcd-offsite-backup etcd-offsite-fetch etcd-recover

## Make the key that encrypts the backups
# Write the age key that encrypts etcd snapshots to ~/.config/orrery (never overwrites)
# The key outside the repository, then snapshots encrypted to it; etcd-recover is break-glass (type etcd-recover, or
# ORRERY_BREAK_GLASS=etcd-recover in the environment; ORRERY_YES=1 does not answer it).
# An option is passed only when its variable is set: a missing one reaches the script as a missing option, which prints the usage
# and exits 2.
backup-keygen:
	@scripts/backup-key.sh keygen

## Take an encrypted snapshot, kept on this computer
# Take an etcd snapshot, encrypted with age, into ~/.local/state/orrery/<env>/etcd; prints its path
etcd-snapshot:
	@scripts/etcd.sh snapshot

## Take a snapshot and upload it, the newest 7 stay
# Take a fresh etcd snapshot, encrypt it with age, upload it to the R2 bucket under orrery/<build id>/etcd/ and keep the newest 7
# (prints names and sizes only)
etcd-offsite-backup:
	@scripts/etcd-offsite.sh backup

## Download an uploaded snapshot and check it
# Download the newest (or SNAPSHOT_NAME=<UTC time>.db.age) off-site etcd copy, decrypt it, print its etcdutl status table, delete
# both (BUILD_ID=<id> when the cluster is gone, OUTPUT_DIR= where, KEEP=1 keeps the plaintext)
etcd-offsite-fetch:
	@scripts/etcd-offsite.sh fetch $(if $(SNAPSHOT_NAME),--snapshot-name "$(SNAPSHOT_NAME)") $(if $(BUILD_ID),--build-id "$(BUILD_ID)") $(if $(OUTPUT_DIR),--output-dir "$(OUTPUT_DIR)") $(if $(call is_on,KEEP),--keep)

## Break-glass: put the cluster back to a snapshot
# Break-glass confirm (ORRERY_BREAK_GLASS=etcd-recover), then reset etcd on every control plane and recover it from a snapshot (make
# etcd-recover SNAPSHOT_FILE=<.db.age>)
etcd-recover:
	@scripts/etcd.sh recover $(if $(SNAPSHOT_FILE),--snapshot-file "$(SNAPSHOT_FILE)")

# ----------------------------------------------------------------------------------------------------------------------------------
##@ Certificates and the Talos secrets
.PHONY: certs-check certs-rotate certs-restart ca-export talos-secrets-export talos-secrets-check talos-secrets-import talosconfig-regain

## Show when each certificate expires
# Read-only: each certificate's subject, issue date and expiry (✗ under MIN_DAYS, default 30); never a key or a body
# Certificates: certs-check only reads; the others ask to confirm (ORRERY_YES=1 answers, except certs-rotate and
# talos-secrets-import: break-glass, ORRERY_BREAK_GLASS=<target>) and need the backup key (make backup-keygen).
certs-check:
	@scripts/certs.sh check $(if $(MIN_DAYS),--min-days "$(MIN_DAYS)")

## Break-glass: replace the Talos and Kubernetes CAs
# Break-glass confirm (ORRERY_BREAK_GLASS=certs-rotate), then rotate the Talos and Kubernetes CAs, restart the Pods that use the
# API, re-import the bundle, and apply the talos root's plan only if it passes the gate
certs-rotate:
	@scripts/certs.sh rotate

## Restart the Pods that still use an old certificate (asks)
# Ask to confirm, then restart the Pods that started before SINCE (RFC3339 UTC; default: the API serving certificate's notBefore)
# and use the API's token
certs-restart:
	@scripts/certs.sh restart $(if $(SINCE),--since $(SINCE))

## Write the public CA certificates for your browser
# Write the CA certificates that clients of the Gateway trust (public only) to ~/.local/state/orrery/<env>/orrery-ca.crt
ca-export:
	@scripts/ca.sh export

## Keep an encrypted copy of the Talos secrets
# Runs scripts/certs.sh bundle: write the Talos secrets bundle (the CAs) from a control plane, age-encrypted, to
# ~/.config/orrery/<env>/talos-secrets.yaml.age
talos-secrets-export:
	@scripts/certs.sh bundle

## Check that the copy belongs to this cluster
# Read-only, no live call: does this environment's bundle hold the CA of this environment's talosconfig? (✓ or ✗; never prints a key
# or certificate)
talos-secrets-check:
	@scripts/certs.sh check-bundle

## Break-glass: put the copy into the state
# Break-glass confirm (ORRERY_BREAK_GLASS=talos-secrets-import), then replace talos_machine_secrets.this in the talos root's state
# with the bundle
talos-secrets-import:
	@scripts/certs.sh import

## Make a lost talosconfig again from the copy (asks)
# Ask to confirm, then make a new talosconfig from the encrypted bundle (refuses when one exists)
talosconfig-regain:
	@scripts/certs.sh regain

# ----------------------------------------------------------------------------------------------------------------------------------
##@ OpenBao: sign in, and its keys
.PHONY: openbao-login openbao-keygen openbao-key-restore openbao-recovery-keygen openbao-recover

## Open a shell as administrator, signed out at its end
# Runs scripts/openbao.sh login: a shell with the OpenBao administrator's short token in its environment, revoked when the shell
# ends
openbao-login:
	@scripts/openbao.sh login

## Once: make the unseal key and its encrypted copy
# Runs scripts/openbao-key.sh create: OpenBao's unseal key into the cluster, and an age-encrypted copy in ~/.config/orrery/<env>
# (never printed, never made twice)
openbao-keygen:
	@scripts/openbao-key.sh create

## After a rebuild: put the unseal key back
# Runs scripts/openbao-key.sh restore: the kept unseal key back into the Secret openbao/openbao-unseal, after a rebuild
openbao-key-restore:
	@scripts/openbao-key.sh restore

## Once: make the recovery key and its encrypted copy
# Runs scripts/openbao.sh recovery-keygen: once, make OpenBao's recovery key and keep it age-encrypted in ~/.config/orrery/<env>
# (never printed, never made twice)
openbao-recovery-keygen:
	@scripts/openbao.sh recovery-keygen

## Break-glass: a shell with a root token
# Break-glass confirm (ORRERY_BREAK_GLASS=openbao-recover), then a shell with a root token made from the recovery key, revoked when
# the shell ends
openbao-recover:
	@scripts/openbao.sh recover

# ----------------------------------------------------------------------------------------------------------------------------------
##@ OpenBao: the certificate authority
.PHONY: openbao-ca-keygen openbao-ca-install openbao-ca-status openbao-ca-reissue

## Once: make the root CA on this computer
# Runs scripts/openbao-ca.sh create: once, make the root CA on this computer, its key age-encrypted in ~/.config/orrery/<env> (never
# made twice; no cluster)
openbao-ca-keygen:
	@scripts/openbao-ca.sh create

## Set the CA up in OpenBao and for cert-manager
# Runs scripts/openbao-ca.sh install: the pki engine, an intermediate CA signed by the root, and cert-manager's role and login;
# writes only what is missing or differs
openbao-ca-install:
	@scripts/openbao-ca.sh install

## Show when the CA and the certificate expire
# Runs scripts/openbao-ca.sh status: the dates of the root, the intermediate and the Gateway's certificate, and whether that one
# comes from OpenBao; exit 1 under 120 days
openbao-ca-status:
	@scripts/openbao-ca.sh status

## Make the certificate of the web pages again now
# Runs scripts/openbao-ca.sh reissue: cert-manager makes the Gateway's certificate again now; checks its signer and that it verifies
# (the old one is served until then)
openbao-ca-reissue:
	@scripts/openbao-ca.sh reissue

# ----------------------------------------------------------------------------------------------------------------------------------
##@ OpenBao: restore and rehearse
.PHONY: openbao-restore-fetch openbao-restore openbao-canary openbao-rehearsal openbao-trial openbao-trial-lab

## Download an uploaded snapshot and check it, keep nothing
# Runs scripts/openbao-restore.sh fetch [--build-id ID] [--snapshot-name NAME] (BUILD_ID=, SNAPSHOT_NAME=): download, decrypt and
# check an off-site snapshot of OpenBao; nothing is kept or changed
openbao-restore-fetch:
	@scripts/openbao-restore.sh fetch$(if $(BUILD_ID), --build-id '$(BUILD_ID)')$(if $(SNAPSHOT_NAME), --snapshot-name '$(SNAPSHOT_NAME)')

## Put a snapshot into OpenBao of a cluster (asks)
# Runs scripts/openbao-restore.sh restore --kubeconfig-file KUBECONFIG_FILE [--replace REPLACE] (also BUILD_ID=, SNAPSHOT_NAME=):
# put a snapshot into that cluster's OpenBao, after a question
openbao-restore:
	@scripts/openbao-restore.sh restore --kubeconfig-file '$(KUBECONFIG_FILE)'$(if $(BUILD_ID), --build-id '$(BUILD_ID)')$(if $(SNAPSHOT_NAME), --snapshot-name '$(SNAPSHOT_NAME)')$(if $(REPLACE), --replace '$(REPLACE)')

## Write the test value that a rehearsal looks for
# Runs scripts/openbao-rehearsal.sh canary: write a new random value to platform/rehearsal/canary of OpenBao and keep only its
# SHA-256; asks before it replaces one
openbao-canary:
	@scripts/openbao-rehearsal.sh canary

## Restore a snapshot into a throwaway kind cluster
# Runs scripts/openbao-rehearsal.sh run [--build-id ID] [--snapshot-name NAME] (BUILD_ID=, SNAPSHOT_NAME=): restore an off-site
# snapshot into a throwaway kind cluster, compare the canary, delete the cluster
openbao-rehearsal:
	@scripts/openbao-rehearsal.sh run$(if $(BUILD_ID), --build-id '$(BUILD_ID)')$(if $(SNAPSHOT_NAME), --snapshot-name '$(SNAPSHOT_NAME)')

## Try OpenBao on a throwaway kind cluster
# Runs scripts/openbao-trial.sh: try OpenBao on a throwaway kind cluster with made-up values, one line per check, the cluster
# deleted at the end (needs docker and the network)
# A throwaway kind cluster, never the lab (docs/operations/operate.md, "Try OpenBao on a throwaway cluster"). One check: run the
# script with its name.
openbao-trial:
	@scripts/openbao-trial.sh

## The same trial in a namespace of the lab (asks)
# Runs scripts/openbao-trial.sh --lab: the OpenBao trial in the namespace openbao-trial of the ORRERY_ENV cluster, after a question;
# node-loss asks you to stop and start a machine
openbao-trial-lab:
	@scripts/openbao-trial.sh --lab

# ----------------------------------------------------------------------------------------------------------------------------------
##@ Drills and measurements
.PHONY: probe-run writer-run writer-check drill-check-images host-watch host-report

## Send requests for a while and show each second
# Send five requests a second through the Gateway for DURATION_SECONDS and show each second (make probe-run DURATION_SECONDS=300;
# HOST=, CA_CERT_FILE= and ADDRESS= override the host name, the CA certificate and the address)
probe-run:
	@scripts/probe.sh run $(if $(DURATION_SECONDS),--duration-seconds "$(DURATION_SECONDS)") $(if $(HOST),--host "$(HOST)") $(if $(CA_CERT_FILE),--ca-cert-file "$(CA_CERT_FILE)") $(if $(ADDRESS),--address "$(ADDRESS)")

## Write rows for a while and show each second
# Insert five rows a second into the app database from a Pod for DURATION_SECONDS and show each second; AVOID_NODES=<node,node>
# keeps it off those nodes (make writer-run DURATION_SECONDS=300)
writer-run:
	@scripts/writer.sh run $(if $(DURATION_SECONDS),--duration-seconds "$(DURATION_SECONDS)") $(if $(AVOID_NODES),--avoid-nodes "$(AVOID_NODES)")

## Count the written rows that were lost
# Read-only: count the acknowledged writes of a writer run that the table lacks (make writer-check ACKS_FILE=<.acks>)
writer-check:
	@scripts/writer.sh check $(if $(ACKS_FILE),--acks-file "$(ACKS_FILE)")

## Show that images which may not run are refused
# Five server-side dry runs to namespace app, each naming the rule that decides it: three refused (allowlist, allowlist, signature),
# the template backend by tag and by digest admitted; nothing is created
# Five server-side dry runs of a Pod to `app`: nothing is created (records/0011-refused-images.md).
drill-check-images:
	@scripts/drill.sh check-images

## Record the memory of this computer, until Ctrl-C
# Sample the laptop's memory, swap, pressure and VM memory every 5 s until Ctrl-C (make host-watch INTERVAL_SECONDS=5
# OUTPUT_FILE=file)
# Read-only: sample the host while a lab runs, then report the budget (docs/operations/operate.md, "Measure the host's budget").
host-watch:
	@scripts/host.sh watch$(if $(INTERVAL_SECONDS), --interval-seconds "$(INTERVAL_SECONDS)")$(if $(OUTPUT_FILE), --output-file "$(OUTPUT_FILE)")

## Work out how much memory the machines may have
# Read-only: the laptop's budget for the VMs from a watch file (make host-report WATCH_FILE=... MARGIN_GIB=10 SCRATCH_GIB=8)
host-report:
	@test -n "$(WATCH_FILE)" || { echo "usage: make host-report WATCH_FILE=<watch file> [MARGIN_GIB=<GiB>] [SCRATCH_GIB=<GiB>]" >&2; exit 2; }
	@scripts/host.sh report --watch-file "$(WATCH_FILE)"$(if $(MARGIN_GIB), --margin-gib "$(MARGIN_GIB)")$(if $(SCRATCH_GIB), --scratch-gib "$(SCRATCH_GIB)")

# ----------------------------------------------------------------------------------------------------------------------------------
##@ OVHcloud (with ORRERY_ENV=ovh)
.PHONY: ovh-image ovh-allowlist-check ovh-firewall ovh-check

## Upload the Talos image, once
# Upload the Talos image for OVHcloud once (ORRERY_ENV=ovh make ovh-image): the factory's openstack-amd64.raw.xz, pinned by sha256;
# prints the image name and ID
# Needs ~/.config/orrery/ovh-openstack.env (mode 600) and the openstack CLI of make tools; uploads once, reuses after.
ovh-image:
	@scripts/ovh-image.sh

## Before the first servers: prove that only you get in (asks)
# ORRERY_ENV=ovh, before the first servers: apply the network and load balancer without servers, then prove from here that the
# listeners answer you and stay silent for 192.0.2.1/32; restores your addresses (asks to confirm)
# Once, before the first servers: ORRERY_ENV=ovh make ovh-allowlist-check proves the load balancer enforces the allow-list (needs
# the ovh files; no servers are made).
ovh-allowlist-check:
	@scripts/ovh-allowlist-check.sh

## Your address changed: update the allow-list (asks)
# ORRERY_ENV=ovh: re-read ovh.env, plan, refuse unless only load balancer listeners change, then apply that plan (asks to confirm)
# Your address changed: ORRERY_ENV=ovh make ovh-firewall applies the new OWNER_CIDRS of ovh.env to the listeners, and refuses any
# other change.
ovh-firewall:
	@scripts/ovh-firewall.sh

## Show what the project still holds and what costs money
# ORRERY_ENV=ovh, read-only: count what the OVHcloud project still holds per region and type; exit 1 if anything billable remains
# (make ovh-check KEEP_IMAGE=1 allows the Talos image)
# After a teardown: ORRERY_ENV=ovh make ovh-check lists what the project still holds (read-only); KEEP_IMAGE=1 allows the Talos
# image.
ovh-check:
	@scripts/ovh-check.sh $(if $(call is_on,KEEP_IMAGE),--keep-image)
