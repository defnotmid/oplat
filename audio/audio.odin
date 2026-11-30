package audio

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

// wait blocks up to timeout_ms until the stream can accept more frames.
wait :: proc(s: Stream, timeout_ms: i32) -> bool {
	slot := resolve_slot(s)
	if slot == nil {
		return false
	}
	return backend_wait(&slot.backend, timeout_ms)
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
// stream or NaN.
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

// shutdown closes all open streams and unloads the underlying audio library.
shutdown :: proc() {
	for i := 1; i < MAX_STREAMS; i += 1 {
		if g_slots[i].active {
			close(pack_handle(u16(i), g_slots[i].gen))
		}
	}
	backend_shutdown()
}
