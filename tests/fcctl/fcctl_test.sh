#!/usr/bin/env bash
# End-to-end RF-3 / RF-8 test for @rules_firecracker//firecracker:fcctl.
# Boots 3 microVMs on a host bridge with FC_API=1 and FC_DRIVES_DIR, then
# verifies:
#   1. pause / resume
#   2. drive rate patch (live throttle observed inside guest)
#   3. drive swap blank <size> (guest O_DIRECT read immediately observes blank disk)
#   4. kill + restart with persistent drives (data written before kill survives)
#   5. net down / up and netem latency injection
#   6. pairwise asymmetric partition (--pair 1 2: 1<->2 drops, 1<->3 and 2<->3 stay up)
#      and group partition + heal
#   7. structured FCCTL <action> <target> ok log lines in fcctl.log
set -uo pipefail
export PATH="/usr/local/sbin:/usr/sbin:/sbin:${PATH:-/usr/bin:/bin}"

skip() {
  if [[ "${FC_NO_SKIP:-}" == 1 ]]; then echo "fcctl-test: $* — FAIL (FC_NO_SKIP=1)" >&2; exit 1; fi
  echo "fcctl-test: $* — SKIP" >&2; exit 0
}

if [[ -z "${RUNFILES_DIR:-}" ]]; then
  if [[ -d "${BASH_SOURCE[0]}.runfiles" ]]; then RUNFILES_DIR="${BASH_SOURCE[0]}.runfiles"; fi
fi
if [[ -z "${RUNFILES_DIR:-}" && -n "${TEST_SRCDIR:-}" ]]; then RUNFILES_DIR="$TEST_SRCDIR"; fi
export RUNFILES_DIR
# shellcheck disable=SC1091
source "$RUNFILES_DIR/bazel_tools/tools/bash/runfiles/runfiles.bash" \
  || { echo "fcctl-test: cannot source runfiles.bash" >&2; exit 1; }

if [[ ! -w /dev/kvm ]]; then skip "/dev/kvm absent or not writable"; fi
if ! sudo -n true 2>/dev/null; then skip "passwordless sudo unavailable"; fi

RUNNER="$(rlocation _main/tests/fcctl/fcctl_vm)"
FCCTL="$(rlocation _main/firecracker/fcctl)"
NET_ALLOC="$(rlocation _main/firecracker/private/net_alloc.sh)"
[[ -x "$RUNNER" ]]    || { echo "fcctl-test: runner not found" >&2; exit 1; }
[[ -x "$FCCTL" ]]     || { echo "fcctl-test: fcctl not found" >&2; exit 1; }
[[ -f "$NET_ALLOC" ]] || { echo "fcctl-test: net_alloc.sh not found" >&2; exit 1; }
# shellcheck disable=SC1090
source "$NET_ALLOC"

WORK="$(mktemp -d -t fc-fcctl-test.XXXXXX)"
CTL_DIR="$WORK/ctl"
mkdir -p "$CTL_DIR"
export FC_CTL_DIR="$CTL_DIR"

# Allocate an isolated /24 subnet via RF-7 auto-subnet lock under /tmp/fc-subnets/.
fc_alloc_subnet auto || { rm -rf "$WORK"; exit 1; }
BRIDGE="fcctlt$$"
GW="$FC_ALLOC_SUBNET_GW"
GW_IP="${GW%/*}"
SUBNET="${GW_IP%.*}"
OCT3="${SUBNET##*.}"
OCT3_HEX="$(printf '%02X' "$OCT3")"
TAPS=()
PIDS=()
printf '%s\n' "$BRIDGE" > "$CTL_DIR/bridge"

FWD_RULE=(FORWARD -i "$BRIDGE" -o "$BRIDGE" -j ACCEPT)

cleanup() {
  # Kill any surviving VMs tracked in CTL_DIR (including restarted ones!).
  for pf in "$CTL_DIR"/*/pid; do
    [[ -f "$pf" ]] || continue
    local p
    p="$(cat "$pf" 2>/dev/null || true)"
    [[ -n "$p" ]] && kill -9 "$p" 2>/dev/null || true
  done
  for p in "${PIDS[@]:-}"; do
    kill -9 "$p" 2>/dev/null || true
  done
  "$FCCTL" partition heal >/dev/null 2>&1 || true
  for t in "${TAPS[@]:-}"; do
    sudo -n ip link del "$t" 2>/dev/null || true
  done
  sudo -n ip link del "$BRIDGE" 2>/dev/null || true
  if command -v iptables >/dev/null; then
    sudo -n iptables -w -D "${FWD_RULE[@]}" 2>/dev/null || true
  fi
  fc_release_subnet
  rm -rf "$WORK"
}
trap cleanup EXIT

fail() {
  echo "fcctl-test: FAIL — $*" >&2
  echo "=== fcctl.log ===" >&2
  cat "$CTL_DIR/fcctl.log" 2>/dev/null >&2 || true
  for f in "$WORK"/vm*.log; do
    echo "=== $(basename "$f") (tail) ===" >&2
    tail -n 30 "$f" 2>/dev/null >&2 || true
  done
  exit 1
}

# Create bridge + 3 TAPs.
sudo -n ip link del "$BRIDGE" 2>/dev/null || true
sudo -n ip link add "$BRIDGE" type bridge || fail "bridge add failed"
sudo -n ip addr add "$GW" dev "$BRIDGE"
sudo -n ip link set "$BRIDGE" up
if command -v iptables >/dev/null; then
  sudo -n iptables -w -I "${FWD_RULE[@]}" 2>/dev/null || true
fi

for idx in 1 2 3; do
  tap="fct$$_${idx}"
  TAPS+=("$tap")
  sudo -n ip link del "$tap" 2>/dev/null || true
  sudo -n ip tuntap add dev "$tap" mode tap user "$(id -un)"
  sudo -n ip link set "$tap" master "$BRIDGE"
  sudo -n ip link set "$tap" up

  ip="${SUBNET}.1${idx}"
  mac="06:00:AC:10:${OCT3_HEX}:1${idx}"
  ddir="$WORK/drives-${idx}"
  mkdir -p "$ddir"

  FC_API=1 \
  FC_CTL_DIR="$CTL_DIR" \
  FC_NODE_IDX="$idx" \
  FC_DRIVES_DIR="$ddir" \
  FC_TAP="$tap" \
  FC_BRIDGE="$BRIDGE" \
  FC_NODE_IP="$ip" \
  FC_GUEST_MAC="$mac" \
  FC_LOG_FILE="$WORK/vm${idx}.log" \
  FC_CMDLINE_EXTRA="ip=${ip}::${GW_IP}:255.255.255.0::eth0:off" \
  FC_TIMEOUT=180 \
    "$RUNNER" >"$WORK/vm${idx}.log" 2>&1 &
  PIDS+=("$!")
done

wait_http() {
  local ip="$1" deadline=$((SECONDS + 30))
  while [[ $SECONDS -lt $deadline ]]; do
    if curl -sf --max-time 1 "http://${ip}:9000/ping" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.2
  done
  return 1
}

for idx in 1 2 3; do
  wait_http "${SUBNET}.1${idx}" || fail "node ${idx} did not become HTTP-ready"
done
echo "fcctl-test: all 3 nodes ready" >&2

# --- 1. pause & resume ---
"$FCCTL" pause 1 || fail "pause 1 failed"
if curl -sf --max-time 1 "http://${SUBNET}.11:9000/ping" >/dev/null 2>&1; then
  fail "node 1 responded while paused"
fi
"$FCCTL" resume 1 || fail "resume 1 failed"
wait_http "${SUBNET}.11" || fail "node 1 did not respond after resume"
echo "fcctl-test: PASS pause/resume" >&2

# --- 2. drive rate patch ---
# Drain bucket with a quick warmup write, then patch rate to 4 MiB/s and measure.
"$FCCTL" drive 1 data0 rate bw=4 || fail "drive rate patch failed"
# Warm up once to drain initial 4 MiB bucket, then measure 8 MiB steady-state.
curl -sf --max-time 15 "http://${SUBNET}.11:9000/drive/bench?serial=data0&mb=6" >/dev/null || fail "bench warmup failed"
rate_mbps="$(curl -sf --max-time 20 "http://${SUBNET}.11:9000/drive/bench?serial=data0&mb=8")" || fail "bench failed"
echo "fcctl-test: node 1 data0 rate after patch bw=4 -> ${rate_mbps} MiB/s" >&2
python3 -c "r=float('$rate_mbps'); assert 2.5 <= r <= 6.0, f'rate {r} out of [2.5, 6.0]'" \
  || fail "patched drive rate ${rate_mbps} MiB/s out of expected range [2.5, 6.0]"
# Clear rate limit back to unlimited.
"$FCCTL" drive 1 data0 rate bw=0 iops=0 || fail "drive rate clear failed"
echo "fcctl-test: PASS drive rate patch" >&2

# --- 3. persistent drive across kill + restart ---
curl -sf "http://${SUBNET}.11:9000/drive/write?serial=data0&val=BEFORE_KILL_TOKEN" >/dev/null \
  || fail "write before kill failed"
got="$(curl -sf "http://${SUBNET}.11:9000/drive/read?serial=data0")"
[[ "$got" == "BEFORE_KILL_TOKEN" ]] || fail "readback mismatch: '$got'"

"$FCCTL" kill 1 || fail "kill 1 failed"
if curl -sf --max-time 1 "http://${SUBNET}.11:9000/ping" >/dev/null 2>&1; then
  fail "node 1 still responded after kill"
fi
"$FCCTL" restart 1 || fail "restart 1 failed"
wait_http "${SUBNET}.11" || fail "node 1 did not recover after restart"
got_after="$(curl -sf "http://${SUBNET}.11:9000/drive/read?serial=data0")"
[[ "$got_after" == "BEFORE_KILL_TOKEN" ]] || fail "data lost across kill+restart: '$got_after'"
echo "fcctl-test: PASS kill/restart with persistent drives" >&2

# --- 4. drive swap blank <size> ---
# Note: guest uses O_DIRECT read so it bypasses guest page cache and immediately
# observes the newly swapped blank backing file.
"$FCCTL" drive 1 data0 swap blank 32 || fail "drive swap blank failed"
got_swapped="$(curl -sf "http://${SUBNET}.11:9000/drive/read?serial=data0")"
[[ -z "$got_swapped" ]] || fail "expected blank drive after swap, got '$got_swapped'"
echo "fcctl-test: PASS drive swap blank" >&2

# --- 5. net down / up and netem ---
"$FCCTL" net 2 down || fail "net 2 down failed"
if curl -sf --max-time 2 "http://${SUBNET}.11:9000/probe?peer=${SUBNET}.12" >/dev/null 2>&1; then
  fail "1->2 succeeded while node 2 TAP was down"
fi
"$FCCTL" net 2 up || fail "net 2 up failed"
sleep 0.5
curl -sf --max-time 3 "http://${SUBNET}.11:9000/probe?peer=${SUBNET}.12" | grep -q "^OK " \
  || fail "1->2 failed after net 2 up"

"$FCCTL" net 2 netem "delay 120ms" || fail "netem failed"
probe_netem="$(curl -sf --max-time 3 "http://${SUBNET}.11:9000/probe?peer=${SUBNET}.12")" || fail "probe under netem failed"
echo "fcctl-test: probe under netem 120ms -> ${probe_netem}" >&2
rtt_ms="$(sed -n 's/.*rtt_ms=\([0-9]*\).*/\1/p' <<<"$probe_netem")"
[[ -n "$rtt_ms" && "$rtt_ms" -ge 100 ]] || fail "netem delay not observed (rtt_ms=$rtt_ms)"
"$FCCTL" net 2 clear || fail "net clear failed"
echo "fcctl-test: PASS net down/up & netem" >&2

# --- 6. pairwise asymmetric partition (--pair 1 2) & heal ---
"$FCCTL" partition --pair 1 2 || fail "pairwise partition failed"
if curl -sf --max-time 3 "http://${SUBNET}.11:9000/probe?peer=${SUBNET}.12" >/dev/null 2>&1; then
  fail "1->2 succeeded despite pairwise partition"
fi
# 1<->3 and 2<->3 MUST remain reachable!
curl -sf --max-time 3 "http://${SUBNET}.11:9000/probe?peer=${SUBNET}.13" | grep -q "^OK " \
  || fail "1->3 broken by pairwise partition 1-2"
curl -sf --max-time 3 "http://${SUBNET}.12:9000/probe?peer=${SUBNET}.13" | grep -q "^OK " \
  || fail "2->3 broken by pairwise partition 1-2"

"$FCCTL" partition heal || fail "partition heal failed"
curl -sf --max-time 3 "http://${SUBNET}.11:9000/probe?peer=${SUBNET}.12" | grep -q "^OK " \
  || fail "1->2 did not recover after partition heal"

# Group partition: isolate node 3 from {1, 2}.
"$FCCTL" partition 3 || fail "group partition failed"
if curl -sf --max-time 3 "http://${SUBNET}.11:9000/probe?peer=${SUBNET}.13" >/dev/null 2>&1; then
  fail "1->3 succeeded despite group partition isolating 3"
fi
curl -sf --max-time 3 "http://${SUBNET}.11:9000/probe?peer=${SUBNET}.12" | grep -q "^OK " \
  || fail "1->2 broken when isolating 3"
"$FCCTL" partition heal || fail "group partition heal failed"
curl -sf --max-time 3 "http://${SUBNET}.11:9000/probe?peer=${SUBNET}.13" | grep -q "^OK " \
  || fail "1->3 did not recover after group partition heal"
echo "fcctl-test: PASS pairwise + group partition & heal" >&2

# --- 7. verify fcctl.log recorded every action ---
for pat in \
  "FCCTL pause 1 ok" \
  "FCCTL resume 1 ok" \
  "FCCTL drive-rate 1:data0 ok" \
  "FCCTL kill 1 ok" \
  "FCCTL restart 1 ok" \
  "FCCTL drive-swap 1:data0 ok" \
  "FCCTL net-down 2 ok" \
  "FCCTL net-up 2 ok" \
  "FCCTL net-netem 2 ok" \
  "FCCTL partition 1-2 ok" \
  "FCCTL partition-heal all ok"; do
  grep -qF "$pat" "$CTL_DIR/fcctl.log" || fail "missing log entry: $pat"
done

echo "fcctl-test: ALL CHECKS PASSED" >&2
