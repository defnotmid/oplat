#version 300 es
precision highp float;
push Quad {
	vec4 color;
	vec2 offset;
	float size;
	float depth;
} quad;

out vec4 color;

void main() {
	color = quad.color;
}
