# Why container VMs never give memory back on macOS

**Symptoms this covers:** Docker/Colima/Lima eating 8 GB of RAM on a Mac and never releasing
it. `com.apple.Virtualization.VirtualMachine` pinned at its maximum. Containers idle, memory
still gone. Memory only returns when the VM is stopped.

**Short answer:** it isn't the containers, and it isn't fixable by tuning them. Apple's
Virtualization.framework does not return guest memory to macOS, and no amount of ballooning
changes that. Switching the VM backend to `krunkit` does fix it, using components that are
probably already installed.

Everything below was measured, not inferred. Reproduction scripts are in `scripts/`.

---

## TL;DR — the fix

```sh
brew tap slp/krun && brew install krunkit
colima stop && colima delete          # NOTE: destroys the VM. Back up volumes first.
colima start --vm-type krunkit --memory 8
```

`lima` already ships a `krunkit` driver (`limactl info` → `vmTypes`), and `colima` already
accepts `--vm-type krunkit`. Usually only the `krunkit` binary is missing.

**Back up first.** Changing `vm-type` cannot be done in place — it requires deleting and
recreating the VM, which destroys everything in it. Tar every volume out first
(`docker run --rm -v <vol>:/data alpine tar czf - -C /data . > <vol>.tar.gz`), verify the
tarballs are readable, and checksum the data before and after.

With krunkit, a *larger* memory ceiling is fine, because the memory actually comes back. The
"cap it low" advice only makes sense under `vz`, where the ceiling becomes a floor.

### If switching backends isn't an option

Lower the ceiling: `colima stop && colima start --memory 4`. Memory still ratchets to the cap
and stays there, but the cap is smaller. That is the only lever `vz` offers.

---

## The problem

Container runtimes on macOS run a Linux VM. Under Colima/Lima with Apple's
Virtualization.framework ("vz"), that VM's host memory footprint ratchets up to its
configured ceiling and never comes back down. An 8 GB VM permanently holds 8 GB of a 16 GB
machine, even while the containers inside use ~250 MB.

Guest page cache fills the VM's RAM during normal I/O, those pages are backed by host memory,
and once touched, Virtualization.framework never releases them. Dropping the guest's page
cache freed 4.7 GB *inside* the VM and moved the host footprint by exactly zero bytes.

## The dead end: ballooning doesn't work, but not for the stated reason

Lima has an open issue and a substantial open PR implementing adaptive memory ballooning —
the standard mechanism for a hypervisor to reclaim guest memory. The discussion had concluded
it wouldn't help, citing a reproduction showing memory never returning.

**That reproduction never exercised ballooning.** It freed memory inside the guest and watched
host RSS, without ever touching the host-side API that inflates the balloon. A guest freeing
pages does not inflate a balloon by itself. On an untouched VM:

```
/proc/vmstat:  balloon_inflate 0    balloon_deflate 0
```

Building the PR branch and driving the balloon target directly settled it properly. The guest
side works flawlessly:

```
                              host        guest free    balloon
A. baseline                  6056 MB      7591 MB
B. dirty 5GB, free, compact  6057 MB      7394 MB
C. balloon -> 1GiB floor     8010 MB       325 MB      net inflated = exactly 7 GiB
D. +1/2/3/4 min              8010 MB      ~411 MB      no decrease, ever
E. compact while inflated    8011 MB       410 MB      no decrease
F. deflate -> 8GiB           8011 MB      7581 MB      guest restored, host never moved
```

Requesting an 8→1 GiB target inflated precisely 7 GiB (`3145728 - 1310720 = 1835008` pages ×
4 KiB) and the guest surrendered it, dropping to 325 MB free. The host released **nothing**,
across seven minutes, including with the memory compaction Apple's own header recommends.
Inflating the balloon *increased* host footprint by ~2 GB — worse than doing nothing.

### Root cause: one missing feature bit

Reading the negotiated virtio-balloon features from a live guest
(`/sys/bus/virtio/devices/virtioN/features`, device id `0x0005`):

```
Apple vz : bits 0 (MUST_TELL_HOST), 2 (DEFLATE_ON_OOM)            -- bit 5 ABSENT
krunkit  : bits 1 (STATS_VQ), 3 (FREE_PAGE_HINT), 5 (REPORTING)   -- bit 5 PRESENT
```

`VIRTIO_BALLOON_F_REPORTING` (bit 5) is free page reporting — the mechanism by which a guest
continuously tells the host which pages are free so the host can discard them. Apple's device
never offers it, even though guest kernels support it (`CONFIG_PAGE_REPORTING=y`).
"Traditional" in `VZVirtioTraditionalMemoryBalloonDevice` appears to be literal.

Apple's SDK header claims that lowering the balloon target means memory "will be taken away
from the guest and given to the host." The first half happens. The second does not.

### Apple hasn't changed this

- Current SDK: the only additions to the whole Virtualization framework in macOS 26.0 are a
  vmnet network attachment and a `queue` property. Nothing memory-related. Still only
  `VZVirtioTraditionalMemoryBalloonDevice`, unchanged since macOS 11.
- Announced at WWDC 2026: guest provisioning, DiskImageKit, vmnet enhancements. All macOS 27.
  Nothing about memory.

## How OrbStack does it

OrbStack solves this, which proves it's possible. Published articles claim it uses Apple's
Virtualization.framework; inspecting the shipped binary says otherwise:

```
OrbStack.app/Contents/MacOS/OrbStack
    -> Virtualization.framework      entitlement: com.apple.security.virtualization

OrbStack.app/.../OrbStack Helper
    -> Hypervisor.framework          entitlement: com.apple.security.hypervisor   <-- !!
    -> Virtualization.framework

OrbStack.app/Contents/Resources/assets/release/arm64/kernel     <-- ships its own kernel
```

`com.apple.security.hypervisor` is the entitlement for running your own VMM on Apple's
low-level hypervisor API. OrbStack didn't find a trick in Apple's balloon — it replaced
Apple's VMM. Its "giant array" blog framing describes owning the guest RAM mapping, which you
only get on Hypervisor.framework, where you `mmap` it yourself and can `madvise` regions you
determine are free.

Articles claiming otherwise trace back to a single 2023 forum comment, in which the author
noted he'd prototyped a custom VMM that got dynamic memory working but was stuck on
Virtualization.framework because Apple wouldn't let third-party VMMs set Rosetta's CPU flags.

**That constraint is about x86 emulation.** For an all-arm64 workload it doesn't apply.

## The fix, measured

Writing a VMM is not necessary. Open-source VMMs on Hypervisor.framework already exist:

- **libkrun** implements free page reporting with a working macOS `MADV_FREE` reclaim path
- **krunkit** wraps it as a usable VMM binary
- **Lima already ships a krunkit driver**
- **Colima already accepts `--vm-type krunkit`**

Same hardware, same VM size, same protocol:

```
                        host free%   free      compressor   swap
A. clean baseline          54%      431MB      3940MB      7829M
B. 5GiB urandom held       31%       97MB      7461MB      8750M
C.1 after rm               60%     3494MB      2925MB      9432M
C.5 after rm               62%     1573MB      2188MB      9368M
```

Holding 5 GiB of incompressible data drove host free memory to 97 MB and the compressor to
7.4 GB. Releasing it inside the guest brought free memory back to ~3.5 GB and shed 4.5 GB of
compression. Under `vz` the equivalent figure never budged.

A real compose stack (Postgres + a Redis-compatible cache + an S3-compatible store) was
migrated with full volume backups and checksum verification: all data identical, all services
healthy, and the running stack now returns memory when idle.

## Data integrity

Changing VM backends is worth testing rather than trusting. Across graceful restarts and hard
`kill -9`, at both the Lima and Colima layers:

```
graceful stop/start        -> PASS   all files, checksums match
kill -9 (sync'd data)      -> PASS   all files, prior sets also intact
kill -9 (unsynced data)    -> unsynced set lost; sync'd sets intact  (correct POSIX behaviour)
colima restart             -> PASS   docker volumes, images, VM filesystem all intact
```

There is an open upstream report of data loss on the krunkit path. It could not be reproduced
here — but that report used a different runtime and orchestrator (containerd + k3s + sshfs)
than what was tested (docker + virtiofs), so treat this as a non-reproduction on a different
path, **not** a refutation.

---

## Three measurement traps

These produced wrong answers during this investigation. They generalise.

**1. `phys_footprint` and Activity Monitor are useless here.** libkrun uses `MADV_FREE`, which
marks pages harvestable *without* reducing per-process footprint. krunkit sat at ~5400 MB
while memory genuinely came back. `vmmap` is worse — it cannot see `hv_vm_map`'d guest RAM at
all (`footprint` categories summed to 326 MB against a 5559 MB `phys_footprint`). libkrun's
own PR says it: *"the per process memory usage in Activity Monitor still reports 8GB in both
cases... the only way to test is to observe the pressure and total RAM usage."*

Use system-wide memory pressure and compressor/swap deltas.

**2. Test data must be incompressible.** An early test used `/dev/zero`. Zero pages compress
essentially for free on macOS, so the host never felt the 5 GiB, and *both arms of an A/B
comparison passed* — a clean false positive that only running the control exposed. Use
`/dev/urandom`.

**3. Environment variables leak between related tools.** A `LIMA_HOME` exported for one
instance silently redirected unrelated `colima` commands, which then reported `done` while
doing nothing. That nearly became a bug report filed against innocent software. Also: never
pipe a command you're judging through `tail -1` — it hides the errors above.

The common thread, which also explains the stalled upstream discussion: **a confident
conclusion built on a test that never exercised the mechanism it blamed.** Verifying that a
measurement measures the intended thing is worth more than the measurement.

## Trade-offs of leaving Virtualization.framework

- **Rosetta / x86 emulation is lost.** Irrelevant for all-arm64 images; a dealbreaker if x86
  containers are needed.
- **The krunkit integration is younger** than the vz path. Fewer users, fewer miles.
- Snapshots and suspend/resume differ.
- Verify against a real workload before committing anything that matters.

## Scripts

| Script | Purpose |
|---|---|
| `scripts/balloon-features.sh` | Decode negotiated virtio-balloon feature bits in a running guest |
| `scripts/measure-reclaim.sh` | The incompressible-data + host-pressure protocol; works against any backend |
| `scripts/dataloss-test.sh` | Checksummed integrity test across graceful restart and hard kill |

## References

- Lima memory ballooning issue — <https://github.com/lima-vm/lima/issues/4220>
- Lima adaptive ballooning PR — <https://github.com/lima-vm/lima/pull/4828>
- Lima "memory is not being freed" discussion — <https://github.com/lima-vm/lima/discussions/2720>
- libkrun `MADV_FREE` on macOS — <https://github.com/containers/libkrun/pull/703>
- Colima krunkit data-loss report — <https://github.com/abiosoft/colima/issues/1583>
- OrbStack's dynamic memory writeup — <https://orbstack.dev/blog/dynamic-memory>

Environment for all measurements: Apple Silicon, 16 GB, macOS 26.5.2, Xcode SDK 26.5,
lima 2.1.3, colima 0.10.3, krunkit 1.3.2, libkrun 1.19.4.

Findings were reported upstream to the relevant projects. Portions of this research were
carried out with an AI agent.
