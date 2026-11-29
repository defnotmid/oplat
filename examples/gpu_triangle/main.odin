// window/ and gpu/ together: a window's native handles make a gpu/ surface,
// and each frame window/ asks for draws two push-block triangles into the
// surface's next image. Neither package imports the other; this example
// copies the handles across.
//
//     odin run examples/gpu_triangle [-- seconds] [--mailbox | --immediate]
//
// With a number of seconds it closes itself and prints frames drawn and
// skipped (no image ready). OPLAT_VULKAN_LIBRARY names a Vulkan library to use
// in place of the loader, such as SwiftShader on a machine with no GPU.
package main

import "core:fmt"
import "core:math"
import "core:os"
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
	for arg in os.args[1:] {
		switch arg {
		case "--mailbox":
			present = .Mailbox
		case "--immediate":
			present = .Immediate
		case:
			if v, ok := strconv.parse_f64(arg); ok do seconds = v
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
	surface, serr := gpu.surface_create(&d, {display = handles.display, surface = handles.surface, present = present})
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
	frames, skipped, slot := 0, 0, 0
	running := true
	win.request_frame(w)
	for running {
		draw := false
		for &ev in win.wait(events[:], 100) {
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
		win.request_frame(w)
	}

	for p in points do gpu.wait(&d, p)
	for &r in recorders do gpu.recorder_destroy(&r)
	gpu.surface_destroy(&d, surface)
	elapsed := time.duration_seconds(time.tick_since(start))
	fmt.printfln("%s: %d frames, %d skipped, in %.1f s (%.1f fps)", d.name, frames, skipped, elapsed, f64(frames) / elapsed)
}
