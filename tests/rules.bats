#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# scripts/check/rules.sh: promtool check rules over every PrometheusRule in a directory (the operator's admission
# webhook is off, so a broken rule would otherwise only show in the operator's log).

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  export PATH="${ROOT}/.tools/bin:${PATH}"
  D="${BATS_TEST_TMPDIR}/monitors"
  mkdir "${D}"
}

rule() { # file expr
  cat > "${D}/$1" <<EOS
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: t
  namespace: monitoring
spec:
  groups:
    - name: g
      rules:
        - alert: A
          expr: $2
          for: 5m
          labels:
            severity: warning
EOS
}

@test "check-rules accepts a valid rule" {
  rule ok.yaml 'up == 0'
  run "${ROOT}/scripts/check/rules.sh" "${D}" "${BATS_TEST_TMPDIR}/none"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ok.yaml"* ]]
}

@test "check-rules fails on a rule promtool rejects, naming the file" {
  rule bad.yaml 'up =='
  run "${ROOT}/scripts/check/rules.sh" "${D}" "${BATS_TEST_TMPDIR}/none"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"bad.yaml"* ]]
}

@test "check-rules ignores files that are not PrometheusRules, and fails on none at all" {
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: x\n' > "${D}/cm.yaml"
  run "${ROOT}/scripts/check/rules.sh" "${D}" "${BATS_TEST_TMPDIR}/none"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"no PrometheusRule"* ]]
}

@test "check-rules passes over the repository's own monitors" {
  run "${ROOT}/scripts/check/rules.sh" "${ROOT}/gitops/monitors"
  [ "${status}" -eq 0 ]
}

@test "check-rules runs the unit tests in tests/rules and fails when one fails" {
  rule observability-rules.yaml 'up == 0'
  mkdir "${BATS_TEST_TMPDIR}/t"
  cat > "${BATS_TEST_TMPDIR}/t/x.test.yaml" <<'EOS'
rule_files:
  - observability-rules.yaml
evaluation_interval: 1m
tests:
  - name: t
    interval: 1m
    input_series:
      - series: 'up{job="a"}'
        values: "1x30"
    alert_rule_test:
      - eval_time: 20m
        alertname: A
        exp_alerts: []
EOS
  run "${ROOT}/scripts/check/rules.sh" "${D}" "${BATS_TEST_TMPDIR}/t"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"x.test.yaml"* && "${output}" == *SUCCESS* ]]
  sed -i 's/1x30/0x30/' "${BATS_TEST_TMPDIR}/t/x.test.yaml"
  run "${ROOT}/scripts/check/rules.sh" "${D}" "${BATS_TEST_TMPDIR}/t"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"x.test.yaml"* ]]
}

@test "the repository's alerts have unit tests for LogPipelineSilent and LogExportFailing" {
  t="${ROOT}/tests/rules/observability-rules.test.yaml"
  [ "$(yq '[.tests[].alert_rule_test[].alertname] | unique | sort | join(",")' "${t}")" = "LogExportFailing,LogPipelineSilent" ]
}
