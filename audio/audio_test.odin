package audio

import "core:log"
import "core:math"
import "core:testing"

@(test)
test_handle_packing_and_validation :: proc(t: ^testing.T) {
	testing.expect(t, resolve_slot(0) == nil, "zero handle must be invalid")

	h := pack_handle(1, 3)
	idx, gen := unpack_handle(h)
	testing.expect_value(t, idx, u16(1))
	testing.expect_value(t, gen, u16(3))

	saved := g_slots[1]
	defer g_slots[1] = saved

	g_slots[1] = Stream_Slot{
		active      = true,
		gen         = 3,
		sample_rate = 48000,
		channels    = 2,
	}
	testing.expect(t, resolve_slot(h) == &g_slots[1], "matching generation should resolve")
	testing.expect(t, resolve_slot(pack_handle(1, 4)) == nil, "mismatched generation must fail")
	testing.expect(t, sample_rate(h) == 48000, "sample_rate should match slot")
	testing.expect(t, channels(h) == 2, "channels should match slot")

	g_slots[1].active = false
	testing.expect(t, resolve_slot(h) == nil, "inactive slot must not resolve")
}

@(test)
test_invalid_params_and_handles :: proc(t: ^testing.T) {
	s1, err1 := open({sample_rate = 48000, channels = 9})
	testing.expect_value(t, s1, Stream(0))
	testing.expect_value(t, err1, Error.Invalid_Param)

	s2, err2 := open({sample_rate = 100, channels = 2})
	testing.expect_value(t, s2, Stream(0))
	testing.expect_value(t, err2, Error.Invalid_Param)

	buf: [64]f32
	n, perr := push(0, buf[:])
	testing.expect_value(t, n, 0)
	testing.expect_value(t, perr, Error.Invalid_Stream)
	testing.expect(t, !wait(0, 0), "wait on invalid stream must return false")
	testing.expect_value(t, queued_frames(0), 0)
	testing.expect_value(t, latency_frames(0), 0)
	testing.expect(t, !set_paused(0, true), "set_paused on invalid stream must return false")
	testing.expect(t, !set_volume(0, 0.5), "set_volume on invalid stream must return false")
	testing.expect(t, !set_volume(0, math.nan_f32()), "set_volume must reject NaN")
	testing.expect_value(t, volume(0), f32(0))
	testing.expect_value(t, sample_rate(0), u32(0))
	testing.expect_value(t, channels(0), u32(0))
	clear(0)
	drain(0)
	close(0)
}

@(test)
test_audio_smoke :: proc(t: ^testing.T) {
	s, err := open({sample_rate = 48000, channels = 2, buffer_ms = 50})
	if err == .Library_Missing || err == .Open_Failed {
		log.infof("skipping live audio smoke test: %v", err)
	} else {
		testing.expect_value(t, err, Error.None)
		testing.expect(t, s != 0, "opened stream handle must be non-zero")
		testing.expect_value(t, sample_rate(s), u32(48000))
		testing.expect_value(t, channels(s), u32(2))
		testing.expect_value(t, volume(s), f32(1.0))
		testing.expect(t, latency_frames(s) >= 0, "latency_frames must be non-negative")

		testing.expect(t, set_volume(s, 0.5), "set_volume(0.5) must succeed")
		testing.expect_value(t, volume(s), f32(0.5))
		testing.expect(t, set_volume(s, 0.0), "set_volume(0.0) must succeed")
		testing.expect_value(t, volume(s), f32(0.0))
		testing.expect(t, set_volume(s, 2.0), "set_volume(2.0) must clamp to 1.0")
		testing.expect_value(t, volume(s), f32(1.0))
		testing.expect(t, set_volume(s, -1.0), "set_volume(-1.0) must clamp to 0.0")
		testing.expect_value(t, volume(s), f32(0.0))
		testing.expect(t, !set_volume(s, math.nan_f32()), "set_volume(NaN) must fail")
		testing.expect_value(t, volume(s), f32(0.0))
		testing.expect(t, set_volume(s, 1.0), "set_volume(1.0) must restore gain")

		silence: [512]f32
		n, perr := push(s, silence[:])
		testing.expect_value(t, perr, Error.None)
		testing.expect(t, n >= 0 && n <= 256, "frames written should be within slice bounds")
		testing.expect(t, queued_frames(s) >= 0, "queued_frames must be non-negative")
		testing.expect(t, wait(s, 100), "wait should report room on buffered stream")

		_ = set_paused(s, true)
		_ = set_paused(s, false)
		clear(s)
		drain(s)
		close(s)

		_, err_after := push(s, silence[:])
		testing.expect_value(t, err_after, Error.Invalid_Stream)
		shutdown()

		// Verify open -> close -> shutdown can be repeated in one process.
		s2, err2 := open({sample_rate = 48000, channels = 2, buffer_ms = 50})
		testing.expect_value(t, err2, Error.None)
		if err2 == .None {
			close(s2)
		}
		shutdown()
	}

	when ODIN_OS == .Linux {
		check_no_audio_pipewire(t)
	}
}

@(test)
test_pipewire_format_pod :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux {
		pod := build_audio_format_pod(48000, 2)
		testing.expect_value(t, pod[0], u32(128))
		testing.expect_value(t, pod[1], SPA_TYPE_Object)
		testing.expect_value(t, pod[2], SPA_TYPE_OBJECT_Format)
		testing.expect_value(t, pod[3], SPA_PARAM_EnumFormat)
		testing.expect_value(t, pod[16], SPA_FORMAT_AUDIO_format)
		testing.expect_value(t, pod[20], SPA_AUDIO_FORMAT_F32_LE)
		testing.expect_value(t, pod[22], SPA_FORMAT_AUDIO_rate)
		testing.expect_value(t, pod[26], u32(48000))
		testing.expect_value(t, pod[28], SPA_FORMAT_AUDIO_channels)
		testing.expect_value(t, pod[32], u32(2))
	}
}

@(test)
test_wasapi_wave_format :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		wf := make_wave_format(48000, 2)
		testing.expect_value(t, wf.Format.wFormatTag, WAVE_FORMAT_EXTENSIBLE)
		testing.expect_value(t, wf.Format.nChannels, u16(2))
		testing.expect_value(t, wf.Format.nSamplesPerSec, u32(48000))
		testing.expect_value(t, wf.Format.nBlockAlign, u16(8))
		testing.expect_value(t, wf.Format.nAvgBytesPerSec, u32(48000 * 8))
		testing.expect_value(t, wf.Format.cbSize, u16(22))
		testing.expect_value(t, wf.dwChannelMask, u32(0x3))
	}
}

@(test)
test_coreaudio_asbd :: proc(t: ^testing.T) {
	when ODIN_OS == .Darwin {
		asbd := make_coreaudio_asbd(48000, 2)
		testing.expect_value(t, asbd.mSampleRate, f64(48000))
		testing.expect_value(t, asbd.mBytesPerFrame, u32(8))
		testing.expect_value(t, asbd.mBytesPerPacket, u32(8))
		testing.expect_value(t, asbd.mFramesPerPacket, u32(1))
		testing.expect_value(t, asbd.mChannelsPerFrame, u32(2))
		testing.expect_value(t, asbd.mBitsPerChannel, u32(32))
	}
}

@(private)
verify_dc_ramp_bounds :: proc(t: ^testing.T, out: []f32, ch: int, sample_rate: u32, label: string) {
	frames := len(out) / ch
	max_step := volume_ramp_step(sample_rate)
	for f := 1; f < frames; f += 1 {
		for c := 0; c < ch; c += 1 {
			testing.expectf(t, out[f * ch + c] == out[f * ch], "%s: frame %d channel %d mismatch", label, f, c)
			diff := abs(out[f * ch + c] - out[(f - 1) * ch + c])
			testing.expectf(t, diff <= max_step + 1e-6, "%s: frame %d step %.7f exceeds 5 ms bound %.7f", label, f, diff, max_step)
		}
	}
}

@(test)
test_volume_ramp_step_bounds :: proc(t: ^testing.T) {
	for rate in ([?]u32{44100, 48000}) {
		src := make([]f32, 800 * 2, context.temp_allocator)
		for i := 0; i < len(src); i += 1 {
			src[i] = 1.0
		}
		out := make([]f32, 800 * 2, context.temp_allocator)
		step := volume_ramp_step(rate)

		// 1 -> 0 -> 1 over 400 + 400 frames (> 5 ms each way).
		g := copy_scaled_frames(&out[0], &src[0], 400, 2, 1.0, 0.0, step)
		testing.expect(t, abs(g) < 1e-5, "ramp 1 -> 0 must settle at 0.0")
		g = copy_scaled_frames(&out[400 * 2], &src[400 * 2], 400, 2, g, 1.0, step)
		testing.expect(t, abs(g - 1.0) < 1e-5, "ramp 0 -> 1 must settle at 1.0")
		testing.expect(t, abs(out[0] - (1.0 - step)) < 1e-5, "first stepped frame should advance by one step")
		testing.expect(t, abs(out[len(out) - 1] - 1.0) < 1e-5, "final frame must reach 1.0")
		verify_dc_ramp_bounds(t, out, 2, rate, "1->0->1")

		// Mid-ramp reversal (1 -> 0 for 100 frames, then back toward 1).
		g = copy_scaled_frames(&out[0], &src[0], 100, 2, 1.0, 0.0, step)
		g = copy_scaled_frames(&out[100 * 2], &src[100 * 2], 400, 2, g, 1.0, step)
		testing.expect(t, abs(g - 1.0) < 1e-5, "mid-ramp reversal must return to 1.0")
		verify_dc_ramp_bounds(t, out[:500 * 2], 2, rate, "reversal")
	}
}

@(test)
test_coreaudio_volume_ramp :: proc(t: ^testing.T) {
	when ODIN_OS == .Darwin {
		CAP :: 512
		CH :: 2
		RATE :: u32(48000)
		state := CoreAudio_State{
			ring        = make([]f32, CAP * CH, context.temp_allocator),
			cap_frames  = CAP,
			period_frames = 200,
			channels    = CH,
			sample_rate = RATE,
			gain_target = 1.0,
			gain_cur    = 1.0,
		}
		for i := 0; i < len(state.ring); i += 1 {
			state.ring[i] = 1.0
		}

		// Queue two wrapped segments of 400 frames so ring wraparound is covered.
		state.read_pos = 300
		state.ring_frames = 400
		b := Backend_Stream{state = &state}
		out: [800 * CH]f32

		testing.expect(t, backend_set_volume(&b, 0.0), "set_volume(0.0) must succeed")
		testing.expect_value(t, coreaudio_fill_pcm(&state, &out[0], 200), 200)
		testing.expect_value(t, coreaudio_fill_pcm(&state, &out[200 * CH], 200), 200)
		testing.expect(t, abs(state.gain_cur) < 1e-5, "CoreAudio ramp 1 -> 0 must finish within 400 frames")

		state.ring_frames = 400
		testing.expect(t, backend_set_volume(&b, 1.0), "set_volume(1.0) must succeed")
		testing.expect_value(t, coreaudio_fill_pcm(&state, &out[400 * CH], 200), 200)
		testing.expect_value(t, coreaudio_fill_pcm(&state, &out[600 * CH], 200), 200)
		testing.expect(t, abs(state.gain_cur - 1.0) < 1e-5, "CoreAudio ramp 0 -> 1 must finish within 400 frames")
		testing.expect(t, abs(out[0] - (1.0 - volume_ramp_step(RATE))) < 1e-5, "first frame must step down linearly")
		testing.expect(t, abs(out[399 * CH]) < 1e-5, "midpoint before ramp-up must be 0.0")
		testing.expect(t, abs(out[len(out) - 1] - 1.0) < 1e-5, "last frame must be 1.0")
		verify_dc_ramp_bounds(t, out[:], CH, RATE, "coreaudio")
	}
}

@(test)
test_wasapi_volume_ramp :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		CH :: u32(2)
		RATE :: u32(48000)
		b := Backend_Stream{
			sample_rate = RATE,
			gain_target = 1.0,
			gain_cur    = 1.0,
		}
		src: [400 * 2]f32
		for i := 0; i < len(src); i += 1 {
			src[i] = 1.0
		}
		out: [800 * 2]f32

		testing.expect(t, backend_set_volume(&b, 0.0), "set_volume(0.0) must succeed")
		wasapi_fill_buffer(&b, CH, &out[0], &src[0], 400)
		testing.expect(t, abs(b.gain_cur) < 1e-5, "WASAPI ramp 1 -> 0 must finish within 400 frames")

		testing.expect(t, backend_set_volume(&b, 1.0), "set_volume(1.0) must succeed")
		wasapi_fill_buffer(&b, CH, &out[400 * 2], &src[0], 400)
		testing.expect(t, abs(b.gain_cur - 1.0) < 1e-5, "WASAPI ramp 0 -> 1 must finish within 400 frames")
		testing.expect(t, abs(out[0] - (1.0 - volume_ramp_step(RATE))) < 1e-5, "first frame must step down linearly")
		testing.expect(t, abs(out[399 * 2]) < 1e-5, "midpoint before ramp-up must be 0.0")
		testing.expect(t, abs(out[len(out) - 1] - 1.0) < 1e-5, "last frame must be 1.0")
		verify_dc_ramp_bounds(t, out[:], int(CH), RATE, "wasapi")
	}
}
