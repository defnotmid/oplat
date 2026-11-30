package window

// macOS system tray backend built on AppKit's NSStatusBar / NSStatusItem /
// NSMenu / NSBitmapImageRep API.

import "base:runtime"
import "core:mem"
import CG "core:sys/darwin/CoreGraphics"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import AK "vendor:darwin/AppKit"

@(private)
Backend_Tray :: struct {
	status_item: ^AK.StatusItem,
	menu:        ^AK.Menu,
	image:       ^AK.Image,
	target:      ^NS.Object,
	handle:      Tray,
}

@(private)
Tray_AppKit_Globals :: struct {
	target_cls: ObjC.Class,
	click_sel:  AK.SEL,
	item_sel:   AK.SEL,
}

@(private)
g_tray_ak: Tray_AppKit_Globals

@(private)
find_tray_slot_by_target :: proc(target: ^NS.Object) -> ^Tray_Slot {
	if target == nil {
		return nil
	}
	for i := 1; i < MAX_TRAYS; i += 1 {
		if g_trays[i].active && g_trays[i].backend.target == target {
			return &g_trays[i]
		}
	}
	return nil
}

@(private)
on_tray_click :: proc "c" (self: ObjC.id, _cmd: ObjC.SEL, sender: ObjC.id) {
	_ = _cmd
	_ = sender
	context = runtime.default_context()
	slot := find_tray_slot_by_target(cast(^NS.Object)self)
	if slot == nil {
		return
	}
	push_event(Event{
		kind      = .Tray,
		tray      = slot.backend.handle,
		tray_item = 0,
	})
}

@(private)
on_tray_menu_item :: proc "c" (self: ObjC.id, _cmd: ObjC.SEL, sender: ObjC.id) {
	_ = _cmd
	context = runtime.default_context()
	slot := find_tray_slot_by_target(cast(^NS.Object)self)
	if slot == nil || sender == nil {
		return
	}
	mi := cast(^AK.MenuItem)sender
	tag := int(mi->tag())
	if tag <= 0 || tag > slot.item_count {
		return
	}
	item_id := slot.item_ids[tag - 1]
	if item_id == 0 {
		return
	}
	push_event(Event{
		kind      = .Tray,
		tray      = slot.backend.handle,
		tray_item = item_id,
	})
}

@(private)
ensure_tray_appkit_class :: proc() -> bool {
	if g_tray_ak.target_cls != nil {
		return true
	}
	cls := ObjC.objc_lookUpClass("OplatTrayTarget")
	if cls == nil {
		ns_obj := ObjC.objc_getClass("NSObject")
		cls = ObjC.objc_allocateClassPair(ns_obj, "OplatTrayTarget", 0)
		if cls == nil {
			return false
		}
		click_sel := ObjC.sel_registerName("onTrayClick:")
		item_sel := ObjC.sel_registerName("onTrayMenuItem:")
		_ = ObjC.class_addMethod(cls, click_sel, auto_cast on_tray_click, "v@:@")
		_ = ObjC.class_addMethod(cls, item_sel, auto_cast on_tray_menu_item, "v@:@")
		ObjC.objc_registerClassPair(cls)
	}
	g_tray_ak.target_cls = cls
	g_tray_ak.click_sel = ObjC.sel_registerName("onTrayClick:")
	g_tray_ak.item_sel = ObjC.sel_registerName("onTrayMenuItem:")
	return true
}

@(private)
create_nsimage_from_rgba :: proc(icon_rgba: []u8, width, height: i32) -> ^AK.Image {
	rep := AK.BitmapImageRep.alloc()->initWithBitmapDataPlanes_pixelsWide_pixelsHigh_bitsPerSample_samplesPerPixel_hasAlpha_isPlanar_colorSpaceName_bytesPerRow_bitsPerPixel(
		nil,
		NS.Integer(width),
		NS.Integer(height),
		8,
		4,
		true,
		false,
		AK.CalibratedRGBColorSpace,
		NS.Integer(width * 4),
		32,
	)
	if rep == nil {
		return nil
	}
	defer rep->release()

	dst := rep->bitmapData()
	if dst == nil {
		return nil
	}
	n_bytes := int(width) * int(height) * 4
	mem.copy(dst, raw_data(icon_rgba), n_bytes)

	pt_w := min(CG.Float(width), CG.Float(18.0))
	pt_h := min(CG.Float(height), CG.Float(18.0))
	img := AK.Image.alloc()->initWithSize(NS.Size{pt_w, pt_h})
	if img == nil {
		return nil
	}
	img->addRepresentation(cast(^AK.ImageRep)rep)
	return img
}

@(private)
backend_tray_open :: proc(slot: ^Tray_Slot, handle: Tray, desc: Tray_Desc) -> Error {
	if err := init_appkit(); err != .None {
		return err
	}
	NS.scoped_autoreleasepool()
	if !ensure_tray_appkit_class() {
		return .Create_Failed
	}

	target := cast(^NS.Object)ObjC.class_createInstance(g_tray_ak.target_cls, 0)
	if target == nil {
		return .Create_Failed
	}

	img := create_nsimage_from_rgba(desc.icon_rgba, desc.icon_width, desc.icon_height)
	if img == nil {
		target->release()
		return .Create_Failed
	}

	bar := AK.StatusBar.systemStatusBar()
	if bar == nil {
		img->release()
		target->release()
		return .Unsupported
	}
	status_item := bar->statusItemWithLength(AK.SquareStatusItemLength)
	if status_item == nil {
		img->release()
		target->release()
		return .Unsupported
	}
	status_item->retain()

	slot.backend = Backend_Tray{
		status_item = status_item,
		image       = img,
		target      = target,
		handle      = handle,
	}

	btn := status_item->button()
	if btn != nil {
		btn->setImage(img)
		if len(desc.tooltip) > 0 {
			tip := NS.to_ns_string(desc.tooltip)
			btn->setToolTip(tip)
			tip->release()
		}
	}

	if len(desc.items) > 0 {
		empty := NS.to_ns_string("")
		defer empty->release()
		menu := AK.Menu.alloc()->initWithTitle(empty)
		if menu == nil {
			backend_tray_close(slot)
			return .Create_Failed
		}

		for item, i in desc.items {
			if len(item.label) == 0 {
				sep := AK.MenuItem.separatorItem()
				menu->addItem(sep)
			} else {
				title := NS.to_ns_string(item.label)
				mi := AK.MenuItem.alloc()->initWithTitle(title, g_tray_ak.item_sel, empty)
				title->release()
				if mi != nil {
					mi->setTarget(cast(AK.id)target)
					mi->setTag(NS.Integer(i + 1))
					menu->addItem(mi)
					mi->release()
				}
			}
		}
		status_item->setMenu(menu)
		slot.backend.menu = menu
	} else if btn != nil {
		btn->setTarget(cast(AK.id)target)
		btn->setAction(g_tray_ak.click_sel)
	}

	return .None
}

@(private)
backend_tray_close :: proc(slot: ^Tray_Slot) {
	NS.scoped_autoreleasepool()
	b := &slot.backend
	if b.status_item != nil {
		b.status_item->setMenu(nil)
		bar := AK.StatusBar.systemStatusBar()
		if bar != nil {
			bar->removeStatusItem(b.status_item)
		}
		b.status_item->release()
	}
	if b.menu != nil {
		b.menu->release()
	}
	if b.image != nil {
		b.image->release()
	}
	if b.target != nil {
		b.target->release()
	}
	b^ = {}
}

@(private)
backend_tray_set_tooltip :: proc(slot: ^Tray_Slot, tooltip: string) {
	b := &slot.backend
	if b.status_item == nil {
		return
	}
	NS.scoped_autoreleasepool()
	btn := b.status_item->button()
	if btn == nil {
		return
	}
	if len(tooltip) == 0 {
		btn->setToolTip(nil)
		return
	}
	tip := NS.to_ns_string(tooltip)
	btn->setToolTip(tip)
	tip->release()
}
