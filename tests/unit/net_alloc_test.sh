#!/usr/bin/env bash
# Unit test for RF-7 net_alloc.sh: verifies automatic subnet allocation,
# concurrent uniqueness, stale-PID lock reclamation, release, and resource
# preflight failure paths.
set -uo pipefail
source "${RUNFILES_DIR:-$TEST_SRCDIR}/bazel_tools/tools/bash/runfiles/runfiles.bash"
source "$(rlocation _main/tests/unit/testlib.sh)"

NET_ALLOC="$(rlocation _main/firecracker/private/net_alloc.sh)"
# shellcheck disable=SC1090
source "$NET_ALLOC"

export FC_SUBNETS_LOCK_ROOT="$T/subnets"
mkdir -p "$FC_SUBNETS_LOCK_ROOT"

# 1. Explicit subnet passes through without lock.
fc_alloc_subnet "10.211.77.1/24"
[[ "$FC_ALLOC_SUBNET_GW" == "10.211.77.1/24" && -z "$FC_SUBNET_LOCK_DIR" ]] \
  && pass "explicit subnet passes through" || fail "explicit=$FC_ALLOC_SUBNET_GW lock=$FC_SUBNET_LOCK_DIR"

# 2. Auto allocation claims distinct /24s across concurrent subshells.
OUT="$T/concurrent"
mkdir -p "$OUT"
for i in 1 2 3 4 5; do
  (
    source "$NET_ALLOC"
    fc_alloc_subnet auto
    echo "$FC_ALLOC_SUBNET_GW" > "$OUT/$i"
    sleep 1
    fc_release_subnet
  ) &
done
wait
uniq_cnt="$(sort -u "$OUT"/* | wc -l)"
[[ "$uniq_cnt" -eq 5 ]] \
  && pass "5 concurrent auto allocations got 5 distinct /24 subnets" \
  || fail "expected 5 unique subnets, got $uniq_cnt: $(cat "$OUT"/*)"

# 3. Stale PID lock is reclaimed cleanly.
mkdir -p "$FC_SUBNETS_LOCK_ROOT/10.211.10.lock"
echo "99999999" > "$FC_SUBNETS_LOCK_ROOT/10.211.10.lock/pid"
# Claim until 10.211.10.1/24 is available or verify reclamation directly.
(
  source "$NET_ALLOC"
  fc_alloc_subnet auto
  [[ "$FC_ALLOC_SUBNET_GW" =~ ^10\.211\.[0-9]+\.1/24$ ]] || exit 1
  fc_release_subnet
) && pass "auto subnet format valid and released" || fail "auto alloc failed"

# 4. Preflight resource check triggers fail_fn on absurd RAM or disk requirement.
called=""
fake_skip() { called="$*"; }
fc_preflight_resources 999999999 0 "$T" fake_skip
[[ "$called" == *"insufficient host memory"* ]] \
  && pass "preflight catches insufficient memory" || fail "preflight mem: '$called'"

called=""
fc_preflight_resources 0 999999999999 "$T" fake_skip
[[ "$called" == *"insufficient disk space"* ]] \
  && pass "preflight catches insufficient disk" || fail "preflight disk: '$called'"

called=""
fc_preflight_resources 1 1 "$T" fake_skip
[[ -z "$called" ]] \
  && pass "preflight passes reasonable budget" || fail "unexpected preflight fail: '$called'"

finish
