#version 300 es
// A triangle whose vertices come through a pointer in a push block that also
// holds a texture and a sampler handle, shared with sprite.frag.
struct Vertex {
	vec3 pos;
	vec2 uv;
};

push Sprite {
	readonly Vertex* verts;
	texture2D tex;
	sampler smp;
} sprite;

out vec2 v_uv;

void main() {
	v_uv = sprite.verts[gl_VertexID].uv;
	gl_Position = vec4(sprite.verts[gl_VertexID].pos, 1.0);
}
