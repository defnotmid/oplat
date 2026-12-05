package window

// Windows window backend, after Microsoft's Win32 documentation, written in
// idiomatic Odin over core:sys/windows.
//
// Notes:
// 1. WM_WINDOWPOSCHANGED goes to DefWindowProcW, so Windows sends WM_SIZE
//    reliably; returning 0 from it would stop WM_SIZE.
// 2. WM_DWMCOMPOSITIONCHANGED sets DWMWA_NCRENDERING_POLICY from the
//    policy's own value.
// 3. Keys map from physical scancodes (like Linux evdev), not virtual-key
//    codes, and WM_CHAR's UTF-16 surrogate pairs are joined (decode_utf16_unit).
// 4. During modal resize and paint loops the window's Desc.on_paint runs,
//    once per step: WM_SIZE paints and validates, so the WM_PAINT the class's
//    redraw styles queue for the same step finds nothing to do.
// 5. A cursor shows only over the window's client area: WM_SETCURSOR applies
//    it there, and set_cursor applies it at once only when the pointer is
//    there, so a resize border keeps its own. The pointer isn't warped to
//    make Windows ask (no SetCursorPos, so no synthetic WM_MOUSEMOVE).
// 6. The window is WS_POPUP (without WS_CAPTION), with no non-client inset
//    when not maximized: on a GDI-capable HWND without
//    WS_EX_NOREDIRECTIONBITMAP, WS_CAPTION triggers legacy Aero-Basic caption
//    painting during HTCAPTION drags, and non-maximized insets leave
//    unpainted non-client strips.

import "base:runtime"
import "core:math"
import "core:mem"
import "core:time"
import win "core:sys/windows"
import "core:unicode/utf8"

foreign import dwmapi "system:Dwmapi.lib"

// Documented Win32 Desktop Window Manager colorization query (dwmapi.h).
@(default_calling_convention = "system")
foreign dwmapi {
	DwmGetColorizationColor :: proc(pcrColorization: ^win.DWORD, pfOpaqueBlend: ^win.BOOL) -> win.HRESULT ---
}

@(private)
WM_NCUAHDRAWCAPTION :: 0x00AE
@(private)
WM_NCUAHDRAWFRAME :: 0x00AF
@(private)
LCS_sRGB :: win.DWORD(0x73524742)
@(private)
MAX_DISPLAY_REFRESH_HZ :: f32(60.0)
@(private)
MAPVK_VK_TO_CHAR :: win.UINT(2)

@(private)
Backend_Window :: struct {
	hwnd:               win.HWND,
	hdc:                win.HDC,
	dib_dc:             win.HDC,
	dib_bmp:            win.HBITMAP,
	dib_old_obj:        win.HGDIOBJ,
	dib_bits:           rawptr,
	dib_w:              i32,
	dib_h:              i32,
	dib_rgba:           bool,
	frame_in_use:       bool,
	frame_pending:      bool,
	tracking_mouse:     bool,
	mouse_buttons_down: u8,
	pending_surrogate:  u16,
	ime_composing:      bool,
	dead_char_pending:  bool,
	cursor:             Cursor,
	saved_placement:    win.WINDOWPLACEMENT,
	saved_style:        win.LONG_PTR,
}

@(private)
Win32_State :: struct {
	initialized: bool,
	hinstance:   win.HINSTANCE,
	class_atom:  win.ATOM,
	resizing:    bool,
	cursors:     [Cursor]win.HCURSOR,
	wake_event:  win.HANDLE,
}

@(private)
g_w32: Win32_State

// Auto-reset wake event following Win32 Synchronization API (CreateEventW / SetEvent).
@(private)
ensure_wake_event :: proc() {
	if g_w32.wake_event == nil {
		g_w32.wake_event = win.CreateEventW(nil, false, false, nil)
	}
}

@(private)
close_wake_event :: proc() {
	if g_w32.wake_event != nil {
		_ = win.CloseHandle(g_w32.wake_event)
		g_w32.wake_event = nil
	}
}

@(private)
backend_wake :: proc() {
	if g_w32.wake_event != nil {
		_ = win.SetEvent(g_w32.wake_event)
	}
}

@(private)
loword :: proc(v: uintptr) -> u16 {
	return u16(v & 0xFFFF)
}

@(private)
hiword :: proc(v: uintptr) -> u16 {
	return u16((v >> 16) & 0xFFFF)
}

@(private)
signed_x_lparam :: proc(lp: win.LPARAM) -> i32 {
	return i32(i16(loword(uintptr(lp))))
}

@(private)
signed_y_lparam :: proc(lp: win.LPARAM) -> i32 {
	return i32(i16(hiword(uintptr(lp))))
}

@(private)
slot_from_hwnd :: proc(hwnd: win.HWND) -> ^Window_Slot {
	if hwnd == nil {
		return nil
	}
	raw := win.GetWindowLongPtrW(hwnd, win.GWLP_USERDATA)
	if raw == 0 {
		return nil
	}
	slot := (^Window_Slot)(uintptr(raw))
	if !slot.active {
		return nil
	}
	return slot
}

@(private)
query_modifiers :: proc() -> Modifiers {
	m: Modifiers
	if (win.GetKeyState(win.VK_SHIFT) & -0x8000) != 0 || (u16(win.GetKeyState(win.VK_SHIFT)) & 0x8000) != 0 {
		m += {.Shift}
	}
	if (u16(win.GetKeyState(win.VK_CONTROL)) & 0x8000) != 0 {
		m += {.Ctrl}
	}
	if (u16(win.GetKeyState(win.VK_MENU)) & 0x8000) != 0 {
		m += {.Alt}
	}
	if (u16(win.GetKeyState(win.VK_LWIN)) & 0x8000) != 0 || (u16(win.GetKeyState(win.VK_RWIN)) & 0x8000) != 0 {
		m += {.Super}
	}
	if (u16(win.GetKeyState(win.VK_CAPITAL)) & 0x0001) != 0 {
		m += {.Caps_Lock}
	}
	return m
}

@(private)
win32_layout_key :: proc(vk: win.WPARAM, fallback: Key) -> Key {
	if is_numpad_key(fallback) {
		return fallback
	}
	ch := win.MapVirtualKeyW(win.UINT(vk), MAPVK_VK_TO_CHAR)
	if ch == 0 || (ch & 0x8000_0000) != 0 {
		return fallback
	}
	return layout_char_to_key(rune(ch & 0xFFFF), fallback)
}

@(private)
query_refresh_hz :: proc(hwnd: win.HWND) -> f32 {
	mon := win.MonitorFromWindow(hwnd, .MONITOR_DEFAULTTOPRIMARY)
	if mon != nil {
		mi: win.MONITORINFOEXW
		mi.cbSize = size_of(win.MONITORINFOEXW)
		if win.GetMonitorInfoW(mon, (win.LPMONITORINFO)(&mi)) {
			dm: win.DEVMODEW
			dm.dmSize = size_of(win.DEVMODEW)
			if win.EnumDisplaySettingsW(cstring16(&mi.szDevice[0]), win.ENUM_CURRENT_SETTINGS, &dm) && dm.dmDisplayFrequency > 1 {
				return f32(dm.dmDisplayFrequency)
			}
		}
	}
	dm: win.DEVMODEW
	dm.dmSize = size_of(win.DEVMODEW)
	if win.EnumDisplaySettingsW(nil, win.ENUM_CURRENT_SETTINGS, &dm) && dm.dmDisplayFrequency > 1 {
		return f32(dm.dmDisplayFrequency)
	}
	return MAX_DISPLAY_REFRESH_HZ
}

@(private)
query_scale :: proc(hwnd: win.HWND) -> f32 {
	dpi := win.GetDpiForWindow(hwnd)
	if dpi == 0 {
		return 1.0
	}
	return f32(dpi) / 96.0
}

@(private)
win32_scancode_to_key :: proc(sc: u16, extended: bool) -> Key {
	if extended {
		switch sc {
		case 0x1C: return .Numpad_Enter
		case 0x1D: return .Right_Ctrl
		case 0x35: return .Numpad_Divide
		case 0x37: return .Print_Screen
		case 0x38: return .Right_Alt
		case 0x45: return .Num_Lock
		case 0x47: return .Home
		case 0x48: return .Up
		case 0x49: return .Page_Up
		case 0x4B: return .Left
		case 0x4D: return .Right
		case 0x4F: return .End
		case 0x50: return .Down
		case 0x51: return .Page_Down
		case 0x52: return .Insert
		case 0x53: return .Delete
		case 0x5B: return .Left_Super
		case 0x5C: return .Right_Super
		case 0x5D: return .Menu
		}
		return .Unknown
	}

	switch sc {
	case 0x01: return .Escape
	case 0x02: return .Num_1
	case 0x03: return .Num_2
	case 0x04: return .Num_3
	case 0x05: return .Num_4
	case 0x06: return .Num_5
	case 0x07: return .Num_6
	case 0x08: return .Num_7
	case 0x09: return .Num_8
	case 0x0A: return .Num_9
	case 0x0B: return .Num_0
	case 0x0C: return .Minus
	case 0x0D: return .Equal
	case 0x0E: return .Backspace
	case 0x0F: return .Tab
	case 0x10: return .Q
	case 0x11: return .W
	case 0x12: return .E
	case 0x13: return .R
	case 0x14: return .T
	case 0x15: return .Y
	case 0x16: return .U
	case 0x17: return .I
	case 0x18: return .O
	case 0x19: return .P
	case 0x1A: return .Left_Bracket
	case 0x1B: return .Right_Bracket
	case 0x1C: return .Enter
	case 0x1D: return .Left_Ctrl
	case 0x1E: return .A
	case 0x1F: return .S
	case 0x20: return .D
	case 0x21: return .F
	case 0x22: return .G
	case 0x23: return .H
	case 0x24: return .J
	case 0x25: return .K
	case 0x26: return .L
	case 0x27: return .Semicolon
	case 0x28: return .Apostrophe
	case 0x29: return .Grave
	case 0x2A: return .Left_Shift
	case 0x2B: return .Backslash
	case 0x2C: return .Z
	case 0x2D: return .X
	case 0x2E: return .C
	case 0x2F: return .V
	case 0x30: return .B
	case 0x31: return .N
	case 0x32: return .M
	case 0x33: return .Comma
	case 0x34: return .Period
	case 0x35: return .Slash
	case 0x36: return .Right_Shift
	case 0x37: return .Numpad_Multiply
	case 0x38: return .Left_Alt
	case 0x39: return .Space
	case 0x3A: return .Caps_Lock
	case 0x3B: return .F1
	case 0x3C: return .F2
	case 0x3D: return .F3
	case 0x3E: return .F4
	case 0x3F: return .F5
	case 0x40: return .F6
	case 0x41: return .F7
	case 0x42: return .F8
	case 0x43: return .F9
	case 0x44: return .F10
	case 0x45: return .Pause
	case 0x46: return .Scroll_Lock
	case 0x47: return .Numpad_7
	case 0x48: return .Numpad_8
	case 0x49: return .Numpad_9
	case 0x4A: return .Numpad_Minus
	case 0x4B: return .Numpad_4
	case 0x4C: return .Numpad_5
	case 0x4D: return .Numpad_6
	case 0x4E: return .Numpad_Plus
	case 0x4F: return .Numpad_1
	case 0x50: return .Numpad_2
	case 0x51: return .Numpad_3
	case 0x52: return .Numpad_0
	case 0x53: return .Numpad_Decimal
	case 0x57: return .F11
	case 0x58: return .F12
	case 0x59: return .Numpad_Equal
	}
	return .Unknown
}

@(private)
win32_vk_to_key :: proc(vk: u32) -> Key {
	switch vk {
	case 0x01..=0x06:
		return .Unknown
	case win.VK_SHIFT, win.VK_CONTROL, win.VK_MENU:
		return .Unknown
	case win.VK_LSHIFT:   return .Left_Shift
	case win.VK_RSHIFT:   return .Right_Shift
	case win.VK_LCONTROL: return .Left_Ctrl
	case win.VK_RCONTROL: return .Right_Ctrl
	case win.VK_LMENU:    return .Left_Alt
	case win.VK_RMENU:    return .Right_Alt
	case win.VK_LWIN:     return .Left_Super
	case win.VK_RWIN:     return .Right_Super
	case win.VK_APPS:     return .Menu
	case win.VK_CAPITAL:  return .Caps_Lock
	case win.VK_NUMLOCK:  return .Num_Lock
	case win.VK_PAUSE:    return .Pause
	case win.VK_SNAPSHOT: return .Print_Screen
	case win.VK_DIVIDE:   return .Numpad_Divide
	case win.VK_INSERT:   return .Insert
	case win.VK_DELETE:   return .Delete
	case win.VK_HOME:     return .Home
	case win.VK_END:      return .End
	case win.VK_PRIOR:    return .Page_Up
	case win.VK_NEXT:     return .Page_Down
	case win.VK_LEFT:     return .Left
	case win.VK_UP:       return .Up
	case win.VK_RIGHT:    return .Right
	case win.VK_DOWN:     return .Down
	case win.VK_RETURN:   return .Enter
	}
	// MAPVK_VK_TO_VSC_EX = 4 preserves 0xE0/0xE1 extended scan prefixes.
	vsc := win.MapVirtualKeyW(win.UINT(vk), 4)
	if vsc == 0 {
		return .Unknown
	}
	sc := u16(vsc & 0xFF)
	extended := (vsc & 0xFF00) == 0xE000 || (vsc & 0xFF00) == 0xE100
	return win32_scancode_to_key(sc, extended)
}

@(private)
hit_test_to_win32 :: proc(h: Hit_Test, resizable: bool) -> win.LRESULT {
	switch h {
	case .Normal:              return win.HTCLIENT
	case .Draggable:           return win.HTCAPTION
	case .Resize_Top:          return win.HTTOP if resizable else win.HTCLIENT
	case .Resize_Bottom:       return win.HTBOTTOM if resizable else win.HTCLIENT
	case .Resize_Left:         return win.HTLEFT if resizable else win.HTCLIENT
	case .Resize_Right:        return win.HTRIGHT if resizable else win.HTCLIENT
	case .Resize_Top_Left:     return win.HTTOPLEFT if resizable else win.HTCLIENT
	case .Resize_Top_Right:    return win.HTTOPRIGHT if resizable else win.HTCLIENT
	case .Resize_Bottom_Left:  return win.HTBOTTOMLEFT if resizable else win.HTCLIENT
	case .Resize_Bottom_Right: return win.HTBOTTOMRIGHT if resizable else win.HTCLIENT
	}
	return win.HTCLIENT
}

@(private)
window_style_from_flags :: proc(flags: Flags) -> win.DWORD {
	if .Borderless in flags {
		style := win.WS_POPUP | win.WS_SYSMENU | win.WS_MINIMIZEBOX
		if .Resizable in flags {
			style |= win.WS_THICKFRAME | win.WS_MAXIMIZEBOX
		}
		return style
	}
	style := win.WS_OVERLAPPEDWINDOW
	if !(.Resizable in flags) {
		style &= ~(win.WS_THICKFRAME | win.WS_MAXIMIZEBOX)
	}
	return style
}

@(private)
destroy_dib :: proc(b: ^Backend_Window) {
	if b.dib_dc != nil {
		if b.dib_old_obj != nil {
			_ = win.SelectObject(b.dib_dc, b.dib_old_obj)
			b.dib_old_obj = nil
		}
		_ = win.DeleteDC(b.dib_dc)
		b.dib_dc = nil
	}
	if b.dib_bmp != nil {
		_ = win.DeleteObject(win.HGDIOBJ(b.dib_bmp))
		b.dib_bmp = nil
	}
	b.dib_bits = nil
	b.dib_w = 0
	b.dib_h = 0
	b.dib_rgba = false
	b.frame_in_use = false
}

@(private)
ensure_dib :: proc(b: ^Backend_Window, w, h: i32) -> bool {
	if b.dib_bmp != nil && b.dib_bits != nil && b.dib_w == w && b.dib_h == h {
		return true
	}
	if b.dib_dc == nil {
		b.dib_dc = win.CreateCompatibleDC(b.hdc)
		if b.dib_dc == nil {
			return false
		}
	}
	if b.dib_bmp != nil {
		if b.dib_old_obj != nil {
			_ = win.SelectObject(b.dib_dc, b.dib_old_obj)
			b.dib_old_obj = nil
		}
		_ = win.DeleteObject(win.HGDIOBJ(b.dib_bmp))
		b.dib_bmp = nil
		b.dib_bits = nil
	}

	// Prefer BI_BITFIELDS with RGBA8 masks so end_frame can BitBlt without swizzling.
	v5 := win.BITMAPV5HEADER{
		bV5Size        = size_of(win.BITMAPV5HEADER),
		bV5Width       = win.LONG(w),
		bV5Height      = win.LONG(-h), // top-down
		bV5Planes      = 1,
		bV5BitCount    = 32,
		bV5Compression = win.BI_BITFIELDS,
		bV5RedMask     = 0x000000FF,
		bV5GreenMask   = 0x0000FF00,
		bV5BlueMask    = 0x00FF0000,
		bV5AlphaMask   = 0xFF000000,
		bV5CSType      = LCS_sRGB,
	}
	bits: rawptr
	bmp := win.CreateDIBSection(b.dib_dc, (^win.BITMAPINFO)(&v5), win.DIB_RGB_COLORS, &bits, nil, 0)
	rgba := true
	if bmp == nil || bits == nil {
		rgba = false
		bi := win.BITMAPINFO{
			bmiHeader = {
				biSize        = size_of(win.BITMAPINFOHEADER),
				biWidth       = win.LONG(w),
				biHeight      = win.LONG(-h),
				biPlanes      = 1,
				biBitCount    = 32,
				biCompression = win.BI_RGB,
			},
		}
		bmp = win.CreateDIBSection(b.dib_dc, &bi, win.DIB_RGB_COLORS, &bits, nil, 0)
		if bmp == nil || bits == nil {
			return false
		}
	}

	b.dib_bmp = bmp
	b.dib_bits = bits
	b.dib_w = w
	b.dib_h = h
	b.dib_rgba = rgba
	b.dib_old_obj = win.SelectObject(b.dib_dc, win.HGDIOBJ(bmp))
	return true
}

@(private)
win32_rgb_from_dwm_color :: proc(argb: win.DWORD) -> [3]u8 {
	return [3]u8{
		u8((argb >> 16) & 0xFF),
		u8((argb >> 8) & 0xFF),
		u8(argb & 0xFF),
	}
}

@(private)
win32_utf16_equals_ascii :: proc(w: [^]u16, s: string) -> bool {
	if w == nil {
		return false
	}
	for i := 0; i < len(s); i += 1 {
		if w[i] != u16(s[i]) {
			return false
		}
	}
	return w[len(s)] == 0
}

// Queries Windows app theme (HKCU\...\Themes\Personalize\AppsUseLightTheme)
// and DWM colorization accent (DwmGetColorizationColor).
@(private)
query_win32_theme :: proc() -> System_Theme {
	theme: System_Theme
	val: win.DWORD
	sz := win.DWORD(size_of(val))
	rc := win.RegGetValueW(
		win.HKEY_CURRENT_USER,
		"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
		"AppsUseLightTheme",
		win.RRF_RT_REG_DWORD,
		nil,
		&val,
		&sz,
	)
	if rc == 0 {
		theme.scheme = .Dark if val == 0 else .Light
	}

	color: win.DWORD
	opaque: win.BOOL
	if DwmGetColorizationColor(&color, &opaque) >= 0 {
		theme.accent = win32_rgb_from_dwm_color(color)
	}
	return theme
}

@(private)
backend_system_theme :: proc() -> System_Theme {
	cur := query_win32_theme()
	_ = theme_sync_and_emit(cur)
	return cur
}

@(private)
init_win32 :: proc() -> Error {
	if g_w32.initialized {
		return .None
	}
	_ = win.SetProcessDpiAwarenessContext(win.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)

	hinst := win.HINSTANCE(win.GetModuleHandleW(nil))
	if hinst == nil {
		return .Create_Failed
	}

	load_cur :: proc(id: cstring) -> win.HCURSOR {
		return win.LoadCursorW(nil, win.LPCWSTR(rawptr(id)))
	}
	g_w32.cursors[.Default] = load_cur(win.IDC_ARROW)
	g_w32.cursors[.Pointer] = load_cur(win.IDC_HAND)
	g_w32.cursors[.Text] = load_cur(win.IDC_IBEAM)
	g_w32.cursors[.Crosshair] = load_cur(win.IDC_CROSS)
	g_w32.cursors[.Move] = load_cur(win.IDC_SIZEALL)
	g_w32.cursors[.Not_Allowed] = load_cur(win.IDC_NO)
	g_w32.cursors[.Grab] = load_cur(win.IDC_HAND)
	g_w32.cursors[.Grabbing] = load_cur(win.IDC_SIZEALL)
	g_w32.cursors[.Resize_NS] = load_cur(win.IDC_SIZENS)
	g_w32.cursors[.Resize_EW] = load_cur(win.IDC_SIZEWE)
	g_w32.cursors[.Resize_NESW] = load_cur(win.IDC_SIZENESW)
	g_w32.cursors[.Resize_NWSE] = load_cur(win.IDC_SIZENWSE)
	g_w32.cursors[.Wait] = load_cur(win.IDC_WAIT)

	wc := win.WNDCLASSEXW{
		cbSize        = size_of(win.WNDCLASSEXW),
		style         = win.CS_HREDRAW | win.CS_VREDRAW,
		lpfnWndProc   = win32_wnd_proc,
		hInstance     = hinst,
		hCursor       = g_w32.cursors[.Default],
		lpszClassName = "OplatWindow",
	}
	atom := win.RegisterClassExW(&wc)
	if atom == 0 {
		return .Create_Failed
	}

	g_w32.hinstance = hinst
	g_w32.class_atom = atom
	g_w32.initialized = true
	ensure_wake_event()
	_ = theme_sync_and_emit(query_win32_theme())
	return .None
}

@(private)
win32_wnd_proc :: proc "system" (hwnd: win.HWND, msg: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) -> win.LRESULT {
	context = runtime.default_context()

	if msg == win.WM_NCCREATE {
		cs := (^win.CREATESTRUCTW)(uintptr(lparam))
		if cs != nil && cs.lpCreateParams != nil {
			_ = win.SetWindowLongPtrW(hwnd, win.GWLP_USERDATA, win.LONG_PTR(uintptr(cs.lpCreateParams)))
		}
		return win.DefWindowProcW(hwnd, msg, wparam, lparam)
	}

	slot := slot_from_hwnd(hwnd)
	if slot == nil {
		return win.DefWindowProcW(hwnd, msg, wparam, lparam)
	}
	handle := handle_for_slot(slot)
	b := &slot.backend

	switch msg {
	case win.WM_CLOSE:
		push_event(Event{kind = .Close, window = handle})
		return 0

	case win.WM_ENTERSIZEMOVE:
		g_w32.resizing = true
		return 0

	case win.WM_EXITSIZEMOVE:
		g_w32.resizing = false
		return 0

	case win.WM_GETMINMAXINFO:
		if slot.min_width > 0 || slot.min_height > 0 {
			mmi := (^win.MINMAXINFO)(uintptr(lparam))
			sc := slot.scale if slot.scale > 0 else 1.0
			min_pw := max(i32(math.round(f32(slot.min_width) * sc)), 1)
			min_ph := max(i32(math.round(f32(slot.min_height) * sc)), 1)
			if .Borderless in slot.flags {
				mmi.ptMinTrackSize.x = min_pw
				mmi.ptMinTrackSize.y = min_ph
			} else {
				dpi := win.GetDpiForWindow(hwnd)
				if dpi == 0 do dpi = 96
				rc := win.RECT{0, 0, min_pw, min_ph}
				style := win.DWORD(win.GetWindowLongPtrW(hwnd, win.GWL_STYLE))
				_ = win.AdjustWindowRectExForDpi(&rc, style, false, win.WS_EX_APPWINDOW, dpi)
				mmi.ptMinTrackSize.x = rc.right - rc.left
				mmi.ptMinTrackSize.y = rc.bottom - rc.top
			}
			return 0
		}
		return win.DefWindowProcW(hwnd, msg, wparam, lparam)

	case win.WM_SIZE:
		pw := i32(loword(uintptr(lparam)))
		ph := i32(hiword(uintptr(lparam)))
		if pw > 0 && ph > 0 {
			sc := slot.scale if slot.scale > 0 else 1.0
			slot.pixel_width = pw
			slot.pixel_height = ph
			slot.width = max(i32(math.round(f32(pw) / sc)), 1)
			slot.height = max(i32(math.round(f32(ph) / sc)), 1)
			slot.maximized = win.IsZoomed(hwnd) != false
			push_event(Event{
				kind         = .Resize,
				window       = handle,
				width        = slot.width,
				height       = slot.height,
				pixel_width  = slot.pixel_width,
				pixel_height = slot.pixel_height,
				scale        = slot.scale,
			})
			if g_w32.resizing && slot.on_paint != nil {
				slot.on_paint(handle, slot.on_paint_data)
				_ = win.ValidateRect(hwnd, nil)
			}
		}
		return 0

	case win.WM_ERASEBKGND:
		return 1

	case win.WM_PAINT:
		ps: win.PAINTSTRUCT
		dc := win.BeginPaint(hwnd, &ps)
		if g_w32.resizing && slot.on_paint != nil {
			slot.on_paint(handle, slot.on_paint_data)
		} else if b.dib_dc != nil && b.dib_w > 0 && b.dib_h > 0 {
			_ = win.BitBlt(dc, 0, 0, b.dib_w, b.dib_h, b.dib_dc, 0, 0, win.SRCCOPY)
		}
		_ = win.EndPaint(hwnd, &ps)
		return 0

	case win.WM_DPICHANGED:
		new_dpi := f32(loword(uintptr(wparam)))
		if new_dpi > 0 {
			slot.scale = new_dpi / 96.0
		}
		slot.refresh_hz = query_refresh_hz(hwnd)
		rc := (^win.RECT)(uintptr(lparam))
		if rc != nil {
			_ = win.SetWindowPos(
				hwnd,
				nil,
				rc.left,
				rc.top,
				rc.right - rc.left,
				rc.bottom - rc.top,
				win.SWP_NOZORDER | win.SWP_NOACTIVATE,
			)
		}
		cr: win.RECT
		_ = win.GetClientRect(hwnd, &cr)
		if cr.right > 0 && cr.bottom > 0 {
			slot.pixel_width = cr.right
			slot.pixel_height = cr.bottom
		} else {
			slot.pixel_width, slot.pixel_height = compute_pixel_size(slot.width, slot.height, slot.scale)
		}
		push_event(Event{
			kind         = .Scale_Change,
			window       = handle,
			width        = slot.width,
			height       = slot.height,
			pixel_width  = slot.pixel_width,
			pixel_height = slot.pixel_height,
			scale        = slot.scale,
		})
		return 0

	case win.WM_DWMCOMPOSITIONCHANGED:
		if .Borderless in slot.flags {
			m := win.MARGINS{0, 0, 1, 0}
			_ = win.DwmExtendFrameIntoClientArea(hwnd, &m)
			return 0
		}

	case WM_NCUAHDRAWCAPTION, WM_NCUAHDRAWFRAME:
		if .Borderless in slot.flags {
			return 0
		}

	case win.WM_NCPAINT:
		if .Borderless in slot.flags {
			return 0
		}

	case win.WM_SETTEXT, win.WM_SETICON:
		if .Borderless in slot.flags {
			old_style := win.GetWindowLongPtrW(hwnd, win.GWL_STYLE)
			_ = win.SetWindowLongPtrW(hwnd, win.GWL_STYLE, old_style & ~win.LONG_PTR(win.WS_VISIBLE))
			res := win.DefWindowProcW(hwnd, msg, wparam, lparam)
			_ = win.SetWindowLongPtrW(hwnd, win.GWL_STYLE, old_style)
			return res
		}

	case win.WM_NCACTIVATE:
		if .Borderless in slot.flags {
			if hiword(uintptr(wparam)) != 0 {
				return win.DefWindowProcW(hwnd, msg, wparam, lparam)
			}
			return 1
		}

	case win.WM_NCCALCSIZE:
		if (.Borderless in slot.flags) && !slot.fullscreen {
			rect: ^win.RECT
			if wparam != 0 {
				ncp := (^win.NCCALCSIZE_PARAMS)(uintptr(lparam))
				rect = &ncp.rgrc[0]
			} else {
				rect = (^win.RECT)(uintptr(lparam))
			}
			if win.IsZoomed(hwnd) != false {
				mi := win.MONITORINFO{cbSize = size_of(win.MONITORINFO)}
				mon := win.MonitorFromWindow(hwnd, .MONITOR_DEFAULTTONEAREST)
				if mon != nil && win.GetMonitorInfoW(mon, &mi) {
					rect^ = mi.rcWork
					if mi.rcWork == mi.rcMonitor {
						rect.bottom -= 1
					}
				} else {
					dpi := win.GetDpiForWindow(hwnd)
					if dpi == 0 do dpi = 96
					frame_x := win.GetSystemMetricsForDpi(win.SM_CXFRAME, dpi)
					frame_y := win.GetSystemMetricsForDpi(win.SM_CYFRAME, dpi)
					padding := win.GetSystemMetricsForDpi(win.SM_CXPADDEDBORDER, dpi)
					rect.left += frame_x + padding
					rect.right -= frame_x + padding
					rect.top += frame_y + padding
					rect.bottom -= frame_y + padding
				}
			}
			return 0
		}

	case win.WM_NCHITTEST:
		if (.Borderless in slot.flags) && !slot.fullscreen {
			pt := win.POINT{signed_x_lparam(lparam), signed_y_lparam(lparam)}
			_ = win.ScreenToClient(hwnd, &pt)
			cr: win.RECT
			_ = win.GetClientRect(hwnd, &cr)
			if pt.x >= 0 && pt.y >= 0 && pt.x < cr.right && pt.y < cr.bottom {
				sc := slot.scale if slot.scale > 0 else 1.0
				lx := f32(pt.x) / sc
				ly := f32(pt.y) / sc
				ht := eval_hit_test(slot, lx, ly)
				return hit_test_to_win32(ht, .Resizable in slot.flags)
			}
		}

	case win.WM_SETCURSOR:
		if !g_w32.resizing && loword(uintptr(lparam)) == win.HTCLIENT {
			cur := g_w32.cursors[b.cursor]
			if cur != nil {
				_ = win.SetCursor(cur)
				return 1
			}
		}

	case win.WM_SETFOCUS:
		slot_clear_held_keys(slot)
		ks: [256]win.BYTE
		if win.GetKeyboardState(&ks[0]) {
			for vk := u32(0); vk < 256; vk += 1 {
				if (ks[vk] & 0x80) != 0 {
					slot_key_down(slot, win32_vk_to_key(vk))
				}
			}
		}
		push_event(Event{kind = .Focus, window = handle, focused = true, mods = query_modifiers()})
		return 0

	case win.WM_KILLFOCUS:
		slot_clear_held_keys(slot)
		b.pending_surrogate = 0
		b.ime_composing = false
		b.dead_char_pending = false
		if b.mouse_buttons_down != 0 {
			b.mouse_buttons_down = 0
			_ = win.ReleaseCapture()
		}
		push_event(Event{kind = .Focus, window = handle, focused = false})
		return 0

	case win.WM_MOUSEMOVE:
		sc := slot.scale if slot.scale > 0 else 1.0
		lx := f32(signed_x_lparam(lparam)) / sc
		ly := f32(signed_y_lparam(lparam)) / sc
		if !b.tracking_mouse {
			tme := win.TRACKMOUSEEVENT{
				cbSize    = size_of(win.TRACKMOUSEEVENT),
				dwFlags   = win.TME_LEAVE,
				hwndTrack = hwnd,
			}
			if win.TrackMouseEvent(&tme) {
				b.tracking_mouse = true
				push_event(Event{kind = .Mouse_Enter, window = handle, x = lx, y = ly, mods = query_modifiers()})
			}
		}
		push_event(Event{kind = .Mouse_Move, window = handle, x = lx, y = ly, mods = query_modifiers()})
		return 0

	case win.WM_MOUSELEAVE:
		b.tracking_mouse = false
		push_event(Event{kind = .Mouse_Leave, window = handle, mods = query_modifiers()})
		return 0

	case win.WM_LBUTTONDOWN, win.WM_LBUTTONUP, win.WM_RBUTTONDOWN, win.WM_RBUTTONUP, win.WM_MBUTTONDOWN, win.WM_MBUTTONUP, win.WM_XBUTTONDOWN, win.WM_XBUTTONUP:
		sc := slot.scale if slot.scale > 0 else 1.0
		lx := f32(signed_x_lparam(lparam)) / sc
		ly := f32(signed_y_lparam(lparam)) / sc
		btn: Mouse_Button
		down: bool
		bit: u8
		switch msg {
		case win.WM_LBUTTONDOWN: btn = .Left; down = true; bit = 1 << 0
		case win.WM_LBUTTONUP:   btn = .Left; down = false; bit = 1 << 0
		case win.WM_RBUTTONDOWN: btn = .Right; down = true; bit = 1 << 1
		case win.WM_RBUTTONUP:   btn = .Right; down = false; bit = 1 << 1
		case win.WM_MBUTTONDOWN: btn = .Middle; down = true; bit = 1 << 2
		case win.WM_MBUTTONUP:   btn = .Middle; down = false; bit = 1 << 2
		case win.WM_XBUTTONDOWN, win.WM_XBUTTONUP:
			down = msg == win.WM_XBUTTONDOWN
			if hiword(uintptr(wparam)) == 1 {
				btn = .Back
				bit = 1 << 3
			} else {
				btn = .Forward
				bit = 1 << 4
			}
		}
		if down {
			if b.mouse_buttons_down == 0 {
				_ = win.SetCapture(hwnd)
			}
			b.mouse_buttons_down |= bit
		} else {
			b.mouse_buttons_down &= ~bit
			if b.mouse_buttons_down == 0 {
				_ = win.ReleaseCapture()
			}
		}
		push_event(Event{
			kind   = .Mouse_Down if down else .Mouse_Up,
			window = handle,
			x      = lx,
			y      = ly,
			button = btn,
			mods   = query_modifiers(),
		})
		return 1 if (msg == win.WM_XBUTTONDOWN || msg == win.WM_XBUTTONUP) else 0

	case win.WM_MOUSEWHEEL, win.WM_MOUSEHWHEEL:
		pt := win.POINT{signed_x_lparam(lparam), signed_y_lparam(lparam)}
		_ = win.ScreenToClient(hwnd, &pt)
		sc := slot.scale if slot.scale > 0 else 1.0
		delta := f32(i16(hiword(uintptr(wparam)))) / 120.0
		dx, dy: f32
		if msg == win.WM_MOUSEWHEEL {
			dy = -delta
		} else {
			dx = delta
		}
		push_event(Event{
			kind   = .Scroll,
			window = handle,
			x      = f32(pt.x) / sc,
			y      = f32(pt.y) / sc,
			dx     = dx,
			dy     = dy,
			mods   = query_modifiers(),
		})
		return 0

	case win.WM_KEYDOWN, win.WM_KEYUP, win.WM_SYSKEYDOWN, win.WM_SYSKEYUP:
		is_sys := msg == win.WM_SYSKEYDOWN || msg == win.WM_SYSKEYUP
		is_down := msg == win.WM_KEYDOWN || msg == win.WM_SYSKEYDOWN
		if is_sys && wparam == win.VK_F4 {
			return win.DefWindowProcW(hwnd, msg, wparam, lparam)
		}
		// The input method took the key: its text arrives as composition.
		if is_down && wparam == win.VK_PROCESSKEY {
			return 0
		}
		sc_code := u16((u32(lparam) >> 16) & 0xFF)
		extended := (u32(lparam) & (1 << 24)) != 0
		repeat := is_down && ((u32(lparam) & (1 << 30)) != 0)
		key := Key.Pause if wparam == win.VK_PAUSE else win32_scancode_to_key(sc_code, extended)
		if is_down {
			slot_key_down(slot, key)
		} else {
			slot_key_up(slot, key)
		}
		push_event(Event{
			kind       = .Key_Down if is_down else .Key_Up,
			window     = handle,
			key        = key,
			layout_key = win32_layout_key(wparam, key),
			mods       = query_modifiers(),
			repeat     = repeat,
		})
		if is_sys {
			return 0
		}
		return 0

	case win.WM_SYSCHAR:
		if loword(uintptr(wparam)) == 0x20 { // VK_SPACE
			return win.DefWindowProcW(hwnd, msg, wparam, lparam)
		}
		return 0

	case win.WM_IME_STARTCOMPOSITION:
		b.ime_composing = true
		return win.DefWindowProcW(hwnd, msg, wparam, lparam)

	case win.WM_IME_ENDCOMPOSITION:
		b.ime_composing = false
		return win.DefWindowProcW(hwnd, msg, wparam, lparam)

	case win.WM_DEADCHAR, win.WM_SYSDEADCHAR:
		b.dead_char_pending = true
		return 0

	case win.WM_IME_CHAR:
		r, ok := decode_utf16_unit(&b.pending_surrogate, u16(wparam))
		if ok && r >= 0x20 && r != 0x7F {
			enc, n := utf8.encode_rune(r)
			if n > 0 {
				ev := Event{
					kind     = .Text,
					window   = handle,
					mods     = query_modifiers(),
					composed = true,
					text_len = u8(n),
				}
				mem.copy(&ev.text_buf[0], &enc[0], n)
				push_event(ev)
			}
		}
		return 0

	case win.WM_CHAR:
		is_composed := b.ime_composing || b.dead_char_pending
		b.dead_char_pending = false
		r, ok := decode_utf16_unit(&b.pending_surrogate, u16(wparam))
		if ok {
			mods := query_modifiers()
			if r == '\r' && !(.Ctrl in mods) && !(.Super in mods) {
				ev := Event{
					kind     = .Text,
					window   = handle,
					mods     = mods,
					composed = is_composed,
					text_len = 1,
				}
				ev.text_buf[0] = '\n'
				push_event(ev)
			} else if r >= 0x20 && r != 0x7F {
				enc, n := utf8.encode_rune(r)
				if n > 0 {
					ev := Event{
						kind     = .Text,
						window   = handle,
						mods     = mods,
						composed = is_composed,
						text_len = u8(n),
					}
					mem.copy(&ev.text_buf[0], &enc[0], n)
					push_event(ev)
				}
			}
		}
		return 0

	case win.WM_DROPFILES:
		hdrop := win.HDROP(uintptr(wparam))
		defer win.DragFinish(hdrop)
		pt: win.POINT
		_ = win.DragQueryPoint(hdrop, &pt)
		sc := slot.scale if slot.scale > 0 else 1.0
		lx := f32(pt.x) / sc
		ly := f32(pt.y) / sc
		count := win.DragQueryFileW(hdrop, 0xFFFFFFFF, nil, 0)
		if count > 0 {
			start := drop_begin()
			buf: [dynamic]u16
			defer delete(buf)
			for i := win.UINT(0); i < count; i += 1 {
				need := win.DragQueryFileW(hdrop, i, nil, 0)
				if need == 0 {
					continue
				}
				resize(&buf, int(need) + 1)
				copied := win.DragQueryFileW(hdrop, i, raw_data(buf), need + 1)
				if copied > 0 {
					if path_utf8, uerr := win.utf16_to_utf8(buf[:copied], context.allocator); uerr == nil {
						if len(path_utf8) > 0 {
							drop_append_path(path_utf8)
						}
						delete(path_utf8)
					}
				}
			}
			drop_commit(handle, lx, ly, start, query_modifiers())
		}
		return 0

	case win.WM_SETTINGCHANGE:
		if lparam == 0 || win32_utf16_equals_ascii(([^]u16)(uintptr(lparam)), "ImmersiveColorSet") {
			_ = theme_sync_and_emit(query_win32_theme())
		}
		return win.DefWindowProcW(hwnd, msg, wparam, lparam)

	case win.WM_DWMCOLORIZATIONCOLORCHANGED:
		_ = theme_sync_and_emit(query_win32_theme())
		return win.DefWindowProcW(hwnd, msg, wparam, lparam)
	}

	return win.DefWindowProcW(hwnd, msg, wparam, lparam)
}

@(private)
centered_work_pos :: proc(w, h: i32) -> (x, y: i32, has_work: bool, work: win.RECT) {
	mi := win.MONITORINFO{cbSize = size_of(win.MONITORINFO)}
	mon := win.MonitorFromPoint(win.POINT{0, 0}, .MONITOR_DEFAULTTOPRIMARY)
	if mon != nil && win.GetMonitorInfoW(mon, &mi) {
		cx := mi.rcWork.left + max((mi.rcWork.right - mi.rcWork.left - w) / 2, 0)
		cy := mi.rcWork.top + max((mi.rcWork.bottom - mi.rcWork.top - h) / 2, 0)
		return cx, cy, true, mi.rcWork
	}
	return 100, 100, false, {}
}

@(private)
backend_open :: proc(slot: ^Window_Slot, handle: Window, desc: Desc) -> Error {
	_ = handle
	if err := init_win32(); err != .None {
		return err
	}

	style := window_style_from_flags(desc.flags)
	ex_style := win.WS_EX_APPWINDOW

	init_x := win.CW_USEDEFAULT
	init_y := win.CW_USEDEFAULT
	if .Borderless in desc.flags {
		init_x, init_y, _, _ = centered_work_pos(desc.width, desc.height)
	}

	title_w := win.utf8_to_utf16(desc.title, context.temp_allocator)
	hwnd := win.CreateWindowExW(
		ex_style,
		"OplatWindow",
		cstring16(raw_data(title_w)),
		style,
		init_x,
		init_y,
		desc.width,
		desc.height,
		nil,
		nil,
		g_w32.hinstance,
		slot,
	)
	if hwnd == nil {
		return .Create_Failed
	}

	slot.backend.hwnd = hwnd
	slot.backend.hdc = win.GetDC(hwnd)
	slot.backend.saved_placement.length = size_of(win.WINDOWPLACEMENT)
	win.DragAcceptFiles(hwnd, true)
	slot.scale = query_scale(hwnd)
	slot.refresh_hz = query_refresh_hz(hwnd)

	pw, ph := compute_pixel_size(desc.width, desc.height, slot.scale)
	if .Borderless in desc.flags {
		m := win.MARGINS{0, 0, 1, 0}
		_ = win.DwmExtendFrameIntoClientArea(hwnd, &m)
		cx, cy, _, _ := centered_work_pos(pw, ph)
		_ = win.SetWindowPos(hwnd, nil, cx, cy, pw, ph, win.SWP_NOZORDER | win.SWP_NOACTIVATE | win.SWP_FRAMECHANGED)
	} else {
		dpi := win.GetDpiForWindow(hwnd)
		if dpi == 0 do dpi = 96
		rc := win.RECT{0, 0, pw, ph}
		_ = win.AdjustWindowRectExForDpi(&rc, style, false, ex_style, dpi)
		_ = win.SetWindowPos(hwnd, nil, 0, 0, rc.right - rc.left, rc.bottom - rc.top, win.SWP_NOMOVE | win.SWP_NOZORDER | win.SWP_NOACTIVATE)
	}

	cr: win.RECT
	_ = win.GetClientRect(hwnd, &cr)
	if cr.right > 0 && cr.bottom > 0 {
		slot.pixel_width = cr.right
		slot.pixel_height = cr.bottom
		slot.width = max(i32(math.round(f32(cr.right) / slot.scale)), 1)
		slot.height = max(i32(math.round(f32(cr.bottom) / slot.scale)), 1)
	}

	if .Fullscreen in desc.flags {
		backend_set_fullscreen(slot, true)
	}
	if !(.Hidden in desc.flags) {
		// A fullscreen window is maximized when it leaves fullscreen.
		cmd := win.SW_MAXIMIZE if (.Maximized in desc.flags) && !slot.fullscreen else win.SW_SHOW
		_ = win.ShowWindow(hwnd, cmd)
	}
	return .None
}

@(private)
backend_close :: proc(slot: ^Window_Slot) {
	b := &slot.backend
	destroy_dib(b)
	if b.hdc != nil && b.hwnd != nil {
		_ = win.ReleaseDC(b.hwnd, b.hdc)
	}
	if b.hwnd != nil {
		_ = win.SetWindowLongPtrW(b.hwnd, win.GWLP_USERDATA, 0)
		_ = win.DestroyWindow(b.hwnd)
	}
	b^ = {}
}

@(private)
pump_messages :: proc() {
	msg: win.MSG
	for win.PeekMessageW(&msg, nil, 0, 0, win.PM_REMOVE) {
		if msg.message == win.WM_QUIT {
			push_event(Event{kind = .Close})
			continue
		}
		_ = win.TranslateMessage(&msg)
		_ = win.DispatchMessageW(&msg)
	}
}

@(private)
any_frame_pending :: proc() -> bool {
	for i := 1; i < MAX_WINDOWS; i += 1 {
		if g_windows[i].active && !g_windows[i].hidden && g_windows[i].backend.frame_pending {
			return true
		}
	}
	return false
}

@(private)
emit_pending_frames :: proc() {
	for i := 1; i < MAX_WINDOWS; i += 1 {
		slot := &g_windows[i]
		if slot.active && !slot.hidden && slot.backend.frame_pending {
			slot.backend.frame_pending = false
			push_event(Event{
				kind   = .Frame,
				window = pack_handle(u16(i), slot.gen),
			})
		}
	}
}

@(private)
backend_poll :: proc() {
	if g_w32.wake_event != nil {
		_ = win.ResetEvent(g_w32.wake_event)
	}
	pump_messages()
	emit_pending_frames()
}

@(private)
wait_msg_or_wake :: proc(ev: win.HANDLE, ms: win.DWORD) -> win.DWORD {
	if ev != nil {
		e := ev
		return win.MsgWaitForMultipleObjects(1, &e, false, ms, win.QS_ALLINPUT)
	}
	return win.MsgWaitForMultipleObjects(0, nil, false, ms, win.QS_ALLINPUT)
}

@(private)
backend_wait :: proc(timeout: Maybe(time.Duration)) -> bool {
	timeout_ms := os_wait_ms(timeout)
	ev := g_w32.wake_event
	pump_messages()
	if g_events.count > 0 {
		return true
	}
	if timeout_ms == 0 {
		return true
	}

	if any_frame_pending() {
		// DwmFlush synchronizes CPU-presented windows with DWM's vsync.
		// In headless/session-0 environments DwmFlush fails; fall back cleanly.
		res := win.DWORD(win.WAIT_TIMEOUT)
		if win.DwmFlush() < 0 {
			ms := win.DWORD(16) if timeout_ms < 0 else win.DWORD(min(timeout_ms, i32(16)))
			res = wait_msg_or_wake(ev, ms)
		}
		pump_messages()
		emit_pending_frames()
		return !(ev != nil && res == win.WAIT_OBJECT_0)
	}

	ms := win.INFINITE if timeout_ms < 0 else win.DWORD(timeout_ms)
	res := wait_msg_or_wake(ev, ms)
	pump_messages()
	return !(ev != nil && res == win.WAIT_OBJECT_0)
}

@(private)
backend_set_title :: proc(slot: ^Window_Slot, title: string) {
	if slot.backend.hwnd == nil {
		return
	}
	title_w := win.utf8_to_utf16(title, context.temp_allocator)
	_ = win.SetWindowTextW(slot.backend.hwnd, cstring16(raw_data(title_w)))
}

@(private)
backend_set_cursor :: proc(slot: ^Window_Slot, cursor: Cursor) {
	hwnd := slot.backend.hwnd
	slot.backend.cursor = cursor
	if g_w32.resizing || hwnd == nil do return
	// Only where WM_SETCURSOR would: the pointer over this window's client
	// area, by the window's own hit test.
	pt: win.POINT
	if !win.GetCursorPos(&pt) || win.WindowFromPoint(pt) != hwnd do return
	at := win.LPARAM(uintptr(u16(pt.x)) | uintptr(u16(pt.y)) << 16)
	if win.SendMessageW(hwnd, win.WM_NCHITTEST, 0, at) != win.HTCLIENT do return
	if cur := g_w32.cursors[cursor]; cur != nil {
		_ = win.SetCursor(cur)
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
	_ = slot
	_ = width
	_ = height
}

@(private)
backend_show :: proc(slot: ^Window_Slot) {
	if slot.backend.hwnd != nil {
		_ = win.ShowWindow(slot.backend.hwnd, win.SW_SHOW)
	}
}

@(private)
backend_hide :: proc(slot: ^Window_Slot) {
	if slot.backend.hwnd != nil {
		_ = win.ShowWindow(slot.backend.hwnd, win.SW_HIDE)
		// Wait for DWM to compose a frame with the window hidden; fails harmlessly in Session 0.
		_ = win.DwmFlush()
	}
}

@(private)
backend_minimize :: proc(slot: ^Window_Slot) {
	if slot.backend.hwnd != nil {
		_ = win.ShowWindow(slot.backend.hwnd, win.SW_MINIMIZE)
	}
}

@(private)
backend_set_maximized :: proc(slot: ^Window_Slot, enabled: bool) {
	if slot.backend.hwnd == nil {
		return
	}
	_ = win.ShowWindow(slot.backend.hwnd, win.SW_MAXIMIZE if enabled else win.SW_RESTORE)
}

@(private)
backend_set_fullscreen :: proc(slot: ^Window_Slot, enabled: bool) {
	hwnd := slot.backend.hwnd
	if hwnd == nil || slot.fullscreen == enabled {
		return
	}
	b := &slot.backend
	if enabled {
		b.saved_style = win.GetWindowLongPtrW(hwnd, win.GWL_STYLE)
		_ = win.GetWindowPlacement(hwnd, &b.saved_placement)
		mi := win.MONITORINFO{cbSize = size_of(win.MONITORINFO)}
		if win.GetMonitorInfoW(win.MonitorFromWindow(hwnd, .MONITOR_DEFAULTTOPRIMARY), &mi) {
			slot.fullscreen = true
			_ = win.SetWindowLongPtrW(hwnd, win.GWL_STYLE, b.saved_style & ~win.LONG_PTR(win.WS_OVERLAPPEDWINDOW))
			_ = win.SetWindowPos(
				hwnd,
				win.HWND_TOP,
				mi.rcMonitor.left,
				mi.rcMonitor.top,
				mi.rcMonitor.right - mi.rcMonitor.left,
				mi.rcMonitor.bottom - mi.rcMonitor.top,
				win.SWP_NOOWNERZORDER | win.SWP_FRAMECHANGED,
			)
		}
	} else {
		slot.fullscreen = false
		// Saved before a window opened fullscreen was first shown, the style
		// and the placement would hide it: it is as visible as it is now, in
		// the state it was opened with.
		visible := win.GetWindowLongPtrW(hwnd, win.GWL_STYLE) & win.LONG_PTR(win.WS_VISIBLE)
		if b.saved_placement.showCmd == u32(win.SW_HIDE) && visible != 0 {
			b.saved_placement.showCmd = u32(win.SW_SHOWMAXIMIZED if .Maximized in slot.flags else win.SW_SHOWNORMAL)
		}
		_ = win.SetWindowLongPtrW(hwnd, win.GWL_STYLE, b.saved_style & ~win.LONG_PTR(win.WS_VISIBLE) | visible)
		_ = win.SetWindowPlacement(hwnd, &b.saved_placement)
		_ = win.SetWindowPos(hwnd, nil, 0, 0, 0, 0, win.SWP_NOMOVE | win.SWP_NOSIZE | win.SWP_NOZORDER | win.SWP_NOOWNERZORDER | win.SWP_FRAMECHANGED)
	}
}

@(private)
backend_request_frame :: proc(slot: ^Window_Slot) {
	if !slot.hidden {
		slot.backend.frame_pending = true
	}
}

@(private)
backend_native_handle :: proc(slot: ^Window_Slot) -> Native_Handle {
	return Native_Handle{
		display = rawptr(g_w32.hinstance),
		surface = rawptr(slot.backend.hwnd),
	}
}

@(private)
backend_clipboard_set :: proc(text: string) -> bool {
	if !win.OpenClipboard(nil) {
		return false
	}
	defer win.CloseClipboard()
	_ = win.EmptyClipboard()

	w := win.utf8_to_utf16(text, context.temp_allocator)
	n_bytes := win.SIZE_T((len(w) + 1) * size_of(u16))
	hmem := win.GlobalAlloc(win.GMEM_MOVEABLE, n_bytes)
	if hmem == nil {
		return false
	}
	ptr := win.GlobalLock(win.HGLOBAL(hmem))
	if ptr == nil {
		return false
	}
	if len(w) > 0 {
		mem.copy(ptr, raw_data(w), len(w) * size_of(u16))
	}
	([^]u16)(ptr)[len(w)] = 0
	_ = win.GlobalUnlock(win.HGLOBAL(hmem))
	return win.SetClipboardData(win.CF_UNICODETEXT, win.HANDLE(hmem)) != nil
}

@(private)
backend_clipboard_get :: proc(allocator := context.allocator) -> (string, bool) {
	if !win.IsClipboardFormatAvailable(win.CF_UNICODETEXT) {
		return "", false
	}
	if !win.OpenClipboard(nil) {
		return "", false
	}
	defer win.CloseClipboard()

	h := win.GetClipboardData(win.CF_UNICODETEXT)
	if h == nil {
		return "", false
	}
	ptr := ([^]u16)(win.GlobalLock(win.HGLOBAL(h)))
	if ptr == nil {
		return "", false
	}
	defer win.GlobalUnlock(win.HGLOBAL(h))

	n := 0
	for ptr[n] != 0 {
		n += 1
	}
	s, err := win.utf16_to_utf8(ptr[:n], allocator)
	if err != nil {
		return "", false
	}
	return s, true
}

@(private)
backend_begin_frame :: proc(slot: ^Window_Slot, width, height: i32) -> (Frame, Error) {
	b := &slot.backend
	if b.hwnd == nil || b.hdc == nil {
		return {}, .Invalid_Window
	}
	if b.frame_in_use {
		return {}, .Busy
	}
	if !ensure_dib(b, width, height) {
		return {}, .Present_Failed
	}
	b.frame_in_use = true
	return Frame{
		pixels       = ([^]u8)(b.dib_bits)[:int(width) * int(height) * 4],
		width        = width,
		height       = height,
		stride_bytes = width * 4,
		slot_index   = 0,
	}, .None
}

@(private)
backend_end_frame :: proc(slot: ^Window_Slot, frame: Frame) -> Error {
	b := &slot.backend
	if b.hwnd == nil || b.hdc == nil {
		return .Invalid_Window
	}
	if !b.frame_in_use || b.dib_dc == nil {
		return .Invalid_Param
	}
	b.frame_in_use = false
	if slot.hidden {
		return .None
	}
	if !b.dib_rgba {
		rgba_to_xrgb8888_inplace(frame.pixels)
	}
	_ = win.BitBlt(b.hdc, 0, 0, frame.width, frame.height, b.dib_dc, 0, 0, win.SRCCOPY)
	b.frame_pending = true
	return .None
}

@(private)
backend_shutdown :: proc() {
	backend_tray_shutdown()
	if g_w32.initialized && g_w32.class_atom != 0 {
		_ = win.UnregisterClassW("OplatWindow", g_w32.hinstance)
	}
	close_wake_event()
	g_w32 = {}
}

@(private)
win32_window_rect_size :: proc(slot: ^Window_Slot) -> (i32, i32) {
	if slot == nil || slot.backend.hwnd == nil {
		return 0, 0
	}
	wr: win.RECT
	if !win.GetWindowRect(slot.backend.hwnd, &wr) {
		return 0, 0
	}
	return wr.right - wr.left, wr.bottom - wr.top
}

@(private)
win32_has_caption_style :: proc(slot: ^Window_Slot) -> bool {
	if slot == nil || slot.backend.hwnd == nil {
		return false
	}
	style := win.DWORD(win.GetWindowLongPtrW(slot.backend.hwnd, win.GWL_STYLE))
	return (style & win.WS_CAPTION) != 0
}
