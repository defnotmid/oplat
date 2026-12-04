// Generation-checked, stripe-sharded artifact cache on an Async.
//
// Callers look up plain value keys inside an Access scope. Hits take a shared
// read lock and check equality against the last completed generation; misses or
// stale entries return the previous value (Stale) or zero (Pending) and ask
// for at most one build per key. The Async's lanes run the builds in their
// next tick, and each stores its value as soon as it is built: `make` and
// `destroy` run on those threads, so what they touch is safe to use from any
// thread, or is finished later by the thread that draws with it. The app
// counts its frames with async_tick, once for every cache; an entry unused
// for evict_after and evict_ticks frames expires, and the lanes evict it at
// the start of a tick, or its build is stopped if one is running.
//
// A value an Access scope holds is never destroyed: a build with a newer
// value waits for the scopes holding the old one to close before it replaces
// it, so keep a scope around the reads of cached values, not around long
// work.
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
	// The build stopped because `stop^` was set: nothing is stored, and the
	// next lookup asks again.
	Cancelled,
	// The build needs an entry that isn't made yet (its cache_get came back
	// Pending or Stale). It runs again next tick, after the one it needs.
	Retry,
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
	// Builds a value, on an Async thread. It polls stop^, which stopped()
	// reads too. `gen^` holds the requested gen on entry and may be updated
	// with what was built.
	make:        proc(ctx: rawptr, key: K, gen: ^u64, stop: ^bool) -> (val: V, status: Cache_Status),
	// Optional destructor for replaced, evicted, or destroyed .Ok values. A
	// replaced value is destroyed on the thread that built its successor, an
	// evicted one on the lane that evicts it, the rest by cache_destroy's
	// caller.
	destroy:     proc(ctx: rawptr, val: V),
	ctx:         rawptr,
	// Every lane runs `make` at once, one build at a time, instead of one
	// lane: for builds written for lanes (lane_here, lane_sync,
	// lane_broadcast). What lane 0 returns is the build's result; the other
	// lanes return nothing that needs destroying.
	wide:        bool,
	// An entry expires once it has gone unused for this long and for this
	// many of the app's frames (async_tick). nil is the default
	// (DEFAULT_EVICT_AFTER, DEFAULT_EVICT_TICKS); 0 doesn't wait, so with
	// both 0 an unused entry goes at the next tick of the lanes.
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
	// cache_wait callers and a build waiting for the scopes to let go. While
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

// The last scope to let go of a value wakes the build waiting to replace it.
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
	// A build is asked for or running, until it has published and destroyed
	// the value it replaced (atomic: 0 or 1).
	working:        u32,
	stop:           bool,
	// A build read this entry (atomic), and the Async's request_gen when it
	// was last read: it stays until that has gone up.
	depended:       bool,
	touched_gen:    u64,
	stripe:         ^Cache_Stripe(K, V),
}

@(private)
List :: struct($T: typeid) {
	head, tail: ^T,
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

// A generation-checked artifact cache on an Async: a handle, free to copy and
// store, from cache_create until cache_destroy or the Async's own destroy.
// The zero handle names no cache.
Cache :: struct($K, $V: typeid) where intrinsics.type_is_valid_map_key(K) {
	handle: u32, // the low 16 bits are the Async's row, the high 16 its generation
}

// What the handle names: the cache itself, sharded across one stripe per
// logical core. It sits with its slots and stripes in one arena of its own,
// sized at create and released whole; nodes come from each stripe's arena.
@(private)
Cache_Table :: struct($K, $V: typeid) {
	arena:       virtual.Arena,
	async:       ^Async,
	run:         proc(r: ^Request) -> (retry: bool),
	cfg:         Cache_Config(K, V),
	slots:       []List(Cache_Node(K, V)),
	slot_mask:   u64,
	slot_shift:  u64,
	stripes:     []Cache_Stripe(K, V),
	evict_ns:    i64,
	evict_ticks: u64,
}

@(private)
cache_table :: #force_inline proc(a: ^Async, cache: Cache($K, $V)) -> ^Cache_Table(K, V) {
	return (^Cache_Table(K, V))(async_cache_table(a, cache.handle))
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
	return max(os.get_processor_core_count(), 1)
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
		touch_access(c.async.epoch, &n.access, cur_tick)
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
	n.stripe = s
	n.access.cv = &s.cv
	sync.atomic_store_explicit(&n.access.last_time_ns, i64(time.tick_since(c.async.epoch)), .Relaxed)
	sync.atomic_store_explicit(&n.access.last_tick, cur_tick, .Relaxed)
	sync.atomic_store_explicit(&n.evict_ns, want_evict, .Relaxed)
	push(slot, n)
	sync.atomic_add_explicit(&s.node_count, 1, .Relaxed)
	return n
}

// Asks for the node's build, for the caller that set `working`.
@(private = "file")
request :: proc(c: ^Cache_Table($K, $V), n: ^Cache_Node(K, V), gen: u64, priority: Priority) {
	sync.atomic_store_explicit(&n.stop, false, .Relaxed)
	sync.atomic_add(&n.stripe.in_flight, 1)
	a := c.async
	b := &a.batches[priority]
	sync.lock(&b.mutex)
	append(&b.wide if c.cfg.wide else &b.thin, Request{run = c.run, table = c, node = n, gen = gen})
	// Set with the request in the batch, and cleared as a tick takes the
	// batch: Low builds give way only to a High one their tick didn't take.
	if priority == .High do sync.atomic_store(&a.high, true)
	sync.unlock(&b.mutex)
	kick(a)
}

// Notes a read of the node: one from inside a build keeps the node until
// that build has had its retry.
@(private = "file")
node_read :: #force_inline proc(c: ^Cache_Table($K, $V), n: ^Cache_Node(K, V)) {
	sync.atomic_store_explicit(&n.touched_gen, sync.atomic_load_explicit(&c.async.request_gen, .Relaxed), .Relaxed)
	if in_build do sync.atomic_store_explicit(&n.depended, true, .Relaxed)
}

// What every lookup does with the node it found, under the stripe's lock,
// shared or not: asks for a build if the node is behind `gen` and none is
// asked for, and notes a build reading it.
@(private = "file")
node_ask :: #force_inline proc(c: ^Cache_Table($K, $V), n: ^Cache_Node(K, V), gen: u64, priority: Priority) {
	node_read(c, n)
	if n.has_completed && n.completed_gen == gen do return
	if _, won := sync.atomic_compare_exchange_strong(&n.working, 0, 1); won do request(c, n, gen, priority)
}

// Runs one build: `make`, then on lane 0 (the only lane of a thin build)
// the value is stored, once the scopes holding the one it replaces let go.
@(private = "file")
cache_run :: proc(c: ^Cache_Table($K, $V), node: ^Cache_Node(K, V), requested: u64) -> (retry: bool) {
	s := node.stripe
	gen := requested
	val: V
	status := Cache_Status.Cancelled
	// Every lane of a wide build goes in or none does, on lane 0's reading
	// of the flag, and all are out before the value is stored: once it is,
	// the cache may be destroyed.
	lane, _ := lane_here()
	skip := lane == 0 && is_stopped(&node.stop)
	lane_broadcast(&skip)
	if !skip {
		was := current_stop
		current_stop = &node.stop
		val, status = c.cfg.make(c.cfg.ctx, node.key, &gen, &node.stop)
		current_stop = was
	}
	lane_sync()
	if lane != 0 do return false
	if status == .Retry {
		if !is_stopped(&node.stop) do return true
		status = .Cancelled
	}

	old: V
	had_old := false
	sync.rw_mutex_lock(&s.rw)
	if status == .Ok {
		if node.has_val {
			// Scopes pin under the stripe's lock, so once none holds the old
			// value here, none can before the swap below.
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
		sync.atomic_store_explicit(&node.access.last_time_ns, i64(time.tick_since(c.async.epoch)), .Relaxed)
		sync.atomic_store_explicit(&node.access.last_tick, sync.atomic_load_explicit(&c.async.tick, .Relaxed), .Relaxed)
	}
	if had_old && c.cfg.destroy != nil {
		// The new value is visible from here. The old one is destroyed before
		// the node can build again.
		sync.atomic_add(&s.cv, 1)
		sync.rw_mutex_unlock(&s.rw)
		sync.futex_broadcast(&s.cv)
		c.cfg.destroy(c.cfg.ctx, old)
		sync.rw_mutex_lock(&s.rw)
	}
	sync.atomic_store(&node.working, 0)
	sync.atomic_sub(&s.in_flight, 1)
	sync.atomic_add(&s.cv, 1)
	sync.rw_mutex_unlock(&s.rw)
	sync.futex_broadcast(&s.cv)
	return false
}

@(private = "file")
wait_stripe_locked :: proc(s: ^Cache_Stripe($K, $V), limit: Maybe(time.Duration) = nil) {
	seq := sync.atomic_load(&s.cv)
	sync.rw_mutex_unlock(&s.rw)
	if left, timed := limit.?; timed {
		sync.futex_wait_with_timeout(&s.cv, u32(seq), left)
	} else {
		sync.futex_wait(&s.cv, u32(seq))
	}
	sync.rw_mutex_lock(&s.rw)
}

// Makes a cache on `async`. False, with the zero handle, if it already holds
// MAX_CACHES or the OS gave no memory.
cache_create :: proc(async: ^Async, cfg: Cache_Config($K, $V)) -> (cache: Cache(K, V), ok: bool) {
	assert(async != nil && cfg.make != nil)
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
		async       = async,
		run         = proc(r: ^Request) -> bool {
			return cache_run((^Cache_Table(K, V))(r.table), (^Cache_Node(K, V))(r.node), r.gen)
		},
		cfg         = cfg,
		slots       = slots,
		slot_mask   = u64(slot_count - 1),
		slot_shift  = slot_shift,
		stripes     = stripes,
		evict_ns    = resolve_evict_ns(cfg.evict_after, i64(DEFAULT_EVICT_AFTER)),
		evict_ticks = cfg.evict_ticks.? or_else DEFAULT_EVICT_TICKS,
	}
	n_stripes := u64(stripe_count)
	for &s, i in c.stripes {
		s.slot_first = int((u64(i) * u64(slot_count) + n_stripes - 1) / n_stripes)
		s.slot_end = int((u64(i + 1) * u64(slot_count) + n_stripes - 1) / n_stripes)
		s.arena = stripe_arena_init()
	}

	cache.handle, ok = async_cache_add(
		async,
		c,
		evict = proc(table: rawptr) {cache_evict((^Cache_Table(K, V))(table))},
		cancel = proc(table: rawptr) {cache_cancel((^Cache_Table(K, V))(table))},
		stop = proc(table: rawptr) {cache_stop((^Cache_Table(K, V))(table))},
		destroy = proc(table: rawptr) {table_destroy((^Cache_Table(K, V))(table))},
	)
	if !ok do virtual.arena_destroy(&arena)
	return
}

// Stops and drains the builds asked for, destroys every live value through
// Cache_Config.destroy, and releases the cache's memory; its handles name
// nothing from here on. The zero handle is left alone. No access scope may
// hold a value, no cache_wait may be blocked, and no other call on the cache
// may be running.
cache_destroy :: proc(a: ^Async, cache: Cache($K, $V)) {
	if cache.handle == 0 do return
	// Off the rows first, so neither a lane evicting nor the cancel thread is
	// in or enters the cache from here on.
	table_destroy((^Cache_Table(K, V))(async_cache_remove(a, cache.handle)))
}

@(private = "file")
table_destroy :: proc(c: ^Cache_Table($K, $V)) {
	// Builds still waiting for a tick leave the batches here, so the cache
	// doesn't wait behind other caches' work for them; one a tick has taken
	// finds its stop flag set.
	a := c.async
	for &b in a.batches {
		sync.lock(&b.mutex)
		for list in ([2]^[dynamic]Request{&b.wide, &b.thin}) {
			kept := 0
			for r in list {
				if r.table != rawptr(c) {
					list[kept] = r
					kept += 1
					continue
				}
				n := (^Cache_Node(K, V))(r.node)
				sync.atomic_store(&n.working, 0)
				sync.atomic_sub(&n.stripe.in_flight, 1)
			}
			resize(list, kept)
		}
		sync.unlock(&b.mutex)
	}
	cache_stop(c)
	kick(a)

	for &s in c.stripes {
		sync.rw_mutex_lock(&s.rw)
		for sync.atomic_load(&s.in_flight) > 0 do wait_stripe_locked(&s)
		sync.rw_mutex_unlock(&s.rw)

		for slot_idx in s.slot_first ..< s.slot_end {
			for n := c.slots[slot_idx].head; n != nil; n = n.link {
				assert(sync.atomic_load(&n.access.state) == 0, "cache_destroy while an access scope holds a value or a cache_wait is blocked")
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
// marked .Stale or .Failed) without blocking. Asks for at most one build per
// key when stale or missing. Pins returned values in `access`. Inside a
// build, an entry it reads stays until the build has had its retry.
cache_get :: proc(a: ^Async, cache: Cache($K, $V), access: ^Access, key: K, gen: u64, priority := Priority.High, evict_after: Maybe(time.Duration) = nil) -> (val: V, state: Cache_State) {
	c := cache_table(a, cache)
	slot_idx, stripe_idx := slot_and_stripe(c, key)
	s, slot := &c.stripes[stripe_idx], &c.slots[slot_idx]
	cur_tick := sync.atomic_load_explicit(&a.tick, .Relaxed)
	want_evict := resolve_evict_ns(evict_after, c.evict_ns)

	sync.rw_mutex_shared_lock(&s.rw)
	if n := find_node(slot, key); n != nil {
		touch_access(a.epoch, &n.access, cur_tick)
		if sync.atomic_load_explicit(&n.evict_ns, .Relaxed) != want_evict {
			sync.atomic_store_explicit(&n.evict_ns, want_evict, .Relaxed)
		}
		node_ask(c, n, gen, priority)
		val, state = node_result(access, n, gen)
		sync.rw_mutex_shared_unlock(&s.rw)
		return
	}
	sync.rw_mutex_shared_unlock(&s.rw)

	sync.rw_mutex_lock(&s.rw)
	n := find_or_create_node(c, slot, s, key, cur_tick, want_evict)
	node_ask(c, n, gen, priority)
	val, state = node_result(access, n, gen)
	sync.rw_mutex_unlock(&s.rw)
	return
}

// Touches `key` to keep an existing entry alive and returns its last built
// value without spawning work or changing generations.
cache_peek :: proc(a: ^Async, cache: Cache($K, $V), access: ^Access, key: K) -> (val: V, ok: bool) {
	c := cache_table(a, cache)
	slot_idx, stripe_idx := slot_and_stripe(c, key)
	s := &c.stripes[stripe_idx]
	cur_tick := sync.atomic_load_explicit(&c.async.tick, .Relaxed)

	sync.rw_mutex_shared_lock(&s.rw)
	defer sync.rw_mutex_shared_unlock(&s.rw)
	n := find_node(&c.slots[slot_idx], key)
	if n == nil do return {}, false
	touch_access(c.async.epoch, &n.access, cur_tick)
	node_read(c, n)
	if !n.has_val do return {}, false
	pin_access(access, &n.access)
	return n.val, true
}

// Blocks until `(key, gen)` completes or `timeout` passes (nil waits with no
// limit), asking for the build as needed. Returns `(_, true)` on .Ok, and
// `({}, false)` on .Failed or when the time ran out; never an older
// generation's value. When `make` is called for a wait, it must build the
// gen it was asked for; if it reports another, `cache_wait` asks again.
// While it waits the build isn't stopped for expiring.
//
// On an Async thread (inside `make`) it doesn't wait: the build it would
// wait for runs on the lanes that would be waiting. It asks, and returns
// false unless the value is there, for `make` to return .Retry. And not for
// a key `access` already holds, whose replacement waits for that scope to
// close: close it first.
cache_wait :: proc(a: ^Async, cache: Cache($K, $V), access: ^Access, key: K, gen: u64, priority := Priority.High, timeout: Maybe(time.Duration) = nil) -> (val: V, ok: bool) {
	c := cache_table(a, cache)
	slot_idx, stripe_idx := slot_and_stripe(c, key)
	s, slot := &c.stripes[stripe_idx], &c.slots[slot_idx]
	cur_tick := sync.atomic_load_explicit(&a.tick, .Relaxed)

	sync.rw_mutex_shared_lock(&s.rw)
	if n := find_node(slot, key); n != nil {
		touch_access(a.epoch, &n.access, cur_tick)
		if n.has_completed && n.completed_gen == gen {
			node_ask(c, n, gen, priority)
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

	limit, timed := timeout.?
	deadline := time.tick_add(time.tick_now(), limit)

	sync.rw_mutex_lock(&s.rw)
	defer sync.rw_mutex_unlock(&s.rw)
	n := find_or_create_node(c, slot, s, key, cur_tick, c.evict_ns, update_evict = false)
	// Counted from here to the return, the node stays in place and its build
	// isn't stopped while the lock is let go below.
	sync.atomic_add(&n.access.state, ACCESS_WAITER)
	defer sync.atomic_sub(&n.access.state, ACCESS_WAITER)

	for {
		touch_access(a.epoch, &n.access, sync.atomic_load_explicit(&a.tick, .Relaxed))
		node_ask(c, n, gen, priority)
		if n.has_completed && n.completed_gen == gen {
			if n.failed do return {}, false
			pin_access(access, &n.access)
			return n.val, true
		}
		if worker != nil do return {}, false
		assert(!access_holds(access, &n.access), "cache_wait for a key its own access scope holds; close the scope first")
		if !timed {
			wait_stripe_locked(s)
			continue
		}
		left := time.tick_diff(time.tick_now(), deadline)
		if left <= 0 do return {}, false
		wait_stripe_locked(s, left)
	}
}

// Whether the node can go: expired, with no build, and read by no build
// that may yet have its retry. Under the stripe's lock, shared or not.
@(private = "file")
evictable :: #force_inline proc(c: ^Cache_Table($K, $V), n: ^Cache_Node(K, V), now: i64, tick: u64) -> bool {
	return sync.atomic_load(&n.working) == 0 &&
		is_expired(&n.access, sync.atomic_load_explicit(&n.evict_ns, .Relaxed), now, tick, c.evict_ticks) &&
		(!sync.atomic_load_explicit(&n.depended, .Relaxed) ||
				sync.atomic_load_explicit(&c.async.request_gen, .Relaxed) > sync.atomic_load_explicit(&n.touched_gen, .Relaxed))
}

// Evicts unpinned expired entries from the calling lane's share of the
// stripes, at the start of a tick. A stripe is looked over under its shared
// lock, which lookups share, and locked for writing only once it holds
// something to evict.
@(private = "file")
cache_evict :: proc(c: ^Cache_Table($K, $V)) {
	tick := sync.atomic_load_explicit(&c.async.tick, .Relaxed)
	now := i64(time.tick_since(c.async.epoch))

	first, end := lane_range(len(c.stripes), lane_here())
	for &s in c.stripes[first:end] {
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

// Stops every build of the cache's that is asked for or running.
@(private = "file")
cache_stop :: proc(c: ^Cache_Table($K, $V)) {
	for &s in c.stripes {
		if sync.atomic_load(&s.in_flight) == 0 do continue
		sync.rw_mutex_shared_lock(&s.rw)
		for slot_idx in s.slot_first ..< s.slot_end {
			for n := c.slots[slot_idx].head; n != nil; n = n.link {
				if sync.atomic_load(&n.working) != 0 do sync.atomic_store_explicit(&n.stop, true, .Release)
			}
		}
		sync.rw_mutex_shared_unlock(&s.rw)
	}
}

// Stops the builds of expired entries, for the cancel thread: shared
// locks only, on the stripes with a build in flight, and no callback.
@(private = "file")
cache_cancel :: proc(c: ^Cache_Table($K, $V)) {
	tick := sync.atomic_load_explicit(&c.async.tick, .Relaxed)
	now := i64(time.tick_since(c.async.epoch))
	for &s in c.stripes {
		if sync.atomic_load_explicit(&s.in_flight, .Relaxed) == 0 do continue
		sync.rw_mutex_shared_lock(&s.rw)
		for slot_idx in s.slot_first ..< s.slot_end {
			for n := c.slots[slot_idx].head; n != nil; n = n.link {
				if sync.atomic_load(&n.working) != 0 && is_expired(&n.access, sync.atomic_load_explicit(&n.evict_ns, .Relaxed), now, tick, c.evict_ticks) {
					sync.atomic_store_explicit(&n.stop, true, .Release)
				}
			}
		}
		sync.rw_mutex_shared_unlock(&s.rw)
	}
}
