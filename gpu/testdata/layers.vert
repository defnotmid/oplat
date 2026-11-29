#version 300 es
// sprite.vert's triangle, for layers.frag's push block.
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

out vec2 v_uv;

void main() {
	v_uv = p.verts[gl_VertexID].uv;
	gl_Position = vec4(p.verts[gl_VertexID].pos, 1.0);
}
