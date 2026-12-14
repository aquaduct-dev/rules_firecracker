#!/usr/bin/env bash
# Shared host networking and resource preflight helpers for multi-VM cluster
# tests (RF-7):
#   - fc_alloc_subnet [subnet_gw]: when unset or "auto", atomically claims an
#     unused /24 in 10.211.0.0/16 under /tmp/fc-subnets/ so concurrent cluster
#     tests never collide on subnets or bridges.
#   - fc_release_subnet: releases the claimed /tmp/fc-subnets/ lock dir.
#   - fc_preflight_resources <total_mem_mib> <disk_budget_mb> <work_dir>:
#     verifies host MemAvailable >= total_mem_mib * 1.2 and disk free >=
#     disk_budget_mb; calls `skip` (or exits 1 when FC_NO_SKIP=1).

FC_SUBNET_LOCK_DIR=""
FC_ALLOC_SUBNET_GW=""

fc_alloc_subnet() {
  local requested="${1:-auto}"
  if [[ -n "$requested" && "$requested" != "auto" ]]; then
    FC_ALLOC_SUBNET_GW="$requested"
    FC_SUBNET_LOCK_DIR=""
    return 0
  fi

  local lock_root="${FC_SUBNETS_LOCK_ROOT:-/tmp/fc-subnets}"
  mkdir -p "$lock_root" 2>/dev/null || true
  chmod 0777 "$lock_root" 2>/dev/null || true

  # Start from a PID-hashed offset in [10..250] to avoid thundering herd,
  # skipping 55..63 reserved by hardcoded legacy tests.
  local start=$(( 10 + ($$ % 240) ))
  local offset x lock_dir owner
  for ((offset = 0; offset < 241; offset++)); do
    x=$(( 10 + ((start - 10 + offset) % 241) ))
    if [[ $x -ge 55 && $x -le 63 ]]; then
      continue
    fi
    lock_dir="${lock_root}/10.211.${x}.lock"

    # Reclaim stale lock if the owning process is no longer alive.
    if [[ -d "$lock_dir" && -f "$lock_dir/pid" ]]; then
      owner="$(cat "$lock_dir/pid" 2>/dev/null || true)"
      if [[ -n "$owner" && "$owner" =~ ^[0-9]+$ ]] && ! kill -0 "$owner" 2>/dev/null; then
        rm -rf "$lock_dir" 2>/dev/null || true
      fi
    fi

    if mkdir "$lock_dir" 2>/dev/null; then
      printf '%s\n' "$$" > "$lock_dir/pid"
      # Double-check the host routing table doesn't already have this /24.
      if ip route show 2>/dev/null | grep -qE "(^|[[:space:]])10\.211\.${x}\.0/24([[:space:]]|$)"; then
        rm -rf "$lock_dir" 2>/dev/null || true
        continue
      fi
      FC_SUBNET_LOCK_DIR="$lock_dir"
      FC_ALLOC_SUBNET_GW="10.211.${x}.1/24"
      return 0
    fi
  done

  echo "fc-net-alloc: no free /24 subnet available in 10.211.0.0/16 under $lock_root" >&2
  return 1
}

fc_release_subnet() {
  if [[ -n "${FC_SUBNET_LOCK_DIR:-}" && -d "$FC_SUBNET_LOCK_DIR" ]]; then
    rm -rf "$FC_SUBNET_LOCK_DIR" 2>/dev/null || true
    FC_SUBNET_LOCK_DIR=""
  fi
}

fc_preflight_resources() {
  local total_mem_mib="$1"
  local disk_budget_mb="$2"
  local work_dir="${3:-${TEST_TMPDIR:-/tmp}}"
  local fail_fn="${4:-skip}"

  # Memory check: require MemAvailable >= total_mem_mib * 1.2.
  if [[ "$total_mem_mib" -gt 0 && -r /proc/meminfo ]]; then
    local avail_kb avail_mib need_mib
    avail_kb="$(awk '/^MemAvailable:/ {print $2; exit}' /proc/meminfo 2>/dev/null || echo 0)"
    avail_mib=$(( avail_kb / 1024 ))
    need_mib=$(( (total_mem_mib * 12 + 9) / 10 ))
    if [[ "$avail_mib" -gt 0 && "$avail_mib" -lt "$need_mib" ]]; then
      "$fail_fn" "insufficient host memory: MemAvailable=${avail_mib}MiB < required ${need_mib}MiB (${total_mem_mib}MiB * 1.2)"
    fi
  fi

  # Disk check: require available space on work_dir filesystem >= disk_budget_mb.
  if [[ "$disk_budget_mb" -gt 0 ]]; then
    mkdir -p "$work_dir" 2>/dev/null || true
    local avail_disk_mb
    avail_disk_mb="$(df -Pm "$work_dir" 2>/dev/null | awk 'NR==2 {print $4}')"
    if [[ -n "$avail_disk_mb" && "$avail_disk_mb" =~ ^[0-9]+$ && "$avail_disk_mb" -lt "$disk_budget_mb" ]]; then
      "$fail_fn" "insufficient disk space in ${work_dir}: ${avail_disk_mb}MiB < configured drive budget ${disk_budget_mb}MiB"
    fi
  fi
}
