# Build environment

Exact facts for the machine this project was built on, recorded 2026-12-15. Most of this was read
from the system with the command named alongside it. Where a statement is an intention or a
prediction rather than a measurement, it says so. The clang configuration below is now observed in a
real project build: in the first clang-configured verbose test run (typed as `mitts -v test`, before
the current `-v`-after-the-subcommand convention was set; both orders parse, see "Where `-v` goes"
below) every one of the 447 rustc invocations it had logged when that run was stopped carried
`-C linker=clang`, with `-C linker=cc` and `-C linker=gcc` at zero. Build numbers that still come from
the older `-C linker=cc` cold check are labelled as such where they appear.

## Hardware and OS

| Item | Value | How to check |
| --- | --- | --- |
| Board | Milk-V Titan | `sudo dmidecode -s system-product-name` |
| SoC | UltraRISC UR-DP1000 | `lscpu \| grep Model` |
| Architecture | `riscv64` | `uname -m` |
| ISA | `rv64imafdch_zicbom_zicbop_zicboz_ziccamoa_ziccif_ziccrse_zicntr_zicsr_zifencei_zihpm_za64rs_zaamo_zalrsc_zca_zcd_zba_zbb_zbc_zbs_zkt_svade_svvptc` | `grep -m1 isa /proc/cpuinfo` |
| mvendorid | `0x70a` | `grep mvendorid /proc/cpuinfo` |
| Cores | 8 | `nproc` |
| RAM | 62 GiB | `free -g` |
| Swap | 8 GiB zram | `swapon --show` |
| OS | Fedora Linux 45 (Server Edition) | `grep PRETTY_NAME /usr/lib/os-release` |
| Kernel | `7.3.8-300.0.riscv64.omni.fc45.riscv64` | `uname -r` |

## GPU

| Item | Value |
| --- | --- |
| Card | AMD Radeon R9 380 Series (TONGA) |
| Vulkan driver | `RADV TONGA` (Mesa) |
| Vulkan version | `1.4.354` |
| Mesa | 26.2.0 |
| PCI device id | `0x6939` (vendor `0x1002`, AMD) |
| `maxPushConstantsSize` | **256** |
| GL renderer | Mesa 26.2.0 (Compatibility Profile) |
| Render node | `/dev/dri/renderD128` |
| Display server | Wayland (GNOME Shell 51.beta) |

Confirmed with `vulkaninfo` and `glxinfo`. The wgpu path in this project runs on Vulkan through
RADV, so `/dev/dri/renderD128` must be accessible.

`maxPushConstantsSize` is the number that matters for this port: wgpu 30 exposes it as
`Limits::max_immediate_size`, and the project asks for 32 bytes of it. Recorded here because the
runtime budget, not the API, was the thing in doubt.

`vulkaninfo` lists **two** devices on this machine: `RADV TONGA` and `llvmpipe (LLVM 22.1.8, 128
bits)`. The ids distinguish them: the card is `vendorID 0x1002 / deviceID 0x6939`, llvmpipe is
`vendorID 0x10005 / deviceID 0x0000`. Both report `maxPushConstantsSize = 256`, so the software
rasteriser cannot be ruled out by limits alone. Which one wgpu picks is decided inside Slint's backend,
so the app prints `device.adapter_info()` at startup rather than assuming, and the readback self-check
labels its verdict with the device it ran on. A successful run on llvmpipe would not be evidence about
RADV.

On this box the node is `crw-rw-rw-` (world read/write), and the build user is **not** in the
`render` group. So access works here without group membership, and adding the group is not required.
Do not "fix" this by adding the user to `render`: it is already covered by the node mode, and the
mode is the thing to check if a run ever fails to open the device.

## Toolchain

| Tool | Version | Note |
| --- | --- | --- |
| rustc | `1.102.0-nightly (fb83c26bd 2026-12-12)` | via `rustup` toolchain `nightly` |
| cargo | `1.102.0-nightly (7eba9fe95 2026-12-11)` | |
| rustup toolchains installed | `stable`, `nightly`, `nightly-2026-11-21`, `nightly-2026-11-20`, `nightly-2026-11-19`, `nightly-2026-08-02`, `nightly-2026-04-16`, `nightly-2025-12-11`, `1.98.0`, `1.97.0`, `1.95.0` (11 total) | `nightly` is the newest |
| Slint | `v1.19.1`, HEAD `5d235f5fbf`, at `/home/fedora/slint` | path dependency, not crates.io |
| wgpu | `30.0.2` (`wgpu-types` `30.0.2`) | see `Cargo.lock` |
| mitts | `0.5.23 (7924bb7599f7d21ebe9ae4707b6e9b6a158c02c9)` | build system, installed at `~/.cargo/bin/mitts` |
| mitts, patched | `0.5.23 (0376616d9e24bce871a21ea01ac16b0617d4b5e1)` | local build at `/home/fedora/mitts/target/release/mitts`, fixes the `digest_path_recursive` symlink cycle, see below |
| wild | `Wild 0.11.0 (compatible with GNU linkers)` | at `/home/fedora/.cargo/bin/wild` |
| clang | `22.1.8 (Fedora 22.1.8-22.0.riscv64.fc45)` | C, C++ and linker driver, forced in config; 447/447 rustc invocations so far |
| gcc | `16.2.1 20260819 (Red Hat 16.2.1-2)` | reachable as `cc` via ccache; was the link driver up to commit 9a7d615, now only supplies the crt objects |
| libstdc++ headers | `/usr/include/c++/16` | needed by bindgen/Skia |
| gn / ninja | `/usr/bin/gn`, `/usr/bin/ninja` | Skia build drivers |

### Why a nightly at all, and why the newest one

`-Z threads=1` is a nightly-only flag and it is part of the crash workaround below, so a nightly
toolchain is required. Use the *newest* nightly available, not a dated pin. An earlier version of
these notes carried `nightly-2026-11-19` because the `milkv-titan-riscv` skill used it in an example
command; that date is example text, not a requirement, and the installed `nightly`
(`fb83c26bd 2026-12-12`) is three weeks newer. Check before building:

```sh
rustup toolchain list
rustc +nightly --version    # and compare with any dated installs
```

If the newest nightly breaks the build, say so with the error rather than quietly downgrading.

## The crash, and the flags that avoid it

An optimising Rust build on this board is unstable: with default settings the machine resets
mid-compile. Two flags together are what make builds survivable:

```sh
RUSTFLAGS="-C opt-level=1 -Z threads=1"
```

- `-C opt-level=1` keeps codegen cheap. It overrides the profile, so even `--release` builds at
  opt-level 1. That is intentional; this is a correctness workaround, not a performance tuning.
- `-Z threads=1` limits rustc to one codegen thread per crate. Eight cores times many threads
  saturates the board.

`MITTS_JOBS=8` caps the outer parallelism at the core count. Lower it if the board gets unstable.

If a build still dies, the notes that found this workaround started from a full reset, which is:

```sh
cargo clean; mitts clean; rm -rf ~/.cache/mitts ~/.local/share/mitts
unset CFLAGS CXXFLAGS
```

Do not run that casually, it throws away the Skia build below.

## Environment scripts

- `scripts/titan-build-env.sh` is the ship-build environment. Source it, then run mitts:

  ```sh
  set -a; . scripts/titan-build-env.sh; set +a
  mitts build -v --release -j 8
  ```

  It sets `RUSTUP_TOOLCHAIN=nightly`, the crash flags, `MITTS_JOBS=8`, **`CC=clang` and
  `CXX=clang++`**, `CLANGCC`/`CLANGCXX`, `SKIA_GN_COMMAND`, `SKIA_NINJA_COMMAND`, `SKIA_GN_ARGS` and
  `BINDGEN_EXTRA_CLANG_ARGS` (both pointing at `/usr/include/c++/16`), unsets
  `CFLAGS`/`CXXFLAGS`, and adds the wild linker args. The `CC`/`CXX` pair is what carries the no-gcc
  rule to non-cargo tooling; without it only cargo's own `[env]` would enforce it.

- `scripts/run-gates-sam.sh` runs the remaining gates in sequence (test, clippy, release build) and
  then asserts the toolchain policy: `Linker: Wild` in `.comment`, and no `-C linker=cc` or `=gcc`
  anywhere in rustc's own command lines. It waits for any in-flight mitts to release the target lock
  before starting, so it can be queued behind another build.

- `scripts/gpu-runtime-evidence-sam.sh` captures the runtime side: binary size, `.comment`, section
  counts, ELF architecture, the Vulkan device summary, then a live Wayland launch and a screenshot.
  A green build does not prove the GPU path works, because the immediate-data feature is only
  resolved at device-creation time.

- `scripts/titan-mcp-env.sh` is a *debug* variant for Slint-only apps driven through the Slint MCP
  server. It is not this project's ship build and not a general baseline. It adds
  `SLINT_EMIT_DEBUG_INFO=1`, `RUST_MIN_STACK=16777216`, `SLINT_BACKEND=headless-skia` and an
  isolated `MITTS_MCP_TARGET_DIR`. Do not ship anything built with it.

- `scripts/run-mitts-verbose-sam.sh` runs a mitts command with `-v`, on the ramdisk, and reports
  live progress. Read its header before writing a new build wrapper.

## Why mitts, and why `-v`

Mitts is a cargo drop-in (`s/cargo/mitts/`) that reads the same manifest, lockfile and cargo config
and writes the same artifacts. It also brings a jobserver, so `-j` bounds inner as well as outer
parallelism. Whether it beats cargo on *this* dependency graph has not been measured here; no A/B run
exists, so no speedup is claimed.

Default mitts output is nearly silent. It names a unit only when that unit's output is consumed, so
a cold build of this graph can go thirty minutes printing nothing, which is indistinguishable from a
hang. Always pass `-v`: every rustc command, cache hits, the compiler path, and the slowest units.
`-vv` additionally logs their environment and build-script output. The log from a real run starts:

```
[mitts::plan] Planned 529 units. Deriving action keys...
[mitts::dag] Initialized DAG: 529 units (0 pre-cached)
[mitts::check] • unicode-script v0.5.9
```

### Where `-v` goes

`-v` is a per-subcommand flag, so it goes **after** the subcommand. Every command, script and note in
this project uses that order:

```sh
mitts test   -v --all-targets -j 8 -- --test-threads=1
mitts check  -v --all-targets -j 8
mitts clippy -v --all-targets -j 8
mitts build  -v --release -j 8
mitts fmt    -v --check
```

Never `mitts -v test`. The owner has made the trailing position a rule for every session. Both orders
happen to be accepted by mitts today, which is exactly why it is easy to drift, so the convention is
stated rather than left to habit. `scripts/run-mitts-verbose-sam.sh` removes the choice: it takes the
subcommand as its first argument, adds `-v` itself, and exits 2 on a caller that passes a flag where
the subcommand belongs.

### Telling a slow mitts from a stuck one, and what actually stalled this project

An earlier version of this section said two runs had been interrupted while looking hung and neither
was. That was wrong, and the correction matters more than the original advice. One of those runs was a
real bug: a non-terminating directory walk in mitts itself.

**The defect.** Fedora riscv64 ships a self-referential symlink:

```sh
readlink /usr/lib64/lp64d    # -> .
```

`yeslogic-fontconfig-sys` 6.0.2 emits `cargo:rerun-if-changed=/usr/lib64` from its pkg-config link
path, and mitts hashes build-script rerun paths with `Sha256::digest_path_recursive` in
`src/core/hash.rs`. That function recursed on `Path::is_dir()`, which follows symlinks, with no guard
against a link pointing back at one of its own ancestors. So the walk descended
`/usr/lib64/lp64d/lp64d/.../libfoo.so` forever, bounded only by `PATH_MAX`. Confirmed three ways:
`strace` showed opens at three or more `lp64d` levels, `gdb` put the thread in
`digest_file <- digest_path_recursive <- execute_build_script_with_key`, and recursion depth grew from
17 to 34 over the observation window. The same code is present upstream as of 0.5.26.

**Signature that separates it from mere slowness.** `rchar` climbs far past the size of the input
tree. A single pass over `/usr/lib64` is about 4.7 GB, so any run whose `rchar` passes roughly that
while `read_bytes` stays near a couple of MB and no `rustc` appears is re-reading the same page cache.
One run reached 175 GB. The log froze at exactly 34,187 bytes across three separate attempts, which is
the tell: a slow run drifts forward, a cyclic walk stops at the same byte offset every time because it
never leaves that one unit.

**Fix and how to gate against it.** Patched in `/home/fedora/mitts`, branch
`fix/digest-path-recursive-symlink-cycle`, commit `0376616`. It keeps a stack of canonical paths for
the directories on the current descent and skips one that is already an ancestor. An ancestor stack,
not a global visited set, so a directory legitimately reachable by two non-cyclic paths still gets
hashed and existing cache keys stay valid. Verified with `mitts test -v --lib -j 8 -- core::hash
--test-threads=1`: 6 passed, 3 of them new regression tests. To run the gates against a locally built
mitts without touching `~/.cargo/bin/mitts`:

```sh
MITTS=/home/fedora/mitts/target/release/mitts scripts/run-gates-sam.sh
```

Both gate scripts honour `MITTS` and print the resolved tool and version at the top of the summary,
because `PATH` alone is not enough: `run-gates-sam.sh` re-exports `$HOME/.cargo/bin` in front, which
silently discards a caller's PATH prefix. Confirm the running binary by exe, not by assumption:

```sh
readlink -f /proc/$(pgrep -x mitts | head -1)/exe
```

**Genuine slowness, for contrast.** Mitts still has a long phase between "planned the DAG" and
"started rustc" where it computes action keys and restores cache hits. Observed 2026-12-15, `test`
stage, about 19 minutes in, on a healthy run:

- 513 of 529 units resolved as `Fresh ... (restored from the cache)`, so almost nothing needed
  compiling, yet only 1 `Running` line had appeared.
- One thread at 99.2% CPU, the other 9 sleeping. Single-threaded work, so `-j 8` does not help it.
- `rchar` growing at roughly 95 MB/s while `read_bytes` stayed at 1.7 MB total: the bytes come from
  the page cache, not the NVMe.
- `wchar` flat at zero and `/mnt/rust-ramdisk/target` with no file newer than 3 minutes, i.e. still
  restoring into the shared cache rather than writing the target dir.
- `~/.cache/mitts/ac` at 13,870 entries and `cas/tmp/deps-<pid>-1-*` holding 70,734 staged paths.

Per-unit work scales with the dependency graph, and the path dependency on `/home/fedora/slint` is
what makes this graph expensive: that tree is 11 GB across 19,761 files, though about 11 GB of that is
its own `target/` dir, which is build output rather than input. What makes slowness *look* hung is
that stdout is block-buffered when redirected to a file, so a `-v` log can sit at a fixed size for
many minutes while real progress happens. Judge liveness by whether the log advances at all across a
few minutes, by `wchar`, and by new files in the target dir. Use `rchar` as the cyclic-walk detector:
input-tree-sized is normal, several times that with zero `wchar` is the bug.

Consequence for the gate loop: `RUSTFLAGS` and other tracked env changed between the older
`-C linker=cc` runs and the clang ones, which invalidates action keys and forces this phase to redo
its work. A mid-run `kill` prevents mitts from finishing its memo and index writes, so an interrupted
run pays the cost again next time, and it can also leave a stale fingerprint behind. Let the pipeline
reach its own exit.

## The wild linker

### A verbose log shows the mitts binary as `-C linker=...`; that is not the mitts linker

In a `-v` log from a linked stage, four units of this package (lib, bin, and the two test
harnesses) read `-C linker=/home/fedora/mitts/target/release/mitts` instead of `-C linker=clang`, while
their 22 dependency units read `-C linker=clang`. That looks like the forbidden mitts linker was
selected. It was not. It is mitts' own link-timing pass-through wrapper
(`src/adapter/rust/link_timing.rs`): when link timing is on and the configured driver is a wrappable
C/C++ driver, mitts substitutes itself for the linker, records the real driver in
`MITTS_LINK_TIMING_LINKER` (`REAL_LINKER_ENV`), and re-execs that driver to do the actual link. The
`configured` value it stores is exactly what `.cargo/config.toml` set, here `clang`, and
`unit_watch::rerunnable_command` prints the real driver back when it shows a re-runnable command line.

Two reasons this is not evidence of a violation, and one reason it is still worth reading carefully:

- The `.comment` section is the authoritative record, and it says wild. All three linked artifacts
  contain `Linker: Wild 0.11.0 (compatible with GNU linkers)`:
  `deps/rs-dma-wgpu-points-cube-rs_dma_wgpu_points_cube_unit_test`,
  `deps/rs-dma-wgpu-points-cube-rs_dma_wgpu_points_cube_bin_test`, and `librs_dma_wgpu_points_cube_lib.so`.
  Those are under `$CARGO_TARGET_DIR/debug`, which is `/mnt/rust-ramdisk/target`, not `./target`.
- The `gcc`-pattern test in `scripts/linker-proof-sam.sh` greps for `-C linker=(cc|gcc|g\+\+)`, so a
  mitts wrapper path does not match it and cannot produce a false positive. But the same grep also
  cannot see a *real* mitts-linker selection, which would appear as exactly this string. So do not
  treat "no cc|gcc|g++ found" as proof on its own: confirm wild in `.comment`, and confirm the driver
  with `-fuse-ld=wild`, which is present 26 times across the two dev-profile logs.

If link timing is unwanted, the wrapper goes away by disabling that feature rather than by changing
`linker`; the configured driver is preserved through it either way.

Use `wild`. Do not use the mitts linker.

`--linker` is a flag on `mitts build`, `test` and `run` only; there is no top-level `mitts --linker`
(it errors with `unexpected argument '--linker' found`) and `check`, `clippy` and `fmt` do not accept
it. The only value it takes is `mitts`, and `mitts build --help` describes it as selecting "the
experimental linker for native Linux x86-64 or Apple Silicon executables". riscv64 is outside that
stated support window, which is on its own enough reason not to use it here.

An earlier version of these notes claimed the mitts linker "silently substitutes the gcc driver and
bfd" and strips `.symtab` and `.debug_*`. That is not supported by the evidence on this box: the two
December-13 test artifacts behind the claim are byte-identical 25740272-byte files, both reported
`stripped` by `file`, with no `.comment`, `.symtab` or `.debug_*` sections at all, so they cannot
discriminate between the two linkers. The recommendation stands on the documented architecture
support, not on that observation.

wild is a linker, not a compiler driver, so it has to be reached through a C/C++ driver, which here
is clang. `rustc -C linker=wild` fails, because wild does not understand the `-Wl,--as-needed` and
`-nodefaultlibs` arguments rustc passes. Going through the driver works: `-B` points clang at the
directory holding `ld.wild`, and `-fuse-ld=wild` selects it by suffix. That is what
`.cargo/config.toml` does.

What the config *replaced*, measured rather than assumed: in the first cold check every rustc
invocation carried `-C linker=cc` (609 of them, counting the exact string in the `-v` log; matching
lines instead of occurrences gives 613, so the pattern matters when reproducing it), and plain
`cc` on this box is `/usr/lib64/ccache/cc`, i.e. ccache forwarding to GCC 16.2.1. That was gcc
driving the link. The project now sets `linker = "clang"`, on the project owner's instruction to use
clang and clang++ everywhere including Skia, with rebuild cost explicitly ruled out as a reason to
keep gcc.

That clang driver choice is now **observed in a project build**, not merely intended. Counting
`-C linker=` in the verbose log of the first clang-configured run (stopped part-way, to rename the
crate targets before it finished):

```text
clang-configured test run:  -C linker=clang 447   -C linker=cc 0   -C linker=gcc 0   -fuse-ld=wild 447
earlier gcc cold check:     -C linker=clang 0     -C linker=cc 609
```

A linked project artifact exists under the clang configuration too, which the cold check never
produced because `check` only writes metadata. This one came from a plain `cargo test --lib` (not
mitts, so no `-C linker=` log survives from it; the config applies either way). It is the lib test
harness, which `strings` confirms by listing `tests::immediate_range_matches_shader_struct` and the
other two test names, and it was linked at 14:02, i.e. after the clang config landed at 13:53 and
before the in-flight mitts gate started at 14:08:

```sh
$ readelf -p .comment /mnt/rust-ramdisk/target/debug/build/rs-dma-wgpu-points-cube/5d8acf3ce8bc647a/out/wgpu_points_cube_lib-5d8acf3ce8bc647a
  [     1]  GCC: (GNU) 16.2.1 20260819 (Red Hat 16.2.1-2)
  [    2f]  GCC: (GNU) 16.1.1 20260703 (Red Hat 16.1.1-4)
  [    92]  Linker: Wild 0.11.0 (compatible with GNU linkers)
```

That proves wild linked a real project target. It does not by itself prove which C driver was used,
for the reasons below; the 447/0 line count above is what carries that.

Read that output carefully before using it as a template for a check, because it is easy to draw the
wrong conclusion from it. The same three lines came from an earlier standalone probe:

```sh
$ rustc t.rs -o t -C linker=clang -C link-arg=-B$HOME/.cargo/bin -C link-arg=-fuse-ld=wild
$ file t
t: ELF 64-bit LSB pie executable, UCB RISC-V, RVC, double-float ABI, version 1 (SYSV), dynamically linked
$ readelf -p .comment t

String dump of section '.comment':
  [     1]  GCC: (GNU) 16.2.1 20260819 (Red Hat 16.2.1-2)
  [    2f]  GCC: (GNU) 16.1.1 20260703 (Red Hat 16.1.1-4)
  [    5d]  rustc version 1.102.0-nightly (fb83c26bd 2026-12-12)
  [    92]  Linker: Wild 0.11.0 (compatible with GNU linkers)
```

So rustc's `-Wl,...` arguments do reach wild correctly through clang. Read that output carefully
before using it as a template for a check, because it is easy to draw the wrong conclusion from it:

- The two GCC lines are **not** a gcc link. They come from the C runtime objects Fedora ships, which
  clang links in unchanged. `readelf -p .comment` therefore cannot disprove gcc as the driver.
- clang adds no `.comment` entry of its own. There is no `clang version` string to grep for, so
  `.comment` cannot *confirm* clang either.
- The only `.comment` line that is genuinely diagnostic here is `Linker: Wild 0.11.0`.

The authoritative record of the driver is rustc's own command line, which `mitts <subcommand> -v`
prints: grep the build log for `-C linker=`. `scripts/run-gates-sam.sh` does exactly that.

The C/C++ side is aligned the same way: `CC=clang` / `CXX=clang++` for cc-rs, and `CLANGCC` /
`CLANGCXX` for Skia. cc-rs checks `$CC` first (cc 1.14.0 `src/lib.rs:4596`); if it is unset the
fallback is plain `cc` (`:4578`, `:4590`), and clang is only chosen automatically under
`prefer_clang()` or LTO (`:4585`). The `("CC", "gcc", "cc", "clang")` tuple at `:4575` is a list of
names, not a search order. On this box the unset case lands on ccache and therefore on gcc, which is
why `CC` has to be set rather than left alone. skia-bindings prefers `CLANGCC` over `CC` specifically
because `CC` is often gcc (`skia-bindings-0.157.0/build_support/skia/config.rs:43-50`), and its own
default is clang, so Skia was already on clang before this change. `SKIA_GN_ARGS` and
`BINDGEN_EXTRA_CLANG_ARGS` point at `/usr/include/c++/16`, the newest libstdc++ header set on this
board.

Setting `CC`/`CXX` changes the fingerprint of every build script in the graph; the cold log recorded
80 `build_script_build` compiles. Note that the first clang-configured run rebuilt about 388 of 529
units, which is much more than the build-script count alone. Most of that is profile, not the
compiler change: `check` produces metadata only (310 of its units) and `test` needs linkable object
code, so switching between them invalidates work independently of `CC`/`CXX`. Expect the first build
under a new profile to be close to a full rebuild.

Verify wild really ran, rather than assuming it:

```sh
readelf -p .comment "$CARGO_TARGET_DIR/release/rs-dma-wgpu-points-cube"
```

with `CARGO_TARGET_DIR=/mnt/rust-ramdisk/target`. It should mention Wild. Absent that, the build
quietly fell back to bfd.

**Verified (2026-12-15).** `scripts/run-gates-sam.sh` runs this as a gate and fails closed if the banner is
absent. Observed on `/mnt/rust-ramdisk/target/release/rs-dma-wgpu-points-cube` (42,716,264 bytes):

```text
  [     1]  GCC: (GNU) 16.2.1 20260819 (Red Hat 16.2.1-2)
  [    2f]  GCC: (GNU) 16.1.1 20260703 (Red Hat 16.1.1-4)
  [    5d]  rustc version 1.102.0-nightly (fb83c26bd 2026-12-12)
  [    92]  Linker: Wild 0.11.0 (compatible with GNU linkers)
```

The two GCC lines are expected and are not evidence of a gcc driver: they come from the Fedora crt objects that
clang links unchanged. Only the `Linker:` line identifies the linker, and `.comment` can neither prove clang nor
disprove gcc. The authoritative record of the driver is rustc's own command line in the `-v` stage logs, which
the same script greps for `-C linker=clang` and rejects any `cc`/`gcc`/`g++`.

The identical bytes are in the durable copy at
`/home/fedora/milkv-titan-f45-vibe-jcode/bin-sam/rs-dma-wgpu-points-cube` (sha256
`256153b1fd15909bde3d16392da79147bef73730fe788061a11e460432a1e4a5`), which exists because
`/mnt/rust-ramdisk` is tmpfs and its contents do not survive a reboot.

**Owner-tested (2026-12-15).** Beyond the automated gates, the shipped binary was run interactively on the
board and the goal was accepted on that basis. `SELFCHECK PASS (hardware)` on AMD Radeon R9 380 / RADV TONGA,
Vulkan, with `RS_DMA_SELFCHECK=1`; plain invocation opens the Slint window under an active Wayland session.

**No global linker entry.** `~/.cargo/config.toml` deliberately has no `linker` key. Adding one
machine-wide would break `mitts build --linker=...` for every other project. Selection of both the
linker and the forced `CC`/`CXX`/`CLANGCC`/`CLANGCXX` is per-project, in this project's
`.cargo/config.toml`.

**Precedence trap.** A `RUSTFLAGS` in the environment *replaces* the `rustflags` array in any
`.cargo/config.toml`; the two do not merge. Since `titan-build-env.sh` exports `RUSTFLAGS` (it must,
for the crash flags), the config's `rustflags` alone would be ignored. Both places therefore carry
the same two link args.

## Formatting and the `--all` trap

`rustfmt.toml` copies Slint's own (`edition = "2024"`, `use_small_heuristics = "Max"`). The heuristic
setting matters more than it looks: without it, wgpu descriptor literals such as
`wgpu::Extent3d { width, height, depth_or_array_layers: 1 }` get exploded over five lines each.

Run the formatter **without** `--all`:

```sh
mitts fmt --check    # 3 files, this package only
```

`mitts fmt --all` does not stay inside this package. It walks the path dependencies too, so it
formats `/home/fedora/slint`'s ~1900 source files, most of which are not formatted to that tree's
own rustfmt.toml. The gate output then looks like this project has a formatting problem when it is
really reporting on someone else's checkout, and a bare `mitts fmt --all` would *rewrite* the Slint
working tree. `--all` was run once with `--check` here, which is read-only, and
`git -C /home/fedora/slint status --porcelain` confirmed 0 modified files afterwards. Do not run
`mitts fmt --all` without `--check`.

## Native only

This project builds and tests the native `riscv64gc-unknown-linux-gnu` target only. The upstream
example was written as a web-first demo and carries a `rust/index.html` plus wasm-gated code and
dependencies; those are kept so the file layout matches upstream and the wasm path can be revived,
but they are not built, not tested, and not supported here. Note that `wasm32-unknown-unknown` *is*
installed on the active nightly toolchain (`rustup target list --installed`), so this exclusion is a
deliberate policy enforced by which commands are run, not something the toolchain prevents. Nothing
in the command list below targets it.

## Ramdisk recipe

Building on tmpfs and keeping the cache on NVMe, which is much faster on this board. `/mnt` on this
machine also holds `ffmpeg-ram`, `titan-nvme` and `titan-usb`; none of those are the Rust build
location, so do not redirect `CARGO_TARGET_DIR` at one of them by analogy.

```sh
sudo mount -t tmpfs -o size=32G,noatime tmpfs /mnt/rust-ramdisk
sudo chown "$USER":"$USER" /mnt/rust-ramdisk
mkdir -p /mnt/rust-ramdisk/target /mnt/rust-ramdisk/tmp
```

Then:

```sh
export CARGO_TARGET_DIR=/mnt/rust-ramdisk/target
export TMPDIR=/mnt/rust-ramdisk/tmp
# MITTS_CACHE_DIR is deliberately NOT set
```

`/mnt/rust-ramdisk` is tmpfs: everything in it is gone on reboot, so treat `target/` there as
throwaway and never put a source, report, or handoff inside it.

**Do not unmount it as cleanup.** The mount stays up for the whole project, through every build and
test iteration, the commit, and the push. A cold build of this graph is 529 units and took 42m55s
under the previous `-C linker=cc` configuration, so tearing the mount down early makes any follow-up
fix expensive. Copying a finished binary out to the project's own `target/` is an optional archival
step, not a reason to unmount.

**The mitts cache stays on NVMe.** Leave `MITTS_CACHE_DIR` unset so it keeps its default of
`~/.cache/mitts`. That cache holds the from-source Skia build, which is expensive to reproduce;
putting it on tmpfs means paying for it again after every reboot.

One caveat found by watching real `-v` runs: **the ramdisk does very little under mitts.** In the
cold `check` run, 506 of 529 rustc `--out-dir` arguments pointed into
`~/.cache/mitts/cas/tmp/stage_*` rather than `CARGO_TARGET_DIR`; re-checked during the clang `test`
run, every sampled `--out-dir` (244) was under the cache and none was on the ramdisk. `TMPDIR` was
also unused: `/mnt/rust-ramdisk/tmp` stayed at 0 bytes while the run was going.

What the ramdisk does hold is the final artifact directory, which reached 3.5 GB once linking
started, against 42 GB in `~/.cache/mitts`. So the cache-on-NVMe rule matters far more than the
target-on-tmpfs rule, and the speedup usually attributed to a ramdisk target is mostly coming from
somewhere else. Do not assume moving `CARGO_TARGET_DIR` to tmpfs will behave the way it would under
plain cargo.

Timing observed for the whole 529-unit cold `check`: 42m55s wall against 99m58s of user time, which
is 2.33 of 8 cores on average, and the 8-slot jobserver was present but largely idle. Roughly
23 of those 43 minutes had no rustc activity at all and no cache writes, which is a mitts-side serial
phase rather than compilation; that pattern did not clearly reproduce in the later `test` run, so
treat it as observed-once, not established. The practical conclusion is that `-j 8` with
`MITTS_JOBS=8` and `-Z threads=1` is not over-subscribing this board.

## Skia

Skia must be built from source on riscv64. There are no prebuilt skia binaries for this
architecture, so any "use the prebuilt" advice from x86 documentation does not apply.

Slint 1.19.1 resolves `skia-safe`/`skia-bindings` 0.157.0. That registry crate ships the full Skia
source tree, so no separate clone is needed. The older 0.153.3 present in the registry is not what
this build uses. `SKIA_GN_COMMAND`, `SKIA_NINJA_COMMAND`, `SKIA_GN_ARGS` and
`BINDGEN_EXTRA_CLANG_ARGS` in `titan-build-env.sh` exist to make that from-source build find the
right C++ headers.

For this project in particular, Skia is not in the active dependency graph: the chosen features are
`unstable-wgpu-30` plus `renderer-femtovg-wgpu`, so the FemtoVG-over-wgpu path is used rather than
the Skia renderer. The environment variables are set anyway so the same script works for the Slint
tree and for the MCP/headless-skia baseline.
