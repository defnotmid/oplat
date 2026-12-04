// window/ and gpu/ together: a window's native handles make a gpu/ surface,
// and each frame window/ asks for draws two push-block triangles into the
// surface's next image. Neither package imports the other; this example
// copies the handles across.
//
//     odin run examples/gpu_triangle [-- seconds] [--mailbox | --immediate]
//         [--latency N [--work MS]]
//
// With a number of seconds it closes itself and prints frames drawn and
// skipped (no image ready). OPLAT_VULKAN_LIBRARY names a Vulkan library to use
// in place of the loader, such as SwiftShader on a machine with no GPU.
//
// --latency N paces frames with gpu.surface_wait instead of window/'s frame
// events: each frame reads its input when the wait returns for the frame
// N + 1 before it to be shown (N frames are left waiting), spends MS
// milliseconds of CPU (--work), and draws. It prints the frame interval and
// the latency from a frame's input to its being shown: when the wait N + 1
// frames later returns, about N + 1 refreshes (on Wayland, Mesa's present
// wait ends at wp_presentation's presented event).
package main

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:time"
import "../../gpu"
import win "../../window"

TRI_VERT :: gpu.Shader {
	spirv       = #load("../../gpu/testdata/tri.vert.spv"),
	spirv_entry = "main",
	msl         = #load("../../gpu/testdata/tri.vert.metal", string),
	msl_entry   = "oksl_main",
}

TRI_FRAG :: gpu.Shader {
	spirv       = #load("../../gpu/testdata/tri.frag.spv"),
	spirv_entry = "main",
	msl         = #load("../../gpu/testdata/tri.frag.metal", string),
	msl_entry   = "oksl_main",
}

// tri.vert's and tri.frag's push block.
Tri :: struct {
	color:  [4]f32,
	offset: [2]f32,
	size:   f32,
}

FRAMES_IN_FLIGHT :: 2

main :: proc() {
	seconds := 0.0
	present := gpu.Present_Mode.Fifo
	latency, work_ms := 0, 0.0
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--mailbox":
			present = .Mailbox
		case "--immediate":
			present = .Immediate
		case "--latency":
			if i + 1 < len(args) do latency, _ = strconv.parse_int(args[i + 1])
			i += 1
		case "--work":
			if i + 1 < len(args) do work_ms, _ = strconv.parse_f64(args[i + 1])
			i += 1
		case:
			if v, ok := strconv.parse_f64(args[i]); ok do seconds = v
		}
	}

	w, werr := win.open({title = "oplat gpu triangle", app_id = "oplat.gpu_triangle", width = 640, height = 480, flags = {.Resizable}})
	if werr != .None {
		fmt.eprintln("window.open:", werr)
		os.exit(1)
	}
	defer win.shutdown()

	d: gpu.Device
	if err := gpu.device_init(&d, {vulkan_library = os.get_env("OPLAT_VULKAN_LIBRARY", context.temp_allocator)}); err != .None {
		fmt.eprintln("gpu.device_init:", err, d.missing)
		os.exit(1)
	}
	defer gpu.device_destroy(&d)

	handles := win.native_handle(w)
	surface, serr := gpu.surface_create(&d, {display = handles.display, surface = handles.surface, present = present, latency = u32(max(latency, 1))})
	if serr != .None {
		fmt.eprintln("gpu.surface_create:", serr)
		os.exit(1)
	}
	pipeline, perr := gpu.pipeline_create(&d, {vertex = TRI_VERT, fragment = TRI_FRAG, colors = {{format = gpu.surface_format(&d, surface)}, {}, {}, {}}})
	if perr != .None {
		fmt.eprintln("gpu.pipeline_create:", perr)
		os.exit(1)
	}

	recorders: [FRAMES_IN_FLIGHT]gpu.Recorder
	points: [FRAMES_IN_FLIGHT]gpu.Timeline
	for &r in recorders do _ = gpu.recorder_init(&d, &r)

	events: [64]win.Event
	start := time.tick_now()
	frames, skipped, slot, timeouts := 0, 0, 0, 0
	// When each paced frame read its input, in seconds from the start.
	reads := make([dynamic]f64, 0, 4096)
	defer delete(reads)
	running := true
	if latency == 0 do win.request_frame(w)
	for running {
		draw := latency > 0
		if latency > 0 {
			// Two refreshes, then give up: a hidden window shows nothing.
			refresh := max(win.refresh_hz(w), 30)
			if !gpu.surface_wait(&d, surface, time.Duration(2e9 / f64(refresh))) do timeouts += 1
			append(&reads, time.duration_seconds(time.tick_since(start)))
			for work := time.tick_now(); time.duration_seconds(time.tick_since(work)) * 1000 < work_ms; {}
		}
		for &ev in (win.poll(events[:]) if latency > 0 else win.wait(events[:], 100 * time.Millisecond)) {
			#partial switch ev.kind {
			case .Close:
				running = false
			case .Key_Down:
				if ev.key == .Escape do running = false
			case .Frame, .Resize:
				draw = true
			}
		}
		t := time.duration_seconds(time.tick_since(start))
		if seconds > 0 && t >= seconds do running = false
		if !draw || !running do continue

		// This frame's recorder is free once its last submit is done.
		gpu.wait(&d, points[slot])
		r := &recorders[slot]
		gpu.begin(r)
		pw, ph := win.pixel_size(w)
		if image, ok := gpu.acquire(r, surface, u32(max(pw, 1)), u32(max(ph, 1))); ok {
			pass := gpu.Pass{}
			pass.colors[0] = {texture = image, load = .Clear, clear = {0.05, 0.05, 0.08, 1}}
			gpu.pass_begin(r, pass)
			a := f32(t)
			tris := [2]Tri {
				{color = {1, 0.3, 0.2, 1}, offset = {-0.9 + 0.1 * math.sin(a), 0.1}, size = 0.8},
				{color = {0.2, 0.9, 0.4, 1}, offset = {0.1, -0.9 + 0.1 * math.cos(a)}, size = 0.8},
			}
			for &tri in tris do gpu.draw(r, pipeline, &tri, 3)
			gpu.pass_end(r)
			frames += 1
		} else {
			skipped += 1
		}
		points[slot] = gpu.submit(r)
		slot = (slot + 1) % FRAMES_IN_FLIGHT
		if latency == 0 do win.request_frame(w)
	}

	for p in points do gpu.wait(&d, p)
	for &r in recorders do gpu.recorder_destroy(&r)
	gpu.surface_destroy(&d, surface)
	elapsed := time.duration_seconds(time.tick_since(start))
	fmt.printfln("%s: %d frames, %d skipped, in %.1f s (%.1f fps)", d.name, frames, skipped, elapsed, f64(frames) / elapsed)
	if latency > 0 do report(reads[:], latency, work_ms, timeouts, d.present_wait)
}

// The frame interval, and the latency from a frame's input to its being
// shown, in milliseconds: median, 95th percentile and worst, past the first
// second. Frame i is shown when the wait before frame i + latency + 1
// returns, since each wait leaves `latency` frames still to be shown.
report :: proc(reads: []f64, latency: int, work_ms: f64, timeouts: int, present_wait: bool) {
	first := 0
	for first < len(reads) && reads[first] < 1 do first += 1
	if len(reads) - first < latency + 2 do return
	intervals := make([]f64, len(reads) - first - 1, context.temp_allocator)
	for &v, i in intervals do v = (reads[first + i + 1] - reads[first + i]) * 1000
	lags := make([]f64, len(reads) - first - latency - 1, context.temp_allocator)
	for &v, i in lags do v = (reads[first + i + latency + 1] - reads[first + i]) * 1000
	stats :: proc(v: []f64) -> (p50, p95, worst: f64) {
		slice.sort(v)
		return v[len(v) / 2], v[len(v) * 95 / 100], v[len(v) - 1]
	}
	i50, i95, imax := stats(intervals)
	l50, l95, lmax := stats(lags)
	fmt.printfln("latency %d, work %.1f ms, present wait %v: interval %.1f/%.1f/%.1f ms, input to shown %.1f/%.1f/%.1f ms (median/p95/worst), %d timeouts",
		latency, work_ms, present_wait, i50, i95, imax, l50, l95, lmax, timeouts)
}
