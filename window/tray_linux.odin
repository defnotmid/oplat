package window

// Linux system tray backend implementing StatusNotifierItem (org.kde.StatusNotifierWatcher
// / org.kde.StatusNotifierItem) and com.canonical.dbusmenu over D-Bus via libdbus-1
// loaded at run time with core:dynlib.

import "base:runtime"
import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:strings"
import "core:sys/linux"

@(private)
DBUS_BUS_SESSION :: c.int(0)
@(private)
DBUS_HANDLER_RESULT_HANDLED :: c.int(0)
@(private)
DBUS_HANDLER_RESULT_NOT_YET_HANDLED :: c.int(1)
@(private)
DBUS_DISPATCH_DATA_REMAINS :: c.int(0)
@(private)
DBUS_REQUEST_NAME_REPLY_PRIMARY_OWNER :: c.int(1)

@(private)
DBUS_WATCH_READABLE :: c.uint(1 << 0)
@(private)
DBUS_WATCH_WRITABLE :: c.uint(1 << 1)
@(private)
DBUS_WATCH_ERROR :: c.uint(1 << 2)
@(private)
DBUS_WATCH_HANGUP :: c.uint(1 << 3)

@(private)
DBUS_TYPE_BYTE :: c.int('y')
@(private)
DBUS_TYPE_BOOLEAN :: c.int('b')
@(private)
DBUS_TYPE_INT32 :: c.int('i')
@(private)
DBUS_TYPE_UINT32 :: c.int('u')
@(private)
DBUS_TYPE_STRING :: c.int('s')
@(private)
DBUS_TYPE_OBJECT_PATH :: c.int('o')
@(private)
DBUS_TYPE_ARRAY :: c.int('a')
@(private)
DBUS_TYPE_VARIANT :: c.int('v')
@(private)
DBUS_TYPE_STRUCT :: c.int('r')
@(private)
DBUS_TYPE_DICT_ENTRY :: c.int('e')
@(private)
DBUS_TYPE_DOUBLE :: c.int('d')

@(private)
MAX_DBUS_WATCHES :: 8

@(private)
DBus_Error :: struct {
	name:    cstring,
	message: cstring,
	flags:   u32,
	_pad0:   u32,
	pad1:    rawptr,
}
#assert(size_of(DBus_Error) == 32)
#assert(offset_of(DBus_Error, name) == 0)
#assert(offset_of(DBus_Error, message) == 8)

@(private)
DBus_Message_Iter :: struct #align(8) {
	opaque: [9]u64,
}
#assert(size_of(DBus_Message_Iter) == 72)

@(private)
DBus_Object_Path_VTable :: struct {
	unregister_function: proc "c" (conn: rawptr, user_data: rawptr),
	message_function:    proc "c" (conn: rawptr, message: rawptr, user_data: rawptr) -> c.int,
	pad1:                rawptr,
	pad2:                rawptr,
	pad3:                rawptr,
	pad4:                rawptr,
}
#assert(size_of(DBus_Object_Path_VTable) == 48)
#assert(offset_of(DBus_Object_Path_VTable, message_function) == 8)

@(private)
DBus_Api :: struct {
	lib:                             dynlib.Library,
	loaded:                          bool,
	error_init:                      proc "c" (err: ^DBus_Error),
	error_free:                      proc "c" (err: ^DBus_Error),
	error_is_set:                    proc "c" (err: ^DBus_Error) -> u32,
	bus_get_private:                 proc "c" (type: c.int, err: ^DBus_Error) -> rawptr,
	bus_request_name:                proc "c" (conn: rawptr, name: cstring, flags: c.uint, err: ^DBus_Error) -> c.int,
	bus_add_match:                   proc "c" (conn: rawptr, rule: cstring, err: ^DBus_Error),
	connection_set_exit_on_disconn:  proc "c" (conn: rawptr, exit_on_disconnect: u32),
	connection_close:                proc "c" (conn: rawptr),
	connection_unref:                proc "c" (conn: rawptr),
	connection_flush:                proc "c" (conn: rawptr),
	connection_read_write:           proc "c" (conn: rawptr, timeout_ms: c.int) -> u32,
	connection_get_dispatch_status:  proc "c" (conn: rawptr) -> c.int,
	connection_dispatch:             proc "c" (conn: rawptr) -> c.int,
	connection_send:                 proc "c" (conn: rawptr, msg: rawptr, serial: ^u32) -> u32,
	connection_send_with_reply_blk:  proc "c" (conn: rawptr, msg: rawptr, timeout_ms: c.int, err: ^DBus_Error) -> rawptr,
	connection_register_object_path: proc "c" (conn: rawptr, path: cstring, vtable: ^DBus_Object_Path_VTable, user_data: rawptr) -> u32,
	connection_unregister_obj_path:  proc "c" (conn: rawptr, path: cstring) -> u32,
	connection_add_filter:           proc "c" (
		conn: rawptr,
		function: proc "c" (conn: rawptr, msg: rawptr, user_data: rawptr) -> c.int,
		user_data: rawptr,
		free_data_function: rawptr,
	) -> u32,
	connection_remove_filter:        proc "c" (
		conn: rawptr,
		function: proc "c" (conn: rawptr, msg: rawptr, user_data: rawptr) -> c.int,
		user_data: rawptr,
	),
	connection_set_watch_functions:  proc "c" (
		conn: rawptr,
		add_fn: proc "c" (watch: rawptr, data: rawptr) -> u32,
		remove_fn: proc "c" (watch: rawptr, data: rawptr),
		toggled_fn: proc "c" (watch: rawptr, data: rawptr),
		data: rawptr,
		free_data_fn: rawptr,
	) -> u32,
	watch_get_unix_fd:               proc "c" (watch: rawptr) -> c.int,
	watch_get_flags:                 proc "c" (watch: rawptr) -> c.uint,
	watch_get_enabled:               proc "c" (watch: rawptr) -> u32,
	watch_handle:                    proc "c" (watch: rawptr, flags: c.uint) -> u32,
	message_new_method_call:         proc "c" (bus_name, path, iface, method: cstring) -> rawptr,
	message_new_method_return:       proc "c" (call: rawptr) -> rawptr,
	message_new_error:               proc "c" (reply_to: rawptr, error_name, error_message: cstring) -> rawptr,
	message_new_signal:              proc "c" (path, iface, name: cstring) -> rawptr,
	message_unref:                   proc "c" (msg: rawptr),
	message_is_method_call:          proc "c" (msg: rawptr, iface, method: cstring) -> u32,
	message_is_signal:               proc "c" (msg: rawptr, iface, signal_name: cstring) -> u32,
	message_get_interface:           proc "c" (msg: rawptr) -> cstring,
	message_get_member:              proc "c" (msg: rawptr) -> cstring,
	message_iter_init:               proc "c" (msg: rawptr, iter: ^DBus_Message_Iter) -> u32,
	message_iter_next:               proc "c" (iter: ^DBus_Message_Iter) -> u32,
	message_iter_get_arg_type:       proc "c" (iter: ^DBus_Message_Iter) -> c.int,
	message_iter_recurse:            proc "c" (iter: ^DBus_Message_Iter, sub: ^DBus_Message_Iter),
	message_iter_get_basic:          proc "c" (iter: ^DBus_Message_Iter, val: rawptr),
	message_iter_init_append:        proc "c" (msg: rawptr, iter: ^DBus_Message_Iter),
	message_iter_append_basic:       proc "c" (iter: ^DBus_Message_Iter, type: c.int, val: rawptr) -> u32,
	message_iter_append_fixed_array: proc "c" (iter: ^DBus_Message_Iter, elem_type: c.int, val: rawptr, n_elements: c.int) -> u32,
	message_iter_open_container:     proc "c" (iter: ^DBus_Message_Iter, type: c.int, sig: cstring, sub: ^DBus_Message_Iter) -> u32,
	message_iter_close_container:    proc "c" (iter: ^DBus_Message_Iter, sub: ^DBus_Message_Iter) -> u32,
}

@(private)
g_dbus: DBus_Api

@(private)
Backend_Tray :: struct {
	conn:         rawptr,
	handle:       Tray,
	slot_idx:     u16,
	bus_buf:      [64]u8,
	bus_cstr:     cstring,
	id_buf:       [64]u8,
	id_cstr:      cstring,
	tooltip_cstr: cstring,
	item_labels:  [MAX_TRAY_ITEMS]cstring,
	icon_argb:    []u8,
	icon_w:       i32,
	icon_h:       i32,
	watches:      [MAX_DBUS_WATCHES]rawptr,
	watch_count:  int,
	has_menu:     bool,
	sni_reg:      bool,
	menu_reg:     bool,
}

@(private)
load_dbus_sym :: proc(lib: dynlib.Library, dst: ^$T, name: string) -> bool {
	ptr, ok := dynlib.symbol_address(lib, name)
	if !ok || ptr == nil {
		return false
	}
	dst^ = (^T)(&ptr)^
	return true
}

@(private)
ensure_dbus :: proc() -> bool {
	if g_dbus.loaded {
		return true
	}
	lib, ok := dynlib.load_library("libdbus-1.so.3")
	if !ok {
		lib, ok = dynlib.load_library("libdbus-1.so")
	}
	if !ok {
		return false
	}

	all_ok := true
	all_ok &= load_dbus_sym(lib, &g_dbus.error_init, "dbus_error_init")
	all_ok &= load_dbus_sym(lib, &g_dbus.error_free, "dbus_error_free")
	all_ok &= load_dbus_sym(lib, &g_dbus.error_is_set, "dbus_error_is_set")
	all_ok &= load_dbus_sym(lib, &g_dbus.bus_get_private, "dbus_bus_get_private")
	all_ok &= load_dbus_sym(lib, &g_dbus.bus_request_name, "dbus_bus_request_name")
	all_ok &= load_dbus_sym(lib, &g_dbus.bus_add_match, "dbus_bus_add_match")
	all_ok &= load_dbus_sym(lib, &g_dbus.connection_set_exit_on_disconn, "dbus_connection_set_exit_on_disconnect")
	all_ok &= load_dbus_sym(lib, &g_dbus.connection_close, "dbus_connection_close")
	all_ok &= load_dbus_sym(lib, &g_dbus.connection_unref, "dbus_connection_unref")
	all_ok &= load_dbus_sym(lib, &g_dbus.connection_flush, "dbus_connection_flush")
	all_ok &= load_dbus_sym(lib, &g_dbus.connection_read_write, "dbus_connection_read_write")
	all_ok &= load_dbus_sym(lib, &g_dbus.connection_get_dispatch_status, "dbus_connection_get_dispatch_status")
	all_ok &= load_dbus_sym(lib, &g_dbus.connection_dispatch, "dbus_connection_dispatch")
	all_ok &= load_dbus_sym(lib, &g_dbus.connection_send, "dbus_connection_send")
	all_ok &= load_dbus_sym(lib, &g_dbus.connection_send_with_reply_blk, "dbus_connection_send_with_reply_and_block")
	all_ok &= load_dbus_sym(lib, &g_dbus.connection_register_object_path, "dbus_connection_register_object_path")
	all_ok &= load_dbus_sym(lib, &g_dbus.connection_unregister_obj_path, "dbus_connection_unregister_object_path")
	all_ok &= load_dbus_sym(lib, &g_dbus.connection_add_filter, "dbus_connection_add_filter")
	all_ok &= load_dbus_sym(lib, &g_dbus.connection_remove_filter, "dbus_connection_remove_filter")
	all_ok &= load_dbus_sym(lib, &g_dbus.connection_set_watch_functions, "dbus_connection_set_watch_functions")
	all_ok &= load_dbus_sym(lib, &g_dbus.watch_get_unix_fd, "dbus_watch_get_unix_fd")
	all_ok &= load_dbus_sym(lib, &g_dbus.watch_get_flags, "dbus_watch_get_flags")
	all_ok &= load_dbus_sym(lib, &g_dbus.watch_get_enabled, "dbus_watch_get_enabled")
	all_ok &= load_dbus_sym(lib, &g_dbus.watch_handle, "dbus_watch_handle")
	all_ok &= load_dbus_sym(lib, &g_dbus.message_new_method_call, "dbus_message_new_method_call")
	all_ok &= load_dbus_sym(lib, &g_dbus.message_new_method_return, "dbus_message_new_method_return")
	all_ok &= load_dbus_sym(lib, &g_dbus.message_new_error, "dbus_message_new_error")
	all_ok &= load_dbus_sym(lib, &g_dbus.message_new_signal, "dbus_message_new_signal")
	all_ok &= load_dbus_sym(lib, &g_dbus.message_unref, "dbus_message_unref")
	all_ok &= load_dbus_sym(lib, &g_dbus.message_is_method_call, "dbus_message_is_method_call")
	all_ok &= load_dbus_sym(lib, &g_dbus.message_is_signal, "dbus_message_is_signal")
	all_ok &= load_dbus_sym(lib, &g_dbus.message_get_interface, "dbus_message_get_interface")
	all_ok &= load_dbus_sym(lib, &g_dbus.message_get_member, "dbus_message_get_member")
	all_ok &= load_dbus_sym(lib, &g_dbus.message_iter_init, "dbus_message_iter_init")
	all_ok &= load_dbus_sym(lib, &g_dbus.message_iter_next, "dbus_message_iter_next")
	all_ok &= load_dbus_sym(lib, &g_dbus.message_iter_get_arg_type, "dbus_message_iter_get_arg_type")
	all_ok &= load_dbus_sym(lib, &g_dbus.message_iter_recurse, "dbus_message_iter_recurse")
	all_ok &= load_dbus_sym(lib, &g_dbus.message_iter_get_basic, "dbus_message_iter_get_basic")
	all_ok &= load_dbus_sym(lib, &g_dbus.message_iter_init_append, "dbus_message_iter_init_append")
	all_ok &= load_dbus_sym(lib, &g_dbus.message_iter_append_basic, "dbus_message_iter_append_basic")
	all_ok &= load_dbus_sym(lib, &g_dbus.message_iter_append_fixed_array, "dbus_message_iter_append_fixed_array")
	all_ok &= load_dbus_sym(lib, &g_dbus.message_iter_open_container, "dbus_message_iter_open_container")
	all_ok &= load_dbus_sym(lib, &g_dbus.message_iter_close_container, "dbus_message_iter_close_container")

	if !all_ok {
		dynlib.unload_library(lib)
		g_dbus = {}
		return false
	}
	g_dbus.lib = lib
	g_dbus.loaded = true
	return true
}

@(private)
dbus_watch_list_add :: proc "contextless" (watches: ^[MAX_DBUS_WATCHES]rawptr, count: ^int, watch: rawptr) {
	for i := 0; i < count^; i += 1 {
		if watches[i] == watch {
			return
		}
	}
	if count^ < MAX_DBUS_WATCHES {
		watches[count^] = watch
		count^ += 1
	}
}

@(private)
dbus_watch_list_remove :: proc "contextless" (watches: ^[MAX_DBUS_WATCHES]rawptr, count: ^int, watch: rawptr) {
	for i := 0; i < count^; i += 1 {
		if watches[i] == watch {
			watches[i] = watches[count^ - 1]
			watches[count^ - 1] = nil
			count^ -= 1
			return
		}
	}
}

@(private)
dbus_watches_poll_fds :: proc(watches: []rawptr, out: []linux.Poll_Fd) -> int {
	if !g_dbus.loaded {
		return 0
	}
	count := 0
	for w in watches {
		if count >= len(out) {
			break
		}
		if w == nil || g_dbus.watch_get_enabled(w) == 0 {
			continue
		}
		fd := g_dbus.watch_get_unix_fd(w)
		if fd < 0 {
			continue
		}
		flags := g_dbus.watch_get_flags(w)
		ev: linux.Fd_Poll_Events
		if (flags & DBUS_WATCH_READABLE) != 0 {
			ev += {.IN}
		}
		if (flags & DBUS_WATCH_WRITABLE) != 0 {
			ev += {.OUT}
		}
		if ev == {} {
			continue
		}
		out[count] = linux.Poll_Fd{
			fd     = linux.Fd(fd),
			events = ev,
		}
		count += 1
	}
	return count
}

@(private)
dbus_add_watch :: proc "c" (watch: rawptr, data: rawptr) -> u32 {
	if data == nil || watch == nil {
		return 1
	}
	b := (^Backend_Tray)(data)
	dbus_watch_list_add(&b.watches, &b.watch_count, watch)
	return 1
}

@(private)
dbus_remove_watch :: proc "c" (watch: rawptr, data: rawptr) {
	if data == nil || watch == nil {
		return
	}
	b := (^Backend_Tray)(data)
	dbus_watch_list_remove(&b.watches, &b.watch_count, watch)
}

@(private)
dbus_toggle_watch :: proc "c" (watch: rawptr, data: rawptr) {
	_ = watch
	_ = data
}

@(private)
dbus_append_str_variant :: proc(iter: ^DBus_Message_Iter, type: c.int, sig: cstring, val: rawptr) -> bool {
	v: DBus_Message_Iter
	if g_dbus.message_iter_open_container(iter, DBUS_TYPE_VARIANT, sig, &v) == 0 {
		return false
	}
	ok := g_dbus.message_iter_append_basic(&v, type, val) != 0
	ok &= g_dbus.message_iter_close_container(iter, &v) != 0
	return ok
}

@(private)
dbus_append_pixmap_array :: proc(iter: ^DBus_Message_Iter, b: ^Backend_Tray, include_icon: bool) -> bool {
	arr: DBus_Message_Iter
	if g_dbus.message_iter_open_container(iter, DBUS_TYPE_ARRAY, "(iiay)", &arr) == 0 {
		return false
	}
	ok := true
	if include_icon && len(b.icon_argb) > 0 {
		st, bytes_arr: DBus_Message_Iter
		ok &= g_dbus.message_iter_open_container(&arr, DBUS_TYPE_STRUCT, nil, &st) != 0
		w := b.icon_w
		h := b.icon_h
		ok &= g_dbus.message_iter_append_basic(&st, DBUS_TYPE_INT32, &w) != 0
		ok &= g_dbus.message_iter_append_basic(&st, DBUS_TYPE_INT32, &h) != 0
		ok &= g_dbus.message_iter_open_container(&st, DBUS_TYPE_ARRAY, "y", &bytes_arr) != 0
		ptr := raw_data(b.icon_argb)
		ok &= g_dbus.message_iter_append_fixed_array(&bytes_arr, DBUS_TYPE_BYTE, &ptr, c.int(len(b.icon_argb))) != 0
		ok &= g_dbus.message_iter_close_container(&st, &bytes_arr) != 0
		ok &= g_dbus.message_iter_close_container(&arr, &st) != 0
	}
	ok &= g_dbus.message_iter_close_container(iter, &arr) != 0
	return ok
}

@(private)
dbus_append_tooltip_value :: proc(iter: ^DBus_Message_Iter, b: ^Backend_Tray) -> bool {
	st: DBus_Message_Iter
	if g_dbus.message_iter_open_container(iter, DBUS_TYPE_STRUCT, nil, &st) == 0 {
		return false
	}
	empty: cstring = ""
	tip := b.tooltip_cstr if b.tooltip_cstr != nil else empty
	ok := g_dbus.message_iter_append_basic(&st, DBUS_TYPE_STRING, &empty) != 0
	ok &= dbus_append_pixmap_array(&st, b, false)
	ok &= g_dbus.message_iter_append_basic(&st, DBUS_TYPE_STRING, &tip) != 0
	ok &= g_dbus.message_iter_append_basic(&st, DBUS_TYPE_STRING, &empty) != 0
	ok &= g_dbus.message_iter_close_container(iter, &st) != 0
	return ok
}

@(private)
append_sni_property_variant :: proc(iter: ^DBus_Message_Iter, b: ^Backend_Tray, prop: string) -> (ok: bool, found: bool) {
	empty: cstring = ""
	tip := b.tooltip_cstr if b.tooltip_cstr != nil else empty
	switch prop {
	case "Category":
		v: cstring = "ApplicationStatus"
		return dbus_append_str_variant(iter, DBUS_TYPE_STRING, "s", &v), true
	case "Id":
		v := b.id_cstr
		return dbus_append_str_variant(iter, DBUS_TYPE_STRING, "s", &v), true
	case "Title":
		v := tip
		return dbus_append_str_variant(iter, DBUS_TYPE_STRING, "s", &v), true
	case "Status":
		v: cstring = "Active"
		return dbus_append_str_variant(iter, DBUS_TYPE_STRING, "s", &v), true
	case "WindowId":
		v := u32(0)
		return dbus_append_str_variant(iter, DBUS_TYPE_UINT32, "u", &v), true
	case "ItemIsMenu":
		v := u32(0)
		return dbus_append_str_variant(iter, DBUS_TYPE_BOOLEAN, "b", &v), true
	case "Menu":
		if !b.has_menu {
			return false, false
		}
		v: cstring = "/MenuBar"
		return dbus_append_str_variant(iter, DBUS_TYPE_OBJECT_PATH, "o", &v), true
	case "IconName":
		v := empty
		return dbus_append_str_variant(iter, DBUS_TYPE_STRING, "s", &v), true
	case "IconPixmap":
		vr: DBus_Message_Iter
		if g_dbus.message_iter_open_container(iter, DBUS_TYPE_VARIANT, "a(iiay)", &vr) == 0 {
			return false, true
		}
		res := dbus_append_pixmap_array(&vr, b, true)
		res &= g_dbus.message_iter_close_container(iter, &vr) != 0
		return res, true
	case "OverlayIconName", "AttentionIconName", "AttentionMovieName":
		v := empty
		return dbus_append_str_variant(iter, DBUS_TYPE_STRING, "s", &v), true
	case "OverlayIconPixmap", "AttentionIconPixmap":
		vr: DBus_Message_Iter
		if g_dbus.message_iter_open_container(iter, DBUS_TYPE_VARIANT, "a(iiay)", &vr) == 0 {
			return false, true
		}
		res := dbus_append_pixmap_array(&vr, b, false)
		res &= g_dbus.message_iter_close_container(iter, &vr) != 0
		return res, true
	case "ToolTip":
		vr: DBus_Message_Iter
		if g_dbus.message_iter_open_container(iter, DBUS_TYPE_VARIANT, "(sa(iiay)ss)", &vr) == 0 {
			return false, true
		}
		res := dbus_append_tooltip_value(&vr, b)
		res &= g_dbus.message_iter_close_container(iter, &vr) != 0
		return res, true
	}
	return false, false
}

@(private)
append_dict_entry_sni :: proc(dict: ^DBus_Message_Iter, b: ^Backend_Tray, prop: string) -> bool {
	entry: DBus_Message_Iter
	if g_dbus.message_iter_open_container(dict, DBUS_TYPE_DICT_ENTRY, nil, &entry) == 0 {
		return false
	}
	key := strings.clone_to_cstring(prop, context.temp_allocator)
	ok := g_dbus.message_iter_append_basic(&entry, DBUS_TYPE_STRING, &key) != 0
	v_ok, found := append_sni_property_variant(&entry, b, prop)
	ok &= v_ok && found
	ok &= g_dbus.message_iter_close_container(dict, &entry) != 0
	return ok
}

@(private)
dbus_send_msg :: proc(conn: rawptr, msg: rawptr) {
	if msg == nil {
		return
	}
	defer g_dbus.message_unref(msg)
	_ = g_dbus.connection_send(conn, msg, nil)
}

@(private)
dbus_reply_error :: proc(conn, req: rawptr, err_name, err_msg: cstring) {
	reply := g_dbus.message_new_error(req, err_name, err_msg)
	dbus_send_msg(conn, reply)
}

@(private)
dbus_reply_empty :: proc(conn, req: rawptr) {
	reply := g_dbus.message_new_method_return(req)
	dbus_send_msg(conn, reply)
}

@(private)
SNI_INTROSPECT_XML: cstring = `<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN"
"http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
<node>
  <interface name="org.freedesktop.DBus.Properties">
    <method name="Get"><arg name="interface" type="s" direction="in"/><arg name="property" type="s" direction="in"/><arg name="value" type="v" direction="out"/></method>
    <method name="GetAll"><arg name="interface" type="s" direction="in"/><arg name="properties" type="a{sv}" direction="out"/></method>
  </interface>
  <interface name="org.kde.StatusNotifierItem">
    <method name="Activate"><arg name="x" type="i" direction="in"/><arg name="y" type="i" direction="in"/></method>
    <method name="SecondaryActivate"><arg name="x" type="i" direction="in"/><arg name="y" type="i" direction="in"/></method>
    <method name="ContextMenu"><arg name="x" type="i" direction="in"/><arg name="y" type="i" direction="in"/></method>
    <method name="Scroll"><arg name="delta" type="i" direction="in"/><arg name="orientation" type="s" direction="in"/></method>
    <signal name="NewTitle"/>
    <signal name="NewToolTip"/>
    <signal name="NewIcon"/>
    <signal name="NewStatus"><arg name="status" type="s"/></signal>
    <property name="Category" type="s" access="read"/>
    <property name="Id" type="s" access="read"/>
    <property name="Title" type="s" access="read"/>
    <property name="Status" type="s" access="read"/>
    <property name="WindowId" type="u" access="read"/>
    <property name="ItemIsMenu" type="b" access="read"/>
    <property name="Menu" type="o" access="read"/>
    <property name="IconName" type="s" access="read"/>
    <property name="IconPixmap" type="a(iiay)" access="read"/>
    <property name="ToolTip" type="(sa(iiay)ss)" access="read"/>
  </interface>
</node>`

@(private)
MENU_INTROSPECT_XML: cstring = `<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN"
"http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
<node>
  <interface name="org.freedesktop.DBus.Properties">
    <method name="Get"><arg name="interface" type="s" direction="in"/><arg name="property" type="s" direction="in"/><arg name="value" type="v" direction="out"/></method>
    <method name="GetAll"><arg name="interface" type="s" direction="in"/><arg name="properties" type="a{sv}" direction="out"/></method>
  </interface>
  <interface name="com.canonical.dbusmenu">
    <method name="GetLayout"><arg name="parentId" type="i" direction="in"/><arg name="recursionDepth" type="i" direction="in"/><arg name="propertyNames" type="as" direction="in"/><arg name="revision" type="u" direction="out"/><arg name="layout" type="(ia{sv}av)" direction="out"/></method>
    <method name="GetGroupProperties"><arg name="ids" type="ai" direction="in"/><arg name="propertyNames" type="as" direction="in"/><arg name="properties" type="a(ia{sv})" direction="out"/></method>
    <method name="GetProperty"><arg name="id" type="i" direction="in"/><arg name="name" type="s" direction="in"/><arg name="value" type="v" direction="out"/></method>
    <method name="Event"><arg name="id" type="i" direction="in"/><arg name="eventId" type="s" direction="in"/><arg name="data" type="v" direction="in"/><arg name="timestamp" type="u" direction="in"/></method>
    <method name="AboutToShow"><arg name="id" type="i" direction="in"/><arg name="needUpdate" type="b" direction="out"/></method>
    <property name="Version" type="u" access="read"/>
    <property name="TextDirection" type="s" access="read"/>
    <property name="Status" type="s" access="read"/>
    <property name="IconThemePath" type="as" access="read"/>
  </interface>
</node>`

@(private)
handle_sni_message :: proc "c" (conn: rawptr, msg: rawptr, user_data: rawptr) -> c.int {
	if user_data == nil {
		return DBUS_HANDLER_RESULT_NOT_YET_HANDLED
	}
	context = runtime.default_context()
	slot := (^Tray_Slot)(user_data)
	if !slot.active {
		return DBUS_HANDLER_RESULT_NOT_YET_HANDLED
	}
	b := &slot.backend

	if g_dbus.message_is_method_call(msg, "org.freedesktop.DBus.Introspectable", "Introspect") != 0 {
		reply := g_dbus.message_new_method_return(msg)
		if reply != nil {
			it: DBus_Message_Iter
			g_dbus.message_iter_init_append(reply, &it)
			xml := SNI_INTROSPECT_XML
			_ = g_dbus.message_iter_append_basic(&it, DBUS_TYPE_STRING, &xml)
			dbus_send_msg(conn, reply)
		}
		return DBUS_HANDLER_RESULT_HANDLED
	}

	if g_dbus.message_is_method_call(msg, "org.freedesktop.DBus.Properties", "Get") != 0 {
		it: DBus_Message_Iter
		iface_c, prop_c: cstring
		if g_dbus.message_iter_init(msg, &it) != 0 &&
		   g_dbus.message_iter_get_arg_type(&it) == DBUS_TYPE_STRING {
			g_dbus.message_iter_get_basic(&it, &iface_c)
			if g_dbus.message_iter_next(&it) != 0 &&
			   g_dbus.message_iter_get_arg_type(&it) == DBUS_TYPE_STRING {
				g_dbus.message_iter_get_basic(&it, &prop_c)
			}
		}
		if iface_c == nil || prop_c == nil || string(iface_c) != "org.kde.StatusNotifierItem" {
			dbus_reply_error(conn, msg, "org.freedesktop.DBus.Error.UnknownProperty", "unknown property")
			return DBUS_HANDLER_RESULT_HANDLED
		}
		reply := g_dbus.message_new_method_return(msg)
		if reply != nil {
			out_it: DBus_Message_Iter
			g_dbus.message_iter_init_append(reply, &out_it)
			ok, found := append_sni_property_variant(&out_it, b, string(prop_c))
			if ok && found {
				dbus_send_msg(conn, reply)
			} else {
				g_dbus.message_unref(reply)
				dbus_reply_error(conn, msg, "org.freedesktop.DBus.Error.UnknownProperty", "unknown property")
			}
		}
		return DBUS_HANDLER_RESULT_HANDLED
	}

	if g_dbus.message_is_method_call(msg, "org.freedesktop.DBus.Properties", "GetAll") != 0 {
		it: DBus_Message_Iter
		iface_c: cstring
		if g_dbus.message_iter_init(msg, &it) != 0 && g_dbus.message_iter_get_arg_type(&it) == DBUS_TYPE_STRING {
			g_dbus.message_iter_get_basic(&it, &iface_c)
		}
		iface := string(iface_c) if iface_c != nil else ""
		if iface != "" && iface != "org.kde.StatusNotifierItem" {
			dbus_reply_error(conn, msg, "org.freedesktop.DBus.Error.InvalidArgs", "unknown interface")
			return DBUS_HANDLER_RESULT_HANDLED
		}
		reply := g_dbus.message_new_method_return(msg)
		if reply != nil {
			out_it, dict: DBus_Message_Iter
			g_dbus.message_iter_init_append(reply, &out_it)
			_ = g_dbus.message_iter_open_container(&out_it, DBUS_TYPE_ARRAY, "{sv}", &dict)
			sni_props := []string{
				"Category", "Id", "Title", "Status", "WindowId",
				"ItemIsMenu", "IconName", "IconPixmap",
				"OverlayIconName", "OverlayIconPixmap",
				"AttentionIconName", "AttentionIconPixmap",
				"ToolTip",
			}
			for p in sni_props {
				_ = append_dict_entry_sni(&dict, b, p)
			}
			if b.has_menu {
				_ = append_dict_entry_sni(&dict, b, "Menu")
			}
			_ = g_dbus.message_iter_close_container(&out_it, &dict)
			dbus_send_msg(conn, reply)
		}
		return DBUS_HANDLER_RESULT_HANDLED
	}

	if g_dbus.message_is_method_call(msg, "org.kde.StatusNotifierItem", "Activate") != 0 {
		push_event(Event{
			kind      = .Tray,
			tray      = b.handle,
			tray_item = 0,
		})
		dbus_reply_empty(conn, msg)
		return DBUS_HANDLER_RESULT_HANDLED
	}

	if g_dbus.message_is_method_call(msg, "org.kde.StatusNotifierItem", "SecondaryActivate") != 0 ||
	   g_dbus.message_is_method_call(msg, "org.kde.StatusNotifierItem", "ContextMenu") != 0 ||
	   g_dbus.message_is_method_call(msg, "org.kde.StatusNotifierItem", "Scroll") != 0 {
		dbus_reply_empty(conn, msg)
		return DBUS_HANDLER_RESULT_HANDLED
	}

	return DBUS_HANDLER_RESULT_NOT_YET_HANDLED
}

@(private)
append_menu_item_props :: proc(dict: ^DBus_Message_Iter, slot: ^Tray_Slot, menu_id: i32) -> bool {
	if menu_id == 0 {
		entry: DBus_Message_Iter
		if g_dbus.message_iter_open_container(dict, DBUS_TYPE_DICT_ENTRY, nil, &entry) == 0 {
			return false
		}
		k: cstring = "children-display"
		v: cstring = "submenu"
		ok := g_dbus.message_iter_append_basic(&entry, DBUS_TYPE_STRING, &k) != 0
		ok &= dbus_append_str_variant(&entry, DBUS_TYPE_STRING, "s", &v)
		ok &= g_dbus.message_iter_close_container(dict, &entry) != 0
		return ok
	}
	idx := int(menu_id) - 1
	if idx < 0 || idx >= slot.item_count {
		return true
	}

	append_bool_entry :: proc(d: ^DBus_Message_Iter, name: cstring, val: u32) -> bool {
		e: DBus_Message_Iter
		if g_dbus.message_iter_open_container(d, DBUS_TYPE_DICT_ENTRY, nil, &e) == 0 {
			return false
		}
		k := name
		v := val
		ok := g_dbus.message_iter_append_basic(&e, DBUS_TYPE_STRING, &k) != 0
		ok &= dbus_append_str_variant(&e, DBUS_TYPE_BOOLEAN, "b", &v)
		ok &= g_dbus.message_iter_close_container(d, &e) != 0
		return ok
	}

	append_str_entry :: proc(d: ^DBus_Message_Iter, name, val: cstring) -> bool {
		e: DBus_Message_Iter
		if g_dbus.message_iter_open_container(d, DBUS_TYPE_DICT_ENTRY, nil, &e) == 0 {
			return false
		}
		k := name
		v := val
		ok := g_dbus.message_iter_append_basic(&e, DBUS_TYPE_STRING, &k) != 0
		ok &= dbus_append_str_variant(&e, DBUS_TYPE_STRING, "s", &v)
		ok &= g_dbus.message_iter_close_container(d, &e) != 0
		return ok
	}

	label := slot.backend.item_labels[idx]
	if label == nil {
		return append_str_entry(dict, "type", "separator") && append_bool_entry(dict, "visible", 1)
	}
	return append_str_entry(dict, "label", label) &&
	       append_bool_entry(dict, "enabled", 1) &&
	       append_bool_entry(dict, "visible", 1)
}

@(private)
append_menu_node :: proc(parent_iter: ^DBus_Message_Iter, slot: ^Tray_Slot, menu_id: i32, include_children: bool) -> bool {
	st, dict, children: DBus_Message_Iter
	if g_dbus.message_iter_open_container(parent_iter, DBUS_TYPE_STRUCT, nil, &st) == 0 {
		return false
	}
	id_val := menu_id
	ok := g_dbus.message_iter_append_basic(&st, DBUS_TYPE_INT32, &id_val) != 0
	ok &= g_dbus.message_iter_open_container(&st, DBUS_TYPE_ARRAY, "{sv}", &dict) != 0
	ok &= append_menu_item_props(&dict, slot, menu_id)
	ok &= g_dbus.message_iter_close_container(&st, &dict) != 0

	ok &= g_dbus.message_iter_open_container(&st, DBUS_TYPE_ARRAY, "v", &children) != 0
	if menu_id == 0 && include_children {
		for i := 0; i < slot.item_count; i += 1 {
			child_var: DBus_Message_Iter
			ok &= g_dbus.message_iter_open_container(&children, DBUS_TYPE_VARIANT, "(ia{sv}av)", &child_var) != 0
			ok &= append_menu_node(&child_var, slot, i32(i + 1), false)
			ok &= g_dbus.message_iter_close_container(&children, &child_var) != 0
		}
	}
	ok &= g_dbus.message_iter_close_container(&st, &children) != 0
	ok &= g_dbus.message_iter_close_container(parent_iter, &st) != 0
	return ok
}

@(private)
handle_menu_message :: proc "c" (conn: rawptr, msg: rawptr, user_data: rawptr) -> c.int {
	if user_data == nil {
		return DBUS_HANDLER_RESULT_NOT_YET_HANDLED
	}
	context = runtime.default_context()
	slot := (^Tray_Slot)(user_data)
	if !slot.active || !slot.backend.has_menu {
		return DBUS_HANDLER_RESULT_NOT_YET_HANDLED
	}
	b := &slot.backend

	if g_dbus.message_is_method_call(msg, "org.freedesktop.DBus.Introspectable", "Introspect") != 0 {
		reply := g_dbus.message_new_method_return(msg)
		if reply != nil {
			it: DBus_Message_Iter
			g_dbus.message_iter_init_append(reply, &it)
			xml := MENU_INTROSPECT_XML
			_ = g_dbus.message_iter_append_basic(&it, DBUS_TYPE_STRING, &xml)
			dbus_send_msg(conn, reply)
		}
		return DBUS_HANDLER_RESULT_HANDLED
	}

	if g_dbus.message_is_method_call(msg, "org.freedesktop.DBus.Properties", "Get") != 0 {
		it: DBus_Message_Iter
		prop_c: cstring
		if g_dbus.message_iter_init(msg, &it) != 0 && g_dbus.message_iter_next(&it) != 0 && g_dbus.message_iter_get_arg_type(&it) == DBUS_TYPE_STRING {
			g_dbus.message_iter_get_basic(&it, &prop_c)
		}
		prop := string(prop_c) if prop_c != nil else ""
		reply := g_dbus.message_new_method_return(msg)
		if reply != nil {
			out_it: DBus_Message_Iter
			g_dbus.message_iter_init_append(reply, &out_it)
			ok := true
			switch prop {
			case "Version":
				v := u32(3)
				ok = dbus_append_str_variant(&out_it, DBUS_TYPE_UINT32, "u", &v)
			case "TextDirection":
				v: cstring = "ltr"
				ok = dbus_append_str_variant(&out_it, DBUS_TYPE_STRING, "s", &v)
			case "Status":
				v: cstring = "normal"
				ok = dbus_append_str_variant(&out_it, DBUS_TYPE_STRING, "s", &v)
			case "IconThemePath":
				vr, arr: DBus_Message_Iter
				ok = g_dbus.message_iter_open_container(&out_it, DBUS_TYPE_VARIANT, "as", &vr) != 0
				ok &= g_dbus.message_iter_open_container(&vr, DBUS_TYPE_ARRAY, "s", &arr) != 0
				ok &= g_dbus.message_iter_close_container(&vr, &arr) != 0
				ok &= g_dbus.message_iter_close_container(&out_it, &vr) != 0
			case:
				g_dbus.message_unref(reply)
				dbus_reply_error(conn, msg, "org.freedesktop.DBus.Error.UnknownProperty", "unknown property")
				return DBUS_HANDLER_RESULT_HANDLED
			}
			if ok {
				dbus_send_msg(conn, reply)
			} else {
				g_dbus.message_unref(reply)
			}
		}
		return DBUS_HANDLER_RESULT_HANDLED
	}

	if g_dbus.message_is_method_call(msg, "org.freedesktop.DBus.Properties", "GetAll") != 0 {
		reply := g_dbus.message_new_method_return(msg)
		if reply != nil {
			out_it, dict, entry, vr, arr: DBus_Message_Iter
			g_dbus.message_iter_init_append(reply, &out_it)
			_ = g_dbus.message_iter_open_container(&out_it, DBUS_TYPE_ARRAY, "{sv}", &dict)
			// Version
			_ = g_dbus.message_iter_open_container(&dict, DBUS_TYPE_DICT_ENTRY, nil, &entry)
			k: cstring = "Version"
			ver := u32(3)
			_ = g_dbus.message_iter_append_basic(&entry, DBUS_TYPE_STRING, &k)
			_ = dbus_append_str_variant(&entry, DBUS_TYPE_UINT32, "u", &ver)
			_ = g_dbus.message_iter_close_container(&dict, &entry)
			// TextDirection
			_ = g_dbus.message_iter_open_container(&dict, DBUS_TYPE_DICT_ENTRY, nil, &entry)
			k = "TextDirection"
			td: cstring = "ltr"
			_ = g_dbus.message_iter_append_basic(&entry, DBUS_TYPE_STRING, &k)
			_ = dbus_append_str_variant(&entry, DBUS_TYPE_STRING, "s", &td)
			_ = g_dbus.message_iter_close_container(&dict, &entry)
			// Status
			_ = g_dbus.message_iter_open_container(&dict, DBUS_TYPE_DICT_ENTRY, nil, &entry)
			k = "Status"
			st_str: cstring = "normal"
			_ = g_dbus.message_iter_append_basic(&entry, DBUS_TYPE_STRING, &k)
			_ = dbus_append_str_variant(&entry, DBUS_TYPE_STRING, "s", &st_str)
			_ = g_dbus.message_iter_close_container(&dict, &entry)
			// IconThemePath
			_ = g_dbus.message_iter_open_container(&dict, DBUS_TYPE_DICT_ENTRY, nil, &entry)
			k = "IconThemePath"
			_ = g_dbus.message_iter_append_basic(&entry, DBUS_TYPE_STRING, &k)
			_ = g_dbus.message_iter_open_container(&entry, DBUS_TYPE_VARIANT, "as", &vr)
			_ = g_dbus.message_iter_open_container(&vr, DBUS_TYPE_ARRAY, "s", &arr)
			_ = g_dbus.message_iter_close_container(&vr, &arr)
			_ = g_dbus.message_iter_close_container(&entry, &vr)
			_ = g_dbus.message_iter_close_container(&dict, &entry)
			_ = g_dbus.message_iter_close_container(&out_it, &dict)
			dbus_send_msg(conn, reply)
		}
		return DBUS_HANDLER_RESULT_HANDLED
	}

	if g_dbus.message_is_method_call(msg, "com.canonical.dbusmenu", "GetLayout") != 0 {
		parent_id: i32
		rec_depth: i32 = -1
		it: DBus_Message_Iter
		if g_dbus.message_iter_init(msg, &it) != 0 && g_dbus.message_iter_get_arg_type(&it) == DBUS_TYPE_INT32 {
			g_dbus.message_iter_get_basic(&it, &parent_id)
			if g_dbus.message_iter_next(&it) != 0 && g_dbus.message_iter_get_arg_type(&it) == DBUS_TYPE_INT32 {
				g_dbus.message_iter_get_basic(&it, &rec_depth)
			}
		}
		reply := g_dbus.message_new_method_return(msg)
		if reply != nil {
			out_it: DBus_Message_Iter
			g_dbus.message_iter_init_append(reply, &out_it)
			rev := u32(1)
			_ = g_dbus.message_iter_append_basic(&out_it, DBUS_TYPE_UINT32, &rev)
			_ = append_menu_node(&out_it, slot, parent_id, rec_depth != 0)
			dbus_send_msg(conn, reply)
		}
		return DBUS_HANDLER_RESULT_HANDLED
	}

	if g_dbus.message_is_method_call(msg, "com.canonical.dbusmenu", "GetGroupProperties") != 0 {
		reply := g_dbus.message_new_method_return(msg)
		if reply != nil {
			out_it, arr_out, st, dict: DBus_Message_Iter
			g_dbus.message_iter_init_append(reply, &out_it)
			_ = g_dbus.message_iter_open_container(&out_it, DBUS_TYPE_ARRAY, "(ia{sv})", &arr_out)
			it, ids_it: DBus_Message_Iter
			if g_dbus.message_iter_init(msg, &it) != 0 && g_dbus.message_iter_get_arg_type(&it) == DBUS_TYPE_ARRAY {
				g_dbus.message_iter_recurse(&it, &ids_it)
				for g_dbus.message_iter_get_arg_type(&ids_it) == DBUS_TYPE_INT32 {
					mid: i32
					g_dbus.message_iter_get_basic(&ids_it, &mid)
					if mid >= 0 && int(mid) <= slot.item_count {
						_ = g_dbus.message_iter_open_container(&arr_out, DBUS_TYPE_STRUCT, nil, &st)
						_ = g_dbus.message_iter_append_basic(&st, DBUS_TYPE_INT32, &mid)
						_ = g_dbus.message_iter_open_container(&st, DBUS_TYPE_ARRAY, "{sv}", &dict)
						_ = append_menu_item_props(&dict, slot, mid)
						_ = g_dbus.message_iter_close_container(&st, &dict)
						_ = g_dbus.message_iter_close_container(&arr_out, &st)
					}
					_ = g_dbus.message_iter_next(&ids_it)
				}
			}
			_ = g_dbus.message_iter_close_container(&out_it, &arr_out)
			dbus_send_msg(conn, reply)
		}
		return DBUS_HANDLER_RESULT_HANDLED
	}

	if g_dbus.message_is_method_call(msg, "com.canonical.dbusmenu", "GetProperty") != 0 {
		mid: i32
		prop_c: cstring
		it: DBus_Message_Iter
		if g_dbus.message_iter_init(msg, &it) != 0 && g_dbus.message_iter_get_arg_type(&it) == DBUS_TYPE_INT32 {
			g_dbus.message_iter_get_basic(&it, &mid)
			if g_dbus.message_iter_next(&it) != 0 && g_dbus.message_iter_get_arg_type(&it) == DBUS_TYPE_STRING {
				g_dbus.message_iter_get_basic(&it, &prop_c)
			}
		}
		idx := int(mid) - 1
		prop := string(prop_c) if prop_c != nil else ""
		if mid < 0 || idx >= slot.item_count {
			dbus_reply_error(conn, msg, "org.freedesktop.DBus.Error.InvalidArgs", "unknown item")
			return DBUS_HANDLER_RESULT_HANDLED
		}
		reply := g_dbus.message_new_method_return(msg)
		if reply != nil {
			out_it: DBus_Message_Iter
			g_dbus.message_iter_init_append(reply, &out_it)
			if prop == "label" && idx >= 0 && b.item_labels[idx] != nil {
				v := b.item_labels[idx]
				_ = dbus_append_str_variant(&out_it, DBUS_TYPE_STRING, "s", &v)
				dbus_send_msg(conn, reply)
			} else if prop == "type" && idx >= 0 && b.item_labels[idx] == nil {
				v: cstring = "separator"
				_ = dbus_append_str_variant(&out_it, DBUS_TYPE_STRING, "s", &v)
				dbus_send_msg(conn, reply)
			} else if prop == "visible" || prop == "enabled" {
				v := u32(1)
				_ = dbus_append_str_variant(&out_it, DBUS_TYPE_BOOLEAN, "b", &v)
				dbus_send_msg(conn, reply)
			} else if prop == "children-display" && mid == 0 {
				v: cstring = "submenu"
				_ = dbus_append_str_variant(&out_it, DBUS_TYPE_STRING, "s", &v)
				dbus_send_msg(conn, reply)
			} else {
				g_dbus.message_unref(reply)
				dbus_reply_error(conn, msg, "org.freedesktop.DBus.Error.UnknownProperty", "unknown property")
			}
		}
		return DBUS_HANDLER_RESULT_HANDLED
	}

	if g_dbus.message_is_method_call(msg, "com.canonical.dbusmenu", "Event") != 0 {
		mid: i32
		ev_c: cstring
		it: DBus_Message_Iter
		if g_dbus.message_iter_init(msg, &it) != 0 && g_dbus.message_iter_get_arg_type(&it) == DBUS_TYPE_INT32 {
			g_dbus.message_iter_get_basic(&it, &mid)
			if g_dbus.message_iter_next(&it) != 0 && g_dbus.message_iter_get_arg_type(&it) == DBUS_TYPE_STRING {
				g_dbus.message_iter_get_basic(&it, &ev_c)
			}
		}
		if ev_c != nil && string(ev_c) == "clicked" && mid >= 1 && int(mid) <= slot.item_count {
			item_id := slot.item_ids[mid - 1]
			if item_id != 0 {
				push_event(Event{
					kind      = .Tray,
					tray      = b.handle,
					tray_item = item_id,
				})
			}
		}
		dbus_reply_empty(conn, msg)
		return DBUS_HANDLER_RESULT_HANDLED
	}

	if g_dbus.message_is_method_call(msg, "com.canonical.dbusmenu", "AboutToShow") != 0 {
		reply := g_dbus.message_new_method_return(msg)
		if reply != nil {
			out_it: DBus_Message_Iter
			g_dbus.message_iter_init_append(reply, &out_it)
			need_update := u32(0)
			_ = g_dbus.message_iter_append_basic(&out_it, DBUS_TYPE_BOOLEAN, &need_update)
			dbus_send_msg(conn, reply)
		}
		return DBUS_HANDLER_RESULT_HANDLED
	}

	return DBUS_HANDLER_RESULT_NOT_YET_HANDLED
}

@(private)
dbus_check_watcher_host :: proc(conn: rawptr) -> bool {
	err: DBus_Error
	g_dbus.error_init(&err)
	defer g_dbus.error_free(&err)

	// Step 1: Verify org.kde.StatusNotifierWatcher has an owner.
	msg1 := g_dbus.message_new_method_call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "NameHasOwner")
	if msg1 == nil {
		return false
	}
	it1: DBus_Message_Iter
	g_dbus.message_iter_init_append(msg1, &it1)
	watcher: cstring = "org.kde.StatusNotifierWatcher"
	_ = g_dbus.message_iter_append_basic(&it1, DBUS_TYPE_STRING, &watcher)
	rep1 := g_dbus.connection_send_with_reply_blk(conn, msg1, 1000, &err)
	g_dbus.message_unref(msg1)
	if rep1 == nil {
		return false
	}
	has_owner := u32(0)
	rit1: DBus_Message_Iter
	if g_dbus.message_iter_init(rep1, &rit1) != 0 && g_dbus.message_iter_get_arg_type(&rit1) == DBUS_TYPE_BOOLEAN {
		g_dbus.message_iter_get_basic(&rit1, &has_owner)
	}
	g_dbus.message_unref(rep1)
	if has_owner == 0 {
		return false
	}

	// Step 2: Verify IsStatusNotifierHostRegistered == true.
	g_dbus.error_free(&err)
	g_dbus.error_init(&err)
	msg2 := g_dbus.message_new_method_call("org.kde.StatusNotifierWatcher", "/StatusNotifierWatcher", "org.freedesktop.DBus.Properties", "Get")
	if msg2 == nil {
		return false
	}
	it2: DBus_Message_Iter
	g_dbus.message_iter_init_append(msg2, &it2)
	prop_name: cstring = "IsStatusNotifierHostRegistered"
	_ = g_dbus.message_iter_append_basic(&it2, DBUS_TYPE_STRING, &watcher)
	_ = g_dbus.message_iter_append_basic(&it2, DBUS_TYPE_STRING, &prop_name)
	rep2 := g_dbus.connection_send_with_reply_blk(conn, msg2, 1000, &err)
	g_dbus.message_unref(msg2)
	if rep2 == nil {
		return false
	}
	host_reg := u32(0)
	rit2, sub2: DBus_Message_Iter
	if g_dbus.message_iter_init(rep2, &rit2) != 0 && g_dbus.message_iter_get_arg_type(&rit2) == DBUS_TYPE_VARIANT {
		g_dbus.message_iter_recurse(&rit2, &sub2)
		if g_dbus.message_iter_get_arg_type(&sub2) == DBUS_TYPE_BOOLEAN {
			g_dbus.message_iter_get_basic(&sub2, &host_reg)
		}
	}
	g_dbus.message_unref(rep2)
	return host_reg != 0
}

@(private)
backend_tray_open :: proc(slot: ^Tray_Slot, handle: Tray, desc: Tray_Desc) -> Error {
	if !ensure_dbus() {
		return .Library_Missing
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
		return .Connect_Failed
	}
	g_dbus.error_free(&err)
	g_dbus.connection_set_exit_on_disconn(conn, 0)

	if !dbus_check_watcher_host(conn) {
		g_dbus.connection_close(conn)
		g_dbus.connection_unref(conn)
		return .Unsupported
	}

	slot_idx, _ := unpack_tray_handle(handle)
	b := &slot.backend
	b^ = Backend_Tray{
		conn     = conn,
		handle   = handle,
		slot_idx = slot_idx,
		icon_w   = desc.icon_width,
		icon_h   = desc.icon_height,
		has_menu = len(desc.items) > 0,
	}

	pid := linux.getpid()
	bus_str := fmt.bprintf(b.bus_buf[:len(b.bus_buf) - 1], "org.kde.StatusNotifierItem-%d-%d", pid, slot_idx)
	b.bus_buf[len(bus_str)] = 0
	b.bus_cstr = cstring(&b.bus_buf[0])

	id_str := fmt.bprintf(b.id_buf[:len(b.id_buf) - 1], "oplat-%d-%d", pid, slot_idx)
	b.id_buf[len(id_str)] = 0
	b.id_cstr = cstring(&b.id_buf[0])

	if len(desc.tooltip) > 0 {
		b.tooltip_cstr = strings.clone_to_cstring(desc.tooltip)
	}
	for item, i in desc.items {
		if len(item.label) > 0 {
			b.item_labels[i] = strings.clone_to_cstring(item.label)
		}
	}

	n_bytes := int(desc.icon_width) * int(desc.icon_height) * 4
	b.icon_argb = make([]u8, n_bytes)
	rgba_to_argb32_be_bytes(b.icon_argb, desc.icon_rgba, desc.icon_width, desc.icon_height)

	g_dbus.error_init(&err)
	req_rc := g_dbus.bus_request_name(conn, b.bus_cstr, 0, &err)
	if g_dbus.error_is_set(&err) != 0 || req_rc != DBUS_REQUEST_NAME_REPLY_PRIMARY_OWNER {
		g_dbus.error_free(&err)
		backend_tray_close(slot)
		return .Create_Failed
	}
	g_dbus.error_free(&err)

	_ = g_dbus.connection_set_watch_functions(conn, dbus_add_watch, dbus_remove_watch, dbus_toggle_watch, b, nil)

	sni_vt := DBus_Object_Path_VTable{message_function = handle_sni_message}
	if g_dbus.connection_register_object_path(conn, "/StatusNotifierItem", &sni_vt, slot) == 0 {
		backend_tray_close(slot)
		return .Create_Failed
	}
	b.sni_reg = true

	if b.has_menu {
		menu_vt := DBus_Object_Path_VTable{message_function = handle_menu_message}
		if g_dbus.connection_register_object_path(conn, "/MenuBar", &menu_vt, slot) == 0 {
			backend_tray_close(slot)
			return .Create_Failed
		}
		b.menu_reg = true
	}

	// Register with watcher; note libdbus processes callbacks on our own connection
	// synchronously during send_with_reply_and_block if the host queries before replying.
	g_dbus.error_init(&err)
	reg := g_dbus.message_new_method_call(
		"org.kde.StatusNotifierWatcher",
		"/StatusNotifierWatcher",
		"org.kde.StatusNotifierWatcher",
		"RegisterStatusNotifierItem",
	)
	if reg == nil {
		backend_tray_close(slot)
		return .Create_Failed
	}
	it: DBus_Message_Iter
	g_dbus.message_iter_init_append(reg, &it)
	service_name := b.bus_cstr
	_ = g_dbus.message_iter_append_basic(&it, DBUS_TYPE_STRING, &service_name)
	rep := g_dbus.connection_send_with_reply_blk(conn, reg, 2000, &err)
	g_dbus.message_unref(reg)
	if rep == nil || g_dbus.error_is_set(&err) != 0 {
		g_dbus.error_free(&err)
		if rep != nil {
			g_dbus.message_unref(rep)
		}
		backend_tray_close(slot)
		return .Create_Failed
	}
	g_dbus.message_unref(rep)
	g_dbus.error_free(&err)
	g_dbus.connection_flush(conn)
	ensure_wake_fd()
	return .None
}

@(private)
backend_tray_close :: proc(slot: ^Tray_Slot) {
	b := &slot.backend
	if b.conn != nil && g_dbus.loaded {
		if b.menu_reg {
			_ = g_dbus.connection_unregister_obj_path(b.conn, "/MenuBar")
		}
		if b.sni_reg {
			_ = g_dbus.connection_unregister_obj_path(b.conn, "/StatusNotifierItem")
		}
		g_dbus.connection_close(b.conn)
		g_dbus.connection_unref(b.conn)
	}
	if b.tooltip_cstr != nil {
		delete(b.tooltip_cstr)
	}
	for lbl in b.item_labels {
		if lbl != nil {
			delete(lbl)
		}
	}
	if b.icon_argb != nil {
		delete(b.icon_argb)
	}
	b^ = {}
}

@(private)
backend_tray_set_tooltip :: proc(slot: ^Tray_Slot, tooltip: string) {
	b := &slot.backend
	if b.conn == nil || !g_dbus.loaded {
		return
	}
	if b.tooltip_cstr != nil {
		delete(b.tooltip_cstr)
		b.tooltip_cstr = nil
	}
	if len(tooltip) > 0 {
		b.tooltip_cstr = strings.clone_to_cstring(tooltip)
	}

	if sig := g_dbus.message_new_signal("/StatusNotifierItem", "org.kde.StatusNotifierItem", "NewToolTip"); sig != nil {
		dbus_send_msg(b.conn, sig)
	}
	if sig2 := g_dbus.message_new_signal("/StatusNotifierItem", "org.kde.StatusNotifierItem", "NewTitle"); sig2 != nil {
		dbus_send_msg(b.conn, sig2)
	}
	g_dbus.connection_flush(b.conn)
}

@(private)
tray_linux_poll_fds :: proc(out: []linux.Poll_Fd) -> int {
	if !g_dbus.loaded {
		return 0
	}
	count := 0
	for i := 1; i < MAX_TRAYS && count < len(out); i += 1 {
		if !g_trays[i].active || g_trays[i].backend.conn == nil {
			continue
		}
		b := &g_trays[i].backend
		count += dbus_watches_poll_fds(b.watches[:b.watch_count], out[count:])
	}
	return count
}

@(private)
tray_linux_dispatch :: proc() {
	if !g_dbus.loaded {
		return
	}
	for i := 1; i < MAX_TRAYS; i += 1 {
		if !g_trays[i].active || g_trays[i].backend.conn == nil {
			continue
		}
		conn := g_trays[i].backend.conn
		_ = g_dbus.connection_read_write(conn, 0)
		for g_dbus.connection_get_dispatch_status(conn) == DBUS_DISPATCH_DATA_REMAINS {
			_ = g_dbus.connection_dispatch(conn)
		}
	}
}

@(private)
backend_tray_shutdown :: proc() {
	if g_dbus.loaded && g_dbus.lib != nil {
		dynlib.unload_library(g_dbus.lib)
	}
	g_dbus = {}
}
