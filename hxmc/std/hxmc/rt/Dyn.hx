package hxmc.rt;

import hxmc.Platform;
import hxmc.I64;
import hxmc.rt.C;
import hxmc.rt.TypeView;
import hxmc.rt.Types.*;
import hxmc.unsafe.Atomic;
import hxmc.unsafe.LibC;
import hxmc.unsafe.Mem;
import hxmc.unsafe.Ptr;

// The runtime's dynamic operations (formerly rt_dyn.c): structural and
// Dynamic access, the inline caches' lookups, Dynamic equality, comparison
// and arithmetic, type tests, Std.string of any value, and the reflection
// intrinsics behind Type and Reflect (hxmc.Native). The table of field
// names is Names; fid() puts a lock-free cache in front of it.
@:keep @:allow(hxmc.rt)
class Dyn {
	// ---- field names

	// fid of a name (interned): a direct-mapped cache of (hash, fid + 1)
	// entries outside the heap (Names.fidCache), each checked against
	// the name it claims (a racing writer leaves an old or a new entry, both
	// checked), in front of the C table
	@:hxmc.host("hx_fid") @:hxmc.unsafe static function fid(name:String):Int {
		var h = Str.hash(name);
		var e = Names.fidCache.add(8 * (h & 4095));
		var v = Atomic.load64(e);
		if ((v >>> 32).toInt() == h) {
			var f = v.toInt() - 1;
			if (f >= 0 && nameIs(Names.nameOf(f), name)) return f;
		}
		var f = Names.fidSlow(name);
		Atomic.store64(e, ((h : I64) << 32) | ((f + 1 : I64) & (((1 : I64) << 32) - 1)));
		return f;
	}

	// the fid of a name if it has one (not interned): -1 otherwise
	@:hxmc.unsafe static function fidFind(name:String):Int
		return Names.fidFind(name);

	// whether the C string at p (UTF-8) is the string s (ASCII names only:
	// any other unit answers false, and the caller asks the C table)
	@:hxmc.unsafe static function nameIs(p:Ptr, s:String):Bool {
		var n = Str.len(s);
		if (Str.isOne(s)) {
			// (stops at the C string's end: a unit 0 or another byte differs from it)
			var q:Ptr = cast Str.chars1(s);
			for (i in 0...n) {
				var u = Mem.getU8(q, i);
				if (u == 0 || u >= 0x80 || Mem.getU8(p, i) != u) return false;
			}
			return Mem.getU8(p, n) == 0;
		}
		for (i in 0...n) {
			var u = Str.unit(s, i);
			if (u >= 0x80 || Mem.getU8At(p, 0, i) != u) return false;
		}
		return Mem.getU8At(p, 0, n) == 0;
	}

	// ---- lookups (binary searches: the tables are sorted by fid)

	@:hxmc.unsafe static inline function findField(ty:Ptr, fid:Int):Ptr {
		var lo = 0, hi = nfields(ty) - 1, r = Ptr.nil();
		while (lo <= hi) {
			var mid = (lo + hi) >> 1;
			var f = field(ty, mid);
			var x = fFid(f);
			if (x == fid) {
				r = f;
				break;
			}
			if (x < fid) lo = mid + 1 else hi = mid - 1;
		}
		return r;
	}

	@:hxmc.unsafe static inline function findMethod(ty:Ptr, fid:Int):Ptr {
		var lo = 0, hi = nmethods(ty) - 1, r = Ptr.nil();
		while (lo <= hi) {
			var mid = (lo + hi) >> 1;
			var m = method(ty, mid);
			var x = mFid(m);
			if (x == fid) {
				r = m;
				break;
			}
			if (x < fid) lo = mid + 1 else hi = mid - 1;
		}
		return r;
	}

	// rt_icache (Names.hx): uint32 t, int32 slot (> 0: field slot + 1; 0: a
	// method; -1: none), char kind, void *fn, int32 sig. The C side
	// (rt_icache_miss) publishes it.
	@:hxmc.host("rt_icache_fill") @:hxmc.unsafe static function icacheFill(o:Dynamic, fid:Int, c:Ptr):Void {
		var ty = ty(tindex(o));
		Mem.setPtr(c, 16, Ptr.nil());
		Mem.setI32(c, 24, -1);
		var f = findField(ty, fid);
		// (a dynamic method's field, null before first use: not cached, the
		// slow paths read it, anonGetSlow)
		if (!f.isNull() && !findMethod(ty, fid).isNull()) {
			Mem.setI32(c, 4, -1);
			Mem.setI8(c, 8, 0);
			return;
		}
		if (!f.isNull()) {
			Mem.setI32(c, 4, fSlot(f) + 1);
			Mem.setI8(c, 8, fKind(f));
			return;
		}
		var m = findMethod(ty, fid);
		if (!m.isNull()) {
			Mem.setI32(c, 4, 0);
			Mem.setPtr(c, 16, mFn(m));
			Mem.setI32(c, 24, mSig(m));
			Mem.setI8(c, 8, "m".code);
		} else {
			Mem.setI32(c, 4, -1);
			Mem.setI8(c, 8, 0);
		}
	}

	// ---- slots by kind ('i' Int, 'b' Bool, 'f' Float, 'l' Int64, 'L' the
	// length of the NativeArray in the slot: a field without storage,
	// @:hxmc.lengthOf; 't' a type parameter's value, a tagged word: Tagged;
	// else a reference); Int/Bool slots are 4-byte indices. A Dynamic is a
	// word of 't' as it is (stored by the reference case)

	@:hxmc.unsafe(gc) static function boxSlot(o:Dynamic, slot:Int, k:Int):Dynamic {
		var p = Mem.addr(o);
		return switch k {
			case "i".code: (Mem.getI32(p, 4 * slot) : Dynamic);
			case "b".code: (Mem.getI32(p, 4 * slot) != 0 : Dynamic);
			case "f".code: (Mem.getF64(p, 8 * slot) : Dynamic);
			case "l".code: (Mem.getI64(p, 8 * slot) : Dynamic);
			case "L".code:
				var a:Dynamic = Mem.getRef(p, 8 * slot);
				Str.isNull(a) ? null : (arrLength(a) : Dynamic);
			case "t".code: Tagged.dyn(Mem.getI64(p, 8 * slot));
			// (a compressed reference, @:hxmc.compact: slot is its 4-byte index)
			case "c".code: Mem.obj(GcCore.getC(p, slot));
			case _: Mem.getRef(p, 8 * slot);
		}
	}

	@:hxmc.unsafe(gc) static function storeSlot(o:Dynamic, slot:Int, k:Int, v:Dynamic):Void {
		switch k {
			case "i".code:
				var x:Int = v;
				Mem.setI32(Mem.addr(o), 4 * slot, x);
			case "b".code:
				var x:Bool = v;
				Mem.setI32(Mem.addr(o), 4 * slot, x ? 1 : 0);
			case "f".code:
				var x:Float = v;
				Mem.setF64(Mem.addr(o), 8 * slot, x);
			case "l".code:
				var x:I64 = v;
				Mem.setI64(Mem.addr(o), 8 * slot, x);
			case "L".code:
				// (to the length it has: as when haxe.runtime.Copy copies every field)
				var a:Dynamic = Mem.getRef(Mem.addr(o), 8 * slot);
				var n:Null<Int> = v;
				if (Str.isNull(a) || n == null || n != arrLength(a)) Rt.rt_throw("a length without storage (@:hxmc.lengthOf) cannot be set");
			case "c".code:
				// (native only: WebAssembly's references are 4 bytes already, Lower.compact;
				// a program without such a field has no storeCompact, GcCore.compactTypes)
				if (Platform.os() != 3 && GcCore.compactTypes()) Gc.storeCompact(o, slot, v);
			case _:
				Mem.setRefBarrier(o, 8 * slot, v);
		}
	}

	// a closure over `o` calling method m (TK_BOUND: code, this, fn)
	@:hxmc.unsafe(gc) static function boundMethod(o:Dynamic, m:Ptr):Dynamic {
		var sig = mSig(m), fn = mFn(m);
		return bound(o, fn, sig);
	}

	// a closure over `o` calling fn, which takes o and arguments of signature sig
	@:hxmc.unsafe(gc) static inline function bound(o:Dynamic, fn:Ptr, sig:Int):Dynamic {
		var c = Mem.alloc(3, Mem.getI32At(Mem.sym("rt_bound_types"), 0, sig), K_OBJ);
		var p = Mem.addr(c);
		Mem.setPtr(p, 0, Mem.getPtr(Mem.sym("rt_bound_tramps"), 8 * sig));
		Mem.setRef(p, 8, o);
		Mem.setPtr(p, 16, fn);
		return c;
	}

	// ---- dynamic fields of anonymous objects: slot 0 holds (fid box, value) pairs

	@:hxmc.unsafe(gc) static function overflowFind(o:Dynamic, fid:Int):Int {
		if (tk(ty(tindex(o))) != TK_ANON) return -1;
		var ov = Mem.getRef(Mem.addr(o), 0);
		if (Str.isNull(ov)) return -1;
		var n = nslots(ov);
		var i = 0;
		while (i + 1 < n) {
			var k = Mem.getRefAt(Mem.addr(ov), 0, i);
			if (Str.isNull(k)) break; // (the room after the fields: overflowSet)
			var kf:Int = k;
			if (kf == fid) return i;
			i += 2;
		}
		return -1;
	}

	@:hxmc.unsafe(gc) static function overflowSet(o:Dynamic, fid:Int, v:Dynamic):Void {
		if (tk(ty(tindex(o))) != TK_ANON) Rt.rt_throw("Cannot add a field to this object");
		var i = overflowFind(o, fid);
		if (i >= 0) {
			Mem.setRefBarrier(Mem.getRef(Mem.addr(o), 0), 8 * (i + 1), v);
			return;
		}
		// (the fields' pairs first, then room, null keys: a new field in the
		// room, else in storage twice as long, the fields copied once)
		var ov = Mem.getRef(Mem.addr(o), 0);
		var n = Str.isNull(ov) ? 0 : nslots(ov);
		var key:Dynamic = fid;
		var end = 0;
		while (end + 1 < n && !Str.isNull(Mem.getRefAt(Mem.addr(ov), 0, end)))
			end += 2;
		if (end + 1 < n) {
			Mem.setRefBarrier(ov, 8 * (end + 1), v);
			Mem.setRefBarrier(ov, 8 * end, key);
			return;
		}
		var nv = Mem.alloc(n == 0 ? 4 : 2 * n, T_OVERFLOW, K_PARR);
		ov = Mem.getRef(Mem.addr(o), 0);
		for (k in 0...n)
			Mem.setRefBarrier(nv, 8 * k, Mem.getRefAt(Mem.addr(ov), 0, k));
		Mem.setRefBarrier(nv, 8 * n, key);
		Mem.setRefBarrier(nv, 8 * (n + 1), v);
		Mem.setRefBarrier(o, 0, nv);
	}

	// ---- statics reached through a class value

	@:hxmc.unsafe(gc) static function findStatic(o:Dynamic, fid:Int):Ptr {
		if (tindex(o) != T_TYPEOBJ) return Ptr.nil();
		var t = ty(described(o));
		var lo = 0, hi = nstatics(t);
		while (lo < hi) {
			var mid = (lo + hi) >> 1;
			var s = stat(t, mid);
			var f = Mem.getI32(s, 0);
			if (f == fid) return s;
			if (f < fid) lo = mid + 1 else hi = mid;
		}
		return Ptr.nil();
	}

	@:hxmc.unsafe(gc) static function staticGet(s:Ptr):Dynamic {
		var ptr = Mem.getPtr(s, 16);
		return switch Mem.getU8(s, 4) {
			case "c".code:
				var c = Mem.alloc(1, Mem.getI32(s, 8), K_OBJ);
				Mem.setPtr(Mem.addr(c), 0, ptr);
				c;
			case "p".code: Mem.getRef(globalSlot(Mem.getI32(s, 8)), 0);
			// (a Null<Int>'s or Null<Float>'s word: boxed)
			case "t".code: Tagged.dyn(Mem.getI64(globalSlot(Mem.getI32(s, 8)), 0));
			case "i".code: (Mem.getI32(ptr, 0) : Dynamic);
			case "b".code: (Mem.getI32(ptr, 0) != 0 : Dynamic);
			case "f".code: (Mem.getF64(ptr, 0) : Dynamic);
			case "l".code: (Mem.getI64(ptr, 0) : Dynamic);
			case _: null;
		}
	}

	@:hxmc.unsafe(gc) static function staticSet(s:Ptr, v:Dynamic):Void {
		var ptr = Mem.getPtr(s, 16);
		switch Mem.getU8(s, 4) {
			case "c".code:
				Rt.rt_throw("Cannot rebind this method");
			case "p".code | "t".code:
				Mem.setRef(globalSlot(Mem.getI32(s, 8)), 0, v);
			case "i".code:
				var x:Int = v;
				Mem.setI32(ptr, 0, x);
			case "b".code:
				var x:Bool = v;
				Mem.setI32(ptr, 0, x ? 1 : 0);
			case "f".code:
				var x:Float = v;
				Mem.setF64(ptr, 0, x);
			case "l".code:
				var x:I64 = v;
				Mem.setI64(ptr, 0, x);
			case _:
		}
	}

	// ---- structural access, the inline caches' slow paths

	static var fidLength = 0; // fid of "length" + 1 (0: not looked up yet)

	@:hxmc.unsafe static function isLength(fid:Int):Bool {
		if (fidLength == 0) fidLength = fidFind("length") + 1;
		return fid == fidLength - 1;
	}

	// (null throws "Null Access", as a typed access of null does: Faults; a
	// field read of a null Dynamic gives null on Eval, the targets that test
	// for null throw: docs/hxmc.md, "Null access")
	@:hxmc.unsafe(gc) @:hxmc.export("hx_anon_get_slow") static function anonGetSlow(o:Dynamic, fid:Int):Dynamic {
		if (Str.isNull(o)) Rt.rt_throw("Null Access");
		var st = findStatic(o, fid);
		if (!st.isNull()) return staticGet(st);
		var t = tindex(o);
		if (isString(t) && isLength(fid)) return (Str.len(o) : Dynamic);
		if (t == T_ARRAY && isLength(fid)) return ((o : Array<Dynamic>).length : Dynamic);
		if (isNativeArray(t) && isLength(fid)) return (arrLength(o) : Dynamic);
		if (isNativeArray(t)) return null;
		var ty = ty(t);
		var f = findField(ty, fid);
		var m = findMethod(ty, fid);
		if (!f.isNull()) {
			var v = boxSlot(o, fSlot(f), fKind(f));
			// (a field and a method of one name: a dynamic method, whose field
			// is null until first use or assignment, FnLower.dynMethod: the method)
			return Str.isNull(v) && !m.isNull() ? boundMethod(o, m) : v;
		}
		if (!m.isNull()) return boundMethod(o, m);
		var i = overflowFind(o, fid);
		return i >= 0 ? Mem.getRefAt(Mem.addr(Mem.getRef(Mem.addr(o), 0)), 0, i + 1) : null;
	}

	@:hxmc.unsafe(gc) @:hxmc.export("hx_anon_set_slow") static function anonSetSlow(o:Dynamic, fid:Int, v:Dynamic):Void {
		if (Str.isNull(o)) Rt.rt_throw("Null Access");
		if (tindex(o) == T_ARRAY && isLength(fid)) {
			// Array length assignment resizes the array.
			var n:Int = v;
			(o : Array<Dynamic>).resize(n);
			return;
		}
		if (isNativeArray(tindex(o))) Rt.rt_throw("NativeArray fields are read-only");
		var st = findStatic(o, fid);
		if (!st.isNull()) {
			staticSet(st, v);
			return;
		}
		var f = findField(ty(tindex(o)), fid);
		if (!f.isNull()) storeSlot(o, fSlot(f), fKind(f), v) else overflowSet(o, fid, v);
	}

	// closOfSig's cache of (signature + 1, key address) entries, by signature
	@:hxmc.bss(32768) static var sigHits:Ptr;

	// the signature of a closure, or -1
	@:hxmc.unsafe(gc) static function closureSig(c:Dynamic):Int {
		if (Str.isNull(c) || tindex(c) < T_FIRST) return -1;
		var t = ty(tindex(c));
		var k = tk(t);
		return k == TK_CLOSURE || k == TK_BOUND ? sup(t) : -1;
	}

	// c when it is a closure of the signature key (as rt_sig_keys has it), else
	// null: a Dynamic converted to a function type keeps such a closure and
	// wraps any other value in an adapter that calls it dynamically
	// (FnLower.coerce)
	// (also a closure whose signature differs only where a type parameter's
	// word, 't', meets a reference, 'p', in the direction that needs no
	// conversion: an argument it takes as a word, given a reference; a
	// result it returns as a reference, read as a word. A function of the
	// program's types read where it is generic: Array<Lexer->T>'s elements)
	// Every read of a closure from an Array<T -> U> comes through here, so
	// matches are cached (sigHits). The key is always a string literal
	// (FnLower.coerce), which is allocated statically and never freed
	// (nothing is unloaded), so the same address always means the same key.
	@:hxmc.unsafe(gc) @:hxmc.host("hx_clos_of_sig") static function closOfSig(c:Dynamic, key:String):Dynamic {
		var s = closureSig(c);
		if (s < 0) return null;
		// (an entry is the signature + 1 above bit 48, the key's address below:
		// one word, so a racing writer leaves an old or a new entry, both whole;
		// a signature or an address that does not fit is not cached)
		var a = Mem.addr(key).toI64();
		var cached = s < 0xFFFF && a >>> 48 == 0;
		var hit = sigHits.add(8 * (s & 4095));
		var entry = ((s + 1 : I64) << 48) | a;
		if (cached && Atomic.load64(hit) == entry) return c;
		var k = Mem.getPtr(Mem.sym("rt_sig_keys"), 8 * s);
		var n = key.length;
		var ret = false;
		for (i in 0...n) {
			var x = Mem.getU8At(k, 0, i), y = StringTools.fastCodeAt(key, i);
			if (x == "_".code) ret = true;
			if (x != y && !(ret ? x == "p".code && y == "t".code : x == "t".code && y == "p".code)) return null;
		}
		if (Mem.getU8At(k, 0, n) != 0) return null;
		if (cached) Atomic.store64(hit, entry);
		return c;
	}

	// the argument count of signature s: the characters of its key before '_'
	@:hxmc.unsafe(gc) static function sigArgs(s:Int):Int {
		var k = Mem.getPtr(Mem.sym("rt_sig_keys"), 8 * s);
		var n = 0;
		while (Mem.getU8At(k, 0, n) != "_".code)
			n++;
		return n;
	}

	@:hxmc.unsafe(gc) static inline function sigRet(s:Int):Int {
		var k = Mem.getPtr(Mem.sym("rt_sig_keys"), 8 * s);
		return Mem.getU8At(k, 0, sigArgs(s) + 1);
	}

	// calls a closure with boxed arguments (args[0...n], missing ones null)
	@:hxmc.unsafe(gc) static function callBoxed(f:Dynamic, args:Array<Dynamic>, n:Int):Dynamic {
		var s = closureSig(f);
		if (s < 0) Rt.rt_throw(Str.isNull(f) ? "Cannot call null" : "Cannot call a non-function"); // (Eval's for null)
		var want = sigArgs(s);
		if (want > 16) want = 16;
		var buf = Mem.stack(128);
		// (an array of references: its elements copied as they are, missing ones null)
		if (Mem.getI32(Mem.addr(args), 4) == AK_PTR) {
			var d = Mem.getPtr(Mem.addr(args), 8);
			var m = n < want ? n : want;
			for (i in 0...want)
				Mem.setPtr(buf, 8 * i, i < m ? Mem.getPtr(d, 8 * i) : Ptr.nil());
			return Mem.callRef2(Mem.getPtr(Mem.sym("rt_dyncalls"), 8 * s), f, buf);
		}
		// the arguments boxed (reading an Int or Float array boxes) into a
		// reference array first, then copied without a GC point into the
		// frame area the generated dyncall reads (it unboxes them before
		// anything can collect)
		var refs:Array<Dynamic> = [];
		refs.resize(want);
		for (i in 0...(n < want ? n : want))
			refs[i] = args[i];
		if (want > 0) {
			var d = Mem.getPtr(Mem.addr(refs), 8); // (the storage: its elements from 0, Boxes)
			for (i in 0...want)
				Mem.setPtr(buf, 8 * i, Mem.getPtr(d, 8 * i));
		}
		return Mem.callRef2(Mem.getPtr(Mem.sym("rt_dyncalls"), 8 * s), f, buf);
	}

	@:hxmc.unsafe(gc) static function fromBoxed(v:Dynamic, k:Int):I64 {
		return switch k {
			case "i".code:
				var x:Int = v;
				(x : I64) & (((1 : I64) << 32) - 1);
			case "b".code:
				var x:Bool = v;
				x ? 1 : 0;
			case "f".code:
				var x:Float = v;
				var p = Mem.stack(8);
				Mem.setF64(p, 0, x);
				Mem.getI64(p, 0);
			case "l".code:
				var x:I64 = v;
				x;
			case "v".code: 0;
			case _: Mem.addr(v).toI64();
		}
	}

	@:hxmc.export("hx_arrayiter_hasNext") @:hxmc.unsafe static function arrayIterHasNext(it:Dynamic):Bool {
		var p = Mem.addr(it);
		return Mem.getI32(p, 8) < Mem.getI32(Mem.getPtr(p, 0), 0);
	}

	@:hxmc.unsafe(gc) @:hxmc.export("hx_arrayiter_next") static function arrayIterNext(it:Dynamic):Dynamic {
		var p = Mem.addr(it);
		var i = Mem.getI32(p, 8);
		Mem.setI32(p, 8, i + 1);
		return (Mem.getRef(p, 0) : Array<Dynamic>)[i];
	}

	@:hxmc.unsafe(gc) @:hxmc.export("hx_array_iterator") static function arrayIterator(a:Dynamic):Dynamic {
		var it = Mem.alloc(2, T_ARRAYITER, K_OBJ);
		Mem.setRef(Mem.addr(it), 0, a); // it is young
		return it;
	}

	// KeyValueIterable.keyValueIterator() on an Array (Facts: Array's method table)
	@:hxmc.export("hx_array_kv_iterator") static function arrayKvIterator(a:Dynamic):Dynamic
		return new haxe.iterators.ArrayKeyValueIterator<Dynamic>(a);

	// obj.name(args) through a structural type, slow path: the arguments
	// packed in 8-byte words (MemLower.callAnon), the numbers' in `args`,
	// the references and type parameters' words in `refs` (slots the caller
	// pushed: rooted, so what they point to is read where it is after a
	// collection here), the result likewise
	@:hxmc.unsafe(gc) @:hxmc.export("hx_anon_call_slow_r") static function anonCallSlow(o:Dynamic, fid:Int, sig:Int, args:Ptr, refs:Ptr):I64 {
		var n = sigArgs(sig);
		var k = Mem.getPtr(Mem.sym("rt_sig_keys"), 8 * sig);
		var rk = Mem.getU8At(k, 0, n + 1);
		// the arguments boxed into an array: the references first (no GC
		// point while they are copied), then the scalars and words (boxing
		// allocates)
		var boxed:Array<Dynamic> = [];
		boxed.resize(n);
		for (i in 0...n) {
			var c = Mem.getU8At(k, 0, i);
			if (c != "i".code && c != "b".code && c != "f".code && c != "l".code && c != "t".code) boxed[i] = Mem.obj(Mem.getPtr(refs, 8 * i));
		}
		for (i in 0...n) {
			var w = Mem.getI64At(args, 0, i);
			switch Mem.getU8At(k, 0, i) {
				case "i".code:
					boxed[i] = w.toInt();
				case "b".code:
					boxed[i] = w.toInt() != 0;
				case "f".code:
					var p = Mem.stack(8);
					Mem.setI64(p, 0, w);
					boxed[i] = Mem.getF64(p, 0);
				case "l".code:
					boxed[i] = w;
				// (a type parameter's word: a scalar's boxed)
				case "t".code:
					boxed[i] = Tagged.dyn(Mem.getI64At(refs, 0, i));
				case _:
			}
		}
		// (as a call of a Dynamic's field, which this is too, FnLower: a
		// String's or an Array's method, an enum's constructor by name, a
		// Reflect.makeVarArgs function)
		var t = Str.isNull(o) ? 0 : tindex(o);
		var r:Dynamic = t == T_ARRAY || isString(t) ? callBuiltin(o, Names.fidStr(fid), boxed, n) : NOT_BUILTIN;
		if (isNotBuiltin(r)) r = callAny(fieldOf(o, fid), boxed, n);
		return fromBoxed(r, rk);
	}

	// (the slow path as compilers before the rooted slots call it, the
	// references among the numbers: the committed stage0, a previous tool
	// building this one; removable once neither does)
	@:hxmc.unsafe(gc) @:hxmc.export("hx_anon_call_slow") static function anonCallSlowOld(o:Dynamic, fid:Int, sig:Int, args:Ptr):I64
		return anonCallSlow(o, fid, sig, args, args);

	// o's field fid as a Dynamic read gives it (dynGet by field id)
	static function fieldOf(o:Dynamic, fid:Int):Dynamic {
		if (!Str.isNull(o) && tindex(o) == T_TYPEOBJ && tk(ty(described(o))) == TK_ENUM) {
			var i = enumCtorNames(o).indexOf(Names.fidStr(fid));
			if (i >= 0) return single(ty(ctor(ty(described(o)), i))) >= 0 ? enumCreate(o, i, null) : enumCtorFunction(o, i);
		}
		return anonGetSlow(o, fid);
	}

	// f called with the first n of args, as dynCall calls it (its own array)
	static function callAny(f:Dynamic, args:Array<Dynamic>, n:Int):Dynamic {
		f = unadapt(f);
		if (closureSig(f) < 0 && Std.isOfType(f, VarArgs)) return (f : VarArgs).f(args.slice(0, n));
		return callBoxed(f, args, n);
	}

	// ---- Dynamic access

	@:hxmc.unsafe(gc) @:hxmc.export("hx_dyn_get") static function dynGet(o:Dynamic, name:String):Dynamic {
		if (Str.isNull(o)) Rt.rt_throw("Null Access");
		var t = tindex(o);
		if (Str.len(name) == 6 && name == "length") {
			if (isString(t)) return (Str.len(o) : Dynamic);
			if (t == T_ARRAY) return ((o : Array<Dynamic>).length : Dynamic);
			if (isNativeArray(t)) return (arrLength(o) : Dynamic);
		}
		if ((isString(t) || t == T_ARRAY) && isBuiltin(t, name)) return builtinMethod(o, name);
		// (an enum's constructor by name: its value, or a function making one, as on
		// Eval; upstream's TestReflect)
		if (t == T_TYPEOBJ && tk(ty(described(o))) == TK_ENUM) {
			var i = enumCtorNames(o).indexOf(name);
			if (i >= 0) return single(ty(ctor(ty(described(o)), i))) >= 0 ? enumCreate(o, i, null) : enumCtorFunction(o, i);
		}
		return anonGetSlow(o, fid(name));
	}

	// dynGet with the name's id
	static function dynGetF(o:Dynamic, name:String, f:Int):Dynamic {
		if (Str.isNull(o)) Rt.rt_throw("Null Access");
		var t = tindex(o);
		if (isString(t) || t == T_ARRAY || isNativeArray(t) || t == T_TYPEOBJ) return dynGet(o, name);
		return anonGetSlow(o, f);
	}

	// a String's or an Array's method as a value read dynamically (Reflect.field(s,
	// "charAt"): it was null; upstream's Issue6276): a function of any arguments
	// calling it on o (VarArgs, callBuiltin)
	static function isBuiltin(t:Int, name:String):Bool
		return if (isString(t)) switch name {
			case "charAt" | "charCodeAt" | "indexOf" | "lastIndexOf" | "substr" | "substring" | "toLowerCase" | "toUpperCase" | "toString" | "split": true;
			case _: false;
		} else switch name {
			case "join" | "push" | "pop" | "shift" | "copy" | "concat" | "indexOf" | "lastIndexOf" | "contains" | "remove" | "insert" | "unshift" | "reverse" |
				"slice" | "splice" | "toString" | "sort" | "filter" | "map" | "iterator" | "keyValueIterator" | "resize": true;
			case _: false;
		}

	static function builtinMethod(o:Dynamic, name:String):Dynamic
		return new VarArgs(args -> callBuiltin(o, name, args, args.length));

	static function enumCtorFunction(e:Dynamic, i:Int):Dynamic
		return new VarArgs(args -> enumCreate(e, i, args));

	@:hxmc.export("hx_dyn_set") static function dynSet(o:Dynamic, name:String, v:Dynamic):Void
		anonSetSlow(o, fid(name), v);

	// the Dynamic a closure adapts to a function type (Lower.dynAdapter: its
	// capture), else f: called dynamically, it takes every argument, not
	// the function type's (a Reflect.makeVarArgs function typed String ->
	// String and passed on as Dynamic: upstream's Issue12028)
	@:hxmc.kernel static function unadapt(f:Dynamic):Dynamic {
		var t = TypeView.of(f);
		while (t >= T_FIRST && TypeView.kind(t) == TK_CLOSURE && TypeView.tag(t) == TAG_DYN_ADAPTER) {
			f = TypeView.adaptee(f);
			t = TypeView.of(f);
		}
		return f;
	}

	@:hxmc.host("hx_dyn_call") static function dynCall(f:Dynamic, args:Array<Dynamic>):Dynamic {
		f = unadapt(f);
		// (Reflect.makeVarArgs's: the arguments as an array of their own)
		if (closureSig(f) < 0 && Std.isOfType(f, VarArgs)) return (f : VarArgs).f(Str.isNull(args) ? [] : args.copy());
		if (Str.isNull(args)) return callBoxed(f, [], 0);
		// (callBoxed only reads the array: no copy)
		return callBoxed(f, args, args.length);
	}

	// callBuiltin's answer when the name is not a built-in method (a static
	// string: its identity is unique)
	static inline var NOT_BUILTIN = "\x00not a built-in method";

	@:hxmc.unsafe(gc) static inline function isNotBuiltin(r:Dynamic):Bool
		return Mem.addr(r) == Mem.addr(NOT_BUILTIN);

	// a method of the runtime's built-in values (Array, String) called
	// through Dynamic: its result, or NOT_BUILTIN
	static function callBuiltin(o:Dynamic, nm:String, args:Array<Dynamic>, n:Int):Dynamic {
		var t = tindex(o);
		if (t != T_ARRAY && !isString(t)) return NOT_BUILTIN;
		var a0:Dynamic = n > 0 ? args[0] : null, a1:Dynamic = n > 1 ? args[1] : null;
		var r:Dynamic = null;
		if (isString(t)) {
			var s:String = o;
			switch nm {
				case "charAt": r = Str.charAt(s, a0);
				case "charCodeAt": r = Str.charCodeAt(s, a0);
				case "indexOf": r = Str.indexOf(s, a0, a1);
				case "lastIndexOf": r = Str.lastIndexOf(s, a0, a1);
				case "substr": r = Str.substr(s, a0, a1);
				case "substring": r = Str.substring(s, a0, a1);
				case "toLowerCase": r = Str.toLowerCase(s);
				case "toUpperCase": r = Str.toUpperCase(s);
				case "toString": r = s;
				case "split": r = Str.split(s, a0);
				case _: return NOT_BUILTIN;
			}
			return r;
		}
		var a:Array<Dynamic> = o;
		switch nm {
			case "join": r = a.join(a0);
			case "push": r = a.push(a0);
			case "pop": r = a.pop();
			case "shift": r = a.shift();
			case "copy": r = a.copy();
			case "concat": r = a.concat(a0);
			case "indexOf": r = a.indexOf(a0, a1);
			case "lastIndexOf": r = a.lastIndexOf(a0, a1);
			case "contains": r = a.contains(a0);
			case "remove": r = a.remove(a0);
			case "insert": a.insert(a0, a1);
			case "unshift": a.unshift(a0);
			case "reverse": a.reverse();
			case "slice": r = a.slice(a0, a1);
			case "splice": r = a.splice(a0, a1);
			case "toString": r = a.toString();
			case "sort": a.sort(a0);
			case "filter": r = a.filter(a0);
			case "map": r = a.map(a0);
			case "iterator": r = arrayIterator(a);
			case "keyValueIterator": r = arrayKvIterator(a);
			case "resize": a.resize(a0);
			case _: return NOT_BUILTIN;
		}
		return r;
	}

	@:hxmc.export("hx_dyn_call_field") static function dynCallField(o:Dynamic, name:String, args:Array<Dynamic>):Dynamic {
		var t = Str.isNull(o) ? 0 : tindex(o);
		if ((t == T_ARRAY || isString(t)) && Str.len(name) < 30) {
			var a = Str.isNull(args) ? [] : args.copy();
			var r = callBuiltin(o, name, a, a.length);
			if (!isNotBuiltin(r)) return r;
		}
		var f = dynGet(o, name);
		return dynCall(f, args);
	}

	// by field id (a literal name: no interning at run time)
	@:hxmc.host("hx_dyn_get_fid") static function dynGetFid(o:Dynamic, fid:Int):Dynamic
		return anonGetSlow(o, fid);

	@:hxmc.host("hx_dyn_set_fid") static function dynSetFid(o:Dynamic, fid:Int, v:Dynamic):Void
		anonSetSlow(o, fid, v);

	@:hxmc.host("hx_dyn_call_field_fid") static function dynCallFieldFid(o:Dynamic, fid:Int, args:Array<Dynamic>):Dynamic {
		var t = Str.isNull(o) ? 0 : tindex(o);
		if (t == T_ARRAY || isString(t)) {
			var a = Str.isNull(args) ? [] : args.copy();
			var r = callBuiltin(o, Names.fidStr(fid), a, a.length);
			if (!isNotBuiltin(r)) return r;
		}
		var f = anonGetSlow(o, fid);
		return dynCall(f, args);
	}

	// a NativeArray's index out of bounds by Dynamic access: as -D
	// hxmc.native-array-outofbounds says for typed access (FnLower.nativeRead;
	// silent: the default of the storage's kind), an error when it is not
	// defined; null throws "Null Access", as Eval and a typed access do (another
	// value that is not an array reads null)
	@:hxmc.host("hx_dyn_aget") static function dynAget(a:Dynamic, i:Int):Dynamic {
		if (Str.isNull(a)) Rt.rt_throw("Null Access");
		if (isNativeArray(tindex(a))) {
			var n = arrLength(a);
			if (!Mem.ult(i, n)) {
				#if hxmc.checked
				throw NArray.outOfBounds(i, n, null, 0, null, null);
				#elseif (hxmc.native_array_outofbounds == "silent")
				return NArray.defaultOf(a);
				#elseif (hxmc.native_array_outofbounds == "throws")
				throw NArray.outOfBounds(i, n, null, 0, null, null);
				#else
				Rt.rt_throw("Invalid NativeArray index");
				#end
			}
			return NArray.get(a, i);
		}
		if (tindex(a) != T_ARRAY) return null;
		return (a : Array<Dynamic>)[i];
	}

	@:hxmc.host("hx_dyn_aset") static function dynAset(a:Dynamic, i:Int, v:Dynamic):Void {
		if (Str.isNull(a)) Rt.rt_throw("Null Access");
		if (isNativeArray(tindex(a))) {
			var n = arrLength(a);
			if (!Mem.ult(i, n)) {
				#if hxmc.checked
				throw NArray.outOfBounds(i, n, null, 0, null, null);
				#elseif (hxmc.native_array_outofbounds == "silent")
				return;
				#elseif (hxmc.native_array_outofbounds == "throws")
				throw NArray.outOfBounds(i, n, null, 0, null, null);
				#else
				Rt.rt_throw("Invalid NativeArray index");
				#end
			}
			NArray.set(a, i, v);
			return;
		}
		if (tindex(a) != T_ARRAY) Rt.rt_throw("Invalid array access");
		var arr:Array<Dynamic> = a;
		arr[i] = v;
	}

	// ---- equality, comparison, arithmetic

	// (null: T_NONE, no box's)
	static inline function isNum(v:Dynamic):Bool {
		var t = TypeView.of(v);
		return t == T_BOXINT || t == T_BOXFLOAT;
	}

	static inline function isI64(v:Dynamic):Bool {
		var t = TypeView.of(v);
		return t == T_BOXI64 || t == T_BOXINT;
	}

	@:hxmc.kernel public static function isInt64(v:Dynamic):Bool
		return TypeView.of(v) == T_BOXI64;

	@:hxmc.host("hx_dyn_eq") @:hxmc.kernel static function dynEq(a:Dynamic, b:Dynamic):Bool {
		if (TypeView.same(a, b)) return true;
		var ta = TypeView.of(a), tb = TypeView.of(b);
		if (ta == T_NONE || tb == T_NONE) return false;
		// (the common cases first: two boxes of one kind)
		if (ta == tb) {
			if (ta == T_BOXFLOAT) return TypeView.float(a) == TypeView.float(b);
			if (ta == T_BOXINT || ta == T_BOXBOOL) return TypeView.int(a) == TypeView.int(b);
			if (isString(ta)) return Str.eqSlow(TypeView.string(a), TypeView.string(b));
		}
		// (two of the program's types, neither a closure: the boxes, strings and
		// type objects below are the runtime's types, below T_FIRST)
		if (ta >= T_FIRST && tb >= T_FIRST) {
			var ka = TypeView.kind(ta), kb = TypeView.kind(tb);
			if (ka != TK_CLOSURE && ka != TK_BOUND && kb != TK_CLOSURE && kb != TK_BOUND) return false;
		}
		if ((ta == T_BOXI64 || tb == T_BOXI64) && isI64(a) && isI64(b)) return unboxI64(a) == unboxI64(b);
		if (isNum(a) && isNum(b)) return unboxFloat(a) == unboxFloat(b);
		if (ta == T_BOXBOOL && tb == T_BOXBOOL) return TypeView.int(a) == TypeView.int(b);
		if (isString(ta) && isString(tb)) return Str.eqSlow(TypeView.string(a), TypeView.string(b));
		if (ta == T_TYPEOBJ && tb == T_TYPEOBJ) return TypeView.described(a) == TypeView.described(b);
		// (two closures of one method and object: equal, as on Eval and hl)
		if (ta == tb && ta >= T_FIRST && (TypeView.kind(ta) == TK_BOUND || isMethodClosure(ta))) return compareMethods(a, b);
		if (isAdapter(a) || isAdapter(b)) return compareMethods(a, b);
		return false;
	}

	// the unboxings (no GC point)
	@:hxmc.kernel static function unboxI64(v:Dynamic):I64
		return switch (TypeView.of(v) : Int) {
			case T_BOXINT | T_BOXBOOL: (TypeView.int(v) : I64);
			case T_BOXFLOAT: f2l(TypeView.float(v));
			case T_BOXI64: TypeView.i64(v);
			case _: 0;
		}

	static inline function f2l(f:Float):I64 {
		// (the conversion of the language: NaN 0, saturating)
		var x:I64 = cast f;
		return x;
	}

	@:hxmc.kernel static function unboxFloat(v:Dynamic):Float
		return switch (TypeView.of(v) : Int) {
			case T_BOXINT | T_BOXBOOL: TypeView.int(v);
			case T_BOXFLOAT: TypeView.float(v);
			case T_BOXI64:
				var x:Float = cast TypeView.i64(v);
				x;
			case _: 0;
		}

	@:hxmc.host("hx_dyn_cmp") @:hxmc.kernel static function dynCmp(a:Dynamic, b:Dynamic):Int {
		var ta = TypeView.of(a), tb = TypeView.of(b);
		if ((ta == T_BOXI64 || tb == T_BOXI64) && isI64(a) && isI64(b)) {
			var x = unboxI64(a), y = unboxI64(b);
			return x < y ? -1 : x > y ? 1 : 0;
		}
		if (isNum(a) && isNum(b)) {
			var x = unboxFloat(a), y = unboxFloat(b);
			return x < y ? -1 : x > y ? 1 : 0;
		}
		if (isString(ta) && isString(tb)) return Str.cmp(TypeView.string(a), TypeView.string(b));
		if (TypeView.same(a, b)) return 0;
		// two dates: by time, as JavaScript's `a == b ? 0 : a > b ? 1 : -1`
		// (Eval: -1 but for the same date)
		if (ta == T_DATE && tb == T_DATE) return TypeView.date(a) > TypeView.date(b) ? 1 : -1;
		return ta == T_NONE ? -1 : 1;
	}

	@:hxmc.kernel public static function compare(a:Dynamic, b:Dynamic):Int
		return dynCmp(a, b);

	// a op b on Dynamic values (FnLower.opCode: 0 + 1 - 2 * 3 / 4 % 5 & 6 | 7 ^ 8 << 9 >> 10 >>>)
	@:hxmc.host("hx_dyn_op") static function dynOp(op:Int, a:Dynamic, b:Dynamic):Dynamic {
		if (op == 0 && ((!Str.isNull(a) && isString(tindex(a))) || (!Str.isNull(b) && isString(tindex(b)))))
			return Str.concat(stdString(a), stdString(b));
		var ints = !Str.isNull(a) && !Str.isNull(b) && tindex(a) != T_BOXFLOAT && tindex(b) != T_BOXFLOAT;
		if (op >= 5 || (ints && op != 3)) {
			var x:Int = a, y:Int = b;
			var r = switch op {
				case 0: x + y;
				case 1: x - y;
				case 2: x * y;
				case 4: x % y;
				case 5: x & y;
				case 6: x | y;
				case 7: x ^ y;
				case 8: x << y;
				case 9: x >> y;
				case 10: x >>> y;
				case _: 0;
			}
			return (r : Dynamic);
		}
		var x:Float = a, y:Float = b;
		var r = switch op {
			case 0: x + y;
			case 1: x - y;
			case 2: x * y;
			case 3: x / y;
			case 4: x % y;
			case _: 0.0;
		}
		return (r : Dynamic);
	}

	// ---- type tests

	// (T_NONE: no class's super type)
	@:hxmc.kernel static function classExtends(t:TypeIndex, c:TypeIndex):Bool {
		while (t != T_NONE) {
			if (t == c) return true;
			t = TypeView.sup(t);
		}
		return false;
	}

	@:hxmc.kernel static function implementsIface(t:TypeIndex, i:TypeIndex):Bool {
		var s = TypeView.ifaces(t);
		for (k in 0...s.length)
			if (s[k] == i) return true;
		return false;
	}

	@:hxmc.host("hx_is") @:hxmc.kernel static function isOf(v:Dynamic, type:Dynamic):Bool {
		// (the tests first: the views' own then fold, Opt)
		if (v == null || type == null || TypeView.of(type) != T_TYPEOBJ) return false;
		var t = TypeView.of(v), c = TypeView.described(type);
		switch (c : Int) {
			case T_NONE:
				return true; // Dynamic
			case T_BOXINT:
				if (t == T_BOXINT) return true;
				if (t != T_BOXFLOAT) return false;
				var f = TypeView.float(v);
				return f == Math.ffloor(f) && Math.abs(f) < 2147483648.0;
			case T_BOXFLOAT:
				return t == T_BOXINT || t == T_BOXFLOAT;
			case T_NATIVE_ARRAY:
				return isNativeArray(t);
			case T_BOXBOOL | T_STRING | T_ARRAY | T_DATE:
				if (t == T_STRING1) return c == T_STRING;
				return t == c;
			case _:
		}
		if (c >= T_FIRST) {
			var ct = TypeView.kind(c);
			if (ct == TK_CLASS) return t >= T_FIRST && TypeView.kind(t) == TK_CLASS && classExtends(t, c);
			if (ct == TK_INTERFACE) return t >= T_FIRST && TypeView.kind(t) == TK_CLASS && implementsIface(t, c);
			if (ct == TK_ENUM) return t >= T_FIRST && TypeView.kind(t) == TK_CTOR && TypeView.sup(t) == c;
		}
		return false;
	}

	@:hxmc.host("hx_cast") static function cast_(v:Dynamic, type:Dynamic):Dynamic {
		if (Str.isNull(v) || isOf(v, type)) return v;
		Rt.rt_throw("Class cast error");
		return null;
	}

	@:hxmc.host("Std_isOfType") @:hxmc.kernel static function isOfType(v:Dynamic, t:Dynamic):Bool
		return isOf(v, t);

	// Std.isOfType(v, Class) (kind 0: a type object, not an enum's), (v, Enum) (1)
	@:hxmc.host("hx_is_typeobj") @:hxmc.kernel static function isTypeObject(v:Dynamic, kind:Int):Bool {
		if (TypeView.of(v) != T_TYPEOBJ) return false;
		var d = TypeView.described(v);
		var enum_ = d >= T_FIRST && TypeView.kind(d) == TK_ENUM;
		return kind == 1 ? enum_ : !enum_;
	}

	@:hxmc.host("Std_downcast") @:hxmc.kernel static function downcast(v:Dynamic, t:Dynamic):Dynamic
		return isOf(v, t) ? v : null;

	// ---- Std.string

	@:hxmc.host("Std_string") static function std(v:Dynamic):String
		return stdString(v);

	static var fidToString = 0; // fid of "toString" + 1 (0: not looked up yet; -1 + 1: not a field name)

	@:hxmc.host("hx_std_string") static function stdString(v:Dynamic):String {
		// (macro: the macro context's copy, which macro code may inline)
		// (and code that runs as Eval's: interpreted, or a Mir host's, EvalCompat)
		#if (hxmc.interp || macro)
		if (EvalCompat.on) return EvalCompat.string(v, 0);
		#else
		if (Mem.mirHost() == 1) {
			if (EvalCompat.on) return EvalCompat.string(v, 0);
		}
		#end
		return str(v, 0);
	}

	// (depth: of the arrays, enum values and structures v is in; one deeper
	// than PRINT_DEPTH prints as <...>, as Eval and JavaScript print it:
	// a structure that contains itself ends; a toString starts again at 0)
	static inline var PRINT_DEPTH = 5;

	@:hxmc.unsafe(gc) static function str(v:Dynamic, depth:Int):String {
		if (Str.isNull(v)) return "null";
		var t = tindex(v);
		var p = Mem.addr(v);
		switch t {
			case T_STRING | T_STRING1:
				return v;
			case T_BOXINT:
				return Str.ofInt(Mem.getI32(p, 0));
			case T_BOXFLOAT:
				return Str.ofFloat(Mem.getF64(p, 0));
			case T_BOXI64:
				return Str.ofI64(Mem.getI64(p, 0));
			case T_BOXBOOL:
				return Mem.getI32(p, 0) != 0 ? "true" : "false";
			case T_TYPEOBJ:
				return Str.ofAscii(name(ty(described(v))));
			case T_DATE:
				// (its toString: set when a date was first made)
				return Date.printer(v);
			case T_ARRAY:
				if (depth > PRINT_DEPTH) return "<...>";
				var a:Array<Dynamic> = v;
				var b = new StringBuf();
				b.addChar("[".code);
				var i = 0;
				while (i < a.length) {
					if (i > 0) b.addChar(",".code);
					b.add(str(a[i], depth + 1));
					i++;
				}
				b.addChar("]".code);
				return b.toString();
			#if (hxmc.target != "wasm32-wasi")
			case T_NATIVE:
				// (an id's box: its description)
				var d = ObjCExceptions.description(v);
				if (d != null) return d;
			#end
			case _:
		}
		var ty = ty(t);
		if (t < T_FIRST) return Str.ofAscii(name(ty));
		switch tk(ty) {
			case TK_CTOR:
				// Name(p1,p2)
				if (depth > PRINT_DEPTH) return "<...>";
				var b = new StringBuf();
				b.add(Str.ofAscii(name(ty)));
				var np = nfields(ty);
				if (np > 0) {
					b.addChar("(".code);
					for (i in 0...np) {
						if (i > 0) b.addChar(",".code);
						b.add(str(ctorValue(v, ty, i), depth + 1));
					}
					b.addChar(")".code);
				}
				return b.toString();
			case TK_CLASS:
				if (fidToString == 0) fidToString = fidFind("toString") + 1;
				var f = fidToString - 1;
				if (f >= 0) {
					var m = findMethod(ty, f);
					if (!m.isNull()) return Mem.callRef1(mFn(m), v);
				}
				return Str.ofAscii(name(ty));
			case TK_ANON:
				if (depth > PRINT_DEPTH) return "<...>";
				// (a toString field: called, as Eval and hl do; upstream's TestMisc)
				if (fidToString == 0) fidToString = fidFind("toString") + 1;
				var f = fidToString - 1;
				if (f >= 0 && (!findField(ty, f).isNull() || overflowFind(v, f) >= 0)) {
					var m = anonGetSlow(v, f);
					if (closureSig(m) >= 0) return stdString(dynCall(m, []));
				}
				return anonToString(v, depth);
			case TK_CLOSURE | TK_BOUND:
				return "<function>";
			case _:
				return Str.ofAscii(name(ty));
		}
	}

	// an enum constructor's argument i, boxed
	@:hxmc.unsafe(gc) static function ctorValue(v:Dynamic, ty:Ptr, i:Int):Dynamic {
		var k = "p".code, s = i;
		for (f in 0...nfields(ty))
			if (ctorArg(field(ty, f)) == i) {
				k = fKind(field(ty, f));
				s = fSlot(field(ty, f));
			}
		return switch k {
			case "i".code: (Mem.getI32(Mem.addr(v), 4 * s) : Dynamic);
			case "b".code: (Mem.getI32(Mem.addr(v), 4 * s) != 0 : Dynamic);
			case "f".code: (Mem.getF64(Mem.addr(v), 8 * s) : Dynamic);
			case "t".code: Tagged.dyn(Mem.getI64(Mem.addr(v), 8 * s));
			// (a compressed reference, @:hxmc.compact: s is its 4-byte index)
			case "c".code: Mem.obj(GcCore.getC(Mem.addr(v), s));
			case _: Mem.getRef(Mem.addr(v), 8 * s);
		}
	}

	// { a : 1, b : 2 }: the structure's own fields (its layout's, by name),
	// then those added at run time (slot 0, in the order they were added):
	// Reflect.fields' order
	@:hxmc.unsafe(gc) static function anonToString(o:Dynamic, depth:Int):String {
		var ty = ty(tindex(o));
		var b = new StringBuf();
		b.addChar("{".code);
		var n = nfields(ty);
		for (i in 0...n) {
			b.add(i == 0 ? " " : ", ");
			var f = field(ty, i);
			b.add(Names.fidStr(fFid(f)));
			b.add(" : ");
			f = field(ty, i);
			b.add(str(boxSlot(o, fSlot(f), fKind(f)), depth + 1));
		}
		// (read again after each value printed: printing allocates, and a
		// toString may add fields)
		var i = 0;
		while (!Str.isNull(Mem.getRef(Mem.addr(o), 0)) && i + 1 < nslots(Mem.getRef(Mem.addr(o), 0))
			&& !Str.isNull(Mem.getRefAt(Mem.addr(Mem.getRef(Mem.addr(o), 0)), 0, i))) {
			b.add(n++ == 0 ? " " : ", ");
			var k:Int = Mem.getRefAt(Mem.addr(Mem.getRef(Mem.addr(o), 0)), 0, i);
			b.add(Names.fidStr(k));
			b.add(" : ");
			b.add(str(Mem.getRefAt(Mem.addr(Mem.getRef(Mem.addr(o), 0)), 0, i + 1), depth + 1));
			i += 2;
		}
		b.add(n > 0 ? " }" : "}");
		return b.toString();
	}

	// ---- hxmc.Native: reflection

	// identity hash in the header's top 16 bits, set once (a CAS: another
	// thread may set it at the same time; the collector only runs with every
	// thread stopped). The seed is thread-local.
	@:hxmc.threadLocal static var hashSeed:Int;

	// the running thread's id (hxmc.NativeThread.current, without typing the threads' API)
	@:hxmc.unsafe static inline function threadId():Int
		return #if (hxmc.target == "wasm32-wasi") hxmc.rt.wasm.Threads.current() #else Threads.current() #end;

	// (Types: a record's 32 bits at -4; a string's content hash; an array has
	// none (Vectors, Bytes as keys through Dynamic: its type and length, which
	// never change, all such keys of a length colliding))
	@:hxmc.unsafe public static function objHash(o:Dynamic):Int {
		if (Str.isNull(o)) return 0;
		var t = tindex(o);
		if (isString(t)) return Str.hash(o) * (0x9E3779B1 : Int);
		if (isArray(t)) return (arrLength(o) * 31 + t) * (0x9E3779B1 : Int);
		// (a header constructor's value: its argument is where the hash would
		// be; its type and its argument's value, or that reference's hash,
		// which never change; a chain of them in a loop)
		if (headerArg(ty(t))) {
			var h = 0, x:Dynamic = o;
			while (true) {
				t = tindex(x);
				h = h * 31 + t;
				if (fKind(field(ty(t), 0)) != "c".code) return (h * 31 + Mem.getI32(Mem.addr(x), -4)) * (0x9E3779B1 : Int);
				x = Mem.obj(GcCore.getC(Mem.addr(x), -1));
				if (Str.isNull(x) || !headerArg(ty(tindex(x)))) break;
			}
			return (h * 31 + objHash(x)) * (0x9E3779B1 : Int);
		}
		var hp = Mem.addr(o).add(-8);
		var h = Mem.getI32(hp, 4);
		if (h == 0) {
			var seed = hashSeed;
			if (seed == 0) seed = 0x9E37 + 0x10000 * (threadId() - 1); // the main thread's sequence is the single-threaded one
			seed = seed * 1103515245 + 12345;
			hashSeed = seed;
			h = seed ^ (seed >>> 16);
			if (h == 0) h = 1;
			var old = Atomic.load64(hp);
			while ((old >>> 32).toInt() == 0) {
				var seen = Atomic.cas64(hp, old, old | ((h : I64) << 32));
				if (seen == old) break;
				old = seen;
			}
			var got = (old >>> 32).toInt();
			if (got != 0) h = got;
		}
		return h * (0x9E3779B1 : Int);
	}

	@:hxmc.kernel public static function refEq(a:Dynamic, b:Dynamic):Bool
		return TypeView.same(a, b);

	// whether v is an Int's box, a Float's, a Bool's: exactly that kind (a
	// Float of an integer's value is not an Int, as Std.isOfType has it),
	// tested inline (interpreters keeping their numbers as Dynamic)
	public static inline function isIntBox(v:Dynamic):Bool
		return !Repr.isNull(v) && Types.tindex(v) == T_BOXINT;

	public static inline function isFloatBox(v:Dynamic):Bool
		return !Repr.isNull(v) && Types.tindex(v) == T_BOXFLOAT;

	public static inline function isBoolBox(v:Dynamic):Bool
		return !Repr.isNull(v) && Types.tindex(v) == T_BOXBOOL;

	// whether v is NativeArray storage of references (a Vector<Dynamic> made
	// by typed code; not a NativeArray of an erased type parameter's)
	public static inline function isRefArray(v:Dynamic):Bool
		return !Repr.isNull(v) && Types.tindex(v) == T_NATIVE_ARRAY;

	// 0 null, 1 Int, 2 Float, 3 Bool, 4 anonymous object, 5 function, 6 class
	// instance, 7 enum value, 8 String, 9 Array, 10 a type object, 11 other
	@:hxmc.kernel public static function typeKind(v:Dynamic):Int {
		var t = TypeView.of(v);
		switch (t : Int) {
			case T_NONE:
				return 0;
			case T_BOXINT:
				return 1;
			case T_BOXFLOAT:
				return 2;
			case T_BOXBOOL:
				return 3;
			case T_BOXI64:
				return 12;
			case T_STRING | T_STRING1:
				return 8;
			case T_ARRAY:
				return 9;
			case T_DATE:
				return 6;
			case T_TYPEOBJ:
				return 10;
			case _:
		}
		if (t < T_FIRST) return 11;
		return switch TypeView.kind(t) {
			case TK_ANON: 4;
			case TK_CLOSURE | TK_BOUND: 5;
			case TK_CLASS: 6;
			case TK_CTOR: 7;
			case _: 11;
		}
	}

	@:hxmc.kernel public static function getClass(v:Dynamic):Dynamic {
		var t = TypeView.of(v);
		// (a Bytes is an instance of its class: upstream's TestSerialize)
		if (isString(t)) return TypeView.typeObj(TypeView.runtime(T_STRING));
		if (t == T_ARRAY || t == T_DATE) return TypeView.typeObj(t);
		if (t >= T_FIRST && TypeView.kind(t) == TK_CLASS) return TypeView.typeObj(t);
		return null;
	}

	@:hxmc.kernel public static function getEnum(v:Dynamic):Dynamic {
		var t = TypeView.of(v);
		if (t >= T_FIRST && TypeView.kind(t) == TK_CTOR) return TypeView.typeObj(TypeView.sup(t));
		return null;
	}

	@:hxmc.unsafe public static function superClass(c:Dynamic):Dynamic {
		var t = ty(described(c));
		var s = sup(t);
		// (not the root every class extends, which has no superclass: Type.getSuperClass
		// of a class without one is null; upstream's TestType)
		return s >= 0 && tk(t) == TK_CLASS && sup(ty(s)) >= 0 ? typeObj(s) : null;
	}

	@:hxmc.unsafe(gc) public static function typeName(t:Dynamic):String
		return Str.ofAscii(name(ty(described(t))));

	@:hxmc.unsafe(gc) public static function resolveType(n:String):Dynamic {
		var c = Str.toUtf8(n);
		var r:Dynamic = null;
		var nt = Mem.getI32(Mem.sym("rt_ntypes"), 0);
		for (t in T_FIRST...nt) {
			var k = tk(ty(t));
			if ((k == TK_CLASS || k == TK_INTERFACE || k == TK_ENUM) && LibC.strcmp(name(ty(t)), c) == 0) {
				r = typeObj(t);
				break;
			}
		}
		LibC.free(c);
		if (Str.isNull(r) && n == "String") r = typeObj(T_STRING);
		if (Str.isNull(r) && n == "Date") r = typeObj(T_DATE);
		if (Str.isNull(r) && n == "Math") r = typeObj(T_MATH);
		if (Str.isNull(r) && n == "Array") r = typeObj(T_ARRAY);
		return r;
	}

	@:hxmc.unsafe(gc) public static function createEmpty(c:Dynamic):Dynamic {
		var t = described(c);
		// (a date: of time 0, as Eval's, made as every date is: Date.printer)
		if (t == T_DATE) return Date.of(0);
		var n = slotCount(ty(t));
		return Mem.alloc(n > 0 ? n : 1, t, K_OBJ);
	}

	// Type.createInstance: a new instance, the constructor its class's entry
	// names called with the arguments (Types.maker: those missing null,
	// numbers and Bools with default values given them when null, as on
	// Eval); a String's is the String it is given, an Array's an empty one,
	// as on Eval
	@:hxmc.unsafe(gc) public static function createInstance(c:Dynamic, args:Array<Dynamic>):Dynamic {
		if (Str.isNull(c)) Rt.rt_throw("Null Access");
		if (tindex(c) != T_TYPEOBJ) Rt.rt_throw("Type.createInstance: not a class");
		var t = described(c);
		if (t == T_STRING) return Str.isNull(args) || args.length == 0 ? null : args[0];
		if (t == T_ARRAY) return new Array<Dynamic>();
		// (an extern class's value is T_NONE's: the runtime implements it, its constructor is not in the tables)
		if (t == T_NONE) Rt.rt_throw("Type.createInstance: not a class of the program (an extern class, which the runtime implements)");
		if (t < T_FIRST || tk(ty(t)) != TK_CLASS) Rt.rt_throw("Type.createInstance: " + typeName(c) + " is not a class");
		var k = maker(ty(t));
		// (Eval's message, a failure of the compiler there)
		if (k == 1) Rt.rt_throw("Instance constructor not found: " + typeName(c));
		if (k == 0) Rt.rt_throw("Type.createInstance: the constructor of " + typeName(c) + " was left out (no live code has the class's value)");
		var o = createEmpty(c);
		dynCall(bound(o, makerFn(ty(t)), k - 2), args);
		return o;
	}

	@:hxmc.unsafe(gc) public static function enumCtorNames(e:Dynamic):Array<String> {
		var t = described(e);
		var ty = ty(t);
		if (tk(ty) != TK_ENUM) return null;
		var a:Array<String> = [];
		for (i in 0...tag(ty))
			a.push(Str.ofAscii(name(Types.ty(ctor(Types.ty(t), i)))));
		return a;
	}

	// the position of an enum constructor's argument: a packed constructor's
	// (@:hxmc.compact, hxmc.ir.Facts) is in the byte after the kind, + 1;
	// else its slot (no packing)
	@:hxmc.unsafe(gc) static inline function ctorArg(f:Ptr):Int {
		var k = fKind(f), a = Mem.getU8(f, 9);
		return a != 0 ? a - 1 : k == "i".code || k == "b".code ? fSlot(f) >> 1 : fSlot(f);
	}

	@:hxmc.unsafe(gc) public static function enumCreate(e:Dynamic, index:Int, params:Array<Dynamic>):Dynamic {
		var t = described(e);
		if (tk(ty(t)) != TK_ENUM || index < 0 || index >= tag(ty(t))) Rt.rt_throw("Invalid enum constructor");
		var ct = ctor(ty(t), index);
		// (its own value: `==` to the constructor)
		var g = single(ty(ct));
		// (the arguments the constructor takes, as hl and Eval check them: upstream's TestReflect)
		if ((Str.isNull(params) ? 0 : params.length) != (g >= 0 ? 0 : nfields(ty(ct)))) Rt.rt_throw("Invalid number of constructor arguments");
		if (g >= 0) return Mem.getRef(globalSlot(g), 0);
		var n = slotCount(ty(ct));
		// (a header constructor's: no slot, Types.headerArg)
		var o = Mem.alloc(n > 0 || headerArg(ty(ct)) ? n : 1, ct, K_OBJ);
		for (i in 0...nfields(ty(ct))) {
			var f = field(ty(ct), i);
			var v:Dynamic = Str.isNull(params) ? null : params[ctorArg(f)];
			f = field(ty(ct), i);
			storeSlot(o, fSlot(f), fKind(f), v);
		}
		return o;
	}

	@:hxmc.kernel public static function enumIndex(v:Dynamic):Int
		return TypeView.enumIndex(v);

	@:hxmc.unsafe(gc) public static function enumCtorName(v:Dynamic):String
		return Str.ofAscii(name(ty(tindex(v))));

	@:hxmc.unsafe(gc) public static function enumParams(v:Dynamic):Array<Dynamic> {
		var t = tindex(v);
		var a:Array<Dynamic> = [];
		a.resize(nfields(ty(t)));
		for (i in 0...nfields(ty(t))) {
			var f = field(ty(t), i);
			var b = boxSlot(v, fSlot(f), fKind(f));
			a[ctorArg(field(ty(t), i))] = b;
		}
		return a;
	}

	@:hxmc.unsafe(gc) public static function enumEq(a:Dynamic, b:Dynamic):Bool {
		if (Mem.addr(a) == Mem.addr(b)) return true;
		if (Str.isNull(a) || Str.isNull(b) || tindex(a) != tindex(b)) return false;
		var ty = ty(tindex(a));
		if (tk(ty) != TK_CTOR) return false;
		for (i in 0...nfields(ty)) {
			var f = field(ty, i);
			var s = fSlot(f);
			var pa = Mem.addr(a), pb = Mem.addr(b);
			switch fKind(f) {
				case "i".code | "b".code:
					if (Mem.getI32(pa, 4 * s) != Mem.getI32(pb, 4 * s)) return false;
				case "f".code:
					if (Mem.getF64(pa, 8 * s) != Mem.getF64(pb, 8 * s)) return false;
				case "l".code:
					if (Mem.getI64(pa, 8 * s) != Mem.getI64(pb, 8 * s)) return false;
				// (a type parameter's words: a scalar's compared as a number,
				// two references as below)
				case "t".code if (Tagged.isScalar(Mem.getI64(pa, 8 * s)) || Tagged.isScalar(Mem.getI64(pb, 8 * s))):
					if (!Tagged.eq(Mem.getI64(pa, 8 * s), Mem.getI64(pb, 8 * s))) return false;
				case k:
					// (a compressed reference, @:hxmc.compact: s is its 4-byte index)
					var x:Dynamic = k == "c".code ? Mem.obj(GcCore.getC(pa, s)) : Mem.getRef(pa, 8 * s),
						y:Dynamic = k == "c".code ? Mem.obj(GcCore.getC(pb, s)) : Mem.getRef(pb, 8 * s);
					if (Mem.addr(x) == Mem.addr(y)) continue;
					if (!Str.isNull(x) && !Str.isNull(y) && tindex(x) >= T_FIRST && tk(Types.ty(tindex(x))) == TK_CTOR) {
						if (!enumEq(x, y)) return false;
					} else if (!dynEq(x, y)) return false;
			}
		}
		return true;
	}

	@:hxmc.unsafe(gc) static function namesArray(t:Int, withMethods:Bool):Array<String> {
		var a:Array<String> = [];
		for (i in 0...nfields(ty(t)))
			a.push(Names.fidStr(fFid(field(ty(t), i))));
		if (withMethods)
			for (i in 0...nmethods(ty(t)))
				a.push(Names.fidStr(mFid(method(ty(t), i))));
		return a;
	}

	public static function instanceFields(c:Dynamic):Array<String>
		return namesArray(described(c), true);

	// the statics a class value reaches (Type.getClassFields), in their order
	// (each entry's rank: hxmc.ir.Lower.reflectStatics)
	@:hxmc.unsafe(gc) public static function classFields(c:Dynamic):Array<String> {
		var a:Array<String> = [];
		if (Str.isNull(c) || tindex(c) != T_TYPEOBJ) return a;
		var n = nstatics(ty(described(c)));
		a.resize(n);
		for (i in 0...n) {
			var s = stat(ty(described(c)), i);
			a[Mem.getI32(s, 12)] = Names.fidStr(Mem.getI32(s, 0));
		}
		return a;
	}

	@:hxmc.unsafe(gc) public static function fields(o:Dynamic):Array<String> {
		if (Str.isNull(o)) return [];
		// (a class value's: its statics, as Eval has them)
		if (tindex(o) == T_TYPEOBJ) return classFields(o);
		if (tindex(o) < T_FIRST) return [];
		var t = tindex(o);
		var a = namesArray(t, false);
		if (tk(ty(t)) == TK_ANON && !Str.isNull(Mem.getRef(Mem.addr(o), 0))) {
			var i = 0;
			while (i + 1 < nslots(Mem.getRef(Mem.addr(o), 0))) {
				var ov = Mem.getRef(Mem.addr(o), 0);
				if (Str.isNull(Mem.getRefAt(Mem.addr(ov), 0, i))) break; // (overflowSet's room)
				var k:Int = Mem.getRefAt(Mem.addr(ov), 0, i);
				a.push(Names.fidStr(k));
				i += 2;
			}
		}
		return a;
	}

	@:hxmc.unsafe(gc) public static function hasField(o:Dynamic, name:String):Bool {
		if (Str.isNull(o)) return false;
		// (a class value: its own statics, not its superclasses')
		if (tindex(o) == T_TYPEOBJ) return !findStatic(o, fid(name)).isNull();
		if (tindex(o) < T_FIRST) return false;
		var f = fid(name);
		if (!findField(ty(tindex(o)), f).isNull()) return true;
		return overflowFind(o, f) >= 0;
	}

	public static function getField(o:Dynamic, name:String):Dynamic {
		if (Str.isNull(o)) return null;
		var t = tindex(o);
		if (t < T_FIRST && !isString(t) && t != T_ARRAY && t != T_TYPEOBJ) return null;
		return dynGet(o, name);
	}

	public static function setField(o:Dynamic, name:String, v:Dynamic):Void
		dynSet(o, name, v);

	// Reflect.getProperty: o's getter get_<name> called when it has one,
	// else the field (Reach keeps the methods of both names: a method sink
	// of name and of "get_" + name); the getter's name made once per name
	// (accessorFid), not on each call
	public static function getProperty(o:Dynamic, name:String):Dynamic {
		if (Str.isNull(o)) return null;
		var t = tindex(o);
		if (t < T_FIRST && !isString(t) && t != T_ARRAY && t != T_TYPEOBJ) return null;
		var f = fid(name);
		var a = accessorFid(f, false);
		if (a >= 0) {
			var g = anonGetSlow(o, a);
			if (g != null && Reflect.isFunction(g)) return dynCall(g, []);
		}
		return dynGetF(o, name, f);
	}

	// Reflect.setProperty: o's setter set_<name> called when it has one, else
	// the field set
	public static function setProperty(o:Dynamic, name:String, v:Dynamic):Void {
		var f = fid(name);
		if (!Str.isNull(o)) {
			var t = tindex(o);
			if (t >= T_FIRST || isString(t) || t == T_ARRAY || t == T_TYPEOBJ) {
				var a = accessorFid(f, true);
				if (a >= 0) {
					var g = anonGetSlow(o, a);
					if (g != null && Reflect.isFunction(g)) {
						dynCall(g, [v]);
						return;
					}
				}
			}
		}
		anonSetSlow(o, f, v);
	}

	// the id of the name "get_" (set: "set_") and field f's name, -1 when the
	// program has none: a direct-mapped cache of (key + 1, id + 2) words
	// outside the heap, as fid's
	@:hxmc.unsafe(gc) static function accessorFid(f:Int, set:Bool):Int {
		var key = (f << 1) | (set ? 1 : 0);
		var e = Names.accessorCache.add(8 * (key & 4095));
		var v = Atomic.load64(e);
		if ((v >>> 32).toInt() == key + 1) return v.toInt() - 2;
		var r = fidFind((set ? "set_" : "get_") + Names.fidStr(f));
		Atomic.store64(e, (((key + 1) : I64) << 32) | ((r + 2 : I64) & (((1 : I64) << 32) - 1)));
		return r;
	}

	// a field added at run time (slot 0's pairs, which stay without holes:
	// the others keep their order); not one of the structure's own: its
	// layout is fixed, and its type index, which the generated code reads
	// as a constant, cannot change (docs/hxmc.md, "Anonymous structures")
	@:hxmc.unsafe(gc) public static function deleteField(o:Dynamic, name:String):Bool {
		if (Str.isNull(o) || tk(ty(tindex(o))) != TK_ANON || Str.isNull(Mem.getRef(Mem.addr(o), 0))) return false;
		var i = overflowFind(o, fid(name));
		if (i < 0) return false;
		var n = nslots(Mem.getRef(Mem.addr(o), 0));
		if (n <= 2) {
			Mem.setRef(Mem.addr(o), 0, null);
			return true;
		}
		var nv = Mem.alloc(n - 2, T_OVERFLOW, K_PARR);
		var ov = Mem.getRef(Mem.addr(o), 0);
		var j = 0;
		for (k in 0...n)
			if (k != i && k != i + 1) Mem.setRefBarrier(nv, 8 * j++, Mem.getRefAt(Mem.addr(ov), 0, k));
		Mem.setRefBarrier(o, 0, nv);
		return true;
	}

	public static function callMethod(f:Dynamic, args:Array<Dynamic>):Dynamic
		return dynCall(f, args);

	// whether dynEq of x and any value is their identity: x null, or not a
	// box, a String (of either width), a type object or a closure (each of
	// which dynEq compares otherwise); Array's searches then compare words
	// (null: T_NONE)
	@:hxmc.kernel public static function identityEq(x:Dynamic):Bool {
		var t = TypeView.of(x);
		if (t >= T_FIRST) {
			var k = TypeView.kind(t);
			return k != TK_CLOSURE && k != TK_BOUND;
		}
		return !(t == T_BOXINT || t == T_BOXFLOAT || t == T_BOXBOOL || t == T_BOXI64 || isString(t) || t == T_TYPEOBJ);
	}

	@:hxmc.unsafe @:hxmc.kernel static function isMethodClosure(t:Int):Bool {
		if (tk(ty(t)) != TK_CLOSURE) return false;
		var nm = name(ty(t));
		return Mem.getU8(nm, 0) == "<".code && Mem.getU8(nm, 1) == "m".code;
	}

	// what an adapter converts to its function type (Lower.adapter,
	// dynAdapter: its capture), else f
	@:hxmc.kernel static function peel(f:Dynamic):Dynamic {
		while (isAdapter(f))
			f = TypeView.adaptee(f);
		return f;
	}

	@:hxmc.kernel static function isAdapter(f:Dynamic):Bool {
		var t = TypeView.of(f);
		if (t < T_FIRST) return false;
		return TypeView.kind(t) == TK_CLOSURE && (TypeView.tag(t) == TAG_ADAPTER || TypeView.tag(t) == TAG_DYN_ADAPTER);
	}

	@:hxmc.unsafe @:hxmc.kernel public static function compareMethods(a:Dynamic, b:Dynamic):Bool {
		if (Mem.addr(a) == Mem.addr(b)) return true;
		// (two adapters of one method, `a.push` made where it is used: that
		// method's; upstream's TestReflect)
		a = peel(a);
		b = peel(b);
		if (Mem.addr(a) == Mem.addr(b)) return true;
		if (Str.isNull(a) || Str.isNull(b) || tindex(a) != tindex(b)) return false;
		if (tk(ty(tindex(a))) == TK_BOUND) {
			var pa = Mem.addr(a), pb = Mem.addr(b);
			return Mem.getPtr(pa, 8) == Mem.getPtr(pb, 8) && Mem.getPtr(pa, 16) == Mem.getPtr(pb, 16);
		}
		// a method as a value (Facts: a closure type named <method>): its code and object
		if (isMethodClosure(tindex(a))) {
			var pa = Mem.addr(a), pb = Mem.addr(b);
			return Mem.getI32(pa, 0) == Mem.getI32(pb, 0) && Mem.getPtr(pa, 8) == Mem.getPtr(pb, 8);
		}
		return false;
	}

	@:hxmc.unsafe(gc) public static function copyObject(o:Dynamic):Dynamic {
		if (Str.isNull(o)) return o;
		// (a date: a new one, as Eval's)
		if (tindex(o) == T_DATE) return Repr.dateOf(Repr.dateMs(o));
		if (tindex(o) < T_FIRST) return o;
		var n = nslots(o);
		var c = Mem.alloc(n, tindex(o), K_OBJ); // (a generated type: a record)
		LibC.memcpy(Mem.addr(c), Mem.addr(o), (8 * n : I64));
		// (a header constructor's argument; new, c needs no barrier)
		if (headerArg(ty(tindex(o)))) Mem.setI32(Mem.addr(c), -4, Mem.getI32(Mem.addr(o), -4));
		// an anonymous object's dynamic fields (slot 0) are its own
		if (tk(ty(tindex(o))) == TK_ANON && !Str.isNull(Mem.getRef(Mem.addr(o), 0))) {
			var m = nslots(Mem.getRef(Mem.addr(o), 0));
			var nv = Mem.alloc(m, T_OVERFLOW, K_PARR);
			LibC.memcpy(Mem.addr(nv), Mem.addr(Mem.getRef(Mem.addr(o), 0)), (8 * m : I64));
			Leaf.rt_barrier_range(nv, Mem.addr(nv), m);
			Mem.setRef(Mem.addr(c), 0, nv);
		}
		if (kind(c) == K_PARR) Leaf.rt_barrier_range(c, Mem.addr(c), n) else if (kind(c) == K_OBJ) {
			var pm = ptrmap(ty(tindex(c))); // only the reference slots
			if (!pm.isNull())
				for (i in 0...n)
					if ((Mem.getI64At(pm, 0, i >> 6) >>> (i & 63)).toInt() & 1 != 0) Leaf.rt_barrier_range(c, Mem.addr(c).add(8 * i), 1);
		}
		return c;
	}
}
