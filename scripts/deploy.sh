#!/usr/bin/env bash
#
# deploy.sh — create a Juniper cSRX as a native, privileged Proxmox LXC.
#
# Encodes every requirement we found the hard way (see ../docs/FINDINGS.md):
#   * privileged + apparmor unconfined + all caps + /dev/net/tun + autodev
#   * /dev/shm tmpfs          -> jrestartd's POSIX semaphores (else the CT exits)
#   * cpulimit, NOT --cores   -> --cores pins a scattered cpuset; DPDK's coremask
#                                wants cpu0/cpu1 and rte_panic's on a bad affinity
#   * /dev/hugepages + 1G pages-> srxpfe's mempool needs ONE contiguous segment
#   * memlock unlimited        -> srxpfe mlocks its uheap
#   * entrypoint /etc/rc.local init + cmode console
#   * eth0 = mgmt, eth1.. = revenue ports (ge-0/0/0, ge-0/0/1, ...)
#
# Usage:
#   deploy.sh --ctid 950 --rootfs /var/lib/vz/template/cache/csrx-21.2R3.8-rootfs.tar.gz \
#             --driver poll --forward routing --bridges vmbr0,vmbr1,vmbr2,vmbr3
#
# Options:
#   --ctid N            container id (required)
#   --rootfs PATH       rootfs tarball from build-rootfs.sh (required)
#   --storage NAME      rootfs storage pool         (default: local-lvm)
#   --memory MB         RAM                          (default: 4096)
#   --rootfs-size GB    root disk                    (default: 8)
#   --driver MODE       interrupt | poll            (default: interrupt)
#   --forward MODE      routing | wire              (default: routing)
#   --size PROFILE      CSRX_SIZE (CSRX-2CPU-2G | CSRX-2CPU-4G | CSRX-4CPU-8G | large)
#                                                    (default: CSRX-2CPU-2G)
#   --cpulimit N        cpu quota                    (default: 2; bump for poll/4CPU)
#   --hugepages yes|no  use 1G hugepages (poll & large profiles need yes)
#                                                    (default: yes)
#   --bridges b0,b1,..  CSV of bridges: first = mgmt (eth0), rest = revenue ports.
#                       Need >= 3 entries: cSRX wants CSRX_PORT_NUM (3) eth ifaces,
#                       and with only 2 revenue ports mgd rejects ge-0/0/1.
#                                                    (default: vmbr0,vmbr1,vmbr2,vmbr3)
#   --hostname NAME     (default: csrx-<ctid>)
#   --start             start the CT after creating

set -euo pipefail

CTID=""; ROOTFS=""; STORAGE="local-lvm"; MEMORY=4096; DISK=8
DRIVER="interrupt"; FORWARD="routing"; SIZE="CSRX-2CPU-2G"; CPULIMIT=2; HUGEPAGES="yes"
BRIDGES="vmbr0,vmbr1,vmbr2,vmbr3"; HOSTNAME=""; DOSTART=0
while [ $# -gt 0 ]; do case "$1" in
    --ctid) CTID="$2"; shift 2;;
    --rootfs) ROOTFS="$2"; shift 2;;
    --storage) STORAGE="$2"; shift 2;;
    --memory) MEMORY="$2"; shift 2;;
    --rootfs-size) DISK="$2"; shift 2;;
    --driver) DRIVER="$2"; shift 2;;
    --forward) FORWARD="$2"; shift 2;;
    --size) SIZE="$2"; shift 2;;
    --cpulimit) CPULIMIT="$2"; shift 2;;
    --hugepages) HUGEPAGES="$2"; shift 2;;
    --bridges) BRIDGES="$2"; shift 2;;
    --hostname) HOSTNAME="$2"; shift 2;;
    --start) DOSTART=1; shift;;
    *) echo "unknown option: $1" >&2; exit 1;;
esac; done

[ -n "$CTID" ] && [ -n "$ROOTFS" ] || { echo "ERROR: --ctid and --rootfs are required" >&2; exit 1; }
[ -f "$ROOTFS" ] || { echo "ERROR: rootfs '$ROOTFS' not found" >&2; exit 1; }
[ -z "$HOSTNAME" ] && HOSTNAME="csrx-$CTID"
IFS=',' read -r -a BR <<< "$BRIDGES"
[ "${#BR[@]}" -ge 3 ] || { echo "ERROR: need >=3 bridges (1 mgmt + >=2 revenue)" >&2; exit 1; }
CONF="/etc/pve/lxc/${CTID}.conf"

echo ">> creating CT $CTID ($HOSTNAME) from $ROOTFS"
# locally-administered MAC derived from ctid; eth0 = mgmt
pct create "$CTID" "$ROOTFS" \
    --hostname "$HOSTNAME" --memory "$MEMORY" --rootfs "${STORAGE}:${DISK}" \
    --ostype unmanaged --unprivileged 0 --swap 0 --cmode console --onboot 0 \
    --cpulimit "$CPULIMIT" \
    --net0 "name=eth0,bridge=${BR[0]},hwaddr=02:00:00:$(printf '%02x:%02x' $((CTID/256)) $((CTID%256))):00,ip=dhcp"
# revenue ports eth1..ethN
for i in $(seq 1 $(( ${#BR[@]} - 1 ))); do
    pct set "$CTID" --net$i "name=eth$i,bridge=${BR[$i]},hwaddr=02:00:00:$(printf '%02x:%02x' $((CTID/256)) $((CTID%256))):$(printf '%02x' $i)"
done

echo ">> appending cSRX LXC knobs to $CONF"
{
    echo "lxc.init.cmd: /etc/rc.local init"
    echo "lxc.apparmor.profile: unconfined"
    echo "lxc.cap.drop:"
    echo "lxc.autodev: 1"
    echo "lxc.mount.entry: /dev/net dev/net none bind,create=dir"
    echo "lxc.cgroup2.devices.allow: c 10:200 rwm"
    echo "lxc.mount.entry: tmpfs dev/shm tmpfs rw,nosuid,nodev,create=dir 0 0"
    echo "lxc.prlimit.memlock: unlimited"
    echo "lxc.environment: PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    echo "lxc.environment: TERM=vt100"
    [ "$HUGEPAGES" = "yes" ] && echo "lxc.mount.entry: /dev/hugepages dev/hugepages none bind,create=dir,optional 0 0"
} >> "$CONF"

echo ">> setting csrxrc: driver=$DRIVER forward=$FORWARD size=$SIZE hugepages=$HUGEPAGES"
pct mount "$CTID" >/dev/null
RC="/var/lib/lxc/${CTID}/rootfs/var/local/csrxrc"
[ -f "$RC" ] || { echo "ERROR: csrxrc not found at $RC after mount" >&2; pct unmount "$CTID" || true; exit 1; }
sed -i \
    -e "s/^export CSRX_PACKET_DRIVER=.*/export CSRX_PACKET_DRIVER=$DRIVER/" \
    -e "s/^export CSRX_FORWARD_MODE=.*/export CSRX_FORWARD_MODE=$FORWARD/" \
    -e "s/^export CSRX_SIZE=.*/export CSRX_SIZE=$SIZE/" \
    -e "s/^export CSRX_HUGEPAGES=.*/export CSRX_HUGEPAGES=$HUGEPAGES/" \
    "$RC"
grep -E 'PACKET_DRIVER|FORWARD_MODE|CSRX_SIZE|HUGEPAGES' "$RC"
pct unmount "$CTID"

if [ "$DOSTART" = 1 ]; then
    echo ">> starting CT $CTID"
    pct start "$CTID"
    echo ">> started. cSRX/srxpfe take ~60-90s for the mgd<->PFE handshake."
    echo "   Configure ge interfaces then give it time; see scripts/test-forwarding.sh."
else
    echo ">> created (not started). Start with: pct start $CTID"
fi
