#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# Alerts to Telegram (gitops/values/monitoring.yaml): which alert goes where and how often (the pinned amtool), what a message holds
# (recorded alerts, tests/fixtures/alertmanager-alerts.json), what Alertmanager may reach, and a runbook link on every alert of this
# repository. Nothing is sent and no cluster is used.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  export PATH="${ROOT}/.tools/bin:${PATH}"
  V="${ROOT}/gitops/values/monitoring.yaml"
  C="${BATS_TEST_TMPDIR}/alertmanager.yaml"
  yq '.alertmanager.config' "${V}" >"${C}"
}

# to LABEL=VALUE...: the receiver of an alert with these labels.
to() { amtool config routes test --config.file="${C}" "$@"; }
# route SEVERITY: that route's timing, as "group_by group_wait group_interval repeat_interval".
route() { yq ".route.routes[] | select(.matchers[] == \"severity=\\\"$1\\\"\") | ((.group_by // [\"-\"]) | join(\",\")) + \" \" + .group_wait + \" \" + .group_interval + \" \" + .repeat_interval" "${C}"; }

@test "amtool accepts the configuration; critical and warning go to telegram, Watchdog, InfoInhibitor, info and no level go nowhere" {
  run amtool check-config "${C}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(to alertname=OpenBaoSealed severity=critical namespace=openbao)" = telegram ]
  [ "$(to alertname=KubePodNotReady severity=warning)" = telegram ]
  [ "$(to alertname=Watchdog severity=none)" = null ]
  [ "$(to alertname=Watchdog severity=critical)" = null ]
  [ "$(to alertname=InfoInhibitor severity=none)" = null ]
  [ "$(to alertname=OpenBaoAdminLogin severity=info)" = null ]
  [ "$(to alertname=Unlabelled)" = null ]
}

@test "critical at once, warnings as one group at most once a day, and both say when an alert ends" {
  [ "$(route critical)" = "- 10s 5m 12h" ]
  [ "$(route warning)" = "severity 30m 24h 24h" ]
  [ "$(yq '.receivers[] | select(.name == "telegram") | .telegram_configs[0].send_resolved' "${C}")" = true ]
}

@test "the token and the chat's number are read from files of the optional Secret, never written in the repository" {
  run yq '.receivers[] | select(.name == "telegram") | .telegram_configs[0] | keys | join(",")' "${C}"
  [ "${output}" = bot_token_file,chat_id_file,send_resolved,message ]
  [ "$(yq '.alertmanager.alertmanagerSpec.volumes[] | select(.secret.secretName == "alertmanager-telegram") | .secret.optional' "${V}")" = true ]
}

# render DATA: the message for these alerts, as Telegram's API gets it.
render() {
  local d="${BATS_TEST_TMPDIR}/tmpl"
  mkdir -p "${d}"
  yq '.alertmanager.templateFiles["orrery.tmpl"]' "${V}" >"${d}/orrery.tmpl"
  # the base of the links as Argo CD gives it, from a root Application whose repository is an SSH address
  helm template apps "${ROOT}/gitops/apps" --set repoURL=git@github.com:someone/thing.git --show-only templates/monitoring.yaml |
    yq '.spec.sources[0].helm.valuesObject.alertmanager.templateFiles["runbooks.tmpl"]' >"${d}/runbooks.tmpl"
  amtool template render --template.glob="${d}/*.tmpl" --template.type=html --template.data="$1" \
    --template.text="$(yq '.receivers[] | select(.name == "telegram") | .telegram_configs[0].message' "${C}")"
}

@test "a message holds the alert's name, the namespace and the runbook's link, no address and no error text" {
  run render "${ROOT}/tests/fixtures/alertmanager-alerts.json"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  local want='FIRING OpenBaoSealed in openbao
https://github.com/someone/thing/blob/main/docs/operations/openbao.md#alert-openbaosealed
FIRING HandMade
ENDED KubeNodeNotReady
https://runbooks.prometheus-operator.dev/runbooks/kubernetes/kubenodenotready'
  [ "${output}" = "${want}" ] || { echo "${output}"; false; }
}

@test "with 60 firing and 60 ended alerts the message still names some, says how many there are, and fits Telegram's 4096 characters" {
  local data="${BATS_TEST_TMPDIR}/many.json"
  jq '.alerts = [("firing", "resolved") as $s | range(60) | {status: $s, labels: {alertname: "AnAlertWithQuiteALongName\(.)", namespace: "a-long-namespace-name", severity: "warning"},
    annotations: {runbook_url: "https://runbooks.prometheus-operator.dev/runbooks/kubernetes/analertwithquitealongname\(.)"},
    startsAt: "2026-01-01T00:00:00Z", endsAt: "0001-01-01T00:00:00Z", generatorURL: "", fingerprint: "\($s)\(.)"}]' \
    "${ROOT}/tests/fixtures/alertmanager-alerts.json" >"${data}"
  run render "${data}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${#output}" -lt 4096 ] || { echo "${#output} characters"; false; }
  [ "$(grep -c '^FIRING AnAlert' <<<"${output}")" -eq 12 ]
  [ "$(grep -c '^ENDED AnAlert' <<<"${output}")" -eq 6 ]
  grep -qx 'FIRING, more: 60 in all' <<<"${output}"
  grep -qx 'ENDED, more: 60 in all' <<<"${output}"
}

@test "Alertmanager may reach DNS and Telegram's API only, and the policy selects nothing else and no ingress" {
  local p
  p="$(yq '.extraManifests[] | select(.kind == "CiliumNetworkPolicy")' "${V}")"
  [ "$(yq -o=json -I=0 '.spec.endpointSelector' <<<"${p}")" = '{"matchLabels":{"app.kubernetes.io/name":"alertmanager"}}' ]
  [ "$(yq '.spec | keys | join(",")' <<<"${p}")" = endpointSelector,egress ]
  [ "$(yq '[.spec.egress[] | .toPorts[].ports[].port] | join(",")' <<<"${p}")" = 53,443 ]
  [ "$(yq '[.spec.egress[].toFQDNs // [] | .[].matchName] | join(",")' <<<"${p}")" = api.telegram.org ]
  [ "$(yq '[.spec.egress[] | keys | .[]] | join(",")' <<<"${p}")" = toEndpoints,toPorts,toFQDNs,toPorts ]
}

# alerts DIR: one "name<TAB>runbook_url" per alert of the PrometheusRules and of Loki's rule ConfigMaps in DIR.
alerts() {
  local f
  for f in "$1"/*-rules.yaml; do
    yq 'select(.kind == "PrometheusRule") | .spec.groups[].rules[] | select(.alert) | .alert + "	" + (.annotations.runbook_url // "")' "${f}"
    yq 'select(.kind == "ConfigMap") | .data[] | from_yaml | .groups[].rules[] | select(.alert) | .alert + "	" + (.annotations.runbook_url // "")' "${f}"
  done | grep -v '^---$'
}

@test "every alert of the repository links to a runbook that exists, and the check turns red when one loses its link" {
  local list
  list="$(alerts "${ROOT}/gitops/monitors")"
  [ "$(wc -l <<<"${list}")" -ge 24 ]
  run python3 -I "${ROOT}/tests/docs_check.py" "${ROOT}" alert-runbooks <<<"${list}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  local d="${BATS_TEST_TMPDIR}/monitors"
  cp -r "${ROOT}/gitops/monitors" "${d}"
  sed -i '/runbook_url: .*#alert-openbaonoleader$/d' "${d}/openbao-rules.yaml"
  sed -i 's/#alert-openbaorootTokenused$/#no-such/I' "${d}/openbao-log-rules.yaml"
  run python3 -I "${ROOT}/tests/docs_check.py" "${ROOT}" alert-runbooks <<<"$(alerts "${d}")"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"OpenBaoNoLeader: no runbook_url"* ]]
  [[ "${output}" == *"OpenBaoRootTokenUsed: broken runbook_url"*"#no-such"* ]]
}

@test "the chart's memory alert is off, and ours takes its place" {
  [ "$(yq '.defaultRules.disabled.KubeMemoryOvercommit' "${V}")" = true ]
  [ "$(yq '.spec.groups[].rules[] | select(.alert) | .alert' "${ROOT}/gitops/monitors/capacity-rules.yaml")" = MemoryDoesNotFitWithOneNodeDown ]
}
