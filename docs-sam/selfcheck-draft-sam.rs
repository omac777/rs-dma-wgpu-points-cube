// DRAFT - verified against wgpu 30.0.2 sources:
//   Buffer::map_async<S: RangeBounds<BufferAddress>>(mode, bounds, cb)   api/buffer.rs:392
//   Buffer::get_mapped_range<S>(bounds) -> Result<BufferView, MapRangeError>  api/buffer.rs:421
//   BufferView derefs to [u8] via Deref (api/buffer.rs:973), so indexing works once unwrapped
//   Device::poll(PollType) api/device.rs:95; type PollType = wgt::PollType<SubmissionIndex> api/queue.rs:62
//   PollType::Wait { submission_index: Option<T>, timeout: Option<Duration> }  wgpu-types lib.rs:176
//   MapMode::{Read,Write} api/buffer.rs:908
//   CommandEncoder::copy_texture_to_buffer(TexelCopyTextureInfo, TexelCopyBufferInfo, Extent3d) :146
//   COPY_BYTES_PER_ROW_ALIGNMENT = 256  wgpu-types lib.rs:116
//   TexelCopyBufferInfo { buffer, layout }, TexelCopyTextureInfo { texture, mip_level, aspect, origin }

/// On-GPU proof that the 32-byte immediate range reaches the shader.
///
/// Screen capture is unavailable on this compositor, so a rendered pixel has to be read back
/// from the device instead. Two passes render the same geometry with different `pc.rotation`
/// values. If immediates were accepted by the API but ignored by the driver, the two readbacks
/// would be byte-identical, which is precisely the failure mode this rules out.
///
/// Runs from RenderingSetup on the device Slint already created. That shape is deliberate: wgpu
/// 30 has no synchronous map, only `map_async`, and `Instance::request_adapter` is async, so a
/// `#[test]` would need an executor. On an existing device, `Device::poll` with a timed `Wait`
/// is enough, and no dependency is added.
fn selfcheck_immediates(device: &wgpu::Device, queue: &wgpu::Queue) {
    const SIDE: u32 = 16;

    let shader = device.create_shader_module(wgpu::ShaderModuleDescriptor {
        label: Some("selfcheck"),
        source: wgpu::ShaderSource::Wgsl(std::borrow::Cow::Borrowed(include_str!("shader.wgsl"))),
    });
    // Re-declaring the same 32-byte immediate range also re-validates the layout on the real
    // device, which is the code path the port changed.
    let layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
        label: Some("selfcheck"),
        bind_group_layouts: &[],
        immediate_size: IMMEDIATE_SIZE,
    });
    let pipeline = device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
        label: Some("selfcheck"),
        layout: Some(&layout),
        vertex: wgpu::VertexState {
            module: &shader,
            entry_point: Some("vs_main"),
            buffers: &[],
            compilation_options: Default::default(),
        },
        fragment: Some(wgpu::FragmentState {
            module: &shader,
            entry_point: Some("fs_main"),
            compilation_options: Default::default(),
            targets: &[Some(wgpu::TextureFormat::Rgba8Unorm.into())],
        }),
        primitive: wgpu::PrimitiveState {
            topology: wgpu::PrimitiveTopology::TriangleList,
            ..Default::default()
        },
        depth_stencil: None,
        multisample: wgpu::MultisampleState::default(),
        multiview_mask: None,
        cache: None,
    });

    let texture = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("selfcheck"),
        size: wgpu::Extent3d { width: SIDE, height: SIDE, depth_or_array_layers: 1 },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::Rgba8Unorm,
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
        view_formats: &[],
    });
    let view = texture.create_view(&wgpu::TextureViewDescriptor::default());

    // A 32bpp copy must pad each row to COPY_BYTES_PER_ROW_ALIGNMENT.
    let bytes_per_row = (SIDE * 4).next_multiple_of(wgpu::COPY_BYTES_PER_ROW_ALIGNMENT);
    let readback_len = (bytes_per_row * SIDE) as usize;
    let readback = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("selfcheck-readback"),
        size: readback_len as u64,
        usage: wgpu::BufferUsages::MAP_READ | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });

    // rotation.x/y/z in radians, matching the shader's PushConstants layout.
    let read_one = |rotation: [f32; 3]| -> Vec<u8> {
        let mut encoder = device.create_command_encoder(&wgpu::CommandEncoderDescriptor {
            label: Some("selfcheck"),
        });
        {
            let mut rpass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some("selfcheck"),
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: &view,
                    resolve_target: None,
                    ops: wgpu::Operations {
                        load: wgpu::LoadOp::Clear(wgpu::Color::BLACK),
                        store: wgpu::StoreOp::Store,
                    },
                    depth_slice: None,
                })],
                depth_stencil_attachment: None,
                timestamp_writes: None,
                occlusion_query_set: None,
                multiview_mask: None,
            });
            rpass.set_pipeline(&pipeline);
            rpass.set_immediates(
                0,
                bytemuck::bytes_of(&PushConstants {
                    light_color_and_time: [1.0, 1.0, 1.0, 0.0],
                    rotation: [rotation[0], rotation[1], rotation[2], 0.0],
                }),
            );
            rpass.draw(0..6, 0..8);
        }
        encoder.copy_texture_to_buffer(
            wgpu::TexelCopyTextureInfo {
                texture: &texture,
                mip_level: 0,
                aspect: wgpu::TextureAspect::All,
                origin: wgpu::Origin3d::ZERO,
            },
            wgpu::TexelCopyBufferInfo {
                buffer: &readback,
                layout: wgpu::TexelCopyBufferLayout {
                    offset: 0,
                    bytes_per_row: Some(bytes_per_row),
                    rows_per_image: Some(SIDE),
                },
            },
            wgpu::Extent3d { width: SIDE, height: SIDE, depth_or_array_layers: 1 },
        );
        queue.submit(Some(encoder.finish()));

        let (tx, rx) = std::sync::mpsc::channel();
        readback.map_async(wgpu::MapMode::Read, 0..readback_len as u64, move |result| {
            let _ = tx.send(result);
        });
        match device.poll(wgpu::PollType::Wait {
            submission_index: None,
            timeout: Some(std::time::Duration::from_secs(30)),
        }) {
            Ok(_) => {}
            Err(e) => {
                eprintln!("SELFCHECK FAIL: device poll error: {e:?}");
                return Vec::new();
            }
        }
        match rx.recv_timeout(std::time::Duration::from_secs(5)) {
            Ok(Ok(())) => {}
            Ok(Err(e)) => {
                eprintln!("SELFCHECK FAIL: map callback error: {e:?}");
                return Vec::new();
            }
            Err(_) => {
                eprintln!("SELFCHECK FAIL: map callback never fired");
                return Vec::new();
            }
        }

        let mut pixels = Vec::with_capacity((SIDE * SIDE * 4) as usize);
        {
            // wgpu 30 made this return a Result; older versions handed back the view directly.
            let mapped = readback
                .get_mapped_range(0..readback_len as u64)
                .expect("SELFCHECK FAIL: mapped range unavailable after successful map");
            for row in 0..SIDE {
                let start = (row * bytes_per_row) as usize;
                pixels.extend_from_slice(&mapped[start..start + (SIDE * 4) as usize]);
            }
        }
        readback.unmap();
        pixels
    };

    let identity = read_one([0.0, 0.0, 0.0]);
    let rotated = read_one([0.9, 1.7, 2.5]);

    if identity.is_empty() || rotated.is_empty() {
        eprintln!("SELFCHECK FAIL: readback produced no data");
        return;
    }
    let lit = identity.iter().any(|&b| b != 0);
    let differing = identity
        .iter()
        .zip(rotated.iter())
        .filter(|(a, b)| a != b)
        .count();
    let adapter = device.adapter_info();
    if lit && differing > 0 {
        eprintln!(
            "SELFCHECK PASS: immediate rotation changed {} bytes on {} (backend {:?})",
            differing, adapter.name, adapter.backend
        );
    } else {
        eprintln!(
            "SELFCHECK FAIL: drew_anything={lit} differing_bytes={differing} on {} (backend {:?}); \
             identical output means the immediate range never reached the shader",
            adapter.name, adapter.backend
        );
    }
}
