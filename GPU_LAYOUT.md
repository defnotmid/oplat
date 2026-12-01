# `gpu/`'s shader layout

What a shader sees under `gpu/`, on Vulkan 1.3 and Metal 3: a binary
contract for compiled programs, SPIR-V 1.6 and MSL 3.0, made of a push block,
memory reached through pointers, tables of textures and samplers, and the
coordinate rules. `gpu/` knows no source language. It owns this contract;
oksl emits shaders that follow it, as one compile option beside its SDL_GPU
layout, and its GLSL dialect is how this document writes its examples.
Neither imports the other. Nothing here is bound by today's APIs: oksl's
source syntax and the siblings' structs change to fit it.

## The push block

Up to 128 bytes per draw or dispatch, the same bytes for every stage of a
draw. It is the caller's Odin struct, and the shader declares the same struct
field for field, in oksl's GLSL dialect:

    struct Vertex { vec3 pos; vec2 uv; };      // Odin layout: 20 B, align 4

    push Draw {                                // one per program, at most 128 B
        mat4      view_proj;                   // matrix[4,4]f32   @0
        readonly Vertex* verts;                // gpu.Gpu_Ptr      @64
        texture2D albedo;                      // gpu.Texture      @72
        sampler   smp;                         // gpu.Sampler      @76
        vec4      tint;                        // [4]f32           @80
        uint      count;                       // u32              @96
        layout(rgba8) writeonly image2D dst;   // gpu.Texture      @100 (its storage view)
    } draw;                                    // size 112: rounded up to mat4's 16

    Vertex v = draw.verts[gl_VertexID];
    vec4 c = texture(draw.albedo, draw.smp, uv);   // also textureLod and textureGrad
    vec4 t = texelFetch(draw.albedo, p, 0);
    imageStore(draw.dst, p, c);

- Handle types: `texture2D`, `texture2DArray`, `sampler`, and image fields
  with a format qualifier (rgba8 or rgba16f). There is no combined
  `sampler2D` under this layout. `gpu/` has no integer formats, so oksl
  rejects `itexture2D`, `utexture2D` and integer images here; the header's
  integer views below are layout only, for when a sibling needs one.
- Pointers are `readonly T*`, `writeonly T*`, or `T*`, which is read-write.
  Only compute shaders write, through pointers or storage images, so a
  graphics stage's pointer is `readonly T*`, written out, and oksl diagnoses
  the others there. The only operation is indexing,
  `p[i]` and `p[i].f`, plus atomics on int and uint fields in compute. No
  arithmetic, no address-of, no length: pass a count field.
- Handles and pointers are opaque. Pointers live only in the push block.
  Handles live there or in a struct behind a pointer. Read at constant
  element indices (`d.mat[0].albedo`, `d.draw[0].tex[3]`), a handle is the
  same across the draw: the fast form, which oksl's CPU resolves once per
  draw. Read at a run-time index (`mats[inst.material].albedo`, per
  instance or per pixel, as a game drawing many materials in one call
  does), it may differ between lanes: SPIR-V decorates it NonUniform, for
  which `gpu/` requires Vulkan's non-uniform indexing of sampled and storage
  image arrays, and Metal's tier-2 argument buffers index it as they are.
  oksl diagnoses that form until a sibling needs it, as it costs a lookup
  per lane on its CPU. Code may pass handles and pointers to functions, but
  never computes, stores or writes one.
- Vertex shaders have no `in` attributes, as `gpu/` has no vertex layouts:
  they read their vertices through pointers, by `gl_VertexID` and
  `gl_InstanceID`, and oksl diagnoses an `in` under this layout.
- A program's inputs are its push block's fields: it has no loose
  `uniform`, buffer, sampler or vertex `in` declarations. Its vertex and
  fragment stages declare the same block, offset for offset;
  `compile_pipeline` checks that. A program that declares no push block
  gets an empty one.
- Source languages are above this contract. A dialect whose programs
  declare no push block of their own (SkSL, Shadertoy, GLSL with loose
  uniforms) is an adapter, owned and tested by whoever adapts it, oksl's
  front ends or their host: what reaches `gpu/` is a program like any other,
  and how the dialect's uniforms and inputs map onto a push block is the
  adapter's documentation, not this contract's.
- Vulkan: one push-constant range at offset 0, for every graphics stage and
  compute. Metal: `[[buffer(0)]]`, set with `setBytes`, `setVertexBytes` and
  `setFragmentBytes`.

### Reflection

oksl reports `Module.push: { name, size, align, fields: []{ name, kind (Value,
Pointer, Texture, Sampler, Image), type, offset, size } }`, where `size` is
Odin's `size_of`, tail padding included (a multiple of 16 when there is a
`mat4`). `Module.structs` gives each pointee struct's size, align and
field offsets. `okslc --odin-asserts` emits `#assert(offset_of(Draw, albedo)
== 72)` and `#assert(size_of(Draw) == 112)` lines, so a mismatch fails the
caller's build.

## Tables

| | Vulkan (descriptor set 0) | Metal |
|---|---|---|
| Textures | binding 0: one array, aliased by type | `[[buffer(1)]]`: a header of typed pointers, all to one array of `MTLResourceID`s |
| Storage images | binding 1: aliases by declared format, rgba8 or rgba16f, written or read-written, 2D (2D arrays when a sibling needs them), at the texture's index | the same header, through `access::write` and `access::read_write` views |
| Samplers | binding 2 | `[[buffer(2)]]`: an array of sampler `MTLResourceID`s |
| Debug: (generation, view kind) per slot (reserved; not emitted yet) | binding 3 | `[[buffer(3)]]` |

- A texture has one view type, and a slot is read only through its texture's
  own type: a 2D texture read as a 2D array is undefined. Neither API's
  validation catches it (on the M4 it silently reads 0), so the debug check
  records each slot's view kind beside its generation.
- A read-only image is read through the texture table (`texelFetch`), never
  as a storage image, so no format-less storage access is needed.
- On Vulkan the shader declares bindings 0 to 2 as runtime arrays. `gpu/`
  makes the textures fixed-size (`Device_Desc.max_textures`, 4096 by
  default, within the device's update-after-bind limit), partially bound,
  updated after bind and while unused entries are pending. It doesn't use a
  variable count, which Vulkan allows only on the highest binding. Binding
  1 is laid out as binding 0, and binding 3 is reserved.
- A texture made with `.Storage` usage takes its slot's storage entry. It
  is `RGBA8_Unorm` or `RGBA16_Float`, formats every Vulkan device stores,
  and a slot's storage entry is reached only through its texture's own
  format and view kind, as a texture-table entry is through its view type
  (the debug check records the format beside the view kind). A storage
  write names no level, so it writes its view's first: a multi-level
  texture's own slot writes level 0, and `texture_view`'s view of level n,
  in a slot of its own, writes level n, which a mip chain built in compute
  reads back through the view of the level before. Storage entries start
  empty, and a destroyed texture's is left
  as it was: slot 0 has no storage view, since no one zero image matches
  every declared format and a writable one would spoil slot 0's zeros. So
  storing to or loading from a slot whose texture isn't `.Storage` is a
  caller's bug, which the debug check will report; oksl's CPU reads 0 there,
  drops the write and gives the size as 0x0.
- An array texture is read as `texture2DArray` and a 2D one as `texture2D`.
  `gpu.texture_view` gives one mip level of a texture, all its layers, a
  slot of its own, so a pass can render into level l while a shader reads
  level l-1 through the view: the texture's own slot covers every level,
  which the pass is writing.
- Every texture entry starts as slot 0's zeros, and a destroyed texture's
  entry goes back to them, so a stale handle reads zeros rather than freed
  memory, until a new texture takes the slot: a shader reads only the
  index, so only the CPU checks a generation. A texture made with
  `.Sampled` usage takes its slot's entry.
- Samplers are fixed: `gpu/` makes all `MAX_SAMPLERS` (8) at device
  creation, every combination of the filter (Linear or Nearest, for
  minifying and magnifying), and Clamp (to the edge) or Repeat on u and on
  v, each with linear mipmaps over the texture's levels and no anisotropy.
  That is what oksl's CPU reference reproduces, and every sampler the
  siblings make. A `Sampler` is its index, `filter | address_u << 1 |
  address_v << 2`, with generation 0: `gpu.sampler(desc)` computes it, and
  there is nothing to create or free.
- On Metal two typed views can't share `[[buffer(1)]]` (Metal rejects it:
  "cannot reserve 'buffer' resource location at index 1"), hence the header.
  `gpu/` writes it once: every field holds the same address, the start of the
  ID array. oksl emits the whole header whenever a module samples or uses a
  storage image, so its layout never depends on the views a shader uses,
  and declares `[[buffer(2)]]` when the module uses a sampler; every pass
  binds both for both stages, which is harmless where one is undeclared. In MSL, with each
  table entry one ID:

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

      struct Tables {                       // [[buffer(1)]], in this order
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

      // tables.tex2d[draw.albedo & 0xFFFF].t.sample(smp[draw.smp & 0xFFFF].s, uv)

  Checked on the M4 (macOS 27) on 2026-11-28: `tex2d`, `tex2d_array`,
  `utex2d` and `img2d_rw` through this header, with samplers from
  `[[buffer(2)]]`, and `img2d_w` from a compute kernel. The other views take the same form and are checked in the
  rung that first uses them.

## Buffers

Only through 64-bit GPU pointers in the push block: buffer device address on
Vulkan, `gpuAddress` on Metal. A pointer is aligned to its pointee's
`align_of`, at least 4, and a shader assumes no more. In SPIR-V, oksl makes
each pointee type a block of its Odin layout, `struct { T w[]; }` with an
ArrayStride of `size_of(T)`, NonWritable behind `readonly T*` and NonReadable
behind `writeonly T*`, and loads and stores each scalar, vector or matrix
column with `Aligned 4`. In MSL the pointer is a `const device` (readonly)
or `device` pointer to the pointee's packed struct in its Odin layout, as
`oksl_push_<T>`, whose size, alignment and offsets static_asserts check,
and fields are read through it directly. A pointee takes what oksl's
buffers take: 32-bit scalars, their vectors, and structs and fixed arrays of
those, and matrices in the layout below (oksl's rung for o3d, whose draw,
instance and joint matrices sit behind pointers). No bools.
Pointers stored in memory (behind another pointer, or per instance) aren't
part of the layout yet. In oksl's CPU VM and JITs they would be per-lane
64-bit values, the one large cost; they wait until a sibling needs them and
that cost is measured. Handles behind a pointer are (above): a handle is a
u32 there. o3d's heaviest draw reads 16 textures and 4 samplers beside 7
pointers, 136 bytes, past what the push block holds.

A subscript's index is 32-bit. One whose 32-bit arithmetic wraps is
undefined, as a read outside the buffer is; `p[base + uint(i)]` with `i`
negative and `base + i >= 0` still reads element `base + i`. oksl sends a
sum to the GPU one term at a time (nested access chains in SPIR-V, a 64-bit
sum in MSL), so a driver folds a constant term into the load's offset and
merges neighbouring loads. oksl's CPU VM keeps 32-bit wrapping indices.

A `Gpu_Ptr` is opaque. Callers only add an offset to a pointer within the
slab it came from; they never build one, or compare pointers from different
slabs, and shaders only index through it. That keeps WebGPU possible later:
it has no shader pointers, so there a pointer becomes (slab, offset), and
each read through it a read from one of a few storage buffers.

## Handles

- `Texture` and `Sampler` are u32: the low 16 bits are the table index, the
  high 16 a generation. A shader indexes with `id & 0xFFFF`.
- Slot 0 of the texture table is a 1x1 2D float zero texture, and slot 0 of
  the sampler table is the default sampler (Linear, Clamp on both axes), so a
  zero handle read as a 2D float texture reads zeros. Read through any other
  view it is a caller's bug, which the debug check reports.
- `Gpu_Ptr` is u64, and 0 is null.

## Data layout

The push block and everything behind a pointer use Odin's struct layout
exactly:

| Type | Alignment |
|---|---|
| 32-bit scalars (`f32`, `i32`, `u32`, `b32`), `[N]f32`, `[N]i32`, `[N]u32`, `gpu.Texture`, `gpu.Sampler` | 4 |
| `u64`, `Gpu_Ptr` | 8 |
| `matrix[2,2]f32` | 8 |
| `matrix[3,3]f32` (36 bytes) | 4 |
| `matrix[4,4]f32` | 16 |

- A struct's size is rounded up to its largest field alignment, as Odin's
  `size_of` is.
- Matrices are column-major, Odin's default. An array of square matrices
  steps by the matrix's `size_of` (64 bytes for a mat4) and takes its
  alignment, as Odin's does (o3d's four shadow matrices). Non-square
  matrices aren't measured yet, so oksl rejects them in shared structs.
- No `bool` in shared structs: Odin's is 1 byte, a shader's 4. Use `b32` or
  `u32`; oksl rejects `bool` in push blocks and pointee structs. (Its loose
  uniforms under the fixed rule take `bool` and `bvec` as `b32`.)
- oksl writes every member's offset explicitly. Vulkan's scalar block layout
  is only what makes those offsets legal. In MSL, oksl uses packed types where
  Metal would align more than Odin: `float2`, `float3` and `float4` vectors
  (cast on load), and 3x3 matrices as `packed_float3[3]`, rebuilt on load.
- oksl's CPU VM reads the same offsets. It resolves a pointer through a few
  (GPU base, bytes) spans, bounds-checked and reading 0 outside them, as
  `gpu/` resolves a pointer to its slab; the tables come in as slices.

## Coordinates and indices

- Clip space is +Y up, with depth 0 to 1. Framebuffer and texture
  coordinates start at the top left. That is D3D's, Metal's and WebGPU's
  convention, and SDL_GPU's (SDL_gpu.h, "Coordinate System"), so today's
  shaders keep working. Vulkan alone points clip space +Y down; `gpu/`
  flips it with a negative-height viewport, the fix Vulkan added for this
  (VK_KHR_maintenance1, core since 1.1).
- A triangle's front is the way its vertices go round in clip space, +Y up:
  counter-clockwise unless a pipeline says clockwise, the same on both APIs
  (Vulkan's flipped viewport keeps it), so culling drops the same
  triangles; o3d's mirror pass depends on it.
- `gl_VertexID` includes the base vertex, and `gl_InstanceID` the first
  instance, on both APIs: oksl's GLSL names for SPIR-V's VertexIndex and
  InstanceIndex, and MSL's vertex_id and instance_id.
- `discard` ends the invocation, as GLSL's does: OpTerminateInvocation in
  SPIR-V, and on Metal `discard_fragment()` with nothing of the program run
  after it. Derivatives after a non-uniform discard are undefined, as GLSL
  says. oksl's CPU VM takes the lane out of control flow, the same.
- A fragment shader's output at location N goes to the pass's colour
  target N (SPIR-V's Location, MSL's `[[color(N)]]`), and each target
  blends on its own. In a multisampled pass `gl_SampleMask[0]` writes the
  fragment's coverage (SPIR-V's SampleMask, MSL's `[[sample_mask]]`): bit
  N is sample N, and a multisampled target's samples resolve by averaging.
- A texture's missing components read as (0, 0, 0, 1): `R8_Unorm`,
  `R16_Unorm`, `R16_Float` and `R32_Float` as (r, 0, 0, 1), `RG16_Float` as
  (r, g, 0, 1), on both APIs. `R32_Float` is sampled with Nearest: neither
  API promises to filter it.
  oksl's CPU reads its Gray8 channel images and its F32 ones with fewer than
  four floats the same, so a host gives it R16F and RG16F texels as F32.

## Binaries and devices

- SPIR-V 1.6 for Vulkan 1.3: every global the entry point uses is in its
  interface, the addressing model is PhysicalStorageBuffer64 with Aligned
  operands on pointer loads, and `discard` is OpTerminateInvocation.
- MSL source, compiled by Metal at run time at language version 3.0.
- `gpu/` enables these Vulkan features at device creation, and a missing one
  fails with its name: dynamicRendering, synchronization2, timelineSemaphore,
  bufferDeviceAddress, scalarBlockLayout, shaderTerminateInvocation,
  runtimeDescriptorArray, descriptorBindingPartiallyBound,
  descriptorBindingUpdateUnusedWhilePending, the update-after-bind
  features for sampled images and storage images,
  shaderSampledImageArrayNonUniformIndexing and
  shaderStorageImageArrayNonUniformIndexing, and independentBlend.
- oksl keeps its SDL_GPU layout (SPIR-V 1.0), and DXBC, until the siblings
  have moved.
