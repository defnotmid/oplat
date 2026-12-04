package work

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
	publish_calls: int,
	destroy_calls: int,
	live_seqs:     [512]bool,
	publish_tid:   int,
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

@(private = "file")
wait_pending :: proc(c: ^Cache($K, $V), min_pending := 1) -> bool {
	for _ in 0 ..< 5_000 {
		total := 0
		for &s in c.stripes do total += sync.atomic_load_explicit(&s.pending_publish, .Relaxed)
		if total >= min_pending do return true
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
basic_publish :: proc(ctx: rawptr, v: ^Test_Val) {
	st := (^Test_State)(ctx)
	sync.mutex_lock(&st.mutex)
	st.publish_calls += 1
	st.publish_tid = sync.current_thread_id()
	sync.mutex_unlock(&st.mutex)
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
basic_cfg :: proc(st: ^Test_State, evict_after: time.Duration = 0, evict_ticks: u64 = 0) -> Cache_Config(int, Test_Val) {
	return {
		make        = basic_make,
		publish     = basic_publish,
		destroy     = basic_destroy,
		ctx         = st,
		evict_after = evict_after,
		evict_ticks = evict_ticks,
	}
}

@(test)
test_cache_hit_miss_stale :: proc(t: ^testing.T) {
	p: Pool
	if !testing.expect(t, pool_init(&p, 2)) do return
	defer pool_destroy(&p)

	st := Test_State{gate_on = true}
	c: Cache(int, Test_Val)
	cache_init(&c, &p, basic_cfg(&st))
	defer cache_destroy(&c)

	// Miss spawns one job; concurrent get with different gen/priority while
	// running requests nothing.
	{
		acc := access_open()
		defer access_destroy(&acc)
		v0, s0 := cache_get(&c, &acc, 7, 1, .High)
		testing.expect_value(t, s0, Cache_State.Pending)
		testing.expect_value(t, v0.seq, 0)
		v1, s1 := cache_get(&c, &acc, 7, 2, .Low)
		testing.expect_value(t, s1, Cache_State.Pending)
		testing.expect_value(t, v1.seq, 0)
	}
	testing.expect(t, wait_entered(&st, 1), "worker never entered make")
	sync.mutex_lock(&st.mutex)
	st.gate_on = false
	sync.cond_broadcast(&st.cond)
	sync.mutex_unlock(&st.mutex)

	testing.expect(t, wait_pending(&c), "gen 1 never finished")
	cache_tick(&c)
	testing.expect_value(t, st.make_calls, 1)
	testing.expect_value(t, st.publish_calls, 1)

	// Hit on gen 1 + peek without spawning.
	{
		acc := access_open()
		defer access_destroy(&acc)
		v, state := cache_get(&c, &acc, 7, 1)
		testing.expect_value(t, state, Cache_State.Ready)
		testing.expect_value(t, v.gen, u64(1))
		pv, pok := cache_peek(&c, &acc, 7)
		testing.expect(t, pok, "peek missed live key")
		testing.expect_value(t, pv.gen, u64(1))
		_, miss_peek := cache_peek(&c, &acc, 99)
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
		v2, s2 := cache_get(&c, &acc, 7, 2, .Low)
		testing.expect_value(t, s2, Cache_State.Stale)
		testing.expect_value(t, v2.gen, u64(1))
		v3, s3 := cache_get(&c, &acc, 7, 3, .High)
		testing.expect_value(t, s3, Cache_State.Stale)
		testing.expect_value(t, v3.gen, u64(1))
	}
	testing.expect(t, wait_entered(&st, 1), "gen 2 never entered make")
	sync.mutex_lock(&st.mutex)
	st.gate_on = false
	sync.cond_broadcast(&st.cond)
	sync.mutex_unlock(&st.mutex)

	testing.expect(t, wait_pending(&c), "gen 2 never finished")
	cache_tick(&c)
	testing.expect_value(t, st.make_calls, 2)
	testing.expect_value(t, st.destroy_calls, 1)

	// Next touch for gen 3 now spawns gen 3 and gets stale gen 2.
	{
		acc := access_open()
		defer access_destroy(&acc)
		v, state := cache_get(&c, &acc, 7, 3)
		testing.expect_value(t, state, Cache_State.Stale)
		testing.expect_value(t, v.gen, u64(2))
	}
	testing.expect(t, wait_pending(&c), "gen 3 never finished")
	cache_tick(&c)
	testing.expect_value(t, st.make_calls, 3)

	acc := access_open()
	defer access_destroy(&acc)
	v_final, s_final := cache_get(&c, &acc, 7, 3)
	testing.expect_value(t, s_final, Cache_State.Ready)
	testing.expect_value(t, v_final.gen, u64(3))
}

@(test)
test_cache_gen_and_struct_keys :: proc(t: ^testing.T) {
	Key :: struct {
		tag: u8,
		id:  u64,
	}
	p: Pool
	if !testing.expect(t, pool_init(&p, 1)) do return
	defer pool_destroy(&p)

	State :: struct {
		mutex:        sync.Mutex,
		cond:         sync.Cond,
		calls:        int,
		override_gen: u64,
		gate_on:      bool,
		gate_entered: int,
	}
	st := State{override_gen = 2}
	c: Cache(Key, u64)
	cache_init(&c, &p, Cache_Config(Key, u64){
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
	defer cache_destroy(&c)

	acc := access_open()
	defer access_destroy(&acc)

	// Ask for gen 1; make reports it built gen 2. Next cache_get(gen=2) hits
	// without re-rendering.
	_, pending := cache_get(&c, &acc, Key{tag = 3, id = 42}, 1)
	testing.expect_value(t, pending, Cache_State.Pending)
	testing.expect(t, wait_pending(&c))
	cache_tick(&c)
	hit, state := cache_get(&c, &acc, Key{tag = 3, id = 42}, 2)
	testing.expect_value(t, state, Cache_State.Ready)
	testing.expect_value(t, hit, u64(62))
	testing.expect_value(t, st.calls, 1)
	access_close(&acc)

	// Numerically smaller gen triggers rebuild because gen is equality-only.
	val2, ok2 := cache_wait(&c, &acc, Key{tag = 3, id = 42}, 7)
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
	_, pend2 := cache_get(&c, &acc, Key{tag = 4, id = 5}, 1)
	testing.expect_value(t, pend2, Cache_State.Pending)
	sync.mutex_lock(&st.mutex)
	for st.gate_entered == 0 do sync.cond_wait(&st.cond, &st.mutex)
	st.gate_on = false
	sync.cond_broadcast(&st.cond)
	sync.mutex_unlock(&st.mutex)

	wval, wok := cache_wait(&c, &acc, Key{tag = 4, id = 5}, 2)
	testing.expect(t, wok)
	testing.expect_value(t, wval, u64(25))
	testing.expect_value(t, st.calls, 3)
}

@(test)
test_cache_failed_vs_cancelled :: proc(t: ^testing.T) {
	p: Pool
	if !testing.expect(t, pool_init(&p, 2)) do return
	defer pool_destroy(&p)

	st := Test_State{fail_gen = 1, cancel_gen = 3}
	c: Cache(int, Test_Val)
	cache_init(&c, &p, basic_cfg(&st))
	defer cache_destroy(&c)

	// Failed with no prior value returns zero and is terminal for its gen.
	{
		acc := access_open()
		defer access_destroy(&acc)
		_, s := cache_get(&c, &acc, 1, 1)
		testing.expect_value(t, s, Cache_State.Pending)
	}
	testing.expect(t, wait_pending(&c))
	cache_tick(&c)
	testing.expect_value(t, st.make_calls, 1)
	{
		acc := access_open()
		defer access_destroy(&acc)
		v1, s1 := cache_get(&c, &acc, 1, 1)
		testing.expect_value(t, s1, Cache_State.Failed)
		testing.expect_value(t, v1.seq, 0)
		_, s2 := cache_get(&c, &acc, 1, 1)
		testing.expect_value(t, s2, Cache_State.Failed)
		testing.expect_value(t, st.make_calls, 1)

		_, wok := cache_wait(&c, &acc, 2, 1)
		testing.expect(t, !wok, "cache_wait didn't return false on Failed")
	}

	// Valid gen 2 succeeds.
	{
		acc := access_open()
		defer access_destroy(&acc)
		v, ok := cache_wait(&c, &acc, 1, 2)
		testing.expect(t, ok)
		testing.expect_value(t, v.gen, u64(2))
	}

	// Cancelled preserves gen 2 value and re-requests on next touch.
	{
		acc := access_open()
		defer access_destroy(&acc)
		v, state := cache_get(&c, &acc, 1, 3)
		testing.expect_value(t, state, Cache_State.Stale)
		testing.expect_value(t, v.gen, u64(2))
	}
	testing.expect(t, wait_pending(&c))
	destroy_before := st.destroy_calls
	cache_tick(&c)
	testing.expect_value(t, st.destroy_calls, destroy_before)

	st.cancel_gen = 0
	{
		acc := access_open()
		defer access_destroy(&acc)
		v, state := cache_get(&c, &acc, 1, 3)
		testing.expect_value(t, state, Cache_State.Stale)
		testing.expect_value(t, v.gen, u64(2))
	}
	testing.expect(t, wait_pending(&c))
	cache_tick(&c)
	{
		acc := access_open()
		defer access_destroy(&acc)
		v, state := cache_get(&c, &acc, 1, 3)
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
		_, wok := cache_wait(&c, &acc, 1, 4)
		testing.expect(t, !wok, "cache_wait returned ok on failed gen 4")
		testing.expect_value(t, st.destroy_calls, destroy_before)

		gv, gs := cache_get(&c, &acc, 1, 4)
		testing.expect_value(t, gs, Cache_State.Failed)
		testing.expect_value(t, gv.gen, u64(3))

		pv, pok := cache_peek(&c, &acc, 1)
		testing.expect(t, pok)
		testing.expect_value(t, pv.gen, u64(3))
	}

	// Subsequent gen 5 succeeds and replaces preserved gen 3 value.
	{
		acc := access_open()
		defer access_destroy(&acc)
		sv, ss := cache_get(&c, &acc, 1, 5)
		testing.expect_value(t, ss, Cache_State.Stale)
		testing.expect_value(t, sv.gen, u64(3))
	}
	testing.expect(t, wait_pending(&c))
	cache_tick(&c)
	testing.expect_value(t, st.destroy_calls, destroy_before + 1)
	{
		acc := access_open()
		defer access_destroy(&acc)
		rv, rs := cache_get(&c, &acc, 1, 5)
		testing.expect_value(t, rs, Cache_State.Ready)
		testing.expect_value(t, rv.gen, u64(5))
	}
}

@(test)
test_cache_headless_sequences :: proc(t: ^testing.T) {
	// Zero-thread pool works without deadlocking.
	{
		p0: Pool
		if !testing.expect(t, pool_init(&p0, 0)) do return
		defer pool_destroy(&p0)
		st0 := Test_State{}
		c0: Cache(int, Test_Val)
		cache_init(&c0, &p0, basic_cfg(&st0))
		defer cache_destroy(&c0)

		acc := access_open()
		defer access_destroy(&acc)
		_, s := cache_get(&c0, &acc, 1, 1)
		testing.expect_value(t, s, Cache_State.Pending)
		access_close(&acc)
		cache_tick(&c0)
		v, s2 := cache_get(&c0, &acc, 1, 1)
		testing.expect_value(t, s2, Cache_State.Ready)
		testing.expect_value(t, v.gen, u64(1))
		access_close(&acc)

		v2, ok2 := cache_wait(&c0, &acc, 2, 5)
		testing.expect(t, ok2)
		testing.expect_value(t, v2.gen, u64(5))
	}

	p: Pool
	if !testing.expect(t, pool_init(&p, 2)) do return
	defer pool_destroy(&p)

	st := Test_State{}
	c: Cache(int, Test_Val)
	cache_init(&c, &p, basic_cfg(&st))
	defer cache_destroy(&c)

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
	v1, ok1 := cache_wait(&c, &acc, 10, 1)
	testing.expect(t, ok1 && v1.gen == 1)
	access_close(&acc)

	sync.mutex_lock(&st.mutex)
	st.gate_on = true
	st.gate_entered = 0
	sync.mutex_unlock(&st.mutex)
	{
		sacc := access_open()
		defer access_destroy(&sacc)
		stale_v, sstate := cache_get(&c, &sacc, 10, 2)
		testing.expect_value(t, sstate, Cache_State.Stale)
		testing.expect_value(t, stale_v.gen, u64(1))
	}
	testing.expect(t, wait_entered(&st, 1))

	rel := thread.create_and_start_with_poly_data(&st, release_worker)
	v_rot, ok_rot := cache_wait(&c, &acc, 10, 3)
	thread.join(rel)
	thread.destroy(rel)
	testing.expect(t, ok_rot)
	testing.expect_value(t, v_rot.gen, u64(3))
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
		_, sstate := cache_get(&c, &sacc, 20, 11)
		testing.expect_value(t, sstate, Cache_State.Pending)
	}
	testing.expect(t, wait_entered(&st, 1))
	rel2 := thread.create_and_start_with_poly_data(&st, release_worker)
	v_hid, ok_hid := cache_wait(&c, &acc, 20, 12)
	thread.join(rel2)
	thread.destroy(rel2)
	testing.expect(t, ok_hid)
	testing.expect_value(t, v_hid.gen, u64(12))
}

@(test)
test_cache_expiry_and_stop :: proc(t: ^testing.T) {
	p: Pool
	if !testing.expect(t, pool_init(&p, 2)) do return
	defer pool_destroy(&p)

	st := Test_State{}
	c: Cache(int, Test_Val)
	cache_init(&c, &p, basic_cfg(&st, evict_after = 30 * time.Millisecond, evict_ticks = 2))
	defer cache_destroy(&c)

	acc := access_open()
	defer access_destroy(&acc)
	v, ok := cache_wait(&c, &acc, 1, 1)
	testing.expect(t, ok && v.gen == 1)

	// Pinned by `acc`: survives 3 ticks and past threshold.
	time.sleep(50 * time.Millisecond)
	cache_tick(&c)
	cache_tick(&c)
	cache_tick(&c)
	testing.expect_value(t, st.destroy_calls, 0)

	main_tid := sync.current_thread_id()
	_, pok := cache_peek(&c, nil, 1)
	testing.expect(t, pok)
	access_close(&acc)

	// Untouched past threshold, tick 1 keeps it alive, tick 2 evicts.
	time.sleep(50 * time.Millisecond)
	cache_tick(&c)
	testing.expect_value(t, st.destroy_calls, 0)
	cache_tick(&c)
	testing.expect_value(t, st.destroy_calls, 1)

	// Expired in-flight job receives stop and aborts nested run map.
	Stop_Job_Ctx :: struct {
		pool:       ^Pool,
		started:    int,
		ran_chunks: int,
		saw_stop:   bool,
		stopped_rv: bool,
	}
	sj := Stop_Job_Ctx{pool = &p}
	c2: Cache(int, int)
	cache_init(&c2, &p, Cache_Config(int, int){
		make = proc(ctx: rawptr, key: int, gen: ^u64, stop: ^bool) -> (int, Cache_Status) {
			s := (^Stop_Job_Ctx)(ctx)
			sync.atomic_add(&s.started, 1)
			for !sync.atomic_load(stop) do time.sleep(time.Millisecond)
			s.saw_stop = true
			stopped := run(s.pool, 32, proc(data: rawptr, first, end: int) {
				sync.atomic_add((^int)(data), 1)
			}, &s.ran_chunks)
			s.stopped_rv = stopped
			return 0, .Cancelled
		},
		ctx         = &sj,
		evict_after = 20 * time.Millisecond,
		evict_ticks = 2,
	})
	defer cache_destroy(&c2)

	_, s := cache_get(&c2, nil, 5, 1)
	testing.expect_value(t, s, Cache_State.Pending)
	for _ in 0 ..< 5_000 {
		if sync.atomic_load(&sj.started) > 0 do break
		time.sleep(time.Millisecond)
	}
	time.sleep(35 * time.Millisecond)
	cache_tick(&c2) // tick 1
	cache_tick(&c2) // tick 2 -> sets stop = true on in-flight node
	testing.expect(t, wait_pending(&c2), "stopped job never finished")
	cache_tick(&c2) // tick 3 -> finishes Cancelled and evicts expired node
	testing.expect(t, sj.saw_stop)
	testing.expect(t, sj.stopped_rv)
	testing.expect_value(t, sj.ran_chunks, 0)

	// Confirm publish runs on cache_tick caller thread.
	_, _ = cache_get(&c, nil, 2, 1)
	testing.expect(t, wait_pending(&c))
	cache_tick(&c)
	testing.expect_value(t, st.publish_tid, main_tid)
}

@(test)
test_cache_stripe_contention :: proc(t: ^testing.T) {
	p: Pool
	if !testing.expect(t, pool_init(&p, 4)) do return
	defer pool_destroy(&p)

	c: Cache(int, u64)
	cache_init(&c, &p, Cache_Config(int, u64){
		make = proc(ctx: rawptr, key: int, gen: ^u64, stop: ^bool) -> (u64, Cache_Status) {
			return u64(key) * 1000 + gen^, .Ok
		},
	})
	defer cache_destroy(&c)

	for &s in c.stripes {
		testing.expect(t, uintptr(&s) % 128 == 0, "stripe not aligned to 128 bytes")
	}

	// Pick 16 keys that map to stripe 0.
	stripe_keys: [16]int
	found := 0
	for k := 0; found < len(stripe_keys); k += 1 {
		_, si := slot_and_stripe(&c, k)
		if si == 0 {
			stripe_keys[found] = k
			found += 1
		}
	}

	// Phase 1: concurrent builds, waits, and ticks on stripe 0 across changing gens.
	Worker_Ctx :: struct {
		c:      ^Cache(int, u64),
		keys:   ^[16]int,
		id:     int,
		pinned: bool,
		bad:    i32,
	}
	wctx: [8]Worker_Ctx
	threads: [8]^thread.Thread
	for i in 0 ..< len(threads) {
		wctx[i] = {c = &c, keys = &stripe_keys, id = i}
		threads[i] = thread.create_and_start_with_poly_data(&wctx[i], proc(w: ^Worker_Ctx) {
			for iter in 0 ..< 200 {
				k := w.keys[(iter + w.id) % len(w.keys)]
				gen := u64(iter % 3 + 1)
				if iter % 10 == 0 {
					v, ok := cache_wait(w.c, nil, k, gen)
					if !ok || v != u64(k) * 1000 + gen do sync.atomic_add(&w.bad, 1)
				} else if iter % 5 == 0 {
					v, ok := cache_peek(w.c, nil, k)
					if ok && v % 1000 == 0 do sync.atomic_add(&w.bad, 1)
				} else {
					v, state := cache_get(w.c, nil, k, gen)
					if state == .Ready && v != u64(k) * 1000 + gen do sync.atomic_add(&w.bad, 1)
					if state == .Stale && v / 1000 != u64(k) do sync.atomic_add(&w.bad, 1)
				}
			}
		})
	}
	for _ in 0 ..< 20 {
		cache_tick(&c)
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
		v, ok := cache_wait(&c, nil, k, 3)
		testing.expect(t, ok && v == u64(k) * 1000 + 3)
	}
	for i in 0 ..< len(threads) {
		wctx[i] = {c = &c, keys = &stripe_keys, id = i, pinned = true}
		threads[i] = thread.create_and_start_with_poly_data(&wctx[i], proc(w: ^Worker_Ctx) {
			acc := access_open()
			defer access_destroy(&acc)
			for iter in 0 ..< 200 {
				k := w.keys[(iter + w.id) % len(w.keys)]
				if iter % 4 == 0 {
					v, ok := cache_peek(w.c, &acc, k)
					if !ok || v != u64(k) * 1000 + 3 do sync.atomic_add(&w.bad, 1)
				} else {
					v, state := cache_get(w.c, &acc, k, 3)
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
	cache_tick(&c)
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

	p: Pool
	if !testing.expect(t, pool_init(&p, 2, alloc)) do return
	defer pool_destroy(&p)

	st := Test_State{}
	c: Cache(int, Test_Val)
	cache_init(&c, &p, basic_cfg(&st, evict_after = 10 * time.Millisecond, evict_ticks = 2), alloc)

	// Single Access reused across frames allocates overflow storage once for > 64 pins.
	acc := access_open(alloc)
	round1_used: uint
	allocs_after_r0: i64
	for round in 0 ..< 3 {
		for k in 0 ..< 160 {
			v, ok := cache_wait(&c, &acc, k, u64(round + 1))
			testing.expect(t, ok && v.gen == u64(round + 1))
		}
		access_close(&acc)

		used := uint(0)
		for &s in c.stripes do used += virtual.arena_total_used(&s.arena)
		if round == 0 {
			round1_used = used
			allocs_after_r0 = track.total_allocation_count
			testing.expect(t, round1_used > 0, "expected stripe arenas to allocate nodes")
		} else {
			testing.expect_value(t, used, round1_used)
			testing.expect_value(t, track.total_allocation_count, allocs_after_r0)
		}

		time.sleep(20 * time.Millisecond)
		cache_tick(&c)
		cache_tick(&c)
		for &s in c.stripes do testing.expect_value(t, sync.atomic_load_explicit(&s.node_count, .Relaxed), 0)
	}

	// Verify cache_destroy cleans up live values AND unpublished Finished values.
	_, ok := cache_wait(&c, &acc, 1, 10)
	testing.expect(t, ok)
	access_close(&acc)

	_, st2 := cache_get(&c, &acc, 2, 10)
	testing.expect_value(t, st2, Cache_State.Pending)
	access_destroy(&acc)
	testing.expect(t, wait_pending(&c))

	cache_destroy(&c)

	for v in st.live_seqs do testing.expect(t, !v, "value leaked without destroy")
}
