// Generation-checked, stripe-sharded artifact cache on a Pool.
//
// Callers look up plain value keys inside an Access scope. Hits take a shared
// read lock and check equality against the last completed generation; misses or
// stale entries return the previous value (Stale) or zero (Pending) and enqueue
// at most one Job per key on the Pool. The job publishes its value itself, on
// its pool thread, as soon as it is built: `make` and `destroy` run on pool
// threads, so what they touch is safe to use from any thread, or is finished
// later by the thread that draws with it. The app counts its frames with
// pool_tick, once for every cache on the pool; an entry unused for
// evict_after and evict_ticks frames expires, and the pool evicts it on a
// pool thread and stops its build if one is running.
//
// A value an Access scope holds is never destroyed: a job with a newer value
// waits for the scopes holding the old one to close before it replaces it, so
// keep a scope around the reads of cached values, not around long work.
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
	// Optional destructor for replaced, evicted, or destroyed .Ok values. A
	// replaced value is destroyed on the pool thread that built its successor,
	// an evicted one on the pool thread that sweeps, the rest by
	// cache_destroy's caller.
	destroy:     proc(ctx: rawptr, val: V),
	ctx:         rawptr,
	// An entry expires once it has gone unused for this long and for this
	// many of the pool's ticks. nil is the default (DEFAULT_EVICT_AFTER,
	// DEFAULT_EVICT_TICKS); 0 doesn't wait, so with both 0 an unused entry
	// goes at the next sweep, ticks or none.
	evict_after: Maybe(time.Duration),
	evict_ticks: Maybe(u64),
}

// Scoped borrow guard tracking cached values handed out on the current thread
// so eviction and replacement cannot destroy a value while in use: eviction
// skips a held value, and a replacement waits for the scope to close.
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
	for pt in a.inline_pts[:a.inline_n] do unpin_access(pt)
	for pt in a.extra do unpin_access(pt)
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
	// Two counts in one word, so a scope lets go and learns of a waiter in
	// one atomic step and touches the node no more. Low half: access scopes
	// holding the value. High half: threads blocked on the node, which are
	// cache_wait callers and a job waiting for the scopes to let go. While
	// either is non-zero the node neither expires nor is evicted.
	state:        u64,
	// The node's stripe's futex, which the last scope to close wakes.
	cv:           ^sync.Futex,
	last_time_ns: i64,
	last_tick:    u64,
}

@(private = "file")
ACCESS_WAITER :: u64(1) << 32
@(private = "file")
ACCESS_PINS :: ACCESS_WAITER - 1

// The last scope to let go of a value wakes the job waiting to replace it.
// Once the count drops the node may be evicted, so `cv` is read first and
// the waiters come from the same step that drops it.
@(private = "file")
unpin_access :: proc(pt: ^Access_Point) {
	cv := pt.cv
	old := sync.atomic_sub(&pt.state, 1)
	assert(old & ACCESS_PINS > 0, "access_close on unpinned access point")
	if old & ACCESS_PINS == 1 && old >= ACCESS_WAITER {
		sync.atomic_add(cv, 1)
		sync.futex_broadcast(cv)
	}
}

@(private = "file")
access_holds :: proc(a: ^Access, pt: ^Access_Point) -> bool {
	if a == nil do return false
	for p in a.inline_pts[:a.inline_n] do if p == pt do return true
	for p in a.extra do if p == pt do return true
	return false
}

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
	// A build is reserved, queued or running, until it has published and
	// destroyed the value it replaced.
	running:        bool,
	stop:           bool,
	request_gen:    u64,
	job:            Job,
	cache:          ^Cache_Table(K, V),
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
	in_flight:       int,
}

// A generation-checked artifact cache on a pool: a handle, free to copy and
// store, from cache_create until cache_destroy or the pool's own destroy.
// The zero handle names no cache.
Cache :: struct($K, $V: typeid) where intrinsics.type_is_valid_map_key(K) {
	handle: u32, // the low 16 bits are the pool's row, the high 16 its generation
}

// What the handle names: the cache itself, sharded across one stripe per
// physical core. It sits with its slots and stripes in one arena of its own,
// sized at create and released whole; nodes come from each stripe's arena.
@(private)
Cache_Table :: struct($K, $V: typeid) {
	arena:       virtual.Arena,
	pool:        ^Pool,
	cfg:         Cache_Config(K, V),
	slots:       []List(Cache_Node(K, V)),
	slot_mask:   u64,
	slot_shift:  u64,
	stripes:     []Cache_Stripe(K, V),
	epoch:       time.Tick,
	evict_ns:    i64,
	evict_ticks: u64,
}

@(private)
cache_table :: #force_inline proc(p: ^Pool, cache: Cache($K, $V)) -> ^Cache_Table(K, V) {
	return (^Cache_Table(K, V))(pool_cache_table(p, cache.handle))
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
	sync.atomic_add(&pt.state, 1)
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
	if sync.atomic_load(&pt.state) != 0 do return false
	return sync.atomic_load_explicit(&pt.last_time_ns, .Relaxed) + evict_ns <= now &&
		sync.atomic_load_explicit(&pt.last_tick, .Relaxed) + evict_ticks <= tick
}

@(private = "file")
resolve_evict_ns :: #force_inline proc(d: Maybe(time.Duration), fallback: i64) -> i64 {
	after, set := d.?
	assert(after >= 0, "an eviction delay is nil for the default, or not negative")
	return i64(after) if set else fallback
}

@(private)
slot_and_stripe :: #force_inline proc(c: ^Cache_Table($K, $V), key: K) -> (slot_idx, stripe_idx: int) {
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

// What a lookup returns for the node, under the stripe's lock.
@(private = "file")
node_result :: #force_inline proc(access: ^Access, n: ^Cache_Node($K, $V), gen: u64) -> (val: V, state: Cache_State) {
	val = take_val(access, n)
	if n.has_completed && n.completed_gen == gen {
		state = .Failed if n.failed else .Ready
	} else {
		state = .Stale if n.has_val else .Pending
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
find_or_create_node :: proc(c: ^Cache_Table($K, $V), slot: ^List(Cache_Node(K, V)), s: ^Cache_Stripe(K, V), key: K, cur_tick: u64, want_evict: i64, update_evict := true) -> ^Cache_Node(K, V) {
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
	n.access.cv = &s.cv
	sync.atomic_store_explicit(&n.access.last_time_ns, i64(time.tick_since(c.epoch)), .Relaxed)
	sync.atomic_store_explicit(&n.access.last_tick, cur_tick, .Relaxed)
	sync.atomic_store_explicit(&n.evict_ns, want_evict, .Relaxed)
	push(slot, n)
	sync.atomic_add_explicit(&s.node_count, 1, .Relaxed)
	return n
}

// Reserves the node's one build, under the stripe's write lock. The caller
// then unlocks and calls spawn_build.
@(private = "file")
reserve_build :: proc(c: ^Cache_Table($K, $V), s: ^Cache_Stripe(K, V), n: ^Cache_Node(K, V), gen: u64) {
	assert(!n.running)
	n.running = true
	n.request_gen = gen
	sync.atomic_store_explicit(&n.stop, false, .Relaxed)
	n.cache, n.stripe = c, s
	sync.atomic_add(&s.in_flight, 1)
	pool_build_began(c.pool)
}

// Spawns the build reserve_build reserved, outside the stripe's lock, so a
// pool with no threads runs it here without deadlocking on that lock.
@(private = "file")
spawn_build :: proc(c: ^Cache_Table($K, $V), n: ^Cache_Node(K, V), priority: Priority) {
	// A request is also what sets the pool sweeping, once per tick.
	sweep_request(c.pool)
	// Only cache_wait gets here with the last job unsettled; cache_get
	// leaves the build to its next call instead of waiting.
	if !job_settled(&n.job) do join(&n.job)
	n.job = {
		data = n,
		stop = &n.stop,
		procedure = proc(data: rawptr) {
			node := (^Cache_Node(K, V))(data)
			c, s := node.cache, node.stripe
			gen := node.request_gen
			val, status := c.cfg.make(c.cfg.ctx, node.key, &gen, &node.stop)

			old: V
			had_old := false
			sync.rw_mutex_lock(&s.rw)
			if status == .Ok {
				if node.has_val {
					// Scopes pin under the stripe's lock, so once none holds
					// the old value here, none can before the swap below.
					sync.atomic_add(&node.access.state, ACCESS_WAITER)
					for {
						seq := sync.atomic_load(&s.cv)
						if sync.atomic_load(&node.access.state) & ACCESS_PINS == 0 do break
						sync.rw_mutex_unlock(&s.rw)
						sync.futex_wait(&s.cv, u32(seq))
						sync.rw_mutex_lock(&s.rw)
					}
					sync.atomic_sub(&node.access.state, ACCESS_WAITER)
					old, had_old = node.val, true
				}
				node.val, node.has_val, node.failed = val, true, false
			} else if status == .Failed {
				node.failed = true
			}
			if status != .Cancelled {
				node.has_completed, node.completed_gen = true, gen
				sync.atomic_store_explicit(&node.access.last_time_ns, i64(time.tick_since(c.epoch)), .Relaxed)
				sync.atomic_store_explicit(&node.access.last_tick, sync.atomic_load_explicit(&c.pool.tick, .Relaxed), .Relaxed)
			}
			if had_old && c.cfg.destroy != nil {
				// The new value is visible from here. The old one is destroyed
				// before the node can build again, so the next build's
				// spawner never waits on this destroy.
				sync.atomic_add(&s.cv, 1)
				sync.rw_mutex_unlock(&s.rw)
				sync.futex_broadcast(&s.cv)
				c.cfg.destroy(c.cfg.ctx, old)
				sync.rw_mutex_lock(&s.rw)
			}
			node.running = false
			sync.atomic_sub(&s.in_flight, 1)
			sync.atomic_add(&s.cv, 1)
			sync.rw_mutex_unlock(&s.rw)
			sync.futex_broadcast(&s.cv)
			pool_build_ended(c.pool)
		},
	}
	spawn(c.pool, &n.job, priority)
}

@(private = "file")
wait_stripe_locked :: proc(s: ^Cache_Stripe($K, $V)) {
	seq := sync.atomic_load(&s.cv)
	sync.rw_mutex_unlock(&s.rw)
	sync.futex_wait(&s.cv, u32(seq))
	sync.rw_mutex_lock(&s.rw)
}

// Makes a cache on `pool`. False, with the zero handle, if the pool already
// holds MAX_CACHES, or the OS gave no memory or no thread for the pool's
// first cache.
cache_create :: proc(pool: ^Pool, cfg: Cache_Config($K, $V)) -> (cache: Cache(K, V), ok: bool) {
	assert(pool != nil && cfg.make != nil)
	stripe_count := cache_stripe_count()
	slot_count, slot_shift := 1, u64(0)
	for min_slots := max(DEFAULT_CACHE_SLOTS, stripe_count); slot_count < min_slots; {
		slot_count <<= 1
		slot_shift += 1
	}

	// Everything of the cache's that is sized here, with room for the
	// arena's own header and the stripes' alignment.
	Table :: Cache_Table(K, V)
	size := uint(size_of(Table) + slot_count * size_of(List(Cache_Node(K, V))) + (stripe_count + 1) * size_of(Cache_Stripe(K, V)) + mem.PAGE_SIZE)
	arena: virtual.Arena
	if virtual.arena_init_static(&arena, size, size) != nil do return {}, false
	allocator := virtual.arena_allocator(&arena)
	c, c_err := new(Table, allocator)
	slots, slots_err := make([]List(Cache_Node(K, V)), slot_count, allocator)
	stripes, stripes_err := make([]Cache_Stripe(K, V), stripe_count, allocator)
	if c_err != nil || slots_err != nil || stripes_err != nil {
		virtual.arena_destroy(&arena)
		return {}, false
	}

	c^ = {
		arena       = arena,
		pool        = pool,
		cfg         = cfg,
		slots       = slots,
		slot_mask   = u64(slot_count - 1),
		slot_shift  = slot_shift,
		stripes     = stripes,
		epoch       = time.tick_now(),
		evict_ns    = resolve_evict_ns(cfg.evict_after, i64(DEFAULT_EVICT_AFTER)),
		evict_ticks = cfg.evict_ticks.? or_else DEFAULT_EVICT_TICKS,
	}
	n_stripes := u64(stripe_count)
	for &s, i in c.stripes {
		s.slot_first = int((u64(i) * u64(slot_count) + n_stripes - 1) / n_stripes)
		s.slot_end = int((u64(i + 1) * u64(slot_count) + n_stripes - 1) / n_stripes)
		s.arena = stripe_arena_init()
	}

	cache.handle, ok = pool_cache_add(
		pool,
		c,
		evict = proc(table: rawptr) {cache_evict((^Cache_Table(K, V))(table))},
		cancel = proc(table: rawptr) {cache_cancel((^Cache_Table(K, V))(table))},
		destroy = proc(table: rawptr) {table_destroy((^Cache_Table(K, V))(table))},
	)
	if !ok do virtual.arena_destroy(&arena)
	return
}

// Stops and drains all in-flight jobs, destroys every live value through
// Cache_Config.destroy, and releases the cache's memory; its handles name
// nothing from here on. The zero handle is left alone. No access scope may
// hold a value, no cache_wait may be blocked, and no other call on the cache
// may be running.
cache_destroy :: proc(p: ^Pool, cache: Cache($K, $V)) {
	if cache.handle == 0 do return
	// Off the pool's table first, so neither the sweep nor the cancel thread
	// is in or enters the cache from here on.
	table_destroy((^Cache_Table(K, V))(pool_cache_remove(p, cache.handle)))
}

@(private = "file")
table_destroy :: proc(c: ^Cache_Table($K, $V)) {
	for &s in c.stripes {
		sync.rw_mutex_lock(&s.rw)
		if sync.atomic_load(&s.in_flight) > 0 {
			for slot_idx in s.slot_first ..< s.slot_end {
				for n := c.slots[slot_idx].head; n != nil; n = n.link {
					if n.running do sync.atomic_store_explicit(&n.stop, true, .Release)
				}
			}
		}
		sync.rw_mutex_unlock(&s.rw)
	}

	for &s in c.stripes {
		sync.rw_mutex_lock(&s.rw)
		for sync.atomic_load(&s.in_flight) > 0 do wait_stripe_locked(&s)
		sync.rw_mutex_unlock(&s.rw)

		for slot_idx in s.slot_first ..< s.slot_end {
			for n := c.slots[slot_idx].head; n != nil; n = n.link {
				assert(sync.atomic_load(&n.access.state) == 0, "cache_destroy while an access scope holds a value or a cache_wait is blocked")
				// Its job's memory goes with the arena below.
				if !job_settled(&n.job) do join(&n.job)
				if n.has_val && c.cfg.destroy != nil {
					c.cfg.destroy(c.cfg.ctx, n.val)
					n.has_val = false
				}
			}
		}
		virtual.arena_destroy(&s.arena)
	}

	arena := c.arena
	virtual.arena_destroy(&arena)
}

// Looks up `(key, gen)` and returns its current value (or the previous value
// marked .Stale or .Failed) without blocking. Requests at most one background
// build per key when stale or missing. Pins returned values in `access`.
// On a pool with no threads at `priority` the build runs inside this call,
// which then returns what it built; a key some scope still holds keeps its
// old value until a call finds it let go.
cache_get :: proc(p: ^Pool, cache: Cache($K, $V), access: ^Access, key: K, gen: u64, priority := Priority.High, evict_after: Maybe(time.Duration) = nil) -> (val: V, state: Cache_State) {
	c := cache_table(p, cache)
	slot_idx, stripe_idx := slot_and_stripe(c, key)
	s, slot := &c.stripes[stripe_idx], &c.slots[slot_idx]
	cur_tick := sync.atomic_load_explicit(&c.pool.tick, .Relaxed)
	want_evict := resolve_evict_ns(evict_after, c.evict_ns)

	sync.rw_mutex_shared_lock(&s.rw)
	if n := find_node(slot, key); n != nil {
		touch_access(c.epoch, &n.access, cur_tick)
		if sync.atomic_load_explicit(&n.evict_ns, .Relaxed) != want_evict {
			sync.atomic_store_explicit(&n.evict_ns, want_evict, .Relaxed)
		}
		if n.running || (n.has_completed && n.completed_gen == gen) {
			val, state = node_result(access, n, gen)
			sync.rw_mutex_shared_unlock(&s.rw)
			return
		}
	}
	sync.rw_mutex_shared_unlock(&s.rw)

	sync.rw_mutex_lock(&s.rw)
	n := find_or_create_node(c, slot, s, key, cur_tick, want_evict)
	// A lookup never waits, so with the last job a moment short of settled
	// the build is left to the next call.
	build := !n.running && !(n.has_completed && n.completed_gen == gen) && job_settled(&n.job)
	// A pool with no threads at this priority builds here, inside spawn. That
	// build would wait on any scope holding the old value, this caller's
	// among them, so it is left until none does, and the old value isn't
	// handed out before it: the result is read once it is built.
	here := len(c.pool.sets[priority].threads) == 0
	if here && sync.atomic_load(&n.access.state) & ACCESS_PINS != 0 do build = false
	if build do reserve_build(c, s, n, gen)
	if !(build && here) do val, state = node_result(access, n, gen)
	sync.rw_mutex_unlock(&s.rw)

	if build {
		spawn_build(c, n, priority)
		if here {
			sync.rw_mutex_shared_lock(&s.rw)
			if built := find_node(slot, key); built != nil do val, state = node_result(access, built, gen)
			sync.rw_mutex_shared_unlock(&s.rw)
		}
	}
	return
}

// Touches `key` to keep an existing entry alive and returns its last built
// value without spawning work or changing generations.
cache_peek :: proc(p: ^Pool, cache: Cache($K, $V), access: ^Access, key: K) -> (val: V, ok: bool) {
	c := cache_table(p, cache)
	slot_idx, stripe_idx := slot_and_stripe(c, key)
	s := &c.stripes[stripe_idx]
	cur_tick := sync.atomic_load_explicit(&c.pool.tick, .Relaxed)

	sync.rw_mutex_shared_lock(&s.rw)
	defer sync.rw_mutex_shared_unlock(&s.rw)
	n := find_node(&c.slots[slot_idx], key)
	if n == nil do return {}, false
	touch_access(c.epoch, &n.access, cur_tick)
	if !n.has_val do return {}, false
	pin_access(access, &n.access)
	return n.val, true
}

// Blocks on the stripe's futex until `(key, gen)` completes, submitting work
// as needed. Returns `(_, true)` on .Ok or `({}, false)` on .Failed; never
// returns an older generation's value. When `make` is called for a wait, it
// must build the gen it was asked for; if it reports another, `cache_wait`
// asks again. While it waits the build isn't stopped for expiring.
//
// Not from a pool thread (a job, `make`, or a lane a pool thread runs): the
// build it waits for may be queued behind the very threads that wait. And not
// for a key `access` already holds, whose replacement waits for that scope to
// close: close it first.
cache_wait :: proc(p: ^Pool, cache: Cache($K, $V), access: ^Access, key: K, gen: u64, priority := Priority.High) -> (val: V, ok: bool) {
	c := cache_table(p, cache)
	slot_idx, stripe_idx := slot_and_stripe(c, key)
	s, slot := &c.stripes[stripe_idx], &c.slots[slot_idx]
	cur_tick := sync.atomic_load_explicit(&c.pool.tick, .Relaxed)

	sync.rw_mutex_shared_lock(&s.rw)
	if n := find_node(slot, key); n != nil {
		touch_access(c.epoch, &n.access, cur_tick)
		if n.has_completed && n.completed_gen == gen {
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
	// Counted from here to the return, the node stays in place and its build
	// isn't stopped while the lock is let go below.
	sync.atomic_add(&n.access.state, ACCESS_WAITER)
	defer sync.atomic_sub(&n.access.state, ACCESS_WAITER)

	for {
		touch_access(c.epoch, &n.access, sync.atomic_load_explicit(&c.pool.tick, .Relaxed))
		if n.has_completed && n.completed_gen == gen {
			if n.failed do return {}, false
			pin_access(access, &n.access)
			return n.val, true
		}
		assert(!in_worker, "cache_wait would block a pool thread on a build queued behind it")
		assert(!access_holds(access, &n.access), "cache_wait for a key its own access scope holds; close the scope first")
		if n.running {
			wait_stripe_locked(s)
		} else {
			reserve_build(c, s, n, gen)
			sync.rw_mutex_unlock(&s.rw)
			spawn_build(c, n, priority)
			sync.rw_mutex_lock(&s.rw)
		}
	}
}

// Whether the node can go: expired, with no build and the pool through with
// its job. Under the stripe's lock, shared or not.
@(private = "file")
evictable :: #force_inline proc(c: ^Cache_Table($K, $V), n: ^Cache_Node(K, V), now: i64, tick: u64) -> bool {
	return !n.running && is_expired(&n.access, sync.atomic_load_explicit(&n.evict_ns, .Relaxed), now, tick, c.evict_ticks) && job_settled(&n.job)
}

// Evicts unpinned expired entries, for the pool's sweep job. A stripe is
// looked over under its shared lock, which lookups share, and locked for
// writing only once it holds something to evict.
@(private = "file")
cache_evict :: proc(c: ^Cache_Table($K, $V)) {
	tick := sync.atomic_load_explicit(&c.pool.tick, .Relaxed)
	now := i64(time.tick_since(c.epoch))

	for &s in c.stripes {
		if sync.atomic_load_explicit(&s.node_count, .Relaxed) == 0 do continue

		found := false
		sync.rw_mutex_shared_lock(&s.rw)
		look: for slot_idx in s.slot_first ..< s.slot_end {
			for n := c.slots[slot_idx].head; n != nil; n = n.link {
				if evictable(c, n, now, tick) {
					found = true
					break look
				}
			}
		}
		sync.rw_mutex_shared_unlock(&s.rw)
		if !found do continue

		doomed: [32]V
		for {
			doomed_n := 0
			more := false
			sync.rw_mutex_lock(&s.rw)
			for slot_idx in s.slot_first ..< s.slot_end {
				slot := &c.slots[slot_idx]
				for n := slot.head; n != nil; {
					next := n.link
					if evictable(c, n, now, tick) {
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

// Stops the builds of expired entries, for the pool's cancel thread: shared
// locks only, on the stripes with a build in flight, and no callback.
@(private = "file")
cache_cancel :: proc(c: ^Cache_Table($K, $V)) {
	tick := sync.atomic_load_explicit(&c.pool.tick, .Relaxed)
	now := i64(time.tick_since(c.epoch))
	for &s in c.stripes {
		if sync.atomic_load_explicit(&s.in_flight, .Relaxed) == 0 do continue
		sync.rw_mutex_shared_lock(&s.rw)
		for slot_idx in s.slot_first ..< s.slot_end {
			for n := c.slots[slot_idx].head; n != nil; n = n.link {
				if n.running && is_expired(&n.access, sync.atomic_load_explicit(&n.evict_ns, .Relaxed), now, tick, c.evict_ticks) {
					sync.atomic_store_explicit(&n.stop, true, .Release)
				}
			}
		}
		sync.rw_mutex_shared_unlock(&s.rw)
	}
}
