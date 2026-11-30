package audio

// Windows audio backend following Microsoft's Core Audio / WASAPI API
// (mmdeviceapi.h, audioclient.h, mmreg.h): shared mode, event-driven,
// f32 interleaved with AUTOCONVERTPCM | SRC_DEFAULT_QUALITY.

import "core:mem"
import win "core:sys/windows"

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
IID_IAudioStreamVolume := win.GUID{0x93014887, 0x242D, 0x4068, {0x8A, 0x15, 0xCF, 0x5E, 0x93, 0xB9, 0x0F, 0xE3}}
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
IAudioStreamVolume :: struct #raw_union {
	#subtype IUnknown: win.IUnknown,
	using vtbl:        ^IAudioStreamVolume_VTable,
}

@(private)
IAudioStreamVolume_VTable :: struct {
	using _:          win.IUnknown_VTable,
	GetChannelCount:  proc "system" (this: ^IAudioStreamVolume, pdwCount: ^u32) -> win.HRESULT,
	SetChannelVolume: proc "system" (this: ^IAudioStreamVolume, dwIndex: u32, fLevel: f32) -> win.HRESULT,
	GetChannelVolume: proc "system" (this: ^IAudioStreamVolume, dwIndex: u32, pfLevel: ^f32) -> win.HRESULT,
	SetAllVolumes:    proc "system" (this: ^IAudioStreamVolume, dwCount: u32, pfVolumes: ^f32) -> win.HRESULT,
	GetAllVolumes:    proc "system" (this: ^IAudioStreamVolume, dwCount: u32, pfVolumes: ^f32) -> win.HRESULT,
}

@(private)
Backend_Stream :: struct {
	client:         ^IAudioClient,
	render:         ^IAudioRenderClient,
	stream_vol:     ^IAudioStreamVolume,
	event:          win.HANDLE,
	buffer_frames:  u32,
	sample_rate:    u32,
	vol:            f32,
	paused:         bool,
	co_initialized: bool,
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
backend_open :: proc(desc: Desc) -> (Backend_Stream, Error) {
	hr := win.CoInitializeEx(nil, .MULTITHREADED)
	co_init := false
	if hr >= 0 {
		co_init = true
	} else if hr != RPC_E_CHANGED_MODE {
		return {}, .Open_Failed
	}

	succeeded := false
	defer if !succeeded && co_init {
		win.CoUninitialize()
	}

	enumerator: ^IMMDeviceEnumerator
	hr = win.CoCreateInstance(&CLSID_MMDeviceEnumerator, nil, win.CLSCTX_ALL, &IID_IMMDeviceEnumerator, (^rawptr)(&enumerator))
	if hr < 0 || enumerator == nil {
		return {}, .Open_Failed
	}
	defer enumerator->Release()

	device: ^IMMDevice
	hr = enumerator->GetDefaultAudioEndpoint(E_RENDER, E_CONSOLE, &device)
	if hr < 0 || device == nil {
		return {}, .Open_Failed
	}
	defer device->Release()

	client: ^IAudioClient
	hr = device->Activate(&IID_IAudioClient, win.CLSCTX_ALL, nil, (^rawptr)(&client))
	if hr < 0 || client == nil {
		return {}, .Open_Failed
	}
	defer if !succeeded {
		client->Release()
	}

	wfx := make_wave_format(desc.sample_rate, desc.channels)
	flags := AUDCLNT_STREAMFLAGS_EVENTCALLBACK | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY
	duration_100ns := i64(desc.buffer_ms) * 10_000
	hr = client->Initialize(AUDCLNT_SHAREMODE_SHARED, flags, duration_100ns, 0, &wfx.Format, nil)
	if hr < 0 {
		return {}, .Open_Failed
	}

	buf_frames: u32
	hr = client->GetBufferSize(&buf_frames)
	if hr < 0 || buf_frames == 0 {
		return {}, .Open_Failed
	}

	ev := win.CreateEventW(nil, false, false, nil)
	if ev == nil {
		return {}, .Open_Failed
	}
	defer if !succeeded {
		win.CloseHandle(ev)
	}

	hr = client->SetEventHandle(ev)
	if hr < 0 {
		return {}, .Open_Failed
	}

	render: ^IAudioRenderClient
	hr = client->GetService(&IID_IAudioRenderClient, (^rawptr)(&render))
	if hr < 0 || render == nil {
		return {}, .Open_Failed
	}
	defer if !succeeded {
		render->Release()
	}

	stream_vol: ^IAudioStreamVolume
	hr = client->GetService(&IID_IAudioStreamVolume, (^rawptr)(&stream_vol))
	if hr < 0 || stream_vol == nil {
		return {}, .Open_Failed
	}
	defer if !succeeded {
		stream_vol->Release()
	}

	hr = client->Start()
	if hr < 0 {
		return {}, .Open_Failed
	}

	succeeded = true
	return Backend_Stream{
		client         = client,
		render         = render,
		stream_vol     = stream_vol,
		event          = ev,
		buffer_frames  = buf_frames,
		sample_rate    = desc.sample_rate,
		vol            = 1.0,
		paused         = false,
		co_initialized = co_init,
	}, .None
}

@(private)
backend_close :: proc(b: ^Backend_Stream) {
	if b.client != nil {
		_ = b.client->Stop()
	}
	if b.stream_vol != nil {
		b.stream_vol->Release()
	}
	if b.render != nil {
		b.render->Release()
	}
	if b.client != nil {
		b.client->Release()
	}
	if b.event != nil {
		win.CloseHandle(b.event)
	}
	if b.co_initialized {
		win.CoUninitialize()
	}
	b^ = {}
}

@(private)
backend_push :: proc(b: ^Backend_Stream, ch: u32, samples: []f32) -> (int, Error) {
	if b.client == nil || b.render == nil {
		return 0, .Invalid_Stream
	}
	frames := len(samples) / int(ch)
	if frames <= 0 {
		return 0, .None
	}

	padding: u32
	hr := b.client->GetCurrentPadding(&padding)
	if hr < 0 {
		return 0, .Write_Failed
	}
	avail := int(b.buffer_frames) - int(padding)
	if avail <= 0 {
		return 0, .None
	}

	to_write := min(frames, avail)
	data: [^]u8
	hr = b.render->GetBuffer(u32(to_write), &data)
	if hr < 0 || data == nil {
		return 0, .Write_Failed
	}

	byte_count := to_write * int(ch) * size_of(f32)
	mem.copy(data, raw_data(samples), byte_count)
	hr = b.render->ReleaseBuffer(u32(to_write), 0)
	if hr < 0 {
		return 0, .Write_Failed
	}
	return to_write, .None
}

@(private)
backend_wait :: proc(b: ^Backend_Stream, timeout_ms: i32) -> bool {
	if b.event == nil {
		return false
	}
	ms := win.INFINITE if timeout_ms < 0 else win.DWORD(timeout_ms)
	return win.WaitForSingleObject(b.event, ms) == win.WAIT_OBJECT_0
}

@(private)
backend_queued_frames :: proc(b: ^Backend_Stream) -> int {
	if b.client == nil {
		return 0
	}
	padding: u32
	if b.client->GetCurrentPadding(&padding) < 0 {
		return 0
	}
	return int(padding)
}

@(private)
backend_latency_frames :: proc(b: ^Backend_Stream) -> int {
	if b.client == nil || b.sample_rate == 0 {
		return 0
	}
	hns_latency: i64
	if b.client->GetStreamLatency(&hns_latency) < 0 || hns_latency <= 0 {
		return 0
	}
	return int((i128(hns_latency) * i128(b.sample_rate) + 5_000_000) / 10_000_000)
}

@(private)
backend_set_volume :: proc(b: ^Backend_Stream, gain: f32) -> bool {
	if b.stream_vol == nil {
		return false
	}
	count: u32
	if b.stream_vol->GetChannelCount(&count) < 0 || count == 0 || count > 8 {
		return false
	}
	vols: [8]f32
	for i := u32(0); i < count; i += 1 {
		vols[i] = gain
	}
	if b.stream_vol->SetAllVolumes(count, &vols[0]) < 0 {
		return false
	}
	b.vol = gain
	return true
}

@(private)
backend_volume :: proc(b: ^Backend_Stream) -> f32 {
	if b.client == nil {
		return 0
	}
	return b.vol
}

@(private)
backend_clear :: proc(b: ^Backend_Stream) {
	if b.client == nil {
		return
	}
	_ = b.client->Stop()
	_ = b.client->Reset()
	if !b.paused {
		_ = b.client->Start()
	}
}

@(private)
backend_drain :: proc(b: ^Backend_Stream) {
	if b.client == nil || b.paused {
		return
	}
	prev_pad := u32(0)
	stalled := 0
	for i := 0; i < 200; i += 1 {
		pad: u32
		if b.client->GetCurrentPadding(&pad) < 0 || pad == 0 {
			break
		}
		if i > 0 && pad >= prev_pad {
			stalled += 1
			if stalled >= 5 {
				break
			}
		} else {
			stalled = 0
		}
		prev_pad = pad
		if b.event != nil {
			_ = win.WaitForSingleObject(b.event, 50)
		}
	}
}

@(private)
backend_set_paused :: proc(b: ^Backend_Stream, paused: bool) -> bool {
	if b.client == nil {
		return false
	}
	hr := b.client->Stop() if paused else b.client->Start()
	if hr < 0 {
		return false
	}
	b.paused = paused
	return true
}

@(private)
backend_shutdown :: proc() {}
