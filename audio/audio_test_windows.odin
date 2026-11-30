package audio

import "core:log"
import "core:math"
import "core:testing"
import "core:time"

@(test)
test_wasapi_drain_waits_for_audio :: proc(t: ^testing.T) {
	RATE :: 48000
	BURST_FRAMES :: 1440 // 30 ms at 48 kHz (fits inside buffer_ms=50 ring)

	s, err := open({sample_rate = RATE, channels = 2, buffer_ms = 50})
	if err == .Library_Missing || err == .Open_Failed {
		log.infof("skipping WASAPI early-drain test: %v", err)
		return
	}
	testing.expect_value(t, err, Error.None)
	defer shutdown()

	// Let the worker's initial wake run while the ring is still empty.
	time.sleep(10 * time.Millisecond)

	buf: [BURST_FRAMES * 2]f32
	for i in 0 ..< BURST_FRAMES {
		v := 0.25 * math.sin(2 * math.PI * 440 * f32(i) / RATE)
		buf[2 * i], buf[2 * i + 1] = v, v
	}

	// First short burst right after open/idle wake must finish playing before drain returns.
	took1, perr1 := push(s, buf[:])
	testing.expect_value(t, perr1, Error.None)
	testing.expect_value(t, took1, BURST_FRAMES)
	t0 := time.tick_now()
	drain(s)
	elapsed1 := time.tick_since(t0)
	testing.expect_value(t, wasapi_last_padding(s), 0)
	testing.expectf(t, elapsed1 >= 20 * time.Millisecond, "drain returned too early: %v", elapsed1)

	// A second burst after draining must also wait properly and record zero underruns.
	took2, perr2 := push(s, buf[:])
	testing.expect_value(t, perr2, Error.None)
	testing.expect_value(t, took2, BURST_FRAMES)
	t1 := time.tick_now()
	drain(s)
	elapsed2 := time.tick_since(t1)
	testing.expect_value(t, wasapi_last_padding(s), 0)
	testing.expectf(t, elapsed2 >= 20 * time.Millisecond, "second drain returned too early: %v", elapsed2)
	testing.expect_value(t, wasapi_underruns(s), 0)
}
