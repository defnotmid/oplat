// One pool of worker threads for an app and the libraries it runs: maps over
// ranges, which the calling thread helps with, and jobs that run on their own.
//
// The pool has two sets of threads, High and Low, each thread's OS priority
// set once when it starts. Frame work and work the user waits to see run
// High; prefetch and export run Low, which the OS preempts mid-chunk when
// High work arrives. (A thread can't switch class per chunk instead: on
// Linux, without privileges, it can lower its own priority but never raise
// it again.)
//
// The sets are sized from the CPU, for a quick frame over a quick export.
// High has a thread for each logical CPU but the caller's. Low has one for
// each efficiency core where the CPU has two kinds of core, which is where
// the OS runs low-priority work anyway, and otherwise one for each physical
// core but the caller's, so High work starts on cores Low work doesn't hold.
//
// Priority comes from the calling thread: a map from a thread outside the
// pool runs High, and a map from inside a job runs at the job's priority.
// Only spawn names a priority. A job's stop flag reaches its maps the same
// way: once it is set they claim no more chunks.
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

// Called over a range first ..< end of a map. It may run long, or spin until
// another range gets far enough: each range runs to its end on a thread of
// its own.
//
// Each thread has its own context.temp_allocator, which a range may scope
// with runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD() for its scratch, nested
// maps included. The pool frees a thread's temp allocator down to its first
// block whenever the thread goes idle.
Range_Proc :: #type proc(data: rawptr, first, end: int)

// Made by the app and passed by pointer. It must not move after pool_init,
// as its threads point into it.
Pool :: struct {
	sets:      [Priority]Set,
	allocator: runtime.Allocator,
}

// A map is cut into about this many chunks per thread of its set, its caller
// included, so a slow chunk leaves the rest to the others while each still
// amortizes its own setup.
@(private)
CHUNKS_PER_THREAD :: 4

@(private)
Set :: struct {
	mutex:    sync.Mutex,
	// Idle workers wait here for a map or a job.
	work:     sync.Cond,
	// A map's caller waits here for its workers to leave, a job's joiner for
	// it to finish.
	done:     sync.Cond,
	// Open maps, oldest first, and queued jobs, oldest first.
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
	task:    Range_Proc,
	data:    rawptr,
	count:   int,
	chunks:  int,
	// The stop flag of the job the map was run from, or nil.
	stop:    ^bool,
	// The next chunk to claim, atomic; past the last once all are claimed.
	next:    int,
	// Workers in the map, and whether its caller waits for them to leave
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
	// Optional. Once set (atomically), maps run from inside the job, and
	// from inside their ranges, claim no more chunks and return true; ranges
	// already running finish. The job's own code reads it too.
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
// own maps.
default_threads :: proc() -> int {
	return max(os.get_processor_core_count() - 1, 0)
}

// Starts `threads` High threads, and Low threads as the CPU calls for (see
// the package doc), at least one and at most `threads`. With none, maps and
// jobs run on the calling thread. False, with nothing started, if the OS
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

// Stops the threads once the jobs they run return. No map may be open and no
// job queued.
pool_destroy :: proc(p: ^Pool) {
	for &s in p.sets {
		sync.lock(&s.mutex)
		assert(s.maps.head == nil, "a map is open while its pool is destroyed")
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

// Calls task over non-empty, disjoint, contiguous ranges covering
// 0 ..< count, on the calling thread and on its priority's threads, and
// returns when all have finished. Any thread may run maps at once, and a
// range may run maps of its own: the caller runs its own map's chunks until
// none are left, so a map finishes even when every worker is busy.
//
// Run from inside a job whose stop flag is set, it claims no more chunks and
// returns true once the ranges already running finish: what the ranges
// write is then incomplete.
run :: proc(p: ^Pool, count: int, task: Range_Proc, data: rawptr) -> (stopped: bool) {
	if count <= 0 do return false
	s := &p.sets[current]
	if len(s.threads) == 0 || count == 1 {
		if is_stopped(current_stop) do return true
		task(data, 0, count)
		return false
	}
	m := Map{task = task, data = data, count = count, chunks = min(count, CHUNKS_PER_THREAD * (len(s.threads) + 1)), stop = current_stop}
	sync.lock(&s.mutex)
	// The map lives on this stack: it leaves the list below, before run
	// returns.
	push(&s.maps, (^Map)(rawptr(&m)))
	wake := min(m.chunks - 1, s.idle)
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
	// Every claim that found a chunk ran it, and only a stop leaves one
	// unclaimed.
	return sync.atomic_load(&m.next) < m.chunks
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

// Runs the map's chunks until none are left or its stop flag is set, with
// that flag as this thread's for maps the ranges run.
@(private)
drain :: proc(m: ^Map) {
	was_stop := current_stop
	current_stop = m.stop
	defer current_stop = was_stop
	base, extra := m.count / m.chunks, m.count % m.chunks
	for !is_stopped(m.stop) {
		i := sync.atomic_add(&m.next, 1)
		if i >= m.chunks do return
		first := i * base + min(i, extra)
		m.task(m.data, first, first + base + (i < extra ? 1 : 0))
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

// The oldest open map with chunks left to claim.
@(private)
open_map :: proc(s: ^Set) -> ^Map {
	for m := s.maps.head; m != nil; m = m.link {
		if sync.atomic_load(&m.next) < m.chunks do return m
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
