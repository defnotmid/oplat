package window

// macOS AppKit window backend built on AppKit (NSApplication, NSWindow,
// NSView, NSEvent, NSCursor, NSPasteboard), QuartzCore (CALayer, CATransaction,
// CADisplayLink), CoreGraphics (CGDisplayMode, IOSurfaceRef), and IOSurface
// (triple-buffered zero-copy WindowServer presentation).
//
// Native_Handle exposes display = NSWindow (^AppKit.Window) and
// surface = content NSView (^AppKit.View). View layer-backing (setWantsLayer)
// is deferred until CPU begin_frame so gpu/ can attach CAMetalLayer directly.

import "base:runtime"
import "core:c"
import "core:math"
import "core:mem"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import AK "vendor:darwin/AppKit"
import CA "vendor:darwin/QuartzCore"

foreign import iosurface_lib "system:IOSurface.framework"

@(default_calling_convention = "c")
foreign iosurface_lib {
	kIOSurfaceWidth:           CF.StringRef
	kIOSurfaceHeight:          CF.StringRef
	kIOSurfaceBytesPerElement: CF.StringRef
	kIOSurfacePixelFormat:     CF.StringRef
	kIOSurfaceColorSpace:      CF.StringRef

	IOSurfaceCreate         :: proc(properties: CF.DictionaryRef) -> CG.IOSurfaceRef ---
	IOSurfaceLock           :: proc(buffer: CG.IOSurfaceRef, options: u32, seed: ^u32) -> i32 ---
	IOSurfaceUnlock         :: proc(buffer: CG.IOSurfaceRef, options: u32, seed: ^u32) -> i32 ---
	IOSurfaceGetBaseAddress :: proc(buffer: CG.IOSurfaceRef) -> rawptr ---
	IOSurfaceGetBytesPerRow :: proc(buffer: CG.IOSurfaceRef) -> c.size_t ---
	IOSurfaceIsInUse        :: proc(buffer: CG.IOSurfaceRef) -> CF.Boolean ---
	IOSurfaceSetValue       :: proc(buffer: CG.IOSurfaceRef, key: CF.StringRef, value: CF.TypeRef) ---
}

@(private)
DEFAULT_DISPLAY_HZ :: f32(60.0)
@(private)
NS_RANGE_NOT_FOUND :: NS._NSRange{location = NS.NotFound, length = 0}
@(private)
IOSURFACE_COUNT :: 3
// 'BGRA' (kCVPixelFormatType_32BGRA): native WindowServer format for CALayer.contents.
@(private)
IOSURFACE_PIXEL_FORMAT_BGRA :: i32(0x42475241)

@(private)
Backend_Window :: struct {
	ns_window:       ^AK.Window,
	ns_view:         ^AK.View,
	tracking_area:   ^AK.TrackingArea,
	surfaces:        [IOSURFACE_COUNT]CG.IOSurfaceRef,
	surface_w:       i32,
	surface_h:       i32,
	locked_slot:     i8,
	frame_in_use:    bool,
	frame_pending:   bool,
	wants_layer_set: bool,
	display_link:              ^CA.DisplayLink,
	cursor:                    Cursor,
	mod_mask:                  AK.EventModifierFlags,
	marked_buf:                [128]u8,
	marked_len:                int,
	marked_utf16_len:          NS.UInteger,
	has_marked_text:           bool,
	in_key_down:               bool,
	text_inserted_in_key_down: bool,
	current_key_mods:          Modifiers,
	chrome_mouse_down:         bool,
	chrome_cursor_active:      bool,
	resize_in_progress:        bool,
	resize_edge:               Hit_Test,
	resize_start_mouse:        CG.Point,
	resize_start_frame:        NS.Rect,
	tl_laid_out:               bool,
	tl_titlebar_height:        f32,
	tl_width:                  i32,
	tl_height:                 i32,
	tl_fullscreen:             bool,
}

@(private)
AppKit_State :: struct {
	initialized: bool,
	app:         ^AK.Application,
	delegate:    ^AK.WindowDelegate,
	view_cls:    ObjC.Class,
	dl_target:   ^NS.Object,
	dl_sel:      AK.SEL,
	cursors:     [Cursor]^AK.Cursor,
}

@(private)
g_ak: AppKit_State

@(private)
slot_from_ns_window :: proc(win: ^AK.Window) -> ^Window_Slot {
	if win == nil {
		return nil
	}
	for i := 1; i < MAX_WINDOWS; i += 1 {
		if g_windows[i].active && g_windows[i].backend.ns_window == win {
			return &g_windows[i]
		}
	}
	return nil
}

@(private)
slot_from_display_link :: proc(link: ^CA.DisplayLink) -> ^Window_Slot {
	if link == nil {
		return nil
	}
	for i := 1; i < MAX_WINDOWS; i += 1 {
		if g_windows[i].active && g_windows[i].backend.display_link == link {
			return &g_windows[i]
		}
	}
	return nil
}

@(private)
modifiers_from_ns :: proc(flags: AK.EventModifierFlags) -> Modifiers {
	m: Modifiers
	if .Shift in flags    { m += {.Shift} }
	if .Control in flags  { m += {.Ctrl} }
	if .Option in flags   { m += {.Alt} }
	if .Command in flags  { m += {.Super} }
	if .CapsLock in flags { m += {.Caps_Lock} }
	return m
}

@(private)
query_refresh_hz :: proc(win: ^AK.Window) -> f32 {
	if win != nil {
		if scr := win->screen(); scr != nil {
			fps := scr->maximumFramesPerSecond()
			if fps > 0 {
				return f32(fps)
			}
		}
	}
	mode := CG.DisplayCopyDisplayMode(CG.MainDisplayID())
	if mode != nil {
		hz := CG.DisplayModeGetRefreshRate(mode)
		CG.DisplayModeRelease(mode)
		if hz > 1.0 {
			return f32(hz)
		}
	}
	return DEFAULT_DISPLAY_HZ
}

@(private)
query_scale :: proc(win: ^AK.Window) -> f32 {
	if win != nil {
		sc := f32(win->backingScaleFactor())
		if sc > 0 {
			return sc
		}
	}
	return 1.0
}

@(private)
macos_keycode_to_key :: proc(code: u16) -> Key {
	switch AK.kVK(code) {
	case .ANSI_A:            return .A
	case .ANSI_S:            return .S
	case .ANSI_D:            return .D
	case .ANSI_F:            return .F
	case .ANSI_H:            return .H
	case .ANSI_G:            return .G
	case .ANSI_Z:            return .Z
	case .ANSI_X:            return .X
	case .ANSI_C:            return .C
	case .ANSI_V:            return .V
	case .ANSI_B:            return .B
	case .ANSI_Q:            return .Q
	case .ANSI_W:            return .W
	case .ANSI_E:            return .E
	case .ANSI_R:            return .R
	case .ANSI_Y:            return .Y
	case .ANSI_T:            return .T
	case .ANSI_1:            return .Num_1
	case .ANSI_2:            return .Num_2
	case .ANSI_3:            return .Num_3
	case .ANSI_4:            return .Num_4
	case .ANSI_6:            return .Num_6
	case .ANSI_5:            return .Num_5
	case .ANSI_Equal:        return .Equal
	case .ANSI_9:            return .Num_9
	case .ANSI_7:            return .Num_7
	case .ANSI_Minus:        return .Minus
	case .ANSI_8:            return .Num_8
	case .ANSI_0:            return .Num_0
	case .ANSI_RightBracket: return .Right_Bracket
	case .ANSI_O:            return .O
	case .ANSI_U:            return .U
	case .ANSI_LeftBracket:  return .Left_Bracket
	case .ANSI_I:            return .I
	case .ANSI_P:            return .P
	case .Return:            return .Enter
	case .ANSI_L:            return .L
	case .ANSI_J:            return .J
	case .ANSI_Quote:        return .Apostrophe
	case .ANSI_K:            return .K
	case .ANSI_Semicolon:    return .Semicolon
	case .ANSI_Backslash:    return .Backslash
	case .ANSI_Comma:        return .Comma
	case .ANSI_Slash:        return .Slash
	case .ANSI_N:            return .N
	case .ANSI_M:            return .M
	case .ANSI_Period:       return .Period
	case .Tab:               return .Tab
	case .Space:             return .Space
	case .ANSI_Grave:        return .Grave
	case .Delete:            return .Backspace
	case .Escape:            return .Escape
	case .RightCommand:      return .Right_Super
	case .Command:           return .Left_Super
	case .Shift:             return .Left_Shift
	case .CapsLock:          return .Caps_Lock
	case .Option:            return .Left_Alt
	case .Control:           return .Left_Ctrl
	case .RightShift:        return .Right_Shift
	case .RightOption:       return .Right_Alt
	case .RightControl:      return .Right_Ctrl
	case .ANSI_KeypadDecimal:  return .Numpad_Decimal
	case .ANSI_KeypadMultiply: return .Numpad_Multiply
	case .ANSI_KeypadPlus:     return .Numpad_Plus
	case .ANSI_KeypadClear:    return .Num_Lock
	case .ANSI_KeypadDivide:   return .Numpad_Divide
	case .ANSI_KeypadEnter:    return .Numpad_Enter
	case .ANSI_KeypadMinus:    return .Numpad_Minus
	case .ANSI_KeypadEquals:   return .Numpad_Equal
	case .ANSI_Keypad0:        return .Numpad_0
	case .ANSI_Keypad1:        return .Numpad_1
	case .ANSI_Keypad2:        return .Numpad_2
	case .ANSI_Keypad3:        return .Numpad_3
	case .ANSI_Keypad4:        return .Numpad_4
	case .ANSI_Keypad5:        return .Numpad_5
	case .ANSI_Keypad6:        return .Numpad_6
	case .ANSI_Keypad7:        return .Numpad_7
	case .ANSI_Keypad8:        return .Numpad_8
	case .ANSI_Keypad9:        return .Numpad_9
	case .F5:                return .F5
	case .F6:                return .F6
	case .F7:                return .F7
	case .F3:                return .F3
	case .F8:                return .F8
	case .F9:                return .F9
	case .F11:               return .F11
	case .F10:               return .F10
	case .F12:               return .F12
	case .Help:              return .Insert
	case .Home:              return .Home
	case .PageUp:            return .Page_Up
	case .ForwardDelete:     return .Delete
	case .F4:                return .F4
	case .End:               return .End
	case .F2:                return .F2
	case .PageDown:          return .Page_Down
	case .F1:                return .F1
	case .LeftArrow:         return .Left
	case .RightArrow:        return .Right
	case .DownArrow:         return .Down
	case .UpArrow:           return .Up
	case .Function, .F17, .VolumeUp, .VolumeDown, .Mute, .F18, .F19, .F20, .F13, .F16, .F14, .F15,
	     .JIS_Yen, .JIS_Underscore, .JIS_KeypadComma, .JIS_Eisu, .JIS_Kana, .ISO_Section:
		return .Unknown
	}
	return .Unknown
}

@(private)
window_style_mask_from_flags :: proc(flags: Flags) -> AK.WindowStyleMask {
	mask := AK.WindowStyleMask{.Titled, .Closable, .Miniaturizable}
	if .Borderless in flags {
		mask += {.FullSizeContentView}
	}
	if .Resizable in flags {
		mask += {.Resizable}
	}
	return mask
}

@(private)
sync_slot_size :: proc(slot: ^Window_Slot) {
	b := &slot.backend
	if b.ns_window == nil || b.ns_view == nil {
		return
	}
	bounds := b.ns_view->bounds()
	cw := max(i32(math.round(f64(bounds.size.width))), 1)
	ch := max(i32(math.round(f64(bounds.size.height))), 1)
	sc := query_scale(b.ns_window)
	pw, ph := compute_pixel_size(cw, ch, sc)
	slot.width = cw
	slot.height = ch
	slot.scale = sc
	slot.pixel_width = pw
	slot.pixel_height = ph
	slot.maximized = b.ns_window->isZoomed()
	slot.refresh_hz = query_refresh_hz(b.ns_window)
}

@(private)
on_display_link :: proc "c" (self: AK.id, cmd: AK.SEL, link: ^CA.DisplayLink) {
	_ = self
	_ = cmd
	if link == nil {
		return
	}
	link->setPaused(true)
	context = runtime.default_context()
	NS.scoped_autoreleasepool()
	slot := slot_from_display_link(link)
	if slot == nil || !slot.active || slot.hidden {
		return
	}
	slot.backend.frame_pending = false
	push_event(Event{kind = .Frame, window = handle_for_slot(slot)})
	if g_ak.app != nil {
		wake := AK.Event.otherEventWithType(.ApplicationDefined, {}, {}, 0, 0, nil, 0, 0, 0)
		if wake != nil {
			g_ak.app->postEvent(wake, false)
		}
	}
}

@(private)
on_window_should_close :: proc(sender: ^AK.Window) -> bool {
	slot := slot_from_ns_window(sender)
	if slot != nil {
		push_event(Event{kind = .Close, window = handle_for_slot(slot)})
	}
	return false
}

@(private)
on_window_did_resize :: proc(notification: ^NS.Notification) {
	if notification == nil {
		return
	}
	ns_win := cast(^AK.Window)notification->object()
	slot := slot_from_ns_window(ns_win)
	if slot == nil {
		return
	}
	sync_slot_size(slot)
	layout_traffic_lights(slot)
	handle := handle_for_slot(slot)
	push_event(Event{
		kind         = .Resize,
		window       = handle,
		width        = slot.width,
		height       = slot.height,
		pixel_width  = slot.pixel_width,
		pixel_height = slot.pixel_height,
		scale        = slot.scale,
	})
	if slot.backend.ns_view != nil && (slot.backend.ns_view->inLiveResize() || slot.backend.resize_in_progress) && slot.on_paint != nil {
		slot.on_paint(handle, slot.on_paint_data)
	}
}

@(private)
on_window_backing_or_screen_changed :: proc(notification: ^NS.Notification) {
	if notification == nil {
		return
	}
	ns_win := cast(^AK.Window)notification->object()
	slot := slot_from_ns_window(ns_win)
	if slot == nil {
		return
	}
	old_scale := slot.scale
	sync_slot_size(slot)
	if slot.scale != old_scale {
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

@(private)
sync_held_modifier_keys :: proc(slot: ^Window_Slot, flags: AK.EventModifierFlags) {
	if .Shift in flags    { slot_key_down(slot, .Left_Shift) }
	if .Control in flags  { slot_key_down(slot, .Left_Ctrl) }
	if .Option in flags   { slot_key_down(slot, .Left_Alt) }
	if .Command in flags  { slot_key_down(slot, .Left_Super) }
	if .CapsLock in flags { slot_key_down(slot, .Caps_Lock) }
}

@(private)
on_window_did_become_key :: proc(notification: ^NS.Notification) {
	if notification == nil {
		return
	}
	slot := slot_from_ns_window(cast(^AK.Window)notification->object())
	if slot != nil {
		slot_clear_held_keys(slot)
		flags := AK.Event.modifierFlagsStatic()
		slot.backend.mod_mask = flags
		sync_held_modifier_keys(slot, flags)
		push_event(Event{
			kind    = .Focus,
			window  = handle_for_slot(slot),
			focused = true,
			mods    = modifiers_from_ns(flags),
		})
	}
}

@(private)
on_window_did_resign_key :: proc(notification: ^NS.Notification) {
	if notification == nil {
		return
	}
	slot := slot_from_ns_window(cast(^AK.Window)notification->object())
	if slot != nil {
		slot_clear_held_keys(slot)
		slot.backend.mod_mask = {}
		slot.backend.chrome_mouse_down = false
		slot.backend.chrome_cursor_active = false
		slot.backend.resize_in_progress = false
		slot.backend.resize_edge = .Normal
		slot.backend.has_marked_text = false
		slot.backend.marked_len = 0
		slot.backend.marked_utf16_len = 0
		push_event(Event{kind = .Focus, window = handle_for_slot(slot), focused = false})
	}
}

@(private)
on_window_did_enter_fullscreen :: proc(notification: ^NS.Notification) {
	if notification == nil {
		return
	}
	slot := slot_from_ns_window(cast(^AK.Window)notification->object())
	if slot != nil {
		slot.fullscreen = true
		slot.backend.resize_in_progress = false
		slot.backend.resize_edge = .Normal
		slot.backend.chrome_cursor_active = false
		slot.backend.tl_laid_out = false
	}
}

@(private)
on_window_did_exit_fullscreen :: proc(notification: ^NS.Notification) {
	if notification == nil {
		return
	}
	slot := slot_from_ns_window(cast(^AK.Window)notification->object())
	if slot != nil {
		slot.fullscreen = false
		layout_traffic_lights(slot, true)
	}
}

@(private)
drag_has_file_urls :: proc(info: ^AK.DraggingInfo) -> bool {
	if info == nil {
		return false
	}
	pb := info->draggingPasteboard()
	if pb == nil {
		return false
	}
	types := NS.Array.arrayWithObject(cast(AK.id)AK.PasteboardTypeFileURL)
	return pb->availableTypeFromArray(types) != nil
}

@(private)
view_accepts_first_responder :: proc "c" (self: ^AK.View, cmd: AK.SEL) -> bool {
	_ = self
	_ = cmd
	return true
}

@(private)
view_dragging_entered :: proc "c" (self: ^AK.View, cmd: AK.SEL, sender: ^AK.DraggingInfo) -> AK.DragOperation {
	_ = self
	_ = cmd
	context = runtime.default_context()
	NS.scoped_autoreleasepool()
	if drag_has_file_urls(sender) {
		return {.Copy}
	}
	return {}
}

@(private)
view_prepare_for_drag :: proc "c" (self: ^AK.View, cmd: AK.SEL, sender: ^AK.DraggingInfo) -> bool {
	_ = self
	_ = cmd
	context = runtime.default_context()
	NS.scoped_autoreleasepool()
	return drag_has_file_urls(sender)
}

@(private)
view_perform_drag :: proc "c" (self: ^AK.View, cmd: AK.SEL, sender: ^AK.DraggingInfo) -> bool {
	_ = cmd
	if self == nil || sender == nil {
		return false
	}
	context = runtime.default_context()
	NS.scoped_autoreleasepool()

	slot := slot_from_ns_window(self->window())
	if slot == nil {
		return false
	}
	pb := sender->draggingPasteboard()
	if pb == nil {
		return false
	}
	items := pb->pasteboardItems()
	if items == nil {
		return false
	}

	pt := sender->draggingLocation()
	vp := self->convertPoint_fromView(pt, nil)
	bounds := self->bounds()
	lx := f32(vp.x)
	ly := f32(bounds.size.height) - f32(vp.y)

	start := drop_begin()
	count := items->count()
	for i := NS.UInteger(0); i < count; i += 1 {
		item := cast(^AK.PasteboardItem)items->objectAtIndex(i)
		if item == nil {
			continue
		}
		url_str := item->stringForType(AK.PasteboardTypeFileURL)
		if url_str == nil {
			continue
		}
		url := NS.URL.URLWithString(url_str)
		if url == nil {
			continue
		}
		resolved := url->filePathURL()
		if resolved == nil {
			resolved = url
		}
		path_ns := resolved->path()
		if path_ns == nil {
			continue
		}
		if cs := path_ns->UTF8String(); cs != nil {
			path := string(cs)
			if len(path) > 0 {
				drop_append_path(path)
			}
		}
	}

	if int(len(g_drops.spans)) - int(start) == 0 {
		return false
	}
	mods := modifiers_from_ns(AK.Event.modifierFlagsStatic())
	drop_commit(handle_for_slot(slot), lx, ly, start, mods)
	return true
}

@(private)
ns_string_from_text_arg :: proc(obj: AK.id) -> ^NS.String {
	if obj == nil {
		return nil
	}
	ns_obj := cast(^NS.ObjectProtocol)obj
	if attr_cls := ObjC.objc_getClass("NSAttributedString"); attr_cls != nil && ns_obj->isKindOfClass(attr_cls) {
		return (cast(^NS.AttributedString)obj)->string()
	}
	if str_cls := ObjC.objc_getClass("NSString"); str_cls != nil && ns_obj->isKindOfClass(str_cls) {
		return cast(^NS.String)obj
	}
	return nil
}

@(private)
push_filtered_appkit_text :: proc(w: Window, s: string, mods: Modifiers, composed: bool) {
	if len(s) == 0 {
		return
	}
	buf: [dynamic]u8
	defer delete(buf)
	for r in s {
		if r < 0x20 || r == 0x7F || (r >= 0xE000 && r <= 0xF8FF) {
			continue
		}
		enc, n := encode_rune_utf8(r)
		if n > 0 {
			append(&buf, ..enc[:n])
		}
	}
	if len(buf) > 0 {
		push_text_events(w, string(buf[:]), mods, composed)
	}
}

@(private)
view_has_marked_text :: proc "c" (self: ^AK.View, cmd: AK.SEL) -> bool {
	_ = cmd
	if self == nil {
		return false
	}
	context = runtime.default_context()
	slot := slot_from_ns_window(self->window())
	return slot != nil && slot.backend.has_marked_text
}

@(private)
view_marked_range :: proc "c" (self: ^AK.View, cmd: AK.SEL) -> NS._NSRange {
	_ = cmd
	if self == nil {
		return NS_RANGE_NOT_FOUND
	}
	context = runtime.default_context()
	slot := slot_from_ns_window(self->window())
	if slot == nil || !slot.backend.has_marked_text {
		return NS_RANGE_NOT_FOUND
	}
	return NS._NSRange{location = 0, length = slot.backend.marked_utf16_len}
}

@(private)
view_selected_range :: proc "c" (self: ^AK.View, cmd: AK.SEL) -> NS._NSRange {
	_ = self
	_ = cmd
	return NS_RANGE_NOT_FOUND
}

@(private)
view_unmark_text :: proc "c" (self: ^AK.View, cmd: AK.SEL) {
	_ = cmd
	if self == nil {
		return
	}
	context = runtime.default_context()
	slot := slot_from_ns_window(self->window())
	if slot != nil {
		slot.backend.has_marked_text = false
		slot.backend.marked_len = 0
		slot.backend.marked_utf16_len = 0
	}
}

@(private)
view_set_marked_text :: proc "c" (self: ^AK.View, cmd: AK.SEL, obj: AK.id, sel_range: NS._NSRange, rep_range: NS._NSRange) {
	_ = cmd
	_ = sel_range
	_ = rep_range
	if self == nil {
		return
	}
	context = runtime.default_context()
	NS.scoped_autoreleasepool()
	slot := slot_from_ns_window(self->window())
	if slot == nil {
		return
	}
	b := &slot.backend
	ns_str := ns_string_from_text_arg(obj)
	if ns_str == nil {
		b.has_marked_text = false
		b.marked_len = 0
		b.marked_utf16_len = 0
		return
	}
	utf16_len := ns_str->length()
	if utf16_len == 0 {
		b.has_marked_text = false
		b.marked_len = 0
		b.marked_utf16_len = 0
		return
	}
	b.has_marked_text = true
	b.marked_utf16_len = utf16_len
	if cs := ns_str->UTF8String(); cs != nil {
		s := string(cs)
		n := min(len(s), len(b.marked_buf))
		mem.copy(&b.marked_buf[0], raw_data(s), n)
		b.marked_len = n
	} else {
		b.marked_len = 0
	}
}

@(private)
view_insert_text :: proc "c" (self: ^AK.View, cmd: AK.SEL, obj: AK.id, rep_range: NS._NSRange) {
	_ = cmd
	_ = rep_range
	if self == nil {
		return
	}
	context = runtime.default_context()
	NS.scoped_autoreleasepool()
	slot := slot_from_ns_window(self->window())
	if slot == nil {
		return
	}
	b := &slot.backend
	was_composed := b.has_marked_text || !b.in_key_down
	b.has_marked_text = false
	b.marked_len = 0
	b.marked_utf16_len = 0
	b.text_inserted_in_key_down = true

	ns_str := ns_string_from_text_arg(obj)
	if ns_str == nil {
		return
	}
	if cs := ns_str->UTF8String(); cs != nil {
		mods := b.current_key_mods if b.in_key_down else modifiers_from_ns(AK.Event.modifierFlagsStatic())
		push_filtered_appkit_text(handle_for_slot(slot), string(cs), mods, was_composed)
	}
}

@(private)
view_do_command_by_selector :: proc "c" (self: ^AK.View, cmd: AK.SEL, sel: AK.SEL) {
	_ = self
	_ = cmd
	_ = sel
}

@(private)
view_valid_attributes :: proc "c" (self: ^AK.View, cmd: AK.SEL) -> ^NS.Array {
	_ = self
	_ = cmd
	return NS.Array.array()
}

@(private)
view_attributed_substring :: proc "c" (self: ^AK.View, cmd: AK.SEL, rng: NS._NSRange, actual: ^NS._NSRange) -> ^NS.AttributedString {
	_ = self
	_ = cmd
	_ = rng
	if actual != nil {
		actual^ = NS_RANGE_NOT_FOUND
	}
	return nil
}

@(private)
view_character_index :: proc "c" (self: ^AK.View, cmd: AK.SEL, pt: CG.Point) -> NS.UInteger {
	_ = self
	_ = cmd
	_ = pt
	return NS.NotFound
}

@(private)
view_first_rect :: proc "c" (self: ^AK.View, cmd: AK.SEL, rng: NS._NSRange, actual: ^NS._NSRange) -> NS.Rect {
	_ = cmd
	_ = rng
	if actual != nil {
		actual^ = NS_RANGE_NOT_FOUND
	}
	if self == nil {
		return {}
	}
	context = runtime.default_context()
	win := self->window()
	if win == nil {
		return {}
	}
	win_rect := self->convertRect_toView(NS.Rect{origin = {20, 20}, size = {0, 20}}, nil)
	return win->convertRectToScreen(win_rect)
}

@(private)
init_appkit :: proc() -> Error {
	if g_ak.initialized {
		return .None
	}
	if !NS.Thread.isMainThreadStatic() {
		return .Unsupported
	}

	app := AK.Application.sharedApplication()
	if app == nil {
		return .Connect_Failed
	}
	_ = app->setActivationPolicy(.Regular)
	app->finishLaunching()

	if g_ak.delegate == nil {
		tmpl := AK.WindowDelegateTemplate{
			windowShouldClose                = on_window_should_close,
			windowDidResize                  = on_window_did_resize,
			windowDidChangeBackingProperties = on_window_backing_or_screen_changed,
			windowDidChangeScreen            = on_window_backing_or_screen_changed,
			windowDidBecomeKey               = on_window_did_become_key,
			windowDidResignKey               = on_window_did_resign_key,
			windowDidEnterFullScreen         = on_window_did_enter_fullscreen,
			windowDidExitFullScreen          = on_window_did_exit_fullscreen,
		}
		g_ak.delegate = AK.window_delegate_register_and_alloc(tmpl, "OplatWindowDelegate", runtime.default_context())
		if g_ak.delegate == nil {
			return .Create_Failed
		}
	}

	if g_ak.dl_target == nil {
		ns_obj := ObjC.objc_getClass("NSObject")
		cls := ObjC.objc_allocateClassPair(ns_obj, "OplatDisplayLinkTarget", 0)
		if cls == nil {
			cls = ObjC.objc_lookUpClass("OplatDisplayLinkTarget")
		}
		if cls == nil {
			return .Create_Failed
		}
		sel := ObjC.sel_registerName("onDisplayLink:")
		_ = ObjC.class_addMethod(cls, sel, auto_cast on_display_link, "v@:@")
		ObjC.objc_registerClassPair(cls)
		inst := ObjC.class_createInstance(cls, 0)
		if inst == nil {
			return .Create_Failed
		}
		g_ak.dl_target = cast(^NS.Object)inst
		g_ak.dl_sel = sel
	}

	if g_ak.view_cls == nil {
		cls := ObjC.objc_lookUpClass("OplatContentView")
		if cls == nil {
			ns_view_cls := ObjC.objc_getClass("NSView")
			cls = ObjC.objc_allocateClassPair(ns_view_cls, "OplatContentView", 0)
			if cls == nil {
				return .Create_Failed
			}
			_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("acceptsFirstResponder"), auto_cast view_accepts_first_responder, "B@:")
			_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("draggingEntered:"), auto_cast view_dragging_entered, "Q@:@")
			_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("draggingUpdated:"), auto_cast view_dragging_entered, "Q@:@")
			_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("prepareForDragOperation:"), auto_cast view_prepare_for_drag, "B@:@")
			_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("performDragOperation:"), auto_cast view_perform_drag, "B@:@")
			_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("hasMarkedText"), auto_cast view_has_marked_text, "B@:")
			_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("markedRange"), auto_cast view_marked_range, "{_NSRange=QQ}@:")
			_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("selectedRange"), auto_cast view_selected_range, "{_NSRange=QQ}@:")
			_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("unmarkText"), auto_cast view_unmark_text, "v@:")
			_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("setMarkedText:selectedRange:replacementRange:"), auto_cast view_set_marked_text, "v@:@{_NSRange=QQ}{_NSRange=QQ}")
			_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("insertText:replacementRange:"), auto_cast view_insert_text, "v@:@{_NSRange=QQ}")
			_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("doCommandBySelector:"), auto_cast view_do_command_by_selector, "v@::")
			_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("validAttributesForMarkedText"), auto_cast view_valid_attributes, "@@:")
			_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("attributedSubstringForProposedRange:actualRange:"), auto_cast view_attributed_substring, "@@:{_NSRange=QQ}^{_NSRange=QQ}")
			_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("characterIndexForPoint:"), auto_cast view_character_index, "Q@:{CGPoint=dd}")
			_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("firstRectForCharacterRange:actualRange:"), auto_cast view_first_rect, "{CGRect={CGPoint=dd}{CGSize=dd}}@:{_NSRange=QQ}^{_NSRange=QQ}")
			if proto := ObjC.objc_getProtocol("NSDraggingDestination"); proto != nil {
				_ = ObjC.class_addProtocol(cls, proto)
			}
			if proto := ObjC.objc_getProtocol("NSTextInputClient"); proto != nil {
				_ = ObjC.class_addProtocol(cls, proto)
			}
			ObjC.objc_registerClassPair(cls)
		}
		g_ak.view_cls = cls
	}

	g_ak.cursors[.Default] = AK.Cursor.arrowCursor()
	g_ak.cursors[.Pointer] = AK.Cursor.pointingHandCursor()
	g_ak.cursors[.Text] = AK.Cursor.IBeamCursor()
	g_ak.cursors[.Crosshair] = AK.Cursor.crosshairCursor()
	g_ak.cursors[.Move] = AK.Cursor.openHandCursor()
	g_ak.cursors[.Not_Allowed] = AK.Cursor.operationNotAllowedCursor()
	g_ak.cursors[.Grab] = AK.Cursor.openHandCursor()
	g_ak.cursors[.Grabbing] = AK.Cursor.closedHandCursor()
	g_ak.cursors[.Resize_NS] = AK.Cursor.resizeUpDownCursor()
	g_ak.cursors[.Resize_EW] = AK.Cursor.resizeLeftRightCursor()
	g_ak.cursors[.Resize_NESW] = AK.Cursor.frameResizeCursorFromPosition(AK.CursorFrameResizePosition_TopRight, AK.CursorFrameResizeDirections_All)
	g_ak.cursors[.Resize_NWSE] = AK.Cursor.frameResizeCursorFromPosition(AK.CursorFrameResizePosition_TopLeft, AK.CursorFrameResizeDirections_All)
	g_ak.cursors[.Wait] = AK.Cursor.arrowCursor()

	g_ak.app = app
	g_ak.initialized = true
	return .None
}

@(private)
create_iosurface :: proc(w, h: i32) -> CG.IOSurfaceRef {
	vw := w
	vh := h
	vbpe := i32(4)
	vfmt := IOSURFACE_PIXEL_FORMAT_BGRA
	nw := CF.NumberCreate(nil, .SInt32Type, &vw)
	nh := CF.NumberCreate(nil, .SInt32Type, &vh)
	nbpe := CF.NumberCreate(nil, .SInt32Type, &vbpe)
	nfmt := CF.NumberCreate(nil, .SInt32Type, &vfmt)
	defer {
		if nw != nil { CF.Release(CF.TypeRef(nw)) }
		if nh != nil { CF.Release(CF.TypeRef(nh)) }
		if nbpe != nil { CF.Release(CF.TypeRef(nbpe)) }
		if nfmt != nil { CF.Release(CF.TypeRef(nfmt)) }
	}
	if nw == nil || nh == nil || nbpe == nil || nfmt == nil {
		return nil
	}

	keys := [4]rawptr{
		rawptr(kIOSurfaceWidth),
		rawptr(kIOSurfaceHeight),
		rawptr(kIOSurfaceBytesPerElement),
		rawptr(kIOSurfacePixelFormat),
	}
	vals := [4]rawptr{
		rawptr(nw),
		rawptr(nh),
		rawptr(nbpe),
		rawptr(nfmt),
	}
	dict := CF.DictionaryCreate(nil, &keys[0], &vals[0], 4, &CF.kTypeDictionaryKeyCallBacks, &CF.kTypeDictionaryValueCallBacks)
	if dict == nil {
		return nil
	}
	defer CF.Release(CF.TypeRef(dict))

	surf := IOSurfaceCreate(dict)
	if surf != nil {
		IOSurfaceSetValue(surf, kIOSurfaceColorSpace, CF.TypeRef(CG.ColorSpaceSRGB))
	}
	return surf
}

@(private)
destroy_surfaces :: proc(b: ^Backend_Window) {
	if b.locked_slot >= 0 && b.locked_slot < IOSURFACE_COUNT && b.surfaces[b.locked_slot] != nil {
		_ = IOSurfaceUnlock(b.surfaces[b.locked_slot], 0, nil)
	}
	b.locked_slot = -1
	b.frame_in_use = false
	if b.wants_layer_set && b.ns_view != nil {
		if layer := b.ns_view->layer(); layer != nil {
			CA.Transaction.begin()
			CA.Transaction.setDisableActions(true)
			layer->setContents(nil)
			CA.Transaction.commit()
			CA.Transaction.flush()
		}
	}
	for i := 0; i < IOSURFACE_COUNT; i += 1 {
		if b.surfaces[i] != nil {
			CF.Release(CF.TypeRef(b.surfaces[i]))
			b.surfaces[i] = nil
		}
	}
	b.surface_w = 0
	b.surface_h = 0
}

@(private)
ensure_surfaces :: proc(b: ^Backend_Window, w, h: i32) -> bool {
	if b.surface_w == w && b.surface_h == h && b.surfaces[0] != nil {
		return true
	}
	destroy_surfaces(b)
	for i := 0; i < IOSURFACE_COUNT; i += 1 {
		surf := create_iosurface(w, h)
		if surf == nil {
			destroy_surfaces(b)
			return false
		}
		b.surfaces[i] = surf
	}
	b.surface_w = w
	b.surface_h = h
	b.locked_slot = -1
	return true
}

@(private)
event_view_coords :: proc(slot: ^Window_Slot, ev: ^AK.Event) -> (f32, f32) {
	b := &slot.backend
	pt := ev->locationInWindow()
	if b.ns_view == nil {
		return f32(pt.x), f32(pt.y)
	}
	vp := b.ns_view->convertPoint_fromView(pt, nil)
	bounds := b.ns_view->bounds()
	return f32(vp.x), f32(bounds.size.height) - f32(vp.y)
}

@(private)
modifier_key_from_code :: proc(code: u16) -> (Key, AK.EventModifierFlag, bool) {
	#partial switch AK.kVK(code) {
	case .Shift:        return .Left_Shift, .Shift, true
	case .RightShift:   return .Right_Shift, .Shift, true
	case .Control:      return .Left_Ctrl, .Control, true
	case .RightControl: return .Right_Ctrl, .Control, true
	case .Option:       return .Left_Alt, .Option, true
	case .RightOption:  return .Right_Alt, .Option, true
	case .Command:      return .Left_Super, .Command, true
	case .RightCommand: return .Right_Super, .Command, true
	case .CapsLock:     return .Caps_Lock, .CapsLock, true
	case:               return .Unknown, .CapsLock, false
	}
}

@(private)
layout_traffic_lights :: proc(slot: ^Window_Slot, force := false) {
	b := &slot.backend
	ns_win := b.ns_window
	if ns_win == nil || !(.Borderless in slot.flags) || slot.fullscreen {
		return
	}
	if !force &&
		b.tl_laid_out &&
		b.tl_titlebar_height == slot.chrome_titlebar_height &&
		b.tl_width == slot.width &&
		b.tl_height == slot.height &&
		b.tl_fullscreen == slot.fullscreen {
		return
	}

	ns_win->setTitlebarAppearsTransparent(true)
	ns_win->setTitleVisibility(.Hidden)

	buttons := [3]AK.WindowButton{.CloseButton, .MiniaturizeButton, .ZoomButton}
	for btn_kind in buttons {
		if btn := ns_win->standardWindowButton(btn_kind); btn != nil {
			btn->setHidden(false)
		}
	}

	b.tl_laid_out = true
	b.tl_titlebar_height = slot.chrome_titlebar_height
	b.tl_width = slot.width
	b.tl_height = slot.height
	b.tl_fullscreen = slot.fullscreen

	if slot.chrome_titlebar_height <= 0 {
		return
	}
	close_btn := ns_win->standardWindowButton(.CloseButton)
	if close_btn == nil {
		return
	}
	titlebar := close_btn->superview()
	if titlebar == nil {
		return
	}
	th := CG.Float(slot.chrome_titlebar_height)
	bar_h := max(CG.Float(28), th)
	if container := titlebar->superview(); container != nil {
		if parent := container->superview(); parent != nil {
			pb := parent->bounds()
			cy := CG.Float(0) if parent->isFlipped() else (pb.size.height - bar_h)
			container->setFrame(NS.Rect{origin = {0, cy}, size = {pb.size.width, bar_h}})
			titlebar->setFrame(container->bounds())
		}
	}

	tb_bounds := titlebar->bounds()
	flipped := titlebar->isFlipped()
	for btn_kind in buttons {
		btn := ns_win->standardWindowButton(btn_kind)
		if btn == nil {
			continue
		}
		bf := btn->frame()
		top_off := max((th - bf.size.height) * 0.5, 0)
		by := top_off if flipped else (tb_bounds.size.height - top_off - bf.size.height)
		btn->setFrameOrigin(NS.Point{bf.origin.x, by})
	}
}

@(private)
backend_set_chrome :: proc(slot: ^Window_Slot) {
	NS.scoped_autoreleasepool()
	layout_traffic_lights(slot)
}

@(private)
backend_traffic_lights_inset :: proc(slot: ^Window_Slot) -> f32 {
	ns_win := slot.backend.ns_window
	if ns_win == nil || !(.Borderless in slot.flags) || slot.fullscreen {
		return 0
	}
	close_btn := ns_win->standardWindowButton(.CloseButton)
	zoom_btn := ns_win->standardWindowButton(.ZoomButton)
	if close_btn == nil || zoom_btn == nil || close_btn->isHidden() || zoom_btn->isHidden() {
		return 0
	}
	cr := close_btn->convertRect_toView(close_btn->bounds(), nil)
	zr := zoom_btn->convertRect_toView(zoom_btn->bounds(), nil)
	return max(f32(zr.origin.x + zr.size.width + cr.origin.x), 0)
}

@(private)
event_hits_traffic_lights :: proc(slot: ^Window_Slot, ev: ^AK.Event) -> bool {
	ns_win := slot.backend.ns_window
	if ns_win == nil || ev == nil || !(.Borderless in slot.flags) || slot.fullscreen {
		return false
	}
	pt := ev->locationInWindow()
	for btn_kind in ([3]AK.WindowButton{.CloseButton, .MiniaturizeButton, .ZoomButton}) {
		btn := ns_win->standardWindowButton(btn_kind)
		if btn == nil || btn->isHidden() {
			continue
		}
		r := btn->convertRect_toView(btn->bounds(), nil)
		if pt.x >= r.origin.x && pt.x < r.origin.x + r.size.width && pt.y >= r.origin.y && pt.y < r.origin.y + r.size.height {
			return true
		}
	}
	return false
}

@(private)
perform_titlebar_double_click :: proc(slot: ^Window_Slot) {
	ns_win := slot.backend.ns_window
	if ns_win == nil {
		return
	}
	action := "Maximize"
	if defaults := NS.UserDefaults.standardUserDefaults(); defaults != nil {
		key_ns := NS.to_ns_string("AppleActionOnDoubleClick")
		defer key_ns->release()
		if val := defaults->stringForKey(key_ns); val != nil {
			if cs := val->UTF8String(); cs != nil {
				action = string(cs)
			}
		}
	}
	switch action {
	case "None":
		return
	case "Minimize":
		ns_win->miniaturize(nil)
	case "Fill":
		if .Resizable in slot.flags {
			fill_sel := ObjC.sel_registerName("_zoomFill:")
			if ns_win->respondsToSelector(fill_sel) {
				ns_win->performSelector_withObject(fill_sel, nil)
			} else {
				ns_win->zoom(nil)
			}
		}
	case:
		if .Resizable in slot.flags {
			ns_win->zoom(nil)
		}
	}
}

// Interactive borderless edge/corner resize follows AppKit's documented
// NSWindow.setFrame:display:, NSEvent.mouseLocation, NSScreen.visibleFrame,
// NSWindow.minSize/maxSize/contentMinSize/contentMaxSize, and NSCursor.set
// APIs. AppKit exposes performWindowDragWithEvent: for dragging a window,
// with no documented public equivalent for edge/corner resize inside a
// FullSizeContentView borderless window.
@(private)
compute_resized_frame :: proc(
	start: NS.Rect,
	edge: Hit_Test,
	dx, dy: CG.Float,
	min_size, max_size: NS.Size,
	clamp_bounds: NS.Rect,
	has_clamp_bounds: bool,
	top_limit: CG.Float,
	has_top_limit: bool,
) -> NS.Rect {
	RESIZE_UNBOUNDED :: CG.Float(1e7)

	min_w := max(CG.Float(1), min_size.width)
	min_h := max(CG.Float(1), min_size.height)
	max_w := max_size.width if (max_size.width >= min_w && max_size.width < RESIZE_UNBOUNDED) else RESIZE_UNBOUNDED
	max_h := max_size.height if (max_size.height >= min_h && max_size.height < RESIZE_UNBOUNDED) else RESIZE_UNBOUNDED

	out := start
	start_right := start.origin.x + start.size.width
	start_top := start.origin.y + start.size.height

	#partial switch edge {
	case .Resize_Right, .Resize_Top_Right, .Resize_Bottom_Right:
		w := clamp(start.size.width + dx, min_w, max_w)
		if has_clamp_bounds {
			cap_right := max(clamp_bounds.origin.x + clamp_bounds.size.width, start_right)
			w = min(w, max(min_w, cap_right - start.origin.x))
		}
		out.size.width = w
	case .Resize_Left, .Resize_Top_Left, .Resize_Bottom_Left:
		w := clamp(start.size.width - dx, min_w, max_w)
		if has_clamp_bounds {
			cap_left := min(clamp_bounds.origin.x, start.origin.x)
			w = min(w, max(min_w, start_right - cap_left))
		}
		out.size.width = w
		out.origin.x = start_right - w
	}

	#partial switch edge {
	case .Resize_Top, .Resize_Top_Left, .Resize_Top_Right:
		h := clamp(start.size.height + dy, min_h, max_h)
		if has_top_limit {
			cap_top := max(top_limit, start_top)
			h = min(h, max(min_h, cap_top - start.origin.y))
		}
		out.size.height = h
	case .Resize_Bottom, .Resize_Bottom_Left, .Resize_Bottom_Right:
		h := clamp(start.size.height - dy, min_h, max_h)
		if has_clamp_bounds {
			cap_bottom := min(clamp_bounds.origin.y, start.origin.y)
			h = min(h, max(min_h, start_top - cap_bottom))
		}
		out.size.height = h
		out.origin.y = start_top - h
	}

	out.origin.x = CG.Float(math.round(f64(out.origin.x)))
	out.origin.y = CG.Float(math.round(f64(out.origin.y)))
	out.size.width = CG.Float(math.round(f64(out.size.width)))
	out.size.height = CG.Float(math.round(f64(out.size.height)))
	return out
}

@(private)
query_resize_limits :: proc(slot: ^Window_Slot, start: NS.Rect) -> (
	min_size: NS.Size,
	max_size: NS.Size,
	clamp_bounds: NS.Rect,
	has_clamp: bool,
	top_limit: CG.Float,
	has_top: bool,
) {
	FINITE_LIMIT :: CG.Float(1e7)

	ns_win := slot.backend.ns_window
	if ns_win == nil {
		min_size = {max(CG.Float(slot.min_width), 1), max(CG.Float(slot.min_height), 1)}
		return
	}

	win_min := ns_win->minSize()
	cmin := ns_win->contentMinSize()
	cmin_frame := ns_win->frameRectForContentRect(NS.Rect{size = cmin}).size
	min_size.width = max(CG.Float(1), max(CG.Float(slot.min_width), max(win_min.width, cmin_frame.width)))
	min_size.height = max(CG.Float(1), max(CG.Float(slot.min_height), max(win_min.height, cmin_frame.height)))

	win_max := ns_win->maxSize()
	cmax := ns_win->contentMaxSize()
	cmax_frame := cmax
	if cmax.width > 0 && cmax.width < FINITE_LIMIT && cmax.height > 0 && cmax.height < FINITE_LIMIT {
		cmax_frame = ns_win->frameRectForContentRect(NS.Rect{size = cmax}).size
	} else {
		if cmax.width > 0 && cmax.width < FINITE_LIMIT {
			cmax_frame.width = ns_win->frameRectForContentRect(NS.Rect{size = {cmax.width, min_size.height}}).size.width
		} else {
			cmax_frame.width = FINITE_LIMIT
		}
		if cmax.height > 0 && cmax.height < FINITE_LIMIT {
			cmax_frame.height = ns_win->frameRectForContentRect(NS.Rect{size = {min_size.width, cmax.height}}).size.height
		} else {
			cmax_frame.height = FINITE_LIMIT
		}
	}
	win_max_w := win_max.width if (win_max.width > 0 && win_max.width < FINITE_LIMIT) else FINITE_LIMIT
	win_max_h := win_max.height if (win_max.height > 0 && win_max.height < FINITE_LIMIT) else FINITE_LIMIT
	max_size.width = min(win_max_w, cmax_frame.width)
	max_size.height = min(win_max_h, cmax_frame.height)

	union_min_x, union_min_y, union_max_x, union_max_y: CG.Float
	cur_scr := ns_win->screen()
	cur_top := CG.Float(0)
	if cur_scr != nil {
		cur_vis := cur_scr->visibleFrame()
		if cur_vis.size.width > 0 && cur_vis.size.height > 0 {
			cur_top = cur_vis.origin.y + cur_vis.size.height
			top_limit = cur_top
			has_top = true
		}
	}

	if screens := AK.Screen.screens(); screens != nil {
		count := screens->count()
		for i := NS.UInteger(0); i < count; i += 1 {
			scr := cast(^AK.Screen)screens->objectAtIndex(i)
			if scr == nil {
				continue
			}
			vf := scr->visibleFrame()
			if vf.size.width <= 0 || vf.size.height <= 0 {
				continue
			}
			vx1 := vf.origin.x + vf.size.width
			vy1 := vf.origin.y + vf.size.height
			if !has_clamp {
				union_min_x = vf.origin.x
				union_min_y = vf.origin.y
				union_max_x = vx1
				union_max_y = vy1
				has_clamp = true
			} else {
				union_min_x = min(union_min_x, vf.origin.x)
				union_min_y = min(union_min_y, vf.origin.y)
				union_max_x = max(union_max_x, vx1)
				union_max_y = max(union_max_y, vy1)
			}
			// Allow dragging the top edge into a stacked monitor above this window.
			if has_top && vf.origin.y >= cur_top - 1 && vx1 > start.origin.x && vf.origin.x < start.origin.x + start.size.width {
				top_limit = max(top_limit, vy1)
			}
		}
	}

	if !has_clamp && cur_scr != nil {
		vf := cur_scr->visibleFrame()
		if vf.size.width > 0 && vf.size.height > 0 {
			union_min_x = vf.origin.x
			union_min_y = vf.origin.y
			union_max_x = vf.origin.x + vf.size.width
			union_max_y = vf.origin.y + vf.size.height
			has_clamp = true
		}
	}

	if has_clamp {
		clamp_bounds = NS.Rect{
			origin = {union_min_x, union_min_y},
			size   = {union_max_x - union_min_x, union_max_y - union_min_y},
		}
		if !has_top {
			top_limit = union_max_y
			has_top = true
		}
	}
	return
}

@(private)
update_chrome_cursor :: proc(slot: ^Window_Slot, lx, ly: f32, skip_chrome: bool) {
	b := &slot.backend
	if b.resize_in_progress {
		if cur := g_ak.cursors[hit_test_to_cursor(b.resize_edge)]; cur != nil {
			cur->set()
		}
		return
	}
	if skip_chrome || !(.Borderless in slot.flags) || slot.fullscreen {
		if b.chrome_cursor_active {
			b.chrome_cursor_active = false
			if cur := g_ak.cursors[b.cursor]; cur != nil {
				cur->set()
			}
		}
		return
	}
	ht := eval_hit_test(slot, lx, ly)
	if ht != .Normal && ht != .Draggable {
		b.chrome_cursor_active = true
		if cur := g_ak.cursors[hit_test_to_cursor(ht)]; cur != nil {
			cur->set()
		}
	} else if b.chrome_cursor_active {
		b.chrome_cursor_active = false
		if cur := g_ak.cursors[b.cursor]; cur != nil {
			cur->set()
		}
	}
}

@(private)
handle_nsevent :: proc(ev: ^AK.Event) {
	if ev == nil {
		return
	}
	ev_type := ev->type()
	if ev_type == .ApplicationDefined {
		return
	}

	slot := slot_from_ns_window(ev->window())
	if slot == nil {
		g_ak.app->sendEvent(ev)
		return
	}
	handle := handle_for_slot(slot)
	b := &slot.backend
	flags := ev->modifierFlags()
	mods := modifiers_from_ns(flags)

	#partial switch ev_type {
	case .LeftMouseDown, .RightMouseDown, .OtherMouseDown:
		lx, ly := event_view_coords(slot, ev)
		if ev_type == .LeftMouseDown {
			outside_view := lx < 0 || ly < 0 || lx >= f32(slot.width) || ly >= f32(slot.height)
			if event_hits_traffic_lights(slot, ev) || outside_view {
				b.chrome_mouse_down = true
				g_ak.app->sendEvent(ev)
				return
			}
			if (.Borderless in slot.flags) && !slot.fullscreen {
				ht := eval_hit_test(slot, lx, ly)
				if ht == .Draggable {
					if ev->clickCount() == 2 {
						perform_titlebar_double_click(slot)
					} else {
						b.ns_window->performWindowDragWithEvent(ev)
					}
					return
				} else if ht != .Normal {
					b.chrome_mouse_down = false
					if !b.ns_window->isKeyWindow() {
						b.ns_window->makeKeyAndOrderFront(nil)
					}
					b.resize_in_progress = true
					b.resize_edge = ht
					b.resize_start_mouse = AK.Event.mouseLocation()
					b.resize_start_frame = b.ns_window->frame()
					b.chrome_cursor_active = true
					if cur := g_ak.cursors[hit_test_to_cursor(ht)]; cur != nil {
						cur->set()
					}
					return
				}
			}
			b.chrome_mouse_down = false
			if !b.ns_window->isKeyWindow() {
				b.ns_window->makeKeyAndOrderFront(nil)
			}
		}
		btn: Mouse_Button = .Left
		#partial switch ev_type {
		case .LeftMouseDown:  btn = .Left
		case .RightMouseDown: btn = .Right
		case .OtherMouseDown:
			bn := ev->buttonNumber()
			if bn == 2 {
				btn = .Middle
			} else if bn == 3 {
				btn = .Back
			} else {
				btn = .Forward
			}
		}
		push_event(Event{kind = .Mouse_Down, window = handle, x = lx, y = ly, button = btn, mods = mods})

	case .LeftMouseUp, .RightMouseUp, .OtherMouseUp:
		if ev_type == .LeftMouseUp && b.resize_in_progress {
			b.resize_in_progress = false
			b.resize_edge = .Normal
			lx, ly := event_view_coords(slot, ev)
			outside_view := lx < 0 || ly < 0 || lx >= f32(slot.width) || ly >= f32(slot.height)
			skip := outside_view || event_hits_traffic_lights(slot, ev)
			if skip {
				b.chrome_cursor_active = false
				if cur := g_ak.cursors[.Default if outside_view else b.cursor]; cur != nil {
					cur->set()
				}
			} else {
				b.chrome_cursor_active = true
				update_chrome_cursor(slot, lx, ly, false)
			}
			return
		}
		if ev_type == .LeftMouseUp && b.chrome_mouse_down {
			b.chrome_mouse_down = false
			g_ak.app->sendEvent(ev)
			return
		}
		lx, ly := event_view_coords(slot, ev)
		btn: Mouse_Button = .Left
		#partial switch ev_type {
		case .LeftMouseUp:  btn = .Left
		case .RightMouseUp: btn = .Right
		case .OtherMouseUp:
			bn := ev->buttonNumber()
			if bn == 2 {
				btn = .Middle
			} else if bn == 3 {
				btn = .Back
			} else {
				btn = .Forward
			}
		}
		push_event(Event{kind = .Mouse_Up, window = handle, x = lx, y = ly, button = btn, mods = mods})

	case .MouseMoved, .LeftMouseDragged, .RightMouseDragged, .OtherMouseDragged:
		if ev_type == .LeftMouseDragged && b.resize_in_progress {
			cur_mouse := AK.Event.mouseLocation()
			dx := cur_mouse.x - b.resize_start_mouse.x
			dy := cur_mouse.y - b.resize_start_mouse.y
			min_sz, max_sz, clamp_bounds, has_clamp, top_limit, has_top := query_resize_limits(slot, b.resize_start_frame)
			new_frame := compute_resized_frame(
				b.resize_start_frame,
				b.resize_edge,
				dx,
				dy,
				min_sz,
				max_sz,
				clamp_bounds,
				has_clamp,
				top_limit,
				has_top,
			)
			cur_frame := b.ns_window->frame()
			if new_frame.origin.x != cur_frame.origin.x ||
				new_frame.origin.y != cur_frame.origin.y ||
				new_frame.size.width != cur_frame.size.width ||
				new_frame.size.height != cur_frame.size.height {
				b.ns_window->setFrame(new_frame, true)
			}
			if cur := g_ak.cursors[hit_test_to_cursor(b.resize_edge)]; cur != nil {
				cur->set()
			}
			return
		}
		if ev_type == .LeftMouseDragged && b.chrome_mouse_down {
			g_ak.app->sendEvent(ev)
			return
		}
		lx, ly := event_view_coords(slot, ev)
		push_event(Event{kind = .Mouse_Move, window = handle, x = lx, y = ly, mods = mods})
		g_ak.app->sendEvent(ev)
		if ev_type == .MouseMoved {
			outside_view := lx < 0 || ly < 0 || lx >= f32(slot.width) || ly >= f32(slot.height)
			update_chrome_cursor(slot, lx, ly, outside_view || event_hits_traffic_lights(slot, ev))
		}

	case .MouseEntered:
		g_ak.app->sendEvent(ev)
		if b.tracking_area == nil || ev->trackingArea() == b.tracking_area {
			lx, ly := event_view_coords(slot, ev)
			push_event(Event{kind = .Mouse_Enter, window = handle, x = lx, y = ly, mods = mods})
		}

	case .MouseExited:
		g_ak.app->sendEvent(ev)
		if b.tracking_area == nil || ev->trackingArea() == b.tracking_area {
			if !b.resize_in_progress && b.chrome_cursor_active {
				b.chrome_cursor_active = false
				if cur := g_ak.cursors[.Default]; cur != nil {
					cur->set()
				}
			}
			push_event(Event{kind = .Mouse_Leave, window = handle, mods = mods})
		}

	case .ScrollWheel:
		lx, ly := event_view_coords(slot, ev)
		sx, sy := ev->scrollingDelta()
		if ev->hasPreciseScrollingDeltas() {
			sx /= 10.0
			sy /= 10.0
		}
		dx := f32(-sx)
		dy := f32(-sy)
		if dx == 0 { dx = 0 }
		if dy == 0 { dy = 0 }
		push_event(Event{
			kind   = .Scroll,
			window = handle,
			x      = lx,
			y      = ly,
			dx     = dx,
			dy     = dy,
			mods   = mods,
		})

	case .KeyDown:
		key := macos_keycode_to_key(u16(ev->keyCode()))
		slot_key_down(slot, key)
		push_event(Event{
			kind   = .Key_Down,
			window = handle,
			key    = key,
			mods   = mods,
			repeat = ev->isARepeat(),
		})
		if !(.Ctrl in mods) && !(.Super in mods) {
			had_marked := b.has_marked_text
			b.in_key_down = true
			b.text_inserted_in_key_down = false
			b.current_key_mods = mods
			if b.ns_view != nil {
				ev_arr := NS.Array.arrayWithObject(cast(AK.id)ev)
				(cast(^AK.Responder)b.ns_view)->interpretKeyEvents(ev_arr)
			}
			b.in_key_down = false
			if (key == .Enter || key == .Numpad_Enter) && !had_marked && !b.text_inserted_in_key_down {
				push_text_events(handle, "\n", mods, false)
			}
		}
		// Forward Command shortcuts to menu/system, swallow regular keys to avoid alert beep.
		if .Super in mods {
			g_ak.app->sendEvent(ev)
		}

	case .KeyUp:
		key := macos_keycode_to_key(u16(ev->keyCode()))
		slot_key_up(slot, key)
		push_event(Event{
			kind   = .Key_Up,
			window = handle,
			key    = key,
			mods   = mods,
		})

	case .FlagsChanged:
		if key, flag, ok := modifier_key_from_code(u16(ev->keyCode())); ok {
			is_down := flag in flags
			was_down := flag in b.mod_mask
			if is_down != was_down {
				if is_down {
					b.mod_mask += {flag}
					slot_key_down(slot, key)
				} else {
					b.mod_mask -= {flag}
					slot_key_up(slot, key)
					#partial switch flag {
					case .Shift:   slot_key_up(slot, .Left_Shift); slot_key_up(slot, .Right_Shift)
					case .Control: slot_key_up(slot, .Left_Ctrl); slot_key_up(slot, .Right_Ctrl)
					case .Option:  slot_key_up(slot, .Left_Alt); slot_key_up(slot, .Right_Alt)
					case .Command: slot_key_up(slot, .Left_Super); slot_key_up(slot, .Right_Super)
					}
				}
				push_event(Event{
					kind   = .Key_Down if is_down else .Key_Up,
					window = handle,
					key    = key,
					mods   = mods,
				})
			}
		}

	case:
		g_ak.app->sendEvent(ev)
	}
}

@(private)
encode_rune_utf8 :: proc(r: rune) -> ([4]u8, int) {
	buf: [4]u8
	c := u32(r)
	if c <= 0x7F {
		buf[0] = u8(c)
		return buf, 1
	} else if c <= 0x7FF {
		buf[0] = 0xC0 | u8(c >> 6)
		buf[1] = 0x80 | u8(c & 0x3F)
		return buf, 2
	} else if c <= 0xFFFF {
		buf[0] = 0xE0 | u8(c >> 12)
		buf[1] = 0x80 | u8((c >> 6) & 0x3F)
		buf[2] = 0x80 | u8(c & 0x3F)
		return buf, 3
	} else if c <= 0x10FFFF {
		buf[0] = 0xF0 | u8(c >> 18)
		buf[1] = 0x80 | u8((c >> 12) & 0x3F)
		buf[2] = 0x80 | u8((c >> 6) & 0x3F)
		buf[3] = 0x80 | u8(c & 0x3F)
		return buf, 4
	}
	return buf, 0
}

@(private)
emit_fallback_frames :: proc() {
	for i := 1; i < MAX_WINDOWS; i += 1 {
		slot := &g_windows[i]
		if slot.active && !slot.hidden && slot.backend.frame_pending && slot.backend.display_link == nil {
			slot.backend.frame_pending = false
			push_event(Event{kind = .Frame, window = pack_handle(u16(i), slot.gen)})
		}
	}
}

@(private)
any_fallback_frame_pending :: proc() -> bool {
	for i := 1; i < MAX_WINDOWS; i += 1 {
		if g_windows[i].active && !g_windows[i].hidden && g_windows[i].backend.frame_pending && g_windows[i].backend.display_link == nil {
			return true
		}
	}
	return false
}

@(private)
pump_events :: proc() {
	if g_ak.app == nil {
		return
	}
	past := NS.Date.distantPast()
	for {
		ev := g_ak.app->nextEventMatchingMask(AK.EventMaskAny, past, NS.DefaultRunLoopMode, true)
		if ev == nil {
			break
		}
		handle_nsevent(ev)
	}
	emit_fallback_frames()
}

@(private)
backend_open :: proc(slot: ^Window_Slot, handle: Window, desc: Desc) -> Error {
	_ = handle
	NS.scoped_autoreleasepool()
	if err := init_appkit(); err != .None {
		return err
	}

	mask := window_style_mask_from_flags(desc.flags)
	content_rect := NS.Rect{
		origin = {0, 0},
		size   = {CG.Float(desc.width), CG.Float(desc.height)},
	}
	ns_win := AK.Window.alloc()->initWithContentRect(content_rect, mask, .Buffered, false)
	if ns_win == nil {
		return .Create_Failed
	}

	raw_view := cast(^AK.View)ObjC.class_createInstance(g_ak.view_cls, 0)
	ns_view: ^AK.View
	if raw_view != nil {
		ns_view = raw_view->initWithFrame(content_rect)
	}
	if ns_view == nil {
		ns_win->close()
		return .Create_Failed
	}
	ns_win->setContentView(ns_view)
	ns_view->release()
	_ = ns_win->makeFirstResponder(ns_view)
	ns_view->registerForDraggedTypes(NS.Array.arrayWithObject(cast(AK.id)AK.PasteboardTypeFileURL))

	ns_win->setReleasedWhenClosed(false)
	ns_win->setAcceptsMouseMovedEvents(true)
	ns_win->setDelegate(g_ak.delegate)

	title_ns := NS.to_ns_string(desc.title)
	defer title_ns->release()
	ns_win->setTitle(title_ns)

	if .Borderless in desc.flags {
		ns_win->setTitlebarAppearsTransparent(true)
		ns_win->setTitleVisibility(.Hidden)
	}

	if desc.min_width > 0 || desc.min_height > 0 {
		mw := max(desc.min_width, 1)
		mh := max(desc.min_height, 1)
		ns_win->setContentMinSize(NS.Size{CG.Float(mw), CG.Float(mh)})
	}

	ta_opts := AK.TrackingAreaOptions{.MouseEnteredAndExited, .ActiveAlways, .InVisibleRect}
	ta := AK.TrackingArea.alloc()->initWithRect(NS.Rect{}, ta_opts, cast(AK.id)ns_view, nil)
	if ta != nil {
		ns_view->addTrackingArea(ta)
	}

	ns_win->center()

	dl := ns_view->displayLinkWithTarget(cast(AK.id)g_ak.dl_target, g_ak.dl_sel)
	if dl != nil {
		dl->retain()
		dl->setPaused(true)
		dl->addToRunLoop(NS.RunLoop.mainRunLoop(), NS.RunLoopCommonModes)
	}

	slot.backend.ns_window = ns_win
	slot.backend.ns_view = ns_view
	slot.backend.tracking_area = ta
	slot.backend.display_link = dl
	slot.backend.locked_slot = -1
	sync_slot_size(slot)
	layout_traffic_lights(slot, true)

	if .Maximized in desc.flags {
		ns_win->zoom(nil)
	}
	if .Fullscreen in desc.flags {
		slot.fullscreen = true
		ns_win->toggleFullScreen(nil)
	}
	if !(.Hidden in desc.flags) {
		ns_win->makeKeyAndOrderFront(nil)
		g_ak.app->activateIgnoringOtherApps(true)
	}
	return .None
}

@(private)
backend_close :: proc(slot: ^Window_Slot) {
	NS.scoped_autoreleasepool()
	b := &slot.backend
	if b.display_link != nil {
		b.display_link->invalidate()
		b.display_link->release()
		b.display_link = nil
	}
	destroy_surfaces(b)
	if b.tracking_area != nil {
		if b.ns_view != nil {
			b.ns_view->removeTrackingArea(b.tracking_area)
		}
		b.tracking_area->release()
	}
	if b.ns_window != nil {
		b.ns_window->setDelegate(nil)
		b.ns_window->orderOut(nil)
		b.ns_window->close()
		b.ns_window->release()
	}
	b^ = {}
}

@(private)
backend_poll :: proc() {
	NS.scoped_autoreleasepool()
	pump_events()
}

@(private)
backend_wait :: proc(timeout_ms: i32) {
	NS.scoped_autoreleasepool()
	pump_events()
	if g_events.count > 0 {
		return
	}
	if g_ak.app == nil {
		return
	}

	if any_fallback_frame_pending() {
		exp := NS.Date.dateWithTimeIntervalSinceNow(0.016)
		ev := g_ak.app->nextEventMatchingMask(AK.EventMaskAny, exp, NS.DefaultRunLoopMode, true)
		if ev != nil {
			handle_nsevent(ev)
		}
		pump_events()
		return
	}

	if timeout_ms == 0 {
		return
	}
	exp := NS.Date.distantFuture() if timeout_ms < 0 else NS.Date.dateWithTimeIntervalSinceNow(NS.TimeInterval(f64(timeout_ms) / 1000.0))
	ev := g_ak.app->nextEventMatchingMask(AK.EventMaskAny, exp, NS.DefaultRunLoopMode, true)
	if ev != nil {
		handle_nsevent(ev)
	}
	pump_events()
}

@(private)
backend_set_title :: proc(slot: ^Window_Slot, title: string) {
	if slot.backend.ns_window == nil {
		return
	}
	NS.scoped_autoreleasepool()
	s := NS.to_ns_string(title)
	defer s->release()
	slot.backend.ns_window->setTitle(s)
}

@(private)
backend_set_cursor :: proc(slot: ^Window_Slot, cursor: Cursor) {
	slot.backend.cursor = cursor
	if slot.backend.chrome_cursor_active || slot.backend.resize_in_progress {
		return
	}
	if cur := g_ak.cursors[cursor]; cur != nil {
		cur->set()
	}
}

@(private)
backend_set_min_size :: proc(slot: ^Window_Slot, width, height: i32) {
	if slot.backend.ns_window == nil {
		return
	}
	slot.backend.ns_window->setContentMinSize(NS.Size{CG.Float(max(width, 1)), CG.Float(max(height, 1))})
}

@(private)
backend_show :: proc(slot: ^Window_Slot) {
	if slot.backend.ns_window != nil {
		slot.backend.ns_window->makeKeyAndOrderFront(nil)
	}
}

@(private)
backend_hide :: proc(slot: ^Window_Slot) {
	if slot.backend.ns_window != nil {
		slot.backend.ns_window->orderOut(nil)
	}
}

@(private)
backend_minimize :: proc(slot: ^Window_Slot) {
	if slot.backend.ns_window != nil {
		slot.backend.ns_window->miniaturize(nil)
	}
}

@(private)
backend_set_maximized :: proc(slot: ^Window_Slot, enabled: bool) {
	if slot.backend.ns_window == nil {
		return
	}
	if slot.backend.ns_window->isZoomed() != enabled {
		slot.backend.ns_window->zoom(nil)
	}
}

@(private)
backend_set_fullscreen :: proc(slot: ^Window_Slot, enabled: bool) {
	if slot.backend.ns_window == nil || slot.fullscreen == enabled {
		return
	}
	slot.fullscreen = enabled
	slot.backend.ns_window->toggleFullScreen(nil)
}

@(private)
backend_request_frame :: proc(slot: ^Window_Slot) {
	if slot.hidden {
		return
	}
	slot.backend.frame_pending = true
	if slot.backend.display_link != nil {
		slot.backend.display_link->setPaused(false)
	}
}

@(private)
backend_native_handle :: proc(slot: ^Window_Slot) -> Native_Handle {
	return Native_Handle{
		display = rawptr(slot.backend.ns_window),
		surface = rawptr(slot.backend.ns_view),
	}
}

@(private)
backend_clipboard_set :: proc(text: string) -> bool {
	NS.scoped_autoreleasepool()
	pb := AK.Pasteboard.generalPasteboard()
	if pb == nil {
		return false
	}
	pb->clearContents()
	s := NS.to_ns_string(text)
	defer s->release()
	return pb->setString(s, AK.PasteboardTypeString)
}

@(private)
backend_clipboard_get :: proc(allocator := context.allocator) -> (string, bool) {
	NS.scoped_autoreleasepool()
	pb := AK.Pasteboard.generalPasteboard()
	if pb == nil {
		return "", false
	}
	s := pb->stringForType(AK.PasteboardTypeString)
	if s == nil {
		return "", false
	}
	return NS.to_odin_string(s, allocator), true
}

@(private)
backend_begin_frame :: proc(slot: ^Window_Slot, width, height: i32) -> (Frame, Error) {
	b := &slot.backend
	if b.ns_window == nil || b.ns_view == nil {
		return {}, .Invalid_Window
	}
	if b.frame_in_use {
		return {}, .Busy
	}
	if !b.wants_layer_set {
		b.ns_view->setWantsLayer(true)
		b.wants_layer_set = true
	}
	if !ensure_surfaces(b, width, height) {
		return {}, .Present_Failed
	}

	chosen := -1
	for i := 0; i < IOSURFACE_COUNT; i += 1 {
		if b.surfaces[i] != nil && !bool(IOSurfaceIsInUse(b.surfaces[i])) {
			chosen = i
			break
		}
	}
	if chosen < 0 {
		return {}, .Busy
	}

	surf := b.surfaces[chosen]
	if IOSurfaceLock(surf, 0, nil) != 0 {
		return {}, .Present_Failed
	}
	base := IOSurfaceGetBaseAddress(surf)
	stride := i32(IOSurfaceGetBytesPerRow(surf))
	if base == nil || stride < width * 4 {
		_ = IOSurfaceUnlock(surf, 0, nil)
		return {}, .Present_Failed
	}

	b.frame_in_use = true
	b.locked_slot = i8(chosen)
	return Frame{
		pixels       = ([^]u8)(base)[:int(stride) * int(height)],
		width        = width,
		height       = height,
		stride_bytes = stride,
		slot_index   = i8(chosen),
	}, .None
}

@(private)
backend_end_frame :: proc(slot: ^Window_Slot, frame: Frame) -> Error {
	b := &slot.backend
	if b.ns_window == nil || b.ns_view == nil {
		return .Invalid_Window
	}
	idx := int(frame.slot_index)
	if !b.frame_in_use || idx != int(b.locked_slot) || idx < 0 || idx >= IOSURFACE_COUNT {
		return .Invalid_Param
	}
	surf := b.surfaces[idx]
	if surf == nil || frame.width <= 0 || frame.height <= 0 {
		return .Invalid_Param
	}

	row_bytes := int(frame.width) * 4
	stride := int(frame.stride_bytes)
	if stride < row_bytes || len(frame.pixels) < stride * int(frame.height) {
		return .Invalid_Param
	}
	for y := 0; y < int(frame.height); y += 1 {
		off := y * stride
		rgba_to_xrgb8888_inplace(frame.pixels[off : off + row_bytes])
	}

	_ = IOSurfaceUnlock(surf, 0, nil)
	b.frame_in_use = false
	b.locked_slot = -1

	layer := b.ns_view->layer()
	if layer == nil {
		return .Present_Failed
	}

	CA.Transaction.begin()
	CA.Transaction.setDisableActions(true)
	layer->setContentsScale(CG.Float(slot.scale if slot.scale > 0 else 1.0))
	layer->setOpaque(true)
	layer->setContents(cast(AK.id)surf)
	CA.Transaction.commit()

	backend_request_frame(slot)
	return .None
}

@(private)
backend_shutdown :: proc() {
	// Preserve delegate and display link target because ObjC class registration
	// persists for the lifetime of the process.
	del := g_ak.delegate
	dl_target := g_ak.dl_target
	dl_sel := g_ak.dl_sel
	g_ak = {}
	g_ak.delegate = del
	g_ak.dl_target = dl_target
	g_ak.dl_sel = dl_sel
}
