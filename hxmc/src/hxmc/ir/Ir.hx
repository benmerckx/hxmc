package hxmc.ir;

import haxe.ds.Vector;
import core.ds.VectorTools.vector;

// The typed IR between the typed AST and hxmc's code generator (MirBuild):
// hxc's IR, copied with its lowering (Lower, FnLower) when hxmc separated
// from hxc (docs/hxmc.md, "Pipeline"). Statements are
// structured (no gotos); expressions are pure except as the right-hand side
// of SSet/SExpr, so evaluation order and GC points are explicit.

// (its references 4 bytes: docs/hxmc.md, "Compressed references")
@:hxmc.compact enum Ty {
	TI32;
	TBool; // an i32 at run time; kept apart so boxing and Std.string know it
	// hxmc.Byte as the element of a NativeArray (RNativeArr's only): one
	// byte of storage, its values TI32s from 0 to 255; elsewhere a Byte is TI32
	TU8;
	TF64;
	TI64; // haxe.Int64 (hxmc.I64): an int64_t, boxed in Dynamic
	// an Objective-C object (ObjC): an i64 at run time, its id; kept apart so
	// that storage holds a reference to it (fields, statics, elements,
	// captures) and Dynamic boxes it in an object that does
	TId;
	TVoid;
	TRef(r:RefTy);
	// a @:hxmc.struct value (docs/interop.md, "Struct values"): the address
	// of its memory (an I64), which the lowering copies on assignment;
	// the class's dot path and its size in bytes
	TStruct(name:String, size:Int);
}

// (its references 4 bytes: docs/hxmc.md, "Compressed references")
@:hxmc.compact enum RefTy {
	RObj(c:ClassInfo); // class instance (interfaces use the root object type)
	REnum(e:Null<EnumInfo>); // enum value; null: any enum (EnumValue)
	RCtor(c:CtorInfo); // a specific enum constructor (after a tag test)
	RArr(elem:Ty); // the runtime array also records its element kind (Boxes.hx, arrays)
	RNativeArr(elem:Ty); // fixed-size storage; a Dynamic element (Dynamic, an erased type parameter): any kind, through the runtime (rt/NArray)
	RClos(s:SigInfo);
	RBox(t:Ty); // captured mutable local
	RNull(t:Ty); // Null<Int>, Null<Float>, Null<Bool>: a Dynamic box or null
	RStr;
	RAnon; // anonymous structure, any shape: fields found through the type's field table
	RAny; // Dynamic, Any
	// a type parameter's value: a tagged 64-bit word (hxmc.rt.Tagged; docs/hxmc.md,
	// "Values of type parameters"): a reference below 2^48 (any Dynamic: null,
	// an object, a box) or an Int or a Float encoded; converted to and from
	// other types by FnLower.coerce (ETag, EUntag), never read as a reference
	// as it is (hxmc.ir.TagCheck)
	RTag;
	RType; // Class<T> / Enum<T>: a runtime type descriptor
	RNative(path:String); // instance of an extern class, implemented by the runtime
}

class ClassInfo {
	public var id:Int; // preorder number: subclasses are in [id, lastDescendant]
	public var lastDescendant:Int;
	public var name:String; // Haxe dot path
	public var ident:String; // the prefix of its symbols
	public var sup:Null<ClassInfo>;
	public var fields:Array<{name:String, ty:Ty, ?compact:Bool}> = []; // including inherited (the class is the header's type index)
	// @:hxmc.compact (on the class or a superclass): its own reference fields
	// are 4-byte compressed references where the target has a 32 GB heap window
	// (Facts.layout decides per field; compact: the field's class asked for it)
	public var compact = false;
	// properties without storage that Dynamic access and reflection read as
	// fields (@:hxmc.lengthOf("f"): the length of the NativeArray field f;
	// Facts gives them a field entry of kind L), including inherited ones
	public var derived:Array<{name:String, of:String}> = [];
	public var locs:Vector<Int>; // per field: its slot, or for Int/Bool and a compressed reference its 4-byte index (packed two per slot; Facts.layout; a compressed reference's has Facts.COMPACT set)
	public var nslots:Int;
	public var methods:Map<String, FuncInfo> = new Map(); // own implementations
	public var ctor:Null<FuncInfo>;
	public var tindex:Int = -1;
	public var isInterface = false;
	public var ifaces:Array<ClassInfo> = []; // implemented interfaces, including inherited ones
	// statics reachable through the class value (Dynamic access, Reflect): set once
	// the class is used as a value, in the order Type.getClassFields lists them
	// (Lower.reflectStatics); Reach keeps those live code can reach (null: no
	// live code has the class value)
	public var statics:Null<Array<StaticEntry>> = null;
	// what Type.createInstance calls on a new instance of the class, with the
	// arguments: its constructor (a superclass's when it has none), or that
	// constructor's entry for dynamic calls (numbers and Bools with default
	// values nullable: Lower.defaultsEntry); fn null: no constructor at all
	// (the call throws, as Eval's fails). Set for every class once the program
	// can call Type.createInstance (Lower.makers); Reach keeps it where live
	// code can have the class value (null: none)
	public var maker:Null<{fn:Null<FuncInfo>}> = null;
	// @:keep written on the class or one of its fields, or @:keepSub on a
	// superclass or an interface (Lower): Type.resolveClass finds it (Reach)
	public var keep = false;
	// of another target (@:hxmc.android, @:hxmc.ios, @:hxmc.os, @:hxmc.wasm,
	// @:hxmc.native: Lower.ofTarget): only live code making it or using its
	// class value makes Type.resolveClass find it (Reach)
	public var otherTarget = false;
	// Type.resolveClass does not find it: live code can resolve classes by
	// name, and this one is none it can name (Reach; Facts gives it no name)
	public var unnamed = false;
	// a class extending an Objective-C one (ObjC): the name it is registered
	// as, and its methods Objective-C can call (ObjC.imps)
	// (and of its Haxe subclasses): the name it is registered as, the name of
	// the first such class (whose instance variable and its offset's cell
	// every subclass shares), its methods Objective-C can call (ObjC.imps),
	// the function registering it (ObjC.REGISTER)
	public var objc:Null<ObjCClass> = null;
	// a class implementing COM interfaces (Com; Windows only): the symbol of
	// its descriptor function (its own, or the nearest superclass's that
	// implements interfaces), which its constructors call
	public var com:Null<String> = null;
	// a class implementing Java interfaces (Jni; Linux, Android and macOS):
	// the symbol of its descriptor function (its own, or the nearest
	// superclass's that implements interfaces), which its constructors call,
	// and its own proxy (what the manifest lists: Jni.manifest)
	public var jni:Null<String> = null;
	public var jniProxy:Null<JniProxy> = null;
	// its own fields holding ids (ObjC: their stores retain, its death releases them)
	public var idFields:Array<String> = [];
	// its own fields holding weak ids (@:hxmc.weak): a cell each, outside the heap
	public var weakFields:Array<String> = [];
	// its own fields holding unowned ids (@:hxmc.unowned): the id itself, no reference held
	public var unownedFields:Array<String> = [];

	public function new(name, ident, sup) {
		this.name = name;
		this.ident = ident;
		this.sup = sup;
	}

	public function fieldIndex(n:String):Int {
		for (i in 0...fields.length)
			if (fields[i].name == n) return i;
		throw 'no field $n in $name';
	}

	public function findMethod(n:String):Null<FuncInfo> {
		var c = this;
		while (c != null) {
			var m = c.methods.get(n);
			if (m != null) return m;
			c = c.sup;
		}
		return null;
	}
}

// a static reached through its class value (ClassInfo.statics): a function
// (fn), as the closure calling it (clos), or a variable (its global)
typedef StaticEntry = {name:String, clos:Null<LambdaInfo>, fn:Null<FuncInfo>, global:Int};

// a class registered as an Objective-C one (ClassInfo.objc)
// (protocols: the runtime's names of those the class adopts, ObjC.protocols)
typedef ObjCClass = {
	name:String,
	root:String,
	methods:Array<{sel:String, sym:String, types:String}>,
	classMethods:Array<{sel:String, sym:String, types:String}>, // on its metaclass (ObjC.imps of its statics)
	protocols:Array<String>,
	register:FuncInfo
};

class EnumInfo {
	public var name:String;
	public var ident:String;
	public var ctors:Vector<CtorInfo> = vector(); // by tag
	public var tindex:Int = -1; // the enum's own descriptor (Enum<T> values)
	// haxe.rtti.Meta's __meta__ through the enum's value, once the enum is used
	// as a value and has metadata (Lower.reflectEnum), as a class's statics
	public var statics:Null<Array<StaticEntry>> = null;
	// @:hxmc.compact: its constructors' arguments are packed as a compact
	// class's fields, Int/Bool and compressed references in 4-byte halves,
	// where the target has compressed references (Facts.layout; CtorInfo.locs)
	public var compact = false;

	public function new(name, ident) {
		this.name = name;
		this.ident = ident;
	}
}

class CtorInfo {
	public var en:EnumInfo;
	public var name:String;
	public var tag:Int;
	public var params:Vector<Ty>; // from slot 0: the tag is the header's type index (Gc.hx)
	public var paramNames:Vector<String> = vector();
	public var global:Int = -1; // singleton for constructors without arguments
	public var tindex:Int = -1;
	// per argument its location (Facts.assignTypes): its slot, an Int's or Bool's
	// 4-byte index; packed (EnumInfo.compact: as ClassInfo.locs, a compressed
	// reference's with Facts.COMPACT) or one slot per argument
	public var locs:Vector<Int>;
	public var nslots:Int = 0;
	public var packed = false; // (locs from Facts.layout: EnumInfo.compact and Lower.compact)
	// packed, of one argument of 4 bytes (an Int, a Bool, a compressed
	// reference): its value is the header alone, the argument in its upper
	// half (location -1, a 4-byte index; nslots 0), where an object's
	// identity hash is otherwise (Facts.assignTypes, hxmc.rt.Types.headerArg)
	public var header = false;

	public function new(en, name, tag, params) {
		this.en = en;
		this.name = name;
		this.tag = tag;
		this.params = params;
	}
}

// An anonymous structure layout: the fields of an object literal, sorted by name.
class ShapeInfo {
	public var id:Int;
	public var fields:Vector<{name:String, ty:Ty}>; // slot 0 = dynamic overflow fields, then these
	public var tindex:Int = -1;
	public var locs:Vector<Int>; // as ClassInfo.locs
	public var nslots:Int;

	public function new(id, fields) {
		this.id = id;
		this.fields = fields;
	}

	public function slot(name:String):Int {
		for (i in 0...fields.length)
			if (fields[i].name == name) return i + 1;
		return -1;
	}
}

// A function signature by C representation: i (Int), b (Bool), f (Float),
// p (any reference), v (Void). Closures of the same representation are
// interchangeable; others need an adapter (FnLower.coerce).
class SigInfo {
	public var id:Int;
	public var args:Vector<Ty>;
	public var ret:Ty;
	public var key:String;

	public function new(id, args, ret, key) {
		this.id = id;
		this.args = args;
		this.ret = ret;
		this.key = key;
	}
}

// A closure environment type: the captured values after the code pointer.
class LambdaInfo {
	public var id:Int;
	public var sig:SigInfo;
	public var captures:Vector<Local>;
	public var fn:FuncInfo;
	public var tindex:Int = -1;

	public function new(id, sig, captures, fn) {
		this.id = id;
		this.sig = sig;
		this.captures = captures;
		this.fn = fn;
	}
}

// (its references 4 bytes: docs/hxmc.md, "Compressed references")
@:hxmc.compact class Local {
	public var id:Int;
	public var name:String;
	public var ty:Ty;

	public function new(id, name, ty) {
		this.id = id;
		this.name = name;
		this.ty = ty;
	}
}

// (its references 4 bytes: docs/hxmc.md, "Compressed references")
@:hxmc.compact class FuncInfo {
	public var name:String;
	public var args:Array<Local> = [];
	public var ret:Ty = TVoid;
	// it returns a struct (ret, TStruct): the last argument is the address
	// the caller wants it at, which it also returns
	public var sret = false;
	// entered from C with these C types (a @:hxmc.callback's wrapper taking
	// or returning structs by value, Lower.callback): MirBuild receives the
	// arguments and returns the result by the ABI's rules (CAbi); a struct
	// argument is then the address of its memory, as is the result
	public var cAbi:Null<hxmc.ir.CInterop.CSig>;
	public var locals:Array<Local> = [];
	public var body:Vector<Stmt> = vector();
	public var selfClass:Null<ClassInfo>; // instance method: args[0] is `this`, typed as the root object
	public var lambda:Null<LambdaInfo>; // closure body: args[0] is the closure
	public var dispatchSel:Int = -1;
	// an instance method with default values for numbers or Bools: its entry
	// in the method table (dynamic and structural calls, DataGen.types),
	// those arguments nullable and filled in when null (Lower.defaultsEntry)
	public var dfltEntry:Null<FuncInfo>;
	public var hasTry:Bool = false;
	// a foreign exception passes its frame (Unwind.PASS: no personality): an
	// entry Objective-C calls, which raises one (ObjC.entry)
	public var foreignPasses:Bool = false;
	public var noGc:Bool = false; // no ordinary GC points (Facts.findNoGc); safe regions still permit concurrent movement
	// it may write a static or a thread-local static (Facts.findWritesStatics:
	// false only for a kernel that provably writes none; Opt keeps scalar
	// statics across a call of one that writes none, MIns.keepsStatics)
	public var writesStatics:Bool = true;
	// the memory classes (Opt.MOther...) it may write, its callees' included
	// (Facts.findEffects; -1: unknown, every class): MIns.kills of its calls
	public var writes:Int = -1;
	// it calls rt_blocking_enter (blocksHere), or a function that does
	// (blocks): another thread may collect while it runs (Facts.findNoGc)
	public var blocks:Bool = false;
	public var blocksHere:Bool = false;
	// (Facts: what a scan of its body found, made once: a program lowered in
	// steps, interp.MirMacros, makes its facts again at each step)
	public var gcScan:Null<GcScan> = null;
	// the native code of the compiler lowering it runs it, and its body was
	// not typed (@:hxmc.hostCode, Lower.hostCode): no body here, never
	// compiled nor inlined; its gcScan says what that code does
	public var hostCode:Bool = false;
	public var rawChecked:Bool = false;
	// declared @:hxmc.unsafe, @:hxmc.kernel or @:hxmc.blocking: Facts.findNoGc
	// fails the build unless noGc
	public var declNoGc:Bool = false;
	public var declUnsafe:Bool = false; // declared @:hxmc.unsafe (errors name the attribute written)
	// declared @:hxmc.kernel or @:hxmc.blocking: its body touches no GC value
	// and calls only such functions (Facts.kernelCulprit)
	public var declKernel:Bool = false;
	// of a view: a class declared @:hxmc.kernel @:hxmc.unsafe (StrView), which
	// hands a GC object's layout to kernels (Inline.candidate)
	public var view:Bool = false;
	// declared @:hxmc.blocking (GC-free): its calls run in a safe region
	// (FnLower.inRegion)
	public var declBlocking:Bool = false;
	// the constructor of a @:hxmc.struct class (Lower.structCtor): a kernel
	// may call it when its body is GC-free (Facts.kernelCulprit)
	public var structCtor:Bool = false;
	// @:hxmc.withStacks: live only where the program reads stacks (Reach: its calls are dropped otherwise)
	public var withStacks:Bool = false;
	public var pos:Null<core.Globals.Pos>; // the declaration (errors)
	public var display:Null<String>; // its Haxe name, pack.Class.field (errors)
	// declared @:hxmc.collects: it runs the collector (the entries of a
	// collector written in Haxe, whose code is otherwise no-GC): never noGc
	public var collects:Bool = false;
	public var polled:Bool = false; // (Safepoints: its polls added, once)
	public var cSymbol:Null<String>; // @:hxmc.export: the symbol (the runtime's C code calls it)
	// a @:hxmc.callback's entry (Lower.callback): C finds cSymbol only through
	// an address live code takes (Callback.addr, a typed binding's callback
	// parameter: Mem.sym of it), so Reach makes it live there, not a root
	public var callback:Bool = false;
	// (Facts) of the runtime's exports: the families hxmc.ir.RuntimeSymbols
	// lists it for, which MirWriter.call checks; -1: not the runtime's
	public var rtFamilies:Int = -1;
	// the Haxe module the function comes from (dot path): hxmc compiles the
	// functions of a module into one object
	public var module:String;
	public var nlambdas = 0; // closures created in this function (their names: <name>__lambda<k>)

	public function new(name, module) {
		this.name = name;
		this.module = module;
	}
}

// (its references 4 bytes: docs/hxmc.md, "Compressed references")
@:hxmc.compact enum Ex {
	EInt(v:Int);
	EF64(v:Float);
	EStr(s:String); // a literal, statically allocated
	ENull(t:Ty);
	ELocal(l:Local);
	EGlobal(g:Int, t:Ty);
	EBin(op:BinOp, a:Ex, b:Ex);
	ENot(a:Ex);
	EConv(op:ConvOp, a:Ex);
	EBox(t:Ty, a:Ex); // scalar -> Dynamic box (cached for small ints)
	EUnbox(t:Ty, a:Ex); // Dynamic or Null<T> -> scalar (null gives 0)
	ETag(t:Ty, a:Ex); // an Int or a Float (t) -> a type parameter's word (RTag), inline
	// a type parameter's word -> the scalar t (a word of its kind decoded
	// inline; the other kind, a box: by the runtime, which allocates
	// nothing), or -> Dynamic (t a reference: a scalar's word boxed, impure
	// as EBox is)
	EUntag(t:Ty, a:Ex);
	EField(c:ClassInfo, idx:Int, obj:Ex);
	// the address of a struct field's memory in an object (a raw heap
	// address: valid until the next GC point, Facts.checkRawAddresses)
	EFieldAddr(c:ClassInfo, idx:Int, obj:Ex);
	// structural field read, converted to t; hint: the layout of an object
	// literal of the static type (read directly when the object has it)
	EAnonGet(name:String, t:Ty, obj:Ex, hint:Null<ShapeInfo>);
	ECast(t:Ty, e:Ex); // unchecked
	EInstOf(c:ClassInfo, e:Ex);
	EEnumTag(e:Ex, en:Null<EnumInfo>); // en: the value's enum when known
	EEnumParam(c:CtorInfo, idx:Int, e:Ex);
	EArrLen(a:Ex);
	EArrGet(elem:Ty, a:Ex, i:Ex);
	EArrGetU(elem:Ty, a:Ex, i:Ex); // an Array-backed haxe.ds.Vector: no bounds check (out of range is unspecified)
	EBoxGet(t:Ty, b:Ex);
	ECapture(l:LambdaInfo, idx:Int, clos:Ex);
	EType(t:TypeRef); // runtime type descriptor (Class<T>, Enum<T> values)
	// impure: only as the value of SSet / SExpr
	ECall(f:FuncInfo, args:Vector<Ex>);
	ECallDispatch(sel:Int, sig:SigInfo, args:Vector<Ex>); // virtual and interface calls
	ECallClos(s:SigInfo, clos:Ex, args:Vector<Ex>);
	ECallAnon(name:String, s:SigInfo, obj:Ex, args:Vector<Ex>); // obj.name(args) through a structural type: a method or a closure field
	ECallHost(name:String, args:Vector<Ex>, ret:Ty); // runtime function (hxmc.rt)
	ENewObj(c:ClassInfo); // zeroed instance; the constructor is called separately
	ENewEnum(c:CtorInfo, args:Vector<Ex>);
	ENewArr(elem:Ty, values:Vector<Ex>);
	ENewClos(l:LambdaInfo, captures:Vector<Ex>);
	ENewBox(t:Ty, v:Ex);
	ENewAnon(s:ShapeInfo, values:Vector<Ex>);
}

enum TypeRef {
	TRClass(c:ClassInfo);
	TREnum(e:EnumInfo);
	TRBuiltin(name:String); // String, Int, Float, Bool, Array, Dynamic, ...
}

enum ConvOp {
	I2F; // Int -> Float
	F2I; // Float -> Int, truncating (Std.int)
	FNeg;
	I2L; // Int -> Int64
	L2I; // Int64 -> Int, the low 32 bits
	L2F;
	F2L; // truncating
	LNeg;
}

enum BinOp {
	Add;
	Sub;
	Mul;
	Mod;
	And;
	Or;
	Xor;
	Shl;
	Shr;
	UShr;
	Eq;
	Ne;
	Lt;
	Le;
	Gt;
	Ge;
	RefEq;
	RefNe;
	FAdd;
	FSub;
	FMul;
	FDiv;
	FMod;
	FEq;
	FNe;
	FLt;
	FLe;
	FGt;
	FGe;
	// Int64 (wrapping; shift counts are Int)
	LAdd;
	LSub;
	LMul;
	LDiv;
	LMod;
	LAnd;
	LOr;
	LXor;
	LShl;
	LShr;
	LUShr;
	LEq;
	LNe;
	LLt;
	LLe;
	LGt;
	LGe;
	// Std.int(a / b) of Ints, truncating: b == 0 gives 0, b == -1 gives -a
	// (wrapping), as the Float quotient converted does (FnLower.intrinsicStatic:
	// b a constant)
	Div;
}

// (its references 4 bytes: docs/hxmc.md, "Compressed references")
@:hxmc.compact enum Stmt {
	SSet(l:Local, e:Ex);
	SExpr(e:Ex);
	SSetField(c:ClassInfo, idx:Int, obj:Ex, v:Ex);
	SAnonSet(name:String, t:Ty, obj:Ex, v:Ex);
	SArrSet(elem:Ty, a:Local, i:Ex, v:Ex);
	SArrPush(elem:Ty, a:Local, v:Ex);
	SBoxSet(t:Ty, b:Ex, v:Ex);
	SSetGlobal(g:Int, v:Ex);
	SIf(c:Ex, a:Vector<Stmt>, b:Vector<Stmt>);
	SLoop(body:Vector<Stmt>); // infinite; left with SBreak
	SBreak;
	SContinue;
	SSwitch(e:Ex, cases:Vector<IrCase>, def:Vector<Stmt>);
	SReturn(e:Null<Ex>);
	SThrow(e:Ex);
	STry(body:Vector<Stmt>, catches:Vector<IrCatch>);
	// (Lower.lines) the code of the statements that follow comes from
	// this line of the source (the typed AST's position); nothing else: every
	// pass steps over it, so the code is the same as without it
	SPos(file:String, line:Int);
}

// a case of SSwitch: its values and its body
typedef IrCase = {values:Vector<Int>, body:Vector<Stmt>};

// a catch of STry: its test of the exception (null: any), the local it is
// bound to, its body
typedef IrCatch = {test:Null<Ex->Ex>, l:Local, body:Vector<Stmt>};

// the Java proxy of a Haxe class implementing Java interfaces (Jni.manifest):
// its class, the Haxe class, the interfaces it implements, its methods (each
// one's Java name and signature, and the native method its Java body calls),
// the descriptor function (live: the class is)
typedef JniProxy = {proxy:String, haxe:String, interfaces:Array<String>, methods:Array<{name:String, sig:String, native:String}>, desc:FuncInfo};

class Program {
	public var classes:Array<ClassInfo> = [];
	public var interfaces:Array<ClassInfo> = [];
	public var enums:Array<EnumInfo> = [];
	public var shapes:Array<ShapeInfo> = [];
	public var funcs:Array<FuncInfo> = [];
	public var sigs:Array<SigInfo> = [];
	public var lambdas:Array<LambdaInfo> = [];
	public var selectors:Array<{name:String, sig:SigInfo}> = [];
	// (tls: a @:hxmc.threadLocal static, its symbol: one per thread, outside rt_globals)
	// (bss: a @:hxmc.bss static, its block's size and symbol: the value is the block's address)
	// (exp: a scalar static's symbol, @:hxmc.export: data that generated code and the runtime read by name)
	public var globals:Array<{ty:Ty, init:Null<CtorInfo>, name:String, ?tls:String, ?bss:Int, ?sym:String, ?exp:String}> = [];
	public var inits:Array<FuncInfo> = []; // static initializers, run before main
	public var main:FuncInfo;
	// haxe.EntryPoint.run, run after main when the program keeps it (the event
	// loop: Finalization.maybeAddEntrypoint puts it in com.main.mainExpr, which
	// hxmc does not lower)
	public var entryRun:Null<FuncInfo> = null;
	public var roots:Array<FuncInfo> = []; // live whatever reaches them (Reach)
	// (Reach) the live functions and the selectors live code dispatches on; null: all
	public var live:Null<Map<FuncInfo, Bool>> = null;
	// (Reach) whether the program reads stacks (haxe.NativeStackTrace.toHaxe live, or -D hxmc.stacks): the table of its functions and lines (hxmc.StackTable)
	public var stacks = false;
	public var liveSelectors:Null<Vector<Bool>> = null;
	// (Options.safepoints) polls added after the no-GC functions are known (hxmc.ir.Safepoints);
	// null: when the program starts threads (Safepoints.on)
	public var safepoints:Null<Bool> = false;

	public function new() {}

	public inline function isLive(f:FuncInfo):Bool
		return live == null || live.exists(f);

	var sigKeys = new Map<String, SigInfo>();

	// a signature's key: a letter per argument (Ir.repr), '_' and the
	// result's, which the runtime reads (rt_sig_keys: Dyn.sigArgs,
	// closOfSig, anonCallSlow); then, when structs are among them, '|' and
	// their names in order (sigLetters drops them), as 's' is every struct's
	// letter: (Owner, Size) -> Void and (Owner, Range) -> Void are two
	// signatures, each passing its own struct (the second was the first's,
	// "the struct Range used as the struct Size"). A closure of such a
	// signature never reaches the runtime's dynamic calls (FnLower.coerce)
	public static function sigKey(args:Array<Ty>, ret:Ty):String {
		var b = new StringBuf();
		for (a in args)
			b.add(Ir.repr(a));
		b.add("_");
		b.add(Ir.repr(ret));
		var sep = "|";
		for (t in args.concat([ret]))
			switch t {
				case TStruct(n, _):
					b.add(sep);
					b.add(n);
					sep = ",";
				case _:
			}
		return b.toString();
	}

	// the letters of a signature's key, without its structs' names (sigKey)
	public static function sigLetters(key:String):String {
		var i = key.indexOf("|");
		return i < 0 ? key : key.substr(0, i);
	}

	// the signature of this key, if the program has one (no new one made:
	// MemLower's threads read it, Ir.anonAlternatives)
	public function sigOf(key:String):Null<SigInfo>
		return sigKeys.get(key);

	public function sig(args:Array<Ty>, ret:Ty):SigInfo {
		var key = sigKey(args, ret);
		var s = sigKeys.get(key);
		if (s != null) return s;
		var norm = (t:Ty) -> Ir.isWord(t) ? TRef(RTag) : Ir.isRef(t) ? TRef(RAny) : t;
		var nargs = new Vector<Ty>(args.length);
		for (k in 0...args.length)
			nargs[k] = norm(args[k]);
		s = new SigInfo(sigs.length, nargs, norm(ret), key);
		sigs.push(s);
		sigKeys.set(key, s);
		return s;
	}

	var shapeKeys = new Map<String, ShapeInfo>();

	public function shape(fields:Array<{name:String, ty:Ty}>):ShapeInfo {
		// (by name: sorted when they are not already)
		var sorted = true;
		for (i in 1...fields.length)
			if (!(fields[i - 1].name < fields[i].name)) {
				sorted = false;
				break;
			}
		var fs = fields;
		if (!sorted) {
			fs = fields.copy();
			fs.sort((a, b) -> a.name < b.name ? -1 : a.name > b.name ? 1 : 0);
		}
		var b = new StringBuf();
		for (i in 0...fs.length) {
			if (i > 0) b.add(",");
			b.add(fs[i].name);
			b.add(":");
			b.add(Ir.repr(fs[i].ty));
		}
		var key = b.toString();
		var s = shapeKeys.get(key);
		if (s != null) return s;
		s = new ShapeInfo(shapes.length, Vector.fromArrayCopy(fs));
		shapes.push(s);
		shapeKeys.set(key, s);
		return s;
	}
}

class Ir {
	public static function repr(t:Ty):String
		return switch t {
			case TI32 | TU8: "i";
			case TBool: "b";
			case TF64: "f";
			case TI64: "l";
			case TId: "l"; // (an i64: the same signatures and kinds)
			case TVoid: "v";
			case TRef(RTag | RNull(TI32 | TF64)): "t";
			case TRef(_): "p";
			case TStruct(_): "s";
		}

	public static function isRef(t:Ty):Bool
		return t.match(TRef(_));

	// a tagged word (hxmc.rt.Tagged): a type parameter's value (RTag), or a
	// Null<Int>'s or Null<Float>'s, which share the representation (null is
	// 0, a number encoded) while their type keeps the number's semantics
	public static function isWord(t:Ty):Bool
		return t.match(TRef(RTag | RNull(TI32 | TF64)));

	public static function isScalar(t:Ty):Bool
		return t == TI32 || t == TBool || t == TF64 || t == TI64 || t == TId;

	// A structural call's signature s (ECallAnon) is the structure's
	// field's, of its type parameters' values (RTag) where it is generic; a
	// class's method found by name (the inline cache, MemLower.callAnon)
	// may have another where only those differ: a generic class's method
	// called where the structure is of concrete types (Iterator<Int>'s next
	// on a haxe.ds.List iterator), a concrete method where the structure is
	// generic (Iterator<T>'s next on an Array's iterator, whose next returns
	// Dynamic). The other signatures the call takes a method of, converting
	// as it passes and returns (MemLower.callAnon): the result's kind
	// switched (a word for a reference, an Int, a Float; a reference for a
	// word), then every argument and the result a word where it may be (a
	// generic method's). A word is never passed for a method's reference,
	// nor boxed for it (no allocation among the arguments). Where the call
	// takes a reference that may hold a number (Dynamic, a word), a method
	// returning a number too (IntIterator's next as Iterator<Dynamic>'s):
	// its result boxed or encoded after the call.
	public static function anonAlternatives(s:SigInfo):Array<{args:Array<Ty>, ret:Ty}> {
		var args = [for (a in s.args) a];
		var wordable = (t:Ty) -> t == TI32 || t == TF64 || t.match(TRef(_));
		var r = [];
		if (wordable(s.ret)) r.push({args: args, ret: Ir.isWord(s.ret) ? TRef(RAny) : TRef(RTag)});
		if (s.ret.match(TRef(RAny | RTag)))
			for (t in [TI32, TF64, TBool])
				r.push({args: args, ret: t});
		var gen = [for (a in args) wordable(a) ? TRef(RTag) : a];
		var changed = false;
		for (i in 0...args.length)
			if (Ir.repr(gen[i]) != Ir.repr(args[i])) changed = true;
		if (changed) r.push({args: gen, ret: wordable(s.ret) ? TRef(RTag) : s.ret});
		return r;
	}

	// the type of an expression's value (what MirBuild gives the Mir value
	// it makes: MIns.vty)
	public static function typeOf(e:Ex):Ty
		return switch e {
			case EInt(_): TI32;
			case EF64(_): TF64;
			case EStr(_): TRef(RStr);
			case ENull(t) | EGlobal(_, t) | EUnbox(t, _) | EUntag(t, _) | EAnonGet(_, t, _, _) | ECast(t, _) | EBoxGet(t, _) | ECallHost(_, _, t): t;
			case ELocal(l): l.ty;
			case EBin(op, _, _):
				switch op {
					case Add | Sub | Mul | Mod | Div | And | Or | Xor | Shl | Shr | UShr: TI32;
					case FAdd | FSub | FMul | FDiv | FMod: TF64;
					case LAdd | LSub | LMul | LDiv | LMod | LAnd | LOr | LXor | LShl | LShr | LUShr: TI64;
					case _: TBool;
				}
			case ENot(_) | EInstOf(_): TBool;
			case EConv(op, _):
				switch op {
					case I2F | FNeg | L2F: TF64;
					case F2I | L2I: TI32;
					case I2L | F2L | LNeg: TI64;
				}
			case EBox(_): TRef(RAny);
			case ETag(_): TRef(RTag);
			case EField(c, idx, _) | EFieldAddr(c, idx, _): c.fields[idx].ty;
			case EEnumTag(_): TI32;
			case EEnumParam(c, idx, _): c.params[idx];
			case EArrLen(_): TI32;
			case EArrGet(elem, _, _) | EArrGetU(elem, _, _): elem;
			case ECapture(l, idx, _): l.captures[idx].ty;
			case EType(_): TRef(RType);
			case ECall(g, _): g.ret;
			case ECallDispatch(_, s, _) | ECallClos(s, _, _) | ECallAnon(_, s, _, _): s.ret;
			case ENewObj(c): TRef(RObj(c));
			case ENewEnum(c, _): TRef(RCtor(c));
			case ENewArr(elem, _): TRef(RArr(elem));
			case ENewClos(l, _): TRef(RClos(l.sig));
			case ENewBox(t, _): TRef(RBox(t));
			case ENewAnon(_): TRef(RAnon);
		}
}

// what Facts.scanGc finds in a function's body: whether it has GC points of
// its own, enters a safe region or takes a raw address; the functions it
// calls, in the order first called; the names it reads or writes by name
typedef GcScan = {gc:Bool, here:Bool, addr:Bool, callees:Array<FuncInfo>, names:Array<String>};
