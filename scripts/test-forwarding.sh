#!/usr/bin/env bash
#
# test-forwarding.sh — prove a deployed cSRX LXC actually forwards traffic.
#
# Builds a throwaway lab on the host: two network namespaces (h1, h2) wired through
# two Linux bridges to the cSRX's eth1 (ge-0/0/0) and eth2 (ge-0/0/1), pushes a
# minimal Junos config, then runs ping + iperf3 through the firewall.
#
#   h1 10.0.1.2 --[br-csrx-a]-- eth1/ge-0/0/0  cSRX  ge-0/0/1/eth2 --[br-csrx-b]-- 10.0.2.2 h2
#
# routing mode: h1/h2 on different subnets, cSRX routes between zones.
# wire mode:    h1/h2 on the SAME subnet, cSRX is a transparent L2 secure-wire.
#
# NOTE: checksum offload is disabled on the veth legs — the AF_PACKET datapath
# corrupts forwarded TCP checksums otherwise (ICMP is unaffected). GSO/TSO must
# stay OFF too (large segments collapse cSRX throughput).
#
# Requires the cSRX bridges to be the two named below; iperf3 for the throughput run.
#
# Usage:  test-forwarding.sh --ctid 950 [--forward routing|wire] \
#                            [--bridge-a br-csrx-a] [--bridge-b br-csrx-b] [--cleanup]

set -euo pipefail
CTID=""; FORWARD="routing"; BRA="br-csrx-a"; BRB="br-csrx-b"; CLEANUP=0
while [ $# -gt 0 ]; do case "$1" in
    --ctid) CTID="$2"; shift 2;;
    --forward) FORWARD="$2"; shift 2;;
    --bridge-a) BRA="$2"; shift 2;;
    --bridge-b) BRB="$2"; shift 2;;
    --cleanup) CLEANUP=1; shift;;
    *) echo "unknown option: $1" >&2; exit 1;;
esac; done
[ -n "$CTID" ] || { echo "ERROR: --ctid required" >&2; exit 1; }

teardown() {
    for ns in csrxh1 csrxh2; do ip netns del "$ns" 2>/dev/null || true; done
    ip link del vh1 2>/dev/null || true; ip link del vh2 2>/dev/null || true
}
if [ "$CLEANUP" = 1 ]; then teardown; ip link del "$BRA" 2>/dev/null||true; ip link del "$BRB" 2>/dev/null||true; echo "cleaned up"; exit 0; fi

if [ "$FORWARD" = wire ]; then H1=10.0.0.1; H2=10.0.0.2; GW1=""; GW2=""; else H1=10.0.1.2; H2=10.0.2.2; GW1=10.0.1.1; GW2=10.0.2.1; fi

echo ">> (re)building test bridges + namespaces"
teardown
for b in "$BRA" "$BRB"; do ip link del "$b" 2>/dev/null||true; ip link add "$b" type bridge; ip link set "$b" up; done
# the cSRX's eth1/eth2 must already be on $BRA/$BRB (set via deploy.sh --bridges)
ip netns add csrxh1; ip netns add csrxh2
ip link add vh1 type veth peer name vh1c; ip link add vh2 type veth peer name vh2c
ip link set vh1 master "$BRA" up; ip link set vh2 master "$BRB" up
ip link set vh1c netns csrxh1; ip link set vh2c netns csrxh2
ip netns exec csrxh1 sh -c "ip addr add ${H1}/24 dev vh1c; ip link set vh1c up; ip link set lo up; ethtool -K vh1c tx off tso off gso off gro off 2>/dev/null||true; ${GW1:+ip route add default via $GW1}"
ip netns exec csrxh2 sh -c "ip addr add ${H2}/24 dev vh2c; ip link set vh2c up; ip link set lo up; ethtool -K vh2c tx off tso off gso off gro off 2>/dev/null||true; ${GW2:+ip route add default via $GW2}"

if [ "$FORWARD" = routing ]; then
    echo ">> pushing routing config (interfaces + zones + permit-all)"
    pct exec "$CTID" -- cli -c "configure; \
        set interfaces ge-0/0/0 unit 0 family inet address 10.0.1.1/24; \
        set interfaces ge-0/0/1 unit 0 family inet address 10.0.2.1/24; \
        set security zones security-zone trust interfaces ge-0/0/0.0 host-inbound-traffic system-services all; \
        set security zones security-zone trust interfaces ge-0/0/0.0 host-inbound-traffic protocols all; \
        set security zones security-zone untrust interfaces ge-0/0/1.0 host-inbound-traffic system-services all; \
        set security zones security-zone untrust interfaces ge-0/0/1.0 host-inbound-traffic protocols all; \
        set security policies default-policy permit-all; \
        commit and-quit" >/dev/null 2>&1 || true
    echo ">> waiting ~30s for the mgd<->PFE handshake + tap sync ..."
    sleep 30
fi

echo "== ICMP through cSRX (h1 -> $H2) =="
ip netns exec csrxh1 ping -c4 -W2 "$H2" || true
if command -v iperf3 >/dev/null; then
    echo "== TCP throughput through cSRX =="
    pkill iperf3 2>/dev/null || true
    ip netns exec csrxh2 iperf3 -s -1 -D >/dev/null 2>&1; sleep 1
    ip netns exec csrxh1 iperf3 -c "$H2" -t 6 -i 0 2>&1 | grep -iE "sender|receiver" || true
fi
echo ">> done. Tear down with: $0 --ctid $CTID --cleanup"
