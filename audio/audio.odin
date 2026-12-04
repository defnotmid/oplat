package audio

import "core:mem"
import "core:time"

@(private)
VOLUME_RAMP_MS :: 5

// Stream is an opaque, generational handle to an audio playback stream.
// Zero represents no stream.
Stream :: distinct u32

MAX_STREAMS :: 16

Desc :: struct {
	sample_rate: u32,
	channels:    u32,
	buffer_ms:   u32,
}

Error :: enum {
	None,
	Library_Missing,
	Open_Failed,
	Invalid_Param,
	Invalid_Stream,
	Full,
	Write_Failed,
}

@(private)
Stream_Slot :: struct {
	active:      bool,
	gen:         u16,
	sample_rate: u32,
	channels:    u32,
	backend:     Backend_Stream,
}

@(private)
g_slots: [MAX_STREAMS]Stream_Slot

@(private)
pack_handle :: proc(idx: u16, gen: u16) -> Stream {
	return Stream((u32(gen) << 16) | u32(idx))
}

@(private)
unpack_handle :: proc(s: Stream) -> (idx: u16, gen: u16) {
	raw := u32(s)
	return u16(raw & 0xFFFF), u16(raw >> 16)
}

@(private)
resolve_slot :: proc(s: Stream) -> ^Stream_Slot {
	if s == 0 {
		return nil
	}
	idx, gen := unpack_handle(s)
	if idx == 0 || int(idx) >= MAX_STREAMS {
		return nil
	}
	slot := &g_slots[idx]
	if !slot.active || slot.gen != gen {
		return nil
	}
	return slot
}

// open opens a push-based interleaved f32 playback stream.
open :: proc(desc: Desc = {}) -> (Stream, Error) {
	d := desc
	if d.sample_rate == 0 {
		d.sample_rate = 48000
	}
	if d.channels == 0 {
		d.channels = 2
	}
	if d.buffer_ms == 0 {
		d.buffer_ms = 100
	}
	if d.channels < 1 || d.channels > 8 {
		return 0, .Invalid_Param
	}
	if d.sample_rate < 8000 || d.sample_rate > 384000 {
		return 0, .Invalid_Param
	}

	slot_idx: u16 = 0
	for i := 1; i < MAX_STREAMS; i += 1 {
		if !g_slots[i].active {
			slot_idx = u16(i)
			break
		}
	}
	if slot_idx == 0 {
		return 0, .Full
	}

	backend, err := backend_open(d)
	if err != .None {
		return 0, err
	}

	slot := &g_slots[slot_idx]
	if slot.gen == 0 {
		slot.gen = 1
	}
	slot.active = true
	slot.sample_rate = d.sample_rate
	slot.channels = d.channels
	slot.backend = backend
	return pack_handle(slot_idx, slot.gen), .None
}

// close stops and destroys an audio stream, invalidating its handle.
close :: proc(s: Stream) {
	slot := resolve_slot(s)
	if slot == nil {
		return
	}
	backend_close(&slot.backend)
	slot.active = false
	slot.sample_rate = 0
	slot.channels = 0
	slot.gen += 1
	if slot.gen == 0 {
		slot.gen = 1
	}
}

// push submits interleaved f32 samples without blocking and returns the number
// of whole frames accepted by the device.
push :: proc(s: Stream, samples: []f32) -> (frames_written: int, err: Error) {
	slot := resolve_slot(s)
	if slot == nil {
		return 0, .Invalid_Stream
	}
	return backend_push(&slot.backend, slot.channels, samples)
}

// wait blocks until the stream can accept more frames or `timeout` passes
// (nil waits with no limit, 0 doesn't wait).
wait :: proc(s: Stream, timeout: Maybe(time.Duration) = nil) -> bool {
	slot := resolve_slot(s)
	if slot == nil {
		return false
	}
	return backend_wait(&slot.backend, timeout)
}

// queued_frames returns the approximate number of caller-pushed frames still
// queued for playback across audio/'s buffer and the OS stream buffer,
// excluding hardware/graph output latency; it reaches 0 once pushed audio
// finishes playing.
queued_frames :: proc(s: Stream) -> int {
	slot := resolve_slot(s)
	if slot == nil {
		return 0
	}
	return backend_queued_frames(&slot.backend)
}

// latency_frames returns the approximate output device and OS graph latency
// in frames at sample_rate(s), separate from queued_frames(s) (total delay
// from a newly pushed frame to the speaker is queued_frames(s) + latency_frames(s)).
// Latency changes when the output device changes (for example Bluetooth or
// switching default outputs), so query it each time rather than caching once.
latency_frames :: proc(s: Stream) -> int {
	slot := resolve_slot(s)
	if slot == nil {
		return 0
	}
	return backend_latency_frames(&slot.backend)
}

// set_volume sets the linear per-stream gain in [0.0, 1.0] (clamped; default 1.0),
// leaving the OS/desktop volume mixer untouched. Returns false for an invalid
// stream or NaN. On Windows, a change lands within the device lead (4 engine
// periods capped at buffer_ms, so 40 ms at a 10 ms period).
set_volume :: proc(s: Stream, gain: f32) -> bool {
	if gain != gain {
		return false
	}
	slot := resolve_slot(s)
	if slot == nil {
		return false
	}
	return backend_set_volume(&slot.backend, clamp(gain, 0.0, 1.0))
}

// volume returns the stream's current linear per-stream gain in [0.0, 1.0].
volume :: proc(s: Stream) -> f32 {
	slot := resolve_slot(s)
	if slot == nil {
		return 0
	}
	return backend_volume(&slot.backend)
}

// clear immediately discards any queued audio and prepares the stream for new writes.
clear :: proc(s: Stream) {
	slot := resolve_slot(s)
	if slot == nil {
		return
	}
	backend_clear(&slot.backend)
}

// drain blocks until all queued audio has finished playing and re-prepares the stream.
drain :: proc(s: Stream) {
	slot := resolve_slot(s)
	if slot == nil {
		return
	}
	backend_drain(&slot.backend)
}

// set_paused pauses or resumes playback on the stream.
set_paused :: proc(s: Stream, paused: bool) -> bool {
	slot := resolve_slot(s)
	if slot == nil {
		return false
	}
	return backend_set_paused(&slot.backend, paused)
}

sample_rate :: proc(s: Stream) -> u32 {
	slot := resolve_slot(s)
	if slot == nil {
		return 0
	}
	return slot.sample_rate
}

channels :: proc(s: Stream) -> u32 {
	slot := resolve_slot(s)
	if slot == nil {
		return 0
	}
	return slot.channels
}

@(private)
volume_ramp_step :: proc "contextless" (sample_rate: u32) -> f32 {
	return 1.0 / f32(max(int(sample_rate) * VOLUME_RAMP_MS / 1000, 1))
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

@(private)
advance_gain :: proc "contextless" (g, target, step: f32, frames: int) -> f32 {
	if frames <= 0 || g == target {
		return g
	}
	diff := target - g
	max_delta := step * f32(frames)
	if abs(diff) <= max_delta {
		return target
	}
	return g + max_delta if diff > 0 else g - max_delta
}

// copy_scaled_frames copies frames from src to dst while ramping gain per frame.
@(private)
copy_scaled_frames :: proc "contextless" (dst, src: [^]f32, frames, ch: int, g_start, target, step: f32) -> f32 {
	if frames <= 0 {
		return g_start
	}
	if g_start == 1.0 && target == 1.0 {
		mem.copy(dst, src, frames * ch * size_of(f32))
		return 1.0
	}
	if g_start == 0.0 && target == 0.0 {
		mem.zero(dst, frames * ch * size_of(f32))
		return 0.0
	}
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

// ring_take_scaled reads up to want_frames from ring into dst with the 5 ms
// gain ramp, zero-padding any tail and advancing gain_cur across it.
@(private)
ring_take_scaled :: proc(
	dst: [^]f32,
	ring: []f32,
	cap_frames: int,
	read_pos: ^int,
	ring_frames: ^int,
	ch: int,
	want_frames: int,
	sample_rate: u32,
	gain_cur: ^f32,
	gain_target: f32,
) -> int {
	step := volume_ramp_step(sample_rate)
	taken := min(ring_frames^, want_frames)
	if taken > 0 {
		first := min(taken, cap_frames - read_pos^)
		cur := copy_scaled_frames(dst, &ring[read_pos^ * ch], first, ch, gain_cur^, gain_target, step)
		if taken > first {
			cur = copy_scaled_frames(&dst[first * ch], &ring[0], taken - first, ch, cur, gain_target, step)
		}
		gain_cur^ = cur
		read_pos^ = (read_pos^ + taken) % cap_frames
		ring_frames^ -= taken
	}
	rem := want_frames - taken
	if rem > 0 {
		mem.zero(&dst[taken * ch], rem * ch * size_of(f32))
		gain_cur^ = advance_gain(gain_cur^, gain_target, step, rem)
	}
	return taken
}

// shutdown closes all open streams and unloads the underlying audio library.
shutdown :: proc() {
	for i := 1; i < MAX_STREAMS; i += 1 {
		if g_slots[i].active {
			close(pack_handle(u16(i), g_slots[i].gen))
		}
	}
	backend_shutdown()
}
