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

// The physical cores, and the logical CPUs below the highest efficiency
// class (which Windows numbers up toward performance): the efficiency cores
// of a CPU with two kinds.
@(private)
_cores :: proc() -> (physical, efficiency: int, ok: bool) {
	size: win32.ULONG
	process := win32.GetCurrentProcess()
	_ = win32.GetSystemCpuSetInformation(nil, 0, &size, process, 0)
	if size == 0 do return
	info := make([]byte, size)
	defer delete(info)
	if !win32.GetSystemCpuSetInformation((^win32.SYSTEM_CPU_SET_INFORMATION)(raw_data(info)), size, &size, process, 0) do return
	// A core is its group and its index in the group.
	cores: [64 * 256 / 64]u64
	logical, top, at_top := 0, -1, 0
	for at := 0; at < int(size); {
		set := (^win32.SYSTEM_CPU_SET_INFORMATION)(&info[at])
		at += int(set.Size)
		if set.Type != .CpuSetInformation || set.CpuSet.Group >= 64 do continue
		core := int(set.CpuSet.Group) * 256 + int(set.CpuSet.CoreIndex)
		cores[core / 64] |= 1 << uint(core % 64)
		logical += 1
		class := int(set.CpuSet.EfficiencyClass)
		if class > top {
			top, at_top = class, 1
		} else if class == top {
			at_top += 1
		}
	}
	for c in cores do physical += int(card(transmute(bit_set[0 ..< 64; u64])c))
	return physical, logical - at_top, physical > 0
}
