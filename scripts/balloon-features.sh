#!/bin/sh
# Decode the negotiated virtio-balloon feature bits inside a running guest.
#
# The bit that matters is 5, VIRTIO_BALLOON_F_REPORTING (free page reporting).
# Apple's Virtualization.framework does not offer it. libkrun does.
#
# Usage:
#   ./balloon-features.sh                     # via `colima ssh`
#   ./balloon-features.sh "limactl shell foo" # via any other shell command
set -u
SHELL_CMD="${1:-colima ssh --}"

$SHELL_CMD sh -c '
for d in /sys/bus/virtio/devices/virtio*; do
  [ "$(cat "$d/device" 2>/dev/null)" = "0x0005" ] || continue
  echo "balloon device: $d"
  echo "features: $(cat "$d/features")"
done
echo "page_reporting_order: $(cat /sys/module/page_reporting/parameters/page_reporting_order 2>/dev/null || echo "n/a")"
echo "vmstat: $(grep -E "balloon_(inflate|deflate)" /proc/vmstat | tr "\n" " ")"
' </dev/null 2>/dev/null | tee /tmp/balloon.out

BITS=$(awk '/^features:/{print $2}' /tmp/balloon.out)
[ -n "$BITS" ] || { echo "no balloon device found"; exit 1; }

echo
python3 - "$BITS" <<'PY'
import sys
bits = sys.argv[1]
names = {
    0: "VIRTIO_BALLOON_F_MUST_TELL_HOST",
    1: "VIRTIO_BALLOON_F_STATS_VQ",
    2: "VIRTIO_BALLOON_F_DEFLATE_ON_OOM",
    3: "VIRTIO_BALLOON_F_FREE_PAGE_HINT",
    4: "VIRTIO_BALLOON_F_PAGE_POISON",
    5: "VIRTIO_BALLOON_F_REPORTING",
    28: "VIRTIO_F_RING_INDIRECT_DESC",
    29: "VIRTIO_F_RING_EVENT_IDX",
    32: "VIRTIO_F_VERSION_1",
    34: "VIRTIO_F_ACCESS_PLATFORM",
}
on = {i for i, c in enumerate(bits) if c == "1"}
print("NEGOTIATED:")
for i in sorted(on):
    print(f"  bit {i:>2}  {names.get(i, '(transport/unknown)')}")
print("\nDEVICE-SPECIFIC BITS ABSENT:")
for i in (0, 1, 2, 3, 4, 5):
    if i not in on:
        print(f"  bit {i:>2}  {names[i]}")
print()
print("VERDICT: free page reporting is "
      + ("PRESENT -- host reclaim is possible" if 5 in on
         else "ABSENT -- the host will never reclaim guest memory"))
PY
