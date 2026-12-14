#!/usr/bin/env bash
# Host orchestrator template for firecracker_k3s_cluster_test (RF-4 / RF-7).
#
# Boots a multi-node k3s cluster (1..servers k3s servers + remaining agents) on
# an automatically allocated host bridge (/tmp/fc-subnets/ lock), attaches
# per-node RF-2 drives with FC_DRIVES_DIR + FC_PERSIST_ROOTFS + FC_API=1, waits
# for K3SC_CLUSTER_READY and kubeconfig extraction, then runs the host-side
# test_driver binary with:
#   KUBECONFIG, FC_CTL_DIR, FCCTL, FC_NODES_JSON, FC_NODES_JSON_FILE,
#   FC_GW_IP, FC_REPORT_PATH, TEST_UNDECLARED_OUTPUTS_DIR, and driver_env.
#
# On exit (pass or fail), collects serial logs, fcctl.log, nodes.json, cluster
# objects via kubectl, and optional collect_hook, validates report.json against
# the pass_conditions contract, and tears down every VM, nft table, TAP, bridge,
# and subnet lock.
set -uo pipefail
export PATH="/usr/local/sbin:/usr/sbin:/sbin:${PATH:-/usr/bin:/bin}"

skip() {
  if [[ "${FC_NO_SKIP:-}" == 1 ]]; then
    echo "k3s-cluster-test: $* — FAIL (FC_NO_SKIP=1)" >&2
    exit 1
  fi
  echo "k3s-cluster-test: $* — SKIP" >&2
  exit 0
}

if [[ -z "${RUNFILES_DIR:-}" ]]; then
  if [[ -d "${BASH_SOURCE[0]}.runfiles" ]]; then RUNFILES_DIR="${BASH_SOURCE[0]}.runfiles"; fi
fi
if [[ -z "${RUNFILES_DIR:-}" && -n "${TEST_SRCDIR:-}" ]]; then RUNFILES_DIR="$TEST_SRCDIR"; fi
export RUNFILES_DIR
# shellcheck disable=SC1091
source "$RUNFILES_DIR/bazel_tools/tools/bash/runfiles/runfiles.bash" \
  || { echo "k3s-cluster-test: cannot source runfiles.bash" >&2; exit 1; }

resolve_first() {
  local cand p
  for cand in $1; do
    p="$(rlocation "$cand" 2>/dev/null || true)"
    if [[ -n "$p" && -x "$p" ]]; then
      echo "$p"
      return 0
    fi
  done
  return 1
}

RUNNER="$(rlocation '@@RUNNER_RLOC@@')"
FCCTL="$(rlocation '@@FCCTL_RLOC@@')"
JQ="$(rlocation '@@JQ_RLOC@@')"
K3S_BIN="$(rlocation '@@K3S_RLOC@@')"
NET_ALLOC="$(rlocation '@@NET_ALLOC_RLOC@@')"
NODE_DRIVES_FILE="$(rlocation '@@NODE_DRIVES_RLOC@@')"
DRIVER="$(resolve_first '@@DRIVER_RLOCS@@' || true)"
COLLECT_HOOK=""
if [[ -n "@@COLLECT_HOOK_RLOCS@@" ]]; then
  COLLECT_HOOK="$(resolve_first '@@COLLECT_HOOK_RLOCS@@' || true)"
fi

[[ -x "$RUNNER" ]]           || { echo "k3s-cluster-test: runner not found: @@RUNNER_RLOC@@" >&2; exit 1; }
[[ -x "$FCCTL" ]]            || { echo "k3s-cluster-test: fcctl not found" >&2; exit 1; }
[[ -x "$JQ" ]]               || { echo "k3s-cluster-test: jq not found" >&2; exit 1; }
[[ -x "$K3S_BIN" ]]          || { echo "k3s-cluster-test: k3s binary not found" >&2; exit 1; }
[[ -f "$NET_ALLOC" ]]        || { echo "k3s-cluster-test: net_alloc.sh not found" >&2; exit 1; }
[[ -f "$NODE_DRIVES_FILE" ]] || { echo "k3s-cluster-test: node_drives.json not found" >&2; exit 1; }
[[ -x "$DRIVER" ]]           || { echo "k3s-cluster-test: test_driver not found/executable: @@DRIVER_RLOCS@@" >&2; exit 1; }

# shellcheck disable=SC1090
source "$NET_ALLOC"

NUM_NODES=@@NODES@@
NUM_SERVERS=@@SERVERS@@
MEM_MIB=@@MEM_MIB@@
TIMEOUT_SECS=@@TIMEOUT@@
DISK_BUDGET_MB=@@DISK_BUDGET_MB@@
REQUESTED_SUBNET='@@SUBNET_GW@@'

if [[ ! -w /dev/kvm ]]; then skip "/dev/kvm absent or not writable"; fi
if [[ "$(id -u)" -ne 0 ]] && ! sudo -n true 2>/dev/null; then
  skip "passwordless sudo unavailable"
fi

WORK_BASE="${TEST_TMPDIR:-/tmp}"
fc_preflight_resources "$(( NUM_NODES * MEM_MIB ))" "$DISK_BUDGET_MB" "$WORK_BASE" skip

sudo_net() {
  if [[ "$(id -u)" -eq 0 ]]; then "$@"; else sudo -n "$@"; fi
}

WORK="$(mktemp -d "${WORK_BASE%/}/fc-k3sc.XXXXXX")"
CTL_DIR="$WORK/ctl"
LOG_DIR="$WORK/logs"
BIN_DIR="$WORK/bin"
mkdir -p "$CTL_DIR" "$LOG_DIR" "$BIN_DIR"

# Expose hermetic kubectl (wrapping pinned k3s with K3S_CONFIG_FILE=/dev/null
# so it never tries to read a root-only /etc/rancher/k3s/config.yaml on the
# host) and fcctl on PATH for the host driver and artifact collection.
cat > "$BIN_DIR/kubectl" <<EOF
#!/usr/bin/env bash
exec env K3S_CONFIG_FILE=/dev/null "${K3S_BIN}" kubectl "\$@"
EOF
chmod +x "$BIN_DIR/kubectl"
ln -sf "$FCCTL" "$BIN_DIR/fcctl"
export PATH="${BIN_DIR}:${PATH}"

fc_alloc_subnet "$REQUESTED_SUBNET" || { rm -rf "$WORK"; exit 1; }
GW="$FC_ALLOC_SUBNET_GW"
GW_IP="${GW%/*}"
SUBNET_PREFIX="${GW_IP%.*}"
BRIDGE="fck3s$$"
printf '%s\n' "$BRIDGE" > "$CTL_DIR/bridge"

TAPS=()
PIDS=()
FWD_RULE=(FORWARD -i "$BRIDGE" -o "$BRIDGE" -j ACCEPT)
KUBECONFIG_PATH="$WORK/kubeconfig"
REPORT_PATH="$WORK/report.json"

collect_artifacts() {
  local out_dir="${TEST_UNDECLARED_OUTPUTS_DIR:-}"
  [[ -n "$out_dir" && -d "$out_dir" ]] || return 0

  # Serial logs & fcctl log & nodes.json
  for f in "$LOG_DIR"/vm*.log; do
    [[ -f "$f" ]] && cp "$f" "$out_dir/$(basename "$f")" 2>/dev/null || true
  done
  [[ -f "$CTL_DIR/fcctl.log" ]] && cp "$CTL_DIR/fcctl.log" "$out_dir/fcctl.log" 2>/dev/null || true
  [[ -f "$CTL_DIR/nodes.json" ]] && cp "$CTL_DIR/nodes.json" "$out_dir/nodes.json" 2>/dev/null || true
  [[ -f "$REPORT_PATH" ]] && cp "$REPORT_PATH" "$out_dir/report.json" 2>/dev/null || true

  # Cluster snapshot (best-effort, bounded timeout so hangs can't stall cleanup).
  if [[ -s "$KUBECONFIG_PATH" ]]; then
    timeout 15 "$BIN_DIR/kubectl" --kubeconfig="$KUBECONFIG_PATH" \
      get nodes,pods,pv,pvc,sc,events -A -o yaml \
      > "$out_dir/cluster-objects.yaml" 2>&1 || true
    local crds
    crds="$(timeout 10 "$BIN_DIR/kubectl" --kubeconfig="$KUBECONFIG_PATH" \
      get crd -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)"
    if [[ -n "$crds" ]]; then
      : > "$out_dir/cluster-crds.yaml"
      while IFS= read -r crd; do
        [[ -n "$crd" ]] || continue
        printf '# --- CRD: %s ---\n' "$crd" >> "$out_dir/cluster-crds.yaml"
        timeout 10 "$BIN_DIR/kubectl" --kubeconfig="$KUBECONFIG_PATH" \
          get "$crd" -A -o yaml >> "$out_dir/cluster-crds.yaml" 2>&1 || true
      done <<< "$crds"
    fi
  fi

  # Optional consumer-supplied collect_hook (e.g. slabctl debug bundle).
  if [[ -n "$COLLECT_HOOK" && -x "$COLLECT_HOOK" ]]; then
    KUBECONFIG="$KUBECONFIG_PATH" \
    FC_CTL_DIR="$CTL_DIR" \
    FCCTL="$FCCTL" \
    FC_GW_IP="$GW_IP" \
    TEST_UNDECLARED_OUTPUTS_DIR="$out_dir" \
      timeout 30 "$COLLECT_HOOK" > "$out_dir/collect_hook.log" 2>&1 || true
  fi
}

cleanup() {
  # Collect artifacts while VMs are still reachable, then tear down.
  collect_artifacts

  # Kill every Firecracker PID tracked in CTL_DIR (covers restarted VMs).
  for pf in "$CTL_DIR"/*/pid; do
    [[ -f "$pf" ]] || continue
    local p
    p="$(cat "$pf" 2>/dev/null || true)"
    [[ -n "$p" ]] && kill -9 "$p" 2>/dev/null || true
  done
  for p in "${PIDS[@]:-}"; do
    kill -9 "$p" 2>/dev/null || true
  done

  FC_CTL_DIR="$CTL_DIR" "$FCCTL" partition heal >/dev/null 2>&1 || true
  for t in "${TAPS[@]:-}"; do
    sudo_net ip link del "$t" 2>/dev/null || true
  done
  sudo_net ip link del "$BRIDGE" 2>/dev/null || true
  if command -v iptables >/dev/null; then
    sudo_net iptables -w -D "${FWD_RULE[@]}" 2>/dev/null || true
  fi
  fc_release_subnet
  rm -rf "$WORK"
}
trap cleanup EXIT

# Create bridge.
sudo_net ip link del "$BRIDGE" 2>/dev/null || true
sudo_net ip link add "$BRIDGE" type bridge || { echo "k3s-cluster-test: bridge add failed" >&2; exit 1; }
sudo_net ip addr add "$GW" dev "$BRIDGE"
sudo_net ip link set "$BRIDGE" up
if command -v iptables >/dev/null; then
  sudo_net iptables -w -I "${FWD_RULE[@]}" 2>/dev/null || true
fi

TOKEN="fck3stoken$$"
SERVER1_IP="${SUBNET_PREFIX}.11"
OCT3="${SUBNET_PREFIX##*.}"
OCT3_HEX="$(printf '%02X' "$OCT3")"

# Boot nodes 1..NUM_NODES.
for ((idx = 1; idx <= NUM_NODES; idx++)); do
  tap="fct$$_${idx}"
  TAPS+=("$tap")
  sudo_net ip link del "$tap" 2>/dev/null || true
  sudo_net ip tuntap add dev "$tap" mode tap user "$(id -un)"
  sudo_net ip link set "$tap" master "$BRIDGE"
  sudo_net ip link set "$tap" up

  ip="${SUBNET_PREFIX}.$((10 + idx))"
  mac="06:00:AC:10:${OCT3_HEX}:$(printf '%02X' "$((10 + idx))")"
  node_name="node${idx}"
  ddir="$WORK/drives/node${idx}"
  mkdir -p "$ddir"

  if [[ $idx -le $NUM_SERVERS ]]; then
    role="server"
    if [[ $idx -eq 1 ]]; then
      extra="ofd.role=server ofd.node=${node_name} ofd.token=${TOKEN} ofd.expect=${NUM_NODES} ofd.hold=1"
      if [[ $NUM_SERVERS -gt 1 ]]; then
        extra="${extra} ofd.cluster_init=1"
      fi
    else
      extra="ofd.role=server ofd.node=${node_name} ofd.token=${TOKEN} ofd.server=${SERVER1_IP} ofd.hold=1"
    fi
  else
    role="agent"
    extra="ofd.role=agent ofd.node=${node_name} ofd.token=${TOKEN} ofd.server=${SERVER1_IP} ofd.hold=1"
  fi

  # Per-node drives from node_drives[str(idx)] falling back to node_drives["*"].
  node_drives_json="$("$JQ" -c --arg k "$idx" '(.[$k] // .["*"] // [])' "$NODE_DRIVES_FILE")"

  FC_API=1 \
  FC_CTL_DIR="$CTL_DIR" \
  FC_NODE_IDX="$idx" \
  FC_DRIVES_DIR="$ddir" \
  FC_PERSIST_ROOTFS=1 \
  FC_DRIVES_JSON="$node_drives_json" \
  FC_TAP="$tap" \
  FC_BRIDGE="$BRIDGE" \
  FC_NODE_IP="$ip" \
  FC_GUEST_MAC="$mac" \
  FC_LOG_FILE="$LOG_DIR/vm${idx}.log" \
  FC_CMDLINE_EXTRA="ip=${ip}::${GW_IP}:255.255.255.0::eth0:off ${extra}" \
  FC_TIMEOUT="$TIMEOUT_SECS" \
    "$RUNNER" >"$LOG_DIR/vm${idx}.log" 2>&1 &
  PIDS+=("$!")
done

# Wait for primary server to print K3SC_CLUSTER_READY and kubeconfig.
boot_deadline=$((SECONDS + 260))
if [[ $((TIMEOUT_SECS - 30)) -lt 260 && $((TIMEOUT_SECS - 30)) -gt 30 ]]; then
  boot_deadline=$((SECONDS + TIMEOUT_SECS - 30))
fi

cluster_ready=0
while [[ $SECONDS -lt $boot_deadline ]]; do
  if grep -qF "K3SC_CLUSTER_READY nodes=${NUM_NODES}" "$LOG_DIR/vm1.log" 2>/dev/null \
     && grep -qF "===KUBECONFIG_END===" "$LOG_DIR/vm1.log" 2>/dev/null; then
    cluster_ready=1
    break
  fi
  if grep -qF "K3SC_CLUSTER_FAILED" "$LOG_DIR/vm1.log" 2>/dev/null; then
    break
  fi
  sleep 2
done

if [[ $cluster_ready -ne 1 ]]; then
  echo "k3s-cluster-test: FAIL — cluster did not reach Ready (nodes=${NUM_NODES})" >&2
  for f in "$LOG_DIR"/vm*.log; do
    echo "=== $(basename "$f") (tail) ===" >&2
    tail -n 40 "$f" 2>/dev/null >&2 || true
  done
  exit 1
fi

# Extract kubeconfig from vm1.log (strip \r from serial console).
awk '/===KUBECONFIG_BEGIN===/{f=1;next}/===KUBECONFIG_END===/{f=0}f' "$LOG_DIR/vm1.log" \
  | tr -d '\r' > "$KUBECONFIG_PATH"
chmod 0600 "$KUBECONFIG_PATH"
if [[ ! -s "$KUBECONFIG_PATH" ]]; then
  echo "k3s-cluster-test: FAIL — extracted empty kubeconfig" >&2
  exit 1
fi

# Assemble FC_NODES_JSON (index, name, role, ip, mac, tap, drives).
NODES_JSON="[]"
for ((idx = 1; idx <= NUM_NODES; idx++)); do
  ip="${SUBNET_PREFIX}.$((10 + idx))"
  mac="06:00:AC:10:${OCT3_HEX}:$(printf '%02X' "$((10 + idx))")"
  tap="fct$$_${idx}"
  role="agent"
  [[ $idx -le $NUM_SERVERS ]] && role="server"
  drives_arr="[]"
  [[ -f "$CTL_DIR/${idx}/drives.json" ]] && drives_arr="$(cat "$CTL_DIR/${idx}/drives.json")"
  NODES_JSON="$("$JQ" -cn \
    --argjson arr "$NODES_JSON" \
    --argjson idx "$idx" \
    --arg name "node${idx}" \
    --arg role "$role" \
    --arg ip "$ip" \
    --arg mac "$mac" \
    --arg tap "$tap" \
    --argjson drives "$drives_arr" \
    '$arr + [{index: $idx, name: $name, role: $role, ip: $ip, mac: $mac, tap: $tap, drives: $drives}]')"
done
printf '%s\n' "$NODES_JSON" > "$CTL_DIR/nodes.json"

echo "k3s-cluster-test: cluster ready (${NUM_NODES} nodes on ${GW}); invoking host driver" >&2

# Export caller's driver_env (substituted by macro).
@@DRIVER_ENV_EXPORTS@@

export KUBECONFIG="$KUBECONFIG_PATH"
export FC_CTL_DIR="$CTL_DIR"
export FCCTL="$FCCTL"
export FC_NODES_JSON="$NODES_JSON"
export FC_NODES_JSON_FILE="$CTL_DIR/nodes.json"
export FC_GW_IP="$GW_IP"
export FC_REPORT_PATH="$REPORT_PATH"

driver_timeout=$(( TIMEOUT_SECS > 60 ? TIMEOUT_SECS - 30 : TIMEOUT_SECS ))
set +e
timeout --foreground "$driver_timeout" "$DRIVER" \
  --kubeconfig="$KUBECONFIG_PATH" \
  --report-json="$REPORT_PATH"
driver_rc=$?
set -e
echo "k3s-cluster-test: host driver exited with rc=${driver_rc}" >&2

if [[ ! -s "$REPORT_PATH" ]]; then
  echo "k3s-cluster-test: FAIL — host driver did not write report.json at ${REPORT_PATH}" >&2
  exit 1
fi

if [[ -n "${SCENARIO_REPORT_PATH:-}" ]]; then
  cp "$REPORT_PATH" "$SCENARIO_REPORT_PATH" 2>/dev/null || true
fi

if ! "$JQ" -e '
  (.pass_conditions | type == "array")
  and (.pass_conditions | length > 0)
  and ([.pass_conditions[] | .passed == true] | all)
' "$REPORT_PATH" >/dev/null 2>&1; then
  echo "k3s-cluster-test: FAIL — report.json pass_conditions check failed:" >&2
  "$JQ" '.pass_conditions[] | select(.passed != true) | "\(.id)\t\(.label // "")\t\(.error // "")"' "$REPORT_PATH" 2>/dev/null >&2 || cat "$REPORT_PATH" >&2
  exit 1
fi

if [[ $driver_rc -ne 0 ]]; then
  echo "k3s-cluster-test: FAIL — driver exited ${driver_rc} despite passing report" >&2
  exit 1
fi

echo "k3s-cluster-test: PASS — all pass_conditions succeeded" >&2
exit 0
