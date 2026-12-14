#!/bin/sh
# Guest PID 1 for tests/kernel (RF-1 / RF-8): verifies all required kernel
# config options in /proc/config.gz, configfs/debugfs mounts, null_blk and
# scsi_debug block devices, and ublk control + USER_RECOVERY_REISSUE flags.
set -u
export PATH=/bin:/sbin:/usr/bin:/usr/sbin

mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev

fail() {
  echo "KERNEL_CHECK_FAIL: $*"
  reboot -f
  sleep 5
  exit 1
}

if [ ! -f /proc/config.gz ]; then
  fail "/proc/config.gz missing (CONFIG_IKCONFIG_PROC)"
fi

zcat /proc/config.gz > /tmp/kconfig || fail "zcat /proc/config.gz failed"

REQUIRED_OPTS="
CONFIG_IKCONFIG_PROC
CONFIG_IO_URING
CONFIG_BLK_DEV_UBLK
CONFIG_BLK_DEV_NBD
CONFIG_MD
CONFIG_BLK_DEV_DM
CONFIG_DM_FLAKEY
CONFIG_DM_DELAY
CONFIG_DM_DUST
CONFIG_DM_LOG_WRITES
CONFIG_DM_SNAPSHOT
CONFIG_BLK_DEV_NULL_BLK
CONFIG_CONFIGFS_FS
CONFIG_SCSI
CONFIG_BLK_DEV_SD
CONFIG_SCSI_DEBUG
CONFIG_FAULT_INJECTION
CONFIG_FAULT_INJECTION_DEBUG_FS
CONFIG_FAIL_MAKE_REQUEST
CONFIG_FAIL_IO_TIMEOUT
CONFIG_BLK_DEBUG_FS
CONFIG_BLK_CGROUP_IOLATENCY
CONFIG_BLK_DEV_INTEGRITY
CONFIG_BTRFS_FS
CONFIG_EXT4_FS
CONFIG_XFS_FS
CONFIG_DEBUG_FS
"

missing=""
for opt in $REQUIRED_OPTS; do
  if ! grep -qx "${opt}=y" /tmp/kconfig; then
    missing="${missing} ${opt}"
  fi
done
if [ -n "$missing" ]; then
  fail "missing kernel options:${missing}"
fi
echo "KERNEL_CONFIG_OK"

# Verify configfs and debugfs mount cleanly.
mkdir -p /sys/kernel/config /sys/kernel/debug
mount -t configfs configfs /sys/kernel/config || fail "mount configfs failed"
mount -t debugfs debugfs /sys/kernel/debug || fail "mount debugfs failed"
echo "KERNEL_PSEUDOFS_OK"

# Verify null_blk configfs directory exists and can create a nullb device.
if [ -d /sys/kernel/config/nullb ]; then
  mkdir -p /sys/kernel/config/nullb/smoke0
  echo 16 > /sys/kernel/config/nullb/smoke0/size
  echo 1 > /sys/kernel/config/nullb/smoke0/memory_backed
  echo 1 > /sys/kernel/config/nullb/smoke0/power
  if [ -b /dev/nullb0 ] || [ -d /sys/block/nullb0 ]; then
    echo "KERNEL_NULLBLK_OK"
  else
    fail "nullb0 device did not appear"
  fi
  echo 0 > /sys/kernel/config/nullb/smoke0/power
  rmdir /sys/kernel/config/nullb/smoke0
else
  fail "/sys/kernel/config/nullb missing"
fi

# Verify scsi_debug exposes a SCSI disk (/sys/block/sd*).
if ls /sys/block/sd* >/dev/null 2>&1; then
  echo "KERNEL_SCSIDEBUG_OK"
else
  fail "no /sys/block/sd* from scsi_debug"
fi

# Verify /dev/mapper/control exists (device-mapper built-in).
if [ -c /dev/mapper/control ] || [ -c /dev/dm-control ] || grep -q device-mapper /proc/misc; then
  echo "KERNEL_DM_OK"
else
  fail "device-mapper not registered in /proc/misc"
fi

# Run the ublk smoke test (verifies /dev/ublk-control + UBLK_F_USER_RECOVERY_REISSUE).
if /sbin/ublk_smoke; then
  echo "KERNEL_TEST_PASS"
else
  fail "ublk_smoke failed"
fi

reboot -f
sleep 5
