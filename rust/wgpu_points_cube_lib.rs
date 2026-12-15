// Ported from the Slint `wgpu_texture` example (Slint v1.19.1), adapted to draw the cube as
// 8 instanced point-quads instead of a single textured quad. The Slint underlay renders the UI;
// this renderer draws into a wgpu texture that the UI displays through the `texture` property.

#[cfg(target_arch = "wasm32")]
use wasm_bindgen::prelude::*;

slint::include_modules!();

use slint::wgpu_30::{WGPUConfiguration, WGPUSettings, wgpu};

struct DemoRenderer {
    device: wgpu::Device,
    queue: wgpu::Queue,
    pipeline: wgpu::RenderPipeline,
    displayed_texture: wgpu::Texture,
    next_texture: wgpu::Texture,
    start_time: std::time::Instant,
}

#[repr(C)]
#[derive(Clone, Copy, bytemuck::Pod, bytemuck::Zeroable)]
struct PushConstants {
    light_color_and_time: [f32; 4],
    // rotation.x/y/z in radians, last element unused (padding)
    rotation: [f32; 4],
}

/// Byte size of the immediate range, declared once so the pipeline layout and the device
/// limit cannot drift apart. Immediates replaced push constants in wgpu 30.
const IMMEDIATE_SIZE: u32 = size_of::<PushConstants>() as u32;

impl DemoRenderer {
    fn new(device: &wgpu::Device, queue: &wgpu::Queue) -> Self {
        // Runtime proof of which GPU Slint's backend actually selected and whether the immediate
        // range was honoured. Slint owns adapter selection, so this is the only place the app can
        // see it. It matters because this board also exposes llvmpipe: a green screenshot taken on
        // the software rasteriser would not prove anything about RADV. Note that
        // device.limits().max_immediate_size always echoes the requested value (wgpu-core sets
        // device.limits = required_limits at device_creation, resource.rs:553), so it can never
        // reveal a shortfall. The adapter, not the device, is the source of the real budget.
        let info = device.adapter_info();
        eprintln!(
            "wgpu adapter: {} vendor=0x{:x} device=0x{:x} type={:?} driver={} {} backend={:?} ({} requested immediate bytes)",
            info.name,
            info.vendor,
            info.device,
            info.device_type,
            info.driver,
            info.driver_info,
            info.backend,
            IMMEDIATE_SIZE,
        );

        let shader = device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: None,
            source: wgpu::ShaderSource::Wgsl(std::borrow::Cow::Borrowed(include_str!(
                "shader.wgsl"
            ))),
        });

        let pipeline_layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: None,
            bind_group_layouts: &[],
            // Two vec4s (light + rotation). wgpu replaced push constants with
            // immediates, which are declared by size rather than by stage range:
            // an immediate is readable from every stage in the pipeline.
            immediate_size: IMMEDIATE_SIZE,
        });

        let pipeline = device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
            label: None,
            layout: Some(&pipeline_layout),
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

        // `device` is already a &wgpu::Device here, so it is passed through without taking a
        // reference of it.
        let displayed_texture = Self::create_texture(device, 320, 200);
        let next_texture = Self::create_texture(device, 320, 200);

        Self {
            device: device.clone(),
            queue: queue.clone(),
            pipeline,
            displayed_texture,
            next_texture,
            start_time: std::time::Instant::now(),
        }
    }

    fn create_texture(device: &wgpu::Device, width: u32, height: u32) -> wgpu::Texture {
        device.create_texture(&wgpu::TextureDescriptor {
            label: None,
            size: wgpu::Extent3d { width, height, depth_or_array_layers: 1 },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Rgba8Unorm,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::TEXTURE_BINDING,
            view_formats: &[],
        })
    }

    fn render(
        &mut self,
        light_red: f32,
        light_green: f32,
        light_blue: f32,
        rot_x: f32,
        rot_y: f32,
        rot_z: f32,
        width: u32,
        height: u32,
    ) -> wgpu::Texture {
        if self.next_texture.size().width != width || self.next_texture.size().height != height {
            let mut new_texture = Self::create_texture(&self.device, width, height);
            std::mem::swap(&mut self.next_texture, &mut new_texture);
        }

        let elapsed: f32 = self.start_time.elapsed().as_millis() as f32 / 500.;
        let immediates = PushConstants {
            light_color_and_time: [light_red, light_green, light_blue, elapsed],
            rotation: [rot_x, rot_y, rot_z, 0.0],
        };

        let mut encoder =
            self.device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: None });
        {
            let mut rpass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: None,
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: &self.next_texture.create_view(&wgpu::TextureViewDescriptor::default()),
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
            rpass.set_pipeline(&self.pipeline);
            // Immediates replace push constants; the first argument is the byte offset
            // in the immediate range, not a stage mask. Both the offset and the length must be
            // multiples of IMMEDIATE_DATA_ALIGNMENT, which is 4 in wgpu 30.
            rpass.set_immediates(0, bytemuck::bytes_of(&immediates));
            // Draw each cube corner as a small point-sprite quad: 6 vertices (two triangles)
            // for 8 instances.
            rpass.draw(0..6, 0..8);
        }

        self.queue.submit(Some(encoder.finish()));

        let result_texture = self.next_texture.clone();

        std::mem::swap(&mut self.next_texture, &mut self.displayed_texture);

        result_texture
    }
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen(start))]
pub fn main() -> Result<(), slint::PlatformError> {
    let mut wgpu_settings = WGPUSettings::default();
    wgpu_settings.device_required_features = wgpu::Features::IMMEDIATES;
    wgpu_settings.device_required_limits.max_immediate_size = IMMEDIATE_SIZE;

    slint::BackendSelector::new()
        .require_wgpu_30(WGPUConfiguration::Automatic(wgpu_settings))
        .select()
        .expect("Unable to create Slint backend with WGPU based renderer");

    let app = App::new().unwrap();

    let mut underlay = None;

    let app_weak = app.as_weak();

    app.window()
        .set_rendering_notifier(move |state, graphics_api| match state {
            slint::RenderingState::RenderingSetup => {
                match graphics_api {
                    slint::GraphicsAPI::WGPU30 { device, queue, .. } => {
                        underlay = Some(DemoRenderer::new(device, queue));
                    }
                    _ => return,
                };
            }
            slint::RenderingState::BeforeRendering => {
                if let (Some(underlay), Some(app)) = (underlay.as_mut(), app_weak.upgrade()) {
                    let texture = underlay.render(
                        app.get_selected_red(),
                        app.get_selected_green(),
                        app.get_selected_blue(),
                        app.get_selected_rotation_x(),
                        app.get_selected_rotation_y(),
                        app.get_selected_rotation_z(),
                        app.get_requested_texture_width() as u32,
                        app.get_requested_texture_height() as u32,
                    );
                    app.set_texture(slint::Image::try_from(texture).unwrap());
                    app.window().request_redraw();
                }
            }
            slint::RenderingState::AfterRendering => {}
            slint::RenderingState::RenderingTeardown => {
                drop(underlay.take());
            }
            _ => {}
        })
        .expect("Unable to set rendering notifier");

    app.run()
}

#[cfg(all(test, not(target_arch = "wasm32")))]
mod tests {
    use super::*;

    // The rendering notifier is the only place the UI and the wgpu renderer meet, and it reads
    // six properties by name. Renaming one in scene.slint is a silent runtime failure: Slint
    // generates a getter per property, so the borrow checker only catches drift at compile time
    // if something actually references those getters. These tests close that hole without
    // needing a GPU.

    #[test]
    fn immediate_range_matches_shader_struct() {
        // The WGSL `var<immediate> pc: PushConstants` block and the Rust struct must agree.
        // wgpu's max_immediate_size defaults to 0 (wgpu-types-30.0.2/src/limits.rs:457) and
        // requesting a non-zero immediate range requires Features::IMMEDIATES
        // (wgpu-core-30.0.2/src/device/resource.rs:3866), so the value has to be requested
        // explicitly. It must also be a multiple of IMMEDIATE_DATA_ALIGNMENT.
        assert_eq!(IMMEDIATE_SIZE, 32);
        assert_eq!(IMMEDIATE_SIZE as usize, size_of::<PushConstants>());
        // The alignment is 4, not 16: wgpu-types-30.0.2/src/lib.rs:149 defines
        // `pub const IMMEDIATE_DATA_ALIGNMENT: u32 = 4` and resource.rs:3875 rejects any
        // immediate_size that is not a multiple of it. set_immediates() applies the same rule to
        // both the offset and the length (wgpu-30.0.2/src/api/render_pass.rs:530-536). 32 is also
        // a multiple of 16, so a stricter test here would pass by coincidence and mislead the
        // reader about the actual contract.
        assert_eq!(
            IMMEDIATE_SIZE % wgpu::IMMEDIATE_DATA_ALIGNMENT,
            0,
            "immediate range must be a multiple of IMMEDIATE_DATA_ALIGNMENT"
        );
        // PushConstants is two vec4s, which is also the WGSL struct's size. If a field is added
        // and IMMEDIATE_SIZE grows past the adapter's max_immediate_size, device creation fails
        // outright with RequestDeviceError::LimitsExceeded (wgpu-core instance.rs:940), not silently.
        // Measured budget on this board: RADV TONGA reports maxPushConstantsSize = 256, which the
        // Vulkan backend maps straight onto max_immediate_size
        // (wgpu-hal-30.0.2/src/vulkan/adapter.rs:1746), so 32 has 8x headroom.
        assert_eq!(align_of::<PushConstants>(), 4);
        assert_eq!(
            size_of::<PushConstants>(),
            2 * size_of::<[f32; 4]>(),
            "PushConstants is two vec4s, matching the WGSL struct"
        );
    }

    #[test]
    fn shader_declares_immediate_not_push_constant() {
        let src = include_str!("shader.wgsl");
        assert!(
            src.contains("var<immediate>"),
            "shader must use the wgpu 30 immediate address space, not push_constant"
        );
        assert!(
            !src.contains("var<push_constant>"),
            "leftover push_constant would fail naga validation against wgpu 30"
        );
        for entry in ["vs_main", "fs_main"] {
            assert!(src.contains(&format!("fn {entry}")), "pipeline requests entry point {entry}");
        }
    }

    // One test function per process for anything that needs the testing backend, because
    // set_platform() claims a thread-local OnceCell and returns AlreadySet on the second call,
    // which init_no_event_loop() turns into a panic. With the default harness each test gets its
    // own thread so repeat calls look harmless, but the convention on this board is
    // `--test-threads=1`, which puts them all on one thread and would panic. Keeping it to a
    // single function removes that dependency on how the harness schedules things.
    #[test]
    fn headless_backend_ui_contract() {
        i_slint_backend_testing::init_no_event_loop();
        let app = App::new().unwrap();

        // selected-red/green/blue lost their sliders in this variant and are fixed literals.
        // The renderer reads all three by name every frame, so these getters are part of the
        // port's contract: rename one in scene.slint and this fails instead of rendering wrong.
        assert_eq!(app.get_selected_red(), 0.2);
        assert_eq!(app.get_selected_green(), 0.5);
        assert_eq!(app.get_selected_blue(), 0.9);

        // The rotation properties are two-way aliases to the sliders and start at zero. They are
        // declared `out`, so Slint generates a getter but no public setter (see ui/scene.slint);
        // reading them here is the whole of what the Rust side is allowed to do, which is exactly
        // what the rendering notifier does.
        assert_eq!(app.get_selected_rotation_x(), 0.0);
        assert_eq!(app.get_selected_rotation_y(), 0.0);
        assert_eq!(app.get_selected_rotation_z(), 0.0);

        // `in property <image> texture <=> image.source` is the renderer's output channel. A
        // plain CPU image exercises the same generated setter the wgpu texture takes, without
        // needing a device. It starts empty because nothing has been bound yet.
        //
        // Image::size() returns i_slint_core's IntSize, which is `euclid::default::Size2D<u32>`
        // (internal/core/graphics.rs:29). The `slint` crate does not re-export that name, so it
        // cannot be written out here; Slint's own tests compare against an inferred array
        // conversion instead (internal/core/graphics/image.rs:1545, `[320, 200].into()`).
        assert_eq!(app.get_texture().size(), Default::default());
        let buffer = slint::SharedPixelBuffer::<slint::Rgb8Pixel>::new(4, 3);
        let image = slint::Image::from_rgb8(buffer);
        app.set_texture(image.clone());
        let read_back = app.get_texture();
        assert_eq!(read_back.size(), [4, 3].into());
        assert_eq!(read_back, image);

        // requested-texture-width/height are computed as `image.width / 1phx`, and the renderer
        // uses them as the off-screen texture size. If that expression or the Image element's
        // binding breaks, the cube is drawn into a zero-sized target and nothing fails loudly.
        // Showing the window resolves layout, so this checks the real chain rather than a guess
        // at what 640px divided by the testing backend's pixel ratio happens to be. The assert is
        // deliberately loose: it proves the expression produced pixels, not the exact number.
        app.window().show().unwrap();
        let w = app.get_requested_texture_width();
        let h = app.get_requested_texture_height();
        app.window().hide().unwrap();
        assert!(w > 0 && h > 0, "texture size request collapsed to {w}x{h}");
    }
}
