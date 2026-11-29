#version 300 es
precision highp float;
struct Vertex {
	vec3 pos;
	vec2 uv;
};

push Draw {
	mat4 view_proj;
	readonly Vertex* verts;
	vec4 tint;
} draw;

in vec2 v_uv;
out vec4 color;

void main() {
	color = draw.tint * vec4(v_uv, 1.0, 1.0);
}
