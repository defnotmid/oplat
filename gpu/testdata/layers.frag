#version 300 es
precision highp float;
// One layer of a 2D array texture, at an explicit mip level.
struct Vertex {
	vec3 pos;
	vec2 uv;
};

push Layers {
	readonly Vertex* verts;
	texture2DArray tex;
	sampler smp;
	float layer;
	float lod;
} p;

in vec2 v_uv;
out vec4 color;

void main() {
	color = textureLod(p.tex, p.smp, vec3(v_uv, p.layer), p.lod);
}
