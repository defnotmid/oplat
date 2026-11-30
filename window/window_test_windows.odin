package window

import "core:log"
import "core:testing"
import win "core:sys/windows"

HKL :: distinct win.HANDLE
KLF_NOTELLSHELL :: win.UINT(0x00000080)

foreign import user32 "system:User32.lib"

@(default_calling_convention = "system")
foreign user32 {
	GetKeyboardLayout :: proc(idThread: win.DWORD) -> HKL ---
	GetKeyboardLayoutList :: proc(nBuff: win.c_int, lpList: [^]HKL) -> win.c_int ---
	LoadKeyboardLayoutW :: proc(pwszKLID: win.LPCWSTR, Flags: win.UINT) -> HKL ---
	ActivateKeyboardLayout :: proc(hkl: HKL, Flags: win.UINT) -> HKL ---
	UnloadKeyboardLayout :: proc(hkl: HKL) -> win.BOOL ---
}

@(private)
has_hkl :: proc(list: []HKL, target: HKL) -> bool {
	for h in list {
		if h == target {
			return true
		}
	}
	return false
}

@(test)
test_win32_layout_key_maps :: proc(t: ^testing.T) {
	orig := GetKeyboardLayout(0)
	// LoadKeyboardLayoutW returns the existing session HKL without refcounting,
	// so snapshot installed HKLs first and unload only layouts this test added.
	n_existing := GetKeyboardLayoutList(0, nil)
	existing_buf: []HKL
	if n_existing > 0 {
		existing_buf = make([]HKL, int(n_existing))
	}
	defer delete(existing_buf)
	existing: []HKL
	if n_existing > 0 {
		n_got := GetKeyboardLayoutList(n_existing, raw_data(existing_buf))
		existing = existing_buf[:clamp(int(n_got), 0, len(existing_buf))]
	}

	hkl_fr := LoadKeyboardLayoutW(win.L("0000040C"), KLF_NOTELLSHELL)
	if hkl_fr == nil {
		hkl_us := LoadKeyboardLayoutW(win.L("00000409"), KLF_NOTELLSHELL)
		if hkl_us == nil {
			log.info("skipping win32 layout_key test: LoadKeyboardLayoutW unavailable in non-interactive session")
			return
		}
		if !has_hkl(existing, hkl_us) {
			_ = UnloadKeyboardLayout(hkl_us)
		}
	}
	testing.expect(t, hkl_fr != nil, "LoadKeyboardLayoutW fr (0000040C) must succeed")
	hkl_ru := LoadKeyboardLayoutW(win.L("00000419"), KLF_NOTELLSHELL)
	testing.expect(t, hkl_ru != nil, "LoadKeyboardLayoutW ru (00000419) must succeed")

	defer if hkl_fr != nil && !has_hkl(existing, hkl_fr) {
		_ = UnloadKeyboardLayout(hkl_fr)
	}
	defer if hkl_ru != nil && !has_hkl(existing, hkl_ru) && hkl_ru != hkl_fr {
		_ = UnloadKeyboardLayout(hkl_ru)
	}
	defer if orig != nil {
		_ = ActivateKeyboardLayout(orig, 0)
	}

	map_sc :: proc(sc: win.UINT, physical: Key) -> Key {
		vk := win.MapVirtualKeyW(sc, win.MAPVK_VSC_TO_VK)
		return win32_layout_key(win.WPARAM(vk), physical)
	}

	if hkl_fr != nil {
		_ = ActivateKeyboardLayout(hkl_fr, 0)
		testing.expect_value(t, map_sc(0x10, .Q), Key.A)
		testing.expect_value(t, map_sc(0x1E, .A), Key.Q)
		testing.expect_value(t, map_sc(0x11, .W), Key.Z)
		testing.expect_value(t, map_sc(0x2C, .Z), Key.W)
		testing.expect_value(t, map_sc(0x27, .Semicolon), Key.M)
		testing.expect_value(t, map_sc(0x07, .Num_6), Key.Minus)
		testing.expect_value(t, map_sc(0x02, .Num_1), Key.Num_1)
		testing.expect_value(t, win32_layout_key(win.VK_NUMPAD5, .Numpad_5), Key.Numpad_5)
	}

	if hkl_ru != nil {
		_ = ActivateKeyboardLayout(hkl_ru, 0)
		testing.expect_value(t, map_sc(0x10, .Q), Key.Q)
		testing.expect_value(t, map_sc(0x11, .W), Key.W)
		testing.expect_value(t, map_sc(0x1E, .A), Key.A)
		testing.expect_value(t, map_sc(0x2C, .Z), Key.Z)
		testing.expect_value(t, map_sc(0x02, .Num_1), Key.Num_1)
		testing.expect_value(t, map_sc(0x0C, .Minus), Key.Minus)
	}
}
