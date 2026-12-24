#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# What OpenBao's alerts need: the metrics listener and who reaches it, the PodMonitor, the request that exercises the audit device,
# and the log rules of Loki, run over real log lines. The metric rules are tested by promtool (tests/rules/openbao-rules.test.yaml).

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  export PATH="${PATH}:${ROOT}/.tools/bin"
  V="${ROOT}/gitops/values/openbao.yaml"
  P="${ROOT}/gitops/openbao/network-policy.yaml"
  M="${ROOT}/gitops/openbao/monitor.yaml"
  J="${ROOT}/gitops/openbao/audit-probe.yaml"
  R="${ROOT}/gitops/monitors/openbao-log-rules.yaml"
  L="${ROOT}/gitops/values/loki.yaml"
  F="${BATS_TEST_DIRNAME}/fixtures/openbao-log-lines.tsv"
  C="$(yq '.server.ha.raft.config' "${V}" 2>/dev/null || true)"
}

# listener PORT: the listener block of that port, from the Raft configuration.
listener() { awk -v port=":$1\"" '/^listener /{b="";on=1} on{b=b $0 "\n"} on&&/^}/{on=0; if (index(b,port)) printf "%s", b}' <<<"${C}"; }

@test "metrics: their own TLS listener on 8202, metrics only and without a token; the API listener gives nothing without one" {
  local m api
  m="$(listener 8202)" api="$(listener 8200)"
  grep -q 'metrics_only *= true' <<<"${m}"
  grep -q 'unauthenticated_metrics_access *= true' <<<"${m}"
  grep -q 'tls_cert_file' <<<"${m}"
  grep -q 'cluster_address *= "127.0.0.1:8203"' <<<"${m}"
  run ! grep -qE 'metrics|generate_root' <<<"${api}"
  grep -q 'disable_hostname *= true' <<<"${C}"
  grep -q 'prometheus_retention_time' <<<"${C}"
}

@test "port 8202 is open to Prometheus only, and to nothing else" {
  local from
  from="$(yq -o=json "select(.kind == \"NetworkPolicy\") | .spec.ingress" "${P}" | jq -c '[.[] | select([.ports[].port] | index(8202)) | .from[]]')"
  [ "${from}" = '[{"namespaceSelector":{"matchLabels":{"kubernetes.io/metadata.name":"monitoring"}},"podSelector":{"matchLabels":{"app.kubernetes.io/name":"prometheus"}}}]' ]
  [ "$(yq -o=json "select(.kind == \"NetworkPolicy\") | .spec.ingress" "${P}" | jq -r '[.[].ports[].port | select(. != 8200 and . != 8201)] | join(",")')" = 8202 ]
}

@test "the PodMonitor verifies TLS with the CA and the Service name, and names the job openbao" {
  [ "$(yq '.kind + " " + .metadata.namespace' "${M}")" = "PodMonitor openbao" ]
  [ "$(yq '.spec.podMetricsEndpoints[0] | .portNumber + " " + .scheme + " " + .path + " " + .params.format[0]' "${M}" 2>/dev/null || yq '.spec.podMetricsEndpoints[0] | (.portNumber | tostring) + " " + .scheme + " " + .path + " " + .params.format[0]' "${M}")" = "8202 https /v1/sys/metrics prometheus" ]
  [ "$(yq '.spec.podMetricsEndpoints[0].tlsConfig | .serverName + " " + .ca.secret.name + " " + .ca.secret.key' "${M}")" = "openbao.openbao.svc openbao-tls ca.crt" ]
  run ! grep -qE '^[^#]*insecureSkipVerify' "${M}"
  [ "$(yq '.spec.podMetricsEndpoints[0].relabelings[] | select(.targetLabel == "job") | .replacement' "${M}")" = openbao ]
}

# probe_script OUTPUT RC: run the probe's script with a stand-in bao that answers so.
probe_script() {
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  printf '#!/bin/sh\necho "$BAO_TOKEN $*" >>"%s/calls"\necho "%s" >&2\nexit %s\n' "${BATS_TEST_TMPDIR}" "$1" "$2" >"${BATS_TEST_TMPDIR}/bin/bao"
  chmod +x "${BATS_TEST_TMPDIR}/bin/bao"
  run env PATH="${BATS_TEST_TMPDIR}/bin:/usr/bin:/bin" sh -c "$(yq '.spec.jobTemplate.spec.template.spec.containers[0].args[0]' "${J}")"
}

@test "the audit probe passes only when OpenBao refuses its made-up token" {
  probe_script "* permission denied" 2
  [ "${status}" -eq 0 ]
  grep -qx 'not-a-token read sys/mounts' "${BATS_TEST_TMPDIR}/calls"
  probe_script "Code: 500. internal error" 2
  [ "${status}" -eq 1 ]
  probe_script "" 124
  [ "${status}" -eq 1 ]
  probe_script "it answered" 0
  [ "${status}" -eq 1 ]
}

@test "the audit probe runs every 5 minutes without any login, restricted, and reaches OpenBao like the config job" {
  [ "$(yq '.kind + " " + .metadata.name + " " + .spec.schedule' "${J}")" = "CronJob openbao-audit-probe */5 * * * *" ]
  s="$(yq -o=json '.spec.jobTemplate.spec.template' "${J}")"
  [ "$(jq -r '.metadata.labels["app.kubernetes.io/name"]' <<<"${s}")" = bao-config ]
  [ "$(jq -r '.spec.automountServiceAccountToken' <<<"${s}")" = false ]
  [ "$(jq -r '[.spec.volumes[] | select(.projected)] | length' <<<"${s}")" = 0 ]
  [ "$(jq -r '.spec.securityContext.runAsNonRoot' <<<"${s}")" = true ]
  [ "$(jq -r '.spec.containers[0].securityContext.readOnlyRootFilesystem' <<<"${s}")" = true ]
  [[ "$(jq -r '.spec.containers[0].image' <<<"${s}")" =~ openbao:2\.7\.4@sha256:[0-9a-f]{64}$ ]]
}

@test "Loki has a ruler that reads the rules' ConfigMap and sends to Alertmanager, and starts without it" {
  [ "$(yq '.loki.rulerConfig.alertmanager_url' "${L}")" = http://alertmanager-operated.monitoring.svc:9093 ]
  [ "$(yq '.loki.rulerConfig.storage.local.directory' "${L}")" = /etc/loki/rules ]
  [ "$(yq '.singleBinary.extraVolumes[0].configMap | .name + " " + (.optional | tostring)' "${L}")" = "openbao-log-rules true" ]
  [ "$(yq '.singleBinary.extraVolumeMounts[0].mountPath' "${L}")" = /etc/loki/rules/fake ]
  [ "$(yq '.kind + " " + .metadata.name + " " + .metadata.namespace' "${R}")" = "ConfigMap openbao-log-rules monitoring" ]
}

# log_rules: the rule file inside the ConfigMap.
log_rules() { yq '.data["openbao.yaml"]' "${R}"; }
expr_of() { A="$1" yq '.groups[].rules[] | select(.alert == strenv(A)) | .expr' <(log_rules); }

# hits ALERT: the names of the fixture lines that pass the rule's line filters (|=, != and |~, in turn).
hits() {
  local expr op arg name line
  expr="$(expr_of "$1")"
  [ -n "${expr}" ] || return 1
  while IFS=$'\t' read -r name line; do
    [[ "${name}" != \#* ]] || continue
    while IFS= read -r op; do
      arg="${op#??}" arg="${arg# \`}" arg="${arg%\`}"
      case "${op}" in
      '|='*) grep -qF -- "${arg}" <<<"${line}" || continue 2 ;;
      '!='*) ! grep -qF -- "${arg}" <<<"${line}" || continue 2 ;;
      '|~'*) grep -qP -- "${arg}" <<<"${line}" || continue 2 ;;
      esac
    done < <(grep -oE '(\|[=~]|!=) `[^`]*`' <<<"${expr}")
    printf '%s ' "${name}"
  done <"${F}"
}

@test "every log rule reads OpenBao's own container only, has a severity and names its runbook" {
  local alert expr
  for alert in OpenBaoUnsealFailed OpenBaoAdminLogin OpenBaoRootTokenUsed OpenBaoAuditLogMissing; do
    expr="$(expr_of "${alert}")"
    [[ "${expr}" == *'{k8s_namespace_name="openbao", k8s_container_name="openbao"}'* ]]
    A="${alert}" yq -e '.groups[].rules[] | select(.alert == strenv(A)) | .labels.severity' <(log_rules) >/dev/null
    [[ "$(A="${alert}" yq '.groups[].rules[] | select(.alert == strenv(A)) | .annotations.description' <(log_rules))" == *"docs/operations/openbao.md, 'Alert: ${alert}'"* ]]
  done
  [ "$(yq '[.groups[].rules[]] | length' <(log_rules))" = 4 ]
}

@test "a failed unseal matches the server's warning, not the attempt, a new replica's wait and no audit line" {
  [ "$(hits OpenBaoUnsealFailed)" = "unseal-failed " ]
}

@test "an administrator's login matches the granted login only, not the request, another role, a refusal or a forged path" {
  [ "$(hits OpenBaoAdminLogin)" = "admin-login " ]
}

@test "a root token's use matches it only, not the administrator, generate-root or a path that spells root" {
  [ "$(hits OpenBaoRootTokenUsed)" = "root-use " ]
}

@test "the missing audit log is told from the responses of the audit device, over 15 minutes" {
  [[ "$(expr_of OpenBaoAuditLogMissing)" == absent_over_time*'[15m]'* ]]
  # longer than the probe's 5 minutes and an unseal: after days off, Loki holds no line yet at its first evaluation
  [ "$(yq '.groups[].rules[] | select(.alert == "OpenBaoAuditLogMissing") | .for' <(log_rules))" = 15m ]
  [ "$(hits OpenBaoAuditLogMissing)" = "admin-login root-use miss-config-login miss-login-denied miss-admin-request miss-generate-root " ]
}
