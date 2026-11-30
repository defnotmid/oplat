package gpu

import "core:testing"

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
	if !testing.expect(t, wait(&d, first, 10_000_000_000)) do return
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
	testing.expect(t, wait(&d, point, 10_000_000_000))
	testing.expect(t, wait(&d, a.point, 10_000_000_000))
}
