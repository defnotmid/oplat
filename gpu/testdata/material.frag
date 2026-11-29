#version 300 es
precision highp float;
// Samples the Material's second texture with its sampler, the handles (an
// array of two, then one) read through the push block's pointer at constant
// indices (GPU_LAYOUT.md).
struct Vertex {
	vec3 pos;
	vec2 uv;
};

struct Material {
	texture2D albedo[2];
	sampler smp;
	vec4 tint;
};

push Material_Draw {
	readonly Material* mat;
	readonly Vertex* verts;
} d;

layout(location = 0) in vec2 v_uv;
layout(location = 0) out vec4 color;

void main() {
	color = texture(d.mat[0].albedo[1], d.mat[0].smp, v_uv) * d.mat[0].tint;
}
