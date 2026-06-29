#!/usr/bin/env bash
#
# host-prep.sh — reserve 1 GB hugepages on the Proxmox host for cSRX's srxpfe.
#
# Why: srxpfe's DPDK mempool requires ONE physically-contiguous memory segment.
# 2 MB hugepages (even runtime-allocated banks) are too scattered -> srxpfe aborts
# with "Cannot Init mempool with more than 1 physical memory segment". 1 GB pages
# are each one contiguous segment, but the kernel can only reserve them reliably at
# BOOT (runtime allocation fails on any non-fresh host due to fragmentation). So we
# add them to the kernel command line and you reboot once.
#
# Sizing: one CSRX-2CPU-2G instance uses ~2-4x 1 GB pages; CSRX-4CPU-8G needs more.
# Default reserves 6 GB. Adjust --count for more instances / bigger profiles.
#
# Supports both Proxmox boot stacks (GRUB and systemd-boot via proxmox-boot-tool,
# and plain GRUB via /etc/default/grub).  Run as root on the host, then reboot.
#
# Usage:  host-prep.sh [--count N]      (default N=6 -> 6x 1 GB pages)

set -euo pipefail
COUNT=6
[ "${1:-}" = "--count" ] && COUNT="${2:?}"

PARAMS="default_hugepagesz=1G hugepagesz=1G hugepages=${COUNT}"
grep -q pdpe1gb /proc/cpuinfo || { echo "ERROR: CPU lacks 1 GB hugepage support (pdpe1gb)" >&2; exit 1; }

added=0
if [ -f /etc/kernel/cmdline ]; then
    # systemd-boot / ZFS-on-root style (proxmox-boot-tool)
    if ! grep -q 'hugepagesz=1G' /etc/kernel/cmdline; then
        sed -i "s|\$| ${PARAMS}|" /etc/kernel/cmdline
        added=1
    fi
fi
if [ -f /etc/default/grub ] && grep -q '^GRUB_CMDLINE_LINUX_DEFAULT' /etc/default/grub; then
    if ! grep -q 'hugepagesz=1G' /etc/default/grub; then
        cp /etc/default/grub /etc/default/grub.bak-csrx
        sed -i "s|\(GRUB_CMDLINE_LINUX_DEFAULT=\"[^\"]*\)\"|\1 ${PARAMS}\"|" /etc/default/grub
        added=1
    fi
fi
[ "$added" = 1 ] || { echo "hugepage params already present; nothing to do."; exit 0; }

echo ">> refreshing boot config ..."
if command -v proxmox-boot-tool >/dev/null && proxmox-boot-tool status >/dev/null 2>&1; then
    proxmox-boot-tool refresh
else
    update-grub
fi

cat <<EOF

>> Done. Added: ${PARAMS}
>> REBOOT the host, then confirm:
     grep -E 'HugePages_Total|Hugepagesize' /proc/meminfo
   should show HugePages_Total: ${COUNT} and Hugepagesize: 1048576 kB
EOF
