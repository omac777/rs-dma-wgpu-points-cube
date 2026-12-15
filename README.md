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

| Before | After |
| --- | --- |
| `slint = { workspace = true }` (Slint 1.14, from the example's workspace) | path deps on `/home/fedora/slint` at v1.19.1 |
| `use slint::wgpu_27::{...}` | `use slint::wgpu_30::{WGPUConfiguration, WGPUSettings, wgpu}` |
| `.require_wgpu_27(...)` | `.require_wgpu_30(...)` |
| `slint::GraphicsAPI::WGPU27 { device, queue }` | `slint::GraphicsAPI::WGPU30 { device, queue, .. }` |
| push constants | wgpu 30 immediates |
| `var<push_constant> pc` in WGSL | `var<immediate> pc` |
| `multiview: None` | `multiview_mask: None` |
| edition 2021, `rust-version 1.88` | edition 2024, `rust-version 1.95` |
| `serde` / `serde_json` | removed, unused |
| nested `rust/Cargo.toml`, `../../logo` asset path | root `Cargo.toml`, vendored `assets/slint-logo-small-light.png` |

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
32 is a long way under the Vulkan budget (128 to 256 bytes on RADV), so there is room to add fields.

The struct name was kept as `PushConstants` on both sides even though the mechanism is now
immediates. The test `immediate_range_matches_shader_struct` pins the Rust size, the WGSL address
space, and the alignment multiple together, so a rename on one side shows up as a failure.

## Layout

```
Cargo.toml                 package manifest, at the root so mitts/cargo can be run here; points
                           [lib] and [[bin]] at rust/, and build = "rust/build.rs"
.cargo/config.toml         project-local wild linker selection
rust/
  build.rs                 compiles ui/scene.slint
  main.rs                  thin binary entry point
  wgpu_points_cube_lib.rs  renderer, entry point, and the headless tests
  shader.wgsl              vertex + fragment, reads var<immediate>
  index.html               upstream web harness, kept but unused here
  README.md                upstream's original short readme
  myRustSlintWasmHistory.txt  author's original notes, preserved as-is
ui/scene.slint             the Slint component
assets/                    vendored Slint logo
scripts/                   Titan build environments and the verbose runner
ENVIRONMENT.md             board facts, toolchain, linker and ramdisk policy
```

The crate layout is upstream's; only the manifest moved to the root, and `build.rs` consequently
resolves `ui/scene.slint` from `CARGO_MANIFEST_DIR` instead of the working directory.

## Build and run

Everything below is native riscv64 on the Titan. Use mitts, not cargo, and always pass `-v` or the
build looks like a hang for thirty minutes.

```sh
set -a; . scripts/titan-build-env.sh; set +a
export CARGO_TARGET_DIR=/mnt/rust-ramdisk/target TMPDIR=/mnt/rust-ramdisk/tmp

mitts -v check  --all-targets -j 8
mitts -v test   --all-targets -j 8 -- --test-threads=1
mitts -v clippy --all-targets -j 8
mitts -v build  --release -j 8
readelf -p .comment /mnt/rust-ramdisk/target/release/wgpu_points_cube   # expect "Wild"
mitts fmt --check                                                        # no --all, see ENVIRONMENT.md
```

Then run it under Wayland:

```sh
/mnt/rust-ramdisk/target/release/wgpu_points_cube
```

It needs `/dev/dri/renderD128` and a Wayland session; the renderer is selected by
`BackendSelector::require_wgpu_30`, which will fail rather than silently fall back to another
backend.

`scripts/run-mitts-verbose-sam.sh` wraps a mitts invocation with `-v`, the ramdisk environment, and
live per-unit progress reporting.

## Tests

The unit tests are headless and need no GPU. They run on `i-slint-backend-testing`:

- `immediate_range_matches_shader_struct` — the 32-byte immediate range, its size derived from the
  struct, `IMMEDIATE_DATA_ALIGNMENT`, and struct size vs the two `vec4`s.
- `shader_declares_immediate_not_push_constant` — WGSL uses `var<immediate>` and not
  `var<push_constant>`, and both entry points exist. A leftover `push_constant` would fail naga
  validation at runtime.
- `headless_backend_ui_contract` — the six properties the rendering notifier reads by name, a
  texture binding round-trip, and the requested-texture-size chain.

Renaming any property in `ui/scene.slint` is otherwise a silent runtime failure, because Slint
generates a getter per property and nothing references them until the notifier runs. These tests are
what turn that into a compile error.

Two constraints on how they are written:

- `init_no_event_loop()` claims a thread-local `OnceCell` and panics on a second call. Anything
  needing the testing backend therefore lives in one test function, which also removes any
  dependence on harness scheduling.
- Tests run with `--test-threads=1`, matching the rest of the Slint tree on this board.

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
