package window

import "core:testing"
import "core:time"
import "core:unicode/utf8"

@(test)
test_handle_packing_and_validation :: proc(t: ^testing.T) {
	testing.expect(t, resolve_slot(0) == nil, "zero window handle must be invalid")

	h := pack_handle(2, 5)
	idx, gen := unpack_handle(h)
	testing.expect_value(t, idx, u16(2))
	testing.expect_value(t, gen, u16(5))

	saved := g_windows[2]
	defer g_windows[2] = saved

	g_windows[2] = Window_Slot{
		active       = true,
		gen          = 5,
		width        = 800,
		height       = 600,
		pixel_width  = 1600,
		pixel_height = 1200,
		scale        = 2.0,
		refresh_hz   = 120.0,
	}
	testing.expect(t, resolve_slot(h) == &g_windows[2], "matching generation must resolve")
	testing.expect(t, resolve_slot(pack_handle(2, 6)) == nil, "stale generation must fail")

	w, h_sz := size(h)
	testing.expect_value(t, w, i32(800))
	testing.expect_value(t, h_sz, i32(600))
	pw, ph := pixel_size(h)
	testing.expect_value(t, pw, i32(1600))
	testing.expect_value(t, ph, i32(1200))
	testing.expect_value(t, scale(h), f32(2.0))
	testing.expect_value(t, refresh_hz(h), f32(120.0))

	g_windows[2].active = false
	testing.expect(t, resolve_slot(h) == nil, "inactive slot must fail")
}

@(test)
test_event_ring_coalesce_and_priority :: proc(t: ^testing.T) {
	ring: Event_Ring

	// Consecutive Mouse_Move events coalesce.
	ring_push(&ring, Event{kind = .Mouse_Move, window = 1, x = 10, y = 20})
	ring_push(&ring, Event{kind = .Mouse_Move, window = 1, x = 30, y = 40})
	testing.expect_value(t, ring.count, 1)

	// Consecutive Scroll events accumulate.
	ring_push(&ring, Event{kind = .Scroll, window = 1, dx = 1, dy = -1})
	ring_push(&ring, Event{kind = .Scroll, window = 1, dx = 0.5, dy = -2})
	testing.expect_value(t, ring.count, 2)

	// Consecutive Frame events coalesce.
	ring_push(&ring, Event{kind = .Frame, window = 1})
	ring_push(&ring, Event{kind = .Frame, window = 1})
	testing.expect_value(t, ring.count, 3)

	out: [4]Event
	got := ring_drain(&ring, out[:])
	testing.expect_value(t, len(got), 3)
	testing.expect_value(t, got[0].x, f32(30))
	testing.expect_value(t, got[1].dx, f32(1.5))
	testing.expect_value(t, got[1].dy, f32(-3))
	testing.expect_value(t, got[2].kind, Event_Kind.Frame)

	// Critical events (Key_Down/Text/Key_Up/Close) must not be evicted by droppable floods.
	ring = {}
	ring_push(&ring, Event{kind = .Key_Down, window = 1, key = .A})
	ring_push(&ring, Event{kind = .Text, window = 1, text_len = 1})
	for i := 0; i < EVENT_RING_CAP + 20; i += 1 {
		ring_push(&ring, Event{kind = .Mouse_Move, window = 1, x = f32(i)})
		ring_push(&ring, Event{kind = .Frame, window = 1})
	}
	ring_push(&ring, Event{kind = .Key_Up, window = 1, key = .A})

	all: [EVENT_RING_CAP]Event
	drained := ring_drain(&ring, all[:])
	has_down, has_text, has_up := false, false, false
	for ev in drained {
		if ev.kind == .Key_Down && ev.key == .A do has_down = true
		if ev.kind == .Text && ev.text_len == 1 do has_text = true
		if ev.kind == .Key_Up && ev.key == .A do has_up = true
	}
	testing.expect(t, has_down, "Key_Down must survive droppable flood")
	testing.expect(t, has_text, "Text must survive droppable flood and never drop on overflow")
	testing.expect(t, has_up, "Key_Up must evict a droppable event instead of being dropped")
}

@(test)
test_utf16_surrogate_decode :: proc(t: ^testing.T) {
	pending: u16
	r, ok := decode_utf16_unit(&pending, 'A')
	testing.expect(t, ok && r == 'A' && pending == 0)

	// U+1F600 (GRINNING FACE) = 0xD83D 0xDE00
	r, ok = decode_utf16_unit(&pending, 0xD83D)
	testing.expect(t, !ok && pending == 0xD83D)
	r, ok = decode_utf16_unit(&pending, 0xDE00)
	testing.expect(t, ok && r == rune(0x1F600) && pending == 0)

	// Lone trailing surrogate is ignored and clears pending.
	r, ok = decode_utf16_unit(&pending, 0xDE00)
	testing.expect(t, !ok && pending == 0)
}

@(test)
test_push_text_events_utf8_chunking :: proc(t: ^testing.T) {
	saved := g_events
	g_events = {}
	defer g_events = saved

	// Non-composed short string emits a single event with composed = false.
	push_text_events(Window(1), "hi", {.Shift}, false)
	out: [8]Event
	got := ring_drain(&g_events, out[:])
	testing.expect_value(t, len(got), 1)
	testing.expect_value(t, event_text(&got[0]), "hi")
	testing.expect(t, !got[0].composed)
	testing.expect(t, .Shift in got[0].mods)

	// 4-byte emoji straddling the 32-byte boundary (30 'a' + 4-byte emoji + 'z').
	emoji_str := "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa😀z"
	push_text_events(Window(1), emoji_str, {}, true)
	got = ring_drain(&g_events, out[:])
	testing.expect_value(t, len(got), 2)
	testing.expect(t, got[0].composed && got[1].composed)
	testing.expect(t, utf8.valid_string(event_text(&got[0])))
	testing.expect(t, utf8.valid_string(event_text(&got[1])))
	testing.expect_value(t, event_text(&got[0]), "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
	testing.expect_value(t, event_text(&got[1]), "😀z")

	// Long CJK composed commit (>32 bytes, 3 bytes per rune -> 10 runes = 30 bytes per chunk).
	cjk := "日本語入力テストの長い変換文字列です"
	push_text_events(Window(1), cjk, {}, true)
	got = ring_drain(&g_events, out[:])
	testing.expect(t, len(got) >= 2)
	buf: [dynamic]u8
	defer delete(buf)
	for &ev in got {
		testing.expect(t, ev.composed)
		chunk := event_text(&ev)
		testing.expect(t, utf8.valid_string(chunk))
		append(&buf, ..transmute([]u8)chunk)
	}
	testing.expect_value(t, string(buf[:]), cjk)
}

@(test)
test_rgba_to_xrgb8888_inplace :: proc(t: ^testing.T) {
	px := [8]u8{
		0x11, 0x22, 0x33, 0x44,
		0xAA, 0xBB, 0xCC, 0x00,
	}
	rgba_to_xrgb8888_inplace(px[:])
	testing.expect_value(t, px[0], u8(0x33))
	testing.expect_value(t, px[1], u8(0x22))
	testing.expect_value(t, px[2], u8(0x11))
	testing.expect_value(t, px[3], u8(0xFF))
	testing.expect_value(t, px[4], u8(0xCC))
	testing.expect_value(t, px[5], u8(0xBB))
	testing.expect_value(t, px[6], u8(0xAA))
	testing.expect_value(t, px[7], u8(0xFF))
}

@(test)
test_chrome_eval_hit_test :: proc(t: ^testing.T) {
	saved := g_windows[1]
	defer g_windows[1] = saved

	h := pack_handle(1, 7)
	g_windows[1] = Window_Slot{
		active = true,
		gen    = 7,
		width  = 800,
		height = 600,
		flags  = {.Resizable},
	}

	// Non-borderless windows always report .Normal.
	apply_chrome(&g_windows[1], {titlebar_height = 32, resize_border = 6})
	testing.expect_value(t, eval_hit_test(&g_windows[1], 100, 10), Hit_Test.Normal)
	testing.expect_value(t, eval_hit_test(&g_windows[1], 2, 2), Hit_Test.Normal)

	// resize_border == 0 disables custom resize edges even when .Resizable.
	g_windows[1].flags = {.Borderless, .Resizable}
	apply_chrome(&g_windows[1], {titlebar_height = 32, resize_border = 0})
	testing.expect_value(t, eval_hit_test(&g_windows[1], 2, 300), Hit_Test.Normal)
	testing.expect_value(t, eval_hit_test(&g_windows[1], 2, 10), Hit_Test.Draggable)

	// With titlebar_height, resize_border, and client_rects configured.
	// Cutout wins over the top-right resize corner it overlaps.
	cutouts := [1]Rect{{x = 720, y = 0, w = 80, h = 32}}
	set_chrome(h, {
		titlebar_height = 32,
		resize_border   = 6,
		client_rects    = cutouts[:],
	})
	testing.expect_value(t, eval_hit_test(&g_windows[1], 2, 2), Hit_Test.Resize_Top_Left)
	testing.expect_value(t, eval_hit_test(&g_windows[1], 798, 2), Hit_Test.Normal)
	testing.expect_value(t, eval_hit_test(&g_windows[1], 2, 598), Hit_Test.Resize_Bottom_Left)
	testing.expect_value(t, eval_hit_test(&g_windows[1], 798, 598), Hit_Test.Resize_Bottom_Right)
	testing.expect_value(t, eval_hit_test(&g_windows[1], 400, 2), Hit_Test.Resize_Top)
	testing.expect_value(t, eval_hit_test(&g_windows[1], 400, 598), Hit_Test.Resize_Bottom)
	testing.expect_value(t, eval_hit_test(&g_windows[1], 2, 300), Hit_Test.Resize_Left)
	testing.expect_value(t, eval_hit_test(&g_windows[1], 798, 300), Hit_Test.Resize_Right)
	testing.expect_value(t, eval_hit_test(&g_windows[1], 100, 16), Hit_Test.Draggable)
	testing.expect_value(t, eval_hit_test(&g_windows[1], 750, 16), Hit_Test.Normal)
	testing.expect_value(t, eval_hit_test(&g_windows[1], 100, 100), Hit_Test.Normal)

	// Without a cutout covering the top-right corner, it reports Resize_Top_Right.
	set_chrome(h, {titlebar_height = 32, resize_border = 6})
	testing.expect_value(t, eval_hit_test(&g_windows[1], 798, 2), Hit_Test.Resize_Top_Right)
	set_chrome(h, {
		titlebar_height = 32,
		resize_border   = 6,
		client_rects    = cutouts[:],
	})

	// Maximized suppresses resize edges while keeping titlebar drag and cutouts.
	g_windows[1].maximized = true
	testing.expect_value(t, eval_hit_test(&g_windows[1], 2, 10), Hit_Test.Draggable)
	testing.expect_value(t, eval_hit_test(&g_windows[1], 750, 2), Hit_Test.Normal)
	testing.expect_value(t, eval_hit_test(&g_windows[1], 2, 300), Hit_Test.Normal)

	// Fullscreen disables custom chrome hit-testing.
	g_windows[1].maximized = false
	g_windows[1].fullscreen = true
	testing.expect_value(t, eval_hit_test(&g_windows[1], 100, 16), Hit_Test.Normal)
	testing.expect_value(t, eval_hit_test(&g_windows[1], 2, 2), Hit_Test.Normal)

	// Zero handle set_chrome is a safe no-op.
	set_chrome(0, {titlebar_height = 24})
}

@(test)
test_hit_test_pure :: proc(t: ^testing.T) {
	cutouts := [2]Rect{
		{x = 720, y = 0, w = 80, h = 32},   // overlaps top-right corner and titlebar
		{x = 100, y = 590, w = 60, h = 10}, // overlaps bottom resize edge
	}
	chrome := Chrome{
		titlebar_height = 32,
		resize_border   = 6,
		client_rects    = cutouts[:],
	}

	// All 10 Hit_Test values in order.
	testing.expect_value(t, hit_test(chrome, 800, 600, 400, 300), Hit_Test.Normal)
	testing.expect_value(t, hit_test(chrome, 800, 600, 400, 16), Hit_Test.Draggable)
	testing.expect_value(t, hit_test(chrome, 800, 600, 2, 2), Hit_Test.Resize_Top_Left)
	testing.expect_value(t, hit_test(chrome, 800, 600, 400, 2), Hit_Test.Resize_Top)
	testing.expect_value(t, hit_test(Chrome{titlebar_height = 32, resize_border = 6}, 800, 600, 798, 2), Hit_Test.Resize_Top_Right)
	testing.expect_value(t, hit_test(chrome, 800, 600, 798, 300), Hit_Test.Resize_Right)
	testing.expect_value(t, hit_test(chrome, 800, 600, 798, 598), Hit_Test.Resize_Bottom_Right)
	testing.expect_value(t, hit_test(chrome, 800, 600, 400, 598), Hit_Test.Resize_Bottom)
	testing.expect_value(t, hit_test(chrome, 800, 600, 2, 598), Hit_Test.Resize_Bottom_Left)
	testing.expect_value(t, hit_test(chrome, 800, 600, 2, 300), Hit_Test.Resize_Left)

	// client_rects beats resize edges, corners, and titlebar.
	testing.expect_value(t, hit_test(chrome, 800, 600, 798, 2), Hit_Test.Normal)
	testing.expect_value(t, hit_test(chrome, 800, 600, 740, 16), Hit_Test.Normal)
	testing.expect_value(t, hit_test(chrome, 800, 600, 120, 598), Hit_Test.Normal)

	// Resize edges beat titlebar when not covered by client_rects.
	testing.expect_value(t, hit_test(chrome, 800, 600, 2, 20), Hit_Test.Resize_Left)

	// resizable = false disables resize edges while keeping titlebar.
	testing.expect_value(t, hit_test(chrome, 800, 600, 2, 2, resizable = false), Hit_Test.Draggable)
	testing.expect_value(t, hit_test(chrome, 800, 600, 2, 300, resizable = false), Hit_Test.Normal)

	// maximized = true disables resize edges while keeping titlebar and client_rects.
	testing.expect_value(t, hit_test(chrome, 800, 600, 2, 2, resizable = true, maximized = true), Hit_Test.Draggable)
	testing.expect_value(t, hit_test(chrome, 800, 600, 798, 2, resizable = true, maximized = true), Hit_Test.Normal)

	// Zero resize_border, zero titlebar_height, empty chrome, and invalid dimensions.
	testing.expect_value(t, hit_test({titlebar_height = 32, resize_border = 0}, 800, 600, 2, 300), Hit_Test.Normal)
	testing.expect_value(t, hit_test({titlebar_height = 0, resize_border = 6}, 800, 600, 400, 16), Hit_Test.Normal)
	testing.expect_value(t, hit_test({}, 800, 600, 400, 16), Hit_Test.Normal)
	testing.expect_value(t, hit_test(chrome, 0, 600, 2, 2), Hit_Test.Normal)

	// macOS traffic-light strip yields to resize edges/corners, then acts as a
	// non-draggable client area before falling back to titlebar drag.
	testing.expect_value(t, hit_test(chrome, 800, 600, 2, 2, traffic_lights_inset = 76), Hit_Test.Resize_Top_Left)
	testing.expect_value(t, hit_test(chrome, 800, 600, 40, 2, traffic_lights_inset = 76), Hit_Test.Resize_Top)
	testing.expect_value(t, hit_test(chrome, 800, 600, 2, 20, traffic_lights_inset = 76), Hit_Test.Resize_Left)
	testing.expect_value(t, hit_test(chrome, 800, 600, 40, 16, traffic_lights_inset = 76), Hit_Test.Normal)
	testing.expect_value(t, hit_test(chrome, 800, 600, 2, 2, resizable = true, maximized = true, traffic_lights_inset = 76), Hit_Test.Normal)
	testing.expect_value(t, hit_test({titlebar_height = 32, resize_border = 0}, 800, 600, 2, 2, traffic_lights_inset = 76), Hit_Test.Normal)
	testing.expect_value(t, hit_test(chrome, 800, 600, 80, 16, traffic_lights_inset = 76), Hit_Test.Draggable)
}

@(test)
test_drop_store_and_uri_list :: proc(t: ^testing.T) {
	// Test geometric growth on local Drop_Store (forces multiple reallocations).
	store: Drop_Store
	defer drop_store_free(&store)

	s1 := drop_store_begin(&store)
	drop_store_append(&store, "/first/alpha.txt")
	drop_store_append(&store, "/second/beta.png")
	c1 := u16(len(store.spans) - int(s1))

	// First materialization before growth.
	first_paths := drop_store_slice(&store, s1, c1)
	testing.expect_value(t, len(first_paths), 2)
	testing.expect_value(t, first_paths[0], "/first/alpha.txt")

	// Append many paths to trigger geometric buffer & span reallocations.
	s2 := drop_store_begin(&store)
	for i := 0; i < 64; i += 1 {
		drop_store_append(&store, "/a/very/long/directory/tree/for/testing/geometric/reallocation/file.dat")
	}
	c2 := u16(len(store.spans) - int(s2))

	// Both early and later spans must materialize cleanly against the grown buffer.
	early := drop_store_slice(&store, s1, c1)
	testing.expect_value(t, len(early), 2)
	testing.expect_value(t, early[0], "/first/alpha.txt")
	testing.expect_value(t, early[1], "/second/beta.png")

	late := drop_store_slice(&store, s2, c2)
	testing.expect_value(t, len(late), 64)
	testing.expect_value(t, late[63], "/a/very/long/directory/tree/for/testing/geometric/reallocation/file.dat")

	// URI parser unit cases (RFC 2483 & RFC 8089).
	scratch: [dynamic]u8
	defer delete(scratch)
	testing.expect(t, parse_file_uri("file:///tmp/hello%20world.txt\r", &scratch))
	testing.expect_value(t, string(scratch[:]), "/tmp/hello world.txt")
	testing.expect(t, parse_file_uri("file://localhost/var/log/a%2Cb.log", &scratch))
	testing.expect_value(t, string(scratch[:]), "/var/log/a,b.log")
	testing.expect(t, !parse_file_uri("# comment line", &scratch))
	testing.expect(t, !parse_file_uri("https://example.com/a.txt", &scratch))
	testing.expect(t, !parse_file_uri("file://remotehost/share/a.txt", &scratch))
	testing.expect(t, !parse_file_uri("file:///bad%00path", &scratch))
	testing.expect(t, !parse_file_uri("   \r", &scratch))

	// End-to-end push_drop_uri_list -> Event_Ring -> event_drop_paths -> queued_drops accounting.
	saved_events := g_events
	saved_drops := g_drops
	g_events = {}
	g_drops = {}
	defer {
		drop_store_free(&g_drops)
		g_events = saved_events
		g_drops = saved_drops
	}

	payload := "# text/uri-list\r\nfile:///tmp/one%20two.png\r\nhttps://skip.me\r\nfile://localhost/tmp/three.jpg\r\n"
	push_drop_uri_list(Window(1), 12.5, 34.5, transmute([]u8)payload, {.Ctrl})

	// Flood droppable events around it; .Drop must not be dropped/evicted.
	for i := 0; i < EVENT_RING_CAP + 10; i += 1 {
		push_event(Event{kind = .Mouse_Move, window = Window(1), x = f32(i)})
		push_event(Event{kind = .Frame, window = Window(1)})
	}
	testing.expect_value(t, g_events.queued_drops, 1)

	out: [EVENT_RING_CAP]Event
	got := ring_drain(&g_events, out[:])
	testing.expect_value(t, g_events.queued_drops, 0)

	drop_found := false
	for &ev in got {
		if ev.kind == .Drop {
			drop_found = true
			testing.expect_value(t, ev.x, f32(12.5))
			testing.expect_value(t, ev.y, f32(34.5))
			testing.expect(t, .Ctrl in ev.mods)
			paths := event_drop_paths(&ev)
			testing.expect_value(t, len(paths), 2)
			testing.expect_value(t, paths[0], "/tmp/one two.png")
			testing.expect_value(t, paths[1], "/tmp/three.jpg")
		}
	}
	testing.expect(t, drop_found, ".Drop event must survive droppable flood")
}

@(test)
test_key_and_cursor_mappings :: proc(t: ^testing.T) {
	testing.expect_value(t, hit_test_to_cursor(.Resize_Top), Cursor.Resize_NS)
	testing.expect_value(t, hit_test_to_cursor(.Resize_Left), Cursor.Resize_EW)

	when ODIN_OS == .Linux {
		testing.expect_value(t, evdev_to_key(1), Key.Escape)
		testing.expect_value(t, evdev_to_key(30), Key.A)
		testing.expect_value(t, evdev_to_key(57), Key.Space)
		testing.expect_value(t, evdev_to_key(127), Key.Menu)
		testing.expect_value(t, evdev_to_key(139), Key.Menu)
		testing.expect_value(t, evdev_to_key(71), Key.Numpad_7)
		testing.expect_value(t, evdev_to_key(96), Key.Numpad_Enter)
		testing.expect_value(t, evdev_to_key(99), Key.Print_Screen)
		testing.expect_value(t, evdev_to_key(105), Key.Left)
		testing.expect_value(t, evdev_to_key(125), Key.Left_Super)
		testing.expect_value(t, evdev_to_key(139), Key.Menu)
		testing.expect_value(t, evdev_to_key(9999), Key.Unknown)

		testing.expect_value(t, hit_test_to_xdg_edge(.Normal), u32(0))
		testing.expect_value(t, hit_test_to_xdg_edge(.Resize_Top_Left), u32(5))
		testing.expect_value(t, hit_test_to_xdg_edge(.Resize_Bottom_Right), u32(10))

		testing.expect_value(t, cursor_to_wp_shape(.Default), u32(1))
		testing.expect_value(t, cursor_to_wp_shape(.Pointer), u32(4))
	}

	when ODIN_OS == .Windows {
		testing.expect_value(t, win32_scancode_to_key(0x01, false), Key.Escape)
		testing.expect_value(t, win32_scancode_to_key(0x1E, false), Key.A)
		testing.expect_value(t, win32_scancode_to_key(0x36, false), Key.Right_Shift)
		testing.expect_value(t, win32_scancode_to_key(0x1C, false), Key.Enter)
		testing.expect_value(t, win32_scancode_to_key(0x1C, true), Key.Numpad_Enter)
		testing.expect_value(t, win32_scancode_to_key(0x4B, false), Key.Numpad_4)
		testing.expect_value(t, win32_scancode_to_key(0x4B, true), Key.Left)
		testing.expect_value(t, win32_scancode_to_key(0x5B, true), Key.Left_Super)
		testing.expect_value(t, win32_scancode_to_key(0x5D, true), Key.Menu)
	}

	when ODIN_OS == .Darwin {
		testing.expect_value(t, macos_keycode_to_key(0x35), Key.Escape)
		testing.expect_value(t, macos_keycode_to_key(0x00), Key.A)
		testing.expect_value(t, macos_keycode_to_key(0x31), Key.Space)
		testing.expect_value(t, macos_keycode_to_key(0x24), Key.Enter)
		testing.expect_value(t, macos_keycode_to_key(0x4C), Key.Numpad_Enter)
		testing.expect_value(t, macos_keycode_to_key(0x7B), Key.Left)
		testing.expect_value(t, macos_keycode_to_key(0x37), Key.Left_Super)
		testing.expect_value(t, macos_keycode_to_key(0x7A), Key.F1)
		testing.expect_value(t, macos_keycode_to_key(0xFFFF), Key.Unknown)
	}
}

@(test)
test_invalid_window_operations :: proc(t: ^testing.T) {
	_, err := open({width = -1, height = 100})
	testing.expect_value(t, err, Error.Invalid_Param)

	frame, ferr := begin_frame(0)
	testing.expect_value(t, ferr, Error.Invalid_Window)
	testing.expect_value(t, end_frame(0, frame), Error.Invalid_Window)

	w, h := size(0)
	testing.expect_value(t, w, i32(0))
	testing.expect_value(t, h, i32(0))
	testing.expect_value(t, scale(0), f32(1.0))
	testing.expect_value(t, refresh_hz(0), f32(0.0))
	testing.expect(t, !is_maximized(0))
	testing.expect(t, !is_fullscreen(0))

	nh := native_handle(0)
	testing.expect(t, nh.display == nil && nh.surface == nil)

	request_frame(0)
	show(0)
	hide(0)
	set_title(0, "ignored")
	set_cursor(0, .Pointer)
	set_min_size(0, 100, 100)
	minimize(0)
	maximize(0)
	unmaximize(0)
	set_fullscreen(0, true)
	close(0)
	hk_buf: [4]Key
	testing.expect_value(t, len(held_keys(0, hk_buf[:])), 0)
	testing.expect_value(t, traffic_lights_inset(0), f32(0.0))
}

@(test)
test_held_keys :: proc(t: ^testing.T) {
	saved := g_windows[3]
	defer g_windows[3] = saved

	h := pack_handle(3, 9)
	g_windows[3] = Window_Slot{active = true, gen = 9}

	buf: [8]Key
	testing.expect_value(t, len(held_keys(h, nil)), 0)
	testing.expect_value(t, len(held_keys(h, buf[:])), 0)

	// .Unknown must be ignored.
	slot_key_down(&g_windows[3], .Unknown)
	testing.expect_value(t, len(held_keys(h, buf[:])), 0)

	slot_key_down(&g_windows[3], .Left_Shift)
	slot_key_down(&g_windows[3], .A)
	slot_key_down(&g_windows[3], .Space)
	got := held_keys(h, buf[:])
	testing.expect_value(t, len(got), 3)
	testing.expect_value(t, mods_from_held_keys(g_windows[3].held_keys), Modifiers{.Shift})

	// Truncation when out is smaller than held key set.
	small: [2]Key
	testing.expect_value(t, len(held_keys(h, small[:])), 2)

	// Key release removes only the released key.
	slot_key_up(&g_windows[3], .A)
	got2 := held_keys(h, buf[:])
	testing.expect_value(t, len(got2), 2)
	has_shift, has_space, has_a := false, false, false
	for k in got2 {
		if k == .Left_Shift do has_shift = true
		if k == .Space do has_space = true
		if k == .A do has_a = true
	}
	testing.expect(t, has_shift && has_space && !has_a)

	// Clear on focus loss empties held keys without emitting events.
	slot_clear_held_keys(&g_windows[3])
	testing.expect_value(t, len(held_keys(h, buf[:])), 0)
}

@(test)
test_wayland_key_modifier_transition :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux {
		mods: Modifiers
		counts: [Modifier]u8

		// Pressing Left_Ctrl sets .Ctrl immediately; releasing clears it.
		wayland_apply_key_mod(&mods, &counts, .Ctrl, true, false, false)
		testing.expect_value(t, mods, Modifiers{.Ctrl})
		testing.expect_value(t, counts[.Ctrl], u8(1))

		// Key repeat must not double-count.
		wayland_apply_key_mod(&mods, &counts, .Ctrl, true, true, true)
		testing.expect_value(t, counts[.Ctrl], u8(1))

		// Pressing Right_Ctrl keeps count at 2; releasing Left_Ctrl leaves .Ctrl set.
		wayland_apply_key_mod(&mods, &counts, .Ctrl, true, false, false)
		testing.expect_value(t, counts[.Ctrl], u8(2))
		wayland_apply_key_mod(&mods, &counts, .Ctrl, false, false, true)
		testing.expect_value(t, mods, Modifiers{.Ctrl})
		testing.expect_value(t, counts[.Ctrl], u8(1))

		// Releasing the remaining Ctrl key clears .Ctrl.
		wayland_apply_key_mod(&mods, &counts, .Ctrl, false, false, true)
		testing.expect_value(t, mods, Modifiers{})
		testing.expect_value(t, counts[.Ctrl], u8(0))

		// Caps_Lock toggles on initial press only, unaffected by repeat/release.
		wayland_apply_key_mod(&mods, &counts, .Caps_Lock, true, false, false)
		testing.expect(t, .Caps_Lock in mods)
		wayland_apply_key_mod(&mods, &counts, .Caps_Lock, true, true, true)
		testing.expect(t, .Caps_Lock in mods)
		wayland_apply_key_mod(&mods, &counts, .Caps_Lock, false, false, true)
		testing.expect(t, .Caps_Lock in mods)
		wayland_apply_key_mod(&mods, &counts, .Caps_Lock, true, false, false)
		testing.expect(t, !(.Caps_Lock in mods))

		// XKB modifier keysym mapping (handles XKB layout remaps such as CapsLock -> Control_L).
		m, ok := wayland_keysym_to_modifier(XKB_KEY_Control_L)
		testing.expect(t, ok && m == .Ctrl)
		m, ok = wayland_keysym_to_modifier(XKB_KEY_Shift_R)
		testing.expect(t, ok && m == .Shift)
		m, ok = wayland_keysym_to_modifier(XKB_KEY_Alt_L)
		testing.expect(t, ok && m == .Alt)
		m, ok = wayland_keysym_to_modifier(XKB_KEY_Super_L)
		testing.expect(t, ok && m == .Super)
		m, ok = wayland_keysym_to_modifier(XKB_KEY_Caps_Lock)
		testing.expect(t, ok && m == .Caps_Lock)
		_, bad := wayland_keysym_to_modifier('a')
		testing.expect(t, !bad)
	}
}

@(test)
test_win32_hidden_smoke :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		w, err := open({
			title  = "oplat win32 test",
			width  = 320,
			height = 240,
			flags  = {.Hidden, .Resizable},
		})
		testing.expect_value(t, err, Error.None)
		if err != .None do return
		defer shutdown()

		nh := native_handle(w)
		testing.expect(t, nh.display != nil, "HINSTANCE must be non-nil")
		testing.expect(t, nh.surface != nil, "HWND must be non-nil")
		testing.expect(t, scale(w) >= 1.0, "scale must be positive")
		testing.expect(t, refresh_hz(w) > 0, "refresh_hz must be positive")
		testing.expect_value(t, traffic_lights_inset(w), f32(0.0))

		frame, ferr := begin_frame(w)
		testing.expect_value(t, ferr, Error.None)
		if ferr == .None {
			testing.expect(t, len(frame.pixels) == int(frame.width) * int(frame.height) * 4)
			slot := resolve_slot(w)
			testing.expect(t, slot != nil)
			if slot != nil {
				testing.expect(t, slot.backend.dib_rgba, "BI_BITFIELDS RGBA DIB should succeed on Windows")
			}
			testing.expect_value(t, end_frame(w, frame), Error.None)
		}

		evs: [16]Event
		_ = poll(evs[:])
		close(w)

		bw, berr := open({
			title  = "oplat win32 borderless test",
			width  = 320,
			height = 240,
			flags  = {.Hidden, .Borderless, .Resizable},
		})
		testing.expect_value(t, berr, Error.None)
		if berr == .None {
			bslot := resolve_slot(bw)
			testing.expect(t, bslot != nil)
			if bslot != nil {
				testing.expect(t, !win32_has_caption_style(bslot), "borderless window must not carry WS_CAPTION")
				win_w, win_h := win32_window_rect_size(bslot)
				pw, ph := pixel_size(bw)
				testing.expect_value(t, win_w, pw)
				testing.expect_value(t, win_h, ph)
			}
			bframe, bferr := begin_frame(bw)
			testing.expect_value(t, bferr, Error.None)
			if bferr == .None {
				testing.expect_value(t, end_frame(bw, bframe), Error.None)
			}
			close(bw)
		}
	}
}

@(test)
test_appkit_hidden_smoke :: proc(t: ^testing.T) {
	when ODIN_OS == .Darwin {
		w, err := open({
			title  = "oplat appkit test",
			width  = 320,
			height = 240,
			flags  = {.Hidden, .Resizable},
		})
		if err == .Unsupported || err == .Connect_Failed || err == .Create_Failed {
			return
		}
		testing.expect_value(t, err, Error.None)
		if err != .None do return
		defer shutdown()

		nh := native_handle(w)
		testing.expect(t, nh.display != nil, "NSWindow must be non-nil")
		testing.expect(t, nh.surface != nil, "content NSView must be non-nil")
		testing.expect(t, scale(w) >= 1.0, "scale must be positive")
		testing.expect(t, refresh_hz(w) > 0, "refresh_hz must be positive")
		testing.expect_value(t, traffic_lights_inset(w), f32(0.0))

		frame, ferr := begin_frame(w)
		testing.expect_value(t, ferr, Error.None)
		if ferr == .None {
			testing.expect(t, len(frame.pixels) == int(frame.width) * int(frame.height) * 4)
			testing.expect_value(t, end_frame(w, frame), Error.None)
		}

		evs: [16]Event
		_ = poll(evs[:])
		close(w)

		bw, berr := open({
			title  = "oplat appkit borderless test",
			width  = 320,
			height = 240,
			flags  = {.Hidden, .Borderless, .Resizable},
			chrome = {titlebar_height = 36, resize_border = 6},
		})
		testing.expect_value(t, berr, Error.None)
		if berr == .None {
			testing.expect(t, traffic_lights_inset(bw) > 0, "borderless macOS window must report positive traffic_lights_inset")
			bframe, bferr := begin_frame(bw)
			testing.expect_value(t, bferr, Error.None)
			if bferr == .None {
				testing.expect_value(t, end_frame(bw, bframe), Error.None)
			}

			// Verify public Fill uses the screen's visibleFrame instead of private _zoomFill:.
			bslot := resolve_slot(bw)
			if bslot != nil && bslot.backend.ns_window != nil {
				fill_window_to_screen(bslot.backend.ns_window, animate = false)
				scr := bslot.backend.ns_window->screen()
				if scr != nil {
					vf := scr->visibleFrame()
					fr := bslot.backend.ns_window->frame()
					testing.expect_value(t, fr.origin.x, vf.origin.x)
					testing.expect_value(t, fr.origin.y, vf.origin.y)
					testing.expect_value(t, fr.size.width, vf.size.width)
					testing.expect_value(t, fr.size.height, vf.size.height)
				}
			}
			close(bw)
		}
	}
}

@(test)
test_tray_handle_and_validation :: proc(t: ^testing.T) {
	testing.expect(t, resolve_tray_slot(0) == nil, "zero tray handle must be invalid")

	h := pack_tray_handle(1, 5)
	idx, gen := unpack_tray_handle(h)
	testing.expect_value(t, idx, u16(1))
	testing.expect_value(t, gen, u16(5))

	saved := g_trays[1]
	defer g_trays[1] = saved
	g_trays[1] = Tray_Slot{
		active = true,
		gen    = 5,
	}
	testing.expect(t, resolve_tray_slot(h) == &g_trays[1], "matching tray generation should resolve")
	testing.expect(t, resolve_tray_slot(pack_tray_handle(1, 6)) == nil, "mismatched tray generation must fail")
	g_trays[1].active = false
	testing.expect(t, resolve_tray_slot(h) == nil, "inactive tray slot must not resolve")

	px: [4 * 4 * 4]u8
	t0, err0 := tray_open({icon_rgba = px[:], icon_width = 0, icon_height = 4})
	testing.expect_value(t, t0, Tray(0))
	testing.expect_value(t, err0, Error.Invalid_Param)

	t1, err1 := tray_open({icon_rgba = px[:10], icon_width = 4, icon_height = 4})
	testing.expect_value(t, t1, Tray(0))
	testing.expect_value(t, err1, Error.Invalid_Param)

	zero_id := [1]Tray_Item{{id = 0, label = "Bad"}}
	t2, err2 := tray_open({icon_rgba = px[:], icon_width = 4, icon_height = 4, items = zero_id[:]})
	testing.expect_value(t, t2, Tray(0))
	testing.expect_value(t, err2, Error.Invalid_Param)

	dup_id := [2]Tray_Item{{id = 7, label = "A"}, {id = 7, label = "B"}}
	t3, err3 := tray_open({icon_rgba = px[:], icon_width = 4, icon_height = 4, items = dup_id[:]})
	testing.expect_value(t, t3, Tray(0))
	testing.expect_value(t, err3, Error.Invalid_Param)

	too_many: [MAX_TRAY_ITEMS + 1]Tray_Item
	for i := 0; i < len(too_many); i += 1 {
		too_many[i] = Tray_Item{id = u32(i + 1), label = "X"}
	}
	t4, err4 := tray_open({icon_rgba = px[:], icon_width = 4, icon_height = 4, items = too_many[:]})
	testing.expect_value(t, t4, Tray(0))
	testing.expect_value(t, err4, Error.Invalid_Param)

	tray_set_tooltip(0, "noop")
	tray_close(0)
}

@(test)
test_tray_event_non_droppable :: proc(t: ^testing.T) {
	ring: Event_Ring
	ring_push(&ring, Event{kind = .Mouse_Move, x = 1, y = 2})
	ring_push(&ring, Event{kind = .Tray, tray = Tray(0x00010002), tray_item = 42})
	for i := 0; i < EVENT_RING_CAP; i += 1 {
		ring_push(&ring, Event{kind = .Mouse_Move, x = f32(i + 10), y = 0})
		ring_push(&ring, Event{kind = .Frame, window = Window(i + 1)})
	}
	out: [EVENT_RING_CAP]Event
	ev := ring_drain(&ring, out[:])
	found := false
	for e in ev {
		if e.kind == .Tray && e.tray == Tray(0x00010002) && e.tray_item == 42 {
			found = true
			break
		}
	}
	testing.expect(t, found, "Tray event must never be evicted on overflow")
}

@(test)
test_tray_pixel_conversion :: proc(t: ^testing.T) {
	src := [8]u8{0x11, 0x22, 0x33, 0x44, 0xAA, 0xBB, 0xCC, 0xDD}
	bgra: [8]u8
	rgba_to_bgra_bytes(bgra[:], src[:], 2, 1)
	testing.expect_value(t, bgra, [8]u8{0x33, 0x22, 0x11, 0x44, 0xCC, 0xBB, 0xAA, 0xDD})

	argb: [8]u8
	rgba_to_argb32_be_bytes(argb[:], src[:], 2, 1)
	testing.expect_value(t, argb, [8]u8{0x44, 0x11, 0x22, 0x33, 0xDD, 0xAA, 0xBB, 0xCC})
}

@(test)
test_layout_char_to_key :: proc(t: ^testing.T) {
	testing.expect_value(t, layout_char_to_key('a', .Q), Key.A)
	testing.expect_value(t, layout_char_to_key('Z', .W), Key.Z)
	testing.expect_value(t, layout_char_to_key('0', .Num_0), Key.Num_0)
	testing.expect_value(t, layout_char_to_key('-', .Num_6), Key.Minus)
	testing.expect_value(t, layout_char_to_key('=', .Equal), Key.Equal)
	testing.expect_value(t, layout_char_to_key('/', .Slash), Key.Slash)
	// Non-Key symbols (AZERTY top-row '&', accented chars, Cyrillic) fall back to physical key.
	testing.expect_value(t, layout_char_to_key('&', .Num_1), Key.Num_1)
	testing.expect_value(t, layout_char_to_key('й', .Q), Key.Q)
	testing.expect_value(t, layout_char_to_key('5', .Numpad_5), Key.Numpad_5)
}

@(test)
test_wayland_layout_key_maps :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux {
		if !ensure_wayland_libs() || g_xkb.keymap_new_from_names == nil || g_xkb.state_key_get_layout == nil || g_xkb.keymap_key_get_syms_by_level == nil {
			return
		}
		ctx := g_xkb.context_new(XKB_CONTEXT_NO_FLAGS)
		if ctx == nil {
			return
		}
		defer g_xkb.context_unref(ctx)

		// Load a two-layout keymap (AZERTY "fr" at group 0, Cyrillic "ru" at group 1)
		// to test AZERTY remapping, punctuation, non-Latin fallback, Shift/Ctrl invariance,
		// and live layout switching.
		names := Xkb_Rule_Names{
			layout = "fr,ru",
		}
		km := g_xkb.keymap_new_from_names(ctx, &names, XKB_KEYMAP_COMPILE_NO_FLAGS)
		if km == nil {
			return
		}
		defer g_xkb.keymap_unref(km)

		st := g_xkb.state_new(km)
		testing.expect(t, st != nil, "xkb_state_new must succeed")
		if st == nil do return
		defer g_xkb.state_unref(st)

		// Group 0: AZERTY ("fr") unshifted
		testing.expect_value(t, wayland_layout_key_from_xkb(km, st, 17, .W), Key.Z)
		testing.expect_value(t, wayland_layout_key_from_xkb(km, st, 44, .Z), Key.W)
		testing.expect_value(t, wayland_layout_key_from_xkb(km, st, 16, .Q), Key.A)
		testing.expect_value(t, wayland_layout_key_from_xkb(km, st, 30, .A), Key.Q)
		testing.expect_value(t, wayland_layout_key_from_xkb(km, st, 39, .Semicolon), Key.M)
		testing.expect_value(t, wayland_layout_key_from_xkb(km, st, 50, .M), Key.Comma)
		testing.expect_value(t, wayland_layout_key_from_xkb(km, st, 7, .Num_6), Key.Minus)
		testing.expect_value(t, wayland_layout_key_from_xkb(km, st, 13, .Equal), Key.Equal)
		// AZERTY top-row digit key 1 puts '&' unshifted -> falls back to physical .Num_1.
		testing.expect_value(t, wayland_layout_key_from_xkb(km, st, 2, .Num_1), Key.Num_1)

		// Depressing Shift + Ctrl does not alter the base-level lookup.
		_ = g_xkb.state_update_mask(st, 0x5, 0, 0, 0, 0, 0)
		testing.expect_value(t, wayland_layout_key_from_xkb(km, st, 17, .W), Key.Z)
		testing.expect_value(t, wayland_layout_key_from_xkb(km, st, 2, .Num_1), Key.Num_1)

		// Switch live to Group 1: Cyrillic ("ru") falls back to physical keys.
		_ = g_xkb.state_update_mask(st, 0, 0, 0, 0, 0, 1)
		testing.expect_value(t, wayland_layout_key_from_xkb(km, st, 16, .Q), Key.Q)
		testing.expect_value(t, wayland_layout_key_from_xkb(km, st, 17, .W), Key.W)
		testing.expect_value(t, wayland_layout_key_from_xkb(km, st, 44, .Z), Key.Z)
	}
}

@(test)
test_macos_layout_key :: proc(t: ^testing.T) {
	when ODIN_OS == .Darwin {
		testing.expect_value(t, macos_layout_key(0, .A), Key.A) // kVK_ANSI_A
		testing.expect_value(t, macos_layout_key(6, .Z), Key.Z) // kVK_ANSI_Z
		testing.expect_value(t, macos_layout_key(87, .Numpad_5), Key.Numpad_5)
	}
}

@(test)
test_wait_zero_and_no_source :: proc(t: ^testing.T) {
	testing.expect(t, !has_event_source(), "no window or tray should be active initially")

	evs: [16]Event
	_ = poll(evs[:])

	t0 := time.tick_now()
	got0 := wait(evs[:], 0)
	testing.expect_value(t, len(got0), 0)
	testing.expect(t, time.tick_since(t0) < 25 * time.Millisecond, "wait(0) must return at once")

	tn := time.tick_now()
	gotn := wait(evs[:], -1)
	testing.expect_value(t, len(gotn), 0)
	testing.expect(t, time.tick_since(tn) < 25 * time.Millisecond, "wait(-1) with no event source must return at once")

	tp := time.tick_now()
	gotp := wait(evs[:], 50)
	testing.expect_value(t, len(gotp), 0)
	testing.expect(t, time.tick_since(tp) < 25 * time.Millisecond, "wait(50) with no event source must return at once")

	saved_win := g_windows[1]
	defer g_windows[1] = saved_win
	g_windows[1].active = true
	testing.expect(t, has_event_source(), "active window must count as event source")
	testing.expect_value(t, len(wait(evs[:], 0)), 0)
	g_windows[1] = saved_win

	saved_tray := g_trays[1]
	defer g_trays[1] = saved_tray
	g_trays[1].active = true
	testing.expect(t, has_event_source(), "active tray must count as event source")
	testing.expect_value(t, len(wait(evs[:], 0)), 0)
}

@(private = "file")
test_wait_step_calls: int
@(private = "file")
test_wait_push_on_call: int
@(private = "file")
test_wait_step_ok: bool

@(private = "file")
test_wait_step_stub :: proc(rem: Maybe(time.Duration)) -> bool {
	test_wait_step_calls += 1
	if !test_wait_step_ok {
		return false
	}
	if test_wait_push_on_call > 0 && test_wait_step_calls == test_wait_push_on_call {
		push_event(Event{kind = .Frame})
		return true
	}
	time.sleep(min(10 * time.Millisecond, max(rem.? or_else 10 * time.Millisecond, time.Millisecond)))
	return true
}

@(test)
test_wait_deadline_loop :: proc(t: ^testing.T) {
	saved_win := g_windows[1]
	defer g_windows[1] = saved_win
	saved_events := g_events
	defer g_events = saved_events

	g_events = {}
	g_windows[1].active = true
	evs: [16]Event

	// Case 1: empty wakeups continue looping until the deadline expires.
	test_wait_step_calls = 0
	test_wait_push_on_call = 0
	test_wait_step_ok = true
	t0 := time.tick_now()
	got := wait_with(evs[:], 50 * time.Millisecond, test_wait_step_stub)
	dt := time.tick_since(t0)
	testing.expect_value(t, len(got), 0)
	testing.expect(t, test_wait_step_calls >= 3, "wait must keep looping across empty wakeups")
	testing.expect(t, dt >= 40 * time.Millisecond, "wait must honor caller deadline across empty wakeups")

	// Case 2: empty wakeups keep looping, then return as soon as a real event arrives.
	test_wait_step_calls = 0
	test_wait_push_on_call = 3
	test_wait_step_ok = true
	t1 := time.tick_now()
	got = wait_with(evs[:], 500 * time.Millisecond, test_wait_step_stub)
	dt = time.tick_since(t1)
	testing.expect_value(t, len(got), 1)
	if len(got) == 1 {
		testing.expect_value(t, got[0].kind, Event_Kind.Frame)
	}
	testing.expect_value(t, test_wait_step_calls, 3)
	testing.expect(t, dt < 100 * time.Millisecond, "wait must stop once an event is queued")

	// Case 3: backend returning false exits immediately even on infinite timeout.
	test_wait_step_calls = 0
	test_wait_push_on_call = 0
	test_wait_step_ok = false
	t2 := time.tick_now()
	got = wait_with(evs[:], nil, test_wait_step_stub)
	dt = time.tick_since(t2)
	testing.expect_value(t, len(got), 0)
	testing.expect_value(t, test_wait_step_calls, 1)
	testing.expect(t, dt < 25 * time.Millisecond, "backend failure must exit infinite wait")

	// Case 4: already-queued event returns immediately without invoking step.
	test_wait_step_calls = 0
	test_wait_step_ok = true
	push_event(Event{kind = .Close})
	got = wait_with(evs[:], nil, test_wait_step_stub)
	testing.expect_value(t, len(got), 1)
	if len(got) == 1 {
		testing.expect_value(t, got[0].kind, Event_Kind.Close)
	}
	testing.expect_value(t, test_wait_step_calls, 0)
}

@(test)
test_wake_noop_without_backend :: proc(t: ^testing.T) {
	_ = t
	wake()
	wake()
}

@(test)
test_theme_event_coalesce_and_dedup :: proc(t: ^testing.T) {
	saved_events := g_events
	saved_known := g_theme_known
	saved_last := g_last_theme
	defer {
		g_events = saved_events
		g_theme_known = saved_known
		g_last_theme = saved_last
	}

	g_events = {}
	g_theme_known = false
	g_last_theme = {}

	testing.expect(t, !is_droppable_event(.Theme_Change), "Theme_Change must not be droppable")

	// First theme_sync_and_emit records initial state without queuing an event.
	t0 := System_Theme{scheme = .Dark, accent = [3]u8{10, 20, 30}}
	testing.expect(t, !theme_sync_and_emit(t0), "initial theme sync must not emit Theme_Change")
	testing.expect_value(t, g_events.count, 0)

	// Identical state is deduplicated.
	testing.expect(t, !theme_sync_and_emit(t0), "unchanged theme must not emit Theme_Change")
	testing.expect_value(t, g_events.count, 0)

	// Changed scheme or accent emits Theme_Change (window == 0) and consecutive ones coalesce.
	t1 := System_Theme{scheme = .Light, accent = [3]u8{10, 20, 30}}
	t2 := System_Theme{scheme = .Light, accent = [3]u8{40, 50, 60}}
	testing.expect(t, theme_sync_and_emit(t1))
	testing.expect(t, theme_sync_and_emit(t2))
	testing.expect_value(t, g_events.count, 1)

	out: [4]Event
	got := ring_drain(&g_events, out[:])
	testing.expect_value(t, len(got), 1)
	if len(got) == 1 {
		testing.expect_value(t, got[0].kind, Event_Kind.Theme_Change)
		testing.expect_value(t, got[0].window, Window(0))
		testing.expect_value(t, got[0].theme, t2)
	}

	// Theme_Change survives a droppable flood.
	ring: Event_Ring
	ring_push(&ring, Event{kind = .Theme_Change, theme = t1})
	for i := 0; i < EVENT_RING_CAP + 20; i += 1 {
		ring_push(&ring, Event{kind = .Mouse_Move, window = 1, x = f32(i)})
		ring_push(&ring, Event{kind = .Frame, window = 1})
	}
	all: [EVENT_RING_CAP]Event
	drained := ring_drain(&ring, all[:])
	found := false
	for ev in drained {
		if ev.kind == .Theme_Change && ev.theme == t1 {
			found = true
		}
	}
	testing.expect(t, found, "Theme_Change must survive droppable flood")
}
