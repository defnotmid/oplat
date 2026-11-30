package audio

// Linux audio backend following the PipeWire 0.3 C API (<pipewire/pipewire.h>,
// <pipewire/thread-loop.h>, <pipewire/stream.h>, <pipewire/properties.h>) and
// Simple Plugin API (<spa/buffer/buffer.h>, <spa/param/audio/raw.h>,
// <spa/pod/pod.h>), loaded at run time via core:dynlib.

import "base:runtime"
import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:mem"
import "core:sync"
import "core:time"

@(private)
PW_ID_ANY :: u32(0xFFFFFFFF)
@(private)
PW_VERSION_STREAM_EVENTS :: u32(2)
@(private)
PW_DIRECTION_OUTPUT :: c.int(1)

@(private)
PW_STREAM_FLAG_AUTOCONNECT :: c.int(1 << 0)
@(private)
PW_STREAM_FLAG_MAP_BUFFERS :: c.int(1 << 2)
@(private)
PW_STREAM_FLAG_RT_PROCESS :: c.int(1 << 4)

@(private)
PW_STREAM_STATE_ERROR :: c.int(-1)
@(private)
PW_STREAM_STATE_UNCONNECTED :: c.int(0)
@(private)
PW_STREAM_STATE_CONNECTING :: c.int(1)
@(private)
PW_STREAM_STATE_PAUSED :: c.int(2)
@(private)
PW_STREAM_STATE_STREAMING :: c.int(3)

@(private)
SPA_TYPE_Id :: u32(3)
@(private)
SPA_TYPE_Int :: u32(4)
@(private)
SPA_TYPE_Object :: u32(15)
@(private)
SPA_TYPE_OBJECT_Format :: u32(0x40003)
@(private)
SPA_PARAM_EnumFormat :: u32(3)
@(private)
SPA_PARAM_Format :: u32(4)

// PipeWire leaves an AUTOCONNECT stream in PAUSED indefinitely without error
// when the daemon has no audio outputs (e.g. a screen-share-only daemon).
// Wait only for the session manager to link the stream and negotiate
// SPA_PARAM_Format (typically 5-20 ms locally), not for STREAMING/hardware
// wake, so suspended Bluetooth/USB sinks can take longer than 500 ms to wake
// without failing open, while missing-output daemons fail within 500 ms.
@(private)
OPEN_NEGOTIATE_TIMEOUT :: 500 * time.Millisecond
@(private)
VOLUME_RAMP_MS :: 5
@(private)
SPA_MEDIA_TYPE_audio :: u32(1)
@(private)
SPA_MEDIA_SUBTYPE_raw :: u32(1)
@(private)
SPA_FORMAT_mediaType :: u32(1)
@(private)
SPA_FORMAT_mediaSubtype :: u32(2)
@(private)
SPA_FORMAT_AUDIO_format :: u32(0x10001)
@(private)
SPA_FORMAT_AUDIO_rate :: u32(0x10003)
@(private)
SPA_FORMAT_AUDIO_channels :: u32(0x10004)
@(private)
SPA_AUDIO_FORMAT_F32_LE :: u32(0x11B)

@(private)
Spa_Fraction :: struct {
	num:   u32,
	denom: u32,
}
#assert(size_of(Spa_Fraction) == 8)

@(private)
Spa_Chunk :: struct {
	offset: u32,
	size:   u32,
	stride: i32,
	flags:  i32,
}
#assert(size_of(Spa_Chunk) == 16)

@(private)
Spa_Data :: struct {
	type:      u32,
	flags:     u32,
	fd:        i64,
	mapoffset: u32,
	maxsize:   u32,
	data:      rawptr,
	chunk:     ^Spa_Chunk,
}
#assert(size_of(Spa_Data) == 40)
#assert(offset_of(Spa_Data, maxsize) == 20)
#assert(offset_of(Spa_Data, data) == 24)
#assert(offset_of(Spa_Data, chunk) == 32)

@(private)
Spa_Buffer :: struct {
	n_metas: u32,
	n_datas: u32,
	metas:   rawptr,
	datas:   ^Spa_Data,
}
#assert(size_of(Spa_Buffer) == 24)
#assert(offset_of(Spa_Buffer, n_datas) == 4)
#assert(offset_of(Spa_Buffer, datas) == 16)

@(private)
Pw_Buffer :: struct {
	buffer:    ^Spa_Buffer,
	user_data: rawptr,
	size:      u64,
	requested: u64,
	time:      u64,
}
#assert(size_of(Pw_Buffer) == 40)
#assert(offset_of(Pw_Buffer, buffer) == 0)
#assert(offset_of(Pw_Buffer, size) == 16)
#assert(offset_of(Pw_Buffer, requested) == 24)

@(private)
Pw_Time :: struct {
	now:            i64,
	rate:           Spa_Fraction,
	ticks:          u64,
	delay:          i64,
	queued:         u64,
	buffered:       u64,
	queued_buffers: u32,
	avail_buffers:  u32,
	size:           u64,
}
#assert(size_of(Pw_Time) == 64)
#assert(offset_of(Pw_Time, now) == 0)
#assert(offset_of(Pw_Time, rate) == 8)
#assert(offset_of(Pw_Time, delay) == 24)
#assert(offset_of(Pw_Time, queued) == 32)
#assert(offset_of(Pw_Time, buffered) == 40)

@(private)
Pw_Stream_Events :: struct {
	version:       u32,
	destroy:       proc "c" (data: rawptr),
	state_changed: proc "c" (data: rawptr, old: c.int, state: c.int, error: cstring),
	control_info:  rawptr,
	io_changed:    rawptr,
	param_changed: proc "c" (data: rawptr, id: u32, param: rawptr),
	add_buffer:    rawptr,
	remove_buffer: proc "c" (data: rawptr, buffer: ^Pw_Buffer),
	process:       proc "c" (data: rawptr),
	drained:       proc "c" (data: rawptr),
	command:       rawptr,
	trigger_done:  rawptr,
}
#assert(size_of(Pw_Stream_Events) == 96)
#assert(offset_of(Pw_Stream_Events, state_changed) == 16)
#assert(offset_of(Pw_Stream_Events, param_changed) == 40)
#assert(offset_of(Pw_Stream_Events, process) == 64)
#assert(offset_of(Pw_Stream_Events, drained) == 72)

@(private)
PipeWire_Api :: struct {
	lib:                    dynlib.Library,
	loaded:                 bool,
	pw_init:                proc "c" (argc: ^c.int, argv: rawptr),
	pw_deinit:              proc "c" (),
	pw_properties_new_str:  proc "c" (str: cstring) -> rawptr,
	pw_thread_loop_new:     proc "c" (name: cstring, props: rawptr) -> rawptr,
	pw_thread_loop_destroy: proc "c" (loop: rawptr),
	pw_thread_loop_get_loop: proc "c" (loop: rawptr) -> rawptr,
	pw_thread_loop_start:   proc "c" (loop: rawptr) -> c.int,
	pw_thread_loop_stop:    proc "c" (loop: rawptr),
	pw_thread_loop_lock:    proc "c" (loop: rawptr),
	pw_thread_loop_unlock:  proc "c" (loop: rawptr),
	pw_stream_new_simple:   proc "c" (loop: rawptr, name: cstring, props: rawptr, events: ^Pw_Stream_Events, data: rawptr) -> rawptr,
	pw_stream_destroy:      proc "c" (stream: rawptr),
	pw_stream_connect:      proc "c" (stream: rawptr, direction: c.int, target_id: u32, flags: c.int, params: ^rawptr, n_params: u32) -> c.int,
	pw_stream_dequeue_buf:  proc "c" (stream: rawptr) -> ^Pw_Buffer,
	pw_stream_queue_buf:    proc "c" (stream: rawptr, buffer: ^Pw_Buffer) -> c.int,
	pw_stream_set_active:   proc "c" (stream: rawptr, active: bool) -> c.int,
	pw_stream_flush:        proc "c" (stream: rawptr, drain: bool) -> c.int,
	pw_stream_get_time_n:   proc "c" (stream: rawptr, time: ^Pw_Time, size: c.size_t) -> c.int,
}

@(private)
g_pw: PipeWire_Api

@(private)
PipeWire_State :: struct {
	loop:                rawptr,
	stream:              rawptr,
	events:              Pw_Stream_Events,
	ring:                []f32,
	cap_frames:          int,
	read_pos:            int,
	write_pos:           int,
	ring_frames:         int,
	in_flight_frames:    int,
	clear_gen:           u32,
	period_frames:       int,
	sample_rate:         u32,
	channels:            u32,
	mu:                  sync.Mutex,
	space_cond:          sync.Cond,
	drain_cond:          sync.Cond,
	pw_state:            c.int,
	last_latency_frames: int,
	gain_target:         f32,
	gain_cur:            f32,
	format_ready:        bool,
	paused:              bool,
	draining:            bool,
	closing:             bool,
	failed:              bool,
}

@(private)
Backend_Stream :: struct {
	state: ^PipeWire_State,
}

@(private)
load_sym :: proc(lib: dynlib.Library, dst: ^$T, name: string) -> bool {
	ptr, ok := dynlib.symbol_address(lib, name)
	if !ok || ptr == nil {
		return false
	}
	dst^ = (^T)(&ptr)^
	return true
}

@(private)
ensure_pipewire :: proc() -> bool {
	if g_pw.loaded {
		return true
	}
	lib, ok := dynlib.load_library("libpipewire-0.3.so.0")
	if !ok {
		lib, ok = dynlib.load_library("libpipewire-0.3.so")
	}
	if !ok {
		return false
	}

	all_ok := true
	all_ok &= load_sym(lib, &g_pw.pw_init, "pw_init")
	all_ok &= load_sym(lib, &g_pw.pw_deinit, "pw_deinit")
	all_ok &= load_sym(lib, &g_pw.pw_properties_new_str, "pw_properties_new_string")
	all_ok &= load_sym(lib, &g_pw.pw_thread_loop_new, "pw_thread_loop_new")
	all_ok &= load_sym(lib, &g_pw.pw_thread_loop_destroy, "pw_thread_loop_destroy")
	all_ok &= load_sym(lib, &g_pw.pw_thread_loop_get_loop, "pw_thread_loop_get_loop")
	all_ok &= load_sym(lib, &g_pw.pw_thread_loop_start, "pw_thread_loop_start")
	all_ok &= load_sym(lib, &g_pw.pw_thread_loop_stop, "pw_thread_loop_stop")
	all_ok &= load_sym(lib, &g_pw.pw_thread_loop_lock, "pw_thread_loop_lock")
	all_ok &= load_sym(lib, &g_pw.pw_thread_loop_unlock, "pw_thread_loop_unlock")
	all_ok &= load_sym(lib, &g_pw.pw_stream_new_simple, "pw_stream_new_simple")
	all_ok &= load_sym(lib, &g_pw.pw_stream_destroy, "pw_stream_destroy")
	all_ok &= load_sym(lib, &g_pw.pw_stream_connect, "pw_stream_connect")
	all_ok &= load_sym(lib, &g_pw.pw_stream_dequeue_buf, "pw_stream_dequeue_buffer")
	all_ok &= load_sym(lib, &g_pw.pw_stream_queue_buf, "pw_stream_queue_buffer")
	all_ok &= load_sym(lib, &g_pw.pw_stream_set_active, "pw_stream_set_active")
	all_ok &= load_sym(lib, &g_pw.pw_stream_flush, "pw_stream_flush")
	all_ok &= load_sym(lib, &g_pw.pw_stream_get_time_n, "pw_stream_get_time_n")
	if !all_ok {
		dynlib.unload_library(lib)
		g_pw = {}
		return false
	}

	g_pw.lib = lib
	g_pw.pw_init(nil, nil)
	g_pw.loaded = true
	return true
}

// Builds a SPA_PARAM_EnumFormat object POD for interleaved f32_le PCM
// matching spa_format_audio_raw_build() with SPA_AUDIO_FLAG_UNPOSITIONED.
@(private)
build_audio_format_pod :: proc(sample_rate, channels: u32) -> [34]u32 {
	return [34]u32{
		// Object header: body size 128 bytes (32 words), SPA_TYPE_Object, Format, EnumFormat.
		128, SPA_TYPE_Object, SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat,
		// mediaType = audio
		SPA_FORMAT_mediaType, 0, 4, SPA_TYPE_Id, SPA_MEDIA_TYPE_audio, 0,
		// mediaSubtype = raw
		SPA_FORMAT_mediaSubtype, 0, 4, SPA_TYPE_Id, SPA_MEDIA_SUBTYPE_raw, 0,
		// audio.format = F32_LE
		SPA_FORMAT_AUDIO_format, 0, 4, SPA_TYPE_Id, SPA_AUDIO_FORMAT_F32_LE, 0,
		// audio.rate = sample_rate
		SPA_FORMAT_AUDIO_rate, 0, 4, SPA_TYPE_Int, sample_rate, 0,
		// audio.channels = channels
		SPA_FORMAT_AUDIO_channels, 0, 4, SPA_TYPE_Int, channels, 0,
	}
}

@(private)
pw_on_state_changed :: proc "c" (data: rawptr, old: c.int, new_state: c.int, error: cstring) {
	_ = error
	if data == nil {
		return
	}
	context = runtime.default_context()
	state := (^PipeWire_State)(data)
	sync.mutex_lock(&state.mu)
	state.pw_state = new_state
	if new_state == PW_STREAM_STATE_ERROR ||
	   (new_state == PW_STREAM_STATE_UNCONNECTED && old != PW_STREAM_STATE_UNCONNECTED && !state.closing) {
		state.failed = true
	}
	sync.cond_broadcast(&state.space_cond)
	sync.cond_broadcast(&state.drain_cond)
	sync.mutex_unlock(&state.mu)
}

@(private)
pw_on_param_changed :: proc "c" (data: rawptr, id: u32, param: rawptr) {
	if data == nil || id != SPA_PARAM_Format || param == nil {
		return
	}
	context = runtime.default_context()
	state := (^PipeWire_State)(data)
	sync.mutex_lock(&state.mu)
	state.format_ready = true
	sync.cond_broadcast(&state.space_cond)
	sync.mutex_unlock(&state.mu)
}

// step_gain advances g linearly toward target by at most step per frame.
@(private)
step_gain :: proc "contextless" (g, target, step: f32) -> f32 {
	if g < target {
		return min(g + step, target)
	}
	if g > target {
		return max(g - step, target)
	}
	return g
}

// copy_scaled_frames copies frames from src to dst while ramping gain per frame.
@(private)
copy_scaled_frames :: proc "contextless" (dst, src: [^]f32, frames, ch: int, g_start, target, step: f32) -> f32 {
	g := g_start
	for f := 0; f < frames; f += 1 {
		g = step_gain(g, target, step)
		base := f * ch
		for c := 0; c < ch; c += 1 {
			dst[base + c] = src[base + c] * g
		}
	}
	return g
}

#assert(size_of(rawptr) == 8)

@(private)
next_clear_gen :: proc "contextless" (gen: u32) -> u32 {
	return 1 if gen == max(u32) else gen + 1
}

@(private)
pack_pw_userdata :: proc "contextless" (gen: u32, frames: int) -> rawptr {
	return rawptr(uintptr((u64(gen) << 32) | u64(u32(frames))))
}

// Reclaims frames attributed to a recycled or removed pw_buffer under state.mu.
@(private)
reclaim_pw_buffer :: proc(state: ^PipeWire_State, buf: ^Pw_Buffer) {
	if buf == nil || buf.user_data == nil {
		return
	}
	raw := u64(uintptr(buf.user_data))
	buf.user_data = nil
	gen := u32(raw >> 32)
	frames := int(u32(raw & 0xFFFF_FFFF))
	if gen == state.clear_gen {
		state.in_flight_frames = max(state.in_flight_frames - frames, 0)
	}
}

// Reclaims frames attributed to a recycled or removed pw_buffer; acquires state.mu only if needed.
@(private)
reclaim_pw_buffer_if_tagged :: proc(state: ^PipeWire_State, buf: ^Pw_Buffer) {
	if buf == nil || buf.user_data == nil {
		return
	}
	sync.mutex_lock(&state.mu)
	reclaim_pw_buffer(state, buf)
	sync.mutex_unlock(&state.mu)
}

@(private)
pw_on_remove_buffer :: proc "c" (data: rawptr, buffer: ^Pw_Buffer) {
	if data == nil || buffer == nil {
		return
	}
	context = runtime.default_context()
	state := (^PipeWire_State)(data)
	sync.mutex_lock(&state.mu)
	reclaim_pw_buffer(state, buffer)
	if state.ring_frames == 0 && state.in_flight_frames == 0 {
		sync.cond_broadcast(&state.drain_cond)
	}
	sync.mutex_unlock(&state.mu)
}

@(private)
pw_on_drained :: proc "c" (data: rawptr) {
	if data == nil {
		return
	}
	context = runtime.default_context()
	state := (^PipeWire_State)(data)
	sync.mutex_lock(&state.mu)
	state.in_flight_frames = 0
	state.clear_gen = next_clear_gen(state.clear_gen)
	state.draining = false
	sync.cond_broadcast(&state.drain_cond)
	sync.mutex_unlock(&state.mu)
}

@(private)
pw_on_process :: proc "c" (data: rawptr) {
	if data == nil || !g_pw.loaded {
		return
	}
	context = runtime.default_context()
	state := (^PipeWire_State)(data)
	buf := g_pw.pw_stream_dequeue_buf(state.stream)
	if buf == nil {
		return
	}
	if buf.buffer == nil || buf.buffer.n_datas == 0 || buf.buffer.datas == nil {
		reclaim_pw_buffer_if_tagged(state, buf)
		buf.size = 0
		_ = g_pw.pw_stream_queue_buf(state.stream, buf)
		return
	}
	d := buf.buffer.datas
	if d.data == nil || d.chunk == nil {
		reclaim_pw_buffer_if_tagged(state, buf)
		buf.size = 0
		_ = g_pw.pw_stream_queue_buf(state.stream, buf)
		return
	}

	ch := int(state.channels)
	stride := ch * size_of(f32)
	max_frames := int(d.maxsize) / stride
	if max_frames <= 0 {
		reclaim_pw_buffer_if_tagged(state, buf)
		d.chunk.offset = 0
		d.chunk.size = 0
		d.chunk.stride = i32(stride)
		d.chunk.flags = 0
		buf.size = 0
		_ = g_pw.pw_stream_queue_buf(state.stream, buf)
		return
	}

	want_frames := min(int(buf.requested), max_frames) if buf.requested > 0 else min(state.period_frames, max_frames)
	if want_frames <= 0 {
		want_frames = max_frames
	}

	dst := ([^]f32)(d.data)
	sync.mutex_lock(&state.mu)
	reclaim_pw_buffer(state, buf)
	target_gain := state.gain_target
	cur_gain := state.gain_cur
	taken := min(state.ring_frames, want_frames)
	if taken > 0 {
		first := min(taken, state.cap_frames - state.read_pos)
		if cur_gain == 1.0 && target_gain == 1.0 {
			mem.copy(dst, &state.ring[state.read_pos * ch], first * stride)
			if taken > first {
				mem.copy(&dst[first * ch], &state.ring[0], (taken - first) * stride)
			}
		} else if cur_gain == 0.0 && target_gain == 0.0 {
			mem.zero(dst, taken * stride)
		} else {
			ramp_step := f32(1.0) / f32(max(int(state.sample_rate) * VOLUME_RAMP_MS / 1000, 1))
			cur_gain = copy_scaled_frames(dst, &state.ring[state.read_pos * ch], first, ch, cur_gain, target_gain, ramp_step)
			if taken > first {
				cur_gain = copy_scaled_frames(&dst[first * ch], &state.ring[0], taken - first, ch, cur_gain, target_gain, ramp_step)
			}
			state.gain_cur = cur_gain
		}
		state.read_pos = (state.read_pos + taken) % state.cap_frames
		state.ring_frames -= taken
		state.in_flight_frames += taken
		buf.user_data = pack_pw_userdata(state.clear_gen, taken)
	} else if cur_gain != target_gain {
		ramp_step := f32(1.0) / f32(max(int(state.sample_rate) * VOLUME_RAMP_MS / 1000, 1))
		diff := target_gain - cur_gain
		max_delta := ramp_step * f32(want_frames)
		if abs(diff) <= max_delta {
			state.gain_cur = target_gain
		} else if diff > 0 {
			state.gain_cur = cur_gain + max_delta
		} else {
			state.gain_cur = cur_gain - max_delta
		}
	}
	rem := want_frames - taken
	if rem > 0 {
		mem.zero(&dst[taken * ch], rem * stride)
	}
	if taken > 0 {
		sync.cond_broadcast(&state.space_cond)
	}
	if state.ring_frames == 0 && state.in_flight_frames == 0 {
		sync.cond_broadcast(&state.drain_cond)
	}
	sync.mutex_unlock(&state.mu)

	d.chunk.offset = 0
	d.chunk.stride = i32(stride)
	d.chunk.size = u32(want_frames * stride)
	d.chunk.flags = 0
	buf.size = u64(want_frames)
	_ = g_pw.pw_stream_queue_buf(state.stream, buf)
}

@(private)
cleanup_state :: proc(state: ^PipeWire_State) {
	if state == nil {
		return
	}
	if state.loop != nil {
		if state.stream != nil {
			g_pw.pw_thread_loop_lock(state.loop)
			g_pw.pw_stream_destroy(state.stream)
			state.stream = nil
			g_pw.pw_thread_loop_unlock(state.loop)
		}
		g_pw.pw_thread_loop_stop(state.loop)
		g_pw.pw_thread_loop_destroy(state.loop)
		state.loop = nil
	}
	delete(state.ring)
	free(state)
}

@(private)
backend_open :: proc(desc: Desc) -> (Backend_Stream, Error) {
	if !ensure_pipewire() {
		return {}, .Library_Missing
	}

	req_frames := int((u64(desc.sample_rate) * u64(desc.buffer_ms)) / 1000)
	cap_frames := max(req_frames, 256)
	period_frames := clamp(cap_frames / 4, 128, 2048)

	state := new(PipeWire_State)
	if state == nil {
		return {}, .Open_Failed
	}
	state.ring = make([]f32, cap_frames * int(desc.channels))
	if state.ring == nil {
		free(state)
		return {}, .Open_Failed
	}
	state.cap_frames = cap_frames
	state.period_frames = period_frames
	state.sample_rate = desc.sample_rate
	state.channels = desc.channels
	state.clear_gen = 1
	state.gain_target = 1.0
	state.gain_cur = 1.0

	state.loop = g_pw.pw_thread_loop_new("oplat-audio", nil)
	if state.loop == nil {
		cleanup_state(state)
		return {}, .Open_Failed
	}

	g_pw.pw_thread_loop_lock(state.loop)
	props_buf: [128]u8
	props_str := fmt.bprintf(props_buf[:len(props_buf) - 1], "media.type=Audio media.category=Playback media.role=Music node.latency=%d/%d", period_frames, desc.sample_rate)
	props_buf[len(props_str)] = 0
	props := g_pw.pw_properties_new_str(cstring(&props_buf[0]))

	state.events = Pw_Stream_Events{
		version       = PW_VERSION_STREAM_EVENTS,
		state_changed = pw_on_state_changed,
		param_changed = pw_on_param_changed,
		remove_buffer = pw_on_remove_buffer,
		process       = pw_on_process,
		drained       = pw_on_drained,
	}
	state.stream = g_pw.pw_stream_new_simple(
		g_pw.pw_thread_loop_get_loop(state.loop),
		"oplat",
		props,
		&state.events,
		state,
	)
	if state.stream == nil {
		g_pw.pw_thread_loop_unlock(state.loop)
		cleanup_state(state)
		return {}, .Open_Failed
	}

	pod := build_audio_format_pod(desc.sample_rate, desc.channels)
	param_ptr := rawptr(&pod[0])
	flags := PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS | PW_STREAM_FLAG_RT_PROCESS
	rc := g_pw.pw_stream_connect(state.stream, PW_DIRECTION_OUTPUT, PW_ID_ANY, flags, &param_ptr, 1)
	g_pw.pw_thread_loop_unlock(state.loop)
	if rc < 0 {
		cleanup_state(state)
		return {}, .Open_Failed
	}

	if g_pw.pw_thread_loop_start(state.loop) < 0 {
		cleanup_state(state)
		return {}, .Open_Failed
	}

	// Wait until the stream is linked and format-negotiated (SPA_PARAM_Format),
	// or fail early if PipeWire errors/disconnects before linking.
	sync.mutex_lock(&state.mu)
	wait_start := time.tick_now()
	for !state.failed && !state.format_ready && state.pw_state != PW_STREAM_STATE_STREAMING {
		elapsed := time.tick_since(wait_start)
		if elapsed >= OPEN_NEGOTIATE_TIMEOUT {
			break
		}
		_ = sync.cond_wait_with_timeout(&state.space_cond, &state.mu, OPEN_NEGOTIATE_TIMEOUT - elapsed)
	}
	linked := !state.failed && (state.format_ready || state.pw_state == PW_STREAM_STATE_STREAMING)
	sync.mutex_unlock(&state.mu)
	if !linked {
		cleanup_state(state)
		return {}, .Open_Failed
	}

	return Backend_Stream{state = state}, .None
}

@(private)
backend_close :: proc(b: ^Backend_Stream) {
	if b.state == nil {
		return
	}
	state := b.state
	sync.mutex_lock(&state.mu)
	state.closing = true
	sync.cond_broadcast(&state.space_cond)
	sync.cond_broadcast(&state.drain_cond)
	sync.mutex_unlock(&state.mu)

	cleanup_state(state)
	b.state = nil
}

@(private)
backend_push :: proc(b: ^Backend_Stream, ch: u32, samples: []f32) -> (int, Error) {
	if b.state == nil || !g_pw.loaded {
		return 0, .Invalid_Stream
	}
	in_frames := len(samples) / int(ch)
	if in_frames <= 0 {
		return 0, .None
	}

	state := b.state
	sync.mutex_lock(&state.mu)
	defer sync.mutex_unlock(&state.mu)
	if state.closing || state.failed {
		return 0, .Write_Failed
	}

	free_frames := state.cap_frames - state.ring_frames
	to_write := min(in_frames, free_frames)
	if to_write <= 0 {
		return 0, .None
	}

	c_int := int(ch)
	first := min(to_write, state.cap_frames - state.write_pos)
	mem.copy(&state.ring[state.write_pos * c_int], raw_data(samples), first * c_int * size_of(f32))
	if to_write > first {
		mem.copy(&state.ring[0], &samples[first * c_int], (to_write - first) * c_int * size_of(f32))
	}
	state.write_pos = (state.write_pos + to_write) % state.cap_frames
	state.ring_frames += to_write
	return to_write, .None
}

@(private)
backend_wait :: proc(b: ^Backend_Stream, timeout_ms: i32) -> bool {
	if b.state == nil || !g_pw.loaded {
		return false
	}
	state := b.state
	sync.mutex_lock(&state.mu)
	defer sync.mutex_unlock(&state.mu)

	if state.closing || state.failed {
		return false
	}
	if state.cap_frames - state.ring_frames > 0 {
		return true
	}
	if timeout_ms == 0 {
		return false
	}
	if timeout_ms < 0 {
		for !state.closing && !state.failed && state.cap_frames - state.ring_frames <= 0 {
			sync.cond_wait(&state.space_cond, &state.mu)
		}
		return !state.closing && !state.failed && (state.cap_frames - state.ring_frames > 0)
	}

	start := time.tick_now()
	limit := time.Duration(timeout_ms) * time.Millisecond
	for !state.closing && !state.failed && state.cap_frames - state.ring_frames <= 0 {
		elapsed := time.tick_since(start)
		if elapsed >= limit {
			break
		}
		_ = sync.cond_wait_with_timeout(&state.space_cond, &state.mu, limit - elapsed)
	}
	return !state.closing && !state.failed && (state.cap_frames - state.ring_frames > 0)
}

@(private)
backend_queued_frames :: proc(b: ^Backend_Stream) -> int {
	if b.state == nil || !g_pw.loaded {
		return 0
	}
	state := b.state
	sync.mutex_lock(&state.mu)
	defer sync.mutex_unlock(&state.mu)
	return max(state.ring_frames + state.in_flight_frames, 0)
}

@(private)
backend_latency_frames :: proc(b: ^Backend_Stream) -> int {
	if b.state == nil || !g_pw.loaded {
		return 0
	}
	state := b.state
	pw_t: Pw_Time
	if g_pw.pw_stream_get_time_n(state.stream, &pw_t, size_of(Pw_Time)) == 0 {
		delay_frames := 0
		if pw_t.delay > 0 && pw_t.rate.denom > 0 {
			delay_frames = int((i128(pw_t.delay) * i128(pw_t.rate.num) * i128(state.sample_rate) + i128(pw_t.rate.denom) / 2) / i128(pw_t.rate.denom))
		}
		lat := max(delay_frames + int(pw_t.buffered), 0)
		sync.mutex_lock(&state.mu)
		state.last_latency_frames = lat
		sync.mutex_unlock(&state.mu)
		return lat
	}
	sync.mutex_lock(&state.mu)
	defer sync.mutex_unlock(&state.mu)
	return state.last_latency_frames
}

@(private)
backend_set_volume :: proc(b: ^Backend_Stream, gain: f32) -> bool {
	if b.state == nil {
		return false
	}
	state := b.state
	sync.mutex_lock(&state.mu)
	state.gain_target = gain
	sync.mutex_unlock(&state.mu)
	return true
}

@(private)
backend_volume :: proc(b: ^Backend_Stream) -> f32 {
	if b.state == nil {
		return 0
	}
	state := b.state
	sync.mutex_lock(&state.mu)
	defer sync.mutex_unlock(&state.mu)
	return state.gain_target
}

@(private)
backend_clear :: proc(b: ^Backend_Stream) {
	if b.state == nil || !g_pw.loaded {
		return
	}
	state := b.state
	sync.mutex_lock(&state.mu)
	state.read_pos = 0
	state.write_pos = 0
	state.ring_frames = 0
	state.in_flight_frames = 0
	state.clear_gen = next_clear_gen(state.clear_gen)
	state.draining = false
	sync.cond_broadcast(&state.space_cond)
	sync.cond_broadcast(&state.drain_cond)
	sync.mutex_unlock(&state.mu)

	g_pw.pw_thread_loop_lock(state.loop)
	_ = g_pw.pw_stream_flush(state.stream, false)
	g_pw.pw_thread_loop_unlock(state.loop)
}

@(private)
backend_drain :: proc(b: ^Backend_Stream) {
	if b.state == nil || !g_pw.loaded {
		return
	}
	state := b.state
	sync.mutex_lock(&state.mu)
	if state.closing || state.failed || state.paused {
		sync.mutex_unlock(&state.mu)
		return
	}
	queued := state.ring_frames
	if queued > 0 {
		queued_ms := i64(queued) * 1000 / max(i64(state.sample_rate), 1)
		max_wait := time.Duration(max(queued_ms * 2 + 500, 2000)) * time.Millisecond
		start := time.tick_now()
		for !state.closing && !state.failed && !state.paused && state.ring_frames > 0 {
			if time.tick_since(start) >= max_wait {
				break
			}
			_ = sync.cond_wait_with_timeout(&state.drain_cond, &state.mu, 50 * time.Millisecond)
		}
	}
	can_flush := !state.closing && !state.failed && !state.paused && state.ring_frames == 0 && state.pw_state == PW_STREAM_STATE_STREAMING
	if can_flush {
		state.draining = true
	}
	sync.mutex_unlock(&state.mu)

	if !can_flush {
		return
	}
	g_pw.pw_thread_loop_lock(state.loop)
	rc := g_pw.pw_stream_flush(state.stream, true)
	g_pw.pw_thread_loop_unlock(state.loop)

	if rc == 0 {
		sync.mutex_lock(&state.mu)
		start := time.tick_now()
		max_wait := 2000 * time.Millisecond
		for !state.closing && !state.failed && !state.paused && state.draining {
			elapsed := time.tick_since(start)
			if elapsed >= max_wait {
				break
			}
			_ = sync.cond_wait_with_timeout(&state.drain_cond, &state.mu, min(50 * time.Millisecond, max_wait - elapsed))
		}
		state.draining = false
		resume := !state.closing && !state.failed && !state.paused
		sync.mutex_unlock(&state.mu)

		if resume {
			g_pw.pw_thread_loop_lock(state.loop)
			_ = g_pw.pw_stream_set_active(state.stream, true)
			g_pw.pw_thread_loop_unlock(state.loop)
		}
	} else {
		sync.mutex_lock(&state.mu)
		state.draining = false
		sync.mutex_unlock(&state.mu)
	}
}

@(private)
backend_set_paused :: proc(b: ^Backend_Stream, paused: bool) -> bool {
	if b.state == nil || !g_pw.loaded {
		return false
	}
	state := b.state
	g_pw.pw_thread_loop_lock(state.loop)
	rc := g_pw.pw_stream_set_active(state.stream, !paused)
	g_pw.pw_thread_loop_unlock(state.loop)
	if rc < 0 {
		return false
	}
	sync.mutex_lock(&state.mu)
	state.paused = paused
	if paused {
		sync.cond_broadcast(&state.drain_cond)
	}
	sync.mutex_unlock(&state.mu)
	return true
}

@(private)
backend_shutdown :: proc() {
	if g_pw.loaded {
		g_pw.pw_deinit()
		if g_pw.lib != nil {
			dynlib.unload_library(g_pw.lib)
		}
	}
	g_pw = {}
}
