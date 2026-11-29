#version 300 es
precision highp float;
// Two colour targets from tri.vert's push block: the colour to the first,
// and its channels in another order to the second.
push Tri {
	vec4 color;
	vec2 offset;
	float size;
} tri;

layout(location = 0) out vec4 color;
layout(location = 1) out vec4 second;

void main() {
	color = tri.color;
	second = vec4(tri.color.a, tri.color.b, tri.color.g, 0.0);
}
