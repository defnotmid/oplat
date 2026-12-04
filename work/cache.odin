// Generation-checked, stripe-sharded artifact cache on a Pool.
//
// Callers look up plain value keys inside an Access scope. Hits take a shared
// read lock and check equality against the last completed generation; misses or
// stale entries return the previous value (Stale) or zero (Pending) and enqueue
// at most one Job per key on the Pool. Finished jobs publish and expired entries
// evict once per frame in cache_tick (or synchronously in cache_wait).
package work

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:sync"
import "core:time"

DEFAULT_EVICT_AFTER :: 2 * time.Second
DEFAULT_EVICT_TICKS :: u64(2)
DEFAULT_CACHE_SLOTS :: 256

// Outcome returned by Cache_Config.make for a single generation build.
Cache_Status :: enum u8 {
	Ok,
	Failed,
	Cancelled,
}

// State reported by cache_get for the requested (key, gen).
Cache_State :: enum u8 {
	Pending, // No completed value yet; a request for this key is queued or running.
	Stale,   // Returned an older completed value while a newer request is in flight.
	Ready,   // Returned value matches the requested gen.
	Failed,  // Requested gen failed; terminal for this gen, preserving any prior value.
}

// App-supplied callbacks and eviction defaults for a Cache.
Cache_Config :: struct($K, $V: typeid) {
	// Worker entry point. Polls stop^ (nested lanes calls stop automatically).
	// `gen^` holds the requested gen on entry and may be updated with what was built.
	make:        proc(ctx: rawptr, key: K, gen: ^u64, stop: ^bool) -> (val: V, status: Cache_Status),
	publish:     proc(ctx: rawptr, val: ^V), // Optional finalize hook run outside locks before .Ok becomes visible.
	destroy:     proc(ctx: rawptr, val: V),  // Optional destructor for replaced, evicted, or destroyed .Ok values.
	ctx:         rawptr,
	evict_after: time.Duration, // 0 keeps DEFAULT_EVICT_AFTER; negative disables time delay.
	evict_ticks: u64,           // 0 keeps DEFAULT_EVICT_TICKS.
}

// Scoped borrow guard tracking cached values handed out on the current thread
// so eviction and replacement cannot destroy a value while in use.
Access :: struct {
	inline_pts: [64]^Access_Point,
	inline_n:   int,
	extra:      [dynamic]^Access_Point,
	allocator:  runtime.Allocator,
}

// Opens an Access scope. Pair with access_close(&a) each frame and
// access_destroy(&a) at teardown when more than 64 entries may be pinned.
access_open :: proc(allocator := context.allocator) -> Access {
	return {allocator = allocator}
}

// Releases all pins in `a` and clears it for reuse without freeing its overflow buffer.
access_close :: proc(a: ^Access) {
	for pt in a.inline_pts[:a.inline_n] {
		old := sync.atomic_sub_explicit(&pt.refcount, 1, .Release)
		assert(old > 0, "access_close on unpinned access point")
	}
	for pt in a.extra {
		old := sync.atomic_sub_explicit(&pt.refcount, 1, .Release)
		assert(old > 0, "access_close on unpinned access point")
	}
	a.inline_n = 0
	clear(&a.extra)
}

// Releases any remaining pins in `a`, frees its overflow buffer, and zeros `a`.
access_destroy :: proc(a: ^Access) {
	access_close(a)
	delete(a.extra)
	a^ = {}
}

@(private = "file")
Access_Point :: struct {
	refcount:     u64,
	last_time_ns: i64,
	last_tick:    u64,
}

@(private = "file")
Node_Job_State :: enum u8 { Idle, Running, Finished, Publishing }

@(private = "file")
Cache_Node :: struct($K, $V: typeid) {
	prev, link:     ^Cache_Node(K, V),
	key:            K,
	val:            V,
	has_val:        bool,
	has_completed:  bool,
	failed:         bool,
	completed_gen:  u64,
	access:         Access_Point,
	evict_ns:       i64,
	job_state:      Node_Job_State,
	stop:           bool,
	job:            Job,
	pending_gen:    u64,
	pending_val:    V,
	pending_status: Cache_Status,
	cache:          ^Cache(K, V),
	stripe:         ^Cache_Stripe(K, V),
}

// Padded to 128 bytes so each stripe's lock, futex, and counters sit on their
// own cache line across x86-64 (64 B) and Apple Silicon (128 B).
@(private = "file")
Cache_Stripe :: struct($K, $V: typeid) #align(128) {
	rw:              sync.RW_Mutex,
	cv:              sync.Futex,
	arena:           virtual.Arena,
	free_nodes:      ^Cache_Node(K, V),
	slot_first:      int,
	slot_end:        int,
	node_count:      int,
	pending_publish: int,
	in_flight:       int,
}

// Generation-checked artifact cache sharded across one stripe per physical
// core. Must not move after cache_init, as jobs point back into it and its
// stripes.
Cache :: struct($K, $V: typeid) where intrinsics.type_is_valid_map_key(K) {
	pool:        ^Pool,
	cfg:         Cache_Config(K, V),
	slots:       []List(Cache_Node(K, V)),
	slot_mask:   u64,
	slot_shift:  u64,
	stripes:     []Cache_Stripe(K, V),
	tick:        u64,
	epoch:       time.Tick,
	evict_ns:    i64,
	evict_ticks: u64,
	allocator:   runtime.Allocator,
}

@(private)
CACHE_HASH_SEED :: uintptr(0x9e3779b97f4a7c15)

// Matches Odin's map[K]V semantics (type_hasher_proc + ==), which relies on
// normal struct construction zeroing padding; field-wise hashing/equality can
// be revisited later if keys with uninitialized padding are ever needed.
@(private)
hash_key :: #force_inline proc(key: $K) -> u64 {
	k := key
	return u64(intrinsics.type_hasher_proc(K)(&k, CACHE_HASH_SEED))
}

@(private = "file")
cache_stripe_count :: proc() -> int {
	phys, _, ok := _cores()
	return max(ok ? phys : os.get_processor_core_count(), 1)
}

@(private = "file")
stripe_arena_init :: proc() -> virtual.Arena {
	return {kind = .Growing, flags = {.Single_Thread}, minimum_block_size = 64 * mem.Kilobyte, default_commit_size = uint(mem.PAGE_SIZE)}
}

@(private = "file")
touch_access :: #force_inline proc(epoch: time.Tick, pt: ^Access_Point, cur_tick: u64) {
	if sync.atomic_load_explicit(&pt.last_tick, .Relaxed) != cur_tick {
		sync.atomic_store_explicit(&pt.last_time_ns, i64(time.tick_since(epoch)), .Relaxed)
		sync.atomic_store_explicit(&pt.last_tick, cur_tick, .Relaxed)
	}
}

@(private = "file")
pin_access :: proc(a: ^Access, pt: ^Access_Point) {
	if a == nil do return
	sync.atomic_add_explicit(&pt.refcount, 1, .Acquire)
	if a.inline_n < len(a.inline_pts) {
		a.inline_pts[a.inline_n] = pt
		a.inline_n += 1
		return
	}
	if cap(a.extra) == 0 {
		alloc := a.allocator.procedure != nil ? a.allocator : context.allocator
		a.extra = make([dynamic]^Access_Point, 0, 64, alloc)
	}
	append(&a.extra, pt)
}

@(private = "file")
is_expired :: #force_inline proc(pt: ^Access_Point, evict_ns, now: i64, tick, evict_ticks: u64) -> bool {
	if sync.atomic_load_explicit(&pt.refcount, .Acquire) != 0 do return false
	return sync.atomic_load_explicit(&pt.last_time_ns, .Relaxed) + evict_ns <= now &&
		sync.atomic_load_explicit(&pt.last_tick, .Relaxed) + evict_ticks <= tick
}

@(private = "file")
resolve_evict_ns :: #force_inline proc(d: time.Duration, fallback: i64) -> i64 {
	if d > 0 do return i64(d)
	return d < 0 ? 0 : fallback
}

@(private)
slot_and_stripe :: #force_inline proc(c: ^Cache($K, $V), key: K) -> (slot_idx, stripe_idx: int) {
	s := hash_key(key) & c.slot_mask
	return int(s), int((s * u64(len(c.stripes))) >> c.slot_shift)
}

@(private = "file")
take_val :: #force_inline proc(access: ^Access, n: ^Cache_Node($K, $V)) -> (v: V) {
	if n.has_val {
		pin_access(access, &n.access)
		v = n.val
	}
	return
}

@(private = "file")
find_node :: #force_inline proc(slot: ^List(Cache_Node($K, $V)), key: K) -> ^Cache_Node(K, V) {
	for n := slot.head; n != nil; n = n.link {
		if n.key == key do return n
	}
	return nil
}

@(private = "file")
find_or_create_node :: proc(c: ^Cache($K, $V), slot: ^List(Cache_Node(K, V)), s: ^Cache_Stripe(K, V), key: K, cur_tick: u64, want_evict: i64, update_evict := true) -> ^Cache_Node(K, V) {
	if n := find_node(slot, key); n != nil {
		touch_access(c.epoch, &n.access, cur_tick)
		if update_evict do sync.atomic_store_explicit(&n.evict_ns, want_evict, .Relaxed)
		return n
	}
	n := s.free_nodes
	if n != nil {
		s.free_nodes = n.link
		n^ = {}
	} else {
		bytes, err := virtual.arena_alloc(&s.arena, size_of(Cache_Node(K, V)), align_of(Cache_Node(K, V)))
		assert(err == nil, "stripe arena allocation failed")
		n = (^Cache_Node(K, V))(raw_data(bytes))
	}
	n.key = key
	sync.atomic_store_explicit(&n.access.last_time_ns, i64(time.tick_since(c.epoch)), .Relaxed)
	sync.atomic_store_explicit(&n.access.last_tick, cur_tick, .Relaxed)
	sync.atomic_store_explicit(&n.evict_ns, want_evict, .Relaxed)
	push(slot, n)
	sync.atomic_add_explicit(&s.node_count, 1, .Relaxed)
	return n
}

@(private = "file")
start_node_job :: proc(c: ^Cache($K, $V), s: ^Cache_Stripe(K, V), n: ^Cache_Node(K, V), gen: u64) {
	assert(n.job_state == .Idle)
	n.pending_gen = gen
	sync.atomic_store_explicit(&n.stop, false, .Relaxed)
	n.cache, n.stripe = c, s
	n.job = {
		data = n,
		stop = &n.stop,
		procedure = proc(data: rawptr) {
			node := (^Cache_Node(K, V))(data)
			c, s := node.cache, node.stripe
			built_gen := node.pending_gen
			val, status := c.cfg.make(c.cfg.ctx, node.key, &built_gen, &node.stop)

			sync.rw_mutex_lock(&s.rw)
			node.pending_val = val
			node.pending_gen = built_gen
			node.pending_status = status
			node.job_state = .Finished
			sync.atomic_add_explicit(&s.pending_publish, 1, .Relaxed)
			sync.atomic_add_explicit(&s.cv, 1, .Release)
			sync.rw_mutex_unlock(&s.rw)
			sync.futex_broadcast(&s.cv)
		},
	}
	n.job_state = .Running
	s.in_flight += 1
}

@(private = "file")
find_finished_node :: proc(c: ^Cache($K, $V), s: ^Cache_Stripe(K, V)) -> ^Cache_Node(K, V) {
	for slot_idx in s.slot_first ..< s.slot_end {
		for n := c.slots[slot_idx].head; n != nil; n = n.link {
			if n.job_state == .Finished do return n
		}
	}
	return nil
}

@(private = "file")
wait_stripe_locked :: proc(s: ^Cache_Stripe($K, $V)) {
	seq := sync.atomic_load_explicit(&s.cv, .Acquire)
	sync.rw_mutex_unlock(&s.rw)
	sync.futex_wait(&s.cv, u32(seq))
	sync.rw_mutex_lock(&s.rw)
}

// Completes a finished job under s.rw write lock, publishing or discarding its
// result outside the lock and re-acquiring s.rw before returning.
@(private = "file")
finish_job_locked :: proc(c: ^Cache($K, $V), s: ^Cache_Stripe(K, V), n: ^Cache_Node(K, V), cur_tick: u64, discard := false) {
	assert(n.job_state == .Finished)
	n.job_state = .Publishing
	sync.atomic_sub_explicit(&s.pending_publish, 1, .Relaxed)
	res_val, res_status, res_gen := n.pending_val, n.pending_status, n.pending_gen
	n.pending_val = {}
	sync.rw_mutex_unlock(&s.rw)

	// Join so `n.job` reaches .Done before the node can be reused or freed.
	join(&n.job)
	if res_status == .Ok {
		if discard {
			if c.cfg.destroy != nil do c.cfg.destroy(c.cfg.ctx, res_val)
		} else if c.cfg.publish != nil {
			c.cfg.publish(c.cfg.ctx, &res_val)
		}
	}

	sync.rw_mutex_lock(&s.rw)
	old_val: V
	had_old := false
	if !discard && res_status != .Cancelled {
		if res_status == .Ok {
			assert(sync.atomic_load_explicit(&n.access.refcount, .Acquire) == 0, "replacing a cached value while an access scope holds it")
			old_val, had_old = n.val, n.has_val
			n.val = res_val
			n.has_val = true
			n.failed = false
		} else {
			n.failed = true
		}
		n.has_completed = true
		n.completed_gen = res_gen
		sync.atomic_store_explicit(&n.access.last_time_ns, i64(time.tick_since(c.epoch)), .Relaxed)
		sync.atomic_store_explicit(&n.access.last_tick, cur_tick, .Relaxed)
	}

	n.job_state = .Idle
	s.in_flight -= 1
	sync.atomic_add_explicit(&s.cv, 1, .Release)
	sync.rw_mutex_unlock(&s.rw)
	sync.futex_broadcast(&s.cv)

	if had_old && c.cfg.destroy != nil do c.cfg.destroy(c.cfg.ctx, old_val)
	sync.rw_mutex_lock(&s.rw)
}

// Initializes `c` over `pool`. `c` must remain at its address until
// cache_destroy returns. Call after pool_init and destroy before pool_destroy.
cache_init :: proc(c: ^Cache($K, $V), pool: ^Pool, cfg: Cache_Config(K, V), allocator := context.allocator) {
	assert(c != nil && pool != nil && cfg.make != nil)
	stripe_count := cache_stripe_count()
	slot_count, slot_shift := 1, u64(0)
	for min_slots := max(DEFAULT_CACHE_SLOTS, stripe_count); slot_count < min_slots; {
		slot_count <<= 1
		slot_shift += 1
	}

	c^ = {
		pool        = pool,
		cfg         = cfg,
		slots       = make([]List(Cache_Node(K, V)), slot_count, allocator),
		slot_mask   = u64(slot_count - 1),
		slot_shift  = slot_shift,
		stripes     = make([]Cache_Stripe(K, V), stripe_count, allocator),
		tick        = 1,
		epoch       = time.tick_now(),
		evict_ns    = resolve_evict_ns(cfg.evict_after, i64(DEFAULT_EVICT_AFTER)),
		evict_ticks = cfg.evict_ticks > 0 ? cfg.evict_ticks : DEFAULT_EVICT_TICKS,
		allocator   = allocator,
	}

	n_stripes := u64(stripe_count)
	for &s, i in c.stripes {
		s.slot_first = int((u64(i) * u64(slot_count) + n_stripes - 1) / n_stripes)
		s.slot_end = int((u64(i + 1) * u64(slot_count) + n_stripes - 1) / n_stripes)
		s.arena = stripe_arena_init()
	}
}

// Stops and drains all in-flight jobs, destroys every live or unpublished
// value through Cache_Config.destroy, frees every stripe's arena, and zeros `c`.
cache_destroy :: proc(c: ^Cache($K, $V)) {
	if c.slots == nil && c.stripes == nil {
		c^ = {}
		return
	}

	for &s in c.stripes {
		sync.rw_mutex_lock(&s.rw)
		if s.in_flight > 0 {
			for slot_idx in s.slot_first ..< s.slot_end {
				for n := c.slots[slot_idx].head; n != nil; n = n.link {
					if n.job_state != .Idle do sync.atomic_store_explicit(&n.stop, true, .Release)
				}
			}
		}
		sync.rw_mutex_unlock(&s.rw)
	}

	for &s in c.stripes {
		sync.rw_mutex_lock(&s.rw)
		for s.in_flight > 0 {
			if n := find_finished_node(c, &s); n != nil do finish_job_locked(c, &s, n, 0, discard = true)
			else do wait_stripe_locked(&s)
		}
		sync.rw_mutex_unlock(&s.rw)

		for slot_idx in s.slot_first ..< s.slot_end {
			for n := c.slots[slot_idx].head; n != nil; n = n.link {
				assert(sync.atomic_load_explicit(&n.access.refcount, .Acquire) == 0, "cache_destroy while an access scope holds a value")
				if n.has_val && c.cfg.destroy != nil {
					c.cfg.destroy(c.cfg.ctx, n.val)
					n.has_val = false
				}
			}
		}
		virtual.arena_destroy(&s.arena)
	}

	delete(c.slots, c.allocator)
	delete(c.stripes, c.allocator)
	c^ = {}
}

// Looks up `(key, gen)` and returns its current value (or the previous value
// marked .Stale or .Failed) without blocking. Requests at most one background
// build per key when stale or missing. Pins returned values in `access`.
cache_get :: proc(c: ^Cache($K, $V), access: ^Access, key: K, gen: u64, priority := Priority.High, evict_after: time.Duration = 0) -> (val: V, state: Cache_State) {
	slot_idx, stripe_idx := slot_and_stripe(c, key)
	s, slot := &c.stripes[stripe_idx], &c.slots[slot_idx]
	cur_tick := sync.atomic_load_explicit(&c.tick, .Relaxed)
	want_evict := resolve_evict_ns(evict_after, c.evict_ns)

	sync.rw_mutex_shared_lock(&s.rw)
	if n := find_node(slot, key); n != nil {
		touch_access(c.epoch, &n.access, cur_tick)
		if sync.atomic_load_explicit(&n.evict_ns, .Relaxed) != want_evict {
			sync.atomic_store_explicit(&n.evict_ns, want_evict, .Relaxed)
		}
		if n.has_completed && n.completed_gen == gen {
			v := take_val(access, n)
			state = .Failed if n.failed else .Ready
			sync.rw_mutex_shared_unlock(&s.rw)
			return v, state
		}
		if n.job_state != .Idle {
			v := take_val(access, n)
			state = .Stale if n.has_val else .Pending
			sync.rw_mutex_shared_unlock(&s.rw)
			return v, state
		}
	}
	sync.rw_mutex_shared_unlock(&s.rw)

	sync.rw_mutex_lock(&s.rw)
	n := find_or_create_node(c, slot, s, key, cur_tick, want_evict)
	if n.has_completed && n.completed_gen == gen {
		v := take_val(access, n)
		state = .Failed if n.failed else .Ready
		sync.rw_mutex_unlock(&s.rw)
		return v, state
	}

	spawn_job := n.job_state == .Idle
	if spawn_job do start_node_job(c, s, n, gen)
	val = take_val(access, n)
	state = .Stale if n.has_val else .Pending
	sync.rw_mutex_unlock(&s.rw)

	// Spawn outside s.rw so a zero-thread pool never deadlocks when the job locks s.rw.
	if spawn_job do spawn(c.pool, &n.job, priority)
	return
}

// Touches `key` to keep an existing entry alive and returns its last built
// value without spawning work or changing generations.
cache_peek :: proc(c: ^Cache($K, $V), access: ^Access, key: K) -> (val: V, ok: bool) {
	slot_idx, stripe_idx := slot_and_stripe(c, key)
	s := &c.stripes[stripe_idx]
	cur_tick := sync.atomic_load_explicit(&c.tick, .Relaxed)

	sync.rw_mutex_shared_lock(&s.rw)
	defer sync.rw_mutex_shared_unlock(&s.rw)
	n := find_node(&c.slots[slot_idx], key)
	if n == nil do return {}, false
	touch_access(c.epoch, &n.access, cur_tick)
	if !n.has_val do return {}, false
	pin_access(access, &n.access)
	return n.val, true
}

// Blocks on the stripe's futex until `(key, gen)` completes and is published,
// submitting work as needed. Returns `(_, true)` on .Ok or `({}, false)` on
// .Failed; never returns an older generation's value. When `make` is called for
// a wait, it must build the gen it was asked for; if it reports another,
// `cache_wait` asks again.
cache_wait :: proc(c: ^Cache($K, $V), access: ^Access, key: K, gen: u64, priority := Priority.High) -> (val: V, ok: bool) {
	slot_idx, stripe_idx := slot_and_stripe(c, key)
	s, slot := &c.stripes[stripe_idx], &c.slots[slot_idx]
	cur_tick := sync.atomic_load_explicit(&c.tick, .Relaxed)

	sync.rw_mutex_shared_lock(&s.rw)
	if n := find_node(slot, key); n != nil {
		touch_access(c.epoch, &n.access, cur_tick)
		if n.job_state == .Idle && n.has_completed && n.completed_gen == gen {
			if n.failed {
				sync.rw_mutex_shared_unlock(&s.rw)
				return {}, false
			}
			pin_access(access, &n.access)
			v := n.val
			sync.rw_mutex_shared_unlock(&s.rw)
			return v, true
		}
	}
	sync.rw_mutex_shared_unlock(&s.rw)

	sync.rw_mutex_lock(&s.rw)
	defer sync.rw_mutex_unlock(&s.rw)
	n := find_or_create_node(c, slot, s, key, cur_tick, c.evict_ns, update_evict = false)

	for {
		cur_tick = sync.atomic_load_explicit(&c.tick, .Relaxed)
		touch_access(c.epoch, &n.access, cur_tick)

		switch n.job_state {
		case .Finished:
			finish_job_locked(c, s, n, cur_tick)
		case .Running, .Publishing:
			wait_stripe_locked(s)
		case .Idle:
			if n.has_completed && n.completed_gen == gen {
				if n.failed do return {}, false
				pin_access(access, &n.access)
				return n.val, true
			}
			start_node_job(c, s, n, gen)
			sync.rw_mutex_unlock(&s.rw)
			spawn(c.pool, &n.job, priority)
			sync.rw_mutex_lock(&s.rw)
		}
	}
}

// Advances the frame tick, publishes finished jobs, stops expired in-flight
// jobs, and evicts unpinned expired entries. Call once per frame on the main
// loop before recording frame work.
cache_tick :: proc(c: ^Cache($K, $V)) {
	cur_tick := sync.atomic_add_explicit(&c.tick, 1, .Acq_Rel) + 1
	now := i64(time.tick_since(c.epoch))

	for &s in c.stripes {
		if sync.atomic_load_explicit(&s.node_count, .Relaxed) == 0 do continue

		doomed: [32]V
		for {
			doomed_n := 0
			more := false
			sync.rw_mutex_lock(&s.rw)
			for sync.atomic_load_explicit(&s.pending_publish, .Relaxed) > 0 {
				n := find_finished_node(c, &s)
				if n == nil do break
				finish_job_locked(c, &s, n, cur_tick)
			}
			for slot_idx in s.slot_first ..< s.slot_end {
				slot := &c.slots[slot_idx]
				for n := slot.head; n != nil; {
					next := n.link
					if is_expired(&n.access, sync.atomic_load_explicit(&n.evict_ns, .Relaxed), now, cur_tick, c.evict_ticks) {
						if n.job_state == .Running {
							sync.atomic_store_explicit(&n.stop, true, .Release)
						} else if n.job_state == .Idle {
							if n.has_val && c.cfg.destroy != nil {
								if doomed_n == len(doomed) {
									more = true
									break
								}
								doomed[doomed_n] = n.val
								doomed_n += 1
							}
							unlink(slot, n)
							n^ = {link = s.free_nodes}
							s.free_nodes = n
							sync.atomic_sub_explicit(&s.node_count, 1, .Relaxed)
						}
					}
					n = next
				}
				if more do break
			}
			sync.rw_mutex_unlock(&s.rw)

			for v in doomed[:doomed_n] do c.cfg.destroy(c.cfg.ctx, v)
			if !more do break
		}
	}
}
