package window

import "base:runtime"
import "core:c"
import "core:math"
import "core:sys/linux"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
test_wl_dispatch_calls: int
@(private = "file")
test_wl_dispatch_mode: int
@(private = "file")
test_wl_prepare_ret: c.int
@(private = "file")
test_wl_prepare_called: bool
@(private = "file")
test_wl_roundtrip_called: bool
@(private = "file")
test_wl_poll_fd: linux.Fd
@(private = "file")
test_dbus_push_event: bool
@(private = "file")
test_dbus_watch_fd: linux.Fd
@(private = "file")
test_dummy_display: u8
@(private = "file")
test_dummy_conn: u8
@(private = "file")
test_dummy_watch: u8
@(private = "file")
test_dummy_surface: u8

@(private = "file")
stub_wl_dispatch_pending :: proc "c" (display: rawptr) -> c.int {
	_ = display
	context = runtime.default_context()
	test_wl_dispatch_calls += 1
	switch test_wl_dispatch_mode {
	case 1:
		push_event(Event{kind = .Frame})
		return 1
	case 2:
		return -1
	case 3:
		return -1 if test_wl_dispatch_calls >= 2 else 0
	}
	return 0
}

@(private = "file")
stub_wl_flush :: proc "c" (display: rawptr) -> c.int {
	_ = display
	return 0
}

@(private = "file")
stub_wl_prepare_read :: proc "c" (display: rawptr) -> c.int {
	_ = display
	test_wl_prepare_called = true
	return test_wl_prepare_ret
}

@(private = "file")
stub_wl_cancel_read :: proc "c" (display: rawptr) {
	_ = display
}

@(private = "file")
stub_wl_get_fd :: proc "c" (display: rawptr) -> c.int {
	_ = display
	return c.int(test_wl_poll_fd)
}

@(private = "file")
stub_wl_roundtrip :: proc "c" (display: rawptr) -> c.int {
	_ = display
	test_wl_roundtrip_called = true
	return 0
}

@(private = "file")
stub_wl_proxy_get_version :: proc "c" (proxy: rawptr) -> u32 {
	_ = proxy
	return 1
}

@(private = "file")
stub_wl_proxy_marshal_array_flags :: proc "c" (
	proxy: rawptr,
	opcode: u32,
	iface: ^Wl_Interface,
	version: u32,
	flags: u32,
	args: [^]Wl_Argument,
) -> rawptr {
	_ = proxy
	_ = opcode
	_ = iface
	_ = version
	_ = flags
	_ = args
	return nil
}

@(private = "file")
stub_dbus_read_write :: proc "c" (conn: rawptr, timeout_ms: c.int) -> u32 {
	_ = conn
	_ = timeout_ms
	context = runtime.default_context()
	if test_dbus_push_event {
		push_event(Event{kind = .Tray})
	}
	return 1
}

@(private = "file")
stub_dbus_dispatch_status :: proc "c" (conn: rawptr) -> c.int {
	_ = conn
	return 1 // DBUS_DISPATCH_COMPLETE (!= DBUS_DISPATCH_DATA_REMAINS)
}

@(private = "file")
stub_dbus_watch_get_unix_fd :: proc "c" (watch: rawptr) -> c.int {
	_ = watch
	return c.int(test_dbus_watch_fd)
}

@(private = "file")
stub_dbus_watch_get_flags :: proc "c" (watch: rawptr) -> c.uint {
	_ = watch
	return DBUS_WATCH_READABLE
}

@(private = "file")
stub_dbus_watch_get_enabled :: proc "c" (watch: rawptr) -> u32 {
	_ = watch
	return 1
}

@(test)
test_wayland_pump_and_hide :: proc(t: ^testing.T) {
	saved_wl := g_wl
	defer g_wl = saved_wl
	saved_wl_state := g_wl_state
	defer g_wl_state = saved_wl_state
	saved_dbus := g_dbus
	defer g_dbus = saved_dbus
	saved_tray := g_trays[1]
	defer g_trays[1] = saved_tray
	saved_events := g_events
	defer g_events = saved_events
	saved_window := g_windows[1]
	defer g_windows[1] = saved_window

	// Quiet pipe whose read end never becomes readable (polling -1 on it would hang).
	quiet_fds: [2]linux.Fd
	if !testing.expect_value(t, linux.pipe2(&quiet_fds, {}), linux.Errno.NONE) do return
	defer _ = linux.close(quiet_fds[0])
	defer _ = linux.close(quiet_fds[1])

	g_wl = {}
	g_wl_state = {}
	g_dbus = {}
	g_trays[1] = {}
	g_events = {}

	g_wl.loaded = true
	g_wl.display_dispatch_pending = stub_wl_dispatch_pending
	g_wl.display_flush = stub_wl_flush
	g_wl.display_prepare_read = stub_wl_prepare_read
	g_wl.display_cancel_read = stub_wl_cancel_read
	g_wl.display_get_fd = stub_wl_get_fd
	g_wl.display_roundtrip = stub_wl_roundtrip
	g_wl.proxy_get_version = stub_wl_proxy_get_version
	g_wl.proxy_marshal_array_flags = stub_wl_proxy_marshal_array_flags

	g_dbus.loaded = true
	g_dbus.connection_read_write = stub_dbus_read_write
	g_dbus.connection_get_dispatch_status = stub_dbus_dispatch_status
	g_dbus.watch_get_unix_fd = stub_dbus_watch_get_unix_fd
	g_dbus.watch_get_flags = stub_dbus_watch_get_flags
	g_dbus.watch_get_enabled = stub_dbus_watch_get_enabled

	// 1a. display_dispatch_pending queuing a user event skips prepare_read/poll.
	g_events = {}
	g_wl_state.display = &test_dummy_display
	test_wl_dispatch_calls = 0
	test_wl_dispatch_mode = 1
	test_wl_prepare_ret = 0
	test_wl_prepare_called = false
	test_dbus_push_event = false
	testing.expect(t, pump_wayland(-1), "pump_wayland must succeed when pending events dispatch")
	testing.expect_value(t, g_events.count, 1)
	testing.expect(t, !test_wl_prepare_called, "pump_wayland must return before prepare_read/poll when events are queued")

	// 1b. tray_linux_dispatch queuing a user event returns before blocking in poll.
	g_events = {}
	g_wl_state.display = nil
	g_trays[1] = Tray_Slot{
		active = true,
		backend = Backend_Tray{
			conn        = &test_dummy_conn,
			watches     = {0 = &test_dummy_watch},
			watch_count = 1,
		},
	}
	test_dbus_watch_fd = quiet_fds[0]
	test_dbus_push_event = true
	t_tray := time.tick_now()
	testing.expect(t, pump_wayland(-1), "pump_wayland must succeed when tray dispatch queues an event")
	testing.expect_value(t, g_events.count, 1)
	testing.expect(t, time.tick_since(t_tray) < 25 * time.Millisecond, "pump_wayland must return without polling when tray event queued")

	// 2a. Fatal display_dispatch_pending failure at top pre-poll site returns false.
	g_events = {}
	g_trays[1] = {}
	test_dbus_push_event = false
	g_wl_state.display = &test_dummy_display
	test_wl_dispatch_calls = 0
	test_wl_dispatch_mode = 2
	g_windows[1] = {active = true, gen = 1}
	testing.expect(t, !pump_wayland(-1), "display_dispatch_pending(-1) at pre-poll check must return false")
	// The compositor is gone: the window is told to close, once, and a wait
	// on the lost display sleeps its timeout out without asking it anything.
	testing.expect(t, g_wl_state.lost)
	testing.expect_value(t, g_events.count, 1)
	lost_evs: [4]Event
	lost_got := ring_drain(&g_events, lost_evs[:])
	testing.expect(t, len(lost_got) == 1 && lost_got[0].kind == .Close && lost_got[0].window == handle_for_slot(&g_windows[1]))
	test_wl_dispatch_calls = 0
	t_lost := time.tick_now()
	testing.expect(t, !pump_wayland(20))
	testing.expect(t, time.tick_since(t_lost) >= 15 * time.Millisecond, "a wait on a lost display must sleep, not spin")
	testing.expect_value(t, test_wl_dispatch_calls, 0)
	testing.expect_value(t, g_events.count, 0)
	g_windows[1] = {}
	g_wl_state.lost = false

	// 2b. Fatal display_dispatch_pending failure when prepare_read != 0 returns false.
	g_events = {}
	test_wl_dispatch_calls = 0
	test_wl_dispatch_mode = 3
	test_wl_prepare_ret = -1
	testing.expect(t, !pump_wayland(-1), "display_dispatch_pending(-1) inside prepare_read != 0 must return false")
	testing.expect(t, g_wl_state.lost)
	g_wl_state.lost = false

	// 3. Persistent .HUP on a tray fd stops both dpy == nil wait(-1) and dpy != nil pump_wayland(-1).
	hup_fds: [2]linux.Fd
	if !testing.expect_value(t, linux.pipe2(&hup_fds, {}), linux.Errno.NONE) do return
	defer _ = linux.close(hup_fds[0])
	_ = linux.close(hup_fds[1]) // Close write end immediately so hup_fds[0] polls .HUP.

	g_events = {}
	g_wl_state.display = nil
	g_trays[1] = Tray_Slot{
		active = true,
		backend = Backend_Tray{
			conn        = &test_dummy_conn,
			watches     = {0 = &test_dummy_watch},
			watch_count = 1,
		},
	}
	test_dbus_watch_fd = hup_fds[0]
	test_dbus_push_event = false
	evs: [16]Event
	t_hup := time.tick_now()
	got_hup := wait(evs[:], -1)
	testing.expect_value(t, len(got_hup), 0)
	testing.expect(t, time.tick_since(t_hup) < 25 * time.Millisecond, "persistent tray .HUP must exit wait(-1) instead of spinning")

	g_events = {}
	g_wl_state.display = &test_dummy_display
	test_wl_dispatch_calls = 0
	test_wl_dispatch_mode = 0
	test_wl_prepare_ret = 0
	test_wl_poll_fd = quiet_fds[0]
	t_hup2 := time.tick_now()
	ok_hup2 := pump_wayland(-1)
	testing.expect(t, !ok_hup2, "persistent tray .HUP must return false when dpy != nil")
	testing.expect(t, time.tick_since(t_hup2) < 25 * time.Millisecond, "persistent tray .HUP with dpy != nil must not block")

	// 4. backend_hide calls wl_display_roundtrip.
	g_wl_state.display = &test_dummy_display
	test_wl_roundtrip_called = false
	slot := Window_Slot{
		backend = Backend_Window{
			wl_surface = &test_dummy_surface,
		},
	}
	backend_hide(&slot)
	testing.expect(t, test_wl_roundtrip_called, "backend_hide must sync with display_roundtrip")
}

@(test)
test_wayland_wake :: proc(t: ^testing.T) {
	saved_wl := g_wl
	defer g_wl = saved_wl
	saved_wl_state := g_wl_state
	defer g_wl_state = saved_wl_state
	saved_dbus := g_dbus
	defer g_dbus = saved_dbus
	saved_events := g_events
	defer g_events = saved_events
	saved_window := g_windows[1]
	defer g_windows[1] = saved_window

	quiet_fds: [2]linux.Fd
	if !testing.expect_value(t, linux.pipe2(&quiet_fds, {}), linux.Errno.NONE) do return
	defer _ = linux.close(quiet_fds[0])
	defer _ = linux.close(quiet_fds[1])

	g_wl = {}
	g_wl_state = {}
	g_dbus = {}
	g_events = {}
	g_windows[1] = {active = true, gen = 1}

	g_wl.loaded = true
	g_wl.display_dispatch_pending = stub_wl_dispatch_pending
	g_wl.display_flush = stub_wl_flush
	g_wl.display_prepare_read = stub_wl_prepare_read
	g_wl.display_cancel_read = stub_wl_cancel_read
	g_wl.display_get_fd = stub_wl_get_fd
	g_wl_state.display = &test_dummy_display
	test_wl_dispatch_mode = 0
	test_wl_prepare_ret = 0
	test_wl_poll_fd = quiet_fds[0]

	ensure_wake_fd()
	defer close_wake_fd()

	evs: [16]Event

	// 1. Cross-thread wake() interrupts wait().
	waker := thread.create_and_start(proc() {
		time.sleep(15 * time.Millisecond)
		wake()
	})
	testing.expect(t, waker != nil)
	t0 := time.tick_now()
	got := wait(evs[:], 5 * time.Second)
	dt := time.tick_since(t0)
	if waker != nil {
		thread.join(waker)
		thread.destroy(waker)
	}
	testing.expect_value(t, len(got), 0)
	testing.expect(t, dt < 200 * time.Millisecond, "cross-thread wake() must interrupt wait()")

	// 2. wake() called before wait() returns immediately.
	wake()
	t1 := time.tick_now()
	got = wait(evs[:], 5 * time.Second)
	dt = time.tick_since(t1)
	testing.expect_value(t, len(got), 0)
	testing.expect(t, dt < 50 * time.Millisecond, "pre-wait wake() must return immediately")

	// 3. Coalescing: 64 wake() calls wake wait() once; next wait() sleeps its timeout.
	for _ in 0 ..< 64 do wake()
	t2 := time.tick_now()
	got = wait(evs[:], 5 * time.Second)
	dt = time.tick_since(t2)
	testing.expect_value(t, len(got), 0)
	testing.expect(t, dt < 50 * time.Millisecond)

	t3 := time.tick_now()
	got = wait(evs[:], 20 * time.Millisecond)
	dt = time.tick_since(t3)
	testing.expect_value(t, len(got), 0)
	testing.expect(t, dt >= 15 * time.Millisecond, "coalesced wake() must not keep waking subsequent wait()")

	// 4. poll() consumes a prior wake(), so the next wait() sleeps its timeout.
	wake()
	_ = poll(evs[:])
	t4 := time.tick_now()
	got = wait(evs[:], 20 * time.Millisecond)
	dt = time.tick_since(t4)
	testing.expect_value(t, len(got), 0)
	testing.expect(t, dt >= 15 * time.Millisecond, "poll() must consume pending wake()")
}

@(test)
test_portal_theme_parsing :: proc(t: ^testing.T) {
	testing.expect_value(t, portal_color_scheme_from_u32(0), Color_Scheme.Unknown)
	testing.expect_value(t, portal_color_scheme_from_u32(1), Color_Scheme.Dark)
	testing.expect_value(t, portal_color_scheme_from_u32(2), Color_Scheme.Light)
	testing.expect_value(t, portal_color_scheme_from_u32(99), Color_Scheme.Unknown)

	testing.expect_value(t, portal_accent_from_rgb64(0.0, 0.5, 1.0), Maybe([3]u8)([3]u8{0, 128, 255}))
	testing.expect_value(t, portal_accent_from_rgb64(-0.01, 0.5, 0.5), Maybe([3]u8)(nil))
	testing.expect_value(t, portal_accent_from_rgb64(0.5, 1.01, 0.5), Maybe([3]u8)(nil))
	testing.expect_value(t, portal_accent_from_rgb64(0.5, 0.5, math.nan_f64()), Maybe([3]u8)(nil))
}

@(test)
test_linux_theme_hup_and_query :: proc(t: ^testing.T) {
	saved_wl := g_wl
	saved_wl_state := g_wl_state
	saved_dbus := g_dbus
	saved_theme := g_theme_linux
	saved_known := g_theme_known
	saved_last := g_last_theme
	saved_events := g_events
	saved_window := g_windows[1]
	defer {
		g_wl = saved_wl
		g_wl_state = saved_wl_state
		g_dbus = saved_dbus
		g_theme_linux = saved_theme
		g_theme_known = saved_known
		g_last_theme = saved_last
		g_events = saved_events
		g_windows[1] = saved_window
	}

	// Querying system_theme before open() must succeed (failing soft if no portal) and clean up.
	_ = system_theme()
	shutdown()
	testing.expect(t, g_theme_linux.conn == nil && !g_theme_linux.attempted)
	testing.expect(t, !g_theme_known)

	// Persistent .HUP on theme D-Bus fd detaches theme_conn without stalling or failing pump_wayland.
	quiet_fds: [2]linux.Fd
	if !testing.expect_value(t, linux.pipe2(&quiet_fds, {}), linux.Errno.NONE) do return
	defer _ = linux.close(quiet_fds[0])
	defer _ = linux.close(quiet_fds[1])

	hup_fds: [2]linux.Fd
	if !testing.expect_value(t, linux.pipe2(&hup_fds, {}), linux.Errno.NONE) do return
	defer _ = linux.close(hup_fds[0])
	_ = linux.close(hup_fds[1])

	g_wl = {}
	g_wl_state = {}
	g_dbus = {}
	g_theme_linux = {}
	g_events = {}
	g_windows[1] = {active = true, gen = 1}

	g_wl.loaded = true
	g_wl.display_dispatch_pending = stub_wl_dispatch_pending
	g_wl.display_flush = stub_wl_flush
	g_wl.display_prepare_read = stub_wl_prepare_read
	g_wl.display_cancel_read = stub_wl_cancel_read
	g_wl.display_get_fd = stub_wl_get_fd
	g_wl_state.display = &test_dummy_display
	test_wl_dispatch_mode = 0
	test_wl_prepare_ret = 0
	test_wl_poll_fd = quiet_fds[0]

	g_dbus.loaded = true
	g_dbus.watch_get_unix_fd = stub_dbus_watch_get_unix_fd
	g_dbus.watch_get_flags = stub_dbus_watch_get_flags
	g_dbus.watch_get_enabled = stub_dbus_watch_get_enabled
	test_dbus_watch_fd = hup_fds[0]

	g_theme_linux.attempted = true
	g_theme_linux.conn = &test_dummy_conn
	g_theme_linux.watches[0] = &test_dummy_watch
	g_theme_linux.watch_count = 1

	t0 := time.tick_now()
	ok := pump_wayland(500)
	dt := time.tick_since(t0)
	testing.expect(t, ok, "theme D-Bus HUP must not fail pump_wayland")
	testing.expect(t, dt < 100 * time.Millisecond, "theme D-Bus HUP must wake promptly")
	testing.expect(t, g_theme_linux.conn == nil, "theme D-Bus HUP must close/detach theme_conn")
}
