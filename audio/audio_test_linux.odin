package audio

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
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
