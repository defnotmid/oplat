// Threads for an app and the libraries it runs, as lanes: threads that run
// the same code in step, each on its share of the work.
//
// Code written for lanes asks which lane it is (lane_here), takes its share
// (lane_range, or items claimed from a counter the lanes share), and meets
// the other lanes at sync points (lane_sync), where one lane can hand the
// rest what it worked out (lane_broadcast). On a thread that is no lane of
// anything there is one lane and those calls do nothing, so the same code
// runs alone. It takes no pool: whoever starts the lanes decides how many
// there are. run_lanes starts them for one call and returns when they are
// done. An Async keeps them, for work that outlives a frame: the caches'
// builds.
//
// The threads are lanes 0 ..< n of one loop. Each turn of it is a tick, and
// every lane runs the same tick, meeting the others at sync points: the
// caches' expired entries are evicted, a share of each cache per lane; then
// the builds asked for since the last tick run, High before Low. A wide build
// runs on every lane at once, one build at a time; thin builds are claimed
// one each from a counter. When a High build is asked for while Low ones
// run, the Low builds not yet started go back to wait for the next tick. A
// build that needs an entry another build has yet to make gives up its turn
// (Cache_Status.Retry) and runs again next tick, after the one it needs.
//
// Nothing outside the lanes waits for a tick: a lookup returns what the
// cache holds and asks for a build. With nothing asked for, the lanes wake
// once a second to evict.
//
// A wide build is code written for lanes, run on all of the Async's. In a
// thin build there is one lane, so the same code builds either way.
package work

import "base:intrinsics"
import "base:runtime"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"

Priority :: enum u8 {
	// Work the user waits to see.
	High,
	// Prefetch: it runs once the High builds of a tick are done, and gives
	// way to a High build asked for meanwhile.
	Low,
}

// Made by the app and passed by pointer. It must not move after async_init,
// as its threads point into it.
Async :: struct {
	allocator:   runtime.Allocator,
	threads:     []^thread.Thread,
	starts:      []Async_Start,
	barrier:     Barrier,
	broadcast:   Broadcast,
	start:       sync.Futex,
	// Builds asked for, by priority, and the ones the running tick took.
	batches:     [Priority]Batch,
	tasks:       [Priority]Task,
	// Counts what the lanes are asked to do; lane 0 sleeps while it has seen
	// it all.
	wake:        sync.Futex,
	// A High build is asked for that the running tick didn't take (atomic).
	high:        bool,
	exit:        bool,
	// Lane 0's reading of `exit` for the tick just run, which every lane acts on.
	leaving:     bool,
	// Goes up at the end of a tick that leaves nothing asked for (atomic). An
	// entry a build reads stays until it does, so it is there for the retry.
	request_gen: u64,
	// The app's frames, counted by async_tick. An entry expires only once
	// frames have passed since its last use, so a stalled app evicts nothing.
	tick:        u64,
	epoch:       time.Tick,
	// Ticks begun and ended (atomic), for the tests.
	begun:       u64,
	ended:       u64,
	// Row 0 is never handed out, so a zero handle names no cache. Rows never
	// move: a lookup reads its own row without the lock, which is shared by
	// the lanes and the cancel thread while they go over the rows, and held
	// alone to add or remove one.
	rows_rw:     sync.RW_Mutex,
	rows:        [MAX_CACHES]Async_Cache,
	used:        int, // rows handed out so far, counting row 0
	// Stops builds whose entry has expired, which no lane can do while every
	// lane is inside a build. It holds the semaphore while it looks, and the
	// semaphore is there to take only during a tick.
	canceller:   ^thread.Thread,
	cancel_sema: sync.Sema,
	cancel_stop: sync.Futex,
}

// The most caches an Async holds at once.
MAX_CACHES :: 256

// The lanes tick when a build is asked for and once in this long; the
// cancel thread looks this often while a tick runs.
@(private)
IDLE_EVERY :: time.Second
@(private)
CANCEL_EVERY :: 50 * time.Millisecond

@(private)
Async_Start :: struct {
	async: ^Async,
	lane:  int,
}

// A cache's row: where a handle finds the cache, and how the lanes reach it
// knowing nothing of its types. A free row has no table.
@(private)
Async_Cache :: struct {
	table:   rawptr,
	evict:   proc(table: rawptr),
	cancel:  proc(table: rawptr),
	stop:    proc(table: rawptr),
	destroy: proc(table: rawptr),
	// Bumped when the cache is destroyed, so its handles stop matching.
	gen:     u16,
}

// One build asked for. `run` makes the value and stores it, and returns
// whether the build gave up its turn and goes round again.
@(private)
Request :: struct {
	run:   proc(r: ^Request) -> (retry: bool),
	table: rawptr,
	node:  rawptr,
	gen:   u64,
}

@(private)
Batch :: struct {
	mutex: sync.Mutex,
	wide:  [dynamic]Request,
	thin:  [dynamic]Request,
}

// What a tick took from a batch: flat, and apart from what is asked for
// while it runs.
@(private)
Task :: struct {
	wide:      [dynamic]Request,
	thin:      [dynamic]Request,
	take:      int,  // atomic: the next thin build to claim
	cancelled: bool, // atomic: a High build is waiting, so Low ones start no more
}

// Where a set of lanes meet: a wait returns once `count` threads are in
// it. The last to arrive moves the generation on and wakes the rest, which
// leave without taking anything in turn, so a sync point costs one wake
// however many lanes there are.
@(private)
Barrier :: struct {
	count:   i32,
	arrived: i32,        // atomic: the threads waiting in this generation
	gen:     sync.Futex, // atomic: moved on when a generation's threads are all in
}

@(private)
barrier_wait :: proc(b: ^Barrier) {
	// Read before arriving: this generation can't end until this thread
	// has arrived, so the value read is the one it waits on.
	gen := sync.atomic_load(&b.gen)
	if sync.atomic_add(&b.arrived, 1) + 1 == b.count {
		sync.atomic_store(&b.arrived, 0)
		sync.atomic_add(&b.gen, 1)
		sync.futex_broadcast(&b.gen)
		return
	}
	when BARRIER_SPIN > 0 {
		for _ in 0 ..< BARRIER_SPIN {
			if sync.atomic_load(&b.gen) != gen do return
			sync.cpu_relax()
		}
	}
	for sync.atomic_load(&b.gen) == gen do sync.futex_wait(&b.gen, u32(gen))
}

// How long a lane looks for the others before it sleeps. It is each OS's
// own barrier's choice: Windows' spins this many times by default, and the
// pthread one sleeps at once.
@(private)
BARRIER_SPIN :: 2000 when ODIN_OS == .Windows else 0

// A thread's lanes, as lane_alone hands them back to its scope's end.
Lane_Ctx :: struct {
	lane:       int,
	lanes:      int,
	barrier:    ^Barrier,
	broadcast:  ^Broadcast,
	broadcasts: int, // the small broadcasts this lane has made, the same on every lane
}

// The largest value a broadcast hands over at one sync point.
BROADCAST_BYTES :: 64

// What a set of lanes broadcast through. A value of up to BROADCAST_BYTES
// is copied into one of two slots, taken in turn, and the lanes copy it out
// after the one sync point. The slot is written again two broadcasts later,
// which is past a sync point every lane reaches only once it has its copy.
// A larger value is read through `large`, from the root lane's own, which
// stays put until a second sync point. Each slot has a cache line to
// itself: the root may write the next while the lanes still read this one.
@(private)
Broadcast :: struct #align (64) {
	slots: [2][BROADCAST_BYTES]u8,
	large: rawptr,
}

@(private, thread_local)
lane_ctx: Lane_Ctx
// This thread's place among its Async's threads (nil on any other thread),
// and whether it is inside the builds of a tick.
@(private, thread_local)
worker: Maybe(int)
@(private, thread_local)
in_build: bool

// The stop flag of the build or the run_lanes call this thread is in, or nil.
@(private, thread_local)
current_stop: ^bool

// One thread fewer than the logical cores, leaving one for the thread that
// draws, and at least one.
default_threads :: proc() -> int {
	return max(os.get_processor_core_count() - 1, 1)
}

// Whether the build or the run_lanes call this thread is in has been told to
// stop: for a lane's own loop over its items. Lanes read it at different
// moments and may get different answers, so where the answer decides
// whether a lane reaches a sync point, lane 0 reads it and broadcasts it
// (lane_broadcast): a lane that skips a sync point the others wait at
// leaves them waiting.
stopped :: proc() -> bool {
	return is_stopped(current_stop)
}

@(private)
is_stopped :: proc(stop: ^bool) -> bool {
	return stop != nil && sync.atomic_load_explicit(stop, .Relaxed)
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

// Which lane the calling thread is, of how many: lane 0 of 1 on a thread
// that is no lane. Pass it on to lane_range for this lane's share.
lane_here :: proc() -> (lane, lanes: int) {
	return lane_ctx.lane, max(lane_ctx.lanes, 1)
}

// Which of its Async's threads the calling thread is, 0 ..< the thread
// count (async_init's `threads`, at least 1), and nil on any other thread.
// It is the same in a wide build and a thin one, where lane_here says lane
// 0 on every thread: it indexes what each thread keeps for itself across
// builds, such as a recorder for its uploads.
worker_idx :: proc() -> Maybe(int) {
	return worker
}

// Makes the calling thread one lane of one until the enclosing scope ends,
// when its lanes are as they were: for a lane of a wide task that runs lane
// code by itself, such as each lane decoding its own image. Inside the
// scope lane_here says (0, 1) and the sync points do nothing; stopped still
// reads the task's flag. The other lanes don't wait for it, so the scope
// ends before the next sync point they share.
@(deferred_out = lane_alone_end)
lane_alone :: proc() -> Lane_Ctx {
	was := lane_ctx
	lane_ctx = {}
	return was
}

@(private)
lane_alone_end :: proc(was: Lane_Ctx) {
	lane_ctx = was
}

// Returns once every lane has reached it.
lane_sync :: proc() {
	if lane_ctx.lanes > 1 do barrier_wait(lane_ctx.barrier)
}

// A sync point at which every lane's `v` takes the value lane `root` has in
// its own: what one lane worked out, such as a table it sized, handed to
// the rest. It is one sync point for a value of up to BROADCAST_BYTES and
// two for a larger one. Every lane makes the same broadcasts in the same
// order.
lane_broadcast :: proc(v: ^$T, root := 0) {
	c := &lane_ctx
	if c.lanes <= 1 do return
	when size_of(T) <= BROADCAST_BYTES {
		slot := &c.broadcast.slots[c.broadcasts & 1]
		c.broadcasts += 1
		if c.lane == root do intrinsics.mem_copy_non_overlapping(slot, v, size_of(T))
		barrier_wait(c.barrier)
		if c.lane != root do intrinsics.mem_copy_non_overlapping(v, slot, size_of(T))
	} else {
		if c.lane == root do c.broadcast.large = rawptr(uintptr(v))
		barrier_wait(c.barrier)
		if c.lane != root do v^ = (^T)(c.broadcast.large)^
		barrier_wait(c.barrier)
	}
}

// Runs `task(data)` on `lanes` lanes at once, lane 0 on the calling thread
// and the rest on threads started for the call, and returns when every lane
// has: for a program or a test that runs lane code with no Async. Fewer
// lanes run if the OS makes fewer threads, and one runs `task` here alone.
// `stop`, if given, is what stopped() reads on every lane. Each started
// thread has its own temp allocator, freed when it ends.
run_lanes :: proc(lanes: int, task: proc(data: rawptr), data: rawptr, stop: ^bool = nil) {
	Run :: struct {
		barrier:   Barrier,
		broadcast: Broadcast,
		// 0 until the lanes are counted, then how many there are.
		lanes:     sync.Futex,
		task:      proc(data: rawptr),
		data:      rawptr,
		stop:      ^bool,
	}
	Start :: struct {
		run:  ^Run,
		lane: int,
	}
	was, was_stop := lane_ctx, current_stop
	defer {
		lane_ctx, current_stop = was, was_stop
	}
	run := Run{task = task, data = data, stop = stop}
	lane_ctx, current_stop = {}, stop

	extra := max(lanes, 1) - 1
	starts := make([]Start, extra)
	threads := make([]^thread.Thread, extra)
	defer delete(starts)
	defer delete(threads)
	ctx := context
	ctx.temp_allocator.procedure = runtime.default_temp_allocator_proc
	ctx.temp_allocator.data = nil
	started := 0
	for _ in 0 ..< extra {
		starts[started] = {&run, started + 1}
		t := thread.create_and_start_with_poly_data(&starts[started], proc(s: ^Start) {
			defer if context.temp_allocator.procedure == runtime.default_temp_allocator_proc {
				runtime.default_temp_allocator_destroy(auto_cast context.temp_allocator.data)
			}
			r := s.run
			for sync.atomic_load(&r.lanes) == 0 do sync.futex_wait(&r.lanes, 0)
			lane_ctx = {lane = s.lane, lanes = int(sync.atomic_load(&r.lanes)), barrier = &r.barrier, broadcast = &r.broadcast}
			current_stop = r.stop
			r.task(r.data)
		}, init_context = ctx)
		if t == nil do break
		threads[started] = t
		started += 1
	}
	if started > 0 {
		run.barrier.count = i32(started + 1)
		lane_ctx = {lane = 0, lanes = started + 1, barrier = &run.barrier, broadcast = &run.broadcast}
	}
	sync.atomic_store(&run.lanes, sync.Futex(started + 1))
	sync.futex_broadcast(&run.lanes)
	task(data)
	for t in threads[:started] {
		thread.join(t)
		thread.destroy(t)
	}
}

// Starts `threads` lanes, at least one, and the cancel thread. False, with
// nothing started, if the OS made too few.
async_init :: proc(a: ^Async, threads: int, allocator := context.allocator) -> bool {
	n := max(threads, 1)
	a^ = {allocator = allocator, epoch = time.tick_now(), used = 1}
	a.barrier.count = i32(n)
	for &b in a.batches {
		b.wide = make([dynamic]Request, allocator)
		b.thin = make([dynamic]Request, allocator)
	}
	for &t in a.tasks {
		t.wide = make([dynamic]Request, allocator)
		t.thin = make([dynamic]Request, allocator)
	}
	a.threads = make([]^thread.Thread, n, allocator)
	a.starts = make([]Async_Start, n, allocator)
	// Each thread gets its own default temp allocator, whatever the caller's
	// context holds, so a tick can free it and no two threads share one.
	ctx := context
	ctx.temp_allocator.procedure = runtime.default_temp_allocator_proc
	ctx.temp_allocator.data = nil
	ok := true
	for &t, i in a.threads {
		a.starts[i] = {a, i}
		t = thread.create_and_start_with_poly_data(&a.starts[i], async_lane, init_context = ctx, name = "work async")
		ok &&= t != nil
	}
	if ok {
		a.canceller = thread.create_and_start_with_poly_data(a, async_canceller, name = "work cancel")
		ok = a.canceller != nil
	}
	// The lanes wait to hear whether all of them started: 1 to go, 2 to leave.
	sync.atomic_store(&a.start, ok ? 1 : 2)
	sync.futex_broadcast(&a.start)
	if !ok {
		for t in a.threads do if t != nil {
			thread.join(t)
			thread.destroy(t)
		}
		async_free(a)
	}
	return ok
}

// Stops every build, then the threads at the end of the tick they are in,
// and then destroys the caches left on it, as cache_destroy does: a build
// may read any cache until the threads are gone.
async_destroy :: proc(a: ^Async) {
	sync.rw_mutex_shared_lock(&a.rows_rw)
	for &row in a.rows[1:a.used] {
		if row.table != nil do row.stop(row.table)
	}
	sync.rw_mutex_shared_unlock(&a.rows_rw)
	sync.atomic_store(&a.exit, true)
	kick(a)
	for t in a.threads do if t != nil {
		thread.join(t)
		thread.destroy(t)
	}
	sync.atomic_store(&a.cancel_stop, 1)
	sync.futex_broadcast(&a.cancel_stop)
	sync.sema_post(&a.cancel_sema)
	thread.join(a.canceller)
	thread.destroy(a.canceller)
	for i in 1 ..< a.used {
		row := &a.rows[i]
		if row.table == nil do continue
		destroy := row.destroy
		destroy(async_cache_remove(a, u32(i) | u32(row.gen) << 16))
	}
	async_free(a)
}

@(private)
async_free :: proc(a: ^Async) {
	for &b in a.batches {
		delete(b.wide)
		delete(b.thin)
	}
	for &t in a.tasks {
		delete(t.wide)
		delete(t.thin)
	}
	delete(a.threads, a.allocator)
	delete(a.starts, a.allocator)
	a^ = {}
}

// Counts a frame: call it once per frame from the app's main loop, for every
// cache on `a`. It is one increment.
async_tick :: proc(a: ^Async) {
	sync.atomic_add(&a.tick, 1)
}

// Has the lanes tick again.
@(private)
kick :: proc(a: ^Async) {
	sync.atomic_add(&a.wake, 1)
	sync.futex_signal(&a.wake)
}

@(private)
async_lane :: proc(start: ^Async_Start) {
	defer if context.temp_allocator.procedure == runtime.default_temp_allocator_proc {
		runtime.default_temp_allocator_destroy(auto_cast context.temp_allocator.data)
	}
	a := start.async
	lane := start.lane
	for sync.atomic_load(&a.start) == 0 do sync.futex_wait(&a.start, 0)
	if sync.atomic_load(&a.start) == 2 do return
	lane_ctx = {lane = lane, lanes = len(a.threads), barrier = &a.barrier, broadcast = &a.broadcast}
	worker = lane
	seen := u32(0)
	for {
		if lane == 0 {
			if u32(sync.atomic_load(&a.wake)) == seen && !sync.atomic_load(&a.exit) {
				sync.futex_wait_with_timeout(&a.wake, seen, IDLE_EVERY)
			}
			seen = u32(sync.atomic_load(&a.wake))
		}
		lane_sync()

		did_work := async_run_tick(a)
		if !did_work && context.temp_allocator.procedure == runtime.default_temp_allocator_proc {
			runtime.default_temp_allocator_destroy(auto_cast context.temp_allocator.data)
		} else {
			free_all(context.temp_allocator)
		}

		lane_sync()
		if lane == 0 {
			sync.atomic_add(&a.ended, 1)
			a.leaving = sync.atomic_load(&a.exit)
		}
		lane_sync()
		if a.leaving do break
	}
}

@(private)
requeue :: proc(a: ^Async, priority: Priority, wide, thin: []Request) {
	b := &a.batches[priority]
	sync.lock(&b.mutex)
	append(&b.wide, ..wide)
	append(&b.thin, ..thin)
	sync.unlock(&b.mutex)
	kick(a)
}

// One tick, run by every lane.
@(private)
async_run_tick :: proc(a: ^Async) -> (did_work: bool) {
	lane, _ := lane_here()

	// The cancel thread may look from here to the end of the tick.
	if lane == 0 {
		sync.atomic_add(&a.begun, 1)
		sync.sema_post(&a.cancel_sema)
	}

	// Evict, each lane a share of every cache.
	sync.rw_mutex_shared_lock(&a.rows_rw)
	for &row in a.rows[1:a.used] {
		if row.table != nil do row.evict(row.table)
	}
	sync.rw_mutex_shared_unlock(&a.rows_rw)

	// Take what was asked for: the batch's tables and the last tick's swap,
	// so the tick's are flat and what is asked for meanwhile lands apart.
	if lane == 0 {
		for &b, priority in a.batches {
			t := &a.tasks[priority]
			clear(&t.wide)
			clear(&t.thin)
			sync.lock(&b.mutex)
			b.wide, t.wide = t.wide, b.wide
			b.thin, t.thin = t.thin, b.thin
			if priority == .High do sync.atomic_store(&a.high, false)
			sync.unlock(&b.mutex)
			sync.atomic_store(&t.take, 0)
			sync.atomic_store(&t.cancelled, false)
		}
	}
	lane_sync()

	for &t in a.tasks {
		if len(t.wide) > 0 || len(t.thin) > 0 {
			did_work = true
			break
		}
	}

	in_build = true
	for &t, priority in a.tasks {
		// Wide builds, one at a time on every lane.
		done_wide := 0
		for &r, i in t.wide {
			lane_sync()
			if lane == 0 && priority == .Low && i != 0 && sync.atomic_load(&a.high) {
				sync.atomic_store(&t.cancelled, true)
			}
			lane_sync()
			if sync.atomic_load(&t.cancelled) do break

			retry := r.run(&r)
			if retry && lane == 0 do requeue(a, priority, []Request{r}, nil)

			lane_sync()
			done_wide += 1
		}
		lane_sync()

		// Thin builds, each lane claiming the next and building it alone.
		for {
			if priority == .Low && sync.atomic_load(&t.take) >= len(t.thin) / 2 && sync.atomic_load(&a.high) {
				sync.atomic_store(&t.cancelled, true)
			}
			if sync.atomic_load(&t.cancelled) do break
			i := sync.atomic_add(&t.take, 1)
			if i >= len(t.thin) do break
			r := &t.thin[i]

			retry: bool
			{
				lane_alone()
				retry = r.run(r)
			}

			if retry do requeue(a, priority, nil, []Request{r^})
		}
		lane_sync()

		// Low builds a High one cut short wait for the next tick.
		if lane == 0 && priority == .Low {
			done_thin := min(sync.atomic_load(&t.take), len(t.thin))
			if done_wide < len(t.wide) || done_thin < len(t.thin) {
				requeue(a, priority, t.wide[done_wide:], t.thin[done_thin:])
			}
		}
		lane_sync()
	}
	in_build = false

	if lane == 0 {
		asked := 0
		for &b in a.batches {
			sync.lock(&b.mutex)
			asked += len(b.wide) + len(b.thin)
			sync.unlock(&b.mutex)
		}
		if asked == 0 do sync.atomic_add(&a.request_gen, 1)
		sync.sema_wait(&a.cancel_sema)
	}
	return
}

@(private)
async_canceller :: proc(a: ^Async) {
	for {
		// Woken early only by async_destroy.
		sync.futex_wait_with_timeout(&a.cancel_stop, 0, CANCEL_EVERY)
		if sync.atomic_load(&a.cancel_stop) != 0 do break
		sync.sema_wait(&a.cancel_sema)
		if sync.atomic_load(&a.cancel_stop) != 0 do break
		sync.rw_mutex_shared_lock(&a.rows_rw)
		for &row in a.rows[1:a.used] {
			if row.table != nil do row.cancel(row.table)
		}
		sync.rw_mutex_shared_unlock(&a.rows_rw)
		sync.sema_post(&a.cancel_sema)
	}
}

// Gives a cache the lowest free row. False if every row is taken.
@(private)
async_cache_add :: proc(a: ^Async, table: rawptr, evict, cancel, stop, destroy: proc(table: rawptr)) -> (handle: u32, ok: bool) {
	sync.guard(&a.rows_rw)
	slot := 1
	for slot < a.used && a.rows[slot].table != nil do slot += 1
	if slot == MAX_CACHES do return 0, false
	a.used = max(a.used, slot + 1)
	row := &a.rows[slot]
	row.table, row.evict, row.cancel, row.stop, row.destroy = table, evict, cancel, stop, destroy
	return u32(slot) | u32(row.gen) << 16, true
}

// The cache a handle names. Its row is the handle's until the cache is
// destroyed, which no lookup may run beside.
@(private)
async_cache_table :: #force_inline proc(a: ^Async, handle: u32) -> rawptr {
	slot := handle & 0xffff
	assert(slot < MAX_CACHES, "no such cache")
	row := &a.rows[slot]
	assert(row.table != nil && row.gen == u16(handle >> 16), "no such cache: a zero handle, or one already destroyed")
	return row.table
}

// Frees a cache's row and returns its table. The lanes and the cancel thread
// are out of the rows while it does, and don't find the cache after.
@(private)
async_cache_remove :: proc(a: ^Async, handle: u32) -> rawptr {
	sync.guard(&a.rows_rw)
	table := async_cache_table(a, handle)
	row := &a.rows[handle & 0xffff]
	row.table = nil
	row.gen += 1
	return table
}

// Waits for a tick that begins after the call to end: for the tests, which
// check what a tick left. False if none does in 5 s.
@(private)
async_settle :: proc(a: ^Async) -> bool {
	want := sync.atomic_load(&a.begun) + 1
	kick(a)
	for _ in 0 ..< 50_000 {
		if sync.atomic_load(&a.ended) >= want do return true
		time.sleep(100 * time.Microsecond)
	}
	return false
}
