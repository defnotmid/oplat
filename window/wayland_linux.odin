package window

// Linux window backend over Wayland (wayland.xml, xdg-shell,
// xdg-decoration-unstable-v1, fractional-scale-v1, cursor-shape-v1, viewporter)
// and libxkbcommon, opened at run time via core:dynlib.

import "base:runtime"
import "core:c"
import "core:c/libc"
import "core:math"
import "core:mem"
import "core:strings"
import "core:sys/linux"
import "core:time"

@(private)
XKB_CONTEXT_NO_FLAGS :: c.int(0)
@(private)
XKB_KEYMAP_FORMAT_TEXT_V1 :: c.int(1)
@(private)
XKB_KEYMAP_COMPILE_NO_FLAGS :: c.int(0)
@(private)
XKB_STATE_MODS_EFFECTIVE :: c.int(1 << 3)

@(private)
BTN_LEFT :: u32(0x110)
@(private)
BTN_RIGHT :: u32(0x111)
@(private)
BTN_MIDDLE :: u32(0x112)
@(private)
BTN_SIDE :: u32(0x113)
@(private)
BTN_EXTRA :: u32(0x114)

@(private)
MAX_OUTPUTS :: 16
@(private)
SHM_SLOTS :: 3
@(private)
DRAG_DOUBLE_CLICK_MS :: u32(400)
@(private)
DRAG_DOUBLE_CLICK_DIST :: f32(5.0)

@(private)
Shm_Buffer :: struct {
	fd:        linux.Fd,
	data:      rawptr,
	byte_size: uint,
	width:     i32,
	height:    i32,
	format:    u32,
	pool:      rawptr,
	buffer:    rawptr,
	busy:      bool,
	in_use:    bool,
}

@(private)
Backend_Window :: struct {
	wl_surface:         rawptr,
	xdg_surface:        rawptr,
	xdg_toplevel:       rawptr,
	xdg_decoration:     rawptr,
	frac_scale:         rawptr,
	viewport:           rawptr,
	frame_cb:           rawptr,
	// The toplevel's first configure is acked: a buffer may be attached.
	configured:         bool,
	// Kept to give the toplevel again when a hidden window is shown.
	title:              [dynamic]u8,
	app_id:             [dynamic]u8,
	pending_w:          i32,
	pending_h:          i32,
	pending_maximized:  bool,
	pending_fullscreen: bool,
	opaque_w:           i32,
	opaque_h:           i32,
	shm_slots:          [SHM_SLOTS]Shm_Buffer,
	current_output:     rawptr,
	cursor:             Cursor,
	chrome_cursor_active: bool,
}

@(private)
Wl_Output_Info :: struct {
	active:      bool,
	name:        u32,
	proxy:       rawptr,
	scale:       i32,
	refresh_mhz: i32,
}

@(private)
Wayland_State :: struct {
	display:              rawptr,
	registry:             rawptr,
	compositor:           rawptr,
	shm:                  rawptr,
	has_xbgr8888:         bool,
	has_abgr8888:         bool,
	xdg_wm_base:          rawptr,
	seat:                 rawptr,
	pointer:              rawptr,
	keyboard:             rawptr,
	decoration_mgr:       rawptr,
	frac_scale_mgr:       rawptr,
	cursor_shape_mgr:     rawptr,
	cursor_shape_dev:     rawptr,
	viewporter:           rawptr,
	data_dev_mgr:         rawptr,
	data_dev:             rawptr,
	text_input_mgr:       rawptr,
	text_input:           rawptr,

	xkb_ctx:              rawptr,
	xkb_keymap:           rawptr,
	xkb_state:            rawptr,
	xkb_compose_table:    rawptr,
	xkb_compose_state:    rawptr,
	mods:                 Modifiers,
	mod_key_count:        [Modifier]u8,

	repeat_rate:          i32,
	repeat_delay_ms:      i32,
	repeat_active:        bool,
	repeat_win:           Window,
	repeat_code:          u32,
	repeat_key:           Key,
	repeat_next:          time.Tick,

	pointer_win:          Window,
	keyboard_win:         Window,
	pointer_x:            f32,
	pointer_y:            f32,
	last_pointer_serial:  u32,
	last_input_serial:    u32,
	last_cursor_shape:    u32,
	// The compositor is gone: every window was told to close, and nothing
	// more comes from the display.
	lost:                 bool,
	scroll_dx:            f32,
	scroll_dy:            f32,
	scroll_v120_x:        bool,
	scroll_v120_y:        bool,
	scroll_pending:       bool,
	last_drag_click_win:  Window,
	last_drag_click_time: u32,
	last_drag_click_x:    f32,
	last_drag_click_y:    f32,
	has_last_drag_click:  bool,

	pending_offer:              rawptr,
	pending_offer_mime:         [64]u8,
	pending_offer_len:          int,
	pending_offer_has_uri_list: bool,
	current_offer:              rawptr,
	current_offer_mime:         [64]u8,
	current_offer_len:          int,
	dnd_offer:                  rawptr,
	dnd_win:                    Window,
	dnd_x:                      f32,
	dnd_y:                      f32,
	dnd_serial:                 u32,
	dnd_action:                 u32,
	dnd_has_uri_list:           bool,
	own_source:                 rawptr,
	clipboard_buf:              []u8,
	ti_win:                     Window,
	ti_pending_commit:          [dynamic]u8,
	ti_commit_serial:           u32,
	wake_fd:                    linux.Fd,
	wake_open:                  bool,

	outputs:              [MAX_OUTPUTS]Wl_Output_Info,
}

@(private)
g_wl_state: Wayland_State

// Wake fd following Linux eventfd(2) + poll(2): wakes poll() cleanly from any thread.
@(private)
ensure_wake_fd :: proc() {
	if g_wl_state.wake_open {
		return
	}
	fd, err := linux.eventfd(0, {.CLOEXEC, .NONBLOCK})
	if err == .NONE {
		g_wl_state.wake_fd = fd
		g_wl_state.wake_open = true
	}
}

@(private)
close_wake_fd :: proc() {
	if g_wl_state.wake_open {
		_ = linux.close(g_wl_state.wake_fd)
		g_wl_state.wake_fd = 0
		g_wl_state.wake_open = false
	}
}

@(private)
drain_wake_fd :: proc() -> bool {
	if !g_wl_state.wake_open {
		return false
	}
	drained := false
	for {
		val: u64
		n, err := linux.read(g_wl_state.wake_fd, mem.ptr_to_bytes(&val))
		if n == size_of(val) {
			drained = true
			continue
		}
		if err == .EINTR {
			continue
		}
		break
	}
	return drained
}

@(private)
backend_wake :: proc() {
	if !g_wl_state.wake_open {
		return
	}
	val := u64(1)
	_, _ = linux.write(g_wl_state.wake_fd, mem.ptr_to_bytes(&val))
}

@(private)
wl_add_dispatcher :: proc(proxy: rawptr, fn: Wl_Dispatcher_Proc, user_data: rawptr) {
	// wl_proxy_add_dispatcher delivers its 3rd arg (dispatcher_data) as the
	// first parameter to fn; pass user_data in both slots so both paths match.
	g_wl.proxy_add_dispatcher(proxy, fn, user_data, user_data)
}

@(private)
cstr_from_buf :: proc(s: string, buf: []u8) -> (cstring, bool) {
	if len(s) + 1 > len(buf) {
		return nil, false
	}
	mem.copy(raw_data(buf), raw_data(s), len(s))
	buf[len(s)] = 0
	return cstring(raw_data(buf)), true
}

@(private)
slot_for_surface :: proc(surface: rawptr) -> ^Window_Slot {
	if surface == nil {
		return nil
	}
	for i := 1; i < MAX_WINDOWS; i += 1 {
		if g_windows[i].active && g_windows[i].backend.wl_surface == surface {
			return &g_windows[i]
		}
	}
	return nil
}

@(private)
find_output :: proc(proxy: rawptr) -> ^Wl_Output_Info {
	for i := 0; i < MAX_OUTPUTS; i += 1 {
		if g_wl_state.outputs[i].active && g_wl_state.outputs[i].proxy == proxy {
			return &g_wl_state.outputs[i]
		}
	}
	return nil
}

@(private)
refresh_window_from_output :: proc(slot: ^Window_Slot, output_proxy: rawptr) {
	out := find_output(output_proxy)
	if out == nil {
		return
	}
	if out.refresh_mhz > 0 {
		slot.refresh_hz = f32(out.refresh_mhz) / 1000.0
	}
	if slot.backend.frac_scale == nil && out.scale > 0 {
		new_scale := f32(out.scale)
		if new_scale != slot.scale {
			slot.scale = new_scale
			slot.pixel_width, slot.pixel_height = compute_pixel_size(slot.width, slot.height, slot.scale)
			push_event(Event{
				kind         = .Scale_Change,
				window       = handle_for_slot(slot),
				width        = slot.width,
				height       = slot.height,
				pixel_width  = slot.pixel_width,
				pixel_height = slot.pixel_height,
				scale        = slot.scale,
			})
		}
	}
}

@(private)
set_cursor_shape_internal :: proc(shape: u32) {
	if g_wl_state.cursor_shape_dev == nil || g_wl_state.last_pointer_serial == 0 {
		return
	}
	if g_wl_state.last_cursor_shape == shape {
		return
	}
	args := [2]Wl_Argument{
		{u = g_wl_state.last_pointer_serial},
		{u = shape},
	}
	wl_call(g_wl_state.cursor_shape_dev, 1, args[:]) // set_shape
	g_wl_state.last_cursor_shape = shape
}

// Shows the cursor the pointer has where it is over `slot`: its resize
// border's where the window draws its own border, else the one the app set.
@(private)
apply_pointer_cursor :: proc(slot: ^Window_Slot) {
	b := &slot.backend
	if (.Borderless in slot.flags) && !slot.fullscreen {
		ht := eval_hit_test(slot, g_wl_state.pointer_x, g_wl_state.pointer_y)
		if ht != .Normal && ht != .Draggable {
			set_cursor_shape_internal(cursor_to_wp_shape(hit_test_to_cursor(ht)))
			b.chrome_cursor_active = true
			return
		}
	}
	set_cursor_shape_internal(cursor_to_wp_shape(b.cursor))
	b.chrome_cursor_active = false
}

@(private)
emit_key_text :: proc(w: Window, code: u32) {
	key := evdev_to_key(code)
	if (key == .Enter || key == .Numpad_Enter) && !(.Ctrl in g_wl_state.mods) && !(.Super in g_wl_state.mods) {
		if g_xkb.has_compose && g_wl_state.xkb_compose_state != nil {
			g_xkb.compose_state_reset(g_wl_state.xkb_compose_state)
		}
		push_text_events(w, "\n", g_wl_state.mods, false)
		return
	}
	// A shortcut, not text. Alt stays: AltGr characters are typed with it.
	if g_wl_state.xkb_state == nil || .Ctrl in g_wl_state.mods || .Super in g_wl_state.mods {
		return
	}
	if g_xkb.has_compose && g_wl_state.xkb_compose_state != nil {
		sym := g_xkb.state_key_get_one_sym(g_wl_state.xkb_state, code + 8)
		if g_xkb.compose_state_feed(g_wl_state.xkb_compose_state, sym) == XKB_COMPOSE_FEED_ACCEPTED {
			switch g_xkb.compose_state_get_status(g_wl_state.xkb_compose_state) {
			case XKB_COMPOSE_COMPOSING:
				return
			case XKB_COMPOSE_CANCELLED:
				g_xkb.compose_state_reset(g_wl_state.xkb_compose_state)
				return
			case XKB_COMPOSE_COMPOSED:
				cbuf: [128]u8
				cn := g_xkb.compose_state_get_utf8(g_wl_state.xkb_compose_state, &cbuf[0], c.size_t(len(cbuf)))
				g_xkb.compose_state_reset(g_wl_state.xkb_compose_state)
				if cn > 0 && int(cn) < len(cbuf) {
					b0 := cbuf[0]
					if b0 >= 0x20 && b0 != 0x7F {
						push_text_events(w, string(cbuf[:cn]), g_wl_state.mods, true)
					}
				}
				return
			case XKB_COMPOSE_NOTHING:
			}
		}
	}
	buf: [64]u8
	n := g_xkb.state_key_get_utf8(g_wl_state.xkb_state, code + 8, &buf[0], c.size_t(len(buf)))
	if n > 0 && int(n) < len(buf) {
		b0 := buf[0]
		if b0 >= 0x20 && b0 != 0x7F {
			push_text_events(w, string(buf[:n]), g_wl_state.mods, false)
		}
	}
}

@(private)
service_key_repeat :: proc() {
	if !g_wl_state.repeat_active || g_wl_state.repeat_rate <= 0 {
		return
	}
	if g_wl_state.keyboard_win != g_wl_state.repeat_win || g_wl_state.repeat_win == 0 {
		g_wl_state.repeat_active = false
		return
	}
	interval := time.Duration(1_000_000_000 / i64(g_wl_state.repeat_rate))
	now := time.tick_now()
	fired := 0
	for g_wl_state.repeat_active && fired < 4 {
		if time.tick_diff(g_wl_state.repeat_next, now) < 0 {
			break
		}
		push_event(Event{
			kind       = .Key_Down,
			window     = g_wl_state.repeat_win,
			key        = g_wl_state.repeat_key,
			layout_key = wayland_layout_key(g_wl_state.repeat_code, g_wl_state.repeat_key),
			mods       = g_wl_state.mods,
			repeat     = true,
		})
		emit_key_text(g_wl_state.repeat_win, g_wl_state.repeat_code)
		g_wl_state.repeat_next = time.tick_add(g_wl_state.repeat_next, interval)
		fired += 1
	}
	if fired == 4 && time.tick_diff(g_wl_state.repeat_next, now) >= 0 {
		g_wl_state.repeat_next = time.tick_add(now, interval)
	}
}

@(private)
repeat_timeout_ms :: proc(requested: i32) -> i32 {
	if !g_wl_state.repeat_active || g_wl_state.repeat_rate <= 0 {
		return requested
	}
	rem_ns := time.tick_diff(time.tick_now(), g_wl_state.repeat_next)
	rem_ms := i32(0)
	if rem_ns > 0 {
		rem_ms = max(i32((i64(rem_ns) + 999_999) / 1_000_000), 1)
	}
	if requested < 0 {
		return rem_ms
	}
	return min(requested, rem_ms)
}

@(private)
write_all_nosigpipe :: proc(fd: linux.Fd, data: []u8) {
	pipe_bit := u32(linux.Signal.SIGPIPE) - 1
	pipe_set: linux.Sig_Set
	pipe_set[0] = uint(1) << pipe_bit
	old_set: linux.Sig_Set
	masked := linux.rt_sigprocmask(.SIG_BLOCK, &pipe_set, &old_set) == .NONE
	was_blocked := (old_set[0] & (uint(1) << pipe_bit)) != 0

	deadline := time.tick_add(time.tick_now(), 250 * time.Millisecond)
	rem := data
	for len(rem) > 0 {
		rem_ns := time.tick_diff(time.tick_now(), deadline)
		if rem_ns <= 0 {
			break
		}
		wait_ms := max(i32((i64(rem_ns) + 999_999) / 1_000_000), 1)
		pfd := [1]linux.Poll_Fd{{fd = fd, events = {.OUT}}}
		rc, perr := linux.poll(pfd[:], wait_ms)
		if perr != .NONE || rc <= 0 {
			break
		}
		if (.ERR in pfd[0].revents) || (.HUP in pfd[0].revents) || !(.OUT in pfd[0].revents) {
			break
		}
		chunk := min(len(rem), 4096)
		n, err := linux.write(fd, rem[:chunk])
		if err != .NONE || n <= 0 {
			break
		}
		rem = rem[n:]
	}

	if masked {
		if !was_blocked {
			info: linux.Sig_Info
			zero_ts: linux.Time_Spec
			_, _ = linux.rt_sigtimedwait(&pipe_set, &info, &zero_ts)
		}
		_ = linux.rt_sigprocmask(.SIG_SETMASK, &old_set, nil)
	}
}

@(private)
shm_dispatch :: proc "c" (user_data, target: rawptr, opcode: u32, msg: ^Wl_Message, args: [^]Wl_Argument) -> c.int {
	if opcode == 0 { // format(format)
		fmt := args[0].u
		if fmt == WL_SHM_FORMAT_XBGR8888 {
			g_wl_state.has_xbgr8888 = true
		} else if fmt == WL_SHM_FORMAT_ABGR8888 {
			g_wl_state.has_abgr8888 = true
		}
	}
	return 0
}

@(private)
chosen_shm_format :: proc() -> u32 {
	if g_wl_state.has_xbgr8888 {
		return WL_SHM_FORMAT_XBGR8888
	}
	if g_wl_state.has_abgr8888 {
		return WL_SHM_FORMAT_ABGR8888
	}
	return WL_SHM_FORMAT_XRGB8888
}

@(private)
registry_dispatch :: proc "c" (user_data, target: rawptr, opcode: u32, msg: ^Wl_Message, args: [^]Wl_Argument) -> c.int {
	context = runtime.default_context()
	switch opcode {
	case 0: // global(name, interface, version)
		name := args[0].u
		iface_name := string(args[1].s)
		ver := args[2].u
		switch iface_name {
		case "wl_compositor":
			g_wl_state.compositor = wl_registry_bind(target, name, g_wl.wl_compositor_interface, 6, ver)
		case "wl_shm":
			g_wl_state.shm = wl_registry_bind(target, name, g_wl.wl_shm_interface, 1, ver)
			if g_wl_state.shm != nil {
				wl_add_dispatcher(g_wl_state.shm, shm_dispatch, nil)
			}
		case "xdg_wm_base":
			g_wl_state.xdg_wm_base = wl_registry_bind(target, name, &g_xdg_wm_base_interface, 5, ver)
			wl_add_dispatcher(g_wl_state.xdg_wm_base, wm_base_dispatch, nil)
		case "wl_seat":
			g_wl_state.seat = wl_registry_bind(target, name, g_wl.wl_seat_interface, 10, ver)
			wl_add_dispatcher(g_wl_state.seat, seat_dispatch, nil)
		case "wl_output":
			for i := 0; i < MAX_OUTPUTS; i += 1 {
				if !g_wl_state.outputs[i].active {
					p := wl_registry_bind(target, name, g_wl.wl_output_interface, 4, ver)
					g_wl_state.outputs[i] = Wl_Output_Info{active = true, name = name, proxy = p, scale = 1}
					wl_add_dispatcher(p, output_dispatch, &g_wl_state.outputs[i])
					break
				}
			}
		case "wl_data_device_manager":
			g_wl_state.data_dev_mgr = wl_registry_bind(target, name, g_wl.wl_data_device_manager_interface, 3, ver)
		case "zxdg_decoration_manager_v1":
			g_wl_state.decoration_mgr = wl_registry_bind(target, name, &g_zxdg_decoration_manager_interface, 1, ver)
		case "wp_fractional_scale_manager_v1":
			g_wl_state.frac_scale_mgr = wl_registry_bind(target, name, &g_wp_fractional_scale_manager_interface, 1, ver)
		case "wp_cursor_shape_manager_v1":
			g_wl_state.cursor_shape_mgr = wl_registry_bind(target, name, &g_wp_cursor_shape_manager_interface, 1, ver)
		case "wp_viewporter":
			g_wl_state.viewporter = wl_registry_bind(target, name, &g_wp_viewporter_interface, 1, ver)
		case "zwp_text_input_manager_v3":
			g_wl_state.text_input_mgr = wl_registry_bind(target, name, &g_zwp_text_input_manager_v3_interface, 1, ver)
		}
	case 1: // global_remove(name)
		name := args[0].u
		for i := 0; i < MAX_OUTPUTS; i += 1 {
			if g_wl_state.outputs[i].active && g_wl_state.outputs[i].name == name {
				if g_wl_state.outputs[i].proxy != nil {
					g_wl.proxy_destroy(g_wl_state.outputs[i].proxy)
				}
				g_wl_state.outputs[i] = {}
			}
		}
	}
	return 0
}

@(private)
wm_base_dispatch :: proc "c" (user_data, target: rawptr, opcode: u32, msg: ^Wl_Message, args: [^]Wl_Argument) -> c.int {
	context = runtime.default_context()
	if opcode == 0 { // ping(serial)
		pong_args := [1]Wl_Argument{{u = args[0].u}}
		wl_call(target, 3, pong_args[:]) // pong
	}
	return 0
}

@(private)
output_dispatch :: proc "c" (user_data, target: rawptr, opcode: u32, msg: ^Wl_Message, args: [^]Wl_Argument) -> c.int {
	context = runtime.default_context()
	out := (^Wl_Output_Info)(user_data)
	if out == nil {
		return 0
	}
	switch opcode {
	case 1: // mode(flags, width, height, refresh)
		if (args[0].u & 0x1) != 0 { // current mode
			out.refresh_mhz = args[3].i
		}
	case 2: // done
		for i := 1; i < MAX_WINDOWS; i += 1 {
			if g_windows[i].active && g_windows[i].backend.current_output == target {
				refresh_window_from_output(&g_windows[i], target)
			}
		}
	case 3: // scale(factor)
		if args[0].i > 0 {
			out.scale = args[0].i
		}
	}
	return 0
}

@(private)
seat_dispatch :: proc "c" (user_data, target: rawptr, opcode: u32, msg: ^Wl_Message, args: [^]Wl_Argument) -> c.int {
	context = runtime.default_context()
	if opcode != 0 {
		return 0
	}
	caps := args[0].u
	if (caps & WL_SEAT_CAPABILITY_POINTER) != 0 && g_wl_state.pointer == nil {
		p_args := [1]Wl_Argument{{n = 0}}
		g_wl_state.pointer = wl_call(target, 0, p_args[:], g_wl.wl_pointer_interface)
		if g_wl_state.pointer != nil {
			wl_add_dispatcher(g_wl_state.pointer, pointer_dispatch, nil)
			if g_wl_state.cursor_shape_mgr != nil && g_wl_state.cursor_shape_dev == nil {
				c_args := [2]Wl_Argument{{n = 0}, {o = g_wl_state.pointer}}
				g_wl_state.cursor_shape_dev = wl_call(g_wl_state.cursor_shape_mgr, 1, c_args[:], &g_wp_cursor_shape_device_interface)
			}
		}
	} else if (caps & WL_SEAT_CAPABILITY_POINTER) == 0 && g_wl_state.pointer != nil {
		if g_wl_state.cursor_shape_dev != nil {
			wl_call(g_wl_state.cursor_shape_dev, 0, nil, nil, WL_MARSHAL_FLAG_DESTROY)
			g_wl_state.cursor_shape_dev = nil
		}
		g_wl.proxy_destroy(g_wl_state.pointer)
		g_wl_state.pointer = nil
	}

	if (caps & WL_SEAT_CAPABILITY_KEYBOARD) != 0 && g_wl_state.keyboard == nil {
		k_args := [1]Wl_Argument{{n = 0}}
		g_wl_state.keyboard = wl_call(target, 1, k_args[:], g_wl.wl_keyboard_interface)
		if g_wl_state.keyboard != nil {
			wl_add_dispatcher(g_wl_state.keyboard, keyboard_dispatch, nil)
		}
	} else if (caps & WL_SEAT_CAPABILITY_KEYBOARD) == 0 && g_wl_state.keyboard != nil {
		g_wl_state.repeat_active = false
		g_wl.proxy_destroy(g_wl_state.keyboard)
		g_wl_state.keyboard = nil
	}
	return 0
}

@(private)
flush_pending_scroll :: proc() {
	if !g_wl_state.scroll_pending || g_wl_state.pointer_win == 0 {
		g_wl_state.scroll_dx = 0
		g_wl_state.scroll_dy = 0
		g_wl_state.scroll_v120_x = false
		g_wl_state.scroll_v120_y = false
		g_wl_state.scroll_pending = false
		return
	}
	push_event(Event{
		kind   = .Scroll,
		window = g_wl_state.pointer_win,
		x      = g_wl_state.pointer_x,
		y      = g_wl_state.pointer_y,
		dx     = g_wl_state.scroll_dx,
		dy     = g_wl_state.scroll_dy,
		mods   = g_wl_state.mods,
	})
	g_wl_state.scroll_dx = 0
	g_wl_state.scroll_dy = 0
	g_wl_state.scroll_v120_x = false
	g_wl_state.scroll_v120_y = false
	g_wl_state.scroll_pending = false
}

@(private)
pointer_dispatch :: proc "c" (user_data, target: rawptr, opcode: u32, msg: ^Wl_Message, args: [^]Wl_Argument) -> c.int {
	context = runtime.default_context()
	switch opcode {
	case 0: // enter(serial, surface, x, y)
		slot := slot_for_surface(args[1].o)
		g_wl_state.last_pointer_serial = args[0].u
		g_wl_state.last_input_serial = args[0].u
		g_wl_state.last_cursor_shape = 0
		if slot != nil {
			g_wl_state.pointer_win = handle_for_slot(slot)
			g_wl_state.pointer_x = f32(args[2].f) / 256.0
			g_wl_state.pointer_y = f32(args[3].f) / 256.0
			apply_pointer_cursor(slot)
			push_event(Event{
				kind   = .Mouse_Enter,
				window = g_wl_state.pointer_win,
				x      = g_wl_state.pointer_x,
				y      = g_wl_state.pointer_y,
				mods   = g_wl_state.mods,
			})
		}
	case 1: // leave(serial, surface)
		flush_pending_scroll()
		g_wl_state.has_last_drag_click = false
		slot := slot_for_surface(args[1].o)
		if slot != nil {
			w := handle_for_slot(slot)
			push_event(Event{
				kind   = .Mouse_Leave,
				window = w,
				x      = g_wl_state.pointer_x,
				y      = g_wl_state.pointer_y,
				mods   = g_wl_state.mods,
			})
			if g_wl_state.pointer_win == w {
				g_wl_state.pointer_win = 0
			}
		}
	case 2: // motion(time, x, y)
		g_wl_state.pointer_x = f32(args[1].f) / 256.0
		g_wl_state.pointer_y = f32(args[2].f) / 256.0
		slot := resolve_slot(g_wl_state.pointer_win)
		if slot != nil {
			apply_pointer_cursor(slot)
			push_event(Event{
				kind   = .Mouse_Move,
				window = g_wl_state.pointer_win,
				x      = g_wl_state.pointer_x,
				y      = g_wl_state.pointer_y,
				mods   = g_wl_state.mods,
			})
		}
	case 3: // button(serial, time, button, state)
		serial := args[0].u
		btn_code := args[2].u
		pressed := args[3].u == WL_POINTER_BUTTON_STATE_PRESSED
		g_wl_state.last_input_serial = serial
		slot := resolve_slot(g_wl_state.pointer_win)
		if slot == nil {
			return 0
		}
		if pressed && btn_code == BTN_LEFT && (.Borderless in slot.flags) && !slot.fullscreen && g_wl_state.seat != nil {
			ht := eval_hit_test(slot, g_wl_state.pointer_x, g_wl_state.pointer_y)
			if ht == .Draggable {
				w := g_wl_state.pointer_win
				click_time := args[1].u
				is_double := g_wl_state.has_last_drag_click &&
					g_wl_state.last_drag_click_win == w &&
					(click_time - g_wl_state.last_drag_click_time) <= DRAG_DOUBLE_CLICK_MS &&
					abs(g_wl_state.pointer_x - g_wl_state.last_drag_click_x) <= DRAG_DOUBLE_CLICK_DIST &&
					abs(g_wl_state.pointer_y - g_wl_state.last_drag_click_y) <= DRAG_DOUBLE_CLICK_DIST
				if is_double {
					g_wl_state.has_last_drag_click = false
					if .Resizable in slot.flags {
						backend_set_maximized(slot, !slot.maximized)
					}
					return 0
				}
				g_wl_state.has_last_drag_click = true
				g_wl_state.last_drag_click_win = w
				g_wl_state.last_drag_click_time = click_time
				g_wl_state.last_drag_click_x = g_wl_state.pointer_x
				g_wl_state.last_drag_click_y = g_wl_state.pointer_y
				if slot.backend.xdg_toplevel != nil {
					move_args := [2]Wl_Argument{{o = g_wl_state.seat}, {u = serial}}
					wl_call(slot.backend.xdg_toplevel, 5, move_args[:]) // move
				}
				return 0
			} else if ht != .Normal {
				g_wl_state.has_last_drag_click = false
				edge := hit_test_to_xdg_edge(ht)
				if edge != 0 && slot.backend.xdg_toplevel != nil {
					res_args := [3]Wl_Argument{{o = g_wl_state.seat}, {u = serial}, {u = edge}}
					wl_call(slot.backend.xdg_toplevel, 6, res_args[:]) // resize
					return 0
				}
			}
		}
		if pressed {
			g_wl_state.has_last_drag_click = false
		}

		btn: Mouse_Button
		switch btn_code {
		case BTN_LEFT:   btn = .Left
		case BTN_RIGHT:  btn = .Right
		case BTN_MIDDLE: btn = .Middle
		case BTN_SIDE:   btn = .Back
		case BTN_EXTRA:  btn = .Forward
		case:            return 0
		}
		push_event(Event{
			kind   = pressed ? .Mouse_Down : .Mouse_Up,
			window = g_wl_state.pointer_win,
			x      = g_wl_state.pointer_x,
			y      = g_wl_state.pointer_y,
			button = btn,
			mods   = g_wl_state.mods,
		})
	case 4: // axis(time, axis, value)
		if g_wl_state.pointer_win == 0 {
			return 0
		}
		val := f32(args[2].f) / 256.0
		if args[1].u == 0 {
			if !g_wl_state.scroll_v120_y {
				g_wl_state.scroll_dy += val / 10.0
				g_wl_state.scroll_pending = true
			}
		} else {
			if !g_wl_state.scroll_v120_x {
				g_wl_state.scroll_dx += val / 10.0
				g_wl_state.scroll_pending = true
			}
		}
		if g_wl.proxy_get_version(target) < 5 {
			flush_pending_scroll()
		}
	case 5: // frame
		flush_pending_scroll()
	case 9: // axis_value120(axis, value120)
		if g_wl_state.pointer_win == 0 {
			return 0
		}
		detents := f32(args[1].i) / 120.0
		if args[0].u == 0 {
			g_wl_state.scroll_dy += detents
			g_wl_state.scroll_v120_y = true
		} else {
			g_wl_state.scroll_dx += detents
			g_wl_state.scroll_v120_x = true
		}
		g_wl_state.scroll_pending = true
	}
	return 0
}

@(private)
wayland_keysym_to_modifier :: proc(sym: u32) -> (Modifier, bool) {
	switch sym {
	case XKB_KEY_Shift_L, XKB_KEY_Shift_R:     return .Shift, true
	case XKB_KEY_Control_L, XKB_KEY_Control_R: return .Ctrl, true
	case XKB_KEY_Alt_L, XKB_KEY_Alt_R,
	     XKB_KEY_Meta_L, XKB_KEY_Meta_R:      return .Alt, true
	case XKB_KEY_Super_L, XKB_KEY_Super_R:     return .Super, true
	case XKB_KEY_Caps_Lock:                   return .Caps_Lock, true
	}
	return .Shift, false
}

@(private)
wayland_key_to_modifier :: proc(key: Key) -> (Modifier, bool) {
	#partial switch key {
	case .Left_Shift, .Right_Shift: return .Shift, true
	case .Left_Ctrl, .Right_Ctrl:   return .Ctrl, true
	case .Left_Alt, .Right_Alt:     return .Alt, true
	case .Left_Super, .Right_Super: return .Super, true
	case .Caps_Lock:                return .Caps_Lock, true
	}
	return .Shift, false
}

@(private)
wayland_effective_key_modifier :: proc(code: u32, key: Key) -> (Modifier, bool) {
	if g_wl_state.xkb_state != nil && g_xkb.state_key_get_one_sym != nil {
		sym := g_xkb.state_key_get_one_sym(g_wl_state.xkb_state, code + 8)
		if sym != 0 {
			return wayland_keysym_to_modifier(sym)
		}
	}
	return wayland_key_to_modifier(key)
}

@(private)
wayland_layout_key_from_xkb :: proc(keymap, state: rawptr, code: u32, fallback: Key) -> Key {
	if keymap == nil || state == nil || is_numpad_key(fallback) {
		return fallback
	}
	if g_xkb.state_key_get_layout == nil || g_xkb.keymap_key_get_syms_by_level == nil {
		return fallback
	}
	layout := g_xkb.state_key_get_layout(state, code + 8)
	syms: ^u32
	n := g_xkb.keymap_key_get_syms_by_level(keymap, code + 8, layout, 0, &syms)
	if n == 1 && syms != nil && syms^ >= 0x20 && syms^ <= 0x7E {
		return layout_char_to_key(rune(syms^), fallback)
	}
	return fallback
}

@(private)
wayland_layout_key :: proc(code: u32, fallback: Key) -> Key {
	return wayland_layout_key_from_xkb(g_wl_state.xkb_keymap, g_wl_state.xkb_state, code, fallback)
}

@(private)
wayland_apply_key_mod :: proc(mods: ^Modifiers, counts: ^[Modifier]u8, mod: Modifier, pressed, repeat, was_held: bool) {
	if mod == .Caps_Lock {
		if pressed && !repeat {
			mods^ ~= {.Caps_Lock}
		}
		return
	}
	if pressed {
		if !repeat && !was_held && counts[mod] < max(u8) {
			counts[mod] += 1
		}
		mods^ += {mod}
	} else {
		if was_held && counts[mod] > 0 {
			counts[mod] -= 1
		}
		if counts[mod] == 0 {
			mods^ -= {mod}
		}
	}
}

@(private)
update_cached_mods :: proc() {
	if g_wl_state.xkb_state == nil {
		g_wl_state.mods = {}
		return
	}
	m: Modifiers
	if g_xkb.state_mod_name_is_active(g_wl_state.xkb_state, "Shift", XKB_STATE_MODS_EFFECTIVE) > 0 {
		m += {.Shift}
	}
	if g_xkb.state_mod_name_is_active(g_wl_state.xkb_state, "Control", XKB_STATE_MODS_EFFECTIVE) > 0 {
		m += {.Ctrl}
	}
	if g_xkb.state_mod_name_is_active(g_wl_state.xkb_state, "Mod1", XKB_STATE_MODS_EFFECTIVE) > 0 {
		m += {.Alt}
	}
	if g_xkb.state_mod_name_is_active(g_wl_state.xkb_state, "Mod4", XKB_STATE_MODS_EFFECTIVE) > 0 {
		m += {.Super}
	}
	if g_xkb.state_mod_name_is_active(g_wl_state.xkb_state, "Lock", XKB_STATE_MODS_EFFECTIVE) > 0 {
		m += {.Caps_Lock}
	}
	g_wl_state.mods = m
}

@(private)
keyboard_dispatch :: proc "c" (user_data, target: rawptr, opcode: u32, msg: ^Wl_Message, args: [^]Wl_Argument) -> c.int {
	context = runtime.default_context()
	switch opcode {
	case 0: // keymap(format, fd, size)
		format := args[0].u
		fd := linux.Fd(args[1].h)
		sz := uint(args[2].u)
		defer linux.close(fd)
		if format != WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1 || sz == 0 || g_wl_state.xkb_ctx == nil {
			return 0
		}
		ptr, err := linux.mmap(0, sz, {.READ}, {.PRIVATE}, fd, 0)
		if err != .NONE || ptr == nil {
			return 0
		}
		defer linux.munmap(ptr, sz)

		if g_wl_state.xkb_state != nil {
			g_xkb.state_unref(g_wl_state.xkb_state)
			g_wl_state.xkb_state = nil
		}
		if g_wl_state.xkb_keymap != nil {
			g_xkb.keymap_unref(g_wl_state.xkb_keymap)
			g_wl_state.xkb_keymap = nil
		}
		km := g_xkb.keymap_new_from_string(g_wl_state.xkb_ctx, cstring(ptr), XKB_KEYMAP_FORMAT_TEXT_V1, XKB_KEYMAP_COMPILE_NO_FLAGS)
		if km != nil {
			g_wl_state.xkb_keymap = km
			g_wl_state.xkb_state = g_xkb.state_new(km)
		}
	case 1: // enter(serial, surface, keys)
		g_wl_state.last_input_serial = args[0].u
		slot := slot_for_surface(args[1].o)
		if slot != nil {
			g_wl_state.keyboard_win = handle_for_slot(slot)
			slot_clear_held_keys(slot)
			g_wl_state.mod_key_count = {}
			enter_mods: Modifiers
			if arr := args[2].a; arr != nil && arr.data != nil && arr.size >= size_of(u32) {
				count := int(arr.size) / size_of(u32)
				codes := ([^]u32)(arr.data)[:count]
				for code in codes {
					k := evdev_to_key(code)
					slot_key_down(slot, k)
					if mod, ok := wayland_effective_key_modifier(code, k); ok && mod != .Caps_Lock {
						if g_wl_state.mod_key_count[mod] < max(u8) {
							g_wl_state.mod_key_count[mod] += 1
						}
						enter_mods += {mod}
					}
				}
			}
			g_wl_state.mods |= enter_mods
			focus_mods := g_wl_state.mods | mods_from_held_keys(slot.held_keys)
			g_wl_state.mods = focus_mods
			push_event(Event{
				kind    = .Focus,
				window  = g_wl_state.keyboard_win,
				focused = true,
				mods    = focus_mods,
			})
		}
	case 2: // leave(serial, surface)
		g_wl_state.repeat_active = false
		g_wl_state.mod_key_count = {}
		g_wl_state.mods &= {.Caps_Lock}
		if g_xkb.has_compose && g_wl_state.xkb_compose_state != nil {
			g_xkb.compose_state_reset(g_wl_state.xkb_compose_state)
		}
		slot := slot_for_surface(args[1].o)
		if slot != nil {
			slot_clear_held_keys(slot)
			w := handle_for_slot(slot)
			push_event(Event{
				kind    = .Focus,
				window  = w,
				focused = false,
			})
			if g_wl_state.keyboard_win == w {
				g_wl_state.keyboard_win = 0
			}
		}
	case 3: // key(serial, time, key, state)
		g_wl_state.last_input_serial = args[0].u
		if g_wl_state.keyboard_win == 0 {
			return 0
		}
		slot := resolve_slot(g_wl_state.keyboard_win)
		code := args[2].u
		st := args[3].u
		key := evdev_to_key(code)
		layout_key := wayland_layout_key(code, key)
		was_held := slot != nil && key != .Unknown && (key in slot.held_keys)
		mod, has_mod := wayland_effective_key_modifier(code, key)

		// wl_keyboard sends key before modifiers, so reflect this key in mods before emitting it.
		switch st {
		case WL_KEYBOARD_KEY_STATE_PRESSED:
			if has_mod {
				wayland_apply_key_mod(&g_wl_state.mods, &g_wl_state.mod_key_count, mod, true, false, was_held)
			}
			slot_key_down(slot, key)
			push_event(Event{
				kind       = .Key_Down,
				window     = g_wl_state.keyboard_win,
				key        = key,
				layout_key = layout_key,
				mods       = g_wl_state.mods,
			})
			emit_key_text(g_wl_state.keyboard_win, code)

			should_repeat := g_wl_state.repeat_rate > 0
			if should_repeat && g_wl_state.xkb_keymap != nil {
				should_repeat = g_xkb.keymap_key_repeats(g_wl_state.xkb_keymap, code + 8) != 0
			}
			if should_repeat {
				g_wl_state.repeat_active = true
				g_wl_state.repeat_win = g_wl_state.keyboard_win
				g_wl_state.repeat_code = code
				g_wl_state.repeat_key = key
				delay := max(g_wl_state.repeat_delay_ms, 50)
				g_wl_state.repeat_next = time.tick_add(time.tick_now(), time.Duration(delay) * time.Millisecond)
			}
		case WL_KEYBOARD_KEY_STATE_REPEATED:
			if has_mod {
				wayland_apply_key_mod(&g_wl_state.mods, &g_wl_state.mod_key_count, mod, true, true, was_held)
			}
			slot_key_down(slot, key)
			// Compositor sent native v10+ repeat; disable client timer for this key.
			if g_wl_state.repeat_active && g_wl_state.repeat_code == code {
				g_wl_state.repeat_active = false
			}
			push_event(Event{
				kind       = .Key_Down,
				window     = g_wl_state.keyboard_win,
				key        = key,
				layout_key = layout_key,
				mods       = g_wl_state.mods,
				repeat     = true,
			})
			emit_key_text(g_wl_state.keyboard_win, code)
		case WL_KEYBOARD_KEY_STATE_RELEASED:
			if has_mod {
				wayland_apply_key_mod(&g_wl_state.mods, &g_wl_state.mod_key_count, mod, false, false, was_held)
			}
			slot_key_up(slot, key)
			if g_wl_state.repeat_active && g_wl_state.repeat_code == code {
				g_wl_state.repeat_active = false
			}
			push_event(Event{
				kind       = .Key_Up,
				window     = g_wl_state.keyboard_win,
				key        = key,
				layout_key = layout_key,
				mods       = g_wl_state.mods,
			})
		}
	case 4: // modifiers(serial, depressed, latched, locked, group)
		if g_wl_state.xkb_state != nil {
			g_xkb.state_update_mask(g_wl_state.xkb_state, args[1].u, args[2].u, args[3].u, 0, 0, args[4].u)
			update_cached_mods()
		}
	case 5: // repeat_info(rate, delay)
		g_wl_state.repeat_rate = args[0].i
		g_wl_state.repeat_delay_ms = args[1].i
	}
	return 0
}

@(private)
clear_dnd_offer :: proc() {
	if g_wl_state.dnd_offer != nil && g_wl.loaded {
		wl_call(g_wl_state.dnd_offer, 2, nil, nil, WL_MARSHAL_FLAG_DESTROY)
	}
	g_wl_state.dnd_offer = nil
	g_wl_state.dnd_win = 0
	g_wl_state.dnd_x = 0
	g_wl_state.dnd_y = 0
	g_wl_state.dnd_serial = 0
	g_wl_state.dnd_action = 0
	g_wl_state.dnd_has_uri_list = false
}

@(private)
read_offer_pipe :: proc(offer: rawptr, mime: cstring, out: ^[dynamic]u8) -> bool {
	if offer == nil || g_wl_state.display == nil {
		return false
	}
	fds: [2]linux.Fd
	if linux.pipe2(&fds, {.CLOEXEC}) != .NONE {
		return false
	}
	rec_args := [2]Wl_Argument{
		{s = mime},
		{h = i32(fds[1])},
	}
	wl_call(offer, 1, rec_args[:]) // receive
	linux.close(fds[1])
	g_wl.display_flush(g_wl_state.display)

	tmp: [4096]u8
	for {
		pfd := [1]linux.Poll_Fd{{fd = fds[0], events = {.IN}}}
		rc, perr := linux.poll(pfd[:], 250)
		if perr != .NONE || rc <= 0 {
			break
		}
		n, rerr := linux.read(fds[0], tmp[:])
		if rerr != .NONE || n <= 0 {
			break
		}
		append(out, ..tmp[:n])
	}
	linux.close(fds[0])
	return true
}

@(private)
data_offer_dispatch :: proc "c" (user_data, target: rawptr, opcode: u32, msg: ^Wl_Message, args: [^]Wl_Argument) -> c.int {
	context = runtime.default_context()
	switch opcode {
	case 0: // offer(mime_type)
		if target == g_wl_state.pending_offer {
			mime := string(args[0].s)
			if mime == "text/uri-list" {
				g_wl_state.pending_offer_has_uri_list = true
			} else if mime == "text/plain;charset=utf-8" {
				mem.copy(&g_wl_state.pending_offer_mime[0], raw_data(mime), len(mime))
				g_wl_state.pending_offer_len = len(mime)
			} else if mime == "text/plain" && g_wl_state.pending_offer_len == 0 {
				mem.copy(&g_wl_state.pending_offer_mime[0], raw_data(mime), len(mime))
				g_wl_state.pending_offer_len = len(mime)
			}
		}
	case 2: // action(dnd_action)
		if target == g_wl_state.dnd_offer {
			g_wl_state.dnd_action = args[0].u
		}
	}
	return 0
}

@(private)
data_device_dispatch :: proc "c" (user_data, target: rawptr, opcode: u32, msg: ^Wl_Message, args: [^]Wl_Argument) -> c.int {
	context = runtime.default_context()
	switch opcode {
	case 0: // data_offer(id)
		offer := args[0].o
		if g_wl_state.pending_offer != nil && g_wl_state.pending_offer != g_wl_state.current_offer && g_wl_state.pending_offer != g_wl_state.dnd_offer {
			wl_call(g_wl_state.pending_offer, 2, nil, nil, WL_MARSHAL_FLAG_DESTROY)
		}
		g_wl_state.pending_offer = offer
		g_wl_state.pending_offer_len = 0
		g_wl_state.pending_offer_has_uri_list = false
		if offer != nil {
			wl_add_dispatcher(offer, data_offer_dispatch, nil)
		}
	case 1: // enter(serial, surface, x, y, id)
		offer := args[4].o
		if g_wl_state.dnd_offer != nil && g_wl_state.dnd_offer != offer {
			wl_call(g_wl_state.dnd_offer, 2, nil, nil, WL_MARSHAL_FLAG_DESTROY)
		}
		slot := slot_for_surface(args[1].o)
		g_wl_state.dnd_offer = offer
		g_wl_state.dnd_win = handle_for_slot(slot)
		g_wl_state.dnd_x = f32(args[2].f) / 256.0
		g_wl_state.dnd_y = f32(args[3].f) / 256.0
		g_wl_state.dnd_serial = args[0].u
		g_wl_state.dnd_action = 0
		if offer != nil && offer == g_wl_state.pending_offer {
			g_wl_state.dnd_has_uri_list = g_wl_state.pending_offer_has_uri_list
			g_wl_state.pending_offer = nil
			g_wl_state.pending_offer_len = 0
			g_wl_state.pending_offer_has_uri_list = false
		} else {
			g_wl_state.dnd_has_uri_list = false
		}
		if offer != nil {
			if g_wl_state.dnd_win != 0 && g_wl_state.dnd_has_uri_list {
				mime_cs: cstring = "text/uri-list"
				acc_args := [2]Wl_Argument{{u = g_wl_state.dnd_serial}, {s = mime_cs}}
				wl_call(offer, 0, acc_args[:]) // accept
				if g_wl.proxy_get_version(offer) >= 3 {
					act_args := [2]Wl_Argument{
						{u = WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY},
						{u = WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY},
					}
					wl_call(offer, 4, act_args[:]) // set_actions
				}
			} else {
				acc_args := [2]Wl_Argument{{u = g_wl_state.dnd_serial}, {s = nil}}
				wl_call(offer, 0, acc_args[:]) // accept(NULL)
			}
		}
	case 2: // leave
		clear_dnd_offer()
	case 3: // motion(time, x, y)
		g_wl_state.dnd_x = f32(args[1].f) / 256.0
		g_wl_state.dnd_y = f32(args[2].f) / 256.0
	case 4: // drop
		if g_wl_state.dnd_offer != nil && g_wl_state.dnd_has_uri_list && g_wl_state.dnd_win != 0 {
			buf: [dynamic]u8
			defer delete(buf)
			if read_offer_pipe(g_wl_state.dnd_offer, "text/uri-list", &buf) {
				if g_wl.proxy_get_version(g_wl_state.dnd_offer) >= 3 && g_wl_state.dnd_action != 0 {
					wl_call(g_wl_state.dnd_offer, 3, nil) // finish
				}
				push_drop_uri_list(g_wl_state.dnd_win, g_wl_state.dnd_x, g_wl_state.dnd_y, buf[:], g_wl_state.mods)
			}
		}
		clear_dnd_offer()
	case 5: // selection(id)
		offer := args[0].o
		if g_wl_state.current_offer != nil && g_wl_state.current_offer != offer {
			wl_call(g_wl_state.current_offer, 2, nil, nil, WL_MARSHAL_FLAG_DESTROY)
		}
		g_wl_state.current_offer = offer
		if offer != nil && offer == g_wl_state.pending_offer {
			g_wl_state.current_offer_mime = g_wl_state.pending_offer_mime
			g_wl_state.current_offer_len = g_wl_state.pending_offer_len
			g_wl_state.pending_offer = nil
			g_wl_state.pending_offer_len = 0
			g_wl_state.pending_offer_has_uri_list = false
		} else {
			g_wl_state.current_offer_len = 0
		}
	}
	return 0
}

@(private)
data_source_dispatch :: proc "c" (user_data, target: rawptr, opcode: u32, msg: ^Wl_Message, args: [^]Wl_Argument) -> c.int {
	context = runtime.default_context()
	switch opcode {
	case 1: // send(mime_type, fd)
		fd := linux.Fd(args[1].h)
		defer linux.close(fd)
		write_all_nosigpipe(fd, g_wl_state.clipboard_buf)
	case 2: // cancelled
		if target != nil {
			wl_call(target, 1, nil, nil, WL_MARSHAL_FLAG_DESTROY)
		}
		if g_wl_state.own_source == target {
			g_wl_state.own_source = nil
		}
	}
	return 0
}

@(private)
surface_dispatch :: proc "c" (user_data, target: rawptr, opcode: u32, msg: ^Wl_Message, args: [^]Wl_Argument) -> c.int {
	context = runtime.default_context()
	slot := (^Window_Slot)(user_data)
	if slot == nil || !slot.active {
		return 0
	}
	switch opcode {
	case 0: // enter(output)
		slot.backend.current_output = args[0].o
		refresh_window_from_output(slot, args[0].o)
	case 2: // preferred_buffer_scale(factor)
		if slot.backend.frac_scale == nil && args[0].i > 0 {
			new_scale := f32(args[0].i)
			if new_scale != slot.scale {
				slot.scale = new_scale
				slot.pixel_width, slot.pixel_height = compute_pixel_size(slot.width, slot.height, slot.scale)
				push_event(Event{
					kind         = .Scale_Change,
					window       = handle_for_slot(slot),
					width        = slot.width,
					height       = slot.height,
					pixel_width  = slot.pixel_width,
					pixel_height = slot.pixel_height,
					scale        = slot.scale,
				})
			}
		}
	}
	return 0
}

@(private)
frac_scale_dispatch :: proc "c" (user_data, target: rawptr, opcode: u32, msg: ^Wl_Message, args: [^]Wl_Argument) -> c.int {
	context = runtime.default_context()
	slot := (^Window_Slot)(user_data)
	if slot == nil || !slot.active {
		return 0
	}
	if opcode == 0 && args[0].u > 0 { // preferred_scale(scale_120)
		new_scale := f32(args[0].u) / 120.0
		if new_scale != slot.scale {
			slot.scale = new_scale
			slot.pixel_width, slot.pixel_height = compute_pixel_size(slot.width, slot.height, slot.scale)
			push_event(Event{
				kind         = .Scale_Change,
				window       = handle_for_slot(slot),
				width        = slot.width,
				height       = slot.height,
				pixel_width  = slot.pixel_width,
				pixel_height = slot.pixel_height,
				scale        = slot.scale,
			})
		}
	}
	return 0
}

@(private)
frame_cb_dispatch :: proc "c" (user_data, target: rawptr, opcode: u32, msg: ^Wl_Message, args: [^]Wl_Argument) -> c.int {
	context = runtime.default_context()
	if opcode == 0 { // done(callback_data)
		slot := (^Window_Slot)(user_data)
		if slot != nil && slot.active && slot.backend.frame_cb == target {
			slot.backend.frame_cb = nil
			push_event(Event{
				kind   = .Frame,
				window = handle_for_slot(slot),
			})
		}
		g_wl.proxy_destroy(target)
	}
	return 0
}

@(private)
arm_frame_callback :: proc(slot: ^Window_Slot) {
	b := &slot.backend
	if b.frame_cb != nil || slot.hidden || b.wl_surface == nil {
		return
	}
	cb_args := [1]Wl_Argument{{n = 0}}
	cb := wl_call(b.wl_surface, 3, cb_args[:], g_wl.wl_callback_interface) // frame
	if cb != nil {
		b.frame_cb = cb
		wl_add_dispatcher(cb, frame_cb_dispatch, slot)
	}
}

@(private)
xdg_surface_dispatch :: proc "c" (user_data, target: rawptr, opcode: u32, msg: ^Wl_Message, args: [^]Wl_Argument) -> c.int {
	context = runtime.default_context()
	slot := (^Window_Slot)(user_data)
	if slot == nil || !slot.active {
		return 0
	}
	if opcode == 0 { // configure(serial)
		ack := [1]Wl_Argument{{u = args[0].u}}
		wl_call(target, 4, ack[:]) // ack_configure

		new_w := slot.backend.pending_w > 0 ? slot.backend.pending_w : slot.width
		new_h := slot.backend.pending_h > 0 ? slot.backend.pending_h : slot.height
		resized := new_w != slot.width || new_h != slot.height || !slot.backend.configured

		slot.width = new_w
		slot.height = new_h
		slot.maximized = slot.backend.pending_maximized
		slot.fullscreen = slot.backend.pending_fullscreen
		slot.pixel_width, slot.pixel_height = compute_pixel_size(slot.width, slot.height, slot.scale)
		slot.backend.configured = true

		if resized {
			push_event(Event{
				kind         = .Resize,
				window       = handle_for_slot(slot),
				width        = slot.width,
				height       = slot.height,
				pixel_width  = slot.pixel_width,
				pixel_height = slot.pixel_height,
				scale        = slot.scale,
			})
		}
	}
	return 0
}

@(private)
xdg_toplevel_dispatch :: proc "c" (user_data, target: rawptr, opcode: u32, msg: ^Wl_Message, args: [^]Wl_Argument) -> c.int {
	context = runtime.default_context()
	slot := (^Window_Slot)(user_data)
	if slot == nil || !slot.active {
		return 0
	}
	switch opcode {
	case 0: // configure(width, height, states)
		slot.backend.pending_w = args[0].i
		slot.backend.pending_h = args[1].i
		max_flag := false
		fs_flag := false
		arr := args[2].a
		if arr != nil && arr.data != nil {
			states := ([^]u32)(arr.data)[:int(arr.size) / size_of(u32)]
			for s in states {
				if s == XDG_TOPLEVEL_STATE_MAXIMIZED {
					max_flag = true
				} else if s == XDG_TOPLEVEL_STATE_FULLSCREEN {
					fs_flag = true
				}
			}
		}
		slot.backend.pending_maximized = max_flag
		slot.backend.pending_fullscreen = fs_flag
	case 1: // close
		push_event(Event{
			kind   = .Close,
			window = handle_for_slot(slot),
		})
	}
	return 0
}

@(private)
buffer_dispatch :: proc "c" (user_data, target: rawptr, opcode: u32, msg: ^Wl_Message, args: [^]Wl_Argument) -> c.int {
	if opcode == 0 && user_data != nil { // release
		shm_buf := (^Shm_Buffer)(user_data)
		shm_buf.busy = false
	}
	return 0
}

@(private)
text_input_dispatch :: proc "c" (user_data, target: rawptr, opcode: u32, msg: ^Wl_Message, args: [^]Wl_Argument) -> c.int {
	context = runtime.default_context()
	switch opcode {
	case 0: // enter(surface)
		slot := slot_for_surface(args[0].o)
		g_wl_state.ti_win = handle_for_slot(slot)
		clear(&g_wl_state.ti_pending_commit)
		if g_wl_state.ti_win != 0 {
			wl_call(target, 1, nil) // enable
			wl_call(target, 7, nil) // commit
			g_wl_state.ti_commit_serial += 1
		}
	case 1: // leave(surface)
		g_wl_state.ti_win = 0
		clear(&g_wl_state.ti_pending_commit)
		wl_call(target, 2, nil) // disable
		wl_call(target, 7, nil) // commit
		g_wl_state.ti_commit_serial += 1
	case 3: // commit_string(text)
		clear(&g_wl_state.ti_pending_commit)
		if args[0].s != nil {
			s := string(args[0].s)
			if len(s) > 0 {
				append(&g_wl_state.ti_pending_commit, ..transmute([]u8)s)
			}
		}
	case 5: // done(serial)
		if len(g_wl_state.ti_pending_commit) > 0 && g_wl_state.ti_win != 0 {
			push_text_events(g_wl_state.ti_win, string(g_wl_state.ti_pending_commit[:]), g_wl_state.mods, true)
		}
		clear(&g_wl_state.ti_pending_commit)
	}
	return 0
}

@(private)
resolve_compose_locale :: proc() -> cstring {
	for name in ([3]cstring{"LC_ALL", "LC_CTYPE", "LANG"}) {
		if v := libc.getenv(name); v != nil && string(v) != "" {
			return v
		}
	}
	return "C"
}

@(private)
init_xkb_compose :: proc() {
	if !g_xkb.has_compose || g_wl_state.xkb_ctx == nil || g_wl_state.xkb_compose_state != nil {
		return
	}
	locale := resolve_compose_locale()
	table := g_xkb.compose_table_new_from_locale(g_wl_state.xkb_ctx, locale, XKB_COMPOSE_COMPILE_NO_FLAGS)
	if table == nil && locale != "C" {
		table = g_xkb.compose_table_new_from_locale(g_wl_state.xkb_ctx, "C", XKB_COMPOSE_COMPILE_NO_FLAGS)
	}
	if table != nil {
		g_wl_state.xkb_compose_table = table
		g_wl_state.xkb_compose_state = g_xkb.compose_state_new(table, XKB_COMPOSE_STATE_NO_FLAGS)
	}
}

@(private)
ensure_wayland_connected :: proc() -> Error {
	if g_wl_state.display != nil {
		return .None
	}
	if !ensure_wayland_libs() {
		return .Library_Missing
	}

	dpy := g_wl.display_connect(nil)
	if dpy == nil {
		return .Connect_Failed
	}
	g_wl_state.display = dpy
	g_wl_state.repeat_rate = 25
	g_wl_state.repeat_delay_ms = 400
	g_wl_state.xkb_ctx = g_xkb.context_new(XKB_CONTEXT_NO_FLAGS)
	init_xkb_compose()

	reg_args := [1]Wl_Argument{{n = 0}}
	g_wl_state.registry = wl_call(dpy, 1, reg_args[:], g_wl.wl_registry_interface) // get_registry
	wl_add_dispatcher(g_wl_state.registry, registry_dispatch, nil)
	g_wl.display_roundtrip(dpy)
	g_wl.display_roundtrip(dpy)

	if g_wl_state.compositor == nil || g_wl_state.shm == nil || g_wl_state.xdg_wm_base == nil {
		backend_shutdown()
		return .Unsupported
	}

	if g_wl_state.data_dev_mgr != nil && g_wl_state.seat != nil {
		dd_args := [2]Wl_Argument{{n = 0}, {o = g_wl_state.seat}}
		g_wl_state.data_dev = wl_call(g_wl_state.data_dev_mgr, 1, dd_args[:], g_wl.wl_data_device_interface)
		if g_wl_state.data_dev != nil {
			wl_add_dispatcher(g_wl_state.data_dev, data_device_dispatch, nil)
		}
	}
	if g_wl_state.text_input_mgr != nil && g_wl_state.seat != nil {
		ti_args := [2]Wl_Argument{{n = 0}, {o = g_wl_state.seat}}
		g_wl_state.text_input = wl_call(g_wl_state.text_input_mgr, 1, ti_args[:], &g_zwp_text_input_v3_interface)
		if g_wl_state.text_input != nil {
			wl_add_dispatcher(g_wl_state.text_input, text_input_dispatch, nil)
		}
	}
	ensure_wake_fd()
	ensure_theme_linux()
	return .None
}

@(private)
destroy_shm_buffer :: proc(sb: ^Shm_Buffer) {
	if sb.buffer != nil && g_wl.loaded {
		wl_call(sb.buffer, 0, nil, nil, WL_MARSHAL_FLAG_DESTROY)
	}
	if sb.pool != nil && g_wl.loaded {
		wl_call(sb.pool, 1, nil, nil, WL_MARSHAL_FLAG_DESTROY)
	}
	if sb.data != nil && sb.byte_size > 0 {
		linux.munmap(sb.data, sb.byte_size)
	}
	if sb.fd > 0 {
		linux.close(sb.fd)
	}
	sb^ = {}
}

@(private)
ensure_shm_buffer :: proc(sb: ^Shm_Buffer, width, height: i32, format: u32) -> bool {
	if sb.buffer != nil && sb.width == width && sb.height == height && sb.format == format {
		return true
	}
	destroy_shm_buffer(sb)

	stride := width * 4
	byte_size := uint(stride) * uint(height)
	fd, ferr := linux.memfd_create("oplat-shm", {.CLOEXEC})
	if ferr != .NONE || fd < 0 {
		return false
	}
	if terr := linux.ftruncate(fd, i64(byte_size)); terr != .NONE {
		linux.close(fd)
		return false
	}
	data, merr := linux.mmap(0, byte_size, {.READ, .WRITE}, {.SHARED}, fd, 0)
	if merr != .NONE || data == nil {
		linux.close(fd)
		return false
	}

	pool_args := [3]Wl_Argument{{n = 0}, {h = i32(fd)}, {i = i32(byte_size)}}
	pool := wl_call(g_wl_state.shm, 0, pool_args[:], g_wl.wl_shm_pool_interface)
	if pool == nil {
		linux.munmap(data, byte_size)
		linux.close(fd)
		return false
	}

	buf_args := [6]Wl_Argument{
		{n = 0},
		{i = 0},
		{i = width},
		{i = height},
		{i = stride},
		{u = format},
	}
	buf := wl_call(pool, 0, buf_args[:], g_wl.wl_buffer_interface)
	if buf == nil {
		wl_call(pool, 1, nil, nil, WL_MARSHAL_FLAG_DESTROY)
		linux.munmap(data, byte_size)
		linux.close(fd)
		return false
	}
	wl_add_dispatcher(buf, buffer_dispatch, sb)

	sb.fd = fd
	sb.data = data
	sb.byte_size = byte_size
	sb.width = width
	sb.height = height
	sb.format = format
	sb.pool = pool
	sb.buffer = buf
	sb.busy = false
	sb.in_use = false
	return true
}

@(private)
find_free_shm_slot :: proc(b: ^Backend_Window) -> int {
	for i := 0; i < SHM_SLOTS; i += 1 {
		if !b.shm_slots[i].busy && !b.shm_slots[i].in_use {
			return i
		}
	}
	return -1
}

@(private)
backend_open :: proc(slot: ^Window_Slot, handle: Window, desc: Desc) -> Error {
	if err := ensure_wayland_connected(); err != .None {
		return err
	}

	surf_args := [1]Wl_Argument{{n = 0}}
	wl_surf := wl_call(g_wl_state.compositor, 0, surf_args[:], g_wl.wl_surface_interface)
	if wl_surf == nil {
		return .Create_Failed
	}
	wl_add_dispatcher(wl_surf, surface_dispatch, slot)

	slot.backend.wl_surface = wl_surf

	if g_wl_state.frac_scale_mgr != nil {
		fs_args := [2]Wl_Argument{{n = 0}, {o = wl_surf}}
		fs := wl_call(g_wl_state.frac_scale_mgr, 1, fs_args[:], &g_wp_fractional_scale_interface)
		if fs != nil {
			slot.backend.frac_scale = fs
			wl_add_dispatcher(fs, frac_scale_dispatch, slot)
		}
	}

	if g_wl_state.viewporter != nil {
		vp_args := [2]Wl_Argument{{n = 0}, {o = wl_surf}}
		slot.backend.viewport = wl_call(g_wl_state.viewporter, 1, vp_args[:], &g_wp_viewport_interface)
	}

	store_cstr(&slot.backend.title, desc.title)
	store_cstr(&slot.backend.app_id, desc.app_id)
	// The state its toplevel asks for, until a configure says what it got. A
	// hidden window has no toplevel: backend_show makes it.
	slot.fullscreen = .Fullscreen in desc.flags
	if !(.Hidden in desc.flags) && !toplevel_create(slot) {
		backend_close(slot)
		return .Create_Failed
	}
	_ = handle
	return .None
}

// Keeps `s` in `buf` as a C string, for the requests that take one.
@(private)
store_cstr :: proc(buf: ^[dynamic]u8, s: string) -> cstring {
	resize(buf, len(s) + 1)
	copy(buf[:], s)
	buf[len(s)] = 0
	return cstring(raw_data(buf^))
}

// Makes the surface a toplevel and says what the window is: title, app id,
// decoration, size limits and the state the slot holds. Then the commit with
// no buffer that asks for the first configure, which is acked before this
// returns. The surface has no buffer attached: it is new, or hidden.
@(private)
toplevel_create :: proc(slot: ^Window_Slot) -> bool {
	b := &slot.backend
	xs_args := [2]Wl_Argument{{n = 0}, {o = b.wl_surface}}
	xdg_surf := wl_call(g_wl_state.xdg_wm_base, 2, xs_args[:], &g_xdg_surface_interface)
	if xdg_surf == nil {
		return false
	}
	wl_add_dispatcher(xdg_surf, xdg_surface_dispatch, slot)

	xt_args := [1]Wl_Argument{{n = 0}}
	xdg_top := wl_call(xdg_surf, 1, xt_args[:], &g_xdg_toplevel_interface)
	if xdg_top == nil {
		wl_call(xdg_surf, 0, nil, nil, WL_MARSHAL_FLAG_DESTROY)
		return false
	}
	wl_add_dispatcher(xdg_top, xdg_toplevel_dispatch, slot)
	b.xdg_surface = xdg_surf
	b.xdg_toplevel = xdg_top
	b.configured = false

	if g_wl_state.decoration_mgr != nil {
		dec_args := [2]Wl_Argument{{n = 0}, {o = xdg_top}}
		deco := wl_call(g_wl_state.decoration_mgr, 1, dec_args[:], &g_zxdg_toplevel_decoration_interface)
		if deco != nil {
			b.xdg_decoration = deco
			mode := ZXDG_TOPLEVEL_DECORATION_MODE_SERVER_SIDE
			if .Borderless in slot.flags {
				mode = ZXDG_TOPLEVEL_DECORATION_MODE_CLIENT_SIDE
			}
			m_args := [1]Wl_Argument{{u = mode}}
			wl_call(deco, 1, m_args[:]) // set_mode
		}
	}

	t_args := [1]Wl_Argument{{s = cstring(raw_data(b.title))}}
	wl_call(xdg_top, 2, t_args[:]) // set_title
	a_args := [1]Wl_Argument{{s = cstring(raw_data(b.app_id))}}
	wl_call(xdg_top, 3, a_args[:]) // set_app_id

	if !(.Resizable in slot.flags) {
		size_args := [2]Wl_Argument{{i = slot.width}, {i = slot.height}}
		wl_call(xdg_top, 8, size_args[:]) // set_min_size
		wl_call(xdg_top, 7, size_args[:]) // set_max_size
	} else if slot.min_width > 0 || slot.min_height > 0 {
		min_args := [2]Wl_Argument{{i = slot.min_width}, {i = slot.min_height}}
		wl_call(xdg_top, 8, min_args[:]) // set_min_size
	}

	if slot.maximized {
		wl_call(xdg_top, 9, nil) // set_maximized
	}
	if slot.fullscreen {
		fs_args := [1]Wl_Argument{{o = nil}}
		wl_call(xdg_top, 11, fs_args[:]) // set_fullscreen
	}

	wl_call(b.wl_surface, 6, nil) // commit
	g_wl.display_roundtrip(g_wl_state.display)
	return true
}

// Takes the toplevel role off the surface, which keeps its wl_surface and
// whatever draws on it.
@(private)
toplevel_destroy :: proc(b: ^Backend_Window) {
	if b.xdg_decoration != nil {
		wl_call(b.xdg_decoration, 0, nil, nil, WL_MARSHAL_FLAG_DESTROY)
	}
	if b.xdg_toplevel != nil {
		wl_call(b.xdg_toplevel, 0, nil, nil, WL_MARSHAL_FLAG_DESTROY)
	}
	if b.xdg_surface != nil {
		wl_call(b.xdg_surface, 0, nil, nil, WL_MARSHAL_FLAG_DESTROY)
	}
	b.xdg_decoration, b.xdg_toplevel, b.xdg_surface = nil, nil, nil
	b.configured = false
}

@(private)
backend_close :: proc(slot: ^Window_Slot) {
	b := &slot.backend
	w := handle_for_slot(slot)
	if g_wl_state.repeat_active && g_wl_state.repeat_win == w {
		g_wl_state.repeat_active = false
	}
	if g_wl_state.pointer_win == w {
		g_wl_state.pointer_win = 0
	}
	if g_wl_state.keyboard_win == w {
		g_wl_state.keyboard_win = 0
	}
	if g_wl_state.dnd_win == w {
		clear_dnd_offer()
	}
	if g_wl_state.ti_win == w {
		g_wl_state.ti_win = 0
		clear(&g_wl_state.ti_pending_commit)
	}
	if g_wl_state.last_drag_click_win == w {
		g_wl_state.has_last_drag_click = false
		g_wl_state.last_drag_click_win = 0
	}

	for i := 0; i < SHM_SLOTS; i += 1 {
		destroy_shm_buffer(&b.shm_slots[i])
	}

	if g_wl.loaded {
		if b.frame_cb != nil {
			g_wl.proxy_destroy(b.frame_cb)
		}
		if b.viewport != nil {
			wl_call(b.viewport, 0, nil, nil, WL_MARSHAL_FLAG_DESTROY)
		}
		if b.frac_scale != nil {
			wl_call(b.frac_scale, 0, nil, nil, WL_MARSHAL_FLAG_DESTROY)
		}
		toplevel_destroy(b)
		if b.wl_surface != nil {
			wl_call(b.wl_surface, 0, nil, nil, WL_MARSHAL_FLAG_DESTROY)
		}
		if g_wl_state.display != nil {
			g_wl.display_flush(g_wl_state.display)
		}
	}
	delete(b.title)
	delete(b.app_id)
	b^ = {}
}

@(private = "file")
dbus_poll_has_persistent_error :: proc(polled: []linux.Poll_Fd, get_fds: proc(out: []linux.Poll_Fd) -> int) -> bool {
	has_err := false
	for p in polled {
		if (.ERR in p.revents) || (.HUP in p.revents) || (.NVAL in p.revents) {
			has_err = true
			break
		}
	}
	if !has_err {
		return false
	}
	after_pfds: [16]linux.Poll_Fd
	n_after := get_fds(after_pfds[:])
	for p in polled {
		if (.ERR not_in p.revents) && (.HUP not_in p.revents) && (.NVAL not_in p.revents) {
			continue
		}
		for a in after_pfds[:n_after] {
			if a.fd == p.fd {
				return true
			}
		}
	}
	return false
}

// The compositor is gone. Each window is told to close, once; from here on
// the display is no source of events, and a wait is not kept busy by it.
@(private)
wayland_lost :: proc() -> bool {
	if !g_wl_state.lost {
		g_wl_state.lost = true
		for i := 1; i < len(g_windows); i += 1 {
			if g_windows[i].active {
				push_event(Event{kind = .Close, window = handle_for_slot(&g_windows[i])})
			}
		}
	}
	return false
}

@(private)
pump_wayland :: proc(timeout_ms: i32) -> bool {
	tray_linux_dispatch()
	theme_linux_dispatch()
	if timeout_ms != 0 && g_events.count > 0 {
		return true
	}
	dpy := g_wl_state.display
	if dpy == nil || g_wl_state.lost {
		tray_pfds: [25]linux.Poll_Fd
		n_tray := tray_linux_poll_fds(tray_pfds[:])
		n_theme := 0
		if !g_wl_state.lost && n_tray > 0 {
			n_theme = theme_linux_poll_fds(tray_pfds[n_tray:])
		}
		wake_idx := -1
		total := n_tray + n_theme
		if g_wl_state.wake_open {
			wake_idx = total
			tray_pfds[total] = linux.Poll_Fd{
				fd     = g_wl_state.wake_fd,
				events = {.IN},
			}
			total += 1
		}
		if total == 0 {
			// Nothing will come from a lost compositor: the wait is a sleep.
			if g_wl_state.lost && timeout_ms != 0 {
				_, _ = linux.poll(tray_pfds[:0], timeout_ms)
			}
			return false
		}
		if timeout_ms != 0 {
			rc, perr := linux.poll(tray_pfds[:total], timeout_ms)
			if perr == .NONE && rc > 0 {
				if n_tray > 0 {
					tray_linux_dispatch()
					if dbus_poll_has_persistent_error(tray_pfds[:n_tray], tray_linux_poll_fds) {
						return false
					}
				}
				if n_theme > 0 {
					theme_linux_dispatch()
					if dbus_poll_has_persistent_error(tray_pfds[n_tray:n_tray + n_theme], theme_linux_poll_fds) {
						theme_linux_close()
					}
				}
				if wake_idx >= 0 && (.IN in tray_pfds[wake_idx].revents) {
					_ = drain_wake_fd()
					return false
				}
			} else if perr != .NONE && perr != .EINTR {
				return false
			}
			if n_tray == 0 {
				return false
			}
		}
		return true
	}
	if g_wl.display_dispatch_pending(dpy) < 0 {
		return wayland_lost()
	}
	g_wl.display_flush(dpy)
	if timeout_ms != 0 && g_events.count > 0 {
		return true
	}

	if g_wl.display_prepare_read(dpy) != 0 {
		if g_wl.display_dispatch_pending(dpy) < 0 {
			return wayland_lost()
		}
		return true
	}

	pfds: [26]linux.Poll_Fd
	pfds[0] = linux.Poll_Fd{
		fd     = linux.Fd(g_wl.display_get_fd(dpy)),
		events = {.IN},
	}
	base := 1
	wake_idx := -1
	if g_wl_state.wake_open {
		wake_idx = base
		pfds[base] = linux.Poll_Fd{
			fd     = g_wl_state.wake_fd,
			events = {.IN},
		}
		base += 1
	}
	n_tray := tray_linux_poll_fds(pfds[base:])
	n_theme := theme_linux_poll_fds(pfds[base + n_tray:])
	rc, perr := linux.poll(pfds[:base + n_tray + n_theme], timeout_ms)
	if perr == .NONE && rc > 0 && (.IN in pfds[0].revents) {
		if g_wl.display_read_events(dpy) < 0 {
			return wayland_lost()
		}
		if g_wl.display_dispatch_pending(dpy) < 0 {
			return wayland_lost()
		}
	} else {
		g_wl.display_cancel_read(dpy)
	}
	if (.ERR in pfds[0].revents) || (.HUP in pfds[0].revents) || (.NVAL in pfds[0].revents) {
		return wayland_lost()
	}
	if perr != .NONE && perr != .EINTR {
		return false
	}
	if perr == .NONE && rc > 0 && n_tray > 0 {
		tray_linux_dispatch()
		if dbus_poll_has_persistent_error(pfds[base:base + n_tray], tray_linux_poll_fds) {
			return false
		}
	}
	if perr == .NONE && rc > 0 && n_theme > 0 {
		theme_linux_dispatch()
		if dbus_poll_has_persistent_error(pfds[base + n_tray:base + n_tray + n_theme], theme_linux_poll_fds) {
			theme_linux_close()
		}
	}
	if wake_idx >= 0 && perr == .NONE && rc > 0 && (.IN in pfds[wake_idx].revents) {
		_ = drain_wake_fd()
		return false
	}
	return true
}

@(private)
backend_poll :: proc() {
	_ = drain_wake_fd()
	_ = pump_wayland(0)
	service_key_repeat()
}

@(private)
backend_wait :: proc(timeout: Maybe(time.Duration)) -> bool {
	timeout_ms := os_wait_ms(timeout)
	service_key_repeat()
	if g_events.count > 0 {
		return true
	}
	ok := pump_wayland(repeat_timeout_ms(timeout_ms))
	service_key_repeat()
	return ok
}

@(private)
backend_set_title :: proc(slot: ^Window_Slot, title: string) {
	if slot.backend.wl_surface == nil {
		return
	}
	// Kept for a hidden window, which has no toplevel until it is shown.
	cs := store_cstr(&slot.backend.title, title)
	if slot.backend.xdg_toplevel == nil {
		return
	}
	args := [1]Wl_Argument{{s = cs}}
	wl_call(slot.backend.xdg_toplevel, 2, args[:]) // set_title
	if g_wl_state.display != nil {
		g_wl.display_flush(g_wl_state.display)
	}
}

@(private)
backend_set_cursor :: proc(slot: ^Window_Slot, cursor: Cursor) {
	slot.backend.cursor = cursor
	// The seat has one cursor: a window sets it only while the pointer is
	// over it, and gets its own back when the pointer enters.
	if g_wl_state.pointer_win != handle_for_slot(slot) {
		return
	}
	if !slot.backend.chrome_cursor_active {
		set_cursor_shape_internal(cursor_to_wp_shape(cursor))
	}
	if g_wl_state.display != nil {
		g_wl.display_flush(g_wl_state.display)
	}
}

@(private)
backend_set_chrome :: proc(slot: ^Window_Slot) {
	_ = slot
}

@(private)
backend_traffic_lights_inset :: proc(slot: ^Window_Slot) -> f32 {
	_ = slot
	return 0
}

@(private)
backend_set_min_size :: proc(slot: ^Window_Slot, width, height: i32) {
	if slot.backend.xdg_toplevel == nil {
		return
	}
	args := [2]Wl_Argument{{i = width}, {i = height}}
	wl_call(slot.backend.xdg_toplevel, 8, args[:]) // set_min_size
	if g_wl_state.display != nil {
		g_wl.display_flush(g_wl_state.display)
	}
}

@(private)
backend_show :: proc(slot: ^Window_Slot) {
	b := &slot.backend
	if b.wl_surface != nil && b.xdg_surface == nil && g_wl.loaded {
		toplevel_create(slot)
	}
	backend_request_frame(slot)
}

@(private)
backend_hide :: proc(slot: ^Window_Slot) {
	b := &slot.backend
	if b.wl_surface == nil || !g_wl.loaded {
		return
	}
	if b.frame_cb != nil {
		g_wl.proxy_destroy(b.frame_cb)
		b.frame_cb = nil
	}
	att_args := [3]Wl_Argument{{o = nil}, {i = 0}, {i = 0}}
	wl_call(b.wl_surface, 1, att_args[:]) // attach(nil) unmaps surface
	wl_call(b.wl_surface, 6, nil) // commit
	// Unmapping returns a toplevel to its state before its first configure,
	// with its title, app id, limits and state gone, and a compositor only
	// counts a surface it had mapped as unmapped. Dropping the role says the
	// same for every window: backend_show makes the toplevel again.
	toplevel_destroy(b)
	if g_wl_state.display != nil {
		g_wl.display_roundtrip(g_wl_state.display)
	}
}

@(private)
backend_minimize :: proc(slot: ^Window_Slot) {
	if slot.backend.xdg_toplevel == nil {
		return
	}
	wl_call(slot.backend.xdg_toplevel, 13, nil) // set_minimized
	if g_wl_state.display != nil {
		g_wl.display_flush(g_wl_state.display)
	}
}

@(private)
backend_set_maximized :: proc(slot: ^Window_Slot, enabled: bool) {
	if slot.backend.xdg_toplevel == nil {
		// Hidden: the state it is shown in.
		slot.maximized = enabled
		return
	}
	wl_call(slot.backend.xdg_toplevel, enabled ? 9 : 10, nil) // set_maximized / unset_maximized
	if g_wl_state.display != nil {
		g_wl.display_flush(g_wl_state.display)
	}
}

@(private)
backend_set_fullscreen :: proc(slot: ^Window_Slot, enabled: bool) {
	if slot.backend.xdg_toplevel == nil {
		slot.fullscreen = enabled
		return
	}
	if enabled {
		args := [1]Wl_Argument{{o = nil}}
		wl_call(slot.backend.xdg_toplevel, 11, args[:]) // set_fullscreen
	} else {
		wl_call(slot.backend.xdg_toplevel, 12, nil) // unset_fullscreen
	}
	if g_wl_state.display != nil {
		g_wl.display_flush(g_wl_state.display)
	}
}

@(private)
backend_request_frame :: proc(slot: ^Window_Slot) {
	b := &slot.backend
	if b.wl_surface == nil || slot.hidden || !g_wl.loaded {
		return
	}
	arm_frame_callback(slot)
	wl_call(b.wl_surface, 6, nil) // commit
	if g_wl_state.display != nil {
		g_wl.display_flush(g_wl_state.display)
	}
}

@(private)
backend_native_handle :: proc(slot: ^Window_Slot) -> Native_Handle {
	return Native_Handle{
		display = g_wl_state.display,
		surface = slot.backend.wl_surface,
	}
}

@(private)
backend_clipboard_set :: proc(text: string) -> bool {
	if g_wl_state.data_dev_mgr == nil || g_wl_state.data_dev == nil {
		return false
	}
	if g_wl_state.own_source != nil {
		wl_call(g_wl_state.own_source, 1, nil, nil, WL_MARSHAL_FLAG_DESTROY)
		g_wl_state.own_source = nil
	}
	if g_wl_state.clipboard_buf != nil {
		delete(g_wl_state.clipboard_buf)
		g_wl_state.clipboard_buf = nil
	}
	g_wl_state.clipboard_buf = make([]u8, len(text))
	if len(text) > 0 {
		mem.copy(raw_data(g_wl_state.clipboard_buf), raw_data(text), len(text))
	}

	src_args := [1]Wl_Argument{{n = 0}}
	src := wl_call(g_wl_state.data_dev_mgr, 0, src_args[:], g_wl.wl_data_source_interface)
	if src == nil {
		return false
	}
	wl_add_dispatcher(src, data_source_dispatch, nil)
	g_wl_state.own_source = src

	m1 := [1]Wl_Argument{{s = "text/plain;charset=utf-8"}}
	wl_call(src, 0, m1[:]) // offer
	m2 := [1]Wl_Argument{{s = "text/plain"}}
	wl_call(src, 0, m2[:]) // offer

	sel_args := [2]Wl_Argument{{o = src}, {u = g_wl_state.last_input_serial}}
	wl_call(g_wl_state.data_dev, 1, sel_args[:]) // set_selection
	g_wl.display_flush(g_wl_state.display)
	return true
}

@(private)
backend_clipboard_get :: proc(allocator := context.allocator) -> (string, bool) {
	if g_wl_state.own_source != nil {
		return strings.clone(string(g_wl_state.clipboard_buf), allocator), true
	}
	if g_wl_state.current_offer == nil || g_wl_state.current_offer_len == 0 {
		return "", false
	}

	fds: [2]linux.Fd
	if linux.pipe2(&fds, {.CLOEXEC}) != .NONE {
		return "", false
	}

	mime_buf: [65]u8
	mem.copy(&mime_buf[0], &g_wl_state.current_offer_mime[0], g_wl_state.current_offer_len)
	mime_buf[g_wl_state.current_offer_len] = 0

	rec_args := [2]Wl_Argument{
		{s = cstring(&mime_buf[0])},
		{h = i32(fds[1])},
	}
	wl_call(g_wl_state.current_offer, 1, rec_args[:]) // receive
	linux.close(fds[1])
	g_wl.display_flush(g_wl_state.display)

	out: [dynamic]u8
	out.allocator = allocator
	tmp: [4096]u8
	for {
		pfd := [1]linux.Poll_Fd{{fd = fds[0], events = {.IN}}}
		rc, perr := linux.poll(pfd[:], 250)
		if perr != .NONE || rc <= 0 {
			break
		}
		n, rerr := linux.read(fds[0], tmp[:])
		if rerr != .NONE || n <= 0 {
			break
		}
		append(&out, ..tmp[:n])
	}
	linux.close(fds[0])
	return string(out[:]), true
}

@(private)
backend_begin_frame :: proc(slot: ^Window_Slot, width, height: i32) -> (Frame, Error) {
	b := &slot.backend
	if b.wl_surface == nil {
		return {}, .Invalid_Window
	}

	g_wl.display_dispatch_pending(g_wl_state.display)
	slot_idx := find_free_shm_slot(b)
	if slot_idx < 0 {
		return {}, .Busy
	}

	sb := &b.shm_slots[slot_idx]
	if !ensure_shm_buffer(sb, width, height, chosen_shm_format()) {
		return {}, .Present_Failed
	}

	sb.in_use = true
	return Frame{
		pixels       = ([^]u8)(sb.data)[:int(width) * int(height) * 4],
		width        = width,
		height       = height,
		stride_bytes = width * 4,
		slot_index   = i8(slot_idx),
	}, .None
}

@(private)
backend_end_frame :: proc(slot: ^Window_Slot, frame: Frame) -> Error {
	b := &slot.backend
	if b.wl_surface == nil {
		return .Invalid_Window
	}
	if frame.slot_index < 0 || int(frame.slot_index) >= SHM_SLOTS {
		return .Invalid_Param
	}
	sb := &b.shm_slots[frame.slot_index]
	if !sb.in_use || sb.buffer == nil {
		return .Invalid_Param
	}
	sb.in_use = false

	// No buffer before the toplevel's configure is acked: the frame is dropped.
	if slot.hidden || !b.configured {
		return .None
	}
	if sb.format == WL_SHM_FORMAT_XRGB8888 {
		rgba_to_xrgb8888_inplace(frame.pixels)
	} else if sb.format == WL_SHM_FORMAT_ABGR8888 {
		ow := max(slot.width, 1)
		oh := max(slot.height, 1)
		if b.opaque_w != ow || b.opaque_h != oh {
			reg_args := [1]Wl_Argument{{n = 0}}
			region := wl_call(g_wl_state.compositor, 1, reg_args[:], g_wl.wl_region_interface) // create_region
			if region != nil {
				add_args := [4]Wl_Argument{{i = 0}, {i = 0}, {i = ow}, {i = oh}}
				wl_call(region, 1, add_args[:]) // add
				op_args := [1]Wl_Argument{{o = region}}
				wl_call(b.wl_surface, 4, op_args[:]) // set_opaque_region
				wl_call(region, 0, nil, nil, WL_MARSHAL_FLAG_DESTROY) // destroy
				b.opaque_w = ow
				b.opaque_h = oh
			}
		}
	}

	if b.viewport != nil {
		vp_args := [2]Wl_Argument{{i = max(slot.width, 1)}, {i = max(slot.height, 1)}}
		wl_call(b.viewport, 2, vp_args[:]) // set_destination
	} else if g_wl.proxy_get_version(b.wl_surface) >= 3 {
		buf_scale := i32(1)
		if slot.scale > 1.0 && frame.width > slot.width {
			buf_scale = max(i32(math.round(slot.scale)), 1)
		}
		sc_args := [1]Wl_Argument{{i = buf_scale}}
		wl_call(b.wl_surface, 8, sc_args[:]) // set_buffer_scale
	}

	sb.busy = true
	att_args := [3]Wl_Argument{{o = sb.buffer}, {i = 0}, {i = 0}}
	wl_call(b.wl_surface, 1, att_args[:]) // attach

	dmg_args := [4]Wl_Argument{{i = 0}, {i = 0}, {i = frame.width}, {i = frame.height}}
	if g_wl.proxy_get_version(b.wl_surface) >= 4 {
		wl_call(b.wl_surface, 9, dmg_args[:]) // damage_buffer
	} else {
		wl_call(b.wl_surface, 2, dmg_args[:]) // damage
	}
	arm_frame_callback(slot)
	wl_call(b.wl_surface, 6, nil) // commit
	g_wl.display_flush(g_wl_state.display)
	return .None
}

@(private)
backend_shutdown :: proc() {
	if g_wl.loaded {
		clear_dnd_offer()
		if g_wl_state.pending_offer != nil {
			wl_call(g_wl_state.pending_offer, 2, nil, nil, WL_MARSHAL_FLAG_DESTROY)
		}
		if g_wl_state.current_offer != nil {
			wl_call(g_wl_state.current_offer, 2, nil, nil, WL_MARSHAL_FLAG_DESTROY)
		}
		if g_wl_state.own_source != nil {
			wl_call(g_wl_state.own_source, 1, nil, nil, WL_MARSHAL_FLAG_DESTROY)
		}
		if g_wl_state.data_dev != nil {
			if g_wl.proxy_get_version(g_wl_state.data_dev) >= 2 {
				wl_call(g_wl_state.data_dev, 2, nil, nil, WL_MARSHAL_FLAG_DESTROY)
			} else {
				g_wl.proxy_destroy(g_wl_state.data_dev)
			}
		}
		if g_wl_state.data_dev_mgr != nil {
			g_wl.proxy_destroy(g_wl_state.data_dev_mgr)
		}
		if g_wl_state.text_input != nil {
			wl_call(g_wl_state.text_input, 0, nil, nil, WL_MARSHAL_FLAG_DESTROY)
		}
		if g_wl_state.text_input_mgr != nil {
			wl_call(g_wl_state.text_input_mgr, 0, nil, nil, WL_MARSHAL_FLAG_DESTROY)
		}
		if g_wl_state.cursor_shape_dev != nil {
			wl_call(g_wl_state.cursor_shape_dev, 0, nil, nil, WL_MARSHAL_FLAG_DESTROY)
		}
		if g_wl_state.cursor_shape_mgr != nil {
			wl_call(g_wl_state.cursor_shape_mgr, 0, nil, nil, WL_MARSHAL_FLAG_DESTROY)
		}
		if g_wl_state.viewporter != nil {
			wl_call(g_wl_state.viewporter, 0, nil, nil, WL_MARSHAL_FLAG_DESTROY)
		}
		if g_wl_state.frac_scale_mgr != nil {
			wl_call(g_wl_state.frac_scale_mgr, 0, nil, nil, WL_MARSHAL_FLAG_DESTROY)
		}
		if g_wl_state.decoration_mgr != nil {
			wl_call(g_wl_state.decoration_mgr, 0, nil, nil, WL_MARSHAL_FLAG_DESTROY)
		}
		if g_wl_state.pointer != nil {
			if g_wl.proxy_get_version(g_wl_state.pointer) >= 3 {
				wl_call(g_wl_state.pointer, 1, nil, nil, WL_MARSHAL_FLAG_DESTROY)
			} else {
				g_wl.proxy_destroy(g_wl_state.pointer)
			}
		}
		if g_wl_state.keyboard != nil {
			if g_wl.proxy_get_version(g_wl_state.keyboard) >= 3 {
				wl_call(g_wl_state.keyboard, 0, nil, nil, WL_MARSHAL_FLAG_DESTROY)
			} else {
				g_wl.proxy_destroy(g_wl_state.keyboard)
			}
		}
		if g_wl_state.seat != nil {
			if g_wl.proxy_get_version(g_wl_state.seat) >= 5 {
				wl_call(g_wl_state.seat, 3, nil, nil, WL_MARSHAL_FLAG_DESTROY)
			} else {
				g_wl.proxy_destroy(g_wl_state.seat)
			}
		}
		for i := 0; i < MAX_OUTPUTS; i += 1 {
			if g_wl_state.outputs[i].active && g_wl_state.outputs[i].proxy != nil {
				g_wl.proxy_destroy(g_wl_state.outputs[i].proxy)
			}
		}
		if g_wl_state.xdg_wm_base != nil {
			wl_call(g_wl_state.xdg_wm_base, 0, nil, nil, WL_MARSHAL_FLAG_DESTROY)
		}
		if g_wl_state.shm != nil {
			g_wl.proxy_destroy(g_wl_state.shm)
		}
		if g_wl_state.compositor != nil {
			g_wl.proxy_destroy(g_wl_state.compositor)
		}
		if g_wl_state.registry != nil {
			g_wl.proxy_destroy(g_wl_state.registry)
		}
		if g_wl_state.display != nil {
			g_wl.display_disconnect(g_wl_state.display)
		}
	}

	if g_xkb.loaded {
		if g_xkb.has_compose {
			if g_wl_state.xkb_compose_state != nil {
				g_xkb.compose_state_unref(g_wl_state.xkb_compose_state)
			}
			if g_wl_state.xkb_compose_table != nil {
				g_xkb.compose_table_unref(g_wl_state.xkb_compose_table)
			}
		}
		if g_wl_state.xkb_state != nil {
			g_xkb.state_unref(g_wl_state.xkb_state)
		}
		if g_wl_state.xkb_keymap != nil {
			g_xkb.keymap_unref(g_wl_state.xkb_keymap)
		}
		if g_wl_state.xkb_ctx != nil {
			g_xkb.context_unref(g_wl_state.xkb_ctx)
		}
	}

	if g_wl_state.ti_pending_commit != nil {
		delete(g_wl_state.ti_pending_commit)
	}
	if g_wl_state.clipboard_buf != nil {
		delete(g_wl_state.clipboard_buf)
	}
	theme_linux_shutdown()
	close_wake_fd()
	g_wl_state = {}
	unload_wayland_libs()
	backend_tray_shutdown()
}
