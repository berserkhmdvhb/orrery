# Quality gates. Tools live in ./.tools (make tools); `make check` uses only those binaries.
# Nothing here touches libvirt or real state: init is always -backend=false and tests use mocks.
SHELL := /bin/bash
.DEFAULT_GOAL := help

export PATH := $(CURDIR)/.tools/bin:$(PATH)
export TF_PLUGIN_CACHE_DIR := $(CURDIR)/.tools/tf-plugin-cache

# OpenTofu roots: every directory holding *.tf under machines/ and talos/.
ROOTS := $(sort $(patsubst %/,%,$(dir $(shell find machines talos -name '*.tf' -not -path '*/.terraform/*' 2>/dev/null))))

.PHONY: help tools secrets actions scripts tofu check addons-verify addons-lock render-cilium render-check image machines-up machines-down cluster-up cluster-down up down stop start status

help:
	@printf 'Available Makefile commands:\n'
	@printf '  %-14s %s\n' \
	  help "List these commands (the default)" \
	  tools "Install the pinned toolchain into ./.tools" \
	  secrets "gitleaks over the git history" \
	  actions "actionlint and zizmor (offline) over .github/" \
	  scripts "shellcheck, bats tests/ and check-versions.sh" \
	  tofu "tofu fmt, validate and test per root" \
	  check "Run all the gates above" \
	  addons-verify "Pull each chart and check it against addons/charts.lock (needs network)" \
	  addons-lock "Pull charts with no lock line and append their sha256 to addons/charts.lock" \
	  render-cilium "Re-render talos/manifests/cilium.yaml from addons/cilium (needs network)" \
	  render-check "Fail when talos/manifests/cilium.yaml is stale (needs network)" \
	  image "Fetch the Talos image into the cache, pinned by sha256" \
	  machines-up "Preflight, then tofu apply the libvirt machines (asks to confirm)" \
	  machines-down "tofu destroy the libvirt machines (asks to confirm)" \
	  cluster-up "tofu apply the Talos cluster, then write talosconfig and kubeconfig (asks to confirm)" \
	  cluster-down "tofu destroy the Talos cluster state and remove those two files (asks to confirm)" \
	  up "machines-up, then cluster-up" \
	  down "cluster-down, then machines-down" \
	  stop "Shut the node VMs down (forced power-off after a timeout)" \
	  start "Start the node VMs that are not running (preflight first)" \
	  status "List the orrery- domains"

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

check: secrets actions scripts tofu

addons-verify:
	@scripts/addons.sh verify

addons-lock:
	@scripts/addons.sh lock

render-cilium:
	@scripts/addons.sh render-cilium

render-check:
	@scripts/addons.sh render-check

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
	@scripts/virt.sh list --all | grep orrery- || echo 'no orrery- domains'
