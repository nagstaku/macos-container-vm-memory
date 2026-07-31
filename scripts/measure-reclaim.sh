#!/bin/sh
# Does this VM return memory to macOS?
#
# Two rules this protocol exists to enforce, both of which produce false results if broken:
#
#   1. Test data MUST be incompressible. Zero pages compress for free on macOS, so the host
#      never feels the allocation and every arm of the comparison "passes".
#   2. The metric MUST be host memory pressure, never per-process footprint. The reclaim path
#      uses MADV_FREE, which marks pages harvestable without reducing phys_footprint.
#      Activity Monitor and `footprint` will show no change even when reclaim is working.
#
# PASS: pressure/compressor climb while data is held, then FALL after it is released.
# FAIL: they stay high after release.
#
# Usage:
#   ./measure-reclaim.sh                     # via `colima ssh`
#   ./measure-reclaim.sh "limactl shell foo" # via any other shell command
#   SIZE_MB=4096 ./measure-reclaim.sh
set -u
SHELL_CMD="${1:-colima ssh --}"
SIZE_MB="${SIZE_MB:-5120}"

host() {
  pct=$(memory_pressure 2>/dev/null | awk '/free percentage/{print $NF}')
  vm_stat | awk -v p="$pct" '
    /page size of/{ps=$8} /Pages free/{f=$3} /Pages inactive/{i=$3}
    /occupied by compressor/{c=$5}
    END{gsub(/\./,"",f); gsub(/\./,"",i); gsub(/\./,"",c);
        printf "freepct=%-5s free=%5dMB inactive=%5dMB compressor=%5dMB", p, f*ps/1048576, i*ps/1048576, c*ps/1048576}'
  printf " swap=%s" "$(sysctl -n vm.swapusage | sed 's/.*used = //;s/ .*//')"
}
gfree() { $SHELL_CMD sh -c 'awk "/^MemFree/{printf \"%dMB\", \$2/1024}" /proc/meminfo' </dev/null 2>/dev/null; }
report() { printf "%-26s guest_free=%8s  %s\n" "$1" "$(gfree)" "$(host)"; }

echo ">>> cleaning up any previous run"
$SHELL_CMD sh -c 'rm -f /dev/shm/reclaim-probe; sync' </dev/null 2>/dev/null
$SHELL_CMD sudo sh -c 'echo 3 > /proc/sys/vm/drop_caches; echo 1 > /proc/sys/vm/compact_memory' </dev/null 2>/dev/null
sleep 15
report "A. baseline"

echo "\n>>> writing ${SIZE_MB}MB of INCOMPRESSIBLE data in the guest"
$SHELL_CMD sh -c "dd if=/dev/urandom of=/dev/shm/reclaim-probe bs=1M count=${SIZE_MB} 2>/dev/null; sync" </dev/null 2>/dev/null
report "B. held"
sleep 20
report "B2. held +20s"

echo "\n>>> releasing it -- this is the moment that matters"
$SHELL_CMD sh -c 'rm -f /dev/shm/reclaim-probe; sync' </dev/null 2>/dev/null
$SHELL_CMD sudo sh -c 'echo 3 > /proc/sys/vm/drop_caches; echo 1 > /proc/sys/vm/compact_memory' </dev/null 2>/dev/null
i=1
while [ $i -le 5 ]; do
  sleep 25
  report "C.$i released"
  i=$((i + 1))
done

echo "\nInterpretation:"
echo "  free% and compressor recovering toward baseline -> memory returned to macOS."
echo "  free% and compressor staying at their B values  -> nothing was returned."
