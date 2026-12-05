package window

// Linux system theme backend following the XDG Desktop Portal Settings
// specification (org.freedesktop.portal.Settings, org.freedesktop.appearance
// namespace: color-scheme and accent-color) over D-Bus via libdbus-1.

import "base:runtime"
import "core:c"
import "core:math"
import "core:sys/linux"

@(private)
PORTAL_DEST :: cstring("org.freedesktop.portal.Desktop")
@(private)
PORTAL_PATH :: cstring("/org/freedesktop/portal/desktop")
@(private)
PORTAL_SETTINGS_IFACE :: cstring("org.freedesktop.portal.Settings")
@(private)
APPEARANCE_NS :: "org.freedesktop.appearance"
@(private)
THEME_DBUS_MATCH :: cstring(
	"type='signal',sender='org.freedesktop.portal.Desktop',path='/org/freedesktop/portal/desktop',interface='org.freedesktop.portal.Settings',member='SettingChanged',arg0='org.freedesktop.appearance'",
)
@(private)
THEME_READ_TIMEOUT_MS :: c.int(500)

@(private)
Linux_Theme_State :: struct {
	attempted:    bool,
	conn:         rawptr,
	watches:      [MAX_DBUS_WATCHES]rawptr,
	watch_count:  int,
	filter_added: bool,
}

@(private)
g_theme_linux: Linux_Theme_State

@(private)
portal_color_scheme_from_u32 :: proc(v: u32) -> Color_Scheme {
	switch v {
	case 1:
		return .Dark
	case 2:
		return .Light
	case:
		return .Unknown
	}
}

@(private)
portal_accent_from_rgb64 :: proc(r, g, b: f64) -> Maybe([3]u8) {
	// Per the XDG appearance spec, components outside [0, 1] or NaN mean unset.
	if !(r >= 0.0 && r <= 1.0 && g >= 0.0 && g <= 1.0 && b >= 0.0 && b <= 1.0) {
		return nil
	}
	return [3]u8{
		u8(clamp(math.round(r * 255.0), 0.0, 255.0)),
		u8(clamp(math.round(g * 255.0), 0.0, 255.0)),
		u8(clamp(math.round(b * 255.0), 0.0, 255.0)),
	}
}

@(private)
theme_dbus_add_watch :: proc "c" (watch: rawptr, data: rawptr) -> u32 {
	if data == nil || watch == nil {
		return 1
	}
	s := (^Linux_Theme_State)(data)
	dbus_watch_list_add(&s.watches, &s.watch_count, watch)
	return 1
}

@(private)
theme_dbus_remove_watch :: proc "c" (watch: rawptr, data: rawptr) {
	if data == nil || watch == nil {
		return
	}
	s := (^Linux_Theme_State)(data)
	dbus_watch_list_remove(&s.watches, &s.watch_count, watch)
}

@(private)
portal_apply_setting :: proc(theme: ^System_Theme, key: string, val_iter: ^DBus_Message_Iter) {
	switch key {
	case "color-scheme":
		if g_dbus.message_iter_get_arg_type(val_iter) == DBUS_TYPE_UINT32 {
			v: u32
			g_dbus.message_iter_get_basic(val_iter, &v)
			theme.scheme = portal_color_scheme_from_u32(v)
		}
	case "accent-color":
		if g_dbus.message_iter_get_arg_type(val_iter) == DBUS_TYPE_STRUCT {
			st: DBus_Message_Iter
			g_dbus.message_iter_recurse(val_iter, &st)
			rgb: [3]f64
			for i := 0; i < 3; i += 1 {
				if g_dbus.message_iter_get_arg_type(&st) != DBUS_TYPE_DOUBLE {
					return
				}
				g_dbus.message_iter_get_basic(&st, &rgb[i])
				if i < 2 && g_dbus.message_iter_next(&st) == 0 {
					return
				}
			}
			theme.accent = portal_accent_from_rgb64(rgb[0], rgb[1], rgb[2])
		}
	}
}

@(private)
portal_parse_read_all :: proc(reply: rawptr) -> System_Theme {
	theme: System_Theme
	if reply == nil {
		return theme
	}
	root: DBus_Message_Iter
	if g_dbus.message_iter_init(reply, &root) == 0 || g_dbus.message_iter_get_arg_type(&root) != DBUS_TYPE_ARRAY {
		return theme
	}
	ns_arr: DBus_Message_Iter
	g_dbus.message_iter_recurse(&root, &ns_arr)
	for g_dbus.message_iter_get_arg_type(&ns_arr) == DBUS_TYPE_DICT_ENTRY {
		ns_entry: DBus_Message_Iter
		g_dbus.message_iter_recurse(&ns_arr, &ns_entry)
		if g_dbus.message_iter_get_arg_type(&ns_entry) == DBUS_TYPE_STRING {
			ns_cstr: cstring
			g_dbus.message_iter_get_basic(&ns_entry, &ns_cstr)
			if ns_cstr != nil && string(ns_cstr) == APPEARANCE_NS {
				if g_dbus.message_iter_next(&ns_entry) != 0 && g_dbus.message_iter_get_arg_type(&ns_entry) == DBUS_TYPE_ARRAY {
					kv_arr: DBus_Message_Iter
					g_dbus.message_iter_recurse(&ns_entry, &kv_arr)
					for g_dbus.message_iter_get_arg_type(&kv_arr) == DBUS_TYPE_DICT_ENTRY {
						kv_entry: DBus_Message_Iter
						g_dbus.message_iter_recurse(&kv_arr, &kv_entry)
						if g_dbus.message_iter_get_arg_type(&kv_entry) == DBUS_TYPE_STRING {
							key_cstr: cstring
							g_dbus.message_iter_get_basic(&kv_entry, &key_cstr)
							if key_cstr != nil && g_dbus.message_iter_next(&kv_entry) != 0 && g_dbus.message_iter_get_arg_type(&kv_entry) == DBUS_TYPE_VARIANT {
								val_iter: DBus_Message_Iter
								g_dbus.message_iter_recurse(&kv_entry, &val_iter)
								portal_apply_setting(&theme, string(key_cstr), &val_iter)
							}
						}
						_ = g_dbus.message_iter_next(&kv_arr)
					}
				}
			}
		}
		_ = g_dbus.message_iter_next(&ns_arr)
	}
	return theme
}

@(private)
handle_theme_dbus_signal :: proc "c" (conn, msg, user_data: rawptr) -> c.int {
	_ = conn
	_ = user_data
	if msg == nil || !g_dbus.loaded || g_dbus.message_is_signal == nil {
		return DBUS_HANDLER_RESULT_NOT_YET_HANDLED
	}
	if g_dbus.message_is_signal(msg, PORTAL_SETTINGS_IFACE, "SettingChanged") == 0 {
		return DBUS_HANDLER_RESULT_NOT_YET_HANDLED
	}
	context = runtime.default_context()
	it: DBus_Message_Iter
	if g_dbus.message_iter_init(msg, &it) == 0 || g_dbus.message_iter_get_arg_type(&it) != DBUS_TYPE_STRING {
		return DBUS_HANDLER_RESULT_HANDLED
	}
	ns_cstr: cstring
	g_dbus.message_iter_get_basic(&it, &ns_cstr)
	if ns_cstr == nil || string(ns_cstr) != APPEARANCE_NS {
		return DBUS_HANDLER_RESULT_HANDLED
	}
	if g_dbus.message_iter_next(&it) == 0 || g_dbus.message_iter_get_arg_type(&it) != DBUS_TYPE_STRING {
		return DBUS_HANDLER_RESULT_HANDLED
	}
	key_cstr: cstring
	g_dbus.message_iter_get_basic(&it, &key_cstr)
	if key_cstr == nil || g_dbus.message_iter_next(&it) == 0 || g_dbus.message_iter_get_arg_type(&it) != DBUS_TYPE_VARIANT {
		return DBUS_HANDLER_RESULT_HANDLED
	}
	val_iter: DBus_Message_Iter
	g_dbus.message_iter_recurse(&it, &val_iter)
	next := g_last_theme
	portal_apply_setting(&next, string(key_cstr), &val_iter)
	_ = theme_sync_and_emit(next)
	return DBUS_HANDLER_RESULT_HANDLED
}

@(private)
ensure_theme_linux :: proc() {
	if g_theme_linux.attempted {
		return
	}
	g_theme_linux.attempted = true
	if !ensure_dbus() {
		return
	}

	err: DBus_Error
	g_dbus.error_init(&err)
	conn := g_dbus.bus_get_private(DBUS_BUS_SESSION, &err)
	if conn == nil || g_dbus.error_is_set(&err) != 0 {
		g_dbus.error_free(&err)
		if conn != nil {
			g_dbus.connection_close(conn)
			g_dbus.connection_unref(conn)
		}
		return
	}
	g_dbus.error_free(&err)
	g_dbus.connection_set_exit_on_disconn(conn, 0)

	_ = g_dbus.connection_set_watch_functions(conn, theme_dbus_add_watch, theme_dbus_remove_watch, dbus_toggle_watch, &g_theme_linux, nil)

	// Subscribe before ReadAll so no SettingChanged is missed in the gap.
	g_dbus.error_init(&err)
	g_dbus.bus_add_match(conn, THEME_DBUS_MATCH, &err)
	if g_dbus.error_is_set(&err) != 0 {
		g_dbus.error_free(&err)
		g_dbus.connection_close(conn)
		g_dbus.connection_unref(conn)
		g_theme_linux.watches = {}
		g_theme_linux.watch_count = 0
		return
	}
	g_dbus.error_free(&err)

	msg := g_dbus.message_new_method_call(PORTAL_DEST, PORTAL_PATH, PORTAL_SETTINGS_IFACE, "ReadAll")
	if msg == nil {
		g_dbus.connection_close(conn)
		g_dbus.connection_unref(conn)
		g_theme_linux.watches = {}
		g_theme_linux.watch_count = 0
		return
	}
	it, arr: DBus_Message_Iter
	g_dbus.message_iter_init_append(msg, &it)
	ok := g_dbus.message_iter_open_container(&it, DBUS_TYPE_ARRAY, "s", &arr) != 0
	if ok {
		ns: cstring = APPEARANCE_NS
		ok &= g_dbus.message_iter_append_basic(&arr, DBUS_TYPE_STRING, &ns) != 0
		ok &= g_dbus.message_iter_close_container(&it, &arr) != 0
	}
	if !ok {
		g_dbus.message_unref(msg)
		g_dbus.connection_close(conn)
		g_dbus.connection_unref(conn)
		g_theme_linux.watches = {}
		g_theme_linux.watch_count = 0
		return
	}

	g_dbus.error_init(&err)
	reply := g_dbus.connection_send_with_reply_blk(conn, msg, THEME_READ_TIMEOUT_MS, &err)
	g_dbus.message_unref(msg)
	if reply == nil || g_dbus.error_is_set(&err) != 0 {
		g_dbus.error_free(&err)
		if reply != nil {
			g_dbus.message_unref(reply)
		}
		g_dbus.connection_close(conn)
		g_dbus.connection_unref(conn)
		g_theme_linux.watches = {}
		g_theme_linux.watch_count = 0
		return
	}
	g_dbus.error_free(&err)

	initial := portal_parse_read_all(reply)
	g_dbus.message_unref(reply)
	_ = theme_sync_and_emit(initial)

	g_theme_linux.conn = conn
	if g_dbus.connection_add_filter(conn, handle_theme_dbus_signal, nil, nil) != 0 {
		g_theme_linux.filter_added = true
	}
	g_dbus.connection_flush(conn)
	theme_linux_dispatch()
}

@(private)
theme_linux_poll_fds :: proc(out: []linux.Poll_Fd) -> int {
	if !g_dbus.loaded || g_theme_linux.conn == nil {
		return 0
	}
	return dbus_watches_poll_fds(g_theme_linux.watches[:g_theme_linux.watch_count], out)
}

@(private)
theme_linux_dispatch :: proc() {
	if !g_dbus.loaded || g_theme_linux.conn == nil {
		return
	}
	if g_dbus.connection_read_write == nil || g_dbus.connection_get_dispatch_status == nil || g_dbus.connection_dispatch == nil {
		return
	}
	conn := g_theme_linux.conn
	_ = g_dbus.connection_read_write(conn, 0)
	for g_dbus.connection_get_dispatch_status(conn) == DBUS_DISPATCH_DATA_REMAINS {
		_ = g_dbus.connection_dispatch(conn)
	}
}

@(private)
theme_linux_close :: proc() {
	if g_theme_linux.conn != nil && g_dbus.loaded {
		if g_theme_linux.filter_added && g_dbus.connection_remove_filter != nil {
			g_dbus.connection_remove_filter(g_theme_linux.conn, handle_theme_dbus_signal, nil)
		}
		if g_dbus.connection_close != nil {
			g_dbus.connection_close(g_theme_linux.conn)
		}
		if g_dbus.connection_unref != nil {
			g_dbus.connection_unref(g_theme_linux.conn)
		}
	}
	g_theme_linux.conn = nil
	g_theme_linux.watches = {}
	g_theme_linux.watch_count = 0
	g_theme_linux.filter_added = false
}

@(private)
theme_linux_shutdown :: proc() {
	theme_linux_close()
	g_theme_linux = {}
}

@(private)
backend_system_theme :: proc() -> System_Theme {
	ensure_theme_linux()
	theme_linux_dispatch()
	return g_last_theme
}
