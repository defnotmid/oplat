#version 300 es
// Vertices pulled through a pointer in the push block, by gl_VertexID (which
// includes the draw's base vertex), and moved by view_proj, a column-major
// mat4 as Odin's matrix[4,4]f32 is (GPU_LAYOUT.md).
struct Vertex {
	vec3 pos;
	vec2 uv;
};

push Draw {
	mat4 view_proj;
	readonly Vertex* verts;
	vec4 tint;
} draw;

out vec2 v_uv;

void main() {
	v_uv = draw.verts[gl_VertexID].uv;
	gl_Position = draw.view_proj * vec4(draw.verts[gl_VertexID].pos, 1.0);
}
