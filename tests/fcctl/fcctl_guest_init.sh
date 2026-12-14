#!/bin/sh
# Guest PID 1 for tests/fcctl: brings up loopback, prints readiness marker,
# and execs the HTTP fcctl_agent on :9000.
set -u
export PATH=/bin:/sbin:/usr/bin:/usr/sbin

mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev

ip link set lo up 2>/dev/null || true
SELF="$(ip -4 addr show eth0 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1)"
echo "FCCTL_GUEST_READY ip=${SELF}"
exec /sbin/fcctl_agent
