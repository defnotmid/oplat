package work

import "base:runtime"
import "core:log"
import "core:slice"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// Where and at which priority each lane of a wide task ran.
@(private = "file")
Trace :: struct {
	visits:   [64]i32,
	lanes:    [64]int,
	thread:   [64]int,
	priority: [64]Priority,
	stop:     [64]^bool,
	bad:      i32,
}

@(private = "file")
trace_lane :: proc(data: rawptr, lane, n_lanes: int) {
	tr := (^Trace)(data)
	if lane < 0 || lane >= n_lanes || lane >= len(tr.visits) {
		sync.atomic_add(&tr.bad, 1)
		return
	}
	tr.lanes[lane] = n_lanes
	tr.thread[lane] = sync.current_thread_id()
	tr.priority[lane] = current
	tr.stop[lane] = current_stop
	sync.atomic_add(&tr.visits[lane], 1)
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

@(private = "file")
settle_idle :: proc(p: ^Pool) -> (wakes: int, ok: bool) {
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

// Each lane in 0 ..< min(count, lane_count(p)) runs once with lanes == n,
// covering 0, 1, below, equal to, and above lane_count, with 0, 1, and 3
// threads per set.
@(test)
test_lanes_covers :: proc(t: ^testing.T) {
	for threads in ([]int{0, 1, 3}) {
		p: Pool
		if !testing.expect(t, pool_init(&p, threads)) do return
		defer pool_destroy(&p)
		lc := lane_count(&p)
		for count in ([]int{0, 1, max(lc - 1, 1), lc, lc + 3, 64}) {
			tr: Trace
			expected := count <= 0 ? 0 : min(count, lc)
			lanes(&p, count, trace_lane, &tr)
			testing.expect_value(t, tr.bad, 0)
			for i in 0 ..< len(tr.visits) {
				v := tr.visits[i]
				if !testing.expectf(t, v == (i < expected ? 1 : 0), "%d threads, count %d: lane %d visited %d times", threads, count, i, v) do break
				if i < expected {
					testing.expect_value(t, tr.lanes[i], expected)
				}
			}
		}
	}
}

// No lane runs on two threads at once across repeated wide dispatches.
@(test)
test_lanes_exclusive :: proc(t: ^testing.T) {
	p: Pool
	if !testing.expect(t, pool_init(&p, 3)) do return
	defer pool_destroy(&p)
	State :: struct {
		in_use: [64]i32,
		visits: [64]i32,
		bad:    i32,
	}
	check :: proc(data: rawptr, lane, n_lanes: int) {
		s := (^State)(data)
		if sync.atomic_add(&s.in_use[lane], 1) != 0 do sync.atomic_add(&s.bad, 1)
		for _ in 0 ..< 1000 do sync.cpu_relax()
		if sync.atomic_sub(&s.in_use[lane], 1) != 1 do sync.atomic_add(&s.bad, 1)
		sync.atomic_add(&s.visits[lane], 1)
	}
	n := lane_count(&p)
	s: State
	for _ in 0 ..< 20 do lanes(&p, 16, check, &s)
	testing.expect_value(t, s.bad, 0)
	for i in 0 ..< len(s.visits) {
		testing.expect_value(t, s.visits[i], i < n ? i32(20) : 0)
	}
}

// lane_count is the pool's High threads plus the caller from any thread, and 1
// with no threads; a Low job's wide task runs at Low on at most Low's threads
// plus its caller, which its task sees as `lanes`.
@(test)
test_lanes_count_and_priority :: proc(t: ^testing.T) {
	p0: Pool
	if !testing.expect(t, pool_init(&p0, 0)) do return
	testing.expect_value(t, lane_count(&p0), 1)
	pool_destroy(&p0)

	p: Pool
	if !testing.expect(t, pool_init(&p, 3)) do return
	defer pool_destroy(&p)
	high_count := len(p.sets[.High].threads) + 1
	low_count := len(p.sets[.Low].threads) + 1
	testing.expect_value(t, lane_count(&p), high_count)
	testing.expect(t, low_count <= high_count)

	tr_high: Trace
	lanes(&p, 64, trace_lane, &tr_high)
	for i in 0 ..< high_count {
		testing.expect_value(t, tr_high.priority[i], Priority.High)
	}

	Low_Probe :: struct {
		p:     ^Pool,
		count: int,
		tr:    Trace,
	}
	lp := Low_Probe{p = &p}
	job := Job{
		procedure = proc(data: rawptr) {
			lp := (^Low_Probe)(data)
			lp.count = lane_count(lp.p)
			lanes(lp.p, 64, trace_lane, &lp.tr)
		},
		data = &lp,
	}
	spawn(&p, &job, .Low)
	join(&job)
	testing.expect_value(t, lp.count, high_count)
	for i in 0 ..< low_count {
		testing.expect_value(t, lp.tr.visits[i], 1)
		testing.expect_value(t, lp.tr.lanes[i], low_count)
		testing.expect_value(t, lp.tr.priority[i], Priority.Low)
	}
	testing.expect_value(t, lp.tr.visits[low_count], 0)
}

// count == 1 runs lane 0 on the caller and wakes no worker.
@(test)
test_lanes_count_one_no_wake :: proc(t: ^testing.T) {
	p: Pool
	if !testing.expect(t, pool_init(&p, 3)) do return
	defer pool_destroy(&p)
	before, settled := settle_idle(&p)
	if !testing.expect(t, settled, "the threads never went idle") do return

	tr: Trace
	lanes(&p, 1, trace_lane, &tr)
	after, _ := idle_wakes(&p)
	testing.expect_value(t, after, before)
	testing.expect_value(t, tr.visits[0], 1)
	testing.expect_value(t, tr.lanes[0], 1)
	testing.expect_value(t, tr.thread[0], sync.current_thread_id())
}

// Wide tasks from four threads at once, 200 each, on one pool all finish whole.
@(test)
test_concurrent_lanes :: proc(t: ^testing.T) {
	p: Pool
	if !testing.expect(t, pool_init(&p, 3)) do return
	defer pool_destroy(&p)
	Caller :: struct {
		p:      ^Pool,
		visits: [500]i32,
	}
	add :: proc(data: rawptr, lane, n_lanes: int) {
		visits := (^[500]i32)(data)
		first, end := lane_range(len(visits^), lane, n_lanes)
		for i in first ..< end do sync.atomic_add(&visits[i], 1)
	}
	callers: [4]Caller
	threads: [4]^thread.Thread
	for &c, i in callers {
		c.p = &p
		threads[i] = thread.create_and_start_with_poly_data(&c, proc(c: ^Caller) {
			for _ in 0 ..< 200 do lanes(c.p, len(c.visits), add, &c.visits)
		})
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	for &c in callers {
		testing.expect(t, slice.all_of(c.visits[:], 200), "a concurrent wide task missed or repeated an index")
	}
}

// Nested wide tasks finish with free workers and when every other worker is
// busy: each waiting thread runs its own nested lanes until none remain.
@(test)
test_nested_lanes :: proc(t: ^testing.T) {
	for threads in ([]int{1, 3}) {
		p: Pool
		if !testing.expect(t, pool_init(&p, threads)) do return
		Outer :: struct {
			p:    ^Pool,
			rows: [8]Trace,
			n:    int,
		}
		o := Outer{p = &p, n = lane_count(&p)}
		outer :: proc(data: rawptr, lane, n_lanes: int) {
			o := (^Outer)(data)
			first, end := lane_range(len(o.rows), lane, n_lanes)
			for i in first ..< end do lanes(o.p, 64, trace_lane, &o.rows[i])
		}
		lanes(&p, len(o.rows), outer, &o)
		for &row in o.rows {
			for j in 0 ..< o.n {
				testing.expect_value(t, row.visits[j], 1)
				testing.expect_value(t, row.priority[j], Priority.High)
			}
		}
		pool_destroy(&p)
	}

	// With every other Low worker busy, nested lanes inside a Low job completes
	// on the job's thread alone.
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

	Nested_Busy :: struct {
		p:      ^Pool,
		rows:   [4][16]i32,
		ok:     bool,
	}
	nb := Nested_Busy{p = &p}
	job := Job{
		procedure = proc(data: rawptr) {
			nb := (^Nested_Busy)(data)
			lanes(nb.p, 4, proc(data: rawptr, lane, n_lanes: int) {
				nb := (^Nested_Busy)(data)
				first, end := lane_range(len(nb.rows), lane, n_lanes)
				for r in first ..< end {
					lanes(nb.p, 8, proc(data: rawptr, lane, n_lanes: int) {
						row := (^[16]i32)(data)
						f, e := lane_range(len(row^), lane, n_lanes)
						for k in f ..< e do sync.atomic_add(&row[k], 1)
					}, &nb.rows[r])
				}
			}, nb)
			nb.ok = true
		},
		data = &nb,
	}
	spawn(&p, &job, .Low)
	join(&job)
	testing.expect(t, nb.ok)
	for &r in nb.rows do testing.expect(t, slice.all_of(r[:], 1))
}

// Lanes claiming rows from a shared atomic counter and spinning until row - 1
// finishes (as a loop filter does) complete on any thread count.
@(test)
test_spinning_lanes :: proc(t: ^testing.T) {
	Rows :: struct {
		next: int,
		done: [256]i32,
	}
	spin :: proc(data: rawptr, lane, n_lanes: int) {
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
		lanes(&p, 8, spin, &rows)
		testing.expect(t, slice.all_of(rows.done[:], 1), "a spinning task left rows undone")
		pool_destroy(&p)
	}
}

// A Low job running lanes while every other Low thread is busy finishes: the
// job's thread runs every lane itself, at Low, and no High thread joins.
@(test)
test_low_job_lanes_with_busy_workers :: proc(t: ^testing.T) {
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
		n:      int,
		tr:     Trace,
	}
	export :: proc(data: rawptr) {
		e := (^Export)(data)
		e.thread = sync.current_thread_id()
		e.n = len(e.p.sets[.Low].threads) + 1
		lanes(e.p, 64, trace_lane, &e.tr)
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
	if !testing.expect(t, finished, "a Low job's wide task never finished while the other Low threads were busy") do return
	for i in 0 ..< e.n {
		testing.expect_value(t, e.tr.visits[i], 1)
		testing.expect_value(t, e.tr.thread[i], e.thread)
		testing.expect_value(t, e.tr.priority[i], Priority.Low)
		testing.expect_value(t, e.tr.stop[i], &never)
	}
}

// Joining a job no thread has taken runs it on the joining thread, at the
// job's priority: its wide task goes to the job's set.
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
		n:  int,
		tr: Trace,
	}
	inner :: proc(data: rawptr) {
		i := (^Inner)(data)
		i.n = len(i.p.sets[.Low].threads) + 1
		lanes(i.p, 64, trace_lane, &i.tr)
	}
	in_job := Inner{p = &p}
	job := Job{procedure = inner, data = &in_job}
	spawn(&p, &job, .Low)
	join(&job)
	testing.expect(t, is_done(&job))
	for i in 0 ..< in_job.n {
		testing.expect_value(t, in_job.tr.visits[i], 1)
		testing.expect_value(t, in_job.tr.thread[i], sync.current_thread_id())
		testing.expect_value(t, in_job.tr.priority[i], Priority.Low)
	}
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
// at the start or once a wide task's threads are back asleep.
@(test)
test_idle_threads_sleep :: proc(t: ^testing.T) {
	p: Pool
	if !testing.expect(t, pool_init(&p, 3)) do return
	defer pool_destroy(&p)
	before, ok := settle_idle(&p)
	if !testing.expect(t, ok, "the threads never went idle") do return
	testing.expect_value(t, before, 0)
	time.sleep(200 * time.Millisecond)
	after, _ := idle_wakes(&p)
	testing.expect_value(t, after, before)

	tr: Trace
	lanes(&p, 64, trace_lane, &tr)
	before, ok = settle_idle(&p)
	if !testing.expect(t, ok, "the threads never went idle after a wide task") do return
	time.sleep(200 * time.Millisecond)
	after, _ = idle_wakes(&p)
	testing.expect_value(t, after, before)
}

// A wide task inside a job whose stop flag is set claims no lanes; setting the
// flag mid-task stops unclaimed lanes; external stop is observed by stopped()
// inside a running lane.
@(test)
test_stopped_job_lanes :: proc(t: ^testing.T) {
	Stopped :: struct {
		p:          ^Pool,
		stop:       bool,
		saw_stopped: bool,
		tr:         Trace,
	}
	at_once :: proc(data: rawptr) {
		s := (^Stopped)(data)
		s.saw_stopped = stopped()
		lanes(s.p, 64, trace_lane, &s.tr)
	}
	for threads in ([]int{0, 3}) {
		p: Pool
		if !testing.expect(t, pool_init(&p, threads)) do return
		s := Stopped{p = &p, stop = true}
		job := Job{procedure = at_once, data = &s, stop = &s.stop}
		spawn(&p, &job, .Low)
		join(&job)
		testing.expect(t, s.saw_stopped, "stopped() didn't report true inside a stopped job")
		testing.expect(t, slice.all_of(s.tr.visits[:], 0), "a stopped job's task started a lane")
		pool_destroy(&p)
	}

	// With all Low workers occupied, join runs the job on the calling thread,
	// lane 0 sets stop deterministically, and remaining lanes don't start.
	{
		p: Pool
		if !testing.expect(t, pool_init(&p, 3)) do return
		defer pool_destroy(&p)
		low := len(p.sets[.Low].threads)
		gate: Gate
		blockers := make([]Job, low)
		defer delete(blockers)
		for &b in blockers {
			b = {procedure = block, data = &gate}
			spawn(&p, &b, .Low)
		}
		defer for &b in blockers do join(&b)
		defer sync.atomic_store(&gate.open, 1)
		if !testing.expect(t, reaches(&gate.started, low), "the blockers never started") do return

		Midway :: struct {
			p:           ^Pool,
			stop:        bool,
			before_stop: bool,
			after_stop:  bool,
			nested_ran:  i32,
			ran_lanes:   i32,
		}
		m := Midway{p = &p}
		job := Job{
			procedure = proc(data: rawptr) {
				m := (^Midway)(data)
				lanes(m.p, 64, proc(data: rawptr, lane, n_lanes: int) {
					m := (^Midway)(data)
					sync.atomic_add(&m.ran_lanes, 1)
					m.before_stop = !stopped()
					sync.atomic_store(&m.stop, true)
					m.after_stop = stopped()
					lanes(m.p, 8, proc(data: rawptr, lane, n_lanes: int) {
						sync.atomic_add((^i32)(data), 1)
					}, &m.nested_ran)
				}, m)
			},
			data = &m,
			stop = &m.stop,
		}
		spawn(&p, &job, .Low)
		join(&job)
		testing.expect(t, m.before_stop)
		testing.expect(t, m.after_stop)
		testing.expect_value(t, m.nested_ran, 0)
		testing.expect_value(t, m.ran_lanes, 1)
	}

	// External stop reaches stopped() inside a running lane's claiming loop.
	p2: Pool
	if !testing.expect(t, pool_init(&p2, 2)) do return
	defer pool_destroy(&p2)
	Ext_Stop :: struct {
		p:           ^Pool,
		stop:        bool,
		started:     int,
		saw_stopped: i32,
	}
	es := Ext_Stop{p = &p2}
	ejob := Job{
		procedure = proc(data: rawptr) {
			es := (^Ext_Stop)(data)
			lanes(es.p, 2, proc(data: rawptr, lane, n_lanes: int) {
				es := (^Ext_Stop)(data)
				sync.atomic_add(&es.started, 1)
				for !stopped() do time.sleep(time.Millisecond)
				sync.atomic_add(&es.saw_stopped, 1)
			}, es)
		},
		data = &es,
		stop = &es.stop,
	}
	spawn(&p2, &ejob, .Low)
	if !testing.expect(t, reaches(&es.started, 2), "external-stop lanes never started") do return
	sync.atomic_store(&es.stop, true)
	join(&ejob)
	testing.expect_value(t, sync.atomic_load(&es.saw_stopped), i32(2))
}

// A wide task whose job stops stays open until its caller's lane returns. A
// free worker skips it and takes the set's next job, rather than retaking the
// stopped task in a loop until it closes.
@(test)
test_stopped_lanes_free_workers :: proc(t: ^testing.T) {
	p: Pool
	if !testing.expect(t, pool_init(&p, 3)) do return
	defer pool_destroy(&p)
	// The stopped job's thread and one free Low worker; the rest are blocked.
	low := len(p.sets[.Low].threads)
	if low < 2 do return
	gate: Gate
	blockers := make([]Job, low - 2)
	defer delete(blockers)
	for &b in blockers {
		b = {procedure = block, data = &gate}
		spawn(&p, &b, .Low)
	}
	defer for &b in blockers do join(&b)
	defer sync.atomic_store(&gate.open, 1)
	if !testing.expect(t, reaches(&gate.started, low - 2), "the blockers never started") do return

	Stopping :: struct {
		p:        ^Pool,
		caller:   int,
		stop:     bool,
		first:    int,
		next:     Job,
		ran:      int,
		ran_open: bool,
	}
	// The caller's first lane stops the job, so at most it and the free
	// worker's lane are claimed of the Low set's low + 1, then queues the
	// next job and waits for the free worker to run it. The free worker's
	// lane waits for that stop: were it the one to stop the job and wait,
	// the caller would be held in the task and no worker would be free.
	first_lane :: proc(data: rawptr, lane, n_lanes: int) {
		s := (^Stopping)(data)
		if sync.current_thread_id() != s.caller {
			for _ in 0 ..< 10_000 {
				if sync.atomic_load(&s.stop) do break
				time.sleep(time.Millisecond)
			}
			return
		}
		if sync.atomic_add(&s.first, 1) != 0 do return
		sync.atomic_store(&s.stop, true)
		spawn(s.p, &s.next, .Low)
		s.ran_open = reaches(&s.ran, 1)
	}
	s := Stopping{p = &p}
	s.next = {procedure = proc(data: rawptr) {sync.atomic_store(&(^Stopping)(data).ran, 1)}, data = &s}
	job := Job{
		procedure = proc(data: rawptr) {
			s := (^Stopping)(data)
			s.caller = sync.current_thread_id()
			lanes(s.p, 64, first_lane, s)
		},
		data = &s,
		stop = &s.stop,
	}
	spawn(&p, &job, .Low)
	join(&job)
	join(&s.next)
	testing.expect(t, s.ran_open, "a free worker retook a stopped wide task instead of the queued job")
}

// A nil pool behaves like a pool with no threads: lane_count(nil) == 1 and
// lanes(nil, ...) runs lane 0 of 1 on the calling thread while respecting stop.
@(test)
test_lanes_nil_pool :: proc(t: ^testing.T) {
	testing.expect_value(t, lane_count(nil), 1)

	tr0: Trace
	lanes(nil, 0, trace_lane, &tr0)
	testing.expect(t, slice.all_of(tr0.visits[:], 0))

	for count in ([]int{1, 64}) {
		tr: Trace
		lanes(nil, count, trace_lane, &tr)
		testing.expect_value(t, tr.bad, 0)
		testing.expect_value(t, tr.visits[0], 1)
		testing.expect_value(t, tr.lanes[0], 1)
		testing.expect_value(t, tr.thread[0], sync.current_thread_id())
		testing.expect(t, slice.all_of(tr.visits[1:], 0))
	}

	p: Pool
	if !testing.expect(t, pool_init(&p, 1)) do return
	defer pool_destroy(&p)
	Stopped_Nil :: struct {
		stop:        bool,
		saw_stopped: bool,
		tr:          Trace,
	}
	sn := Stopped_Nil{stop = true}
	job := Job{
		procedure = proc(data: rawptr) {
			s := (^Stopped_Nil)(data)
			s.saw_stopped = stopped()
			lanes(nil, 8, trace_lane, &s.tr)
		},
		data = &sn,
		stop = &sn.stop,
	}
	spawn(&p, &job, .Low)
	join(&job)
	testing.expect(t, sn.saw_stopped)
	testing.expect(t, slice.all_of(sn.tr.visits[:], 0))
}

// lane_range covers 0 ..< count cleanly and uneven per-item claiming visits
// every item once using lock-free per-lane scratch.
@(test)
test_lanes_claiming_and_range :: proc(t: ^testing.T) {
	for count in ([]int{0, 1, 2, 7, 100}) {
		for n_lanes in ([]int{1, 3, 4, 8}) {
			covered := 0
			for l in 0 ..< n_lanes {
				first, end := lane_range(count, l, n_lanes)
				testing.expect(t, first == covered, "lane_range gap or overlap")
				testing.expect(t, first >= 0 && first <= end && end <= count)
				covered = end
			}
			testing.expect_value(t, covered, count)
		}
	}

	p: Pool
	if !testing.expect(t, pool_init(&p, 3)) do return
	defer pool_destroy(&p)
	ITEMS :: 256
	Claim :: struct {
		next:     int,
		visits:   [ITEMS]i32,
		scratch:  [16]int,
		saw_stop: i32,
	}
	cl: Claim
	n := lane_count(&p)
	testing.expect(t, n <= len(cl.scratch))
	lanes(&p, ITEMS, proc(data: rawptr, lane, n_lanes: int) {
		cl := (^Claim)(data)
		for !stopped() {
			i := sync.atomic_add(&cl.next, 1)
			if i >= ITEMS do return
			spins := i % 17 == 0 ? 5000 : 10
			for _ in 0 ..< spins do sync.cpu_relax()
			sync.atomic_add(&cl.visits[i], 1)
			cl.scratch[lane] += 1
		}
		sync.atomic_add(&cl.saw_stop, 1)
	}, &cl)
	testing.expect_value(t, cl.saw_stop, 0)
	testing.expect(t, slice.all_of(cl.visits[:], 1), "per-item claiming missed or repeated an item")
	total := 0
	for l in 0 ..< n do total += cl.scratch[l]
	testing.expect_value(t, total, ITEMS)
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
