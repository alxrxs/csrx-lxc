#!/usr/bin/env bash
#
# build-rootfs.sh — turn a Juniper cSRX OCI/Docker image into a flat LXC rootfs
# tarball that `pct create` can consume as a privileged Proxmox container.
#
# Why not just `pct create` from the OCI image directly?
#   PVE 9's OCI→LXC import only works for UNPRIVILEGED containers (it extracts in
#   a user namespace; a privileged create dies with `setgid(0): Invalid argument`).
#   cSRX must run privileged, so we flatten the image ourselves instead.
#
# What it does:
#   1. skopeo-copies the image to a local OCI layout
#   2. extracts every layer in manifest order (layers are zstd-compressed; umoci
#      can't read those, so we use `tar --zstd` and apply OCI whiteouts by hand)
#   3. injects `ip link set lo up` into /etc/rc.local — the LXC has no init to
#      bring loopback up, and cSRX's RE<->PFE IPC talks over 127.0.0.1
#   4. tars the result to the Proxmox vztmpl cache
#
# Requires: skopeo, jq, GNU tar with zstd support.  Run on the Proxmox host.
#
# Usage:
#   build-rootfs.sh <image-ref> [output.tar.gz]
# Example:
#   build-rootfs.sh <registry>/csrx:21.2R3.8
#   build-rootfs.sh <registry>/csrx:21.2R3.8 /var/lib/vz/template/cache/csrx-21.2R3.8-rootfs.tar.gz

set -euo pipefail

IMAGE="${1:?usage: build-rootfs.sh <image-ref> [output.tar.gz]}"
TAG="${IMAGE##*:}"; [ "$TAG" = "$IMAGE" ] && TAG="latest"
SAFE="$(printf '%s' "$IMAGE" | sed 's#[/:]#-#g')"
OUT="${2:-/var/lib/vz/template/cache/${SAFE}-rootfs.tar.gz}"

for bin in skopeo jq tar; do command -v "$bin" >/dev/null || { echo "ERROR: '$bin' not found" >&2; exit 1; }; done

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
ROOTFS="$WORK/rootfs"; mkdir -p "$ROOTFS"

echo ">> copying $IMAGE to OCI layout ..."
skopeo copy --quiet "docker://$IMAGE" "oci:$WORK/oci:$TAG"

manifest="$(jq -r '.manifests[0].digest' "$WORK/oci/index.json" | cut -d: -f2)"
echo ">> extracting layers (with OCI whiteout handling) ..."
for layer in $(jq -r '.layers[].digest' "$WORK/oci/blobs/sha256/$manifest" | cut -d: -f2); do
    tmp="$(mktemp -d)"
    # layers are tar+zstd; fall back to plain tar just in case
    tar --zstd --numeric-owner --xattrs -xf "$WORK/oci/blobs/sha256/$layer" -C "$tmp" 2>/dev/null \
        || tar --numeric-owner --xattrs -xf "$WORK/oci/blobs/sha256/$layer" -C "$tmp"
    # opaque whiteouts: wipe the target directory's contents
    ( cd "$tmp" && find . -name '.wh..wh..opq' | while read -r o; do
        rm -rf "${ROOTFS:?}/$(dirname "$o")"/* 2>/dev/null || true; done )
    # regular whiteouts: delete the shadowed entry
    ( cd "$tmp" && find . -name '.wh.*' ! -name '.wh..wh..opq' | while read -r w; do
        rm -rf "${ROOTFS:?}/$(dirname "$w")/$(basename "${w#*.wh.}")"; done )
    find "$tmp" -name '.wh.*' -delete
    cp -a "$tmp"/. "$ROOTFS"/ 2>/dev/null || true
    rm -rf "$tmp"
done

[ -f "$ROOTFS/etc/rc.local" ] && [ -x "$ROOTFS/usr/sbin/srxpfe" ] \
    || { echo "ERROR: extracted rootfs missing /etc/rc.local or /usr/sbin/srxpfe" >&2; exit 1; }

# Bring loopback up at boot — required so cSRX's mgd<->srxpfe usp IPC (127.0.0.1)
# can connect. Without it routing/security config never reaches the PFE.
if ! grep -q 'set lo up' "$ROOTFS/etc/rc.local"; then
    sed -i '/^source \/etc\/rc_funcs.sh/a ip link set lo up || true' "$ROOTFS/etc/rc.local"
    echo ">> injected 'ip link set lo up' into /etc/rc.local"
fi

echo ">> packing rootfs -> $OUT"
tar --numeric-owner --xattrs -C "$ROOTFS" -czf "$OUT" .
echo ">> done: $OUT ($(du -h "$OUT" | cut -f1))"
