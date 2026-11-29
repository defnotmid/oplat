package audio

// macOS CoreAudio playback backend built on Apple's Audio Queue Services
// (AudioToolbox/AudioQueue.h: AudioQueueNewOutput, AudioQueueAllocateBuffer,
// AudioQueueEnqueueBuffer, AudioQueueStart/Pause/Reset/Dispose) for push-based
// interleaved f32 playback at the caller's sample rate and channel count.

import "base:runtime"
import "core:mem"
import "core:sync"
import CF "core:sys/darwin/CoreFoundation"
import "core:time"
import AT "vendor:darwin/AudioToolbox"

@(private)
AUDIO_QUEUE_BUFFERS :: 3

@(private)
CoreAudio_State :: struct {
	queue:            AT.QueueRef,
	buffers:          [AUDIO_QUEUE_BUFFERS]AT.QueueBufferRef,
	ring:             []f32,
	cap_frames:       int,
	read_pos:         int,
	write_pos:        int,
	ring_frames:      int,
	in_flight_frames: int,
	period_frames:    int,
	channels:         u32,
	sample_rate:      u32,
	mu:               sync.Mutex,
	space_cond:       sync.Cond,
	drain_cond:       sync.Cond,
	paused:           bool,
	closing:          bool,
	suppress_enqueue: bool,
}

@(private)
Backend_Stream :: struct {
	state: ^CoreAudio_State,
}

@(private)
make_coreaudio_asbd :: proc(sample_rate, channels: u32) -> AT.StreamBasicDescription {
	bytes_per_frame := CF.UInt32(channels * size_of(f32))
	return AT.StreamBasicDescription{
		mSampleRate       = f64(sample_rate),
		mFormatID         = .LinearPCM,
		mFormatFlags      = .NativeFloatPacked,
		mBytesPerPacket   = bytes_per_frame,
		mFramesPerPacket  = 1,
		mBytesPerFrame    = bytes_per_frame,
		mChannelsPerFrame = CF.UInt32(channels),
		mBitsPerChannel   = 32,
	}
}

@(private)
coreaudio_fill_buffer :: proc(state: ^CoreAudio_State, buf: AT.QueueBufferRef) -> int {
	ch := int(state.channels)
	dst := ([^]f32)(buf.mAudioData)
	taken := min(state.ring_frames, state.period_frames)
	if taken > 0 {
		first := min(taken, state.cap_frames - state.read_pos)
		mem.copy(dst, &state.ring[state.read_pos * ch], first * ch * size_of(f32))
		if taken > first {
			mem.copy(&dst[first * ch], &state.ring[0], (taken - first) * ch * size_of(f32))
		}
		state.read_pos = (state.read_pos + taken) % state.cap_frames
		state.ring_frames -= taken
	}
	rem := state.period_frames - taken
	if rem > 0 {
		mem.zero(&dst[taken * ch], rem * ch * size_of(f32))
	}
	return taken
}

@(private)
coreaudio_output_cb :: proc "c" (inUserData: rawptr, inAQ: AT.QueueRef, inBuffer: AT.QueueBufferRef) {
	if inUserData == nil || inAQ == nil || inBuffer == nil {
		return
	}
	context = runtime.default_context()
	state := (^CoreAudio_State)(inUserData)

	sync.mutex_lock(&state.mu)
	prev_frames := int(uintptr(inBuffer.mUserData))
	state.in_flight_frames = max(state.in_flight_frames - prev_frames, 0)
	inBuffer.mUserData = nil

	if state.closing || state.suppress_enqueue {
		sync.cond_broadcast(&state.space_cond)
		sync.cond_broadcast(&state.drain_cond)
		sync.mutex_unlock(&state.mu)
		return
	}

	taken := coreaudio_fill_buffer(state, inBuffer)
	state.in_flight_frames += taken
	inBuffer.mUserData = rawptr(uintptr(taken))
	period_bytes := CF.UInt32(state.period_frames * int(state.channels) * size_of(f32))

	if taken > 0 {
		sync.cond_signal(&state.space_cond)
	}
	if state.ring_frames == 0 && state.in_flight_frames == 0 {
		sync.cond_broadcast(&state.drain_cond)
	}
	sync.mutex_unlock(&state.mu)

	inBuffer.mAudioDataByteSize = period_bytes
	_ = AT.QueueEnqueueBuffer(inAQ, inBuffer, 0, nil)
}

@(private)
backend_open :: proc(desc: Desc) -> (Backend_Stream, Error) {
	period_frames := clamp(int(desc.sample_rate) / 100, 256, 2048)
	req_frames := int((u64(desc.sample_rate) * u64(desc.buffer_ms)) / 1000)
	cap_frames := max(req_frames, period_frames * AUDIO_QUEUE_BUFFERS)

	state := new(CoreAudio_State)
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
	state.channels = desc.channels
	state.sample_rate = desc.sample_rate

	asbd := make_coreaudio_asbd(desc.sample_rate, desc.channels)
	if AT.QueueNewOutput(&asbd, coreaudio_output_cb, state, nil, nil, 0, &state.queue) != 0 || state.queue == nil {
		delete(state.ring)
		free(state)
		return {}, .Open_Failed
	}

	cleanup_queue :: proc(state: ^CoreAudio_State) {
		sync.mutex_lock(&state.mu)
		state.closing = true
		sync.mutex_unlock(&state.mu)
		_ = AT.QueueDispose(state.queue, true)
		delete(state.ring)
		free(state)
	}

	period_bytes := CF.UInt32(period_frames * int(desc.channels) * size_of(f32))
	for i := 0; i < AUDIO_QUEUE_BUFFERS; i += 1 {
		if AT.QueueAllocateBuffer(state.queue, period_bytes, &state.buffers[i]) != 0 || state.buffers[i] == nil {
			cleanup_queue(state)
			return {}, .Open_Failed
		}
		buf := state.buffers[i]
		mem.zero(buf.mAudioData, int(period_bytes))
		buf.mAudioDataByteSize = period_bytes
		buf.mUserData = nil
		if AT.QueueEnqueueBuffer(state.queue, buf, 0, nil) != 0 {
			cleanup_queue(state)
			return {}, .Open_Failed
		}
	}

	if AT.QueueStart(state.queue, nil) != 0 {
		cleanup_queue(state)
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

	if state.queue != nil {
		_ = AT.QueueDispose(state.queue, true)
	}
	delete(state.ring)
	free(state)
	b.state = nil
}

@(private)
backend_push :: proc(b: ^Backend_Stream, ch: u32, samples: []f32) -> (int, Error) {
	if b.state == nil {
		return 0, .Invalid_Stream
	}
	in_frames := len(samples) / int(ch)
	if in_frames == 0 {
		return 0, .None
	}

	state := b.state
	sync.mutex_lock(&state.mu)
	defer sync.mutex_unlock(&state.mu)
	if state.closing {
		return 0, .Invalid_Stream
	}

	free_frames := state.cap_frames - state.ring_frames
	to_write := min(in_frames, free_frames)
	if to_write <= 0 {
		return 0, .None
	}

	c := int(ch)
	first := min(to_write, state.cap_frames - state.write_pos)
	mem.copy(&state.ring[state.write_pos * c], raw_data(samples), first * c * size_of(f32))
	if to_write > first {
		mem.copy(&state.ring[0], &samples[first * c], (to_write - first) * c * size_of(f32))
	}
	state.write_pos = (state.write_pos + to_write) % state.cap_frames
	state.ring_frames += to_write
	return to_write, .None
}

@(private)
backend_wait :: proc(b: ^Backend_Stream, timeout_ms: i32) -> bool {
	if b.state == nil {
		return false
	}
	state := b.state
	sync.mutex_lock(&state.mu)
	defer sync.mutex_unlock(&state.mu)

	if state.closing {
		return false
	}
	if state.cap_frames - state.ring_frames > 0 {
		return true
	}
	if timeout_ms == 0 {
		return false
	}
	if timeout_ms < 0 {
		for !state.closing && state.cap_frames - state.ring_frames <= 0 {
			sync.cond_wait(&state.space_cond, &state.mu)
		}
		return !state.closing && (state.cap_frames - state.ring_frames > 0)
	}

	start := time.tick_now()
	limit := time.Duration(timeout_ms) * time.Millisecond
	for !state.closing && state.cap_frames - state.ring_frames <= 0 {
		elapsed := time.tick_since(start)
		if elapsed >= limit {
			break
		}
		_ = sync.cond_wait_with_timeout(&state.space_cond, &state.mu, limit - elapsed)
	}
	return !state.closing && (state.cap_frames - state.ring_frames > 0)
}

@(private)
backend_queued_frames :: proc(b: ^Backend_Stream) -> int {
	if b.state == nil {
		return 0
	}
	state := b.state
	sync.mutex_lock(&state.mu)
	defer sync.mutex_unlock(&state.mu)
	return state.ring_frames + state.in_flight_frames
}

@(private)
backend_clear :: proc(b: ^Backend_Stream) {
	if b.state == nil {
		return
	}
	state := b.state
	sync.mutex_lock(&state.mu)
	state.read_pos = 0
	state.write_pos = 0
	state.ring_frames = 0
	state.in_flight_frames = 0
	state.suppress_enqueue = true
	was_paused := state.paused
	sync.cond_broadcast(&state.space_cond)
	sync.cond_broadcast(&state.drain_cond)
	sync.mutex_unlock(&state.mu)

	_ = AT.QueueReset(state.queue)

	sync.mutex_lock(&state.mu)
	state.suppress_enqueue = false
	sync.mutex_unlock(&state.mu)

	period_bytes := CF.UInt32(state.period_frames * int(state.channels) * size_of(f32))
	for i := 0; i < AUDIO_QUEUE_BUFFERS; i += 1 {
		buf := state.buffers[i]
		if buf == nil {
			continue
		}
		mem.zero(buf.mAudioData, int(period_bytes))
		buf.mAudioDataByteSize = period_bytes
		buf.mUserData = nil
		_ = AT.QueueEnqueueBuffer(state.queue, buf, 0, nil)
	}
	if !was_paused {
		_ = AT.QueueStart(state.queue, nil)
	}
}

@(private)
backend_drain :: proc(b: ^Backend_Stream) {
	if b.state == nil {
		return
	}
	state := b.state
	sync.mutex_lock(&state.mu)
	defer sync.mutex_unlock(&state.mu)

	queued := state.ring_frames + state.in_flight_frames
	if queued <= 0 || state.paused || state.closing {
		return
	}
	queued_ms := i64(queued) * 1000 / max(i64(state.sample_rate), 1)
	max_wait := time.Duration(max(queued_ms * 2 + 500, 2000)) * time.Millisecond
	start := time.tick_now()
	for !state.closing && !state.paused && (state.ring_frames > 0 || state.in_flight_frames > 0) {
		if time.tick_since(start) >= max_wait {
			break
		}
		_ = sync.cond_wait_with_timeout(&state.drain_cond, &state.mu, 50 * time.Millisecond)
	}
}

@(private)
backend_set_paused :: proc(b: ^Backend_Stream, paused: bool) -> bool {
	if b.state == nil {
		return false
	}
	state := b.state
	status := AT.QueuePause(state.queue) if paused else AT.QueueStart(state.queue, nil)
	if status != 0 {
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
backend_shutdown :: proc() {}
