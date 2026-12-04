package audio

// Windows audio backend following Microsoft's Core Audio / WASAPI API
// (mmdeviceapi.h, audioclient.h, mmreg.h): shared mode, event-driven,
// f32 interleaved with AUTOCONVERTPCM | SRC_DEFAULT_QUALITY.

import "base:runtime"
import "core:dynlib"
import "core:mem"
import "core:sync"
import win "core:sys/windows"
import "core:thread"
import "core:time"

@(private)
E_RENDER :: u32(0)
@(private)
E_CONSOLE :: u32(0)
@(private)
AUDCLNT_SHAREMODE_SHARED :: u32(0)
@(private)
AUDCLNT_STREAMFLAGS_EVENTCALLBACK :: win.DWORD(0x00040000)
@(private)
AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY :: win.DWORD(0x08000000)
@(private)
AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM :: win.DWORD(0x80000000)
@(private)
AUDCLNT_BUFFERFLAGS_SILENT :: win.DWORD(0x2)
@(private)
RPC_E_CHANGED_MODE :: win.HRESULT(-2147417850) // 0x80010106
@(private)
WAVE_FORMAT_EXTENSIBLE :: u16(0xFFFE)

@(private)
CLSID_MMDeviceEnumerator := win.GUID{0xBCDE0395, 0xE52F, 0x467C, {0x8E, 0x3D, 0xC4, 0x57, 0x92, 0x91, 0x69, 0x2E}}
@(private)
IID_IMMDeviceEnumerator := win.GUID{0xA95664D2, 0x9614, 0x4F35, {0xA7, 0x46, 0xDE, 0x8D, 0xB6, 0x36, 0x17, 0xE6}}
@(private)
IID_IAudioClient := win.GUID{0x1CB9AD4C, 0xDBFA, 0x4C32, {0xB1, 0x78, 0xC2, 0xF5, 0x68, 0xA7, 0x03, 0xB2}}
@(private)
IID_IAudioRenderClient := win.GUID{0xF294ACFC, 0x3146, 0x4483, {0xA7, 0xBF, 0xAD, 0xDC, 0xA7, 0xC2, 0x60, 0xE2}}
@(private)
KSDATAFORMAT_SUBTYPE_IEEE_FLOAT := win.GUID{0x00000003, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71}}

@(private)
WAVEFORMATEX :: struct #packed {
	wFormatTag:      u16,
	nChannels:       u16,
	nSamplesPerSec:  u32,
	nAvgBytesPerSec: u32,
	nBlockAlign:     u16,
	wBitsPerSample:  u16,
	cbSize:          u16,
}

@(private)
WAVEFORMATEXTENSIBLE :: struct #packed {
	Format:              WAVEFORMATEX,
	wValidBitsPerSample: u16,
	dwChannelMask:       u32,
	SubFormat:           win.GUID,
}

#assert(size_of(WAVEFORMATEX) == 18)
#assert(size_of(WAVEFORMATEXTENSIBLE) == 40)

@(private)
IMMDevice :: struct #raw_union {
	#subtype IUnknown: win.IUnknown,
	using vtbl:        ^IMMDevice_VTable,
}

@(private)
IMMDevice_VTable :: struct {
	using _:           win.IUnknown_VTable,
	Activate:          proc "system" (this: ^IMMDevice, iid: win.REFIID, dwClsCtx: win.DWORD, pActivationParams: rawptr, ppInterface: ^rawptr) -> win.HRESULT,
	OpenPropertyStore: proc "system" (this: ^IMMDevice, stgmAccess: win.DWORD, ppProperties: ^rawptr) -> win.HRESULT,
	GetId:             proc "system" (this: ^IMMDevice, ppstrId: ^win.LPWSTR) -> win.HRESULT,
	GetState:          proc "system" (this: ^IMMDevice, pdwState: ^win.DWORD) -> win.HRESULT,
}

@(private)
IMMDeviceEnumerator :: struct #raw_union {
	#subtype IUnknown: win.IUnknown,
	using vtbl:        ^IMMDeviceEnumerator_VTable,
}

@(private)
IMMDeviceEnumerator_VTable :: struct {
	using _:                              win.IUnknown_VTable,
	EnumAudioEndpoints:                   proc "system" (this: ^IMMDeviceEnumerator, dataFlow: u32, dwStateMask: win.DWORD, ppDevices: ^rawptr) -> win.HRESULT,
	GetDefaultAudioEndpoint:              proc "system" (this: ^IMMDeviceEnumerator, dataFlow: u32, role: u32, ppEndpoint: ^^IMMDevice) -> win.HRESULT,
	GetDevice:                            proc "system" (this: ^IMMDeviceEnumerator, pwstrId: win.LPCWSTR, ppDevice: ^^IMMDevice) -> win.HRESULT,
	RegisterEndpointNotificationCallback: proc "system" (this: ^IMMDeviceEnumerator, pClient: rawptr) -> win.HRESULT,
	UnregisterEndpointNotificationCallback: proc "system" (this: ^IMMDeviceEnumerator, pClient: rawptr) -> win.HRESULT,
}

@(private)
IAudioClient :: struct #raw_union {
	#subtype IUnknown: win.IUnknown,
	using vtbl:        ^IAudioClient_VTable,
}

@(private)
IAudioClient_VTable :: struct {
	using _:           win.IUnknown_VTable,
	Initialize:        proc "system" (this: ^IAudioClient, ShareMode: u32, StreamFlags: win.DWORD, hnsBufferDuration: i64, hnsPeriodicity: i64, pFormat: ^WAVEFORMATEX, AudioSessionGuid: ^win.GUID) -> win.HRESULT,
	GetBufferSize:     proc "system" (this: ^IAudioClient, pNumBufferFrames: ^u32) -> win.HRESULT,
	GetStreamLatency:  proc "system" (this: ^IAudioClient, phnsLatency: ^i64) -> win.HRESULT,
	GetCurrentPadding: proc "system" (this: ^IAudioClient, pNumPaddingFrames: ^u32) -> win.HRESULT,
	IsFormatSupported: proc "system" (this: ^IAudioClient, ShareMode: u32, pFormat: ^WAVEFORMATEX, ppClosestMatch: ^^WAVEFORMATEX) -> win.HRESULT,
	GetMixFormat:      proc "system" (this: ^IAudioClient, ppDeviceFormat: ^^WAVEFORMATEX) -> win.HRESULT,
	GetDevicePeriod:   proc "system" (this: ^IAudioClient, phnsDefaultDevicePeriod: ^i64, phnsMinimumDevicePeriod: ^i64) -> win.HRESULT,
	Start:             proc "system" (this: ^IAudioClient) -> win.HRESULT,
	Stop:              proc "system" (this: ^IAudioClient) -> win.HRESULT,
	Reset:             proc "system" (this: ^IAudioClient) -> win.HRESULT,
	SetEventHandle:    proc "system" (this: ^IAudioClient, eventHandle: win.HANDLE) -> win.HRESULT,
	GetService:        proc "system" (this: ^IAudioClient, riid: win.REFIID, ppv: ^rawptr) -> win.HRESULT,
}

@(private)
IAudioRenderClient :: struct #raw_union {
	#subtype IUnknown: win.IUnknown,
	using vtbl:        ^IAudioRenderClient_VTable,
}

@(private)
IAudioRenderClient_VTable :: struct {
	using _:       win.IUnknown_VTable,
	GetBuffer:     proc "system" (this: ^IAudioRenderClient, NumFramesRequested: u32, ppData: ^[^]u8) -> win.HRESULT,
	ReleaseBuffer: proc "system" (this: ^IAudioRenderClient, NumFramesWritten: u32, dwFlags: win.DWORD) -> win.HRESULT,
}

@(private)
Avrt_Api :: struct {
	lib:                    dynlib.Library,
	tried:                  bool,
	loaded:                 bool,
	set_characteristics:    proc "system" (TaskName: win.LPCWSTR, TaskIndex: ^win.DWORD) -> win.HANDLE,
	revert_characteristics: proc "system" (AvrtHandle: win.HANDLE) -> win.BOOL,
}

@(private)
g_avrt_mu: sync.Mutex
@(private)
g_avrt: Avrt_Api

@(private)
ensure_avrt :: proc() -> bool {
	sync.mutex_lock(&g_avrt_mu)
	defer sync.mutex_unlock(&g_avrt_mu)
	if g_avrt.tried {
		return g_avrt.loaded
	}
	g_avrt.tried = true
	lib, ok := dynlib.load_library("avrt.dll")
	if !ok {
		return false
	}
	set_ptr, ok_set := dynlib.symbol_address(lib, "AvSetMmThreadCharacteristicsW")
	rev_ptr, ok_rev := dynlib.symbol_address(lib, "AvRevertMmThreadCharacteristics")
	if !ok_set || !ok_rev || set_ptr == nil || rev_ptr == nil {
		dynlib.unload_library(lib)
		return false
	}
	g_avrt.lib = lib
	g_avrt.set_characteristics = cast(proc "system" (win.LPCWSTR, ^win.DWORD) -> win.HANDLE)set_ptr
	g_avrt.revert_characteristics = cast(proc "system" (win.HANDLE) -> win.BOOL)rev_ptr
	g_avrt.loaded = true
	return true
}

@(private)
WASAPI_State :: struct {
	ring:                []f32,
	cap_frames:          int,
	read_pos:            int,
	write_pos:           int,
	ring_frames:         int,
	in_flight_frames:    int,
	sample_rate:         u32,
	channels:            u32,
	buffer_ms:           u32,
	last_latency_frames: int,
	last_padding:        int,
	underruns:           int,
	gain_target:         f32,
	gain_cur:            f32,
	mu:                  sync.Mutex,
	space_cond:          sync.Cond,
	drain_cond:          sync.Cond,
	init_cond:           sync.Cond,
	op_cond:             sync.Cond,
	init_done:           bool,
	init_err:            Error,
	paused:              bool,
	closing:             bool,
	failed:              bool,
	clear_req:           bool,
	pause_dirty:         bool,
	wake_event:          win.HANDLE,
	worker:              ^thread.Thread,
}

@(private)
Backend_Stream :: struct {
	state: ^WASAPI_State,
}

@(private)
wasapi_underruns :: proc(s: Stream) -> int {
	slot := resolve_slot(s)
	if slot == nil || slot.backend.state == nil {
		return 0
	}
	state := slot.backend.state
	sync.mutex_lock(&state.mu)
	defer sync.mutex_unlock(&state.mu)
	return state.underruns
}

@(private)
wasapi_last_padding :: proc(s: Stream) -> int {
	slot := resolve_slot(s)
	if slot == nil || slot.backend.state == nil {
		return 0
	}
	state := slot.backend.state
	sync.mutex_lock(&state.mu)
	defer sync.mutex_unlock(&state.mu)
	return state.last_padding
}

@(private)
hns_to_frames :: proc "contextless" (hns: i64, sample_rate: u32) -> int {
	if hns <= 0 || sample_rate == 0 {
		return 0
	}
	return int((i128(hns) * i128(sample_rate) + 5_000_000) / 10_000_000)
}

// wasapi_fill_buffer reads up to want_frames from state.ring into dst with
// the 5 ms gain ramp, zero-padding any tail. Caller holds state.mu.
@(private)
wasapi_fill_buffer :: proc(state: ^WASAPI_State, dst: [^]f32, want_frames: int) -> int {
	return ring_take_scaled(
		dst,
		state.ring,
		state.cap_frames,
		&state.read_pos,
		&state.ring_frames,
		int(state.channels),
		want_frames,
		state.sample_rate,
		&state.gain_cur,
		state.gain_target,
	)
}

@(private)
make_wave_format :: proc(sample_rate, ch: u32) -> WAVEFORMATEXTENSIBLE {
	block_align := u16(ch * 4)
	mask: u32
	switch ch {
	case 1: mask = 0x4 // SPEAKER_FRONT_CENTER
	case 2: mask = 0x3 // SPEAKER_FRONT_LEFT | SPEAKER_FRONT_RIGHT
	case 4: mask = 0x33
	case 6: mask = 0x3F
	case 8: mask = 0x63F
	case:   mask = (u32(1) << ch) - 1
	}
	return WAVEFORMATEXTENSIBLE{
		Format = {
			wFormatTag      = WAVE_FORMAT_EXTENSIBLE,
			nChannels       = u16(ch),
			nSamplesPerSec  = sample_rate,
			nAvgBytesPerSec = sample_rate * u32(block_align),
			nBlockAlign     = block_align,
			wBitsPerSample  = 32,
			cbSize          = 22,
		},
		wValidBitsPerSample = 32,
		dwChannelMask       = mask,
		SubFormat           = KSDATAFORMAT_SUBTYPE_IEEE_FLOAT,
	}
}

@(private)
wasapi_finish_init :: proc(state: ^WASAPI_State, err: Error) {
	sync.mutex_lock(&state.mu)
	state.init_err = err
	state.init_done = true
	if err != .None {
		state.failed = true
	}
	sync.cond_broadcast(&state.init_cond)
	sync.mutex_unlock(&state.mu)
}

@(private)
wasapi_thread_proc :: proc(data: rawptr) {
	if data == nil {
		return
	}
	context = runtime.default_context()
	state := (^WASAPI_State)(data)

	mmcss_handle: win.HANDLE
	if ensure_avrt() {
		task_index: win.DWORD
		mmcss_handle = g_avrt.set_characteristics(win.L("Pro Audio"), &task_index)
	}
	if mmcss_handle == nil {
		_ = win.SetThreadPriority(win.GetCurrentThread(), win.THREAD_PRIORITY_TIME_CRITICAL)
	}
	defer if mmcss_handle != nil {
		_ = g_avrt.revert_characteristics(mmcss_handle)
	}

	hr := win.CoInitializeEx(nil, .MULTITHREADED)
	co_init := false
	if hr >= 0 {
		co_init = true
	} else if hr != RPC_E_CHANGED_MODE {
		wasapi_finish_init(state, .Open_Failed)
		return
	}
	defer if co_init {
		win.CoUninitialize()
	}

	enumerator: ^IMMDeviceEnumerator
	hr = win.CoCreateInstance(&CLSID_MMDeviceEnumerator, nil, win.CLSCTX_ALL, &IID_IMMDeviceEnumerator, (^rawptr)(&enumerator))
	if hr < 0 || enumerator == nil {
		wasapi_finish_init(state, .Open_Failed)
		return
	}
	defer enumerator->Release()

	device: ^IMMDevice
	hr = enumerator->GetDefaultAudioEndpoint(E_RENDER, E_CONSOLE, &device)
	if hr < 0 || device == nil {
		wasapi_finish_init(state, .Open_Failed)
		return
	}
	defer device->Release()

	client: ^IAudioClient
	hr = device->Activate(&IID_IAudioClient, win.CLSCTX_ALL, nil, (^rawptr)(&client))
	if hr < 0 || client == nil {
		wasapi_finish_init(state, .Open_Failed)
		return
	}
	defer client->Release()

	default_period, min_period: i64
	if client->GetDevicePeriod(&default_period, &min_period) < 0 || default_period <= 0 {
		default_period = 100_000 // 10 ms fallback
	}
	// Keep 4 engine periods in the WASAPI endpoint buffer (capped at buffer_ms,
	// minimum 2 periods) so bursty endpoints don't underrun between wakes.
	hns_buf := max(default_period * 2, min(default_period * 4, i64(state.buffer_ms) * 10_000))

	wfx := make_wave_format(state.sample_rate, state.channels)
	flags := AUDCLNT_STREAMFLAGS_EVENTCALLBACK | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY
	hr = client->Initialize(AUDCLNT_SHAREMODE_SHARED, flags, hns_buf, 0, &wfx.Format, nil)
	if hr < 0 {
		wasapi_finish_init(state, .Open_Failed)
		return
	}

	buf_frames: u32
	hr = client->GetBufferSize(&buf_frames)
	if hr < 0 || buf_frames == 0 {
		wasapi_finish_init(state, .Open_Failed)
		return
	}

	audio_event := win.CreateEventW(nil, false, false, nil)
	if audio_event == nil {
		wasapi_finish_init(state, .Open_Failed)
		return
	}
	defer win.CloseHandle(audio_event)

	hr = client->SetEventHandle(audio_event)
	if hr < 0 {
		wasapi_finish_init(state, .Open_Failed)
		return
	}

	render: ^IAudioRenderClient
	hr = client->GetService(&IID_IAudioRenderClient, (^rawptr)(&render))
	if hr < 0 || render == nil {
		wasapi_finish_init(state, .Open_Failed)
		return
	}
	defer render->Release()

	hns_lat: i64
	if client->GetStreamLatency(&hns_lat) >= 0 && hns_lat > 0 {
		sync.mutex_lock(&state.mu)
		state.last_latency_frames = hns_to_frames(hns_lat, state.sample_rate)
		sync.mutex_unlock(&state.mu)
	}

	hr = client->Start()
	if hr < 0 {
		wasapi_finish_init(state, .Open_Failed)
		return
	}
	defer _ = client->Stop()

	wasapi_finish_init(state, .None)

	handles := [2]win.HANDLE{audio_event, state.wake_event}
	prev_padding := 0
	had_fill := false
	for {
		sync.mutex_lock(&state.mu)
		closing := state.closing
		do_clear := state.clear_req
		do_pause := state.pause_dirty
		paused := state.paused
		failed := state.failed
		sync.mutex_unlock(&state.mu)

		if closing {
			break
		}
		if do_clear {
			_ = client->Stop()
			_ = client->Reset()
			if !paused {
				_ = client->Start()
			}
			prev_padding = 0
			had_fill = false
			sync.mutex_lock(&state.mu)
			state.in_flight_frames = 0
			state.clear_req = false
			sync.cond_broadcast(&state.op_cond)
			sync.cond_broadcast(&state.drain_cond)
			sync.mutex_unlock(&state.mu)
		}
		if do_pause {
			_ = client->Stop() if paused else client->Start()
			sync.mutex_lock(&state.mu)
			if paused && state.in_flight_frames == 0 {
				had_fill = false
			}
			state.pause_dirty = false
			sync.cond_broadcast(&state.op_cond)
			sync.cond_broadcast(&state.drain_cond)
			sync.mutex_unlock(&state.mu)
		}

		if !paused && !failed {
			padding: u32
			if client->GetCurrentPadding(&padding) < 0 {
				sync.mutex_lock(&state.mu)
				state.failed = true
				sync.cond_broadcast(&state.space_cond)
				sync.cond_broadcast(&state.drain_cond)
				sync.cond_broadcast(&state.op_cond)
				sync.mutex_unlock(&state.mu)
				break
			}
			consumed := max(prev_padding - int(padding), 0)
			avail := int(buf_frames) - int(padding)

			sync.mutex_lock(&state.mu)
			state.last_padding = int(padding)
			state.in_flight_frames = max(state.in_flight_frames - consumed, 0)
			ring_avail := state.ring_frames
			if ring_avail == 0 && state.in_flight_frames == 0 {
				had_fill = false
			}
			if had_fill && padding == 0 && ring_avail > 0 {
				state.underruns += 1
			}
			sync.mutex_unlock(&state.mu)

			want := min(avail, ring_avail)
			more := false
			if want > 0 {
				data_ptr: [^]u8
				if render->GetBuffer(u32(want), &data_ptr) < 0 || data_ptr == nil {
					sync.mutex_lock(&state.mu)
					state.failed = true
					sync.cond_broadcast(&state.space_cond)
					sync.cond_broadcast(&state.drain_cond)
					sync.cond_broadcast(&state.op_cond)
					sync.mutex_unlock(&state.mu)
					break
				}
				sync.mutex_lock(&state.mu)
				taken := wasapi_fill_buffer(state, ([^]f32)(data_ptr), want)
				// Pushed while this fill ran, with room left in the device:
				// a push wakes the thread only for an empty ring, so this
				// goes round again instead of waiting a period, as when a
				// stream starts on a few small pushes.
				more = state.ring_frames > 0 && want < avail
				if taken > 0 {
					had_fill = true
					state.in_flight_frames += taken
					sync.cond_broadcast(&state.space_cond)
				}
				if state.ring_frames == 0 && state.in_flight_frames == 0 {
					sync.cond_broadcast(&state.drain_cond)
				}
				sync.mutex_unlock(&state.mu)

				buf_flags := AUDCLNT_BUFFERFLAGS_SILENT if taken == 0 else win.DWORD(0)
				if render->ReleaseBuffer(u32(want), buf_flags) < 0 {
					sync.mutex_lock(&state.mu)
					state.failed = true
					sync.cond_broadcast(&state.space_cond)
					sync.cond_broadcast(&state.drain_cond)
					sync.cond_broadcast(&state.op_cond)
					sync.mutex_unlock(&state.mu)
					break
				}
				prev_padding = int(padding) + want
				if more {
					continue
				}
			} else {
				prev_padding = int(padding)
				sync.mutex_lock(&state.mu)
				if state.ring_frames == 0 && state.in_flight_frames == 0 {
					sync.cond_broadcast(&state.drain_cond)
				}
				sync.mutex_unlock(&state.mu)
			}
		}

		_ = win.WaitForMultipleObjects(2, &handles[0], false, 50)
	}
}

@(private)
backend_open :: proc(desc: Desc) -> (Backend_Stream, Error) {
	req_frames := int((u64(desc.sample_rate) * u64(desc.buffer_ms)) / 1000)
	cap_frames := max(req_frames, 256)

	state := new(WASAPI_State)
	if state == nil {
		return {}, .Open_Failed
	}
	state.ring = make([]f32, cap_frames * int(desc.channels))
	if state.ring == nil {
		free(state)
		return {}, .Open_Failed
	}
	state.cap_frames = cap_frames
	state.sample_rate = desc.sample_rate
	state.channels = desc.channels
	state.buffer_ms = desc.buffer_ms
	state.gain_target = 1.0
	state.gain_cur = 1.0
	state.wake_event = win.CreateEventW(nil, false, false, nil)
	if state.wake_event == nil {
		delete(state.ring)
		free(state)
		return {}, .Open_Failed
	}

	state.worker = thread.create_and_start_with_data(state, wasapi_thread_proc)
	if state.worker == nil {
		win.CloseHandle(state.wake_event)
		delete(state.ring)
		free(state)
		return {}, .Open_Failed
	}

	sync.mutex_lock(&state.mu)
	for !state.init_done {
		sync.cond_wait(&state.init_cond, &state.mu)
	}
	init_err := state.init_err
	sync.mutex_unlock(&state.mu)

	if init_err != .None {
		b := Backend_Stream{state = state}
		backend_close(&b)
		return {}, init_err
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
	sync.cond_broadcast(&state.op_cond)
	sync.mutex_unlock(&state.mu)
	if state.wake_event != nil {
		_ = win.SetEvent(state.wake_event)
	}
	if state.worker != nil {
		thread.join(state.worker)
		thread.destroy(state.worker)
		state.worker = nil
	}
	if state.wake_event != nil {
		win.CloseHandle(state.wake_event)
		state.wake_event = nil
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
	if in_frames <= 0 {
		return 0, .None
	}

	state := b.state
	sync.mutex_lock(&state.mu)
	if state.closing || state.failed {
		sync.mutex_unlock(&state.mu)
		return 0, .Write_Failed
	}

	prev_ring := state.ring_frames
	free_frames := state.cap_frames - prev_ring
	to_write := min(in_frames, free_frames)
	if to_write <= 0 {
		sync.mutex_unlock(&state.mu)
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
	wake := prev_ring == 0 && !state.paused
	sync.mutex_unlock(&state.mu)

	if wake && state.wake_event != nil {
		_ = win.SetEvent(state.wake_event)
	}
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
	if b.state == nil {
		return 0
	}
	state := b.state
	sync.mutex_lock(&state.mu)
	defer sync.mutex_unlock(&state.mu)
	return max(state.ring_frames + state.in_flight_frames, 0)
}

@(private)
backend_latency_frames :: proc(b: ^Backend_Stream) -> int {
	if b.state == nil {
		return 0
	}
	state := b.state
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
	if b.state == nil {
		return
	}
	state := b.state
	sync.mutex_lock(&state.mu)
	state.read_pos = 0
	state.write_pos = 0
	state.ring_frames = 0
	state.in_flight_frames = 0
	state.clear_req = true
	sync.cond_broadcast(&state.space_cond)
	sync.cond_broadcast(&state.drain_cond)
	sync.mutex_unlock(&state.mu)

	if state.wake_event != nil {
		_ = win.SetEvent(state.wake_event)
	}

	sync.mutex_lock(&state.mu)
	defer sync.mutex_unlock(&state.mu)
	start := time.tick_now()
	for !state.closing && !state.failed && state.clear_req {
		elapsed := time.tick_since(start)
		if elapsed >= 200 * time.Millisecond {
			break
		}
		_ = sync.cond_wait_with_timeout(&state.op_cond, &state.mu, 200 * time.Millisecond - elapsed)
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
	if state.closing || state.failed || state.paused {
		return
	}
	queued := state.ring_frames + state.in_flight_frames
	if queued <= 0 {
		return
	}
	queued_ms := i64(queued) * 1000 / max(i64(state.sample_rate), 1)
	max_wait := time.Duration(max(queued_ms * 2 + 500, 2000)) * time.Millisecond
	start := time.tick_now()
	for !state.closing && !state.failed && !state.paused && (state.ring_frames > 0 || state.in_flight_frames > 0) {
		elapsed := time.tick_since(start)
		if elapsed >= max_wait {
			break
		}
		_ = sync.cond_wait_with_timeout(&state.drain_cond, &state.mu, min(50 * time.Millisecond, max_wait - elapsed))
	}
}

@(private)
backend_set_paused :: proc(b: ^Backend_Stream, paused: bool) -> bool {
	if b.state == nil {
		return false
	}
	state := b.state
	sync.mutex_lock(&state.mu)
	if state.closing || state.failed {
		sync.mutex_unlock(&state.mu)
		return false
	}
	state.paused = paused
	state.pause_dirty = true
	sync.cond_broadcast(&state.drain_cond)
	sync.mutex_unlock(&state.mu)

	if state.wake_event != nil {
		_ = win.SetEvent(state.wake_event)
	}

	sync.mutex_lock(&state.mu)
	defer sync.mutex_unlock(&state.mu)
	start := time.tick_now()
	for !state.closing && !state.failed && state.pause_dirty {
		elapsed := time.tick_since(start)
		if elapsed >= 200 * time.Millisecond {
			break
		}
		_ = sync.cond_wait_with_timeout(&state.op_cond, &state.mu, 200 * time.Millisecond - elapsed)
	}
	return !state.failed
}

@(private)
backend_shutdown :: proc() {
	sync.mutex_lock(&g_avrt_mu)
	defer sync.mutex_unlock(&g_avrt_mu)
	if g_avrt.loaded && g_avrt.lib != nil {
		dynlib.unload_library(g_avrt.lib)
	}
	g_avrt = {}
}
