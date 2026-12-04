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
import "core:time"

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
	// The app's frames, counted by pool_tick. A cache entry expires only once
	// frames have passed since its last use, so a stalled app evicts nothing.
	tick:      u64,
	epoch:     time.Tick,
	caches:    Pool_Caches,
}

// The caches on a pool, and the two things the pool does for them all. A
// sweep job on the Low set evicts their expired entries, so `destroy` runs
// on pool threads, as `make` does. A cancel thread stops builds whose entry
// has expired: every pool thread may be inside a build, so none of them can
// be the one to notice. It runs none of a cache's own code, and is blocked
// whenever no build is in flight.
@(private)
Pool_Caches :: struct {
	mutex:      sync.Mutex,
	// A cache waits here to leave while the sweep job is inside it.
	left:       sync.Cond,
	// Row 0 is never handed out, so a zero handle names no cache. Rows never
	// move: a lookup reads its own row without the mutex.
	rows:       [MAX_CACHES]Pool_Cache,
	used:       int, // rows handed out so far, counting row 0
	count:      int, // atomic, for pool_tick
	// One sweep at a time, and at most one per tick unless a second has passed.
	sweep:      Job,
	sweeping:   bool, // atomic
	swept_tick: u64, // atomic
	swept_ns:   i64, // atomic, since the pool's epoch
	// Started with the first cache; none on a pool with no threads.
	canceller:  ^thread.Thread,
	building:   sync.Futex, // builds in flight, which the cancel thread sleeps on at zero
	stop:       sync.Futex,
}

// A cache's row in its pool's table: where a handle finds the cache, and how
// the pool reaches it knowing nothing of its types. A free row has no table.
@(private)
Pool_Cache :: struct {
	table:   rawptr,
	evict:   proc(table: rawptr),
	cancel:  proc(table: rawptr),
	destroy: proc(table: rawptr),
	// Bumped when the cache is destroyed, so its handles stop matching.
	gen:     u16,
	// The sweep job is inside `evict`, under the table's mutex.
	busy:    bool,
}

// The most caches a pool holds at once.
MAX_CACHES :: 256

// The sweep job runs when a build is asked for, once per tick, and when a
// second has passed since the last; the cancel thread looks every 50 ms
// while builds run.
@(private)
SWEEP_EVERY :: time.Second
@(private)
CANCEL_EVERY :: 50 * time.Millisecond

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
// Whether this is one of a pool's threads.
@(private, thread_local)
in_worker: bool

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
	p^ = {allocator = allocator, epoch = time.tick_now()}
	names := [Priority]string{.High = "work high", .Low = "work low"}
	counts := [Priority]int{.High = threads, .Low = low_threads(threads)}
	// Each thread gets its own default temp allocator (core:thread gives the
	// default one per-thread state), whatever the caller's context holds, so
	// the pool can free it and no two threads share one.
	ctx := context
	ctx.temp_allocator.procedure = runtime.default_temp_allocator_proc
	for &s, priority in p.sets {
		s.priority = priority
		s.threads = make([]^thread.Thread, counts[priority], allocator)
		for &t in s.threads {
			t = thread.create_and_start_with_poly_data(&s, worker, init_context = ctx, name = names[priority])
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

// Destroys the caches left on the pool, as cache_destroy does, then stops the
// threads once the jobs they run return. No wide task may be open and no job
// queued.
pool_destroy :: proc(p: ^Pool) {
	r := &p.caches
	for i in 1 ..< r.used {
		row := &r.rows[i]
		if row.table == nil do continue
		destroy := row.destroy
		destroy(pool_cache_remove(p, u32(i) | u32(row.gen) << 16))
	}
	if !job_settled(&r.sweep) do join(&r.sweep)
	if r.canceller != nil {
		sync.atomic_store(&r.stop, 1)
		sync.atomic_add(&r.building, 1)
		sync.futex_broadcast(&r.stop)
		sync.futex_broadcast(&r.building)
		thread.join(r.canceller)
		thread.destroy(r.canceller)
	}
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

// Counts a frame: call it once per frame from the app's main loop, for every
// cache on the pool. It costs one increment, and once a second it queues the
// sweep that evicts expired entries (see Pool_Caches); nothing here waits.
pool_tick :: proc(p: ^Pool) {
	sync.atomic_add(&p.tick, 1)
	r := &p.caches
	if sync.atomic_load_explicit(&r.count, .Relaxed) == 0 do return
	if i64(time.tick_since(p.epoch)) - sync.atomic_load_explicit(&r.swept_ns, .Relaxed) >= i64(SWEEP_EVERY) do sweep_request(p, timed = true)
}

// Queues the sweep job unless one is queued or running, or (when a build asks
// for it) one already ran this tick: nothing new expires within a tick.
@(private)
sweep_request :: proc(p: ^Pool, timed := false) {
	r := &p.caches
	tick := sync.atomic_load(&p.tick)
	if !timed && sync.atomic_load(&r.swept_tick) == tick do return
	if _, won := sync.atomic_compare_exchange_strong(&r.sweeping, false, true); !won do return
	// The last sweep cleared the flag, but its thread may be a moment short
	// of marking the job done; this caller doesn't wait for that.
	if !job_settled(&r.sweep) {
		sync.atomic_store(&r.sweeping, false)
		return
	}
	sync.atomic_store(&r.swept_tick, tick)
	sync.atomic_store(&r.swept_ns, i64(time.tick_since(p.epoch)))
	r.sweep = {
		procedure = proc(data: rawptr) {
			p := (^Pool)(data)
			sweep_caches(p)
			sync.atomic_store(&p.caches.sweeping, false)
		},
		data = p,
	}
	spawn(p, &r.sweep, .Low)
}

// Evicts every cache's expired entries. A cache's `evict` runs its destroy
// callback, so the table's mutex isn't held across it: the row is marked
// busy instead, and a cache leaving the table waits for that to clear.
@(private)
sweep_caches :: proc(p: ^Pool) {
	r := &p.caches
	sync.lock(&r.mutex)
	for i := 1; i < r.used; i += 1 {
		e := &r.rows[i]
		if e.table == nil do continue
		e.busy = true
		sync.unlock(&r.mutex)
		e.evict(e.table)
		sync.lock(&r.mutex)
		e.busy = false
		sync.cond_broadcast(&r.left)
	}
	sync.unlock(&r.mutex)
}

// Runs a sweep on the calling thread, after any that is running: for the
// tests, which check what a sweep left.
@(private)
pool_sweep :: proc(p: ^Pool) {
	r := &p.caches
	for {
		if _, won := sync.atomic_compare_exchange_strong(&r.sweeping, false, true); won do break
		time.sleep(100 * time.Microsecond)
	}
	sweep_caches(p)
	sync.atomic_store(&r.sweeping, false)
}

// Gives a cache the lowest free row, starting the cancel thread with the
// first. False if the table is full or the OS made no thread.
@(private)
pool_cache_add :: proc(p: ^Pool, table: rawptr, evict, cancel, destroy: proc(table: rawptr)) -> (handle: u32, ok: bool) {
	r := &p.caches
	sync.guard(&r.mutex)
	r.used = max(r.used, 1)
	slot := 1
	for slot < r.used && r.rows[slot].table != nil do slot += 1
	if slot == MAX_CACHES do return 0, false
	if r.canceller == nil && len(p.sets[.High].threads) > 0 {
		r.canceller = thread.create_and_start_with_poly_data(p, canceller, name = "work cancel")
		if r.canceller == nil do return 0, false
	}
	r.used = max(r.used, slot + 1)
	row := &r.rows[slot]
	row.table, row.evict, row.cancel, row.destroy = table, evict, cancel, destroy
	sync.atomic_add(&r.count, 1)
	return u32(slot) | u32(row.gen) << 16, true
}

// The cache a handle names. Its row is the handle's until the cache is
// destroyed, which no lookup may run beside.
@(private)
pool_cache_table :: #force_inline proc(p: ^Pool, handle: u32) -> rawptr {
	slot := handle & 0xffff
	assert(slot < MAX_CACHES, "no such cache")
	row := &p.caches.rows[slot]
	assert(row.table != nil && row.gen == u16(handle >> 16), "no such cache: a zero handle, or one already destroyed")
	return row.table
}

// Frees a cache's row once no sweep is inside the cache, and returns its
// table; the cancel thread holds the mutex while it looks, so it is out too.
@(private)
pool_cache_remove :: proc(p: ^Pool, handle: u32) -> rawptr {
	r := &p.caches
	sync.guard(&r.mutex)
	table := pool_cache_table(p, handle)
	row := &r.rows[handle & 0xffff]
	for row.busy do sync.cond_wait(&r.left, &r.mutex)
	row.table = nil
	row.gen += 1
	sync.atomic_sub(&r.count, 1)
	return table
}

@(private)
pool_build_began :: proc(p: ^Pool) {
	if sync.atomic_add(&p.caches.building, 1) == 0 do sync.futex_signal(&p.caches.building)
}

@(private)
pool_build_ended :: proc(p: ^Pool) {
	sync.atomic_sub(&p.caches.building, 1)
}

@(private)
canceller :: proc(p: ^Pool) {
	r := &p.caches
	for sync.atomic_load(&r.stop) == 0 {
		if sync.atomic_load(&r.building) == 0 {
			sync.futex_wait(&r.building, 0)
			continue
		}
		// Woken early only by pool_destroy.
		sync.futex_wait_with_timeout(&r.stop, 0, CANCEL_EVERY)
		if sync.atomic_load(&r.stop) != 0 do break
		sync.lock(&r.mutex)
		for &e in r.rows[:r.used] {
			if e.table != nil do e.cancel(e.table)
		}
		sync.unlock(&r.mutex)
	}
}

// Whether the pool is through with a job: its thread marks it done a few
// instructions after its procedure returns, and until then the job is
// neither written again nor freed.
@(private)
job_settled :: #force_inline proc(job: ^Job) -> bool {
	state := sync.atomic_load_explicit(&job.state, .Acquire)
	return state == .Idle || state == .Done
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
	current, in_worker = s.priority, true
	_set_class(s.priority)

	// Whether the temp allocator has been freed since the last task.
	freed := true
	sync.lock(&s.mutex)
	for !s.stopping {
		if m := open_map(s); m != nil {
			freed = false
			m.workers += 1
			sync.unlock(&s.mutex)
			drain(m)
			sync.lock(&s.mutex)
			m.workers -= 1
			if m.workers == 0 && m.waiting do sync.cond_broadcast(&s.done)
		} else if job := s.jobs.head; job != nil {
			freed = false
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
		} else if !freed {
			// Outside the lock, which the frees would otherwise hold against
			// the next task's caller; then look for work once more.
			sync.unlock(&s.mutex)
			free_all(context.temp_allocator)
			freed = true
			sync.lock(&s.mutex)
		} else {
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
