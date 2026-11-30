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

struct ok_Nv12Push {
	uint ok_source;
	char _pad0[4];
	device uint* ok_destination;
	packed_int4 ok_ky;
	packed_int4 ok_ku;
	packed_int4 ok_kv;
	packed_uint4 ok_size;
};
static_assert(sizeof(ok_Nv12Push) == 80, "");
static_assert(alignof(ok_Nv12Push) == 8, "");
static_assert(__builtin_offsetof(ok_Nv12Push, ok_source) == 0, "");
static_assert(__builtin_offsetof(ok_Nv12Push, ok_destination) == 8, "");
static_assert(__builtin_offsetof(ok_Nv12Push, ok_ky) == 16, "");
static_assert(__builtin_offsetof(ok_Nv12Push, ok_ku) == 32, "");
static_assert(__builtin_offsetof(ok_Nv12Push, ok_kv) == 48, "");
static_assert(__builtin_offsetof(ok_Nv12Push, ok_size) == 64, "");

__attribute__((always_inline)) inline float4 oksl_fetch(texture2d<float> t, int2 p, uint l) {
	if (l >= t.get_num_mip_levels()) return float4(0.0f);
	uint2 q = uint2(p);
	return q.x < t.get_width(l) && q.y < t.get_height(l) ? t.read(q, l) : float4(0.0f);
}

struct Oksl_Globals {
	uint3 in_gl_GlobalInvocationID;
	int _unused;
};

__attribute__((always_inline)) inline int3 ok_texel(int ok_x, int ok_y, constant ok_Nv12Push& u, thread Oksl_Globals& g, constant Tables& tables) {
	float4 ok_c = oksl_fetch(tables.tex2d[(u.ok_source) & 0xFFFFu].t, int2(min(ok_x, (int(uint4(u.ok_size).x) - 1)), min(ok_y, (int(uint4(u.ok_size).y) - 1))), uint(0));
	return int3(round((ok_c.xyz * 255.0f)));
}

__attribute__((always_inline)) inline uint ok_luma(int3 ok_c, constant ok_Nv12Push& u, thread Oksl_Globals& g, constant Tables& tables) {
	return uint(clamp((((((int4(u.ok_ky).x * ok_c.x) + (int4(u.ok_ky).y * ok_c.y)) + (int4(u.ok_ky).z * ok_c.z)) + int4(u.ok_ky).w) >> 16), 0, 255));
}

__attribute__((always_inline)) inline void ok_main(constant ok_Nv12Push& u, thread Oksl_Globals& g, constant Tables& tables) {
	uint _t0 = {};
	uint _t1 = {};
	long _t2 = {};
	uint _t3 = {};
	long _t4 = {};
	uint _t5 = {};
	long _t6 = {};
	uint _t7 = {};
	uint _t8 = {};
	uint _t9 = {};
	long _t10 = {};
	uint _t11 = {};
	uint3 ok_id = g.in_gl_GlobalInvocationID;
	uint ok_y_stride = uint4(u.ok_size).z;
	if ((((ok_id.x * 8u) >= ok_y_stride) || ((ok_id.y * 2u) >= uint4(u.ok_size).y)))
	{
		return;
	}
	int ok_x0 = int((ok_id.x * 8u));
	int ok_y0 = int((ok_id.y * 2u));
	array<uint, 4> ok_y_words = array<uint, 4>{0u, 0u, 0u, 0u};
	array<uint, 2> ok_uv_words = array<uint, 2>{0u, 0u};
	{
		int ok_i = 0;
		for (; (ok_i < 4); (++ok_i))
		{
			int ok_x = (ok_x0 + (ok_i * 2));
			int3 ok_a = ok_texel(ok_x, ok_y0, u, g, tables);
			int3 ok_b = ok_texel((ok_x + 1), ok_y0, u, g, tables);
			int3 ok_c = ok_texel(ok_x, (ok_y0 + 1), u, g, tables);
			int3 ok_d = ok_texel((ok_x + 1), (ok_y0 + 1), u, g, tables);
			int ok_w = (ok_i / 2);
			uint ok_shift = (uint((ok_i % 2)) * 16u);
			(ok_y_words[ok_w] |= ((ok_luma(ok_a, u, g, tables) | (ok_luma(ok_b, u, g, tables) << 8u)) << ok_shift));
			(ok_y_words[(ok_w + 2)] |= ((ok_luma(ok_c, u, g, tables) | (ok_luma(ok_d, u, g, tables) << 8u)) << ok_shift));
			int3 ok_s = (((ok_a + ok_b) + ok_c) + ok_d);
			uint ok_u = uint(clamp((((((int4(u.ok_ku).x * ok_s.x) + (int4(u.ok_ku).y * ok_s.y)) + (int4(u.ok_ku).z * ok_s.z)) + int4(u.ok_ku).w) >> 18), 0, int4(u.ok_kv).w));
			uint ok_v = uint(clamp((((((int4(u.ok_kv).x * ok_s.x) + (int4(u.ok_kv).y * ok_s.y)) + (int4(u.ok_kv).z * ok_s.z)) + int4(u.ok_ku).w) >> 18), 0, int4(u.ok_kv).w));
			(ok_uv_words[ok_w] |= ((ok_u | (ok_v << 8u)) << ok_shift));
		}
	}
	uint ok_stride_words = (ok_y_stride >> 2u);
	uint ok_row0 = (((uint(ok_y0) * ok_y_stride) + (ok_id.x * 8u)) >> 2u);
	((_t0 = uint(ok_row0)), (_t1 = ok_y_words[0]), (u.ok_destination[_t0] = _t1), _t1);
	((_t2 = (long(int(ok_row0)) + 1l)), (_t3 = ok_y_words[1]), (u.ok_destination[_t2] = _t3), _t3);
	((_t4 = (long(int(ok_row0)) + long(int(ok_stride_words)))), (_t5 = ok_y_words[2]), (u.ok_destination[_t4] = _t5), _t5);
	((_t6 = (long(int(ok_row0)) + long(int(ok_stride_words)) + 1l)), (_t7 = ok_y_words[3]), (u.ok_destination[_t6] = _t7), _t7);
	uint ok_chroma = (((uint4(u.ok_size).w + (ok_id.y * ok_y_stride)) + (ok_id.x * 8u)) >> 2u);
	((_t8 = uint(ok_chroma)), (_t9 = ok_uv_words[0]), (u.ok_destination[_t8] = _t9), _t9);
	((_t10 = (long(int(ok_chroma)) + 1l)), (_t11 = ok_uv_words[1]), (u.ok_destination[_t10] = _t11), _t11);
}

kernel void oksl_main(uint3 oksl_global_id [[thread_position_in_grid]], constant ok_Nv12Push& u [[buffer(0)]], constant Tables& tables [[buffer(1)]]) {
	Oksl_Globals g = {};
	g.in_gl_GlobalInvocationID = oksl_global_id;
	ok_main(u, g, tables);
}
