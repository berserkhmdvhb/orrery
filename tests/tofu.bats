setup() {
  export PATH="$BATS_TEST_DIRNAME/stubs:$PATH"
  export HOME="$BATS_TEST_TMPDIR/home"
  mkdir -p "$HOME/.config/orrery"
  TOFU="$BATS_TEST_DIRNAME/../scripts/tofu.sh"
  : > "$BATS_TEST_TMPDIR/calls"
}

fixture() { printf 'fixture-pass\n' > "$HOME/.config/orrery/state-passphrase"; chmod "${1:-600}" "$HOME/.config/orrery/state-passphrase"; }

@test "refuses with exit 1 when the passphrase file is missing" {
  run "$TOFU" machines plan
  [ "$status" -eq 1 ]
  [[ "$output" == *state-passphrase* ]]
  [ ! -s "$BATS_TEST_TMPDIR/calls" ]
}

@test "refuses when the passphrase file is not mode 600" {
  fixture 644
  run "$TOFU" machines plan
  [ "$status" -eq 1 ]
  [[ "$output" == *"mode 600"* ]]
  [ ! -s "$BATS_TEST_TMPDIR/calls" ]
}

@test "inits with the state path outside the repo, then runs the command" {
  fixture
  run "$TOFU" machines apply
  [ "$status" -eq 0 ]
  grep -q -- "init -input=false -backend-config=path=$HOME/.local/state/orrery/machines.tfstate" "$BATS_TEST_TMPDIR/calls"
  grep -q -- "machines apply" "$BATS_TEST_TMPDIR/calls"
  [ "$(stat -c %a "$HOME/.local/state/orrery")" = 700 ]
}

@test "the passphrase reaches tofu through the environment and is never printed" {
  fixture
  run "$TOFU" machines plan
  [ "$status" -eq 0 ]
  grep -q passphrase-in-env "$BATS_TEST_TMPDIR/calls"
  [[ "$output" != *fixture-pass* ]]
  ! grep -q 'tofu.*fixture-pass' "$BATS_TEST_TMPDIR/calls"
}

@test "refuses a root other than machines or talos" {
  fixture
  run "$TOFU" ../etc plan
  [ "$status" -eq 1 ]
  [[ "$output" == *"machines or talos"* ]]
  [ ! -s "$BATS_TEST_TMPDIR/calls" ]
}

@test "tofu runs with umask 077, so state and plans are created 600" {
  fixture
  run "$TOFU" machines plan
  [ "$status" -eq 0 ]
  grep -q '^umask 0077$' "$BATS_TEST_TMPDIR/calls"
}
