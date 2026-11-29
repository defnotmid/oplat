package main

import "core:fmt"
import "core:math"
import "core:os"
import "core:time"
import win "../../window"

g_sin_lut: [256]u8

init_sin_lut :: proc() {
	for i := 0; i < 256; i += 1 {
		v := 0.5 + 0.5 * math.sin(f64(i) * 2.0 * math.PI / 256.0)
		g_sin_lut[i] = u8(v * 255.0)
	}
}

draw_plasma :: proc(w: win.Window, start: time.Tick) {
	frame, err := win.begin_frame(w)
	if err != .None {
		return
	}
	pw := int(frame.width)
	ph := int(frame.height)
	t := time.duration_seconds(time.tick_since(start))

	SCALE :: 65536.0 / (2.0 * math.PI)
	phase_t_r := u32(i32(t * 2.0 * SCALE))
	step_x_r := u32(6.0 * SCALE / f64(max(pw, 1)))
	phase_t_g := u32(i32(-t * 1.5 * SCALE))
	step_y_g := u32(6.0 * SCALE / f64(max(ph, 1)))
	phase_t_b := u32(i32((t + math.PI * 0.5) * SCALE))
	step_x_b := u32(4.0 * SCALE / f64(max(pw, 1)))
	step_y_b := u32(4.0 * SCALE / f64(max(ph, 1)))

	stride_u32 := int(frame.stride_bytes) / 4
	dst := ([^]u32)(raw_data(frame.pixels))
	for y := 0; y < ph; y += 1 {
		g := g_sin_lut[((phase_t_g + u32(y) * step_y_g) >> 8) & 255]
		g_base := (u32(g) << 8) | 0xFF000000
		pr := phase_t_r
		pb := phase_t_b + u32(y) * step_y_b
		row := dst[y * stride_u32:]
		for x := 0; x < pw; x += 1 {
			r := g_sin_lut[(pr >> 8) & 255]
			b := g_sin_lut[(pb >> 8) & 255]
			row[x] = g_base | u32(r) | (u32(b) << 16)
			pr += step_x_r
			pb += step_x_b
		}
	}
	_ = win.end_frame(w, frame)
}

live_repaint :: proc(w: win.Window, user_data: rawptr) {
	start := (^time.Tick)(user_data)
	draw_plasma(w, start^)
}

main :: proc() {
	init_sin_lut()
	flags: win.Flags = {.Resizable}
	chrome: win.Chrome
	for arg in os.args[1:] {
		if arg == "--borderless" {
			flags += {.Borderless}
			chrome = {
				titlebar_height = 32,
				resize_border   = 6,
			}
		}
	}

	start := time.tick_now()
	w, err := win.open({
		title         = "oplat cpu_pixels",
		app_id        = "oplat.cpu_pixels",
		width         = 800,
		height        = 600,
		min_width     = 320,
		min_height    = 240,
		flags         = flags,
		chrome        = chrome,
		on_paint      = live_repaint,
		on_paint_data = &start,
	})
	if err != .None {
		fmt.eprintfln("window.open failed: %v", err)
		return
	}
	defer win.shutdown()

	events: [64]win.Event
	running := true

	draw_plasma(w, start)

	for running {
		needs_draw := false
		for &ev in win.wait(events[:]) {
			#partial switch ev.kind {
			case .Close:
				running = false
			case .Frame:
				needs_draw = true
			case .Resize, .Scale_Change:
				fmt.printfln("resize: %dx%d (pixels %dx%d, scale %.2f, refresh %.1fHz)",
					ev.width, ev.height, ev.pixel_width, ev.pixel_height, ev.scale, win.refresh_hz(w))
				needs_draw = true
			case .Text:
				fmt.printfln("text: %q", win.event_text(&ev))
			case .Key_Down:
				fmt.printfln("key: %v repeat=%v mods=%v", ev.key, ev.repeat, ev.mods)
				if ev.key == .Escape {
					running = false
				} else if ev.key == .C && !ev.repeat {
					ok := win.clipboard_set("hello from oplat")
					fmt.printfln("clipboard_set -> %v", ok)
				} else if ev.key == .V && !ev.repeat {
					if clip, ok := win.clipboard_get(context.temp_allocator); ok {
						fmt.printfln("clipboard_get -> %q", clip)
					}
				} else if ev.key == .M && !ev.repeat {
					if win.is_maximized(w) {
						win.unmaximize(w)
					} else {
						win.maximize(w)
					}
				} else if ev.key == .F && !ev.repeat {
					win.set_fullscreen(w, !win.is_fullscreen(w))
				}
			}
		}

		if needs_draw && running {
			draw_plasma(w, start)
		}
		free_all(context.temp_allocator)
	}

	win.close(w)
}
