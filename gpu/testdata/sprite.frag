#version 300 es
precision highp float;
// Samples the push block's texture with its sampler: both handles index the
// shaders' tables (GPU_LAYOUT.md).
struct Vertex {
	vec3 pos;
	vec2 uv;
};

push Sprite {
	readonly Vertex* verts;
	texture2D tex;
	sampler smp;
} sprite;

in vec2 v_uv;
out vec4 color;

void main() {
	color = texture(sprite.tex, sprite.smp, v_uv);
}
