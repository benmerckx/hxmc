package hxmc.wasm;

import hxmc.Mir;
import hxmc.Obj;
import hxmc.Buf;
import hxmc.Lir.Bits;
import haxe.ds.Vector;
import core.ds.VectorTools.vector;

using core.ds.VectorTools;
import hxmc.wasm.Enc;
import hxmc.MirBuild.Unsupported;

private enum Ctx {
	CIf;
	CLoop(b:Int);
	CBlock(b:Int);
	CPlain;
}

// One function's Mir (after hxmc's optimizations) to a WebAssembly function
// body (docs/hxmc.md, "WebAssembly"):
// - control flow: the structured form of Ramsey's "Beyond Relooper" (ICFP
//   2022) over the dominator tree: a node's merge children (two or more
//   forward predecessors) follow it in blocks it is nested in, a loop
//   header wraps its code in a loop, other children are inlined at their
//   one predecessor's branch (Haxe's control flow is reducible);
// - values: SSA values become locals, colored in dominator order so that
//   values not live at the same time share one (`coalesce`; in a try body,
//   what its handler reads stays live throughout); a value used
//   once in its own block is computed where it is used (on the value
//   stack) when that changes no order of side effects; constants and
//   frame addresses are recomputed at each use;
// - phis: the copies of an edge are done where its branch is written
//   (values pushed, then popped into the phis' locals: a parallel copy);
// - frame slots (StackAddr) live in linear memory below the stack-pointer
//   global, which the prologue moves and every return restores; the
//   prologue compares the new stack pointer with the stack's end
//   (rt_cstack_lo, a global) and calls rt_cstack_overflow below it: no guard
//   page, and what lies below the stack is the heap's other regions (the
//   runtime's stack, Gc.init) or the program's data (the linker's, until
//   _start switches);
// - try: the setjmp of MirBuild.tryStmt is 0 here, and the try body (the
//   dominator subtree of its first block) is wrapped in a try_table whose
//   catch-all lands on a pad: if the runtime's current handler (rt_hcur)
//   is this try's, the pad restores the stack pointer and branches to the
//   handler block (the second return of setjmp); else it throws on (the
//   exception belongs to an outer handler).
//   With -D hxmc.wasm-eh=legacy (engines without exnref) the try body is
//   a legacy `try` whose `catch_all` is the pad, and an exception that is
//   not this try's is thrown on with `rethrow`.
// - 32-bit values: pointers are I64 in Mir and wasm32 addresses are 32-bit;
//   an I64 value whose every use reads only its low 32 bits (addresses,
//   truncations, narrow stores, and additions, multiplications and bitwise
//   operations whose results are such values themselves) is computed as an
//   i32 (`narrowing`: a pointer loaded from memory with i32.load, offsets
//   added in i32) instead of being wrapped at each access.
// The body goes into the object's ".wasm" section under the function's
// symbol, prefixed with its signature; the indices of functions, types,
// globals and addresses are relocations LinkWasm resolves.
class WasmGen {
	public static inline var SECTION = ".wasm";
	public static inline var SP = "__stack_pointer";
	public static inline var HANDLER = "rt_hcur";
	// the lowest the stack pointer may go (LinkWasm: the linker's stack, then the runtime's)
	public static inline var STACK_LO = "rt_cstack_lo";
	public static inline var STACK_OVERFLOW = "rt_cstack_overflow";
	// the last exception a pad caught (an exnref global; LinkWasm)
	public static inline var EXNREF = "rt_exnref";

	// runtime thread-locals that always hold wasm32 linear-memory addresses (< 2^32)
	// and are primarily consumed as i32
	public static function isI32Global(sym:Null<String>):Bool
		return sym == SP || sym == STACK_LO || sym == HANDLER || sym == "rt_sp" || sym == "rt_sp_hw";

	var obj:Obj;
	var legacyEh:Bool; // legacy exception handling (try/catch_all/rethrow) instead of try_table and exnref
	var f:MFunc;
	var vals:Array<MIns>;
	var b:Buf; // the body
	var relocs:Array<{off:Int, kind:RelKind, sym:String, addend:Int}> = [];

	// the control-flow graph (reachable blocks)
	var nblk:Int;
	var rpo:Vector<MBlock> = vector();
	var rpoNum:Vector<Int>;
	var kids:Vector<Array<MBlock>>;
	var isLoop:Vector<Bool>;
	var isMerge:Vector<Bool>;
	var inTryBlk:Vector<Bool>;
	var tryAddr:Vector<Int>; // block id of a try body's first block -> the handler's address value (-1)
	var tryHandler:Vector<MBlock>;
	var hasHandlers = false;

	// values
	var uses:Vector<Int>;
	var folded:Vector<Bool>;
	var narrow:Vector<Bool>; // I64 values computed as i32 (`narrowing`)
	var narrowCmp:Vector<Bool>; // I64 Cmp instructions narrowed to unsigned i32 on proven u32 operands
	var alias:Vector<Int>; // value id -> canonical value id (no-op Copy / narrowed SExt/ZExt / Trunc)
	var local:Vector<Int>;
	var localTys:Array<Int> = []; // the types of the locals after the parameters
	var nparams:Int;
	var fp = -1; // the frame pointer's local (i32)
	var needsSpSave = false; // whether the prologue/epilogue must write SP
	var frameSize = 0;
	var slotOff:Vector<Int> = vector();
	var tailCall:Vector<Null<MIns>>; // block id -> call merged into Ret as return_call(_indirect)
	var isTailCallee:Vector<Bool>;
	var scratch = new Map<Int, Int>(); // wasm type -> a scratch local (atomics, memcpy)
	var ctx:Array<Ctx> = [];
	// the last local.set written (its opcode's offset, the body's length after
	// it, its local): a local.get of that local right after it makes it a local.tee
	var setAt = -1;
	var setEnd = -1;
	var setLocal = -1;
	var retAt = -1; // the body's length after the last return

	public function new(obj:Obj, legacyEh = false) {
		this.obj = obj;
		this.legacyEh = legacyEh;
	}

	public static function tyCode(t:MTy):Int
		return switch t {
			case I32: Enc.I32;
			case I64: Enc.I64;
			case F64: Enc.F64;
			case Void: Enc.VOID;
			case V128: Enc.V128;
		};

	public static function tyChar(t:MTy):String
		return switch t {
			case I32: "i";
			case I64: "l";
			case F64: "d";
			case Void: "v";
			case V128: "x";
		};

	// the signature string of a type ($t:<params>><result>)
	public static function sigOf(params:haxe.ds.Vector<MTy>, ret:MTy):String {
		var s = new StringBuf();
		// (a Void parameter: an i32, MirBuild.build)
		for (p in params)
			s.add(p == Void ? "i" : tyChar(p));
		s.add(">");
		s.add(tyChar(ret));
		return s.toString();
	}

	// the signature of the import of a C function the program declares
	// (hxmc.ir.CInterop): wasm32's C ABI, pointers 32-bit, float f32,
	// structs by CAbi.wasmSig
	public static function importSig(sym:String):String {
		var sig = hxmc.CAbi.wasmSig(hxmc.ir.CInterop.SIGS.get(sym));
		function c(t:hxmc.ir.CInterop.CTy):String
			return switch t {
				case CI64: "l";
				case CF32: "f";
				case CF64: "d";
				case CVoid: "v";
				case _: "i";
			}
		return [for (a in sig.args) c(a)].join("") + ">" + c(sig.ret);
	}

	// ---- the function

	public function func(mf:MFunc) {
		f = mf;
		vals = f.vals;
		b = new Buf(1024);
		nparams = f.params.length;
		cfg();
		countUses();
		narrowing();
		elimAliases();
		analyze();
		frame();
		findTailCalls();
		coalesce();
		// the prologue: the frame below the stack pointer
		if (fp >= 0) {
			global(Op.GlobalGet, SP);
			op(Op.I32Const);
			Enc.sleb(b, frameSize);
			op(Op.I32Sub);
			op(Op.LocalTee);
			Enc.uleb(b, fp);
			global(Op.GlobalGet, STACK_LO);
			op(Op.I32LtU);
			op(Op.If);
			b.u8(Enc.VOID);
			op(Op.Call);
			relocs.push({off: b.len, kind: RWasmFunc, sym: STACK_OVERFLOW, addend: 0});
			Enc.uleb5(b, 0);
			op(Op.End);
			if (needsSpSave) {
				op(Op.LocalGet);
				Enc.uleb(b, fp);
				global(Op.GlobalSet, SP);
			}
		}
		doTree(f.entry, null);
		// (the end of a function ending in a return is not reached)
		if (f.ret != Void && retAt != b.len) op(Op.Unreachable);
		op(Op.End);
		// out: the signature, the locals, the body
		var sec = obj.section(SECTION, Text, 1);
		var out = sec.buf;
		var start = out.len;
		out.u8(f.params.length);
		for (p in f.params)
			out.u8(tyCode(p));
		out.u8(tyCode(f.ret));
		// locals: runs of one type
		var runs:Array<{n:Int, t:Int}> = [];
		for (t in localTys) {
			if (runs.length > 0 && runs[runs.length - 1].t == t) runs[runs.length - 1].n++;
			else runs.push({n: 1, t: t});
		}
		var lb = new Buf(16);
		Enc.uleb(lb, runs.length);
		for (r in runs) {
			Enc.uleb(lb, r.n);
			lb.u8(r.t);
		}
		var bodyStart = out.len + 5; // (after the body's size: a padded LEB)
		Enc.uleb5(out, lb.len + b.len);
		out.buf(lb);
		var base = out.len;
		out.buf(b);
		for (r in relocs)
			sec.relocs.push(new Reloc(base + r.off, r.kind, obj.sym(r.sym), r.addend));
		obj.define(f.name, sec, start, out.len - start, true);
		obj.sym(f.name).func = true;
	}

	// ---- analysis

	inline function op(o:Op)
		b.u8(o);

	function localSet(l:Int) {
		setAt = b.len;
		op(Op.LocalSet);
		Enc.uleb(b, l);
		setEnd = b.len;
		setLocal = l;
	}

	// (local.set x; local.get x is local.tee x: nothing can come between, as
	// any instruction, label or end writes bytes)
	function localGet(l:Int) {
		if (b.len == setEnd && l == setLocal) {
			b.set8(setAt, cast Op.LocalTee);
			setEnd = -1;
			return;
		}
		op(Op.LocalGet);
		Enc.uleb(b, l);
	}

	function cfg() {
		// (ids may exceed the number of blocks: passes drop blocks)
		nblk = 0;
		for (x in f.blocks)
			if (x.id >= nblk) nblk = x.id + 1;
		function grow(x:MBlock)
			if (x.id >= nblk) nblk = x.id + 1;
		for (x in f.blocks) {
			for (s in x.succs)
				grow(s);
			for (p in x.preds)
				grow(p);
		}
		// reverse postorder, the dominator tree and the loop headers (Cfg)
		var g = f.cfg();
		g.loops();
		if (g.irreducible) throw new Unsupported("wasm: an irreducible loop");
		rpo = g.rpo;
		rpoNum = MFunc.ints(nblk, -1);
		for (k in 0...rpo.length)
			rpoNum[rpo[k].id] = k;
		kids = new Vector(nblk);
		for (k in 0...nblk)
			kids[k] = [];
		for (k in 1...rpo.length)
			kids[rpo[g.idom[k]].id].push(rpo[k]);
		isLoop = new Vector(nblk);
		isMerge = new Vector(nblk);
		for (k in 0...rpo.length) {
			var x = rpo[k];
			if (g.loopHead[k] == k) isLoop[x.id] = true;
			var fwd = new Map<Int, Bool>();
			for (p in x.preds) {
				var pk = rpoNum[p.id];
				if (pk >= 0 && pk < k) fwd.set(p.id, true);
			}
			var n = 0;
			for (_ in fwd.keys())
				n++;
			if (n >= 2) isMerge[x.id] = true;
		}
		// try bodies: a branch to a handler block (MirBuild.tryStmt)
		tryAddr = MFunc.ints(nblk, -1);
		tryHandler = new Vector(nblk);
		inTryBlk = new Vector(nblk);
		for (x in rpo) {
			if (x.handler) {
				hasHandlers = true;
				isMerge[x.id] = true;
			}
			var t = x.term();
			if (t == null || t.op != Br) continue;
			var hi = t.targets[0].handler ? 0 : t.targets[1].handler ? 1 : -1;
			if (hi < 0) continue;
			var hb = t.targets[hi], tb = t.targets[1 - hi];
			var sj = setjmpOf(x);
			if (sj == null) throw new Unsupported("wasm: a handler block without its setjmp");
			// (a try body that is a merge node must come first: its pad branches to the handler's block)
			if (isMerge[tb.id] && rpoNum[tb.id] > rpoNum[hb.id]) throw new Unsupported("wasm: a try body after its handler");
			tryAddr[tb.id] = sj.args[0];
			tryHandler[tb.id] = hb;
		}
		if (hasHandlers)
			for (x in rpo)
				if (tryAddr[x.id] >= 0) {
					var stack = [x];
					while (stack.length > 0) {
						var y = stack.pop();
						inTryBlk[y.id] = true;
						for (c in kids[y.id])
							stack.push(c);
					}
				}
	}

	function setjmpOf(x:MBlock):Null<MIns> {
		for (i in x.ins)
			if (!i.dead && i.op == Call && i.returnsTwice) return i;
		return null;
	}

	// the operands of i
	static inline function operands(i:MIns, fn:Int->Void) {
		switch i.op {
			case Param | Const | ConstF | SymAddr | TlsLoad | StackAddr | Jmp | Unreachable:
			case TlsStore | Copy | Neg | Not | FNeg | FSqrt | FAbs | SExt | ZExt | Trunc | I2F | F2I | BitsToF | FToBits | Br | Switch:
				fn(i.a);
			case Ret:
				if (i.a >= 0) fn(i.a);
			case Select:
				fn(i.a);
				fn(i.b);
				fn(i.c);
			case Load:
				fn(i.a);
				if (i.b >= 0) fn(i.b);
			case Store:
				fn(i.a);
				if (i.b >= 0) fn(i.b);
				fn(i.c);
			case Call:
				if (!i.returnsTwice) {
					if (i.sym == null) fn(i.a);
					for (x in i.args)
						fn(x);
				}
			case Phi:
				for (x in i.args)
					fn(x);
			case VConst:
			case VOp:
				if (i.a >= 0) fn(i.a);
				if (i.b >= 0) fn(i.b);
				if (i.c >= 0) fn(i.c);
			case _:
				fn(i.a);
				fn(i.b);
		}
	}

	static inline function remat(i:MIns):Bool
		return i.op == Const || i.op == ConstF || i.op == SymAddr || i.op == StackAddr || (i.op == Call && i.returnsTwice);

	static inline function pure(i:MIns):Bool
		return switch i.op {
			case Load | TlsLoad | TlsStore | Store | Call | Phi | Param | Jmp | Br | Switch | Ret | Unreachable: false;
			case _: true;
		};

	static inline function isWrite(i:MIns):Bool
		return i.op == Store || i.op == TlsStore || (i.op == Call && !i.returnsTwice);

	inline function canon(v:Int):Int
		return alias[v];

	inline function coperands(i:MIns, fn:Int->Void)
		operands(i, v -> fn(alias[v]));

	// the instructions of x that are written in order (not phis, not dead, not aliases)
	function body(x:MBlock):Array<MIns>
		return [for (i in x.ins) if (!i.dead && i.op != Phi && alias[i.id] == i.id) i];

	function countUses() {
		uses = MFunc.ints(vals.length, 0);
		for (x in rpo)
			for (i in x.ins)
				if (!i.dead) operands(i, v -> uses[v]++);
	}

	static inline function noTrapPure(i:MIns):Bool
		return pure(i) && i.op != Div && i.op != Rem && i.op != UDiv && i.op != URem;

	// the first operand i evaluates before any other operand or side effect (-1: none)
	function firstEvalOperand(i:MIns):Int
		return switch i.op {
			case TlsStore | Copy | Neg | Not | FNeg | FSqrt | FAbs | SExt | ZExt | Trunc | I2F | F2I | BitsToF | FToBits:
				canon(i.a);
			case Add | Sub | Mul | And | Or | Xor | Shl | Sar | Shr | Div | Rem | UDiv | URem | Rotr | FAdd | FSub | FMul | FDiv:
				canon(i.a);
			case Cmp:
				var a = canon(i.a), b = canon(i.b);
				var c:Cond = i.imm;
				if ((c == CEq || c == CNe) && ety(a) != F64 && isZeroConst(a)) b else a;
			case Select:
				canon(i.b);
			case Load | Store:
				canon(i.a);
			case Br:
				var tt = i.targets[0], ff = i.targets[1];
				(tt.handler || ff.handler || tt == ff) ? -1 : canon(i.a);
			case Switch:
				i.cases.length > 0 ? canon(i.a) : -1;
			case Ret:
				i.a >= 0 ? canon(i.a) : -1;
			case Call if (!i.returnsTwice):
				if (i.args.length > 0) (i.argTys.length > 0 && i.argTys[0] == Void ? -1 : canon(i.args[0]))
				else if (i.sym == null) canon(i.a)
				else -1;
			case VOp:
				i.a >= 0 ? canon(i.a) : -1;
			case _: -1;
		};

	function analyze() {
		var n = vals.length;
		uses = MFunc.ints(n, 0);
		folded = new Vector(n);
		for (x in rpo)
			for (i in x.ins)
				if (!i.dead && alias[i.id] == i.id) coperands(i, v -> uses[v]++);
		// a try's handler address is read by its pad
		for (k in 0...nblk)
			if (tryAddr[k] >= 0) uses[tryAddr[k]] += 2;
		var emitPos = MFunc.ints(n, -1);
		var user = MFunc.ints(n, -1);
		var firstAt = MFunc.ints(n, -1);
		for (x in rpo) {
			var l = body(x);
			var at = new Map<Int, Int>();
			for (k in 0...l.length)
				at.set(l[k].id, k);
			// writes before position k
			var w = new Vector<Int>(l.length + 1);
			for (k in 0...l.length)
				w[k + 1] = w[k] + (isWrite(l[k]) ? 1 : 0);
			// fold single-use pure definitions (and write-free loads on Jmp edges)
			// into outgoing Phi moves so loop increments avoid an extra local & copy
			var termPos = l.length - 1;
			var isJmp = termPos >= 0 && l[termPos].op == Jmp;
			for (dst in x.succs) {
				if (dst.handler) continue;
				for (i in dst.ins) {
					if (i.op != Phi) {
						if (!i.dead) break;
						continue;
					}
					if (i.dead || alias[i.id] != i.id || uses[i.id] == 0) continue;
					for (pi in 0...dst.preds.length) {
						if (dst.preds[pi] != x) continue;
						var v = canon(i.args[pi]);
						var d = vals[v];
						if (uses[v] != 1 || d.block != x || remat(d) || folded[v]) continue;
						var kv = at.get(v);
						if (kv == null || kv >= termPos) continue;
						if (noTrapPure(d) || (isJmp && (pure(d) || ((d.op == Load || d.op == TlsLoad) && w[termPos] - w[kv + 1] == 0)))) {
							folded[v] = true;
							emitPos[v] = termPos;
						}
					}
				}
			}
			inline function isEmitted(ins:MIns):Bool
				return !folded[ins.id] && !remat(ins) && ins.op != Param
					&& !(ins.ty != Void && uses[ins.id] == 0 && (pure(ins) || ins.op == Load || ins.op == TlsLoad));
			function nothingBetween(kv:Int, fa:Int):Bool {
				for (j in kv + 1...fa)
					if (isEmitted(l[j])) return false;
				return true;
			}
			var k = l.length;
			while (k-- > 0) {
				var i = l[k];
				var ep = folded[i.id] ? (user[i.id] >= 0 ? emitPos[user[i.id]] : emitPos[i.id]) : k;
				emitPos[i.id] = ep;
				if (!folded[i.id]) firstAt[i.id] = k;
				if (i.op == Call && i.returnsTwice) continue;
				var fa = firstAt[i.id];
				var fv = fa >= 0 ? firstEvalOperand(i) : -1;
				coperands(i, v -> {
					var d = vals[v];
					if (uses[v] != 1 || d.block != x || remat(d) || folded[v]) return;
					var kv = at.get(v);
					if (kv == null || kv >= k) return;
					if (pure(d) || ((d.op == Load || d.op == TlsLoad) && w[ep] - w[kv + 1] == 0)) {
						folded[v] = true;
						user[v] = i.id;
					}
				});
				if (fv >= 0) {
					var d = vals[fv];
					var kv = at.get(fv);
					if (kv != null && kv < fa && d.block == x && uses[fv] == 1 && !remat(d)) {
						if (folded[fv]) {
							if (user[fv] == i.id && nothingBetween(kv, fa)) firstAt[fv] = kv;
						} else if (d.op == Call && !d.returnsTwice && nothingBetween(kv, fa)) {
							folded[fv] = true;
							user[fv] = i.id;
							firstAt[fv] = kv;
						}
					}
				}
			}
		}
	}

	// the type a value is computed in
	inline function ety(v:Int):MTy
		return narrow[v] ? I32 : vals[v].ty;

	// a Haxe reference type whose value is always a wasm32 linear-memory
	// address or 0 (never a NaN-boxed tagged word, opaque native handle or Int64)
	static function isWasmPtrTy(t:Null<hxmc.ir.Ir.Ty>):Bool
		return t != null && switch t {
			case TRef(RObj(_) | REnum(_) | RCtor(_) | RArr(_) | RNativeArr(_) | RClos(_) | RBox(_) | RStr | RAnon | RType): true;
			case TStruct(_, _): true;
			case _: false;
		};

	static inline function isFreeI32(i:MIns):Bool
		return i.op == Const || i.op == SymAddr || i.op == StackAddr;

	static function isWasmPtrCell(sym:Null<String>):Bool
		return sym == "rt_sp_limit" || sym == "rt_young_start" || sym == "rt_young_end" || sym == "rt_globals";

	inline function isSmallU32Const(v:Int):Bool {
		var c = vals[v];
		return c.op == Const && c.sym == null && c.imm >= 0 && c.imm < 65536 && (c.ty == I32 || c.imm2 == 0);
	}

	inline function isLowLinearBase(v:Int):Bool {
		var d = vals[v];
		return d.op == StackAddr || d.op == SymAddr || (d.op == TlsLoad && d.sym == "rt_sp");
	}

	// I64 definitions whose high 32 bits are unconditionally zero on wasm32
	function u32Init(i:MIns):Bool
		return switch i.op {
			case Const: i.sym == null && i.imm2 == 0;
			case SymAddr | StackAddr | ZExt: true;
			case TlsLoad: isI32Global(i.sym);
			case Load:
				(i.size <= 4 && !i.signed)
				|| i.mem == Opt.MHdr
				|| (i.b < 0 && i.imm == 0 && vals[i.a].op == SymAddr && isWasmPtrCell(vals[i.a].sym))
				|| (i.mem != Opt.MFrame && isWasmPtrTy(i.vty));
			case Add:
				(isLowLinearBase(i.a) && isSmallU32Const(i.b)) || (isLowLinearBase(i.b) && isSmallU32Const(i.a));
			case Param: isWasmPtrTy(i.vty);
			case Call: !i.returnsTwice && isWasmPtrTy(i.vty);
			case And | Or | Xor | Shr | Copy | Phi | Select: true;
			case _: false;
		};

	// which I64 values only ever have their low 32 bits read (their uses'
	// demands, to a fixpoint: an arithmetic use passes its own on)
	function narrowing() {
		var n = vals.length;
		// proven 32-bit unsigned I64 values (high 32 bits == 0), greatest fixpoint
		var u32 = vals.mapToVector(i -> i.ty == I64 && !i.dead && u32Init(i));
		var changed = true;
		while (changed) {
			changed = false;
			for (x in rpo)
				for (i in x.ins) {
					if (!u32[i.id]) continue;
					var ok = switch i.op {
						case Copy | Shr: u32[i.a];
						case And: u32[i.a] || u32[i.b];
						case Or | Xor: u32[i.a] && u32[i.b];
						case Select: u32[i.b] && u32[i.c];
						case Phi:
							var all = true;
							for (pi in 0...x.preds.length)
								if (rpoNum[x.preds[pi].id] >= 0 && !u32[i.args[pi]]) {
									all = false;
									break;
								}
							all;
						case _: true;
					};
					if (!ok) {
						u32[i.id] = false;
						changed = true;
					}
				}
		}
		narrowCmp = new Vector(n);
		for (x in rpo)
			for (i in x.ins)
				if (!i.dead && i.op == Cmp && vals[i.a].ty == I64 && vals[i.b].ty == I64 && u32[i.a] && u32[i.b]) narrowCmp[i.id] = true;
		narrow = vals.mapToVector(i -> i.ty == I64 && !i.dead && narrowDef(i));
		changed = true;
		while (changed) {
			changed = false;
			for (x in rpo)
				for (u in x.ins) {
					if (u.dead) continue;
					demands(u, (v, low) -> {
						if (!low && narrow[v]) {
							narrow[v] = false;
							changed = true;
						}
					});
				}
		}
		// keep a narrowed comparison only if at least one non-remat operand narrowed
		// (e.g. avoid turning Param == 0 from i64.eqz into i32.wrap_i64; i32.eqz)
		for (x in rpo)
			for (i in x.ins) {
				if (!narrowCmp[i.id]) continue;
				var a = i.a, b = i.b;
				var na = narrow[a] && !isFreeI32(vals[a]);
				var nb = narrow[b] && !isFreeI32(vals[b]);
				if (!na && !nb && (!narrow[a] || !narrow[b])) {
					narrowCmp[i.id] = false;
					if (isFreeI32(vals[a])) narrow[a] = false;
					if (isFreeI32(vals[b])) narrow[b] = false;
				}
			}
	}

	// eliminate zero-cost identity instructions (Copy, narrowed SExt/ZExt, narrowed Trunc,
	// and redundant & 0xFF / & 0xFFFF masks on unsigned byte/halfword loads)
	function elimAliases() {
		var n = vals.length;
		alias = new Vector(n);
		for (v in 0...n)
			alias[v] = v;
		for (x in rpo)
			for (i in x.ins) {
				if (i.dead || i.op == Phi) continue;
				if (i.op == And) {
					var a = alias[i.a], b = alias[i.b];
					var ca = vals[a], cb = vals[b];
					var ld:Null<MIns> = null, mc:Null<MIns> = null;
					if (cb.op == Const && cb.sym == null) {
						ld = ca;
						mc = cb;
					} else if (ca.op == Const && ca.sym == null) {
						ld = cb;
						mc = ca;
					}
					if (ld != null && ety(i.id) == ety(ld.id)) {
						if (ety(i.id) == I32 && mc.imm == -1) {
							alias[i.id] = ld.id;
							continue;
						}
						if (ld.op == Load && !ld.signed) {
							var mask = ld.size == 1 ? 0xFF : ld.size == 2 ? 0xFFFF : 0;
							if (mask != 0 && (mc.imm & mask) == mask) {
								alias[i.id] = ld.id;
								continue;
							}
						}
					}
				}
				var same = switch i.op {
					case Copy: ety(i.id) == ety(i.a);
					case SExt | ZExt: narrow[i.id] && ety(i.a) == I32;
					case Trunc: ety(i.a) == I32;
					case _: false;
				};
				if (same) alias[i.id] = alias[i.a];
			}
		for (k in 0...nblk)
			if (tryAddr[k] >= 0) tryAddr[k] = alias[tryAddr[k]];
	}

	static function isInlineBuiltin(sym:Null<String>):Bool
		return sym != null && switch sym {
			case "memcpy" | "memmove" | "memset" | "floor" | "ceil" | "trunc" | "sqrt" | "fabs" | "rint" | "nearbyint" | "fmin" | "fmax" | "copysign" |
				"wasm_memory_size" | "wasm_memory_grow" | "wasm_unreachable":
				true;
			case _: false;
		};

	static inline function isUserImport(i:MIns):Bool
		return i.sym != null && i.cCall && hxmc.ir.CInterop.USER.exists(i.sym);

	static inline function isInlineCall(i:MIns):Bool
		return i.sym != null && (StringTools.startsWith(i.sym, MirBuild.SPECIAL) || (!isUserImport(i) && isInlineBuiltin(i.sym)));

	inline function dropsVoidInline(i:MIns):Bool
		return i.op == Call && uses[i.id] == 0 && !isUserImport(i) && (i.sym == "memcpy" || i.sym == "memmove" || i.sym == "memset");

	// whether an I64 definition can be computed as an i32 (calls and
	// thread-locals wrap once where they are computed)
	function narrowDef(i:MIns):Bool
		return switch i.op {
			case Load | Const | SymAddr | StackAddr | TlsLoad | Add | Sub | Mul | And | Or | Xor | Neg | Not | Copy | Phi | Select: true;
			case SExt | ZExt: true;
			case Shl:
				var c = vals[i.b];
				c.op == Const && c.sym == null && c.imm >= 0 && c.imm < 32 && (c.ty == I32 || c.imm2 == 0);
			case Call: !i.returnsTwice;
			case _: false;
		};

	// each operand of u with whether u reads only its low 32 bits
	function demands(u:MIns, fn:(Int, Bool) -> Void) {
		var nu = narrow[u.id];
		switch u.op {
			case Load:
				fn(u.a, true);
				if (u.b >= 0) fn(u.b, true);
			case Store:
				fn(u.a, true);
				if (u.b >= 0) fn(u.b, true);
				fn(u.c, u.size <= 4);
			case TlsStore:
				fn(u.a, isI32Global(u.sym));
			case Trunc:
				fn(u.a, true);
			case Cmp:
				var nc = narrowCmp[u.id];
				fn(u.a, nc);
				fn(u.b, nc);
			case Add | Sub | Mul | And | Or | Xor | Shl:
				fn(u.a, nu);
				fn(u.b, nu);
			case Neg | Not | Copy:
				fn(u.a, nu);
			case Phi:
				for (v in u.args)
					fn(v, nu);
			case Select:
				fn(u.a, false);
				fn(u.b, nu);
				fn(u.c, nu);
			case Switch:
				fn(u.a, true);
			case Ret:
				if (u.a >= 0) fn(u.a, f.ret == I32);
			case Call:
				if (!u.returnsTwice) {
					if (u.sym != null && StringTools.startsWith(u.sym, MirBuild.SPECIAL)) {
						var nm = u.sym.substr(MirBuild.SPECIAL.length);
						var isAtom = StringTools.startsWith(nm, "atomic_");
						for (k in 0...u.args.length)
							fn(u.args[k], (isAtom && k == 0) || u.argTys[k] == I32);
					} else if (isUserImport(u)) {
						var imp = hxmc.CAbi.wasmSig(hxmc.ir.CInterop.SIGS.get(u.sym));
						for (k in 0...u.args.length)
							fn(u.args[k], imp.args[k] == CPtr || u.argTys[k] == I32);
					} else if (u.sym == "memcpy" || u.sym == "memmove" || u.sym == "memset") {
						fn(u.args[0], uses[u.id] == 0 || nu);
						fn(u.args[1], true);
						fn(u.args[2], true);
					} else {
						if (u.sym == null) fn(u.a, true);
						var tys = u.argTys;
						for (k in 0...u.args.length)
							fn(u.args[k], tys[k] == I32);
					}
				}
			case _:
				operands(u, v -> fn(v, false));
		}
	}

	function frame() {
		if (f.slots.length == 0) return;
		var usedSlot = new Vector<Bool>(f.slots.length);
		var any = false;
		for (x in rpo)
			for (i in x.ins)
				if (!i.dead && i.op == StackAddr && uses[i.id] > 0) {
					usedSlot[i.imm] = true;
					any = true;
				}
		if (!any) return;
		var off = 0;
		slotOff = new Vector(f.slots.length);
		for (k in 0...f.slots.length) {
			if (!usedSlot[k]) continue;
			var s = f.slots[k];
			var al = s.align < 8 ? 8 : s.align;
			off = (off + al - 1) & ~(al - 1);
			slotOff[k] = off;
			off += s.size;
		}
		if (off == 0) return;
		frameSize = (off + 15) & ~15;
		fp = newLocal(Enc.I32);
		needsSpSave = hasHandlers;
		if (!needsSpSave)
			for (x in rpo) {
				for (i in x.ins) {
					if (i.dead) continue;
					if ((i.op == Call && !i.returnsTwice && !isInlineCall(i))
						|| ((i.op == TlsLoad || i.op == TlsStore) && i.sym == SP)) {
						needsSpSave = true;
						break;
					}
				}
				if (needsSpSave) break;
			}
	}

	function findTailCalls() {
		tailCall = new Vector(nblk);
		isTailCallee = new Vector(vals.length);
		if (legacyEh || fp >= 0) return;
		for (x in rpo) {
			if (inTryBlk[x.id]) continue;
			var t = x.term();
			if (t == null || t.op != Ret) continue;
			var c:Null<MIns> = null;
			for (i in x.ins)
				if (!i.dead && i.op != Phi && alias[i.id] == i.id && i != t) c = i;
			if (c == null || c.op != Call || c.returnsTwice || isInlineCall(c) || isUserImport(c)) continue;
			var ok = f.ret == Void ? (t.a < 0 && c.ty == Void) : (canon(t.a) == c.id && c.ty == f.ret && uses[c.id] == 1 && !narrow[c.id]);
			if (!ok) continue;
			tailCall[x.id] = c;
			isTailCallee[c.id] = true;
		}
	}

	function newLocal(t:Int):Int {
		localTys.push(t);
		return nparams + localTys.length - 1;
	}

	function needsLocal(i:MIns):Bool
		return !i.dead && alias[i.id] == i.id && i.ty != Void && i.op != Param && !remat(i) && !folded[i.id] && !isTailCallee[i.id] && uses[i.id] > 0;

	// a set of n bits per block
	static function sets(nblk:Int, n:Int):Vector<Bits> {
		var v = new Vector<Bits>(nblk);
		for (k in 0...nblk)
			v[k] = new Bits(n);
		return v;
	}

	// SSA coloring: in dominator-tree preorder, a value takes a local of its
	// type that no value live at its definition holds; a local is free again
	// after its value's last use
	function coalesce() {
		local = MFunc.ints(vals.length, -1);
		var want = vals.mapToVector(needsLocal);
		// the values that get locals, numbered densely for the bit sets
		var wid = MFunc.ints(vals.length, -1), ids = [];
		for (v in 0...vals.length)
			if (want[v]) {
				wid[v] = ids.length;
				ids.push(v);
			}
		var n = ids.length;
		// phi-copy affinity: an operand of a phi prefers that phi's local
		var phiHint = MFunc.ints(vals.length, -1);
		// liveness of the values that get locals (phi operands: live out of the predecessor)
		var liveIn = sets(nblk, n);
		var liveOut = sets(nblk, n);
		var gen = sets(nblk, n);
		var kill = sets(nblk, n);
		var phiUse = sets(nblk, n); // phi operands for the edges out of a block
		for (x in rpo) {
			var g = gen[x.id], kl = kill[x.id];
			for (i in x.ins) {
				if (i.dead || alias[i.id] != i.id) continue;
				if (i.op == Phi) {
					if (want[i.id]) kl.set(wid[i.id]);
					for (pi in 0...x.preds.length) {
						var p = x.preds[pi];
						if (rpoNum[p.id] < 0) continue;
						var v = canon(i.args[pi]);
						if (folded[v])
							useTree(vals[v], u -> if (want[u]) phiUse[p.id].set(wid[u]));
						else if (want[v]) {
							phiUse[p.id].set(wid[v]);
							if (want[i.id] && phiHint[v] < 0) phiHint[v] = i.id;
						}
					}
					continue;
				}
				useTree(i, v -> if (want[v] && !kl.get(wid[v])) g.set(wid[v]));
				if (want[i.id]) kl.set(wid[i.id]);
			}
		}
		var changed = true;
		while (changed) {
			changed = false;
			var k = rpo.length;
			while (k-- > 0) {
				var x = rpo[k];
				var out = liveOut[x.id];
				for (s in x.succs)
					if (rpoNum[s.id] >= 0 && out.union(liveIn[s.id])) changed = true;
				if (out.union(phiUse[x.id])) changed = true;
				var inn = liveIn[x.id];
				for (wi in 0...inn.w.length) {
					var v = gen[x.id].w[wi] | (out.w[wi] & ~kill[x.id].w[wi]);
					if (v != inn.w[wi]) {
						inn.w[wi] = v;
						changed = true;
					}
				}
			}
		}
		gen = kill = phiUse = null;
		// a try body may branch to its handler (through its pad) anywhere: what
		// the handler block reads (its live-in values, its phis' operands from
		// the setjmp's block, the handler's address) is live in all of the body
		// (the dominator subtree of its first block)
		if (hasHandlers)
			for (x in rpo) {
				if (tryAddr[x.id] < 0) continue;
				var hb = tryHandler[x.id];
				var h = new Bits(n);
				h.union(liveIn[hb.id]);
				for (i in hb.ins)
					if (!i.dead && i.op == Phi) {
						var v = canon(i.args[0]);
						if (folded[v]) useTree(vals[v], u -> if (want[u]) h.set(wid[u]))
						else if (want[v]) h.set(wid[v]);
					}
				if (want[tryAddr[x.id]]) h.set(wid[tryAddr[x.id]]);
				var stack = [x];
				while (stack.length > 0) {
					var y = stack.pop();
					liveIn[y.id].union(h);
					liveOut[y.id].union(h);
					for (c in kids[y.id])
						stack.push(c);
				}
			}
		// colors: per wasm type, the locals of that type and whether each is taken
		var pools = new Map<Int, Array<Int>>();
		var taken = new Map<Int, Bool>();
		function take(t:Int, prefer = -1):Int {
			var p = pools.get(t);
			if (p == null) pools.set(t, p = []);
			if (prefer >= nparams && !taken.exists(prefer) && localTys[prefer - nparams] == t) {
				taken.set(prefer, true);
				return prefer;
			}
			for (l in p)
				if (!taken.exists(l)) {
					taken.set(l, true);
					return l;
				}
			var l = newLocal(t);
			p.push(l);
			taken.set(l, true);
			return l;
		}
		function walk(x:MBlock) {
			var saved = [for (l in taken.keys()) l];
			taken = new Map();
			// live in: their locals are taken
			var inn = liveIn[x.id];
			for (wi in 0...inn.w.length) {
				var m = inn.w[wi];
				while (m != 0) {
					var bit = m & -m;
					var v = ids[(wi << 5) + bitIndex(bit)];
					m &= m - 1;
					if (local[v] >= 0) taken.set(local[v], true);
				}
			}
			// the last use of each value in the block (by statement index)
			var l = [for (i in x.ins) if (!i.dead && alias[i.id] == i.id) i];
			var last = new Map<Int, Int>();
			for (k in 0...l.length)
				if (l[k].op != Phi && !folded[l[k].id] && !remat(l[k])) useTree(l[k], v -> if (want[v]) last.set(v, k));
			var out = liveOut[x.id];
			for (k in 0...l.length) {
				var i = l[k];
				if (i.op != Phi && (folded[i.id] || remat(i))) continue;
				if (i.op != Phi)
					useTree(i, v -> if (want[v] && last.get(v) == k && !out.get(wid[v]) && local[v] >= 0) taken.remove(local[v]));
				if (want[i.id]) {
					var pref = -1;
					if (i.op == Phi) {
						for (a in i.args) {
							var v = canon(a);
							if (local[v] >= 0) {
								pref = local[v];
								break;
							}
						}
					} else if (phiHint[i.id] >= 0 && local[phiHint[i.id]] >= 0)
						pref = local[phiHint[i.id]];
					local[i.id] = take(tyCode(ety(i.id)), pref);
					// a value never used afterwards frees its local at once
					if (!out.get(wid[i.id]) && !last.exists(i.id) && i.op != Phi) taken.remove(local[i.id]);
				}
			}
			for (c in kids[x.id])
				walk(c);
			taken = new Map();
			for (s in saved)
				taken.set(s, true);
		}
		walk(f.entry);
		// group locals by wasm type to minimize local declaration runs and keep i32 indices low
		if (localTys.length > 1) {
			var order = [Enc.I32, Enc.I64, Enc.F64, Enc.V128];
			var remap = new Vector<Int>(localTys.length);
			var newTys:Array<Int> = [];
			for (t in order)
				for (i in 0...localTys.length)
					if (localTys[i] == t) {
						remap[i] = nparams + newTys.length;
						newTys.push(t);
					}
			if (newTys.length == localTys.length) {
				localTys = newTys;
				if (fp >= nparams) fp = remap[fp - nparams];
				for (v in 0...local.length)
					if (local[v] >= nparams) local[v] = remap[local[v] - nparams];
			}
		}
	}

	static inline function bitIndex(b:Int):Int {
		var i = 0;
		while (b != 1 && b != 0) {
			b >>>= 1;
			i++;
		}
		return i;
	}

	// the operands an instruction reads where it is written: its own and
	// those of the operands computed in place
	function useTree(i:MIns, fn:Int->Void) {
		if (i.op == Call && i.returnsTwice) return;
		coperands(i, v -> {
			if (folded[v]) useTree(vals[v], fn) else fn(v);
		});
	}

	// ---- structure

	function depth(c:Ctx):Int {
		var k = ctx.length;
		while (k-- > 0)
			if (Type.enumEq(ctx[k], c)) return ctx.length - 1 - k;
		throw new Unsupported("wasm: no label for a branch");
	}

	function br(c:Ctx) {
		op(Op.Br);
		Enc.uleb(b, depth(c));
	}

	function doTree(x:MBlock, fall:Null<MBlock>) {
		var tryHere = tryAddr[x.id] >= 0;
		if (tryHere && legacyEh) {
			op(Op.Try);
			b.u8(Enc.VOID);
			ctx.push(CPlain);
		} else if (tryHere) {
			op(Op.Block);
			b.u8(Enc.EXNREF);
			ctx.push(CPlain);
			op(Op.TryTable);
			b.u8(Enc.VOID);
			b.u8(1); // one catch clause
			b.u8(3); // catch_all_ref
			b.u8(0); // to the block around it, with the exception
			ctx.push(CPlain);
		}
		var ys = [for (c in kids[x.id]) if (isMerge[c.id]) c];
		ys.sort((p, q) -> rpoNum[q.id] - rpoNum[p.id]);
		if (isLoop[x.id]) {
			op(Op.Loop);
			b.u8(Enc.VOID);
			ctx.push(CLoop(x.id));
			nodeWithin(x, ys, 0, null);
			ctx.pop();
			op(Op.End);
			op(Op.Unreachable);
		} else
			nodeWithin(x, ys, 0, tryHere ? null : fall);
		if (tryHere && legacyEh) {
			// the pad is the catch_all (in the try's label, which rethrow
			// names); the body never falls through to it (as with try_table)
			op(Op.CatchAll);
			if (fp >= 0) {
				op(Op.LocalGet);
				Enc.uleb(b, fp);
				global(Op.GlobalSet, SP);
			}
			global(Op.GlobalGet, HANDLER);
			valueAs(tryAddr[x.id], I32);
			op(Op.I32Ne);
			op(Op.If);
			b.u8(Enc.VOID);
			op(Op.Rethrow);
			b.u8(1); // the try, around the if
			op(Op.End);
			var hb = tryHandler[x.id];
			var from = hb.preds[0];
			moves(from, hb);
			br(CBlock(hb.id));
			op(Op.End);
			ctx.pop();
			op(Op.Unreachable);
		} else if (tryHere) {
			op(Op.End);
			ctx.pop();
			op(Op.Unreachable);
			op(Op.End);
			ctx.pop();
			// the pad: the exception is kept (rt_throw and the pads throw it
			// again with throw_ref: no new exception object per throw); this
			// try's exception, else an outer one's
			global(Op.GlobalSet, EXNREF);
			if (fp >= 0) {
				op(Op.LocalGet);
				Enc.uleb(b, fp);
				global(Op.GlobalSet, SP);
			}
			global(Op.GlobalGet, HANDLER);
			valueAs(tryAddr[x.id], I32);
			op(Op.I32Ne);
			op(Op.If);
			b.u8(Enc.VOID);
			global(Op.GlobalGet, EXNREF);
			op(Op.ThrowRef);
			op(Op.End);
			var hb = tryHandler[x.id];
			var from = hb.preds[0];
			moves(from, hb);
			br(CBlock(hb.id));
		}
	}

	function nodeWithin(x:MBlock, ys:Array<MBlock>, k:Int, fall:Null<MBlock>) {
		if (k == ys.length) {
			block(x, fall);
			return;
		}
		op(Op.Block);
		b.u8(Enc.VOID);
		ctx.push(CBlock(ys[k].id));
		nodeWithin(x, ys, k + 1, ys[k]);
		ctx.pop();
		op(Op.End);
		doTree(ys[k], k == 0 ? fall : ys[k - 1]);
	}

	function isLabel(src:MBlock, dst:MBlock):Bool
		return rpoNum[dst.id] <= rpoNum[src.id] || isMerge[dst.id];

	function labelOf(src:MBlock, dst:MBlock):Ctx
		return rpoNum[dst.id] <= rpoNum[src.id] ? CLoop(dst.id) : CBlock(dst.id);

	// a branch target reachable by a single br_if (direct label, or an empty
	// jump-only child block with no dominated children and no edge phis)
	function directLabel(src:MBlock, dst:MBlock):Null<Ctx> {
		if (edgePhis(src, dst).length > 0) return null;
		if (isLabel(src, dst)) return labelOf(src, dst);
		if (isLoop[dst.id] || tryAddr[dst.id] >= 0 || kids[dst.id].length > 0) return null;
		var jmp:Null<MIns> = null;
		for (i in dst.ins) {
			if (i.dead || i.op == Phi) continue;
			if (i.op == Jmp) {
				jmp = i;
				break;
			}
			return null;
		}
		if (jmp == null) return null;
		var dst2 = jmp.targets[0];
		if (edgePhis(dst, dst2).length > 0 || !isLabel(dst, dst2)) return null;
		return labelOf(dst, dst2);
	}

	function doBranch(src:MBlock, dst:MBlock, fall:Null<MBlock>) {
		moves(src, dst);
		if (isLabel(src, dst)) {
			if (dst != fall || rpoNum[dst.id] <= rpoNum[src.id]) br(labelOf(src, dst));
		} else
			doTree(dst, fall);
	}

	// the phis of dst that get values on the edge from src
	function edgePhis(src:MBlock, dst:MBlock):Array<{phi:MIns, v:Int}> {
		var pi = dst.preds.indexOf(src);
		var out = [];
		for (i in dst.ins) {
			if (i.op != Phi) {
				if (!i.dead) break;
				continue;
			}
			if (i.dead || local[i.id] < 0) continue;
			var v = canon(i.args[pi]);
			if (local[v] == local[i.id] && local[v] >= 0) continue;
			out.push({phi: i, v: v});
		}
		return out;
	}

	function moves(src:MBlock, dst:MBlock) {
		var ps = edgePhis(src, dst);
		for (p in ps)
			valueAs(p.v, ety(p.phi.id));
		var k = ps.length;
		while (k-- > 0)
			localSet(local[ps[k].phi.id]);
	}

	// the block's instructions and its terminator
	function block(x:MBlock, fall:Null<MBlock>) {
		for (i in x.ins) {
			if (i.dead || i.op == Phi || alias[i.id] != i.id) continue;
			if (i.isTerm()) {
				term(x, i, fall);
				return;
			}
			// (a parameter: read from its local where it is used, value)
			if (folded[i.id] || remat(i) || i.op == Param || isTailCallee[i.id]) continue;
			if (i.ty != Void && uses[i.id] == 0 && (pure(i) || i.op == Load || i.op == TlsLoad)) continue;
			ins(i);
			if (i.ty != Void && !dropsVoidInline(i)) {
				if (local[i.id] >= 0) localSet(local[i.id]) else op(Op.Drop);
			}
		}
		throw new Unsupported("wasm: a block without a terminator");
	}

	function term(x:MBlock, t:MIns, fall:Null<MBlock>) {
		switch t.op {
			case Jmp:
				doBranch(x, t.targets[0], fall);
			case Unreachable:
				op(Op.Unreachable);
				retAt = b.len;
			case Ret:
				if (tailCall[x.id] != null) {
					call(tailCall[x.id], true);
					retAt = b.len;
					return;
				}
				if (t.a >= 0) valueAs(t.a, f.ret);
				if (fp >= 0 && needsSpSave) {
					op(Op.LocalGet);
					Enc.uleb(b, fp);
					op(Op.I32Const);
					Enc.sleb(b, frameSize);
					op(Op.I32Add);
					global(Op.GlobalSet, SP);
				}
				op(Op.Return);
				retAt = b.len;
			case Br:
				var tt = t.targets[0], ff = t.targets[1];
				if (tt.handler || ff.handler) {
					// (setjmp returned 0: the try body)
					doBranch(x, tt.handler ? ff : tt, fall);
					return;
				}
				if (tt == ff) {
					doBranch(x, tt, fall);
					return;
				}
				var tlbl = directLabel(x, tt);
				var flbl = directLabel(x, ff);
				if (tlbl != null && flbl != null && tt == fall && rpoNum[tt.id] > rpoNum[x.id]) tlbl = null;
				if (tlbl != null) {
					emitCond(t.a, false);
					op(Op.BrIf);
					Enc.uleb(b, depth(tlbl));
					doBranch(x, ff, fall);
				} else if (flbl != null) {
					emitCond(t.a, true);
					op(Op.BrIf);
					Enc.uleb(b, depth(flbl));
					doBranch(x, tt, fall);
				} else {
					emitCond(t.a, false);
					op(Op.If);
					b.u8(Enc.VOID);
					ctx.push(CIf);
					doBranch(x, tt, null);
					ctx.pop();
					op(Op.End);
					doBranch(x, ff, fall);
				}
			case Switch:
				switchTerm(x, t, fall);
			case _:
				throw new Unsupported("wasm: terminator " + MFunc.opName(t.op));
		}
	}

	function switchTerm(x:MBlock, t:MIns, fall:Null<MBlock>) {
		var def = t.targets[t.targets.length - 1];
		var dist:Array<MBlock> = [];
		for (d in t.targets)
			if (dist.indexOf(d) < 0) dist.push(d);
		var cases = t.cases;
		if (cases.length == 0) {
			doBranch(x, def, fall);
			return;
		}
		var lo = cases[0], hi = cases[0];
		for (c in cases) {
			if (c < lo) lo = c;
			if (c > hi) hi = c;
		}
		var span = hi - lo + 1;
		var dense = span > 0 && span <= 4 * cases.length + 16 && span < 65536;
		// blocks: the last distinct target outermost
		var k = dist.length;
		while (k-- > 0) {
			op(Op.Block);
			b.u8(Enc.VOID);
			ctx.push(CPlain);
		}
		var labelIdx = (d:MBlock) -> dist.indexOf(d);
		if (dense) {
			valueAs(t.a, I32);
			if (lo != 0) {
				op(Op.I32Const);
				Enc.sleb(b, lo);
				op(Op.I32Sub);
			}
			var table = new Vector<Int>(span, labelIdx(def));
			for (ci in 0...cases.length)
				table[cases[ci] - lo] = labelIdx(t.targets[ci]);
			op(Op.BrTable);
			Enc.uleb(b, span);
			for (e in table)
				Enc.uleb(b, e);
			Enc.uleb(b, labelIdx(def));
		} else {
			// comparisons (the value in a scratch local)
			var s = scratchLocal(Enc.I32);
			valueAs(t.a, I32);
			localSet(s);
			for (ci in 0...cases.length) {
				localGet(s);
				op(Op.I32Const);
				Enc.sleb(b, cases[ci]);
				op(Op.I32Eq);
				op(Op.BrIf);
				Enc.uleb(b, labelIdx(t.targets[ci]));
			}
			op(Op.Br);
			Enc.uleb(b, labelIdx(def));
		}
		for (di in 0...dist.length) {
			ctx.pop();
			op(Op.End);
			doBranch(x, dist[di], di == dist.length - 1 ? fall : null);
		}
	}

	// a scratch local of type t & 255 (keys above 255: a second one)
	function scratchLocal(t:Int):Int {
		var l = scratch.get(t);
		if (l == null) {
			l = newLocal(t & 255);
			scratch.set(t, l);
		}
		return l;
	}

	// ---- values

	function global(o:Op, sym:String) {
		op(o);
		relocs.push({off: b.len, kind: RWasmGlobal, sym: sym, addend: 0});
		Enc.uleb5(b, 0);
	}

	function value(v:Int) {
		v = canon(v);
		var i = vals[v];
		if (i.op == Param) {
			op(Op.LocalGet);
			Enc.uleb(b, i.imm);
			return;
		}
		if (local[v] >= 0) {
			localGet(local[v]);
			return;
		}
		if (!folded[v] && !remat(i)) throw new Unsupported("wasm: value v" + v + " (" + MFunc.opName(i.op) + ") has no local");
		ins(i);
	}

	inline function isZeroConst(v:Int):Bool {
		v = canon(v);
		var c = vals[v];
		return c.op == Const && c.sym == null && c.imm == 0 && (ety(v) == I32 || c.imm2 == 0);
	}

	static function invertCond(c:Cond, isFloat:Bool):Null<Cond> {
		if (isFloat)
			return switch c {
				case FEq | CEq: FNe;
				case FNe | CNe: FEq;
				case _: null; // ordered float comparisons must not invert across NaN
			};
		return switch c {
			case CEq: CNe;
			case CNe: CEq;
			case CLt: CGe;
			case CLe: CGt;
			case CGt: CLe;
			case CGe: CLt;
			case CULt: CUGe;
			case CULe: CUGt;
			case CUGt: CULe;
			case CUGe: CULt;
			case _: null;
		};
	}

	function emitCmp(i:MIns, invert:Bool, forCond:Bool) {
		var a = canon(i.a), b = canon(i.b);
		var c:Cond = i.imm;
		var ct:MTy;
		if (narrowCmp[i.id]) {
			// both operands are proven in [0, 2^32 - 1]: signed 64-bit order == unsigned 32-bit order
			ct = I32;
			c = switch c {
				case CLt: CULt;
				case CLe: CULe;
				case CGt: CUGt;
				case CGe: CUGe;
				case _: c;
			};
		} else {
			var ta = ety(a), tb = ety(b);
			ct = ta == F64 ? F64 : (ta == I64 || tb == I64) ? I64 : I32;
		}
		var postEqz = false;
		if (invert) {
			var inv = invertCond(c, ct == F64);
			if (inv != null) c = inv else postEqz = true;
		}
		if (ct != F64 && (c == CEq || c == CNe)) {
			var other = isZeroConst(b) ? a : isZeroConst(a) ? b : -1;
			if (other >= 0) {
				if (c == CEq) {
					valueAs(other, ct);
					op(ct == I64 ? Op.I64Eqz : Op.I32Eqz);
					return;
				}
				if (forCond && ct == I32) {
					valueAs(other, I32);
					return;
				}
				valueAs(other, ct);
				op(ct == I64 ? Op.I64Eqz : Op.I32Eqz);
				op(Op.I32Eqz);
				return;
			}
		}
		valueAs(a, ct);
		valueAs(b, ct);
		op(cmpOp(c, ct));
		if (postEqz) op(Op.I32Eqz);
	}

	// v != 0 (or v == 0 when invert) as an i32
	function emitCond(v:Int, invert:Bool) {
		v = canon(v);
		if (folded[v] && vals[v].op == Cmp) {
			emitCmp(vals[v], invert, true);
			return;
		}
		value(v);
		if (invert)
			op(ety(v) == I64 ? Op.I64Eqz : Op.I32Eqz);
		else if (ety(v) == I64) {
			op(Op.I64Eqz);
			op(Op.I32Eqz);
		}
	}

	// v converted to t
	function valueAs(v:Int, t:MTy) {
		v = canon(v);
		var i = vals[v];
		// (a constant or address recomputed at a use that reads 32 bits: an i32 there)
		if (t == I32 && i.ty == I64 && !narrow[v] && (i.op == Const || i.op == SymAddr || i.op == StackAddr)) {
			narrow[v] = true;
			ins(i);
			narrow[v] = false;
			return;
		}
		value(v);
		if (narrow[v] && t == I64) throw new Unsupported("wasm: a 32-bit value v" + v + " read as I64");
		conv(ety(v), t);
	}

	function conv(from:MTy, to:MTy) {
		if (from == to || to == Void) return;
		if (from == I32 && to == I64) op(Op.I64ExtendI32S);
		else if (from == I64 && to == I32) op(Op.I32WrapI64);
		else throw new Unsupported("wasm: converting " + MFunc.tyName(from) + " to " + MFunc.tyName(to));
	}

	// a 32-bit address on the stack; returns the memarg offset
	function addr(base:Int, index:Int, scale:Int, disp:Int):Int {
		base = canon(base);
		var bi = vals[base];
		if (bi.op == StackAddr) {
			var off = slotOff[bi.imm];
			if (disp + off >= 0) {
				disp += off;
				op(Op.LocalGet);
				Enc.uleb(b, fp);
			} else
				valueAs(base, I32);
		} else if (bi.op == SymAddr && index < 0 && disp != 0) {
			op(Op.I32Const);
			relocs.push({off: b.len, kind: RWasmAddr32, sym: bi.sym, addend: bi.imm + disp});
			for (_ in 0...4)
				b.u8(0x80);
			b.u8(0);
			return 0;
		} else
			valueAs(base, I32);
		if (index >= 0) {
			valueAs(index, I32);
			if (scale != 1) {
				var sh = scale == 2 ? 1 : scale == 4 ? 2 : scale == 8 ? 3 : -1;
				op(Op.I32Const);
				Enc.sleb(b, sh >= 0 ? sh : scale);
				op(sh >= 0 ? Op.I32Shl : Op.I32Mul);
			}
			op(Op.I32Add);
		}
		if (disp < 0) {
			op(Op.I32Const);
			Enc.sleb(b, disp);
			op(Op.I32Add);
			return 0;
		}
		return disp;
	}

	function memarg(align:Int, off:Int) {
		Enc.uleb(b, align);
		Enc.uleb(b, off);
	}

	static function log2(n:Int):Int
		return n == 8 ? 3 : n == 4 ? 2 : n == 2 ? 1 : 0;

	function i64const(lo:Int, hi:Int) {
		op(Op.I64Const);
		Enc.sleb64(b, lo, hi);
	}

	function ins(i:MIns) {
		var t = ety(i.id);
		switch i.op {
			case Param:
				op(Op.LocalGet);
				Enc.uleb(b, i.imm);
			case Const if (i.sym != null):
				// a link-time number (Prep's absolute symbols) + imm
				op(t == I64 ? Op.I64Const : Op.I32Const);
				relocs.push({off: b.len, kind: t == I64 ? RWasmAddr : RWasmAddr32, sym: i.sym, addend: i.imm});
				for (_ in 0...(t == I64 ? 9 : 4))
					b.u8(0x80);
				b.u8(0);
			case Const:
				if (t == I64) i64const(i.imm, i.imm2) else {
					op(Op.I32Const);
					Enc.sleb(b, i.imm);
				}
			case ConstF:
				op(Op.F64Const);
				var bits = haxe.io.FPHelper.doubleToI64(i.f);
				b.u32(bits.low);
				b.u32(bits.high);
			case SymAddr if (t == I32):
				op(Op.I32Const);
				relocs.push({off: b.len, kind: RWasmAddr32, sym: i.sym, addend: i.imm});
				for (_ in 0...4)
					b.u8(0x80);
				b.u8(0);
			case SymAddr:
				op(Op.I64Const);
				relocs.push({off: b.len, kind: RWasmAddr, sym: i.sym, addend: i.imm});
				for (_ in 0...9)
					b.u8(0x80);
				b.u8(0);
				conv(I64, t);
			case TlsLoad:
				global(Op.GlobalGet, i.sym);
				if (isI32Global(i.sym)) {
					if (t == I64) op(Op.I64ExtendI32U);
				} else
					conv(I64, t);
			case TlsStore:
				valueAs(i.a, isI32Global(i.sym) ? I32 : I64);
				global(Op.GlobalSet, i.sym);
			case StackAddr:
				op(Op.LocalGet);
				Enc.uleb(b, fp);
				var off = slotOff[i.imm];
				if (off != 0) {
					op(Op.I32Const);
					Enc.sleb(b, off);
					op(Op.I32Add);
				}
				if (t == I64) op(Op.I64ExtendI32U);
			case Copy:
				valueAs(i.a, t);
			case Mul:
				var rb = vals[canon(i.b)];
				var k = rb.op == Const && rb.sym == null && (t == I32 || rb.imm2 == 0) ? rb.imm : 0;
				if (k > 0 && (k & (k - 1)) == 0) {
					valueAs(i.a, t);
					if (k > 1) {
						var sh = bitIndex(k);
						if (t == I64) i64const(sh, 0) else {
							op(Op.I32Const);
							Enc.sleb(b, sh);
						}
						op(t == I64 ? Op.I64Shl : Op.I32Shl);
					}
				} else {
					valueAs(i.a, t);
					valueAs(i.b, t);
					op(t == I64 ? Op.I64Mul : Op.I32Mul);
				}
			case Add | Sub | And | Or | Xor | Shl | Sar | Shr | Div | Rem | UDiv | URem | Rotr:
				valueAs(i.a, t);
				valueAs(i.b, t);
				var w = t == I64;
				op(switch i.op {
					case Add: w ? Op.I64Add : Op.I32Add;
					case Sub: w ? Op.I64Sub : Op.I32Sub;
					case And: w ? Op.I64And : Op.I32And;
					case Or: w ? Op.I64Or : Op.I32Or;
					case Xor: w ? Op.I64Xor : Op.I32Xor;
					case Shl: w ? Op.I64Shl : Op.I32Shl;
					case Sar: w ? Op.I64ShrS : Op.I32ShrS;
					case Shr: w ? Op.I64ShrU : Op.I32ShrU;
					case Div: w ? Op.I64DivS : Op.I32DivS;
					case Rem: w ? Op.I64RemS : Op.I32RemS;
					case UDiv: w ? Op.I64DivU : Op.I32DivU;
					case URem: w ? Op.I64RemU : Op.I32RemU;
					case _: w ? Op.I64Rotr : Op.I32Rotr;
				});
			case Neg:
				if (t == I64) i64const(0, 0) else {
					op(Op.I32Const);
					b.u8(0);
				}
				valueAs(i.a, t);
				op(t == I64 ? Op.I64Sub : Op.I32Sub);
			case Not:
				valueAs(i.a, t);
				if (t == I64) i64const(-1, -1) else {
					op(Op.I32Const);
					Enc.sleb(b, -1);
				}
				op(t == I64 ? Op.I64Xor : Op.I32Xor);
			case FAdd | FSub | FMul | FDiv:
				value(i.a);
				value(i.b);
				op(i.op == FAdd ? Op.F64Add : i.op == FSub ? Op.F64Sub : i.op == FMul ? Op.F64Mul : Op.F64Div);
			case FNeg | FSqrt | FAbs:
				value(i.a);
				op(i.op == FNeg ? Op.F64Neg : i.op == FSqrt ? Op.F64Sqrt : Op.F64Abs);
			case Cmp:
				emitCmp(i, false, false);
			case SExt | ZExt if (t == I32):
				valueAs(i.a, I32);
			case SExt:
				value(i.a);
				if (ety(canon(i.a)) == I32) op(Op.I64ExtendI32S);
			case ZExt:
				value(i.a);
				if (ety(canon(i.a)) == I32) op(Op.I64ExtendI32U);
			case Trunc:
				valueAs(i.a, I32);
			case I2F:
				value(i.a);
				op(ety(canon(i.a)) == I64 ? Op.F64ConvertI64S : Op.F64ConvertI32S);
			case F2I:
				value(i.a);
				op(Op.Prefix);
				Enc.uleb(b, t == I64 ? 6 : 2);
			case BitsToF:
				valueAs(i.a, I64);
				op(Op.F64ReinterpretI64);
			case FToBits:
				value(i.a);
				op(Op.I64ReinterpretF64);
			case Select:
				valueAs(i.b, t);
				valueAs(i.c, t);
				emitCond(i.a, false);
				op(Op.Select);
			case Load if (i.ty == V128):
				var off = addr(i.a, i.b, i.imm2, i.imm);
				simdOp(i.size == 16 ? 0x00 : i.size == 8 ? 0x5d : 0x5c);
				memarg(log2(i.size == 16 ? 8 : i.size), off);
			case Store if (vals[canon(i.c)].ty == V128):
				var off = addr(i.a, i.b, i.imm2, i.imm);
				value(i.c);
				simdOp(i.size == 16 ? 0x0b : i.size == 8 ? 0x5b : 0x5a);
				memarg(log2(i.size == 16 ? 8 : i.size), off);
				if (i.size != 16) b.u8(0); // (the lane)
			case VConst:
				simdOp(0x0c);
				for (w in i.cases)
					b.u32(w);
			case VOp:
				vop(i);
			case Load:
				var off = addr(i.a, i.b, i.imm2, i.imm);
				var sz = i.size;
				op(switch t {
					case F64: Op.F64Load;
					case I64: sz == 8 ? Op.I64Load : sz == 4 ? (i.signed ? Op.I64Load32S : Op.I64Load32U) : sz == 2 ? (i.signed ? Op.I64Load16S : Op.I64Load16U) : (i.signed ? Op.I64Load8S : Op.I64Load8U);
					case _: sz == 4 || sz == 8 ? Op.I32Load : sz == 2 ? (i.signed ? Op.I32Load16S : Op.I32Load16U) : (i.signed ? Op.I32Load8S : Op.I32Load8U);
				});
				memarg(log2(t == I32 && sz == 8 ? 4 : sz), off);
			case Store:
				var off = addr(i.a, i.b, i.imm2, i.imm);
				var c = canon(i.c);
				var sz = i.size;
				// elide redundant low-byte/halfword mask before a narrow store
				if (sz <= 2 && folded[c] && vals[c].op == And) {
					var cv = vals[c];
					var mask = sz == 1 ? 0xFF : 0xFFFF;
					var mb = vals[canon(cv.b)];
					if (mb.op == Const && mb.sym == null && (mb.imm & mask) == mask) c = canon(cv.a);
				}
				var vt = ety(c);
				if (vt == F64) {
					value(c);
					op(Op.F64Store);
				} else if (sz == 8) {
					valueAs(c, I64);
					op(Op.I64Store);
				} else if (vt == I64) {
					value(c);
					op(sz == 4 ? Op.I64Store32 : sz == 2 ? Op.I64Store16 : Op.I64Store8);
				} else {
					value(c);
					op(sz == 4 ? Op.I32Store : sz == 2 ? Op.I32Store16 : Op.I32Store8);
				}
				memarg(log2(sz), off);
			case Call:
				var handled = call(i, false);
				if (!handled && t == I32 && i.ty == I64) op(Op.I32WrapI64);
			case _:
				throw new Unsupported("wasm: " + MFunc.opName(i.op));
		}
	}

	// a SIMD instruction: the prefix, its opcode
	function simdOp(code:Int) {
		b.u8(0xFD);
		Enc.uleb(b, code);
	}

	// a vector operation (SimdOps: WebAssembly's own, one instruction)
	function vop(i:MIns) {
		var c = i.imm;
		var f32 = StringTools.startsWith(SimdOps.name(c), "f32x4");
		switch SimdOps.kind(c) {
			case SimdOps.UN | SimdOps.TEST:
				value(i.a);
				simdOp(c);
			case SimdOps.BIN:
				value(i.a);
				value(i.b);
				simdOp(c);
			case SimdOps.TER:
				value(i.a);
				value(i.b);
				value(i.c);
				simdOp(c);
			case SimdOps.SHIFT:
				value(i.a);
				valueAs(i.b, I32);
				simdOp(c);
			case SimdOps.SPLAT_I:
				valueAs(i.a, I32);
				simdOp(c);
			case SimdOps.SPLAT_L:
				valueAs(i.a, I64);
				simdOp(c);
			case SimdOps.SPLAT_F:
				value(i.a);
				if (f32) op(Op.F32DemoteF64);
				simdOp(c);
			case SimdOps.EXTRACT_I | SimdOps.EXTRACT_L | SimdOps.EXTRACT_F:
				value(i.a);
				simdOp(c);
				b.u8(i.imm2);
				if (f32) op(Op.F64PromoteF32);
				if (i.ty == I64) conv(I64, ety(i.id));
			case SimdOps.REPLACE_I | SimdOps.REPLACE_L | SimdOps.REPLACE_F:
				value(i.a);
				switch SimdOps.kind(c) {
					case SimdOps.REPLACE_I: valueAs(i.b, I32);
					case SimdOps.REPLACE_L: valueAs(i.b, I64);
					case _:
						value(i.b);
						if (f32) op(Op.F32DemoteF64);
				}
				simdOp(c);
				b.u8(i.imm2);
			case SimdOps.SHUFFLE:
				value(i.a);
				value(i.b);
				simdOp(c);
				for (l in i.cases)
					b.u8(l);
			case _:
				throw new Unsupported("wasm: " + SimdOps.name(c));
		}
	}

	static function cmpOp(c:Int, t:MTy):Op {
		var cond:Cond = c;
		if (t == F64)
			return switch cond {
				case FEq | CEq: Op.F64Eq;
				case FNe | CNe: Op.F64Ne;
				case FLt | CLt: Op.F64Lt;
				case FLe | CLe: Op.F64Le;
				case FGt | CGt: Op.F64Gt;
				case _: Op.F64Ge;
			};
		var w = t == I64;
		return switch cond {
			case CEq: w ? Op.I64Eq : Op.I32Eq;
			case CNe: w ? Op.I64Ne : Op.I32Ne;
			case CLt: w ? Op.I64LtS : Op.I32LtS;
			case CLe: w ? Op.I64LeS : Op.I32LeS;
			case CGt: w ? Op.I64GtS : Op.I32GtS;
			case CGe: w ? Op.I64GeS : Op.I32GeS;
			case CULt: w ? Op.I64LtU : Op.I32LtU;
			case CULe: w ? Op.I64LeU : Op.I32LeU;
			case CUGt: w ? Op.I64GtU : Op.I32GtU;
			case CUGe: w ? Op.I64GeU : Op.I32GeU;
			case _: throw new Unsupported("wasm: a float condition on integers");
		};
	}

	function call(i:MIns, tail = false):Bool {
		if (i.returnsTwice) {
			// setjmp: the first return (the second is the pad's branch)
			op(Op.I32Const);
			b.u8(0);
			return false;
		}
		if (i.sym != null && StringTools.startsWith(i.sym, MirBuild.SPECIAL)) {
			special(i, i.sym.substr(MirBuild.SPECIAL.length));
			return false;
		}
		// (a C call, MirBuild.cCall; a program's extern the runtime implements
		// in Haxe, as __errno_location, is a call of that function: Lower.bindHosts)
		var imp = i.sym != null && i.cCall ? hxmc.ir.CInterop.SIGS.get(i.sym) : null;
		if (imp != null && hxmc.ir.CInterop.USER.exists(i.sym)) {
			imp = hxmc.CAbi.wasmSig(imp);
			// an import (LinkWasm): pointers as i32, floats as f32
			var tys = i.argTys;
			for (k in 0...i.args.length)
				switch imp.args[k] {
					case CPtr:
						valueAs(i.args[k], I32);
					case CF32:
						valueAs(i.args[k], F64);
						op(Op.F32DemoteF64);
					case _: valueAs(i.args[k], tys[k]);
				}
			op(Op.Call);
			relocs.push({off: b.len, kind: RWasmFunc, sym: i.sym, addend: 0});
			Enc.uleb5(b, 0);
			switch imp.ret {
				case CPtr:
					if (ety(i.id) == I32) return true;
					op(Op.I64ExtendI32U);
				case CF32: op(Op.F64PromoteF32);
				case _:
			}
			return false;
		}
		if (!tail && isInlineBuiltin(i.sym)) {
			switch i.sym {
				case "memcpy" | "memmove":
					if (uses[i.id] == 0) {
						valueAs(i.args[0], I32);
						valueAs(i.args[1], I32);
						valueAs(i.args[2], I32);
						op(Op.Prefix);
						Enc.uleb(b, 10);
						b.u8(0);
						b.u8(0);
					} else {
						var rt = ety(i.id);
						var d = scratchLocal(rt == I32 ? Enc.I32 : Enc.I64);
						valueAs(i.args[0], rt);
						op(Op.LocalTee);
						Enc.uleb(b, d);
						if (rt == I64) op(Op.I32WrapI64);
						valueAs(i.args[1], I32);
						valueAs(i.args[2], I32);
						op(Op.Prefix);
						Enc.uleb(b, 10);
						b.u8(0);
						b.u8(0);
						op(Op.LocalGet);
						Enc.uleb(b, d);
					}
					return true;
				case "memset":
					if (uses[i.id] == 0) {
						valueAs(i.args[0], I32);
						valueAs(i.args[1], I32);
						valueAs(i.args[2], I32);
						op(Op.Prefix);
						Enc.uleb(b, 11);
						b.u8(0);
					} else {
						var rt = ety(i.id);
						var d = scratchLocal(rt == I32 ? Enc.I32 : Enc.I64);
						valueAs(i.args[0], rt);
						op(Op.LocalTee);
						Enc.uleb(b, d);
						if (rt == I64) op(Op.I32WrapI64);
						valueAs(i.args[1], I32);
						valueAs(i.args[2], I32);
						op(Op.Prefix);
						Enc.uleb(b, 11);
						b.u8(0);
						op(Op.LocalGet);
						Enc.uleb(b, d);
					}
					return true;
				case "floor" | "ceil" | "trunc" | "sqrt" | "fabs" | "rint" | "nearbyint":
					value(i.args[0]);
					op(switch i.sym {
						case "floor": Op.F64Floor;
						case "ceil": Op.F64Ceil;
						case "trunc": Op.F64Trunc;
						case "sqrt": Op.F64Sqrt;
						case "fabs": Op.F64Abs;
						case _: Op.F64Nearest;
					});
					return true;
				case "fmin" | "fmax" | "copysign":
					value(i.args[0]);
					value(i.args[1]);
					op(i.sym == "fmin" ? Op.F64Min : i.sym == "fmax" ? Op.F64Max : Op.F64Copysign);
					return true;
				case "wasm_memory_size":
					op(Op.MemorySize);
					b.u8(0);
					return true;
				case "wasm_memory_grow":
					valueAs(i.args[0], I32);
					op(Op.MemoryGrow);
					b.u8(0);
					return true;
				case "wasm_unreachable":
					op(Op.Unreachable);
					return true;
				case _:
			}
		}
		var tys = i.argTys;
		for (k in 0...i.args.length)
			if (tys[k] == Void) {
				// (a parameter of type Void: an i32 0, whatever the argument; sigOf,
				// MirBuild.build: corpus case VoidParam)
				if (ety(i.args[k]) != Void) {
					value(i.args[k]);
					op(Op.Drop);
				}
				op(Op.I32Const);
				Enc.sleb(b, 0);
			} else
				valueAs(i.args[k], tys[k]);
		if (i.sym != null) {
			op(tail ? Op.ReturnCall : Op.Call);
			relocs.push({off: b.len, kind: RWasmFunc, sym: i.sym, addend: 0});
			Enc.uleb5(b, 0);
		} else {
			valueAs(i.a, I32);
			op(tail ? Op.ReturnCallIndirect : Op.CallIndirect);
			relocs.push({off: b.len, kind: RWasmType, sym: "$t:" + sigOf(tys, i.ty), addend: 0});
			Enc.uleb5(b, 0);
			b.u8(0); // table 0
		}
		return false;
	}

	// MirWriter.special: atomics as plain accesses (one thread), float32 conversions
	function special(i:MIns, name:String) {
		inline function at() {
			valueAs(i.args[0], I32);
		}
		switch name {
			case "atomic_load4":
				at();
				op(Op.I32Load);
				memarg(2, 0);
			case "atomic_load8":
				at();
				op(Op.I64Load);
				memarg(3, 0);
			case "atomic_store4":
				at();
				valueAs(i.args[1], I32);
				op(Op.I32Store);
				memarg(2, 0);
			case "atomic_store8":
				at();
				valueAs(i.args[1], I64);
				op(Op.I64Store);
				memarg(3, 0);
			case "atomic_add4" | "atomic_add8" | "atomic_xchg4" | "atomic_xchg8" | "atomic_cas4" | "atomic_cas8":
				var w = StringTools.endsWith(name, "8");
				var ty = w ? I64 : I32;
				var a = scratchLocal(Enc.I32);
				var old = scratchLocal(256 + (w ? Enc.I64 : Enc.I32)); // (not the address's)
				at();
				op(Op.LocalSet);
				Enc.uleb(b, a);
				op(Op.LocalGet);
				Enc.uleb(b, a);
				op(w ? Op.I64Load : Op.I32Load);
				memarg(w ? 3 : 2, 0);
				op(Op.LocalSet);
				Enc.uleb(b, old);
				if (StringTools.startsWith(name, "atomic_cas")) {
					op(Op.LocalGet);
					Enc.uleb(b, old);
					valueAs(i.args[1], ty);
					op(w ? Op.I64Eq : Op.I32Eq);
					op(Op.If);
					b.u8(Enc.VOID);
					op(Op.LocalGet);
					Enc.uleb(b, a);
					valueAs(i.args[2], ty);
					op(w ? Op.I64Store : Op.I32Store);
					memarg(w ? 3 : 2, 0);
					op(Op.End);
				} else {
					op(Op.LocalGet);
					Enc.uleb(b, a);
					if (StringTools.startsWith(name, "atomic_add")) {
						op(Op.LocalGet);
						Enc.uleb(b, old);
						valueAs(i.args[1], ty);
						op(w ? Op.I64Add : Op.I32Add);
					} else
						valueAs(i.args[1], ty);
					op(w ? Op.I64Store : Op.I32Store);
					memarg(w ? 3 : 2, 0);
				}
				op(Op.LocalGet);
				Enc.uleb(b, old);
			case "fence":
			case "f32_to_f64":
				valueAs(i.args[0], I32);
				op(Op.F32ReinterpretI32);
				op(Op.F64PromoteF32);
			case "f64_to_f32":
				value(i.args[0]);
				op(Op.F32DemoteF64);
				op(Op.I32ReinterpretF32);
			case _:
				throw new Unsupported("wasm: unknown special " + name);
		}
	}
}
