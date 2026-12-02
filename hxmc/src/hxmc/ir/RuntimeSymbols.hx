package hxmc.ir;

import core.TType;

using core.TFunctions;

// The runtime's symbols that generated code refers to by name, per family of
// targets, and the check that the runtime a program is built with defines
// each of them (docs/hxmc.md, "The symbols generated code calls").
//
// The runtime's modules come into every program through hxmc.rt.Runtime
// (Std imports it), whose imports differ by target; hxmc compiles only the
// functions a program calls, and the @:hxmc.export ones. A symbol generated
// code calls by name but whose module only something else loads is there
// in some programs and not in others: rt_null_access, in Faults (which only
// the native targets' Start loads), was missing from a WebAssembly program
// that loaded nothing else bringing Faults in ("wasm: undefined:
// rt_null_access"). So every build (Main.generate) checks each symbol of
// its family against what the modules Runtime.hx imports for the target
// define (parsed with the build's defines: the typed program keeps no
// imports), whether or not this program calls it; it costs a parse of
// Runtime.hx and a look at those modules' statics, and changes nothing that
// is written.
//
// The list is kept by hand, next to the generators; MirWriter.call fails
// the build when generated code calls an exported function of the runtime
// that it does not list for the family, so a new one cannot be left out
// (the few fixed references elsewhere are listed below by where they are).
// A symbol generated code refers to only under a define or feature has
// `when`, the generator's own condition (Lower's statics, set before the
// check), and is required only then (a module
// Runtime.hx imports under a define, #if hxmc.census, is seen only with it,
// so what only it defines takes that condition); one the
// target's linker, C library or DataGen defines is not the runtime's and
// is not here (rt_types and the program's tables, _setjmp, memcpy and
// floor, wasm32's linker cells and thread-local globals, rt_throw and the
// other builtins of LinkWasm, the stubs hxmc_zero, hxmc_frame, hxmc_strip,
// hxmc_call_on_stack and hxmc_tls_base). The names the lowering makes from
// the std's externs (String_toUpperCase, Math_sin, ...) are not either: a
// missing implementation fails the build of a program that calls it, by
// its name.
class RuntimeSymbols {
	// target families
	public static inline var NATIVE = 1; // machine code over linear memory (x86-64 and arm64, every system)
	public static inline var WASM32 = 2; // wasm32-wasi over linear memory
	static inline var LINEAR = NATIVE | WASM32;

	// how the runtime defines a symbol
	// an @:hxmc.export function: called by its symbol (compiled in every program)
	public static inline var FUNC = 0;
	// a Haxe implementation, @:hxmc.export or @:hxmc.host, of a function the
	// lowering calls (ECallHost), which Lower.bindHosts binds to it (unbound,
	// the call stays one by the name, which nothing defines)
	public static inline var IMPL = 1;
	// an @:hxmc.export static variable: read by its symbol
	public static inline var DATA = 2;
	// a @:hxmc.threadLocal("symbol") static: read by its symbol
	public static inline var TLS = 3;

	static function nullChecks():Bool
		return Lower.nullChecks;

	static function verifyTags():Bool
		return Lower.verifyTags;

	static function boundsThrow():Bool
		return Lower.bounds == Lower.BOUNDS_THROWS;

	static function interp():Bool
		return Lower.interp;

	static function gcLow():Bool
		return Lower.gcLow;

	// (COM: Windows only, hxmc.rt.ComKind)
	static function windows():Bool
		return Lower.targetOs == 2;

	static function notWindows():Bool
		return Lower.targetOs != 2;

	// (Apple's systems: hxmc.rt.OsVersion)
	static function apple():Bool
		return Lower.targetOs == 1;

	// (JNI: Linux, Android and macOS, hxmc.rt.JniKind)
	static function jni():Bool
		return Jni.available();

	static function notJni():Bool
		return !Jni.available();

	public static final SYMBOLS:Array<RuntimeSymbol> = [
		// MirBuild (and DataGen through its builders)
		{sym: "rt_init", kind: FUNC, families: LINEAR, by: "DataGen.mainBody: main, _start"},
		{sym: "rt_run_main", kind: FUNC, families: NATIVE, by: "DataGen.mainBody: main"},
		{sym: "rt_cstack_lo", kind: FUNC, families: WASM32, by: "DataGen.mainBody: _start"},
		{sym: "rt_cstack_top", kind: FUNC, families: WASM32, by: "DataGen.mainBody: _start"},
		{sym: "rt_main_done", kind: FUNC, families: WASM32, by: "DataGen.mainBody: _start"},
		// (wasm32: LinkWasm's builtin, which calls hx_uncaught)
		{sym: "rt_throw", kind: FUNC, families: NATIVE, by: "MirBuild: a throw, a catch's rethrow"},
		{sym: "hx_uncaught", kind: FUNC, families: WASM32, by: "LinkWasm's rt_throw: no handler"},
		{sym: "rt_null_access", kind: FUNC, families: NATIVE, by: "Faults.redirect: a fault's target; MemLower.nullBlock with -D hxmc.null-checks=1"},
		{sym: "rt_null_access", kind: FUNC, families: WASM32, by: "MemLower.nullBlock", when: nullChecks},
		// (an interpreted function's entry stub; the code a Mir host loads, MirRun, MirMacros)
		{sym: "hxmc_interp_enter", kind: FUNC, families: NATIVE, by: "InterpGen: an interpreted function's entry stub", when: interp},
		{sym: "hxmc_interp_pool_enter", kind: FUNC, families: NATIVE, by: "interp.InterpAbi: the entries' pools of a Mir host", when: interp},
		{sym: "rt_stack_overflow", kind: FUNC, families: WASM32, by: "MirWriter.raiseHw: the shadow stack's end"},
		{sym: "rt_poll", kind: FUNC, families: NATIVE, by: "Safepoints: a loop's or a function's poll (threads, or -D hxmc.safepoints=1)"},
		{sym: "rt_cstack_overflow", kind: FUNC, families: WASM32, by: "WasmGen: a frame's prologue"},
		{sym: "rt_blocking_enter", kind: FUNC, families: NATIVE, by: "MirBuild.cCall: a C call's safe region"},
		{sym: "rt_blocking_leave", kind: FUNC, families: NATIVE, by: "Lower.callback: a callback's wrapper leaves the caller's safe region; DataGen.objcCaught: a message's, which an Objective-C exception left"},
		{sym: "rt_callback_begin", kind: FUNC, families: NATIVE, by: "Lower.callback: a callback's wrapper leaves the caller's safe region, if it was in one"},
		{sym: "rt_callback_end", kind: FUNC, families: NATIVE, by: "Lower.callback: a callback's wrapper takes the caller's state back"},
		{sym: "rt_blocking_restore", kind: FUNC, families: NATIVE, by: "MirBuild.cCall, FnLower.cCall: the end of a C call's safe region"},
		{sym: "rt_objc_peer_add", kind: FUNC, families: NATIVE, by: "FnLower.objcSuperNew: a Haxe class's Objective-C object made"},
		{sym: "rt_objc_peer_get", kind: FUNC, families: NATIVE, by: "ObjC.imp: a method's entry finds its Haxe object"},
		{sym: "rt_objc_own", kind: FUNC, families: NATIVE, by: "FnLower.run: a constructor registers its object's id fields"},
		{sym: "rt_objc_own_weak", kind: FUNC, families: NATIVE, by: "FnLower.objcOwnFields: a constructor registers its object's weak id fields"},
		{sym: "rt_objc_weak_cell", kind: FUNC, families: NATIVE, by: "FnLower.assign: a weak id field's first store"},
		{sym: "rt_objc_box", kind: FUNC, families: NATIVE, by: "FnLower.coerce: an id where a reference goes"},
		{sym: "rt_objc_unbox", kind: FUNC, families: NATIVE, by: "FnLower.coerce: a boxed id"},
		{sym: "rt_os_at_least", kind: IMPL, families: NATIVE, by: "FnLower.available: hxmc.Platform.supports' test at run time", when: apple},
		{sym: "rt_objc_is", kind: FUNC, families: NATIVE, by: "FnLower.objcTestDyn: a caught value's or a Dynamic's test of an Objective-C class"},
		{sym: "rt_objc_block_new", kind: FUNC, families: NATIVE, by: "FnLower.blockOf: a function made a block"},
		{sym: "rt_objc_block_get", kind: FUNC, families: NATIVE, by: "ObjC.invoke: a block's invoke finds its closure"},
		{sym: "rt_objc_block_fn", kind: FUNC, families: NATIVE, by: "ObjC.blockFunction: a block made of a function is that function again"},
		{sym: "rt_objc_attach", kind: FUNC, families: NATIVE, by: "ObjC.invoke: a block called on a thread the runtime did not start"},
		{sym: "rt_objc_raise", kind: FUNC, families: NATIVE, by: "ObjC.imps, ObjC.invoke, FnLower.objcAdoptBody: an exception leaving a Haxe method, block or constructor Objective-C called"},
		{sym: "rt_objc_raising", kind: FUNC, families: NATIVE, by: "ObjC.entry: the exception it raises"},
		{sym: "rt_objc_unpaired", kind: FUNC, families: NATIVE, by: "ObjC.imps: a method sent to an object Objective-C made without its Haxe object"},
		{sym: "rt_objc_caught", kind: FUNC, families: NATIVE, by: "DataGen.objcCaught: an Objective-C exception reaching a Haxe frame"},
		{sym: "rt_objc_personality", kind: FUNC, families: NATIVE, by: "LinkMachO: the Haxe functions' personality in a program with Objective-C"},
		{sym: "rt_objc_dealloc_watch", kind: FUNC, families: NATIVE, by: "FnLower.objcDeallocWatch: an object whose class overrides dealloc"},
		{sym: "rt_objc_adopt", kind: FUNC, families: NATIVE, by: "FnLower.objcAdopt: the object an initializer Objective-C sent makes the Haxe object of"},
		{sym: "rt_objc_dealloc_defer", kind: FUNC, families: NATIVE, by: "ObjC.entry: an Objective-C mode class's dealloc sent where Haxe code cannot run"},
		{sym: "rt_weak_new", kind: FUNC, families: NATIVE, by: "FnLower.ivarStore: a weak Haxe value's first store in an Objective-C mode class's instance variable"},
		{sym: "rt_weak_get", kind: FUNC, families: NATIVE, by: "FnLower.ivarLoad: a weak Haxe value read"},
		{sym: "rt_weak_set", kind: FUNC, families: NATIVE, by: "FnLower.ivarStore: a weak Haxe value stored"},
		{sym: "rt_com_unavailable", kind: IMPL, families: LINEAR, by: "FnLower.comUnavailable: a COM operation on another system than Windows", when: notWindows},
		{sym: "rt_foreign_attach", kind: FUNC, families: NATIVE, by: "Com.entry: a COM thunk called on a thread the runtime did not start"},
		{sym: "rt_foreign_leave", kind: FUNC, families: NATIVE, by: "Com.entry: a COM thunk returns (the thread's calls put off run)"},
		// COM (hxmc.rt.ComKind, Windows only)
		{sym: "rt_com_ptr", kind: IMPL, families: NATIVE, by: "FnLower.comCall: the interface pointer of a COM value", when: windows},
		{sym: "rt_com_fail", kind: IMPL, families: NATIVE, by: "FnLower.comCall: a failed HRESULT thrown", when: windows},
		{sym: "rt_com_adopt", kind: IMPL, families: NATIVE, by: "FnLower.comCall: an [out, retval] interface pointer made a value", when: windows},
		{sym: "rt_com_wstr", kind: IMPL, families: NATIVE, by: "FnLower.comCall: a String argument's LPCWSTR", when: windows},
		{sym: "rt_com_wstr_free", kind: IMPL, families: NATIVE, by: "FnLower.comCall: a String argument's LPCWSTR freed", when: windows},
		{sym: "rt_com_wstr_take", kind: IMPL, families: NATIVE, by: "FnLower.comCall: an [out, retval] LPWSTR made a String", when: windows},
		{sym: "rt_com_bstr", kind: IMPL, families: NATIVE, by: "FnLower.comCall, comThunkBody: a BStr argument's or result's BSTR", when: windows},
		{sym: "rt_com_bstr_free", kind: IMPL, families: NATIVE, by: "FnLower.comCall: a BStr argument's BSTR freed", when: windows},
		{sym: "rt_com_bstr_take", kind: IMPL, families: NATIVE, by: "FnLower.comCall: an [out, retval] BSTR made a String", when: windows},
		{sym: "rt_com_query", kind: IMPL, families: NATIVE, by: "FnLower.comQuery: cast(x, IFoo), Std.isOfType, Std.downcast", when: windows},
		{sym: "rt_com_known", kind: IMPL, families: NATIVE, by: "FnLower.comConstructor: whether the type has its COM descriptor", when: windows},
		{sym: "rt_com_desc", kind: IMPL, families: NATIVE, by: "FnLower.comDescBody: a class's COM descriptor", when: windows},
		{sym: "rt_com_vtable", kind: IMPL, families: NATIVE, by: "FnLower.comDescBody: an interface's vtable", when: windows},
		{sym: "rt_com_iface_iid", kind: IMPL, families: NATIVE, by: "FnLower.comDescBody: a base's IID an interface answers", when: windows},
		{sym: "rt_com_register", kind: IMPL, families: NATIVE, by: "FnLower.comDescBody: the descriptor of a type", when: windows},
		{sym: "rt_com_self", kind: IMPL, families: NATIVE, by: "FnLower.comThunkBody: a thunk finds its Haxe object", when: windows},
		{sym: "rt_com_wrap", kind: IMPL, families: NATIVE, by: "FnLower.comThunkBody: an interface pointer argument made a value", when: windows},
		{sym: "rt_com_out", kind: IMPL, families: NATIVE, by: "FnLower.comThunkBody: an interface result given to COM (+1)", when: windows},
		{sym: "rt_com_wstr_string", kind: IMPL, families: NATIVE, by: "FnLower.comThunkBody: an LPCWSTR argument made a String", when: windows},
		{sym: "rt_com_wstr_out", kind: IMPL, families: NATIVE, by: "FnLower.comThunkBody: a String result given to COM (CoTaskMemAlloc)", when: windows},
		{sym: "rt_com_bstr_string", kind: IMPL, families: NATIVE, by: "FnLower.comThunkBody: a BSTR argument made a String", when: windows},
		{sym: "rt_com_hresult", kind: IMPL, families: NATIVE, by: "FnLower.comThunkBody: the HRESULT of an exception a Haxe method threw to COM", when: windows},
		{sym: "rt_jni_unavailable", kind: IMPL, families: LINEAR, by: "FnLower.jniUnavailable: a Java operation where there is no JNI", when: notJni},
		// JNI (hxmc.rt.JniKind: Linux, Android, macOS)
		{sym: "rt_jni_enter", kind: IMPL, families: NATIVE, by: "FnLower.jniInvoke, jniFieldOf: the thread's JNIEnv, a local frame pushed", when: jni},
		{sym: "rt_jni_leave", kind: IMPL, families: NATIVE, by: "FnLower.jniInvoke, jniField, jniSetField: the frame popped, a Java exception thrown", when: jni},
		{sym: "rt_jni_class", kind: IMPL, families: NATIVE, by: "FnLower.jniInvoke, jniFieldOf: a Java class resolved into its cell", when: jni},
		{sym: "rt_jni_member", kind: IMPL, families: NATIVE, by: "FnLower.jniInvoke, jniFieldOf: a method or field ID resolved into its cell", when: jni},
		{sym: "rt_jni_arg", kind: IMPL, families: NATIVE, by: "FnLower.jniRef, jniThunkBody: a Haxe value as a Java reference", when: jni},
		{sym: "rt_jni_result", kind: IMPL, families: NATIVE, by: "FnLower.jniResult, jniThunkBody: a Java reference as a Haxe value", when: jni},
		{sym: "rt_jni_call", kind: IMPL, families: NATIVE, by: "FnLower.jniInvoke: Call<Type>MethodA, NewObjectA", when: jni},
		{sym: "rt_jni_call_f", kind: IMPL, families: NATIVE, by: "FnLower.jniInvoke: Call<Float|Double>MethodA", when: jni},
		{sym: "rt_jni_get", kind: IMPL, families: NATIVE, by: "FnLower.jniField: Get<Type>Field", when: jni},
		{sym: "rt_jni_get_f", kind: IMPL, families: NATIVE, by: "FnLower.jniField: Get<Float|Double>Field", when: jni},
		{sym: "rt_jni_set", kind: IMPL, families: NATIVE, by: "FnLower.jniSetField: Set<Type>Field", when: jni},
		{sym: "rt_jni_set_f", kind: IMPL, families: NATIVE, by: "FnLower.jniSetField: Set<Float|Double>Field", when: jni},
		{sym: "rt_jni_known", kind: IMPL, families: NATIVE, by: "FnLower.jniConstructor: whether the type has its natives' descriptor", when: jni},
		{sym: "rt_jni_desc", kind: IMPL, families: NATIVE, by: "FnLower.jniDescBody: a class's proxy descriptor", when: jni},
		{sym: "rt_jni_native", kind: IMPL, families: NATIVE, by: "FnLower.jniDescBody: a native method of the proxy", when: jni},
		{sym: "rt_jni_register", kind: IMPL, families: NATIVE, by: "FnLower.jniDescBody: the descriptor of a type", when: jni},
		{sym: "rt_jni_self", kind: IMPL, families: NATIVE, by: "FnLower.jniThunkBody: a native finds its Haxe object", when: jni},
		{sym: "rt_jni_throw", kind: IMPL, families: NATIVE, by: "FnLower.jniThunkBody: a Haxe exception reaching Java made a Java one", when: jni},
		{sym: "rt_weak_free", kind: FUNC, families: NATIVE, by: "FnLower.objcModeDeallocBody: a weak slot given back at dealloc"},
		{sym: "hxmc_alloc_slow", kind: FUNC, families: LINEAR, by: "MemLower.alloc, DataGen's allocators, x64.Emit, WasmEmitter"},
		{sym: "hxmc_alloc_slow_raw", kind: FUNC, families: LINEAR, by: "MemLower.allocDyn (Mem.allocRaw, Mem.allocArrayRaw)"},
		{sym: "hxmc_barrier_slow", kind: FUNC, families: LINEAR, by: "MirBuild: the write barrier"},
		{sym: "hxmc_mark_slow", kind: FUNC, families: NATIVE, by: "MemLower.markBarrier: the deletion barrier", when: gcLow},
		{sym: "rt_marking", kind: DATA, families: NATIVE, by: "MemLower.markBarrier: the deletion barrier", when: gcLow},
		{sym: "rt_icache_miss", kind: FUNC, families: LINEAR, by: "MirBuild: an inline cache's miss"},
		{sym: "hx_box_int", kind: FUNC, families: LINEAR, by: "MemLower.boxFrom"},
		{sym: "hx_box_bool", kind: FUNC, families: LINEAR, by: "MemLower.boxFrom"},
		{sym: "hx_box_float", kind: FUNC, families: LINEAR, by: "MemLower.boxFrom"},
		{sym: "hx_box_i64", kind: FUNC, families: LINEAR, by: "MemLower.boxFrom"},
		{sym: "hx_unbox_int", kind: FUNC, families: LINEAR, by: "MemLower.unboxTo"},
		{sym: "hx_unbox_bool", kind: FUNC, families: LINEAR, by: "MemLower.unboxTo"},
		{sym: "hx_unbox_float", kind: FUNC, families: LINEAR, by: "MemLower.unboxTo"},
		{sym: "hx_unbox_i64", kind: FUNC, families: LINEAR, by: "MemLower.unboxTo"},
		{sym: "hx_tag_int", kind: FUNC, families: LINEAR, by: "MemLower.untagTo"},
		{sym: "hx_tag_float", kind: FUNC, families: LINEAR, by: "MemLower.untagTo"},
		{sym: "hx_tag_bool", kind: FUNC, families: LINEAR, by: "MemLower.untagTo"},
		{sym: "hx_tag_i64", kind: FUNC, families: LINEAR, by: "MemLower.untagTo"},
		{sym: "hx_tag_box", kind: FUNC, families: LINEAR, by: "MemLower.untagTo"},
		{sym: "hx_tag_eq_slow", kind: FUNC, families: LINEAR, by: "MirBuild.tagEq: == on type parameters' values"},
		{sym: "rt_tagged_access", kind: FUNC, families: LINEAR, by: "MemLower.verifyRef, MirBuild (Mem.addr) with -D hxmc.verify-tags", when: verifyTags},
		{sym: "hx_aget_i_slow", kind: FUNC, families: LINEAR, by: "MirBuild: an Array read's slow path"},
		{sym: "hx_aget_f_slow", kind: FUNC, families: LINEAR, by: "MirBuild: an Array read's slow path"},
		{sym: "hx_aget_l_slow", kind: FUNC, families: LINEAR, by: "MirBuild: an Array read's slow path"},
		{sym: "hx_aget_p_slow", kind: FUNC, families: LINEAR, by: "MirBuild: an Array read's slow path"},
		{sym: "hx_aget_t_slow", kind: FUNC, families: LINEAR, by: "MemLower.arrGet: an Array<T> read's slow path"},
		{sym: "hx_aset_slow", kind: FUNC, families: LINEAR, by: "MirBuild: an Array write's slow path"},
		{sym: "hx_apush_slow", kind: FUNC, families: LINEAR, by: "MirBuild: an Array push's slow path"},
		{sym: "hx_arr_new_n", kind: FUNC, families: LINEAR, by: "MirBuild: an Array literal"},
		{sym: "hx_f2i_slow", kind: FUNC, families: LINEAR, by: "MirBuild: Float to Int out of range"},
		{sym: "hx_narray_get_slow", kind: FUNC, families: LINEAR, by: "MemLower.narrayDyn"},
		{sym: "hx_narray_set_slow", kind: FUNC, families: LINEAR, by: "MemLower.narrayDyn"},
		{sym: "hx_narray_bad_length", kind: FUNC, families: LINEAR, by: "MirBuild: a NativeArray's negative length"},
		{sym: "hx_narray_new_n", kind: FUNC, families: LINEAR, by: "MirBuild: a NativeArray literal (hxmc_narray_lit)"},
		{sym: "hx_anon_get_slow", kind: FUNC, families: LINEAR, by: "MirBuild: a structure's field read"},
		{sym: "hx_anon_set_slow", kind: FUNC, families: LINEAR, by: "MirBuild: a structure's field write"},
		{sym: "hx_anon_call_slow_r", kind: FUNC, families: LINEAR, by: "MemLower.callAnon"},
		{sym: "hx_str_eq_slow", kind: FUNC, families: LINEAR, by: "MirBuild.strEq"},
		{sym: "StringBuf_addChar_slow", kind: FUNC, families: LINEAR, by: "MirBuild.stringBufAddChar"},
		{sym: "hx_array_iterator", kind: FUNC, families: LINEAR, by: "Facts: Array's method table (DataGen)"},
		{sym: "hx_array_kv_iterator", kind: FUNC, families: LINEAR, by: "Facts: Array's method table (DataGen)"},
		{sym: "hx_arrayiter_hasNext", kind: FUNC, families: LINEAR, by: "Facts: the array iterator's method table (DataGen)"},
		{sym: "hx_arrayiter_next", kind: FUNC, families: LINEAR, by: "Facts: the array iterator's method table (DataGen)"},
		{sym: "rt_globals", kind: DATA, families: NATIVE, by: "MirBuild: a static's address; DataGen.mainBody"},
		{sym: "rt_young_start", kind: DATA, families: NATIVE, by: "MirBuild: the write barrier"},
		{sym: "rt_young_end", kind: DATA, families: NATIVE, by: "MirBuild: the write barrier"},
		{sym: "rt_sp", kind: TLS, families: NATIVE, by: "MirBuild: the shadow stack"},
		{sym: "rt_sp_hw", kind: TLS, families: NATIVE, by: "MirWriter.raiseHw"},
		{sym: "rt_hcur", kind: TLS, families: NATIVE, by: "MirBuild.tryStmt"},
		{sym: "rt_exn", kind: TLS, families: NATIVE, by: "MirBuild.tryStmt"},
		{sym: "rt_young_ptr", kind: TLS, families: NATIVE, by: "MemLower.alloc"},
		{sym: "rt_young_limit", kind: TLS, families: NATIVE, by: "MemLower.alloc"},
		{sym: "rt_young_rlimit", kind: TLS, families: NATIVE, by: "MemLower.alloc"},
		// FnLower's calls of the runtime (bound by Lower.bindHosts; MirBuild
		// expands the others: hx_str_eq, the intrinsics); MirBuild.host's
		// hx_dyn_get_fid & co. are reached only where hx_dyn_get & co. are not
		// bound, which this keeps from happening
		{sym: "hx_dyn_get", kind: IMPL, families: LINEAR, by: "FnLower: Dynamic's field read"},
		{sym: "hx_dyn_set", kind: IMPL, families: LINEAR, by: "FnLower: Dynamic's field write"},
		{sym: "hx_dyn_call_field", kind: IMPL, families: LINEAR, by: "FnLower: Dynamic's method call"},
		{sym: "hx_dyn_call", kind: IMPL, families: LINEAR, by: "FnLower: a Dynamic call"},
		{sym: "hx_dyn_aget", kind: IMPL, families: LINEAR, by: "FnLower: Dynamic's index read"},
		{sym: "hx_dyn_aset", kind: IMPL, families: LINEAR, by: "FnLower: Dynamic's index write"},
		{sym: "hx_dyn_op", kind: IMPL, families: LINEAR, by: "FnLower: an operator on Dynamic"},
		{sym: "hx_dyn_eq", kind: IMPL, families: LINEAR, by: "FnLower: == on Dynamic"},
		{sym: "hx_dyn_cmp", kind: IMPL, families: LINEAR, by: "FnLower: < on Dynamic"},
		{sym: "hx_std_string", kind: IMPL, families: LINEAR, by: "FnLower: a value as a String"},
		{sym: "hx_str_or_null", kind: IMPL, families: LINEAR, by: "FnLower: a String as a String"},
		{sym: "hx_str_of_int", kind: IMPL, families: LINEAR, by: "FnLower: an Int as a String"},
		{sym: "hx_str_of_float", kind: IMPL, families: LINEAR, by: "FnLower: a Float as a String"},
		{sym: "hx_str_of_i64", kind: IMPL, families: LINEAR, by: "FnLower: an Int64 as a String"},
		{sym: "hx_str_of_bool", kind: IMPL, families: LINEAR, by: "FnLower: a Bool as a String"},
		{sym: "hx_str_concat", kind: IMPL, families: LINEAR, by: "FnLower: +"},
		{sym: "hx_str_concat3", kind: IMPL, families: LINEAR, by: "FnLower: a + b + c"},
		{sym: "hx_str_concat4", kind: IMPL, families: LINEAR, by: "FnLower: a + b + c + d"},
		{sym: "StringBuf_new", kind: IMPL, families: LINEAR, by: "FnLower.appendStmt: s += x in a loop"},
		{sym: "StringBuf_add", kind: IMPL, families: LINEAR, by: "FnLower.appendStmt: s += x in a loop"},
		{sym: "StringBuf_toString", kind: IMPL, families: LINEAR, by: "FnLower.appendLoopEnd: s += x in a loop"},
			{sym: "hx_str_cmp", kind: IMPL, families: LINEAR, by: "FnLower: < on Strings"},
		{sym: "hx_str_hash", kind: IMPL, families: LINEAR, by: "FnLower: a switch on Strings"},
		{sym: "hx_is", kind: IMPL, families: LINEAR, by: "FnLower: a type test"},
		{sym: "hx_tag_is", kind: IMPL, families: LINEAR, by: "FnLower: Std.isOfType of a type parameter's value"},
		{sym: "hx_cast", kind: IMPL, families: LINEAR, by: "FnLower: a checked cast"},
		{sym: "hx_is_typeobj", kind: IMPL, families: LINEAR, by: "FnLower: Std.isOfType(v, Class)"},
		{sym: "hx_clos_of_sig", kind: IMPL, families: LINEAR, by: "FnLower: a function of another signature"},
		{sym: "hx_narray_view", kind: IMPL, families: LINEAR, by: "FnLower: a NativeArray seen typed"},
		{sym: "hx_narray_open", kind: IMPL, families: LINEAR, by: "FnLower: a NativeArray of a type parameter"},
		{sym: "hx_narray_default", kind: IMPL, families: LINEAR, by: "FnLower: a NativeArray read out of bounds, silent"},
		{sym: "hx_narray_oob", kind: IMPL, families: LINEAR, by: "FnLower: a NativeArray access out of bounds, throws", when: boundsThrow},
		{sym: "Array_resize", kind: IMPL, families: LINEAR, by: "FnLower: an Array's length set"},
		{sym: "Array_sortInt", kind: IMPL, families: LINEAR, by: "FnLower: an Array<Int> sorted with an Int comparator"},
		{sym: "Array_sortFloat", kind: IMPL, families: LINEAR, by: "FnLower: an Array<Float> sorted with a Float comparator"},
		{sym: "fmod", kind: IMPL, families: LINEAR, by: "Lower.bindHosts: Float's %"},
	];

	// the FUNC symbols, with their families (called)
	static final FUNCS:Map<String, Int> = {
		var m = new Map<String, Int>();
		for (s in SYMBOLS)
			if (s.kind == FUNC) m.set(s.sym, (m.exists(s.sym) ? m.get(s.sym) : 0) | s.families);
		m;
	};

	static function familyName(family:Int):String
		return family == NATIVE ? "the native targets" : "wasm32-wasi";

	// the families `sym` is listed for as a FUNC (0: none; Facts keeps it on
	// the runtime's exported functions, FuncInfo.rtFamilies, for MirWriter.call)
	public static function familiesOf(sym:String):Int {
		var f = FUNCS.get(sym);
		return f == null ? 0 : f;
	}

	// generated code calls the runtime's exported function `sym` by its
	// symbol (MirWriter.call): it must be listed for the
	// family, which check keeps defined; else this list is wrong
	public static function called(sym:String, family:Int) {
		var f = FUNCS.get(sym);
		if (f == null || f & family == 0)
			throw 'generated code calls the runtime\'s $sym by its symbol, which hxmc.ir.RuntimeSymbols does not list for ${familyName(family)}';
	}

	static final RUNTIME:core.Globals.GlobalTypePath = {pack: ["hxmc", "rt"], name: "Runtime"};

	// Fails the build when the modules hxmc.rt.Runtime imports for this
	// target do not define each symbol of the family generated code may
	// refer to (Main.generate, once Lower's statics are set: the target's
	// runtime classes are Lower.ofTarget's); `target` names it in the message
	public static function check(com:context.Common.CommonContext, family:Int, target:String) {
		var rt = com.moduleLut.findOpt(RUNTIME);
		if (rt == null) throw "hxmc.rt.Runtime is not loaded: a program for hxmc is typed with its std (-cp bin/hxmc/std)";
		// symbol -> the module defining it, how (the kinds' bits)
		var defs = new Map<String, Def>();
		var imported = new Map<String, Bool>();
		for (path in imports(com, rt.mExtra.mFile.path)) {
			imported.set(path, true);
			var parts = path.split(".");
			var m = com.moduleLut.findOpt({pack: parts.slice(0, -1), name: parts[parts.length - 1]});
			if (m != null) define(m, defs);
		}
		// (what the other modules loaded define, for the message)
		var elsewhere:Null<Map<String, Def>> = null;
		var bad = [];
		for (s in SYMBOLS) {
			if (s.families & family == 0 || (s.when != null && !s.when())) continue;
			var d = defs.get(s.sym);
			if (d != null && d.kinds & (1 << s.kind) != 0) continue;
			if (d == null && elsewhere == null) {
				elsewhere = new Map();
				com.moduleLut.iter((_, m) -> if (!imported.exists(core.Globals.sTypePath(m.mPath))) define(m, elsewhere));
			}
			var e = d == null ? elsewhere.get(s.sym) : null;
			bad.push((d != null ? 'the runtime symbol ${s.sym} is defined in ${d.module} as ${what(d.kinds)}, but generated code needs ${need(s.kind)}'
				: e != null ? 'the runtime symbol ${s.sym} is defined in ${e.module}, which hxmc.rt.Runtime does not import'
				: 'the runtime symbol ${s.sym} is not defined: its module is not loaded by hxmc.rt.Runtime')
				+ ' (for $target; ${s.by})');
		}
		if (bad.length > 0) throw bad.join("\nhxmc: ");
	}

	// what a module's runtime classes of this target define
	static function define(m:ModuleDef, defs:Map<String, Def>) {
		function add(sym:Null<String>, kinds:Int)
			if (sym != null) {
				var d = defs.get(sym);
				if (d == null) defs.set(sym, {module: core.Globals.sTypePath(m.mPath), kinds: kinds}) else d.kinds |= kinds;
			}
		for (t in m.mTypes)
			switch t {
				case TClassDecl(c) if (Lower.runtimeClass(c) && Lower.ofTarget(c)):
					for (cf in c.clStatics) {
						if (cf.cfMeta.length == 0) continue;
						if (cf.cfKind.match(Method(_))) {
							add(Lower.metaString(":hxmc.export", cf.cfMeta), (1 << FUNC) | (1 << IMPL));
							add(Lower.metaString(":hxmc.host", cf.cfMeta), 1 << IMPL);
						} else {
							add(Lower.metaString(":hxmc.export", cf.cfMeta), 1 << DATA);
							add(Lower.metaString(":hxmc.threadLocal", cf.cfMeta), 1 << TLS);
						}
					}
				case _:
			}
	}

	static function need(kind:Int):String
		return switch kind {
			case FUNC: "an @:hxmc.export function (it calls it by its symbol)";
			case IMPL: "an @:hxmc.export or @:hxmc.host function";
			case DATA: "an @:hxmc.export variable";
			case _: "a @:hxmc.threadLocal variable";
		}

	static function what(kinds:Int):String
		return kinds & (1 << FUNC) != 0 ? "an @:hxmc.export function" : kinds & (1 << IMPL) != 0 ? "a @:hxmc.host function" : kinds & (1 << DATA) != 0 ? "an @:hxmc.export variable" : "a @:hxmc.threadLocal variable";

	// the modules the file of hxmc.rt.Runtime imports, with the build's
	// defines (its #if on the target)
	static function imports(com:context.Common.CommonContext, file:String):Array<String> {
		var src = try sys.io.File.getContent(file) catch (_:Dynamic) throw 'cannot read $file (hxmc.rt.Runtime) to check the runtime\'s symbols';
		var config = syntax.Parser.createConfig(com.defines, false, false, core.DisplayTypes.DisplayModeValue.DMNone, false, null);
		var r = syntax.ParserEntry.parseString(config, syntax.Grammar.parseFileStream, src, core.Globals.filePos(file), (msg:String, _) -> {
			throw '$file: $msg';
		}, false);
		var decls = switch r {
			case ParseSuccess(data, _): data.declarations;
			case ParseError(_, e, _): throw '$file: ' + syntax.Parser.errorMsg(e.message);
		}
		var out = [];
		for (d in decls)
			switch d.definition {
				case EImport(im):
					// (a module, or a type of one: the path to the first name of a type)
					var parts = [];
					for (n in im.path) {
						parts.push(n.name);
						if (n.name.charCodeAt(0) >= "A".code && n.name.charCodeAt(0) <= "Z".code) break;
					}
					out.push(parts.join("."));
				case _:
			}
		return out;
	}
}

typedef RuntimeSymbol = {
	sym:String,
	kind:Int,
	// the families that need it (RuntimeSymbols.NATIVE, WASM32)
	families:Int,
	// where generated code refers to it
	by:String,
	// required only when this holds (the generator's own condition)
	?when:() -> Bool,
}

private typedef Def = {module:String, kinds:Int};
