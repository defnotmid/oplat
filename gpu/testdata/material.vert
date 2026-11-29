#version 300 es
// oksl's testdata/oplat/pointee_handles.vert, with gpu/'s Vertex: the
// texture and sampler handles sit in a Material behind a pointer, the
// textures as an array.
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

layout(location = 0) out vec2 v_uv;

void main() {
	v_uv = d.verts[gl_VertexID].uv;
	gl_Position = vec4(d.verts[gl_VertexID].pos, 1.0);
}
