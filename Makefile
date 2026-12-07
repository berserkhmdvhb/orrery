# Quality gates. Tools live in ./.tools (make tools); `make check` uses only those binaries.
# Nothing here touches libvirt or real state: init is always -backend=false and tests use mocks.
SHELL := /bin/bash
.DEFAULT_GOAL := help

export PATH := $(CURDIR)/.tools/bin:$(PATH)
export TF_PLUGIN_CACHE_DIR := $(CURDIR)/.tools/tf-plugin-cache

# OpenTofu roots: every directory holding *.tf under machines/ and talos/.
ROOTS := $(sort $(patsubst %/,%,$(dir $(shell find machines talos -name '*.tf' -not -path '*/.terraform/*' 2>/dev/null))))

.PHONY: help tools secrets actions scripts tofu check image machines-up machines-down stop start status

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
	  image "Fetch the Talos image into the cache, pinned by sha256" \
	  machines-up "Preflight, then tofu apply the libvirt machines (asks to confirm)" \
	  machines-down "tofu destroy the libvirt machines (asks to confirm)" \
	  stop "Shut the node VMs down to free memory" \
	  start "Preflight, then start the node VMs" \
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

image:
	@scripts/image.sh

NODES = $(shell python3 -I -c 'import json; print(*json.load(open("nodes.json")))')

# apply and destroy ask for confirmation: no -auto-approve.
machines-up:
	@scripts/preflight.sh && img=$$(scripts/image.sh) && TF_VAR_image_path="$$img" scripts/tofu.sh machines apply

# image_path is only read when creating the base volume, so destroy gets a placeholder and needs no download.
machines-down:
	@TF_VAR_image_path=/nonexistent/destroy-placeholder.qcow2 scripts/tofu.sh machines destroy

stop:
	@for n in $(NODES); do scripts/virt.sh shutdown "$$n"; done

start:
	@scripts/preflight.sh && for n in $(NODES); do scripts/virt.sh start "$$n"; done

status:
	@scripts/virt.sh list --all | grep orrery- || echo 'no orrery- domains'
