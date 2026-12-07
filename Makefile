# Quality gates. Tools live in ./.tools (make tools); `make check` uses only those binaries.
# Nothing here touches libvirt or real state: init is always -backend=false and tests use mocks.
SHELL := /bin/bash
.DEFAULT_GOAL := help

export PATH := $(CURDIR)/.tools/bin:$(PATH)
export TF_PLUGIN_CACHE_DIR := $(CURDIR)/.tools/tf-plugin-cache

# OpenTofu roots: every directory holding *.tf under machines/ and talos/.
ROOTS := $(sort $(patsubst %/,%,$(dir $(shell find machines talos -name '*.tf' -not -path '*/.terraform/*' 2>/dev/null))))

.PHONY: help tools secrets actions scripts rules tofu check addons-verify addons-lock render-cilium render-check gitops-lint gitops-keygen gitops-up gitops-down gitops-status image machines-up machines-down cluster-up cluster-down up down stop start status

help:
	@printf 'Available Makefile commands:\n'
	@printf '  %-14s %s\n' \
	  help "List these commands (the default)" \
	  tools "Install the pinned toolchain into ./.tools" \
	  secrets "gitleaks over the git history" \
	  actions "actionlint and zizmor (offline) over .github/" \
	  scripts "shellcheck, bats tests/ and check-versions.sh" \
	  rules "promtool check rules over every PrometheusRule in gitops/monitors" \
	  tofu "tofu fmt, validate and test per root" \
	  check "Run all the gates above" \
	  addons-verify "Pull each chart and check it against addons/charts.lock (needs network)" \
	  addons-lock "Pull charts with no lock line and append their sha256 to addons/charts.lock" \
	  render-cilium "Re-render talos/manifests/cilium.yaml from addons/cilium (needs network)" \
	  render-check "Fail when talos/manifests/cilium.yaml is stale (needs network)" \
	  gitops-lint "kubeconform -strict over the rendered gitops/apps chart, gitops/cilium-config, gitops/monitors and gitops/root.yaml, and every chart-backed Application rendered from its locked archive and valueFiles, then the collector configs validated with the pinned otelcol binaries and the StatefulSet PVC retention checked (needs network)" \
	  gitops-keygen "Write the read-only Argo CD deploy key pair to ~/.config/orrery (never overwrites)" \
	  gitops-up "Install Argo CD, create the repository Secret, apply the root Application, wait for Synced and Healthy" \
	  gitops-down "Delete the root Application, then Argo CD and its namespace" \
	  gitops-status "List the Argo CD Applications" \
	  image "Fetch the Talos image into the cache, pinned by sha256" \
	  machines-up "Preflight, then tofu apply the libvirt machines (asks to confirm)" \
	  machines-down "tofu destroy the libvirt machines (asks to confirm)" \
	  cluster-up "tofu apply the Talos cluster, then write talosconfig and kubeconfig (asks to confirm)" \
	  cluster-down "tofu destroy the Talos cluster state and remove those two files (asks to confirm)" \
	  up "machines-up, then cluster-up" \
	  down "cluster-down, then machines-down" \
	  stop "Shut the node VMs down (forced power-off after a timeout)" \
	  start "Start the node VMs that are not running (preflight first)" \
	  status "List the orrery- domains and any leftover networks, pools and volumes"

tools:
	@scripts/tools.sh install

secrets:
	@.tools/bin/gitleaks git --redact --no-banner .

actions:
	@.tools/bin/actionlint
	@.tools/bin/zizmor --offline --no-progress .github

scripts:
	@.tools/bin/shellcheck scripts/*.sh
	@.tools/bin/bats tests/
	@scripts/check-versions.sh

rules:
	@scripts/check-rules.sh

tofu:
ifeq ($(ROOTS),)
	@echo "no OpenTofu roots yet: nothing to check"
else
	@mkdir -p "$(TF_PLUGIN_CACHE_DIR)"
	@.tools/bin/tofu fmt -check -recursive
	@set -e; for d in $(ROOTS); do echo "==> $$d"; \
	  .tools/bin/tofu -chdir="$$d" init -backend=false -input=false; \
	  .tools/bin/tofu -chdir="$$d" validate; \
	  if [ -d "$$d/tests" ]; then .tools/bin/tofu -chdir="$$d" test; fi; done
endif

check: secrets actions scripts rules tofu

addons-verify:
	@scripts/addons.sh verify

addons-lock:
	@scripts/addons.sh lock

render-cilium:
	@scripts/addons.sh render-cilium

render-check:
	@scripts/addons.sh render-check

# The CRDs catalog is pinned to a full commit so the schemas cannot change under the check.
CRDS_CATALOG_SHA := b47880ea17febcd167ee477066b2dee882a5c37a
KUBECONFORM := kubeconform -strict -summary -schema-location default -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/$(CRDS_CATALOG_SHA)/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
# The CustomResourceDefinition kind itself has no schema in either location (41 CRDs of the two charts): skipped, the CRs are checked.
gitops-lint:
	@helm template apps gitops/apps --set repoURL=https://example.invalid/repo.git | $(KUBECONFORM) -
	@$(KUBECONFORM) gitops/cilium-config gitops/monitors gitops/root.yaml
	@bash -c 'set -o pipefail; t=$$(mktemp); trap "rm -f $$t" EXIT; scripts/addons.sh render-apps > $$t; $(KUBECONFORM) -skip CustomResourceDefinition - < $$t; scripts/check-render.sh $$t'

gitops-keygen:
	@scripts/gitops.sh keygen

gitops-up:
	@scripts/gitops.sh up

gitops-down:
	@scripts/gitops.sh down

gitops-status:
	@scripts/gitops.sh status

image:
	@scripts/image.sh

# apply and destroy ask for confirmation: no -auto-approve.
machines-up:
	@scripts/preflight.sh && img=$$(scripts/image.sh) && TF_VAR_image_path="$$img" scripts/tofu.sh machines apply

# image_path is only read when creating the base volume, so destroy gets a placeholder and needs no download.
machines-down:
	@TF_VAR_image_path=/nonexistent/destroy-placeholder.qcow2 scripts/tofu.sh machines destroy

# The two client files are written through a file, mode 600, never to the terminal.
cluster-up:
	@scripts/tofu.sh talos apply
	@set -e; umask 077; d="$$HOME/.local/state/orrery"; \
	  scripts/tofu.sh talos output -raw talosconfig > "$$d/talosconfig"; \
	  scripts/tofu.sh talos output -raw kubeconfig > "$$d/kubeconfig"; \
	  chmod 600 "$$d/talosconfig" "$$d/kubeconfig"; \
	  echo "wrote $$d/talosconfig and $$d/kubeconfig (mode 600)"

cluster-down:
	@scripts/tofu.sh talos destroy
	@rm -f "$$HOME/.local/state/orrery/talosconfig" "$$HOME/.local/state/orrery/kubeconfig"

up:
	@$(MAKE) --no-print-directory machines-up
	@$(MAKE) --no-print-directory cluster-up

down:
	@$(MAKE) --no-print-directory cluster-down
	@$(MAKE) --no-print-directory machines-down

stop:
	@scripts/stop.sh

start:
	@scripts/start.sh

status:
	@scripts/status.sh
