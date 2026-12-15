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

Steps:
1. create two RGBA8 textures 16x16 (RENDER_ATTACHMENT | COPY_SRC)
2. build one render pipeline from the existing shader with the existing 32-byte
   immediate layout -> proves pipeline layout with immediate_size=32 is accepted
3. pass A: set_immediates(rotation = 0,0,0)      pass B: set_immediates(rotation = 0.9,1.7,2.5)
4. copy each texture to a MAP_READ | COPY_DST buffer, rows padded to
   COPY_BYTES_PER_ROW_ALIGNMENT = 256 (wgpu-types lib.rs:116)
5. slice.map_async(Read, tx.send); device.poll(PollType::Wait{timeout:30s}); rx.recv
6. get_mapped_range (returns a Result in wgpu 30, not a bare view), compare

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
