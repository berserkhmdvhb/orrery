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
comma := ,
space := $(subst ,, )

# Booleans a person sets (N3.5): 1, true, yes, on are on; 0, false, no, off and empty are off; anything else stops with exit 2.
# $(call is_on,NAME) is 1 when NAME is on and empty when it is off.
is_on = $(if $(filter 1 true yes on,$($(1))),1,$(if $(filter-out 0 false no off,$($(1))),$(error ✗ $(1)=$($(1)): use 1 or 0)))

# A variable a person gives one target counts only on the make command line: GNU make imports every environment variable, so an exported NAME, FILE
# or HOST would silently become an option. An environment value is blanked here (the old PROBE_HOST, GITOPS_REVISION and CERT_MIN_DAYS too: a script
# reads those itself, and an empty one is unset). The ORRERY_* settings, DRY_RUN and V (verbose adds read-only stderr output only) are run-wide: read from the environment or the command line, not in the list.
PER_TARGET_VARS := NODES_FILE NODES UPGRADE_START DURATION_SECONDS DURATION AVOID_NODES AVOID TO_VERSION VERSION NODE SINCE FROM \
  BUILD_ID BUILD OUTPUT_DIR DIR SNAPSHOT_NAME NAME INTERVAL_SECONDS INTERVAL OUTPUT_FILE OUT MARGIN_GIB MARGIN SCRATCH_GIB SCRATCH \
  KIND NAMESPACE MIN_DAYS CERT_MIN_DAYS HOST PROBE_HOST CA_CERT_FILE PROBE_CACERT ADDRESS PROBE_ADDR REVISION GITOPS_REVISION \
  FILE SNAPSHOT_FILE ACKS_FILE WATCH_FILE ARGS KEEP KEEP_IMAGE UI
$(foreach v,$(PER_TARGET_VARS),$(if $(filter environment,$(origin $(v))),$(eval $(v) :=)))

# A value for one target is the script's long option in UPPER_SNAKE (N4.4); the old variable still works, with the warning.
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
# make up NODES_FILE=<file> (and machines-up, cluster-up, down and their parts) builds from another nodes file; unset, nodes.json.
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

.PHONY: help tools secrets-check actions-check scripts-check scripts-fmt docs-check docs-style-check rules-check tofu-check check addons-verify addons-lock addons-scan cilium-render cilium-check gitops-lint gitops-scan openbao-trial openbao-trial-lab openbao-keygen openbao-key-restore openbao-ca-keygen openbao-ca-install openbao-ca-status openbao-ca-reissue openbao-login openbao-recovery-keygen openbao-recover openbao-restore-fetch openbao-restore openbao-canary openbao-rehearsal gitops-keygen gitops-up gitops-down gitops-status approve-delete backup-keygen etcd-snapshot etcd-offsite-backup etcd-offsite-fetch etcd-recover certs-check talos-secrets-export talos-secrets-check talos-secrets-import certs-rotate certs-restart talosconfig-regain ca-export probe-run writer-run writer-check drill-check-images talos-upgrade k8s-upgrade nodes-reboot capacity-check host-watch host-report image-fetch ovh-image ovh-firewall ovh-allowlist-check ovh-check machines-up machines-down cluster-up cluster-down up down stop start status naming-sync state-move ui-open ui-list

# The names a person typed before task 10c3: each prints the warning and runs the new target.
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

help:
	@printf 'Available Makefile commands:\n'
	@printf '  %-14s %s\n' \
	  help "List these commands (the default)" \
	  tools "Install the pinned toolchain into ./.tools" \
	  secrets-check "gitleaks over the git history" \
	  actions-check "actionlint and zizmor (offline) over .github/" \
	  scripts-check "shellcheck and shfmt over scripts/ and the bats files, ruff (lint and format) and mypy --strict over the Python files, bats tests/ in parallel (BATS_JOBS=n files at a time, default the core count; BATS_JOBS=1 is serial), check/versions.sh, then the names gate (check/names.sh; a violation fails)" \
	  scripts-fmt "Runs scripts/check/scripts-fmt.sh: ruff check --fix and ruff format over scripts/*.py and tests/*.py (the fixes scripts-check asks for)" \
	  docs-check "Check the Markdown pages (tools/docs-check.json) and that the copied checker is unedited" \
	  docs-style-check "Check how the Markdown pages are written (markdownlint, in a container; needs Docker)" \
	  rules-check "promtool check rules over every PrometheusRule in gitops/monitors" \
	  tofu-check "tofu fmt, validate and test per root, then checkov (no network) over the OpenTofu files" \
	  check "Run all the gates above" \
	  addons-verify "Pull each chart and check it against addons/charts.lock (needs network)" \
	  addons-lock "Pull charts with no lock line and append their sha256 to addons/charts.lock" \
	  cilium-render "Runs scripts/addons.sh render-cilium: re-render talos/manifests/cilium.yaml from addons/cilium (needs network)" \
	  cilium-check "Runs scripts/addons.sh render-check: fail when talos/manifests/cilium.yaml is stale (needs network)" \
	  gitops-lint "kubeconform -strict over the rendered gitops/apps chart, gitops/cilium-config, gitops/gateway, gitops/policies, gitops/monitors and gitops/root.yaml, and every chart-backed Application rendered from its locked archive and valueFiles, then kyverno test over gitops/policies/tests, then the collector configs validated with the pinned otelcol binaries and the StatefulSet PVC retention checked (needs network)" \
	  gitops-scan "Advisory: kubescape (NSA and MITRE, pinned artifacts, offline) over the rendered chart-backed Applications and the plain manifests under gitops/, local and ovh; one line per framework with its score and failed controls by severity, the JSON reports in .tools/cache/kubescape (the chart pulls need network)" \
	  addons-scan "Advisory: grype over the third-party images the lab runs (the local and ovh renders, the Cilium manifests, the Talos installer; the template's own images are skipped), each straight from its registry; a table of critical and high findings per image, the JSON reports in .tools/cache/grype (needs network; fetches the vulnerability DB)" \
	  openbao-trial "Runs scripts/openbao-trial.sh: try OpenBao on a throwaway kind cluster with made-up values, one line per check, the cluster deleted at the end (needs docker and the network)" \
	  openbao-trial-lab "Runs scripts/openbao-trial.sh --lab: the OpenBao trial in the namespace openbao-trial of the ORRERY_ENV cluster, after a question; node-loss asks you to stop and start a machine" \
	  openbao-keygen "Runs scripts/openbao-key.sh create: OpenBao's unseal key into the cluster, and an age-encrypted copy in ~/.config/orrery/<env> (never printed, never made twice)" \
	  openbao-key-restore "Runs scripts/openbao-key.sh restore: the kept unseal key back into the Secret openbao/openbao-unseal, after a rebuild" \
	  openbao-ca-keygen "Runs scripts/openbao-ca.sh create: once, make the root CA on this computer, its key age-encrypted in ~/.config/orrery/<env> (never made twice; no cluster)" \
	  openbao-ca-install "Runs scripts/openbao-ca.sh install: the pki engine, an intermediate CA signed by the root, and cert-manager's role and login; writes only what is missing or differs" \
	  openbao-ca-status "Runs scripts/openbao-ca.sh status: the dates of the root, the intermediate and the Gateway's certificate, and whether that one comes from OpenBao; exit 1 under 120 days" \
	  openbao-ca-reissue "Runs scripts/openbao-ca.sh reissue: cert-manager makes the Gateway's certificate again now; checks its signer and that it verifies (the old one is served until then)" \
	  openbao-login "Runs scripts/openbao.sh login: a shell with the OpenBao administrator's short token in its environment, revoked when the shell ends" \
	  openbao-recovery-keygen "Runs scripts/openbao.sh recovery-keygen: once, make OpenBao's recovery key and keep it age-encrypted in ~/.config/orrery/<env> (never printed, never made twice)" \
	  openbao-restore-fetch "Runs scripts/openbao-restore.sh fetch [--build-id ID] [--snapshot-name NAME] (BUILD_ID=, SNAPSHOT_NAME=): download, decrypt and check an off-site snapshot of OpenBao; nothing is kept or changed" \
	  openbao-restore "Runs scripts/openbao-restore.sh restore --kubeconfig-file KUBECONFIG_FILE [--replace REPLACE] (also BUILD_ID=, SNAPSHOT_NAME=): put a snapshot into that cluster's OpenBao, after a question" \
	  openbao-canary "Runs scripts/openbao-rehearsal.sh canary: write a new random value to platform/rehearsal/canary of OpenBao and keep only its SHA-256; asks before it replaces one" \
	  openbao-rehearsal "Runs scripts/openbao-rehearsal.sh run [--build-id ID] [--snapshot-name NAME] (BUILD_ID=, SNAPSHOT_NAME=): restore an off-site snapshot into a throwaway kind cluster, compare the canary, delete the cluster" \
	  openbao-recover "Break-glass confirm (ORRERY_BREAK_GLASS=openbao-recover), then a shell with a root token made from the recovery key, revoked when the shell ends" \
	  gitops-keygen "Write the read-only Argo CD deploy key pair to ~/.config/orrery (never overwrites)" \
	  gitops-up "Install Argo CD, create the repository Secret, apply the root Application, wait for Synced and Healthy (REVISION=<git revision> for another branch, default main)" \
	  gitops-down "Ask to confirm (break-glass with the deletion guard installed, whose bindings it then removes), then delete the root Application, then Argo CD and its namespace" \
	  gitops-status "List the Argo CD Applications" \
	  approve-delete "Runs scripts/approve-delete.sh KIND NAME [NAMESPACE] (KIND=, NAME=, NAMESPACE=): let one object that the deletion guard protects be deleted; it never deletes (docs/operations/deletion-guard.md)" \
	  backup-keygen "Write the age key that encrypts etcd snapshots to ~/.config/orrery (never overwrites)" \
	  etcd-snapshot "Take an etcd snapshot, encrypted with age, into ~/.local/state/orrery/<env>/etcd; prints its path" \
	  etcd-offsite-backup "Take a fresh etcd snapshot, encrypt it with age, upload it to the R2 bucket under orrery/<build id>/etcd/ and keep the newest 7 (prints names and sizes only)" \
	  etcd-offsite-fetch "Download the newest (or SNAPSHOT_NAME=<UTC time>.db.age) off-site etcd copy, decrypt it, print its etcdutl status table, delete both (BUILD_ID=<id> when the cluster is gone, OUTPUT_DIR= where, KEEP=1 keeps the plaintext)" \
	  etcd-recover "Break-glass confirm (ORRERY_BREAK_GLASS=etcd-recover), then reset etcd on every control plane and recover it from a snapshot (make etcd-recover SNAPSHOT_FILE=<.db.age>)" \
	  certs-check "Read-only: each certificate's subject, issue date and expiry (✗ under MIN_DAYS, default 30); never a key or a body" \
	  talos-secrets-export "Runs scripts/certs.sh bundle: write the Talos secrets bundle (the CAs) from a control plane, age-encrypted, to ~/.config/orrery/<env>/talos-secrets.yaml.age" \
	  talos-secrets-check "Read-only, no live call: does this environment's bundle hold the CA of this environment's talosconfig? (✓ or ✗; never prints a key or certificate)" \
	  talos-secrets-import "Break-glass confirm (ORRERY_BREAK_GLASS=talos-secrets-import), then replace talos_machine_secrets.this in the talos root's state with the bundle" \
	  certs-rotate "Break-glass confirm (ORRERY_BREAK_GLASS=certs-rotate), then rotate the Talos and Kubernetes CAs, restart the Pods that use the API, re-import the bundle, and apply the talos root's plan only if it passes the gate" \
	  certs-restart "Ask to confirm, then restart the Pods that started before SINCE (RFC3339 UTC; default: the API serving certificate's notBefore) and use the API's token" \
	  talosconfig-regain "Ask to confirm, then make a new talosconfig from the encrypted bundle (refuses when one exists)" \
	  ca-export "Write the CA certificates that clients of the Gateway trust (public only) to ~/.local/state/orrery/<env>/orrery-ca.crt" \
	  probe-run "Send five requests a second through the Gateway for DURATION_SECONDS and show each second (make probe-run DURATION_SECONDS=300; HOST=, CA_CERT_FILE= and ADDRESS= override the host name, the CA certificate and the address)" \
	  writer-run "Insert five rows a second into the app database from a Pod for DURATION_SECONDS and show each second; AVOID_NODES=<node,node> keeps it off those nodes (make writer-run DURATION_SECONDS=300)" \
	  writer-check "Read-only: count the acknowledged writes of a writer run that the table lacks (make writer-check ACKS_FILE=<.acks>)" \
	  drill-check-images "Five server-side dry runs to namespace app, each naming the rule that decides it: three refused (allowlist, allowlist, signature), the template backend by tag and by digest admitted; nothing is created" \
	  talos-upgrade "Runs scripts/upgrade.sh talos: upgrade Talos node by node, drained, one at a time (make talos-upgrade TO_VERSION=v1.14.7)" \
	  nodes-reboot "Reboot one node, drained, the database primary moved off first (make nodes-reboot NODE=orrery-cp1)" \
	  capacity-check "Read-only: allocatable, requests and use per node; do all requests fit with any one node down? (needs the cluster)" \
	  host-watch "Sample the laptop's memory, swap, pressure and VM memory every 5 s until Ctrl-C (make host-watch INTERVAL_SECONDS=5 OUTPUT_FILE=file)" \
	  host-report "Read-only: the laptop's budget for the VMs from a watch file (make host-report WATCH_FILE=... MARGIN_GIB=10 SCRATCH_GIB=8)" \
	  k8s-upgrade "Runs scripts/upgrade.sh kubernetes: upgrade Kubernetes with talosctl upgrade-k8s, after a dry run (make k8s-upgrade TO_VERSION=v1.36.7)" \
	  image-fetch "Fetch the Talos image into the cache, pinned by sha256" \
	  ovh-image "Upload the Talos image for OVHcloud once (ORRERY_ENV=ovh make ovh-image): the factory's openstack-amd64.raw.xz, pinned by sha256; prints the image name and ID" \
	  ovh-firewall "ORRERY_ENV=ovh: re-read ovh.env, plan, refuse unless only load balancer listeners change, then apply that plan (asks to confirm)" \
	  ovh-allowlist-check "ORRERY_ENV=ovh, before the first servers: apply the network and load balancer without servers, then prove from here that the listeners answer you and stay silent for 192.0.2.1/32; restores your addresses (asks to confirm)" \
	  ovh-check "ORRERY_ENV=ovh, read-only: count what the OVHcloud project still holds per region and type; exit 1 if anything billable remains (make ovh-check KEEP_IMAGE=1 allows the Talos image)" \
	  machines-up "Preflight, then tofu apply the libvirt machines, or the OVHcloud ones with ORRERY_ENV=ovh (asks to confirm; ORRERY_OVH_SECURITY_GROUP_ENABLED=0 skips the orrery-private group)" \
	  machines-down "Ask to confirm, then tofu destroy the libvirt machines (ORRERY_ENV=ovh: the OVHcloud ones)" \
	  cluster-up "tofu apply the Talos cluster, then write talosconfig and kubeconfig (asks to confirm)" \
	  cluster-down "Ask to confirm, then tofu destroy the Talos cluster state and remove those two files" \
	  up "machines-up, then cluster-up (make up UPGRADE_START=1 builds from the older pins of image/upgrade-start)" \
	  down "Ask once to confirm, then cluster-down and machines-down" \
	  stop "Shut the node VMs down (forced power-off after a timeout)" \
	  start "Start the node VMs that are not running (preflight first)" \
	  status "List the orrery- domains and any leftover networks, pools and volumes, then check the health of the lab (ORRERY_ENV=ovh: the OpenStack project instead)" \
	  naming-sync "Copy the shared naming convention from lodestar-platform/.github (FROM=<file or URL> for another source)" \
	  ui-open "Port-forward the lab's web UIs on 127.0.0.1 and keep them until Ctrl-C: grafana prometheus alertmanager argocd hubble longhorn (UI=\"grafana prometheus\" only those; loki and tempo, the APIs, by name); reuses a port-forward already open" \
	  ui-list "Read-only: the table of the UIs with their URLs, what holds each port now, what each is for and how to sign in; starts nothing" \
	  state-move "Move local's state and the Talos secrets bundles to the per-environment layout (~/.local/state/orrery/local, ~/.config/orrery/<env>/); DRY_RUN=1 prints the moves and runs none"
	@$(if $(RENAMED_TARGETS),printf '\nRenamed (until $(RENAMES_END)): %s\n' '$(RENAMED_TARGETS)')

tools:
	@scripts/check/tools.sh install

secrets-check:
	@.tools/bin/gitleaks git --redact --no-banner .

actions-check:
	@scripts/check/actions.sh

scripts-check:
	@scripts/check/scripts.sh
	@scripts/check/names.sh

scripts-fmt:
	@scripts/check/scripts-fmt.sh

# tools/docs_check.py and tools/naming_copy.py are sealed copies from the organization's .github repository.
# The rules head, index and places are off in tools/docs-check.json (JSON holds no comment): on with the folders.
docs-check:
	@python3 -I tools/naming_copy.py check tools/docs_check.py
	@python3 -I tools/naming_copy.py check tools/naming_copy.py
	@python3 -I tools/docs_check.py

# markdownlint-cli2 v0.25.0. Nothing updates this pin by itself: take the digest of the new version from Docker Hub.
MARKDOWNLINT_IMAGE := davidanson/markdownlint-cli2@sha256:b08223e17462fa15145e5ec429cd965cda4f9bc006ead6cd4dacc7de1a4edb06

# The container reads the checkout and nothing else: no network, no write access, no rights.
docs-style-check:
	@command -v docker >/dev/null || { echo "docs-style-check needs Docker" >&2; exit 127; }
	@docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
	  -v "$(CURDIR):/workdir:ro" $(MARKDOWNLINT_IMAGE) '**/*.md'

rules-check:
	@scripts/check/rules.sh

tofu-check:
	@scripts/check/tofu.sh

check: secrets-check actions-check scripts-check docs-check docs-style-check rules-check tofu-check

addons-verify:
	@scripts/addons.sh verify

addons-lock:
	@scripts/addons.sh lock

cilium-render:
	@scripts/addons.sh render-cilium

cilium-check:
	@scripts/addons.sh render-check

gitops-lint:
	@scripts/check/gitops-lint.sh

gitops-scan:
	@scripts/check/gitops-scan.sh

addons-scan:
	@scripts/check/addons-scan.sh

# A throwaway kind cluster, never the lab (docs/operations/operate.md, "Try OpenBao on a throwaway cluster"). One check: run the script with its name.
openbao-trial:
	@scripts/openbao-trial.sh

openbao-trial-lab:
	@scripts/openbao-trial.sh --lab

openbao-keygen:
	@scripts/openbao-key.sh create

openbao-key-restore:
	@scripts/openbao-key.sh restore

openbao-ca-keygen:
	@scripts/openbao-ca.sh create

openbao-ca-install:
	@scripts/openbao-ca.sh install

openbao-ca-status:
	@scripts/openbao-ca.sh status

openbao-ca-reissue:
	@scripts/openbao-ca.sh reissue

openbao-login:
	@scripts/openbao.sh login

openbao-recovery-keygen:
	@scripts/openbao.sh recovery-keygen

openbao-recover:
	@scripts/openbao.sh recover

openbao-restore-fetch:
	@scripts/openbao-restore.sh fetch$(if $(BUILD_ID), --build-id '$(BUILD_ID)')$(if $(SNAPSHOT_NAME), --snapshot-name '$(SNAPSHOT_NAME)')

openbao-canary:
	@scripts/openbao-rehearsal.sh canary

openbao-rehearsal:
	@scripts/openbao-rehearsal.sh run$(if $(BUILD_ID), --build-id '$(BUILD_ID)')$(if $(SNAPSHOT_NAME), --snapshot-name '$(SNAPSHOT_NAME)')

openbao-restore:
	@scripts/openbao-restore.sh restore --kubeconfig-file '$(KUBECONFIG_FILE)'$(if $(BUILD_ID), --build-id '$(BUILD_ID)')$(if $(SNAPSHOT_NAME), --snapshot-name '$(SNAPSHOT_NAME)')$(if $(REPLACE), --replace '$(REPLACE)')

gitops-keygen:
	@scripts/gitops.sh keygen

gitops-up:
	@scripts/gitops.sh up $(if $(REVISION),--revision "$(REVISION)")

gitops-down:
	@scripts/gitops.sh down

gitops-status:
	@scripts/gitops.sh status

# The deletion guard's approval of one object; the script never deletes (docs/operations/deletion-guard.md).
approve-delete:
	@scripts/approve-delete.sh '$(if $(KIND),$(KIND),$(error ✗ KIND= is missing))' '$(if $(NAME),$(NAME),$(error ✗ NAME= is missing))'$(if $(NAMESPACE), '$(NAMESPACE)')

# The key outside the repository, then snapshots encrypted to it; etcd-recover is break-glass (type etcd-recover, or ORRERY_BREAK_GLASS=etcd-recover in the environment; ORRERY_YES=1 does not answer it).
# An option is passed only when its variable is set: a missing one reaches the script as a missing option, which prints the usage and exits 2.
backup-keygen:
	@scripts/backup-key.sh keygen

etcd-snapshot:
	@scripts/etcd.sh snapshot

etcd-offsite-backup:
	@scripts/etcd-offsite.sh backup

etcd-offsite-fetch:
	@scripts/etcd-offsite.sh fetch $(if $(SNAPSHOT_NAME),--snapshot-name "$(SNAPSHOT_NAME)") $(if $(BUILD_ID),--build-id "$(BUILD_ID)") $(if $(OUTPUT_DIR),--output-dir "$(OUTPUT_DIR)") $(if $(call is_on,KEEP),--keep)

etcd-recover:
	@scripts/etcd.sh recover $(if $(SNAPSHOT_FILE),--snapshot-file "$(SNAPSHOT_FILE)")

# Certificates: certs-check only reads; the others ask to confirm (ORRERY_YES=1 answers, except certs-rotate and talos-secrets-import: break-glass, ORRERY_BREAK_GLASS=<target>) and need the backup key (make backup-keygen).
certs-check:
	@scripts/certs.sh check $(if $(MIN_DAYS),--min-days "$(MIN_DAYS)")

talos-secrets-export:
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

ca-export:
	@scripts/ca.sh export

probe-run:
	@scripts/probe.sh run $(if $(DURATION_SECONDS),--duration-seconds "$(DURATION_SECONDS)") $(if $(HOST),--host "$(HOST)") $(if $(CA_CERT_FILE),--ca-cert-file "$(CA_CERT_FILE)") $(if $(ADDRESS),--address "$(ADDRESS)")

writer-run:
	@scripts/writer.sh run $(if $(DURATION_SECONDS),--duration-seconds "$(DURATION_SECONDS)") $(if $(AVOID_NODES),--avoid-nodes "$(AVOID_NODES)")

writer-check:
	@scripts/writer.sh check $(if $(ACKS_FILE),--acks-file "$(ACKS_FILE)")

# Five server-side dry runs of a Pod to `app`: nothing is created (records/0011-refused-images.md).
drill-check-images:
	@scripts/drill.sh check-images

talos-upgrade:
	@scripts/upgrade.sh talos $(if $(TO_VERSION),--to-version "$(TO_VERSION)")

k8s-upgrade:
	@scripts/upgrade.sh kubernetes $(if $(TO_VERSION),--to-version "$(TO_VERSION)")

# The planned reboot of one node, drained: make nodes-reboot NODE=orrery-cp1.
nodes-reboot:
	@scripts/nodes.sh reboot $(if $(NODE),--node "$(NODE)")

# Read-only: what the nodes can hold, and whether the requests fit with any one node down.
capacity-check:
	@scripts/capacity.sh

# Read-only: sample the host while a lab runs, then report the budget (docs/operations/operate.md, "Measure the host's budget").
host-watch:
	@scripts/host.sh watch$(if $(INTERVAL_SECONDS), --interval-seconds "$(INTERVAL_SECONDS)")$(if $(OUTPUT_FILE), --output-file "$(OUTPUT_FILE)")

host-report:
	@test -n "$(WATCH_FILE)" || { echo "usage: make host-report WATCH_FILE=<watch file> [MARGIN_GIB=<GiB>] [SCRATCH_GIB=<GiB>]" >&2; exit 2; }
	@scripts/host.sh report --watch-file "$(WATCH_FILE)"$(if $(MARGIN_GIB), --margin-gib "$(MARGIN_GIB)")$(if $(SCRATCH_GIB), --scratch-gib "$(SCRATCH_GIB)")

image-fetch:
	@scripts/image.sh fetch

# Needs ~/.config/orrery/ovh-openstack.env (mode 600) and the openstack CLI of make tools; uploads once, reuses after.
ovh-image:
	@scripts/ovh-image.sh

# Your address changed: ORRERY_ENV=ovh make ovh-firewall applies the new OWNER_CIDRS of ovh.env to the listeners, and refuses any other change.
ovh-firewall:
	@scripts/ovh-firewall.sh

# Once, before the first servers: ORRERY_ENV=ovh make ovh-allowlist-check proves the load balancer enforces the allow-list (needs the ovh files; no servers are made).
ovh-allowlist-check:
	@scripts/ovh-allowlist-check.sh

# After a teardown: ORRERY_ENV=ovh make ovh-check lists what the project still holds (read-only); KEEP_IMAGE=1 allows the Talos image.
ovh-check:
	@scripts/ovh-check.sh $(if $(call is_on,KEEP_IMAGE),--keep-image)

# machines-down, cluster-down and down ask you to type yes (ORRERY_YES=1 answers); tofu never asks: its applies run from a saved plan (no -auto-approve, no yes pipe).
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

# make ui-open [UI="grafana prometheus"], make ui-list: the lab's web UIs (scripts/ui.sh). The names reach the script in the environment
# (ORRERY_UI_NAMES), never in the recipe's text: a shell never sees them.
ui-open: export ORRERY_UI_NAMES = $(UI)
ui-open:
	@scripts/ui.sh open

ui-list:
	@scripts/ui.sh list

# make naming-sync [FROM=<file or URL>]: refresh the shared part of NAMING.md.
naming-sync:
	@scripts/naming-sync.sh $(if $(FROM),--from "$(FROM)")

# One-off: the old layout (local's files at the root of ~/.local/state/orrery) moves into the per-environment one. Run DRY_RUN=1 make state-move first.
state-move:
	@scripts/state.sh move
