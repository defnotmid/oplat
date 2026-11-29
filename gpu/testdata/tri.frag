#version 300 es
precision highp float;
push Tri {
	vec4 color;
	vec2 offset;
	float size;
} tri;

out vec4 color;

void main() {
	color = tri.color;
}
