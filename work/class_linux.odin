package work

import "core:sys/linux"

// Low threads run at nice LOW_NICE, so the scheduler gives High threads, and
// the rest of the machine, most of a core they share. High threads keep the
// default. Without privileges a thread can't lower its nice value again,
// which is why each set keeps its class. A failure leaves the thread as it
// was, its work still done.
@(private)
LOW_NICE :: 10

@(private)
_set_class :: proc(priority: Priority) {
	if priority == .Low do _ = linux.setpriority(.PROCESS, i32(linux.gettid()), LOW_NICE)
}
