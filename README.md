# cSRX on Proxmox LXC

Run **Juniper cSRX** as a **native, privileged Proxmox VE container** — not
Docker-in-LXC, not a VM. Same `pct`/cgroup stack as any other CT, with a real
DPDK dataplane doing **multi-Gbit/s L3 firewalling + NAT**.

```
┌─ pve host ────────────────────────────────────────────────┐
│ CT 950 (privileged LXC) - cSRX / Junos                    │
│ srxpfe: DPDK / AF_PACKET / 1G hugepages                   │
│ eth0=fxp0   eth1=ge-0/0/0   eth2=ge-0/0/1   eth3=ge-0/0/2 │
└─────┬─────────────┬───────────────┬───────────────┬───────┘
    vmbr0         vmbr1           vmbr2           vmbr3
   (mgmt)         (WAN)           (LAN)          (spare)
```

Measured: **1.28 Gbit/s** of L3+policy forwarding through a single-core cSRX at
1500-byte frames (poll driver, 21.2R3.8). See [`docs/FINDINGS.md`](docs/FINDINGS.md).

---

## Why this is non-trivial

PVE 9 can import OCI images, but **only as unprivileged containers** — and cSRX
needs to run privileged. Beyond that, getting the DPDK dataplane to actually
forward inside an LXC took working through a stack of non-obvious requirements:
contiguous 1 GB hugepages, a `/dev/shm` tmpfs, no cpuset pinning, unlimited
memlock, loopback up at boot for the RE↔PFE IPC, revenue NICs matching
`CSRX_PORT_NUM`, and the right boot/commit ordering. Every one of them is a silent failure if you miss it. They're
all documented in [`docs/FINDINGS.md`](docs/FINDINGS.md) and baked into the scripts
here.

## Quick start

```bash
# 0. One-time host prep: reserve 1 GB hugepages, then REBOOT the host.
#    srxpfe's mempool needs one physically-contiguous segment; 1G pages must be
#    reserved on the kernel cmdline (runtime allocation fails on a fragmented host).
sudo scripts/host-prep.sh --count 6        # 6x 1 GB
sudo reboot
grep -E 'HugePages_Total|Hugepagesize' /proc/meminfo   # expect 6 / 1048576 kB

# 1. Build a flat rootfs from a cSRX image (flattens layers, injects lo-up).
#    Use 21.2R3.8 for fast L3 (poll+routing); see the version matrix.
sudo scripts/build-rootfs.sh <your-cSRX-image>:21.2R3.8

# 2. Deploy the container. Fast L3 firewall (poll + routing):
sudo scripts/deploy.sh \
    --ctid 950 \
    --rootfs /var/lib/vz/template/cache/your-cSRX-image-21.2R3.8-rootfs.tar.gz \
    --storage local-lvm \
    --driver poll --forward routing --size CSRX-2CPU-2G --cpulimit 3 \
    --bridges vmbr0,vmbr1,vmbr2,vmbr3 \
    --start

# 3. (optional) Prove it forwards — builds a 2-host lab through the firewall.
sudo scripts/test-forwarding.sh --ctid 950 --forward routing
```

Then attach and configure Junos as usual:

```bash
pct exec 950 -- cli            # then: configure; set interfaces ge-0/0/0 ... ; commit
```

> First-boot takes ~60-90 s for the flowd↔mgd handshake before `ge` interfaces
> instantiate. Configure, commit, and **wait** — don't restart srxpfe afterward.

## Deployment options

`deploy.sh` exposes both cSRX dataplane knobs (they're independent):

| | `--forward routing` (L3 + NAT) | `--forward wire` (transparent L2) |
|---|---|---|
| **`--driver interrupt`** | gateway firewall, ~170 Mbit/s, **no core burned** | transparent IPS, low CPU |
| **`--driver poll`** | gateway firewall, **multi-Gbit/s**, 1 core pinned *(use 21.2R3.8)* | transparent IPS, **838 Mbit/s**, 1 core pinned |

Pick by trade-off:

* **`interrupt`** — no busy-poll, ~0 CPU at idle, but throughput caps low. Good for
  lab/low-rate segments.
* **`poll`** — one core pinned at 100% always, but WAN-grade throughput. This is how
  real SRX/vSRX run.

Scale `poll` throughput with more flow cores: `--size CSRX-4CPU-8G --cpulimit 5`
(needs ~8 GB + more hugepages).

## Which image?

Use a cSRX image you've obtained from Juniper (cSRX is distributed to licensed customers).
The dataplane behaviour is version-dependent — full matrix in
[`docs/FINDINGS.md`](docs/FINDINGS.md). Short version:

* **21.2R3.8 — best all-rounder; the only tested image where `poll`+`routing`
  forwards (1.28 Gbit/s).**
* 24.2R1.17 / 24.2R2.18 — `poll`+`wire` and `interrupt`+`routing` work, but
  **`poll`+`routing` is regressed** (kernel-tap IP never syncs → transit drops).
* 22.4R1.10 won't boot; 21.1R3.11 boots but srxpfe won't start.

## Requirements

* Proxmox VE 9.x host, CPU with 1 GB hugepage support (`pdpe1gb`)
* `skopeo`, `jq`, GNU `tar` (zstd), and `iperf3` for the optional throughput test
* A licensed/obtained cSRX image (this repo ships **no** Juniper software)

## Repo layout

```
scripts/
  host-prep.sh        reserve 1 GB hugepages on the host (one-time, needs reboot)
  build-rootfs.sh     OCI image -> flat privileged-LXC rootfs tarball
  deploy.sh           create the cSRX CT with every required knob
  test-forwarding.sh  spin up a 2-host lab and prove ping + iperf3 through cSRX
docs/
  FINDINGS.md         version matrix, throughput numbers, the gotchas + root causes
  ARCHITECTURE.md     how the container boots and how packets move (driver/forward modes)
```

## Caveats & honesty

* cSRX forwards in **userspace** (DPDK) — it can't match a plain kernel router's
  20 Gbit/s. You're paying for stateful Junos security. Size accordingly.
* `poll` pins a core at 100% by design. If that's unacceptable, use `interrupt` and
  accept the lower ceiling.
* This is a community integration, not a Juniper-supported deployment model. Tested
  on PVE 9.2; behaviour can change between cSRX releases (see the matrix).

## License

[GNU AGPL-3.0](LICENSE). Contains **no** Juniper software — bring your own cSRX
image. Juniper, Junos, and cSRX are trademarks of Juniper Networks, Inc.; obtain
cSRX images and any required licenses directly from Juniper.
