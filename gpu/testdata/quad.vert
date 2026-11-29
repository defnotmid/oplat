#version 300 es
// A quad drawn with indices 0 1 2, 2 1 3: corner (0, 0), (1, 0), (0, 1),
// (1, 1), scaled by `size`, at `offset` and `depth` in clip space. The vertex
// index includes the draw's base vertex (GPU_LAYOUT.md), and each 4 of it
// moves the quad right by 1.0, so a base vertex of 4 shows.
push Quad {
	vec4 color;
	vec2 offset;
	float size;
	float depth;
} quad;

void main() {
	int corner = gl_VertexID & 3;
	float shift = float(gl_VertexID >> 2);
	vec2 at = vec2(float(corner & 1), float((corner >> 1) & 1));
	gl_Position = vec4(quad.offset + quad.size * at + vec2(shift, 0.0), quad.depth, 1.0);
}
