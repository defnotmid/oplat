package main

import "core:fmt"
import "core:math"
import "core:time"
import audio "../../audio"

main :: proc() {
	SAMPLE_RATE :: 48000
	CHANNELS :: 2
	DURATION_S :: 0.5
	FREQ_HZ :: 440.0
	TOTAL_FRAMES :: int(SAMPLE_RATE * DURATION_S)
	FADE_FRAMES :: SAMPLE_RATE / 100 // 10 ms fade-in/out

	stream, err := audio.open({
		sample_rate = SAMPLE_RATE,
		channels    = CHANNELS,
		buffer_ms   = 80,
	})
	if err != .None {
		fmt.eprintfln("audio.open failed: %v", err)
		return
	}
	defer audio.shutdown()

	buf: [512 * CHANNELS]f32
	frame_idx := 0
	for frame_idx < TOTAL_FRAMES {
		chunk := min(512, TOTAL_FRAMES - frame_idx)
		for i := 0; i < chunk; i += 1 {
			n := frame_idx + i
			env: f32 = 1.0
			if n < FADE_FRAMES {
				env = f32(n) / f32(FADE_FRAMES)
			} else if TOTAL_FRAMES - 1 - n < FADE_FRAMES {
				env = f32(TOTAL_FRAMES - 1 - n) / f32(FADE_FRAMES)
			}
			phase := 2.0 * math.PI * FREQ_HZ * f64(n) / f64(SAMPLE_RATE)
			sample := f32(math.sin(phase)) * 0.2 * env
			buf[i * 2 + 0] = sample
			buf[i * 2 + 1] = sample
		}

		written := 0
		for written < chunk {
			n, perr := audio.push(stream, buf[written * CHANNELS : chunk * CHANNELS])
			if perr != .None {
				fmt.eprintfln("audio.push failed: %v", perr)
				return
			}
			written += n
			if written < chunk {
				audio.wait(stream, 20 * time.Millisecond)
			}
		}
		frame_idx += chunk
	}

	audio.drain(stream)
	audio.close(stream)
}
