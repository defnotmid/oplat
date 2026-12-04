package gpu

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:testing"
import "core:time"

// A process has one Device (device_init), so these tests run one at a time:
// make test passes -define:ODIN_TEST_THREADS=1. A test that fails an
// assertion while its Device is alive leaves every later test failing with
// .In_Use: read the first failure.

// A wait that fails a test instead of hanging it.
WAIT_LIMIT :: 10 * time.Second

@(private = "file")
CORNER :: Shader {
	spirv       = #load("testdata/corner.vert.spv"),
	spirv_entry = "main",
	msl         = #load("testdata/corner.vert.metal", string),
	msl_entry   = "oksl_main",
}

@(private = "file")
GREEN :: Shader {
	spirv       = #load("testdata/green.frag.spv"),
	spirv_entry = "main",
	msl         = #load("testdata/green.frag.metal", string),
	msl_entry   = "oksl_main",
}

@(private = "file")
TRI_VERT :: Shader {
	spirv       = #load("testdata/tri.vert.spv"),
	spirv_entry = "main",
	msl         = #load("testdata/tri.vert.metal", string),
	msl_entry   = "oksl_main",
}

@(private = "file")
TRI_FRAG :: Shader {
	spirv       = #load("testdata/tri.frag.spv"),
	spirv_entry = "main",
	msl         = #load("testdata/tri.frag.metal", string),
	msl_entry   = "oksl_main",
}

@(private = "file")
QUAD_VERT :: Shader {
	spirv       = #load("testdata/quad.vert.spv"),
	spirv_entry = "main",
	msl         = #load("testdata/quad.vert.metal", string),
	msl_entry   = "oksl_main",
}

@(private = "file")
QUAD_FRAG :: Shader {
	spirv       = #load("testdata/quad.frag.spv"),
	spirv_entry = "main",
	msl         = #load("testdata/quad.frag.metal", string),
	msl_entry   = "oksl_main",
}

@(private = "file")
VERTS_VERT :: Shader {
	spirv       = #load("testdata/verts.vert.spv"),
	spirv_entry = "main",
	msl         = #load("testdata/verts.vert.metal", string),
	msl_entry   = "oksl_main",
}

@(private = "file")
VERTS_FRAG :: Shader {
	spirv       = #load("testdata/verts.frag.spv"),
	spirv_entry = "main",
	msl         = #load("testdata/verts.frag.metal", string),
	msl_entry   = "oksl_main",
}

@(private = "file")
RECORD_FRAG :: Shader {
	spirv       = #load("testdata/record.frag.spv"),
	spirv_entry = "main",
	msl         = #load("testdata/record.frag.metal", string),
	msl_entry   = "oksl_main",
}

@(private = "file")
SPRITE_VERT :: Shader {
	spirv       = #load("testdata/sprite.vert.spv"),
	spirv_entry = "main",
	msl         = #load("testdata/sprite.vert.metal", string),
	msl_entry   = "oksl_main",
}

@(private = "file")
SPRITE_FRAG :: Shader {
	spirv       = #load("testdata/sprite.frag.spv"),
	spirv_entry = "main",
	msl         = #load("testdata/sprite.frag.metal", string),
	msl_entry   = "oksl_main",
}

@(private = "file")
SCREEN_VERT :: Shader {
	spirv       = #load("testdata/screen.vert.spv"),
	spirv_entry = "main",
	msl         = #load("testdata/screen.vert.metal", string),
	msl_entry   = "oksl_main",
}

@(private = "file")
NV12 :: Shader {
	spirv       = #load("testdata/nv12.comp.spv"),
	spirv_entry = "main",
	msl         = #load("testdata/nv12.comp.metal", string),
	msl_entry   = "oksl_main",
}

@(private = "file")
HALF_FILL :: Shader {
	spirv       = #load("testdata/half_fill.comp.spv"),
	spirv_entry = "main",
	msl         = #load("testdata/half_fill.comp.metal", string),
	msl_entry   = "oksl_main",
}

@(private = "file")
MIP_STEP :: Shader {
	spirv       = #load("testdata/mip_step.comp.spv"),
	spirv_entry = "main",
	msl         = #load("testdata/mip_step.comp.metal", string),
	msl_entry   = "oksl_main",
}

@(private = "file")
STORAGE_IMAGE :: Shader {
	spirv       = #load("testdata/storage_image.comp.spv"),
	spirv_entry = "main",
	msl         = #load("testdata/storage_image.comp.metal", string),
	msl_entry   = "oksl_main",
}

@(private = "file")
TWO_FRAG :: Shader {
	spirv       = #load("testdata/two.frag.spv"),
	spirv_entry = "main",
	msl         = #load("testdata/two.frag.metal", string),
	msl_entry   = "oksl_main",
}

@(private = "file")
MASK_FRAG :: Shader {
	spirv       = #load("testdata/mask.frag.spv"),
	spirv_entry = "main",
	msl         = #load("testdata/mask.frag.metal", string),
	msl_entry   = "oksl_main",
}

@(private = "file")
MATERIAL_VERT :: Shader {
	spirv       = #load("testdata/material.vert.spv"),
	spirv_entry = "main",
	msl         = #load("testdata/material.vert.metal", string),
	msl_entry   = "oksl_main",
}

@(private = "file")
MATERIAL_FRAG :: Shader {
	spirv       = #load("testdata/material.frag.spv"),
	spirv_entry = "main",
	msl         = #load("testdata/material.frag.metal", string),
	msl_entry   = "oksl_main",
}

@(private = "file")
LAYERS_VERT :: Shader {
	spirv       = #load("testdata/layers.vert.spv"),
	spirv_entry = "main",
	msl         = #load("testdata/layers.vert.metal", string),
	msl_entry   = "oksl_main",
}

@(private = "file")
LAYERS_FRAG :: Shader {
	spirv       = #load("testdata/layers.frag.spv"),
	spirv_entry = "main",
	msl         = #load("testdata/layers.frag.metal", string),
	msl_entry   = "oksl_main",
}

// quad.vert's and quad.frag's push block; push_layout_test.odin checks it.
Quad :: struct {
	color:  [4]f32,
	offset: [2]f32,
	size:   f32,
	depth:  f32,
}

// tri.vert's and tri.frag's push block, field for field; push_layout_test.odin
// checks it.
Tri :: struct {
	color:  [4]f32,
	offset: [2]f32,
	size:   f32,
}

// verts.vert's pointee and the push block it shares with verts.frag.
Vertex :: struct {
	pos: [3]f32,
	uv:  [2]f32,
}

Draw :: struct {
	view_proj: matrix[4, 4]f32,
	verts:     Gpu_Ptr,
	tint:      [4]f32,
}

// layers.vert's and layers.frag's push block: a layer of an array, at a
// mip level.
Layers :: struct {
	verts:      Gpu_Ptr,
	tex:        Texture,
	smp:        Sampler,
	layer, lod: f32,
}

// material.vert's and material.frag's: two texture handles, a sampler
// handle and a tint, behind the push block's pointer.
Material :: struct {
	albedo: [2]Texture,
	smp:    Sampler,
	tint:   [4]f32,
}

Material_Draw :: struct {
	mat:   Gpu_Ptr,
	verts: Gpu_Ptr,
}

// mask.frag's push block.
Mask :: struct {
	color: [4]f32,
	mask:  u32,
}

// sprite.vert's and sprite.frag's push block: the vertices, and a texture
// and the sampler to read it with.
Sprite :: struct {
	verts: Gpu_Ptr,
	tex:   Texture,
	smp:   Sampler,
}

// record.frag's pointee and push block.
Params :: struct {
	scale: [2]f32,
	tint:  [4]f32,
}

Record :: struct {
	params: Gpu_Ptr,
}

// nv12.comp's push block (oksl's port of onimite's rgba_to_nv12.comp),
// storage_image.comp's, mip_step.comp's and half_fill.comp's, each with its
// workgroup size.
Nv12Push :: struct {
	source:      Texture,
	destination: Gpu_Ptr,
	ky, ku, kv:  [4]i32, // R, G and B weights, then the y bias, the chroma bias, the chroma max
	size:        [4]u32, // width, height, y_stride (bytes), uv plane offset (bytes)
}
Nv12Push_GROUP_SIZE :: [3]u32{8, 8, 1}

StorageImageFill :: struct {
	dst:  Texture,
	size: [2]u32,
	tint: [4]f32,
}
StorageImageFill_GROUP_SIZE :: [3]u32{8, 8, 1}

MipStep :: struct {
	src:  Texture,
	dst:  Texture,
	size: [2]u32,
}
MipStep_GROUP_SIZE :: [3]u32{8, 8, 1}

HalfFill :: struct {
	dst:   Texture,
	size:  [2]u32,
	level: f32,
}
HalfFill_GROUP_SIZE :: [3]u32{8, 8, 1}

W :: 64
H :: 48

@(private = "file")
open :: proc(t: ^testing.T, d: ^Device) -> bool {
	// OPLAT_VULKAN_LIBRARY names a Vulkan library to use instead of the
	// loader, such as SwiftShader on the Windows VM, which has no GPU and
	// whose loader ignores VK_DRIVER_FILES in an elevated ssh session.
	library := os.get_env("OPLAT_VULKAN_LIBRARY", context.temp_allocator)
	err := device_init(d, {debug = true, vulkan_library = library})
	if err != .None {
		testing.expectf(t, false, "device_init: %v %s", err, d.missing)
		return false
	}
	fmt.printfln("gpu tests on %s%s", d.name, " (software)" if d.software else "")
	return true
}

// One Device per process: a second device_init fails with .In_Use while the
// first is alive, and succeeds once it is destroyed; called again on the
// live Device itself, it fails and leaves that Device as it was.
@(test)
test_one_device :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	second: Device
	library := os.get_env("OPLAT_VULKAN_LIBRARY", context.temp_allocator)
	testing.expect_value(t, device_init(&second, {vulkan_library = library}), Error.In_Use)
	name := d.name
	testing.expect_value(t, device_init(&d, {vulkan_library = library}), Error.In_Use)
	testing.expect(t, d.live && d.name == name, "device_init on a live Device changed it")
	device_destroy(&d)
	if !testing.expect_value(t, device_init(&second, {vulkan_library = library}), Error.None) do return
	device_destroy(&second)
}

// A barrier orders work in earlier submits too. 32 submits from four
// recorders in turn, each waited for only before its recorder begins again,
// so three may be in flight, each copy 4 MB from the buffer the submit
// before wrote into the other, after a Copy -> Copy barrier; the last
// buffer's bytes are the first's. A copy that read before the submit before
// had written would leave others.
@(test)
test_submit_chain :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	SIZE :: 4 << 20
	src, e0 := slab_create(&d, .Cpu_Write, SIZE)
	a, e1 := slab_create(&d, .Gpu_Only, SIZE)
	b, e2 := slab_create(&d, .Gpu_Only, SIZE)
	back, e3 := slab_create(&d, .Cpu_Read, SIZE)
	if !testing.expect(t, e0 == .None && e1 == .None && e2 == .None && e3 == .None) do return
	defer for s in ([4]Slab{src, a, b, back}) do slab_destroy(&d, s)
	for &v, i in slab_cpu(&d, src) do v = u8(i * 131 + i / 4093)
	recs: [4]Recorder
	for &r in recs do if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer for &r in recs do recorder_destroy(&r)
	begin(&recs[0])
	copy_buffer_to_buffer(&recs[0], slab_gpu(&d, src), slab_gpu(&d, a), SIZE)
	submit(&recs[0])
	from, into := a, b
	for i in 1 ..= 32 {
		r := &recs[i % len(recs)]
		if !testing.expect(t, wait(&d, r.point, WAIT_LIMIT), "wait timed out") do return
		begin(r)
		barrier(r, {.Copy}, {.Copy})
		copy_buffer_to_buffer(r, slab_gpu(&d, from), slab_gpu(&d, into), SIZE)
		submit(r)
		from, into = into, from
	}
	r := &recs[33 % len(recs)]
	if !testing.expect(t, wait(&d, r.point, WAIT_LIMIT), "wait timed out") do return
	begin(r)
	barrier(r, {.Copy}, {.Copy})
	copy_buffer_to_buffer(r, slab_gpu(&d, from), slab_gpu(&d, back), SIZE)
	barrier(r, {.Copy}, {.Host})
	if !testing.expect(t, wait(&d, submit(r), WAIT_LIMIT), "wait timed out") do return
	for &q in recs do if !testing.expect(t, wait(&d, q.point, WAIT_LIMIT), "wait timed out") do return
	// The pattern again, not read back from src: a Cpu_Write slab is
	// write-combined on a discrete GPU, slow for the CPU to read.
	got := slab_cpu(&d, back)
	wrong := 0
	for i in 0 ..< SIZE do if got[i] != u8(i * 131 + i / 4093) do wrong += 1
	testing.expectf(t, wrong == 0, "%d of %d bytes wrong after 32 chained submits", wrong, SIZE)
	testing.expect_value(t, d.validation_errors, 0)
}

// A device_init that fails frees what it made, with no device to ask, and
// leaves no Device live, so the next one in the process succeeds. Here the
// Vulkan library it names isn't there; a machine with no Vulkan device takes
// the same way out.
@(test)
test_device_init_fails :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin {
		d: Device
		testing.expect_value(t, device_init(&d, {vulkan_library = "oplat-test-no-such-library"}), Error.No_Library)
		testing.expect(t, !d.live, "a failed device_init left its Device live")
		if !open(t, &d) do return
		device_destroy(&d)
	}
}

// Slabs as ranges of shared blocks: a thousand of mixed sizes and kinds
// (past the old 64), each at SLAB_ALIGN and none overlapping; the GPU copies
// out of 200 of them read back what the CPU wrote, so each slab's pointer and
// its bytes are the same memory; freeing half and making as many again reuses
// their room without new blocks; a slab over half a block takes a block of
// its own, freed with it; with every slab gone, at most one block of a kind
// is left; slab_find finds a pointer's slab and nothing past a slab's end.
@(test)
test_slabs :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	N :: 1000
	COPIED :: 200
	slabs: [N]Slab
	sizes: [N]int
	kinds: [N]Memory_Kind
	start := time.tick_now()
	for i in 0 ..< N {
		kinds[i] = .Cpu_Write if i < COPIED || i % 3 == 0 else .Gpu_Only if i % 3 == 1 else .Cpu_Read
		sizes[i] = 4 * (1 + (i * 37) % 3000)
		err: Error
		slabs[i], err = slab_create(&d, kinds[i], sizes[i])
		if !testing.expectf(t, err == .None, "slab %d: %v", i, err) do return
	}
	made := time.tick_since(start)
	blocks :: proc(d: ^Device) -> (n: int) {
		for live in d.block_slots.live do if live do n += 1
		return
	}
	disjoint :: proc(t: ^testing.T, d: ^Device, slabs: []Slab) -> bool {
		rows := make([]^Slab_Row, len(slabs), context.temp_allocator)
		for s, i in slabs do rows[i] = &d.slabs[slots_check(&d.slab_slots, u32(s))]
		slice.sort_by(rows, proc(a, b: ^Slab_Row) -> bool {return a.gpu < b.gpu})
		for r, i in rows {
			if !testing.expectf(t, r.gpu % SLAB_ALIGN == 0, "slab at %x isn't at SLAB_ALIGN", r.gpu) do return false
			if i > 0 && !testing.expectf(t, rows[i - 1].gpu + Gpu_Ptr(rows[i - 1].size) <= r.gpu, "slabs at %x and %x overlap", rows[i - 1].gpu, r.gpu) do return false
		}
		return true
	}
	if !disjoint(t, &d, slabs[:]) do return
	fmt.printfln("%s: %d slabs made in %.2f ms (%.1f us each), in %d blocks", d.name, N, time.duration_milliseconds(made), time.duration_microseconds(made) / N, blocks(&d))

	// The CPU fills the first COPIED, the GPU copies each into one readback.
	total := 0
	for i in 0 ..< COPIED do total += sizes[i]
	back, berr := slab_create(&d, .Cpu_Read, total)
	if !testing.expect_value(t, berr, Error.None) do return
	for i in 0 ..< COPIED {
		for &b, k in slab_cpu(&d, slabs[i]) do b = u8(i * 31 + k * 7)
	}
	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)
	begin(&r)
	at := 0
	for i in 0 ..< COPIED {
		copy_buffer_to_buffer(&r, slab_gpu(&d, slabs[i]), slab_gpu(&d, back) + Gpu_Ptr(at), sizes[i])
		at += sizes[i]
	}
	barrier(&r, {.Copy}, {.Host})
	if !testing.expect(t, wait(&d, submit(&r), WAIT_LIMIT), "wait timed out") do return
	got := slab_cpu(&d, back)
	at = 0
	wrong := 0
	for i in 0 ..< COPIED {
		for k in 0 ..< sizes[i] do if got[at + k] != u8(i * 31 + k * 7) do wrong += 1
		at += sizes[i]
	}
	testing.expectf(t, wrong == 0, "%d of %d copied bytes wrong", wrong, total)
	slab_destroy(&d, back)

	// A copy between two slabs of one block (a buffer copied into itself,
	// apart): slab 0's bytes into slab 1.
	{
		a := &d.slabs[slots_check(&d.slab_slots, u32(slabs[0]))]
		b := &d.slabs[slots_check(&d.slab_slots, u32(slabs[1]))]
		testing.expect(t, a.block == b.block, "slabs 0 and 1 aren't in one block")
		n := min(sizes[0], sizes[1])
		begin(&r)
		copy_buffer_to_buffer(&r, slab_gpu(&d, slabs[0]), slab_gpu(&d, slabs[1]), n)
		barrier(&r, {.Copy}, {.Host})
		if !testing.expect(t, wait(&d, submit(&r), WAIT_LIMIT), "wait timed out") do return
		into := slab_cpu(&d, slabs[1])
		same := 0
		for k in 0 ..< n do if into[k] == u8(k * 7) do same += 1
		testing.expectf(t, same == n, "%d of %d bytes copied within a block", same, n)
	}

	// slab_find: a pointer inside a slab, and one just past a slab's end.
	{
		row := &d.slabs[slots_check(&d.slab_slots, u32(slabs[5]))]
		found, off, ok := slab_find(&d, row.gpu + 12)
		testing.expect(t, ok && found == row && off == 12)
		if row.size % SLAB_ALIGN != 0 {
			_, _, past := slab_find(&d, row.gpu + Gpu_Ptr(row.size))
			testing.expect(t, !past, "a pointer past a slab's end found a slab")
		}
	}

	// Free every other, make as many again: the room is reused.
	before := blocks(&d)
	start = time.tick_now()
	for i := 0; i < N; i += 2 do slab_destroy(&d, slabs[i])
	for i := 0; i < N; i += 2 {
		err: Error
		slabs[i], err = slab_create(&d, kinds[i], sizes[i])
		if !testing.expectf(t, err == .None, "slab %d again: %v", i, err) do return
	}
	again := time.tick_since(start)
	testing.expectf(t, blocks(&d) == before, "remade slabs took %d blocks where %d held them", blocks(&d), before)
	if !disjoint(t, &d, slabs[:]) do return
	fmt.printfln("%s: %d slabs freed and made again in %.2f ms", d.name, N / 2, time.duration_milliseconds(again))

	// Over half a block: its own block, freed with it.
	before = blocks(&d)
	big, gerr := slab_create(&d, .Gpu_Only, BLOCK_SIZE / 2 + 1)
	if !testing.expect_value(t, gerr, Error.None) do return
	big_row := &d.slabs[slots_check(&d.slab_slots, u32(big))]
	testing.expect(t, d.blocks[big_row.block].own && blocks(&d) == before + 1)
	slab_destroy(&d, big)
	testing.expect_value(t, blocks(&d), before)

	for s in slabs do slab_destroy(&d, s)
	per_kind: [Memory_Kind]int
	for live, i in d.block_slots.live do if live && !d.blocks[i].images do per_kind[d.blocks[i].kind] += 1
	for n, k in per_kind do testing.expectf(t, n <= 1, "%v keeps %d blocks with no slabs", k, n)
	testing.expect_value(t, len(d.by_address), 0)
	testing.expect_value(t, d.validation_errors, 0)
}

// A shared block's TLSF (tlsf.odin), with no device. An exact hole is used
// first: a 64 KB range freed between two in use is where the next 64 KB
// goes, not the block's tail. Then 20,000 random takes and gives of mostly
// small sizes, some up to half a block. After each, the ranges tile the
// block both ways, no two free ones touch, each free one is in its class's
// list (linked both ways) and the bitmaps say which lists hold one; a take
// succeeds exactly when some free range holds it, and what it returns
// overlaps nothing in use, at the alignment asked for (the range before an
// aligned start stays free). Given everything back, the block is one free
// range.
@(test)
test_tlsf :: proc(t: ^testing.T) {
	tl: Tlsf
	tlsf_init(&tl, BLOCK_UNITS, context.allocator)
	defer tlsf_destroy(&tl)
	{
		a, a_at, _ := tlsf_take(&tl, 256)
		p, _, _ := tlsf_take(&tl, 1)
		tlsf_give(&tl, a)
		b, b_at, _ := tlsf_take(&tl, 256)
		testing.expectf(t, b_at == a_at, "a 64 KB take went to %d, not the hole at %d", b_at, a_at)
		tlsf_give(&tl, b)
		tlsf_give(&tl, p)
	}
	Used :: struct {
		range, offset, units: i32,
	}
	used := make([dynamic]Used, context.temp_allocator)
	seed := u64(0x9E3779B97F4A7C15)
	next :: proc(s: ^u64) -> u64 {
		s^ ~= s^ << 13
		s^ ~= s^ >> 7
		s^ ~= s^ << 17
		return s^
	}
	// Walks the block's ranges and the free lists; returns the largest free
	// range.
	check :: proc(t: ^testing.T, tl: ^Tlsf) -> (largest: i32, ok: bool) {
		spare := make(map[i32]bool, context.temp_allocator)
		for i in tl.spare do spare[i] = true
		first := i32(-1)
		for r, i in tl.ranges do if !spare[i32(i)] && r.prev < 0 do first = i32(i)
		at, free_n, prev_free := i32(0), 0, false
		for i := first; i >= 0; i = tl.ranges[i].next {
			r := tl.ranges[i]
			testing.expectf(t, r.offset == at, "range %d at %d, after the last ending at %d", i, r.offset, at) or_return
			if r.next >= 0 do testing.expectf(t, tl.ranges[r.next].prev == i, "range %d's next doesn't point back", i) or_return
			testing.expectf(t, !(r.free && prev_free), "free ranges touch at %d", at) or_return
			if r.free {
				free_n += 1
				largest = max(largest, r.units)
			}
			prev_free = r.free
			at += r.units
		}
		testing.expectf(t, at == BLOCK_UNITS, "the ranges cover %d of %d units", at, BLOCK_UNITS) or_return
		listed := 0
		for fl in 0 ..< FL_COUNT {
			testing.expect(t, (tl.fl & (1 << u32(fl)) != 0) == (tl.sl[fl] != 0), "first-level bitmap") or_return
			for sl in 0 ..< SL_COUNT {
				testing.expect(t, (tl.sl[fl] & (1 << u32(sl)) != 0) == (tl.heads[fl][sl] >= 0), "second-level bitmap") or_return
				if h := tl.heads[fl][sl]; h >= 0 do testing.expect(t, tl.ranges[h].prev_free == -1, "a list's head has a free range before it") or_return
				for i := tl.heads[fl][sl]; i >= 0; i = tl.ranges[i].next_free {
					if n := tl.ranges[i].next_free; n >= 0 do testing.expect(t, tl.ranges[n].prev_free == i, "a free list's links disagree") or_return
					cf, cs := tlsf_class(tl.ranges[i].units)
					testing.expect(t, tl.ranges[i].free && cf == i32(fl) && cs == i32(sl), "a free list holds a range of another class, or one in use") or_return
					listed += 1
				}
			}
		}
		testing.expectf(t, listed == free_n, "%d ranges listed, %d free", listed, free_n) or_return
		return largest, true
	}
	for op in 0 ..< 20_000 {
		largest, ok := check(t, &tl)
		if !ok do return
		roll := next(&seed) % 100
		if len(used) == 0 || roll < 55 {
			units := i32(1 + next(&seed) % 64)
			if roll < 5 do units = i32(1 + next(&seed) % (BLOCK_UNITS / 2))
			else if roll < 20 do units = i32(1 + next(&seed) % 2048)
			// A quarter at a larger alignment, up to 64 KB, as textures take.
			align := i32(1)
			if next(&seed) % 4 == 0 do align = 1 << u32(next(&seed) % 9)
			r, at, took := tlsf_take(&tl, units, align)
			if !testing.expectf(t, took == (largest >= units + align - 1), "op %d: took %d units at %d: %v, with the largest free range %d", op, units, align, took, largest) do return
			if !took do continue
			testing.expect(t, at >= 0 && at + units <= BLOCK_UNITS)
			if !testing.expectf(t, at % align == 0, "op %d: %d units at %d went to %d", op, units, align, at) do return
			for u in used do if !testing.expectf(t, at + units <= u.offset || u.offset + u.units <= at, "op %d: [%d, %d) overlaps [%d, %d)", op, at, at + units, u.offset, u.offset + u.units) do return
			append(&used, Used{r, at, units})
		} else {
			k := int(next(&seed) % u64(len(used)))
			tlsf_give(&tl, used[k].range)
			unordered_remove(&used, k)
		}
	}
	for u in used do tlsf_give(&tl, u.range)
	clear(&used)
	largest, ok := check(t, &tl)
	if ok do testing.expect_value(t, largest, i32(BLOCK_UNITS))
}

// Draws (optionally) over a clear, copies the target to a CPU-read slab and
// returns its pixels. With no triangles it draws one, with push as its push
// block. `written`: the stages in which earlier submits wrote the textures
// the draw samples, which a barrier orders it after.
// Readies new textures for use in a submit of their own, as a caller that
// makes textures away from the recorder that first uses them does: a
// texture_init in any earlier submit orders that use.
@(private)
init_fresh :: proc(d: ^Device, texs: ..Texture) {
	r: Recorder
	if recorder_init(d, &r) != .None do return
	defer recorder_destroy(&r)
	begin(&r)
	for tex in texs do texture_init(&r, tex)
	wait(d, submit(&r), WAIT_LIMIT)
}

@(private = "file")
render :: proc(t: ^testing.T, d: ^Device, clear: [4]f32, pipeline: Graphics_Pipeline, tris: []Tri = nil, push: []u8 = nil, written: Stages = {}) -> (pixels: [W * H][4]u8, ok: bool) {
	target, terr := texture_create(d, {width = W, height = H, format = .RGBA8_Unorm, usage = {.Color_Target}})
	testing.expect_value(t, terr, Error.None) or_return
	init_fresh(d, target)
	defer texture_destroy(d, target)
	slab, serr := slab_create(d, .Cpu_Read, W * H * 4)
	testing.expect_value(t, serr, Error.None) or_return
	defer slab_destroy(d, slab)
	r: Recorder
	testing.expect_value(t, recorder_init(d, &r), Error.None) or_return
	defer recorder_destroy(&r)

	begin(&r)
	if written != {} do barrier(&r, written, {.Fragment})
	pass := Pass{}
	pass.colors[0] = {texture = target, load = .Clear, clear = clear}
	pass_begin(&r, pass)
	if pipeline != 0 && len(tris) == 0 do draw_bytes(&r, pipeline, push, 3)
	for &tri in tris do draw(&r, pipeline, &tri, 3)
	pass_end(&r)
	barrier(&r, {.Color_Output}, {.Copy})
	copy_texture_to_buffer(&r, target, slab_gpu(d, slab))
	barrier(&r, {.Copy}, {.Host})
	point := submit(&r)
	testing.expect(t, wait(d, point, WAIT_LIMIT), "wait timed out") or_return
	testing.expect(t, done(d, point)) or_return
	copy(([^]u8)(&pixels[0])[:size_of(pixels)], slab_cpu(d, slab))
	return pixels, true
}

@(test)
test_clear_readback :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	pixels, ok := render(t, &d, {0, 0, 1, 1}, 0)
	if !ok do return
	wrong := 0
	for p in pixels do if p != {0, 0, 255, 255} do wrong += 1
	testing.expectf(t, wrong == 0, "%d of %d pixels aren't the clear colour; first is %v", wrong, W * H, pixels[0])
	testing.expect_value(t, d.validation_errors, 0)
}

// The corner triangle covers the top half's left part: +Y is up.
@(test)
test_draw_y_up :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	pipeline, err := pipeline_create(&d, {vertex = CORNER, fragment = GREEN, colors = {{format = .RGBA8_Unorm}, {}, {}, {}}})
	if !testing.expect_value(t, err, Error.None) do return
	defer pipeline_destroy(&d, pipeline)
	pixels, ok := render(t, &d, {0, 0, 1, 1}, pipeline)
	if !ok do return
	GREEN_PX :: [4]u8{0, 255, 0, 255}
	BLUE_PX :: [4]u8{0, 0, 255, 255}
	testing.expectf(t, pixels[2 * W + 2] == GREEN_PX, "top-left pixel %v, want green", pixels[2 * W + 2])
	testing.expectf(t, pixels[(H - 3) * W + 2] == BLUE_PX, "bottom-left pixel %v, want the clear colour", pixels[(H - 3) * W + 2])
	testing.expectf(t, pixels[(H - 3) * W + W - 3] == BLUE_PX, "bottom-right pixel %v, want the clear colour", pixels[(H - 3) * W + W - 3])
	green := 0
	for p in pixels do if p == GREEN_PX do green += 1
	// Half the top half: a quarter of the target, give or take the diagonal.
	testing.expectf(t, abs(green - W * H / 4) <= W, "%d green pixels, want about %d", green, W * H / 4)
	testing.expect_value(t, d.validation_errors, 0)
}

@(test)
test_timeline :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)
	begin(&r)
	a := submit(&r)
	testing.expect(t, wait(&d, a, WAIT_LIMIT))
	begin(&r)
	b := submit(&r)
	testing.expect(t, b > a)
	testing.expect(t, wait(&d, b, WAIT_LIMIT))
	testing.expect(t, done(&d, a) && done(&d, b))
	testing.expect(t, done(&d, 0))

	// A recorder made again at the same address, as a host may each frame:
	// its point still moves past what a library saw while recording into it.
	begin(&r)
	was := r.point
	testing.expect(t, wait(&d, submit(&r), WAIT_LIMIT))
	recorder_destroy(&r)
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	testing.expectf(t, r.point > was && r.point == submitted(&d), "a remade recorder's point is %d, after %d (newest %d)", r.point, was, submitted(&d))
	testing.expect_value(t, d.validation_errors, 0)
}

// Making a texture submits nothing and waits for nothing, and one never
// initialized can be destroyed: twenty are made with no submit between, and
// five destroyed before any. One made after a recorder began is initialized
// there right before its pass, with no barrier between, and cleared and
// read back. Another is initialized in a submit of its own and cleared and
// read back by the next, from another recorder, not waiting for the first:
// a texture_init in any earlier submit orders the use.
@(test)
test_texture_setup :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	desc := Texture_Desc{width = W, height = H, format = .RGBA8_Unorm, usage = {.Sampled, .Color_Target}}
	before := submitted(&d)
	made: [20]Texture
	for &tex in made {
		err: Error
		tex, err = texture_create(&d, desc)
		if !testing.expect_value(t, err, Error.None) do return
	}
	testing.expectf(t, submitted(&d) == before, "making textures submitted: the newest point is %d, was %d", submitted(&d), before)
	for tex in made[:5] do texture_destroy(&d, tex)
	for tex in made[5:] do texture_destroy(&d, tex)

	slab, serr := slab_create(&d, .Cpu_Read, 2 * W * H * 4)
	if !testing.expect_value(t, serr, Error.None) do return
	defer slab_destroy(&d, slab)
	r, next: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)
	if !testing.expect_value(t, recorder_init(&d, &next), Error.None) do return
	defer recorder_destroy(&next)
	clear_and_read :: proc(r: ^Recorder, d: ^Device, tex: Texture, colour: [4]f32, to: Gpu_Ptr) {
		pass := Pass{}
		pass.colors[0] = {texture = tex, load = .Clear, clear = colour}
		pass_begin(r, pass)
		pass_end(r)
		barrier(r, {.Color_Output}, {.Copy})
		copy_texture_to_buffer(r, tex, to)
		barrier(r, {.Copy}, {.Host})
	}

	begin(&r)
	target, terr := texture_create(&d, desc)
	if !testing.expect_value(t, terr, Error.None) do return
	defer texture_destroy(&d, target)
	texture_init(&r, target)
	clear_and_read(&r, &d, target, {1, 0, 0, 1}, slab_gpu(&d, slab))
	first := submit(&r)

	late, lerr := texture_create(&d, desc)
	if !testing.expect_value(t, lerr, Error.None) do return
	defer texture_destroy(&d, late)
	begin(&next)
	texture_init(&next, late)
	alone := submit(&next)
	if !testing.expect(t, wait(&d, first, WAIT_LIMIT)) do return
	begin(&r)
	clear_and_read(&r, &d, late, {0, 1, 0, 1}, slab_gpu(&d, slab) + W * H * 4)
	if !testing.expect(t, wait(&d, submit(&r), WAIT_LIMIT)) do return
	testing.expect(t, done(&d, alone))

	pixels := ([^][4]u8)(raw_data(slab_cpu(&d, slab)))[:2 * W * H]
	for want, k in ([2][4]u8{{255, 0, 0, 255}, {0, 255, 0, 255}}) {
		wrong := 0
		for p in pixels[k * W * H:][:W * H] do if p != want do wrong += 1
		testing.expectf(t, wrong == 0, "texture %d: %d of %d pixels aren't %v; first is %v", k, wrong, W * H, want, pixels[k * W * H])
	}
	testing.expect_value(t, d.validation_errors, 0)
}

// A texture's memory is a range of a block of textures, which holds no
// slab: twenty textures add at most one shared block of textures and share
// it, and a Gpu_Only slab is in a block of slabs. A texture over half a
// block has a block of its own, which goes with it. When eight 8 MB
// textures that spilled into more blocks go, one emptied block stays and the
// rest go, and the next such texture takes no new block. Textures made and
// freed in turn, each in ranges the last one gave back, leave a neighbour's
// pixels as they were.
@(test)
test_texture_memory :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	count :: proc(d: ^Device, own: bool) -> (n: int) {
		for live, i in d.block_slots.live do if live && d.blocks[i].images && d.blocks[i].own == own do n += 1
		return
	}
	shared, owned := count(&d, false), count(&d, true)
	desc := Texture_Desc{width = W, height = H, format = .RGBA8_Unorm, usage = {.Sampled, .Color_Target}}
	made: [20]Texture
	for &tex in made {
		err: Error
		tex, err = texture_create(&d, desc)
		if !testing.expect_value(t, err, Error.None) do return
	}
	defer for tex in made do texture_destroy(&d, tex)
	slab, serr := slab_create(&d, .Gpu_Only, 4096)
	if !testing.expect_value(t, serr, Error.None) do return
	defer slab_destroy(&d, slab)
	testing.expectf(t, count(&d, false) == max(shared, 1), "%d shared blocks of textures, from %d", count(&d, false), shared)
	first := d.textures[slots_check(&d.texture_slots, u32(made[0]))].block
	for tex in made do testing.expect(t, d.textures[slots_check(&d.texture_slots, u32(tex))].block == first, "the textures' memory is in more than one block")
	testing.expect(t, !d.blocks[d.slabs[slots_check(&d.slab_slots, u32(slab))].block].images, "a slab is in a block of textures")

	big, berr := texture_create(&d, {width = 4096, height = 2048, format = .RGBA8_Unorm, usage = {.Sampled}})
	if !testing.expect_value(t, berr, Error.None) do return
	testing.expect_value(t, count(&d, true), owned + 1)
	texture_destroy(&d, big)
	testing.expect_value(t, count(&d, true), owned)

	wide := Texture_Desc{width = 2048, height = 1024, format = .RGBA8_Unorm, usage = {.Sampled}}
	wides: [8]Texture
	for &w in wides {
		werr: Error
		w, werr = texture_create(&d, wide)
		if !testing.expect_value(t, werr, Error.None) do return
	}
	held := count(&d, false)
	testing.expectf(t, held >= max(shared, 1) + 2, "eight 8 MB textures took %d shared blocks of textures", held)
	for w in wides do texture_destroy(&d, w)
	testing.expectf(t, count(&d, false) == max(shared, 1) + 1, "%d shared blocks of textures after the 8 MB ones went, want the small ones' and one empty", count(&d, false))
	again, aerr := texture_create(&d, wide)
	if !testing.expect_value(t, aerr, Error.None) do return
	testing.expectf(t, count(&d, false) == max(shared, 1) + 1, "an 8 MB texture made a block where an empty one was kept")
	texture_destroy(&d, again)

	read, rerr := slab_create(&d, .Cpu_Read, W * H * 4)
	if !testing.expect_value(t, rerr, Error.None) do return
	defer slab_destroy(&d, read)
	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)
	// Clears `tex` to `colour` (unless it's nil), copies it out and counts
	// the pixels that aren't `want`.
	wrong :: proc(t: ^testing.T, d: ^Device, r: ^Recorder, tex: Texture, read: Slab, colour: Maybe([4]f32), want: [4]u8) -> int {
		begin(r)
		if c, ok := colour.?; ok {
			// Cleared whole: its bytes taken as fresh (the last texture in
			// them was waited for), so initialized right before the pass.
			texture_init(r, tex)
			pass := Pass{}
			pass.colors[0] = {texture = tex, load = .Clear, clear = c}
			pass_begin(r, pass)
			pass_end(r)
			barrier(r, {.Color_Output}, {.Copy})
		}
		copy_texture_to_buffer(r, tex, slab_gpu(d, read))
		barrier(r, {.Copy}, {.Host})
		if !testing.expect(t, wait(d, submit(r), WAIT_LIMIT)) do return W * H
		pixels: [W * H][4]u8
		copy(([^]u8)(&pixels[0])[:size_of(pixels)], slab_cpu(d, read))
		n := 0
		for p in pixels do if p != want do n += 1
		return n
	}
	BLUE :: [4]u8{0, 0, 255, 255}
	RED :: [4]u8{255, 0, 0, 255}
	testing.expect_value(t, wrong(t, &d, &r, made[10], read, [4]f32{0, 0, 1, 1}, BLUE), 0)
	for _ in 0 ..< 8 {
		churn, cerr := texture_create(&d, desc)
		if !testing.expect_value(t, cerr, Error.None) do return
		testing.expect_value(t, wrong(t, &d, &r, churn, read, [4]f32{1, 0, 0, 1}, RED), 0)
		texture_destroy(&d, churn)
	}
	testing.expect_value(t, wrong(t, &d, &r, made[10], read, nil, BLUE), 0)
	testing.expect_value(t, d.validation_errors, 0)
}

// Blocks grow with need. A new device's shared blocks are all
// MIN_BLOCK_SIZE. A 6 MB texture, more than twice the largest block, takes
// one of 8 MB, the power of two that holds it; 1 MB textures made until
// three more blocks open take blocks twice the size before, up to
// BLOCK_SIZE. With them all freed, the largest emptied block is the one
// kept, so a 12 MB texture takes no new block.
@(test)
test_block_growth :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	for live, i in d.block_slots.live do if live && !d.blocks[i].own {
		testing.expectf(t, d.blocks[i].size == MIN_BLOCK_SIZE, "a new device holds a shared block of %d bytes", d.blocks[i].size)
	}
	seen: [MAX_BLOCKS]bool
	for live, i in d.block_slots.live do seen[i] = live
	opened: [dynamic]int // the sizes of the blocks the textures opened, in turn
	defer delete(opened)
	made: [dynamic]Texture
	defer delete(made)
	add :: proc(t: ^testing.T, d: ^Device, desc: Texture_Desc, made: ^[dynamic]Texture, seen: ^[MAX_BLOCKS]bool, opened: ^[dynamic]int) -> bool {
		tex, err := texture_create(d, desc)
		if !testing.expect_value(t, err, Error.None) do return false
		append(made, tex)
		b := d.textures[slots_check(&d.texture_slots, u32(tex))].block
		if !seen[b] {
			seen[b] = true
			append(opened, d.blocks[b].size)
		}
		return true
	}
	if !add(t, &d, {width = 1536, height = 1024, format = .RGBA8_Unorm, usage = {.Sampled}}, &made, &seen, &opened) do return
	for len(opened) < 4 && len(made) < 200 {
		if !add(t, &d, {width = 512, height = 512, format = .RGBA8_Unorm, usage = {.Sampled}}, &made, &seen, &opened) do return
	}
	testing.expectf(t, slice.equal(opened[:], []int{8 << 20, 16 << 20, BLOCK_SIZE, BLOCK_SIZE}), "the textures opened blocks of %v bytes", opened[:])

	for tex in made do texture_destroy(&d, tex)
	kept := 0
	for live, i in d.block_slots.live do if live && d.blocks[i].images && !d.blocks[i].own && d.blocks[i].used == 0 {
		kept += 1
		testing.expectf(t, d.blocks[i].size == BLOCK_SIZE, "the empty block kept is %d bytes", d.blocks[i].size)
	}
	testing.expect_value(t, kept, 1)
	blocks := 0
	for live in d.block_slots.live do if live do blocks += 1
	big, berr := texture_create(&d, {width = 2048, height = 1536, format = .RGBA8_Unorm, usage = {.Sampled}})
	if !testing.expect_value(t, berr, Error.None) do return
	after := 0
	for live in d.block_slots.live do if live do after += 1
	testing.expectf(t, after == blocks, "a 12 MB texture made a block: %d blocks, from %d", after, blocks)
	texture_destroy(&d, big)
	testing.expect_value(t, d.validation_errors, 0)
}

// Textures placed in a caller's heap. texture_size_align gives a size and
// a power-of-two alignment; two textures placed side by side, initialized
// as fresh bytes, are cleared to two colours and read back. In the same
// submit, a third placed over the first's bytes after the first's last use
// (texture_init before the barrier that orders it after that copy) is
// cleared and read back, and each readback holds its own colour. The third
// is then sampled, through its table slot, in a draw that holds its colour.
// The heap's textures go before it.
@(test)
test_texture_place :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	desc := Texture_Desc{width = W, height = H, format = .RGBA8_Unorm, usage = {.Color_Target, .Sampled}}
	size, align, err := texture_size_align(&d, desc)
	if !testing.expect_value(t, err, Error.None) do return
	testing.expectf(t, size >= W * H * 4 && align > 0 && align & (align - 1) == 0, "size %d, alignment %d", size, align)
	second := (size + align - 1) &~ (align - 1)
	heap, herr := heap_create(&d, second + size)
	if !testing.expect_value(t, herr, Error.None) do return
	a, aerr := texture_place(&d, desc, heap, 0)
	b, berr := texture_place(&d, desc, heap, second)
	if !testing.expect(t, aerr == .None && berr == .None) do return
	ONE :: W * H * 4
	read, rerr := slab_create(&d, .Cpu_Read, 3 * ONE)
	if !testing.expect_value(t, rerr, Error.None) do return
	defer slab_destroy(&d, read)
	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)
	clear_to :: proc(r: ^Recorder, tex: Texture, colour: [4]f32) {
		pass := Pass{}
		pass.colors[0] = {texture = tex, load = .Clear, clear = colour}
		pass_begin(r, pass)
		pass_end(r)
	}

	begin(&r)
	texture_init(&r, a)
	texture_init(&r, b)
	barrier(&r, {}, {.Color_Output})
	clear_to(&r, a, {1, 0, 0, 1})
	clear_to(&r, b, {0, 0, 1, 1})
	barrier(&r, {.Color_Output}, {.Copy})
	copy_texture_to_buffer(&r, a, slab_gpu(&d, read))
	copy_texture_to_buffer(&r, b, slab_gpu(&d, read) + ONE)
	c, cerr := texture_place(&d, desc, heap, 0)
	if !testing.expect_value(t, cerr, Error.None) do return
	texture_init(&r, c)
	barrier(&r, {.Copy}, {.Color_Output})
	clear_to(&r, c, {0, 1, 0, 1})
	barrier(&r, {.Color_Output}, {.Copy})
	copy_texture_to_buffer(&r, c, slab_gpu(&d, read) + 2 * ONE)
	barrier(&r, {.Copy}, {.Host})
	if !testing.expect(t, wait(&d, submit(&r), WAIT_LIMIT), "wait timed out") do return

	got := slab_cpu(&d, read)
	for want, k in ([3][4]u8{{255, 0, 0, 255}, {0, 0, 255, 255}, {0, 255, 0, 255}}) {
		wrong := 0
		for i in 0 ..< W * H do if ([4]u8{got[k * ONE + 4 * i], got[k * ONE + 4 * i + 1], got[k * ONE + 4 * i + 2], got[k * ONE + 4 * i + 3]}) != want do wrong += 1
		testing.expectf(t, wrong == 0, "readback %d: %d of %d pixels aren't %v", k, wrong, W * H, want)
	}
	sprites, perr := pipeline_create(&d, {vertex = SPRITE_VERT, fragment = SPRITE_FRAG, colors = {{format = .RGBA8_Unorm}, {}, {}, {}}})
	if !testing.expect_value(t, perr, Error.None) do return
	defer pipeline_destroy(&d, sprites)
	verts, verr := slab_create(&d, .Cpu_Write, 3 * size_of(Vertex))
	if !testing.expect_value(t, verr, Error.None) do return
	defer slab_destroy(&d, verts)
	v := ([^]Vertex)(raw_data(slab_cpu(&d, verts)))[:3]
	v[0] = {pos = {-1, -1, 0}, uv = {0, 1}}
	v[1] = {pos = {3, -1, 0}, uv = {2, 1}}
	v[2] = {pos = {-1, 3, 0}, uv = {0, -1}}
	sprite := Sprite{verts = slab_gpu(&d, verts), tex = c, smp = sampler({filter = .Nearest})}
	drawn, ok := render(t, &d, {0, 0, 0, 0}, sprites, push = ([^]u8)(&sprite)[:size_of(sprite)])
	if ok {
		wrong := 0
		for p in drawn do if p != {0, 255, 0, 255} do wrong += 1
		testing.expectf(t, wrong == 0, "%d of %d pixels sampled from the placed texture aren't its green; pixel 0 is %v", wrong, W * H, drawn[0])
	}
	texture_destroy(&d, c)
	texture_destroy(&d, a)
	texture_destroy(&d, b)
	heap_destroy(&d, heap)
	testing.expect_value(t, d.validation_errors, 0)
}

// Timed passes' ticks: the GPU's clock at each one's start and end, read
// once the submit is done. A pass drawing a large triangle a hundred times
// over takes longer than one only clearing (at the median of 20 rounds), an
// untimed pass between them takes no ticks, and each round's ticks come
// after the last round's (on Metal a resolve on the GPU read stale fragment
// samples). Beginning again drops them. A device with no timestamps keeps
// none.
@(test)
test_pass_ticks :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	if d.tick_ns == 0 {
		fmt.printfln("no timestamps on %s: skipped", d.name)
		return
	}
	SIZE :: 512
	target, terr := texture_create(&d, {width = SIZE, height = SIZE, format = .RGBA8_Unorm, usage = {.Color_Target}})
	if !testing.expect_value(t, terr, Error.None) do return
	init_fresh(&d, target)
	defer texture_destroy(&d, target)
	pipeline, perr := pipeline_create(&d, {vertex = TRI_VERT, fragment = TRI_FRAG, colors = {{format = .RGBA8_Unorm}, {}, {}, {}}})
	if !testing.expect_value(t, perr, Error.None) do return
	defer pipeline_destroy(&d, pipeline)
	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)

	tri := Tri{color = {1, 0.5, 0.25, 1}, offset = {-1, -1}, size = 2}
	last: u64
	// Each round's times, compared at their medians: one round can be
	// slowed on a busy machine (lavapipe's clear once took longer than its
	// draw under GPU-assisted validation).
	clears, draws: [20]f64
	for round in 0 ..< 20 {
		begin(&r)
		pass := Pass{timed = true}
		pass.colors[0] = {texture = target, load = .Clear, clear = {0, 0, 0, 1}}
		pass_begin(&r, pass)
		pass_end(&r)
		barrier(&r, {.Color_Output}, {.Color_Output})
		pass.timed = false
		pass_begin(&r, pass)
		draw(&r, pipeline, &tri, 3)
		pass_end(&r)
		barrier(&r, {.Color_Output}, {.Color_Output})
		pass.timed = true
		pass.colors[0].load = .Load
		pass_begin(&r, pass)
		draw(&r, pipeline, &tri, 3, 100)
		pass_end(&r)
		if !testing.expect(t, wait(&d, submit(&r), WAIT_LIMIT), "wait timed out") do return
		ticks: [3][2]u64
		if !testing.expect_value(t, pass_ticks(&r, ticks[:]), 2) do return
		clear_ns := f64(ticks[0][1] - ticks[0][0]) * d.tick_ns
		draw_ns := f64(ticks[1][1] - ticks[1][0]) * d.tick_ns
		if round < 3 do fmt.printfln("%s round %d: clear pass %.1f µs, 100 triangles %.1f µs (%.3f ns a tick)", d.name, round, clear_ns / 1000, draw_ns / 1000, d.tick_ns)
		for p in ticks[:2] {
			testing.expectf(t, p[0] > last && p[1] >= p[0], "round %d: ticks %v, after %d", round, p, last)
			testing.expectf(t, f64(p[1] - p[0]) * d.tick_ns < 1e9, "round %d: a pass of %v ticks", round, p[1] - p[0])
		}
		clears[round], draws[round] = clear_ns, draw_ns
		last = ticks[1][1]
	}
	slice.sort(clears[:])
	slice.sort(draws[:])
	testing.expectf(t, draws[10] > clears[10], "median of 20: 100 triangles in %.1f µs, a clear in %.1f µs", draws[10] / 1000, clears[10] / 1000)
	begin(&r)
	ticks: [2][2]u64
	testing.expect_value(t, pass_ticks(&r, ticks[:]), 0)
	testing.expect(t, wait(&d, submit(&r), WAIT_LIMIT), "wait timed out")
	testing.expect_value(t, d.validation_errors, 0)
}

// Two triangles from one pipeline, each placed and coloured by its own push
// block: the vertex stage reads offset and size, the fragment stage color.
@(test)
test_push_triangles :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	pipeline, err := pipeline_create(&d, {vertex = TRI_VERT, fragment = TRI_FRAG, colors = {{format = .RGBA8_Unorm}, {}, {}, {}}})
	if !testing.expect_value(t, err, Error.None) do return
	defer pipeline_destroy(&d, pipeline)
	tris := []Tri {
		{color = {1, 0, 0, 1}, offset = {-0.9, 0.1}, size = 0.8}, // the top-left quarter
		{color = {0, 1, 0, 1}, offset = {0.1, -0.9}, size = 0.8}, // the bottom-right quarter
	}
	pixels, ok := render(t, &d, {0, 0, 1, 1}, pipeline, tris)
	if !ok do return
	RED :: [4]u8{255, 0, 0, 255}
	GREEN_PX :: [4]u8{0, 255, 0, 255}
	BLUE_PX :: [4]u8{0, 0, 255, 255}
	// Clip (-0.7, 0.3) and (0.3, -0.7), inside each triangle; and the other
	// two quarters' centres, inside neither.
	at :: proc(p: ^[W * H][4]u8, cx, cy: f32) -> [4]u8 {
		x := int((cx + 1) / 2 * W)
		y := int((1 - cy) / 2 * H)
		return p[y * W + x]
	}
	testing.expectf(t, at(&pixels, -0.7, 0.3) == RED, "top-left triangle %v, want red", at(&pixels, -0.7, 0.3))
	testing.expectf(t, at(&pixels, 0.3, -0.7) == GREEN_PX, "bottom-right triangle %v, want green", at(&pixels, 0.3, -0.7))
	testing.expectf(t, at(&pixels, 0.5, 0.5) == BLUE_PX, "top-right quarter %v, want the clear colour", at(&pixels, 0.5, 0.5))
	testing.expectf(t, at(&pixels, -0.5, -0.5) == BLUE_PX, "bottom-left quarter %v, want the clear colour", at(&pixels, -0.5, -0.5))
	red, green := 0, 0
	for p in pixels {
		if p == RED do red += 1
		if p == GREEN_PX do green += 1
	}
	// Each triangle covers 0.32 of a quarter's area, 0.08 of the target.
	want := W * H * 8 / 100
	testing.expectf(t, abs(red - want) <= W && abs(green - want) <= W, "%d red and %d green pixels, want about %d each", red, green, want)
	testing.expect_value(t, d.validation_errors, 0)
}

// A headless surface (VK_EXT_headless_surface, or a CAMetalLayer in no view):
// three frames at one size, then three at another, so the swapchain is made
// again and its images and semaphores rotate. Each frame draws the push
// triangles into the acquired image and reads it back. A last frame draws
// them into a 4x target that resolves straight into the acquired image.
@(test)
test_surface_headless :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	s, err := surface_create(&d, {})
	if err == .No_Surface {
		fmt.println("no headless surface on this device: skipped")
		return
	}
	if !testing.expect_value(t, err, Error.None) do return
	defer surface_destroy(&d, s)
	format := surface_format(&d, s)
	testing.expect(t, format == .BGRA8_Unorm || format == .RGBA8_Unorm)
	pipeline, perr := pipeline_create(&d, {vertex = TRI_VERT, fragment = TRI_FRAG, colors = {{format = format}, {}, {}, {}}})
	if !testing.expect_value(t, perr, Error.None) do return
	defer pipeline_destroy(&d, pipeline)
	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)

	// The bytes of an RGBA colour in the surface's format.
	bytes :: proc(format: Format, c: [4]u8) -> [4]u8 {
		return {c[2], c[1], c[0], c[3]} if format == .BGRA8_Unorm else c
	}
	tris := []Tri {
		{color = {1, 0, 0, 1}, offset = {-0.9, 0.1}, size = 0.8},
		{color = {0, 1, 0, 1}, offset = {0.1, -0.9}, size = 0.8},
	}
	sizes := [2][2]u32{{W, H}, {W / 2, H / 2}}
	waited, shown := 0, 0
	for size in sizes {
		for frame in 0 ..< 3 {
			// The frame before this one is shown, or the wait gives up.
			waited += 1
			if surface_wait(&d, s, 500 * time.Millisecond) do shown += 1
			begin(&r)
			tex, ok := acquire(&r, s, size.x, size.y)
			if !testing.expectf(t, ok, "%dx%d frame %d: no image", size.x, size.y, frame) do return
			// The surface may set the size itself (SwiftShader's headless one is
			// 1280x720): read back and check what was acquired.
			w, h := texture_size(&d, tex)
			slab, serr := slab_create(&d, .Cpu_Read, int(w * h * 4))
			if !testing.expect_value(t, serr, Error.None) do return
			defer slab_destroy(&d, slab)
			pass := Pass{}
			pass.colors[0] = {texture = tex, load = .Clear, clear = {0, 0, 1, 1}}
			pass_begin(&r, pass)
			for &tri in tris do draw(&r, pipeline, &tri, 3)
			pass_end(&r)
			barrier(&r, {.Color_Output}, {.Copy})
			copy_texture_to_buffer(&r, tex, slab_gpu(&d, slab))
			barrier(&r, {.Copy}, {.Host})
			point := submit(&r)
			if !testing.expect(t, wait(&d, point, WAIT_LIMIT), "wait timed out") do return
			px := ([^][4]u8)(raw_data(slab_cpu(&d, slab)))[:w * h]
			at :: proc(px: [][4]u8, w, h: u32, cx, cy: f32) -> [4]u8 {
				return px[u32((1 - cy) / 2 * f32(h)) * w + u32((cx + 1) / 2 * f32(w))]
			}
			testing.expectf(t, at(px, w, h, -0.7, 0.3) == bytes(format, {255, 0, 0, 255}), "%dx%d frame %d: top-left %v", size.x, size.y, frame, at(px, w, h, -0.7, 0.3))
			testing.expectf(t, at(px, w, h, 0.3, -0.7) == bytes(format, {0, 255, 0, 255}), "%dx%d frame %d: bottom-right %v", size.x, size.y, frame, at(px, w, h, 0.3, -0.7))
			testing.expectf(t, at(px, w, h, 0.5, 0.5) == bytes(format, {0, 0, 255, 255}), "%dx%d frame %d: top-right %v", size.x, size.y, frame, at(px, w, h, 0.5, 0.5))
		}
	}

	// A headless surface shows each frame as it is presented, or, with no
	// present wait, surface_wait doesn't wait.
	testing.expectf(t, shown == waited, "surface_wait: %d of %d frames shown in time (present wait: %v)", shown, waited, d.present_wait)
	multi, merr := pipeline_create(&d, {vertex = TRI_VERT, fragment = TRI_FRAG, colors = {{format = format}, {}, {}, {}}, samples = 4})
	if !testing.expect_value(t, merr, Error.None) do return
	defer pipeline_destroy(&d, multi)
	begin(&r)
	tex, ok := acquire(&r, s, W, H)
	if !testing.expect(t, ok, "resolve frame: no image") do return
	w, h := texture_size(&d, tex)
	samples, terr := texture_create(&d, {width = w, height = h, format = format, usage = {.Color_Target}, samples = 4})
	if !testing.expect_value(t, terr, Error.None) do return
	init_fresh(&d, samples)
	defer texture_destroy(&d, samples)
	slab, serr := slab_create(&d, .Cpu_Read, int(w * h * 4))
	if !testing.expect_value(t, serr, Error.None) do return
	defer slab_destroy(&d, slab)
	pass := Pass{}
	pass.colors[0] = {texture = samples, load = .Clear, store = .Dont_Care, clear = {0, 0, 1, 1}, resolve = tex}
	pass_begin(&r, pass)
	for &tri in tris do draw(&r, multi, &tri, 3)
	pass_end(&r)
	barrier(&r, {.Color_Output}, {.Copy})
	copy_texture_to_buffer(&r, tex, slab_gpu(&d, slab))
	barrier(&r, {.Copy}, {.Host})
	if !testing.expect(t, wait(&d, submit(&r), WAIT_LIMIT), "wait timed out") do return
	px := ([^][4]u8)(raw_data(slab_cpu(&d, slab)))[:w * h]
	at :: proc(px: [][4]u8, w, h: u32, cx, cy: f32) -> [4]u8 {
		return px[u32((1 - cy) / 2 * f32(h)) * w + u32((cx + 1) / 2 * f32(w))]
	}
	testing.expectf(t, at(px, w, h, -0.7, 0.3) == bytes(format, {255, 0, 0, 255}), "resolve frame: top-left %v", at(px, w, h, -0.7, 0.3))
	testing.expectf(t, at(px, w, h, 0.5, 0.5) == bytes(format, {0, 0, 255, 255}), "resolve frame: top-right %v", at(px, w, h, 0.5, 0.5))
	testing.expect_value(t, d.validation_errors, 0)
}

// Indexed quads with reversed-Z depth. A near quad (0.75) and a far one
// (0.25) overlap, drawn in both orders from 16- and 32-bit indices at offsets
// in a CPU-written slab; the near one wins the overlap either way. A third,
// drawn with base vertex 4, lands one unit right, as gl_VertexID includes
// the base vertex.
@(test)
test_indexed_depth :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	pipeline, err := pipeline_create(&d, {
		vertex = QUAD_VERT,
		fragment = QUAD_FRAG,
		colors = {{format = .RGBA8_Unorm}, {}, {}, {}},
		depth_format = .D32_Float,
		depth = {compare = .Greater, write = true},
	})
	if !testing.expect_value(t, err, Error.None) do return
	defer pipeline_destroy(&d, pipeline)
	color, cerr := texture_create(&d, {width = W, height = H, format = .RGBA8_Unorm, usage = {.Color_Target}})
	if !testing.expect_value(t, cerr, Error.None) do return
	init_fresh(&d, color)
	defer texture_destroy(&d, color)
	depth, derr := texture_create(&d, {width = W, height = H, format = .D32_Float, usage = {.Depth_Target}})
	if !testing.expect_value(t, derr, Error.None) do return
	init_fresh(&d, depth)
	defer texture_destroy(&d, depth)

	// 16-bit indices at byte 16 and 32-bit ones at byte 32: one quad, twice.
	indices, ierr := slab_create(&d, .Cpu_Write, 64)
	if !testing.expect_value(t, ierr, Error.None) do return
	defer slab_destroy(&d, indices)
	cpu := slab_cpu(&d, indices)
	quad := [6]u32{0, 1, 2, 2, 1, 3}
	for v, i in quad {
		([^]u16)(&cpu[16])[i] = u16(v)
		([^]u32)(&cpu[32])[i] = v
	}
	u16_at := slab_gpu(&d, indices) + 16
	u32_at := slab_gpu(&d, indices) + 32

	readback, rerr := slab_create(&d, .Cpu_Read, W * H * 4)
	if !testing.expect_value(t, rerr, Error.None) do return
	defer slab_destroy(&d, readback)
	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)

	near := Quad{color = {1, 0, 0, 1}, offset = {-0.8, -0.5}, size = 1.0, depth = 0.75}
	far := Quad{color = {0, 1, 0, 1}, offset = {-0.2, -0.5}, size = 1.0, depth = 0.25}
	shifted := Quad{color = {1, 1, 0, 1}, offset = {-1.0, 0.6}, size = 0.3, depth = 0.5}
	RED :: [4]u8{255, 0, 0, 255}
	GREEN_PX :: [4]u8{0, 255, 0, 255}
	BLUE_PX :: [4]u8{0, 0, 255, 255}
	YELLOW :: [4]u8{255, 255, 0, 255}
	at :: proc(px: [][4]u8, cx, cy: f32) -> [4]u8 {
		return px[int((1 - cy) / 2 * H) * W + int((cx + 1) / 2 * W)]
	}
	for order in 0 ..< 2 {
		begin(&r)
		pass := Pass{}
		pass.colors[0] = {texture = color, load = .Clear, clear = {0, 0, 1, 1}}
		pass.depth = {texture = depth, load = .Clear, clear = 0}
		pass_begin(&r, pass)
		// Zero counts draw nothing on either backend, with no index data
		// behind them.
		draw_indexed(&r, pipeline, &near, Gpu_Ptr(0), .U16, 0)
		draw_indexed(&r, pipeline, &near, u16_at, .U16, 6, instance_count = 0)
		draw(&r, pipeline, &near, 0)
		if order == 0 {
			draw_indexed(&r, pipeline, &near, u16_at, .U16, 6)
			draw_indexed(&r, pipeline, &far, u32_at, .U32, 6)
		} else {
			draw_indexed(&r, pipeline, &far, u32_at, .U32, 6)
			draw_indexed(&r, pipeline, &near, u16_at, .U16, 6)
		}
		draw_indexed(&r, pipeline, &shifted, u16_at, .U16, 6, base_vertex = 4)
		pass_end(&r)
		barrier(&r, {.Color_Output}, {.Copy})
		copy_texture_to_buffer(&r, color, slab_gpu(&d, readback))
		barrier(&r, {.Copy}, {.Host})
		point := submit(&r)
		if !testing.expect(t, wait(&d, point, WAIT_LIMIT), "wait timed out") do return
		px := ([^][4]u8)(raw_data(slab_cpu(&d, readback)))[:W * H]
		testing.expectf(t, at(px, 0, 0) == RED, "order %d: the overlap is %v, want the near quad", order, at(px, 0, 0))
		testing.expectf(t, at(px, -0.6, 0) == RED, "order %d: the near quad alone is %v", order, at(px, -0.6, 0))
		testing.expectf(t, at(px, 0.6, 0) == GREEN_PX, "order %d: the far quad alone is %v", order, at(px, 0.6, 0))
		testing.expectf(t, at(px, 0.15, 0.75) == YELLOW, "order %d: base vertex 4 put nothing at x 0.15: %v", order, at(px, 0.15, 0.75))
		testing.expectf(t, at(px, -0.85, 0.75) == BLUE_PX, "order %d: the base vertex didn't move the quad: %v", order, at(px, -0.85, 0.75))
	}
	testing.expect_value(t, d.validation_errors, 0)
}

// Vertices read through a pointer in the push block (oksl's readonly
// Vertex*), indexed, with depth: a near quad and a far one pulled from one
// CPU-written slab at byte 64, the far one by base vertex 4, and moved by a
// column-major view_proj (x halved, then 0.25 right). The far quad is drawn
// in a second pass that loads the first's colour and depth after a barrier,
// and still loses the overlap. Each quad's uv is constant, picking its colour from
// the tint, so a uv read at the wrong offset (std430's 16 for a vec2 after a
// vec3, instead of Odin's 12) shows.
@(test)
test_vertex_pointer :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	pipeline, err := pipeline_create(&d, {
		vertex = VERTS_VERT,
		fragment = VERTS_FRAG,
		colors = {{format = .RGBA8_Unorm}, {}, {}, {}},
		depth_format = .D32_Float,
		depth = {compare = .Greater, write = true},
	})
	if !testing.expect_value(t, err, Error.None) do return
	defer pipeline_destroy(&d, pipeline)
	color, cerr := texture_create(&d, {width = W, height = H, format = .RGBA8_Unorm, usage = {.Color_Target}})
	if !testing.expect_value(t, cerr, Error.None) do return
	init_fresh(&d, color)
	defer texture_destroy(&d, color)
	depth, derr := texture_create(&d, {width = W, height = H, format = .D32_Float, usage = {.Depth_Target}})
	if !testing.expect_value(t, derr, Error.None) do return
	init_fresh(&d, depth)
	defer texture_destroy(&d, depth)

	// Indices at byte 0, vertices at byte 64. In clip space the near quad
	// spans x -0.8 to 0.2 and the far one -0.2 to 0.8, both y -0.5 to 0.5;
	// view_proj takes x to x / 2 + 0.25, so the slab holds x * 2 - 0.5.
	VERTS_AT :: 64
	slab, serr := slab_create(&d, .Cpu_Write, VERTS_AT + 8 * size_of(Vertex))
	if !testing.expect_value(t, serr, Error.None) do return
	defer slab_destroy(&d, slab)
	cpu := slab_cpu(&d, slab)
	quad := [6]u16{0, 1, 2, 2, 1, 3}
	copy(cpu, ([^]u8)(&quad)[:size_of(quad)])
	verts := ([^]Vertex)(&cpu[VERTS_AT])[:8]
	model :: proc(x: f32) -> f32 {return x * 2 - 0.5}
	quads := [2]struct {
		x0, x1, z: f32,
		uv:        [2]f32,
	}{{-0.8, 0.2, 0.75, {1, 0}}, {-0.2, 0.8, 0.25, {0, 1}}}
	for q, i in quads {
		for c in 0 ..< 4 {
			x := q.x1 if c & 1 != 0 else q.x0
			y: f32 = 0.5 if c & 2 != 0 else -0.5
			verts[i * 4 + c] = {pos = {model(x), y, q.z}, uv = q.uv}
		}
	}
	args := Draw {
		view_proj = matrix[4, 4]f32{
			0.5, 0, 0, 0.25,
			0, 1, 0, 0,
			0, 0, 1, 0,
			0, 0, 0, 1,
		},
		verts = slab_gpu(&d, slab) + VERTS_AT,
		tint = {1, 1, 0, 1},
	}

	readback, rerr := slab_create(&d, .Cpu_Read, W * H * 4)
	if !testing.expect_value(t, rerr, Error.None) do return
	defer slab_destroy(&d, readback)
	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)
	begin(&r)
	pass := Pass{}
	pass.colors[0] = {texture = color, load = .Clear, clear = {0, 0, 1, 1}}
	pass.depth = {texture = depth, load = .Clear, clear = 0}
	pass_begin(&r, pass)
	draw_indexed(&r, pipeline, &args, slab_gpu(&d, slab), .U16, 6)
	pass_end(&r)
	barrier(&r, {.Color_Output, .Depth_Output}, {.Color_Output, .Depth_Output})
	pass.colors[0].load, pass.depth.load = .Load, .Load
	pass_begin(&r, pass)
	draw_indexed(&r, pipeline, &args, slab_gpu(&d, slab), .U16, 6, base_vertex = 4)
	pass_end(&r)
	barrier(&r, {.Color_Output}, {.Copy})
	copy_texture_to_buffer(&r, color, slab_gpu(&d, readback))
	barrier(&r, {.Copy}, {.Host})
	point := submit(&r)
	if !testing.expect(t, wait(&d, point, WAIT_LIMIT), "wait timed out") do return

	px := ([^][4]u8)(raw_data(slab_cpu(&d, readback)))[:W * H]
	at :: proc(px: [][4]u8, cx, cy: f32) -> [4]u8 {
		return px[int((1 - cy) / 2 * H) * W + int((cx + 1) / 2 * W)]
	}
	RED :: [4]u8{255, 0, 0, 255}
	GREEN_PX :: [4]u8{0, 255, 0, 255}
	BLUE_PX :: [4]u8{0, 0, 255, 255}
	testing.expectf(t, at(px, 0, 0) == RED, "the overlap is %v, want the near quad", at(px, 0, 0))
	testing.expectf(t, at(px, -0.6, 0) == RED, "the near quad alone is %v", at(px, -0.6, 0))
	testing.expectf(t, at(px, 0.6, 0) == GREEN_PX, "the far quad alone is %v", at(px, 0.6, 0))
	testing.expectf(t, at(px, -0.9, 0) == BLUE_PX, "left of both quads is %v: view_proj didn't move them", at(px, -0.9, 0))
	testing.expectf(t, at(px, 0, 0.7) == BLUE_PX, "above both quads is %v", at(px, 0, 0.7))
	testing.expect_value(t, d.validation_errors, 0)
}

// A fragment shader reading through a pointer: record.frag's record sits at
// byte 16 of a CPU-written slab, its tint at Odin's offset 8 (std140's would
// be 16), and the top-left triangle takes its colour from it.
@(test)
test_fragment_pointer :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	pipeline, err := pipeline_create(&d, {vertex = CORNER, fragment = RECORD_FRAG, colors = {{format = .RGBA8_Unorm}, {}, {}, {}}})
	if !testing.expect_value(t, err, Error.None) do return
	defer pipeline_destroy(&d, pipeline)
	RECORD_AT :: 16
	slab, serr := slab_create(&d, .Cpu_Write, RECORD_AT + size_of(Params))
	if !testing.expect_value(t, serr, Error.None) do return
	defer slab_destroy(&d, slab)
	(^Params)(&slab_cpu(&d, slab)[RECORD_AT])^ = {scale = {1, 0.5}, tint = {0.2, 0.8, 0.4, 1}}
	push := Record{params = slab_gpu(&d, slab) + RECORD_AT}
	pixels, ok := render(t, &d, {0, 0, 1, 1}, pipeline, push = ([^]u8)(&push)[:size_of(push)])
	if !ok do return
	// tint.rg * scale, tint.ba: 0.2, 0.4, 0.4, 1.
	want := [4]u8{51, 102, 102, 255}
	got := pixels[0]
	near := true
	for c in 0 ..< 4 do near &&= abs(int(got[c]) - int(want[c])) <= 1
	testing.expectf(t, near, "top-left pixel %v, want %v from the record", got, want)
	testing.expectf(t, pixels[(H - 1) * W] == [4]u8{0, 0, 255, 255}, "bottom-left pixel %v, want the clear colour", pixels[(H - 1) * W])
	testing.expect_value(t, d.validation_errors, 0)
}

// An upload and a readback of a texture in both tables, sampled and stored:
// copied in and out within one submit, with a barrier between the copies;
// then copied in by one recorder's submit and out by another's, whose
// barrier orders it after the earlier submit. The data starts at byte 256 of
// its slab.
@(test)
test_upload :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	TW :: 8
	TH :: 4
	UP_AT :: 256
	tex, terr := texture_create(&d, {width = TW, height = TH, format = .RGBA8_Unorm, usage = {.Sampled, .Storage}})
	if !testing.expect_value(t, terr, Error.None) do return
	init_fresh(&d, tex)
	defer texture_destroy(&d, tex)
	up, uerr := slab_create(&d, .Cpu_Write, UP_AT + TW * TH * 4)
	if !testing.expect_value(t, uerr, Error.None) do return
	defer slab_destroy(&d, up)
	down, derr := slab_create(&d, .Cpu_Read, TW * TH * 4)
	if !testing.expect_value(t, derr, Error.None) do return
	defer slab_destroy(&d, down)
	recorders: [2]Recorder
	for &r in recorders do if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer for &r in recorders do recorder_destroy(&r)

	texels := ([^][4]u8)(&slab_cpu(&d, up)[UP_AT])[:TW * TH]
	got := ([^][4]u8)(raw_data(slab_cpu(&d, down)))[:TW * TH]
	for round in 0 ..< 2 {
		for &p, i in texels do p = {u8(i), u8(255 - i), u8(i * 7 + round), 255}
		r := &recorders[0]
		begin(r)
		copy_buffer_to_texture(r, slab_gpu(&d, up) + UP_AT, tex)
		if round == 1 {
			// The readback goes to another recorder's submit, not waited for.
			_ = submit(r)
			r = &recorders[1]
			begin(r)
		}
		barrier(r, {.Copy}, {.Copy})
		copy_texture_to_buffer(r, tex, slab_gpu(&d, down))
		barrier(r, {.Copy}, {.Host})
		if !testing.expect(t, wait(&d, submit(r), WAIT_LIMIT), "wait timed out") do return
		mismatch := -1
		for p, i in got do if p != texels[i] {
			mismatch = i
			break
		}
		testing.expectf(t, mismatch < 0, "round %d: texel %d read back %v, uploaded %v", round, mismatch, got[max(mismatch, 0)], texels[max(mismatch, 0)])
	}
	testing.expect_value(t, d.validation_errors, 0)
}

// What a sampler reads from a texture at texel coordinates (s, t), counted
// from its top-left corner: Nearest takes the texel they fall in, Linear
// blends the four whose centres surround them. The texture has one level.
@(private = "file")
reference :: proc(texels: [][4]u8, w, h: int, desc: Sampler_Desc, s, t: f32) -> [4]f32 {
	texel :: proc(texels: [][4]u8, w, h: int, desc: Sampler_Desc, x, y: int) -> [4]f32 {
		wrap :: proc(i, n: int, a: Address) -> int {
			return clamp(i, 0, n - 1) if a == .Clamp else (i % n + n) % n
		}
		p := texels[wrap(y, h, desc.address_v) * w + wrap(x, w, desc.address_u)]
		return {f32(p.r), f32(p.g), f32(p.b), f32(p.a)}
	}
	if desc.filter == .Nearest do return texel(texels, w, h, desc, int(math.floor(s)), int(math.floor(t)))
	x, y := math.floor(s - 0.5), math.floor(t - 0.5)
	fx, fy := s - 0.5 - x, t - 0.5 - y
	i, j := int(x), int(y)
	top := texel(texels, w, h, desc, i, j) * (1 - fx) + texel(texels, w, h, desc, i + 1, j) * fx
	bottom := texel(texels, w, h, desc, i, j + 1) * (1 - fx) + texel(texels, w, h, desc, i + 1, j + 1) * fx
	return top * (1 - fy) + bottom * fy
}

// Sampling through the tables. A 4x4 texture is drawn over the target by one
// triangle, its uv running -1.5 to 2.5 across and -1 to 2 down: a quarter
// texel a pixel, outside the texture on all four sides, so each sampler's
// filter and both its address modes show. Every pixel centre is an eighth
// of a texel past a quarter, so Nearest never reads on a texel's edge and
// Linear's weights are eighths, and each pixel is checked against the exact
// value its sampler reads there, rounded either way. Then the zero handle,
// which reads zeros; a second texture, at slot 2; and that texture's handle
// once it's destroyed, which reads zeros too.
@(test)
test_sampling :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	pipeline, err := pipeline_create(&d, {vertex = SPRITE_VERT, fragment = SPRITE_FRAG, colors = {{format = .RGBA8_Unorm}, {}, {}, {}}})
	if !testing.expect_value(t, err, Error.None) do return
	defer pipeline_destroy(&d, pipeline)
	// device_destroy frees the textures left.
	TW :: 4
	TH :: 4
	tex, terr := texture_create(&d, {width = TW, height = TH, format = .RGBA8_Unorm, usage = {.Sampled}})
	if !testing.expect_value(t, terr, Error.None) do return
	init_fresh(&d, tex)
	FW :: 2
	FH :: 2
	flat, ferr := texture_create(&d, {width = FW, height = FH, format = .RGBA8_Unorm, usage = {.Sampled}})
	if !testing.expect_value(t, ferr, Error.None) do return
	init_fresh(&d, flat)

	// The triangle at byte 0, the textures' texels at 64 and 128.
	TEX_AT :: 64
	FLAT_AT :: 128
	slab, serr := slab_create(&d, .Cpu_Write, FLAT_AT + FW * FH * 4)
	if !testing.expect_value(t, serr, Error.None) do return
	defer slab_destroy(&d, slab)
	cpu := slab_cpu(&d, slab)
	verts := ([^]Vertex)(raw_data(cpu))[:3]
	verts[0] = {pos = {-1, -1, 0}, uv = {-1.5, 2}}
	verts[1] = {pos = {3, -1, 0}, uv = {6.5, 2}}
	verts[2] = {pos = {-1, 3, 0}, uv = {-1.5, -4}}
	// Red and green ramps, and blue in a checkerboard; the second texture is
	// one colour.
	texels := ([^][4]u8)(&cpu[TEX_AT])[:TW * TH]
	for &p, i in texels {
		x, y := i % TW, i / TW
		p = {u8(x * 85), u8(y * 85), u8(255 * ((x + y) & 1)), 255}
	}
	FLAT :: [4]u8{10, 200, 30, 255}
	for &p in ([^][4]u8)(&cpu[FLAT_AT])[:FW * FH] do p = FLAT

	up: Recorder
	if !testing.expect_value(t, recorder_init(&d, &up), Error.None) do return
	defer recorder_destroy(&up)
	begin(&up)
	copy_buffer_to_texture(&up, slab_gpu(&d, slab) + TEX_AT, tex)
	copy_buffer_to_texture(&up, slab_gpu(&d, slab) + FLAT_AT, flat)
	// Not waited for: each render's barrier orders its draw after it.
	_ = submit(&up)

	// Every pixel `want`, or the one first differing.
	all :: proc(pixels: ^[W * H][4]u8, want: [4]u8) -> (int, [4]u8) {
		for p, i in pixels do if p != want do return i, p
		return -1, want
	}
	sprite := Sprite{verts = slab_gpu(&d, slab)}
	pixels, ok := render(t, &d, {0, 0, 1, 1}, pipeline, push = ([^]u8)(&sprite)[:size_of(sprite)])
	if !ok do return
	at, got := all(&pixels, {})
	testing.expectf(t, at < 0, "the zero handle read %v at pixel %d, want zeros", got, at)

	sprite.tex = tex
	for filter in Filter do for address_u in Address do for address_v in Address {
		desc := Sampler_Desc{filter, address_u, address_v}
		sprite.smp = sampler(desc)
		pixels, ok = render(t, &d, {0, 0, 1, 1}, pipeline, push = ([^]u8)(&sprite)[:size_of(sprite)], written = {.Copy})
		if !ok do return
		// The exact value, rounded either way.
		wrong, first := 0, -1
		want_first: [4]f32
		for p, i in pixels {
			want := reference(texels, TW, TH, desc, f32(i % W) / 4 + 0.125 - 6, f32(i / W) / 4 + 0.125 - 4)
			near := true
			for c in 0 ..< 4 do near &&= abs(f32(p[c]) - want[c]) < 1
			if near do continue
			if first < 0 do first, want_first = i, want
			wrong += 1
		}
		testing.expectf(t, wrong == 0, "%v: %d of %d pixels off; pixel %d read %v, want %v", desc, wrong, W * H, first, pixels[max(first, 0)], want_first)
	}

	sprite.tex, sprite.smp = flat, sampler({filter = .Nearest})
	pixels, ok = render(t, &d, {0, 0, 1, 1}, pipeline, push = ([^]u8)(&sprite)[:size_of(sprite)], written = {.Copy})
	if !ok do return
	at, got = all(&pixels, FLAT)
	testing.expectf(t, at < 0, "the texture at slot 2 read %v at pixel %d, want %v", got, at, FLAT)
	// render waited for its draw, so the texture can go.
	texture_destroy(&d, flat)
	pixels, ok = render(t, &d, {0, 0, 1, 1}, pipeline, push = ([^]u8)(&sprite)[:size_of(sprite)])
	if !ok do return
	at, got = all(&pixels, {})
	testing.expectf(t, at < 0, "a destroyed texture's handle read %v at pixel %d, want zeros", got, at)
	testing.expect_value(t, d.validation_errors, 0)
}

// onimite's rgba_to_nv12.comp as oksl ports it (nv12.comp): a frame is
// uploaded and drawn over, then turned into NV12 planes by a dispatch that
// reads it through the texture table and writes the planes through a
// writeonly pointer, after a {Color_Output} -> {Compute, Copy} barrier. The
// frame is 60x46, so the planes' 64-byte stride runs past its width and the
// shader clamps its reads to the edge, and onimite's dispatch size leaves
// whole workgroups outside the planes. The planes are checked byte for byte
// against the shader's integer math run on the frame's pixels, copied out
// beside it, with onimite's coefficients (BT.709, limited range).
@(test)
test_nv12 :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	tris, err := pipeline_create(&d, {vertex = TRI_VERT, fragment = TRI_FRAG, colors = {{format = .RGBA8_Unorm}, {}, {}, {}}})
	if !testing.expect_value(t, err, Error.None) do return
	defer pipeline_destroy(&d, tris)
	nv12, cerr := compute_pipeline_create(&d, {shader = NV12, group_size = Nv12Push_GROUP_SIZE})
	if !testing.expect_value(t, cerr, Error.None) do return
	defer compute_pipeline_destroy(&d, nv12)
	FW :: 60
	FH :: 46
	STRIDE :: (FW + 7) &~ 7
	PLANES :: STRIDE * FH * 3 / 2
	PLANES_AT :: 256
	frame, terr := texture_create(&d, {width = FW, height = FH, format = .RGBA8_Unorm, usage = {.Color_Target, .Sampled}})
	if !testing.expect_value(t, terr, Error.None) do return
	init_fresh(&d, frame)
	defer texture_destroy(&d, frame)
	up, uerr := slab_create(&d, .Cpu_Write, FW * FH * 4)
	if !testing.expect_value(t, uerr, Error.None) do return
	defer slab_destroy(&d, up)
	pixels, perr := slab_create(&d, .Cpu_Read, FW * FH * 4)
	if !testing.expect_value(t, perr, Error.None) do return
	defer slab_destroy(&d, pixels)
	planes, plerr := slab_create(&d, .Cpu_Read, PLANES_AT + PLANES)
	if !testing.expect_value(t, plerr, Error.None) do return
	defer slab_destroy(&d, planes)
	for &p, i in ([^][4]u8)(raw_data(slab_cpu(&d, up)))[:FW * FH] {
		x, y := i % FW, i / FW
		p = {u8(x * 4 + y), u8(y * 5), u8((x * 7 + y * 13) % 256), 255}
	}
	// Bytes nothing writes show as 0xA5.
	for &b in slab_cpu(&d, planes) do b = 0xA5

	q16 :: proc(x: f64) -> i32 {return i32(math.round(x * 65536))}
	KR :: 0.2126
	KB :: 0.0722
	YS :: 219.0 / 255
	CS :: 224.0 / 255
	CB :: CS / (2 * (1 - KB))
	CR :: CS / (2 * (1 - KR))
	push := Nv12Push {
		source      = frame,
		destination = slab_gpu(&d, planes) + PLANES_AT,
		ky          = {q16(KR * YS), q16(YS) - q16(KR * YS) - q16(KB * YS), q16(KB * YS), 16 << 16 + 1 << 15},
		ku          = {q16(-KR * CB), -q16(-KR * CB) - q16((1 - KB) * CB), q16((1 - KB) * CB), 128 << 18 + 1 << 17},
		kv          = {q16((1 - KR) * CR), -q16((1 - KR) * CR) - q16(-KB * CR), q16(-KB * CR), 255},
		size        = {FW, FH, STRIDE, STRIDE * FH},
	}

	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)
	begin(&r)
	copy_buffer_to_texture(&r, slab_gpu(&d, up), frame)
	barrier(&r, {.Copy}, {.Color_Output})
	pass := Pass{}
	pass.colors[0] = {texture = frame, load = .Load}
	pass_begin(&r, pass)
	over := []Tri{{color = {1, 0, 0, 1}, offset = {-0.9, 0.1}, size = 0.8}, {color = {0, 1, 0, 1}, offset = {0.1, -0.9}, size = 0.8}}
	for &tri in over do draw(&r, tris, &tri, 3)
	pass_end(&r)
	barrier(&r, {.Color_Output}, {.Compute, .Copy})
	copy_texture_to_buffer(&r, frame, slab_gpu(&d, pixels))
	dispatch(&r, nv12, &push, (STRIDE / 8 + 7) / 8, (FH / 2 + 7) / 8)
	barrier(&r, {.Compute, .Copy}, {.Host})
	if !testing.expect(t, wait(&d, submit(&r), WAIT_LIMIT), "wait timed out") do return

	px := ([^][4]u8)(raw_data(slab_cpu(&d, pixels)))[:FW * FH]
	texel :: proc(px: [][4]u8, x, y: int) -> [3]i32 {
		p := px[min(y, FH - 1) * FW + min(x, FW - 1)]
		return {i32(p.r), i32(p.g), i32(p.b)}
	}
	want: [PLANES]u8
	for y in 0 ..< FH do for x in 0 ..< STRIDE {
		c := texel(px, x, y)
		want[y * STRIDE + x] = u8(clamp((push.ky[0] * c.r + push.ky[1] * c.g + push.ky[2] * c.b + push.ky[3]) >> 16, 0, 255))
	}
	for by in 0 ..< FH / 2 do for bx in 0 ..< STRIDE / 2 {
		s := texel(px, 2 * bx, 2 * by) + texel(px, 2 * bx + 1, 2 * by) + texel(px, 2 * bx, 2 * by + 1) + texel(px, 2 * bx + 1, 2 * by + 1)
		at := STRIDE * FH + by * STRIDE + 2 * bx
		want[at] = u8(clamp((push.ku[0] * s.r + push.ku[1] * s.g + push.ku[2] * s.b + push.ku[3]) >> 18, 0, push.kv[3]))
		want[at + 1] = u8(clamp((push.kv[0] * s.r + push.kv[1] * s.g + push.kv[2] * s.b + push.ku[3]) >> 18, 0, push.kv[3]))
	}
	got := slab_cpu(&d, planes)
	wrong, first := 0, -1
	for b, i in got[PLANES_AT:] do if b != want[i] {
		if first < 0 do first = i
		wrong += 1
	}
	testing.expectf(t, wrong == 0, "%d of %d plane bytes differ; byte %d is %d, want %d", wrong, PLANES, first, got[PLANES_AT + max(first, 0)], want[max(first, 0)])
	before := 0
	for b in got[:PLANES_AT] do if b != 0xA5 do before += 1
	testing.expectf(t, before == 0, "%d bytes before the planes were written", before)
	testing.expect_value(t, d.validation_errors, 0)
}

// storage_image.comp writes a gradient into a storage texture through the
// storage table (an rgba8 writeonly image2D), one invocation a texel, in
// workgroups reaching past the texture's edge. A copy in the same submit
// reads it out after a {Compute} -> {Copy} barrier, and a draw in the next
// submit samples it, Nearest at each texel's centre, after a {Compute} ->
// {Fragment} one. The copy has each texel within a level of the exact value,
// rounded either way, and the draw has the copy's texels exactly.
@(test)
test_storage_image :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	fill, cerr := compute_pipeline_create(&d, {shader = STORAGE_IMAGE, group_size = StorageImageFill_GROUP_SIZE})
	if !testing.expect_value(t, cerr, Error.None) do return
	defer compute_pipeline_destroy(&d, fill)
	sprites, perr := pipeline_create(&d, {vertex = SPRITE_VERT, fragment = SPRITE_FRAG, colors = {{format = .RGBA8_Unorm}, {}, {}, {}}})
	if !testing.expect_value(t, perr, Error.None) do return
	defer pipeline_destroy(&d, sprites)
	image, terr := texture_create(&d, {width = W, height = H, format = .RGBA8_Unorm, usage = {.Storage, .Sampled}})
	if !testing.expect_value(t, terr, Error.None) do return
	init_fresh(&d, image)
	defer texture_destroy(&d, image)
	verts, verr := slab_create(&d, .Cpu_Write, 3 * size_of(Vertex))
	if !testing.expect_value(t, verr, Error.None) do return
	defer slab_destroy(&d, verts)
	// uv 0 to 1 over the target, texel for pixel.
	v := ([^]Vertex)(raw_data(slab_cpu(&d, verts)))[:3]
	v[0] = {pos = {-1, -1, 0}, uv = {0, 1}}
	v[1] = {pos = {3, -1, 0}, uv = {2, 1}}
	v[2] = {pos = {-1, 3, 0}, uv = {0, -1}}
	readback, rerr := slab_create(&d, .Cpu_Read, W * H * 4)
	if !testing.expect_value(t, rerr, Error.None) do return
	defer slab_destroy(&d, readback)

	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)
	push := StorageImageFill{dst = image, size = {W, H}, tint = {1, 0.5, 0.25, 1}}
	begin(&r)
	dispatch(&r, fill, &push, W / 8 + 1, H / 8 + 1)
	barrier(&r, {.Compute}, {.Copy})
	copy_texture_to_buffer(&r, image, slab_gpu(&d, readback))
	barrier(&r, {.Copy}, {.Host})
	// Not waited for before the draw: its barrier orders it after.
	filled := submit(&r)
	sprite := Sprite{verts = slab_gpu(&d, verts), tex = image, smp = sampler({filter = .Nearest})}
	drawn, ok := render(t, &d, {0, 0, 1, 1}, sprites, push = ([^]u8)(&sprite)[:size_of(sprite)], written = {.Compute})
	if !ok do return
	if !testing.expect(t, wait(&d, filled, WAIT_LIMIT), "wait timed out") do return

	copied := ([^][4]u8)(raw_data(slab_cpu(&d, readback)))[:W * H]
	wrong, first := 0, -1
	for p, i in copied {
		x, y := i % W, i / W
		want := [4]f32{(f32(x) + 0.5) / W * push.tint.r, (f32(y) + 0.5) / H * push.tint.g, push.tint.b, push.tint.a} * 255
		near := true
		for c in 0 ..< 4 do near &&= abs(f32(p[c]) - want[c]) < 1
		if !near {
			if first < 0 do first = i
			wrong += 1
		}
	}
	testing.expectf(t, wrong == 0, "%d of %d stored texels off; texel %d is %v", wrong, W * H, first, copied[max(first, 0)])
	differ := 0
	for p, i in drawn do if p != copied[i] do differ += 1
	testing.expectf(t, differ == 0, "%d of %d drawn pixels aren't the stored texels; pixel 0 is %v, texel 0 %v", differ, W * H, drawn[0], copied[0])
	testing.expect_value(t, d.validation_errors, 0)
}

// A storage texture of three levels, built as a mip chain in compute: a
// write through its own slot lands in level 0, whose Vulkan view spans all
// three, then each level after a {Compute} -> {Compute} barrier is stored
// through texture_view's view of it from the level before, read through
// that level's texture slot (the texture's own for level 0). Level 0 holds
// the fill within a level of its exact value, and each level after holds
// exactly the texels of the one before at twice its coordinates. A texture
// that is storage alone takes a view of a level, which a write fills. An
// RGBA16_Float storage texture of three levels is written in level 0
// through its own slot and in level 2 through a view, with values no 8-bit
// format holds, and each reads back exactly.
@(test)
test_storage_levels :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	fill, cerr := compute_pipeline_create(&d, {shader = STORAGE_IMAGE, group_size = StorageImageFill_GROUP_SIZE})
	if !testing.expect_value(t, cerr, Error.None) do return
	defer compute_pipeline_destroy(&d, fill)
	step, serr := compute_pipeline_create(&d, {shader = MIP_STEP, group_size = MipStep_GROUP_SIZE})
	if !testing.expect_value(t, serr, Error.None) do return
	defer compute_pipeline_destroy(&d, step)
	image, terr := texture_create(&d, {width = W, height = H, format = .RGBA8_Unorm, usage = {.Storage, .Sampled}, levels = 3})
	if !testing.expect_value(t, terr, Error.None) do return
	init_fresh(&d, image)
	defer texture_destroy(&d, image)
	views: [3]Texture
	views[0] = image
	for l in 1 ..< 3 {
		err: Error
		views[l], err = texture_view(&d, image, u32(l))
		if !testing.expect_value(t, err, Error.None) do return
	}
	defer for l in 1 ..< 3 do texture_destroy(&d, views[l])
	only, oerr := texture_create(&d, {width = W, height = H, format = .RGBA8_Unorm, usage = {.Storage}, levels = 2})
	if !testing.expect_value(t, oerr, Error.None) do return
	init_fresh(&d, only)
	defer texture_destroy(&d, only)
	only_1, ierr := texture_view(&d, only, 1)
	if !testing.expect_value(t, ierr, Error.None) do return
	defer texture_destroy(&d, only_1)
	ONE :: W * H * 4
	readback, rerr := slab_create(&d, .Cpu_Read, 4 * ONE)
	if !testing.expect_value(t, rerr, Error.None) do return
	defer slab_destroy(&d, readback)
	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)

	gradient := StorageImageFill{dst = image, size = {W, H}, tint = {1, 1, 0.5, 1}}
	begin(&r)
	dispatch(&r, fill, &gradient, W / 8 + 1, H / 8 + 1)
	for l in 1 ..< 3 {
		w, h := u32(W) >> u32(l), u32(H) >> u32(l)
		barrier(&r, {.Compute}, {.Compute})
		push := MipStep{src = views[l - 1], dst = views[l], size = {w, h}}
		dispatch(&r, step, &push, w / 8 + 1, h / 8 + 1)
	}
	blue := StorageImageFill{dst = only_1, size = {W / 2, H / 2}, tint = {0, 0, 1, 1}}
	dispatch(&r, fill, &blue, W / 16 + 1, H / 16 + 1)
	barrier(&r, {.Compute}, {.Copy})
	for l in 0 ..< 3 do copy_texture_to_buffer(&r, image, slab_gpu(&d, readback) + Gpu_Ptr(l * ONE), {level = u32(l)})
	copy_texture_to_buffer(&r, only, slab_gpu(&d, readback) + 3 * ONE, {level = 1})
	barrier(&r, {.Copy}, {.Host})
	if !testing.expect(t, wait(&d, submit(&r), WAIT_LIMIT), "wait timed out") do return
	got := ([^][4]u8)(raw_data(slab_cpu(&d, readback)))[:4 * W * H]
	texel := proc(got: [][4]u8, l, x, y: int) -> [4]u8 {
		return got[l * W * H + y * (W >> u32(l)) + x]
	}
	wrong := 0
	for y in 0 ..< H do for x in 0 ..< W {
		want := [4]f32{(f32(x) + 0.5) / W, (f32(y) + 0.5) / H, 0.5, 1} * 255
		p := texel(got, 0, x, y)
		for c in 0 ..< 4 do if abs(f32(p[c]) - want[c]) >= 1 {
			wrong += 1
			break
		}
	}
	testing.expectf(t, wrong == 0, "level 0: %d of %d texels aren't the fill", wrong, W * H)
	for l in 1 ..< 3 {
		wrong = 0
		for y in 0 ..< H >> u32(l) do for x in 0 ..< W >> u32(l) do if texel(got, l, x, y) != texel(got, l - 1, 2 * x, 2 * y) do wrong += 1
		testing.expectf(t, wrong == 0, "level %d: %d of %d texels aren't level %d's at twice their coordinates", l, wrong, (W >> u32(l)) * (H >> u32(l)), l - 1)
	}
	wrong = 0
	for i in 0 ..< W * H / 4 do if got[3 * W * H + i] != {0, 0, 255, 255} do wrong += 1
	testing.expectf(t, wrong == 0, "storage alone, level 1: %d of %d texels aren't blue", wrong, W * H / 4)

	half_fill, ferr := compute_pipeline_create(&d, {shader = HALF_FILL, group_size = HalfFill_GROUP_SIZE})
	if !testing.expect_value(t, ferr, Error.None) do return
	defer compute_pipeline_destroy(&d, half_fill)
	half, herr := texture_create(&d, {width = W, height = H, format = .RGBA16_Float, usage = {.Storage, .Sampled}, levels = 3})
	if !testing.expect_value(t, herr, Error.None) do return
	init_fresh(&d, half)
	defer texture_destroy(&d, half)
	half_2, verr := texture_view(&d, half, 2)
	if !testing.expect_value(t, verr, Error.None) do return
	defer texture_destroy(&d, half_2)
	// Level 0 takes 2 * ONE bytes; level 2 follows it.
	begin(&r)
	for l in ([2]u32{0, 2}) {
		push := HalfFill{dst = half if l == 0 else half_2, size = {W >> l, H >> l}, level = f32(l)}
		dispatch(&r, half_fill, &push, (W >> l) / 8 + 1, (H >> l) / 8 + 1)
	}
	barrier(&r, {.Compute}, {.Copy})
	for l in ([2]u32{0, 2}) do copy_texture_to_buffer(&r, half, slab_gpu(&d, readback) + Gpu_Ptr(l * ONE), {level = l})
	barrier(&r, {.Copy}, {.Host})
	if !testing.expect(t, wait(&d, submit(&r), WAIT_LIMIT), "wait timed out") do return
	halves := ([^][4]f16)(raw_data(slab_cpu(&d, readback)))
	for l in ([2]u32{0, 2}) {
		w, h := int(W >> l), int(H >> l)
		at := int(l) * ONE / 8
		bad, first := 0, -1
		for y in 0 ..< h do for x in 0 ..< w {
			want := [4]f16{f16(x), f16(y), -1.5, 1000 + f16(l)}
			if halves[at + y * w + x] != want {
				if first < 0 do first = y * w + x
				bad += 1
			}
		}
		testing.expectf(t, bad == 0, "RGBA16_Float level %d: %d of %d texels wrong; texel %d is %v", l, bad, w * h, first, halves[at + max(first, 0)])
	}
	testing.expect_value(t, d.validation_errors, 0)
}

// The pixel under clip-space point (cx, cy) of a W x H target.
@(private = "file")
pixel_at :: proc(px: [][4]u8, cx, cy: f32) -> [4]u8 {
	return px[int((1 - cy) / 2 * H) * W + int((cx + 1) / 2 * W)]
}

// Every channel within a level of `want`, given in 0..1.
@(private = "file")
near_unorm :: proc(got: [4]u8, want: [4]f32) -> bool {
	for c in 0 ..< 4 do if abs(f32(got[c]) - want[c] * 255) > 1 do return false
	return true
}

// Blending, per colour target. two.frag writes a triangle's colour to the
// first target, which blends premultiplied source-over, and its channels in
// another order to the second, which takes them unblended but keeps its
// alpha. Two triangles overlap; where both land the second blends over what
// the first left, as stored (8 bits), and the second target holds only the
// later triangle's values.
@(test)
test_blend :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	over := Color_State{format = .RGBA8_Unorm, blend = true, src_color = .One, dst_color = .One_Minus_Src_Alpha, src_alpha = .One, dst_alpha = .One_Minus_Src_Alpha}
	pipeline, err := pipeline_create(&d, {vertex = TRI_VERT, fragment = TWO_FRAG, colors = {over, {format = .RGBA8_Unorm, keep = {.A}}, {}, {}}})
	if !testing.expect_value(t, err, Error.None) do return
	defer pipeline_destroy(&d, pipeline)
	targets: [2]Texture
	for &tex in targets {
		e: Error
		tex, e = texture_create(&d, {width = W, height = H, format = .RGBA8_Unorm, usage = {.Color_Target}})
		if !testing.expect_value(t, e, Error.None) do return
		init_fresh(&d, tex)
	}
	defer for tex in targets do texture_destroy(&d, tex)
	readback, rerr := slab_create(&d, .Cpu_Read, 2 * W * H * 4)
	if !testing.expect_value(t, rerr, Error.None) do return
	defer slab_destroy(&d, readback)
	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)

	CLEAR0 :: [4]f32{0, 0, 1, 1}
	CLEAR1 :: [4]f32{0.2, 0.4, 0.6, 0.8}
	tris := [2]Tri{{color = {0.4, 0.2, 0, 0.6}, offset = {-0.9, 0.1}, size = 0.8}, {color = {0, 0.25, 0.25, 0.5}, offset = {-0.7, 0.2}, size = 0.8}}
	begin(&r)
	pass := Pass{}
	pass.colors[0] = {texture = targets[0], load = .Clear, clear = CLEAR0}
	pass.colors[1] = {texture = targets[1], load = .Clear, clear = CLEAR1}
	pass_begin(&r, pass)
	for &tri in tris do draw(&r, pipeline, &tri, 3)
	pass_end(&r)
	barrier(&r, {.Color_Output}, {.Copy})
	for tex, i in targets do copy_texture_to_buffer(&r, tex, slab_gpu(&d, readback) + Gpu_Ptr(i * W * H * 4))
	barrier(&r, {.Copy}, {.Host})
	if !testing.expect(t, wait(&d, submit(&r), WAIT_LIMIT), "wait timed out") do return
	px := ([^][4]u8)(raw_data(slab_cpu(&d, readback)))[:2 * W * H]
	first, second := px[:W * H], px[W * H:]

	// What the first target stores after blending `src` over `dst`.
	stored :: proc(src, dst: [4]f32) -> [4]f32 {
		v := src + dst * (1 - src.a)
		for &c in v do c = math.round(c * 255) / 255
		return v
	}
	swizzled :: proc(c: [4]f32, keep: f32) -> [4]f32 {return {c.a, c.b, c.g, keep}}
	only_first := stored(tris[0].color, CLEAR0)
	cases := [?]struct {
		name:          string,
		cx, cy:        f32,
		want0, want1:  [4]f32,
	} {
		{"the first triangle alone", -0.85, 0.15, only_first, swizzled(tris[0].color, CLEAR1.a)},
		{"both triangles", -0.6, 0.3, stored(tris[1].color, only_first), swizzled(tris[1].color, CLEAR1.a)},
		{"the second triangle alone", -0.3, 0.45, stored(tris[1].color, CLEAR0), swizzled(tris[1].color, CLEAR1.a)},
		{"neither", 0.5, -0.5, CLEAR0, CLEAR1},
	}
	for c in cases {
		got0, got1 := pixel_at(first, c.cx, c.cy), pixel_at(second, c.cx, c.cy)
		testing.expectf(t, near_unorm(got0, c.want0), "%s: the first target is %v, want %v", c.name, got0, c.want0 * 255)
		testing.expectf(t, near_unorm(got1, c.want1), "%s: the second target is %v, want %v", c.name, got1, c.want1 * 255)
	}
	testing.expect_value(t, d.validation_errors, 0)
}

// Scissor rectangles, clamped to the pass: one running off the left and
// bottom edges, one inside, and two holding no pixels, whose draws are
// dropped. A second pass starts with its whole target again.
@(test)
test_scissor :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	pipeline, err := pipeline_create(&d, {vertex = SCREEN_VERT, fragment = GREEN, colors = {{format = .RGBA8_Unorm}, {}, {}, {}}})
	if !testing.expect_value(t, err, Error.None) do return
	defer pipeline_destroy(&d, pipeline)
	target, terr := texture_create(&d, {width = W, height = H, format = .RGBA8_Unorm, usage = {.Color_Target}})
	if !testing.expect_value(t, terr, Error.None) do return
	init_fresh(&d, target)
	defer texture_destroy(&d, target)
	readback, rerr := slab_create(&d, .Cpu_Read, 2 * W * H * 4)
	if !testing.expect_value(t, rerr, Error.None) do return
	defer slab_destroy(&d, readback)
	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)
	begin(&r)
	pass := Pass{}
	pass.colors[0] = {texture = target, load = .Clear, clear = {0, 0, 1, 1}}
	pass_begin(&r, pass)
	for rect in ([?]Rect{{-8, 40, 40, 100}, {40, 4, 10, 6}, {10, 10, 0, 5}, {70, 0, 5, 5}}) {
		scissor(&r, rect)
		draw_bytes(&r, pipeline, nil, 3)
	}
	pass_end(&r)
	barrier(&r, {.Color_Output}, {.Copy})
	copy_texture_to_buffer(&r, target, slab_gpu(&d, readback))
	barrier(&r, {.Copy}, {.Color_Output})
	pass.colors[0].load = .Load
	pass_begin(&r, pass)
	draw_bytes(&r, pipeline, nil, 3)
	pass_end(&r)
	barrier(&r, {.Color_Output}, {.Copy})
	copy_texture_to_buffer(&r, target, slab_gpu(&d, readback) + W * H * 4)
	barrier(&r, {.Copy}, {.Host})
	if !testing.expect(t, wait(&d, submit(&r), WAIT_LIMIT), "wait timed out") do return
	px := ([^][4]u8)(raw_data(slab_cpu(&d, readback)))[:2 * W * H]
	GREEN_PX :: [4]u8{0, 255, 0, 255}
	BLUE_PX :: [4]u8{0, 0, 255, 255}
	wrong, first := 0, -1
	for p, i in px[:W * H] {
		x, y := i % W, i / W
		inside := (x < 32 && y >= 40) || (x >= 40 && x < 50 && y >= 4 && y < 10)
		if p != (GREEN_PX if inside else BLUE_PX) {
			if first < 0 do first = i
			wrong += 1
		}
	}
	testing.expectf(t, wrong == 0, "%d pixels wrong under the scissors; pixel (%d, %d) is %v", wrong, max(first, 0) % W, max(first, 0) / W, px[max(first, 0)])
	whole := 0
	for p in px[W * H:] do if p == GREEN_PX do whole += 1
	testing.expectf(t, whole == W * H, "the second pass drew %d of %d pixels, want all", whole, W * H)
	testing.expect_value(t, d.validation_errors, 0)
}

// The formats beyond RGBA8: each is cleared and drawn into, read back as it
// stores (unorm bytes, or IEEE halves and floats exactly), then sampled,
// Nearest, into an RGBA8 target, where its missing channels read
// (0, 0, 0, 1).
@(test)
test_formats :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	sprites, serr := pipeline_create(&d, {vertex = SPRITE_VERT, fragment = SPRITE_FRAG, colors = {{format = .RGBA8_Unorm}, {}, {}, {}}})
	if !testing.expect_value(t, serr, Error.None) do return
	defer pipeline_destroy(&d, sprites)
	view, verr := texture_create(&d, {width = W, height = H, format = .RGBA8_Unorm, usage = {.Color_Target}})
	if !testing.expect_value(t, verr, Error.None) do return
	init_fresh(&d, view)
	defer texture_destroy(&d, view)
	slab, slerr := slab_create(&d, .Cpu_Write, 3 * size_of(Vertex))
	if !testing.expect_value(t, slerr, Error.None) do return
	defer slab_destroy(&d, slab)
	v := ([^]Vertex)(raw_data(slab_cpu(&d, slab)))[:3]
	v[0] = {pos = {-1, -1, 0}, uv = {0, 1}}
	v[1] = {pos = {3, -1, 0}, uv = {2, 1}}
	v[2] = {pos = {-1, 3, 0}, uv = {0, -1}}
	readback, rerr := slab_create(&d, .Cpu_Read, W * H * 8 + W * H * 4)
	if !testing.expect_value(t, rerr, Error.None) do return
	defer slab_destroy(&d, readback)
	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)

	// Exact in halves, and none on a unorm half step.
	CLEAR :: [4]f32{0.25, 0.625, 0.875, 0.75}
	tri := Tri{color = {1, 0.125, 0.375, 0.875}, offset = {-0.9, 0.1}, size = 0.8}
	formats := [?]struct {
		format:   Format,
		channels: int,
	}{{.R8_Unorm, 1}, {.R16_Float, 1}, {.RG16_Float, 2}, {.RGBA16_Float, 4}, {.R16_Unorm, 1}, {.R32_Float, 1}}
	for f in formats {
		// R16_Unorm is optional on Vulkan, and a pipeline can't name a
		// format the device lacks.
		tex, terr := texture_create(&d, {width = W, height = H, format = f.format, usage = {.Color_Target, .Sampled}})
		if terr == .Missing_Feature && f.format == .R16_Unorm {
			fmt.printfln("%v: not on %s, skipped", f.format, d.name)
			continue
		}
		if !testing.expect_value(t, terr, Error.None) do return
		init_fresh(&d, tex)
		defer texture_destroy(&d, tex)
		tris, perr := pipeline_create(&d, {vertex = TRI_VERT, fragment = TRI_FRAG, colors = {{format = f.format}, {}, {}, {}}})
		if !testing.expect_value(t, perr, Error.None) do return
		defer pipeline_destroy(&d, tris)
		begin(&r)
		pass := Pass{}
		pass.colors[0] = {texture = tex, load = .Clear, clear = CLEAR}
		pass_begin(&r, pass)
		draw(&r, tris, &tri, 3)
		pass_end(&r)
		barrier(&r, {.Color_Output}, {.Copy, .Fragment})
		copy_texture_to_buffer(&r, tex, slab_gpu(&d, readback))
		pass.colors[0] = {texture = view, load = .Clear}
		pass_begin(&r, pass)
		sprite := Sprite{verts = slab_gpu(&d, slab), tex = tex, smp = sampler({filter = .Nearest})}
		draw(&r, sprites, &sprite, 3)
		pass_end(&r)
		barrier(&r, {.Color_Output}, {.Copy})
		copy_texture_to_buffer(&r, view, slab_gpu(&d, readback) + W * H * 8)
		barrier(&r, {.Copy}, {.Host})
		if !testing.expect(t, wait(&d, submit(&r), WAIT_LIMIT), "wait timed out") do return

		bytes := slab_cpu(&d, readback)
		viewed := ([^][4]u8)(&bytes[W * H * 8])[:W * H]
		size := int(FORMAT_SIZE[f.format])
		for p in ([?][2]f32{{-0.85, 0.15}, {0.5, -0.5}}) {
			want := tri.color if p.x < 0 else CLEAR
			i := int((1 - p.y) / 2 * H) * W + int((p.x + 1) / 2 * W)
			texel := bytes[i * size:][:size]
			for c in 0 ..< f.channels {
				if f.format == .R8_Unorm {
					testing.expectf(t, abs(f32(texel[c]) - want[c] * 255) <= 1, "%v at %v: stored %d, want %v", f.format, p, texel[c], want[c] * 255)
				} else if f.format == .R16_Unorm {
					got := (^u16)(&texel[0])^
					testing.expectf(t, abs(f32(got) - want[c] * 65535) <= 1, "%v at %v: stored %d, want %v", f.format, p, got, want[c] * 65535)
				} else if f.format == .R32_Float {
					got := (^f32)(&texel[0])^
					testing.expectf(t, got == want[c], "%v at %v: stored %v, want %v", f.format, p, got, want[c])
				} else {
					half := (^u16)(&texel[2 * c])^
					testing.expectf(t, half == transmute(u16)f16(want[c]), "%v at %v: channel %d stored %4x, want %4x", f.format, p, c, half, transmute(u16)f16(want[c]))
				}
			}
			sampled := [4]f32{0, 0, 0, 1}
			for c in 0 ..< f.channels do sampled[c] = want[c]
			testing.expectf(t, near_unorm(viewed[i], sampled), "%v at %v: sampled %v, want %v", f.format, p, viewed[i], sampled * 255)
		}
	}
	testing.expect_value(t, d.validation_errors, 0)
}

// Mip levels: a 32x24 texture's three levels, each cleared by a pass into
// that level, then a region of level 1 and the whole of level 2 uploaded;
// each level read back on its own. Then the texture is sampled at two
// texels a pixel, which is level 1, and wraps (Nearest, Repeat), so each
// pixel takes level 1's texel at its centre.
@(test)
test_mips :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	TW :: 32
	TH :: 24
	testing.expect_value(t, level_count(TW, TH), 6)
	tex, terr := texture_create(&d, {width = TW, height = TH, format = .RGBA8_Unorm, usage = {.Color_Target, .Sampled}, levels = 3})
	if !testing.expect_value(t, terr, Error.None) do return
	init_fresh(&d, tex)
	defer texture_destroy(&d, tex)
	sprites, serr := pipeline_create(&d, {vertex = SPRITE_VERT, fragment = SPRITE_FRAG, colors = {{format = .RGBA8_Unorm}, {}, {}, {}}})
	if !testing.expect_value(t, serr, Error.None) do return
	defer pipeline_destroy(&d, sprites)
	view, verr := texture_create(&d, {width = W, height = H, format = .RGBA8_Unorm, usage = {.Color_Target}})
	if !testing.expect_value(t, verr, Error.None) do return
	init_fresh(&d, view)
	defer texture_destroy(&d, view)

	// Uploads: level 1's region at byte 64, level 2's whole at 256; the
	// triangle's vertices at 0.
	RX, RY, RW, RH :: 4, 2, 6, 4
	up, uerr := slab_create(&d, .Cpu_Write, 256 + 8 * 6 * 4)
	if !testing.expect_value(t, uerr, Error.None) do return
	defer slab_destroy(&d, up)
	cpu := slab_cpu(&d, up)
	region := ([^][4]u8)(&cpu[64])[:RW * RH]
	for &p, i in region do p = {u8(100 + i), 50, u8(i * 9), 255}
	level2 := ([^][4]u8)(&cpu[256])[:8 * 6]
	for &p, i in level2 do p = {u8(i * 5), u8(200 - i), 7, 255}
	v := ([^]Vertex)(raw_data(cpu))[:3]
	v[0] = {pos = {-1, -1, 0}, uv = {0, 4}}
	v[1] = {pos = {3, -1, 0}, uv = {8, 4}}
	v[2] = {pos = {-1, 3, 0}, uv = {0, -4}}
	// Each level back at its own offset, then the sampled view.
	offsets := [3]int{0, TW * TH * 4, TW * TH * 4 + 16 * 12 * 4}
	VIEW_AT :: TW * TH * 4 + 16 * 12 * 4 + 8 * 6 * 4
	down, derr := slab_create(&d, .Cpu_Read, VIEW_AT + W * H * 4)
	if !testing.expect_value(t, derr, Error.None) do return
	defer slab_destroy(&d, down)
	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)

	colors := [3][4]f32{{1, 0, 0, 1}, {0, 1, 0, 1}, {0, 0, 1, 1}}
	begin(&r)
	for l in 0 ..< 3 {
		pass := Pass{}
		pass.colors[0] = {texture = tex, level = u32(l), load = .Clear, clear = colors[l]}
		pass_begin(&r, pass)
		pass_end(&r)
	}
	barrier(&r, {.Color_Output}, {.Copy})
	copy_buffer_to_texture(&r, slab_gpu(&d, up) + 64, tex, {level = 1, x = RX, y = RY, width = RW, height = RH})
	copy_buffer_to_texture(&r, slab_gpu(&d, up) + 256, tex, {level = 2})
	barrier(&r, {.Copy}, {.Copy, .Fragment})
	for l in 0 ..< 3 do copy_texture_to_buffer(&r, tex, slab_gpu(&d, down) + Gpu_Ptr(offsets[l]), {level = u32(l)})
	pass := Pass{}
	pass.colors[0] = {texture = view, load = .Clear}
	pass_begin(&r, pass)
	sprite := Sprite{verts = slab_gpu(&d, up), tex = tex, smp = sampler({filter = .Nearest, address_u = .Repeat, address_v = .Repeat})}
	draw(&r, sprites, &sprite, 3)
	pass_end(&r)
	barrier(&r, {.Color_Output}, {.Copy})
	copy_texture_to_buffer(&r, view, slab_gpu(&d, down) + VIEW_AT)
	barrier(&r, {.Copy}, {.Host})
	if !testing.expect(t, wait(&d, submit(&r), WAIT_LIMIT), "wait timed out") do return

	bytes := slab_cpu(&d, down)
	// What level l holds at (x, y).
	want :: proc(l, x, y: int, region, level2: [][4]u8, colors: [3][4]f32) -> [4]u8 {
		if l == 2 do return level2[y * 8 + x]
		if l == 1 && x >= RX && x < RX + RW && y >= RY && y < RY + RH do return region[(y - RY) * RW + x - RX]
		c := colors[l] * 255
		return {u8(c.r), u8(c.g), u8(c.b), u8(c.a)}
	}
	sizes := [3][2]int{{TW, TH}, {16, 12}, {8, 6}}
	for l in 0 ..< 3 {
		got := ([^][4]u8)(&bytes[offsets[l]])[:sizes[l].x * sizes[l].y]
		wrong := 0
		for p, i in got do if p != want(l, i % sizes[l].x, i / sizes[l].x, region, level2, colors) do wrong += 1
		testing.expectf(t, wrong == 0, "level %d: %d of %d texels wrong", l, wrong, len(got))
	}
	viewed := ([^][4]u8)(&bytes[VIEW_AT])[:W * H]
	wrong, first := 0, -1
	for p, i in viewed {
		w := want(1, i % W % 16, i / W % 12, region, level2, colors)
		near := true
		for c in 0 ..< 4 do near &&= abs(int(p[c]) - int(w[c])) <= 1
		if !near {
			if first < 0 do first = i
			wrong += 1
		}
	}
	testing.expectf(t, wrong == 0, "%d of %d sampled pixels aren't level 1's; pixel %d is %v", wrong, W * H, first, viewed[max(first, 0)])
	testing.expect_value(t, d.validation_errors, 0)
}

// 4x multisampling, as o3d's glass path uses it: a first pass draws the near
// quad into 4x colour and depth targets and stores both, then a second
// loads them, draws the far quad, which overlaps, and resolves the colour,
// keeping neither's samples. Inside, the resolve is exactly the quads'
// colours, the near one winning the overlap through the loaded depth; along
// an edge that cuts pixels, it blends with the clear.
@(test)
test_msaa :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	pipeline, err := pipeline_create(&d, {
		vertex = QUAD_VERT,
		fragment = QUAD_FRAG,
		colors = {{format = .RGBA8_Unorm}, {}, {}, {}},
		depth_format = .D32_Float,
		depth = {compare = .Greater, write = true},
		samples = 4,
	})
	if !testing.expect_value(t, err, Error.None) do return
	defer pipeline_destroy(&d, pipeline)
	color, cerr := texture_create(&d, {width = W, height = H, format = .RGBA8_Unorm, usage = {.Color_Target}, samples = 4})
	if !testing.expect_value(t, cerr, Error.None) do return
	init_fresh(&d, color)
	defer texture_destroy(&d, color)
	depth, derr := texture_create(&d, {width = W, height = H, format = .D32_Float, usage = {.Depth_Target}, samples = 4})
	if !testing.expect_value(t, derr, Error.None) do return
	init_fresh(&d, depth)
	defer texture_destroy(&d, depth)
	resolved, rerr := texture_create(&d, {width = W, height = H, format = .RGBA8_Unorm, usage = {.Color_Target}})
	if !testing.expect_value(t, rerr, Error.None) do return
	init_fresh(&d, resolved)
	defer texture_destroy(&d, resolved)
	indices, ierr := slab_create(&d, .Cpu_Write, 16)
	if !testing.expect_value(t, ierr, Error.None) do return
	defer slab_destroy(&d, indices)
	quad := [6]u16{0, 1, 2, 2, 1, 3}
	copy(slab_cpu(&d, indices), ([^]u8)(&quad)[:size_of(quad)])
	readback, berr := slab_create(&d, .Cpu_Read, W * H * 4)
	if !testing.expect_value(t, berr, Error.None) do return
	defer slab_destroy(&d, readback)
	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)

	// The near quad's left edge, clip x -0.8, is pixel x 6.4.
	near := Quad{color = {1, 0, 0, 1}, offset = {-0.8, -0.5}, size = 1.0, depth = 0.75}
	far := Quad{color = {0, 1, 0, 1}, offset = {-0.2, -0.5}, size = 1.0, depth = 0.25}
	begin(&r)
	pass := Pass{}
	pass.colors[0] = {texture = color, load = .Clear, store = .Store, clear = {0, 0, 1, 1}}
	pass.depth = {texture = depth, load = .Clear, store = .Store, clear = 0}
	pass_begin(&r, pass)
	draw_indexed(&r, pipeline, &near, slab_gpu(&d, indices), .U16, 6)
	pass_end(&r)
	barrier(&r, {.Color_Output, .Depth_Output}, {.Color_Output, .Depth_Output})
	pass.colors[0] = {texture = color, load = .Load, store = .Dont_Care, resolve = resolved}
	pass.depth = {texture = depth, load = .Load, store = .Dont_Care}
	pass_begin(&r, pass)
	draw_indexed(&r, pipeline, &far, slab_gpu(&d, indices), .U16, 6)
	pass_end(&r)
	barrier(&r, {.Color_Output}, {.Copy})
	copy_texture_to_buffer(&r, resolved, slab_gpu(&d, readback))
	barrier(&r, {.Copy}, {.Host})
	if !testing.expect(t, wait(&d, submit(&r), WAIT_LIMIT), "wait timed out") do return
	px := ([^][4]u8)(raw_data(slab_cpu(&d, readback)))[:W * H]
	RED :: [4]u8{255, 0, 0, 255}
	GREEN_PX :: [4]u8{0, 255, 0, 255}
	BLUE_PX :: [4]u8{0, 0, 255, 255}
	testing.expectf(t, pixel_at(px, 0, 0) == RED, "the overlap is %v, want the near quad", pixel_at(px, 0, 0))
	testing.expectf(t, pixel_at(px, -0.6, 0) == RED, "the near quad alone is %v", pixel_at(px, -0.6, 0))
	testing.expectf(t, pixel_at(px, 0.6, 0) == GREEN_PX, "the far quad alone is %v", pixel_at(px, 0.6, 0))
	testing.expectf(t, pixel_at(px, -0.95, 0) == BLUE_PX, "left of both quads is %v", pixel_at(px, -0.95, 0))
	edge := px[(H / 2) * W + 6]
	testing.expectf(t, edge.r > 20 && edge.r < 235 && edge.b > 20 && edge.b < 235 && int(edge.r) + int(edge.b) >= 254 && edge.g == 0, "the near quad's edge pixel is %v, want red and blue blended", edge)
	testing.expect_value(t, d.validation_errors, 0)
}

// gl_SampleMask, and samples kept from one pass to the next. A 4x target is
// cleared black and a white screen drawn to sample 0 only, then stored and
// resolved; a second pass loads the samples and draws to sample 1. The
// resolves read a quarter, then a half, white everywhere, wherever each API
// puts its samples.
@(test)
test_sample_mask :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	pipeline, err := pipeline_create(&d, {vertex = SCREEN_VERT, fragment = MASK_FRAG, colors = {{format = .RGBA8_Unorm}, {}, {}, {}}, samples = 4})
	if !testing.expect_value(t, err, Error.None) do return
	defer pipeline_destroy(&d, pipeline)
	color, cerr := texture_create(&d, {width = W, height = H, format = .RGBA8_Unorm, usage = {.Color_Target}, samples = 4})
	if !testing.expect_value(t, cerr, Error.None) do return
	init_fresh(&d, color)
	defer texture_destroy(&d, color)
	resolved, rerr := texture_create(&d, {width = W, height = H, format = .RGBA8_Unorm, usage = {.Color_Target}})
	if !testing.expect_value(t, rerr, Error.None) do return
	init_fresh(&d, resolved)
	defer texture_destroy(&d, resolved)
	readback, berr := slab_create(&d, .Cpu_Read, 2 * W * H * 4)
	if !testing.expect_value(t, berr, Error.None) do return
	defer slab_destroy(&d, readback)
	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)

	begin(&r)
	pass := Pass{}
	pass.colors[0] = {texture = color, load = .Clear, store = .Store, clear = {0, 0, 0, 1}, resolve = resolved}
	for bit, i in ([2]u32{0b0001, 0b0010}) {
		if i == 1 {
			barrier(&r, {.Color_Output, .Copy}, {.Color_Output})
			pass.colors[0].load = .Load
		}
		pass_begin(&r, pass)
		m := Mask{color = {1, 1, 1, 1}, mask = bit}
		draw(&r, pipeline, &m, 3)
		pass_end(&r)
		barrier(&r, {.Color_Output}, {.Copy})
		copy_texture_to_buffer(&r, resolved, slab_gpu(&d, readback) + Gpu_Ptr(i * W * H * 4))
	}
	barrier(&r, {.Copy}, {.Host})
	if !testing.expect(t, wait(&d, submit(&r), WAIT_LIMIT), "wait timed out") do return
	px := ([^][4]u8)(raw_data(slab_cpu(&d, readback)))[:2 * W * H]
	for want, i in ([2]f32{0.25, 0.5}) {
		wrong, first := 0, -1
		for p, j in px[i * W * H:][:W * H] {
			if !near_unorm(p, {want, want, want, 1}) {
				if first < 0 do first = j
				wrong += 1
			}
		}
		testing.expectf(t, wrong == 0, "pass %d: %d of %d pixels aren't %v white; pixel %d is %v", i, wrong, W * H, want, first, px[i * W * H + max(first, 0)])
	}
	testing.expect_value(t, d.validation_errors, 0)
}

// viewport: the corner triangle (the top half's left part of clip space)
// drawn into the target's top-left quarter, then its bottom-right quarter,
// still +Y up in each; nothing lands outside them.
@(test)
test_viewport :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	pipeline, err := pipeline_create(&d, {vertex = CORNER, fragment = GREEN, colors = {{format = .RGBA8_Unorm}, {}, {}, {}}})
	if !testing.expect_value(t, err, Error.None) do return
	defer pipeline_destroy(&d, pipeline)
	target, terr := texture_create(&d, {width = W, height = H, format = .RGBA8_Unorm, usage = {.Color_Target}})
	if !testing.expect_value(t, terr, Error.None) do return
	init_fresh(&d, target)
	defer texture_destroy(&d, target)
	readback, berr := slab_create(&d, .Cpu_Read, W * H * 4)
	if !testing.expect_value(t, berr, Error.None) do return
	defer slab_destroy(&d, readback)
	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)
	begin(&r)
	pass := Pass{}
	pass.colors[0] = {texture = target, load = .Clear, clear = {0, 0, 1, 1}}
	pass_begin(&r, pass)
	for rect in ([2]Rect{{0, 0, W / 2, H / 2}, {W / 2, H / 2, W / 2, H / 2}}) {
		viewport(&r, rect)
		draw_bytes(&r, pipeline, nil, 3)
	}
	pass_end(&r)
	barrier(&r, {.Color_Output}, {.Copy})
	copy_texture_to_buffer(&r, target, slab_gpu(&d, readback))
	barrier(&r, {.Copy}, {.Host})
	if !testing.expect(t, wait(&d, submit(&r), WAIT_LIMIT), "wait timed out") do return
	px := ([^][4]u8)(raw_data(slab_cpu(&d, readback)))[:W * H]
	GREEN_PX :: [4]u8{0, 255, 0, 255}
	BLUE_PX :: [4]u8{0, 0, 255, 255}
	// In each quarter: its top-left pixel inside, its bottom-left and
	// top-right outside, as test_draw_y_up checks the whole target.
	at :: proc(px: [][4]u8, x, y: int) -> [4]u8 {return px[y * W + x]}
	for q in ([2][2]int{{0, 0}, {W / 2, H / 2}}) {
		testing.expectf(t, at(px, q.x + 1, q.y + 1) == GREEN_PX, "quarter %v: top-left %v, want green", q, at(px, q.x + 1, q.y + 1))
		testing.expectf(t, at(px, q.x + 1, q.y + H / 2 - 2) == BLUE_PX, "quarter %v: bottom-left %v, want the clear colour", q, at(px, q.x + 1, q.y + H / 2 - 2))
		testing.expectf(t, at(px, q.x + W / 2 - 2, q.y + H / 4 - 2) == BLUE_PX, "quarter %v: right of the triangle %v, want the clear colour", q, at(px, q.x + W / 2 - 2, q.y + H / 4 - 2))
	}
	green := 0
	for p, i in px {
		if p != GREEN_PX do continue
		green += 1
		x, y := i % W, i / W
		inside := (x < W / 2 && y < H / 2) || (x >= W / 2 && y >= H / 2)
		if !inside do testing.expectf(t, false, "pixel (%d, %d) green outside the viewports", x, y)
	}
	// Each viewport's triangle is a quarter of its quarter, give or take.
	testing.expectf(t, abs(green - W * H / 8) <= W, "%d green pixels, want about %d", green, W * H / 8)
	testing.expect_value(t, d.validation_errors, 0)
}

// Face culling. tri.vert's triangles go round counter-clockwise as clip
// space has them, +Y up (corner, along +X, along +Y): front-facing with the
// default front, so culling backs keeps them and culling fronts drops them,
// and with Clockwise fronts culling backs drops them.
@(test)
test_cull :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	cases := [?]struct {
		cull:    Cull,
		front:   Winding,
		visible: bool,
	}{{.None, .Counter_Clockwise, true}, {.Back, .Counter_Clockwise, true}, {.Front, .Counter_Clockwise, false}, {.Back, .Clockwise, false}, {.Front, .Clockwise, true}}
	tris := []Tri{{color = {1, 0, 0, 1}, offset = {-0.9, 0.1}, size = 0.8}}
	for c in cases {
		pipeline, err := pipeline_create(&d, {vertex = TRI_VERT, fragment = TRI_FRAG, colors = {{format = .RGBA8_Unorm}, {}, {}, {}}, cull = c.cull, front = c.front})
		if !testing.expect_value(t, err, Error.None) do return
		defer pipeline_destroy(&d, pipeline)
		pixels, ok := render(t, &d, {0, 0, 1, 1}, pipeline, tris)
		if !ok do return
		got := pixel_at(pixels[:], -0.7, 0.3)
		want := [4]u8{255, 0, 0, 255} if c.visible else [4]u8{0, 0, 255, 255}
		testing.expectf(t, got == want, "cull %v, front %v: the triangle's pixel is %v, want %v", c.cull, c.front, got, want)
	}
	testing.expect_value(t, d.validation_errors, 0)
}

// 2D arrays: a 16x12 texture of 2 layers and 2 levels, each (level, layer)
// cleared by a pass into it, a region of (level 0, layer 1) uploaded, each
// read back on its own, then sampled as a texture2DArray (layers.frag) at a
// layer and an explicit level, texel for pixel.
@(test)
test_arrays :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	TW :: 16
	TH :: 12
	tex, terr := texture_create(&d, {width = TW, height = TH, format = .RGBA8_Unorm, usage = {.Color_Target, .Sampled}, levels = 2, layers = 2})
	if !testing.expect_value(t, terr, Error.None) do return
	init_fresh(&d, tex)
	defer texture_destroy(&d, tex)
	pipeline, perr := pipeline_create(&d, {vertex = LAYERS_VERT, fragment = LAYERS_FRAG, colors = {{format = .RGBA8_Unorm}, {}, {}, {}}})
	if !testing.expect_value(t, perr, Error.None) do return
	defer pipeline_destroy(&d, pipeline)
	views: [2]Texture
	for &v, i in views {
		e: Error
		v, e = texture_create(&d, {width = TW >> uint(i), height = TH >> uint(i), format = .RGBA8_Unorm, usage = {.Color_Target}})
		if !testing.expect_value(t, e, Error.None) do return
		init_fresh(&d, v)
	}
	defer for v in views do texture_destroy(&d, v)
	RX, RY, RW, RH :: 3, 2, 5, 4
	up, uerr := slab_create(&d, .Cpu_Write, 64 + RW * RH * 4)
	if !testing.expect_value(t, uerr, Error.None) do return
	defer slab_destroy(&d, up)
	cpu := slab_cpu(&d, up)
	v := ([^]Vertex)(raw_data(cpu))[:3]
	v[0] = {pos = {-1, -1, 0}, uv = {0, 1}}
	v[1] = {pos = {3, -1, 0}, uv = {2, 1}}
	v[2] = {pos = {-1, 3, 0}, uv = {0, -1}}
	region := ([^][4]u8)(&cpu[64])[:RW * RH]
	for &p, i in region do p = {u8(10 * i), 99, u8(255 - i), 255}
	// (level, layer) at level * 2 + layer.
	colors := [4][4]f32{{1, 0, 0, 1}, {0, 1, 0, 1}, {1, 1, 0, 1}, {0, 1, 1, 1}}
	sizes := [2][2]int{{TW, TH}, {TW / 2, TH / 2}}
	offsets := [4]int{0, TW * TH * 4, 2 * TW * TH * 4, 2 * TW * TH * 4 + TW * TH}
	VIEWS_AT :: 2 * TW * TH * 4 + 2 * TW * TH
	down, derr := slab_create(&d, .Cpu_Read, VIEWS_AT + TW * TH * 4 + TW * TH)
	if !testing.expect_value(t, derr, Error.None) do return
	defer slab_destroy(&d, down)
	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)

	begin(&r)
	for level in 0 ..< 2 do for layer in 0 ..< 2 {
		pass := Pass{}
		pass.colors[0] = {texture = tex, level = u32(level), layer = u32(layer), load = .Clear, clear = colors[level * 2 + layer]}
		pass_begin(&r, pass)
		pass_end(&r)
	}
	barrier(&r, {.Color_Output}, {.Copy})
	copy_buffer_to_texture(&r, slab_gpu(&d, up) + 64, tex, {layer = 1, x = RX, y = RY, width = RW, height = RH})
	barrier(&r, {.Copy}, {.Copy, .Fragment})
	for level in 0 ..< 2 do for layer in 0 ..< 2 do copy_texture_to_buffer(&r, tex, slab_gpu(&d, down) + Gpu_Ptr(offsets[level * 2 + layer]), {level = u32(level), layer = u32(layer)})
	// Layer 1 at level 0, then layer 0 at level 1, each into a target its size.
	reads := [2][2]f32{{1, 0}, {0, 1}}
	for read, i in reads {
		pass := Pass{}
		pass.colors[0] = {texture = views[i], load = .Clear}
		pass_begin(&r, pass)
		push := Layers{verts = slab_gpu(&d, up), tex = tex, smp = sampler({filter = .Nearest}), layer = read[0], lod = read[1]}
		draw(&r, pipeline, &push, 3)
		pass_end(&r)
	}
	barrier(&r, {.Color_Output}, {.Copy})
	copy_texture_to_buffer(&r, views[0], slab_gpu(&d, down) + VIEWS_AT)
	copy_texture_to_buffer(&r, views[1], slab_gpu(&d, down) + VIEWS_AT + TW * TH * 4)
	barrier(&r, {.Copy}, {.Host})
	if !testing.expect(t, wait(&d, submit(&r), WAIT_LIMIT), "wait timed out") do return

	bytes := slab_cpu(&d, down)
	want :: proc(level, layer, x, y: int, colors: [4][4]f32, region: [][4]u8) -> [4]u8 {
		if level == 0 && layer == 1 && x >= RX && x < RX + RW && y >= RY && y < RY + RH do return region[(y - RY) * RW + x - RX]
		c := colors[level * 2 + layer] * 255
		return {u8(c.r), u8(c.g), u8(c.b), u8(c.a)}
	}
	for level in 0 ..< 2 do for layer in 0 ..< 2 {
		size := sizes[level]
		got := ([^][4]u8)(&bytes[offsets[level * 2 + layer]])[:size.x * size.y]
		wrong := 0
		for p, i in got do if p != want(level, layer, i % size.x, i / size.x, colors, region) do wrong += 1
		testing.expectf(t, wrong == 0, "level %d layer %d: %d of %d texels wrong", level, layer, wrong, len(got))
	}
	for read, i in reads {
		size := sizes[i]
		at := VIEWS_AT + (0 if i == 0 else TW * TH * 4)
		got := ([^][4]u8)(&bytes[at])[:size.x * size.y]
		wrong := 0
		for p, j in got do if p != want(int(read[1]), int(read[0]), j % size.x, j / size.x, colors, region) do wrong += 1
		testing.expectf(t, wrong == 0, "sampling layer %v at level %v: %d of %d pixels wrong", read[0], read[1], wrong, len(got))
	}
	testing.expect_value(t, d.validation_errors, 0)
}

// A mip chain built level by level, as ovg's and o3d's mip passes do: each
// pass renders into level l of a texture while sampling a view of level l-1
// alone (texture_view), Linear at the centre of each 2x2 block, so each
// level is the one before box-filtered. Levels 1 and 2 are checked against
// that filter run on the level before as read back.
@(test)
test_texture_view :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	TW :: 32
	TH :: 24
	tex, terr := texture_create(&d, {width = TW, height = TH, format = .RGBA8_Unorm, usage = {.Color_Target, .Sampled}, levels = 3})
	if !testing.expect_value(t, terr, Error.None) do return
	init_fresh(&d, tex)
	levels: [2]Texture
	for &v, i in levels {
		e: Error
		v, e = texture_view(&d, tex, u32(i))
		if !testing.expect_value(t, e, Error.None) do return
		w, h := texture_size(&d, v)
		testing.expectf(t, w == TW >> uint(i) && h == TH >> uint(i), "view of level %d is %dx%d", i, w, h)
	}
	sprites, serr := pipeline_create(&d, {vertex = SPRITE_VERT, fragment = SPRITE_FRAG, colors = {{format = .RGBA8_Unorm}, {}, {}, {}}})
	if !testing.expect_value(t, serr, Error.None) do return
	defer pipeline_destroy(&d, sprites)
	up, uerr := slab_create(&d, .Cpu_Write, 64 + TW * TH * 4)
	if !testing.expect_value(t, uerr, Error.None) do return
	defer slab_destroy(&d, up)
	cpu := slab_cpu(&d, up)
	v := ([^]Vertex)(raw_data(cpu))[:3]
	v[0] = {pos = {-1, -1, 0}, uv = {0, 1}}
	v[1] = {pos = {3, -1, 0}, uv = {2, 1}}
	v[2] = {pos = {-1, 3, 0}, uv = {0, -1}}
	base := ([^][4]u8)(&cpu[64])[:TW * TH]
	for &p, i in base {
		x, y := i % TW, i / TW
		p = {u8(x * 8), u8(y * 10), u8((x * 37 + y * 91) % 256), 255}
	}
	offsets := [3]int{0, TW * TH * 4, TW * TH * 4 + 16 * 12 * 4}
	down, derr := slab_create(&d, .Cpu_Read, offsets[2] + 8 * 6 * 4)
	if !testing.expect_value(t, derr, Error.None) do return
	defer slab_destroy(&d, down)
	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)

	begin(&r)
	copy_buffer_to_texture(&r, slab_gpu(&d, up) + 64, tex)
	barrier(&r, {.Copy}, {.Fragment})
	for l in 1 ..< 3 {
		pass := Pass{}
		pass.colors[0] = {texture = tex, level = u32(l), load = .Dont_Care}
		pass_begin(&r, pass)
		sprite := Sprite{verts = slab_gpu(&d, up), tex = levels[l - 1], smp = sampler({})}
		draw(&r, sprites, &sprite, 3)
		pass_end(&r)
		barrier(&r, {.Color_Output}, {.Fragment, .Copy})
	}
	for l in 0 ..< 3 do copy_texture_to_buffer(&r, tex, slab_gpu(&d, down) + Gpu_Ptr(offsets[l]), {level = u32(l)})
	barrier(&r, {.Copy}, {.Host})
	if !testing.expect(t, wait(&d, submit(&r), WAIT_LIMIT), "wait timed out") do return

	bytes := slab_cpu(&d, down)
	for l in 1 ..< 3 {
		pw, ph := TW >> uint(l - 1), TH >> uint(l - 1)
		prev := ([^][4]u8)(&bytes[offsets[l - 1]])[:pw * ph]
		got := ([^][4]u8)(&bytes[offsets[l]])[:pw * ph / 4]
		wrong, first := 0, -1
		for p, i in got {
			x, y := i % (pw / 2), i / (pw / 2)
			sum: [4]f32
			for dy in 0 ..< 2 do for dx in 0 ..< 2 {
				q := prev[(2 * y + dy) * pw + 2 * x + dx]
				sum += {f32(q.r), f32(q.g), f32(q.b), f32(q.a)}
			}
			near := true
			for c in 0 ..< 4 do near &&= abs(f32(p[c]) - sum[c] / 4) <= 1
			if !near {
				if first < 0 do first = i
				wrong += 1
			}
		}
		testing.expectf(t, wrong == 0, "level %d: %d of %d texels aren't the level before box-filtered; texel %d is %v", l, wrong, len(got), first, got[max(first, 0)])
	}
	// The views go first; device_destroy would free them before the texture too.
	for v in levels do texture_destroy(&d, v)
	texture_destroy(&d, tex)
	testing.expect_value(t, d.validation_errors, 0)
}

// Handles behind a pointer (GPU_LAYOUT.md): material.frag reads the second
// of two textures, a sampler and a tint from a Material through the push
// block's pointer, at constant indices. Two Materials sit in one slab; the
// draw's pointer is at the second, whose second texture, sampled texel for
// pixel with Nearest and tinted, is what lands. Its first texture is the
// other one, so reading the wrong element of the array shows (oksl v0.1.14
// declared such an array in MSL as one handle).
@(test)
test_material :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	pipeline, err := pipeline_create(&d, {vertex = MATERIAL_VERT, fragment = MATERIAL_FRAG, colors = {{format = .RGBA8_Unorm}, {}, {}, {}}})
	if !testing.expect_value(t, err, Error.None) do return
	defer pipeline_destroy(&d, pipeline)
	textures: [2]Texture
	for &tex in textures {
		e: Error
		tex, e = texture_create(&d, {width = W, height = H, format = .RGBA8_Unorm, usage = {.Sampled}})
		if !testing.expect_value(t, e, Error.None) do return
		init_fresh(&d, tex)
	}
	defer for tex in textures do texture_destroy(&d, tex)
	// The triangle at byte 0, the Materials at 64, the texels at 128 and
	// after.
	MATS_AT :: 64
	TEXELS_AT :: 128
	slab, serr := slab_create(&d, .Cpu_Write, TEXELS_AT + 2 * W * H * 4)
	if !testing.expect_value(t, serr, Error.None) do return
	defer slab_destroy(&d, slab)
	cpu := slab_cpu(&d, slab)
	v := ([^]Vertex)(raw_data(cpu))[:3]
	v[0] = {pos = {-1, -1, 0}, uv = {0, 1}}
	v[1] = {pos = {3, -1, 0}, uv = {2, 1}}
	v[2] = {pos = {-1, 3, 0}, uv = {0, -1}}
	mats := ([^]Material)(&cpu[MATS_AT])[:2]
	mats[0] = {albedo = {textures[1], textures[1]}, smp = sampler({}), tint = {1, 1, 1, 1}}
	mats[1] = {albedo = {textures[0], textures[1]}, smp = sampler({filter = .Nearest}), tint = {1, 0.5, 1, 1}}
	texels := ([^][4]u8)(&cpu[TEXELS_AT])[:2 * W * H]
	for &p in texels[:W * H] do p = {255, 0, 0, 255}
	for &p, i in texels[W * H:] {
		x, y := i % W, i / W
		p = {u8(x * 4), u8(y * 5), u8((x * 7 + y * 13) % 256), 255}
	}
	up: Recorder
	if !testing.expect_value(t, recorder_init(&d, &up), Error.None) do return
	defer recorder_destroy(&up)
	begin(&up)
	for tex, i in textures do copy_buffer_to_texture(&up, slab_gpu(&d, slab) + Gpu_Ptr(TEXELS_AT + i * W * H * 4), tex)
	_ = submit(&up)

	push := Material_Draw{mat = slab_gpu(&d, slab) + MATS_AT + size_of(Material), verts = slab_gpu(&d, slab)}
	pixels, ok := render(t, &d, {0, 0, 1, 1}, pipeline, push = ([^]u8)(&push)[:size_of(push)], written = {.Copy})
	if !ok do return
	wrong, first := 0, -1
	for p, i in pixels {
		c := texels[W * H + i]
		if !near_unorm(p, {f32(c.r) / 255, f32(c.g) / 255 * 0.5, f32(c.b) / 255, 1}) {
			if first < 0 do first = i
			wrong += 1
		}
	}
	testing.expectf(t, wrong == 0, "%d of %d pixels aren't the second Material's texel tinted; pixel %d is %v from %v", wrong, W * H, first, pixels[max(first, 0)], texels[W * H + max(first, 0)])
	testing.expect_value(t, d.validation_errors, 0)
}

// The copies on the GPU. A region of an array's layer 1 goes into a cleared
// 2D texture at an offset, and the whole layer into another (ovg's layer
// into its target, o3d's light into its reflection); 64 bytes go between two
// slabs at unaligned-to-16 offsets, then 16 of them on within the second,
// after a barrier. Everything a copy doesn't name stays as it was.
@(test)
test_copies :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	TW :: 16
	TH :: 12
	array, aerr := texture_create(&d, {width = TW, height = TH, format = .RGBA8_Unorm, usage = {.Sampled}, layers = 2})
	if !testing.expect_value(t, aerr, Error.None) do return
	init_fresh(&d, array)
	defer texture_destroy(&d, array)
	targets: [2]Texture
	for &tex in targets {
		e: Error
		tex, e = texture_create(&d, {width = TW, height = TH, format = .RGBA8_Unorm, usage = {.Color_Target}})
		if !testing.expect_value(t, e, Error.None) do return
		init_fresh(&d, tex)
	}
	defer for tex in targets do texture_destroy(&d, tex)
	src, serr := slab_create(&d, .Cpu_Write, TW * TH * 4 + 256)
	if !testing.expect_value(t, serr, Error.None) do return
	defer slab_destroy(&d, src)
	dst, derr := slab_create(&d, .Cpu_Read, 2 * TW * TH * 4 + 256)
	if !testing.expect_value(t, derr, Error.None) do return
	defer slab_destroy(&d, dst)
	BYTES_AT :: TW * TH * 4
	texels := ([^][4]u8)(raw_data(slab_cpu(&d, src)))[:TW * TH]
	for &p, i in texels do p = {u8(i), u8(255 - i), u8(i * 3), 255}
	in_bytes := slab_cpu(&d, src)[BYTES_AT:][:256]
	for &b, i in in_bytes do b = u8(i * 7 + 1)
	out_bytes := slab_cpu(&d, dst)[2 * TW * TH * 4:][:256]
	for &b in out_bytes do b = 0xA5
	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)

	RX, RY, RW, RH :: 2, 1, 6, 4
	AX, AY :: 5, 3
	begin(&r)
	copy_buffer_to_texture(&r, slab_gpu(&d, src), array, {layer = 1})
	pass := Pass{}
	pass.colors[0] = {texture = targets[0], load = .Clear, clear = {0, 0, 1, 1}}
	pass_begin(&r, pass)
	pass_end(&r)
	barrier(&r, {.Copy, .Color_Output}, {.Copy})
	copy_texture_to_texture(&r, array, targets[0], {layer = 1, x = RX, y = RY, width = RW, height = RH}, {x = AX, y = AY})
	copy_texture_to_texture(&r, array, targets[1], {layer = 1})
	copy_buffer_to_buffer(&r, slab_gpu(&d, src) + BYTES_AT + 4, slab_gpu(&d, dst) + 2 * TW * TH * 4 + 12, 64)
	barrier(&r, {.Copy}, {.Copy})
	for tex, i in targets do copy_texture_to_buffer(&r, tex, slab_gpu(&d, dst) + Gpu_Ptr(i * TW * TH * 4))
	copy_buffer_to_buffer(&r, slab_gpu(&d, dst) + 2 * TW * TH * 4 + 12, slab_gpu(&d, dst) + 2 * TW * TH * 4 + 128, 16)
	barrier(&r, {.Copy}, {.Host})
	if !testing.expect(t, wait(&d, submit(&r), WAIT_LIMIT), "wait timed out") do return

	got := ([^][4]u8)(raw_data(slab_cpu(&d, dst)))[:2 * TW * TH]
	wrong := 0
	for p, i in got[:TW * TH] {
		x, y := i % TW, i / TW
		want := [4]u8{0, 0, 255, 255}
		if x >= AX && x < AX + RW && y >= AY && y < AY + RH do want = texels[(RY + y - AY) * TW + RX + x - AX]
		if p != want do wrong += 1
	}
	testing.expectf(t, wrong == 0, "the region's copy: %d of %d texels wrong", wrong, TW * TH)
	wrong = 0
	for p, i in got[TW * TH:] do if p != texels[i] do wrong += 1
	testing.expectf(t, wrong == 0, "the whole layer's copy: %d of %d texels wrong", wrong, TW * TH)
	wrong = 0
	for b, i in out_bytes {
		want: u8 = 0xA5
		if i >= 12 && i < 76 do want = in_bytes[i - 12 + 4]
		if i >= 128 && i < 144 do want = in_bytes[i - 128 + 4]
		if b != want do wrong += 1
	}
	testing.expectf(t, wrong == 0, "the buffer copies: %d of 256 bytes wrong", wrong)
	testing.expect_value(t, d.validation_errors, 0)
}

// Recordings dropped without a submit: a recorder destroyed with a copy's
// encoder still open, and one begun again mid-pass, which drops what it
// recorded. The second then records a frame as usual. (On Metal both paths
// end the open encoder; before, they leaked it, which no check here sees.)
@(test)
test_abandoned_recording :: proc(t: ^testing.T) {
	d: Device
	if !open(t, &d) do return
	defer device_destroy(&d)
	tex, terr := texture_create(&d, {width = W, height = H, format = .RGBA8_Unorm, usage = {.Color_Target, .Sampled}})
	if !testing.expect_value(t, terr, Error.None) do return
	init_fresh(&d, tex)
	defer texture_destroy(&d, tex)
	slab, serr := slab_create(&d, .Cpu_Read, W * H * 4)
	if !testing.expect_value(t, serr, Error.None) do return
	defer slab_destroy(&d, slab)

	dropped: Recorder
	if !testing.expect_value(t, recorder_init(&d, &dropped), Error.None) do return
	begin(&dropped)
	copy_texture_to_buffer(&dropped, tex, slab_gpu(&d, slab))
	recorder_destroy(&dropped)

	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)
	pass := Pass{}
	pass.colors[0] = {texture = tex, load = .Clear, clear = {0, 0, 1, 1}}
	begin(&r)
	pass_begin(&r, pass)
	begin(&r)
	pass_begin(&r, pass)
	pass_end(&r)
	barrier(&r, {.Color_Output}, {.Copy})
	copy_texture_to_buffer(&r, tex, slab_gpu(&d, slab))
	barrier(&r, {.Copy}, {.Host})
	if !testing.expect(t, wait(&d, submit(&r), WAIT_LIMIT), "wait timed out") do return
	px := ([^][4]u8)(raw_data(slab_cpu(&d, slab)))[:W * H]
	testing.expectf(t, px[0] == {0, 0, 255, 255}, "the frame after the dropped ones cleared to %v", px[0])
	testing.expect_value(t, d.validation_errors, 0)
}
