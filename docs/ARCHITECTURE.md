# Architecture

How Juniper cSRX runs as a native Proxmox LXC, and how packets actually move.

## The container

cSRX ships as an OCI image whose entrypoint is `/etc/rc.local init` (no systemd —
it's a stripped Ubuntu userland running Junos daemons under sysvinit-style scripts).
We flatten that image into a rootfs and run it as a **privileged** PVE container:

```
PID 1  = /bin/bash -e /etc/rc.local init
          ├─ brings lo up (injected), inits mgd, starts sshd
          ├─ starts the Junos daemons (nstraced, mgd, nsd, rtlogd, pkid, idpd, ...)
          └─ exec's the jrestartd daemon-monitor in the FOREGROUND
                 ^ this is what keeps PID 1 (and therefore the container) alive
```

`jrestartd` blocking in the foreground is the container's keepalive. It uses POSIX
semaphores under `/dev/shm`, which is why a missing `/dev/shm` tmpfs makes the whole
container exit seconds after boot.

`srxpfe` — the Packet Forwarding Engine (its flow daemon is `flowd`) — is a DPDK
application launched by jrestartd. It is the entire dataplane.

## Two independent knobs

cSRX has two orthogonal settings (env vars in `/var/local/csrxrc`):

| Knob | Values | Meaning |
|------|--------|---------|
| `CSRX_PACKET_DRIVER` | `interrupt` \| `poll` | how srxpfe gets packets off the NICs |
| `CSRX_FORWARD_MODE`  | `routing` \| `wire`  | how srxpfe forwards them |

### Packet driver

Both drivers use DPDK with the **AF_PACKET PMD** over the container's veth NICs
(eth1, eth2, …). There is no kernel fast-path and no non-DPDK option.

* **`interrupt`** — srxpfe `epoll`s the AF_PACKET sockets and sleeps when idle. ~0
  CPU at rest, but every packet costs a wakeup → low throughput (~170 Mbit/s).
* **`poll`** — srxpfe busy-polls the AF_PACKET rings on a dedicated lcore, 100% CPU
  always, no per-packet syscall → multi-Gbit/s. This is how production SRX/vSRX run.

### Forward mode

* **`wire`** (secure-wire) — srxpfe cross-connects ge-0/0/0↔ge-0/0/1 at L2. A
  transparent bump-in-the-wire firewall. No IP/ARP/routing; needs no kernel help.

  ```
  h1 ─ eth1/ge-0/0/0 ─[ srxpfe L2 + security ]─ ge-0/0/1/eth2 ─ h2
  ```

* **`routing`** — srxpfe does L3. For each revenue port it creates a kernel **TAP**
  (`tap0`↔eth1, `tap1`↔eth2) and syncs the `ge` unit's IP onto it. The **Linux
  kernel** then handles ARP/NDP and the routing decision via those taps; srxpfe
  shuttles frames eth↔tap and applies the security policy / sessions.

  ```
  h1 ─ eth1 ─[srxpfe]─ tap0 ─┐
                              ├─ kernel ip_forward (routes tap0↔tap1, answers ARP)
  h2 ─ eth2 ─[srxpfe]─ tap1 ─┘
  ```

  This split is why `routing` depends on the kernel-tap path being set up — and why
  the 24.2 poll-mode regression (tap IP never synced) black-holes transit while
  `wire` keeps working. See [FINDINGS.md](FINDINGS.md).

## Why each LXC knob exists

| Requirement | Reason |
|-------------|--------|
| privileged + apparmor unconfined + all caps | srxpfe opens AF_PACKET/raw sockets, sets thread affinity, writes `/proc/sys`; the vendor `docker run` uses `--privileged` |
| `/dev/net/tun` + `autodev` | srxpfe creates the tap interfaces |
| `/dev/shm` tmpfs | jrestartd's POSIX semaphores (keepalive) |
| `cpulimit`, never `--cores` | `--cores` pins a scattered cpuset; DPDK coremask (cpu0/cpu1) then panics on affinity |
| 1 GB hugepages (boot-reserved) + `/dev/hugepages` | srxpfe mempool needs one contiguous physical segment |
| `memlock` unlimited | srxpfe mlocks its uheap |
| `lo` up at boot | RE↔PFE usp IPC over 127.0.0.1 |
| revenue NICs = `CSRX_PORT_NUM` (default 3) | eth0=mgmt, eth1..ethN = ge-0/0/0..; configure only ge units that exist |
| `ostype unmanaged`, `cmode console`, `lxc.init.cmd=/etc/rc.local init` | run the vendor entrypoint, not /sbin/init |

## Boot timeline

```
0s      pct start → /etc/rc.local init
~5s     lo up, sshd up, mgd starting
~15-30s rc.local execs jrestartd in the foreground (the keepalive); jrestartd
        spawns srxpfe → DPDK EAL → AF_PACKET PMD → mempool from 1G hugepages → flowd.
        CLI usable.
~60-90s flowd↔mgd handshake completes → committed `ge` units instantiate,
        routing-mode tap IPs sync → forwarding live
```

Configure interfaces, commit, then **wait** for the handshake — don't restart srxpfe
afterwards or the tap state desyncs.
