package gpu

// A shared block's ranges, by two-level segregated fit (TLSF), after Masmano
// et al., "TLSF: a new dynamic memory allocator for real-time systems"
// (2004), and Matt Conte's implementation, which core:mem/tlsf ports. That
// port keeps each block's header inside the memory it hands out, which a
// Gpu_Only block can't hold, so this one keeps every range's record and the
// free lists here, in a table, as GPU allocators do.
//
// Sizes are in units of SLAB_ALIGN. A size's class is its highest bit (the
// first level) and the SL_LOG2 bits below it (the second); sizes under
// SL_COUNT units are each their own class. Each class has a list of the
// free ranges in it, and two bitmaps say which lists hold one, so finding a
// range is a few bit scans: from the size's own class when the size is its
// class's smallest (every range there holds it, so an exact hole is used
// first), else from the class above. Only when that finds none is the
// size's own class walked, so a take fails only when no free range holds
// it. A take at a larger alignment looks for its size plus the alignment
// less one unit, which an aligned range always fits in, and the free range
// before the aligned start stays free.

import "base:intrinsics"
import "base:runtime"

@(private)
SL_LOG2 :: 4
@(private)
SL_COUNT :: 1 << SL_LOG2
@(private)
BLOCK_UNITS :: BLOCK_SIZE / SLAB_ALIGN
// The first levels a block's sizes reach: 0 for the small sizes, then one
// per bit from SL_LOG2 up.
@(private)
FL_COUNT :: 2 + 17 - SL_LOG2
#assert(BLOCK_UNITS == 1 << 17)

@(private)
Tlsf_Range :: struct {
	offset, units:        i32,
	prev, next:           i32, // the ranges either side in the block; -1 at its ends
	prev_free, next_free: i32, // in its class's free list; -1 at the list's ends
	free:                 bool,
}

@(private)
Tlsf :: struct {
	fl:     u32, // which first levels have a free range
	sl:     [FL_COUNT]u32, // which of their classes do
	heads:  [FL_COUNT][SL_COUNT]i32, // each class's first free range; -1: none
	ranges: [dynamic]Tlsf_Range,
	spare:  [dynamic]i32, // records free for reuse
}

@(private)
tlsf_init :: proc(t: ^Tlsf, units: i32, allocator: runtime.Allocator) {
	t^ = {}
	for &row in t.heads do for &h in row do h = -1
	t.ranges = make([dynamic]Tlsf_Range, 0, 16, allocator)
	t.spare = make([dynamic]i32, 0, 16, allocator)
	tlsf_insert(t, tlsf_record(t, {offset = 0, units = units, prev = -1, next = -1}))
}

@(private)
tlsf_destroy :: proc(t: ^Tlsf) {
	delete(t.ranges)
	delete(t.spare)
}

// A range of `units` at a multiple of `align` units (a power of two): its
// record, which tlsf_give takes back, and its offset in units.
@(private)
tlsf_take :: proc(t: ^Tlsf, units: i32, align: i32 = 1) -> (range, offset: i32, ok: bool) {
	assert(align > 0 && align & (align - 1) == 0)
	need := units + align - 1
	assert(units > 0 && need <= BLOCK_UNITS)
	fl, sl := tlsf_class(need)
	found := i32(-1)
	// Every free range in the own class holds `units` when it's the class's
	// smallest size, and in any higher class always: the first such class
	// in this first level, else the first in a higher one.
	first := sl
	if need >= 2 * SL_COUNT {
		top := 31 - i32(intrinsics.count_leading_zeros(u32(need)))
		if need & ((1 << u32(top - SL_LOG2)) - 1) != 0 do first = sl + 1
	}
	sl_map := t.sl[fl] & (~u32(0) << u32(first))
	if sl_map == 0 {
		fl_map := t.fl & (~u32(0) << u32(fl + 1)) if fl + 1 < 32 else 0
		if fl_map != 0 {
			fl = i32(intrinsics.count_trailing_zeros(fl_map))
			sl_map = t.sl[fl]
		}
	}
	if sl_map != 0 {
		found = t.heads[fl][i32(intrinsics.count_trailing_zeros(sl_map))]
	} else {
		// Else one of its own class's may (fl and sl are still its own).
		for i := t.heads[fl][sl]; i >= 0; i = t.ranges[i].next_free {
			if t.ranges[i].units >= need {
				found = i
				break
			}
		}
	}
	if found < 0 do return -1, 0, false
	tlsf_remove(t, found)
	r := t.ranges[found]
	if lead := (r.offset + align - 1) &~ (align - 1) - r.offset; lead > 0 {
		// The part before the aligned start stays free.
		before := tlsf_record(t, {offset = r.offset, units = lead, prev = r.prev, next = found})
		if r.prev >= 0 do t.ranges[r.prev].next = before
		t.ranges[found].offset += lead
		t.ranges[found].units -= lead
		t.ranges[found].prev = before
		tlsf_insert(t, before)
		r = t.ranges[found]
	}
	if r.units > units {
		// The rest after it stays free.
		rest := tlsf_record(t, {offset = r.offset + units, units = r.units - units, prev = found, next = r.next})
		if r.next >= 0 do t.ranges[r.next].prev = rest
		t.ranges[found].units = units
		t.ranges[found].next = rest
		tlsf_insert(t, rest)
	}
	return found, r.offset, true
}

// Frees a range, merged with the free ranges either side of it.
@(private)
tlsf_give :: proc(t: ^Tlsf, range: i32) {
	i := range
	assert(!t.ranges[i].free, "a range given back twice")
	if p := t.ranges[i].prev; p >= 0 && t.ranges[p].free {
		tlsf_remove(t, p)
		tlsf_absorb(t, p, i)
		i = p
	}
	if n := t.ranges[i].next; n >= 0 && t.ranges[n].free {
		tlsf_remove(t, n)
		tlsf_absorb(t, i, n)
	}
	tlsf_insert(t, i)
}

// The range after `into` joins it, and its record is spare.
@(private = "file")
tlsf_absorb :: proc(t: ^Tlsf, into, after: i32) {
	next := t.ranges[after].next
	t.ranges[into].units += t.ranges[after].units
	t.ranges[into].next = next
	if next >= 0 do t.ranges[next].prev = into
	t.ranges[after] = {}
	append(&t.spare, after)
}

@(private = "file")
tlsf_record :: proc(t: ^Tlsf, r: Tlsf_Range) -> i32 {
	if n := len(t.spare); n > 0 {
		i := t.spare[n - 1]
		pop(&t.spare)
		t.ranges[i] = r
		return i
	}
	append(&t.ranges, r)
	return i32(len(t.ranges) - 1)
}

@(private)
tlsf_class :: proc(units: i32) -> (fl, sl: i32) {
	if units < SL_COUNT do return 0, units
	top := 31 - i32(intrinsics.count_leading_zeros(u32(units)))
	return top - SL_LOG2 + 1, (units >> u32(top - SL_LOG2)) - SL_COUNT
}

@(private = "file")
tlsf_insert :: proc(t: ^Tlsf, i: i32) {
	fl, sl := tlsf_class(t.ranges[i].units)
	head := t.heads[fl][sl]
	t.ranges[i].free = true
	t.ranges[i].prev_free = -1
	t.ranges[i].next_free = head
	if head >= 0 do t.ranges[head].prev_free = i
	t.heads[fl][sl] = i
	t.fl |= 1 << u32(fl)
	t.sl[fl] |= 1 << u32(sl)
}

@(private = "file")
tlsf_remove :: proc(t: ^Tlsf, i: i32) {
	r := t.ranges[i]
	fl, sl := tlsf_class(r.units)
	if r.prev_free >= 0 do t.ranges[r.prev_free].next_free = r.next_free
	else do t.heads[fl][sl] = r.next_free
	if r.next_free >= 0 do t.ranges[r.next_free].prev_free = r.prev_free
	if t.heads[fl][sl] < 0 {
		t.sl[fl] &~= 1 << u32(sl)
		if t.sl[fl] == 0 do t.fl &~= 1 << u32(fl)
	}
	t.ranges[i].free = false
	t.ranges[i].prev_free, t.ranges[i].next_free = -1, -1
}
