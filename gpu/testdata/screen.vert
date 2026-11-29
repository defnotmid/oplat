#version 300 es
// One triangle covering the target, (-1, -1), (3, -1) and (-1, 3) in clip
// space, with no push block, for fragment shaders that read only their own.
void main() {
	float x = gl_VertexID == 1 ? 3.0 : -1.0;
	float y = gl_VertexID == 2 ? 3.0 : -1.0;
	gl_Position = vec4(x, y, 0.0, 1.0);
}
