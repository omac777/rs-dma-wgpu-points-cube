// Copyright © SixtyFPS GmbH <info@slint.dev>
// SPDX-License-Identifier: MIT

struct VertexOut {
    @builtin(position) position: vec4<f32>,
    @location(0) color: vec3<f32>,
};

struct PushConstants {
    light_color_and_time: vec4<f32>, // rgb light colour, .w unused (elapsed time, see note below)
    rotation: vec4<f32>, // rot.x, rot.y, rot.z, padding
};

var<immediate> pc: PushConstants;

fn rotateX(p: vec3<f32>, angle: f32) -> vec3<f32> {
    let c = cos(angle);
    let s = sin(angle);
    return vec3<f32>(p.x, c * p.y - s * p.z, s * p.y + c * p.z);
}

fn rotateY(p: vec3<f32>, angle: f32) -> vec3<f32> {
    let c = cos(angle);
    let s = sin(angle);
    return vec3<f32>(c * p.x + s * p.z, p.y, -s * p.x + c * p.z);
}

fn rotateZ(p: vec3<f32>, angle: f32) -> vec3<f32> {
    let c = cos(angle);
    let s = sin(angle);
    return vec3<f32>(c * p.x - s * p.y, s * p.x + c * p.y, p.z);
}

@vertex
fn vs_main(
    @builtin(vertex_index) v_idx: u32,
    @builtin(instance_index) inst: u32
) -> VertexOut {
    var out: VertexOut;

    // Define 8 cube corners in object space
    var corners = array<vec3<f32>, 8>(
        vec3<f32>(-0.5, -0.5, -0.5),
        vec3<f32>( 0.5, -0.5, -0.5),
        vec3<f32>( 0.5,  0.5, -0.5),
        vec3<f32>(-0.5,  0.5, -0.5),
        vec3<f32>(-0.5, -0.5,  0.5),
        vec3<f32>( 0.5, -0.5,  0.5),
        vec3<f32>( 0.5,  0.5,  0.5),
        vec3<f32>(-0.5,  0.5,  0.5)
    );

    // For each instance, we render a small quad made of two triangles (6 vertices)
    var quad_uv = array<vec2<f32>, 6>(
        vec2<f32>(-1.0, -1.0),
        vec2<f32>( 1.0, -1.0),
        vec2<f32>( 1.0,  1.0),
        vec2<f32>(-1.0, -1.0),
        vec2<f32>( 1.0,  1.0),
        vec2<f32>(-1.0,  1.0)
    );

    var p = corners[inst];
    // apply rotations from push constants
    p = rotateX(p, pc.rotation.x);
    p = rotateY(p, pc.rotation.y);
    p = rotateZ(p, pc.rotation.z);

    let offset = quad_uv[v_idx] * 0.05; // size of the quad in object-space units

    // Project to 2D NDC; use x,y and scale
    out.position = vec4<f32>((p.xy + offset) * 0.8, 0.0, 1.0);
    out.color = (p + vec3<f32>(0.5));
    return out;
}

@fragment
fn fs_main(@location(0) color: vec3<f32>) -> @location(0) vec4<f32> {
    // Multiply by the immediate's light colour so both halves of the immediate range affect the
    // output. Without this, selected-red/green/blue and the elapsed timer are written by the Rust
    // side and never read, and the fragment result depends on vertex position alone.
    return vec4<f32>(color * pc.light_color_and_time.xyz, 1.0);
}
