package work

import "core:sys/unix"

foreign import system "system:System"

// Quality-of-service classes, from <sys/qos.h>.
@(private)
QOS_CLASS_USER_INTERACTIVE :: 0x21
@(private)
QOS_CLASS_UTILITY :: 0x11

@(private, default_calling_convention = "c")
foreign system {
	pthread_set_qos_class_self_np :: proc(qos_class: u32, relative_priority: i32) -> i32 ---
}

// High threads take the class of the main thread, where frame work comes
// from; Low threads take UTILITY, which the scheduler runs after higher
// classes and steers toward the efficiency cores. A failure leaves the
// thread as it was, its work still done.
@(private)
_set_class :: proc(priority: Priority) {
	_ = pthread_set_qos_class_self_np(priority == .High ? QOS_CLASS_USER_INTERACTIVE : QOS_CLASS_UTILITY, 0)
}

// The physical cores, and the logical CPUs slower than perflevel0, the
// fastest kind: the efficiency cores of a CPU with two kinds. An Intel Mac
// has one level, so none.
@(private)
_cores :: proc() -> (physical, efficiency: int, ok: bool) {
	cores, logical, fastest: i32
	unix.sysctlbyname("hw.physicalcpu", &cores) or_return
	unix.sysctlbyname("hw.logicalcpu", &logical) or_return
	if unix.sysctlbyname("hw.perflevel0.logicalcpu", &fastest) do efficiency = int(logical - fastest)
	return int(cores), efficiency, cores > 0
}
