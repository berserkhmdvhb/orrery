#!/usr/bin/env bats

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
}

@test "pins agree with image/talos-version and image/kubernetes-version" {
  run "$ROOT/scripts/check-versions.sh"
  [ "$status" -eq 0 ]
}

@test "a talosctl pin other than image/talos-version fails, naming talosctl" {
  sed 's/^\(talosctl\t\)v1\.14\.7/\1v1.14.6/' "$ROOT/tools/pins.tsv" > "$BATS_TEST_TMPDIR/pins.tsv"
  grep -q $'^talosctl\tv1.14.6\t' "$BATS_TEST_TMPDIR/pins.tsv"
  run "$ROOT/scripts/check-versions.sh" "$BATS_TEST_TMPDIR/pins.tsv"
  [ "$status" -eq 1 ]
  [[ "$output" == *talosctl* ]]
}

@test "a kubectl pin other than image/kubernetes-version fails, naming kubectl" {
  sed 's/^\(kubectl\t\)v1\.[0-9]*\.[0-9]*/\1v1.36.0/' "$ROOT/tools/pins.tsv" > "$BATS_TEST_TMPDIR/pins.tsv"
  printf 'v1.36.9\n' > "$BATS_TEST_TMPDIR/k8s"
  run "$ROOT/scripts/check-versions.sh" "$BATS_TEST_TMPDIR/pins.tsv" "$BATS_TEST_TMPDIR/k8s"
  [ "$status" -eq 1 ]
  [[ "$output" == *kubectl* ]]
}

@test "a Kubernetes version outside Talos's supported range fails" {
  sed 's/^\(kubectl\t\)v1\.[0-9]*\.[0-9]*/\1v1.38.0/' "$ROOT/tools/pins.tsv" > "$BATS_TEST_TMPDIR/pins.tsv"
  printf 'v1.38.0\n' > "$BATS_TEST_TMPDIR/k8s"
  run "$ROOT/scripts/check-versions.sh" "$BATS_TEST_TMPDIR/pins.tsv" "$BATS_TEST_TMPDIR/k8s"
  [ "$status" -eq 1 ]
  [[ "$output" == *"supported range"* ]]
}
