// The Metal 3 backend, after Apple's Metal documentation
// (https://developer.apple.com/documentation/metal) and the Metal Shading
// Language Specification, version 3.0.
//
// - Every block is in one residency set on the queue (macOS 15), so memory
//   reached only through a pointer or a table is resident. A block of
//   textures is a placement heap, each texture placed at its range
//   (block_take); the zeros are a texture of their own.
// - The timeline is one MTLSharedEvent: each command buffer signals its point.
// - Clip space is Metal's own +Y up (GPU_LAYOUT.md), so nothing flips.
// - Metal orders encoders that name the same tracked buffer, but textures
//   are untracked (their heaps are), and reads through the tables or
//   pointers never are, so a barrier is the caller's:
//   each encoder updates a fence of its own when done, and every encoder
//   after a barrier waits for the fences of the encoders between the barrier
//   before and it: a pass at its fragment stage, and at its vertex stage only
//   for what the last barrier naming Vertex waited for, so on a tile GPU a
//   pass's vertex work overlaps the fragment work before it. A compute ->
//   compute barrier with the open compute encoder the only one since the
//   last is a memory barrier inside it, which stays open. Each submit ends with an empty encoder that waits for all
//   of its command buffer's fences and for the submit before's tail, then
//   updates a tail fence of its own; across command buffers a barrier waits
//   for the last tail submitted before it was recorded, on the GPU, not for
//   whole command buffers. A tail fence is reused only once every command
//   buffer that updates or waits for it is done.
// - The tables (GPU_LAYOUT.md): [[buffer(1)]] is the Tables header, every
//   field the address of one MTLResourceID per texture slot, sampled or
//   stored, and [[buffer(2)]] the MAX_SAMPLERS samplers' IDs; each pass binds
//   both for both stages, and each compute encoder for its kernels.
// - Compute encoders dispatch concurrently, as Vulkan does: dispatches with
//   no barrier between them may overlap.
// - Objects Metal hands out autoreleased are retained while gpu holds them,
//   so no caller needs an autorelease pool.
package gpu

import "base:intrinsics"
import "core:fmt"
import "core:slice"
import "core:sync"
import CG "core:sys/darwin/CoreGraphics"
import "core:time"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"
import CA "vendor:darwin/QuartzCore"

Device_Backend :: struct {
	mtl:          ^MTL.Device,
	queue:        ^MTL.CommandQueue,
	event:        ^MTL.SharedEvent,
	// Every command buffer's completed handler, which notes one that failed.
	completed:    ^Completed,
	residency:    ^MTL.ResidencySet,
	ids:          ^MTL.Buffer, // an MTLResourceID per texture slot
	tables:       ^MTL.Buffer, // the Tables header: ten pointers to ids
	sampler_ids:  ^MTL.Buffer,
	samplers:     [MAX_SAMPLERS]^MTL.SamplerState,
	// The timestamp counters, where passes can sample them; nil: none.
	timestamps:   ^MTL.CounterSet,
	name_storage: [256]u8,
	// The last submit's tail fence (_submit), which follows every submit
	// before it; nil before the first. Tail fences are reused once `busy`,
	// the last point that updates or waits for one, is done.
	tail:         ^MTL.Fence,
	tails:        [dynamic]Tail_Fence,
}

Tail_Fence :: struct {
	fence: ^MTL.Fence,
	busy:  u64,
}


// GPU_LAYOUT.md's Tables struct: ten typed views, one address.
TABLE_VIEWS :: 10

Texture_Backend :: struct {
	texture: ^MTL.Texture,
}

Block_Backend :: struct {
	buffer: ^MTL.Buffer, // a block of slabs
	heap:   ^MTL.Heap, // a block of textures: a placement heap, nothing over it
}

Pipeline_Backend :: struct {
	pipeline: ^MTL.RenderPipelineState,
	depth:    ^MTL.DepthStencilState, // nil without a depth target
	// Encoder state on Metal, set with the pipeline.
	cull:     MTL.CullMode,
	winding:  MTL.Winding,
}

Compute_Backend :: struct {
	pipeline: ^MTL.ComputePipelineState,
}

Recorder_Backend :: struct {
	cmd:       ^MTL.CommandBuffer,
	render:    ^MTL.RenderCommandEncoder,
	// Copies share one blit encoder, and dispatches one compute encoder, until
	// a pass, a barrier, the other kind or the submit.
	blit:      ^MTL.BlitCommandEncoder,
	compute:   ^MTL.ComputeCommandEncoder,
	// Fences, made as needed and reused from each begin (once the last
	// submit is done): fences[:used] were updated by this command buffer's
	// encoders, fences[epoch:used] since the last barrier, and each new
	// encoder waits for fences[wait_from:wait_to] and for tail_wait, the
	// device's tail fence when the last barrier found one newer than `tail`,
	// the last this command buffer waits for.
	fences:    [dynamic]^MTL.Fence,
	used:      int,
	epoch:     int,
	wait_from: int,
	wait_to:   int,
	tail:      ^MTL.Fence,
	tail_wait: ^MTL.Fence,
	// What a pass's vertex stage waits for: the fences (and tail) the last
	// barrier naming Vertex waited for, which follow everything before them.
	// Its fragment stage waits for fences[wait_from:wait_to], so a pass's
	// vertex work can overlap the passes before it.
	v_from:    int,
	v_to:      int,
	v_tail:    ^MTL.Fence,
	// Every tail fence this command buffer waits for, kept from reuse until
	// its point is done: a recorder that waited for one tail and then a
	// newer one still waits for both.
	tails:     [dynamic]^MTL.Fence,
	// Three timestamps per timed pass, made with the first one: its vertex
	// stage's start and end, and its fragment stage's end.
	counters:  ^MTL.CounterSampleBuffer,
}

MTL_FORMAT := [Format]MTL.PixelFormat {
	.Invalid      = .Invalid,
	.RGBA8_Unorm  = .RGBA8Unorm,
	.BGRA8_Unorm  = .BGRA8Unorm,
	.R8_Unorm     = .R8Unorm,
	.R16_Float    = .R16Float,
	.RG16_Float   = .RG16Float,
	.RGBA16_Float = .RGBA16Float,
	.R16_Unorm    = .R16Unorm,
	.R32_Float    = .R32Float,
	.D32_Float    = .Depth32Float,
	.BC1_Unorm    = .BC1_RGBA,
	.BC4_Unorm    = .BC4_RUnorm,
	.BC5_Unorm    = .BC5_RGUnorm,
	.BC6H_UFloat  = .BC6H_RGBUfloat,
	.BC7_Unorm    = .BC7_RGBAUnorm,
}

MTL_BLEND := [Blend_Factor]MTL.BlendFactor {
	.Zero                = .Zero,
	.One                 = .One,
	.Src_Color           = .SourceColor,
	.One_Minus_Src_Color = .OneMinusSourceColor,
	.Dst_Color           = .DestinationColor,
	.One_Minus_Dst_Color = .OneMinusDestinationColor,
	.Src_Alpha           = .SourceAlpha,
	.One_Minus_Src_Alpha = .OneMinusSourceAlpha,
	.Dst_Alpha           = .DestinationAlpha,
	.One_Minus_Dst_Alpha = .OneMinusDestinationAlpha,
	.Src_Alpha_Saturate  = .SourceAlphaSaturated,
}

MTL_COMPARE := [Compare]MTL.CompareFunction {
	.Always        = .Always,
	.Greater       = .Greater,
	.Greater_Equal = .GreaterEqual,
}

MTL_INDEX := [Index_Type]MTL.IndexType {
	.U16 = .UInt16,
	.U32 = .UInt32,
}

MTL_LOAD := [Load]MTL.LoadAction {
	.Load      = .Load,
	.Clear     = .Clear,
	.Dont_Care = .DontCare,
}

// A CAMetalLayer, on the window's NSView or in no view. The view gets it with
// two plain messages (setLayer:, setWantsLayer:), so gpu links no AppKit.
Surface_Backend :: struct {
	layer:         ^CA.MetalLayer,
	view:          ^NS.Object, // the NSView it sits on; nil when headless
	drawable:      ^CA.MetalDrawable, // this frame's, retained until submit
	width, height: u32,
	scale:         f64, // the layer's contentsScale, its window's backing scale
	presented:     ^Presented, // the surface's reference
}

// A surface's presented handler: an Objective-C block, after Clang's Block
// ABI (https://clang.llvm.org/docs/Block-ABI-Apple.html), holding the count
// it keeps. The surface copies it from the stack to the heap, and each
// drawable copies it again, which only adds a reference: a drawable shown
// after its surface or device is gone counts into live memory, and the last
// reference frees it.
@(private)
Presented :: struct {
	isa:          ^intrinsics.objc_class,
	flags:        i32,
	reserved:     i32,
	invoke:       proc "c" (self: ^Presented, drawable: ^MTL.Drawable),
	descriptor:   ^Block_Descriptor,
	// Drawables shown, counted by invoke, which then wakes whoever waits on
	// `shown`: a sequence number, so a wake nobody waited for leaves nothing
	// behind.
	shown_frames: u64,
	shown:        sync.Futex,
}

@(private)
Block_Descriptor :: struct {
	reserved, size: uint,
}

@(private = "file")
presented_descriptor := Block_Descriptor {
	size = size_of(Presented),
}

// The block every command buffer calls when it completes. One that ended
// in an error (a GPU fault or hang) never signals its point, and Metal runs
// none of the queue's work after it: the block marks the device lost and
// raises the event past every point, so whoever waits on one returns. It
// holds the event itself, as a command buffer can complete after the device
// is destroyed.
@(private)
Completed :: struct {
	isa:        ^intrinsics.objc_class,
	flags:      i32,
	reserved:   i32,
	invoke:     proc "c" (self: ^Completed, cmd: ^MTL.CommandBuffer),
	descriptor: ^Completed_Descriptor,
	event:      ^MTL.SharedEvent,
	lost:       bool, // atomic
}

@(private)
Completed_Descriptor :: struct {
	reserved, size: uint,
	copy:           proc "c" (dst, src: ^Completed),
	dispose:        proc "c" (block: ^Completed),
}

// The block has copy and dispose helpers (BLOCK_HAS_COPY_DISPOSE).
@(private = "file")
BLOCK_HAS_HELPERS :: i32(1 << 25)

@(private = "file")
completed_descriptor := Completed_Descriptor {
	size = size_of(Completed),
	copy = proc "c" (dst, src: ^Completed) {
		dst.event->retain()
	},
	dispose = proc "c" (block: ^Completed) {
		block.event->release()
	},
}

@(private)
completed_fail :: proc "c" (self: ^Completed) {
	intrinsics.atomic_store(&self.lost, true)
	self.event->setSignaledValue(max(u64))
}

_lost :: proc(d: ^Device) -> bool {
	return d.completed != nil && intrinsics.atomic_load(&d.completed.lost)
}

_device_init :: proc(d: ^Device, desc: Device_Desc) -> Error {
	pool := NS.scoped_autoreleasepool()
	_ = pool
	d.mtl = MTL.CreateSystemDefaultDevice()
	if d.mtl == nil do return .No_Device
	if !d.mtl->supportsFamily(.Metal3) {
		d.missing = "Metal3"
		return .Missing_Feature
	}
	name := d.mtl->name()->odinString()
	n := copy(d.name_storage[:], name)
	d.name = string(d.name_storage[:n])
	rsd := MTL.ResidencySetDescriptor.alloc()->init()
	defer rsd->release()
	set, err := d.mtl->newResidencySetWithDescriptor(rsd)
	if set == nil {
		_ = err
		d.missing = "MTLResidencySet (macOS 15)"
		return .Missing_Feature
	}
	d.residency = set
	d.queue = d.mtl->newCommandQueue()
	d.queue->addResidencySet(d.residency)
	d.event = d.mtl->newSharedEvent()
	stack := Completed {
		isa = &NS._NSConcreteStackBlock,
		flags = BLOCK_HAS_HELPERS,
		invoke = proc "c" (self: ^Completed, cmd: ^MTL.CommandBuffer) {
			if cmd->status() == .Error do completed_fail(self)
		},
		descriptor = &completed_descriptor,
		event = d.event,
	}
	d.completed = (^Completed)(intrinsics.objc_send(^NS.Object, (^NS.Object)(&stack), "copy"))
	if d.completed == nil do return .Out_Of_Memory
	d.present_wait = true
	// Timestamps at a pass's stage boundaries, after Apple's "Converting GPU
	// timestamps into CPU time": the CPU's clock counts nanoseconds, and
	// both clocks sampled twice, here and after the tables, give the GPU's
	// tick. Apple GPUs keep the CPU's clock (1 ns); others vary theirs, so
	// there it is the tick at the start.
	cpu, gpu: [2]MTL.Timestamp
	if d.mtl->supportsCounterSampling(.AtStageBoundary) {
		sets := d.mtl->counterSets()
		for i in 0 ..< sets->count() {
			counters := (^MTL.CounterSet)(sets->objectAtIndex(i))
			if counters->name()->isEqualToString(MTL.CommonCounterSetTimestamp) {
				d.timestamps = counters
				counters->retain()
			}
		}
	}
	if d.timestamps != nil do d.mtl->sampleTimestamps(&cpu[0], &gpu[0])
	terr := tables_init(d)
	if d.timestamps != nil {
		d.mtl->sampleTimestamps(&cpu[1], &gpu[1])
		// A millisecond apart at least.
		if cpu[1] - cpu[0] < 1_000_000 {
			time.sleep(time.Duration(1_000_000 - (cpu[1] - cpu[0])))
			d.mtl->sampleTimestamps(&cpu[1], &gpu[1])
		}
		if gpu[1] > gpu[0] do d.tick_ns = f64(cpu[1] - cpu[0]) / f64(gpu[1] - gpu[0])
	}
	return terr
}

// Slot 0's texture of zeros in every texture entry, the Tables header, and
// the samplers. All three buffers are resident with the rest.
@(private = "file")
tables_init :: proc(d: ^Device) -> Error {
	n := NS.UInteger(len(d.textures))
	d.ids = d.mtl->newBufferWithLength(n * size_of(MTL.ResourceID), {})
	d.tables = d.mtl->newBufferWithLength(TABLE_VIEWS * size_of(u64), {})
	d.sampler_ids = d.mtl->newBufferWithLength(MAX_SAMPLERS * size_of(MTL.ResourceID), {})
	if d.ids == nil || d.tables == nil || d.sampler_ids == nil do return .Out_Of_Memory
	for b in ([3]^MTL.Buffer{d.ids, d.tables, d.sampler_ids}) do d.residency->addAllocation((^MTL.Allocation)(b))
	header := ([^]u64)(d.tables->contents())[:TABLE_VIEWS]
	for &field in header do field = u64(d.ids->gpuAddress())

	// A shared texture, so the CPU writes its zeros.
	td := MTL.TextureDescriptor.alloc()->init()
	defer td->release()
	td->setTextureType(._2D)
	td->setPixelFormat(.RGBA8Unorm)
	td->setWidth(1)
	td->setHeight(1)
	td->setUsage({.ShaderRead})
	td->setStorageMode(.Shared)
	zero := &d.textures[0]
	zero^ = {width = 1, height = 1, format = .RGBA8_Unorm, usage = {.Sampled}, levels = 1}
	zero.texture = d.mtl->newTextureWithDescriptor(td)
	if zero.texture == nil do return .Out_Of_Memory
	texel: [4]u8
	zero.texture->replaceRegion(MTL.Region{{0, 0, 0}, {1, 1, 1}}, 0, &texel, 4)
	d.residency->addAllocation((^MTL.Allocation)(zero.texture))
	ids := ([^]MTL.ResourceID)(d.ids->contents())[:n]
	for &id in ids do id = zero.texture->gpuResourceID()

	sampler_ids := ([^]MTL.ResourceID)(d.sampler_ids->contents())[:MAX_SAMPLERS]
	for &smp, i in d.samplers {
		desc := sampler_desc(i)
		filter := MTL.SamplerMinMagFilter.Linear if desc.filter == .Linear else MTL.SamplerMinMagFilter.Nearest
		address := [Address]MTL.SamplerAddressMode {
			.Clamp  = .ClampToEdge,
			.Repeat = .Repeat,
		}
		sd := MTL.SamplerDescriptor.alloc()->init()
		defer sd->release()
		sd->setMinFilter(filter)
		sd->setMagFilter(filter)
		sd->setMipFilter(.Linear)
		sd->setSAddressMode(address[desc.address_u])
		sd->setTAddressMode(address[desc.address_v])
		sd->setRAddressMode(.ClampToEdge)
		sd->setSupportArgumentBuffers(true)
		smp = d.mtl->newSamplerStateWithDescriptor(sd)
		if smp == nil do return .Out_Of_Memory
		sampler_ids[i] = smp->gpuResourceID()
	}
	d.residency->commit()
	return .None
}

// Points a texture slot's table entry at a texture. Called with d.mutex
// held: the caller isn't using the slot in work still in flight.
_table_set :: proc(d: ^Device, slot: int, row: ^Texture_Row) {
	([^]MTL.ResourceID)(d.ids->contents())[slot] = row.texture->gpuResourceID()
}

_device_wait_idle :: proc(d: ^Device) {
	if d.event != nil do d.event->waitUntilSignaledValue(d.timeline, max(u64))
}

_device_destroy :: proc(d: ^Device) {
	for smp in d.samplers do if smp != nil do smp->release()
	for b in ([3]^MTL.Buffer{d.ids, d.tables, d.sampler_ids}) do if b != nil do b->release()
	if d.timestamps != nil do d.timestamps->release()
	for t in d.tails do t.fence->release()
	delete(d.tails)
	if d.completed != nil do (^NS.Object)(d.completed)->release()
	if d.event != nil do d.event->release()
	if d.queue != nil do d.queue->release()
	if d.residency != nil do d.residency->release()
	if d.mtl != nil do d.mtl->release()
}

// A texture of `desc` in a heap: private and untracked. The caller releases it.
@(private = "file")
texture_descriptor :: proc(desc: Texture_Desc) -> ^MTL.TextureDescriptor {
	td := MTL.TextureDescriptor.alloc()->init()
	td->setTextureType(._2DMultisample if desc.samples > 1 else ._2DArray if desc.layers > 0 else ._2D)
	td->setSampleCount(NS.UInteger(desc.samples))
	td->setArrayLength(NS.UInteger(max(desc.layers, 1)))
	td->setPixelFormat(MTL_FORMAT[desc.format])
	td->setWidth(NS.UInteger(desc.width))
	td->setHeight(NS.UInteger(desc.height))
	td->setMipmapLevelCount(NS.UInteger(desc.levels))
	usage := MTL.TextureUsage{}
	if .Color_Target in desc.usage || .Depth_Target in desc.usage do usage += {.RenderTarget}
	if .Sampled in desc.usage do usage += {.ShaderRead}
	// A writeonly uimage2D is read through a read_write view (GPU_LAYOUT.md).
	if .Storage in desc.usage do usage += {.ShaderRead, .ShaderWrite}
	td->setUsage(usage)
	td->setStorageMode(.Private)
	td->setHazardTrackingMode(.Untracked)
	return td
}

_texture_create :: proc(d: ^Device, row: ^Texture_Row, desc: Texture_Desc) -> Error {
	td := texture_descriptor(desc)
	defer td->release()
	// Its memory is a range of a block of textures (a placement heap, which
	// is resident), at the texture's alignment.
	sa := d.mtl->heapTextureSizeAndAlignWithDescriptor(td)
	align := max(int(sa.align), SLAB_ALIGN)
	span := (int(sa.size) + align - 1) &~ (align - 1)
	block, offset, range := block_take(d, .Gpu_Only, span, align, true) or_return
	row.block, row.range, row.span = block, range, span
	row.texture = d.blocks[block].heap->newTextureWithDescriptor(td, NS.UInteger(offset))
	return .None if row.texture != nil else .Out_Of_Memory
}

// Every texture goes in any heap: one memory type.
_texture_types :: proc(d: ^Device) -> u32 {
	return 1
}

_texture_size_align :: proc(d: ^Device, desc: Texture_Desc) -> (size, align: int, err: Error) {
	td := texture_descriptor(desc)
	defer td->release()
	sa := d.mtl->heapTextureSizeAndAlignWithDescriptor(td)
	return int(sa.size), int(sa.align), .None
}

// In a heap's placement heap, resident with it, at the caller's offset.
_texture_place :: proc(d: ^Device, row: ^Texture_Row, desc: Texture_Desc, heap: ^Block_Row, offset: int) -> Error {
	td := texture_descriptor(desc)
	defer td->release()
	sa := d.mtl->heapTextureSizeAndAlignWithDescriptor(td)
	assert(offset >= 0 && offset % int(sa.align) == 0 && int(sa.size) <= heap.size - offset, "a placed texture is at its alignment, inside its heap")
	row.texture = heap.heap->newTextureWithDescriptor(td, NS.UInteger(offset))
	return .None if row.texture != nil else .Out_Of_Memory
}

// Metal has no layouts: a placed texture's contents are undefined until
// written, and the caller's barriers order it after the bytes' earlier use.
_texture_init :: proc(r: ^Recorder, slot: int) {}

// A view of one level of `of`, every layer. It shares `of`'s memory, in a
// resident heap, but Metal's shader validation counts a view of a heap's
// texture resident only when the view is in the residency set itself.
_texture_view :: proc(d: ^Device, row: ^Texture_Row, of: ^Texture_Row, level: u32) -> Error {
	layers := NS.UInteger(max(of.layers, 1))
	row.texture = of.texture->newTextureViewWithPixelFormat(MTL_FORMAT[of.format], ._2DArray if of.layers > 0 else ._2D, {NS.UInteger(level), 1}, {0, layers})
	if row.texture == nil do return .Out_Of_Memory
	d.residency->addAllocation((^MTL.Allocation)(row.texture))
	d.residency->commit()
	return .None
}

_texture_destroy :: proc(d: ^Device, row: ^Texture_Row) {
	if row.texture == nil do return
	// A texture in a block or a heap is resident with it; a view, or a
	// texture with no block range and no heap (the zeros), is resident by
	// itself.
	if row.view_of != 0 || (row.span == 0 && !row.placed) {
		d.residency->removeAllocation((^MTL.Allocation)(row.texture))
		d.residency->commit()
	}
	row.texture->release()
	row.backend = {}
}

_block_create :: proc(d: ^Device, row: ^Block_Row, types: u32) -> Error {
	if row.images {
		// Textures' memory: a placement heap with nothing over it, so no
		// texture aliases another resource. Untracked, as reads through
		// the tables already are: the caller's barriers order the work in
		// it (the header).
		hd := MTL.HeapDescriptor.alloc()->init()
		defer hd->release()
		hd->setType(.Placement)
		hd->setStorageMode(.Private)
		hd->setHazardTrackingMode(.Untracked)
		hd->setSize(NS.UInteger(row.size))
		row.heap = d.mtl->newHeapWithDescriptor(hd)
		if row.heap == nil do return .Out_Of_Memory
		d.residency->addAllocation((^MTL.Allocation)(row.heap))
		d.residency->commit()
		return .None
	}
	options: MTL.ResourceOptions
	switch row.kind {
	case .Gpu_Only:
		options = {.StorageModePrivate}
	case .Cpu_Write:
		options = {.CPUCacheModeWriteCombined} // shared, write-combined
	case .Cpu_Read:
		options = {} // shared, cached
	}
	row.buffer = d.mtl->newBufferWithLength(NS.UInteger(row.size), options)
	if row.buffer == nil do return .Out_Of_Memory
	row.gpu = Gpu_Ptr(row.buffer->gpuAddress())
	if row.kind != .Gpu_Only do row.cpu = ([^]u8)(row.buffer->contents())
	d.residency->addAllocation((^MTL.Allocation)(row.buffer))
	d.residency->commit()
	return .None
}

_block_destroy :: proc(d: ^Device, row: ^Block_Row) {
	for a in ([2]^MTL.Allocation{(^MTL.Allocation)(row.heap), (^MTL.Allocation)(row.buffer)}) do if a != nil {
		d.residency->removeAllocation(a)
		d.residency->commit()
	}
	if row.heap != nil do row.heap->release()
	if row.buffer != nil do row.buffer->release()
	row.backend = {}
	row.cpu = nil
}

@(private = "file")
function :: proc(d: ^Device, s: Shader) -> (^MTL.Function, Error) {
	if s.msl == "" || s.msl_entry == "" do return nil, .Bad_Shader
	options := MTL.CompileOptions.alloc()->init()
	defer options->release()
	options->setLanguageVersion(._3_0)
	source := NS.String.alloc()->initWithOdinString(s.msl)
	defer source->release()
	lib, err := d.mtl->newLibraryWithSource(source, options)
	if lib == nil {
		if err != nil do fmt.eprintln("gpu (MSL):", err->localizedDescription()->odinString())
		return nil, .Bad_Shader
	}
	defer lib->release()
	entry := NS.String.alloc()->initWithOdinString(s.msl_entry)
	defer entry->release()
	f := lib->newFunctionWithName(entry)
	if f == nil do return nil, .Bad_Shader
	return f, .None
}

_pipeline_create :: proc(d: ^Device, row: ^Pipeline_Row, desc: Graphics_Pipeline_Desc) -> Error {
	pool := NS.scoped_autoreleasepool()
	_ = pool
	vs := function(d, desc.vertex) or_return
	defer vs->release()
	fs := function(d, desc.fragment) or_return
	defer fs->release()
	rpd := MTL.RenderPipelineDescriptor.alloc()->init()
	defer rpd->release()
	rpd->setVertexFunction(vs)
	rpd->setFragmentFunction(fs)
	rpd->setRasterSampleCount(NS.UInteger(row.samples))
	for c, i in desc.colors {
		if c.format == .Invalid do break
		a := rpd->colorAttachments()->object(NS.UInteger(i))
		a->setPixelFormat(MTL_FORMAT[c.format])
		a->setBlendingEnabled(c.blend)
		a->setSourceRGBBlendFactor(MTL_BLEND[c.src_color])
		a->setDestinationRGBBlendFactor(MTL_BLEND[c.dst_color])
		a->setRgbBlendOperation(.Add)
		a->setSourceAlphaBlendFactor(MTL_BLEND[c.src_alpha])
		a->setDestinationAlphaBlendFactor(MTL_BLEND[c.dst_alpha])
		a->setAlphaBlendOperation(.Add)
		write: MTL.ColorWriteMasks
		if .R not_in c.keep do write += {.Red}
		if .G not_in c.keep do write += {.Green}
		if .B not_in c.keep do write += {.Blue}
		if .A not_in c.keep do write += {.Alpha}
		a->setWriteMask(write)
	}
	if desc.depth_format != .Invalid {
		rpd->setDepthAttachmentPixelFormat(MTL_FORMAT[desc.depth_format])
		dsd := MTL.DepthStencilDescriptor.alloc()->init()
		defer dsd->release()
		dsd->setDepthCompareFunction(MTL_COMPARE[desc.depth.compare])
		dsd->setDepthWriteEnabled(desc.depth.write)
		row.depth = d.mtl->newDepthStencilStateWithDescriptor(dsd)
	}
	pso, err := d.mtl->newRenderPipelineStateWithDescriptor(rpd)
	if pso == nil {
		if err != nil do fmt.eprintln("gpu (Metal pipeline):", err->localizedDescription()->odinString())
		return .Bad_Pipeline
	}
	row.pipeline = pso
	cull := [Cull]MTL.CullMode {
		.None  = .None,
		.Back  = .Back,
		.Front = .Front,
	}
	row.cull = cull[desc.cull]
	row.winding = .CounterClockwise if desc.front == .Counter_Clockwise else .Clockwise
	return .None
}

_pipeline_destroy :: proc(d: ^Device, row: ^Pipeline_Row) {
	if row.pipeline != nil do row.pipeline->release()
	if row.depth != nil do row.depth->release()
	row.backend = {}
}

_compute_create :: proc(d: ^Device, row: ^Compute_Row, desc: Compute_Pipeline_Desc) -> Error {
	pool := NS.scoped_autoreleasepool()
	_ = pool
	cs := function(d, desc.shader) or_return
	defer cs->release()
	pso, err := d.mtl->newComputePipelineStateWithFunction(cs)
	if pso == nil {
		if err != nil do fmt.eprintln("gpu (Metal compute pipeline):", err->localizedDescription()->odinString())
		return .Bad_Pipeline
	}
	row.pipeline = pso
	// The device's per-axis limit, and what this kernel's registers allow in
	// all, which can be fewer.
	size, axes := desc.group_size, d.mtl->maxThreadsPerThreadgroup()
	total := u64(pso->maxTotalThreadsPerThreadgroup())
	if u64(size.x) > u64(axes.width) || u64(size.y) > u64(axes.height) || u64(size.z) > u64(axes.depth) || u64(size.x) * u64(size.y) * u64(size.z) > total {
		fmt.eprintfln("gpu: workgroup size %v is past this kernel's limits (%v, %d threads)", size, axes, total)
		return .Bad_Pipeline
	}
	return .None
}

_compute_destroy :: proc(d: ^Device, row: ^Compute_Row) {
	if row.pipeline != nil do row.pipeline->release()
	row.backend = {}
}

_recorder_init :: proc(r: ^Recorder) -> Error {
	r.fences = make([dynamic]^MTL.Fence, 0, 8)
	r.tails = make([dynamic]^MTL.Fence, 0, 4)
	return .None
}

_recorder_destroy :: proc(r: ^Recorder) {
	drop(r)
	for f in r.fences do f->release()
	delete(r.fences)
	delete(r.tails)
	if r.counters != nil do r.counters->release()
}

// Drops a command buffer begun and never submitted, ending its open
// encoder: Metal asserts on one released while still encoding.
@(private = "file")
drop :: proc(r: ^Recorder) {
	if r.cmd == nil do return
	if r.render != nil {
		r.render->endEncoding()
		r.render->release()
		r.render = nil
	}
	if r.blit != nil {
		r.blit->endEncoding()
		r.blit->release()
		r.blit = nil
	}
	if r.compute != nil {
		r.compute->endEncoding()
		r.compute->release()
		r.compute = nil
	}
	r.cmd->release()
	r.cmd = nil
}

_begin :: proc(r: ^Recorder) {
	pool := NS.scoped_autoreleasepool()
	_ = pool
	drop(r)
	r.cmd = r.device.queue->commandBuffer()
	r.cmd->retain()
	r.used, r.epoch, r.wait_from, r.wait_to = 0, 0, 0, 0
	r.tail, r.tail_wait = nil, nil
	r.v_from, r.v_to, r.v_tail = 0, 0, nil
	clear(&r.tails)
}

// The fence the encoder ending now updates.
@(private = "file")
next_fence :: proc(r: ^Recorder) -> ^MTL.Fence {
	if r.used == len(r.fences) do append(&r.fences, r.device.mtl->newFence())
	r.used += 1
	return r.fences[r.used - 1]
}

// The open blit encoder, or a new one that waits for the last barrier.
@(private = "file")
blit_encoder :: proc(r: ^Recorder) -> ^MTL.BlitCommandEncoder {
	if r.blit == nil {
		end_encoder(r)
		pool := NS.scoped_autoreleasepool()
		_ = pool
		r.blit = r.cmd->blitCommandEncoder()
		r.blit->retain()
		for f in r.fences[r.wait_from:r.wait_to] do r.blit->waitForFence(f)
		if r.tail_wait != nil do r.blit->waitForFence(r.tail_wait)
	}
	return r.blit
}

// The open compute encoder, or a new one that waits for the last barrier,
// with the tables bound.
@(private = "file")
compute_encoder :: proc(r: ^Recorder) -> ^MTL.ComputeCommandEncoder {
	if r.compute == nil {
		end_encoder(r)
		pool := NS.scoped_autoreleasepool()
		_ = pool
		r.compute = r.cmd->computeCommandEncoderWithDispatchType(.Concurrent)
		r.compute->retain()
		for f in r.fences[r.wait_from:r.wait_to] do r.compute->waitForFence(f)
		if r.tail_wait != nil do r.compute->waitForFence(r.tail_wait)
		MTL.ComputeCommandEncoder_setBuffer_offset_atIndex(r.compute, r.device.tables, 0, 1)
		MTL.ComputeCommandEncoder_setBuffer_offset_atIndex(r.compute, r.device.sampler_ids, 0, 2)
	}
	return r.compute
}

// Ends the open blit or compute encoder, which updates a fence of its own.
@(private = "file")
end_encoder :: proc(r: ^Recorder) {
	if r.blit != nil {
		r.blit->updateFence(next_fence(r))
		r.blit->endEncoding()
		r.blit->release()
		r.blit = nil
	}
	if r.compute != nil {
		r.compute->updateFence(next_fence(r))
		r.compute->endEncoding()
		r.compute->release()
		r.compute = nil
	}
}

_pass_begin :: proc(r: ^Recorder, pass: Pass) {
	pool := NS.scoped_autoreleasepool()
	_ = pool
	end_encoder(r)
	d := r.device
	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	for c, i in pass.colors {
		if c.texture == 0 do break
		tex := &d.textures[slots_check(&d.texture_slots, u32(c.texture))]
		a := rpd->colorAttachments()->object(NS.UInteger(i))
		a->setTexture(tex.texture)
		a->setLevel(NS.UInteger(c.level))
		a->setSlice(NS.UInteger(c.layer))
		a->setLoadAction(MTL_LOAD[c.load])
		if c.resolve != 0 {
			a->setResolveTexture(d.textures[slots_check(&d.texture_slots, u32(c.resolve))].texture)
			a->setStoreAction(.StoreAndMultisampleResolve if c.store == .Store else .MultisampleResolve)
		} else {
			a->setStoreAction(.Store if c.store == .Store else .DontCare)
		}
		a->setClearColor(MTL.ClearColor{f64(c.clear[0]), f64(c.clear[1]), f64(c.clear[2]), f64(c.clear[3])})
	}
	if pass.depth.texture != 0 {
		tex := &d.textures[slots_check(&d.texture_slots, u32(pass.depth.texture))]
		a := rpd->depthAttachment()
		a->setTexture(tex.texture)
		a->setLoadAction(MTL_LOAD[pass.depth.load])
		a->setStoreAction(.Store if pass.depth.store == .Store else .DontCare)
		a->setClearDepth(f64(pass.depth.clear))
	}
	if r.pass_timed {
		if r.counters == nil {
			csd := MTL.CounterSampleBufferDescriptor.alloc()->init()
			defer csd->release()
			csd->setCounterSet(d.timestamps)
			csd->setSampleCount(3 * MAX_TIMED_PASSES)
			// Resolved by the CPU once the GPU is done, as Apple's "Sampling GPU
			// data into counter sample buffers" does: a pass's fragment-stage
			// samples can land after its command buffer's later commands (on
			// the M4 a blit resolving them read the last submit's in 35 of 300
			// rounds, even from a second command buffer waiting on the first).
			csd->setStorageMode(.Shared)
			err: ^NS.Error
			r.counters, err = d.mtl->newCounterSampleBufferWithDescriptor(csd)
			assert(r.counters != nil, "newCounterSampleBufferWithDescriptor failed")
		}
		a := rpd->sampleBufferAttachments()->object(0)
		a->setSampleBuffer(r.counters)
		a->setStartOfVertexSampleIndex(NS.UInteger(3 * r.timed_n))
		a->setEndOfVertexSampleIndex(NS.UInteger(3 * r.timed_n + 1))
		a->setEndOfFragmentSampleIndex(NS.UInteger(3 * r.timed_n + 2))
	}
	r.render = r.cmd->renderCommandEncoderWithDescriptor(rpd)
	r.render->retain()
	// The fragment stage, where a pass loads, draws and stores its targets,
	// waits for the last barrier's fences; the vertex stage only for the last
	// barrier naming Vertex's.
	for f in r.fences[r.wait_from:r.wait_to] do r.render->waitForFence(f, {.StageFragment})
	if r.tail_wait != nil do r.render->waitForFence(r.tail_wait, {.StageFragment})
	for f in r.fences[r.v_from:r.v_to] do r.render->waitForFence(f, {.StageVertex})
	if r.v_tail != nil do r.render->waitForFence(r.v_tail, {.StageVertex})
	MTL.RenderCommandEncoder_setVertexBuffer_offset_atIndex(r.render, d.tables, 0, 1)
	MTL.RenderCommandEncoder_setFragmentBuffer(r.render, d.tables, 0, 1)
	MTL.RenderCommandEncoder_setVertexBuffer_offset_atIndex(r.render, d.sampler_ids, 0, 2)
	MTL.RenderCommandEncoder_setFragmentBuffer(r.render, d.sampler_ids, 0, 2)
}

// Metal's clip space is +Y up already, its viewport's origin top left.
_viewport :: proc(r: ^Recorder, rect: Rect) {
	r.render->setViewport(MTL.Viewport{f64(rect.x), f64(rect.y), f64(rect.width), f64(rect.height), 0, 1})
}

_scissor :: proc(r: ^Recorder, x, y, width, height: u32) {
	r.render->setScissorRect(MTL.ScissorRect{NS.UInteger(x), NS.UInteger(y), NS.UInteger(width), NS.UInteger(height)})
}

_pass_end :: proc(r: ^Recorder) {
	r.render->updateFence(next_fence(r), {.StageFragment})
	r.render->endEncoding()
	r.render->release()
	r.render = nil
}

// Binds the pipeline (and its depth state) when it changed, and the push
// block for both stages.
@(private = "file")
bind_push :: proc(r: ^Recorder, row: ^Pipeline_Row, bind: bool, push: []u8) {
	if bind {
		r.render->setRenderPipelineState(row.pipeline)
		if row.depth != nil do r.render->setDepthStencilState(row.depth)
		r.render->setCullMode(row.cull)
		r.render->setFrontFacingWinding(row.winding)
	}
	if len(push) > 0 {
		MTL.RenderCommandEncoder_setVertexBytes_length_atIndex(r.render, raw_data(push), NS.UInteger(len(push)), 0)
		MTL.RenderCommandEncoder_setFragmentBytes_(r.render, raw_data(push), NS.UInteger(len(push)), 0)
	}
}

_draw :: proc(r: ^Recorder, row: ^Pipeline_Row, bind: bool, push: []u8, vertex_count, instance_count, first_vertex, first_instance: u32) {
	bind_push(r, row, bind, push)
	MTL.RenderCommandEncoder_drawPrimitives_vertexStart_vertexCount_instanceCount_baseInstance(
		r.render, .Triangle, NS.UInteger(first_vertex), NS.UInteger(vertex_count), NS.UInteger(instance_count), NS.UInteger(first_instance))
}

_draw_indexed :: proc(r: ^Recorder, row: ^Pipeline_Row, bind: bool, push: []u8, slab: ^Block_Row, offset: int, index_type: Index_Type, index_count, instance_count: u32, base_vertex: i32, first_instance: u32) {
	bind_push(r, row, bind, push)
	MTL.RenderCommandEncoder_drawIndexedPrimitives_indexCount_indexType_indexBuffer_indexBufferOffset_instanceCount_baseVertex_baseInstance(
		r.render, .Triangle, NS.UInteger(index_count), MTL_INDEX[index_type], slab.buffer, NS.UInteger(offset),
		NS.UInteger(instance_count), NS.Integer(base_vertex), NS.UInteger(first_instance))
}

_dispatch :: proc(r: ^Recorder, row: ^Compute_Row, push: []u8, groups: [3]u32) {
	enc := compute_encoder(r)
	enc->setComputePipelineState(row.pipeline)
	if len(push) > 0 do MTL.ComputeCommandEncoder_setBytes_length_atIndex(enc, raw_data(push), NS.UInteger(len(push)), 0)
	size := row.group_size
	enc->dispatchThreadgroups(
		MTL.Size{NS.UInteger(groups.x), NS.UInteger(groups.y), NS.UInteger(groups.z)},
		MTL.Size{NS.UInteger(size.x), NS.UInteger(size.y), NS.UInteger(size.z)})
}

// The CPU's writes are visible to the GPU at commit, and the GPU's to the
// CPU once the point is done (shared memory), so a barrier with the host on
// one side orders nothing more.
_barrier :: proc(r: ^Recorder, before, after: Stages) {
	if before <= {.Host} || after <= {.Host} do return
	d := r.device
	// Compute after compute, with the open compute encoder the only encoder
	// since the last barrier and no newer submit to wait for: a memory
	// barrier inside it, which stays open, not a new encoder and fences.
	if r.compute != nil && r.used == r.epoch && before == {.Compute} && after == {.Compute} {
		sync.guard(&d.mutex)
		if d.tail == nil || d.tail == r.tail {
			MTL.ComputeCommandEncoder_memoryBarrierWithScope(r.compute, {.Buffers, .Textures})
			return
		}
	}
	end_encoder(r)
	// The encoders since the last barrier, which followed what came before
	// them; two barriers with no encoder between them wait for the same.
	if r.used > r.epoch {
		r.wait_from, r.wait_to, r.epoch = r.epoch, r.used, r.used
		r.tail_wait = nil
	}
	// Earlier command buffers: the last tail, unless this one waits for it.
	sync.guard(&d.mutex)
	if d.tail != nil && d.tail != r.tail {
		r.tail, r.tail_wait = d.tail, d.tail
		append(&r.tails, d.tail)
	}
	if .Vertex in after do r.v_from, r.v_to, r.v_tail = r.wait_from, r.wait_to, r.tail_wait
}

_copy_buffer_to_texture :: proc(r: ^Recorder, slab: ^Block_Row, offset: int, tex: ^Texture_Row, region: Texture_Region) {
	row_bytes := NS.UInteger(region.width) * NS.UInteger(FORMAT_SIZE[tex.format])
	MTL.BlitCommandEncoder_copyFromBuffer_sourceOffset_sourceBytesPerRow_sourceBytesPerImage_sourceSize_toTexture_destinationSlice_destinationLevel_destinationOrigin(
		blit_encoder(r), slab.buffer, NS.UInteger(offset), row_bytes, row_bytes * NS.UInteger(region.height),
		MTL.Size{NS.UInteger(region.width), NS.UInteger(region.height), 1}, tex.texture, NS.UInteger(region.layer), NS.UInteger(region.level),
		MTL.Origin{NS.UInteger(region.x), NS.UInteger(region.y), 0})
}

_copy_texture_to_texture :: proc(r: ^Recorder, from: ^Texture_Row, region: Texture_Region, into: ^Texture_Row, at: Texture_Region) {
	MTL.BlitCommandEncoder_copyFromTexture_sourceSlice_sourceLevel_sourceOrigin_sourceSize_toTexture_destinationSlice_destinationLevel_destinationOrigin(
		blit_encoder(r), from.texture, NS.UInteger(region.layer), NS.UInteger(region.level), MTL.Origin{NS.UInteger(region.x), NS.UInteger(region.y), 0},
		MTL.Size{NS.UInteger(region.width), NS.UInteger(region.height), 1},
		into.texture, NS.UInteger(at.layer), NS.UInteger(at.level), MTL.Origin{NS.UInteger(at.x), NS.UInteger(at.y), 0})
}

_copy_buffer_to_buffer :: proc(r: ^Recorder, from: ^Block_Row, from_at: int, into: ^Block_Row, into_at: int, size: int) {
	MTL.BlitCommandEncoder_copyFromBuffer_sourceOffset_toBuffer_destinationOffset_size(
		blit_encoder(r), from.buffer, NS.UInteger(from_at), into.buffer, NS.UInteger(into_at), NS.UInteger(size))
}

_copy_texture_to_buffer :: proc(r: ^Recorder, tex: ^Texture_Row, slab: ^Block_Row, offset: int, region: Texture_Region) {
	row_bytes := NS.UInteger(region.width) * NS.UInteger(FORMAT_SIZE[tex.format])
	MTL.BlitCommandEncoder_copyFromTexture_sourceSlice_sourceLevel_sourceOrigin_sourceSize_toBuffer_destinationOffset_destinationBytesPerRow_destinationBytesPerImage(
		blit_encoder(r), tex.texture, NS.UInteger(region.layer), NS.UInteger(region.level), MTL.Origin{NS.UInteger(region.x), NS.UInteger(region.y), 0},
		MTL.Size{NS.UInteger(region.width), NS.UInteger(region.height), 1}, slab.buffer, NS.UInteger(offset), row_bytes, row_bytes * NS.UInteger(region.height))
}

_submit :: proc(r: ^Recorder, point: u64) {
	d := r.device
	end_encoder(r)
	if r.used > 0 {
		// The tail: after this command buffer's encoders and the tail
		// before, so it follows every submit up to this one. Each encoder
		// after a barrier waited for every one in the epoch before, so the
		// last two epochs' fences (fences[wait_from:used]) stand for them
		// all; with no barrier, that is every fence.
		pool := NS.scoped_autoreleasepool()
		_ = pool
		done := _completed(d)
		i := len(d.tails)
		for t, k in d.tails do if t.busy <= done && t.fence != d.tail && !slice.contains(r.tails[:], t.fence) {
			i = k
			break
		}
		if i == len(d.tails) {
			if d.tails == nil do d.tails = make([dynamic]Tail_Fence, 0, 8, d.allocator)
			append(&d.tails, Tail_Fence{fence = d.mtl->newFence()})
		}
		tail := r.cmd->blitCommandEncoder()
		for f in r.fences[r.wait_from:r.used] do tail->waitForFence(f)
		if d.tail != nil do tail->waitForFence(d.tail)
		tail->updateFence(d.tails[i].fence)
		tail->endEncoding()
		for &t in d.tails do if t.fence == d.tail || slice.contains(r.tails[:], t.fence) do t.busy = point
		d.tails[i].busy = point
		d.tail = d.tails[i].fence
	}
	for i in 0 ..< r.acquired_n {
		row := &d.surfaces[slots_check(&d.surface_slots, u32(r.acquired[i]))]
		MTL.CommandBuffer_presentDrawable_(r.cmd, row.drawable)
	}
	r.cmd->encodeSignalEvent((^MTL.Event)(d.event), point)
	r.cmd->addCompletedHandler((MTL.CommandBufferHandler)(d.completed))
	r.cmd->commit()
	r.cmd->release()
	r.cmd = nil
	// The command buffer holds each drawable until it is presented.
	for i in 0 ..< r.acquired_n {
		row := &d.surfaces[slots_check(&d.surface_slots, u32(r.acquired[i]))]
		(^NS.Object)(row.drawable)->release()
		row.drawable = nil
		d.textures[slots_check(&d.texture_slots, u32(row.texture))].texture = nil
	}
}

// Each timed pass's start and end: its fragment stage's end, or its vertex
// stage's where no fragment stage ran (a pass with no draws), whose sample
// is then 0, Metal's error value, or one left from an earlier submit.
_pass_ticks :: proc(r: ^Recorder, out: [][2]u64) {
	pool := NS.scoped_autoreleasepool()
	_ = pool
	data := r.counters->resolveCounterRange(NS._NSRange{location = 0, length = NS.UInteger(3 * len(out))})
	assert(data != nil && int(data->length()) >= 3 * len(out) * size_of(u64), "resolveCounterRange failed")
	samples := ([^]u64)(data->bytes())[:3 * len(out)]
	for &o, i in out {
		start, vertex_end, fragment_end := samples[3 * i], samples[3 * i + 1], samples[3 * i + 2]
		o = {start, fragment_end if fragment_end >= start && fragment_end != max(u64) else vertex_end}
	}
}

_wait :: proc(d: ^Device, point: u64, timeout_ns: u64) -> bool {
	ms := max(u64) if timeout_ns == max(u64) else (timeout_ns + 999_999) / 1_000_000
	return d.event->waitUntilSignaledValue(point, ms)
}

_completed :: proc(d: ^Device) -> u64 {
	return d.event->signaledValue()
}

_surface_create :: proc(d: ^Device, row: ^Surface_Row, desc: Surface_Desc) -> Error {
	pool := NS.scoped_autoreleasepool()
	_ = pool
	layer := CA.MetalLayer.alloc()->init() // owned: released by _surface_destroy
	if layer == nil do return .No_Surface
	row.layer = layer
	on_presented :: proc "c" (self: ^Presented, drawable: ^MTL.Drawable) {
		intrinsics.atomic_add(&self.shown_frames, 1)
		intrinsics.atomic_add(&self.shown, 1)
		sync.futex_broadcast(&self.shown)
	}
	stack := Presented {
		isa        = &NS._NSConcreteStackBlock,
		invoke     = on_presented,
		descriptor = &presented_descriptor,
	}
	row.presented = (^Presented)(intrinsics.objc_send(^NS.Object, (^NS.Object)(&stack), "copy"))
	if row.presented == nil do return .Out_Of_Memory
	layer->setDevice(d.mtl)
	layer->setPixelFormat(.BGRA8Unorm)
	// A window's images keep their compression; a headless surface's can be
	// copied out (tests).
	layer->setFramebufferOnly(!row.headless)
	layer->setOpaque(true)
	// Tagged sRGB, so a wide-gamut display shows the bytes as sRGB rather
	// than stretching them over its own gamut.
	srgb := CG.ColorSpaceCreateWithName(CG.ColorSpaceSRGB)
	layer->setColorspace(srgb)
	CG.ColorSpaceRelease(srgb)
	// One drawable shown and `latency` waiting (surface_wait), 2 or 3.
	layer->setMaximumDrawableCount(NS.UInteger(clamp(row.latency + 1, 2, 3)))
	// During a live resize Core Animation shows the layer's last frame at
	// the window's new size until one drawn at that size is presented,
	// scaled by default, so the content seems to shrink and spring back;
	// pinned at the top left, a late frame keeps its size.
	(^CA.Layer)(layer)->setContentsGravity(CA.GravityTopLeft)
	// Mailbox has no Metal counterpart: it waits for the display, as Fifo.
	layer->setDisplaySyncEnabled(desc.present != .Immediate)
	if desc.surface != nil {
		view := (^NS.Object)(desc.surface) // an NSView; sent by selector
		row.view = view
		intrinsics.objc_send(nil, view, "setLayer:", layer)
		intrinsics.objc_send(nil, view, "setWantsLayer:", NS.BOOL(true))
	}
	surface_scale(row)
	row.format = .BGRA8_Unorm
	return .None
}

// Keeps the layer's contentsScale at its window's backing scale. AppKit sets
// it for a layer the view makes, not for one the view is given (setLayer:
// before setWantsLayer:), and at the default of 1 the top-left gravity would
// show a 2x display's drawable at twice its size. Asked again at each acquire,
// as the window moves between displays; set in its own transaction, as the
// acquiring thread may have no run loop to commit an implicit one.
@(private = "file")
surface_scale :: proc(row: ^Surface_Row) {
	if row.view == nil do return
	window := intrinsics.objc_send(^NS.Object, row.view, "window")
	if window == nil do return
	scale := f64(intrinsics.objc_send(CG.Float, window, "backingScaleFactor"))
	if scale <= 0 || scale == row.scale do return
	CA.Transaction.begin()
	CA.Transaction.setDisableActions(true)
	(^CA.Layer)(row.layer)->setContentsScale(CG.Float(scale))
	CA.Transaction.commit()
	row.scale = scale
}

_surface_destroy :: proc(d: ^Device, row: ^Surface_Row) {
	_device_wait_idle(d)
	if row.drawable != nil do (^NS.Object)(row.drawable)->release()
	// The view would otherwise keep the old layer.
	if row.view != nil do intrinsics.objc_send(nil, row.view, "setLayer:", (^CA.Layer)(nil))
	if row.layer != nil do (^NS.Object)(row.layer)->release()
	// Drawables not yet shown keep their own references.
	if row.presented != nil do (^NS.Object)(row.presented)->release()
	row.backend = {}
}

// Waits for `frame` drawables to have been shown, as the presented handler
// counts them.
_surface_wait :: proc(d: ^Device, row: ^Surface_Row, frame: u64, timeout_ns: u64) -> bool {
	p := row.presented
	start := time.tick_now()
	limit := time.Duration(min(timeout_ns, u64(max(i64))))
	for {
		seq := intrinsics.atomic_load(&p.shown)
		if intrinsics.atomic_load(&p.shown_frames) >= frame do return true
		left := limit - time.tick_since(start)
		if left <= 0 do return false
		sync.futex_wait_with_timeout(&p.shown, u32(seq), left)
	}
}

_acquire :: proc(r: ^Recorder, row: ^Surface_Row, tex: ^Texture_Row, width, height: u32) -> (u32, bool) {
	pool := NS.scoped_autoreleasepool()
	_ = pool
	if row.width != width || row.height != height {
		row.layer->setDrawableSize(CG.Size{CG.Float(width), CG.Float(height)})
		row.width, row.height = width, height
	}
	surface_scale(row)
	// acquire holds the device's lock; nextDrawable can wait a refresh, or
	// a second for a hidden window, so other threads go on meanwhile. Only
	// this thread uses the surface (acquire), and its row doesn't move.
	sync.mutex_unlock(&r.device.mutex)
	drawable := row.layer->nextDrawable()
	sync.mutex_lock(&r.device.mutex)
	if drawable == nil do return 0, false
	(^NS.Object)(drawable)->retain()
	row.drawable = drawable
	(^MTL.Drawable)(drawable)->addPresentedHandler(MTL.DrawablePresentedHandler((^NS.Block)(row.presented)))
	tex.texture = drawable->texture()
	// The drawable's own size: AppKit may change drawableSize during layout.
	tex.width, tex.height, tex.format = u32(tex.texture->width()), u32(tex.texture->height()), row.format
	return 0, true
}
