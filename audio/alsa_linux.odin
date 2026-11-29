package audio

// Linux audio backend following the ALSA PCM C API (<alsa/pcm.h>),
// loaded at run time via core:dynlib.

import "core:c"
import "core:dynlib"

@(private)
SND_PCM_STREAM_PLAYBACK :: c.int(0)
@(private)
SND_PCM_NONBLOCK :: c.int(1)
@(private)
SND_PCM_ACCESS_RW_INTERLEAVED :: c.int(3)
@(private)
SND_PCM_FORMAT_FLOAT_LE :: c.int(14)
@(private)
LINUX_EAGAIN :: c.long(-11)

@(private)
Alsa_Api :: struct {
	lib:                dynlib.Library,
	loaded:             bool,
	snd_pcm_open:       proc "c" (pcm: ^rawptr, name: cstring, stream: c.int, mode: c.int) -> c.int,
	snd_pcm_close:      proc "c" (pcm: rawptr) -> c.int,
	snd_pcm_set_params: proc "c" (pcm: rawptr, format: c.int, access: c.int, channels: c.uint, rate: c.uint, soft_resample: c.int, latency: c.uint) -> c.int,
	snd_pcm_writei:     proc "c" (pcm: rawptr, buffer: rawptr, size: c.ulong) -> c.long,
	snd_pcm_recover:    proc "c" (pcm: rawptr, err: c.int, silent: c.int) -> c.int,
	snd_pcm_delay:      proc "c" (pcm: rawptr, delayp: ^c.long) -> c.int,
	snd_pcm_drop:       proc "c" (pcm: rawptr) -> c.int,
	snd_pcm_drain:      proc "c" (pcm: rawptr) -> c.int,
	snd_pcm_prepare:    proc "c" (pcm: rawptr) -> c.int,
	snd_pcm_pause:      proc "c" (pcm: rawptr, enable: c.int) -> c.int,
	snd_pcm_wait:       proc "c" (pcm: rawptr, timeout: c.int) -> c.int,
	snd_pcm_nonblock:   proc "c" (pcm: rawptr, nonblock: c.int) -> c.int,
}

@(private)
g_alsa: Alsa_Api

@(private)
Backend_Stream :: struct {
	pcm: rawptr,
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
ensure_alsa :: proc() -> bool {
	if g_alsa.loaded {
		return true
	}
	lib, ok := dynlib.load_library("libasound.so.2")
	if !ok {
		lib, ok = dynlib.load_library("libasound.so")
	}
	if !ok {
		return false
	}

	all_ok := true
	all_ok &= load_sym(lib, &g_alsa.snd_pcm_open, "snd_pcm_open")
	all_ok &= load_sym(lib, &g_alsa.snd_pcm_close, "snd_pcm_close")
	all_ok &= load_sym(lib, &g_alsa.snd_pcm_set_params, "snd_pcm_set_params")
	all_ok &= load_sym(lib, &g_alsa.snd_pcm_writei, "snd_pcm_writei")
	all_ok &= load_sym(lib, &g_alsa.snd_pcm_recover, "snd_pcm_recover")
	all_ok &= load_sym(lib, &g_alsa.snd_pcm_delay, "snd_pcm_delay")
	all_ok &= load_sym(lib, &g_alsa.snd_pcm_drop, "snd_pcm_drop")
	all_ok &= load_sym(lib, &g_alsa.snd_pcm_drain, "snd_pcm_drain")
	all_ok &= load_sym(lib, &g_alsa.snd_pcm_prepare, "snd_pcm_prepare")
	all_ok &= load_sym(lib, &g_alsa.snd_pcm_pause, "snd_pcm_pause")
	all_ok &= load_sym(lib, &g_alsa.snd_pcm_wait, "snd_pcm_wait")
	all_ok &= load_sym(lib, &g_alsa.snd_pcm_nonblock, "snd_pcm_nonblock")
	if !all_ok {
		dynlib.unload_library(lib)
		g_alsa = {}
		return false
	}

	g_alsa.lib = lib
	g_alsa.loaded = true
	return true
}

@(private)
backend_open :: proc(desc: Desc) -> (Backend_Stream, Error) {
	if !ensure_alsa() {
		return {}, .Library_Missing
	}

	pcm: rawptr
	rc := g_alsa.snd_pcm_open(&pcm, "default", SND_PCM_STREAM_PLAYBACK, SND_PCM_NONBLOCK)
	if rc < 0 || pcm == nil {
		return {}, .Open_Failed
	}

	latency_us := c.uint(desc.buffer_ms) * 1000
	rc = g_alsa.snd_pcm_set_params(
		pcm,
		SND_PCM_FORMAT_FLOAT_LE,
		SND_PCM_ACCESS_RW_INTERLEAVED,
		c.uint(desc.channels),
		c.uint(desc.sample_rate),
		1,
		latency_us,
	)
	if rc < 0 {
		g_alsa.snd_pcm_close(pcm)
		return {}, .Open_Failed
	}

	return Backend_Stream{pcm = pcm}, .None
}

@(private)
backend_close :: proc(b: ^Backend_Stream) {
	if b.pcm != nil && g_alsa.loaded {
		g_alsa.snd_pcm_drop(b.pcm)
		g_alsa.snd_pcm_close(b.pcm)
	}
	b.pcm = nil
}

@(private)
backend_push :: proc(b: ^Backend_Stream, ch: u32, samples: []f32) -> (int, Error) {
	if b.pcm == nil || !g_alsa.loaded {
		return 0, .Invalid_Stream
	}
	frames := len(samples) / int(ch)
	if frames <= 0 {
		return 0, .None
	}

	n := g_alsa.snd_pcm_writei(b.pcm, raw_data(samples), c.ulong(frames))
	if n == LINUX_EAGAIN {
		return 0, .None
	}
	if n < 0 {
		rec := g_alsa.snd_pcm_recover(b.pcm, c.int(n), 1)
		if rec < 0 {
			return 0, .Write_Failed
		}
		n = g_alsa.snd_pcm_writei(b.pcm, raw_data(samples), c.ulong(frames))
		if n == LINUX_EAGAIN {
			return 0, .None
		}
		if n < 0 {
			return 0, .Write_Failed
		}
	}
	return int(n), .None
}

@(private)
backend_wait :: proc(b: ^Backend_Stream, timeout_ms: i32) -> bool {
	if b.pcm == nil || !g_alsa.loaded {
		return false
	}
	return g_alsa.snd_pcm_wait(b.pcm, c.int(timeout_ms)) > 0
}

@(private)
backend_queued_frames :: proc(b: ^Backend_Stream) -> int {
	if b.pcm == nil || !g_alsa.loaded {
		return 0
	}
	delay: c.long
	rc := g_alsa.snd_pcm_delay(b.pcm, &delay)
	if rc == 0 && delay > 0 {
		return int(delay)
	}
	return 0
}

@(private)
backend_clear :: proc(b: ^Backend_Stream) {
	if b.pcm == nil || !g_alsa.loaded {
		return
	}
	g_alsa.snd_pcm_drop(b.pcm)
	g_alsa.snd_pcm_prepare(b.pcm)
}

@(private)
backend_drain :: proc(b: ^Backend_Stream) {
	if b.pcm == nil || !g_alsa.loaded {
		return
	}
	// snd_pcm_drain returns immediately on non-blocking streams unless switched temporarily.
	g_alsa.snd_pcm_nonblock(b.pcm, 0)
	g_alsa.snd_pcm_drain(b.pcm)
	g_alsa.snd_pcm_nonblock(b.pcm, 1)
	g_alsa.snd_pcm_prepare(b.pcm)
}

@(private)
backend_set_paused :: proc(b: ^Backend_Stream, paused: bool) -> bool {
	if b.pcm == nil || !g_alsa.loaded {
		return false
	}
	return g_alsa.snd_pcm_pause(b.pcm, paused ? 1 : 0) == 0
}

@(private)
backend_shutdown :: proc() {
	if g_alsa.loaded && g_alsa.lib != nil {
		dynlib.unload_library(g_alsa.lib)
	}
	g_alsa = {}
}
