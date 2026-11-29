#version 300 es
// A right triangle with its corner at `offset` and legs `size` long along +X
// and +Y, in clip space (+Y up). Both stages declare the same push block.
push Tri {
	vec4 color;
	vec2 offset;
	float size;
} tri;

void main() {
	vec2 corner = vec2(gl_VertexID == 1 ? 1.0 : 0.0, gl_VertexID == 2 ? 1.0 : 0.0);
	gl_Position = vec4(tri.offset + tri.size * corner, 0.0, 1.0);
}
