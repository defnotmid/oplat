#version 300 es
// A triangle in the target's top half, leaning left: (-1, 1), (1, 1) and
// (-1, 0) in clip space, where +Y is up (GPU_LAYOUT.md). The top-left pixel
// is inside and the bottom-left outside; with Y the wrong way round, the
// other way about.
void main() {
	float x = gl_VertexID == 1 ? 1.0 : -1.0;
	float y = gl_VertexID == 2 ? 0.0 : 1.0;
	gl_Position = vec4(x, y, 0.0, 1.0);
}
