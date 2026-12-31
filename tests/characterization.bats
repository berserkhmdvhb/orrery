#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# Characterization: the stub call log (kubectl, helm, virsh, tofu, preflight) of the paths that change real state, recorded
# from the code as it was before the shell-library refactor and kept in tests/golden/. A refactor may change how the scripts
# talk to the user; it may not change which commands they run, or in what order. UPDATE_GOLDEN=1 rewrites the files: do
# that only in a commit of its own, with the reason in the message.

load lib/stub-path

setup() {
  REPO="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  stub_path "${BATS_TEST_DIRNAME}/stubs/git" "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS
  export ORRERY_YES=1
  export STUB_PLAN_JSON='{"resource_changes":[{"address":"stub_thing.this","type":"stub_thing","change":{"actions":["create"]}}]}' # one change: tofu.sh applies it (no change, no apply)
  export HOME="${BATS_TEST_TMPDIR}/home"
  export TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  export XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run" # tofu.sh keeps its saved plan there: a path the golden can normalize
  mkdir -p "${HOME}/.config/orrery" "${TMPDIR}" "${BATS_TEST_TMPDIR}/state" "${XDG_RUNTIME_DIR}"
  chmod 700 "${XDG_RUNTIME_DIR}"
  export ORRERY_GITOPS_DIR="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${ORRERY_GITOPS_DIR}/image" "${ORRERY_GITOPS_DIR}/addons"
  cp -r "${REPO}/gitops" "${ORRERY_GITOPS_DIR}/gitops"
  cp "${REPO}/image/kubernetes-version" "${ORRERY_GITOPS_DIR}/image/"
  git -C "${ORRERY_GITOPS_DIR}" init -q
  git -C "${ORRERY_GITOPS_DIR}" remote add origin https://github.com/someone/thing.git
  SUM="$(printf '%s' chart-bytes | sha256sum | cut -d' ' -f1)"
  for v in 10.20.2 9.9.9; do echo "https://argoproj.github.io/argo-helm argo-cd ${v} ${SUM}"; done > "${ORRERY_GITOPS_DIR}/addons/charts.lock"
  export ORRERY_KUBECONFIG_FILE="${BATS_TEST_TMPDIR}/kubeconfig"
  : > "${ORRERY_KUBECONFIG_FILE}"
  export ORRERY_DEPLOY_KEY_FILE="${BATS_TEST_TMPDIR}/keys/argocd-deploy-key"
  mkdir -p "${BATS_TEST_TMPDIR}/keys"
  printf 'FAKE-PRIVATE-KEY-%s\n' "$(printf 'k%.0s' {1..40})" > "${ORRERY_DEPLOY_KEY_FILE}"
  chmod 600 "${ORRERY_DEPLOY_KEY_FILE}"
  export ORRERY_GRAFANA_PASSWORD_FILE="${BATS_TEST_TMPDIR}/grafana/grafana-admin-password"
  mkdir -m 700 "${BATS_TEST_TMPDIR}/grafana"
  printf 'FAKE-GRAFANA-PASSWORD-%s' "$(printf 'g%.0s' {1..20})" > "${ORRERY_GRAFANA_PASSWORD_FILE}"
  chmod 600 "${ORRERY_GRAFANA_PASSWORD_FILE}"
  export ORRERY_GITOPS_TIMEOUT_SECONDS=1 ORRERY_GITOPS_POLL_SECONDS=0
  # gitops up needs the kept unseal key and an active OpenBao; `openbao.sh seed` is a stand-in that records its call
  mkdir -p "${HOME}/.config/orrery/local"
  echo 'age-encryption.org/v1 made-up' >"${HOME}/.config/orrery/local/openbao-unseal.key.age"
  chmod 600 "${HOME}/.config/orrery/local/openbao-unseal.key.age"
  export STUB_OPENBAO=1 STUB_UNSEAL_SECRET=1 ORRERY_OPENBAO_SH="${BATS_TEST_TMPDIR}/openbao-sh"
  printf '#!/bin/bash\necho openbao.sh "$*" >>"${BATS_TEST_TMPDIR}/calls"\n' >"${ORRERY_OPENBAO_SH}"
  # and the root CA; `openbao-ca.sh install` is a stand-in too
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 30 -subj '/CN=made-up root CA' -keyout /dev/null \
    -out "${HOME}/.config/orrery/local/openbao-ca-root.crt" 2>/dev/null
  export ORRERY_OPENBAO_CA_SH="${BATS_TEST_TMPDIR}/openbao-ca-sh"
  printf '#!/bin/bash\necho openbao-ca.sh "$*" >>"${BATS_TEST_TMPDIR}/calls"\n' >"${ORRERY_OPENBAO_CA_SH}"
  chmod +x "${ORRERY_OPENBAO_SH}" "${ORRERY_OPENBAO_CA_SH}"
  export ORRERY_VIRSH="${BATS_TEST_DIRNAME}/stubs/virsh"
  export ORRERY_STOP_TIMEOUT_SECONDS=1 ORRERY_STOP_POLL_SECONDS=0.2
  printf '#!/bin/bash\necho preflight "$*" >> "$BATS_TEST_TMPDIR/calls"\n' > "${BATS_TEST_TMPDIR}/preflight"
  chmod +x "${BATS_TEST_TMPDIR}/preflight"
  export ORRERY_PREFLIGHT_FILE="${BATS_TEST_TMPDIR}/preflight"
  printf 'fixture-pass\n' > "${HOME}/.config/orrery/state-passphrase"
  chmod 600 "${HOME}/.config/orrery/state-passphrase"
  : > "${BATS_TEST_TMPDIR}/calls"
}

# norm: the machine-specific parts of a log become placeholders, and the base64 secrets of the fixtures are not kept.
norm() {
  sed -e "s#${BATS_TEST_TMPDIR}#<TMP>#g" -e "s#${REPO}#<REPO>#g" -e 's#tmp\.[A-Za-z0-9]\{6,\}#tmp.X#g' \
    -e 's#/orrery-[A-Za-z0-9]\{6\}/#/orrery-X/#g' \
    -e 's#force-sync=[0-9]\+#force-sync=<N>#g' \
    -e 's#orrery-certs\.[A-Za-z0-9]\{6\}#orrery-certs.X#g' -e 's#\.talos-secrets[a-z.-]*\.[A-Za-z0-9]\{6\}#.talos-secrets.X#g' \
    -e 's#^\(kubectl .* wait --for=condition=Ready node --all --timeout=\)[0-9]\+s$#\1<N>s#' \
    -e 's#^\(  \(sshPrivateKey\|admin-password\|password\|DB_PASSWORD\|STATS_PASS\): \).*#\1<redacted>#'
}

# golden NAME: compare stdin with tests/golden/NAME (or rewrite it under UPDATE_GOLDEN=1).
golden() {
  local f="${BATS_TEST_DIRNAME}/golden/$1"
  if [ -n "${UPDATE_GOLDEN:-}" ]; then norm > "${f}"; return 0; fi
  norm | diff -u "${f}" -
}

nodes_are() {
  export ORRERY_NODES_FILE="${BATS_TEST_DIRNAME}/fixtures/nodes-main.json" # the old topology: workers first, then the control plane
  for n in orrery-cp1 orrery-w1 orrery-w2; do echo "$1" > "${BATS_TEST_TMPDIR}/state/${n}"; done
}

# The mutating virsh calls only (the domstate polls vary with timing). The workers' shutdowns run in parallel, so each
# contiguous run of them is put in name order.
mutations() {
  grep -E ' (shutdown|destroy|start) |^preflight' "${BATS_TEST_TMPDIR}/calls" | awk '
    function flush() { if (n) { cmd = "sort"; for (i = 1; i <= n; i++) print buf[i] | cmd; close(cmd); n = 0 } }
    / shutdown orrery-w/ { buf[++n] = $0; next }
    { flush(); print }
    END { flush() }' || true
}

# down_path: what `make down` runs.
down_path() { "${REPO}/scripts/down.sh"; }

@test "gitops up: kubectl, helm calls and manifests" {
  run "${REPO}/scripts/gitops.sh" up
  [ "${status}" -eq 0 ]
  golden gitops-up.calls < "${BATS_TEST_TMPDIR}/calls"
  golden gitops-up.stdin < "${BATS_TEST_TMPDIR}/stdin"
}

@test "gitops down: reads first, then the flag, root, argocd, projects, render, namespaces, CRDs" {
  run "${REPO}/scripts/gitops.sh" down
  [ "${status}" -eq 0 ]
  golden gitops-down.calls < "${BATS_TEST_TMPDIR}/calls"
}

@test "gitops down without longhorn skips the flag" {
  STUB_NO_LONGHORN=1 run "${REPO}/scripts/gitops.sh" down
  [ "${status}" -eq 0 ]
  golden gitops-down-no-longhorn.calls < "${BATS_TEST_TMPDIR}/calls"
}

@test "gitops down with a stuck namespace stops with the diagnosis" {
  STUB_NS_TIMEOUT=1 run "${REPO}/scripts/gitops.sh" down
  [ "${status}" -ne 0 ]
  golden gitops-down-namespace-stuck.calls < "${BATS_TEST_TMPDIR}/calls"
}

@test "gitops down with a Longhorn PV left stops before the namespaces" {
  STUB_PV_LEFT='pvc-1 claim=monitoring/prom-0 phase=Released finalizers=[]' run "${REPO}/scripts/gitops.sh" down
  [ "${status}" -ne 0 ]
  golden gitops-down-pv-left.calls < "${BATS_TEST_TMPDIR}/calls"
}

@test "stop: graceful shutdown, workers before the control plane" {
  nodes_are running
  # the setup's 1 s is for the forced stop: on a busy runner it ran out before the stub's shutdown was done
  STUB_SHUTDOWN_WORKS=1 ORRERY_STOP_TIMEOUT_SECONDS=30 run "${REPO}/scripts/stop.sh"
  [ "${status}" -eq 0 ]
  mutations | golden stop-graceful.calls
}

@test "stop: ignored shutdown is forced off" {
  nodes_are running
  run "${REPO}/scripts/stop.sh"
  [ "${status}" -eq 0 ]
  mutations | golden stop-forced.calls
}

@test "start: one node off runs the preflight for it and starts it" {
  nodes_are running
  echo "shut off" > "${BATS_TEST_TMPDIR}/state/orrery-w1"
  run "${REPO}/scripts/start.sh"
  [ "${status}" -eq 0 ]
  golden start-one.calls < "${BATS_TEST_TMPDIR}/calls"
}

@test "start: every node off" {
  nodes_are "shut off"
  run "${REPO}/scripts/start.sh"
  [ "${status}" -eq 0 ]
  golden start-all.calls < "${BATS_TEST_TMPDIR}/calls"
}

@test "down path: tofu destroy of talos, then of machines with the placeholder image" {
  run down_path
  [ "${status}" -eq 0 ]
  golden down-path.calls < "${BATS_TEST_TMPDIR}/calls"
}

# cluster up ends with `certs.sh bundle`: the talosctl, age and age-keygen stubs of tests/stubs/certs (not its tofu), the backup key and a runtime directory
certs_env() {
  mkdir -p "${BATS_TEST_TMPDIR}/certs-stubs"
  ln -s "${BATS_TEST_DIRNAME}/stubs/certs/talosctl" "${BATS_TEST_DIRNAME}/stubs/certs/age" "${BATS_TEST_DIRNAME}/stubs/certs/age-keygen" "${BATS_TEST_TMPDIR}/certs-stubs/"
  export PATH="${BATS_TEST_TMPDIR}/certs-stubs:${PATH}"
  export XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run"
  mkdir -p "${XDG_RUNTIME_DIR}" "${HOME}/.local/state/orrery/local"
  printf '# created: stub\nAGE-SECRET-KEY-STUBSECRET\n' > "${HOME}/.config/orrery/backup-age.key"
  chmod 600 "${HOME}/.config/orrery/backup-age.key"
  "${BATS_TEST_DIRNAME}/stubs/certs/mkca" "${BATS_TEST_TMPDIR}/os"
  export STUB_OS_CA="${BATS_TEST_TMPDIR}/os/os-ca.crt" STUB_TALOSCONFIG_FILE="${BATS_TEST_TMPDIR}/os/talosconfig"
  # the post-check of the bundle decrypts what was written: it holds the talosconfig's CA
  printf 'certs:\n  os:\n    crt: %s\n' "$(base64 -w0 < "${STUB_OS_CA}")" > "${BATS_TEST_TMPDIR}/plain.yaml"
  export STUB_AGE_PLAIN="${BATS_TEST_TMPDIR}/plain.yaml"
}

@test "cluster up: tofu apply, then the two client files, then the encrypted secrets bundle" {
  certs_env
  run "${REPO}/scripts/cluster.sh" up
  [ "${status}" -eq 0 ]
  golden cluster-up.calls < "${BATS_TEST_TMPDIR}/calls"
}

@test "cluster up without the backup key fails with the hint" {
  certs_env
  rm "${HOME}/.config/orrery/backup-age.key"
  run "${REPO}/scripts/cluster.sh" up
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"make backup-keygen"* ]]
}
