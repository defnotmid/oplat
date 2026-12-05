package window

import "core:math"
import "core:mem"
import "core:time"

// Window is an opaque, generational handle to an OS window.
// Zero represents no window.
Window :: distinct u32

// Tray is an opaque, generational handle to a system tray item.
// Zero represents no tray item.
Tray :: distinct u32

MAX_WINDOWS :: 16
MAX_TRAYS :: 8
MAX_TRAY_ITEMS :: 32
EVENT_RING_CAP :: 512
MAX_CHROME_CLIENT_RECTS :: 64

Tray_Item :: struct {
	id:    u32,
	label: string,
}

Tray_Desc :: struct {
	tooltip:     string,
	icon_rgba:   []u8,
	icon_width:  i32,
	icon_height: i32,
	items:       []Tray_Item,
}

Rect :: struct {
	x, y, w, h: f32,
}

// Chrome describes custom borderless window geometry in logical pixels.
// resize_border == 0 disables custom resize edges (no implicit default). On
// macOS, borderless resizable windows use AppKit's native resize edges and
// cursors (inside and outside the frame), so resize_border does not decide
// where a resize starts there; resize_border still applies on Windows and
// Wayland and in hit_test.
// client_rects lists interactive cutouts inside the titlebar (buttons, tabs,
// menus) where clicks pass through to the app instead of dragging the window.
// Up to MAX_CHROME_CLIENT_RECTS (64) rects are stored; exceeding this limit
// asserts in debug builds and clamps in release builds.
Chrome :: struct {
	titlebar_height: f32,
	resize_border:   f32,
	client_rects:    []Rect,
}

Flag :: enum u8 {
	Borderless,
	Resizable,
	Hidden,
	Maximized,
	Fullscreen,
}

Flags :: bit_set[Flag; u32]

// Hit_Test classifies a pointer position in logical pixels for borderless chrome.
Hit_Test :: enum u8 {
	Normal,
	Draggable,
	Resize_Top_Left,
	Resize_Top,
	Resize_Top_Right,
	Resize_Right,
	Resize_Bottom_Right,
	Resize_Bottom,
	Resize_Bottom_Left,
	Resize_Left,
}

Repaint_Proc :: #type proc(w: Window, user_data: rawptr)

Cursor :: enum u8 {
	Default,
	Pointer,
	Text,
	Crosshair,
	Move,
	Not_Allowed,
	Grab,
	Grabbing,
	Resize_NS,
	Resize_EW,
	Resize_NESW,
	Resize_NWSE,
	Wait,
}

Mouse_Button :: enum u8 {
	Left,
	Right,
	Middle,
	Back,
	Forward,
}

Modifier :: enum u8 {
	Shift,
	Ctrl,
	Alt,
	Super,
	Caps_Lock,
}

Modifiers :: bit_set[Modifier; u8]

Key :: enum u16 {
	Unknown,
	A, B, C, D, E, F, G, H, I, J, K, L, M,
	N, O, P, Q, R, S, T, U, V, W, X, Y, Z,
	Num_0, Num_1, Num_2, Num_3, Num_4, Num_5, Num_6, Num_7, Num_8, Num_9,
	Numpad_0, Numpad_1, Numpad_2, Numpad_3, Numpad_4, Numpad_5, Numpad_6, Numpad_7, Numpad_8, Numpad_9,
	Numpad_Enter, Numpad_Plus, Numpad_Minus, Numpad_Multiply, Numpad_Divide, Numpad_Decimal, Numpad_Equal,
	F1, F2, F3, F4, F5, F6, F7, F8, F9, F10, F11, F12,
	Escape,
	Enter,
	Tab,
	Backspace,
	Space,
	Insert,
	Delete,
	Home,
	End,
	Page_Up,
	Page_Down,
	Left,
	Right,
	Up,
	Down,
	Left_Shift,
	Right_Shift,
	Left_Ctrl,
	Right_Ctrl,
	Left_Alt,
	Right_Alt,
	Left_Super,
	Right_Super,
	Caps_Lock,
	Num_Lock,
	Scroll_Lock,
	Print_Screen,
	Pause,
	Menu,
	Minus,
	Equal,
	Left_Bracket,
	Right_Bracket,
	Backslash,
	Semicolon,
	Apostrophe,
	Grave,
	Comma,
	Period,
	Slash,
}

Event_Kind :: enum u8 {
	None,
	Close,
	Resize,
	Scale_Change,
	Frame,
	Focus,
	Key_Down,
	Key_Up,
	// Text carries UTF-8 text input; Enter / Numpad_Enter emits "\n" when Ctrl and Super are not held.
	Text,
	Mouse_Move,
	Mouse_Enter,
	Mouse_Leave,
	Mouse_Down,
	Mouse_Up,
	Scroll,
	Drop,
	// Tray carries a system tray activation or menu click; ev.tray identifies
	// the item and ev.tray_item is 0 for an icon click or the clicked Tray_Item.id.
	Tray,
	// Theme_Change carries the updated OS color scheme and accent in ev.theme (ev.window == 0).
	Theme_Change,
}

Color_Scheme :: enum u8 {
	Unknown,
	Dark,
	Light,
}

// System_Theme reports the OS appearance and sRGB accent color (0..255).
System_Theme :: struct {
	scheme: Color_Scheme,
	accent: Maybe([3]u8),
}

// Event carries a single window or input event returned by poll or wait.
// For .Drop, x and y hold the cursor position in logical pixels from the
// top-left corner and event_drop_paths(&ev) returns the dropped paths.
Event :: struct {
	kind:         Event_Kind,
	window:       Window,
	tray:         Tray,
	tray_item:    u32,
	width:        i32,
	height:       i32,
	pixel_width:  i32,
	pixel_height: i32,
	scale:        f32,
	x, y:         f32,
	// Scroll delta for .Scroll: dx > 0 / dy > 0 moves the view right / down (toward
	// the end of content) after each OS's natural-scrolling setting. Unit is 1.0 per
	// discrete wheel notch and fractional for precise devices (trackpads, high-res wheels).
	dx, dy:       f32,
	key:          Key,
	// Active layout's unshifted base-level Key when that character maps to a
	// Key; otherwise matches physical `key`.
	layout_key:   Key,
	// Active keyboard modifiers (also populated on .Focus when focused == true).
	mods:         Modifiers,
	button:       Mouse_Button,
	focused:      bool,
	repeat:       bool,
	// true when .Text came from dead-key/compose or IME composition rather than a direct key press.
	composed:     bool,
	text_buf:     [32]u8,
	text_len:     u8,
	drop_start:   u16,
	drop_count:   u16,
	theme:        System_Theme,
}

event_text :: proc(ev: ^Event) -> string {
	n := min(int(ev.text_len), len(ev.text_buf))
	return string(ev.text_buf[:n])
}

// event_drop_paths returns the file paths attached to a .Drop event.
// The returned slice and its strings stay valid until the next poll() or wait() call.
event_drop_paths :: proc(ev: ^Event) -> []string {
	if ev == nil || ev.kind != .Drop {
		return nil
	}
	return drop_store_slice(&g_drops, ev.drop_start, ev.drop_count)
}

// Frame is a writable RGBA8 pixel canvas backed directly by the window's
// shared memory buffer for zero-copy CPU rendering. Because buffers are
// triple-buffered and may be byte-swapped in place on fallback compositors,
// pixel contents on acquisition are undefined and every pixel must be written.
Frame :: struct {
	pixels:       []u8,
	width:        i32,
	height:       i32,
	stride_bytes: i32,
	slot_index:   i8,
}

// Native_Handle exposes the underlying OS display and surface pointers so callers
// can hand them to gpu/ without window/ importing gpu/.
Native_Handle :: struct {
	display: rawptr,
	surface: rawptr,
}

Desc :: struct {
	title:         string,
	app_id:        string,
	width:         i32,
	height:        i32,
	min_width:     i32,
	min_height:    i32,
	flags:         Flags,
	chrome:        Chrome,
	on_paint:      Repaint_Proc,
	on_paint_data: rawptr,
}

Error :: enum {
	None,
	Library_Missing,
	Connect_Failed,
	Unsupported,
	Create_Failed,
	Invalid_Window,
	Invalid_Param,
	Full,
	Busy,
	Present_Failed,
}

@(private)
Window_Slot :: struct {
	active:                   bool,
	gen:                      u16,
	width:                    i32,
	height:                   i32,
	min_width:                i32,
	min_height:               i32,
	pixel_width:              i32,
	pixel_height:             i32,
	scale:                    f32,
	refresh_hz:               f32,
	hidden:                   bool,
	maximized:                bool,
	fullscreen:               bool,
	flags:                    Flags,
	chrome_titlebar_height:   f32,
	chrome_resize_border:     f32,
	chrome_client_rects:      [MAX_CHROME_CLIENT_RECTS]Rect,
	chrome_client_rect_count: int,
	held_keys:                bit_set[Key],
	on_paint:                 Repaint_Proc,
	on_paint_data:            rawptr,
	backend:                  Backend_Window,
}

@(private)
Tray_Slot :: struct {
	active:     bool,
	gen:        u16,
	item_ids:   [MAX_TRAY_ITEMS]u32,
	item_count: int,
	backend:    Backend_Tray,
}

@(private)
Event_Ring :: struct {
	items:        [EVENT_RING_CAP]Event,
	head:         int,
	count:        int,
	queued_drops: int,
}

@(private)
Drop_Span :: struct {
	offset: u32,
	length: u32,
}

@(private)
Drop_Store :: struct {
	bytes:            [dynamic]u8,
	spans:            [dynamic]Drop_Span,
	strings:          [dynamic]string,
	synced_bytes_ptr: rawptr,
	synced_count:     int,
}

@(private)
g_windows: [MAX_WINDOWS]Window_Slot
@(private)
g_trays: [MAX_TRAYS]Tray_Slot
@(private)
g_events: Event_Ring
@(private)
g_drops: Drop_Store
@(private)
g_theme_known: bool
@(private)
g_last_theme: System_Theme

@(private)
pack_handle :: proc(idx: u16, gen: u16) -> Window {
	return Window((u32(gen) << 16) | u32(idx))
}

@(private)
unpack_handle :: proc(w: Window) -> (idx: u16, gen: u16) {
	raw := u32(w)
	return u16(raw & 0xFFFF), u16(raw >> 16)
}

@(private)
resolve_slot :: proc(w: Window) -> ^Window_Slot {
	if w == 0 {
		return nil
	}
	idx, gen := unpack_handle(w)
	if idx == 0 || int(idx) >= MAX_WINDOWS {
		return nil
	}
	slot := &g_windows[idx]
	if !slot.active || slot.gen != gen {
		return nil
	}
	return slot
}

@(private)
handle_for_slot :: proc(slot: ^Window_Slot) -> Window {
	if slot == nil || !slot.active {
		return 0
	}
	idx := (uintptr(slot) - uintptr(&g_windows[0])) / size_of(Window_Slot)
	if idx == 0 || idx >= MAX_WINDOWS {
		return 0
	}
	return pack_handle(u16(idx), slot.gen)
}

@(private)
pack_tray_handle :: proc(idx: u16, gen: u16) -> Tray {
	return Tray((u32(gen) << 16) | u32(idx))
}

@(private)
unpack_tray_handle :: proc(t: Tray) -> (idx: u16, gen: u16) {
	raw := u32(t)
	return u16(raw & 0xFFFF), u16(raw >> 16)
}

@(private)
resolve_tray_slot :: proc(t: Tray) -> ^Tray_Slot {
	if t == 0 {
		return nil
	}
	idx, gen := unpack_tray_handle(t)
	if idx == 0 || int(idx) >= MAX_TRAYS {
		return nil
	}
	slot := &g_trays[idx]
	if !slot.active || slot.gen != gen {
		return nil
	}
	return slot
}

// Only coalescable or regenerable events may be dropped/evicted on ring overflow;
// text input (.Text) must survive like .Key_Down and .Key_Up.
@(private)
is_droppable_event :: proc(kind: Event_Kind) -> bool {
	#partial switch kind {
	case .Mouse_Move, .Scroll, .Frame:
		return true
	}
	return false
}

@(private)
ring_push :: proc(ring: ^Event_Ring, ev: Event) {
	if ring.count > 0 {
		last_idx := (ring.head + ring.count - 1) % EVENT_RING_CAP
		last := &ring.items[last_idx]
		if last.window == ev.window && last.kind == ev.kind {
			#partial switch ev.kind {
			case .Mouse_Move:
				last.x = ev.x
				last.y = ev.y
				last.mods = ev.mods
				return
			case .Scroll:
				last.dx += ev.dx
				last.dy += ev.dy
				last.x = ev.x
				last.y = ev.y
				last.mods = ev.mods
				return
			case .Frame:
				return
			case .Theme_Change:
				last.theme = ev.theme
				return
			}
		}
	}

	if ring.count == EVENT_RING_CAP {
		if is_droppable_event(ev.kind) {
			return
		}
		evict_offset := -1
		for i := 0; i < ring.count; i += 1 {
			idx := (ring.head + i) % EVENT_RING_CAP
			if is_droppable_event(ring.items[idx].kind) {
				evict_offset = i
				break
			}
		}
		if evict_offset >= 0 {
			for i := evict_offset; i > 0; i -= 1 {
				dst := (ring.head + i) % EVENT_RING_CAP
				src := (ring.head + i - 1) % EVENT_RING_CAP
				ring.items[dst] = ring.items[src]
			}
			ring.head = (ring.head + 1) % EVENT_RING_CAP
			ring.count -= 1
		} else {
			if ring.items[ring.head].kind == .Drop {
				ring.queued_drops = max(ring.queued_drops - 1, 0)
			}
			ring.head = (ring.head + 1) % EVENT_RING_CAP
			ring.count -= 1
		}
	}

	tail := (ring.head + ring.count) % EVENT_RING_CAP
	ring.items[tail] = ev
	ring.count += 1
	if ev.kind == .Drop {
		ring.queued_drops += 1
	}
}

@(private)
ring_drain :: proc(ring: ^Event_Ring, out: []Event) -> []Event {
	n := min(ring.count, len(out))
	for i := 0; i < n; i += 1 {
		ev := ring.items[(ring.head + i) % EVENT_RING_CAP]
		out[i] = ev
		if ev.kind == .Drop {
			ring.queued_drops = max(ring.queued_drops - 1, 0)
		}
	}
	ring.head = (ring.head + n) % EVENT_RING_CAP
	ring.count -= n
	return out[:n]
}

@(private)
push_event :: proc(ev: Event) {
	ring_push(&g_events, ev)
}

@(private)
theme_sync_and_emit :: proc(cur: System_Theme) -> bool {
	if !g_theme_known {
		g_last_theme = cur
		g_theme_known = true
		return false
	}
	if cur == g_last_theme {
		return false
	}
	g_last_theme = cur
	push_event(Event{
		kind  = .Theme_Change,
		theme = cur,
	})
	return true
}

// push_text_events splits text cleanly on UTF-8 rune boundaries across consecutive
// <=32-byte .Text events, preserving composed.
@(private)
push_text_events :: proc(w: Window, text: string, mods: Modifiers, composed: bool) {
	if len(text) == 0 {
		return
	}
	b := transmute([]u8)text
	i := 0
	for i < len(b) {
		end := min(i + len(Event{}.text_buf), len(b))
		if end < len(b) {
			orig_end := end
			for end > i && (b[end] & 0xC0) == 0x80 {
				end -= 1
			}
			if end == i {
				end = orig_end
			}
		}
		n := end - i
		ev := Event{
			kind     = .Text,
			window   = w,
			mods     = mods,
			composed = composed,
			text_len = u8(n),
		}
		mem.copy(&ev.text_buf[0], &b[i], n)
		push_event(ev)
		i = end
	}
}

@(private)
drop_store_reset :: proc(s: ^Drop_Store) {
	clear(&s.bytes)
	clear(&s.spans)
	clear(&s.strings)
	s.synced_bytes_ptr = nil
	s.synced_count = 0
}

@(private)
drop_store_free :: proc(s: ^Drop_Store) {
	delete(s.bytes)
	delete(s.spans)
	delete(s.strings)
	s^ = {}
}

@(private)
drop_store_begin :: proc(s: ^Drop_Store) -> u16 {
	return u16(min(len(s.spans), int(max(u16))))
}

@(private)
drop_store_append :: proc(s: ^Drop_Store, path: string) {
	if len(path) == 0 || len(s.spans) >= int(max(u16)) {
		return
	}
	offset := u32(len(s.bytes))
	length := u32(len(path))
	raw := transmute([]u8)path
	append(&s.bytes, ..raw)
	append(&s.spans, Drop_Span{offset = offset, length = length})
}

@(private)
drop_store_materialize :: proc(s: ^Drop_Store) {
	if len(s.spans) == 0 {
		clear(&s.strings)
		s.synced_bytes_ptr = nil
		s.synced_count = 0
		return
	}
	cur_ptr := rawptr(raw_data(s.bytes))
	if s.synced_bytes_ptr == cur_ptr && s.synced_count == len(s.spans) {
		return
	}
	clear(&s.strings)
	for sp in s.spans {
		append(&s.strings, string(s.bytes[sp.offset : sp.offset + sp.length]))
	}
	s.synced_bytes_ptr = cur_ptr
	s.synced_count = len(s.spans)
}

@(private)
drop_store_slice :: proc(s: ^Drop_Store, start, count: u16) -> []string {
	if count == 0 {
		return nil
	}
	drop_store_materialize(s)
	begin := int(start)
	end := min(begin + int(count), len(s.strings))
	if begin >= end {
		return nil
	}
	return s.strings[begin:end]
}

@(private)
drop_begin :: proc() -> u16 {
	return drop_store_begin(&g_drops)
}

@(private)
drop_append_path :: proc(path: string) {
	drop_store_append(&g_drops, path)
}

@(private)
drop_commit :: proc(w: Window, x, y: f32, start: u16, mods: Modifiers) {
	count_int := len(g_drops.spans) - int(start)
	if count_int <= 0 {
		return
	}
	push_event(Event{
		kind       = .Drop,
		window     = w,
		x          = x,
		y          = y,
		mods       = mods,
		drop_start = start,
		drop_count = u16(min(count_int, int(max(u16)))),
	})
}

@(private)
hex_nibble :: proc(b: u8) -> (u8, bool) {
	switch b {
	case '0'..='9': return b - '0', true
	case 'a'..='f': return b - 'a' + 10, true
	case 'A'..='F': return b - 'A' + 10, true
	}
	return 0, false
}

// parse_file_uri decodes a single file:// URI line per RFC 2483 / RFC 8089.
@(private)
parse_file_uri :: proc(line: string, out: ^[dynamic]u8) -> bool {
	clear(out)
	s := line
	for len(s) > 0 && (s[len(s) - 1] == '\r' || s[len(s) - 1] == ' ' || s[len(s) - 1] == '\t') {
		s = s[:len(s) - 1]
	}
	for len(s) > 0 && (s[0] == ' ' || s[0] == '\t') {
		s = s[1:]
	}
	if len(s) == 0 || s[0] == '#' {
		return false
	}

	prefix_len := 0
	if len(s) >= 8 && s[:8] == "file:///" {
		prefix_len = 7 // keep leading '/'
	} else if len(s) >= 17 && s[:17] == "file://localhost/" {
		prefix_len = 16 // keep leading '/'
	} else {
		return false
	}

	rest := s[prefix_len:]
	for i := 0; i < len(rest); i += 1 {
		b := rest[i]
		if b == '%' && i + 2 < len(rest) {
			if hi, ok1 := hex_nibble(rest[i + 1]); ok1 {
				if lo, ok2 := hex_nibble(rest[i + 2]); ok2 {
					decoded := (hi << 4) | lo
					if decoded == 0 {
						clear(out)
						return false
					}
					append(out, decoded)
					i += 2
					continue
				}
			}
		}
		append(out, b)
	}
	return len(out^) > 0
}

// push_drop_uri_list parses an RFC 2483 text/uri-list payload and pushes one .Drop event.
@(private)
push_drop_uri_list :: proc(w: Window, x, y: f32, data: []u8, mods: Modifiers) {
	if len(data) == 0 {
		return
	}
	start := drop_begin()
	scratch: [dynamic]u8
	defer delete(scratch)

	text := string(data)
	line_start := 0
	for i := 0; i <= len(text); i += 1 {
		if i == len(text) || text[i] == '\n' {
			if parse_file_uri(text[line_start:i], &scratch) {
				drop_append_path(string(scratch[:]))
			}
			line_start = i + 1
		}
	}
	drop_commit(w, x, y, start, mods)
}

@(private)
compute_pixel_size :: proc(logical_w, logical_h: i32, sc: f32) -> (i32, i32) {
	s := sc > 0 ? sc : 1.0
	pw := i32(math.round(f32(logical_w) * s))
	ph := i32(math.round(f32(logical_h) * s))
	return max(pw, 1), max(ph, 1)
}

@(private)
apply_chrome :: proc(slot: ^Window_Slot, chrome: Chrome) {
	assert(len(chrome.client_rects) <= MAX_CHROME_CLIENT_RECTS, "window.set_chrome: client_rects exceeds MAX_CHROME_CLIENT_RECTS (64)")
	slot.chrome_titlebar_height = max(chrome.titlebar_height, 0)
	slot.chrome_resize_border = max(chrome.resize_border, 0)
	n := min(len(chrome.client_rects), MAX_CHROME_CLIENT_RECTS)
	for i := 0; i < n; i += 1 {
		slot.chrome_client_rects[i] = chrome.client_rects[i]
	}
	slot.chrome_client_rect_count = n
}

@(private)
clear_chrome :: proc(slot: ^Window_Slot) {
	slot.chrome_titlebar_height = 0
	slot.chrome_resize_border = 0
	slot.chrome_client_rect_count = 0
}

@(private)
slot_key_down :: proc(slot: ^Window_Slot, key: Key) {
	if slot == nil || key == .Unknown {
		return
	}
	slot.held_keys += {key}
}

@(private)
slot_key_up :: proc(slot: ^Window_Slot, key: Key) {
	if slot == nil || key == .Unknown {
		return
	}
	slot.held_keys -= {key}
}

@(private)
slot_clear_held_keys :: proc(slot: ^Window_Slot) {
	if slot == nil {
		return
	}
	slot.held_keys = {}
}

@(private)
mods_from_held_keys :: proc(keys: bit_set[Key]) -> Modifiers {
	m: Modifiers
	if .Left_Shift in keys || .Right_Shift in keys { m += {.Shift} }
	if .Left_Ctrl in keys || .Right_Ctrl in keys   { m += {.Ctrl} }
	if .Left_Alt in keys || .Right_Alt in keys     { m += {.Alt} }
	if .Left_Super in keys || .Right_Super in keys { m += {.Super} }
	if .Caps_Lock in keys                          { m += {.Caps_Lock} }
	return m
}

// hit_test classifies logical coordinates (x, y) in a window of size width x height.
// Evaluation order: client_rects (.Normal), then resize edges/corners when resizable
// and not maximized (.Resize_*), then traffic_lights_inset (.Normal on macOS
// borderless windows), then titlebar (.Draggable), otherwise .Normal.
hit_test :: proc(
	chrome: Chrome,
	width, height: f32,
	x, y: f32,
	resizable := true,
	maximized := false,
	traffic_lights_inset: f32 = 0,
) -> Hit_Test {
	if width <= 0 || height <= 0 {
		return .Normal
	}
	for r in chrome.client_rects {
		if x >= r.x && x < r.x + r.w && y >= r.y && y < r.y + r.h {
			return .Normal
		}
	}
	if resizable && !maximized && chrome.resize_border > 0 {
		b := chrome.resize_border
		left := x < b
		right := x >= width - b
		top := y < b
		bottom := y >= height - b
		if top && left     { return .Resize_Top_Left }
		if top && right    { return .Resize_Top_Right }
		if bottom && left  { return .Resize_Bottom_Left }
		if bottom && right { return .Resize_Bottom_Right }
		if top             { return .Resize_Top }
		if bottom          { return .Resize_Bottom }
		if left            { return .Resize_Left }
		if right           { return .Resize_Right }
	}
	if traffic_lights_inset > 0 && chrome.titlebar_height > 0 && x >= 0 && x < traffic_lights_inset && y >= 0 && y < chrome.titlebar_height {
		return .Normal
	}
	if chrome.titlebar_height > 0 && x >= 0 && x < width && y >= 0 && y < chrome.titlebar_height {
		return .Draggable
	}
	return .Normal
}

@(private)
eval_hit_test :: proc(slot: ^Window_Slot, x, y: f32) -> Hit_Test {
	if !(.Borderless in slot.flags) || slot.fullscreen {
		return .Normal
	}
	chrome := Chrome{
		titlebar_height = slot.chrome_titlebar_height,
		resize_border   = slot.chrome_resize_border,
		client_rects    = slot.chrome_client_rects[:slot.chrome_client_rect_count],
	}
	return hit_test(
		chrome,
		f32(slot.width),
		f32(slot.height),
		x,
		y,
		.Resizable in slot.flags,
		slot.maximized,
		backend_traffic_lights_inset(slot),
	)
}

@(private)
hit_test_to_cursor :: proc(h: Hit_Test) -> Cursor {
	switch h {
	case .Normal, .Draggable:
		return .Default
	case .Resize_Top, .Resize_Bottom:
		return .Resize_NS
	case .Resize_Left, .Resize_Right:
		return .Resize_EW
	case .Resize_Top_Left, .Resize_Bottom_Right:
		return .Resize_NWSE
	case .Resize_Top_Right, .Resize_Bottom_Left:
		return .Resize_NESW
	}
	return .Default
}

// decode_utf16_unit decodes a UTF-16 code unit stream (joining surrogate pairs).
@(private)
decode_utf16_unit :: proc(pending: ^u16, unit: u16) -> (r: rune, ok: bool) {
	if unit >= 0xD800 && unit <= 0xDBFF {
		pending^ = unit
		return 0, false
	}
	if unit >= 0xDC00 && unit <= 0xDFFF {
		if pending^ != 0 {
			hi := u32(pending^ - 0xD800)
			lo := u32(unit - 0xDC00)
			pending^ = 0
			return rune(0x10000 + ((hi << 10) | lo)), true
		}
		pending^ = 0
		return 0, false
	}
	pending^ = 0
	return rune(unit), true
}

// rgba_to_xrgb8888_inplace swaps RGBA8 bytes in place to XRGB8888 (little-endian
// B, G, R, 0xFF) for compositors that do not advertise XBGR8888/ABGR8888.
@(private)
rgba_to_xrgb8888_inplace :: proc(pixels: []u8) {
	n := (len(pixels) / 4) * 4
	for i := 0; i < n; i += 4 {
		r := pixels[i + 0]
		b := pixels[i + 2]
		pixels[i + 0] = b
		pixels[i + 2] = r
		pixels[i + 3] = 0xFF
	}
}

// open creates a native window.
open :: proc(desc: Desc = {}) -> (Window, Error) {
	d := desc
	if d.width < 0 || d.height < 0 || d.min_width < 0 || d.min_height < 0 {
		return 0, .Invalid_Param
	}
	if d.width == 0 {
		d.width = 800
	}
	if d.height == 0 {
		d.height = 600
	}
	if d.title == "" {
		d.title = "oplat"
	}
	if d.app_id == "" {
		d.app_id = "oplat"
	}

	slot_idx: u16 = 0
	for i := 1; i < MAX_WINDOWS; i += 1 {
		if !g_windows[i].active {
			slot_idx = u16(i)
			break
		}
	}
	if slot_idx == 0 {
		return 0, .Full
	}

	slot := &g_windows[slot_idx]
	if slot.gen == 0 {
		slot.gen = 1
	}
	slot.active = true
	slot.width = d.width
	slot.height = d.height
	slot.min_width = d.min_width
	slot.min_height = d.min_height
	slot.scale = 1.0
	slot.refresh_hz = 60.0
	slot.pixel_width, slot.pixel_height = compute_pixel_size(d.width, d.height, slot.scale)
	slot.hidden = .Hidden in d.flags
	slot.maximized = .Maximized in d.flags
	// The backend sets it once the window is fullscreen.
	slot.fullscreen = false
	slot.flags = d.flags
	slot_clear_held_keys(slot)
	apply_chrome(slot, d.chrome)
	slot.on_paint = d.on_paint
	slot.on_paint_data = d.on_paint_data
	slot.backend = {}

	handle := pack_handle(slot_idx, slot.gen)
	err := backend_open(slot, handle, d)
	if err != .None {
		slot.active = false
		clear_chrome(slot)
		slot.on_paint = nil
		slot.on_paint_data = nil
		slot.backend = {}
		return 0, err
	}
	return handle, .None
}

// close destroys a window and invalidates its handle.
close :: proc(w: Window) {
	slot := resolve_slot(w)
	if slot == nil {
		return
	}
	backend_close(slot)
	slot.active = false
	slot_clear_held_keys(slot)
	clear_chrome(slot)
	slot.on_paint = nil
	slot.on_paint_data = nil
	slot.gen += 1
	if slot.gen == 0 {
		slot.gen = 1
	}
}

// poll pumps pending OS events without blocking and writes up to len(out) events.
poll :: proc(out: []Event) -> []Event {
	if g_events.queued_drops == 0 {
		drop_store_reset(&g_drops)
	}
	backend_poll()
	return ring_drain(&g_events, out)
}

@(private)
has_event_source :: proc() -> bool {
	for i := 1; i < len(g_windows); i += 1 {
		if g_windows[i].active {
			return true
		}
	}
	for i := 1; i < len(g_trays); i += 1 {
		if g_trays[i].active {
			return true
		}
	}
	return false
}

@(private)
wait_with :: proc(out: []Event, timeout: Maybe(time.Duration), step: proc(rem: Maybe(time.Duration)) -> bool) -> []Event {
	if g_events.queued_drops == 0 {
		drop_store_reset(&g_drops)
	}
	if g_events.count > 0 {
		return ring_drain(&g_events, out)
	}
	limit, timed := timeout.?
	if (timed && limit <= 0) || !has_event_source() {
		backend_poll()
		return ring_drain(&g_events, out)
	}
	deadline := time.tick_add(time.tick_now(), limit)
	for g_events.count == 0 && has_event_source() {
		rem: Maybe(time.Duration)
		if timed {
			left := time.tick_diff(time.tick_now(), deadline)
			if left <= 0 {
				break
			}
			rem = left
		}
		if !step(rem) {
			break
		}
	}
	return ring_drain(&g_events, out)
}

// wait returns queued events, or waits until at least one event is queued,
// `timeout` passes (nil waits with no limit, 0 doesn't wait), wake() is
// called from another thread, or no window or tray is left to send one.
wait :: proc(out: []Event, timeout: Maybe(time.Duration) = nil) -> []Event {
	return wait_with(out, timeout, backend_wait)
}

// wake interrupts an active or upcoming wait() from any thread while the backend
// is open (stop waking threads before shutdown()). Coalesced, and a no-op while
// closed (do not call concurrently with open() or shutdown()).
wake :: proc() {
	backend_wake()
}

// system_theme returns the current OS color scheme and sRGB accent color.
// May be called before open() (from the main thread).
system_theme :: proc() -> System_Theme {
	return backend_system_theme()
}

// A wait as the OS calls take it: whole milliseconds, rounded up, and -1 for
// no limit.
@(private)
os_wait_ms :: proc(timeout: Maybe(time.Duration)) -> i32 {
	limit, timed := timeout.?
	if !timed {
		return -1
	}
	return i32(clamp((limit + time.Millisecond - 1) / time.Millisecond, 0, time.Duration(max(i32))))
}

size :: proc(w: Window) -> (width, height: i32) {
	slot := resolve_slot(w)
	if slot == nil {
		return 0, 0
	}
	return slot.width, slot.height
}

pixel_size :: proc(w: Window) -> (width, height: i32) {
	slot := resolve_slot(w)
	if slot == nil {
		return 0, 0
	}
	return slot.pixel_width, slot.pixel_height
}

scale :: proc(w: Window) -> f32 {
	slot := resolve_slot(w)
	if slot == nil {
		return 1.0
	}
	return slot.scale
}

refresh_hz :: proc(w: Window) -> f32 {
	slot := resolve_slot(w)
	if slot == nil {
		return 0.0
	}
	return slot.refresh_hz
}

set_title :: proc(w: Window, title: string) {
	slot := resolve_slot(w)
	if slot == nil {
		return
	}
	backend_set_title(slot, title)
}

set_cursor :: proc(w: Window, cursor: Cursor) {
	slot := resolve_slot(w)
	if slot == nil {
		return
	}
	backend_set_cursor(slot, cursor)
}

set_min_size :: proc(w: Window, width, height: i32) {
	slot := resolve_slot(w)
	if slot == nil {
		return
	}
	slot.min_width = max(width, 0)
	slot.min_height = max(height, 0)
	backend_set_min_size(slot, slot.min_width, slot.min_height)
}

// set_chrome updates the borderless titlebar height, resize edge thickness,
// and interactive client cutouts in logical pixels.
set_chrome :: proc(w: Window, chrome: Chrome) {
	slot := resolve_slot(w)
	if slot == nil {
		return
	}
	apply_chrome(slot, chrome)
	backend_set_chrome(slot)
}

// traffic_lights_inset returns how far macOS traffic-light window buttons
// extend from the window's left edge in logical pixels (including symmetric
// right-side padding). Returns 0 off macOS, on non-borderless windows, and in
// fullscreen.
traffic_lights_inset :: proc(w: Window) -> f32 {
	slot := resolve_slot(w)
	if slot == nil {
		return 0
	}
	return backend_traffic_lights_inset(slot)
}

show :: proc(w: Window) {
	slot := resolve_slot(w)
	if slot == nil {
		return
	}
	slot.hidden = false
	backend_show(slot)
}

// hide unmaps w and flushes the compositor connection before returning
// (wl_display_roundtrip on Wayland, CATransaction.flush on macOS, DwmFlush on
// Windows). On Windows (outside headless Session 0) DWM has composed a frame;
// on Wayland and macOS the compositor/window server has processed the unmap,
// though hide animations or asynchronous scanout can still race an immediate
// screen capture.
hide :: proc(w: Window) {
	slot := resolve_slot(w)
	if slot == nil {
		return
	}
	slot.hidden = true
	backend_hide(slot)
}

minimize :: proc(w: Window) {
	slot := resolve_slot(w)
	if slot == nil {
		return
	}
	backend_minimize(slot)
}

maximize :: proc(w: Window) {
	slot := resolve_slot(w)
	if slot == nil {
		return
	}
	backend_set_maximized(slot, true)
}

unmaximize :: proc(w: Window) {
	slot := resolve_slot(w)
	if slot == nil {
		return
	}
	backend_set_maximized(slot, false)
}

is_maximized :: proc(w: Window) -> bool {
	slot := resolve_slot(w)
	if slot == nil {
		return false
	}
	return slot.maximized
}

set_fullscreen :: proc(w: Window, enabled: bool) {
	slot := resolve_slot(w)
	if slot == nil {
		return
	}
	backend_set_fullscreen(slot, enabled)
}

is_fullscreen :: proc(w: Window) -> bool {
	slot := resolve_slot(w)
	if slot == nil {
		return false
	}
	return slot.fullscreen
}

request_frame :: proc(w: Window) {
	slot := resolve_slot(w)
	if slot == nil {
		return
	}
	backend_request_frame(slot)
}

// begin_frame acquires a writable RGBA8 shared-memory canvas for zero-copy
// software rendering. Width and height default to pixel_size(w) when zero.
// Never blocks: returns .Busy immediately if all swapchain buffers are still
// held by the compositor. Pixel contents are undefined; redraw every pixel.
begin_frame :: proc(w: Window, width: i32 = 0, height: i32 = 0) -> (Frame, Error) {
	slot := resolve_slot(w)
	if slot == nil {
		return {}, .Invalid_Window
	}
	fw := width if width != 0 else slot.pixel_width
	fh := height if height != 0 else slot.pixel_height
	if fw <= 0 || fh <= 0 {
		return {}, .Invalid_Param
	}
	return backend_begin_frame(slot, fw, fh)
}

// end_frame submits a frame acquired from begin_frame to the compositor and arms
// the next .Frame callback.
end_frame :: proc(w: Window, frame: Frame) -> Error {
	slot := resolve_slot(w)
	if slot == nil {
		return .Invalid_Window
	}
	return backend_end_frame(slot, frame)
}

native_handle :: proc(w: Window) -> Native_Handle {
	slot := resolve_slot(w)
	if slot == nil {
		return {}
	}
	return backend_native_handle(slot)
}

clipboard_set :: proc(text: string) -> bool {
	return backend_clipboard_set(text)
}

clipboard_get :: proc(allocator := context.allocator) -> (string, bool) {
	return backend_clipboard_get(allocator)
}

// held_keys writes the keys currently held down on w into out and returns the
// populated slice. It reports held keys without replaying Key_Down events; an app
// calls it when focus arrives (.Focus with focused == true).
held_keys :: proc(w: Window, out: []Key) -> []Key {
	slot := resolve_slot(w)
	if slot == nil || len(out) == 0 {
		return nil
	}
	n := 0
	for k in slot.held_keys {
		if k == .Unknown {
			continue
		}
		if n >= len(out) {
			break
		}
		out[n] = k
		n += 1
	}
	return out[:n]
}

@(private)
rgba_to_bgra_bytes :: proc(dst, src: []u8, width, height: i32) {
	count := int(width) * int(height) * 4
	for i := 0; i < count; i += 4 {
		dst[i + 0] = src[i + 2]
		dst[i + 1] = src[i + 1]
		dst[i + 2] = src[i + 0]
		dst[i + 3] = src[i + 3]
	}
}

@(private)
rgba_to_argb32_be_bytes :: proc(dst, src: []u8, width, height: i32) {
	count := int(width) * int(height) * 4
	for i := 0; i < count; i += 4 {
		dst[i + 0] = src[i + 3]
		dst[i + 1] = src[i + 0]
		dst[i + 2] = src[i + 1]
		dst[i + 3] = src[i + 2]
	}
}

// tray_open creates a system tray icon and optional popup menu. Returns .Unsupported
// when no system tray host is available (never a silent no-op). Item activations
// arrive via poll/wait as Event{kind = .Tray, tray = handle, tray_item = id} where
// tray_item == 0 identifies a click on the icon itself.
tray_open :: proc(desc: Tray_Desc) -> (Tray, Error) {
	if desc.icon_width <= 0 || desc.icon_height <= 0 {
		return 0, .Invalid_Param
	}
	need_bytes := int(desc.icon_width) * int(desc.icon_height) * 4
	if len(desc.icon_rgba) < need_bytes {
		return 0, .Invalid_Param
	}
	if len(desc.items) > MAX_TRAY_ITEMS {
		return 0, .Invalid_Param
	}
	for item, i in desc.items {
		if len(item.label) == 0 {
			continue
		}
		if item.id == 0 {
			return 0, .Invalid_Param
		}
		for prev in desc.items[:i] {
			if len(prev.label) > 0 && prev.id == item.id {
				return 0, .Invalid_Param
			}
		}
	}

	slot_idx: u16 = 0
	for i := 1; i < MAX_TRAYS; i += 1 {
		if !g_trays[i].active {
			slot_idx = u16(i)
			break
		}
	}
	if slot_idx == 0 {
		return 0, .Full
	}

	slot := &g_trays[slot_idx]
	if slot.gen == 0 {
		slot.gen = 1
	}
	slot.active = true
	slot.item_count = len(desc.items)
	for item, i in desc.items {
		slot.item_ids[i] = item.id
	}
	slot.backend = {}

	handle := pack_tray_handle(slot_idx, slot.gen)
	err := backend_tray_open(slot, handle, desc)
	if err != .None {
		slot.active = false
		slot.item_count = 0
		slot.backend = {}
		return 0, err
	}
	return handle, .None
}

// tray_close removes a system tray item and invalidates its handle.
tray_close :: proc(t: Tray) {
	slot := resolve_tray_slot(t)
	if slot == nil {
		return
	}
	backend_tray_close(slot)
	slot.active = false
	slot.item_count = 0
	slot.backend = {}
	slot.gen += 1
	if slot.gen == 0 {
		slot.gen = 1
	}
}

// tray_set_tooltip updates the tooltip / status label of an active tray item.
tray_set_tooltip :: proc(t: Tray, tooltip: string) {
	slot := resolve_tray_slot(t)
	if slot == nil {
		return
	}
	backend_tray_set_tooltip(slot, tooltip)
}

// shutdown closes all open windows and trays and releases display/OS resources.
shutdown :: proc() {
	for i := 1; i < MAX_WINDOWS; i += 1 {
		if g_windows[i].active {
			close(pack_handle(u16(i), g_windows[i].gen))
		}
	}
	for i := 1; i < MAX_TRAYS; i += 1 {
		if g_trays[i].active {
			tray_close(pack_tray_handle(u16(i), g_trays[i].gen))
		}
	}
	g_events = {}
	g_theme_known = false
	g_last_theme = {}
	drop_store_free(&g_drops)
	backend_shutdown()
}

@(private)
is_numpad_key :: proc(k: Key) -> bool {
	return k >= .Numpad_0 && k <= .Numpad_Equal
}

// layout_char_to_key maps an unshifted base-level layout character to its Key,
// falling back to `fallback` (the physical key) when no Key corresponds.
@(private)
layout_char_to_key :: proc(ch: rune, fallback: Key) -> Key {
	if is_numpad_key(fallback) {
		return fallback
	}
	switch ch {
	case 'a' ..= 'z':
		return Key(int(Key.A) + int(ch - 'a'))
	case 'A' ..= 'Z':
		return Key(int(Key.A) + int(ch - 'A'))
	case '0' ..= '9':
		return Key(int(Key.Num_0) + int(ch - '0'))
	case '-':  return .Minus
	case '=':  return .Equal
	case '[':  return .Left_Bracket
	case ']':  return .Right_Bracket
	case '\\': return .Backslash
	case ';':  return .Semicolon
	case '\'': return .Apostrophe
	case '`':  return .Grave
	case ',':  return .Comma
	case '.':  return .Period
	case '/':  return .Slash
	}
	return fallback
}
