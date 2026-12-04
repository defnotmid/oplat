package gpu

import "base:intrinsics"
import "core:testing"
import "core:thread"
import "core:time"

// A recorder that waits for one submit's tail fence, and then, after
// another submit, for a newer one, keeps both from reuse until its own
// submit is done: each tail it waited for is busy up to its point.
@(test)
test_metal_tails_kept :: proc(t: ^testing.T) {
	d: Device
	if !testing.expect_value(t, device_init(&d, {debug = true}), Error.None) do return
	defer device_destroy(&d)
	s, err := slab_create(&d, .Gpu_Only, 4096)
	if !testing.expect_value(t, err, Error.None) do return
	defer slab_destroy(&d, s)
	a, b: Recorder
	if !testing.expect_value(t, recorder_init(&d, &a), Error.None) do return
	defer recorder_destroy(&a)
	if !testing.expect_value(t, recorder_init(&d, &b), Error.None) do return
	defer recorder_destroy(&b)
	copy_one :: proc(r: ^Recorder, d: ^Device, s: Slab) {
		copy_buffer_to_buffer(r, slab_gpu(d, s), slab_gpu(d, s) + 2048, 1024)
	}

	begin(&a)
	copy_one(&a, &d, s)
	first := submit(&a)
	begin(&b)
	barrier(&b, {.Copy}, {.Copy})
	copy_one(&b, &d, s)
	if !testing.expect(t, wait(&d, first, 10 * time.Second)) do return
	begin(&a)
	copy_one(&a, &d, s)
	submit(&a)
	barrier(&b, {.Copy}, {.Copy})
	copy_one(&b, &d, s)
	point := submit(&b)

	testing.expect_value(t, len(b.tails), 2)
	for f in b.tails {
		busy: u64
		for tf in d.tails do if tf.fence == f do busy = tf.busy
		testing.expectf(t, busy >= u64(point), "a tail the recorder waited for is busy to %d, before its point %d", busy, point)
	}
	testing.expect(t, wait(&d, point, 10 * time.Second))
	testing.expect(t, wait(&d, a.point, 10 * time.Second))
}

// A Compute -> Compute barrier with the compute encoder the only one since
// the last barrier is a memory barrier inside it: the encoder stays open and
// no fence is updated. A second dispatch after it overwrites the first's
// texels (tint without red), and the copy after a Compute -> Copy barrier
// has no red left.
@(test)
test_metal_compute_barrier_in_encoder :: proc(t: ^testing.T) {
	d: Device
	if !testing.expect_value(t, device_init(&d, {debug = true}), Error.None) do return
	defer device_destroy(&d)
	fill, cerr := compute_pipeline_create(&d, {shader = {msl = #load("testdata/storage_image.comp.metal", string), msl_entry = "oksl_main"}, group_size = StorageImageFill_GROUP_SIZE})
	if !testing.expect_value(t, cerr, Error.None) do return
	defer compute_pipeline_destroy(&d, fill)
	image, terr := texture_create(&d, {width = W, height = H, format = .RGBA8_Unorm, usage = {.Storage}})
	if !testing.expect_value(t, terr, Error.None) do return
	init_fresh(&d, image)
	defer texture_destroy(&d, image)
	readback, rerr := slab_create(&d, .Cpu_Read, W * H * 4)
	if !testing.expect_value(t, rerr, Error.None) do return
	defer slab_destroy(&d, readback)
	r: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)

	begin(&r)
	red := StorageImageFill{dst = image, size = {W, H}, tint = {1, 0.5, 0.25, 1}}
	dispatch(&r, fill, &red, W / 8 + 1, H / 8 + 1)
	open_encoder, used := r.compute, r.used
	barrier(&r, {.Compute}, {.Compute})
	testing.expect(t, r.compute == open_encoder && r.used == used, "a compute -> compute barrier ended the compute encoder")
	green := StorageImageFill{dst = image, size = {W, H}, tint = {0, 1, 0, 1}}
	dispatch(&r, fill, &green, W / 8 + 1, H / 8 + 1)
	barrier(&r, {.Compute}, {.Copy})
	copy_texture_to_buffer(&r, image, slab_gpu(&d, readback))
	barrier(&r, {.Copy}, {.Host})
	if !testing.expect(t, wait(&d, submit(&r), 10 * time.Second), "wait timed out") do return
	texels := ([^][4]u8)(raw_data(slab_cpu(&d, readback)))[:W * H]
	reds := 0
	for p in texels do if p.r != 0 do reds += 1
	testing.expectf(t, reds == 0, "%d of %d texels keep the first dispatch's red", reds, W * H)
}

// Where a memory barrier inside the encoder would order too little, a
// Compute -> Compute barrier ends the compute encoder: with a blit between
// two dispatches since the last barrier (the blit is outside the open
// encoder), and with another recorder's submit since, whose tail the next
// encoder waits for.
@(test)
test_metal_compute_barrier_ends_encoder :: proc(t: ^testing.T) {
	d: Device
	if !testing.expect_value(t, device_init(&d, {debug = true}), Error.None) do return
	defer device_destroy(&d)
	fill, cerr := compute_pipeline_create(&d, {shader = {msl = #load("testdata/storage_image.comp.metal", string), msl_entry = "oksl_main"}, group_size = StorageImageFill_GROUP_SIZE})
	if !testing.expect_value(t, cerr, Error.None) do return
	defer compute_pipeline_destroy(&d, fill)
	image, terr := texture_create(&d, {width = W, height = H, format = .RGBA8_Unorm, usage = {.Storage}})
	if !testing.expect_value(t, terr, Error.None) do return
	init_fresh(&d, image)
	defer texture_destroy(&d, image)
	s, serr := slab_create(&d, .Gpu_Only, 4096)
	if !testing.expect_value(t, serr, Error.None) do return
	defer slab_destroy(&d, s)
	r, other: Recorder
	if !testing.expect_value(t, recorder_init(&d, &r), Error.None) do return
	defer recorder_destroy(&r)
	if !testing.expect_value(t, recorder_init(&d, &other), Error.None) do return
	defer recorder_destroy(&other)
	push := StorageImageFill{dst = image, size = {W, H}, tint = {1, 1, 1, 1}}

	begin(&r)
	dispatch(&r, fill, &push, W / 8 + 1, H / 8 + 1)
	copy_buffer_to_buffer(&r, slab_gpu(&d, s), slab_gpu(&d, s) + 2048, 1024)
	dispatch(&r, fill, &push, W / 8 + 1, H / 8 + 1)
	barrier(&r, {.Compute}, {.Compute})
	testing.expect(t, r.compute == nil, "a compute -> compute barrier after a blit kept the compute encoder")
	dispatch(&r, fill, &push, W / 8 + 1, H / 8 + 1)
	begin(&other)
	copy_buffer_to_buffer(&other, slab_gpu(&d, s), slab_gpu(&d, s) + 2048, 1024)
	first := submit(&other)
	barrier(&r, {.Compute}, {.Compute})
	testing.expect(t, r.compute == nil, "a compute -> compute barrier after another submit kept the compute encoder")
	dispatch(&r, fill, &push, W / 8 + 1, H / 8 + 1)
	testing.expect(t, wait(&d, submit(&r), 10 * time.Second), "wait timed out")
	testing.expect(t, wait(&d, first, 10 * time.Second), "wait timed out")
}

// A command buffer that fails never signals its point: the device is lost
// from then on, a wait blocked on any point returns false, and nothing
// submitted is done.
@(test)
test_metal_failed_submit_loses_device :: proc(t: ^testing.T) {
	d: Device
	if !testing.expect_value(t, device_init(&d, {debug = true}), Error.None) do return
	defer device_destroy(&d)
	testing.expect(t, !lost(&d))

	Waiter :: struct {
		d:        ^Device,
		returned: bool, // atomic
		result:   bool,
	}
	w := Waiter{d = &d}
	th := thread.create_and_start_with_poly_data(&w, proc(w: ^Waiter) {
		// A point nothing has submitted: only a lost device ends this wait.
		w.result = wait(w.d, Timeline(w.d.timeline + 100))
		intrinsics.atomic_store(&w.returned, true)
	})
	time.sleep(20 * time.Millisecond)
	testing.expect(t, !intrinsics.atomic_load(&w.returned))

	completed_fail(d.completed)
	for _ in 0 ..< 5_000 {
		if intrinsics.atomic_load(&w.returned) do break
		time.sleep(time.Millisecond)
	}
	testing.expect(t, intrinsics.atomic_load(&w.returned), "a wait stayed blocked on a lost device")
	thread.join(th)
	thread.destroy(th)
	testing.expect(t, !w.result)
	testing.expect(t, lost(&d))
	testing.expect(t, !done(&d, Timeline(1)))
	testing.expect(t, !wait(&d, Timeline(1), time.Duration(0)))
	testing.expect(t, done(&d, 0))
}
