#!/bin/sh
# Checksummed integrity test for a container VM across restarts.
#
# Worth running before trusting any VM backend with data you care about.
# Writes checksummed files inside the guest, restarts the VM three ways, and verifies.
#
#   CASE 1  graceful stop/start          -- must survive
#   CASE 2  hard kill of the VM process  -- sync'd data must survive
#   CASE 3  hard kill, unsynced writes   -- loss here is correct POSIX behaviour, not a bug
#
# Usage:
#   ./dataloss-test.sh colima            # colima default profile
#   ./dataloss-test.sh colima myprofile  # a named colima profile
set -u
MODE="${1:-colima}"
PROFILE="${2:-}"

case "$MODE" in
  colima)
    if [ -n "$PROFILE" ]; then
      GSH="colima ssh -p $PROFILE --"; STOP="colima stop -p $PROFILE"; START="colima start -p $PROFILE"
    else
      GSH="colima ssh --"; STOP="colima stop"; START="colima start"
    fi ;;
  lima)
    INST="${PROFILE:-default}"
    GSH="limactl shell --workdir / $INST --"; STOP="limactl stop $INST"; START="limactl start --tty=false $INST" ;;
  *) echo "usage: $0 [colima|lima] [profile]"; exit 1 ;;
esac

DIR=/var/lib/dltest
MAN=$(mktemp -d)
g() { $GSH "$@" </dev/null 2>/dev/null; }

writeset() {  # $1=tag  $2=sync|nosync
  g sudo sh -c "mkdir -p $DIR && chmod 777 $DIR"
  g sh -c "for i in \$(seq 1 60); do dd if=/dev/urandom of=$DIR/$1-\$i.bin bs=64k count=8 2>/dev/null; done"
  g sh -c "dd if=/dev/urandom of=$DIR/$1-big.bin bs=1M count=256 2>/dev/null"
  [ "$2" = "sync" ] && g sudo sh -c 'sync; echo 3 > /proc/sys/vm/drop_caches'
  g sh -c "sha256sum $DIR/$1-*.bin | sort" > "$MAN/$1"
  echo "  wrote set '$1' ($2): $(wc -l < "$MAN/$1" | tr -d ' ') files"
}

verify() {  # $1=tag
  g sh -c "sha256sum $DIR/$1-*.bin 2>/dev/null | sort" > "$MAN/$1.now"
  want=$(wc -l < "$MAN/$1" | tr -d ' '); have=$(wc -l < "$MAN/$1.now" | tr -d ' ')
  if [ "$have" = "0" ]; then echo "  [$1] TOTAL LOSS (expected $want)"
  elif cmp -s "$MAN/$1" "$MAN/$1.now"; then echo "  [$1] PASS - $want files, checksums match"
  else echo "  [$1] FAIL - expected $want, got $have"; diff "$MAN/$1" "$MAN/$1.now" | head -5; fi
}

vmpid() { pgrep -x krunkit 2>/dev/null | head -1 || pgrep -f 'Virtualization.VirtualMachine' 2>/dev/null | head -1; }

echo "=== CASE 1: graceful restart ==="
writeset g sync
$STOP >/dev/null 2>&1; $START >/dev/null 2>&1
echo "  restarted."; verify g

echo "\n=== CASE 2: hard kill, sync'd data ==="
writeset u sync
P=$(vmpid); echo "  kill -9 $P"; kill -9 "$P" 2>/dev/null; sleep 5
$START >/dev/null 2>&1
echo "  restarted."; verify u; verify g

echo "\n=== CASE 3: hard kill, UNSYNCED data (loss here is expected) ==="
writeset n nosync
P=$(vmpid); kill -9 "$P" 2>/dev/null; sleep 5
$START >/dev/null 2>&1
echo "  restarted."; verify n; verify g; verify u

rm -rf "$MAN"
