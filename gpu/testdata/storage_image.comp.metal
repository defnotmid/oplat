#include <metal_stdlib>
using namespace metal;

// GLSL semantics: x - y * floor(x / y) (Metal's fmod truncates).
template<typename T, typename U> __attribute__((always_inline)) inline T oksl_mod(T x, U y) { return x - y * floor(x / y); }

template<int C, int R> __attribute__((always_inline)) inline matrix<float, C, R> oksl_comp_mult(matrix<float, C, R> a, matrix<float, C, R> b) {
	matrix<float, C, R> m;
	for (int i = 0; i < C; i++) m[i] = a[i] * b[i];
	return m;
}
template<int C, int R> __attribute__((always_inline)) inline matrix<float, C, R> oksl_comp_div(matrix<float, C, R> a, matrix<float, C, R> b) {
	matrix<float, C, R> m;
	for (int i = 0; i < C; i++) m[i] = a[i] / b[i];
	return m;
}
template<int C, int R> __attribute__((always_inline)) inline matrix<float, C, R> oksl_add_s(matrix<float, C, R> a, float s) {
	matrix<float, C, R> m;
	for (int i = 0; i < C; i++) m[i] = a[i] + s;
	return m;
}
template<int C, int R> __attribute__((always_inline)) inline matrix<float, C, R> oksl_sub_s(matrix<float, C, R> a, float s) {
	matrix<float, C, R> m;
	for (int i = 0; i < C; i++) m[i] = a[i] - s;
	return m;
}
template<int C, int R> __attribute__((always_inline)) inline matrix<float, C, R> oksl_s_sub(float s, matrix<float, C, R> a) {
	matrix<float, C, R> m;
	for (int i = 0; i < C; i++) m[i] = s - a[i];
	return m;
}
template<int C, int R> __attribute__((always_inline)) inline matrix<float, C, R> oksl_div_s(matrix<float, C, R> a, float s) {
	matrix<float, C, R> m;
	for (int i = 0; i < C; i++) m[i] = a[i] / s;
	return m;
}
template<int C, int R> __attribute__((always_inline)) inline matrix<float, C, R> oksl_s_div(float s, matrix<float, C, R> a) {
	matrix<float, C, R> m;
	for (int i = 0; i < C; i++) m[i] = s / a[i];
	return m;
}
template<int C, int R> __attribute__((always_inline)) inline bool oksl_meq(matrix<float, C, R> a, matrix<float, C, R> b) {
	for (int i = 0; i < C; i++) if (any(a[i] != b[i])) return false;
	return true;
}
template<int C, int R> __attribute__((always_inline)) inline matrix<float, C, R> oksl_outer(vec<float, R> c, vec<float, C> r) {
	matrix<float, C, R> m;
	for (int i = 0; i < C; i++) m[i] = c * r[i];
	return m;
}
template<int C, int R> __attribute__((always_inline)) inline matrix<float, C, R> oksl_diag(float s) {
	matrix<float, C, R> m;
	for (int i = 0; i < C; i++) for (int j = 0; j < R; j++) m[i][j] = i == j ? s : 0.0f;
	return m;
}
template<int C, int R, int C2, int R2> __attribute__((always_inline)) inline matrix<float, C, R> oksl_resize(matrix<float, C2, R2> a) {
	matrix<float, C, R> m;
	for (int i = 0; i < C; i++) for (int j = 0; j < R; j++) m[i][j] = (i < C2 && j < R2) ? a[i][j] : (i == j ? 1.0f : 0.0f);
	return m;
}
__attribute__((always_inline)) inline float2x2 oksl_inverse(float2x2 m) {
	float d = 1.0f / determinant(m);
	return float2x2(float2(m[1][1], -m[0][1]) * d, float2(-m[1][0], m[0][0]) * d);
}
__attribute__((always_inline)) inline float3x3 oksl_inverse(float3x3 m) {
	float3 a = m[0], b = m[1], c = m[2];
	float3 r0 = cross(b, c), r1 = cross(c, a), r2 = cross(a, b);
	float d = 1.0f / dot(a, r0);
	return transpose(float3x3(r0, r1, r2)) * d;
}
__attribute__((always_inline)) inline float4x4 oksl_inverse(float4x4 m) {
	float4x4 r;
	float d = 0.0f;
	for (int c = 0; c < 4; c++) for (int k = 0; k < 4; k++) {
		float s[9]; int n = 0;
		for (int cc = 0; cc < 4; cc++) { if (cc == k) continue; for (int rr = 0; rr < 4; rr++) { if (rr == c) continue; s[n++] = m[cc][rr]; } }
		float det3 = s[0] * (s[4] * s[8] - s[7] * s[5]) - s[3] * (s[1] * s[8] - s[7] * s[2]) + s[6] * (s[1] * s[5] - s[4] * s[2]);
		r[c][k] = ((c + k) % 2 == 0 ? 1.0f : -1.0f) * det3;
	}
	for (int i = 0; i < 4; i++) d += m[0][i] * r[i][0];
	return r * (1.0f / d);
}


struct Tex2D       { texture2d<float> t; };
struct Tex2DArray  { texture2d_array<float> t; };
struct ITex2D      { texture2d<int> t; };
struct UTex2D      { texture2d<uint> t; };
struct Img2DW      { texture2d<float, access::write> t; };
struct Img2DRW     { texture2d<float, access::read_write> t; };
struct Img2DArrayW { texture2d_array<float, access::write> t; };
struct Img2DArrayRW{ texture2d_array<float, access::read_write> t; };
struct UImg2DRW    { texture2d<uint, access::read_write> t; };
struct IImg2DRW    { texture2d<int, access::read_write> t; };
struct Smp         { sampler s; };

struct Tables {
	constant Tex2D        *tex2d;
	constant Tex2DArray   *tex2d_array;
	constant ITex2D       *itex2d;
	constant UTex2D       *utex2d;
	constant Img2DW       *img2d_w;
	constant Img2DRW      *img2d_rw;
	constant Img2DArrayW  *img2d_array_w;
	constant Img2DArrayRW *img2d_array_rw;
	constant UImg2DRW     *uimg2d_rw;
	constant IImg2DRW     *iimg2d_rw;
};
static_assert(sizeof(Tables) == 80, "");
static_assert(__builtin_offsetof(Tables, tex2d) == 0, "");
static_assert(__builtin_offsetof(Tables, tex2d_array) == 8, "");
static_assert(__builtin_offsetof(Tables, itex2d) == 16, "");
static_assert(__builtin_offsetof(Tables, utex2d) == 24, "");
static_assert(__builtin_offsetof(Tables, img2d_w) == 32, "");
static_assert(__builtin_offsetof(Tables, img2d_rw) == 40, "");
static_assert(__builtin_offsetof(Tables, img2d_array_w) == 48, "");
static_assert(__builtin_offsetof(Tables, img2d_array_rw) == 56, "");
static_assert(__builtin_offsetof(Tables, uimg2d_rw) == 64, "");
static_assert(__builtin_offsetof(Tables, iimg2d_rw) == 72, "");

struct ok_StorageImageFill {
	uint ok_dst;
	packed_uint2 ok_size;
	packed_float4 ok_tint;
};
static_assert(sizeof(ok_StorageImageFill) == 28, "");
static_assert(alignof(ok_StorageImageFill) == 4, "");
static_assert(__builtin_offsetof(ok_StorageImageFill, ok_dst) == 0, "");
static_assert(__builtin_offsetof(ok_StorageImageFill, ok_size) == 4, "");
static_assert(__builtin_offsetof(ok_StorageImageFill, ok_tint) == 12, "");

template<typename T> __attribute__((always_inline)) inline void oksl_fence(texture2d<T, access::read_write> t) { t.fence(); }
template<typename T> __attribute__((always_inline)) inline void oksl_fence(texture2d<T, access::write> t) {}

struct Oksl_Globals {
	uint3 in_gl_GlobalInvocationID;
	int _unused;
};

__attribute__((always_inline)) inline void ok_main(constant ok_StorageImageFill& u, thread Oksl_Globals& g, constant Tables& tables) {
	int2 _t0 = {};
	float4 _t1 = {};
	uint2 ok_q = g.in_gl_GlobalInvocationID.xy;
	if (((ok_q.x >= uint2(u.ok_size).x) || (ok_q.y >= uint2(u.ok_size).y)))
	{
		return;
	}
	float2 ok_uv = ((float2(ok_q) + float2(0.5f)) / float2(uint2(u.ok_size)));
	float4 ok_col = clamp(float4((ok_uv.x * float4(u.ok_tint).x), (ok_uv.y * float4(u.ok_tint).y), float4(u.ok_tint).z, float4(u.ok_tint).w), float4(0.0f), float4(1.0f));
	((_t0 = int2(ok_q)), (_t1 = ok_col), (oksl_fence(tables.img2d_w[(u.ok_dst) & 0xFFFFu].t), tables.img2d_w[(u.ok_dst) & 0xFFFFu].t.write(_t1, uint2(_t0)), oksl_fence(tables.img2d_w[(u.ok_dst) & 0xFFFFu].t)));
}

kernel void oksl_main(uint3 oksl_global_id [[thread_position_in_grid]], constant ok_StorageImageFill& u [[buffer(0)]], constant Tables& tables [[buffer(1)]]) {
	Oksl_Globals g = {};
	g.in_gl_GlobalInvocationID = oksl_global_id;
	ok_main(u, g, tables);
}
