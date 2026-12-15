# Audit follow-ups (verified against source at f0737a0)

Kitten (`slint-wgpu-review`) filed an audit. This is my own re-verification of every claim, with the
ones I could not reproduce called out. Nothing here is applied yet: the source edits below would
change inputs the in-flight `mitts test` stage has not compiled yet, so a mistake in them would look
like a gate failure rather than a bad edit. Order of work is: let the gate finish, apply these, re-run.

## Confirmed defects

### 1. `light_color_and_time` is written and never read

`rust/shader.wgsl:10` declares it, `rust/rs_dma_wgpu_points_cube_lib.rs:142` fills it with
`(selected_red, selected_green, selected_blue, elapsed)`, and the shader body only reads
`pc.rotation.x/y/z` (lines 65-67). Fragment colour is derived from vertex position alone
(`out.color = (p + vec3<f32>(0.5))`, line 73, consumed at line 77). So three UI properties and the
elapsed timer are inert. Legal, not a compile error, inherited from upstream.

Two ways out. Making the field live is the smaller change and preserves the example's intent:

```wgsl
@fragment
fn fs_main(@location(0) color: vec3<f32>) -> @location(0) vec4<f32> {
    return vec4<f32>(color * pc.light_color_and_time.xyz, 1.0);
}
```

Dropping it instead shrinks `IMMEDIATE_SIZE` from 32 to 16 and deletes the `get_selected_*` reads,
which also makes the immediate range a single vec4. Rejected: the three properties are part of the
`.slint` contract the headless test pins (`selected-red/green/blue` at 0.2/0.5/0.9), and a wider
immediate range is the more interesting thing to prove works on this driver.

Side benefit for the readback self-check: if colour depends on the immediate range too, a change in
either field moves pixels, so the check is not sensitive to `rotation` alone.

### 2. Zero texture extent panics (latent, inherited from upstream)

`rust/rs_dma_wgpu_points_cube_lib.rs:135-138` passes `width`/`height` straight to `create_texture`, which is
infallible (`wgpu-30.0.2/src/api/device.rs:294`). wgpu-core rejects a zero extent
(`wgpu-core-30.0.2/src/conv.rs:251`, `TextureDimensionError::Zero`) and routes the error to the
default uncaptured handler, which panics (`wgpu-30.0.2/src/backend/wgpu_core.rs:692-695`).

Reachability is *not* proven. The size comes from `image.width / 1phx` (`ui/scene.slint:8-9`) on an
element with `preferred-width: 640px`, and the headless test asserts it is non-zero after `show()`.
A minimise or a zero-pixel-ratio layout is the plausible route. Guard costs one line and turns a
panic into a skipped frame:

```rust
if width == 0 || height == 0 {
    return self.next_texture.clone();
}
```

### 3. `Cargo.toml:37` comment is wrong about upstream

The comment says the dependency is written "how slint's own wgpu_texture example is written". Upstream
is actually `wgpu-30 = { workspace = true, features = ["wgsl"] }`
(`/home/fedora/slint/examples/wgpu_texture/Cargo.toml:25`): a renamed workspace dependency, default
features left on. Ours pins the version directly, which is a defensible choice for this repo, but the
justification is wrong as written.

Kitten's related claim that `default-features = false` "buys nothing" because FemtoVG re-enables them
is a *feature unification across the graph* argument, and it is right that `cargo tree` shows wgsl,
std, vulkan, metal, gles, dx12, webgpu and web all enabled in this build. It is still worth keeping
the explicit narrow request: it documents what our file needs, and it survives a future change that
drops FemtoVG. Fix the comment, keep the dependency.

### 4. Gate assertions can pass on absent evidence

`scripts/run-gates-sam.sh:92-96`: `drivers` comes from a grep, and if that grep finds nothing the
`if echo "$drivers" | grep -qE ...` test fails to match, so the script prints `NO-GCC: clean`. Empty
evidence reads as success. Under the owner's "no gcc anywhere" rule this must fail closed: no log, no
matches, or zero clang-driver lines is a VIOLATION, not a pass.

Kitten attributed this to `release-sam.log` not existing. That part does not hold: `run_stage`
(line 33-49) writes `$SCRATCH/$name-sam.log` for each of `test`, `clippy` and `release`, so the file
is there by the time the block runs. The fail-open *shape* is real, the stated cause is not, and the
distinction matters because it changes what the fix has to be: check that the log exists **and** that
it contains clang-driver lines, rather than just guarding against a missing file.

Same shape at line 102 for `CC=`: "none observed" is printed as an observation rather than a failure.

### 5. Duplicated WILD block

`scripts/run-gates-sam.sh:72-77` and `:82-86` are byte-identical, so the wild check runs twice and
prints twice.

### 6. `titan-mcp-env.sh:42` puts the linker in `RUSTFLAGS`

`export RUSTFLAGS="-C opt-level=1 -Z threads=1 -C linker=clang -C link-arg=-fuse-ld=wild"` repeats
what `.cargo/config.toml:41` already sets via the `linker` key. `.cargo/config.toml:16-18` says in
plain terms that linker selection must stay out of `RUSTFLAGS` because doing otherwise invalidates
every dependency unit. So that script contradicts the documented rule and will force a full rebuild.
Drop `-C linker=clang` there.

### 7. Clippy warnings

`render` has 9 arguments against the default 7 (`lib.rs:124`), and `_ => return,` inside the
`RenderingSetup` arm is `needless_return` (`lib.rs:209`). Neither is fatal because the gate does not
pass `-D warnings`. Fix the second by dropping the `return` and letting the arm's `;` stand; fix the
first by taking the six values as one small struct rather than adding an `#[allow]`, since four of the
six are already two logical triples.

### 8. Unused import

`ui/scene.slint:4` imports `HorizontalBox` and never uses it.

## Verified non-defects

Kitten checked these and I agree with the verdicts, having re-read the same files:

- `Rgba8Unorm` on both the pipeline target (`lib.rs:84`) and the texture (`lib.rs:118`) is internally
  consistent and matches Slint's own swapchain format choice
  (`internal/renderers/femtovg/wgpu.rs:437`). Upstream's sRGB is the outlier, not ours.
- Double buffering is correct and is an improvement on upstream: the swap at `lib.rs:177-179`
  alternates the write target, and the UI pass is submitted on the same queue after our
  `queue.submit` (`lib.rs:175`), so queue order serialises it. No WAR hazard.
  Note for whoever touches it later: the resize path reallocates only `next_texture`, so for one
  frame after a resize the two buffers differ in size. Harmless as written, because `displayed_texture`
  follows through the swap.
- Backend and feature wiring is sound: `Features::IMMEDIATES` plus `max_immediate_size`
  (`lib.rs:188-189`) against a measured `maxPushConstantsSize` of 256, i.e. 8x headroom for 32 bytes.
- The `out` property visibility, `window().show()` resolving to core `Window::show`, the single
  `init_no_event_loop()` call, and both `[4, 3].into()` and `Default::default()` on `IntSize` are all
  correct.

## Still unproven after these fixes

- Whether the gate's `test` stage actually passes: two prior runs were `check`, which type-checks test
  code but never links or runs it.
- Visual output on the compositor. `grim` has no screencopy support here, the GNOME Shell D-Bus
  screenshot method returns `AccessDenied`, and there is no portal. The replacement is the on-GPU
  readback self-check in `docs-sam/gpu-readback-selfcheck-sam.md`.
