package work

import win32 "core:sys/windows"

foreign import kernel32 "system:Kernel32.lib"

// THREAD_INFORMATION_CLASS's ThreadPowerThrottling, and its state.
@(private)
THREAD_POWER_THROTTLING :: 3
@(private)
THREAD_POWER_THROTTLING_EXECUTION_SPEED :: 1

@(private)
THREAD_POWER_THROTTLING_STATE :: struct {
	Version:     u32,
	ControlMask: u32,
	StateMask:   u32,
}

@(private, default_calling_convention = "system")
foreign kernel32 {
	SetThreadInformation :: proc(thread: win32.HANDLE, class: i32, information: rawptr, size: u32) -> win32.BOOL ---
}

// Low threads ask for EcoQoS, which runs them on efficiency cores at a low
// clock where the CPU has them, and run below normal priority. Windows
// before 10 1709 rejects the first, so each call's failure leaves the thread
// as it was, its work still done.
@(private)
_set_class :: proc(priority: Priority) {
	if priority == .Low {
		state := THREAD_POWER_THROTTLING_STATE{Version = 1, ControlMask = THREAD_POWER_THROTTLING_EXECUTION_SPEED, StateMask = THREAD_POWER_THROTTLING_EXECUTION_SPEED}
		_ = SetThreadInformation(win32.GetCurrentThread(), THREAD_POWER_THROTTLING, &state, size_of(state))
		_ = win32.SetThreadPriority(win32.GetCurrentThread(), win32.THREAD_PRIORITY_BELOW_NORMAL)
	}
}
