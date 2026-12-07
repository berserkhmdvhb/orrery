setup() {
  export PATH="$BATS_TEST_DIRNAME/stubs:$PATH"
  export ORRERY_VIRSH="$BATS_TEST_DIRNAME/stubs/virsh"
  export ORRERY_MEMINFO="$BATS_TEST_TMPDIR/meminfo"
  PRE="$BATS_TEST_DIRNAME/../scripts/preflight.sh"
  : > "$BATS_TEST_TMPDIR/calls"
  meminfo 30
}

meminfo() { printf 'MemTotal: 65000000 kB\nMemAvailable: %d kB\n' $(($1 * 1048576)) > "$ORRERY_MEMINFO"; }

@test "passes with 30 GiB available and no route in 10.231.0.0/24" {
  STUB_ROUTES='default via 192.168.1.1 dev wlan0\n192.168.1.0/24 dev wlan0' run "$PRE"
  [ "$status" -eq 0 ]
}

@test "fails with 20 GiB available, naming MemAvailable and 22 GiB" {
  meminfo 20
  run "$PRE"
  [ "$status" -eq 1 ]
  [[ "$output" == *MemAvailable* ]]
  [[ "$output" == *"22 GiB"* ]]
}

@test "ORRERY_MIN_FREE_GIB=16 lets 20 GiB pass" {
  meminfo 20
  ORRERY_MIN_FREE_GIB=16 run "$PRE"
  [ "$status" -eq 0 ]
}

@test "fails when 10.231.0.0/24 is routed via tun0, naming tun0" {
  STUB_ROUTES='10.231.0.0/24 dev tun0 scope link' run "$PRE"
  [ "$status" -eq 1 ]
  [[ "$output" == *tun0* ]]
}

@test "passes when 10.231.0.0/24 is routed via orrery-br0" {
  STUB_ROUTES='10.231.0.0/24 dev orrery-br0 proto kernel scope link src 10.231.0.1' run "$PRE"
  [ "$status" -eq 0 ]
}

@test "fails when virt.sh list fails, naming libvirt access" {
  STUB_VIRSH_FAIL=1 run "$PRE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"libvirt access"* ]]
}

@test "passes with broad routes less specific than /24 (0.0.0.0/1, 10.0.0.0/8 via tun0)" {
  STUB_ROUTES='0.0.0.0/1 via 10.8.0.1 dev tun0\n10.0.0.0/8 dev tun0' run "$PRE"
  [ "$status" -eq 0 ]
}

@test "fails with 10.231.0.128/25 via tun0, naming tun0" {
  STUB_ROUTES='10.231.0.128/25 dev tun0' run "$PRE"
  [ "$status" -eq 1 ]
  [[ "$output" == *tun0* ]]
}

@test "fails with a blackhole route for 10.231.0.0/24" {
  STUB_ROUTES='blackhole 10.231.0.0/24' run "$PRE"
  [ "$status" -eq 1 ]
}

@test "fails naming the route check when ip fails" {
  STUB_IP_FAIL=1 run "$PRE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"route check"* ]]
}

@test "ORRERY_MIN_FREE_GIB=16.5 fails, naming the variable" {
  ORRERY_MIN_FREE_GIB=16.5 run "$PRE"
  [ "$status" -eq 1 ]
  [[ "$output" == *ORRERY_MIN_FREE_GIB* ]]
}

@test "fails naming the route check when python3 fails" {
  mkdir "$BATS_TEST_TMPDIR/pyfail"
  printf '#!/bin/bash\nexit 1\n' > "$BATS_TEST_TMPDIR/pyfail/python3"
  chmod +x "$BATS_TEST_TMPDIR/pyfail/python3"
  PATH="$BATS_TEST_TMPDIR/pyfail:$PATH" STUB_ROUTES='192.168.1.0/24 dev wlan0' run "$PRE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"route check"* ]]
}
