package work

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
