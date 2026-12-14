#!/usr/bin/env bash
# Firecracker microVM launcher (template). The firecracker_microvm macro
# substitutes @@SENTINEL@@ tokens at build time. At runtime the script
# resolves kernel/boot artifacts via runfiles, materializes a vm.json,
# and execs firecracker. If FC_TIMEOUT is set, the VM is killed after
# that many seconds and exit 0 is returned (firecracker_test relies on
# this so the boot itself doesn't have to gracefully shut down).
#
# Supports RF-2 multi-drive specs (baked via @@DRIVES_JSON_RLOC@@ and/or
# runtime via FC_DRIVES_JSON), persistent drives via FC_DRIVES_DIR,
# vhost-user-blk sockets (RF-9), and API socket / fcctl control dir mode
# via FC_API=1 + FC_CTL_DIR (RF-3).

set -uo pipefail

# --- runfiles.bash bootstrap (canonical Bazel boilerplate) ---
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
export RUNFILES_DIR
# shellcheck disable=SC1091
source "$RUNFILES_DIR/bazel_tools/tools/bash/runfiles/runfiles.bash" \
  || { echo "runner: cannot source runfiles.bash" >&2; exit 1; }

KERNEL="$(rlocation '@@KERNEL_RLOC@@')"
BOOT="$(rlocation '@@BOOT_RLOC@@')"
JQ="$(rlocation '@@JQ_RLOC@@')"
[[ -n "$KERNEL" && -f "$KERNEL" ]] || { echo "runner: kernel not found at @@KERNEL_RLOC@@" >&2; exit 1; }
[[ -n "$BOOT"   && -f "$BOOT"   ]] || { echo "runner: boot artifact not found at @@BOOT_RLOC@@" >&2; exit 1; }
[[ -n "$JQ"     && -x "$JQ"     ]] || { echo "runner: jq not found/executable at @@JQ_RLOC@@" >&2; exit 1; }

# The firecracker VMM comes from runfiles (the pinned release, or whatever
# the macro's `firecracker` attribute named), never from the host PATH.
# FC_FIRECRACKER overrides it at runtime for debugging.
if [[ -n "${FC_FIRECRACKER:-}" ]]; then
  FIRECRACKER="$FC_FIRECRACKER"
else
  FIRECRACKER="$(rlocation '@@FIRECRACKER_RLOC@@')"
fi
[[ -n "$FIRECRACKER" && -x "$FIRECRACKER" ]] || { echo "runner: firecracker binary not found/executable at ${FIRECRACKER:-@@FIRECRACKER_RLOC@@}" >&2; exit 1; }

# Absolute paths: the launcher cd's into $WORK before starting the VM, and
# RUNFILES_DIR may be relative under `bazel run`.
abspath() { (cd "$(dirname "$1")" && echo "$(pwd -P)/$(basename "$1")"); }
KERNEL="$(abspath "$KERNEL")"
BOOT="$(abspath "$BOOT")"
JQ="$(abspath "$JQ")"
FIRECRACKER="$(abspath "$FIRECRACKER")"
RUNNER_SELF="$(abspath "${BASH_SOURCE[0]}")"
echo "fc-runner: $("$FIRECRACKER" --version 2>/dev/null | head -n1)" >&2

WORK="$(mktemp -d -t fc-microvm.XXXXXX)"
# Tests may want to keep $WORK around (e.g. to inspect a written-to
# extra drive after the VM exits). FC_KEEP_WORK=1 disables the trap;
# callers are then responsible for cleanup.
if [[ -z "${FC_KEEP_WORK:-}" ]]; then
  trap 'rm -rf "$WORK"' EXIT
else
  echo "fc-runner: keeping work dir $WORK (FC_KEEP_WORK=1)" >&2
fi

# Resolve a drive's vhost_user_socket string: expands "$VAR" or "${VAR}"
# without eval, and checks FC_DRIVE_SOCK_<id> when "auto" or unset.
resolve_vhost_socket() {
  local raw="$1" id="$2" val=""
  if [[ "$raw" == "auto" ]]; then
    local env_name="FC_DRIVE_SOCK_${id}"
    val="${!env_name:-}"
  elif [[ "$raw" =~ ^\$\{([A-Za-z_][A-Za-z0-9_]*)\}$ ]]; then
    local env_name="${BASH_REMATCH[1]}"
    val="${!env_name:-}"
  elif [[ "$raw" =~ ^\$([A-Za-z_][A-Za-z0-9_]*)$ ]]; then
    local env_name="${BASH_REMATCH[1]}"
    val="${!env_name:-}"
  else
    val="$raw"
  fi
  echo "$val"
}

# Build Firecracker Drive JSON objects from baked @@DRIVES_JSON_RLOC@@ and/or
# runtime FC_DRIVES_JSON (JSON array string or path to JSON file).
ROTATIONAL_SPECS=()
DRIVE_MAP_SPECS=()
DRIVE_SERIAL_MAP_JSON="{}"
RF2_DRIVES_JSON="[]"
RAW_SPECS_JSON="[]"

if [[ -n "@@DRIVES_JSON_RLOC@@" ]]; then
  DRIVES_SPEC_FILE="$(rlocation '@@DRIVES_JSON_RLOC@@')"
  [[ -n "$DRIVES_SPEC_FILE" && -f "$DRIVES_SPEC_FILE" ]] || {
    echo "runner: drives spec not found at @@DRIVES_JSON_RLOC@@" >&2
    exit 1
  }
  RAW_SPECS_JSON="$(cat "$DRIVES_SPEC_FILE")"
fi

if [[ -n "${FC_DRIVES_JSON:-}" ]]; then
  RUNTIME_SPECS_JSON=""
  if [[ "$FC_DRIVES_JSON" == "["* ]]; then
    RUNTIME_SPECS_JSON="$FC_DRIVES_JSON"
  elif [[ -f "$FC_DRIVES_JSON" ]]; then
    RUNTIME_SPECS_JSON="$(cat "$FC_DRIVES_JSON")"
  else
    echo "runner: FC_DRIVES_JSON must be a JSON array or existing file: $FC_DRIVES_JSON" >&2
    exit 1
  fi
  if [[ "${FC_DRIVES_OVERRIDE:-0}" == "1" ]]; then
    RAW_SPECS_JSON="$RUNTIME_SPECS_JSON"
  else
    # Merge by drive id: runtime specs with the same id replace baked ones,
    # and new ids are appended in order.
    RAW_SPECS_JSON="$("$JQ" -cn \
      --argjson base "$RAW_SPECS_JSON" \
      --argjson extra "$RUNTIME_SPECS_JSON" \
      '($extra | map({(.id): .}) | add // {}) as $em
       | ($base | map(if $em[.id] != null then $em[.id] else . end))
         + ($extra | map(select(.id as $id | ($base | map(.id) | index($id)) == null)))')" \
      || { echo "runner: failed to parse/merge FC_DRIVES_JSON" >&2; exit 1; }
  fi
fi

NUM_SPECS="$("$JQ" 'length' <<<"$RAW_SPECS_JSON")"
if [[ "$NUM_SPECS" -gt 0 ]]; then
  if [[ -n "${FC_DRIVES_DIR:-}" ]]; then
    mkdir -p "$FC_DRIVES_DIR"
    DRIVES_DIR_ABS="$(abspath "$FC_DRIVES_DIR")"
  else
    DRIVES_DIR_ABS=""
  fi

  for ((i = 0; i < NUM_SPECS; i++)); do
    spec="$("$JQ" -c ".[$i]" <<<"$RAW_SPECS_JSON")"
    d_id="$("$JQ" -r '.id // empty' <<<"$spec")"
    [[ -n "$d_id" ]] || { echo "runner: drive[$i] missing 'id'" >&2; exit 1; }
    d_cache="$("$JQ" -r '.cache // "Writeback"' <<<"$spec")"
    d_rot="$("$JQ" -r 'if .rotational == true then "1" elif .rotational == false then "0" else "" end' <<<"$spec")"
    if [[ -n "$d_rot" ]]; then
      ROTATIONAL_SPECS+=("${d_id}:${d_rot}")
    fi

    d_vhost="$("$JQ" -r '.vhost_user_socket // empty' <<<"$spec")"
    if [[ -n "$d_vhost" ]]; then
      sock_path="$(resolve_vhost_socket "$d_vhost" "$d_id")"
      if [[ -z "$sock_path" ]]; then
        echo "runner: drive '$d_id' vhost_user_socket '$d_vhost' resolved to empty path" >&2
        exit 1
      fi
      entry="$("$JQ" -cn \
        --arg id "$d_id" \
        --arg cache "$d_cache" \
        --arg sock "$sock_path" \
        '{drive_id: $id, is_root_device: false, cache_type: $cache, socket: $sock}')"
      RF2_DRIVES_JSON="$("$JQ" -cn --argjson arr "$RF2_DRIVES_JSON" --argjson e "$entry" '$arr + [$e]')"
      continue
    fi

    # Regular virtio-block drive
    d_ro="$("$JQ" -r 'if .read_only == true then "true" else "false" end' <<<"$spec")"
    d_discard="$("$JQ" -r 'if .discard == true then "true" else "false" end' <<<"$spec")"
    d_io_engine="$("$JQ" -r '.io_engine // empty' <<<"$spec")"
    if [[ -z "$d_io_engine" ]]; then
      if [[ "$d_discard" == "true" ]]; then
        d_io_engine="Sync"
      else
        d_io_engine="Async"
      fi
    fi
    d_blk_size="$("$JQ" -r '.blk_size // 0' <<<"$spec")"
    d_size_mb="$("$JQ" -r '.size_mb // 0' <<<"$spec")"
    d_img_rloc="$("$JQ" -r '.image_rloc // empty' <<<"$spec")"
    d_img_path="$("$JQ" -r '.image_path // empty' <<<"$spec")"

    if [[ -n "$DRIVES_DIR_ABS" ]]; then
      backing="${DRIVES_DIR_ABS}/${d_id}.img"
    else
      backing="${WORK}/drive-${d_id}.img"
    fi

    if [[ ! -e "$backing" ]]; then
      if [[ -n "$d_img_rloc" ]]; then
        img_src="$(rlocation "$d_img_rloc")"
        [[ -n "$img_src" && -f "$img_src" ]] || {
          echo "runner: drive '$d_id' image not found at $d_img_rloc" >&2
          exit 1
        }
        cp "$img_src" "$backing"
        chmod 0644 "$backing"
      elif [[ -n "$d_img_path" ]]; then
        [[ -f "$d_img_path" ]] || {
          echo "runner: drive '$d_id' image_path not found: $d_img_path" >&2
          exit 1
        }
        cp "$d_img_path" "$backing"
        chmod 0644 "$backing"
      elif [[ "$d_size_mb" -gt 0 ]]; then
        truncate -s "${d_size_mb}M" "$backing"
        chmod 0644 "$backing"
      else
        echo "runner: drive '$d_id' must specify size_mb > 0, image, or vhost_user_socket" >&2
        exit 1
      fi
    fi

    # Firecracker v1.17.0 serves VIRTIO_BLK_T_GET_ID using
    # format!("{}{}{}", st_dev, st_rdev, st_ino) truncated to 20 bytes
    # (for regular files st_rdev == 0). Compute the exact expected guest
    # /sys/block/vdX/serial so guests can map logical drive_id -> vdX via
    # `ofd.drive_map=<id>:<serial>,...` on /proc/cmdline.
    d_serial=""
    if [[ -e "$backing" ]]; then
      d_dev="$(stat -L -c '%d' "$backing" 2>/dev/null || true)"
      d_ino="$(stat -L -c '%i' "$backing" 2>/dev/null || true)"
      if [[ -n "$d_dev" && -n "$d_ino" ]]; then
        d_serial="$(printf '%s0%s' "$d_dev" "$d_ino" | cut -c1-20)"
        DRIVE_MAP_SPECS+=("${d_id}:${d_serial}")
        DRIVE_SERIAL_MAP_JSON="$("$JQ" -cn --argjson m "$DRIVE_SERIAL_MAP_JSON" --arg k "$d_id" --arg v "$d_serial" '$m + {($k): $v}')"
      fi
    fi

    # Build optional rate_limiter object.
    bw_mbps="$("$JQ" -r '.rate.bw_mbps // 0' <<<"$spec")"
    iops="$("$JQ" -r '.rate.iops // 0' <<<"$spec")"
    burst_bw_mb="$("$JQ" -r '.rate.burst_bw_mb // 0' <<<"$spec")"
    burst_ops="$("$JQ" -r '.rate.burst_ops // 0' <<<"$spec")"

    rl_json="null"
    if [[ "$bw_mbps" -gt 0 || "$iops" -gt 0 ]]; then
      rl_json="$("$JQ" -cn \
        --argjson bw "$(( bw_mbps * 1048576 ))" \
        --argjson bbw "$(( burst_bw_mb * 1048576 ))" \
        --argjson ops "$iops" \
        --argjson bops "$burst_ops" \
        '{}
         | (if $bw > 0 then .bandwidth = ({size: $bw, refill_time: 1000} + (if $bbw > 0 then {one_time_burst: $bbw} else {} end)) else . end)
         | (if $ops > 0 then .ops = ({size: $ops, refill_time: 1000} + (if $bops > 0 then {one_time_burst: $bops} else {} end)) else . end)')"
    fi

    entry="$("$JQ" -cn \
      --arg id "$d_id" \
      --arg path "$backing" \
      --argjson ro "$d_ro" \
      --arg cache "$d_cache" \
      --arg io "$d_io_engine" \
      --argjson discard "$d_discard" \
      --argjson blk "$d_blk_size" \
      --argjson rl "$rl_json" \
      '{
         drive_id: $id,
         path_on_host: $path,
         is_root_device: false,
         is_read_only: $ro,
         cache_type: $cache,
         io_engine: $io
       }
       + (if $discard then {discard: true} else {} end)
       + (if $blk > 0 then {blk_size: $blk} else {} end)
       + (if $rl != null then {rate_limiter: $rl} else {} end)')"
    RF2_DRIVES_JSON="$("$JQ" -cn --argjson arr "$RF2_DRIVES_JSON" --argjson e "$entry" '$arr + [$e]')"
  done
fi

# Optional extra drive — when @@EXTRA_DRIVE_RLOC@@ is non-empty, the
# microvm gets a writable virtio-block device backed by a copy of
# that file: /dev/vda in initrd-boot mode (the only drive), /dev/vdb in
# rootfs mode (after the root drive; FC_PERSIST_DISK then follows it).
EXTRA_DRIVE_JSON="null"
if [[ -n "@@EXTRA_DRIVE_RLOC@@" ]]; then
  EXTRA="$(rlocation '@@EXTRA_DRIVE_RLOC@@')"
  [[ -n "$EXTRA" && -f "$EXTRA" ]] || { echo "runner: extra drive not found at @@EXTRA_DRIVE_RLOC@@" >&2; exit 1; }
  cp "$EXTRA" "$WORK/extra.img"
  chmod 0644 "$WORK/extra.img"
  EXTRA_DRIVE_JSON='{"drive_id":"extra","path_on_host":"extra.img","is_root_device":false,"is_read_only":false}'
fi

# Optional network interface — when FC_TAP names a host TAP device, the VM
# gets a virtio-net NIC on it. Empty FC_TAP = no NIC.
NET_JSON="null"
if [[ -n "${FC_TAP:-}" ]]; then
  NET_JSON="$("$JQ" -cn \
    --arg tap "$FC_TAP" \
    --arg mac "${FC_GUEST_MAC:-06:00:AC:10:00:02}" \
    '[{iface_id: "eth0", host_dev_name: $tap, guest_mac: $mac}]')"
fi

CMDLINE_EXTRA="${FC_CMDLINE_EXTRA:-}"
if [[ ${#DRIVE_MAP_SPECS[@]} -gt 0 && "$CMDLINE_EXTRA" != *"ofd.drive_map="* ]]; then
  IFS=,
  CMDLINE_EXTRA="${CMDLINE_EXTRA:+${CMDLINE_EXTRA} }ofd.drive_map=${DRIVE_MAP_SPECS[*]}"
  unset IFS
fi
if [[ ${#ROTATIONAL_SPECS[@]} -gt 0 && "$CMDLINE_EXTRA" != *"ofd.drive_rotational="* ]]; then
  IFS=,
  CMDLINE_EXTRA="${CMDLINE_EXTRA:+${CMDLINE_EXTRA} }ofd.drive_rotational=${ROTATIONAL_SPECS[*]}"
  unset IFS
fi

# Optional persistent data disk (compatibility with FC_PERSIST_DISK).
PERSIST_DRIVE_JSON="null"
if [[ -n "${FC_PERSIST_DISK:-}" ]]; then
  [[ -f "$FC_PERSIST_DISK" ]] || { echo "runner: persist disk not found: $FC_PERSIST_DISK" >&2; exit 1; }
  PERSIST_ABS="$(abspath "$FC_PERSIST_DISK")"
  PERSIST_DRIVE_JSON="$("$JQ" -cn --arg p "$PERSIST_ABS" \
    '{drive_id: "persist", path_on_host: $p, is_root_device: false, is_read_only: false}')"
fi

# Symlink kernel into $WORK; firecracker's path resolver doesn't love
# runfiles paths with ../external/... in them.
ln -sf "$KERNEL" "$WORK/vmlinux.bin"

# Assemble vm.json cleanly using jq.
write_vm_json() {
  local boot_source_json="$1" drives_json="$2"
  "$JQ" -n \
    --argjson bs "$boot_source_json" \
    --argjson net "$NET_JSON" \
    --argjson drives "$drives_json" \
    --argjson vcpus "@@VCPUS@@" \
    --argjson mem "@@MEM_MIB@@" \
    '{
       "boot-source": $bs,
       "drives": $drives,
       "machine-config": {vcpu_count: $vcpus, mem_size_mib: $mem}
     }
     + (if $net != null then {"network-interfaces": $net} else {} end)' \
    > "$WORK/vm.json"
}

if [[ -n "${FC_BOOT_DISK:-}" ]]; then
  [[ -f "$FC_BOOT_DISK" ]] || { echo "runner: boot disk not found: $FC_BOOT_DISK" >&2; exit 1; }
  BOOT_ABS="$(abspath "$FC_BOOT_DISK")"
  ROOT_PART="${FC_ROOT_PART:-/dev/vda2}"
  BS_JSON="$("$JQ" -cn \
    --arg args "@@KERNEL_CMDLINE@@ root=${ROOT_PART} ${CMDLINE_EXTRA}" \
    '{kernel_image_path: "vmlinux.bin", boot_args: $args}')"
  DRIVES_ARR="$("$JQ" -cn \
    --arg p "$BOOT_ABS" \
    --argjson rf2 "$RF2_DRIVES_JSON" \
    '[{drive_id: "boot", path_on_host: $p, is_root_device: false, is_read_only: false}] + $rf2')"
  write_vm_json "$BS_JSON" "$DRIVES_ARR"
else
  case "@@BOOT_KIND@@" in
    initrd)
      ln -sf "$BOOT" "$WORK/initrd.cpio.gz"
      BS_JSON="$("$JQ" -cn \
        --arg args "@@KERNEL_CMDLINE@@ ${CMDLINE_EXTRA}" \
        '{kernel_image_path: "vmlinux.bin", initrd_path: "initrd.cpio.gz", boot_args: $args}')"
      DRIVES_ARR="$("$JQ" -cn \
        --argjson extra "$EXTRA_DRIVE_JSON" \
        --argjson rf2 "$RF2_DRIVES_JSON" \
        '(if $extra != null then [$extra] else [] end) + $rf2')"
      write_vm_json "$BS_JSON" "$DRIVES_ARR"
      ;;
    rootfs)
      # Support persistent rootfs across `fcctl restart` when FC_ROOTFS_PATH
      # is set or FC_PERSIST_ROOTFS=1 with FC_DRIVES_DIR.
      ROOTFS_HOST="rootfs.ext4"
      if [[ -n "${FC_ROOTFS_PATH:-}" ]]; then
        mkdir -p "$(dirname "$FC_ROOTFS_PATH")"
        if [[ ! -f "$FC_ROOTFS_PATH" ]]; then
          cp "$BOOT" "$FC_ROOTFS_PATH"
          chmod 0644 "$FC_ROOTFS_PATH"
        fi
        ROOTFS_HOST="$(abspath "$FC_ROOTFS_PATH")"
      elif [[ "${FC_PERSIST_ROOTFS:-0}" == "1" && -n "${FC_DRIVES_DIR:-}" ]]; then
        mkdir -p "$FC_DRIVES_DIR"
        ROOTFS_TARGET="$(abspath "$FC_DRIVES_DIR")/rootfs.ext4"
        if [[ ! -f "$ROOTFS_TARGET" ]]; then
          cp "$BOOT" "$ROOTFS_TARGET"
          chmod 0644 "$ROOTFS_TARGET"
        fi
        ROOTFS_HOST="$ROOTFS_TARGET"
      else
        cp "$BOOT" "$WORK/rootfs.ext4"
        chmod 0644 "$WORK/rootfs.ext4"
      fi
      BS_JSON="$("$JQ" -cn \
        --arg args "@@KERNEL_CMDLINE@@ root=/dev/vda ${CMDLINE_EXTRA}" \
        '{kernel_image_path: "vmlinux.bin", boot_args: $args}')"
      DRIVES_ARR="$("$JQ" -cn \
        --arg root "$ROOTFS_HOST" \
        --argjson extra "$EXTRA_DRIVE_JSON" \
        --argjson persist "$PERSIST_DRIVE_JSON" \
        --argjson rf2 "$RF2_DRIVES_JSON" \
        '[{drive_id: "rootfs", path_on_host: $root, is_root_device: true, is_read_only: false}]
         + (if $extra != null then [$extra] else [] end)
         + (if $persist != null then [$persist] else [] end)
         + $rf2')"
      write_vm_json "$BS_JSON" "$DRIVES_ARR"
      ;;
    *)
      echo "runner: unknown boot kind: @@BOOT_KIND@@" >&2
      exit 2
      ;;
  esac
fi

# --- RF-3: API socket and control directory setup ---
FC_ARGS=(--config-file vm.json)
NODE_CTL=""
API_SOCK=""
API_SOCK_TMP=""

if [[ "${FC_API:-0}" == "1" ]]; then
  if [[ -n "${FC_CTL_DIR:-}" ]]; then
    IDX="${FC_NODE_IDX:-0}"
    NODE_CTL="${FC_CTL_DIR}/${IDX}"
    mkdir -p "$NODE_CTL"
    # Unix domain socket paths are capped at 107 bytes (SUN_LEN=108). Use a
    # short /tmp socket and symlink $NODE_CTL/api.sock if $NODE_CTL is deep.
    if [[ $(( ${#NODE_CTL} + 9 )) -lt 100 ]]; then
      API_SOCK="${NODE_CTL}/api.sock"
      rm -f "$API_SOCK"
    else
      API_SOCK="/tmp/fc-api-$$-${IDX}.sock"
      API_SOCK_TMP="$API_SOCK"
      rm -f "$API_SOCK"
      ln -sf "$API_SOCK" "${NODE_CTL}/api.sock"
    fi
    printf '%s\n' "$WORK" > "${NODE_CTL}/work_dir"
    "$JQ" --argjson smap "$DRIVE_SERIAL_MAP_JSON" \
      '.drives | to_entries | map(.value + {guest_dev: ("/dev/vd" + ([97 + .key] | implode))} + (if $smap[.value.drive_id] then {serial: $smap[.value.drive_id]} else {} end))' \
      "$WORK/vm.json" > "${NODE_CTL}/drives.json"
    [[ -n "${FC_DRIVES_DIR:-}" ]] && printf '%s\n' "$(abspath "$FC_DRIVES_DIR")" > "${NODE_CTL}/drives_dir"
    [[ -n "${FC_TAP:-}" ]]        && printf '%s\n' "$FC_TAP" > "${NODE_CTL}/tap"
    [[ -n "${FC_BRIDGE:-}" ]]     && printf '%s\n' "$FC_BRIDGE" > "${NODE_CTL}/bridge"
    [[ -n "${FC_NODE_IP:-}" ]]    && printf '%s\n' "$FC_NODE_IP" > "${NODE_CTL}/ip"
    [[ -n "${FC_GUEST_MAC:-}" ]]  && printf '%s\n' "$FC_GUEST_MAC" > "${NODE_CTL}/mac"

    # Record launch environment so `fcctl restart <idx>` can relaunch this VM
    # identically (preserving drives, TAP, MAC, cmdline, and log file).
    {
      printf 'FC_RUNNER=%q\n' "$RUNNER_SELF"
      printf 'FC_API=1\n'
      printf 'FC_CTL_DIR=%q\n' "$(abspath "$FC_CTL_DIR")"
      printf 'FC_NODE_IDX=%q\n' "$IDX"
      printf 'RUNFILES_DIR=%q\n' "$(abspath "$RUNFILES_DIR")"
      [[ -n "${TEST_SRCDIR:-}" ]]        && printf 'TEST_SRCDIR=%q\n' "$TEST_SRCDIR"
      [[ -n "${FC_DRIVES_DIR:-}" ]]      && printf 'FC_DRIVES_DIR=%q\n' "$(abspath "$FC_DRIVES_DIR")"
      [[ -n "${FC_PERSIST_ROOTFS:-}" ]]  && printf 'FC_PERSIST_ROOTFS=%q\n' "$FC_PERSIST_ROOTFS"
      [[ -n "${FC_ROOTFS_PATH:-}" ]]     && printf 'FC_ROOTFS_PATH=%q\n' "$FC_ROOTFS_PATH"
      [[ -n "${FC_TAP:-}" ]]             && printf 'FC_TAP=%q\n' "$FC_TAP"
      [[ -n "${FC_BRIDGE:-}" ]]          && printf 'FC_BRIDGE=%q\n' "$FC_BRIDGE"
      [[ -n "${FC_NODE_IP:-}" ]]         && printf 'FC_NODE_IP=%q\n' "$FC_NODE_IP"
      [[ -n "${FC_GUEST_MAC:-}" ]]       && printf 'FC_GUEST_MAC=%q\n' "$FC_GUEST_MAC"
      [[ -n "${FC_CMDLINE_EXTRA:-}" ]]   && printf 'FC_CMDLINE_EXTRA=%q\n' "$FC_CMDLINE_EXTRA"
      [[ -n "${FC_DRIVES_JSON:-}" ]]     && printf 'FC_DRIVES_JSON=%q\n' "$FC_DRIVES_JSON"
      [[ -n "${FC_DRIVES_OVERRIDE:-}" ]] && printf 'FC_DRIVES_OVERRIDE=%q\n' "$FC_DRIVES_OVERRIDE"
      [[ -n "${FC_PERSIST_DISK:-}" ]]    && printf 'FC_PERSIST_DISK=%q\n' "$(abspath "$FC_PERSIST_DISK")"
      [[ -n "${FC_BOOT_DISK:-}" ]]       && printf 'FC_BOOT_DISK=%q\n' "$(abspath "$FC_BOOT_DISK")"
      [[ -n "${FC_ROOT_PART:-}" ]]       && printf 'FC_ROOT_PART=%q\n' "$FC_ROOT_PART"
      [[ -n "${FC_TIMEOUT:-}" ]]         && printf 'FC_TIMEOUT=%q\n' "$FC_TIMEOUT"
      [[ -n "${FC_LOG_FILE:-}" ]]        && printf 'FC_LOG_FILE=%q\n' "$FC_LOG_FILE"
      [[ -n "${FC_FIRECRACKER:-}" ]]     && printf 'FC_FIRECRACKER=%q\n' "$FIRECRACKER"
      [[ -n "${FC_KEEP_WORK:-}" ]]       && printf 'FC_KEEP_WORK=%q\n' "$FC_KEEP_WORK"
      # Preserve any FC_DRIVE_SOCK_* env vars for RF-9 vhost-user drives.
      while IFS='=' read -r k _; do
        if [[ "$k" == FC_DRIVE_SOCK_* ]]; then
          printf '%s=%q\n' "$k" "${!k}"
        fi
      done < <(env)
    } > "${NODE_CTL}/launch.env"
  else
    if [[ $(( ${#WORK} + 8 )) -lt 100 ]]; then
      API_SOCK="${WORK}/fc.sock"
    else
      API_SOCK="/tmp/fc-api-$$.sock"
      API_SOCK_TMP="$API_SOCK"
    fi
    rm -f "$API_SOCK"
  fi
  FC_ARGS=(--api-sock "$API_SOCK" --config-file vm.json)
else
  FC_ARGS=(--no-api --config-file vm.json)
fi

cleanup_runner() {
  [[ -n "$API_SOCK_TMP" ]] && rm -f "$API_SOCK_TMP"
  if [[ -z "${FC_KEEP_WORK:-}" ]]; then
    rm -rf "$WORK"
  fi
}
trap cleanup_runner EXIT

cd "$WORK"

if [[ -n "${FC_TIMEOUT:-}" ]]; then
  set +e
  if [[ -n "$NODE_CTL" ]]; then
    # Start Firecracker directly so $NODE_CTL/pid holds Firecracker's own PID
    # (not a `timeout` wrapper), and enforce FC_TIMEOUT with a watchdog.
    "$FIRECRACKER" "${FC_ARGS[@]}" &
    fc_pid=$!
    printf '%s\n' "$fc_pid" > "${NODE_CTL}/pid"
    timed_out_flag="${WORK}/.timed_out"
    (
      sleep "${FC_TIMEOUT}"
      if kill -0 "$fc_pid" 2>/dev/null; then
        : > "$timed_out_flag"
        kill -9 "$fc_pid" 2>/dev/null || true
      fi
    ) &
    wd_pid=$!
    wait "$fc_pid"
    rc=$?
    kill "$wd_pid" 2>/dev/null || true
    wait "$wd_pid" 2>/dev/null || true
    if [[ -f "$timed_out_flag" ]]; then
      echo "fc-runner: FC_TIMEOUT=${FC_TIMEOUT}s reached, VM killed (exit 0)" >&2
      exit 0
    fi
    exit "$rc"
  else
    timeout --foreground -s KILL "${FC_TIMEOUT}" "$FIRECRACKER" "${FC_ARGS[@]}"
    rc=$?
    set -e
    # 124 = timeout reached, 137 = killed (128+9). Both are intentional kills.
    if [[ $rc -eq 124 || $rc -eq 137 ]]; then
      echo "fc-runner: FC_TIMEOUT=${FC_TIMEOUT}s reached, VM killed (exit 0)" >&2
      exit 0
    fi
    exit "$rc"
  fi
fi

if [[ -n "$NODE_CTL" ]]; then
  printf '%s\n' "$$" > "${NODE_CTL}/pid"
fi
exec "$FIRECRACKER" "${FC_ARGS[@]}"
