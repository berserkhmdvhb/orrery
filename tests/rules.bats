#!/usr/bin/env bats

# scripts/check-rules.sh: promtool check rules over every PrometheusRule in a directory (the operator's admission
# webhook is off, so a broken rule would otherwise only show in the operator's log).

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export PATH="$ROOT/.tools/bin:$PATH"
  D="$BATS_TEST_TMPDIR/monitors"
  mkdir "$D"
}

rule() { # file expr
  cat > "$D/$1" <<EOS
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
  run "$ROOT/scripts/check-rules.sh" "$D"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ok.yaml"* ]]
}

@test "check-rules fails on a rule promtool rejects, naming the file" {
  rule bad.yaml 'up =='
  run "$ROOT/scripts/check-rules.sh" "$D"
  [ "$status" -ne 0 ]
  [[ "$output" == *"bad.yaml"* ]]
}

@test "check-rules ignores files that are not PrometheusRules, and fails on none at all" {
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: x\n' > "$D/cm.yaml"
  run "$ROOT/scripts/check-rules.sh" "$D"
  [ "$status" -ne 0 ]
  [[ "$output" == *"no PrometheusRule"* ]]
}

@test "check-rules passes over the repository's own monitors" {
  run "$ROOT/scripts/check-rules.sh" "$ROOT/gitops/monitors"
  [ "$status" -eq 0 ]
}
