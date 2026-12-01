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
			if (top.ult(pageAt(last))) top = pageAt(last);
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
		if (used + bytes > Gc.oldEnd.diff(Gc.oldStart)) Gc.collectFor(true, (bytes : I64));
		Gc.lockLeaf(lock);
		var p = take(pagesFor(bytes));
		used += bytes;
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

	// a root (Gc.fwdAs while marking): marked, the same address
	@:hxmc.unsafe static function root(v:Ptr):Ptr {
		mark(v);
		return v;
	}

	@:hxmc.unsafe static function drain() {
		while (sTop > 0) {
			sTop--;
			scan(Mem.getPtr(stack, 8 * sTop));
		}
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

	// ---- a major collection, the world stopped (minorDone: the nursery was
	// just collected, else it is first)

	@:hxmc.unsafe static function major(need:I64, minorDone:Bool) {
		if (!minorDone) Gc.minor();
		var t0 = Gc.stats ? Os.now() : 0.0;
		Gc.majors++;
		Gc.collections++;
		Foreign.atMajor = Foreign.promoted;
		Foreign.promoted = 0;
		closeSpan();
		LibC.memset(bits, 0, ((pageOf(top) : I64) << PAGE_SHIFT) >> 6);
		marked = 0;
		Gc.markRoots = true;
		Gc.major = true;
		Gc.scanRoots(false);
		drain();
		var t1 = Gc.stats ? Os.now() : 0.0;
		// the finalisers of values found unreachable queued (newest first),
		// then marked with what they reach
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
		Gc.markRoots = false;
		Gc.major = false;
		Gc.markSweep = true;
		if (Gc.nweak > 0) Gc.sweepWeak(Gc.oldStart, Gc.oldStart);
		Gc.sweepNativesForeign(Gc.oldStart, Gc.oldStart);
		Gc.markSweep = false;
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
			r.str(" MB; marked in ");
			r.fixed((t1 - t0) * 1000, 1, 0);
			r.str(" ms, then ");
			r.fixed((Os.now() - t1) * 1000, 1, 0);
			r.str(" ms\n");
			r.flush();
		}
	}

	// the pages nothing marked is in, free (RT_VERIFY: filled with the
	// nursery's pattern, so that a reference the mark missed reads it)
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
				if (Gc.poison) LibC.memset(a, Gc.POISON, bytes) else if (Gc.releasePages) Os.decommit(a, bytes);
				if (run < hint) hint = run;
				run = -1;
			}
		}
		usedPages -= freedPages;
	}

	@:hxmc.unsafe static inline function pageBytes():I64
		return (usedPages : I64) << PAGE_SHIFT;
}
