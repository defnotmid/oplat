package main

// Repeatable main-thread smoke test for window/ (especially AppKit on macOS,
// where NSWindow/CADisplayLink must run on thread 0 rather than odin test's
// worker threads). Exits 0 on success or 1 on failure.

import "core:fmt"
import "core:os"
import "core:thread"
import "core:time"
import win "../../window"

fail :: proc(msg: string, args: ..any) {
	fmt.eprintfln(msg, ..args)
	win.shutdown()
	os.exit(1)
}

fill_frame_pattern :: proc(f: win.Frame, seed: u8) {
	dst := ([^]u32)(raw_data(f.pixels))
	stride_u32 := int(f.stride_bytes) / 4
	for y := 0; y < int(f.height); y += 1 {
		row := dst[y * stride_u32:]
		for x := 0; x < int(f.width); x += 1 {
			r := u32(u8(x) ~ seed)
			g := u32(u8(y) + seed)
			b := u32(seed)
			row[x] = 0xFF000000 | (b << 16) | (g << 8) | r
		}
	}
}

// A wait that ended with no events: how long it took, and whether it ended
// before its limit. An event the OS sends meanwhile is taken and the wait
// goes on within the same limit.
quiet_wait :: proc(limit: time.Duration) -> (took: time.Duration, early: bool) {
	evs: [64]win.Event
	start := time.tick_now()
	for {
		left := limit - time.tick_since(start)
		if left <= 0 do return time.tick_since(start), false
		if len(win.wait(evs[:], left)) == 0 {
			took = time.tick_since(start)
			return took, took < limit - time.Millisecond
		}
	}
}

// wake() from another thread ends a wait; a wake before the wait ends it at
// once; any number of wakes end one wait, and the wait after sleeps its limit.
wake_check :: proc() {
	LIMIT :: 3 * time.Second
	SHORT :: 150 * time.Millisecond
	// Whatever the new window still has to say.
	for settle := time.tick_now(); time.tick_since(settle) < 300 * time.Millisecond; {
		_, _ = quiet_wait(50 * time.Millisecond)
	}

	waker := thread.create_and_start(proc() {
		time.sleep(60 * time.Millisecond)
		win.wake()
	})
	took, early := quiet_wait(LIMIT)
	thread.join(waker)
	thread.destroy(waker)
	if !early || took < 50 * time.Millisecond || took > time.Second {
		fail("wake() from another thread did not end the wait when sent: %v", took)
	}

	win.wake()
	if took, early = quiet_wait(LIMIT); !early || took > 500 * time.Millisecond {
		fail("wake() before a wait did not end it at once: %v", took)
	}

	wakers: [4]^thread.Thread
	for &x in wakers do x = thread.create_and_start(proc() {
		for _ in 0 ..< 1000 do win.wake()
	})
	for x in wakers {
		thread.join(x)
		thread.destroy(x)
	}
	if took, early = quiet_wait(LIMIT); !early || took > 500 * time.Millisecond {
		fail("4000 wake() calls did not end the wait: %v", took)
	}
	if took, early = quiet_wait(SHORT); early {
		fail("4000 wake() calls ended more than one wait: the next took %v of %v", took, SHORT)
	}
}

main :: proc() {
	t0 := win.system_theme()
	fmt.printfln("theme: scheme=%v accent=%v", t0.scheme, t0.accent)

	w, err := win.open({
		title  = "oplat window smoke",
		width  = 320,
		height = 240,
		flags  = {.Hidden, .Resizable},
	})
	if err == .Connect_Failed || err == .Create_Failed {
		fmt.printfln("window_smoke: skipped (no display server: %v)", err)
		return
	}
	if err != .None {
		fail("window.open failed: %v", err)
	}

	nh := win.native_handle(w)
	if nh.display == nil || nh.surface == nil {
		fail("native_handle returned nil pointers: %v", nh)
	}
	sc := win.scale(w)
	hz := win.refresh_hz(w)
	if sc < 1.0 || hz <= 0 {
		fail("invalid metrics: scale=%v refresh_hz=%v", sc, hz)
	}
	t1 := win.system_theme()
	if t1.scheme != t0.scheme {
		fmt.printfln("theme updated after open: scheme=%v accent=%v", t1.scheme, t1.accent)
	}

	last_stride := i32(0)
	frame_start := time.tick_now()
	FRAMES :: 3
	for i := 0; i < FRAMES; i += 1 {
		f, ferr := win.begin_frame(w)
		if ferr != .None {
			fail("begin_frame(%d) failed: %v", i, ferr)
		}
		if f.width <= 0 || f.height <= 0 || f.stride_bytes < f.width * 4 {
			fail("invalid frame dimensions: %dx%d stride=%d", f.width, f.height, f.stride_bytes)
		}
		last_stride = f.stride_bytes
		fill_frame_pattern(f, u8(i * 40))
		if eerr := win.end_frame(w, f); eerr != .None {
			fail("end_frame(%d) failed: %v", i, eerr)
		}
	}
	elapsed_us := f64(time.duration_microseconds(time.tick_since(frame_start)))

	evs: [16]win.Event
	_ = win.poll(evs[:])
	wake_check()
	win.close(w)

	bw, berr := win.open({
		title  = "oplat borderless smoke",
		width  = 320,
		height = 240,
		flags  = {.Hidden, .Borderless, .Resizable},
	})
	if berr != .None {
		fail("borderless window.open failed: %v", berr)
	}
	bf, bferr := win.begin_frame(bw)
	if bferr != .None {
		fail("borderless begin_frame failed: %v", bferr)
	}
	fill_frame_pattern(bf, 99)
	if beerr := win.end_frame(bw, bf); beerr != .None {
		fail("borderless end_frame failed: %v", beerr)
	}
	win.close(bw)

	ok_set := win.clipboard_set("oplat-window-smoke")
	clip, ok_get := win.clipboard_get(context.temp_allocator)
	fmt.printfln("clipboard: set=%v get=%v val=%q", ok_set, ok_get, clip)

	win.shutdown()

	// Verify shutdown() -> open() re-initialization succeeds in the same process.
	w2, err2 := win.open({width = 160, height = 120, flags = {.Hidden}})
	if err2 != .None {
		fail("re-open after shutdown failed: %v", err2)
	}
	win.close(w2)
	win.shutdown()

	fmt.printfln("window_smoke: OK (%d frames avg %.1fus/frame, scale=%.2f, hz=%.1f, stride=%d)",
		FRAMES, elapsed_us / f64(FRAMES), sc, hz, last_stride)
}
