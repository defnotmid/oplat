#+build linux, windows
package gpu

import "core:os"
import "core:testing"
import vk "vendor:vulkan"

// texture_init's layout change rides the next barrier: after that barrier's
// earlier stages, and before those of its later stages the texture can be
// used in, so neither the host's nor a stage its usage has no part in. A
// barrier before the host alone leaves it for the next. With no barrier
// after it, the next pass, copy, dispatch or submit makes it, after nothing
// and before the texture's own stages, as for a created texture's fresh
// bytes. Sync validation sees no hazard between images sharing memory,
// so this checks the barriers recorded.
@(test)
test_vulkan_init_rides_barrier :: proc(t: ^testing.T) {
	d: Device
	library := os.get_env("OPLAT_VULKAN_LIBRARY", context.temp_allocator)
	if !testing.expect_value(t, device_init(&d, {debug = true, vulkan_library = library}), Error.None) do return
	defer device_destroy(&d)
	fill, cerr := compute_pipeline_create(&d, {shader = {spirv = #load("testdata/storage_image.comp.spv"), spirv_entry = "main"}, group_size = StorageImageFill_GROUP_SIZE})
	if !testing.expect_value(t, cerr, Error.None) do return
	defer compute_pipeline_destroy(&d, fill)
	// Five targets side by side, each in bytes nothing used before.
	desc := Texture_Desc{width = 16, height = 16, format = .RGBA8_Unorm, usage = {.Color_Target}}
	size, align, err := texture_size_align(&d, desc)
	if !testing.expect_value(t, err, Error.None) do return
	stride := (size + align - 1) &~ (align - 1)
	heap, herr := heap_create(&d, 5 * stride)
	if !testing.expect_value(t, herr, Error.None) do return
	defer heap_destroy(&d, heap)
	tex: [5]Texture
	for &x, i in tex {
		terr: Error
		x, terr = texture_place(&d, desc, heap, i * stride)
		if !testing.expect_value(t, terr, Error.None) do return
	}
	defer for x in tex do texture_destroy(&d, x)
	read, rerr := slab_create(&d, .Cpu_Read, 16 * 16 * 4)
	if !testing.expect_value(t, rerr, Error.None) do return
	defer slab_destroy(&d, read)
	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)
	target_stages := vk.PipelineStageFlags2{.COPY, .COLOR_ATTACHMENT_OUTPUT}

	begin(&r)
	texture_init(&r, tex[0])
	barrier(&r, {.Copy}, {.Host})
	testing.expectf(t, len(r.inits) == 1, "a barrier before the host alone took texture_init's layout change")
	barrier(&r, {.Copy}, {.Color_Output, .Fragment, .Host})
	testing.expect_value(t, len(r.inits), 0)
	if testing.expect_value(t, len(r.init_barriers), 1) {
		b := r.init_barriers[0]
		testing.expect(t, b.srcStageMask == {.COPY}, "the layout change isn't after the copy")
		testing.expectf(t, b.dstStageMask == {.COLOR_ATTACHMENT_OUTPUT}, "the layout change is before %v, not colour output alone", b.dstStageMask)
		testing.expect(t, b.dstAccessMask == {.COLOR_ATTACHMENT_READ, .COLOR_ATTACHMENT_WRITE})
		testing.expect(t, b.oldLayout == .UNDEFINED && b.newLayout == .GENERAL)
	}
	// With no barrier after it: a pass, a copy, a dispatch, then a submit.
	point: Timeline
	for k in 1 ..< 5 {
		texture_init(&r, tex[k])
		switch k {
		case 1:
			pass := Pass{}
			pass.colors[0] = {texture = tex[k], load = .Clear}
			pass_begin(&r, pass)
			pass_end(&r)
		case 2:
			copy_texture_to_buffer(&r, tex[k], slab_gpu(&d, read))
		case 3:
			// One group, every invocation past a zero size: it stores nothing.
			nothing := StorageImageFill{}
			dispatch(&r, fill, &nothing, 1, 1)
		case 4:
			point = submit(&r)
		}
		testing.expectf(t, len(r.inits) == 0, "case %d left texture_init's layout change queued", k)
		if testing.expect_value(t, len(r.init_barriers), 1) {
			b := r.init_barriers[0]
			testing.expectf(t, b.srcStageMask == {}, "case %d: a fresh texture's layout change waits for %v", k, b.srcStageMask)
			testing.expectf(t, b.dstStageMask == target_stages, "case %d: the layout change is before %v, not a target's stages", k, b.dstStageMask)
		}
	}
	testing.expect(t, wait(&d, point, WAIT_LIMIT), "wait timed out")

	// A created texture's fresh bytes: its layout change, at the submit,
	// is after nothing and before a sampled texture's stages alone.
	sampled, serr := texture_create(&d, {width = 16, height = 16, format = .RGBA8_Unorm, usage = {.Sampled}})
	if !testing.expect_value(t, serr, Error.None) do return
	defer texture_destroy(&d, sampled)
	begin(&r)
	texture_init(&r, sampled)
	testing.expect(t, wait(&d, submit(&r), WAIT_LIMIT), "wait timed out")
	if testing.expect_value(t, len(r.init_barriers), 1) {
		b := r.init_barriers[0]
		testing.expectf(t, b.srcStageMask == {}, "a created texture's layout change waits for %v", b.srcStageMask)
		testing.expectf(t, .FRAGMENT_SHADER in b.dstStageMask && .COPY in b.dstStageMask, "a sampled texture's layout change is before %v", b.dstStageMask)
		testing.expectf(t, b.dstStageMask & {.ALL_COMMANDS, .COLOR_ATTACHMENT_OUTPUT, .EARLY_FRAGMENT_TESTS} == {}, "a sampled texture's layout change is before %v", b.dstStageMask)
	}
	testing.expect_value(t, d.validation_errors, 0)
}
