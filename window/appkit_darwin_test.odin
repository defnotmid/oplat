#+build darwin
package window

import "core:testing"
import NS "core:sys/darwin/Foundation"

@(test)
test_appkit_resize_frame :: proc(t: ^testing.T) {
	start := NS.Rect{origin = {200, 150}, size = {800, 600}}
	min_sz := NS.Size{240, 180}
	max_sz := NS.Size{1200, 900}
	vis := NS.Rect{origin = {0, 40}, size = {1440, 860}} // top at 900
	top_limit := vis.origin.y + vis.size.height

	// All 8 resize edges and corners with unconstrained movement.
	r := compute_resized_frame(start, .Resize_Right, 50, -30, min_sz, max_sz, vis, true, top_limit, true)
	testing.expect_value(t, r, NS.Rect{origin = {200, 150}, size = {850, 600}})

	r = compute_resized_frame(start, .Resize_Left, 40, -25, min_sz, max_sz, vis, true, top_limit, true)
	testing.expect_value(t, r, NS.Rect{origin = {240, 150}, size = {760, 600}})

	r = compute_resized_frame(start, .Resize_Top, 10, 60, min_sz, max_sz, vis, true, top_limit, true)
	testing.expect_value(t, r, NS.Rect{origin = {200, 150}, size = {800, 660}})

	r = compute_resized_frame(start, .Resize_Bottom, 10, 50, min_sz, max_sz, vis, true, top_limit, true)
	testing.expect_value(t, r, NS.Rect{origin = {200, 200}, size = {800, 550}})

	r = compute_resized_frame(start, .Resize_Top_Left, -30, 40, min_sz, max_sz, vis, true, top_limit, true)
	testing.expect_value(t, r, NS.Rect{origin = {170, 150}, size = {830, 640}})

	r = compute_resized_frame(start, .Resize_Top_Right, 35, 45, min_sz, max_sz, vis, true, top_limit, true)
	testing.expect_value(t, r, NS.Rect{origin = {200, 150}, size = {835, 645}})

	r = compute_resized_frame(start, .Resize_Bottom_Left, -20, -30, min_sz, max_sz, vis, true, top_limit, true)
	testing.expect_value(t, r, NS.Rect{origin = {180, 120}, size = {820, 630}})

	r = compute_resized_frame(start, .Resize_Bottom_Right, 25, -40, min_sz, max_sz, vis, true, top_limit, true)
	testing.expect_value(t, r, NS.Rect{origin = {200, 110}, size = {825, 640}})

	// Left and bottom drags pin right (1000) and top (750) edges when clamped to min_size.
	r = compute_resized_frame(start, .Resize_Bottom_Left, 900, 900, min_sz, max_sz, vis, true, top_limit, true)
	testing.expect_value(t, r, NS.Rect{origin = {760, 570}, size = {240, 180}})

	// Max size clamping preserves pinned right/top edges as well.
	r = compute_resized_frame(start, .Resize_Bottom_Left, -600, -600, min_sz, max_sz, vis, true, top_limit, true)
	testing.expect_value(t, r, NS.Rect{origin = {0, 40}, size = {1000, 710}}) // clamped by vis.origin = {0, 40}

	// Top edge stops cleanly at visibleFrame top (menu bar) without shifting origin.y.
	r = compute_resized_frame(start, .Resize_Top, 0, 500, min_sz, max_sz, vis, true, top_limit, true)
	testing.expect_value(t, r, NS.Rect{origin = {200, 150}, size = {800, 750}})
	testing.expect_value(t, r.origin.y + r.size.height, top_limit)

	// Right edge stops at max_size even when visibleFrame allows more.
	r = compute_resized_frame(start, .Resize_Right, 800, 0, min_sz, max_sz, vis, true, top_limit, true)
	testing.expect_value(t, r, NS.Rect{origin = {200, 150}, size = {1200, 600}})

	// Unbounded max_size (0) does not clamp.
	r = compute_resized_frame(start, .Resize_Right, 400, 0, min_sz, NS.Size{}, vis, true, top_limit, true)
	testing.expect_value(t, r, NS.Rect{origin = {200, 150}, size = {1200, 600}})

	// A window starting partially above top_limit can shrink cleanly without jumping down.
	above := NS.Rect{origin = {200, 150}, size = {800, 780}} // top 930 > 900
	r = compute_resized_frame(above, .Resize_Top, 0, -50, min_sz, max_sz, vis, true, top_limit, true)
	testing.expect_value(t, r, NS.Rect{origin = {200, 150}, size = {800, 730}})
}
