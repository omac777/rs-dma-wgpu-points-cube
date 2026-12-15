# GPU readback self-check (design)

**Status: implemented** as `selfcheck_immediates` in `rust/rs_dma_wgpu_points_cube_lib.rs`, called
from the `RenderingSetup` arm behind `RS_DMA_SELFCHECK`. Not yet executed, which needs a release
binary and a live Wayland session.

## Why not a #[test]
wgpu 30 has no synchronous map: only BufferSlice::map_async (api/buffer.rs:392) and
Buffer::map_async (:579), both callback based, and Instance::request_adapter is async.
A unit test would need an executor. futures-lite 2.7.0 is already in Cargo.lock (via
zbus) but adding it as a dev-dependency changes the test target's fingerprint and risks
the long clang rebuild in flight.

## Chosen design: in-app self-check on the device Slint already made
Gated by env RS_DMA_SELFCHECK=1, run once inside RenderingSetup where
device/queue are handed to us. No adapter request, therefore no async, therefore no
dependency.

Steps (as implemented):
1. create one RGBA8 texture, 16x16, `RENDER_ATTACHMENT | COPY_SRC`, reused by all three passes
2. build one render pipeline from the existing shader with the existing 32-byte immediate layout
   (`PipelineLayoutDescriptor.immediate_size`, wgpu 30.0.2 `src/api/pipeline_layout.rs:44`) -> proves
   the layout with `immediate_size = 32` is accepted by a real device
3. three passes, one immediate field varied at a time: baseline (rotation zero, unit light), rotated
   (rotation 0.9/1.7/2.5, unit light), tinted (rotation zero, light 0.2/0.5/0.9)
4. copy the texture to one `MAP_READ | COPY_DST` buffer, rows padded to
   `COPY_BYTES_PER_ROW_ALIGNMENT` = 256
5. `Buffer::map_async(MapMode::Read, 0..len, cb)`, then `Device::poll(PollType::Wait { .. })`, then
   `Receiver::recv_timeout` so a callback that never fires is a reported failure, not a hang
6. `get_mapped_range` (returns a `Result` in wgpu 30, not a bare view), strip the row padding,
   compare the three buffers

Every wgpu 30 signature used here was checked against the vendored sources rather than assumed from
earlier versions: `set_immediates(offset: u32, data: &[u8])` (`api/render_pass.rs:536`);
`map_async(mode, bounds, callback)` (`api/buffer.rs:392`, a `RangeBounds<BufferAddress>`, unlike the
2-argument `BufferSlice::map_async` at `:579`); `get_mapped_range(bounds) -> Result<BufferView,
MapRangeError>` (`api/buffer.rs:421`, and the view must be dropped before `unmap`);
`RenderPassColorAttachment.depth_slice` (`api/render_pass.rs:625`); `RenderPassDescriptor.multiview_mask`
(`api/render_pass.rs:682`) and `RenderPipelineDescriptor.multiview_mask` (`api/render_pipeline.rs:238`),
both `Option<NonZeroU32>`; `PollType::Wait { submission_index, timeout }` (wgpu-types 30.0.1
`src/lib.rs:182`); `Device::poll(PollType) -> Result<PollStatus, PollError>` (`api/device.rs:95`);
`Device::adapter_info()` (`api/device.rs:120`) with `AdapterInfo { name, vendor, device, device_type,
backend, .. }` (wgpu-types `src/adapter.rs:145`). Two of these are the places a port written against
wgpu 22 or 24 breaks: the `Result` on `get_mapped_range`, and the extra descriptor fields.

Expected, from shader.wgsl: `out.color = p + 0.5` where p is the rotated corner, multiplied in the
fragment stage by `pc.light_color_and_time.xyz`. At rotation 0 and unit light the corners are exactly
+-0.5 so colour components land on 0.0 or 1.0, i.e. each drawn pixel is near 0x00 or 0xFF. Under the
non-zero rotation the products of cos/sin move p off those values, so those two buffers must differ.
The third pass leaves rotation alone and drops the light to (0.2, 0.5, 0.9), which scales every
channel, so it must differ from the baseline as well. Varying one field at a time is what makes the
check sensitive to either half of the immediate range rather than only the one the shader happened to
read first.

Assertions, in order of what they prove:
- device.limits().max_immediate_size >= 32 was accepted at device creation (Slint made
  the device with our required limits, so reaching here already proves it)
- pipeline creation with immediate_size = IMMEDIATE_SIZE succeeds  => layout valid
- draw + readback succeeds                                        => RADV executed it
- baseline vs rotated differ                                      => the rotation half of the
  immediate VALUE reached the shader and moved rasterisation
- baseline vs tinted differ                                       => the light half reached the
  fragment stage too
  These two are the load-bearing ones: a no-op immediate path would render every pass identically.
- non-black pixels exist in the baseline                          => geometry drew at all

## Failure modes to report distinctly
- adapter is llvmpipe  -> print it, still run, but label the result software
- poll returns Timeout -> mapping never completed
- all zero pixels      -> draw produced nothing, readback stride/bytes_per_row bug

## Where the evidence goes
scripts/gpu-runtime-evidence-sam.sh sets the env var, runs the binary, greps stdout for
SELFCHECK PASS/FAIL plus the adapter line. Screen capture is impossible on this
compositor, so this is the real proof of the GPU path.
