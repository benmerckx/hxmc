package hxmc.rt;

import hxmc.I64;
import hxmc.rt.GcCore.*;
import hxmc.unsafe.*;
import hxmc.rt.Os.Report;

// -D hxmc.gc=low-latency's old space (docs/plans/low-latency-gc.md): the old
// space's region as pages of PAGE bytes, and objects that never move once
// there. A minor collection promotes into a span of free pages taken whole
// (ensureSpan: room for all it may copy, so that its copies stay contiguous
// as the minor collection's scans need); a large object a thread allocates
// in the old space gets pages of its own (allocLarge). A major collection
// marks from the roots, every object's pages with it (a page is live where
// a marked object starts in it or covers it), then frees the pages with
// nothing marked: no object is moved or visited dead. A live page keeps its
// dead objects until it is free (fragmentation, which a compaction will
// take back).
//
// Marks are a bit per 8 bytes of the region (bits, reserved, committed as
// touched); a page's state a byte (pages): FREE, USED, LIVE (marked this
// cycle).
@:hxmc.native @:allow(hxmc.rt)
class Mark {
	static inline var PAGE_SHIFT = 15;
	static inline var PAGE = 1 << PAGE_SHIFT;
	static inline var FREE = 0;
	static inline var USED = 1;
	static inline var LIVE = 2;
	static inline var K_RAW = 2;
	static inline var K_OBJ = 0;
	static inline var K_PARR = 1;

	static var pages:Ptr; // a state per page of the region
	static var bits:Ptr;
	static var top:Ptr; // the pages' high water (the old space is (oldStart, top])
	static var spanEnd:Ptr; // promotions go to [Gc.oldPtr, spanEnd)
	static var minorStart:Ptr; // where the last minor collection's copies started
	static var hint:Int; // no free page below it
	static var lock:Ptr;
	// what the old space holds for the limit's sake: what was live after the
	// last major collection, and what was promoted or allocated in it since
	static var used:I64;
	static var marked:I64; // the bytes the last mark found live
	static var usedPages:Int;
	static var freedPages:Int; // RT_STATS: by the last sweep
	static var stack:Ptr;
	static var sTop:Int;
	static var sCap:Int;

	@:hxmc.unsafe static function init() {
		var n = (Gc.regionBytes >> PAGE_SHIFT).toInt();
		pages = LibC.malloc((n : I64));
		LibC.memset(pages, FREE, (n : I64));
		bits = Os.reserve(Gc.regionBytes >> 6);
		if (bits.isNull()) Gc.die("cannot reserve the mark bits\n");
		top = Gc.oldStart;
		Gc.oldPtr = Gc.oldStart;
		spanEnd = Gc.oldStart;
		minorStart = Gc.oldStart;
		lock = LibC.malloc(Os.MUTEX_BYTES);
		Os.mutexInit(lock);
		sCap = 4096;
		stack = LibC.malloc((sCap : I64) * 8);
		buf = Os.reserve((BUF_BYTES : I64));
		if (buf.isNull()) Gc.die("cannot reserve the mark buffer\n");
		bufEpoch = 1;
		incremental = Os.envInt("RT_INCREMENTAL", 1) != 0;
		sliceCap = Os.envInt("RT_SLICE_MS", 5) / 1000;
	}

	@:hxmc.unsafe(gc) static inline function pageOf(p:Ptr):Int
		return (p.diff(Gc.oldStart) >> PAGE_SHIFT).toInt();

	@:hxmc.unsafe(gc) static inline function pageAt(i:Int):Ptr
		return Gc.oldStart.addL((i : I64) << PAGE_SHIFT);

	@:hxmc.unsafe(gc) static inline function pagesFor(bytes:I64):Int
		return ((bytes + (PAGE - 1)) >> PAGE_SHIFT).toInt();

	// k free pages in a row, now USED: the first such run, else past top
	@:hxmc.unsafe static function take(k:Int):Ptr {
		var end = pageOf(top);
		var i = hint, run = 0, first = end;
		while (i < end && run < k) {
			if (Mem.getU8(pages, i) == FREE) {
				if (run == 0) first = i;
				run++;
			} else
				run = 0;
			i++;
		}
		// (none: past top; a run that reaches top grows past it)
		if (run == 0) first = end;
		if (run < k) {
			var last = first + k;
			if (((last : I64) << PAGE_SHIFT) > Gc.regionBytes - Gc.minorSize) Gc.die("out of memory: the old space's region is full (RT_REGION_MB)\n");
			if (top.ult(pageAt(last))) {
				top = pageAt(last);
				// (the pages past the limit a core dump holds too)
				if (Gc.oldEnd.ult(top)) Gc.dumpOld(top);
			}
		}
		for (j in first...first + k)
			Mem.setI8(pages, j, USED);
		usedPages += k;
		if (first == hint) hint = first + k;
		return pageAt(first);
	}

	// room for a minor collection's copies (the world stopped): the span's
	// rest, else a new span (what the last one had left given back)
	@:hxmc.unsafe static function ensureSpan(need:I64) {
		if (spanEnd.diff(Gc.oldPtr) >= need) {
			minorStart = Gc.oldPtr;
			return;
		}
		closeSpan();
		var s = take(pagesFor(need));
		Gc.oldPtr = s;
		spanEnd = s.addL((pagesFor(need) : I64) << PAGE_SHIFT);
		minorStart = s;
	}

	// the span's pages past its last copy, free again
	@:hxmc.unsafe static function closeSpan() {
		var from = pagesFor(Gc.oldPtr.diff(Gc.oldStart)), to = pageOf(spanEnd);
		for (j in from...to)
			Mem.setI8(pages, j, FREE);
		if (from < to) {
			usedPages -= to - from;
			if (from < hint) hint = from;
		}
		spanEnd = Gc.oldPtr;
	}

	// a large object's pages (any thread; the limit reached: a major
	// collection first)
	@:hxmc.unsafe static function allocLarge(bytes:Int):Ptr {
		var limit = Gc.oldEnd.diff(Gc.oldStart);
		if (used + bytes > limit * 3 / 2) Gc.collectFor(true, (bytes : I64));
		else if (used + bytes > limit && !cycle) Gc.collectFor(false, 0);
		Gc.lockLeaf(lock);
		var p = take(pagesFor(bytes));
		used += bytes;
		// (allocated black while marking: its header is written before the
		// next collection, which reads its size)
		if (cycle) {
			var o = p.add(8);
			var w = bitWord(o);
			Mem.setI64(w, 0, Mem.getI64(w, 0) | bitOf(o));
			marked += bytes;
			for (j in pageOf(p)...pageOf(p.add(bytes - 1)) + 1)
				Mem.setI8(pages, j, LIVE);
		}
		Gc.unlockLeaf(lock);
		return p;
	}

	// after a minor collection: what it promoted
	@:hxmc.unsafe static function promoted():I64 {
		var n = Gc.oldPtr.diff(minorStart);
		used += n;
		return n;
	}

	@:hxmc.unsafe static inline function wantMajor():Bool
		return used > Gc.oldEnd.diff(Gc.oldStart) || (Foreign.budget > 0 && Foreign.promoted >= Foreign.budget);

	// ---- marking

	@:hxmc.unsafe(gc) static inline function bitWord(v:Ptr):Ptr {
		var i = v.diff(Gc.oldStart) >> 3;
		return bits.addL((i >> 6) << 3);
	}

	@:hxmc.unsafe(gc) static inline function bitOf(v:Ptr):I64
		return (1 : I64) << ((v.diff(Gc.oldStart) >> 3).toInt() & 63);

	// the first marked object whose header is at a or after it (below end),
	// else end: the objects a cycle found live, in address order (Census
	// after a cycle; the old space has free pages and dead objects between)
	@:hxmc.unsafe static function nextMarked(a:Ptr, end:Ptr):Ptr {
		var i = a.add(8).diff(Gc.oldStart) >> 3;
		var n = end.diff(Gc.oldStart) >> 3;
		while (i < n) {
			var x = Mem.getI64(bits.addL((i >> 6) << 3), 0) >>> (i & 63).toInt();
			if (x == (0 : I64)) {
				i = (i | 63) + 1;
				continue;
			}
			while (x & 1 == (0 : I64)) {
				x = x >>> 1;
				i++;
			}
			return i < n ? Gc.oldStart.addL((i << 3) - 8) : end;
		}
		return end;
	}

	@:hxmc.unsafe(gc) static inline function isMarked(v:Ptr):Bool
		return (Mem.getI64(bitWord(v), 0) & bitOf(v)) != (0 : I64); // (an I64 against an Int: its low 32 bits only)

	// v marked (if old and not yet), its pages live, pushed to be scanned
	@:hxmc.unsafe(gc) static inline function mark(v:Ptr) {
		if (Gc.inOld(v)) {
			var w = bitWord(v), b = bitOf(v);
			var x = Mem.getI64(w, 0);
			if (x & b == (0 : I64)) {
				Mem.setI64(w, 0, x | b);
				markNew(v);
			}
		}
	}

	@:hxmc.unsafe static function markNew(v:Ptr) {
		if (!checked.isNull()) {
			checkOne(v);
			return;
		}
		var n = objBytes(v);
		marked += n;
		var a = v.add(-8);
		for (j in pageOf(a)...pageOf(a.add(n - 1)) + 1)
			Mem.setI8(pages, j, LIVE);
		if (kindOf(v) != K_RAW) {
			if (sTop == sCap) {
				sCap *= 2;
				stack = LibC.realloc(stack, (sCap : I64) * 8);
			}
			Mem.setPtr(stack, 8 * sTop, v);
			sTop++;
		}
	}

	// RT_VERIFY, at a cycle's end: everything reachable from the roots marked
	// again into other bits (bits2), each object found also marked by the
	// cycle (checked: its bits) or the program ends. What is reachable now
	// was reachable when the cycle started, or allocated black since.
	static var bits2:Ptr;
	static var checked:Ptr;

	@:hxmc.unsafe static function check() {
		if (bits2.isNull()) bits2 = Os.reserve(Gc.regionBytes >> 6);
		var saved = bits;
		checked = saved;
		bits = bits2;
		LibC.memset(bits, 0, ((pageOf(top) : I64) << PAGE_SHIFT) >> 6);
		Gc.markRoots = true;
		Gc.major = true;
		Gc.scanRoots(false);
		drain();
		Gc.markRoots = false;
		Gc.major = false;
		bits = saved;
		checked = Ptr.nil();
	}

	@:hxmc.unsafe static function checkOne(v:Ptr) {
		var i = v.diff(Gc.oldStart) >> 3;
		if ((Mem.getI64(checked.addL((i >> 6) << 3), 0) & bitOf(v)) == (0 : I64)) {
			var r = new Report(Mem.stack(Report.BYTES));
			r.str("hxmc: the major collection's marking missed a reachable object (type ");
			r.int(tindexOf(v), 0);
			r.str(", at ");
			r.int(v.diff(Gc.oldStart), 0);
			r.str(" in the old space)\n");
			r.flush();
			Gc.die("RT_VERIFY\n");
		}
		if (kindOf(v) != K_RAW) {
			if (sTop == sCap) {
				sCap *= 2;
				stack = LibC.realloc(stack, (sCap : I64) * 8);
			}
			Mem.setPtr(stack, 8 * sTop, v);
			sTop++;
		}
	}

	// a root (Gc.fwdAs while marking): marked, the same address
	@:hxmc.unsafe static function root(v:Ptr):Ptr {
		mark(v);
		return v;
	}

	@:hxmc.unsafe static function drain() {
		while (!part.isNull())
			scanPart();
		while (sTop > 0) {
			sTop--;
			scan(Mem.getPtr(stack, 8 * sTop));
		}
	}

	// an array of references longer than PART_SLOTS, scanned by slices a
	// part at a time (one at a time: part, its next slot partAt), so that a
	// slice keeps its time cap however large the array
	static inline var PART_SLOTS = 4096;
	static var part:Ptr;
	static var partAt:Int;

	@:hxmc.unsafe static inline function greyLeft():Bool
		return sTop > 0 || !part.isNull();

	// [from, from + n) of part rewritten in place (an array's remove, splice,
	// rotation or reverse, then rt_barrier_range; any thread): what is now
	// below partAt, scanned already, kept, as it may have come from past it
	// (these moves shade only what leaves the array: enough while an array is
	// scanned whole)
	@:hxmc.unsafe static function moved(from:Ptr, n:Int) {
		var i = (from.diff(part) >> 3).toInt();
		var e = i + n < partAt ? i + n : partAt;
		while (i < e) {
			keep(Mem.getPtr(part, 8 * i));
			i++;
		}
	}

	// (the slots scanned)
	@:hxmc.unsafe static function scanPart():Int {
		var n = nslotsOf(part), i = partAt;
		var e = i + PART_SLOTS < n ? i + PART_SLOTS : n;
		while (i < e) {
			mark(Mem.getPtr(part, 8 * i));
			i++;
		}
		var done = e - partAt;
		if (e == n) part = Ptr.nil() else partAt = e;
		return done;
	}

	@:hxmc.unsafe static function scan(o:Ptr) {
		var n = nslotsOf(o);
		switch kindOf(o) {
			case K_OBJ:
				var pm = ptrmapOf(o);
				if (pm.isNull()) return;
				var w = 0;
				while (w * 32 < n) {
					var m = Mem.getI32(pm, 4 * w);
					var i = w * 32;
					while (m != 0) {
						if (m & 1 != 0) mark(Mem.getPtr(o, 8 * i));
						m = m >>> 1;
						i++;
					}
					w++;
				}
				if (compactAt(tindexOf(o)))
					for (j in 0...cmapHalves(n))
						if (isCompactHalf(pm, j)) mark(getC(o, cmapHalf(n, j)));
			case K_PARR:
				for (i in 0...n)
					mark(Mem.getPtr(o, 8 * i));
			case _:
		}
	}

	// ---- the cycle (docs/plans/low-latency-gc.md, "Pacing"): it starts
	// right after a minor collection (the nursery empty), the roots marked
	// grey; each minor collection after it marks the objects it promoted
	// black (allocated black: a cycle ends), the values the deletion barrier
	// kept grey, then a budget of grey objects in proportion to what it
	// promoted; once none is left the cycle ends (finish). All of it with
	// the world stopped, in the minor collections' pauses or majorSlice's.

	static var cycle:Bool;
	static var slices:Int; // RT_STATS: the cycle's
	static var sliceMax:Float;
	static var sliceSecs:Float;
	static var incremental:Bool; // RT_INCREMENTAL (1): 0 marks in one pause
	static var sliceCap:Float; // RT_SLICE_MS (5): a slice after a minor collection marks this long at most (0: no cap)
	static var debt:I64; // what slices cut short owe
	static inline var DEBT_UNIT = 16 << 20;
	static var startNow:Bool; // (majorSlice: a cycle started at this minor collection)

	@:hxmc.unsafe static inline function idleStart():Bool
		return used > marked * 3 / 2 || used > Gc.oldEnd.diff(Gc.oldStart) / 2;

	// the cycle's start (the world stopped, after a minor collection)
	@:hxmc.unsafe static function start() {
		LibC.memset(bits, 0, ((pageOf(top) : I64) << PAGE_SHIFT) >> 6);
		marked = 0;
		debt = 0;
		slices = 0;
		sliceMax = 0;
		sliceSecs = 0;
		Gc.markRoots = true;
		Gc.major = true;
		Gc.scanRoots(false);
		Gc.markRoots = false;
		Gc.major = false;
		cycle = true;
		Gc.marking = 1;
	}

	// after a minor collection (the world stopped): its copies black, the
	// cycle's slice, or a cycle started
	@:hxmc.unsafe static function afterMinor() {
		if (!cycle) {
			if (!wantMajor() && !startNow) return;
			start();
			if (!incremental) finish(0, Gc.stats ? Os.now() : 0.0);
			return;
		}
		var t0 = Gc.stats ? Os.now() : 0.0;
		blacken(minorStart, Gc.oldPtr);
		var promoted = Gc.oldPtr.diff(minorStart);
		// (past half again the limit: the cycle is finished now)
		var all = used > Gc.oldEnd.diff(Gc.oldStart) * 3 / 2;
		// (what a slice cut short by the cap owes goes to the next one, whose
		// cap it stretches: by the cap again per DEBT_UNIT owed, at most
		// four times)
		var owed = promoted * 2 + (256 << 10) + debt;
		var stretch = 1 + (debt / (DEBT_UNIT : I64)).toInt();
		if (stretch > 4) stretch = 4;
		debt = slice(all ? (-1 : I64) : owed, all ? 0 : sliceCap * stretch);
		if (!greyLeft()) finish(0, t0) else sliceDone(t0);
	}

	@:hxmc.unsafe static function sliceDone(t0:Float) {
		if (!Gc.stats) return;
		var d = Os.now() - t0;
		slices++;
		sliceSecs += d;
		if (d > sliceMax) sliceMax = d;
	}

	// the barrier's kept values grey, then grey objects scanned: `bytes` of
	// them (-1: all), and for `secs` seconds at most (> 0)
	// (what is left of `bytes` when the time is up, else 0)
	@:hxmc.unsafe static function slice(bytes:I64, secs:Float):I64 {
		drainBuffer();
		var done:I64 = 0, until = secs > 0 ? Os.now() + secs : 0.0, k = 0;
		while (greyLeft()) {
			if (bytes >= (0 : I64) && done >= bytes) return 0;
			// (the time read every 256 objects, and at every part of a long array)
			if (secs > 0 && (!part.isNull() || ++k & 255 == 0) && Os.now() > until) return bytes >= (0 : I64) ? bytes - done : (0 : I64);
			if (!part.isNull()) {
				done += (scanPart() : I64) * 8;
				continue;
			}
			sTop--;
			var o = Mem.getPtr(stack, 8 * sTop);
			if (kindOf(o) == K_PARR && nslotsOf(o) > PART_SLOTS) {
				part = o;
				partAt = 0;
				continue;
			}
			done += objBytes(o);
			scan(o);
		}
		return 0;
	}

	// [a, b): what a minor collection promoted, marked (not scanned: what it
	// refers to was reachable when the cycle started, or is black too)
	@:hxmc.unsafe static function blacken(a:Ptr, b:Ptr) {
		while (a.ult(b)) {
			var o = a.add(8);
			var n = objBytes(o);
			var w = bitWord(o);
			Mem.setI64(w, 0, Mem.getI64(w, 0) | bitOf(o));
			marked += n;
			for (j in pageOf(a)...pageOf(a.add(n - 1)) + 1)
				Mem.setI8(pages, j, LIVE);
			a = a.add(n);
		}
	}

	// a whole major collection now, the world stopped (minorDone: the
	// nursery was just collected, else it is first): the cycle finished, or
	// one started and finished
	@:hxmc.unsafe static function major(need:I64, minorDone:Bool) {
		if (!minorDone) Gc.minor();
		var t0 = Gc.stats ? Os.now() : 0.0;
		if (cycle) blacken(minorStart, Gc.oldPtr) else start();
		finish(need, t0);
	}

	// the cycle's end, the world stopped: everything grey marked, the
	// finalisers of what was not queued (newest first) and what they reach
	// marked, the sweeps, the pages with nothing marked freed
	@:hxmc.unsafe static function finish(need:I64, t0:Float) {
		slice(-1, 0);
		// (a foreign peer is a root while the foreign side keeps it: decided
		// again now, as one kept since the cycle started is no edge the
		// barrier saw; Foreign.beforeStop read the toggles for this stop)
		if (Foreign.npeers > 0) {
			Gc.markRoots = true;
			Gc.major = true;
			Foreign.scan(false);
			Gc.markRoots = false;
			Gc.major = false;
			drain();
		}
		if (Gc.poison) check();
		var t1 = Gc.stats ? Os.now() : 0.0;
		Gc.majors++;
		Gc.collections++;
		Foreign.atMajor = Foreign.promoted;
		Foreign.promoted = 0;
		if (Gc.nfinals > 0) {
			var live = 0, q0 = Gc.finalQlen;
			var i = Gc.nfinals;
			while (i-- > 0) {
				var v = Mem.getPtr(Gc.finals, 16 * i + 8);
				if (Gc.inOld(v) && !isMarked(v)) {
					Gc.queueFinal(i);
					Mem.setPtr(Gc.finals, 16 * i, Ptr.nil());
				}
			}
			for (j in 0...Gc.nfinals)
				if (!Mem.getPtr(Gc.finals, 16 * j).isNull()) {
					if (j != live) LibC.memcpy(Gc.finals.add(16 * live), Gc.finals.add(16 * j), 16);
					live++;
				}
			Gc.nfinals = live;
			for (j in q0...Gc.finalQlen)
				mark(Mem.getPtr(Gc.finalQueue, 16 * j + 8));
			drain();
		}
		cycle = false;
		Gc.marking = 0;
		Gc.markSweep = true;
		if (Gc.nweak > 0) Gc.sweepWeak(Gc.oldStart, Gc.oldStart);
		Gc.sweepNativesForeign(Gc.oldStart, Gc.oldStart);
		Gc.markSweep = false;
		closeSpan();
		sweep();
		var collected = used;
		used = marked;
		Gc.majorLimitLive(marked, collected, need);
		if (Gc.stats) {
			var r = new Report(Mem.stack(Report.BYTES));
			r.str("gc: major ");
			r.int(Gc.majors, 0);
			r.str(": ");
			r.int(marked >> 20, 0);
			r.str(" MB marked in ");
			r.int(((usedPages : I64) << PAGE_SHIFT) >> 20, 0);
			r.str(" MB of pages (");
			r.int(((freedPages : I64) << PAGE_SHIFT) >> 20, 0);
			r.str(" MB freed), limit ");
			r.int(Gc.oldEnd.diff(Gc.oldStart) >> 20, 0);
			r.str(" MB; ");
			r.int(slices, 0);
			r.str(" slices before (");
			r.fixed(sliceSecs * 1000, 1, 0);
			r.str(" ms, the longest ");
			r.fixed(sliceMax * 1000, 1, 0);
			r.str(" ms), its end ");
			r.fixed((t1 - t0) * 1000, 1, 0);
			r.str(" ms of marking and ");
			r.fixed((Os.now() - t1) * 1000, 1, 0);
			r.str(" ms\n");
			r.flush();
		}
		#if hxmc.census
		if (Gc.census == 2) Gc.censusNow(Mem.cstr("major collection"));
		#end
	}

	// ---- the deletion barrier's kept values (hxmc_mark_slow, Gc.shade): a
	// buffer threads take chunks of with an atomic addition, read and
	// emptied by each slice; a thread's chunk is of the buffer's epoch
	// (one emptied since is taken again)
	static inline var CHUNK = 256 * 8;
	static inline var BUF_BYTES = 1 << 30;
	static var buf:Ptr;
	@:hxmc.export("hxmc_mark_next") static var bufNext:I64;
	static var bufEpoch:Int;
	@:hxmc.threadLocal static var myPtr:Ptr;
	@:hxmc.threadLocal static var myEnd:Ptr;
	@:hxmc.threadLocal static var myEpoch:Int;

	// v (a value a store overwrote, or read from a weak table) kept to be
	// marked, while marking: any thread, never collects
	@:hxmc.unsafe static function keep(v:Ptr) {
		if (!Gc.inOld(v) || isMarked(v)) return;
		if (myEpoch != bufEpoch || myPtr == myEnd) {
			var o = Atomic.add64(Mem.sym("hxmc_mark_next"), (CHUNK : I64));
			if (o + CHUNK > (BUF_BYTES : I64)) Gc.die("the collector's mark buffer is full\n");
			myPtr = buf.addL(o);
			myEnd = myPtr.add(CHUNK);
			myEpoch = bufEpoch;
		}
		Mem.setPtr(myPtr, 0, v);
		myPtr = myPtr.add(8);
	}

	// (the world stopped)
	@:hxmc.unsafe static function drainBuffer() {
		var n = bufNext;
		if (n == (0 : I64)) return;
		var p = buf, e = buf.addL(n);
		while (p.ult(e)) {
			var v = Mem.getPtr(p, 0);
			if (!v.isNull()) mark(v);
			p = p.add(8);
		}
		LibC.memset(buf, 0, n);
		bufNext = 0;
		bufEpoch++;
	}

	// NativeGc.majorSlice: up to `secs` seconds of the cycle's marking (the
	// cycle finished if nothing is left); whether a cycle is still on
	@:hxmc.unsafe static function timedSlice(secs:Float):Bool {
		if (!cycle) return false;
		var t0 = Os.now();
		slice(-1, secs);
		if (!greyLeft()) finish(0, t0) else sliceDone(t0);
		return cycle;
	}

	// the pages nothing marked is in, free: given back to the system
	// (RT_RELEASE=0 keeps them; with RT_VERIFY, filled with the nursery's
	// pattern, so that a reference the mark missed reads it)
	@:hxmc.unsafe static function sweep() {
		var end = pageOf(top), run = -1;
		freedPages = 0;
		for (j in 0...end + 1) {
			var s = j < end ? Mem.getU8(pages, j) : LIVE;
			if (s == USED) {
				Mem.setI8(pages, j, FREE);
				freedPages++;
				if (run < 0) run = j;
				continue;
			}
			if (s == LIVE) Mem.setI8(pages, j, USED);
			if (run >= 0) {
				var a = pageAt(run), bytes = ((j - run) : I64) << PAGE_SHIFT;
				if (Gc.releasePages) Os.decommit(a, bytes) else if (Gc.poison) LibC.memset(a, Gc.POISON, bytes);
				if (run < hint) hint = run;
				run = -1;
			}
		}
		usedPages -= freedPages;
	}

	@:hxmc.unsafe static inline function pageBytes():I64
		return (usedPages : I64) << PAGE_SHIFT;
}
