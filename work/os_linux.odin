package work

import "core:strings"
import "core:sys/linux"

// Low threads run at nice 19, the lowest normal priority, so a High thread
// that wakes on a core a Low thread holds gets nearly all of it. High
// threads keep the default. Without privileges a thread can't lower its nice
// value again, which is why each set keeps its class. A failure leaves the
// thread as it was, its work still done.
@(private)
_set_class :: proc(priority: Priority) {
	if priority == .Low do _ = linux.setpriority(.PROCESS, i32(linux.gettid()), 19)
}

// The physical cores among the CPUs this process may run on, and how many of
// those CPUs have less than the highest capacity the kernel reports: the
// efficiency cores of a CPU with two kinds. From sysfs; a kernel that reports
// no capacity has one kind.
@(private)
_cores :: proc() -> (physical, efficiency: int, ok: bool) {
	MAX_CPUS :: 1024
	allowed, cores: [MAX_CPUS / 64]u64
	if _, err := linux.sched_getaffinity(0, size_of(allowed), &allowed); err != nil do return
	logical, top, at_top := 0, -1, 0
	for cpu in 0 ..< MAX_CPUS do if allowed[cpu / 64] & (1 << uint(cpu % 64)) != 0 {
		// A core's CPUs list the same siblings, so the first names the core.
		core, core_ok := read_number(cpu, "/topology/thread_siblings_list")
		if !core_ok || core >= MAX_CPUS do return
		cores[core / 64] |= 1 << uint(core % 64)
		logical += 1
		if capacity, capacity_ok := read_number(cpu, "/cpu_capacity"); !capacity_ok {
			top = max(int)
		} else if capacity > top {
			top, at_top = capacity, 1
		} else if capacity == top {
			at_top += 1
		}
	}
	for c in cores do physical += int(card(transmute(bit_set[0 ..< 64; u64])c))
	return physical, top == max(int) ? 0 : logical - at_top, physical > 0
}

// The number a file of /sys/devices/system/cpu/cpu<cpu> begins with.
@(private = "file")
read_number :: proc(cpu: int, file: string) -> (n: int, ok: bool) {
	path_buf: [96]u8
	path := strings.builder_from_bytes(path_buf[:])
	strings.write_string(&path, "/sys/devices/system/cpu/cpu")
	strings.write_int(&path, cpu)
	strings.write_string(&path, file)
	strings.write_byte(&path, 0)
	fd, err := linux.open(cstring(raw_data(path_buf[:])), {})
	if err != nil do return
	defer linux.close(fd)
	text: [32]u8
	count, read_err := linux.read(fd, text[:])
	if read_err != nil do return
	for c in text[:count] {
		if c < '0' || c > '9' do break
		n, ok = n * 10 + int(c - '0'), true
	}
	return
}
