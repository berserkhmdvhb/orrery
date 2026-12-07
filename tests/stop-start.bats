setup() {
  export PATH="$BATS_TEST_DIRNAME/stubs:$PATH"
  export ORRERY_VIRSH="$BATS_TEST_DIRNAME/stubs/virsh"
  export ORRERY_STOP_TIMEOUT=1 ORRERY_STOP_POLL=0.2
  STOP="$BATS_TEST_DIRNAME/../scripts/stop.sh"
  START="$BATS_TEST_DIRNAME/../scripts/start.sh"
  mkdir -p "$BATS_TEST_TMPDIR/state"
  printf '#!/bin/bash\necho preflight >> "$BATS_TEST_TMPDIR/calls"\nexit "${STUB_PREFLIGHT_RC:-0}"\n' > "$BATS_TEST_TMPDIR/preflight"
  chmod +x "$BATS_TEST_TMPDIR/preflight"
  export ORRERY_PREFLIGHT="$BATS_TEST_TMPDIR/preflight"
  : > "$BATS_TEST_TMPDIR/calls"
}

nodes_are() { for n in orrery-cp1 orrery-w1 orrery-w2; do echo "$1" > "$BATS_TEST_TMPDIR/state/$n"; done; }
calls() { cat "$BATS_TEST_TMPDIR/calls"; }

@test "stop: graceful shutdown works, destroy is never called" {
  nodes_are running
  STUB_SHUTDOWN_WORKS=1 run "$STOP"
  [ "$status" -eq 0 ]
  [[ "$(calls)" == *"shutdown orrery-cp1"* ]]
  [[ "$(calls)" != *destroy* ]]
}

@test "stop: ignored shutdown is followed by a warning and destroy of each node" {
  nodes_are running
  run "$STOP"
  [ "$status" -eq 0 ]
  [[ "$output" == *"did not shut down in 1s; forcing power off"* ]]
  [ "$(calls | grep -c destroy)" -eq 3 ]
}

@test "stop: every node already off means no shutdown and no destroy" {
  nodes_are "shut off"
  run "$STOP"
  [ "$status" -eq 0 ]
  [[ "$output" == *"already off"* ]]
  [[ "$(calls)" != *shutdown* ]]
  [[ "$(calls)" != *destroy* ]]
}

@test "stop: a non-integer timeout exits 1 naming the variable" {
  ORRERY_STOP_TIMEOUT=abc run "$STOP"
  [ "$status" -eq 1 ]
  [[ "$output" == *ORRERY_STOP_TIMEOUT* ]]
}

@test "start: all running means no preflight and no start" {
  nodes_are running
  run "$START"
  [ "$status" -eq 0 ]
  [[ "$(calls)" != *preflight* ]]
  [[ "$(calls)" != *" start "* ]]
}

@test "start: one node off runs the preflight and starts only that node" {
  nodes_are running
  echo "shut off" > "$BATS_TEST_TMPDIR/state/orrery-w1"
  run "$START"
  [ "$status" -eq 0 ]
  [[ "$(calls)" == *preflight* ]]
  [ "$(calls | grep -c ' start ')" -eq 1 ]
  [[ "$(calls)" == *"start orrery-w1"* ]]
}

@test "start: a failing preflight stops the start with its exit code" {
  nodes_are "shut off"
  STUB_PREFLIGHT_RC=1 run "$START"
  [ "$status" -eq 1 ]
  [[ "$(calls)" != *" start "* ]]
}
