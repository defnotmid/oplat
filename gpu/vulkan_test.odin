#+build linux, windows
package gpu

import "core:os"
import "core:testing"

// texture_init's layout change rides the next barrier with that barrier's
// stages: after a copy that last used the bytes, before colour output, not
// a barrier before the host alone, which orders no GPU use. One with no
// barrier after it rides the next pass, after nothing. Sync
// validation sees no hazard between images sharing memory, so this checks
// the barriers recorded.
@(test)
test_vulkan_init_rides_barrier :: proc(t: ^testing.T) {
	d: Device
	library := os.get_env("OPLAT_VULKAN_LIBRARY", context.temp_allocator)
	if !testing.expect_value(t, device_init(&d, {debug = true, vulkan_library = library}), Error.None) do return
	defer device_destroy(&d)
	desc := Texture_Desc{width = 16, height = 16, format = .RGBA8_Unorm, usage = {.Color_Target}}
	size, _, err := texture_size_align(&d, desc)
	if !testing.expect_value(t, err, Error.None) do return
	heap, herr := heap_create(&d, size)
	if !testing.expect_value(t, herr, Error.None) do return
	defer heap_destroy(&d, heap)
	tex, terr := texture_place(&d, desc, heap, 0)
	if !testing.expect_value(t, terr, Error.None) do return
	defer texture_destroy(&d, tex)
	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)

	begin(&r)
	texture_init(&r, tex)
	barrier(&r, {.Copy}, {.Host})
	testing.expectf(t, len(r.inits) == 1, "a barrier before the host alone took texture_init's layout change")
	barrier(&r, {.Copy}, {.Color_Output})
	testing.expect_value(t, len(r.inits), 0)
	if testing.expect_value(t, len(r.init_barriers), 1) {
		b := r.init_barriers[0]
		testing.expect(t, b.srcStageMask == {.COPY}, "the layout change isn't after the copy")
		testing.expect(t, b.dstStageMask == {.COLOR_ATTACHMENT_OUTPUT}, "the layout change isn't before colour output")
		testing.expect(t, b.oldLayout == .UNDEFINED && b.newLayout == .GENERAL)
	}
	texture_init(&r, tex)
	pass := Pass{}
	pass.colors[0] = {texture = tex, load = .Clear}
	pass_begin(&r, pass)
	pass_end(&r)
	if testing.expect_value(t, len(r.init_barriers), 1) {
		testing.expect(t, r.init_barriers[0].srcStageMask == {}, "a fresh texture's layout change waits for earlier work")
	}
	testing.expect(t, wait(&d, submit(&r), WAIT_NS), "wait timed out")
	testing.expect_value(t, d.validation_errors, 0)
}
