#version 300 es
precision highp float;
// A fragment shader reading through a pointer in its push block: a record
// at Odin's offsets (scale at 0, tint at 8, where std140 would put it at 16).
struct Params {
	vec2 scale;
	vec4 tint;
};

push Record {
	readonly Params* params;
} rec;

out vec4 color;

void main() {
	color = vec4(rec.params[0].tint.rg * rec.params[0].scale, rec.params[0].tint.ba);
}
