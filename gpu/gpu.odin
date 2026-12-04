// A small GPU layer over Vulkan 1.3 (Linux, Windows) and Metal 3 (macOS),
// after Sebastian Aaltonen's "No Graphics API": it tracks nothing. The caller
// owns memory, lifetimes and barriers; gpu hands out only what several
// libraries share (table slots), and its shaders follow GPU_LAYOUT.md.
//
// The API is declared once and each OS's backend is picked at build time:
// vulkan.odin on Linux and Windows, metal_darwin.odin on macOS.
package gpu

import "base:runtime"
import "core:sync"
import "core:time"

// What one draw or dispatch's push block may hold (GPU_LAYOUT.md).
PUSH_SIZE :: 128
MAX_COLOR_TARGETS :: 4
// Slabs are ranges of blocks, each block one driver allocation (a VkBuffer
// and its memory, or an MTLBuffer) of one Memory_Kind, made as slabs need
// them: shared by the slabs that fit, or a slab's own when it is over half
// BLOCK_SIZE. A shared block is MIN_BLOCK_SIZE at first, each new one twice
// the largest of its kind alive, up to BLOCK_SIZE. A slab is a table row, so
// many are cheap; the driver sees a few allocations.
MAX_SLABS :: 4096
MAX_BLOCKS :: 256
BLOCK_SIZE :: 32 << 20
// The large page discrete GPUs map memory in where they can, so no block
// is smaller.
MIN_BLOCK_SIZE :: 2 << 20
// Where a slab starts in its block, and the multiple its size is rounded
// up to there.
SLAB_ALIGN :: 256
MAX_SURFACES :: 8
// The surfaces one recorder may acquire before its submit.
MAX_ACQUIRED :: 4
// The passes one submit may time (Pass.timed).
MAX_TIMED_PASSES :: 256
// A texture's mip levels: enough for 32768 texels a side.
MAX_LEVELS :: 16

// A 64-bit GPU address, opaque: callers only add an offset within the slab it
// came from. 0 is null.
Gpu_Ptr :: distinct u64

// Table handles: the low 16 bits are the slot, the high 16 its generation.
// Slot 0 is never handed out, so a zero handle is "none"; in a shader's
// texture table it is a 1x1 texture of zeros (GPU_LAYOUT.md).
Texture :: distinct u32
Slab :: distinct u32
// Memory for textures the caller places itself (heap_create).
Heap :: distinct u32
Graphics_Pipeline :: distinct u32
Compute_Pipeline :: distinct u32
Surface :: distinct u32

// One of the device's MAX_SAMPLERS samplers, made with it: sampler() names
// one, and there is nothing to create or destroy. The zero handle is the
// default, Linear with Clamp on both axes.
Sampler :: distinct u32

// A point on the device's timeline, returned by submit. 0 is always done.
Timeline :: distinct u64

Error :: enum u8 {
	None,
	No_Library, // the OS's GPU library didn't load (libvulkan)
	No_Device, // no device with Vulkan 1.3 or Metal 3
	Missing_Feature, // the device lacks a required feature; see Device.missing
	Out_Of_Memory,
	Full, // a table has no free slot
	Bad_Shader,
	Bad_Pipeline,
	Device_Lost,
	No_Surface, // the handles make no surface this device can present to
	In_Use, // another Device is alive in this process
}

Memory_Kind :: enum u8 {
	Gpu_Only,
	Cpu_Write, // the CPU writes, the GPU reads
	Cpu_Read, // the GPU writes, the CPU reads; cached
}

// Shaders read a format's missing components as (0, 0, 0, 1): R8_Unorm as
// (r, 0, 0, 1), RG16_Float as (r, g, 0, 1).
Format :: enum u8 {
	Invalid,
	RGBA8_Unorm,
	BGRA8_Unorm, // what surfaces present
	R8_Unorm,
	R16_Float,
	RG16_Float,
	RGBA16_Float,
	// Mandatory on Metal; on Vulkan texture_create fails with
	// .Missing_Feature where the device lacks it for the usage, and linear
	// filtering is the device's to have (RADV, NVIDIA and Apple do).
	R16_Unorm,
	// Sampled with Nearest, never blended and never resolved: neither API
	// promises linear filtering, blending or a multisample resolve of
	// 32-bit floats (Apple's GPUs have none of them).
	R32_Float,
	D32_Float, // depth
	// Block compressed: each 4x4 block of texels is FORMAT_SIZE bytes, and
	// the texture is only sampled. BC is the one family every Vulkan device
	// gpu/ runs on and every Apple silicon Mac has. Not implemented yet:
	// texture_create asserts.
	BC1_Unorm, // RGB with 1-bit alpha
	BC4_Unorm, // R
	BC5_Unorm, // RG, such as normal maps
	BC6H_UFloat, // RGB half float, unsigned: HDR
	BC7_Unorm, // RGBA
}

// The BC formats.
@(private)
FORMATS_BC :: bit_set[Format]{.BC1_Unorm, .BC4_Unorm, .BC5_Unorm, .BC6H_UFloat, .BC7_Unorm}

// Bytes per texel, or per 4x4 block of a BC format.
FORMAT_SIZE := [Format]u32 {
	.Invalid      = 0,
	.RGBA8_Unorm  = 4,
	.BGRA8_Unorm  = 4,
	.R8_Unorm     = 1,
	.R16_Float    = 2,
	.RG16_Float   = 4,
	.RGBA16_Float = 8,
	.R16_Unorm    = 2,
	.R32_Float    = 4,
	.D32_Float    = 4,
	.BC1_Unorm    = 8,
	.BC4_Unorm    = 8,
	.BC5_Unorm    = 16,
	.BC6H_UFloat  = 16,
	.BC7_Unorm    = 16,
}

Texture_Usage :: bit_set[enum u8 {
	Color_Target,
	Depth_Target,
	Sampled, // in the shaders' texture table, at its handle's slot
	// In the storage-image table, at the same slot; RGBA8_Unorm or
	// RGBA16_Float. A write to the slot writes level 0; a view
	// (texture_view) writes its level. A texture shaders can write may
	// lose the compression a GPU keeps for others: on the M4, o3d's glass
	// scenes, sampling a 1080p RGBA16_Float texture, took 0.12-0.26 ms
	// more a frame from this usage alone (2026-12-01). A texture sampled
	// much more than written is better as a copy without it.
	Storage,
}]

Texture_Desc :: struct {
	width, height: u32,
	format:        Format,
	usage:         Texture_Usage,
	// Mip levels, each half the one before (rounded down, at least 1): 0 is
	// 1. Sampling reads them all; a pass renders into one, and a storage
	// write into one. Depth textures have one.
	levels:        u32,
	// Samples a texel: 0 or 1, or 4 for a multisampled colour or depth
	// target, which a pass resolves into a one-sample texture and which is
	// never sampled, stored or copied. Every Vulkan and Metal device has 4.
	samples:       u32,
	// 0: a 2D texture, read as texture2D. n >= 1: a 2D array of n layers,
	// read as texture2DArray, which a pass renders into a layer at a time.
	// Colour textures only, one sample, not storage.
	layers:        u32,
}

// A rectangle of one mip level, in texels from its top left. A zero width
// and height take the whole level.
Texture_Region :: struct {
	level:         u32,
	layer:         u32, // of an array; 0 for a 2D texture
	x, y:          u32,
	width, height: u32,
}

// A rectangle of a pass's target, in pixels from its top left.
Rect :: struct {
	x, y:          i32,
	width, height: i32,
}

// Shader code for each backend; the device takes the one it runs. oksl emits
// both (GPU_LAYOUT.md).
Shader :: struct {
	spirv:       []u8,
	spirv_entry: string,
	msl:         string,
	msl_entry:   string,
}

// What a fragment's depth must be, against the depth target's, to pass.
// Clip space's depth runs 0 to 1 (GPU_LAYOUT.md); reversed Z puts the near
// plane at 1, so nearer fragments pass Greater.
Compare :: enum u8 {
	Always,
	Greater,
	Greater_Equal,
}

Depth_State :: struct {
	compare: Compare,
	write:   bool,
}

// Which faces a draw drops. A triangle's front is the face its vertices go
// round as `front` says, seen as clip space has it, +Y up, on both APIs.
Cull :: enum u8 {
	None,
	Back,
	Front,
}

Winding :: enum u8 {
	Counter_Clockwise,
	Clockwise,
}

// Blending adds: colour = src.rgb * src_color + dst.rgb * dst_color, and
// alpha = src.a * src_alpha + dst.a * dst_alpha. Every factor ovg makes.
Blend_Factor :: enum u8 {
	Zero,
	One,
	Src_Color,
	One_Minus_Src_Color,
	Dst_Color,
	One_Minus_Dst_Color,
	Src_Alpha,
	One_Minus_Src_Alpha,
	Dst_Alpha,
	One_Minus_Dst_Alpha,
	Src_Alpha_Saturate,
}

Channels :: bit_set[enum u8 {
	R,
	G,
	B,
	A,
}]

// A colour target's format, and how a fragment's colour lands on it: in
// place of the target's without `blend`, blended into it with.
Color_State :: struct {
	format:                                     Format, // .Invalid ends the list
	blend:                                      bool,
	src_color, dst_color, src_alpha, dst_alpha: Blend_Factor,
	keep:                                       Channels, // left as they are
}

Graphics_Pipeline_Desc :: struct {
	vertex, fragment: Shader,
	// The pass's colour targets, in order; each blends on its own.
	colors:           [MAX_COLOR_TARGETS]Color_State,
	depth_format:     Format, // .Invalid: the pass has no depth target
	depth:            Depth_State,
	samples:          u32, // the pass's targets': 0 is 1
	cull:             Cull,
	front:            Winding,
}

Compute_Pipeline_Desc :: struct {
	shader:     Shader,
	// The shader's workgroup size (`layout(local_size_x = ...) in;`), as
	// oksl's Module.threadcount gives it. Vulkan reads it from the SPIR-V;
	// Metal takes it with each dispatch. Past the device's limits (or, on
	// Metal, what this kernel's registers allow) creation fails with
	// .Bad_Pipeline.
	group_size: [3]u32,
}

// Samplers take only what oksl's CPU reference reproduces, so a GPU frame
// can be checked against it: one filter for minifying and magnifying, Clamp
// (to the edge) or Repeat on each axis, and mipmaps blended linearly over
// the texture's levels. That is every sampler ovg and o3d make.
Filter :: enum u8 {
	Linear,
	Nearest,
}

Address :: enum u8 {
	Clamp,
	Repeat,
}

Sampler_Desc :: struct {
	filter:    Filter,
	address_u: Address,
	address_v: Address,
}

// Every Sampler_Desc: 2 filters by 2 by 2 address modes.
MAX_SAMPLERS :: 8

sampler :: proc(desc: Sampler_Desc) -> Sampler {
	return Sampler(u32(desc.filter) | u32(desc.address_u) << 1 | u32(desc.address_v) << 2)
}

// The description of the sampler at a table index, for the backends.
@(private)
sampler_desc :: proc(i: int) -> Sampler_Desc {
	return {filter = Filter(i & 1), address_u = Address(i >> 1 & 1), address_v = Address(i >> 2 & 1)}
}

Index_Type :: enum u8 {
	U16,
	U32,
}

INDEX_SIZE := [Index_Type]u32 {
	.U16 = 2,
	.U32 = 4,
}

Load :: enum u8 {
	Load,
	Clear,
	Dont_Care,
}

// What a pass leaves in a target: what it drew, or nothing worth reading (a
// multisampled target only resolved, a depth target done with).
Store :: enum u8 {
	Store,
	Dont_Care,
}

Color_Target :: struct {
	texture: Texture, // 0 ends the list
	level:   u32, // the mip level rendered into
	layer:   u32, // and the layer, of an array
	load:    Load,
	store:   Store,
	clear:   [4]f32,
	// A multisampled target's one-sample twin, of its format and size, which
	// the pass's end averages its samples into; 0: none.
	resolve: Texture,
}

Depth_Target :: struct {
	texture: Texture, // 0: none
	load:    Load,
	store:   Store,
	clear:   f32,
}

Pass :: struct {
	colors: [MAX_COLOR_TARGETS]Color_Target,
	depth:  Depth_Target,
	// The GPU's clock is read at the pass's start and at its end, for
	// pass_ticks: the end minus the start is the pass's GPU time, which may
	// take in work on either side that overlaps it (none across a barrier),
	// so passes with no barrier between them can sum to more than the
	// frame; a profiler that wants each pass alone puts a barrier before it.
	// On Metal a pass with no draws has no fragment stage, and its end is
	// its vertex stage's. Ignored where the device has no timestamps
	// (Device.tick_ns is 0).
	timed:  bool,
}

// The stages a barrier orders: work in `before` finishes, and its writes are
// visible, before work in `after` starts.
Stage :: enum u8 {
	Color_Output,
	Depth_Output, // depth tests and writes
	Vertex, // index reads, and the vertex shader's reads through tables and pointers
	Fragment, // the fragment shader's reads through tables and pointers
	Compute, // a compute shader's reads and writes through tables, images and pointers
	Copy,
	Host,
}
Stages :: bit_set[Stage]

Device_Desc :: struct {
	// Validation: Vulkan's layer where it is installed; on Metal, set
	// MTL_DEBUG_LAYER=1 and MTL_SHADER_VALIDATION=1 in the environment.
	debug:          bool,
	max_textures:   int, // 0: 4096; at most 65,535
	// Vulkan only: a Vulkan library to open in place of the system loader,
	// such as SwiftShader's vk_swiftshader.dll on a machine with no GPU.
	// Empty for the loader; Metal ignores it.
	vulkan_library: string,
}

Present_Mode :: enum u8 {
	Fifo, // each frame waits for the display; every surface has it
	Mailbox, // the newest frame replaces one still waiting; Fifo without it
	Immediate, // no waiting, so it may tear; Fifo without it
}

// A window's native handles, copied from window.Native_Handle, so gpu builds
// no window code: on Wayland the wl_display and wl_surface; on Win32 the
// HINSTANCE and HWND; on macOS the NSWindow and its NSView, which gpu gives a
// CAMetalLayer. Both nil makes a headless surface, for tests: Vulkan's
// VK_EXT_headless_surface where the driver has it, a CAMetalLayer in no view
// on Metal.
Surface_Desc :: struct {
	display: rawptr,
	surface: rawptr,
	present: Present_Mode,
	// Frames presented to it that may still wait to be shown, as
	// surface_wait counts them: 0 is 1.
	latency: u32,
}

Surface_Row :: struct {
	texture:       Texture, // the image acquire returns: valid until submit
	format:        Format,
	headless:      bool, // its images can be copied from; a window's can't
	pending:       bool, // acquired and not yet submitted
	latency:       u32,
	frames:        u64, // the frames submitted to it, the last one's number
	using backend: Surface_Backend,
}

// A slot table: generations and a free stack, sized once.
Slots :: struct {
	gen:  []u16,
	live: []bool,
	free: []u16,
	top:  int,
}

Texture_Row :: struct {
	width, height: u32,
	format:        Format,
	usage:         Texture_Usage,
	levels:        u32,
	samples:       u32,
	layers:        u32,
	// A view's texture (texture_view), which outlives it; 0 for a texture
	// of its own.
	view_of:       Texture,
	surface:       Surface_Image,
	// Its memory: a range of a block of textures (block_take), as a slab's
	// is of a block of slabs. span is 0 for a view, a surface's image,
	// Metal's zeros and a placed texture, which have none of their own
	// there; a placed one's block is its heap's.
	block:         int,
	range:         i32,
	span:          int,
	placed:        bool,
	using backend: Texture_Backend,
}

// Whether a texture is a surface's image. No copy writes one, and only a
// headless surface's is copied from: a window's swapchain image is a colour
// target only (no TRANSFER_DST on Vulkan, framebufferOnly on Metal).
Surface_Image :: enum u8 {
	None,
	Window,
	Headless,
}

Slab_Row :: struct {
	kind:   Memory_Kind,
	size:   int,
	gpu:    Gpu_Ptr,
	cpu:    [^]u8,
	block:  int, // its block's slot
	offset: int, // where it starts in the block
	span:   int, // what it takes of the block: its size, rounded up
	range:  i32, // its record in a shared block's ranges
}

Block_Row :: struct {
	kind:          Memory_Kind,
	size:          int,
	gpu:           Gpu_Ptr,
	cpu:           [^]u8,
	own:           bool, // one slab's or texture's own block
	// Textures' memory, with no buffer over it (and gpu 0), in a memory
	// type its textures take; a slab's block holds slabs only.
	images:        bool,
	memory_type:   u32, // Vulkan's memory type index; 0 on Metal
	// A caller's heap (heap_create), and the textures placed in it alive.
	caller_heap:   bool,
	placed:        int,
	used:          int, // what its slabs or textures take
	ranges:        Tlsf, // a shared block's (tlsf.odin)
	using backend: Block_Backend,
}

Pipeline_Row :: struct {
	samples:       u32,
	using backend: Pipeline_Backend,
}

Compute_Row :: struct {
	group_size:    [3]u32,
	using backend: Compute_Backend,
}

Device :: struct {
	mutex:             sync.Mutex, // slot tables and submits
	live:              bool, // holds the process's one Device
	allocator:         runtime.Allocator, // device_init's, for what the device makes later
	timeline:          u64, // the last point submitted
	missing:           string, // the feature that failed device_init
	name:              string,
	// A CPU implementation of the API (lavapipe, SwiftShader): a caller with
	// a CPU renderer of its own may prefer that.
	software:          bool,
	// surface_wait waits for frames to be shown: on Metal always, on Vulkan
	// where the device has present waits (VK_KHR_present_wait).
	present_wait:      bool,
	// Nanoseconds per tick of the GPU clock pass_ticks reads; 0 where the
	// device has no timestamps, and no pass is timed.
	tick_ns:           f64,
	validation_errors: int, // counted while debug is on
	texture_slots:     Slots,
	textures:          []Texture_Row,
	slab_slots:        Slots,
	slabs:             []Slab_Row,
	// The live slabs' slots in address order, for finding a pointer's slab.
	by_address:        [dynamic]u16,
	block_slots:       Slots,
	blocks:            []Block_Row,
	pipeline_slots:    Slots,
	pipelines:         []Pipeline_Row,
	compute_slots:     Slots,
	computes:          []Compute_Row,
	surface_slots:     Slots,
	surfaces:          []Surface_Row,
	using backend:     Device_Backend,
}

// Records one thread's work. It can be begun again once the point its last
// submit returned is done.
Recorder :: struct {
	device:        ^Device,
	// The point its last submit returned, for code that recorded into it but
	// didn't submit it (ovg and o3d record into a host's recorder). Before
	// its first submit, the device's newest point when recorder_init ran: a
	// recorder made again at the same address still reads as past any point
	// it held before, and waiting on it waits no less than its work needs.
	point:         Timeline,
	// It has submitted, so begin checks its last submit is done.
	has_submitted: bool,
	bound:         Graphics_Pipeline,
	in_pass:       bool,
	pass_width:    u32,
	pass_height:   u32,
	pass_samples:  u32,
	// The pass's scissor holds no pixels, so its draws are dropped.
	scissor_empty: bool,
	// The surfaces acquired since begin, presented by submit.
	acquired:      [MAX_ACQUIRED]Surface,
	images:        [MAX_ACQUIRED]u32,
	acquired_n:    int,
	// The passes timed since begin (the pass in progress, when pass_timed, is
	// the next), and in the last submit.
	timed_n:       int,
	pass_timed:    bool,
	ticked:        int,
	using backend: Recorder_Backend,
}

// One Device per process, which an app's libraries share (ovg and o3d take
// the host's): vendor:vulkan keeps its procedures in process-wide globals,
// which device_init loads, so a second Vulkan device, or two inits at once,
// would overwrite the first's. Metal keeps the same rule, so code runs the
// same on both. While another Device is alive, device_init fails with
// .In_Use.
@(private)
g_device_live: bool

device_init :: proc(d: ^Device, desc: Device_Desc, allocator := context.allocator) -> Error {
	// Claimed before d is touched, so a call on a live Device leaves it be.
	if _, ok := sync.atomic_compare_exchange_strong(&g_device_live, false, true); !ok do return .In_Use
	d^ = {allocator = allocator, live = true}
	n := desc.max_textures if desc.max_textures > 0 else 4096
	assert(n <= 65535)
	slots_init(&d.texture_slots, n, allocator)
	d.textures = make([]Texture_Row, n, allocator)
	slots_init(&d.slab_slots, MAX_SLABS, allocator)
	d.slabs = make([]Slab_Row, MAX_SLABS, allocator)
	d.by_address = make([dynamic]u16, 0, MAX_SLABS, allocator)
	slots_init(&d.block_slots, MAX_BLOCKS, allocator)
	d.blocks = make([]Block_Row, MAX_BLOCKS, allocator)
	slots_init(&d.pipeline_slots, 1024, allocator)
	d.pipelines = make([]Pipeline_Row, 1024, allocator)
	slots_init(&d.compute_slots, 1024, allocator)
	d.computes = make([]Compute_Row, 1024, allocator)
	slots_init(&d.surface_slots, MAX_SURFACES, allocator)
	d.surfaces = make([]Surface_Row, MAX_SURFACES, allocator)
	err := _device_init(d, desc)
	if err != .None {
		// device_destroy clears d; the feature that failed outlives it.
		missing := d.missing
		device_destroy(d)
		d.missing = missing
	}
	return err
}

// Waits for the device to finish, then frees everything left in its tables,
// with the allocator device_init took.
device_destroy :: proc(d: ^Device) {
	allocator := d.allocator
	_device_wait_idle(d)
	// Surfaces first: their images sit in the texture table but aren't its own.
	for live, i in d.surface_slots.live do if live do surface_free(d, i)
	for live, i in d.pipeline_slots.live do if live do _pipeline_destroy(d, &d.pipelines[i])
	for live, i in d.compute_slots.live do if live do _compute_destroy(d, &d.computes[i])
	// Views before the textures they view.
	for live, i in d.texture_slots.live do if live && d.textures[i].view_of != 0 do _texture_destroy(d, &d.textures[i])
	for live, i in d.texture_slots.live do if live && d.textures[i].view_of == 0 do _texture_destroy(d, &d.textures[i])
	// Slot 0's texture, the table's zeros, is the device's own.
	if len(d.textures) > 0 do _texture_destroy(d, &d.textures[0])
	// Then the blocks, with every texture's and slab's memory.
	for live, i in d.block_slots.live do if live do block_free(d, i)
	_device_destroy(d)
	slots_destroy(&d.texture_slots, allocator)
	slots_destroy(&d.slab_slots, allocator)
	slots_destroy(&d.block_slots, allocator)
	slots_destroy(&d.pipeline_slots, allocator)
	slots_destroy(&d.compute_slots, allocator)
	slots_destroy(&d.surface_slots, allocator)
	delete(d.surfaces, allocator)
	delete(d.textures, allocator)
	delete(d.slabs, allocator)
	delete(d.by_address)
	delete(d.blocks, allocator)
	delete(d.pipelines, allocator)
	delete(d.computes, allocator)
	if d.live do sync.atomic_store(&g_device_live, false)
	d^ = {}
}

// A texture description checked, with levels and samples of 0 made 1.
@(private)
texture_desc :: proc(desc: Texture_Desc) -> Texture_Desc {
	assert(desc.width > 0 && desc.height > 0 && desc.format != .Invalid)
	assert(desc.format not_in FORMATS_BC, "BC formats aren't implemented yet")
	// Every Vulkan device stores these, through a format the shader declares
	// (GPU_LAYOUT.md); BGRA8_Unorm storage is optional.
	assert(.Storage not_in desc.usage || desc.format == .RGBA8_Unorm || desc.format == .RGBA16_Float, "storage textures are RGBA8_Unorm or RGBA16_Float")
	desc := desc
	desc.levels = max(desc.levels, 1)
	desc.samples = max(desc.samples, 1)
	assert(desc.levels <= level_count(desc.width, desc.height), "more mip levels than the size has")
	assert(desc.levels == 1 || desc.format != .D32_Float, "depth textures have one level")
	assert(desc.samples == 1 || desc.samples == 4, "textures have 1 or 4 samples")
	assert(desc.samples == 1 || (desc.usage <= {.Color_Target, .Depth_Target} && desc.usage != {} && desc.levels == 1), "a multisampled texture is a target only, with one level")
	assert(desc.layers == 0 || (desc.format != .D32_Float && desc.samples == 1 && .Storage not_in desc.usage), "arrays are one-sample colour textures, not storage")
	return desc
}

// A texture in memory gpu/ finds for it, a range of a block of textures.
// Its contents are undefined until texture_init, which it needs before its
// first use, as every texture does.
texture_create :: proc(d: ^Device, desc: Texture_Desc) -> (Texture, Error) {
	desc := desc
	desc = texture_desc(desc)
	sync.guard(&d.mutex)
	slot, h, ok := slots_take(&d.texture_slots)
	if !ok do return 0, .Full
	row := &d.textures[slot]
	row^ = {width = desc.width, height = desc.height, format = desc.format, usage = desc.usage, levels = desc.levels, samples = desc.samples, layers = desc.layers}
	if err := _texture_create(d, row, desc); err != .None {
		_texture_destroy(d, row)
		if row.span > 0 do block_give(d, row.block, row.range, row.span)
		slots_give(&d.texture_slots, slot)
		return 0, err
	}
	if desc.usage & {.Sampled, .Storage} != {} do _table_set(d, slot, row)
	return Texture(h), .None
}

// A heap: one driver allocation of at least `size` bytes, in the device's
// texture memory type, for textures the caller places in it itself
// (texture_place): which bytes hold what, and when bytes are used again, is
// the caller's. The caller destroys its textures first, then waits for every
// point that used it before heap_destroy.
heap_create :: proc(d: ^Device, size: int) -> (Heap, Error) {
	assert(size > 0)
	sync.guard(&d.mutex)
	types := _texture_types(d)
	if types == 0 do return 0, .Missing_Feature
	block, err := block_new(d, .Gpu_Only, (size + SLAB_ALIGN - 1) &~ (SLAB_ALIGN - 1), true, true, types)
	if err != .None do return 0, err
	d.blocks[block].caller_heap = true
	return Heap(u32(block) | u32(d.block_slots.gen[block]) << 16), .None
}

heap_destroy :: proc(d: ^Device, h: Heap) {
	sync.guard(&d.mutex)
	block := slots_check(&d.block_slots, u32(h))
	assert(d.blocks[block].caller_heap && d.blocks[block].placed == 0, "a heap's textures are destroyed before it")
	block_free(d, block)
}

// The bytes a texture of `desc` takes in a heap, and the alignment of its
// offset there. .Missing_Feature: the device can't make it, or wants it in
// memory of its own, so it can't be placed.
texture_size_align :: proc(d: ^Device, desc: Texture_Desc) -> (size, align: int, err: Error) {
	return _texture_size_align(d, texture_desc(desc))
}

// A texture at `offset` in `heap`, a multiple of its alignment there
// (texture_size_align), its bytes inside the heap. Its contents are undefined
// until texture_init, which it needs before its first use, as every texture
// does, and again before its first use after another texture used its
// bytes.
texture_place :: proc(d: ^Device, desc: Texture_Desc, heap: Heap, offset: int) -> (Texture, Error) {
	desc := desc
	desc = texture_desc(desc)
	sync.guard(&d.mutex)
	block := slots_check(&d.block_slots, u32(heap))
	assert(d.blocks[block].caller_heap, "texture_place takes a heap")
	slot, h, ok := slots_take(&d.texture_slots)
	if !ok do return 0, .Full
	row := &d.textures[slot]
	row^ = {width = desc.width, height = desc.height, format = desc.format, usage = desc.usage, levels = desc.levels, samples = desc.samples, layers = desc.layers, block = block, placed = true}
	if err := _texture_place(d, row, desc, &d.blocks[block], offset); err != .None {
		_texture_destroy(d, row)
		slots_give(&d.texture_slots, slot)
		return 0, err
	}
	d.blocks[block].placed += 1
	if desc.usage & {.Sampled, .Storage} != {} do _table_set(d, slot, row)
	return Texture(h), .None
}

// Discards a texture's contents and readies it for use. Every texture
// needs it before its first use, and a placed one again before its first
// use after another texture used its bytes; a surface's images and views
// need none. It goes right before the barrier that orders that use after
// the earlier work on those bytes, whose later stages name the use. With no
// earlier work on them, as for texture_create's, it goes right before the
// use, with no barrier between, in this recorder or any submitted before
// the one making the use. On Vulkan that barrier changes its layout, after
// its earlier stages and before those of its later stages the texture can
// be used in (with no barrier first, the use does, after nothing); a
// barrier before the host alone leaves it for the next. On Metal there is
// nothing to do. Run again, it discards the contents again. It is a use:
// the texture is destroyed once the submit that recorded it is done, as
// after any use, even with nothing after it. A texture never initialized
// can be destroyed at once.
texture_init :: proc(r: ^Recorder, t: Texture) {
	assert(!r.in_pass)
	d := r.device
	slot := slots_check(&d.texture_slots, u32(t))
	row := &d.textures[slot]
	assert(row.view_of == 0 && row.surface == .None, "texture_init is for a texture, not a view or a surface's image")
	_texture_init(r, slot)
}

// A view of one mip level of a sampled or storage texture, every layer, in
// a table slot of its own: sampled as that level alone, and of a storage
// texture written as that level, so a mip chain is built level by level,
// each read through the view of the level before (a dispatch a level, or a
// pass rendering into the next level). The texture outlives it;
// texture_destroy frees it.
texture_view :: proc(d: ^Device, t: Texture, level: u32) -> (Texture, Error) {
	sync.guard(&d.mutex)
	of := &d.textures[slots_check(&d.texture_slots, u32(t))]
	usage := of.usage & {.Sampled, .Storage}
	assert(usage != {} && of.view_of == 0 && level < of.levels, "a view is of a level of a sampled or storage texture")
	slot, h, ok := slots_take(&d.texture_slots)
	if !ok do return 0, .Full
	w, hgt := level_size(of, level)
	row := &d.textures[slot]
	row^ = {width = w, height = hgt, format = of.format, usage = usage, levels = 1, samples = 1, layers = of.layers, view_of = t}
	if err := _texture_view(d, row, of, level); err != .None {
		_texture_destroy(d, row)
		slots_give(&d.texture_slots, slot)
		return 0, err
	}
	_table_set(d, slot, row)
	return Texture(h), .None
}

// Frees a texture or a view. The caller first waits for every point that
// uses it, and frees a texture's views first. Its texture-table entry goes
// back to slot 0's zeros, so a stale handle reads zeros; its storage entry
// has nothing to go back to (GPU_LAYOUT.md).
texture_destroy :: proc(d: ^Device, t: Texture) {
	sync.guard(&d.mutex)
	slot := slots_check(&d.texture_slots, u32(t))
	row := &d.textures[slot]
	assert(row.surface == .None, "a surface's image is freed with its surface")
	if row.usage & {.Sampled, .Storage} != {} do _table_set(d, slot, &d.textures[0])
	_texture_destroy(d, row)
	if row.span > 0 do block_give(d, row.block, row.range, row.span)
	if row.placed do d.blocks[row.block].placed -= 1
	row^ = {}
	slots_give(&d.texture_slots, slot)
}

// A slab of `size` bytes, at SLAB_ALIGN, as a range of a block (MAX_SLABS).
slab_create :: proc(d: ^Device, kind: Memory_Kind, size: int) -> (Slab, Error) {
	assert(size > 0)
	sync.guard(&d.mutex)
	slot, h, ok := slots_take(&d.slab_slots)
	if !ok do return 0, .Full
	span := (size + SLAB_ALIGN - 1) &~ (SLAB_ALIGN - 1)
	block, offset, range, err := block_take(d, kind, span)
	if err != .None {
		slots_give(&d.slab_slots, slot)
		return 0, err
	}
	b := &d.blocks[block]
	row := &d.slabs[slot]
	row^ = {kind = kind, size = size, gpu = b.gpu + Gpu_Ptr(offset), block = block, offset = offset, span = span, range = range}
	if b.cpu != nil do row.cpu = b.cpu[offset:]
	// Into address order.
	lo, hi := 0, len(d.by_address)
	for lo < hi {
		mid := (lo + hi) / 2
		if d.slabs[d.by_address[mid]].gpu < row.gpu do lo = mid + 1
		else do hi = mid
	}
	inject_at(&d.by_address, lo, u16(slot))
	return Slab(h), .None
}

// Frees a slab. The caller first waits for every point that uses it.
slab_destroy :: proc(d: ^Device, s: Slab) {
	sync.guard(&d.mutex)
	slot := slots_check(&d.slab_slots, u32(s))
	row := &d.slabs[slot]
	for v, i in d.by_address do if int(v) == slot {
		ordered_remove(&d.by_address, i)
		break
	}
	block_give(d, row.block, row.range, row.span)
	row^ = {}
	slots_give(&d.slab_slots, slot)
}

// A range of `span` bytes at `align` (a power of two, at least SLAB_ALIGN),
// for a slab, or for a texture with `images` (a Gpu_Only range, in one of
// the memory types `types` names): a block of its own when it is over half
// BLOCK_SIZE, else a range of the first shared block that holds such
// ranges and has room (so later blocks drain and can go), or of a new one:
// twice the largest of its sort alive and at least `span`, from
// MIN_BLOCK_SIZE up to BLOCK_SIZE.
@(private)
block_take :: proc(d: ^Device, kind: Memory_Kind, span: int, align := SLAB_ALIGN, images := false, types := ~u32(0)) -> (block, offset: int, range: i32, err: Error) {
	assert(span % SLAB_ALIGN == 0 && align >= SLAB_ALIGN && align & (align - 1) == 0)
	assert(!images || kind == .Gpu_Only)
	if span > BLOCK_SIZE / 2 {
		block = block_new(d, kind, span, true, images, types) or_return
		d.blocks[block].used = span
		return block, 0, -1, .None
	}
	units, a := i32(span / SLAB_ALIGN), i32(align / SLAB_ALIGN)
	want := span
	for live, i in d.block_slots.live do if live && block_holds(&d.blocks[i], kind, images, types) {
		if r, at, ok := tlsf_take(&d.blocks[i].ranges, units, a); ok {
			d.blocks[i].used += span
			return i, int(at) * SLAB_ALIGN, r, .None
		}
		want = max(want, 2 * d.blocks[i].size)
	}
	// A program that needs little holds little, and one that needs more
	// reaches BLOCK_SIZE in a few blocks.
	size := MIN_BLOCK_SIZE
	for size < want && size < BLOCK_SIZE do size *= 2
	block = block_new(d, kind, size, false, images, types) or_return
	b := &d.blocks[block]
	tlsf_init(&b.ranges, i32(size / SLAB_ALIGN), d.allocator)
	// Its first range is at 0, aligned for anything, so a block just the
	// size of `span` holds it.
	r, at, ok := tlsf_take(&b.ranges, units)
	assert(ok && at == 0)
	b.used = span
	return block, int(at) * SLAB_ALIGN, r, .None
}

// Gives back what block_take took, once nothing in flight uses it.
@(private)
block_give :: proc(d: ^Device, block: int, range: i32, span: int) {
	b := &d.blocks[block]
	if b.own {
		block_free(d, block)
		return
	}
	tlsf_give(&b.ranges, range)
	b.used -= span
	// One empty shared block of each sort stays, so slabs or textures whose
	// need rises and falls by a block don't make and free one each time:
	// when one empties while another empty one of its sort is kept, the
	// smaller of the two goes.
	if b.used == 0 {
		for live, i in d.block_slots.live do if live && i != block && d.blocks[i].used == 0 && block_holds(&d.blocks[i], b.kind, b.images, 1 << b.memory_type) {
			block_free(d, i if d.blocks[i].size < b.size else block)
			break
		}
	}
}

// Whether a shared block holds ranges of `kind` for slabs, or for textures
// in one of the memory types `types` names.
@(private)
block_holds :: proc(b: ^Block_Row, kind: Memory_Kind, images: bool, types: u32) -> bool {
	return !b.own && b.kind == kind && b.images == images && (!images || types & (1 << b.memory_type) != 0)
}

// A block; out of block slots or memory, the kept empty blocks of every
// kind go and it tries once more.
@(private)
block_new :: proc(d: ^Device, kind: Memory_Kind, size: int, own, images: bool, types: u32) -> (int, Error) {
	slot, err := block_make(d, kind, size, own, images, types)
	if err == .Full || err == .Out_Of_Memory {
		freed := false
		for live, i in d.block_slots.live do if live && !d.blocks[i].own && d.blocks[i].used == 0 {
			block_free(d, i)
			freed = true
		}
		if freed do slot, err = block_make(d, kind, size, own, images, types)
	}
	return slot, err
}

@(private)
block_make :: proc(d: ^Device, kind: Memory_Kind, size: int, own, images: bool, types: u32) -> (int, Error) {
	slot, _, ok := slots_take(&d.block_slots)
	if !ok do return 0, .Full
	b := &d.blocks[slot]
	b^ = {kind = kind, size = size, own = own, images = images}
	if err := _block_create(d, b, types); err != .None {
		_block_destroy(d, b)
		b^ = {}
		slots_give(&d.block_slots, slot)
		return 0, err
	}
	// Slabs start at SLAB_ALIGN within it, so it must start at one too:
	// drivers place buffers at least that far apart.
	assert(b.gpu % SLAB_ALIGN == 0, "a block's GPU address isn't at SLAB_ALIGN")
	return slot, .None
}

@(private)
block_free :: proc(d: ^Device, slot: int) {
	b := &d.blocks[slot]
	_block_destroy(d, b)
	tlsf_destroy(&b.ranges)
	b^ = {}
	slots_give(&d.block_slots, slot)
}

slab_gpu :: proc(d: ^Device, s: Slab) -> Gpu_Ptr {
	return d.slabs[slots_check(&d.slab_slots, u32(s))].gpu
}

// The slab's bytes as the CPU sees them; nil for Gpu_Only. Mapped for the
// slab's life.
slab_cpu :: proc(d: ^Device, s: Slab) -> []u8 {
	row := &d.slabs[slots_check(&d.slab_slots, u32(s))]
	return row.cpu[:row.size] if row.cpu != nil else nil
}

// Compiles outside the device's lock: a shader's first compile can take a
// tenth of a second (Metal compiles MSL source; it keeps what it compiled,
// so the same shader in another pipeline is quick), and other threads keep
// submitting meanwhile. The slot is taken first, so only this caller sees
// the row until the handle is returned.
pipeline_create :: proc(d: ^Device, desc: Graphics_Pipeline_Desc) -> (Graphics_Pipeline, Error) {
	for c in desc.colors do assert((!c.blend || c.format != .R32_Float) && c.format not_in FORMATS_BC, "R32_Float isn't blended, and a BC format is only sampled")
	assert(desc.depth_format == .Invalid || desc.depth_format == .D32_Float, "the depth format is D32_Float")
	slot, h, ok := 0, u32(0), false
	{
		sync.guard(&d.mutex)
		slot, h, ok = slots_take(&d.pipeline_slots)
	}
	if !ok do return 0, .Full
	d.pipelines[slot] = {samples = max(desc.samples, 1)}
	if err := _pipeline_create(d, &d.pipelines[slot], desc); err != .None {
		_pipeline_destroy(d, &d.pipelines[slot])
		sync.guard(&d.mutex)
		slots_give(&d.pipeline_slots, slot)
		return 0, err
	}
	return Graphics_Pipeline(h), .None
}

pipeline_destroy :: proc(d: ^Device, p: Graphics_Pipeline) {
	sync.guard(&d.mutex)
	slot := slots_check(&d.pipeline_slots, u32(p))
	_pipeline_destroy(d, &d.pipelines[slot])
	slots_give(&d.pipeline_slots, slot)
}

compute_pipeline_create :: proc(d: ^Device, desc: Compute_Pipeline_Desc) -> (Compute_Pipeline, Error) {
	assert(desc.group_size.x > 0 && desc.group_size.y > 0 && desc.group_size.z > 0)
	// Compiled outside the device's lock, as pipeline_create is.
	slot, h, ok := 0, u32(0), false
	{
		sync.guard(&d.mutex)
		slot, h, ok = slots_take(&d.compute_slots)
	}
	if !ok do return 0, .Full
	row := &d.computes[slot]
	row^ = {group_size = desc.group_size}
	if err := _compute_create(d, row, desc); err != .None {
		_compute_destroy(d, row)
		sync.guard(&d.mutex)
		slots_give(&d.compute_slots, slot)
		return 0, err
	}
	return Compute_Pipeline(h), .None
}

compute_pipeline_destroy :: proc(d: ^Device, p: Compute_Pipeline) {
	sync.guard(&d.mutex)
	slot := slots_check(&d.compute_slots, u32(p))
	_compute_destroy(d, &d.computes[slot])
	slots_give(&d.compute_slots, slot)
}

recorder_init :: proc(d: ^Device, r: ^Recorder) -> Error {
	r^ = {device = d, point = submitted(d)}
	return _recorder_init(r)
}

recorder_destroy :: proc(r: ^Recorder) {
	assert(r.acquired_n == 0, "a recorder that acquired a surface image must submit it")
	_recorder_destroy(r)
	r^ = {}
}

// Starts recording. What an earlier begin recorded and never submitted is
// dropped. The point its last submit returned must be done: on Vulkan,
// recording again over commands the GPU is still running can lose the
// device, and on Metal the mistake would pass unseen.
begin :: proc(r: ^Recorder) {
	assert(r.acquired_n == 0, "a recorder that acquired a surface image must submit it")
	assert(!r.has_submitted || done(r.device, r.point), "a recorder begins again once its last submit is done")
	r.bound, r.in_pass, r.timed_n, r.ticked = 0, false, 0, 0
	_begin(r)
}

pass_begin :: proc(r: ^Recorder, pass: Pass) {
	assert(!r.in_pass)
	d := r.device
	// The pass's size and samples: its first colour target's level's, or its
	// depth target's; every target has the samples.
	if c := pass.colors[0]; c.texture != 0 {
		first := &d.textures[slots_check(&d.texture_slots, u32(c.texture))]
		r.pass_width, r.pass_height = level_size(first, c.level)
		r.pass_samples = first.samples
	} else {
		first := &d.textures[slots_check(&d.texture_slots, u32(pass.depth.texture))]
		r.pass_width, r.pass_height, r.pass_samples = first.width, first.height, first.samples
	}
	for c in pass.colors {
		if c.texture == 0 do break
		tex := &d.textures[slots_check(&d.texture_slots, u32(c.texture))]
		assert(c.level < tex.levels && c.layer < max(tex.layers, 1), "no such mip level or layer")
		assert(tex.view_of == 0, "a view isn't rendered into")
		assert(tex.samples == r.pass_samples, "a pass's targets have the same samples")
		if c.resolve == 0 do continue
		into := &d.textures[slots_check(&d.texture_slots, u32(c.resolve))]
		assert(tex.samples > 1 && into.samples == 1 && .Color_Target in into.usage, "a resolve goes from a multisampled target to a one-sample colour target")
		assert(into.format == tex.format && into.width == r.pass_width && into.height == r.pass_height && into.levels == 1 && into.layers == 0, "a resolve target has its target's format and size")
		assert(into.format != .R32_Float, "R32_Float isn't resolved")
	}
	if pass.depth.texture != 0 {
		depth := &d.textures[slots_check(&d.texture_slots, u32(pass.depth.texture))]
		assert(depth.samples == r.pass_samples && depth.view_of == 0, "a pass's targets have the same samples, and aren't views")
	}
	r.pass_timed = pass.timed && d.tick_ns > 0
	assert(!r.pass_timed || r.timed_n < MAX_TIMED_PASSES, "more timed passes in one submit than MAX_TIMED_PASSES")
	r.in_pass, r.scissor_empty = true, false
	// Metal's passes are encoders, each starting with no pipeline bound.
	r.bound = 0
	_pass_begin(r, pass)
}

// Maps clip space onto `rect` for the pass's later draws, depth 0 to 1; each
// pass starts with the whole of it. Clip space stays +Y up within it.
viewport :: proc(r: ^Recorder, rect: Rect) {
	assert(r.in_pass && rect.width > 0 && rect.height > 0)
	_viewport(r, rect)
}

// Limits the pass's later draws to `rect`, clamped to the pass. Each pass
// starts with the whole of it; a rect holding no pixels drops the draws.
scissor :: proc(r: ^Recorder, rect: Rect) {
	assert(r.in_pass)
	w, h := i64(r.pass_width), i64(r.pass_height)
	x0, y0 := clamp(i64(rect.x), 0, w), clamp(i64(rect.y), 0, h)
	x1, y1 := clamp(i64(rect.x) + i64(rect.width), 0, w), clamp(i64(rect.y) + i64(rect.height), 0, h)
	r.scissor_empty = x1 <= x0 || y1 <= y0
	if !r.scissor_empty do _scissor(r, u32(x0), u32(y0), u32(x1 - x0), u32(y1 - y0))
}

pass_end :: proc(r: ^Recorder) {
	assert(r.in_pass)
	r.in_pass = false
	_pass_end(r)
	if r.pass_timed do r.timed_n += 1
}

// Draws with `args` as the push block: the caller's struct, which the
// shaders declare field for field. A zero vertex, index or instance count
// draws nothing, as Vulkan's does (Metal's validation rejects it).
draw :: proc(r: ^Recorder, p: Graphics_Pipeline, args: ^$T, vertex_count: u32, instance_count: u32 = 1, first_vertex: u32 = 0, first_instance: u32 = 0) where size_of(T) <= PUSH_SIZE {
	draw_bytes(r, p, ([^]u8)(args)[:size_of(T)], vertex_count, instance_count, first_vertex, first_instance)
}

draw_bytes :: proc(r: ^Recorder, p: Graphics_Pipeline, push: []u8, vertex_count: u32, instance_count: u32 = 1, first_vertex: u32 = 0, first_instance: u32 = 0) {
	assert(r.in_pass && len(push) <= PUSH_SIZE && len(push) % 4 == 0)
	d := r.device
	row := &d.pipelines[slots_check(&d.pipeline_slots, u32(p))]
	assert(row.samples == r.pass_samples, "the pipeline's samples aren't the pass's")
	if r.scissor_empty || vertex_count == 0 || instance_count == 0 do return
	_draw(r, row, p != r.bound, push, vertex_count, instance_count, first_vertex, first_instance)
	r.bound = p
}

// Draws index_count indices read from `index`, a pointer into a slab aligned
// to the index size. A vertex shader's gl_VertexID is the index plus
// base_vertex (GPU_LAYOUT.md).
draw_indexed :: proc(r: ^Recorder, p: Graphics_Pipeline, args: ^$T, index: Gpu_Ptr, index_type: Index_Type, index_count: u32, instance_count: u32 = 1, base_vertex: i32 = 0, first_instance: u32 = 0) where size_of(T) <= PUSH_SIZE {
	draw_indexed_bytes(r, p, ([^]u8)(args)[:size_of(T)], index, index_type, index_count, instance_count, base_vertex, first_instance)
}

draw_indexed_bytes :: proc(r: ^Recorder, p: Graphics_Pipeline, push: []u8, index: Gpu_Ptr, index_type: Index_Type, index_count: u32, instance_count: u32 = 1, base_vertex: i32 = 0, first_instance: u32 = 0) {
	assert(r.in_pass && len(push) <= PUSH_SIZE && len(push) % 4 == 0)
	d := r.device
	row := &d.pipelines[slots_check(&d.pipeline_slots, u32(p))]
	assert(row.samples == r.pass_samples, "the pipeline's samples aren't the pass's")
	if index_count == 0 || instance_count == 0 do return
	slab, offset := slab_of(d, index)
	assert(offset % int(INDEX_SIZE[index_type]) == 0, "index data must be aligned to the index size")
	assert(offset + int(index_count) * int(INDEX_SIZE[index_type]) <= slab.size, "index data runs past its slab")
	if r.scissor_empty do return
	block, at := in_block(d, slab, offset)
	_draw_indexed(r, row, p != r.bound, push, block, at, index_type, index_count, instance_count, base_vertex, first_instance)
	r.bound = p
}

// Runs groups_x by groups_y by groups_z workgroups of the compute pipeline,
// outside a pass, with `args` as the push block. A zero count runs nothing,
// as Vulkan's does (Metal's validation rejects it).
dispatch :: proc(r: ^Recorder, p: Compute_Pipeline, args: ^$T, groups_x: u32, groups_y: u32 = 1, groups_z: u32 = 1) where size_of(T) <= PUSH_SIZE {
	dispatch_bytes(r, p, ([^]u8)(args)[:size_of(T)], groups_x, groups_y, groups_z)
}

dispatch_bytes :: proc(r: ^Recorder, p: Compute_Pipeline, push: []u8, groups_x: u32, groups_y: u32 = 1, groups_z: u32 = 1) {
	assert(!r.in_pass && len(push) <= PUSH_SIZE && len(push) % 4 == 0)
	d := r.device
	row := &d.computes[slots_check(&d.compute_slots, u32(p))]
	if groups_x == 0 || groups_y == 0 || groups_z == 0 do return
	_dispatch(r, row, push, {groups_x, groups_y, groups_z})
}

// Orders work: what `before`'s stages did earlier, in this recorder or in
// any submit before this one was recorded, finishes and its writes are
// visible before `after`'s stages run anything recorded after it. gpu
// tracks nothing, so reads through tables and pointers are ordered only by
// barriers.
barrier :: proc(r: ^Recorder, before, after: Stages) {
	assert(!r.in_pass)
	_barrier(r, before, after)
}

// Copies `src` to a region of `dst`, by default the whole of level 0, rows
// packed tightly: an upload, from a Cpu_Write slab the caller filled. `dst`
// isn't a surface's image.
copy_buffer_to_texture :: proc(r: ^Recorder, src: Gpu_Ptr, dst: Texture, region := Texture_Region{}) {
	assert(!r.in_pass)
	d := r.device
	tex := &d.textures[slots_check(&d.texture_slots, u32(dst))]
	assert(tex.surface == .None, "a surface's image isn't copied into: a pass draws to it")
	slab, offset := slab_of(d, src)
	whole := copy_region(tex, slab, offset, region)
	block, at := in_block(d, slab, offset)
	_copy_buffer_to_texture(r, block, at, tex, whole)
}

// Copies a region of `src`, by default the whole of level 0, to `dst`, rows
// packed tightly.
copy_texture_to_buffer :: proc(r: ^Recorder, src: Texture, dst: Gpu_Ptr, region := Texture_Region{}) {
	assert(!r.in_pass)
	d := r.device
	tex := &d.textures[slots_check(&d.texture_slots, u32(src))]
	assert(tex.surface != .Window, "only a headless surface's image is copied from")
	slab, offset := slab_of(d, dst)
	whole := copy_region(tex, slab, offset, region)
	block, at := in_block(d, slab, offset)
	_copy_texture_to_buffer(r, tex, block, at, whole)
}

// Copies a region of `src` into `dst`, same-sized, at `at`'s level, layer
// and corner (its size is the source region's): textures of one format,
// one sample, neither a view nor a window's image. ovg copies a layer's
// texture into its target, o3d its light into its reflection and snapshot.
copy_texture_to_texture :: proc(r: ^Recorder, src: Texture, dst: Texture, region := Texture_Region{}, at := Texture_Region{}) {
	assert(!r.in_pass)
	d := r.device
	from := &d.textures[slots_check(&d.texture_slots, u32(src))]
	into := &d.textures[slots_check(&d.texture_slots, u32(dst))]
	assert(from.format == into.format, "a texture copy keeps its format")
	assert(from.surface != .Window, "only a headless surface's image is copied from")
	assert(into.surface == .None, "a surface's image isn't copied into: a pass draws to it")
	whole := texture_region(from, region)
	at := at
	at.width, at.height = whole.width, whole.height
	_ = texture_region(into, at)
	_copy_texture_to_texture(r, from, whole, into, at)
}

// Copies `size` bytes from `src` to `dst`, within their slabs, each
// aligned to 4 (Metal's rule on macOS) and not overlapping.
copy_buffer_to_buffer :: proc(r: ^Recorder, src: Gpu_Ptr, dst: Gpu_Ptr, size: int) {
	assert(!r.in_pass && size > 0 && size % 4 == 0)
	d := r.device
	from, from_at := slab_of(d, src)
	into, into_at := slab_of(d, dst)
	assert(from_at % 4 == 0 && into_at % 4 == 0, "buffer copies are aligned to 4")
	assert(from_at + size <= from.size && into_at + size <= into.size, "a buffer copy runs past its slab")
	assert(from != into || from_at + size <= into_at || into_at + size <= from_at, "a buffer copy overlaps itself")
	from_block, from_in := in_block(d, from, from_at)
	into_block, into_in := in_block(d, into, into_at)
	_copy_buffer_to_buffer(r, from_block, from_in, into_block, into_in, size)
}

// A region with a zero size made the whole level, checked against the
// texture.
@(private)
texture_region :: proc(tex: ^Texture_Row, region: Texture_Region) -> Texture_Region {
	assert(region.level < tex.levels && region.layer < max(tex.layers, 1), "no such mip level or layer")
	assert(tex.samples == 1 && tex.view_of == 0, "a multisampled texture or a view isn't copied")
	w, h := level_size(tex, region.level)
	region := region
	if region.width == 0 && region.height == 0 do region.width, region.height = w, h
	assert(region.width > 0 && region.height > 0 && u64(region.x) + u64(region.width) <= u64(w) && u64(region.y) + u64(region.height) <= u64(h), "region outside the level")
	return region
}

// A copy's region with a zero size made the whole level, checked against
// the texture and the slab.
@(private)
copy_region :: proc(tex: ^Texture_Row, slab: ^Slab_Row, offset: int, region: Texture_Region) -> Texture_Region {
	whole := texture_region(tex, region)
	size := int(FORMAT_SIZE[tex.format])
	assert(offset % size == 0, "texture data must be aligned to its texel size")
	assert(offset + int(whole.width) * int(whole.height) * size <= slab.size, "texture data runs past its slab")
	return whole
}

// The levels a full mip chain of a size has.
level_count :: proc(width, height: u32) -> u32 {
	n: u32 = 1
	for s := max(width, height); s > 1; s >>= 1 do n += 1
	return n
}

// A mip level's size: each half the one before, rounded down, at least 1.
@(private)
level_size :: proc(tex: ^Texture_Row, level: u32) -> (width, height: u32) {
	return max(tex.width >> level, 1), max(tex.height >> level, 1)
}

// Submits what `r` recorded, presents the surface images it acquired, and
// returns the point the work reaches when done.
submit :: proc(r: ^Recorder) -> Timeline {
	assert(!r.in_pass)
	d := r.device
	sync.guard(&d.mutex)
	d.timeline += 1
	for s in r.acquired[:r.acquired_n] do d.surfaces[slots_check(&d.surface_slots, u32(s))].frames += 1
	_submit(r, d.timeline)
	for s in r.acquired[:r.acquired_n] do d.surfaces[slots_check(&d.surface_slots, u32(s))].pending = false
	r.acquired_n = 0
	r.ticked = r.timed_n
	r.point, r.has_submitted = Timeline(d.timeline), true
	return r.point
}

// The GPU's clock at the start and at the end of each timed pass in the
// recorder's last submit, in the order recorded, in ticks of Device.tick_ns.
// Read once that submit's point is done, and before the recorder begins
// again: the recorder keeps them until then. Writes at most len(out) and
// returns how many.
pass_ticks :: proc(r: ^Recorder, out: [][2]u64) -> int {
	n := min(r.ticked, len(out))
	if n == 0 do return 0
	assert(done(r.device, r.point), "a recorder's pass ticks are read once its last submit is done")
	_pass_ticks(r, out[:n])
	return n
}

// The point the device's newest submit returned: a texture another thread
// may have sampled is free once it is done.
submitted :: proc(d: ^Device) -> Timeline {
	sync.guard(&d.mutex)
	return Timeline(d.timeline)
}

surface_create :: proc(d: ^Device, desc: Surface_Desc) -> (Surface, Error) {
	sync.guard(&d.mutex)
	slot, h, ok := slots_take(&d.surface_slots)
	if !ok do return 0, .Full
	tslot, th, tok := slots_take(&d.texture_slots)
	if !tok {
		slots_give(&d.surface_slots, slot)
		return 0, .Full
	}
	row := &d.surfaces[slot]
	row^ = {texture = Texture(th), headless = desc.display == nil && desc.surface == nil, latency = max(desc.latency, 1)}
	d.textures[tslot] = {}
	if err := _surface_create(d, row, desc); err != .None {
		_surface_destroy(d, row)
		slots_give(&d.texture_slots, tslot)
		slots_give(&d.surface_slots, slot)
		return 0, err
	}
	// A colour target, which a multisampled pass can resolve into.
	d.textures[tslot].format, d.textures[tslot].levels, d.textures[tslot].samples, d.textures[tslot].usage = row.format, 1, 1, {.Color_Target}
	d.textures[tslot].surface = .Headless if row.headless else .Window
	return Surface(h), .None
}

// Frees a surface and its images. The caller first waits for every point
// that presented to it.
surface_destroy :: proc(d: ^Device, s: Surface) {
	sync.guard(&d.mutex)
	surface_free(d, slots_check(&d.surface_slots, u32(s)))
}

@(private)
surface_free :: proc(d: ^Device, slot: int) {
	row := &d.surfaces[slot]
	_surface_destroy(d, row)
	tslot := slots_check(&d.texture_slots, u32(row.texture))
	d.textures[tslot] = {}
	slots_give(&d.texture_slots, tslot)
	slots_give(&d.surface_slots, slot)
}

// Waits until at most the surface's `latency` frames are still waiting to be
// shown, or `timeout` passes (nil for no limit): false on timeout. A frame drawn after it
// starts no more than that many frames behind the display, so call it before
// reading the input the frame shows: at full rate that input is shown about
// latency + 1 refreshes later, those frames' and its own. A hidden, minimized or occluded window
// may never show a frame: pass a timeout, such as two refreshes. A frame
// drawn inside a live resize (window/'s on_paint) skips the wait, as the
// system paces those itself and may hold a frame until the resize settles.
// acquire still never blocks on Vulkan. Where Vulkan has no present wait
// (VK_KHR_present_wait) it waits for nothing, and FIFO paces alone. Don't
// call it while another thread acquires from or destroys the same surface:
// either can replace what it waits on.
surface_wait :: proc(d: ^Device, s: Surface, timeout: Maybe(time.Duration)) -> bool {
	row: ^Surface_Row
	frame: u64
	{
		sync.guard(&d.mutex)
		row = &d.surfaces[slots_check(&d.surface_slots, u32(s))]
		if row.frames <= u64(row.latency) do return true
		frame = row.frames - u64(row.latency)
	}
	return _surface_wait(d, row, frame, wait_ns(timeout))
}

// The format of the surface's images, for the pipelines that draw to them.
surface_format :: proc(d: ^Device, s: Surface) -> Format {
	return d.surfaces[slots_check(&d.surface_slots, u32(s))].format
}

// Takes the surface's next image as a colour target of width x height
// pixels, making the images again when the size asked for changes. Where the
// surface sets the size itself (a Win32 window's client area, some headless
// surfaces) the image has that size instead: texture_size gives it. On Vulkan it never
// blocks: false means no image is ready (a hidden or occluded window, or one
// being resized) and the frame is skipped. On Metal it can wait up to a
// second for a drawable (CAMetalLayer.nextDrawable), letting other threads
// use the device meanwhile. The texture is valid until submit, which
// presents it. One surface is acquired at most once per submit, and by one
// thread at a time, which also waits on it (surface_wait) and destroys it.
// Only a headless surface's images can be copied from: a window's keep the
// compression a copy source would cost.
acquire :: proc(r: ^Recorder, s: Surface, width, height: u32) -> (Texture, bool) {
	assert(!r.in_pass && r.acquired_n < MAX_ACQUIRED && width > 0 && height > 0)
	d := r.device
	sync.guard(&d.mutex)
	row := &d.surfaces[slots_check(&d.surface_slots, u32(s))]
	assert(!row.pending, "the surface is already acquired and not yet submitted")
	tex := &d.textures[slots_check(&d.texture_slots, u32(row.texture))]
	image, ok := _acquire(r, row, tex, width, height)
	if !ok do return 0, false
	row.pending = true
	r.acquired[r.acquired_n], r.images[r.acquired_n] = s, image
	r.acquired_n += 1
	return row.texture, true
}

// Waits until `t` is done, or the timeout passes; false on timeout, and
// false at once on a lost device, whose work is never done.
wait :: proc(d: ^Device, t: Timeline, timeout: Maybe(time.Duration) = nil) -> bool {
	return t == 0 || (!_lost(d) && _wait(d, u64(t), wait_ns(timeout)) && !_lost(d))
}

// Whether the device has failed: the GPU faulted or hung on submitted work
// (Metal runs none of that queue's work after), or the driver lost the
// device (Vulkan). No point submitted is done from then on, so wait and done
// return false, and a wait that was blocked returns. Destroy the device;
// what it made can't be used.
lost :: proc(d: ^Device) -> bool {
	return _lost(d)
}

// A wait as the backends' own calls take it: nanoseconds, and the largest
// count for no limit.
@(private)
wait_ns :: proc(timeout: Maybe(time.Duration)) -> u64 {
	limit, timed := timeout.?
	return u64(max(limit, 0)) if timed else max(u64)
}

done :: proc(d: ^Device, t: Timeline) -> bool {
	return t == 0 || (!_lost(d) && _completed(d) >= u64(t))
}

texture_size :: proc(d: ^Device, t: Texture) -> (width, height: u32) {
	row := &d.textures[slots_check(&d.texture_slots, u32(t))]
	return row.width, row.height
}

slots_init :: proc(s: ^Slots, n: int, allocator := context.allocator) {
	s.gen = make([]u16, n, allocator)
	s.live = make([]bool, n, allocator)
	s.free = make([]u16, n, allocator)
	// Generations start at 1 and skip 0 on wrapping, so no live handle has
	// generation 0. Slot 0 is never handed out; the lowest slots come first.
	for &g in s.gen do g = 1
	for i in 1 ..< n do s.free[n - 1 - i] = u16(i)
	s.top = n - 1
}

slots_destroy :: proc(s: ^Slots, allocator := context.allocator) {
	delete(s.gen, allocator)
	delete(s.live, allocator)
	delete(s.free, allocator)
}

slots_take :: proc(s: ^Slots) -> (slot: int, handle: u32, ok: bool) {
	if s.top == 0 do return 0, 0, false
	s.top -= 1
	slot = int(s.free[s.top])
	s.live[slot] = true
	return slot, u32(slot) | u32(s.gen[slot]) << 16, true
}

slots_give :: proc(s: ^Slots, slot: int) {
	s.live[slot] = false
	s.gen[slot] += 1
	if s.gen[slot] == 0 do s.gen[slot] = 1
	s.free[s.top] = u16(slot)
	s.top += 1
}

// The slot of a live handle; a stale or zero handle is a caller's bug.
slots_check :: proc(s: ^Slots, handle: u32) -> int {
	slot := int(handle & 0xFFFF)
	assert(slot != 0 && slot < len(s.gen) && s.live[slot] && s.gen[slot] == u16(handle >> 16), "stale or invalid handle")
	return slot
}

// The slab a pointer falls in, and its offset there.
slab_of :: proc(d: ^Device, p: Gpu_Ptr) -> (^Slab_Row, int) {
	row, offset, found := slab_find(d, p)
	assert(found, "pointer outside every slab")
	return row, offset
}

// A binary search of the live slabs in address order, under the lock:
// another thread may be making or freeing one.
slab_find :: proc(d: ^Device, p: Gpu_Ptr) -> (row: ^Slab_Row, offset: int, found: bool) {
	sync.guard(&d.mutex)
	lo, hi := 0, len(d.by_address)
	for lo < hi {
		mid := (lo + hi) / 2
		if d.slabs[d.by_address[mid]].gpu <= p do lo = mid + 1
		else do hi = mid
	}
	if lo == 0 do return nil, 0, false
	r := &d.slabs[d.by_address[lo - 1]]
	if p >= r.gpu + Gpu_Ptr(r.size) do return nil, 0, false
	return r, int(p - r.gpu), true
}

// The block a slab is in, and where `offset` into the slab is in it.
@(private)
in_block :: proc(d: ^Device, slab: ^Slab_Row, offset: int) -> (^Block_Row, int) {
	return &d.blocks[slab.block], slab.offset + offset
}
