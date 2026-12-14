#!/bin/sh
# Guest PID 1 for tests/drives: mounts virtual filesystems, runs drive_check,
# also mounts the read-only seed drive to confirm its payload, then reboots.
set -u
export PATH=/bin:/sbin:/usr/bin:/usr/sbin

mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev

echo "DRIVES_INIT_START"
echo "CMDLINE=$(cat /proc/cmdline)"

/sbin/drive_check
rc=$?

# Verify read-only seed image contents by resolving ro0's virtio serial from
# ofd.drive_map on /proc/cmdline and matching /sys/block/vd*/serial.
RO0_SER="$(sed -n 's/.*ofd\.drive_map=[^ ]*ro0:\([^, ]*\).*/\1/p' /proc/cmdline)"
for d in /sys/block/vd*; do
  if [ -n "$RO0_SER" ] && [ "$(cat "$d/serial" 2>/dev/null)" = "$RO0_SER" ]; then
    dev="/dev/$(basename "$d")"
    mkdir -p /mnt/ro0
    if mount -t ext4 -o ro "$dev" /mnt/ro0 2>/dev/null; then
      echo "RO0_PAYLOAD=$(cat /mnt/ro0/data/payload.txt 2>/dev/null)"
      umount /mnt/ro0
    else
      echo "RO0_MOUNT_FAILED"
    fi
  fi
done

echo "DRIVES_INIT_EXIT=$rc"
reboot -f
sleep 5
