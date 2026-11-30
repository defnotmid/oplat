package audio

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(test)
test_pipewire_volume_ramp :: proc(t: ^testing.T) {
	src: [240 * 2]f32
	for i := 0; i < len(src); i += 1 {
		src[i] = 1.0
	}
	dst: [240 * 2]f32
	step := f32(1.0) / f32(48000 * VOLUME_RAMP_MS / 1000)

	g := copy_scaled_frames(&dst[0], &src[0], 240, 2, 1.0, 0.0, step)
	testing.expect(t, abs(g) < 1e-5, "5 ms at 48 kHz should finish muting by 240 frames")
	testing.expect(t, abs(dst[0] - (1.0 - step)) < 1e-5, "first frame should step down linearly")
	testing.expect(t, abs(dst[len(dst) - 1]) < 1e-5, "last frame should reach 0.0")
	for f := 1; f < 240; f += 1 {
		diff := abs(dst[f * 2] - dst[(f - 1) * 2])
		testing.expect(t, diff <= step + 1e-6, "per-frame volume step must stay bounded")
	}

	g = copy_scaled_frames(&dst[0], &src[0], 240, 2, 0.0, 0.5, step)
	testing.expect(t, abs(g - 0.5) < 1e-5, "ramp up to 0.5 must reach target")
	testing.expect(t, abs(dst[len(dst) - 1] - 0.5) < 1e-5, "last frame must hold at target gain")

	// Exercise backend_set_volume + pipewire_fill_buffer across 1 -> 0 -> 1 with ring wraparound.
	CAP :: 512
	CH :: 2
	RATE :: u32(48000)
	state := PipeWire_State{
		ring        = make([]f32, CAP * CH, context.temp_allocator),
		cap_frames  = CAP,
		channels    = CH,
		sample_rate = RATE,
		gain_target = 1.0,
		gain_cur    = 1.0,
		read_pos    = 300,
		ring_frames = 400,
	}
	for i := 0; i < len(state.ring); i += 1 {
		state.ring[i] = 1.0
	}
	b := Backend_Stream{state = &state}
	out: [800 * CH]f32

	testing.expect(t, backend_set_volume(&b, 0.0), "set_volume(0.0) must succeed")
	testing.expect_value(t, pipewire_fill_buffer(&state, &out[0], 400), 400)
	testing.expect(t, abs(state.gain_cur) < 1e-5, "PipeWire ramp 1 -> 0 must finish within 400 frames")

	state.ring_frames = 400
	testing.expect(t, backend_set_volume(&b, 1.0), "set_volume(1.0) must succeed")
	testing.expect_value(t, pipewire_fill_buffer(&state, &out[400 * CH], 400), 400)
	testing.expect(t, abs(state.gain_cur - 1.0) < 1e-5, "PipeWire ramp 0 -> 1 must finish within 400 frames")
	testing.expect(t, abs(out[0] - (1.0 - volume_ramp_step(RATE))) < 1e-5, "first frame must step down linearly")
	testing.expect(t, abs(out[399 * CH]) < 1e-5, "midpoint before ramp-up must be 0.0")
	testing.expect(t, abs(out[len(out) - 1] - 1.0) < 1e-5, "last frame must be 1.0")
	verify_dc_ramp_bounds(t, out[:], CH, RATE, "pipewire")
}

@(private)
fill_ring_to_full :: proc(t: ^testing.T, s: Stream, chunk_frames: int) {
	buf := make([]f32, chunk_frames * 2, context.temp_allocator)
	for i := 0; i < 64; i += 1 {
		n, err := push(s, buf)
		testing.expect_value(t, err, Error.None)
		if n == 0 {
			return
		}
	}
	testing.expect(t, false, "ring did not fill within 64 pushes")
}

@(private)
check_queued_ge_ring :: proc(t: ^testing.T, s: Stream, label: string) {
	slot := resolve_slot(s)
	testing.expect(t, slot != nil, label)
	if slot == nil || slot.backend.state == nil {
		return
	}
	st := slot.backend.state
	sync.mutex_lock(&st.mu)
	ring_q := st.ring_frames
	sync.mutex_unlock(&st.mu)
	q := queued_frames(s)
	testing.expectf(t, q >= ring_q, "%s: queued_frames (%d) < ring_frames (%d)", label, q, ring_q)
}

@(test)
test_pipewire_queued_frames_invariant :: proc(t: ^testing.T) {
	s, err := open({sample_rate = 48000, channels = 2, buffer_ms = 50})
	if err == .Library_Missing || err == .Open_Failed {
		log.infof("skipping PipeWire queued_frames test: %v", err)
		return
	}
	testing.expect_value(t, err, Error.None)
	defer {
		close(s)
		shutdown()
	}

	slot := resolve_slot(s)
	testing.expect(t, slot != nil && slot.backend.state != nil, "stream state must exist")
	if slot == nil || slot.backend.state == nil {
		return
	}
	st := slot.backend.state
	cap_frames := st.cap_frames
	testing.expect_value(t, cap_frames, 2400)

	// 1. Before STREAMING (immediately on open): fill the ring and check queued_frames >= cap_frames.
	fill_ring_to_full(t, s, 512)
	check_queued_ge_ring(t, s, "before_streaming")
	testing.expectf(t, queued_frames(s) >= cap_frames, "before_streaming: queued_frames=%d want >= %d", queued_frames(s), cap_frames)

	// Drain initial fill, then wait until STREAMING and let silent quanta pass before refilling.
	clear(s)
	testing.expect_value(t, queued_frames(s), 0)
	for i := 0; i < 100; i += 1 {
		sync.mutex_lock(&st.mu)
		streaming := st.pw_state == PW_STREAM_STATE_STREAMING
		sync.mutex_unlock(&st.mu)
		if streaming {
			break
		}
		time.sleep(2 * time.Millisecond)
	}
	time.sleep(25 * time.Millisecond)
	check_queued_ge_ring(t, s, "streaming_idle")

	// 2. While streaming across multiple refills: queued_frames >= cap_frames when full.
	for round := 0; round < 3; round += 1 {
		fill_ring_to_full(t, s, 512)
		check_queued_ge_ring(t, s, "streaming_full")
		testing.expectf(t, queued_frames(s) >= cap_frames, "streaming round %d: queued_frames=%d want >= %d", round, queued_frames(s), cap_frames)
		time.sleep(15 * time.Millisecond)
		check_queued_ge_ring(t, s, "streaming_draining")
	}

	// 3. While paused: fill ring and check queued_frames >= cap_frames.
	testing.expect(t, set_paused(s, true), "set_paused(true) must succeed")
	time.sleep(15 * time.Millisecond)
	fill_ring_to_full(t, s, 512)
	check_queued_ge_ring(t, s, "paused_full")
	testing.expectf(t, queued_frames(s) >= cap_frames, "paused_full: queued_frames=%d want >= %d", queued_frames(s), cap_frames)

	// 4. After clear: queued_frames resets to 0.
	clear(s)
	testing.expect_value(t, queued_frames(s), 0)

	// 5. After pushing one quantum and draining: queued_frames reaches 0.
	testing.expect(t, set_paused(s, false), "set_paused(false) must succeed")
	burst: [512 * 2]f32
	n, perr := push(s, burst[:])
	testing.expect_value(t, perr, Error.None)
	testing.expect_value(t, n, 512)
	testing.expectf(t, queued_frames(s) >= 512, "after burst queued_frames=%d want >= 512", queued_frames(s))
	drain(s)
	testing.expect_value(t, queued_frames(s), 0)
}

@(private)
check_no_audio_pipewire :: proc(t: ^testing.T) {
	if !os.exists("/usr/bin/pipewire") {
		log.info("skipping private no-audio PipeWire check: /usr/bin/pipewire not found")
		return
	}

	tmp_dir, mk_err := os.make_directory_temp("", "oplat-pw-noaudio-", context.temp_allocator)
	if mk_err != nil {
		log.infof("skipping private no-audio PipeWire check: temp dir failed: %v", mk_err)
		return
	}
	defer _ = os.remove_all(tmp_dir)

	conf_path := fmt.tprintf("%s/noaudio.conf", tmp_dir)
	conf := `context.properties = {
    core.daemon = true
    core.name = pipewire-test-noaudio
}
context.spa-libs = {
    audio.convert.* = audioconvert/libspa-audioconvert
    support.* = support/libspa-support
}
context.modules = [
    { name = libpipewire-module-protocol-native }
    { name = libpipewire-module-metadata }
    { name = libpipewire-module-spa-node-factory }
    { name = libpipewire-module-client-node }
    { name = libpipewire-module-adapter }
    { name = libpipewire-module-link-factory }
]
`
	if w_err := os.write_entire_file(conf_path, transmute([]u8)conf); w_err != nil {
		log.infof("skipping private no-audio PipeWire check: write config failed: %v", w_err)
		return
	}

	env_dir := fmt.tprintf("PIPEWIRE_RUNTIME_DIR=%s", tmp_dir)
	proc_handle, p_err := os.process_start({
		command = {"/usr/bin/pipewire", "-c", conf_path},
		env     = {env_dir},
	})
	if p_err != nil {
		log.infof("skipping private no-audio PipeWire check: spawn failed: %v", p_err)
		return
	}
	defer {
		_ = os.process_kill(proc_handle)
		_, _ = os.process_wait(proc_handle, time.Second)
	}

	sock_path := fmt.tprintf("%s/pipewire-test-noaudio", tmp_dir)
	ready := false
	for i := 0; i < 100; i += 1 {
		if os.exists(sock_path) {
			ready = true
			break
		}
		time.sleep(10 * time.Millisecond)
	}
	if !ready {
		log.info("skipping private no-audio PipeWire check: daemon socket did not appear")
		return
	}

	had_dir, saved_dir := save_posix_env("PIPEWIRE_RUNTIME_DIR")
	had_rem, saved_rem := save_posix_env("PIPEWIRE_REMOTE")
	defer {
		shutdown()
		restore_posix_env("PIPEWIRE_RUNTIME_DIR", had_dir, saved_dir)
		restore_posix_env("PIPEWIRE_REMOTE", had_rem, saved_rem)
	}

	tmp_c := strings.clone_to_cstring(tmp_dir, context.temp_allocator)
	_ = posix.setenv("PIPEWIRE_RUNTIME_DIR", tmp_c, true)
	_ = posix.setenv("PIPEWIRE_REMOTE", "pipewire-test-noaudio", true)

	s, err := open({sample_rate = 48000, channels = 2, buffer_ms = 50})
	if err == .Library_Missing {
		log.info("skipping private no-audio PipeWire check: libpipewire missing")
		return
	}
	testing.expect_value(t, s, Stream(0))
	testing.expect_value(t, err, Error.Open_Failed)
}

@(private)
save_posix_env :: proc(name: cstring) -> (bool, string) {
	val := posix.getenv(name)
	if val == nil {
		return false, ""
	}
	return true, strings.clone(string(val), context.temp_allocator)
}

@(private)
restore_posix_env :: proc(name: cstring, had: bool, val: string) {
	if !had {
		_ = posix.unsetenv(name)
		return
	}
	cval := strings.clone_to_cstring(val, context.temp_allocator)
	_ = posix.setenv(name, cval, true)
}

@(test)
test_pipewire_app_name :: proc(t: ^testing.T) {
	testing.expect_value(t, basename_from_path("/usr/bin/my_app"), "my_app")
	testing.expect_value(t, basename_from_path("/opt/My App/my app"), "my app")
	testing.expect_value(t, basename_from_path("/usr/bin/my_app///"), "my_app")
	testing.expect_value(t, basename_from_path("/"), "oplat")
	testing.expect_value(t, basename_from_path(""), "oplat")

	buf: [256]u8
	got := string(pipewire_app_name(buf[:]))
	testing.expect(t, len(got) > 0, "pipewire_app_name must return non-empty name")
}
