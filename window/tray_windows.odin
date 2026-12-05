package window

// Windows system tray backend following Microsoft's Shell Notification Area API
// (shellapi.h: Shell_NotifyIconW, NOTIFYICONDATAW, CreatePopupMenu,
// TrackPopupMenu, CreateIconIndirect).

import "base:runtime"
import win "core:sys/windows"

@(private)
ERROR_CLASS_ALREADY_EXISTS :: 1410
@(private)
WM_TRAY :: win.WM_APP + 1
@(private)
TRAY_CLASS_NAME :: "OplatTrayHelper"

@(private)
Backend_Tray :: struct {
	hwnd:   win.HWND,
	hicon:  win.HICON,
	hmenu:  win.HMENU,
	uid:    u32,
	handle: Tray,
	tip:    [128]win.WCHAR,
}

@(private)
Tray_Win32_Globals :: struct {
	initialized:         bool,
	hinstance:           win.HINSTANCE,
	class_atom:          win.ATOM,
	taskbar_created_msg: win.UINT,
	next_uid:            u32,
}

@(private)
g_tray_w32: Tray_Win32_Globals

@(private)
ensure_tray_win32_class :: proc() -> bool {
	if g_tray_w32.initialized {
		return g_tray_w32.class_atom != 0
	}
	hinst := win.HINSTANCE(win.GetModuleHandleW(nil))
	wc := win.WNDCLASSEXW{
		cbSize        = size_of(win.WNDCLASSEXW),
		lpfnWndProc   = tray_wnd_proc,
		hInstance     = hinst,
		lpszClassName = TRAY_CLASS_NAME,
	}
	atom := win.RegisterClassExW(&wc)
	if atom == 0 && win.GetLastError() != ERROR_CLASS_ALREADY_EXISTS {
		return false
	}
	g_tray_w32.initialized = true
	g_tray_w32.hinstance = hinst
	g_tray_w32.class_atom = atom != 0 ? atom : 1
	g_tray_w32.taskbar_created_msg = win.RegisterWindowMessageW("TaskbarCreated")
	ensure_wake_event()
	return true
}

@(private)
create_hicon_from_rgba :: proc(icon_rgba: []u8, width, height: i32) -> win.HICON {
	hdr := win.BITMAPV5HEADER{
		bV5Size        = size_of(win.BITMAPV5HEADER),
		bV5Width       = win.LONG(width),
		bV5Height      = -win.LONG(height),
		bV5Planes      = 1,
		bV5BitCount    = 32,
		bV5Compression = win.BI_BITFIELDS,
		bV5RedMask     = 0x00FF0000,
		bV5GreenMask   = 0x0000FF00,
		bV5BlueMask    = 0x000000FF,
		bV5AlphaMask   = 0xFF000000,
	}
	bits: rawptr
	hbm_color := win.CreateDIBSection(nil, (^win.BITMAPINFO)(&hdr), win.DIB_RGB_COLORS, &bits, nil, 0)
	if hbm_color == nil || bits == nil {
		if hbm_color != nil {
			_ = win.DeleteObject(win.HGDIOBJ(hbm_color))
		}
		return nil
	}
	defer _ = win.DeleteObject(win.HGDIOBJ(hbm_color))

	rgba_to_bgra_bytes(([^]u8)(bits)[:int(width) * int(height) * 4], icon_rgba, width, height)

	hbm_mask := win.CreateBitmap(width, height, 1, 1, nil)
	if hbm_mask == nil {
		return nil
	}
	defer _ = win.DeleteObject(win.HGDIOBJ(hbm_mask))

	ii := win.ICONINFO{
		fIcon    = true,
		hbmMask  = hbm_mask,
		hbmColor = hbm_color,
	}
	return win.CreateIconIndirect(&ii)
}

@(private)
set_tip_utf16 :: proc(dst: ^[128]win.WCHAR, tooltip: string) {
	dst^ = {}
	if len(tooltip) == 0 {
		return
	}
	w := win.utf8_to_utf16(tooltip, context.temp_allocator)
	n := min(len(w), len(dst^) - 1)
	for i := 0; i < n; i += 1 {
		dst^[i] = w[i]
	}
	dst^[n] = 0
}

@(private)
fill_notify_icon_data :: proc(b: ^Backend_Tray, flags: win.DWORD) -> win.NOTIFYICONDATAW {
	nid := win.NOTIFYICONDATAW{
		cbSize           = size_of(win.NOTIFYICONDATAW),
		hWnd             = b.hwnd,
		uID              = win.UINT(b.uid),
		uFlags           = flags,
		uCallbackMessage = WM_TRAY,
		hIcon            = b.hicon,
	}
	if (flags & win.NIF_TIP) != 0 {
		nid.szTip = b.tip
	}
	return nid
}

@(private)
tray_wnd_proc :: proc "system" (hwnd: win.HWND, msg: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) -> win.LRESULT {
	context = runtime.default_context()
	if msg == win.WM_SETTINGCHANGE {
		if lparam == 0 || win32_utf16_equals_ascii(([^]u16)(uintptr(lparam)), "ImmersiveColorSet") {
			_ = theme_sync_and_emit(query_win32_theme())
		}
		return win.DefWindowProcW(hwnd, msg, wparam, lparam)
	}
	if msg == win.WM_DWMCOLORIZATIONCOLORCHANGED {
		_ = theme_sync_and_emit(query_win32_theme())
		return win.DefWindowProcW(hwnd, msg, wparam, lparam)
	}
	slot := (^Tray_Slot)(uintptr(win.GetWindowLongPtrW(hwnd, win.GWLP_USERDATA)))
	if slot != nil && slot.active {
		if g_tray_w32.taskbar_created_msg != 0 && msg == g_tray_w32.taskbar_created_msg {
			nid := fill_notify_icon_data(&slot.backend, win.NIF_MESSAGE | win.NIF_ICON | win.NIF_TIP)
			_ = win.Shell_NotifyIconW(win.NIM_ADD, &nid)
			return 0
		}
		if msg == WM_TRAY {
			switch win.UINT(lparam) {
			case win.WM_LBUTTONUP:
				push_event(Event{
					kind      = .Tray,
					tray      = slot.backend.handle,
					tray_item = 0,
				})
			case win.WM_RBUTTONUP, win.WM_CONTEXTMENU:
				if slot.backend.hmenu != nil {
					pt: win.POINT
					_ = win.GetCursorPos(&pt)
					_ = win.SetForegroundWindow(hwnd)
					cmd := win.TrackPopupMenu(
						slot.backend.hmenu,
						win.TPM_RIGHTBUTTON | win.TPM_RETURNCMD | win.TPM_NONOTIFY,
						pt.x,
						pt.y,
						0,
						hwnd,
						nil,
					)
					_ = win.PostMessageW(hwnd, win.WM_NULL, 0, 0)
					if cmd > 0 && int(cmd) <= slot.item_count {
						item_id := slot.item_ids[cmd - 1]
						if item_id != 0 {
							push_event(Event{
								kind      = .Tray,
								tray      = slot.backend.handle,
								tray_item = item_id,
							})
						}
					}
				}
			}
			return 0
		}
	}
	return win.DefWindowProcW(hwnd, msg, wparam, lparam)
}

@(private)
backend_tray_open :: proc(slot: ^Tray_Slot, handle: Tray, desc: Tray_Desc) -> Error {
	if !ensure_tray_win32_class() {
		return .Create_Failed
	}

	hwnd := win.CreateWindowExW(
		0,
		TRAY_CLASS_NAME,
		"",
		win.WS_OVERLAPPED,
		0, 0, 0, 0,
		nil,
		nil,
		g_tray_w32.hinstance,
		nil,
	)
	if hwnd == nil {
		return .Create_Failed
	}

	hicon := create_hicon_from_rgba(desc.icon_rgba, desc.icon_width, desc.icon_height)
	if hicon == nil {
		_ = win.DestroyWindow(hwnd)
		return .Create_Failed
	}

	hmenu: win.HMENU
	if len(desc.items) > 0 {
		hmenu = win.CreatePopupMenu()
		if hmenu == nil {
			_ = win.DestroyIcon(hicon)
			_ = win.DestroyWindow(hwnd)
			return .Create_Failed
		}
		for item, i in desc.items {
			if len(item.label) == 0 {
				_ = win.AppendMenuW(hmenu, win.MF_SEPARATOR, 0, nil)
			} else {
				label_w := win.utf8_to_utf16(item.label, context.temp_allocator)
				_ = win.AppendMenuW(hmenu, win.MF_STRING, win.UINT_PTR(i + 1), cstring16(raw_data(label_w)))
			}
		}
	}

	g_tray_w32.next_uid += 1
	slot.backend = Backend_Tray{
		hwnd   = hwnd,
		hicon  = hicon,
		hmenu  = hmenu,
		uid    = g_tray_w32.next_uid,
		handle = handle,
	}
	set_tip_utf16(&slot.backend.tip, desc.tooltip)
	win.SetWindowLongPtrW(hwnd, win.GWLP_USERDATA, win.LONG_PTR(uintptr(slot)))

	nid := fill_notify_icon_data(&slot.backend, win.NIF_MESSAGE | win.NIF_ICON | win.NIF_TIP)
	if !win.Shell_NotifyIconW(win.NIM_ADD, &nid) {
		backend_tray_close(slot)
		return .Unsupported
	}
	return .None
}

@(private)
backend_tray_close :: proc(slot: ^Tray_Slot) {
	b := &slot.backend
	if b.hwnd != nil {
		nid := fill_notify_icon_data(b, 0)
		_ = win.Shell_NotifyIconW(win.NIM_DELETE, &nid)
		win.SetWindowLongPtrW(b.hwnd, win.GWLP_USERDATA, 0)
		_ = win.DestroyWindow(b.hwnd)
	}
	if b.hmenu != nil {
		_ = win.DestroyMenu(b.hmenu)
	}
	if b.hicon != nil {
		_ = win.DestroyIcon(b.hicon)
	}
	b^ = {}
}

@(private)
backend_tray_set_tooltip :: proc(slot: ^Tray_Slot, tooltip: string) {
	b := &slot.backend
	if b.hwnd == nil {
		return
	}
	set_tip_utf16(&b.tip, tooltip)
	nid := fill_notify_icon_data(b, win.NIF_TIP)
	_ = win.Shell_NotifyIconW(win.NIM_MODIFY, &nid)
}

@(private)
backend_tray_shutdown :: proc() {
	if g_tray_w32.initialized && g_tray_w32.class_atom != 0 {
		_ = win.UnregisterClassW(TRAY_CLASS_NAME, g_tray_w32.hinstance)
	}
	g_tray_w32 = {}
}
