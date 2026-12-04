// One pool of worker threads for an app and the libraries it runs: wide
// tasks divided into lanes, which the calling thread helps with, and jobs that
// run on their own.
//
// The pool has two sets of threads, High and Low, each thread's OS priority
// set once when it starts. Frame work and work the user waits to see run
// High; prefetch and export run Low, which the OS preempts when High work
// arrives. (A thread can't switch class per task instead: on Linux, without
// privileges, it can lower its own priority but never raise it again.)
//
// The sets are sized from the CPU, for a quick frame over a quick export.
// High has a thread for each logical CPU but the caller's. Low has one for
// each efficiency core where the CPU has two kinds of core, which is where
// the OS runs low-priority work anyway, and otherwise one for each physical
// core but the caller's, so High work starts on cores Low work doesn't hold.
//
// Priority comes from the calling thread: a wide task from a thread outside
// the pool runs High, and one from inside a job runs at the job's priority.
// Only spawn names a priority. A job's stop flag reaches its wide tasks the
// same way: once it is set they claim no more lanes, and stopped() reports it.
package work

import "base:runtime"
import "core:os"
import "core:sync"
import "core:thread"

Priority :: enum u8 {
	// Frame work, and work the user waits to see.
	High,
	// Prefetch and export: it runs when High work leaves cores free.
	Low,
}

// Called once for each lane in 0 ..< lanes of a wide task. Lane indices are
// unique within one `lanes` call: two calls running at once each have a
// lane 0, so a scratch table indexed by lane belongs to one call at a time.
// Each lane runs to its end on whichever thread claims it. A lane may wait on
// items another lane has already claimed (claim in order from one counter),
// but never on another lane by index: lanes not taken by free threads run one
// after another on the caller, so waiting on a later lane deadlocks.
//
// Each thread has its own context.temp_allocator, which a lane may scope with
// runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD() for its scratch, nested wide
// tasks included. The pool frees a thread's temp allocator down to its first
// block whenever the thread goes idle.
Lane_Proc :: #type proc(data: rawptr, lane, lanes: int)

// Made by the app and passed by pointer. It must not move after pool_init,
// as its threads point into it.
Pool :: struct {
	sets:      [Priority]Set,
	allocator: runtime.Allocator,
}

@(private)
Set :: struct {
	mutex:    sync.Mutex,
	// Idle workers wait here for a wide task or a job.
	work:     sync.Cond,
	// A wide task's caller waits here for its workers to leave, a job's joiner
	// for it to finish.
	done:     sync.Cond,
	// Open wide tasks, oldest first, and queued jobs, oldest first.
	maps:     List(Map),
	jobs:     List(Job),
	idle:     int,
	// Times a worker woke from waiting, for the tests: none while nothing is
	// pushed.
	wakes:    int,
	stopping: bool,
	priority: Priority,
	threads:  []^thread.Thread,
}

@(private)
Map :: struct {
	task:    Lane_Proc,
	data:    rawptr,
	lanes:   int,
	// The stop flag of the job the wide task was started from, or nil.
	stop:    ^bool,
	// The next lane to claim, atomic; past the last once all are claimed.
	next:    int,
	// Workers in the task, and whether its caller waits for them to leave
	// (both under the set's mutex).
	workers: int,
	waiting: bool,
	prev:    ^Map,
	link:    ^Map,
}

// A job runs procedure(data) once on a thread of the priority it's spawned
// at. Its owner keeps it at its address until is_done or join, and may then
// spawn it again.
Job :: struct {
	procedure: proc(data: rawptr),
	data:      rawptr,
	// Optional. Once set (atomically), wide tasks started from inside the job
	// claim no more lanes, and stopped() returns true; lanes already running
	// finish. The job's own code reads it too.
	stop:      ^bool,
	// The rest is the pool's.
	set:       ^Set,
	state:     Job_State,
	// Whether join waits for it, under the set's mutex.
	waited:    bool,
	prev:      ^Job,
	link:      ^Job,
}

@(private)
Job_State :: enum u32 {
	Idle,
	Queued,
	Running,
	Done,
}

@(private)
List :: struct($T: typeid) {
	head, tail: ^T,
}

// The priority of the work this thread runs (High outside the pool), and the
// stop flag of the job it runs, or nil.
@(private, thread_local)
current: Priority
@(private, thread_local)
current_stop: ^bool

// One thread fewer than the logical cores, for the caller that helps with its
// own wide tasks.
default_threads :: proc() -> int {
	return max(os.get_processor_core_count() - 1, 0)
}

// Starts `threads` High threads, and Low threads as the CPU calls for (see
// the package doc), at least one and at most `threads`. With none, wide tasks
// and jobs run on the calling thread. False, with nothing started, if the OS
// made too few.
pool_init :: proc(p: ^Pool, threads: int, allocator := context.allocator) -> bool {
	assert(threads >= 0)
	p^ = {allocator = allocator}
	names := [Priority]string{.High = "work high", .Low = "work low"}
	counts := [Priority]int{.High = threads, .Low = low_threads(threads)}
	for &s, priority in p.sets {
		s.priority = priority
		s.threads = make([]^thread.Thread, counts[priority], allocator)
		for &t in s.threads {
			t = thread.create_and_start_with_poly_data(&s, worker, init_context = context, name = names[priority])
			if t == nil {
				pool_destroy(p)
				return false
			}
		}
	}
	return true
}

// The Low set's size for a High set of `threads`, from the CPU: its
// efficiency cores, or its physical cores but the caller's.
@(private)
low_threads :: proc(threads: int) -> int {
	physical, efficiency, ok := _cores()
	if !ok do return threads
	return clamp(efficiency > 0 ? efficiency : physical - 1, min(threads, 1), threads)
}

// Stops the threads once the jobs they run return. No wide task may be open
// and no job queued.
pool_destroy :: proc(p: ^Pool) {
	for &s in p.sets {
		sync.lock(&s.mutex)
		assert(s.maps.head == nil, "a wide task is open while its pool is destroyed")
		assert(s.jobs.head == nil, "a job is queued while its pool is destroyed")
		s.stopping = true
		sync.unlock(&s.mutex)
		sync.cond_broadcast(&s.work)
	}
	for &s in p.sets {
		for t in s.threads do if t != nil {
			thread.join(t)
			thread.destroy(t)
		}
		delete(s.threads, p.allocator)
	}
	p^ = {}
}

// Returns the most lanes a wide task on this pool runs, whatever thread asks:
// its High threads plus the caller, and 1 when `p` is nil or has no threads.
// A scratch table of that many rows covers every call. A call from a Low job
// may run fewer, as Low has at most as many threads as High; its task sees
// how many as `lanes`.
lane_count :: proc(p: ^Pool) -> int {
	if p == nil do return 1
	return len(p.sets[.High].threads) + 1
}

// Returns the even contiguous subrange `first ..< end` of `0 ..< count` for
// `lane` of `lanes`.
lane_range :: proc(count, lane, lanes: int) -> (first, end: int) {
	if count <= 0 || lanes <= 0 do return 0, 0
	base, extra := count / lanes, count % lanes
	first = lane * base + min(lane, extra)
	end = first + base + (lane < extra ? 1 : 0)
	return
}

// Whether the stop flag of the job running on this thread is set, for a lane
// task's own item-claiming loop or checking after `lanes` returns.
stopped :: proc() -> bool {
	return is_stopped(current_stop)
}

// Calls `task(data, lane, n)` once for each lane in `0 ..< n`, on the calling
// thread and on whichever threads of its priority are free, and returns once
// every lane has returned. `n` is `count`, at most the calling thread's set
// plus the caller: High outside the pool, the job's set inside a job, so never
// more than `lane_count(p)`. `count <= 0` does nothing; `p == nil`, zero workers, or `count == 1` runs
// `task(data, 0, 1)` on the caller and wakes nobody. Any thread may start
// wide tasks at once, and a lane may nest wide tasks of its own: the caller
// claims its own task's lanes until none are left, so a task completes even
// when every worker is busy.
//
// Run from inside a job whose stop flag is set, lanes not yet started don't run.
lanes :: proc(p: ^Pool, count: int, task: Lane_Proc, data: rawptr) {
	if count <= 0 do return
	if p == nil || len(p.sets[current].threads) == 0 || count == 1 {
		if !is_stopped(current_stop) do task(data, 0, 1)
		return
	}
	s := &p.sets[current]
	n := min(count, len(s.threads) + 1)
	m := Map{task = task, data = data, lanes = n, stop = current_stop}
	sync.lock(&s.mutex)
	// The map lives on this stack: it leaves the list below, before lanes
	// returns.
	push(&s.maps, (^Map)(rawptr(&m)))
	wake := min(n - 1, s.idle)
	sync.unlock(&s.mutex)
	for _ in 0 ..< wake do sync.cond_signal(&s.work)

	drain(&m)

	// The map leaves the list before its caller waits, so no worker joins it
	// after; each worker that joined leaves under the mutex, which the caller
	// holds until it returns, so none touches the map once it's gone.
	sync.lock(&s.mutex)
	unlink(&s.maps, &m)
	m.waiting = true
	for m.workers > 0 do sync.cond_wait(&s.done, &s.mutex)
	sync.unlock(&s.mutex)
}

// Queues the job on the priority's threads, or runs it here when that set has
// none.
spawn :: proc(p: ^Pool, job: ^Job, priority: Priority) {
	state := sync.atomic_load(&job.state)
	assert(state == .Idle || state == .Done, "a job is spawned again only once it is done")
	s := &p.sets[priority]
	job.set, job.waited = s, false
	if len(s.threads) == 0 {
		sync.atomic_store(&job.state, .Running)
		run_job(job, priority)
		return
	}
	sync.lock(&s.mutex)
	sync.atomic_store(&job.state, .Queued)
	push(&s.jobs, job)
	wake := s.idle > 0
	sync.unlock(&s.mutex)
	if wake do sync.cond_signal(&s.work)
}

// Returns once the job has finished. A job no thread has taken yet runs here,
// at its own priority, so a job joining another can't wait on a queue its own
// set's threads are all blocked behind. It runs no other job meanwhile.
join :: proc(job: ^Job) {
	assert(sync.atomic_load(&job.state) != .Idle, "a job is joined once spawned")
	s := job.set
	sync.lock(&s.mutex)
	if sync.atomic_load(&job.state) == .Queued {
		unlink(&s.jobs, job)
		sync.atomic_store(&job.state, .Running)
		sync.unlock(&s.mutex)
		run_job(job, s.priority)
		return
	}
	job.waited = true
	for sync.atomic_load(&job.state) != .Done do sync.cond_wait(&s.done, &s.mutex)
	sync.unlock(&s.mutex)
}

// Whether the job has finished, without waiting; the owner may then reuse it.
is_done :: proc(job: ^Job) -> bool {
	return sync.atomic_load_explicit(&job.state, .Acquire) == .Done
}

@(private)
is_stopped :: proc(stop: ^bool) -> bool {
	return stop != nil && sync.atomic_load_explicit(stop, .Relaxed)
}

@(private)
run_job :: proc(job: ^Job, priority: Priority) {
	was, was_stop := current, current_stop
	current, current_stop = priority, job.stop
	job.procedure(job.data)
	current, current_stop = was, was_stop
	sync.atomic_store_explicit(&job.state, .Done, .Release)
}

// Runs the task's lanes until none are left or its stop flag is set, with
// that flag as this thread's for nested wide tasks.
@(private)
drain :: proc(m: ^Map) {
	was_stop := current_stop
	current_stop = m.stop
	defer current_stop = was_stop
	for !is_stopped(m.stop) {
		lane := sync.atomic_add(&m.next, 1)
		if lane >= m.lanes do return
		m.task(m.data, lane, m.lanes)
	}
}

@(private)
worker :: proc(s: ^Set) {
	defer if context.temp_allocator.procedure == runtime.default_temp_allocator_proc {
		runtime.default_temp_allocator_destroy(auto_cast context.temp_allocator.data)
	}
	current = s.priority
	_set_class(s.priority)

	sync.lock(&s.mutex)
	for !s.stopping {
		if m := open_map(s); m != nil {
			m.workers += 1
			sync.unlock(&s.mutex)
			drain(m)
			sync.lock(&s.mutex)
			m.workers -= 1
			if m.workers == 0 && m.waiting do sync.cond_broadcast(&s.done)
		} else if job := s.jobs.head; job != nil {
			unlink(&s.jobs, job)
			sync.atomic_store(&job.state, .Running)
			sync.unlock(&s.mutex)
			current_stop = job.stop
			job.procedure(job.data)
			current_stop = nil
			sync.lock(&s.mutex)
			// Its owner may free the job once it reads Done, so the store
			// is the last touch.
			waited := job.waited
			sync.atomic_store_explicit(&job.state, .Done, .Release)
			if waited do sync.cond_broadcast(&s.done)
		} else {
			free_all(context.temp_allocator)
			s.idle += 1
			sync.cond_wait(&s.work, &s.mutex)
			s.idle -= 1
			s.wakes += 1
		}
	}
	sync.unlock(&s.mutex)
}

// The oldest open wide task with lanes left to claim and no stop set. A stopped
// task stays open until its caller's lane returns; skipping it lets a worker
// take other work instead of retaking it in a loop.
@(private)
open_map :: proc(s: ^Set) -> ^Map {
	for m := s.maps.head; m != nil; m = m.link {
		if sync.atomic_load(&m.next) < m.lanes && !is_stopped(m.stop) do return m
	}
	return nil
}

@(private)
push :: proc(l: ^List($T), e: ^T) {
	e.prev, e.link = l.tail, nil
	if l.tail != nil do l.tail.link = e
	else do l.head = e
	l.tail = e
}

@(private)
unlink :: proc(l: ^List($T), e: ^T) {
	if e.prev != nil do e.prev.link = e.link
	else do l.head = e.link
	if e.link != nil do e.link.prev = e.prev
	else do l.tail = e.prev
	e.prev, e.link = nil, nil
}
