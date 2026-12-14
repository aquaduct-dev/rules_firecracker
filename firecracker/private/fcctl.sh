#!/usr/bin/env bash
# fcctl — host-side fault and lifecycle controller for Firecracker microVMs.
#
# Operates against a control directory ($FC_CTL_DIR or --ctl-dir DIR) created
# by runner.sh.tpl when FC_API=1 and FC_CTL_DIR are set. Each node <idx> has
# $FC_CTL_DIR/<idx>/{pid, api.sock, tap, bridge, drives.json, launch.env}.
#
# Every action appends a structured log line:
#   FCCTL <action> <target> ok|err [detail]
# to $FC_CTL_DIR/fcctl.log (and echoes it to stderr on error / stdout on ok).
#
# Subcommands:
#   kill <idx>
#   restart <idx>
#   pause <idx>
#   resume <idx>
#   drive <idx> <id> rate [bw=<MBps>] [iops=<n>] [burst_bw=<MB>] [burst_ops=<n>]
#   drive <idx> <id> swap <path>
#   drive <idx> <id> swap blank <size>
#   net <idx> down|up
#   net <idx> netem "<tc netem args>"
#   net <idx> rate <mbit>
#   net <idx> clear
#   partition <spec>          # e.g. "1,2" | "1,2/3,4" | "--pair 1 2" | "1-2" | "1->2"
#   partition heal

set -uo pipefail
export PATH="/usr/local/sbin:/usr/sbin:/sbin:${PATH:-/usr/bin:/bin}"

# --- runfiles.bash bootstrap (for hermetic jq) ---
if [[ -z "${RUNFILES_DIR:-}" ]]; then
  if [[ -d "${BASH_SOURCE[0]}.runfiles" ]]; then
    RUNFILES_DIR="${BASH_SOURCE[0]}.runfiles"
  elif [[ -d "$0.runfiles" ]]; then
    RUNFILES_DIR="$0.runfiles"
  fi
fi
if [[ -z "${RUNFILES_DIR:-}" && -n "${TEST_SRCDIR:-}" ]]; then
  RUNFILES_DIR="$TEST_SRCDIR"
fi
JQ_BIN=""
if [[ -n "${RUNFILES_DIR:-}" && -f "$RUNFILES_DIR/bazel_tools/tools/bash/runfiles/runfiles.bash" ]]; then
  export RUNFILES_DIR
  # shellcheck disable=SC1091
  source "$RUNFILES_DIR/bazel_tools/tools/bash/runfiles/runfiles.bash" 2>/dev/null || true
  if declare -F rlocation >/dev/null 2>&1; then
    for cand in \
      "rules_firecracker/firecracker/jq" \
      "_main/firecracker/jq" \
      "rules_firecracker++http_file+jq_linux_amd64/file/jq" \
      "+http_file+jq_linux_amd64/file/jq"; do
      p="$(rlocation "$cand" 2>/dev/null || true)"
      if [[ -n "$p" && -x "$p" ]]; then
        JQ_BIN="$p"
        break
      fi
    done
  fi
fi
if [[ -z "$JQ_BIN" ]]; then
  JQ_BIN="$(command -v jq 2>/dev/null || true)"
fi

CTL_DIR="${FC_CTL_DIR:-}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --ctl-dir) CTL_DIR="$2"; shift 2 ;;
    --ctl-dir=*) CTL_DIR="${1#*=}"; shift ;;
    *) break ;;
  esac
done

usage() {
  cat >&2 <<'EOF'
Usage: fcctl [--ctl-dir DIR] <command> ...
Commands:
  kill <idx>
  restart <idx>
  pause <idx>
  resume <idx>
  drive <idx> <id> rate [bw=<MBps>] [iops=<n>] [burst_bw=<MB>] [burst_ops=<n>]
  drive <idx> <id> swap <path>
  drive <idx> <id> swap blank <size>
  net <idx> down|up|clear
  net <idx> netem "<tc netem args>"
  net <idx> rate <mbit>
  partition <idxA,idxB[/idxC,...]|--pair A B|A-B|A->B>
  partition heal
EOF
  exit 2
}

[[ $# -ge 1 ]] || usage
[[ -n "$CTL_DIR" ]] || { echo "fcctl: FC_CTL_DIR or --ctl-dir is required" >&2; exit 2; }
mkdir -p "$CTL_DIR"
LOG_FILE="$CTL_DIR/fcctl.log"

log_result() {
  local action="$1" target="$2" status="$3" detail="${4:-}"
  local ts line
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo 0)"
  if [[ -n "$detail" ]]; then
    line="FCCTL ${action} ${target} ${status} ${detail}"
  else
    line="FCCTL ${action} ${target} ${status}"
  fi
  printf '%s %s\n' "$ts" "$line" >> "$LOG_FILE" 2>/dev/null || true
  if [[ -n "${TEST_UNDECLARED_OUTPUTS_DIR:-}" && -d "${TEST_UNDECLARED_OUTPUTS_DIR:-}" ]]; then
    printf '%s %s\n' "$ts" "$line" >> "$TEST_UNDECLARED_OUTPUTS_DIR/fcctl.log" 2>/dev/null || true
  fi
  if [[ "$status" == "ok" ]]; then
    echo "$line"
  else
    echo "$line" >&2
  fi
}

node_dir() {
  local idx="$1"
  local d="$CTL_DIR/$idx"
  [[ -d "$d" ]] || { echo "fcctl: unknown node idx '$idx' (no $d)" >&2; return 1; }
  echo "$d"
}

api_patch() {
  local sock="$1" path="$2" body="$3"
  local out http_code
  [[ -S "$sock" ]] || { echo "api socket not found: $sock" >&2; return 1; }
  out="$(mktemp)"
  http_code="$(curl --unix-socket "$sock" -sS -o "$out" -w '%{http_code}' \
    -X PATCH -H 'Content-Type: application/json' -d "$body" \
    "http://localhost${path}" 2>&1)" || {
    local rc=$?
    cat "$out" >&2 || true
    rm -f "$out"
    return "$rc"
  }
  if [[ "$http_code" != 2* ]]; then
    echo "HTTP $http_code: $(cat "$out")" >&2
    rm -f "$out"
    return 1
  fi
  rm -f "$out"
  return 0
}

api_ping() {
  local sock="$1"
  [[ -S "$sock" ]] || return 1
  curl --unix-socket "$sock" -sf "http://localhost/" >/dev/null 2>&1
}

# Resolve nft table name scoped to this cluster's bridge so concurrent
# tests never touch each other's rules.
cluster_nft_table() {
  local br=""
  if [[ -f "$CTL_DIR/bridge" ]]; then
    br="$(cat "$CTL_DIR/bridge")"
  else
    local f
    for f in "$CTL_DIR"/*/bridge; do
      if [[ -f "$f" ]]; then
        br="$(cat "$f")"
        break
      fi
    done
  fi
  if [[ -z "$br" ]]; then
    br="ctl_$(basename "$CTL_DIR" | tr -cd 'A-Za-z0-9_')"
  fi
  echo "fcctl_${br}"
}

sudo_net() {
  if [[ "$(id -u)" -eq 0 ]]; then
    "$@"
  else
    sudo -n "$@"
  fi
}

cmd_kill() {
  [[ $# -eq 1 ]] || usage
  local idx="$1" nd pid sock work_dir
  nd="$(node_dir "$idx")" || { log_result kill "$idx" err "unknown_node"; return 1; }
  if [[ ! -f "$nd/pid" ]]; then
    log_result kill "$idx" err "no_pid_file"
    return 1
  fi
  pid="$(cat "$nd/pid")"
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
    kill -9 "$pid" 2>/dev/null || true
    local i=0
    while kill -0 "$pid" 2>/dev/null && [[ $i -lt 50 ]]; do
      sleep 0.1
      i=$((i + 1))
    done
  fi
  sock="$nd/api.sock"
  if [[ -L "$sock" ]]; then
    local target
    target="$(readlink -f "$sock" 2>/dev/null || true)"
    [[ -n "$target" ]] && rm -f "$target"
  fi
  rm -f "$sock"
  if [[ -f "$nd/work_dir" ]]; then
    work_dir="$(cat "$nd/work_dir")"
    if [[ -n "$work_dir" && -d "$work_dir" && "$work_dir" == *fc-microvm.* ]]; then
      rm -rf "$work_dir"
    fi
  fi
  log_result kill "$idx" ok "pid=$pid"
}

cmd_restart() {
  [[ $# -eq 1 ]] || usage
  local idx="$1" nd env_file pid
  nd="$(node_dir "$idx")" || { log_result restart "$idx" err "unknown_node"; return 1; }
  env_file="$nd/launch.env"
  if [[ ! -f "$env_file" ]]; then
    log_result restart "$idx" err "no_launch_env"
    return 1
  fi

  # Ensure any running process for this node is stopped first.
  if [[ -f "$nd/pid" ]]; then
    pid="$(cat "$nd/pid")"
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      kill -9 "$pid" 2>/dev/null || true
      local i=0
      while kill -0 "$pid" 2>/dev/null && [[ $i -lt 50 ]]; do
        sleep 0.1
        i=$((i + 1))
      done
    fi
  fi
  if [[ -L "$nd/api.sock" ]]; then
    local target
    target="$(readlink -f "$nd/api.sock" 2>/dev/null || true)"
    [[ -n "$target" ]] && rm -f "$target"
  fi
  rm -f "$nd/api.sock"

  # Launch in a subshell sourcing the recorded environment so the new VM gets
  # the exact same runner, TAP, MAC, cmdline, drives dir, and log file.
  (
    set -a
    # shellcheck disable=SC1090
    source "$env_file"
    set +a
    log_out="${FC_LOG_FILE:-$nd/console.log}"
    printf '\n=== FCCTL RESTART idx=%s ===\n' "$idx" >> "$log_out"
    nohup "$FC_RUNNER" >> "$log_out" 2>&1 </dev/null &
  )

  # Wait for the new Firecracker API socket to come up.
  local i=0
  while [[ $i -lt 150 ]]; do
    if api_ping "$nd/api.sock"; then
      local new_pid
      new_pid="$(cat "$nd/pid" 2>/dev/null || echo '?')"
      log_result restart "$idx" ok "pid=$new_pid"
      return 0
    fi
    sleep 0.1
    i=$((i + 1))
  done

  log_result restart "$idx" err "api_sock_timeout"
  return 1
}

cmd_vm_state() {
  local action="$1" state="$2" idx="$3" nd err
  nd="$(node_dir "$idx")" || { log_result "$action" "$idx" err "unknown_node"; return 1; }
  if err="$(api_patch "$nd/api.sock" "/vm" "{\"state\":\"${state}\"}" 2>&1)"; then
    log_result "$action" "$idx" ok
    return 0
  fi
  log_result "$action" "$idx" err "$err"
  return 1
}

# Build a Firecracker TokenBucket JSON object for rate/burst.
# rate_per_sec=0 disables the bucket (size=0, refill_time=0).
make_bucket_json() {
  local rate="$1" burst="${2:-0}"
  if [[ "$rate" -le 0 ]]; then
    echo '{"size":0,"refill_time":0}'
  elif [[ "$burst" -gt 0 ]]; then
    echo "{\"size\":${rate},\"one_time_burst\":${burst},\"refill_time\":1000}"
  else
    echo "{\"size\":${rate},\"refill_time\":1000}"
  fi
}

cmd_drive() {
  [[ $# -ge 3 ]] || usage
  local idx="$1" drive_id="$2" sub="$3"
  shift 3
  local nd
  nd="$(node_dir "$idx")" || { log_result "drive-${sub}" "${idx}:${drive_id}" err "unknown_node"; return 1; }

  case "$sub" in
    rate)
      local bw_set=0 iops_set=0 bw_mbps=0 iops=0 burst_bw=0 burst_ops=0
      for kv in "$@"; do
        case "$kv" in
          bw=*)        bw_mbps="${kv#bw=}"; bw_set=1 ;;
          iops=*)      iops="${kv#iops=}"; iops_set=1 ;;
          burst_bw=*)  burst_bw="${kv#burst_bw=}" ;;
          burst_ops=*) burst_ops="${kv#burst_ops=}" ;;
          *) echo "fcctl drive rate: unknown arg '$kv'" >&2; exit 2 ;;
        esac
      done
      if [[ $bw_set -eq 0 && $iops_set -eq 0 ]]; then
        echo "fcctl drive rate: specify bw=<MBps> and/or iops=<n>" >&2
        exit 2
      fi
      local rl_parts=()
      if [[ $bw_set -eq 1 ]]; then
        local bw_bytes=$(( bw_mbps * 1048576 ))
        local burst_bytes=$(( burst_bw * 1048576 ))
        rl_parts+=("\"bandwidth\":$(make_bucket_json "$bw_bytes" "$burst_bytes")")
      fi
      if [[ $iops_set -eq 1 ]]; then
        rl_parts+=("\"ops\":$(make_bucket_json "$iops" "$burst_ops")")
      fi
      local IFS=,
      local rl_json="{${rl_parts[*]}}"
      local body="{\"drive_id\":\"${drive_id}\",\"rate_limiter\":${rl_json}}"
      local err
      if err="$(api_patch "$nd/api.sock" "/drives/${drive_id}" "$body" 2>&1)"; then
        log_result "drive-rate" "${idx}:${drive_id}" ok "bw=${bw_mbps} iops=${iops}"
        return 0
      fi
      log_result "drive-rate" "${idx}:${drive_id}" err "$err"
      return 1
      ;;
    swap)
      [[ $# -ge 1 ]] || usage
      local new_path=""
      if [[ "$1" == "blank" ]]; then
        [[ $# -eq 2 ]] || usage
        local sz="$2"
        # Bare integer means MiB (matches drive spec size_mb).
        if [[ "$sz" =~ ^[0-9]+$ ]]; then
          sz="${sz}M"
        fi
        local target_dir="$nd/swapped"
        if [[ -f "$nd/drives_dir" ]]; then
          local dd
          dd="$(cat "$nd/drives_dir")"
          [[ -n "$dd" && -d "$dd" ]] && target_dir="$dd"
        fi
        mkdir -p "$target_dir"
        new_path="$target_dir/${drive_id}-swap-$(date +%s%N 2>/dev/null || echo $$).img"
        truncate -s "$sz" "$new_path" || {
          log_result "drive-swap" "${idx}:${drive_id}" err "truncate_failed"
          return 1
        }
        chmod 0644 "$new_path"
      else
        [[ $# -eq 1 ]] || usage
        new_path="$(readlink -f "$1" 2>/dev/null || echo "$1")"
        if [[ ! -f "$new_path" ]]; then
          log_result "drive-swap" "${idx}:${drive_id}" err "missing_file:$new_path"
          return 1
        fi
      fi
      local body="{\"drive_id\":\"${drive_id}\",\"path_on_host\":\"${new_path}\"}"
      local err
      if err="$(api_patch "$nd/api.sock" "/drives/${drive_id}" "$body" 2>&1)"; then
        # Update persisted drives.json and symlink/copy path if FC_DRIVES_DIR is used
        # so a subsequent `fcctl restart` sees the swapped backing image.
        if [[ -n "$JQ_BIN" && -f "$nd/drives.json" ]]; then
          local tmpj
          tmpj="$(mktemp)"
          if "$JQ_BIN" --arg id "$drive_id" --arg p "$new_path" \
            'map(if .drive_id == $id then .path_on_host = $p else . end)' \
            "$nd/drives.json" > "$tmpj" 2>/dev/null; then
            mv "$tmpj" "$nd/drives.json"
          else
            rm -f "$tmpj"
          fi
        fi
        if [[ -f "$nd/drives_dir" ]]; then
          local dd
          dd="$(cat "$nd/drives_dir")"
          if [[ -n "$dd" && -f "$dd/${drive_id}.img" && "$new_path" != "$dd/${drive_id}.img" ]]; then
            ln -sf "$new_path" "$dd/${drive_id}.img"
          fi
        fi
        log_result "drive-swap" "${idx}:${drive_id}" ok "path=${new_path}"
        return 0
      fi
      log_result "drive-swap" "${idx}:${drive_id}" err "$err"
      return 1
      ;;
    *)
      usage
      ;;
  esac
}

cmd_net() {
  [[ $# -ge 2 ]] || usage
  local idx="$1" sub="$2"
  shift 2
  local nd tap
  nd="$(node_dir "$idx")" || { log_result "net-${sub}" "$idx" err "unknown_node"; return 1; }
  if [[ ! -f "$nd/tap" ]]; then
    log_result "net-${sub}" "$idx" err "no_tap"
    return 1
  fi
  tap="$(cat "$nd/tap")"
  [[ -n "$tap" ]] || { log_result "net-${sub}" "$idx" err "empty_tap"; return 1; }

  case "$sub" in
    down)
      if sudo_net ip link set dev "$tap" down; then
        log_result "net-down" "$idx" ok "tap=$tap"
      else
        log_result "net-down" "$idx" err "ip_link_failed"
        return 1
      fi
      ;;
    up)
      if sudo_net ip link set dev "$tap" up; then
        log_result "net-up" "$idx" ok "tap=$tap"
      else
        log_result "net-up" "$idx" err "ip_link_failed"
        return 1
      fi
      ;;
    clear)
      sudo_net tc qdisc del dev "$tap" root 2>/dev/null || true
      log_result "net-clear" "$idx" ok "tap=$tap"
      ;;
    netem)
      [[ $# -ge 1 ]] || usage
      local netem_args="$*"
      if [[ "$netem_args" == "clear" || "$netem_args" == "none" || -z "$netem_args" ]]; then
        sudo_net tc qdisc del dev "$tap" root 2>/dev/null || true
        log_result "net-netem" "$idx" ok "cleared"
        return 0
      fi
      # shellcheck disable=SC2086
      if sudo_net tc qdisc replace dev "$tap" root netem $netem_args; then
        log_result "net-netem" "$idx" ok "tap=$tap args=$netem_args"
      else
        log_result "net-netem" "$idx" err "tc_netem_failed"
        return 1
      fi
      ;;
    rate)
      [[ $# -eq 1 ]] || usage
      local mbit="$1"
      if [[ "$mbit" == "0" || "$mbit" == "clear" || "$mbit" == "none" ]]; then
        sudo_net tc qdisc del dev "$tap" root 2>/dev/null || true
        log_result "net-rate" "$idx" ok "cleared"
        return 0
      fi
      if sudo_net tc qdisc replace dev "$tap" root tbf rate "${mbit}mbit" burst 64kbit latency 50ms; then
        log_result "net-rate" "$idx" ok "tap=$tap rate=${mbit}mbit"
      else
        log_result "net-rate" "$idx" err "tc_tbf_failed"
        return 1
      fi
      ;;
    *)
      usage
      ;;
  esac
}

tap_for_idx() {
  local idx="$1"
  local f="$CTL_DIR/$idx/tap"
  [[ -f "$f" ]] || { echo "fcctl partition: no tap for node $idx" >&2; return 1; }
  cat "$f"
}

ensure_nft_table() {
  local tbl="$1"
  sudo_net nft add table bridge "$tbl"
  sudo_net nft add chain bridge "$tbl" forward '{ type filter hook forward priority 0; policy accept; }'
}

add_drop_pair() {
  local tbl="$1" idx_a="$2" idx_b="$3" bidir="${4:-1}"
  local tap_a tap_b
  tap_a="$(tap_for_idx "$idx_a")" || return 1
  tap_b="$(tap_for_idx "$idx_b")" || return 1
  sudo_net nft add rule bridge "$tbl" forward iifname "\"${tap_a}\"" oifname "\"${tap_b}\"" drop || return 1
  if [[ "$bidir" -eq 1 ]]; then
    sudo_net nft add rule bridge "$tbl" forward iifname "\"${tap_b}\"" oifname "\"${tap_a}\"" drop || return 1
  fi
}

cmd_partition() {
  [[ $# -ge 1 ]] || usage
  local tbl
  tbl="$(cluster_nft_table)"

  if [[ "$1" == "heal" ]]; then
    sudo_net nft delete table bridge "$tbl" 2>/dev/null || true
    log_result "partition-heal" "all" ok "table=$tbl"
    return 0
  fi

  # Pairwise mode (supports asymmetric partitions for E26):
  #   fcctl partition --pair A B         (drops A<->B only; additive)
  #   fcctl partition --unidir A B       (drops A->B only; additive)
  if [[ "$1" == "--pair" || "$1" == "--unidir" ]]; then
    [[ $# -eq 3 ]] || usage
    local bidir=1
    [[ "$1" == "--unidir" ]] && bidir=0
    local a="$2" b="$3"
    if ensure_nft_table "$tbl" && add_drop_pair "$tbl" "$a" "$b" "$bidir"; then
      log_result "partition" "${a}-${b}" ok "table=$tbl bidir=$bidir"
      return 0
    fi
    log_result "partition" "${a}-${b}" err "nft_failed"
    return 1
  fi

  local spec="$1"

  # Inline pairwise syntax: "A->B" (unidirectional) or "A-B" / "A<->B" (bidirectional)
  if [[ "$spec" == *"<->"* ]]; then
    local a="${spec%%<->*}" b="${spec#*<->}"
    if ensure_nft_table "$tbl" && add_drop_pair "$tbl" "$a" "$b" 1; then
      log_result "partition" "$spec" ok "table=$tbl"
      return 0
    fi
    log_result "partition" "$spec" err "nft_failed"
    return 1
  elif [[ "$spec" == *"->"* ]]; then
    local a="${spec%%->*}" b="${spec#*->}"
    if ensure_nft_table "$tbl" && add_drop_pair "$tbl" "$a" "$b" 0; then
      log_result "partition" "$spec" ok "table=$tbl"
      return 0
    fi
    log_result "partition" "$spec" err "nft_failed"
    return 1
  elif [[ "$spec" == *"-"* && "$spec" != *","* && "$spec" != *"/"* ]]; then
    local a="${spec%%-*}" b="${spec#*-}"
    if ensure_nft_table "$tbl" && add_drop_pair "$tbl" "$a" "$b" 1; then
      log_result "partition" "$spec" ok "table=$tbl"
      return 0
    fi
    log_result "partition" "$spec" err "nft_failed"
    return 1
  fi

  # Group partition mode:
  #   "1,2/3,4" -> drop traffic between each distinct group
  #   "1,2"     -> isolate {1,2} from all other nodes in $FC_CTL_DIR
  local groups=()
  if [[ "$spec" == *"/"* ]]; then
    local IFS='/'
    read -ra groups <<< "$spec"
  else
    # Collect all other node indices in $CTL_DIR not in group A.
    local in_a=",${spec}," other=() d b
    for d in "$CTL_DIR"/*/; do
      [[ -f "${d}tap" ]] || continue
      b="$(basename "$d")"
      if [[ "$in_a" != *",${b},"* ]]; then
        other+=("$b")
      fi
    done
    if [[ ${#other[@]} -eq 0 ]]; then
      log_result "partition" "$spec" err "no_other_nodes"
      return 1
    fi
    local IFS=','
    groups=("$spec" "${other[*]}")
  fi

  # Replace any previous partition rules cleanly for group specs.
  sudo_net nft delete table bridge "$tbl" 2>/dev/null || true
  if ! ensure_nft_table "$tbl"; then
    log_result "partition" "$spec" err "nft_table_failed"
    return 1
  fi

  local i j
  for ((i = 0; i < ${#groups[@]}; i++)); do
    for ((j = i + 1; j < ${#groups[@]}; j++)); do
      local IFS=','
      local ga gb a b
      read -ra ga <<< "${groups[$i]}"
      read -ra gb <<< "${groups[$j]}"
      for a in "${ga[@]}"; do
        for b in "${gb[@]}"; do
          [[ -n "$a" && -n "$b" ]] || continue
          if ! add_drop_pair "$tbl" "$a" "$b" 1; then
            log_result "partition" "$spec" err "nft_rule_failed_${a}_${b}"
            return 1
          fi
        done
      done
    done
  done

  log_result "partition" "$spec" ok "table=$tbl"
}

SUBCMD="$1"
shift
case "$SUBCMD" in
  kill)      cmd_kill "$@" ;;
  restart)   cmd_restart "$@" ;;
  pause)     [[ $# -eq 1 ]] || usage; cmd_vm_state pause Paused "$1" ;;
  resume)    [[ $# -eq 1 ]] || usage; cmd_vm_state resume Resumed "$1" ;;
  drive)     cmd_drive "$@" ;;
  net)       cmd_net "$@" ;;
  partition) cmd_partition "$@" ;;
  *)         usage ;;
esac
