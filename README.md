# rs-dma-wgpu-points-cube

A Slint UI with a wgpu point-sprite cube rendered underneath it. Eight instanced quads, one per
cube corner, rotated by three sliders. The wgpu work happens off-screen into a texture that the Slint
tree then displays, so the UI toolkit and the raw GPU code share one device.

Ported from David Marceau's `wgpu_points_cube` example, which shipped against Slint 1.14 and the
`slint::wgpu_27` bridge. This version targets:

- **Slint 1.19.1** from the local source tree at `/home/fedora/slint` (path dependency, not
  crates.io)
- **wgpu 30.0.2**, using the `slint::wgpu_30` re-export
- **Rust edition 2024**
- **Immediate data instead of push constants**
- **Native `riscv64gc-unknown-linux-gnu` only**, on a Milk-V Titan

See [ENVIRONMENT.md](ENVIRONMENT.md) for the exact board, toolchain and linker setup, and for why
each unusual choice was forced.

Repository: <https://github.com/omac777/rs-dma-wgpu-points-cube>

## What changed in the port

Measured against the fetched original (`rust/Cargo.toml`, `version = "1.14.0"`, edition 2021), not
from memory:

| Before | After |
| --- | --- |
| `slint = { path = "../../../api/rs/slint", features = ["unstable-wgpu-27"] }` | path dep on `/home/fedora/slint` at v1.19.1 with `unstable-wgpu-30` |
| `bytemuck = { workspace = true }`, `wgpu-27 = { workspace = true, ... }` | direct version requirements, `wgpu = "30"` |
| `use slint::wgpu_27::{...}` | `use slint::wgpu_30::{WGPUConfiguration, WGPUSettings, wgpu}` |
| `.require_wgpu_27(...)` | `.require_wgpu_30(...)` |
| `slint::GraphicsAPI::WGPU27 { device, queue }` | `slint::GraphicsAPI::WGPU30 { device, queue, .. }` |
| push constants | wgpu 30 immediates |
| `var<push_constant> pc` in WGSL | `var<immediate> pc` |
| `multiview: None` | `multiview_mask: None` |
| edition 2021, no `rust-version` declared | edition 2024, `rust-version = "1.95"` |
| `serde` / `serde_json` present | removed, unused |
| manifest in `rust/`, asset at `../../../logo/slint-logo-small-light.png` | root `Cargo.toml`, vendored `assets/slint-logo-small-light.png` |

### Push constants became immediates

wgpu 30 replaced push constants with immediate data. The shape of the call changed, and so did one
number that is easy to get wrong.

```rust
wgpu_settings.device_required_features = wgpu::Features::IMMEDIATES;
wgpu_settings.device_required_limits.max_immediate_size = IMMEDIATE_SIZE;
// ...
let pipeline_layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
    bind_group_layouts: &[],
    immediate_size: IMMEDIATE_SIZE,
    // ...
});
// ...
rpass.set_immediates(0, bytemuck::bytes_of(&immediates));
```

Three things worth knowing:

- `max_immediate_size` defaults to **0**. Requesting a non-zero range without raising the limit is
  an error, and a non-zero range also requires `Features::IMMEDIATES`. Both must be set explicitly.
- `set_immediates(offset, data)` takes a **byte offset** into the immediate range, not a stage mask.
  Unlike `set_push_constants`, immediates are visible to every stage in the pipeline, so there is no
  per-stage range to declare.
- The alignment rule is **4 bytes**, not 16. `wgpu::IMMEDIATE_DATA_ALIGNMENT` is `4`
  (`wgpu-types-30.0.2/src/lib.rs:149`), pipeline layout creation rejects any `immediate_size` that is
  not a multiple of it, and `set_immediates` applies the same rule to both the offset and the length.

`IMMEDIATE_SIZE` is derived rather than written out:

```rust
const IMMEDIATE_SIZE: u32 = size_of::<PushConstants>() as u32;
```

so the pipeline layout and the device limit cannot drift apart from the struct. The struct is two
`[f32; 4]` fields, 32 bytes, which matches the WGSL `PushConstants` struct with its two `vec4`s.

On Vulkan, immediates are push constants by another name: `wgpu-hal-30.0.2/src/vulkan/adapter.rs:1746`
sets `max_immediate_size: limits.max_push_constants_size` and `vulkan/command.rs:948` implements
`set_immediates` as `cmd_push_constants` with `ShaderStageFlags::ALL`. Measured on this board with
`vulkaninfo`: RADV TONGA reports `maxPushConstantsSize = 256`, so 32 bytes has 8x headroom. No
extension is required; `VK_EXT_extended_dynamic_state3` is not involved and does not appear anywhere
in `wgpu-hal-30.0.2/src`.

The struct name was kept as `PushConstants` on both sides even though the mechanism is now
immediates. The test `immediate_range_matches_shader_struct` pins the Rust size, the WGSL address
space, and the alignment multiple together, so a rename on one side shows up as a failure.

### Both immediate fields are live, and a test now guards that

Upstream shipped `light_color_and_time` written every frame by `DemoRenderer::render` and read by
nothing: its shader only touched `pc.rotation`, and `out.color` came from vertex position alone. That
is legal (the required slots are a subset of the 0..32 range `set_immediates` writes) so it is not a
compile error, but it does mean three UI properties plus the elapsed timer changed nothing on screen.
It is inherited, not a port regression, and it is now fixed here rather than preserved:

```wgsl
@fragment
fn fs_main(@location(0) color: vec3<f32>) -> @location(0) vec4<f32> {
    return vec4<f32>(color * pc.light_color_and_time.xyz, 1.0);
}
```

The reason to close it rather than leave it alone is verification. While the field was dead, no UI
control could change it, so an on-screen check could only ever prove the `rotation` half of the
immediate range reached the GPU. With both halves live, the readback self-check varies each field
separately and asserts each one moves pixels, which is a much stronger claim about the driver.

`every_immediate_field_is_read_by_the_shader` asserts on the WGSL source text, because a struct field
can be perfectly valid and completely inert at the same time. A field added later and never read will
fail that test instead of quietly doing nothing.

## Layout

```
Cargo.toml                 package manifest, at the root so mitts/cargo can be run here; points
                           [lib] and [[bin]] at rust/, and build = "rust/build.rs"
.cargo/config.toml         project-local wild linker selection, plus forced clang CC/CXX/CLANGCC/CLANGCXX
rust/
  build.rs                 compiles ui/scene.slint
  main.rs                  thin binary entry point
  rs_dma_wgpu_points_cube_lib.rs  renderer, entry point, and the headless tests
  shader.wgsl              vertex + fragment, reads var<immediate>
  index.html               upstream web harness, kept but unused here
  README.md                upstream's original short readme
  myRustSlintWasmHistory.txt  author's original notes, preserved as-is
ui/scene.slint             the Slint component
assets/                    vendored Slint logo
scripts/titan-build-env.sh     the ship-build environment
scripts/titan-mcp-env.sh       debug variant for the Slint MCP server, not for shipping
scripts/run-mitts-verbose-sam.sh  mitts wrapper, adds -v after the subcommand, live progress
scripts/run-gates-sam.sh          chained gates + wild/clang/no-gcc assertions
scripts/gpu-runtime-evidence-sam.sh  live Wayland run, adapter + GPU self-check, linker evidence
ENVIRONMENT.md             board facts, toolchain, linker and ramdisk policy
```

The crate layout is upstream's; only the manifest moved to the root, and `build.rs` consequently
resolves `ui/scene.slint` from `CARGO_MANIFEST_DIR` instead of the working directory.

## Build and run

Everything below is native riscv64 on the Titan. Use mitts, not cargo, and always pass `-v` or the
build looks like a hang for thirty minutes.

The `check` timings quoted in ENVIRONMENT.md come from an earlier run that used `-C linker=cc`, and
the driver has since been switched. Under the clang configuration the `test` line below is in flight
rather than finished, so treat it as running, not proven. What is measured is the driver itself: every
rustc invocation in that run so far carries `-C linker=clang` (447 of them, with `-C linker=cc` and
`-C linker=gcc` at zero). Separately, a `cargo test --lib` at 14:02 produced a lib test-harness binary
whose `.comment` reports `Linker: Wild 0.11.0`.

```sh
set -a; . scripts/titan-build-env.sh; set +a
export CARGO_TARGET_DIR=/mnt/rust-ramdisk/target TMPDIR=/mnt/rust-ramdisk/tmp

mitts check  -v --all-targets -j 8
mitts test   -v --all-targets -j 8 -- --test-threads=1
mitts clippy -v --all-targets -j 8
mitts build  -v --release -j 8
readelf -p .comment /mnt/rust-ramdisk/target/release/rs-dma-wgpu-points-cube   # expect "Wild"
mitts fmt    -v --check                                                # no --all, see ENVIRONMENT.md
```

Then run it under Wayland:

```sh
/mnt/rust-ramdisk/target/release/rs-dma-wgpu-points-cube
```

It needs `/dev/dri/renderD128` and a Wayland session; the renderer is selected by
`BackendSelector::require_wgpu_30`, which will fail rather than silently fall back to another
backend.

`scripts/run-gates-sam.sh` runs test, clippy and the release build in sequence, waits for any
in-flight mitts to release the target lock first, and then asserts the toolchain policy rather than
assuming it: `Linker: Wild` in the binary's `.comment`, and no `-C linker=cc` or `=gcc` in rustc's
own command lines. Verbosity always follows the subcommand, `mitts test -v`, never `mitts -v test`.

`scripts/gpu-runtime-evidence-sam.sh` captures the runtime evidence: binary size, `.comment`, debug
section count, ELF architecture, the Vulkan device summary, then a live Wayland run that records the
adapter the app selected and the result of its on-GPU readback self-check. No screen capture is
possible on this compositor (GNOME Shell 51.beta exposes neither the screencopy protocol nor an
accessible D-Bus screenshot method), which is exactly why the proof is a pixel readback rather than a
picture. See `docs-sam/gpu-readback-selfcheck-sam.md` for the design.

`scripts/run-mitts-verbose-sam.sh` wraps a single mitts invocation with `-v`, the ramdisk environment,
and live per-unit progress reporting. It takes the subcommand as its first argument and appends `-v`
after it, so the placement cannot be got wrong from the outside.

## Tests

The unit tests are written to be headless and to need no GPU. They run on `i-slint-backend-testing`.

They have now been executed. An earlier note here said they had not, because the two runs to that point
were both `check`, which type-checks test code but never links or runs it. The gate that runs them is
`mitts test -v --all-targets -j 8 -- --test-threads=1`, and it passed:

```text
test tests::every_immediate_field_is_read_by_the_shader ... ok
test tests::headless_backend_ui_contract ... ok
test tests::immediate_range_matches_shader_struct ... ok
test tests::shader_declares_immediate_not_push_constant ... ok
test result: ok. 4 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out
```

4 passed, 0 failed, 0 ignored across 2 test binaries in 129.06 s, so nothing was silently skipped.
That was the first end-to-end `test` run for this port.

Results below are filled from the actual logs, never from expectation. Every row is from a single
pipeline run against the final source, with `MITTS` pointing at the patched mitts build so the walk
that stalled earlier attempts was already fixed:

| Gate | Command | Result | Evidence |
|---|---|---|---|
| test | `mitts test -v --all-targets -j 8 -- --test-threads=1` | **pass**, 4 passed / 0 failed / 0 ignored, 2 binaries, 129.06 s | `test-sam.log` |
| clippy | `mitts clippy -v --all-targets -j 8` | **pass**, 0 errors, 0 warnings, 4 linted / 525 cached, 104.22 s | `clippy-sam.log` |
| release build | `mitts build -v --release -j 8` | **pass**, rc=0, 2 compiled / 524 cached, 211.46 s | `release-sam.log` |
| wild linker | `readelf -p .comment` on the release binary | **pass**, `Linker: Wild 0.11.0 (compatible with GNU linkers)` | `linker-proof-sam.sh` |
| no gcc | `-C linker=` across every stage log | **pass**, 0 `cc`/`gcc`/`g++` drivers; `ELF: ELF64 RISC-V`, 7 debug/symtab sections survived | `linker-proof-sam.sh` |
| GPU self-check | `RS_DMA_SELFCHECK=1` under Wayland | **pass**, `SELFCHECK PASS (hardware)` on AMD Radeon R9 380 Series (RADV TONGA), backend Vulkan | `evidence-sam/run-sam.log` |

The release binary is `/mnt/rust-ramdisk/target/release/rs-dma-wgpu-points-cube`, 42,716,264 bytes,
whose `.comment` also records `rustc version 1.102.0-nightly (fb83c26bd 2026-12-12)`.

### GPU self-check result

This is the only gate that proves the wgpu path rather than the Rust type checker, because
`Features::IMMEDIATES` is resolved at device-creation time and a green build can still fail the moment
wgpu asks RADV for immediates. It passed:

```text
wgpu adapter: AMD Radeon R9 380 Series (RADV TONGA) vendor=0x1002 device=0x6939
              type=DiscreteGpu driver=radv Mesa 26.2.0 backend=Vulkan (32 requested immediate bytes)
SELFCHECK PASS (hardware): on AMD Radeon R9 380 Series (RADV TONGA) (backend Vulkan) the 32-byte
              immediate range reached the shader; rotation changed 10 bytes, light colour changed 8 bytes
```

What that establishes, and what it does not: the process bound `renderD128` through RADV, so the
adapter is the discrete GPU and not the `llvmpipe` CPU driver this board also exposes. Three renders
with different immediates were read back off the GPU and compared byte-wise, and changing the rotation
field moved 10 bytes while changing the light colour moved 8, so distinct ranges of the same
32-byte block demonstrably reach the shader. Screen capture is unavailable here, so pixels came back
through a readback buffer rather than a screenshot.

The self-check exits as soon as it reports, because it runs once inside the `RenderingSetup` notifier.
A short wall time is therefore not evidence of a skipped check: the `PASS` line is printed only by the
comparison that actually ran, and the script treats `SELFCHECK PASS` as its completion signal rather
than a timeout.

An earlier pipeline run on the pre-lint-fix source took 238.45 s for test and 106.25 s for clippy and
reported one clippy warning, `clippy::single_match` at the `graphics_api` match in the rendering
notifier. That arm is now an `if let`; the fall-through behaviour is unchanged, because Slint can
report a backend other than the one requested and an unset underlay is already tolerated by the
`BeforeRendering` arm. The whole pipeline was then rerun so that every figure above describes the code
in the tree, and the faster test and release times on the rerun are cache hits from the first pass,
not a change in what was compiled.

Both gate runs also reported the package's units as **impure**, for a reason worth recording:
Slint's codegen emits `scene.rs` containing an `include_bytes!` with the absolute path to
`assets/slint-logo-small-light.png`, and mitts flags an absolute path needle in `OUT_DIR`. It is
harmless for this port (it disables cache sharing for those units, not correctness), but it does mean
those units rebuild rather than restoring from cache.

- `immediate_range_matches_shader_struct` — the 32-byte immediate range, its size derived from the
  struct, `IMMEDIATE_DATA_ALIGNMENT`, and struct size vs the two `vec4`s.
- `shader_declares_immediate_not_push_constant` — WGSL uses `var<immediate>` and not
  `var<push_constant>`, and both entry points exist. A leftover `push_constant` would fail naga
  validation at runtime.
- `every_immediate_field_is_read_by_the_shader` — parses the field names out of the WGSL
  `PushConstants` struct and requires each one to be read through `pc.<field>`, plus the individual
  lanes (`pc.rotation.x/y/z`, `pc.light_color_and_time.xyz`). Deriving the field list from the shader
  rather than hard-coding it means a new field that Rust fills but the shader ignores fails here.
  This is the test that `light_color_and_time` used to defeat, when it was inert.
- `headless_backend_ui_contract` — the six properties the rendering notifier reads by name, a
  texture binding round-trip, and the requested-texture-size chain.

Renaming any property in `ui/scene.slint` is otherwise a silent runtime failure, because Slint
generates a getter per property and nothing references them until the notifier runs. These tests are
what turn that into a compile error.

Two constraints on how they are written:

- `init_no_event_loop()` calls `set_platform()`, which returns `AlreadySet` if the thread-local
  `GLOBAL_CONTEXT` is claimed and `init_no_event_loop()` turns that into a panic. Under the default
  harness each test runs on its own thread so repeat calls look harmless, but `--test-threads=1`
  puts them on one thread and the second call would panic. Anything needing the testing backend
  therefore lives in a single test function, which removes the dependence on harness scheduling.
- Tests are run with `--test-threads=1` for the reason above. That is this project's own choice, not
  a convention imported from the Slint tree: no `--test-threads=1` appears in Slint's CI configs or
  scripts on this checkout.

Property visibility matters for the tests. `selected-rotation-*` are declared `out`, so Slint emits
a getter but **no** public setter (see `internal/compiler/generator/rust.rs`, where setter emission
is gated on `if !p.read_only()`). The app only ever reads the rotation, so `out` is correct; a test
that tried `set_selected_rotation_x` would not compile. `texture` is `in`, which is what makes
`app.set_texture(...)` in the notifier legal.

## Native only, deliberately

The upstream example is web-first: it has a `wasm32` dependency block, `wasm_bindgen` gating, and an
`index.html`. All of it is kept so the tree still matches upstream and the wasm path could be
revived, but nothing wasm is built, tested, or supported here. The target audience is this board and
its Radeon R9 380.

## Upstream and licensing

Derived from David Marceau's `wgpu_points_cube` example, whose original notes are preserved in
`rust/myRustSlintWasmHistory.txt`. The port was checked against Slint's own `wgpu_texture` example
(`examples/wgpu_texture/` at v1.19.1) for the current property-visibility and texture-bridge idioms.

MIT licensed, as upstream. See [LICENSE.md](LICENSE.md). `rust/shader.wgsl` and `ui/scene.slint` keep
their original `Copyright © SixtyFPS GmbH <info@slint.dev>` and `SPDX-License-Identifier: MIT` headers;
the port itself (edition 2024, Slint 1.19.1, wgpu 30 immediate data, the riscv64 build environment and
scripts) is original work under the same terms.

The build environment under `scripts/` and the notes in [ENVIRONMENT.md](ENVIRONMENT.md) are specific
to one machine: they reference a particular Slint checkout path, a particular mount point, and a
particular GPU. Treat them as a worked example for a riscv64 board rather than portable setup.
