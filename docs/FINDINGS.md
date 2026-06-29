# Findings

Everything below was measured on **Proxmox VE 9.2** (kernel 6.x/7.x), AMD & Intel
hosts, running stock cSRX images (the tested tags are in the matrix below). Test
traffic is 1500-byte frames (WAN-realistic) between two network namespaces wired
through the firewall.

## Version matrix

| Image tag | Boots? | srxpfe inits? | `poll` + `wire` | `interrupt` + `routing` | `poll` + `routing` |
|-----------|:------:|:-------------:|:---------------:|:-----------------------:|:------------------:|
| **21.2R3.8**  | ✅ | ✅ | ✅ *(expected)* | ✅ *(expected)* | ✅ **1.28 Gbit/s** |
| 22.1R1.10     | ✅ | ✅ | ✅ *(expected)* | ✅ *(expected)* | ⚠️ tap syncs but transit drops |
| 22.4R1.10     | ❌ container exits | — | — | — | — |
| 24.2R1.17     | ✅ | ✅ | ✅ *(expected)* | ✅ *(expected)* | ❌ tap never syncs |
| **24.2R2.18** | ✅ | ✅ | ✅ **838 Mbit/s** | ✅ **~170 Mbit/s** | ❌ tap never syncs |
| 21.1R3.11     | ✅ host | ❌ srxpfe won't start | — | — | — |

Cells marked *(expected)* follow directly from the modes that **were** measured on
that image plus the shared datapath, but were not each separately benchmarked.

### Headline conclusions

* **cSRX runs as a genuine privileged Proxmox LXC** — not Docker-in-LXC. Same
  kernel/cgroup stack as any CT; `pct`-managed.
* **`poll` + `routing` works and is fast — on 21.2R3.8: 1.28 Gbit/s on a single
  pinned core.** This is the WAN-grade L3/NAT firewall configuration.
* **`poll` + `routing` regressed after 21.2R3.8.** On 24.2R1.17 / 24.2R2.18 the
  kernel-tap control-plane never gets its IP in poll mode, so transit silently
  black-holes (the box replies *Destination Unreachable*, zero flow sessions form).
  22.1R1.10 is broken too but by a different, untriaged failure (the tap *does* get
  its IP, yet transit still drops). `interrupt`+`routing` and `poll`+`wire` are
  unaffected throughout.
* So: **for fast L3, pin to 21.2R3.8.** On 24.2 you get either fast L2
  (`poll`+`wire`) or slow L3 (`interrupt`+`routing`).

## Throughput / CPU (measured, 1500 B, 1 flow core)

| Mode | Image | Throughput | CPU | Notes |
|------|-------|-----------:|-----|-------|
| `interrupt` + `routing` | 24.2R2.18 | ~170 Mbit/s | ~0 at idle (epoll) | kernel does the routing via tap0/tap1; srxpfe shuttles eth↔tap |
| `poll` + `wire` | 24.2R2.18 | 838 Mbit/s | 1 core pinned 100% | transparent L2 secure-wire; srxpfe forwards eth1↔eth2 directly |
| `poll` + `routing` | 21.2R3.8 | **1.28 Gbit/s** | 1 core pinned 100% | full L3 + security policy; scales with flow cores (`CSRX-4CPU-8G`) |

`interrupt` mode = no busy-poll, ~0 CPU at idle, but caps low (per-packet
wakeup/syscall through the flow engine). `poll` mode = DPDK busy-poll, one core at
100% always, multi-Gbit/s. cSRX has **no non-DPDK datapath**; "interrupt" is the
no-busy-poll option, not a kernel fast-path.

## The gotchas (why a naive `pct create` fails)

Each of these was an independent dead container or dead dataplane:

1. **OCI privileged-import is broken on PVE 9.2** — `pct create` from an OCI image
   only works *unprivileged* (extracts in a userns; privileged dies with
   `setgid(0): Invalid argument`). cSRX needs privileged → flatten the rootfs
   yourself (`build-rootfs.sh`).
2. **`/dev/shm` must be a tmpfs** — `jrestartd` (the daemon monitor that keeps PID 1
   alive) opens POSIX semaphores under `/dev/shm`; without it `bash -e` aborts and
   the CT exits right after sshd starts.
3. **Don't use `--cores`** — it pins the CT to a scattered host cpuset (e.g. `0,2`);
   srxpfe's DPDK coremask wants cpu0+cpu1 and `rte_panic`s on `pthread_setaffinity`.
   Use `--cpulimit` (a quota, no cpuset pinning).
4. **1 GB hugepages, reserved at boot** — srxpfe's "viking" mempool demands one
   physically-contiguous segment (`Cannot Init mempool with more than 1 physical
   memory segment`). 2 MB pages are too scattered; runtime 1 GB allocation fails on
   any non-fresh host. Reserve on the kernel cmdline + reboot (`host-prep.sh`).
5. **`memlock` unlimited** — srxpfe mlocks its uheap; the 8 MB default makes the
   uheap `mmap` fail with ENOMEM.
6. **Bring `lo` up at boot** — the LXC has no init to do it, and cSRX's RE↔PFE usp
   IPC talks over `127.0.0.1:6022+`. lo-down → `usp_ipc_client_open: ENETUNREACH`
   → config never reaches the PFE → nothing forwards. (`build-rootfs.sh` injects it.)
7. **Match NICs to the revenue-port count.** cSRX defaults to `CSRX_PORT_NUM=3`:
   `eth0`=mgmt (`fxp0`), `eth1`–`eth3` = `ge-0/0/0`..`ge-0/0/2`. Provision as many
   revenue NICs as the configured port count and only configure `ge` units that
   exist — referencing a `ge` index beyond the provisioned NICs makes mgd reject the
   interface name. (`deploy.sh` defaults to the stock 3 revenue ports.)
8. **Commit, then let it settle** — the ge logical units only instantiate ~60-90 s
   after a clean boot, once the flowd↔mgd handshake finishes. Don't `service srxpfe
   restart` after committing config (it desyncs the tap state).
9. **Disable veth checksum offload** on the test/peer legs — the AF_PACKET datapath
   corrupts forwarded TCP checksums (ICMP is unaffected). And keep GSO/TSO **off** —
   large segments collapse cSRX throughput to ~Kbit/s with massive retransmits.

## Things that look broken but are normal cSRX

* `show route`, `show arp`, `show interfaces … detail` → *syntax error*. cSRX is a
  reduced L4-7 firewall with no `rpd`; those commands don't exist. Not a broken
  image. (`show interfaces ge-0/0/0`, `show security flow status`,
  `show security flow session` all work.)
* `Unable to locate Yang module 'junos-configuration-metadata'` at boot — benign.
* `/usr/local/bin/jhost: not found` in the boot log — benign.

## How `poll` + `routing` fails on 24.2 (root cause)

In `routing` mode the **Linux kernel** answers ARP/NDP and forwards via the tap
interfaces srxpfe creates (`tap0`↔eth1, `tap1`↔eth2); srxpfe shuttles frames
eth↔tap and applies security. srxpfe is supposed to sync each `ge` unit's IP onto
its tap so the kernel has the address + connected route.

* On **21.2R3.8**, poll mode syncs the tap IP → kernel forwards → works.
* On **24.2**, poll mode's busy-poll path never performs that sync: `tap0`/`tap1`
  stay address-less, the kernel has no route, and transit is dropped. `interrupt`
  mode on 24.2 still syncs (epoll keeps the kernel in the loop), which is why
  `interrupt`+`routing` works there. `wire` mode needs no tap/route at all, so it's
  unaffected in either driver.
