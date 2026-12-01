package hxmc.rt;

import hxmc.I64;
import hxmc.unsafe.Mem;
import hxmc.unsafe.Ptr;

// The slow paths of allocation and reference stores that generated code
// calls (WebAssembly's are in wasm/Gc.hx): one call sequence each, so that
// every allocation or reference store site has a short slow path.
@:hxmc.native @:keep
class GcPaths {
	// Gc.allocSlow with the header assembled here (the type index is a
	// link-time constant: it cannot be shifted into place by the linker): a
	// record's (Types.isRecord) with its slots from the bytes, else an array's,
	// w0 its first word (its type and width), len its length
	@:hxmc.unsafe(gc) @:hxmc.export("hxmc_alloc_slow") @:hxmc.collects static function allocSlow(len:Int, w0:Int, bytes:Int):Ptr
		return Gc.allocSlow(Types.isRecord(w0 & 0xFFFF) ? Types.recordHdr(w0 & 0xFFFF, (bytes >> 3) - 1) : Types.arrayHdr(w0, len), bytes);

	// allocSlow of an allocation that writes every slot before it reads one
	// (MemLower.allocDyn: Mem.allocRaw, Mem.allocArrayRaw): an object without
	// references (Types.K_RAW) is not zeroed (Gc.allocSlowRaw)
	@:hxmc.unsafe(gc) @:hxmc.export("hxmc_alloc_slow_raw") @:hxmc.collects static function allocSlowRaw(len:Int, w0:Int, bytes:Int):Ptr {
		var header = Types.isRecord(w0 & 0xFFFF) ? Types.recordHdr(w0 & 0xFFFF, (bytes >> 3) - 1) : Types.arrayHdr(w0, len);
		return Types.kindOfWord(w0) == Types.K_RAW ? Gc.allocSlowRaw(header, bytes) : Gc.allocSlow(header, bytes);
	}

	// the rest of the barrier once obj is known not to be young: the slot
	// now holds a young pointer, and held none (a slot of an old object that
	// holds a young pointer is remembered already: every such store comes
	// through here or rt_barrier_range)
	@:hxmc.export("hxmc_barrier_slow") @:hxmc.unsafe static function barrierSlow(obj:Ptr, slot:Ptr, v:Ptr, prev:Ptr):Void {
		if (Gc.inYoung(v) && !Gc.inYoung(prev)) Gc.remember(slot);
	}

	// the deletion barrier's slow path, while marking (-D hxmc.gc=low-latency):
	// the value a store overwrote, shaded
	@:hxmc.export("hxmc_mark_slow") @:hxmc.unsafe static function markSlow(prev:Ptr):Void
		Mark.keep(prev);
}
