#!/bin/sh
# /sbin/init — PID 1 for a real multi-node k3s firecracker microVM
# (CRITERIA "No stub tests"). Unlike the single-node k3s_init.sh (which uses
# a dummy interface and only talks to 127.0.0.1), this boots on the REAL
# eth0 the cluster orchestrator wired through a shared bridge, so a server
# VM and agent VMs form a genuine cluster over virtio-net.
#
# Role + join parameters come from the kernel cmdline:
#   ofd.role=server|agent
#   ofd.node=<node-name>
#   ofd.token=<shared cluster token>
#   ofd.server=<server IP>            (agents and secondary servers)
#   ofd.expect=<N>                    (primary server: nodes to wait for Ready)
#   ofd.cluster_init=1                (primary server when servers > 1)
#   ofd.hold=1                        (host-driven cluster test: emit kubeconfig
#                                      and stay up until host tears down)
#   ofd.drive_map=<id>:<serial>,...   (RF-2 virtio serial mapping)
#   ofd.drive_rotational=<id>:<0|1>,...(RF-5 rotational sysfs override)
#
# Console markers the orchestrator greps:
#   K3SC_BOOTING / K3SC_ROLE:<role>:<node>:<ip>
#   K3SC_AGENT_UP            — agent started k3s agent
#   K3SC_CLUSTER_READY nodes=<n>   — server saw <expect> nodes Ready
#   K3SC_CLUSTER_FAILED            — server timed out
#   ===KUBECONFIG_BEGIN=== ... ===KUBECONFIG_END=== (when ofd.hold=1)
set -u
PATH=/usr/local/bin:/bin:/sbin:/usr/bin:/usr/sbin
export PATH
log() { printf '[k3sc] %s\n' "$*" > /dev/console; }
marker() { printf '%s\n' "$*" > /dev/console; }

mkdir -p /proc /sys /dev /tmp /run /var/run /var/log
mount -t proc proc /proc 2>/dev/null || true
mount -t sysfs sysfs /sys 2>/dev/null || true
mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
mount -t tmpfs tmpfs /tmp 2>/dev/null || true
mount -t tmpfs tmpfs /run 2>/dev/null || true

# CSI Bidirectional mount propagation requires a shared root mount (RF-5).
mount --make-rshared / 2>/dev/null || mount -o rshared / 2>/dev/null || \
  log "warning: failed to make / rshared"

# Pseudo-filesystems needed by null_blk (configfs) and fault injection (debugfs).
mkdir -p /sys/kernel/config /sys/kernel/debug
mountpoint -q /sys/kernel/config 2>/dev/null || mount -t configfs configfs /sys/kernel/config 2>/dev/null || true
mountpoint -q /sys/kernel/debug 2>/dev/null  || mount -t debugfs debugfs /sys/kernel/debug 2>/dev/null || true

mkdir -p /sys/fs/cgroup
mountpoint -q /sys/fs/cgroup 2>/dev/null || mount -t cgroup2 cgroup2 /sys/fs/cgroup 2>/dev/null || true
if [ -w /sys/fs/cgroup/cgroup.subtree_control ]; then
  for ctrl in +io +cpu +memory; do
    echo "$ctrl" > /sys/fs/cgroup/cgroup.subtree_control 2>/dev/null || true
  done
fi

CMDLINE="$(cat /proc/cmdline)"
field() { echo "$CMDLINE" | sed -n "s/.*$1=\([^ ]*\).*/\1/p"; }
ROLE="$(field ofd.role)"; [ -n "$ROLE" ] || ROLE=server
NODE="$(field ofd.node)"; [ -n "$NODE" ] || NODE="node0"
TOKEN="$(field ofd.token)"; [ -n "$TOKEN" ] || TOKEN=ofdclustertoken
SERVER="$(field ofd.server)"
EXPECT="$(field ofd.expect)"; [ -n "$EXPECT" ] || EXPECT=1
HOLD="$(field ofd.hold)"; [ -n "$HOLD" ] || HOLD=0
CLUSTER_INIT="$(field ofd.cluster_init)"; [ -n "$CLUSTER_INIT" ] || CLUSTER_INIT=0
DRIVE_MAP="$(field ofd.drive_map)"
DRIVE_ROT="$(field ofd.drive_rotational)"

# Apply ofd.drive_rotational=<id>:<0|1>,... via ofd.drive_map serial lookup (RF-5).
if [ -n "$DRIVE_ROT" ]; then
  OLD_IFS="$IFS"; IFS=,
  for pair in $DRIVE_ROT; do
    did="${pair%%:*}"
    val="${pair#*:}"
    [ -n "$did" ] && [ -n "$val" ] || continue
    ser="$did"
    if [ -n "$DRIVE_MAP" ]; then
      mapped="$(echo ",$DRIVE_MAP," | sed -n "s/.*,$did:\([^,]*\),.*/\1/p")"
      [ -n "$mapped" ] && ser="$mapped"
    fi
    for bd in /sys/block/vd*; do
      [ -d "$bd" ] || continue
      if [ "$(cat "$bd/serial" 2>/dev/null || true)" = "$ser" ] || [ "$(basename "$bd")" = "$did" ]; then
        echo "$val" > "$bd/queue/rotational" 2>/dev/null || true
      fi
    done
  done
  IFS="$OLD_IFS"
fi

hostname "$NODE" 2>/dev/null || true
ip link set lo up 2>/dev/null || true
# eth0 is addressed by the kernel ip= autoconfig; capture our IP + ensure a
# default route exists (k3s' kubelet needs one).
SELF="$(ip -4 addr show eth0 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1)"
GW="$(echo "$CMDLINE" | sed -n 's/.*ip=[0-9.]*::\([0-9.]*\):.*/\1/p')"
[ -n "$GW" ] && ip route show default 2>/dev/null | grep -q default || ip route add default via "$GW" dev eth0 2>/dev/null || true

marker "K3SC_BOOTING"
marker "K3SC_ROLE:${ROLE}:${NODE}:${SELF}"

# Preload any baked OCI image tarballs into k3s' auto-import dir so pods never
# try to pull from an external registry.
mkdir -p /var/lib/rancher/k3s/agent/images
for img in /etc/images/*.tar /etc/images/*.tar.gz /etc/images/*.tgz; do
  [ -f "$img" ] || continue
  cp "$img" /var/lib/rancher/k3s/agent/images/
  log "preloaded image $(basename "$img")"
done

# Flags common to server + agent. --flannel-backend is SERVER-ONLY (k3s
# agent fatals on it); only --flannel-iface is shared.
COMMON="--flannel-iface=eth0 \
  --kube-proxy-arg=proxy-mode=iptables --node-name=${NODE} --node-ip=${SELF}"

if [ "$ROLE" = "server" ]; then
  EXTRA_SERVER=""
  if [ "$CLUSTER_INIT" = "1" ]; then
    EXTRA_SERVER="--cluster-init"
  elif [ -n "$SERVER" ] && [ "$SERVER" != "$SELF" ]; then
    EXTRA_SERVER="--server https://${SERVER}:6443"
  fi
  EXEC="/usr/local/bin/k3s server --token ${TOKEN} ${EXTRA_SERVER} \
    --flannel-backend=host-gw \
    --disable=traefik,servicelb,metrics-server --disable-helm-controller \
    --disable-network-policy --write-kubeconfig-mode=644 \
    --tls-san=${SELF} --tls-san=127.0.0.1 --advertise-address=${SELF} \
    --cluster-cidr=10.244.0.0/16 --service-cidr=10.43.0.0/16 \
    --cluster-dns=10.43.0.10 --data-dir=/var/lib/rancher/k3s ${COMMON}"
else
  EXEC="/usr/local/bin/k3s agent --token ${TOKEN} \
    --server https://${SERVER}:6443 --data-dir=/var/lib/rancher/k3s ${COMMON}"
fi

log "starting ($ROLE): $EXEC"
( $EXEC > /var/log/k3s.log 2>&1 ) &
K3S_PID=$!

# Secondary servers and agents just join and stay up.
if [ "$ROLE" != "server" ] || ( [ -n "$SERVER" ] && [ "$SERVER" != "$SELF" ] ); then
  sleep 12
  marker "K3SC_AGENT_UP"
  if [ "$HOLD" = "1" ]; then
    while kill -0 "$K3S_PID" 2>/dev/null; do sleep 5; done
    log "k3s ($ROLE) exited; tail:"
    tail -n 30 /var/log/k3s.log > /dev/console 2>&1 || true
    marker "K3SC_AGENT_EXITED"
    /sbin/reboot -f; sleep 5; exit 0
  fi
  log "agent k3s.log (first 40 lines):"
  head -n 40 /var/log/k3s.log > /dev/console 2>&1 || true
  n=0
  while kill -0 "$K3S_PID" 2>/dev/null && [ "$n" -lt 30 ]; do sleep 5; n=$((n+1)); done
  log "agent k3s.log tail:"
  tail -n 30 /var/log/k3s.log > /dev/console 2>&1 || true
  marker "K3SC_AGENT_EXITED"
  /sbin/reboot -f; sleep 5; exit 0
fi

# Primary server: wait until EXPECT nodes are Ready.
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
deadline=$(( $(awk '{print int($1)}' /proc/uptime) + 220 ))
ready=0
while :; do
  now=$(awk '{print int($1)}' /proc/uptime)
  [ "$now" -ge "$deadline" ] && break
  kill -0 "$K3S_PID" 2>/dev/null || { log "k3s server exited early"; break; }
  if [ -f "$KUBECONFIG" ]; then
    n=$(/usr/local/bin/k3s kubectl get nodes --no-headers 2>/dev/null | grep -cE '[[:space:]]Ready[[:space:]]')
    [ -n "$n" ] || n=0
    log "ready nodes=$n / expect=$EXPECT"
    if [ "$n" -ge "$EXPECT" ]; then ready=1; break; fi
  fi
  sleep 3
done

if [ "$ready" = 1 ]; then
  # Apply any baked manifests once the cluster is Ready.
  for m in /etc/manifests/*.yaml /etc/manifests/*.yml; do
    [ -f "$m" ] || continue
    log "applying manifest $(basename "$m")"
    if ! /usr/local/bin/k3s kubectl apply -f "$m" > /dev/console 2>&1; then
      log "manifest $(basename "$m") apply failed (continuing)"
    fi
  done
  if [ "$HOLD" = "1" ]; then
    marker "===KUBECONFIG_BEGIN==="
    sed "s|127.0.0.1|${SELF}|g" "$KUBECONFIG" > /dev/console
    marker "===KUBECONFIG_END==="
  fi
  marker "K3SC_CLUSTER_READY nodes=${EXPECT}"
  /usr/local/bin/k3s kubectl get nodes --no-headers > /dev/console 2>&1 || true
else
  marker "K3SC_CLUSTER_FAILED"
  /usr/local/bin/k3s kubectl get nodes > /dev/console 2>&1 || true
  tail -n 40 /var/log/k3s.log > /dev/console 2>&1 || true
fi

if [ "$HOLD" = "1" ] && [ "$ready" = 1 ]; then
  while kill -0 "$K3S_PID" 2>/dev/null; do sleep 5; done
  log "k3s server exited; tail:"
  tail -n 40 /var/log/k3s.log > /dev/console 2>&1 || true
fi

# reboot, not poweroff: with reboot=k on the cmdline the guest reboot makes
# firecracker exit; a powered-off guest would just halt until killed.
sleep 1
/sbin/reboot -f
sleep 5
exit 0
