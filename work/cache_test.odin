package work

import "base:runtime"
import "core:mem"
import "core:mem/virtual"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
Test_Val :: struct {
	key: int,
	gen: u64,
	seq: int,
}

@(private = "file")
Test_State :: struct {
	mutex:         sync.Mutex,
	cond:          sync.Cond,
	make_calls:    int,
	destroy_calls: int,
	live_seqs:     [512]bool,
	gate_on:       bool,
	gate_entered:  int,
	seen_stop:     bool,
	fail_gen:      u64,
	cancel_gen:    u64,
	next_seq:      int,
}

@(private = "file")
wait_for_gate :: proc(st: ^Test_State) {
	sync.mutex_lock(&st.mutex)
	st.gate_entered += 1
	sync.cond_broadcast(&st.cond)
	for st.gate_on do sync.cond_wait(&st.cond, &st.mutex)
	sync.mutex_unlock(&st.mutex)
}

@(private = "file")
wait_entered :: proc(st: ^Test_State, n: int) -> bool {
	sync.mutex_lock(&st.mutex)
	defer sync.mutex_unlock(&st.mutex)
	deadline := time.tick_add(time.tick_now(), 5 * time.Second)
	for st.gate_entered < n {
		left := time.tick_diff(time.tick_now(), deadline)
		if left <= 0 do return false
		_ = sync.cond_wait_with_timeout(&st.cond, &st.mutex, left)
	}
	return true
}

// One frame: the app's tick, then a whole tick of the lanes, so what expired
// is evicted before the test looks.
@(private = "file")
frame :: proc(p: ^Async) {
	async_tick(p)
	async_settle(p)
}

// Waits until no build is asked for or running: each has stored its value
// and destroyed the one it replaced, and the next cache_get for a new
// generation asks again.
@(private = "file")
wait_idle :: proc(p: ^Async, cache: Cache($K, $V)) -> bool {
	c := cache_table(p, cache)
	for _ in 0 ..< 5_000 {
		busy := 0
		for &s in c.stripes do busy += sync.atomic_load(&s.in_flight)
		if busy == 0 do return true
		time.sleep(time.Millisecond)
	}
	return false
}

@(private = "file")
basic_make :: proc(ctx: rawptr, key: int, gen: ^u64, stop: ^bool) -> (Test_Val, Cache_Status) {
	st := (^Test_State)(ctx)
	wait_for_gate(st)
	if sync.atomic_load_explicit(stop, .Acquire) {
		sync.mutex_lock(&st.mutex)
		st.seen_stop = true
		sync.mutex_unlock(&st.mutex)
		return {}, .Cancelled
	}
	sync.mutex_lock(&st.mutex)
	st.make_calls += 1
	g := gen^
	if g == st.fail_gen {
		sync.mutex_unlock(&st.mutex)
		return {}, .Failed
	}
	if g == st.cancel_gen {
		sync.mutex_unlock(&st.mutex)
		return {}, .Cancelled
	}
	st.next_seq += 1
	seq := st.next_seq
	if seq < len(st.live_seqs) do st.live_seqs[seq] = true
	sync.mutex_unlock(&st.mutex)
	return {key = key, gen = g, seq = seq}, .Ok
}

@(private = "file")
basic_destroy :: proc(ctx: rawptr, v: Test_Val) {
	st := (^Test_State)(ctx)
	sync.mutex_lock(&st.mutex)
	st.destroy_calls += 1
	if v.seq > 0 && v.seq < len(st.live_seqs) do st.live_seqs[v.seq] = false
	sync.mutex_unlock(&st.mutex)
}

@(private = "file")
basic_cfg :: proc(st: ^Test_State, evict_after: Maybe(time.Duration) = nil, evict_ticks: Maybe(u64) = nil) -> Cache_Config(int, Test_Val) {
	return {
		make        = basic_make,
		destroy     = basic_destroy,
		ctx         = st,
		evict_after = evict_after,
		evict_ticks = evict_ticks,
	}
}

@(test)
test_cache_hit_miss_stale :: proc(t: ^testing.T) {
	p: Async
	if !testing.expect(t, async_init(&p, 2)) do return
	defer async_destroy(&p)

	st := Test_State{gate_on = true}
	c, _ := cache_create(&p, basic_cfg(&st))
	defer cache_destroy(&p, c)

	// Miss spawns one job; concurrent get with different gen/priority while
	// running requests nothing.
	{
		acc := access_open()
		defer access_destroy(&acc)
		v0, s0 := cache_get(&p, c, &acc, 7, 1, .High)
		testing.expect_value(t, s0, Cache_State.Pending)
		testing.expect_value(t, v0.seq, 0)
		v1, s1 := cache_get(&p, c, &acc, 7, 2, .Low)
		testing.expect_value(t, s1, Cache_State.Pending)
		testing.expect_value(t, v1.seq, 0)
	}
	testing.expect(t, wait_entered(&st, 1), "worker never entered make")
	sync.mutex_lock(&st.mutex)
	st.gate_on = false
	sync.cond_broadcast(&st.cond)
	sync.mutex_unlock(&st.mutex)

	testing.expect(t, wait_idle(&p, c), "gen 1 never finished")
	frame(&p)
	testing.expect_value(t, st.make_calls, 1)

	// Hit on gen 1 + peek without spawning.
	{
		acc := access_open()
		defer access_destroy(&acc)
		v, state := cache_get(&p, c, &acc, 7, 1)
		testing.expect_value(t, state, Cache_State.Ready)
		testing.expect_value(t, v.gen, u64(1))
		pv, pok := cache_peek(&p, c, &acc, 7)
		testing.expect(t, pok, "peek missed live key")
		testing.expect_value(t, pv.gen, u64(1))
		_, miss_peek := cache_peek(&p, c, &acc, 99)
		testing.expect(t, !miss_peek, "peek found unrequested key")
	}

	// Request gen 2 while gen 1 is valid -> stale returns gen 1 and spawns 1
	// request; asking for gen 3 while gen 2 runs returns stale gen 1 without
	// spawning a second concurrent job.
	sync.mutex_lock(&st.mutex)
	st.gate_on = true
	st.gate_entered = 0
	sync.mutex_unlock(&st.mutex)
	{
		acc := access_open()
		defer access_destroy(&acc)
		v2, s2 := cache_get(&p, c, &acc, 7, 2, .Low)
		testing.expect_value(t, s2, Cache_State.Stale)
		testing.expect_value(t, v2.gen, u64(1))
		v3, s3 := cache_get(&p, c, &acc, 7, 3, .High)
		testing.expect_value(t, s3, Cache_State.Stale)
		testing.expect_value(t, v3.gen, u64(1))
	}
	testing.expect(t, wait_entered(&st, 1), "gen 2 never entered make")
	sync.mutex_lock(&st.mutex)
	st.gate_on = false
	sync.cond_broadcast(&st.cond)
	sync.mutex_unlock(&st.mutex)

	testing.expect(t, wait_idle(&p, c), "gen 2 never finished")
	frame(&p)
	testing.expect_value(t, st.make_calls, 2)
	testing.expect_value(t, st.destroy_calls, 1)

	// Next touch for gen 3 now spawns gen 3 and gets stale gen 2.
	{
		acc := access_open()
		defer access_destroy(&acc)
		v, state := cache_get(&p, c, &acc, 7, 3)
		testing.expect_value(t, state, Cache_State.Stale)
		testing.expect_value(t, v.gen, u64(2))
	}
	testing.expect(t, wait_idle(&p, c), "gen 3 never finished")
	frame(&p)
	testing.expect_value(t, st.make_calls, 3)

	acc := access_open()
	defer access_destroy(&acc)
	v_final, s_final := cache_get(&p, c, &acc, 7, 3)
	testing.expect_value(t, s_final, Cache_State.Ready)
	testing.expect_value(t, v_final.gen, u64(3))
}

@(test)
test_cache_gen_and_struct_keys :: proc(t: ^testing.T) {
	Key :: struct {
		tag: u8,
		id:  u64,
	}
	p: Async
	if !testing.expect(t, async_init(&p, 1)) do return
	defer async_destroy(&p)

	State :: struct {
		mutex:        sync.Mutex,
		cond:         sync.Cond,
		calls:        int,
		override_gen: u64,
		gate_on:      bool,
		gate_entered: int,
	}
	st := State{override_gen = 2}
	c, _ := cache_create(&p, Cache_Config(Key, u64){
		make = proc(ctx: rawptr, key: Key, gen: ^u64, stop: ^bool) -> (u64, Cache_Status) {
			s := (^State)(ctx)
			sync.mutex_lock(&s.mutex)
			s.gate_entered += 1
			sync.cond_broadcast(&s.cond)
			for s.gate_on do sync.cond_wait(&s.cond, &s.mutex)
			s.calls += 1
			if s.override_gen != 0 && gen^ == 1 {
				gen^ = s.override_gen
			}
			out_gen := gen^
			sync.mutex_unlock(&s.mutex)
			return out_gen * 10 + key.id, .Ok
		},
		ctx = &st,
	})
	defer cache_destroy(&p, c)

	acc := access_open()
	defer access_destroy(&acc)

	// Ask for gen 1; make reports it built gen 2. Next cache_get(gen=2) hits
	// without re-rendering.
	_, pending := cache_get(&p, c, &acc, Key{tag = 3, id = 42}, 1)
	testing.expect_value(t, pending, Cache_State.Pending)
	testing.expect(t, wait_idle(&p, c))
	frame(&p)
	hit, state := cache_get(&p, c, &acc, Key{tag = 3, id = 42}, 2)
	testing.expect_value(t, state, Cache_State.Ready)
	testing.expect_value(t, hit, u64(62))
	testing.expect_value(t, st.calls, 1)
	access_close(&acc)

	// Numerically smaller gen triggers rebuild because gen is equality-only.
	val2, ok2 := cache_wait(&p, c, &acc, Key{tag = 3, id = 42}, 7)
	testing.expect(t, ok2)
	testing.expect_value(t, val2, u64(112))
	testing.expect_value(t, st.calls, 2)
	access_close(&acc)

	// In-flight gen 1 that overwrites gen^ = 2 satisfies cache_wait(gen=2)
	// directly with no duplicate build.
	sync.mutex_lock(&st.mutex)
	st.gate_on = true
	st.gate_entered = 0
	sync.mutex_unlock(&st.mutex)
	_, pend2 := cache_get(&p, c, &acc, Key{tag = 4, id = 5}, 1)
	testing.expect_value(t, pend2, Cache_State.Pending)
	sync.mutex_lock(&st.mutex)
	for st.gate_entered == 0 do sync.cond_wait(&st.cond, &st.mutex)
	st.gate_on = false
	sync.cond_broadcast(&st.cond)
	sync.mutex_unlock(&st.mutex)

	wval, wok := cache_wait(&p, c, &acc, Key{tag = 4, id = 5}, 2)
	testing.expect(t, wok)
	testing.expect_value(t, wval, u64(25))
	testing.expect_value(t, st.calls, 3)
}

@(test)
test_cache_failed_vs_cancelled :: proc(t: ^testing.T) {
	p: Async
	if !testing.expect(t, async_init(&p, 2)) do return
	defer async_destroy(&p)

	st := Test_State{fail_gen = 1, cancel_gen = 3}
	c, _ := cache_create(&p, basic_cfg(&st))
	defer cache_destroy(&p, c)

	// Failed with no prior value returns zero and is terminal for its gen.
	{
		acc := access_open()
		defer access_destroy(&acc)
		_, s := cache_get(&p, c, &acc, 1, 1)
		testing.expect_value(t, s, Cache_State.Pending)
	}
	testing.expect(t, wait_idle(&p, c))
	frame(&p)
	testing.expect_value(t, st.make_calls, 1)
	{
		acc := access_open()
		defer access_destroy(&acc)
		v1, s1 := cache_get(&p, c, &acc, 1, 1)
		testing.expect_value(t, s1, Cache_State.Failed)
		testing.expect_value(t, v1.seq, 0)
		_, s2 := cache_get(&p, c, &acc, 1, 1)
		testing.expect_value(t, s2, Cache_State.Failed)
		testing.expect_value(t, st.make_calls, 1)

		_, wok := cache_wait(&p, c, &acc, 2, 1)
		testing.expect(t, !wok, "cache_wait didn't return false on Failed")
	}

	// Valid gen 2 succeeds.
	{
		acc := access_open()
		defer access_destroy(&acc)
		v, ok := cache_wait(&p, c, &acc, 1, 2)
		testing.expect(t, ok)
		testing.expect_value(t, v.gen, u64(2))
	}

	// Cancelled preserves gen 2 value and re-requests on next touch.
	{
		acc := access_open()
		defer access_destroy(&acc)
		v, state := cache_get(&p, c, &acc, 1, 3)
		testing.expect_value(t, state, Cache_State.Stale)
		testing.expect_value(t, v.gen, u64(2))
	}
	testing.expect(t, wait_idle(&p, c))
	destroy_before := st.destroy_calls
	frame(&p)
	testing.expect_value(t, st.destroy_calls, destroy_before)

	st.cancel_gen = 0
	{
		acc := access_open()
		defer access_destroy(&acc)
		v, state := cache_get(&p, c, &acc, 1, 3)
		testing.expect_value(t, state, Cache_State.Stale)
		testing.expect_value(t, v.gen, u64(2))
	}
	testing.expect(t, wait_idle(&p, c))
	frame(&p)
	{
		acc := access_open()
		defer access_destroy(&acc)
		v, state := cache_get(&p, c, &acc, 1, 3)
		testing.expect_value(t, state, Cache_State.Ready)
		testing.expect_value(t, v.gen, u64(3))
	}

	// Failed gen 4 preserves gen 3 value without destroying it: cache_get
	// returns (gen 3 val, .Failed), cache_peek still sees gen 3, and
	// cache_wait returns ({}, false).
	st.fail_gen = 4
	destroy_before = st.destroy_calls
	{
		acc := access_open()
		defer access_destroy(&acc)
		_, wok := cache_wait(&p, c, &acc, 1, 4)
		testing.expect(t, !wok, "cache_wait returned ok on failed gen 4")
		testing.expect_value(t, st.destroy_calls, destroy_before)

		gv, gs := cache_get(&p, c, &acc, 1, 4)
		testing.expect_value(t, gs, Cache_State.Failed)
		testing.expect_value(t, gv.gen, u64(3))

		pv, pok := cache_peek(&p, c, &acc, 1)
		testing.expect(t, pok)
		testing.expect_value(t, pv.gen, u64(3))
	}

	// Subsequent gen 5 succeeds and replaces preserved gen 3 value. A lookup
	// only builds once the pool is through with the last job.
	testing.expect(t, wait_idle(&p, c))
	{
		acc := access_open()
		defer access_destroy(&acc)
		sv, ss := cache_get(&p, c, &acc, 1, 5)
		testing.expect_value(t, ss, Cache_State.Stale)
		testing.expect_value(t, sv.gen, u64(3))
	}
	testing.expect(t, wait_idle(&p, c))
	frame(&p)
	testing.expect_value(t, st.destroy_calls, destroy_before + 1)
	{
		acc := access_open()
		defer access_destroy(&acc)
		rv, rs := cache_get(&p, c, &acc, 1, 5)
		testing.expect_value(t, rs, Cache_State.Ready)
		testing.expect_value(t, rv.gen, u64(5))
	}
}

@(test)
test_cache_headless_sequences :: proc(t: ^testing.T) {
	// One lane: a lookup never builds, and a wait gets what the lane built.
	{
		p0: Async
		if !testing.expect(t, async_init(&p0, 0)) do return
		defer async_destroy(&p0)
		st0 := Test_State{}
		c0, _ := cache_create(&p0, basic_cfg(&st0))
		defer cache_destroy(&p0, c0)

		acc := access_open()
		defer access_destroy(&acc)
		_, s := cache_get(&p0, c0, &acc, 1, 1)
		testing.expect_value(t, s, Cache_State.Pending)
		testing.expect(t, wait_idle(&p0, c0))
		frame(&p0)
		v, s2 := cache_get(&p0, c0, &acc, 1, 1)
		testing.expect_value(t, s2, Cache_State.Ready)
		testing.expect_value(t, v.gen, u64(1))

		// A new gen for a key this scope holds: the old value comes back, and
		// the build waits for the scope before it replaces it.
		held, s3 := cache_get(&p0, c0, &acc, 1, 2)
		testing.expect_value(t, s3, Cache_State.Stale)
		testing.expect_value(t, held.gen, u64(1))
		testing.expect_value(t, st0.destroy_calls, 0)
		access_close(&acc)

		fresh, ok := cache_wait(&p0, c0, &acc, 1, 2)
		testing.expect(t, ok)
		testing.expect_value(t, fresh.gen, u64(2))
		testing.expect(t, wait_idle(&p0, c0))
		testing.expect_value(t, st0.destroy_calls, 1)
		access_close(&acc)

		v2, ok2 := cache_wait(&p0, c0, &acc, 2, 5)
		testing.expect(t, ok2)
		testing.expect_value(t, v2.gen, u64(5))
	}

	p: Async
	if !testing.expect(t, async_init(&p, 2)) do return
	defer async_destroy(&p)

	st := Test_State{}
	c, _ := cache_create(&p, basic_cfg(&st))
	defer cache_destroy(&p, c)

	release_worker :: proc(s: ^Test_State) {
		time.sleep(5 * time.Millisecond)
		sync.mutex_lock(&s.mutex)
		s.gate_on = false
		sync.cond_broadcast(&s.cond)
		sync.mutex_unlock(&s.mutex)
	}

	// Sequence 1: dpi1 complete -> start dpi2 in flight -> wait for rotate
	// while older gen is in flight.
	acc := access_open()
	defer access_destroy(&acc)
	v1, ok1 := cache_wait(&p, c, &acc, 10, 1)
	testing.expect(t, ok1 && v1.gen == 1)
	access_close(&acc)
	testing.expect(t, wait_idle(&p, c))

	sync.mutex_lock(&st.mutex)
	st.gate_on = true
	st.gate_entered = 0
	sync.mutex_unlock(&st.mutex)
	{
		sacc := access_open()
		defer access_destroy(&sacc)
		stale_v, sstate := cache_get(&p, c, &sacc, 10, 2)
		testing.expect_value(t, sstate, Cache_State.Stale)
		testing.expect_value(t, stale_v.gen, u64(1))
	}
	testing.expect(t, wait_entered(&st, 1))

	rel := thread.create_and_start_with_poly_data(&st, release_worker)
	v_rot, ok_rot := cache_wait(&p, c, &acc, 10, 3)
	thread.join(rel)
	thread.destroy(rel)
	testing.expect(t, ok_rot)
	testing.expect_value(t, v_rot.gen, u64(3))
	// The waiter is woken as gen 3 is published, before gen 2 is destroyed.
	testing.expect(t, wait_idle(&p, c))
	testing.expect_value(t, st.make_calls, 3)
	testing.expect_value(t, st.destroy_calls, 2)
	access_close(&acc)

	// Sequence 2: layer shown (gen 11) in flight -> hidden (gen 12) requested.
	sync.mutex_lock(&st.mutex)
	st.gate_on = true
	st.gate_entered = 0
	sync.mutex_unlock(&st.mutex)
	{
		sacc := access_open()
		defer access_destroy(&sacc)
		_, sstate := cache_get(&p, c, &sacc, 20, 11)
		testing.expect_value(t, sstate, Cache_State.Pending)
	}
	testing.expect(t, wait_entered(&st, 1))
	rel2 := thread.create_and_start_with_poly_data(&st, release_worker)
	v_hid, ok_hid := cache_wait(&p, c, &acc, 20, 12)
	thread.join(rel2)
	thread.destroy(rel2)
	testing.expect(t, ok_hid)
	testing.expect_value(t, v_hid.gen, u64(12))
}

@(test)
test_cache_expiry_and_stop :: proc(t: ^testing.T) {
	p: Async
	if !testing.expect(t, async_init(&p, 2)) do return
	defer async_destroy(&p)

	st := Test_State{}
	c, _ := cache_create(&p, basic_cfg(&st, evict_after = 30 * time.Millisecond, evict_ticks = 2))
	defer cache_destroy(&p, c)

	acc := access_open()
	defer access_destroy(&acc)
	v, ok := cache_wait(&p, c, &acc, 1, 1)
	testing.expect(t, ok && v.gen == 1)

	// Pinned by `acc`: survives 3 ticks and past threshold.
	time.sleep(50 * time.Millisecond)
	frame(&p)
	frame(&p)
	frame(&p)
	testing.expect_value(t, st.destroy_calls, 0)

	_, pok := cache_peek(&p, c, nil, 1)
	testing.expect(t, pok)
	access_close(&acc)

	// Untouched past threshold, tick 1 keeps it alive, tick 2 evicts.
	time.sleep(50 * time.Millisecond)
	frame(&p)
	testing.expect_value(t, st.destroy_calls, 0)
	frame(&p)
	testing.expect_value(t, st.destroy_calls, 1)

	// An expired build is stopped, which stopped() reports inside it.
	Stop_Job_Ctx :: struct {
		started:    int,
		saw_stop:   bool,
		stopped_rv: bool,
	}
	sj := Stop_Job_Ctx{}
	c2, _ := cache_create(&p, Cache_Config(int, int){
		make = proc(ctx: rawptr, key: int, gen: ^u64, stop: ^bool) -> (int, Cache_Status) {
			s := (^Stop_Job_Ctx)(ctx)
			sync.atomic_add(&s.started, 1)
			for !sync.atomic_load(stop) do time.sleep(time.Millisecond)
			s.saw_stop = true
			s.stopped_rv = stopped()
			return 0, .Cancelled
		},
		ctx         = &sj,
		evict_after = 20 * time.Millisecond,
		evict_ticks = 2,
	})
	defer cache_destroy(&p, c2)

	_, s := cache_get(&p, c2, nil, 5, 1)
	testing.expect_value(t, s, Cache_State.Pending)
	for _ in 0 ..< 5_000 {
		if sync.atomic_load(&sj.started) > 0 do break
		time.sleep(time.Millisecond)
	}
	time.sleep(35 * time.Millisecond)
	// Two frames past its threshold the entry has expired, and the cancel
	// thread stops its build within its next look: the lanes are all inside
	// the tick that runs it.
	async_tick(&p)
	async_tick(&p)
	testing.expect(t, wait_idle(&p, c2), "stopped job never finished")
	frame(&p) // evicts the expired, cancelled node
	testing.expect(t, sj.saw_stop)
	testing.expect(t, sj.stopped_rv)
}

// The lanes evict on their own: at the start of the tick a build request
// sets off, and once a second with nothing asked for. The evicted value is
// destroyed on a lane, and a cache that is destroyed leaves the others be.
@(test)
test_cache_pool_sweeps :: proc(t: ^testing.T) {
	p: Async
	if !testing.expect(t, async_init(&p, 2)) do return
	defer async_destroy(&p)

	Sweep_State :: struct {
		destroys:    int,
		destroy_tid: int,
	}
	st: Sweep_State
	cfg := Cache_Config(int, int) {
		make = proc(ctx: rawptr, key: int, gen: ^u64, stop: ^bool) -> (int, Cache_Status) {
			return key, .Ok
		},
		destroy = proc(ctx: rawptr, val: int) {
			s := (^Sweep_State)(ctx)
			sync.atomic_store(&s.destroy_tid, sync.current_thread_id())
			sync.atomic_add(&s.destroys, 1)
		},
		ctx = &st,
		evict_after = 5 * time.Millisecond,
		evict_ticks = 1,
	}
	c, c_ok := cache_create(&p, cfg)
	if !testing.expect(t, c_ok) do return
	defer cache_destroy(&p, c)
	other, other_ok := cache_create(&p, cfg)
	if !testing.expect(t, other_ok) do return

	destroyed :: proc(s: ^Sweep_State, n: int) -> bool {
		for _ in 0 ..< 5_000 {
			if sync.atomic_load(&s.destroys) >= n do return true
			time.sleep(time.Millisecond)
		}
		return false
	}

	// Key 1 expires; asking for key 2 is what sets the lanes ticking.
	_, ok := cache_wait(&p, c, nil, 1, 1)
	testing.expect(t, ok)
	time.sleep(10 * time.Millisecond)
	async_tick(&p)
	_, _ = cache_get(&p, c, nil, 2, 1)
	testing.expect(t, destroyed(&st, 1), "a build request never set the lanes evicting")
	testing.expect(t, sync.atomic_load(&st.destroy_tid) != sync.current_thread_id(), "an evicted value was destroyed on the caller's thread")

	// Key 2 expires with nothing asked for: the lanes tick within a second
	// all the same.
	testing.expect(t, wait_idle(&p, c))
	time.sleep(10 * time.Millisecond)
	async_tick(&p)
	testing.expect(t, destroyed(&st, 2), "the idle lanes never evicted")

	// With `other` gone the lanes evict on.
	_, ok = cache_wait(&p, other, nil, 9, 1)
	testing.expect(t, ok)
	cache_destroy(&p, other)
	testing.expect_value(t, sync.atomic_load(&st.destroys), 3)
	_, ok = cache_wait(&p, c, nil, 3, 1)
	testing.expect(t, ok)
	testing.expect(t, wait_idle(&p, c))
	time.sleep(10 * time.Millisecond)
	frame(&p)
	testing.expect_value(t, sync.atomic_load(&st.destroys), 4)
}

// With evict_after and evict_ticks both 0, an unused entry goes at the next
// sweep with no tick counted: nil is the default, 0 is none.
@(test)
test_cache_evicts_without_ticks :: proc(t: ^testing.T) {
	p: Async
	if !testing.expect(t, async_init(&p, 2)) do return
	defer async_destroy(&p)

	st := Test_State{}
	now, _ := cache_create(&p, basic_cfg(&st, evict_after = time.Duration(0), evict_ticks = u64(0)))
	kept, _ := cache_create(&p, basic_cfg(&st))
	_, ok := cache_wait(&p, now, nil, 1, 1)
	testing.expect(t, ok)
	_, ok = cache_wait(&p, kept, nil, 1, 1)
	testing.expect(t, ok)
	testing.expect(t, wait_idle(&p, now) && wait_idle(&p, kept))

	async_settle(&p)
	testing.expect_value(t, st.destroy_calls, 1)
	_, has := cache_peek(&p, now, nil, 1)
	testing.expect(t, !has, "an entry with no eviction delay outlived a sweep")
	_, has = cache_peek(&p, kept, nil, 1)
	testing.expect(t, has, "an entry with the default delay was evicted at once")
}

// A cache is a row of its pool's: a destroyed cache's row goes to the next
// under a handle the old one doesn't match, and the pool destroys the caches
// left on it, values and all.
@(test)
test_cache_handles :: proc(t: ^testing.T) {
	p: Async
	if !testing.expect(t, async_init(&p, 2)) do return

	st := Test_State{}
	zero: Cache(int, Test_Val)
	cache_destroy(&p, zero)

	a, a_ok := cache_create(&p, basic_cfg(&st))
	b, b_ok := cache_create(&p, basic_cfg(&st))
	if !testing.expect(t, a_ok && b_ok) do return
	testing.expect(t, a.handle != 0 && b.handle != 0 && a.handle != b.handle)
	cache_destroy(&p, a)
	again, again_ok := cache_create(&p, basic_cfg(&st))
	if !testing.expect(t, again_ok) do return
	testing.expect_value(t, again.handle & 0xffff, a.handle & 0xffff)
	testing.expect(t, again.handle != a.handle, "a destroyed cache's handle still matches its row")

	// More than the pool holds: the table fills and says so, and frees.
	extra: [MAX_CACHES]Cache(int, Test_Val)
	made := 0
	for &c in extra {
		ok: bool
		if c, ok = cache_create(&p, basic_cfg(&st)); !ok do break
		made += 1
	}
	testing.expect_value(t, made, MAX_CACHES - 3)
	for c in extra[:made] do cache_destroy(&p, c)

	_, ok := cache_wait(&p, b, nil, 1, 1)
	testing.expect(t, ok)
	_, ok = cache_wait(&p, again, nil, 2, 1)
	testing.expect(t, ok)
	async_destroy(&p)
	testing.expect_value(t, st.destroy_calls, 2)
	for v in st.live_seqs do testing.expect(t, !v, "the pool left a value alive")
}

// A value is visible as soon as its job has built it, with no tick.
@(test)
test_cache_publishes_without_tick :: proc(t: ^testing.T) {
	p: Async
	if !testing.expect(t, async_init(&p, 2)) do return
	defer async_destroy(&p)
	st := Test_State{}
	c, _ := cache_create(&p, basic_cfg(&st))
	defer cache_destroy(&p, c)

	_, s := cache_get(&p, c, nil, 1, 1)
	testing.expect_value(t, s, Cache_State.Pending)
	testing.expect(t, wait_idle(&p, c))
	v, s2 := cache_get(&p, c, nil, 1, 1)
	testing.expect_value(t, s2, Cache_State.Ready)
	testing.expect_value(t, v.gen, u64(1))
}

// A job with a newer value waits for the scope holding the old one, on the
// same thread or another, and destroys the old one only then.
@(test)
test_cache_replacement_waits_for_scope :: proc(t: ^testing.T) {
	p: Async
	if !testing.expect(t, async_init(&p, 2)) do return
	defer async_destroy(&p)
	st := Test_State{}
	c, _ := cache_create(&p, basic_cfg(&st))
	defer cache_destroy(&p, c)

	acc := access_open()
	defer access_destroy(&acc)
	_, ok := cache_wait(&p, c, &acc, 1, 1)
	testing.expect(t, ok)
	testing.expect(t, wait_idle(&p, c))
	// Still held by `acc`; gen 2 builds and then waits.
	old, s := cache_get(&p, c, &acc, 1, 2)
	testing.expect_value(t, s, Cache_State.Stale)
	for _ in 0 ..< 5_000 {
		sync.mutex_lock(&st.mutex)
		built := st.make_calls == 2
		sync.mutex_unlock(&st.mutex)
		if built do break
		time.sleep(time.Millisecond)
	}
	time.sleep(20 * time.Millisecond)
	still, s2 := cache_get(&p, c, &acc, 1, 2)
	testing.expect_value(t, s2, Cache_State.Stale)
	testing.expect_value(t, still.seq, old.seq)
	testing.expect_value(t, st.destroy_calls, 0)

	// A waiter on another thread gets gen 2 once the scope closes.
	Waiter :: struct {
		p:   ^Async,
		c:   Cache(int, Test_Val),
		gen: u64,
		ok:  bool,
	}
	w := Waiter{p = &p, c = c}
	th := thread.create_and_start_with_poly_data(&w, proc(w: ^Waiter) {
		v, ok := cache_wait(w.p, w.c, nil, 1, 2)
		w.gen, w.ok = v.gen, ok
	})
	time.sleep(20 * time.Millisecond)
	testing.expect_value(t, st.destroy_calls, 0)
	access_close(&acc)
	thread.join(th)
	thread.destroy(th)
	testing.expect(t, w.ok)
	testing.expect_value(t, w.gen, u64(2))
	testing.expect(t, wait_idle(&p, c))
	testing.expect_value(t, st.destroy_calls, 1)
}

// A build a cache_wait is blocked on outlives evict_after while the main loop
// ticks: it is neither stopped nor is its node evicted.
@(test)
test_cache_wait_outlives_expiry :: proc(t: ^testing.T) {
	p: Async
	if !testing.expect(t, async_init(&p, 2)) do return
	defer async_destroy(&p)

	Slow :: struct {
		p:      ^Async,
		c:      Cache(int, int),
		makes:  int,
		stops:  int,
		result: int,
		ok:     bool,
	}
	sl: Slow
	c, _ := cache_create(&p, Cache_Config(int, int){
		make = proc(ctx: rawptr, key: int, gen: ^u64, stop: ^bool) -> (int, Cache_Status) {
			s := (^Slow)(ctx)
			sync.atomic_add(&s.makes, 1)
			for _ in 0 ..< 100 {
				if sync.atomic_load(stop) {
					sync.atomic_add(&s.stops, 1)
					return 0, .Cancelled
				}
				time.sleep(time.Millisecond)
			}
			return 7, .Ok
		},
		ctx         = &sl,
		evict_after = 10 * time.Millisecond,
		evict_ticks = 1,
	})
	defer cache_destroy(&p, c)
	sl.p, sl.c = &p, c

	th := thread.create_and_start_with_poly_data(&sl, proc(s: ^Slow) {
		s.result, s.ok = cache_wait(s.p, s.c, nil, 3, 1)
	})
	for _ in 0 ..< 60 {
		frame(&p)
		time.sleep(5 * time.Millisecond)
	}
	thread.join(th)
	thread.destroy(th)
	testing.expect(t, sl.ok)
	testing.expect_value(t, sl.result, 7)
	testing.expect_value(t, sync.atomic_load(&sl.makes), 1)
	testing.expect_value(t, sync.atomic_load(&sl.stops), 0)
}

@(test)
test_cache_stripe_contention :: proc(t: ^testing.T) {
	p: Async
	if !testing.expect(t, async_init(&p, 4)) do return
	defer async_destroy(&p)

	c, _ := cache_create(&p, Cache_Config(int, u64){
		make = proc(ctx: rawptr, key: int, gen: ^u64, stop: ^bool) -> (u64, Cache_Status) {
			return u64(key) * 1000 + gen^, .Ok
		},
	})
	defer cache_destroy(&p, c)

	for &s in cache_table(&p, c).stripes {
		testing.expect(t, uintptr(&s) % 128 == 0, "stripe not aligned to 128 bytes")
	}

	// Pick 16 keys that map to stripe 0.
	stripe_keys: [16]int
	found := 0
	for k := 0; found < len(stripe_keys); k += 1 {
		_, si := slot_and_stripe(cache_table(&p, c), k)
		if si == 0 {
			stripe_keys[found] = k
			found += 1
		}
	}

	// Phase 1: concurrent builds, waits, and ticks on stripe 0 across changing gens.
	Worker_Ctx :: struct {
		p:      ^Async,
		c:      Cache(int, u64),
		keys:   ^[16]int,
		id:     int,
		pinned: bool,
		bad:    i32,
	}
	wctx: [8]Worker_Ctx
	threads: [8]^thread.Thread
	for i in 0 ..< len(threads) {
		wctx[i] = {p = &p, c = c, keys = &stripe_keys, id = i}
		threads[i] = thread.create_and_start_with_poly_data(&wctx[i], proc(w: ^Worker_Ctx) {
			for iter in 0 ..< 200 {
				k := w.keys[(iter + w.id) % len(w.keys)]
				gen := u64(iter % 3 + 1)
				if iter % 10 == 0 {
					v, ok := cache_wait(w.p, w.c, nil, k, gen)
					if !ok || v != u64(k) * 1000 + gen do sync.atomic_add(&w.bad, 1)
				} else if iter % 5 == 0 {
					v, ok := cache_peek(w.p, w.c, nil, k)
					if ok && v % 1000 == 0 do sync.atomic_add(&w.bad, 1)
				} else {
					v, state := cache_get(w.p, w.c, nil, k, gen)
					if state == .Ready && v != u64(k) * 1000 + gen do sync.atomic_add(&w.bad, 1)
					if state == .Stale && v / 1000 != u64(k) do sync.atomic_add(&w.bad, 1)
				}
			}
		})
	}
	for _ in 0 ..< 20 {
		frame(&p)
		time.sleep(time.Millisecond)
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	for w in wctx do testing.expect_value(t, w.bad, 0)

	// Phase 2: settle all 16 stripe-0 keys at gen 3, then hammer pinned reads
	// concurrently under Access scopes.
	for k in stripe_keys {
		v, ok := cache_wait(&p, c, nil, k, 3)
		testing.expect(t, ok && v == u64(k) * 1000 + 3)
	}
	for i in 0 ..< len(threads) {
		wctx[i] = {p = &p, c = c, keys = &stripe_keys, id = i, pinned = true}
		threads[i] = thread.create_and_start_with_poly_data(&wctx[i], proc(w: ^Worker_Ctx) {
			acc := access_open()
			defer access_destroy(&acc)
			for iter in 0 ..< 200 {
				k := w.keys[(iter + w.id) % len(w.keys)]
				if iter % 4 == 0 {
					v, ok := cache_peek(w.p, w.c, &acc, k)
					if !ok || v != u64(k) * 1000 + 3 do sync.atomic_add(&w.bad, 1)
				} else {
					v, state := cache_get(w.p, w.c, &acc, k, 3)
					if state != .Ready || v != u64(k) * 1000 + 3 do sync.atomic_add(&w.bad, 1)
				}
				access_close(&acc)
			}
		})
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	for w in wctx do testing.expect_value(t, w.bad, 0)
	frame(&p)
}

@(test)
test_cache_arena_leaks_and_reuse :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer {
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
		mem.tracking_allocator_destroy(&track)
	}
	alloc := mem.tracking_allocator(&track)

	p: Async
	if !testing.expect(t, async_init(&p, 2, alloc)) do return
	defer async_destroy(&p)

	st := Test_State{}
	c, _ := cache_create(&p, basic_cfg(&st, evict_after = 10 * time.Millisecond, evict_ticks = 2))

	// Single Access reused across frames allocates overflow storage once for > 64 pins.
	acc := access_open(alloc)
	round1_used: uint
	allocs_after_r0: i64
	for round in 0 ..< 3 {
		for k in 0 ..< 160 {
			v, ok := cache_wait(&p, c, &acc, k, u64(round + 1))
			testing.expect(t, ok && v.gen == u64(round + 1))
		}
		access_close(&acc)

		used := uint(0)
		for &s in cache_table(&p, c).stripes do used += virtual.arena_total_used(&s.arena)
		if round == 0 {
			round1_used = used
			allocs_after_r0 = track.total_allocation_count
			testing.expect(t, round1_used > 0, "expected stripe arenas to allocate nodes")
		} else {
			testing.expect_value(t, used, round1_used)
			testing.expect_value(t, track.total_allocation_count, allocs_after_r0)
		}

		time.sleep(20 * time.Millisecond)
		frame(&p)
		frame(&p)
		for &s in cache_table(&p, c).stripes do testing.expect_value(t, sync.atomic_load_explicit(&s.node_count, .Relaxed), 0)
	}

	// Verify cache_destroy cleans up every live value.
	_, ok := cache_wait(&p, c, &acc, 1, 10)
	testing.expect(t, ok)
	access_close(&acc)

	_, st2 := cache_get(&p, c, &acc, 2, 10)
	testing.expect_value(t, st2, Cache_State.Pending)
	access_destroy(&acc)
	testing.expect(t, wait_idle(&p, c))

	cache_destroy(&p, c)

	for v in st.live_seqs do testing.expect(t, !v, "value leaked without destroy")
}

// A wide build runs on every lane: lane 0 sizes a table and hands it to the
// rest, each lane fills its share, and lane 0 returns what they made. The
// same `make` builds alone when the cache is thin.
@(test)
test_cache_wide_build :: proc(t: ^testing.T) {
	a: Async
	if !testing.expect(t, async_init(&a, 4)) do return
	defer async_destroy(&a)

	Wide_State :: struct {
		lanes_seen: [2]int, // atomic: the most lanes a build ran on, thin and wide
		wide:       bool,
	}
	COUNT :: 1000
	wide_make :: proc(ctx: rawptr, key: int, gen: ^u64, stop: ^bool) -> (sum: int, status: Cache_Status) {
		st := (^Wide_State)(ctx)
		lane, lanes := lane_here()
		table: []int
		if lane == 0 do table = make([]int, COUNT)
		lane_broadcast(&table)

		first, end := lane_range(COUNT, lane, lanes)
		for i in first ..< end do table[i] += key + i
		lane_sync()

		if lane != 0 do return
		for v in table do sum += v
		delete(table)
		sync.atomic_store(&st.lanes_seen[int(st.wide)], lanes)
		return sum, .Ok
	}
	want :: proc(key: int) -> int {
		return COUNT * key + COUNT * (COUNT - 1) / 2
	}

	thin_st, wide_st := Wide_State{}, Wide_State{wide = true}
	thin, _ := cache_create(&a, Cache_Config(int, int){make = wide_make, ctx = &thin_st})
	wide, _ := cache_create(&a, Cache_Config(int, int){make = wide_make, ctx = &wide_st, wide = true})

	for key in 1 ..= 8 {
		v, ok := cache_wait(&a, wide, nil, key, 1)
		testing.expect(t, ok)
		testing.expect_value(t, v, want(key))
		v, ok = cache_wait(&a, thin, nil, key, 1)
		testing.expect(t, ok)
		testing.expect_value(t, v, want(key))
	}
	testing.expect_value(t, sync.atomic_load(&wide_st.lanes_seen[1]), 4)
	testing.expect_value(t, sync.atomic_load(&thin_st.lanes_seen[0]), 1)
}

// A build that needs another entry gives up its turn until it is made. The
// entry it reads has no eviction delay at all, and still stays for the retry.
@(test)
test_cache_retry_for_dependency :: proc(t: ^testing.T) {
	a: Async
	if !testing.expect(t, async_init(&a, 2)) do return
	defer async_destroy(&a)

	Dep_State :: struct {
		async:     ^Async,
		parts:     Cache(int, int),
		part_runs: int, // atomic
		sum_runs:  int, // atomic
		retries:   int, // atomic
	}
	st := Dep_State{async = &a}
	parts_ok, sums_ok: bool
	st.parts, parts_ok = cache_create(&a, Cache_Config(int, int){
		make = proc(ctx: rawptr, key: int, gen: ^u64, stop: ^bool) -> (int, Cache_Status) {
			sync.atomic_add(&(^Dep_State)(ctx).part_runs, 1)
			time.sleep(2 * time.Millisecond)
			return key * 10, .Ok
		},
		ctx = &st,
		evict_after = time.Duration(0),
		evict_ticks = u64(0),
	})
	sums: Cache(int, int)
	sums, sums_ok = cache_create(&a, Cache_Config(int, int){
		make = proc(ctx: rawptr, key: int, gen: ^u64, stop: ^bool) -> (sum: int, status: Cache_Status) {
			st := (^Dep_State)(ctx)
			sync.atomic_add(&st.sum_runs, 1)
			acc := access_open()
			defer access_destroy(&acc)
			missing := false
			for part in 0 ..< 3 {
				v, state := cache_get(st.async, st.parts, &acc, key + part, 1)
				if state != .Ready do missing = true
				sum += v
			}
			if missing {
				sync.atomic_add(&st.retries, 1)
				return 0, .Retry
			}
			return sum, .Ok
		},
		ctx = &st,
	})
	if !testing.expect(t, parts_ok && sums_ok) do return

	v, ok := cache_wait(&a, sums, nil, 1, 1)
	testing.expect(t, ok)
	testing.expect_value(t, v, 10 + 20 + 30)
	testing.expect_value(t, sync.atomic_load(&st.part_runs), 3)
	testing.expect(t, sync.atomic_load(&st.retries) >= 1, "the sum never waited for its parts")
	testing.expect(t, sync.atomic_load(&st.sum_runs) <= 3, "the sum ran again before its parts were made")

	// With nothing asked for any more, the parts go.
	testing.expect(t, async_settle(&a))
	testing.expect(t, async_settle(&a))
	_, has := cache_peek(&a, st.parts, nil, 1)
	testing.expect(t, !has, "a part outlived the build that read it")
}

// Low builds give way to a High one asked for while they run: the ones not
// started wait for the next tick, where the High build goes first.
@(test)
test_cache_low_gives_way :: proc(t: ^testing.T) {
	Way_State :: struct {
		low_done: int, // atomic
	}
	LOW :: 12
	for wide in ([2]bool{false, true}) {
		a: Async
		if !testing.expect(t, async_init(&a, 2)) do return
		defer async_destroy(&a)

		st: Way_State
		low, _ := cache_create(&a, Cache_Config(int, int){
			make = proc(ctx: rawptr, key: int, gen: ^u64, stop: ^bool) -> (int, Cache_Status) {
				time.sleep(10 * time.Millisecond)
				if lane, _ := lane_here(); lane == 0 do sync.atomic_add(&(^Way_State)(ctx).low_done, 1)
				return key, .Ok
			},
			ctx = &st,
			wide = wide,
		})
		high, _ := cache_create(&a, Cache_Config(int, int){
			make = proc(ctx: rawptr, key: int, gen: ^u64, stop: ^bool) -> (int, Cache_Status) {
				return key, .Ok
			},
		})

		// One Low build first, so the rest are asked for in one tick's batch
		// while it runs.
		_, _ = cache_get(&a, low, nil, 0, 1, .Low)
		for sync.atomic_load(&a.begun) == 0 do time.sleep(100 * time.Microsecond)
		for key in 1 ..< LOW do _, _ = cache_get(&a, low, nil, key, 1, .Low)
		for sync.atomic_load(&st.low_done) < 2 do time.sleep(time.Millisecond)

		v, ok := cache_wait(&a, high, nil, 7, 1, .High)
		testing.expect(t, ok)
		testing.expect_value(t, v, 7)
		testing.expect(t, sync.atomic_load(&st.low_done) < LOW, "the High build waited for every Low one")

		for key in 0 ..< LOW {
			v, ok = cache_wait(&a, low, nil, key, 1, .Low)
			testing.expect(t, ok)
			testing.expect_value(t, v, key)
		}
		testing.expect_value(t, sync.atomic_load(&st.low_done), LOW)
	}
}

// An entry that was already made when a build read it stays for that
// build's retry too, though nothing else holds it and it has no eviction
// delay.
@(test)
test_cache_retry_keeps_ready_entry :: proc(t: ^testing.T) {
	a: Async
	if !testing.expect(t, async_init(&a, 2)) do return
	defer async_destroy(&a)

	Keep_State :: struct {
		async:     ^Async,
		parts:     Cache(int, int),
		pin:       ^Access,
		part_runs: int, // atomic
	}
	held := access_open()
	defer access_destroy(&held)
	st := Keep_State{async = &a, pin = &held}
	st.parts, _ = cache_create(&a, Cache_Config(int, int){
		make = proc(ctx: rawptr, key: int, gen: ^u64, stop: ^bool) -> (int, Cache_Status) {
			sync.atomic_add(&(^Keep_State)(ctx).part_runs, 1)
			return key * 10, .Ok
		},
		ctx = &st,
		evict_after = time.Duration(0),
		evict_ticks = u64(0),
	})
	sums, _ := cache_create(&a, Cache_Config(int, int){
		make = proc(ctx: rawptr, key: int, gen: ^u64, stop: ^bool) -> (int, Cache_Status) {
			st := (^Keep_State)(ctx)
			first, first_state := cache_get(st.async, st.parts, nil, 1, 1)
			// The test's hold on part 1 ends here, with this build's read of
			// it the only thing left to keep it.
			access_close(st.pin)
			second, second_state := cache_get(st.async, st.parts, nil, 2, 1)
			if first_state != .Ready || second_state != .Ready do return 0, .Retry
			return first + second, .Ok
		},
		ctx = &st,
	})

	_, ok := cache_wait(&a, st.parts, &held, 1, 1)
	testing.expect(t, ok)
	v, sum_ok := cache_wait(&a, sums, nil, 1, 1)
	testing.expect(t, sum_ok)
	testing.expect_value(t, v, 30)
	testing.expect_value(t, sync.atomic_load(&st.part_runs), 2)
}

// A cache is destroyed, and an Async with it, while wide builds and builds
// that read another cache are asked for and running.
@(test)
test_cache_destroy_mid_build :: proc(t: ^testing.T) {
	Mid_State :: struct {
		async: ^Async,
		parts: Cache(int, int),
	}
	wide_make :: proc(ctx: rawptr, key: int, gen: ^u64, stop: ^bool) -> (int, Cache_Status) {
		lane, lanes := lane_here()
		total := 0
		if lane == 0 do total = key
		lane_broadcast(&total)
		for _ in 0 ..< 200 {
			if sync.atomic_load(stop) do break
			time.sleep(10 * time.Microsecond)
		}
		lane_sync()
		return total * lanes, .Ok
	}
	sum_make :: proc(ctx: rawptr, key: int, gen: ^u64, stop: ^bool) -> (int, Cache_Status) {
		st := (^Mid_State)(ctx)
		v, state := cache_get(st.async, st.parts, nil, key, 1)
		return v, state == .Ready ? .Ok : .Retry
	}

	for round in 0 ..< 60 {
		a: Async
		if !testing.expect(t, async_init(&a, 3)) do return
		st := Mid_State{async = &a}
		// The parts take the first row, so they would go first.
		st.parts, _ = cache_create(&a, Cache_Config(int, int){make = wide_make, wide = true})
		sums, _ := cache_create(&a, Cache_Config(int, int){make = sum_make, ctx = &st})
		wide, _ := cache_create(&a, Cache_Config(int, int){make = wide_make, wide = true})

		for key in 0 ..< 6 {
			_, _ = cache_get(&a, sums, nil, key, 1, key % 2 == 0 ? .High : .Low)
			_, _ = cache_get(&a, wide, nil, key, 1, .Low)
		}
		time.sleep(time.Duration(round % 12) * 150 * time.Microsecond)
		cache_destroy(&a, wide)
		if round % 2 == 0 do time.sleep(200 * time.Microsecond)
		async_destroy(&a)
	}
}

// run_lanes runs lane code with no Async: every lane on its share, lane 0's
// table handed to the rest, the caller's stop flag read on every lane, and
// the caller's own lane as it was once the call returns.
@(test)
test_run_lanes :: proc(t: ^testing.T) {
	Run_State :: struct {
		sum:     int, // atomic
		lanes:   int, // atomic: the most lanes seen
		stopped: int, // atomic: lanes that read the stop flag set
	}
	COUNT :: 10_000
	task :: proc(data: rawptr) {
		st := (^Run_State)(data)
		lane, lanes := lane_here()
		table: []int
		if lane == 0 do table = make([]int, COUNT)
		lane_broadcast(&table)
		first, end := lane_range(COUNT, lane, lanes)
		for i in first ..< end do table[i] = i
		lane_sync()
		if lane == 0 {
			sum := 0
			for v in table do sum += v
			delete(table)
			sync.atomic_store(&st.sum, sum)
			sync.atomic_store(&st.lanes, lanes)
		}
		if stopped() do sync.atomic_add(&st.stopped, 1)
	}

	for want in ([3]int{1, 4, 0}) {
		st: Run_State
		run_lanes(want, task, &st)
		testing.expect_value(t, st.sum, COUNT * (COUNT - 1) / 2)
		testing.expect_value(t, st.lanes, max(want, 1))
		testing.expect_value(t, st.stopped, 0)
		lane, lanes := lane_here()
		testing.expect(t, lane == 0 && lanes == 1, "run_lanes left the caller a lane of its call")
	}

	stop := true
	st: Run_State
	run_lanes(3, task, &st, &stop)
	testing.expect_value(t, st.stopped, 3)
	testing.expect(t, !stopped())
}

// worker_idx names the Async thread a build runs on, thin or wide, and no
// other thread: each of the Async's threads gets its own index.
@(test)
test_worker_idx :: proc(t: ^testing.T) {
	THREADS :: 4
	a: Async
	if !testing.expect(t, async_init(&a, THREADS)) do return
	defer async_destroy(&a)
	_, here := worker_idx().?
	testing.expect(t, !here, "a thread outside the Async has a worker index")

	Idx_State :: struct {
		seen: [THREADS]int, // atomic: builds run on each thread
		bad:  int,          // atomic: builds with no index or one out of range
	}
	idx_make :: proc(ctx: rawptr, key: int, gen: ^u64, stop: ^bool) -> (int, Cache_Status) {
		st := (^Idx_State)(ctx)
		if i, ok := worker_idx().?; ok && i >= 0 && i < THREADS {
			sync.atomic_add(&st.seen[i], 1)
		} else {
			sync.atomic_add(&st.bad, 1)
		}
		time.sleep(200 * time.Microsecond)
		return key, .Ok
	}
	thin_st, wide_st: Idx_State
	thin, _ := cache_create(&a, Cache_Config(int, int){make = idx_make, ctx = &thin_st})
	wide, _ := cache_create(&a, Cache_Config(int, int){make = idx_make, ctx = &wide_st, wide = true})

	for key in 0 ..< 64 do _, _ = cache_get(&a, thin, nil, key, 1)
	for key in 0 ..< 64 {
		_, ok := cache_wait(&a, thin, nil, key, 1)
		testing.expect(t, ok)
	}
	_, ok := cache_wait(&a, wide, nil, 1, 1)
	testing.expect(t, ok)

	testing.expect_value(t, thin_st.bad + wide_st.bad, 0)
	total := 0
	for n in thin_st.seen do total += n
	testing.expect_value(t, total, 64)
	// A wide build runs once on every thread, each under its own index.
	for n in wide_st.seen do testing.expect_value(t, n, 1)
}

// lane_alone makes one lane of a wide task one lane of one for a scope:
// lane code inside it runs by itself with its sync points doing nothing,
// and the lanes are back when the scope ends.
@(test)
test_lane_alone :: proc(t: ^testing.T) {
	Alone_State :: struct {
		inside: int, // atomic: lanes that saw (0, 1) inside the scope
		after:  int, // atomic: lanes that saw their own lane again after it
		sum:    int, // atomic
	}
	LANES :: 4
	task :: proc(data: rawptr) {
		st := (^Alone_State)(data)
		lane, lanes := lane_here()
		{
			lane_alone()
			l, n := lane_here()
			// Lane code by itself: a broadcast and a sync point with nobody
			// else at them return at once.
			v := lane + 1
			lane_broadcast(&v)
			lane_sync()
			if l == 0 && n == 1 do sync.atomic_add(&st.inside, 1)
			sync.atomic_add(&st.sum, v)
		}
		l, n := lane_here()
		if l == lane && n == lanes do sync.atomic_add(&st.after, 1)
		lane_sync()
	}
	st: Alone_State
	run_lanes(LANES, task, &st)
	testing.expect_value(t, st.inside, LANES)
	testing.expect_value(t, st.after, LANES)
	testing.expect_value(t, st.sum, LANES * (LANES + 1) / 2)
}

@(test)
test_worker_temp_allocator_idle_release :: proc(t: ^testing.T) {
	LANES :: 4
	Temp_State :: struct {
		seen:       [LANES]bool,
		used_match: [LANES]bool,
		cap_before: [LANES]uint,
		cap_after:  [LANES]uint,
	}
	st: Temp_State

	a: Async
	if !testing.expect(t, async_init(&a, LANES)) do return
	defer async_destroy(&a)

	cache, cache_ok := cache_create(&a, Cache_Config(int, Temp_State){
		make = proc(ctx: rawptr, key: int, gen: ^u64, stop: ^bool) -> (Temp_State, Cache_Status) {
			_ = key
			_ = gen
			_ = stop
			lane, _ := lane_here()
			ta := (^runtime.Default_Temp_Allocator)(context.temp_allocator.data)
			cap_before := ta.arena.total_capacity
			used_match := true
			{
				runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
				used0 := ta.arena.total_used
				buf := make([]byte, 1024, context.temp_allocator)
				buf[0] = 1
				if ta.arena.total_used <= used0 {
					used_match = false
				}
			}
			used_match &&= ta.arena.total_used == 0
			cap_after := ta.arena.total_capacity

			st := (^Temp_State)(ctx)
			st.seen[lane] = true
			st.used_match[lane] = used_match
			st.cap_before[lane] = cap_before
			st.cap_after[lane] = cap_after
			lane_sync()
			out: Temp_State
			if lane == 0 do out = st^
			lane_sync()
			return out, .Ok
		},
		ctx         = &st,
		wide        = true,
		evict_after = 0,
		evict_ticks = 0,
	})
	if !testing.expect(t, cache_ok) do return

	access := access_open()
	defer access_destroy(&access)

	// Key 1: warm the lanes' temp allocators and check guarded rewind.
	s1, ok1 := cache_wait(&a, cache, &access, 1, 1)
	testing.expect(t, ok1)
	for lane in 0 ..< LANES {
		testing.expect(t, s1.seen[lane])
		testing.expect(t, s1.used_match[lane], "DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD must work on Async lanes")
		testing.expect(t, s1.cap_after[lane] > 0)
	}

	// Key 2: next busy tick keeps scratch warm across lanes.
	s2, ok2 := cache_wait(&a, cache, &access, 2, 1)
	testing.expect(t, ok2)
	for lane in 0 ..< LANES {
		testing.expect(t, s2.cap_before[lane] > 0, "busy ticks must keep worker temp allocator warm")
	}

	// Idle tick (no builds): releases every lane's temp allocator.
	testing.expect(t, async_settle(&a))

	// Key 3: starts at 0 capacity on every lane, then lazily allocates again.
	s3, ok3 := cache_wait(&a, cache, &access, 3, 1)
	testing.expect(t, ok3)
	for lane in 0 ..< LANES {
		testing.expect_value(t, s3.cap_before[lane], uint(0))
		testing.expect(t, s3.cap_after[lane] > 0)
	}
}

// Broadcasts in a row, from every lane in turn, small and large: each lane
// ends with the root's value, with other sync points between them or none.
@(test)
test_lane_broadcast_in_a_row :: proc(t: ^testing.T) {
	LANES :: 4
	ROUNDS :: 2000
	Big :: struct {
		v: [BROADCAST_BYTES / 8 + 1]u64,
	}
	St :: struct {
		bad: int, // atomic: values a lane got that were not the root's
	}
	task :: proc(data: rawptr) {
		st := (^St)(data)
		lane, lanes := lane_here()
		for i in 0 ..< ROUNDS {
			root := i % lanes
			// What only the root knows, until it is broadcast.
			small := [2]u64{u64(lane) << 32 | u64(i), ~u64(i)}
			lane_broadcast(&small, root)
			if small != {u64(root) << 32 | u64(i), ~u64(i)} do sync.atomic_add(&st.bad, 1)

			// The next one at once, from another lane, with nothing between.
			next := (root + 1) % lanes
			flag := u8(lane)
			lane_broadcast(&flag, next)
			if flag != u8(next) do sync.atomic_add(&st.bad, 1)

			if i % 3 == 0 do lane_sync()

			big: Big
			for &x, k in big.v do x = u64(lane) * 1000 + u64(k) + u64(i)
			lane_broadcast(&big, root)
			for x, k in big.v {
				if x != u64(root) * 1000 + u64(k) + u64(i) do sync.atomic_add(&st.bad, 1)
			}
		}
	}
	st: St
	run_lanes(LANES, task, &st)
	testing.expect_value(t, st.bad, 0)
	// A lane alone keeps its own value.
	own := 7
	lane_broadcast(&own)
	testing.expect_value(t, own, 7)
}
