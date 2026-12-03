package work

import "base:runtime"
import "core:log"
import "core:slice"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// Where and at which priority each index of a map ran.
@(private = "file")
Trace :: struct {
	visits:   [64]i32,
	thread:   [64]int,
	priority: [64]Priority,
	stop:     [64]^bool,
	ranges:   i32,
	bad:      i32,
}

@(private = "file")
trace :: proc(data: rawptr, first, end: int) {
	tr := (^Trace)(data)
	if first < 0 || first >= end || end > len(tr.visits) {
		sync.atomic_add(&tr.bad, 1)
		return
	}
	for i in first ..< end {
		tr.thread[i] = sync.current_thread_id()
		tr.priority[i] = current
		tr.stop[i] = current_stop
		sync.atomic_add(&tr.visits[i], 1)
	}
	sync.atomic_add(&tr.ranges, 1)
}

// Jobs that block until the gate opens, to keep a set's threads busy.
@(private = "file")
Gate :: struct {
	started: int,
	open:    int,
}

@(private = "file")
block :: proc(data: rawptr) {
	g := (^Gate)(data)
	sync.atomic_add(&g.started, 1)
	for sync.atomic_load(&g.open) == 0 do time.sleep(time.Millisecond)
}

// Waits up to 10 s for the counter to reach n.
@(private = "file")
reaches :: proc(counter: ^int, n: int) -> bool {
	for _ in 0 ..< 10_000 {
		if sync.atomic_load(counter) >= n do return true
		time.sleep(time.Millisecond)
	}
	return false
}

@(private = "file")
set_ids :: proc(s: ^Set) -> (ids: [16]int) {
	for t, i in s.threads do ids[i] = t.id
	return
}

// Each index is visited once, in non-empty, disjoint ranges, with no
// threads, one and three in each set.
@(test)
test_run_covers :: proc(t: ^testing.T) {
	for threads in ([]int{0, 1, 3}) {
		p: Pool
		if !testing.expect(t, pool_init(&p, threads)) do return
		defer pool_destroy(&p)
		for count in ([]int{0, 1, 2, 7, 64}) {
			tr: Trace
			testing.expect(t, !run(&p, count, trace, &tr), "a map that ran every range returned stopped")
			testing.expect_value(t, tr.bad, 0)
			for v, i in tr.visits {
				if !testing.expectf(t, v == (i < count ? 1 : 0), "%d threads, count %d: index %d visited %d times", threads, count, i, v) do break
			}
			testing.expect(t, count == 0 || (tr.ranges >= 1 && int(tr.ranges) <= count))
		}
	}
}

// Maps from four threads at once, 200 each, on one pool all finish whole.
@(test)
test_concurrent_maps :: proc(t: ^testing.T) {
	p: Pool
	if !testing.expect(t, pool_init(&p, 3)) do return
	defer pool_destroy(&p)
	Caller :: struct {
		p:      ^Pool,
		visits: [500]i32,
	}
	add :: proc(data: rawptr, first, end: int) {
		visits := (^[500]i32)(data)
		for i in first ..< end do sync.atomic_add(&visits[i], 1)
	}
	callers: [4]Caller
	threads: [4]^thread.Thread
	for &c, i in callers {
		c.p = &p
		threads[i] = thread.create_and_start_with_poly_data(&c, proc(c: ^Caller) {
			for _ in 0 ..< 200 do run(c.p, len(c.visits), add, &c.visits)
		})
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	for &c in callers {
		testing.expect(t, slice.all_of(c.visits[:], 200), "a concurrent map missed or repeated an index")
	}
}

// A map whose ranges run maps of their own, on the caller and on workers
// alike, finishes: each waiting thread runs its own map's chunks.
@(test)
test_nested_maps :: proc(t: ^testing.T) {
	p: Pool
	if !testing.expect(t, pool_init(&p, 3)) do return
	defer pool_destroy(&p)
	Outer :: struct {
		p:    ^Pool,
		rows: [16]Trace,
	}
	outer :: proc(data: rawptr, first, end: int) {
		o := (^Outer)(data)
		for i in first ..< end do run(o.p, len(o.rows[i].visits), trace, &o.rows[i])
	}
	o := Outer{p = &p}
	run(&p, len(o.rows), outer, &o)
	for &row in o.rows {
		testing.expect(t, slice.all_of(row.visits[:], 1), "a nested map missed or repeated an index")
		testing.expect(t, slice.all_of(row.priority[:], Priority.High), "a nested map from High work ran Low")
	}
}

// Ranges that ignore their bounds, take rows from a shared counter and spin
// until the row above is done (as VP9's loop filter does) finish with any
// number of threads, as each range runs to its end on a thread of its own.
@(test)
test_spinning_ranges :: proc(t: ^testing.T) {
	Rows :: struct {
		next: int,
		done: [256]i32,
	}
	spin :: proc(data: rawptr, first, end: int) {
		r := (^Rows)(data)
		for {
			row := sync.atomic_add(&r.next, 1)
			if row >= len(r.done) do return
			if row > 0 do for sync.atomic_load(&r.done[row - 1]) == 0 do sync.cpu_relax()
			sync.atomic_store(&r.done[row], 1)
		}
	}
	for threads in ([]int{0, 1, 3}) {
		p: Pool
		if !testing.expect(t, pool_init(&p, threads)) do return
		rows: Rows
		run(&p, 8, spin, &rows)
		testing.expect(t, slice.all_of(rows.done[:], 1), "a spinning map left rows undone")
		pool_destroy(&p)
	}
}

// A map from a thread outside the pool runs High, on that thread and on the
// High threads only.
@(test)
test_map_outside_runs_high :: proc(t: ^testing.T) {
	p: Pool
	if !testing.expect(t, pool_init(&p, 3)) do return
	defer pool_destroy(&p)
	tr: Trace
	run(&p, len(tr.visits), trace, &tr)
	ids := set_ids(&p.sets[.High])
	here := sync.current_thread_id()
	testing.expect(t, slice.all_of(tr.priority[:], Priority.High))
	for id in tr.thread {
		if !testing.expectf(t, id == here || slice.contains(ids[:3], id), "a High map ran on thread %d, outside the High set", id) do break
	}
}

// A Low job that runs a map while every other Low thread is busy (as an
// export splitting its rows does) finishes: the job's thread runs every
// chunk itself, at Low, and no High thread takes one.
@(test)
test_low_job_map_with_busy_workers :: proc(t: ^testing.T) {
	p: Pool
	if !testing.expect(t, pool_init(&p, 3)) do return
	defer pool_destroy(&p)
	low := len(p.sets[.Low].threads)
	gate: Gate
	blockers := make([]Job, low - 1)
	defer delete(blockers)
	for &b in blockers {
		b = {procedure = block, data = &gate}
		spawn(&p, &b, .Low)
	}
	defer for &b in blockers do join(&b)
	defer sync.atomic_store(&gate.open, 1)
	if !testing.expect(t, reaches(&gate.started, low - 1), "the blockers never started") do return

	Export :: struct {
		p:      ^Pool,
		thread: int,
		tr:     Trace,
	}
	export :: proc(data: rawptr) {
		e := (^Export)(data)
		e.thread = sync.current_thread_id()
		run(e.p, len(e.tr.visits), trace, &e.tr)
	}
	e := Export{p = &p}
	never: bool
	job := Job{procedure = export, data = &e, stop = &never}
	spawn(&p, &job, .Low)
	finished := false
	for _ in 0 ..< 10_000 {
		if finished = is_done(&job); finished do break
		time.sleep(time.Millisecond)
	}
	if !testing.expect(t, finished, "a Low job's map never finished while the other Low threads were busy") do return
	ids := set_ids(&p.sets[.Low])
	testing.expect(t, slice.contains(ids[:low], e.thread), "the Low job ran outside the Low set")
	testing.expect(t, slice.all_of(e.tr.visits[:], 1))
	testing.expect(t, slice.all_of(e.tr.thread[:], e.thread), "a chunk of the Low job's map ran on another thread")
	testing.expect(t, slice.all_of(e.tr.priority[:], Priority.Low), "a chunk of the Low job's map ran High")
	testing.expect(t, slice.all_of(e.tr.stop[:], &never), "a chunk of the Low job's map didn't see its stop flag")
}

// Joining a job no thread has taken runs it on the joining thread, at the
// job's priority: its map goes to the job's set.
@(test)
test_join_runs_queued_job :: proc(t: ^testing.T) {
	p: Pool
	if !testing.expect(t, pool_init(&p, 3)) do return
	defer pool_destroy(&p)
	gate: Gate
	blockers := make([]Job, len(p.sets[.Low].threads))
	defer delete(blockers)
	for &b in blockers {
		b = {procedure = block, data = &gate}
		spawn(&p, &b, .Low)
	}
	defer for &b in blockers do join(&b)
	defer sync.atomic_store(&gate.open, 1)
	if !testing.expect(t, reaches(&gate.started, len(blockers)), "the blockers never started") do return

	Inner :: struct {
		p:  ^Pool,
		tr: Trace,
	}
	inner :: proc(data: rawptr) {
		i := (^Inner)(data)
		run(i.p, len(i.tr.visits), trace, &i.tr)
	}
	in_job := Inner{p = &p}
	job := Job{procedure = inner, data = &in_job}
	spawn(&p, &job, .Low)
	join(&job)
	testing.expect(t, is_done(&job))
	testing.expect(t, slice.all_of(in_job.tr.visits[:], 1))
	testing.expect(t, slice.all_of(in_job.tr.thread[:], sync.current_thread_id()), "the queued job didn't run on its joiner")
	testing.expect(t, slice.all_of(in_job.tr.priority[:], Priority.Low), "the joined Low job's map ran High")
	testing.expect_value(t, current, Priority.High)
}

// A job runs once per spawn and may be spawned again once done; with no
// threads it runs within spawn.
@(test)
test_job_reuse :: proc(t: ^testing.T) {
	count :: proc(data: rawptr) {sync.atomic_add((^int)(data), 1)}
	for threads in ([]int{0, 2}) {
		p: Pool
		if !testing.expect(t, pool_init(&p, threads)) do return
		n := 0
		job := Job{procedure = count, data = &n}
		spawn(&p, &job, .Low)
		if threads == 0 do testing.expect(t, is_done(&job), "with no threads a job runs within spawn")
		join(&job)
		spawn(&p, &job, .High)
		join(&job)
		testing.expect_value(t, n, 2)
		pool_destroy(&p)
	}
}

// Idle threads sleep until work is pushed: none wakes with nothing pushed,
// at the start or once a map's threads are back asleep. A thread signalled
// for a map may run after the map is done, find nothing and sleep again, so
// the threads have settled once all are idle and none has woken for 50 ms.
@(test)
test_idle_threads_sleep :: proc(t: ^testing.T) {
	p: Pool
	if !testing.expect(t, pool_init(&p, 3)) do return
	defer pool_destroy(&p)
	idle_wakes :: proc(p: ^Pool) -> (wakes: int, all_idle: bool) {
		all_idle = true
		for &s in p.sets {
			sync.lock(&s.mutex)
			wakes += s.wakes
			all_idle &&= s.idle == len(s.threads)
			sync.unlock(&s.mutex)
		}
		return
	}
	settle :: proc(p: ^Pool) -> (wakes: int, ok: bool) {
		quiet, last := 0, -1
		for _ in 0 ..< 10_000 {
			all_idle: bool
			wakes, all_idle = idle_wakes(p)
			quiet = all_idle && wakes == last ? quiet + 1 : 0
			last = wakes
			if quiet == 50 do return wakes, true
			time.sleep(time.Millisecond)
		}
		return
	}
	before, ok := settle(&p)
	if !testing.expect(t, ok, "the threads never went idle") do return
	testing.expect_value(t, before, 0)
	time.sleep(200 * time.Millisecond)
	after, _ := idle_wakes(&p)
	testing.expect_value(t, after, before)

	tr: Trace
	run(&p, len(tr.visits), trace, &tr)
	before, ok = settle(&p)
	if !testing.expect(t, ok, "the threads never went idle after a map") do return
	time.sleep(200 * time.Millisecond)
	after, _ = idle_wakes(&p)
	testing.expect_value(t, after, before)
}

// A map run from inside a job whose stop flag is set claims no chunks and
// returns stopped, with threads or none; and once a range sets the flag, the
// map claims no more chunks, the ranges already running finish whole, and a
// map their ranges run sees the flag.
@(test)
test_stopped_job_map :: proc(t: ^testing.T) {
	Stopped :: struct {
		p:       ^Pool,
		stop:    bool,
		stopped: bool,
		tr:      Trace,
	}
	at_once :: proc(data: rawptr) {
		s := (^Stopped)(data)
		s.stopped = run(s.p, len(s.tr.visits), trace, &s.tr)
	}
	for threads in ([]int{0, 3}) {
		p: Pool
		if !testing.expect(t, pool_init(&p, threads)) do return
		s := Stopped{p = &p, stop = true}
		job := Job{procedure = at_once, data = &s, stop = &s.stop}
		spawn(&p, &job, .Low)
		join(&job)
		testing.expect(t, s.stopped, "a stopped job's map didn't return stopped")
		testing.expect(t, slice.all_of(s.tr.visits[:], 0), "a stopped job's map claimed a chunk")
		pool_destroy(&p)
	}

	Midway :: struct {
		p:       ^Pool,
		stop:    bool,
		stopped: bool,
		visits:  [64]i32,
		nested:  [64]i32,
	}
	// The first range sets the flag, and the others claimed before it wait
	// for it, so few run; each runs a map of its own, which returns stopped.
	slow :: proc(data: rawptr, first, end: int) {
		m := (^Midway)(data)
		if first == 0 do sync.atomic_store(&m.stop, true)
		for !sync.atomic_load(&m.stop) do time.sleep(100 * time.Microsecond)
		for i in first ..< end {
			sync.atomic_add(&m.visits[i], 1)
			Nested :: struct {
				n: ^i32,
			}
			one :: proc(data: rawptr, first, end: int) {sync.atomic_add((^Nested)(data).n, 1)}
			if !run(m.p, 2, one, &Nested{&m.nested[i]}) do sync.atomic_add(&m.nested[i], 100)
		}
	}
	midway :: proc(data: rawptr) {
		m := (^Midway)(data)
		m.stopped = run(m.p, len(m.visits), slow, m)
	}
	p: Pool
	if !testing.expect(t, pool_init(&p, 3)) do return
	defer pool_destroy(&p)
	m := Midway{p = &p}
	job := Job{procedure = midway, data = &m, stop = &m.stop}
	spawn(&p, &job, .Low)
	join(&job)
	testing.expect(t, m.stopped, "a map whose range set the stop flag didn't return stopped")
	ran := 0
	for v in m.visits do ran += int(v)
	testing.expectf(t, ran > 0 && ran < len(m.visits), "%d of %d indices ran after the first range set the stop flag", ran, len(m.visits))
	// The chunks are 4 indices each: a chunk that ran, ran whole.
	for c in 0 ..< len(m.visits) / 4 {
		chunk := m.visits[c * 4:][:4]
		testing.expect(t, slice.all_of(chunk, 0) || slice.all_of(chunk, 1), "a chunk ran in part")
	}
	testing.expect(t, slice.all_of(m.nested[:], 0), "a map run from a stopped job's range claimed a chunk")
}

// A thread's temp allocator is freed down to its first block once the thread
// goes idle: scratch a job left there is gone before its next work.
@(test)
test_idle_frees_temp :: proc(t: ^testing.T) {
	p: Pool
	if !testing.expect(t, pool_init(&p, 1)) do return
	defer pool_destroy(&p)
	Arena_State :: struct {
		thread: int,
		used:   uint,
		blocks: int,
	}
	state :: proc() -> (s: Arena_State) {
		a := &(^runtime.Default_Temp_Allocator)(context.temp_allocator.data).arena
		s.thread, s.used = sync.current_thread_id(), a.total_used
		for b := a.curr_block; b != nil; b = b.prev do s.blocks += 1
		return
	}
	Probe :: struct {
		before, after: Arena_State,
	}
	// Two allocations larger than the arena's 4 MB blocks take a block each.
	grow :: proc(data: rawptr) {
		_ = make([]byte, 6 * runtime.Megabyte, context.temp_allocator)
		_ = make([]byte, 6 * runtime.Megabyte, context.temp_allocator)
		(^Probe)(data).before = state()
	}
	look :: proc(data: rawptr) {(^Probe)(data).after = state()}
	idle :: proc(p: ^Pool) -> bool {
		for _ in 0 ..< 10_000 {
			s := &p.sets[.Low]
			sync.lock(&s.mutex)
			all := s.idle == len(s.threads)
			sync.unlock(&s.mutex)
			if all do return true
			time.sleep(time.Millisecond)
		}
		return false
	}
	done :: proc(job: ^Job) -> bool {
		for _ in 0 ..< 10_000 {
			if is_done(job) do return true
			time.sleep(time.Millisecond)
		}
		return false
	}
	pr: Probe
	// Polled rather than joined, so the pool's thread runs both jobs.
	first := Job{procedure = grow, data = &pr}
	spawn(&p, &first, .Low)
	if !testing.expect(t, done(&first) && idle(&p), "the first job never finished") do return
	second := Job{procedure = look, data = &pr}
	spawn(&p, &second, .Low)
	if !testing.expect(t, done(&second), "the second job never finished") do return
	testing.expect_value(t, pr.after.thread, pr.before.thread)
	testing.expect(t, pr.before.used > 0 && pr.before.blocks == 2, "the first job's scratch didn't take two blocks")
	testing.expect_value(t, pr.after.used, 0)
	testing.expect_value(t, pr.after.blocks, 1)
}

// The sets' sizes: High as asked, Low from the CPU within it, none with no
// threads; the cores the CPU reports are logged, to read on each machine.
@(test)
test_set_sizes :: proc(t: ^testing.T) {
	physical, efficiency, ok := _cores()
	testing.expect(t, ok, "the OS reported no cores")
	testing.expect(t, physical >= 1 && efficiency >= 0)
	log.infof("%d physical cores, %d efficiency CPUs: a Low set of %d with %d High", physical, efficiency, low_threads(default_threads()), default_threads())
	for threads in ([]int{0, 1, 3, default_threads()}) {
		p: Pool
		if !testing.expect(t, pool_init(&p, threads)) do return
		testing.expect_value(t, len(p.sets[.High].threads), threads)
		low := len(p.sets[.Low].threads)
		testing.expectf(t, low >= min(threads, 1) && low <= threads, "%d threads: a Low set of %d", threads, low)
		pool_destroy(&p)
	}
}
