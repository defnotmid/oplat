package window

// Low-level Wayland client protocol tables (wayland.xml, xdg-shell,
// xdg-decoration-unstable-v1, fractional-scale-v1, cursor-shape-v1),
// libxkbcommon bindings, and Linux evdev/cursor mapping helpers.
// Loaded at run time via core:dynlib.

import "core:c"
import "core:dynlib"

@(private)
WL_MARSHAL_FLAG_DESTROY :: u32(1)
@(private)
WL_SHM_FORMAT_XRGB8888 :: u32(1)
@(private)
WL_SHM_FORMAT_XBGR8888 :: u32(0x34324258)
@(private)
WL_SHM_FORMAT_ABGR8888 :: u32(0x34324241)
@(private)
WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1 :: u32(1)
@(private)
WL_KEYBOARD_KEY_STATE_RELEASED :: u32(0)
@(private)
WL_KEYBOARD_KEY_STATE_PRESSED :: u32(1)
@(private)
WL_KEYBOARD_KEY_STATE_REPEATED :: u32(2)
@(private)
WL_POINTER_BUTTON_STATE_PRESSED :: u32(1)
@(private)
WL_SEAT_CAPABILITY_POINTER :: u32(1)
@(private)
WL_SEAT_CAPABILITY_KEYBOARD :: u32(2)
@(private)
WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY :: u32(1)

@(private)
XKB_COMPOSE_COMPILE_NO_FLAGS :: c.int(0)
@(private)
XKB_COMPOSE_STATE_NO_FLAGS :: c.int(0)
@(private)
XKB_COMPOSE_FEED_ACCEPTED :: c.int(1)
@(private)
XKB_COMPOSE_NOTHING :: c.int(0)
@(private)
XKB_COMPOSE_COMPOSING :: c.int(1)
@(private)
XKB_COMPOSE_COMPOSED :: c.int(2)
@(private)
XKB_COMPOSE_CANCELLED :: c.int(3)

@(private)
XKB_KEY_Shift_L   :: u32(0xFFE1)
@(private)
XKB_KEY_Shift_R   :: u32(0xFFE2)
@(private)
XKB_KEY_Control_L :: u32(0xFFE3)
@(private)
XKB_KEY_Control_R :: u32(0xFFE4)
@(private)
XKB_KEY_Caps_Lock :: u32(0xFFE5)
@(private)
XKB_KEY_Meta_L    :: u32(0xFFE7)
@(private)
XKB_KEY_Meta_R    :: u32(0xFFE8)
@(private)
XKB_KEY_Alt_L     :: u32(0xFFE9)
@(private)
XKB_KEY_Alt_R     :: u32(0xFFEA)
@(private)
XKB_KEY_Super_L   :: u32(0xFFEB)
@(private)
XKB_KEY_Super_R   :: u32(0xFFEC)

@(private)
XDG_TOPLEVEL_STATE_MAXIMIZED :: u32(1)
@(private)
XDG_TOPLEVEL_STATE_FULLSCREEN :: u32(2)

@(private)
ZXDG_TOPLEVEL_DECORATION_MODE_CLIENT_SIDE :: u32(1)
@(private)
ZXDG_TOPLEVEL_DECORATION_MODE_SERVER_SIDE :: u32(2)

@(private)
Wl_Message :: struct {
	name:      cstring,
	signature: cstring,
	types:     [^]^Wl_Interface,
}

@(private)
Wl_Interface :: struct {
	name:         cstring,
	version:      c.int,
	method_count: c.int,
	methods:      [^]Wl_Message,
	event_count:  c.int,
	events:       [^]Wl_Message,
}

@(private)
Wl_Array :: struct {
	size:  c.size_t,
	alloc: c.size_t,
	data:  rawptr,
}

@(private)
Wl_Argument :: struct #raw_union {
	i: i32,
	u: u32,
	f: i32, // wl_fixed_t (24.8 signed fixed point)
	s: cstring,
	o: rawptr,
	n: u32,
	a: ^Wl_Array,
	h: i32,
}

@(private)
Wl_Dispatcher_Proc :: #type proc "c" (
	user_data: rawptr,
	target: rawptr,
	opcode: u32,
	msg: ^Wl_Message,
	args: [^]Wl_Argument,
) -> c.int

@(private)
Wl_Api :: struct {
	lib:                              dynlib.Library,
	loaded:                           bool,
	display_connect:                  proc "c" (name: cstring) -> rawptr,
	display_disconnect:               proc "c" (display: rawptr),
	display_get_fd:                   proc "c" (display: rawptr) -> c.int,
	display_roundtrip:                proc "c" (display: rawptr) -> c.int,
	display_flush:                    proc "c" (display: rawptr) -> c.int,
	display_dispatch_pending:         proc "c" (display: rawptr) -> c.int,
	display_prepare_read:             proc "c" (display: rawptr) -> c.int,
	display_read_events:              proc "c" (display: rawptr) -> c.int,
	display_cancel_read:              proc "c" (display: rawptr),
	proxy_marshal_array_flags:        proc "c" (proxy: rawptr, opcode: u32, iface: ^Wl_Interface, version: u32, flags: u32, args: [^]Wl_Argument) -> rawptr,
	proxy_add_dispatcher:             proc "c" (proxy: rawptr, dispatcher: Wl_Dispatcher_Proc, dispatcher_data: rawptr, data: rawptr) -> c.int,
	proxy_destroy:                    proc "c" (proxy: rawptr),
	proxy_get_version:                proc "c" (proxy: rawptr) -> u32,
	proxy_set_user_data:              proc "c" (proxy: rawptr, user_data: rawptr),
	proxy_get_user_data:              proc "c" (proxy: rawptr) -> rawptr,

	wl_registry_interface:            ^Wl_Interface,
	wl_callback_interface:            ^Wl_Interface,
	wl_compositor_interface:          ^Wl_Interface,
	wl_region_interface:              ^Wl_Interface,
	wl_shm_interface:                 ^Wl_Interface,
	wl_shm_pool_interface:            ^Wl_Interface,
	wl_buffer_interface:              ^Wl_Interface,
	wl_surface_interface:             ^Wl_Interface,
	wl_seat_interface:                ^Wl_Interface,
	wl_pointer_interface:             ^Wl_Interface,
	wl_keyboard_interface:            ^Wl_Interface,
	wl_output_interface:              ^Wl_Interface,
	wl_data_device_manager_interface: ^Wl_Interface,
	wl_data_device_interface:         ^Wl_Interface,
	wl_data_source_interface:         ^Wl_Interface,
	wl_data_offer_interface:          ^Wl_Interface,
}

@(private)
Xkb_Rule_Names :: struct {
	rules:   cstring,
	model:   cstring,
	layout:  cstring,
	variant: cstring,
	options: cstring,
}

@(private)
Xkb_Api :: struct {
	lib:                           dynlib.Library,
	loaded:                        bool,
	has_compose:                   bool,
	context_new:                   proc "c" (flags: c.int) -> rawptr,
	context_unref:                 proc "c" (ctx: rawptr),
	keymap_new_from_string:        proc "c" (ctx: rawptr, str: cstring, format: c.int, flags: c.int) -> rawptr,
	keymap_new_from_names:         proc "c" (ctx: rawptr, names: ^Xkb_Rule_Names, flags: c.int) -> rawptr,
	keymap_unref:                  proc "c" (keymap: rawptr),
	keymap_key_get_syms_by_level:  proc "c" (keymap: rawptr, key: u32, layout: u32, level: u32, syms_out: ^^u32) -> c.int,
	state_new:                     proc "c" (keymap: rawptr) -> rawptr,
	state_unref:                   proc "c" (state: rawptr),
	state_update_mask:             proc "c" (state: rawptr, depressed_mods, latched_mods, locked_mods, depressed_layout, latched_layout, locked_layout: u32) -> c.int,
	state_key_get_utf8:            proc "c" (state: rawptr, key: u32, buf: [^]u8, size: c.size_t) -> c.int,
	state_key_get_one_sym:         proc "c" (state: rawptr, key: u32) -> u32,
	state_key_get_layout:          proc "c" (state: rawptr, key: u32) -> u32,
	state_mod_name_is_active:      proc "c" (state: rawptr, name: cstring, component: c.int) -> c.int,
	keymap_key_repeats:            proc "c" (keymap: rawptr, key: u32) -> c.int,
	compose_table_new_from_locale: proc "c" (ctx: rawptr, locale: cstring, flags: c.int) -> rawptr,
	compose_table_unref:           proc "c" (table: rawptr),
	compose_state_new:             proc "c" (table: rawptr, flags: c.int) -> rawptr,
	compose_state_unref:           proc "c" (state: rawptr),
	compose_state_feed:            proc "c" (state: rawptr, keysym: u32) -> c.int,
	compose_state_get_status:      proc "c" (state: rawptr) -> c.int,
	compose_state_get_utf8:        proc "c" (state: rawptr, buf: [^]u8, size: c.size_t) -> c.int,
	compose_state_reset:           proc "c" (state: rawptr),
}

@(private)
g_wl: Wl_Api
@(private)
g_xkb: Xkb_Api

@(private)
g_null_types := [4]^Wl_Interface{nil, nil, nil, nil}

// xdg_wm_base / xdg_surface / xdg_toplevel / xdg_positioner / xdg_popup
@(private)
g_xdg_wm_base_create_positioner_types := [1]^Wl_Interface{&g_xdg_positioner_interface}
@(private)
g_xdg_wm_base_get_xdg_surface_types := [2]^Wl_Interface{&g_xdg_surface_interface, nil} // [1] patched to wl_surface_interface
@(private)
g_xdg_wm_base_requests := [4]Wl_Message{
	{name = "destroy", signature = "", types = nil},
	{name = "create_positioner", signature = "n", types = &g_xdg_wm_base_create_positioner_types[0]},
	{name = "get_xdg_surface", signature = "no", types = &g_xdg_wm_base_get_xdg_surface_types[0]},
	{name = "pong", signature = "u", types = &g_null_types[0]},
}
@(private)
g_xdg_wm_base_events := [1]Wl_Message{
	{name = "ping", signature = "u", types = &g_null_types[0]},
}
@(private)
g_xdg_wm_base_interface := Wl_Interface{
	name         = "xdg_wm_base",
	version      = 7,
	method_count = 4,
	methods      = &g_xdg_wm_base_requests[0],
	event_count  = 1,
	events       = &g_xdg_wm_base_events[0],
}

@(private)
g_xdg_surface_get_toplevel_types: [1]^Wl_Interface = {&g_xdg_toplevel_interface}
@(private)
g_xdg_surface_get_popup_types: [3]^Wl_Interface = {&g_xdg_popup_interface, nil, &g_xdg_positioner_interface} // [1] patched in ensure_wayland_libs
@(private)
g_xdg_surface_requests: [5]Wl_Message = {
	{name = "destroy", signature = "", types = nil},
	{name = "get_toplevel", signature = "n", types = &g_xdg_surface_get_toplevel_types[0]},
	{name = "get_popup", signature = "n?oo", types = &g_xdg_surface_get_popup_types[0]},
	{name = "set_window_geometry", signature = "iiii", types = &g_null_types[0]},
	{name = "ack_configure", signature = "u", types = &g_null_types[0]},
}
@(private)
g_xdg_surface_events: [1]Wl_Message = {
	{name = "configure", signature = "u", types = &g_null_types[0]},
}
@(private)
g_xdg_surface_interface: Wl_Interface = {
	name         = "xdg_surface",
	version      = 7,
	method_count = 5,
	methods      = &g_xdg_surface_requests[0],
	event_count  = 1,
	events       = &g_xdg_surface_events[0],
}

@(private)
g_xdg_toplevel_set_parent_types: [1]^Wl_Interface = {nil} // [0] patched in ensure_wayland_libs
@(private)
g_xdg_toplevel_show_menu_types: [4]^Wl_Interface = {nil, nil, nil, nil} // [0] patched to wl_seat_interface
@(private)
g_xdg_toplevel_move_types: [2]^Wl_Interface = {nil, nil} // [0] patched to wl_seat_interface
@(private)
g_xdg_toplevel_resize_types: [3]^Wl_Interface = {nil, nil, nil} // [0] patched to wl_seat_interface
@(private)
g_xdg_toplevel_set_fullscreen_types: [1]^Wl_Interface = {nil} // [0] patched to wl_output_interface
@(private)
g_xdg_toplevel_requests: [14]Wl_Message = {
	{name = "destroy", signature = "", types = nil},
	{name = "set_parent", signature = "?o", types = &g_xdg_toplevel_set_parent_types[0]},
	{name = "set_title", signature = "s", types = &g_null_types[0]},
	{name = "set_app_id", signature = "s", types = &g_null_types[0]},
	{name = "show_window_menu", signature = "ouii", types = &g_xdg_toplevel_show_menu_types[0]},
	{name = "move", signature = "ou", types = &g_xdg_toplevel_move_types[0]},
	{name = "resize", signature = "ouu", types = &g_xdg_toplevel_resize_types[0]},
	{name = "set_max_size", signature = "ii", types = &g_null_types[0]},
	{name = "set_min_size", signature = "ii", types = &g_null_types[0]},
	{name = "set_maximized", signature = "", types = nil},
	{name = "unset_maximized", signature = "", types = nil},
	{name = "set_fullscreen", signature = "?o", types = &g_xdg_toplevel_set_fullscreen_types[0]},
	{name = "unset_fullscreen", signature = "", types = nil},
	{name = "set_minimized", signature = "", types = nil},
}
@(private)
g_xdg_toplevel_events: [4]Wl_Message = {
	{name = "configure", signature = "iia", types = &g_null_types[0]},
	{name = "close", signature = "", types = nil},
	{name = "configure_bounds", signature = "4ii", types = &g_null_types[0]},
	{name = "wm_capabilities", signature = "5a", types = &g_null_types[0]},
}
@(private)
g_xdg_toplevel_interface: Wl_Interface = {
	name         = "xdg_toplevel",
	version      = 7,
	method_count = 14,
	methods      = &g_xdg_toplevel_requests[0],
	event_count  = 4,
	events       = &g_xdg_toplevel_events[0],
}

@(private)
g_xdg_positioner_interface := Wl_Interface{name = "xdg_positioner", version = 7}
@(private)
g_xdg_popup_interface := Wl_Interface{name = "xdg_popup", version = 7}

// zxdg_decoration_manager_v1 / zxdg_toplevel_decoration_v1
@(private)
g_zxdg_deco_get_types := [2]^Wl_Interface{&g_zxdg_toplevel_decoration_interface, &g_xdg_toplevel_interface}
@(private)
g_zxdg_deco_mgr_requests := [2]Wl_Message{
	{name = "destroy", signature = "", types = nil},
	{name = "get_toplevel_decoration", signature = "no", types = &g_zxdg_deco_get_types[0]},
}
@(private)
g_zxdg_decoration_manager_interface := Wl_Interface{
	name         = "zxdg_decoration_manager_v1",
	version      = 2,
	method_count = 2,
	methods      = &g_zxdg_deco_mgr_requests[0],
}
@(private)
g_zxdg_toplevel_deco_requests := [3]Wl_Message{
	{name = "destroy", signature = "", types = nil},
	{name = "set_mode", signature = "u", types = &g_null_types[0]},
	{name = "unset_mode", signature = "", types = nil},
}
@(private)
g_zxdg_toplevel_deco_events := [1]Wl_Message{
	{name = "configure", signature = "u", types = &g_null_types[0]},
}
@(private)
g_zxdg_toplevel_decoration_interface := Wl_Interface{
	name         = "zxdg_toplevel_decoration_v1",
	version      = 2,
	method_count = 3,
	methods      = &g_zxdg_toplevel_deco_requests[0],
	event_count  = 1,
	events       = &g_zxdg_toplevel_deco_events[0],
}

// wp_fractional_scale_manager_v1 / wp_fractional_scale_v1
@(private)
g_frac_scale_get_types := [2]^Wl_Interface{&g_wp_fractional_scale_interface, nil} // [1] patched to wl_surface_interface
@(private)
g_frac_scale_mgr_requests := [2]Wl_Message{
	{name = "destroy", signature = "", types = nil},
	{name = "get_fractional_scale", signature = "no", types = &g_frac_scale_get_types[0]},
}
@(private)
g_wp_fractional_scale_manager_interface := Wl_Interface{
	name         = "wp_fractional_scale_manager_v1",
	version      = 1,
	method_count = 2,
	methods      = &g_frac_scale_mgr_requests[0],
}
@(private)
g_frac_scale_requests := [1]Wl_Message{
	{name = "destroy", signature = "", types = nil},
}
@(private)
g_frac_scale_events := [1]Wl_Message{
	{name = "preferred_scale", signature = "u", types = &g_null_types[0]},
}
@(private)
g_wp_fractional_scale_interface := Wl_Interface{
	name         = "wp_fractional_scale_v1",
	version      = 1,
	method_count = 1,
	methods      = &g_frac_scale_requests[0],
	event_count  = 1,
	events       = &g_frac_scale_events[0],
}

// wp_cursor_shape_manager_v1 / wp_cursor_shape_device_v1
@(private)
g_cursor_shape_get_pointer_types := [2]^Wl_Interface{&g_wp_cursor_shape_device_interface, nil} // [1] patched to wl_pointer_interface
@(private)
g_cursor_shape_mgr_requests := [3]Wl_Message{
	{name = "destroy", signature = "", types = nil},
	{name = "get_pointer", signature = "no", types = &g_cursor_shape_get_pointer_types[0]},
	{name = "get_tablet_tool_v2", signature = "no", types = &g_null_types[0]},
}
@(private)
g_wp_cursor_shape_manager_interface := Wl_Interface{
	name         = "wp_cursor_shape_manager_v1",
	version      = 2,
	method_count = 3,
	methods      = &g_cursor_shape_mgr_requests[0],
}
@(private)
g_cursor_shape_dev_requests := [2]Wl_Message{
	{name = "destroy", signature = "", types = nil},
	{name = "set_shape", signature = "uu", types = &g_null_types[0]},
}
@(private)
g_wp_cursor_shape_device_interface := Wl_Interface{
	name         = "wp_cursor_shape_device_v1",
	version      = 2,
	method_count = 2,
	methods      = &g_cursor_shape_dev_requests[0],
}

// wp_viewporter / wp_viewport
@(private)
g_viewporter_get_types := [2]^Wl_Interface{&g_wp_viewport_interface, nil} // [1] patched to wl_surface_interface
@(private)
g_viewporter_requests := [2]Wl_Message{
	{name = "destroy", signature = "", types = nil},
	{name = "get_viewport", signature = "no", types = &g_viewporter_get_types[0]},
}
@(private)
g_wp_viewporter_interface := Wl_Interface{
	name         = "wp_viewporter",
	version      = 1,
	method_count = 2,
	methods      = &g_viewporter_requests[0],
}
@(private)
g_viewport_requests := [3]Wl_Message{
	{name = "destroy", signature = "", types = nil},
	{name = "set_source", signature = "ffff", types = &g_null_types[0]},
	{name = "set_destination", signature = "ii", types = &g_null_types[0]},
}
@(private)
g_wp_viewport_interface := Wl_Interface{
	name         = "wp_viewport",
	version      = 1,
	method_count = 3,
	methods      = &g_viewport_requests[0],
}

// zwp_text_input_manager_v3 / zwp_text_input_v3 (text-input-unstable-v3.xml)
@(private)
g_zwp_ti_get_types := [2]^Wl_Interface{&g_zwp_text_input_v3_interface, nil} // [1] patched to wl_seat_interface
@(private)
g_zwp_ti_mgr_requests := [2]Wl_Message{
	{name = "destroy", signature = "", types = nil},
	{name = "get_text_input", signature = "no", types = &g_zwp_ti_get_types[0]},
}
@(private)
g_zwp_text_input_manager_v3_interface := Wl_Interface{
	name         = "zwp_text_input_manager_v3",
	version      = 1,
	method_count = 2,
	methods      = &g_zwp_ti_mgr_requests[0],
}

@(private)
g_zwp_ti_surface_types := [1]^Wl_Interface{nil} // [0] patched to wl_surface_interface
@(private)
g_zwp_ti_requests := [8]Wl_Message{
	{name = "destroy", signature = "", types = nil},
	{name = "enable", signature = "", types = nil},
	{name = "disable", signature = "", types = nil},
	{name = "set_surrounding_text", signature = "sii", types = &g_null_types[0]},
	{name = "set_text_change_cause", signature = "u", types = &g_null_types[0]},
	{name = "set_content_type", signature = "uu", types = &g_null_types[0]},
	{name = "set_cursor_rectangle", signature = "iiii", types = &g_null_types[0]},
	{name = "commit", signature = "", types = nil},
}
@(private)
g_zwp_ti_events := [6]Wl_Message{
	{name = "enter", signature = "o", types = &g_zwp_ti_surface_types[0]},
	{name = "leave", signature = "o", types = &g_zwp_ti_surface_types[0]},
	{name = "preedit_string", signature = "?sii", types = &g_null_types[0]},
	{name = "commit_string", signature = "?s", types = &g_null_types[0]},
	{name = "delete_surrounding_text", signature = "uu", types = &g_null_types[0]},
	{name = "done", signature = "u", types = &g_null_types[0]},
}
@(private)
g_zwp_text_input_v3_interface := Wl_Interface{
	name         = "zwp_text_input_v3",
	version      = 1,
	method_count = 8,
	methods      = &g_zwp_ti_requests[0],
	event_count  = 6,
	events       = &g_zwp_ti_events[0],
}

@(private)
load_sym :: proc(lib: dynlib.Library, dst: ^$T, name: string) -> bool {
	ptr, ok := dynlib.symbol_address(lib, name)
	if !ok || ptr == nil {
		return false
	}
	dst^ = (^T)(&ptr)^
	return true
}

@(private)
ensure_wayland_libs :: proc() -> bool {
	if !g_wl.loaded {
		lib, ok := dynlib.load_library("libwayland-client.so.0")
		if !ok {
			lib, ok = dynlib.load_library("libwayland-client.so")
		}
		if !ok {
			return false
		}

		all_ok := true
		all_ok &= load_sym(lib, &g_wl.display_connect, "wl_display_connect")
		all_ok &= load_sym(lib, &g_wl.display_disconnect, "wl_display_disconnect")
		all_ok &= load_sym(lib, &g_wl.display_get_fd, "wl_display_get_fd")
		all_ok &= load_sym(lib, &g_wl.display_roundtrip, "wl_display_roundtrip")
		all_ok &= load_sym(lib, &g_wl.display_flush, "wl_display_flush")
		all_ok &= load_sym(lib, &g_wl.display_dispatch_pending, "wl_display_dispatch_pending")
		all_ok &= load_sym(lib, &g_wl.display_prepare_read, "wl_display_prepare_read")
		all_ok &= load_sym(lib, &g_wl.display_read_events, "wl_display_read_events")
		all_ok &= load_sym(lib, &g_wl.display_cancel_read, "wl_display_cancel_read")
		all_ok &= load_sym(lib, &g_wl.proxy_marshal_array_flags, "wl_proxy_marshal_array_flags")
		all_ok &= load_sym(lib, &g_wl.proxy_add_dispatcher, "wl_proxy_add_dispatcher")
		all_ok &= load_sym(lib, &g_wl.proxy_destroy, "wl_proxy_destroy")
		all_ok &= load_sym(lib, &g_wl.proxy_get_version, "wl_proxy_get_version")
		all_ok &= load_sym(lib, &g_wl.proxy_set_user_data, "wl_proxy_set_user_data")
		all_ok &= load_sym(lib, &g_wl.proxy_get_user_data, "wl_proxy_get_user_data")

		all_ok &= load_sym(lib, &g_wl.wl_registry_interface, "wl_registry_interface")
		all_ok &= load_sym(lib, &g_wl.wl_callback_interface, "wl_callback_interface")
		all_ok &= load_sym(lib, &g_wl.wl_compositor_interface, "wl_compositor_interface")
		all_ok &= load_sym(lib, &g_wl.wl_region_interface, "wl_region_interface")
		all_ok &= load_sym(lib, &g_wl.wl_shm_interface, "wl_shm_interface")
		all_ok &= load_sym(lib, &g_wl.wl_shm_pool_interface, "wl_shm_pool_interface")
		all_ok &= load_sym(lib, &g_wl.wl_buffer_interface, "wl_buffer_interface")
		all_ok &= load_sym(lib, &g_wl.wl_surface_interface, "wl_surface_interface")
		all_ok &= load_sym(lib, &g_wl.wl_seat_interface, "wl_seat_interface")
		all_ok &= load_sym(lib, &g_wl.wl_pointer_interface, "wl_pointer_interface")
		all_ok &= load_sym(lib, &g_wl.wl_keyboard_interface, "wl_keyboard_interface")
		all_ok &= load_sym(lib, &g_wl.wl_output_interface, "wl_output_interface")
		all_ok &= load_sym(lib, &g_wl.wl_data_device_manager_interface, "wl_data_device_manager_interface")
		all_ok &= load_sym(lib, &g_wl.wl_data_device_interface, "wl_data_device_interface")
		all_ok &= load_sym(lib, &g_wl.wl_data_source_interface, "wl_data_source_interface")
		all_ok &= load_sym(lib, &g_wl.wl_data_offer_interface, "wl_data_offer_interface")
		if !all_ok {
			dynlib.unload_library(lib)
			g_wl = {}
			return false
		}

		// Patch core and self-referential interface pointers into the static extension tables.
		g_xdg_wm_base_get_xdg_surface_types[1] = g_wl.wl_surface_interface
		g_xdg_surface_get_popup_types[1] = &g_xdg_surface_interface
		g_xdg_toplevel_set_parent_types[0] = &g_xdg_toplevel_interface
		g_xdg_toplevel_show_menu_types[0] = g_wl.wl_seat_interface
		g_xdg_toplevel_move_types[0] = g_wl.wl_seat_interface
		g_xdg_toplevel_resize_types[0] = g_wl.wl_seat_interface
		g_xdg_toplevel_set_fullscreen_types[0] = g_wl.wl_output_interface
		g_frac_scale_get_types[1] = g_wl.wl_surface_interface
		g_cursor_shape_get_pointer_types[1] = g_wl.wl_pointer_interface
		g_viewporter_get_types[1] = g_wl.wl_surface_interface
		g_zwp_ti_get_types[1] = g_wl.wl_seat_interface
		g_zwp_ti_surface_types[0] = g_wl.wl_surface_interface

		g_wl.lib = lib
		g_wl.loaded = true
	}

	if !g_xkb.loaded {
		lib, ok := dynlib.load_library("libxkbcommon.so.0")
		if !ok {
			lib, ok = dynlib.load_library("libxkbcommon.so")
		}
		if !ok {
			return false
		}
		all_ok := true
		all_ok &= load_sym(lib, &g_xkb.context_new, "xkb_context_new")
		all_ok &= load_sym(lib, &g_xkb.context_unref, "xkb_context_unref")
		all_ok &= load_sym(lib, &g_xkb.keymap_new_from_string, "xkb_keymap_new_from_string")
		all_ok &= load_sym(lib, &g_xkb.keymap_unref, "xkb_keymap_unref")
		all_ok &= load_sym(lib, &g_xkb.state_new, "xkb_state_new")
		all_ok &= load_sym(lib, &g_xkb.state_unref, "xkb_state_unref")
		all_ok &= load_sym(lib, &g_xkb.state_update_mask, "xkb_state_update_mask")
		all_ok &= load_sym(lib, &g_xkb.state_key_get_utf8, "xkb_state_key_get_utf8")
		all_ok &= load_sym(lib, &g_xkb.state_mod_name_is_active, "xkb_state_mod_name_is_active")
		all_ok &= load_sym(lib, &g_xkb.keymap_key_repeats, "xkb_keymap_key_repeats")
		if !all_ok {
			dynlib.unload_library(lib)
			g_xkb = {}
			return false
		}
		_ = load_sym(lib, &g_xkb.keymap_new_from_names, "xkb_keymap_new_from_names")
		_ = load_sym(lib, &g_xkb.state_key_get_layout, "xkb_state_key_get_layout")
		_ = load_sym(lib, &g_xkb.keymap_key_get_syms_by_level, "xkb_keymap_key_get_syms_by_level")
		_ = load_sym(lib, &g_xkb.state_key_get_one_sym, "xkb_state_key_get_one_sym")
		comp_ok := g_xkb.state_key_get_one_sym != nil
		comp_ok &= load_sym(lib, &g_xkb.compose_table_new_from_locale, "xkb_compose_table_new_from_locale")
		comp_ok &= load_sym(lib, &g_xkb.compose_table_unref, "xkb_compose_table_unref")
		comp_ok &= load_sym(lib, &g_xkb.compose_state_new, "xkb_compose_state_new")
		comp_ok &= load_sym(lib, &g_xkb.compose_state_unref, "xkb_compose_state_unref")
		comp_ok &= load_sym(lib, &g_xkb.compose_state_feed, "xkb_compose_state_feed")
		comp_ok &= load_sym(lib, &g_xkb.compose_state_get_status, "xkb_compose_state_get_status")
		comp_ok &= load_sym(lib, &g_xkb.compose_state_get_utf8, "xkb_compose_state_get_utf8")
		comp_ok &= load_sym(lib, &g_xkb.compose_state_reset, "xkb_compose_state_reset")
		g_xkb.has_compose = comp_ok
		g_xkb.lib = lib
		g_xkb.loaded = true
	}

	return true
}

@(private)
unload_wayland_libs :: proc() {
	if g_xkb.loaded && g_xkb.lib != nil {
		dynlib.unload_library(g_xkb.lib)
	}
	g_xkb = {}
	if g_wl.loaded && g_wl.lib != nil {
		dynlib.unload_library(g_wl.lib)
	}
	g_wl = {}
}

@(private)
wl_call :: proc(proxy: rawptr, opcode: u32, args: []Wl_Argument, iface: ^Wl_Interface = nil, flags: u32 = 0) -> rawptr {
	ver := g_wl.proxy_get_version(proxy)
	arg_ptr: [^]Wl_Argument = raw_data(args) if len(args) > 0 else nil
	return g_wl.proxy_marshal_array_flags(proxy, opcode, iface, ver, flags, arg_ptr)
}

@(private)
wl_registry_bind :: proc(registry: rawptr, name: u32, iface: ^Wl_Interface, max_ver: u32, announced_ver: u32) -> rawptr {
	ver := min(max_ver, announced_ver, u32(iface.version))
	args := [4]Wl_Argument{
		{u = name},
		{s = iface.name},
		{u = ver},
		{n = 0},
	}
	return g_wl.proxy_marshal_array_flags(registry, 0, iface, ver, 0, &args[0])
}

// evdev_to_key maps Linux input-event-codes.h keycodes to window.Key.
@(private)
evdev_to_key :: proc(code: u32) -> Key {
	switch code {
	case 1:   return .Escape
	case 2:   return .Num_1
	case 3:   return .Num_2
	case 4:   return .Num_3
	case 5:   return .Num_4
	case 6:   return .Num_5
	case 7:   return .Num_6
	case 8:   return .Num_7
	case 9:   return .Num_8
	case 10:  return .Num_9
	case 11:  return .Num_0
	case 12:  return .Minus
	case 13:  return .Equal
	case 14:  return .Backspace
	case 15:  return .Tab
	case 16:  return .Q
	case 17:  return .W
	case 18:  return .E
	case 19:  return .R
	case 20:  return .T
	case 21:  return .Y
	case 22:  return .U
	case 23:  return .I
	case 24:  return .O
	case 25:  return .P
	case 26:  return .Left_Bracket
	case 27:  return .Right_Bracket
	case 28:  return .Enter
	case 29:  return .Left_Ctrl
	case 30:  return .A
	case 31:  return .S
	case 32:  return .D
	case 33:  return .F
	case 34:  return .G
	case 35:  return .H
	case 36:  return .J
	case 37:  return .K
	case 38:  return .L
	case 39:  return .Semicolon
	case 40:  return .Apostrophe
	case 41:  return .Grave
	case 42:  return .Left_Shift
	case 43:  return .Backslash
	case 44:  return .Z
	case 45:  return .X
	case 46:  return .C
	case 47:  return .V
	case 48:  return .B
	case 49:  return .N
	case 50:  return .M
	case 51:  return .Comma
	case 52:  return .Period
	case 53:  return .Slash
	case 54:  return .Right_Shift
	case 55:  return .Numpad_Multiply
	case 56:  return .Left_Alt
	case 57:  return .Space
	case 58:  return .Caps_Lock
	case 59:  return .F1
	case 60:  return .F2
	case 61:  return .F3
	case 62:  return .F4
	case 63:  return .F5
	case 64:  return .F6
	case 65:  return .F7
	case 66:  return .F8
	case 67:  return .F9
	case 68:  return .F10
	case 69:  return .Num_Lock
	case 70:  return .Scroll_Lock
	case 71:  return .Numpad_7
	case 72:  return .Numpad_8
	case 73:  return .Numpad_9
	case 74:  return .Numpad_Minus
	case 75:  return .Numpad_4
	case 76:  return .Numpad_5
	case 77:  return .Numpad_6
	case 78:  return .Numpad_Plus
	case 79:  return .Numpad_1
	case 80:  return .Numpad_2
	case 81:  return .Numpad_3
	case 82:  return .Numpad_0
	case 83:  return .Numpad_Decimal
	case 87:  return .F11
	case 88:  return .F12
	case 96:  return .Numpad_Enter
	case 97:  return .Right_Ctrl
	case 98:  return .Numpad_Divide
	case 99:  return .Print_Screen
	case 100: return .Right_Alt
	case 102: return .Home
	case 103: return .Up
	case 104: return .Page_Up
	case 105: return .Left
	case 106: return .Right
	case 107: return .End
	case 108: return .Down
	case 109: return .Page_Down
	case 110: return .Insert
	case 111: return .Delete
	case 117: return .Numpad_Equal
	case 119: return .Pause
	case 125: return .Left_Super
	case 126: return .Right_Super
	case 127, 139: return .Menu // KEY_COMPOSE is the PC keyboard's menu key
	}
	return .Unknown
}

@(private)
cursor_to_wp_shape :: proc(c: Cursor) -> u32 {
	switch c {
	case .Default:     return 1
	case .Pointer:     return 4
	case .Text:        return 9
	case .Crosshair:   return 8
	case .Move:        return 13
	case .Not_Allowed: return 15
	case .Grab:        return 16
	case .Grabbing:    return 17
	case .Resize_NS:   return 27
	case .Resize_EW:   return 26
	case .Resize_NESW: return 28
	case .Resize_NWSE: return 29
	case .Wait:        return 6
	}
	return 1
}

@(private)
hit_test_to_xdg_edge :: proc(h: Hit_Test) -> u32 {
	switch h {
	case .Normal, .Draggable: return 0
	case .Resize_Top:         return 1
	case .Resize_Bottom:      return 2
	case .Resize_Left:        return 4
	case .Resize_Top_Left:    return 5
	case .Resize_Bottom_Left: return 6
	case .Resize_Right:       return 8
	case .Resize_Top_Right:   return 9
	case .Resize_Bottom_Right: return 10
	}
	return 0
}
