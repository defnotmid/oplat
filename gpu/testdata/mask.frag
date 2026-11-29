#version 300 es
precision highp float;
// The push block's colour, to only the samples its mask names: o3d writes
// gl_SampleMask in its multisampled passes.
push Mask {
	vec4 color;
	uint mask;
} m;

out vec4 color;

void main() {
	color = m.color;
	gl_SampleMask[0] = int(m.mask);
}
