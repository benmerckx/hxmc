# How hxmc works

The internals of the hxmc target, for contributors: the pipeline from typed
AST to executable, the runtime and collector, the linkers and each
target's specifics. Using hxmc is in [using.md](using.md); building and
testing it in [development.md](development.md) and
[testing.md](testing.md); open designs in [plans/](plans/README.md).

## Pipeline

hxmc turns the typed program into machine code or WebAssembly with its own
code generator and linkers.

```
typed AST --(ir.Lower)--> hxmc IR --(ir.Reach)--> --(Prep: ir.Facts)--> --(MirBuild)--> object-level Mir --(Inline, Escape, Sroa, LoopVersion, Opt, Frames)--> --(MemLower)--> Mir (SSA) --(Fold, DivConst)-->
    --(x64|a64 Isel)--> LIR --(Regalloc, Emit)--> Obj (per module, cached) | --(wasm/WasmGen)--> wasm
    --(DataGen: tables, strings)--> Obj --(Link: ELF | LinkPE | LinkMachO | LinkWasm)--> executable
```

| File (`hxmc/src/hxmc/`) | |
| --- | --- |
| `Main.hx`, `Options.hx`, `Driver.hx` | the tool: runs the port's compiler with a generate hook, compiles modules in parallel (cached) and links; `--server` keeps a compilation server resident |
| `HaxeMain.hx` | `haxe` with hxmc built in (the npm package) |
| `ir/Ir.hx`, `Lower.hx`, `FnLower.hx` | the IR (structured statements in A-normal form, explicit GC points) and the lowering of the typed AST |
| `ir/Reach.hx` | the functions the program can run ([Reachability](#reachability)) |
| `ir/RuntimeSymbols.hx` | the runtime symbols generated code calls by name ([below](#the-symbols-generated-code-calls)) |
| `ir/Facts.hx`, `Prep.hx` | program-wide facts: names, layouts, type indices, field ids, no-GC functions, GC points |
| `UpToDate.hx`, `Fingerprint.hx` | rebuilds: the whole build skipped when nothing changed, objects reused by fingerprint |
| `Mir.hx`, `MirWriter.hx`, `MirBuild.hx`, `MemLower.hx` | the SSA IR at two levels. Object-level Mir has objects, fields, arrays, type tests, boxes, closures and virtual calls as operations. `MemLower` lowers it to memory-level Mir: layouts, allocation, barriers, inline caches, null tests, the shadow stack |
| `Cfg.hx`, `Ssa.hx`, `Opt.hx`, `Inline.hx`, `Escape.hx`, `Sroa.hx`, `Frames.hx` | analyses and optimizations: inlining, escape analysis, scalar replacement, value numbering, store forwarding, LICM (behind a guard: the loop rotated), unswitching, dead code, barriers (by a dataflow of young objects) and frame slots nothing needs |
| `Effects.hx` | what each object-level operation and call may write (memory classes) and whether it may collect, in one place; program functions' summaries (`Facts.findEffects`: their stores and their callees', to a fixed point; virtual calls by their selector's implementations) are on their calls (`MIns.kills`) |
| `LoopVersion.hx` | counted loops over Arrays whose length and kind they cannot change: a copy whose Array reads, stores of numbers and span checks have no tests, entered when one test before the loop finds the arrays of the kind and long enough; and loops reading fields or lengths of objects from before them, entered once they are found not null |
| `Fold.hx`, `DivConst.hx` | allocation folding; division by constants |
| `SimdOps.hx` | `hxmc.simd`'s vector operations by their WebAssembly opcodes: what Mir's `VOp` carries and every back end implements ([interop.md](interop.md#simd-vectors), [plans/simd.md](plans/simd.md)) |
| `Lir.hx`, `IselBase.hx`, `Regalloc.hx`, `x64/`, `a64/` | instruction selection, linear-scan register allocation, encoders (checked against llvm-mc: `EncCheck`), emission |
| `Unwind.hx`, `Dwarf.hx`, `StackTable.hx` | unwind tables, DWARF lines, the call-stack table ([Debugging](#debugging)) |
| `Obj.hx`, `ElfWriter.hx`, `*Reader.hx`, `Link*.hx`, `MkRt.hx`, `DataGen.hx` | objects, the linkers, the runtime-object builder, the program's data |
| `wasm/` | wasm32-wasi: structured code from Mir, the linker, exception handling |
| `Target.hx`, `Abi.hx`, `CallConv.hx`, `CAbi.hx` | per-target facts; one calling convention per ABI; how each C ABI passes structs |
| `MkStd.hx` | merges hxmc's std with the Eval originals into `bin/hxmc/std` |
| `StdDce.hx` | DCE of hxmc's std overrides as of the std ([Reachability](#reachability)) |
| `macro/`, `interp/` | the Mir interpreter's encoding and its uses: Mir macros and `--run` ([below](#macros-on-the-mir-interpreter)) |

Conventions:

- References live across a GC point are shadow-stack slots. Cold sites
  spill only on their slow path.
- `try` is a handler record and the C library's `_setjmp`; `throw` calls
  `rt_throw`, which `longjmp`s. With Objective-C, the Haxe functions'
  unwind tables name a personality (`rt.ObjCExceptions`) that turns an
  Objective-C exception into such a throw at the first Haxe frame it
  reaches ([interop.md](interop.md#exceptions)).
- Calls follow the target's C ABI.
- A `@:hxmc.struct` value is the address of its memory, copied on
  assignment; a result goes where a hidden last argument points.
- Thread-locals: local-exec TLS on Linux, `_tls_index` on Windows, TLV on
  macOS.
- Program-wide numbers (type indices, field ids, offsets) are absolute
  symbols the linker resolves, so a module's code does not change when the
  numbering does.
- A module's object has its functions in the order of their symbols, not
  in the order the lowering reached them (`Driver.build`): an edit elsewhere
  that makes the program reach them in another order leaves its key and
  object as they were.
- A change of the runtime's interface or the IR's conventions needs a tool
  that knows it: build once against the previous runtime first, or
  bootstrap again.

## Frontends

A frontend for another language can reuse hxmc's code generator: it is a
compiler built from hxmc's sources (`haxe/src` and `hxmc/src`, or the npm
package `@hxmc/source` at `@hxmc/cli`'s version, [using.md](using.md#building-on-the-compiler))
with its own main, which adds its functions to the IR program before code
generation. The seam is in `hxmc/src/hxmc/Main.hx`:

```haxe
// called by every build for hxmc with the lowered program, before Driver.run
public static var beforeCodegen:Null<(com:CommonContext, prog:hxmc.ir.Ir.Program) -> Void>;
// the typed program to machine code at out (the tool's and HaxeMain's generate hook);
// beforeCodegen: this build's, instead of Main.beforeCodegen
public static function generate(com:CommonContext, out:String, ?beforeCodegen:(com, prog) -> Void):Void;
```

`generate` reads the options, sets the lowering's statics, checks the
runtime symbols, lowers the program (`hxmc.ir.Lower`), calls the hook, then
compiles and links (`Driver.run`, which computes reachability from
`prog.main`, `prog.inits` and `prog.roots`). The simplest frontend sets
the hook and runs `hxmc.HaxeMain.run(Sys.args())`: `haxe`'s whole
command line, `-lib` and the module cache included. One with its own
generate hook (`compiler.Compiler.generateHook`) calls `generate`.

The hook may push functions on `prog.funcs` (a `FuncInfo` with a
`module`: hxmc compiles each module's functions into one object), and
reach them from code it changes or from `prog.roots`.
`hxmc/test/frontend/Frontend.hx` is an example (`Units`). The IR is
hxmc's internal format: it can change in any version, so a frontend builds
against the sources of the `@hxmc/cli` it runs with.

## Runtime in Haxe

The runtime is Haxe compiled with the program (`hxmc/std/hxmc/rt`):
strings, Dynamic access, reflection, arrays, bytes, dates, inflate, the
POSIX, Windows and WASI system layers, the collector (`Gc.hx`), threads and
the stop-the-world handshake (`Threads.hx`), startup and `rt_throw`
(`Start.hx`), and Math (musl's libm ported, `LibM.hx`, the same results on
every target). No C of hxmc's own is linked; only the C library, mbedtls
and libuv, prebuilt per target by zig from `hxmc/deps`.

It is written with an internal API, `hxmc.unsafe` (`Ptr`, `Mem` loads,
stores and allocation, `Atomic`) and metadata: `@:hxmc.c` and `@:hxmc.rt`
externs, `@:hxmc.unsafe` functions (no GC point, checked) and
`@:hxmc.unsafe(gc)` ones (trusted GC code): raw memory only there, an error
in the std ([Unsafe code](interop.md#unsafe-code)),
`@:hxmc.export`/`@:hxmc.host` implementations of runtime functions,
`@:hxmc.callback`, `@:hxmc.threadLocal` statics. The user-facing part is in
[interop.md](interop.md).

What is the same across targets is written once and inlined:

- `GcCore.hx`: the object model both collectors read (header, size,
  forwarding, pointer maps).
- `SysCore.hx` for PosixSys, WinSys and WasiSys; `NetCore.hx` for PosixNet
  and WinNet. `hxmc.Platform.os()` picks the system and folds at compile time.
- `Str`, `Arr`, `Bytes`, `Date`: written over `hxmc.rt.Repr` (`MemRepr`).

### Object layout

The 8 bytes before an object (`Types.hx`) start with its type index, which
decides the rest:

```
          p-8          p-6                         p-4
record:   [ type:16 ][ slots:16                ][ identity hash:32        ]
array:    [ type:16 ][ words:16 (0xFFFF: more) ][ length:32, in elements ]
string:   [ type:16 ][ words:16 (0xFFFF: more) ][ content hash:32         ]
          then its length (u32 at +0) and its units from +4
header constructor's value: [ type:16 ][ slots:16 = 0 ][ its argument:32 ]
forwarded (while the collector copies): type 0xFFFF, the copy in slot 0,
          or compressed at -4 (a program with compressed references)
```

- The size is the 16 bits at -6, in 8-byte words. An array or string of
  0xFFFF words or more computes it from its length.
- Types 16 to 23 are arrays without references, 24 to 31 arrays of
  references; the rest are records, scanned by their type's pointer map.
- Every heap object has at least one slot (for the forwarding address),
  but in a program with compressed references (`Mem.compact`), where
  forwarding keeps the copy's address compressed in the header's last 4
  bytes (`GcCore.fwdLow`; the copy has the identity hash) and a header
  constructor's value (see [Compressed references](#compressed-references))
  is 8 bytes. An object's address is then in (start, end] of its space:
  the collector's tests of the old and from-spaces include the end, and the
  nursery's allocations stop 8 bytes short of its end (`Gc.youngTop`).
  Empty arrays and `""` are static.

| Type | |
| --- | --- |
| 1 | ArrayIterator |
| 2, 3, 4, 6 | Int, Float, Bool, Int64 boxes |
| 5 | Array: length and kind, then its storage (a NativeArray) |
| 7, 8 | NativeArray of an erased type parameter, open and fixed |
| 11, 12, 13 | captured variables (reference, Int, Float) |
| 14 | type object |
| 15 | Date |
| 16, 17 | String: UTF-16, or one byte per unit when every unit is below 0x100 |
| 18 | slots: a C resource, an AtomicInt cell |
| 19 to 24 | NativeArray storage by element kind: Byte (a Bytes' data) 19, Bool 20, Int64 21, Float 22, Int 23, references 24 |
| 25 | slots of references (thread-local slots, AtomicObject's cell) |
| 26 | a structure's added fields |
| 27 | a C resource with references |
| 28 | Math (its class value) |
| 32 and up | the program's types |

A `haxe.io.Bytes` is an object holding a `NativeArray<Byte>` (`b`); its
`length` is `b`'s (`@:hxmc.lengthOf`). A small Bytes is allocated together
with its data. Arrays have no identity hash.

The program's classes take their type indices in preorder (`Lower.finish`),
so an instance of a class or of a subclass is one unsigned comparison of
its type index against the class's span (`MemLower.instOf`; null is no
instance). Catch clauses test so, and `Std.isOfType`, `Std.downcast` and
`cast` of a class literal (`FnLower.instClass`). Those of the basic types
(Int, Float, Bool, String, Array, Date: `FnLower.basicRange`), catch
clauses' included, compare the type index inline too (`MirBuild.isBasic`):
a Float is a box of either number, a String either string type; an Int's
test of a Float's box takes a whole value in Int's range on a cold path,
as `hx_is` does. Interfaces, other extern classes, `Dynamic`, enums, the
runtime's types and the code of Mir macros' bundles (`Lower.classSpans`: a
later bundle's class may extend an earlier one's, outside its span) go
through `hx_is`, which walks the superclasses.

### Compressed references

`@:hxmc.compact` on a class makes the reference fields it declares, and
those its subclasses declare, 4 bytes instead of 8: the object's address
shifted right by 3 (every object is 8-byte aligned), null 0, packed into
half slots as Int and Bool fields are (`Facts.layout`; the field's location
has `Facts.COMPACT`). Nothing else changes: in registers, locals,
arguments, arrays, statics and every other field a reference is the whole
address, and the program reads and writes the field, through its type,
Dynamic access, a structure type or reflection (`Reflect`, `Type`,
`haxe.Serializer`, `Std.string`), exactly as before. It is for programs
whose memory is mostly small objects that refer to each other (syntax
trees, symbol tables): a node of 3 references and a header goes from 32 to
24 bytes (an object takes whole 8-byte slots).

```haxe
@:hxmc.compact
class Node {
	public var kind:Int;  // 4 bytes, as always
	public var left:Node; // 4 bytes
	public var right:Node; // 4 bytes
	public var name:String; // 4 bytes
	public var value:Null<Int>; // 8 bytes: a tagged word
}
```

Compressed: a field of a reference type (a class instance, String, Array,
an enum value, a function, a structure, Dynamic, NativeArray). Not
compressed, 8 bytes as before: a type parameter's value (`T`) and a
`Null<Int>`'s or `Null<Float>`'s, which are tagged words (an Int or Float
may be encoded in them, [values of type parameters](#values-of-type-parameters));
Float and Int64; a struct field; a dynamic method's slot; the fields of a
superclass that is not compact (its code reads them where they are).

**Enums.** `@:hxmc.compact` on an enum lays out each of its constructors'
arguments as a compact class's fields (`Facts.assignTypes`,
`CtorInfo.locs`): an Int, a Bool or a compressed reference in a 4-byte
half, packed in order, where an enum without it has a slot per argument
(the tag is the header's type index, so `Node(l, r, name)` goes from 32 to
24 bytes, `Pair(t, n)` from 24 to 16). An enum value is never written
after its construction, so the code is a load per argument read by a
`switch` (`MirBuild`'s `EEnumParam`, `OInfo.compact`) and an initializing
store per argument (no barrier: the object is new); the slot of a pair of
halves is cleared before its first (`OInfo.next`, the storage not being
zeroed). The constructor's type record has the compact map as a class's,
so the collector needs nothing more. Its field entries carry each
argument's position (the byte after the kind, `Dyn.ctorArg`), since the
slot no longer gives it: `Type.enumParameters`, `Type.createEnum`,
`Type.enumEq`, `Std.string` and `haxe.Serializer` read them through it.
Where the target has no compressed references the arguments stay a slot
each, as without the annotation. A constructor has at most 32 slots.
The corpus' `CompactEnums` (`make check`'s lane `CompactEnums x10
adaptive RT_VERIFY`) and `reject-CompactEnumSlots`.

**Header constructors.** A constructor of a compact enum with one argument
of 4 bytes (an Int, a Bool or a compressed reference: `EConst(c)`,
`TLocal(v)`, `TMono(r)`) has no slot: its value is its header, the
argument in its last 4 bytes, where a record's identity hash is otherwise
(`CtorInfo.header`, `Facts.assignTypes`; the argument's location is
4-byte index -1, `Facts.argLoc`). It goes from 16 to 8 bytes; the
compiler's typed trees have most of their constructors so (6% of the front
end's live data). The allocation's header has 0 in that half until the
argument is stored (no slot to clear); a `switch` reads it at -4. The
type record's word 20 has bit 1 (`Types.headerArg`; bit 0: compressed
references); a reference argument's compact map is bit 0, which in an
object of no slots is the header's half (`GcCore.cmapHalves`,
`cmapHalf`; every scan of the compact map, serial and parallel, the census
and `objsize`). The field entry's slot is -1, so reflection reads it
through `Dyn.boxSlot`/`storeSlot` as any 4-byte field. `Dyn.objHash`
(`hxmc.Native.objHash`) of such a value writes nothing: it is its type's
and its argument's (a reference's own hash), which never change. Only
where the program's runtime forwards in the header (`Lower.compactTypes`,
`GcCore.fwdLow`); else such a constructor is packed in a slot. The
corpus' `HeaderEnums` (`make check`'s lane `HeaderEnums x10 adaptive
RT_VERIFY`).

**The code.** A load zero-extends the 4 bytes and shifts them left by 3
(x86-64 folds the shift into the accesses the reference is the base of,
`[x*8 + disp]`: `x64.Isel` scaleFolds); a store shifts right
(`MemLower.compress`; a reference just loaded is stored back as its 4
bytes). The write barrier is the usual one on the whole addresses
(`MemLower.setCompact`): its slow path remembers the field's address plus 1
(a 4-byte field's address is a multiple of 4: the tag tells the collector
to read 4 bytes, `Gc.forwardRemembered`). Stores of a compact field are
release stores like any reference's. Escape analysis replaces compact
objects as others (`Escape`: 4-byte accesses holding a whole reference in
their variable).

**The collector and the runtime.** A type with compressed references has
word 20 of its type record set (`Types.hasCompact`) and, after its pointer
map, a compact map: a bit per 4-byte half of its at most 32 slots
(`DataGen`, `GcCore.isCompactHalf`). Every scan reads it beside the pointer
map: the serial minor collection's (`Gc.scanYoung`, both map words), the
serial major's depth-first scan (`drainWith`: the halves as entries n to
3n of the object's), the breadth-first one and the remembered objects'
(`scanObject`), the parallel minor and major collections' (`parScanYoung`,
`parHalves`; the remembered 4-byte fields, tagged, `parRemembered`; the
race for an object and the wait for its copy, `parCopySlot`, store the
4 bytes), `Gc.objsize` and the census (`RT_CENSUS` counts such a field as
4 bytes). Its children take twice the stack entries (`2 * SMALL_SLOTS`
reserved per object). Copying is unchanged, and forwarding but for where
the copy's address goes (compressed in the header, [Object
layout](#object-layout)): compressed values are absolute addresses, which a
copy (PLAB or not) keeps; the write
barrier's skip of a field that held a young pointer (remembered already)
compares the decompressed previous value. Dynamic access and reflection
find the field's kind `c` (`Dyn.boxSlot`, `storeSlot`, which stores with
the barrier, `Gc.storeCompact`); an inline cache never matches it, so a
compact field read through a structure type takes the slow path (a call).

**The address space.** No base is added: the image and the heap are below
32 GB. The executable's image is at a fixed address, 0x400000 (`Link`,
`LinkDyn`'s glibc mode, `LinkPE` on x86-64), and a program with a compact
type reserves its nursery and the old space's two regions at fixed
addresses from 1 GB up (a Mir host from 2 GB: below is the native tier's
window, `macro.Loader`; `Gc.heapReserve`: `MAP_FIXED_NOREPLACE` on Linux,
which a kernel before 4.17 takes as a hint, so the address is checked;
`VirtualAlloc` at the address on Windows), past a taken range in 256 MB
steps, the regions at most 15 GB each (`RT_REGION_MB` is capped there: the
old space holds at most 15 GB, 16 GB without compact types). Startup dies
with a message when the image is above 32 GB or no such range is free. A
Mir host first reserves the room for the data of the code it loads, which
compressed references reach too (1 GB, `RT_LOADED_MB`; `Gc.reserveLow`):
past the heap nothing below 32 GB stays free, on Windows, whose
reservations anywhere take the lowest free address (the runtime's own are
made from the top down, `MEM_TOP_DOWN`, but the C heap's are not), and on
macOS, whose window the heap takes. A program without compact types
reserves its heap as before.

**macOS.** The executable is position-independent and slid, but stays
low: above `__PAGEZERO`'s 4 GB, at 4 GB and a few MB. Nothing below 4 GB
can be mapped (arm64 kills an executable with a smaller `__PAGEZERO`),
arm64's dyld shared cache is at 6 to 12 GB, and malloc reserves 24 GB at a
random address from 12 GB up before the program runs, which left 4 to 20
GB free below 32 GB, varying by launch. So a program with compact types
brings its own: `LinkMachO.heapWindow` gives the executable a `__HXHEAP`
segment of 19.75 GB at 12 GB (plus the slide), no file and no access, which
the kernel maps with the image before anything else runs. `Gc.macWindow`
finds it in the image's load commands (`__dso_handle` is the Mach-O
header) and the heap is mapped over it (`Os.mapOver`): the nursery and the
old space's regions share its 19.75 GB, where Linux has up to 15 GB per
region. An image without the segment stops at startup with a message. No
static object in the image holds a compressed reference (`DataGen` writes
whole addresses), so the slide needs no fixup of them.

**A program without compact types** pays nothing: none of the code above
is in it. `Mem.compact()` is a constant of the lowering (`Lower.compactTypes`,
set by `hxmc.Main.generate` after typing: 1 when compressed references are
on for the target, `compactRefs`, and a class of the typed program is
`@:hxmc.compact`), folded as `Mem.mirHost()` is; every test of the runtime
goes through `GcCore.compactTypes()` (`compactAt`, `Types.hasCompact`, the
remembered 4-byte fields' tag, `Gc.compactWindow`, `Dyn.storeSlot`'s store),
so where it is 0 the scans of compressed references, the startup's search
of the types, the heap's placement below 32 GB and `Gc.storeCompact` fold
away and reachability drops them (the corpus' `CompactFree`, `not-live`).
A `#if` cannot say it, the metadata being known only after typing. Being
in the bodies' IR, the fact keys the object cache with them (`Fingerprint`:
the collector's object compiled for one program is not linked into the
other, `CacheCheck`'s "compact and back").

**Where.** `hxmc.Main.compactRefs`: executables for Linux (x86-64 and arm64,
musl and the glibc mode), Windows on x86-64 and macOS (arm64 and x86-64).
`-D hxmc.compact=0` turns them off for a build: the
annotation then changes nothing anywhere. Elsewhere it changes nothing
either, the fields stay 8 bytes and the program behaves the same: iOS and
Mac Catalyst (their address space is not laid out for it),
Windows on arm64 (relocatable, `DYNAMIC_BASE`), Android and shared
libraries (`-D hxmc.shared`: loaded anywhere), WebAssembly (wasm32's
references are 4 bytes already). The errors below are the same
on every target, so a program that builds for one builds for all.

**Mir hosts and the code they load.** The compiler (`hxmc.HaxeMain`, the
tool) has the annotation on the trees it makes most of
(`core.TType`'s `TExpr`, `TVar`, `TClassField`, `TMono` and the enums `T`,
`TConstant`, `TExprDef`, `TFieldAccess`, `FieldKind`, `ModuleType`;
`core.Ast`'s `Expr`, `MetadataEntry`, `TypePath`, `PlacedName`,
`PlacedTypePath`, `TypeHint`, `FuncArg`, `ClassField` and the enums
`Constant`, `ExprDef`, `ComplexType`, `TypeParamOrConst`, `Binop`, `Unop`;
`hxmc.Obj`'s `Reloc` and `Symbol`, `hxmc.ir.Ir.Local`), so where the
target has compressed references so does the compiler, a Mir host too.
Code it loads (Mir macros, `--run` with `-D hxmc.run=mir`) runs on its heap
and its collector and calls its runtime and std, so it is lowered with the
compiler's decision, not its own target's (`macro.Loader.compactHost`,
`hxmc.rt.Gc.compactRefs`: the compiler's heap below 32 GB; `Mem.compact`
the compiler's, so that the std's and the runtime's functions have the
compiler's fingerprints, `macro.HostTable`, and those interpreted read
compressed fields as the compiler's do; `MirMacros`, `MirRun`). The
loaded types' entries get their compact maps and constructors' argument
positions as `DataGen` writes them (`macro.BundleFacts`, `Loader`), and a
type the compiler shares is so only with the same maps (`Loader.sameLayout`).
A bundle's data (its string literals, class values, closures without
captures), which compressed fields may refer to, is below 32 GB: in the
native tier's window from 1 GB to 2 GB (which is why a Mir host's heap
starts at 2 GB), else in pages past the heap (`Gc.reserveLow`), not
malloc's. The interpreter needs nothing of its own: it runs the lowered
Mir (`MemLower`'s 4-byte loads, shifts and the barrier's calls), without
x86-64's folding of the shift into an address. `-D hxmc.interp`'s
interpreted functions take their program's layouts likewise. The corpus'
`CompactRefs`, `CompactEnums` and `CompactMacros` (Mir macros typing,
storing and reading typed expressions and types; `make mir-check`).

**Errors.** A compact class (with its superclasses' fields) has at most 32
slots: the collector scans it with one word of each map (`Gc.SMALL_SLOTS`;
`Lower.compactCheck`). A compressed field has no address
(`Struct.fieldOffset`, on which the runtime's atomic and foreign
registrations are built: declare such a field in a class that is not
compact). `@:hxmc.lengthOf` cannot name a compressed field. Interfaces,
extern classes and subclasses of Objective-C classes or StringBuf cannot be
compact. The corpus' `CompactRefs`, `CompactGc`, `CompactParGc` (four threads; in
parallel with the adaptive nursery: `make check`'s lane `CompactParGc x10
adaptive RT_VERIFY`) and `reject-Compact*`.

**Costs.** Memory: the port typing its own source to HXB (`make bench-compile`'s `self`) with twelve of its syntax and typed-tree classes compact (`Expr`, `TExpr`, `TVar`, `TClassField`, `TFunc`, `TMono`, `TAnon`, ...): 256 MB live at exit, 232 MB (-9.4%); peak RSS 624 MB, 561 MB (-10.1%); the same HXB, in 3.71 s and 3.73 s. tsc-haxe (the TypeScript checker ported to
Haxe, with its syntax nodes, symbols, types, signatures, flow nodes and link
records compact) checking vscode: 3254 MB live at exit, 2723 MB compact
(-16.3%), peak RSS 3654 MB, 3121 MB (-14.6%); t3code-server -16.0% live,
-13.9% peak; outputs identical. Time: the same wall time (vscode 6.47 s,
6.42 s): 4.7% more instructions (the shifts, the stores' encoding, the
barrier) for 12% fewer last-level cache misses and 15% less promoted by
minor collections. A class whose references are rarely followed gains
little time and costs some; one whose objects dominate the heap gains
most.

### The collector

A precise, generational, copying collector (`Gc.hx`; `wasm/Gc.hx` for
wasm32). The nursery is collected by copying into the old space; the old
space by copying into a new region (on wasm32, compacted where it is
unless free memory holds the copy: [WebAssembly](#memory)).

- **Nursery size** adapts: it starts at 4 MB, doubles after a minor
  collection that promoted more than 1/16 of what was allocated, and halves
  after 8 that promoted less than 1/64. Floor: 4 MB per allocating thread
  (at most 32 MB); ceiling: 16 MB per such thread (at most 256 MB).
  `RT_MINOR_KB` fixes it, at 16 KB at least: generated code stores into
  objects allocated since the last GC point without a barrier, and
  allocation folding makes objects of up to 4 KB, so these must be young.
- **TLABs**: each thread takes at most 64 KB at a time (`RT_TLAB_KB`), in
  fresh pages up to a 2 MB boundary.
- **Zeroing** is in bulk: a TLAB is zeroed as it is taken (`hxmc_zero` in
  a profile), so no allocation stores its own zeros. An allocation that
  writes every slot before reading one (`Mem.allocRaw`, `allocArrayRaw`:
  strings, numbers' storage) of an object without references takes its
  memory unzeroed on the slow path (`hxmc_alloc_slow_raw`): the rest of
  the TLAB it starts is zeroed, the object not, nor a large one in the old
  space.
- **Old space**: `RT_OLD_MB` sets the first limit, `RT_OLD_GROWTH` the next
  ones in percent of what a major collection left live (300 natively, 200
  on wasm32). Natively the next limit has room for four nurseries more,
  and after a major collection that freed a quarter or less of what it
  collected, room on top for the live set to grow on: 4 times what it grew
  by since the previous major collection, each next such one in a row
  doubles the factor (up to 16; one that frees more than half starts over),
  but no more than what is live or a 32nd of the physical memory,
  whichever is more. (A factor on the growth itself, 4 to 16 times
  300%, is 12 to 48 times what is live, capped in practice by the 16 GB
  region rather than half the memory: a compilation server between builds
  or a full cache that churns filled all of it with garbage.) The limit
  stays within half the physical memory unless what is live needs more,
  and within the region.
  On wasm32 it has room for a nursery promoted whole (what a minor
  collection asks of the limit) and three more, but no more than what is
  live: four nurseries whatever was live gave 43 MB live with a 32 MB
  nursery a 214 MB limit, now 166 MB (#129). Once memory could not grow
  for a collection's worst case, the growth is halved and the three
  nurseries left out (101 MB). The tool sets 768 MB for a build; the
  compilation server 2048 MB and 150%.
  A program raises the first limit itself with
  `hxmc.NativeGc.setOldLimit(mb)` (`hxmc.rt.Gc`, or `hxmc.rt.wasm.Gc` on
  wasm32): before the first major collection only, it only raises it, and
  `RT_OLD_MB` wins. Natively it is capped by the region, on wasm32 at 3 GB
  (a compaction of the old space must still fit in 4 GB; less under `RT_MAX_MB`).
- **Prefault** (`-D hxmc.gc-prefault`, Linux): once the old space passes
  64 MB, a helper thread faults in its pages ahead of minor collections:
  twice what the last one promoted (`RT_PF_AHEAD`: in quarters of it).
  What a parallel minor collection copies past them, one copying thread at
  a time faults in with `MADV_POPULATE_WRITE`, and so what a parallel
  major collection copies past what it faulted in first: what the last one
  found live of what it collected, half before the first (without the
  prefaulter, that plus an eighth, and all before the first: the
  self-build peaked at its first major collection, 826 MB faulted in for
  348 MB live). The compilers are built with it. `RT_PREFAULT=0` turns it
  off.
- **Parallel copying** (natively on Linux and macOS, x86-64 and arm64,
  once a program has started a thread): a minor collection of a nursery
  that held 1 MB or more, and every major collection, copy with as many
  threads as there are processors, 8 at most (`RT_GC_THREADS`; 1: serially).
  Each thread copies into its own 32 KB chunks of the old space; two
  threads that reach the same object race for it with a compare-and-swap
  of its header, and the loser waits for the winner's forwarding address
  (`Gc.hx`, "parallel collections"). On arm64, whose memory model is weak,
  this is ordered by the runtime's atomics, all sequentially consistent
  (`ldar`, `stlr`, `ldaxr`/`stlxr`): the forwarding address is published by
  a release store and read by an acquire load, and work moves between
  threads under a lock. Not on Windows (no processor count there yet),
  Android on arm64 or iOS (not run there), nor wasm32 (its own collector).
  On an M4 Mac (4 performance and 6 efficiency cores, other jobs running):
  helder's window on the HTML Standard (the perf lane), the longest pause
  while loading 150 ms to 60-73 ms, its major collections of 200-650 MB
  live 2-3 times as fast (61, 202, 264, 293 ms to 42, 94, 95, 103 ms); the
  two after the page is laid out whole (720 MB live) 1.3-2 times (they
  hold more large objects, each copied by one thread); the hxmc self-build
  collects in 0.6 s rather than 1.4 s, the same wall time within noise, for
  2.5 s more CPU time (idle copying threads spin). The corpus' `ParGcStress`
  (threads sharing hubs every object refers to, arrays wider than a small
  object, a major collection every few rounds) and `CompactParGc`, with
  `RT_VERIFY=1`: `make check`'s lanes `ParGcStress x10 adaptive RT_VERIFY`
  and `CompactParGc x10 adaptive RT_VERIFY`.
- **Low latency** (`-D hxmc.gc=low-latency`, natively: Linux, macOS and
  Windows, x86-64 and arm64; the plan and what is left:
  [plans/low-latency-gc.md](plans/low-latency-gc.md)): the
  old space's objects never move, and a major collection marks in slices
  rather than copying in one pause (`hxmc.rt.Mark`). The region is pages
  of 32 KB: a minor collection promotes into a span of free pages taken
  whole (room for all it may copy: its copies stay contiguous, as its
  scans need), a large object a thread allocates gets pages of its own,
  and nothing moves after. A cycle starts after a minor collection
  (the nursery empty) once the old space reaches its limit: the roots
  marked grey. Each minor collection after it marks what it promoted
  black (not scanned: a cycle ends), then the values the deletion
  barrier kept, then grey objects: twice what it promoted, at most
  `RT_SLICE_MS` (5 ms; what a capped slice owes stretches the next
  one's cap, up to four times). An array of more than 4096 references
  is scanned 4096 at a time, the clock read after each part, so a slice
  keeps its cap however long the array. Once none is left, with the world
  still stopped: the foreign peers the foreign side keeps now marked as
  roots again (one it took back during the cycle is no edge the barrier
  saw), the finalisers of what is unmarked queued and what they reach
  marked, weak slots, native handles and foreign peers swept against the
  marks (`Gc.collectedIn`, `survived`, `survivor`), and the pages with
  nothing marked freed (each marked object made its pages live; no dead
  object is visited). Past half again the limit a slice finishes the
  cycle. `hxmc.NativeGc.majorSlice(budgetUs)` gives a cycle a slice of
  the program's idle time (helder between frames), and starts one once
  the old space holds half again what the last left live, or half its
  limit; `collect(true)` finishes one whole. `RT_INCREMENTAL=0` marks
  in one pause; `RT_OLD_FLOOR_MB` (64, both collectors) is the least
  limit (tests: cycles more often). `RT_CENSUS` (`-D hxmc.census`)
  counts the objects the last cycle marked (`Mark.nextMarked`: the
  region holds free pages and dead objects between them), and a core
  dump holds the region up to its pages' high water. On Windows a
  collection copies serially (no processor count there yet), which this
  mode does not need. **wasm32-wasi** keeps its copying collector, and
  the define is an error there: `rt/wasm/Gc.hx` is its own collector,
  over linear memory that only grows (a free page could not go back to
  the system: `memory.grow` has no inverse and there is no decommit),
  with a shadow stack and one thread, whose major collection already
  compacts in place; `NativeGc.majorSlice` returns 0 there.
  The **deletion barrier** (snapshot at the beginning): every store of a
  reference into an object that may be old, null included, tests
  `rt_marking` after the store and, while it is set, calls
  `hxmc_mark_slow` with the value it overwrote (`MemLower.markBarrier`);
  the value is kept in a buffer threads take chunks of with an atomic
  addition, which each slice empties. The runtime's own stores that drop
  references shade what they drop (`GcCore.shade`, `shadeRange`: an
  array's remove, pop, splice, cut and blit, `Reflect.deleteField`,
  `AtomicObject`), and so does a read of a weak slot or of a foreign peer.
  `RT_VERIFY=1` marks again from the roots at each cycle's end and stops
  the program if anything reachable was not marked (`Mark.check`; the
  barrier switched off, `IncrementalGc` fails it every run). The
  corpus' `*Low` cases (the GC cases again with the mode),
  `IncrementalGc` (threads dropping references every way while cycles
  mark), `ForeignPeersLow` (peers taken back by the foreign side while a
  cycle marks), and the lanes `IncrementalGcLow x10 256K RT_VERIFY` and
  `ParGcStressLow x10 adaptive RT_VERIFY` (`make check`, and CI's test
  job on each of the six machines: `Check --only ... --repeat 10`). Costs: the barrier, 10%
  more code (the self-build's tool, 24.8 to 27.3 MB) and 1 to 4% more
  time; pages that keep dead objects until they are free (the
  self-build: 740 MB marked in 950 MB of pages, peak RSS 1.23 to 1.44 GB).
  helder's window on the HTML Standard (the perf lane, an M4): the
  longest pause 181-199 ms to 24 ms, the pauses of the interactions
  400-422 ms to 43-49 ms all told, load to the first frame 6% longer,
  peak RSS 10% more.
- **Publication**: a store of a reference into an object, array or static
  is a release store (`MIns.release`), so a thread that reads the reference
  also sees the object's initialisation, as OCaml guarantees the reference
  compiler. Upstream's parallel phases rely on it. Free on x86-64; arm64
  emits `dmb ishst` before such stores.
- **Weak slots** (native): references to Haxe objects the collector does
  not follow, outside the heap. A slot is an index (from 1; 0 is none)
  into a table of words (`rt_weak_new`, `rt_weak_get`, `rt_weak_set`,
  `rt_weak_free`, any thread, under a leaf lock). After every collection,
  minor and major, `sweepWeak` visits each slot: one whose object was in
  the space collected holds its copy's address if it was copied, null if it
  died; others are left alone. A free slot holds the next free index,
  shifted and tagged odd, so the table is reused without growing. The cost
  is a pass over the table per collection, as the peers' (nothing when no
  slot was ever made), and a lock per access. Nothing in them is
  Objective-C's: an [Objective-C class's](interop.md#objective-c-classes-in-haxe)
  `@:hxmc.weak` field of a Haxe value holds one; a weak field of a Haxe
  class, a `WeakRef` or a weak map could too (a map's ephemerons would need
  their values traced conditionally, which a slot's word leaves room for).
- **Foreign objects** (native): reference-counted objects of other object
  systems held by Haxe objects (`hxmc.rt.Foreign`): toggle references for
  peers, one box per object, owned and weak fields, detach, and releases put
  off past a stop of the world, per kind of a table of hooks the collector
  reads (Objective-C's is the first, `hxmc.rt.ObjCKind`; COM's,
  `hxmc.rt.ComKind`, on Windows: [interop.md](interop.md#com); JNI's,
  `hxmc.rt.JniKind`: [interop.md](interop.md#java-jni);
  [plans/foreign-objects.md](plans/foreign-objects.md)). A pass over the
  peers per collection (their toggles), and over the owned fields and boxes
  in the space collected; nothing without them.

`RT_STATS=1` prints resizes and promotions, and each major collection's
copy and what follows it in ms; `RT_VERIFY=1` fills the free
nursery with a pattern so missed roots show at once, and ends the program
at an allocation inside a safe region (every allocation takes the slow
path then, which checks).

Both collectors keep the counters of `hxmc.GcStats`
([using.md](using.md#measuring-the-collector)): what the heap holds
(`liveBytes`: the old space's objects and the nursery up to its allocation
pointer, summed when read), bytes allocated (the
nursery up to the allocation pointer, what TLABs left unused taken off at
each collection, and large objects), per thread too (each thread's record,
`Mutator.allocated`, gains the bytes of a run of TLABs when the thread
starts another and when a collection ends it), collections, pauses from
the collecting thread's request to resuming the world, and a ring of the
last 64 collections' times. wasm32 prints the same `RT_STATS` totals at
exit as native.

### Strings and dates

Strings are UTF-16 in semantics, stored as one byte per unit when every
unit fits (type 17, as V8's one-byte strings). They cross system
boundaries (files, processes, sockets, the environment, `Bytes`) as UTF-8.
A byte that does not start a well-formed sequence decodes to one unit
U+DC80 to U+DCFF and encodes back to that byte, so bytes read and written
again are unchanged (the corpus' `Utf8Bytes`; the port keeps OCaml's byte
strings this way).

A string holds its units: `a + b` copies both. `s += x` in a loop where
nothing else reads or writes the local `s` (`s = s + x + y` too; not in
a `try` of the function, not captured by a closure) appends to a
StringBuf instead, made at the second append, and `s` is its string after
the loop (`FnLower.appendLoop`): the loop is linear in the length, not
quadratic (`StrAppendLoop`; `hxmc/test/micro/StrConcatBench`).

A Date is a runtime type of its own (`T_DATE`) holding milliseconds since
the epoch. `Std.string` reaches `Date.toString` only through
`Date.printer`, which every date's creation sets, so a program that makes
no date has no calendar code. `DateValues` checks dates against the
reference's `--interp`.

### Random numbers

`Math.random` and `Std.random` draw from xoshiro256** (`Random.hx`), one
state per thread (`@:hxmc.threadLocal`, no lock), seeded on the thread's
first draw from the system: the `getrandom` system call on Linux and
Android (by its number: glibc 2.17 has no wrapper), else `/dev/urandom`;
`arc4random_buf` on macOS and iOS; `BCryptGenRandom` on Windows;
`random_get` on WASI. Without any of them, the time and the thread's stack
address mixed by splitmix64. So each run and each thread draws its own
sequence; there is no way to seed it. `Math.random` has 53 random bits;
`Std.random(n)` is unbiased (Lemire's multiply and reject), 0 for n <= 1
as upstream specifies. The compiler's output never depends on them
(`make fixpoint`); the identity hashes (`Dyn.objHash`) keep their fixed
per-thread seeds. `RandomRanges` checks the ranges, `RandomSeed` that runs
and threads differ.

### The symbols generated code calls

Generated code calls a fixed set of runtime functions by name, and natively
reads some runtime variables by name. `ir/RuntimeSymbols.hx` lists them
per family of targets (native, wasm32), with where generated code
refers to each.

A program gets the runtime through `hxmc.rt.Runtime`, whose imports differ
by target, and hxmc compiles only what is called. So each build checks,
before lowering, that the modules `Runtime.hx` imports for the target
define every listed symbol, whether this program calls it or not:

```
hxmc: the runtime symbol rt_null_access is defined in hxmc.rt.Faults, which hxmc.rt.Runtime does not import (for wasm32-wasi; MemLower.nullBlock)
```

The rule: `Runtime.hx` imports each module that defines such a symbol,
for every target that needs it. A symbol needed only under a define has
that condition in the list. `MirWriter.call` and `GcModule.exportOf` fail
the build when generated code calls an exported runtime function the list
lacks, so the list cannot fall behind. Not listed: what a linker, the C
library or DataGen defines, and the std's extern implementations
(`String_toUpperCase`), which fail the build of a program that calls a
missing one.

## Reachability

Haxe's default DCE keeps every field of a user class.
`ir/Reach.hx` then keeps only what the program can run, a rapid type
analysis over the IR before anything is compiled. From `main`, the exported
functions (and the other entries C finds by name: Objective-C, COM, JNI)
and `@:keep` methods:

- a function is live when live code calls it or makes a closure of it;
- a `@:hxmc.callback` is live when live code takes its address
  (`Callback.addr`, or passes it to a typed binding);
- a static initializer is live when live code uses a static it sets;
- a method is live when live code instantiates its class (or a subclass)
  and either dispatches on its selector or can look its name up.

Names looked up are those of structural and Dynamic access, literal names
passed to the runtime's lookups (`Reflect.field(o, "x")`), and names from
the runtime's own tables. A name computed any other way keeps every method
of the instantiated classes.

Dropped functions leave the method tables, so `Type.getInstanceFields`
lists the methods kept, as with `-dce full`. Dispatch rows are laid over
each other. Closures share a type when their signatures and captures
match; a closure capturing nothing is static data.

- **Statics through a class value** (`Reflect.field(C, "x")`,
  `Type.getClassFields`, `haxe.rtti.Meta`): a class used as a value gets a
  table of its statics, in Eval's order, kept when live code can have the
  class value. Functions not otherwise live are left out.
- **Static initializers** run at startup, in Haxe's order, as on every
  target, but only those of a class that has an `__init__` or whose statics
  live code uses: a class nothing uses never runs them, whatever DCE kept
  (`@:keep`, `@:ifFeature`). JS and Eval run those of every class DCE keeps,
  so registering through a static initializer (`static var r =
  register(...)` in a class nothing names) works there and not here; register
  in an `__init__`, which always runs, or use one of the class's statics.
  hxmc's own reachability, not the port: `porting.md` covers `haxe/src`.
- **`Type.createEmptyInstance`**: once it is used, it can make each class
  whose value live code has, so their methods are kept as an instance's. A
  class live code only tests (`Std.isOfType`, `Std.downcast`, the test of a
  receiver's class a dispatched call missing an argument makes for each
  implementation's default) is no value: the test reads its type index, and
  a class nothing makes keeps none of its methods.
- **`Type.createInstance`**: once it is used, each class whose value live
  code can have keeps a constructor entry. A class without a constructor,
  or whose entry was dropped, fails as on Eval (`Instance constructor not
  found`).
- **Classes by name** (`Type.resolveClass`, `haxe.Unserializer`): live code
  can have the value of each class it can name, so `Type.createInstance`
  and `createEmptyInstance` make those, which keeps their methods when a
  name is computed. It can name the classes that Haxe's `-dce full` keeps,
  marked on the code that can run (the target's constants folded):
  - the classes live code makes, uses as a value, tests (`Std.isOfType`,
    `catch`), casts to or reads a field of;
  - those a type of live code names: an argument's, a result's, a local's,
    a static's it uses, a field's of a class it can name, within an
    `Array`, a function type or an enum's arguments;
  - their superclasses;
  - those `@:keep` keeps: on the class or one of its fields, or `@:keepSub`
    on a superclass. Unlike the others, such a class is lowered when nothing
    else names it;
  - those a string literal of live code names (`Type.resolveClass("a.B")`).

  `Type.resolveClass` finds no other class, and reflection keeps nothing of
  theirs. A class only the types of dead code name (a method nothing can
  call, a dropped static) is not found, nor one a branch of another target
  names (`if (Mem.target() >= 9)`). Under `-dce std` Haxe also keeps the user
  classes nothing names, which the program does not have: `@:keep` the
  classes a program finds by name only (plugins listed in data, the classes
  of saved data a program reads but never makes).

  The lowering meets more types than the code that runs names: it lowers
  every method of a class it has met, live or not, the statics of a class
  used as a value, and a static variable's declared type with its class's
  static initializer, none of which a test of the target removes. So a
  class of another target can be among the program's classes (helder's
  `AndroidWindow`, whose statics' types name it), and with keep-all
  reflection its methods and their C functions were linked (`libandroid.so`
  in a Linux program, #134). A class marked for another target
  (`@:hxmc.android`, `@:hxmc.ios`, `@:hxmc.os("macos")`, `@:hxmc.wasm`,
  `@:hxmc.native`, as the runtime's classes) is found only when live code
  makes it or uses its class value, and its `__init__` runs on its target
  only. A test of the target folds as the left side of `&&` and `||` too
  (`Mem.target() >= 9 && x`), so what the right side calls is not reached.

  Typing meets more as well: a test of the target folds while lowering,
  after the typer has typed both branches and loaded every module they
  name. So hxmc's std puts Windows' system layer (`WinSys`, `WinNet`,
  `WinRt`, `Win32`, `Winsock`, `ComKind`) behind
  `#if (!hxmc.os || hxmc.os == "windows")`, each branch keeping its test of
  `Platform.os()`: a build that names another target does not type them,
  and the code is the same where `hxmc.os` is not defined. It is not when
  no target is named, as a program typed once into an archive for every
  native target is (the corpus), nor in the macro context: Eval's, and Mir
  macros', whose bundles fold the host's tests while lowering. Objective-C's
  kind (`ObjCKind`) is the native targets' and stays typed on each.

Before it, DCE: hxmc's std is a user class path (`-cp bin/hxmc/std`, last so
that its modules win), and Haxe's default DCE keeps the classes of user
files whole, `__init__` included, which reachability takes as a root. So
`hxmc.StdDce` gives every class and enum of an override (hxmc's std outside
its `hxmc` package, the runtime's) `@:dce` after typing: DCE keeps of them
what it keeps of the std module they replace. (Typing `haxe.Timer` for the
inline `stamp` loads hxmc's `sys.thread.Thread`, whose `events` reads
`haxe.EventLoop`; kept whole, it kept the event loop's `__init__` with the
threads' callbacks, 110 KB of a 235 KB program.)

`HXMC_STATS=1` prints the live functions and the data's parts;
`HXMC_REACH_WHY=<pack.Class.method>` the chain that keeps a function.

## Anonymous structures

An object literal's layout is a shape (`ir.ShapeInfo`): slot 0, then its
fields sorted by name, with Int and Bool two to a slot. Structural reads
and writes test the shape's type index or go through an inline cache, else
the runtime (`hx_anon_get_slow`, `hx_anon_set_slow`).

A field the layout lacks (`o.x = 1` on a Dynamic, `Reflect.setField`) goes
in slot 0: an array of (field id, value) pairs in insertion order. Every
reader sees both. `Reflect.fields`, `haxe.Json` and `haxe.Serializer` list
the own fields by name, then the added ones in order. `Std.string` prints
`{ a : 1, b : 2 }`. `Reflect.deleteField` removes added fields only; for an
own field it returns false, because the layout and type index are fixed.
`AnonFields` checks this against the reference's `--interp`.

## Native arrays

`hxmc.NativeArray<T>` is fixed-size storage in one GC allocation: header,
then packed elements. Bool takes 1 byte, Int 4, Float and Int64 8,
references 8; nullable numbers and Dynamic use reference storage. Indexing
lowers to plain loads and stores; references keep the write barrier.

`haxe.ds.Vector` (`hxmc/std/haxe/ds/Vector.hx`) is an abstract over it.
`MkStd` keeps upstream's Vector for Eval and macros.

- **Dynamic element type**: storage of any kind. Accesses test the kind
  inline. A typed view of such storage is checked once
  (`hx_narray_view`); a mismatch throws, as a cast does on HL. A
  NativeArray made for an erased type parameter is a wrapper whose first
  typed view converts the storage.
- **Empty arrays** are static, one per kind: `new Vector(0)` allocates
  nothing.
- **`NativeArray.literal([a, b, c])`** allocates once and stores each
  element.
- **Bounds**: `-D hxmc.native-array-outofbounds` decides at code
  generation (`Lower.bounds`). The test is IR, so the optimizer drops a test
  a dominating one decides. The std's own loops use `unsafeGet`/`unsafeSet`.

## Bytes

`haxe.io.Bytes` (`hxmc/std/haxe/io/Bytes.hx`) tests the range of every
access, reads as writes, on every target and in the Mir interpreter: out of
range, `get`, `getUInt16`, `getInt32`, `getInt64`, `getFloat`,
`getDouble`, their setters, `sub`, `getString`, `blit` and `fill` throw
`haxe.io.Error.OutsideBounds`. That is what Eval's multi-byte reads and
HashLink's writes throw; upstream leaves reads out of range unspecified
(HashLink's give 0, Eval's `get` null). A Bytes' data lies between its
header and the next object, so an untested read would hand out either.
`BytesInput`, `BytesBuffer`, `BytesOutput` and the typed arrays
(`UInt8Array`, `Float32Array`, ...) read and write through these, and
their ranges are tested without wrapping (`pos > length - len`: `pos +
len` near 2^31 is negative).

The test is one unsigned comparison: `pos` against `length` for one byte,
against `length - (n - 1)` after `length >= n` for n bytes, the test of the
length shared by every access of that size, read or write. Its comparison
is marked as a span's element check is (`Mem.spanUlt`), and the optimizer
drops it where the code around proves it (`Opt.condProp`): an index below
the length in a loop counting from 0 (`for (i in 0...b.length) b.get(i)`,
or below a bound tested against the length), accesses at constant offsets
after a test of the length (`if (b.length < 16) return;` then any access of
up to 8 bytes inside the first 16), and a table's masked index times the
element size (`t.getDouble((x & 0xFF) * 8)` after `t.length < 2048`). A
call between two accesses reloads the length, and the second one keeps its
test. `BytesReadLoops` names the tests left (`// bytes-checks:`),
`BytesBounds` the failures. A loop over 4-byte words
(`for (i in 0...b.length >> 2) b.getInt32(i * 4)`) is proved too. Measured
(`hxmc/test/micro/BytesReadBench.hx`, `make bench-simd`; the fastest of 5
runs): a byte sum, the word loop and a table of Doubles cost nothing
measurable, natively or on wasm32; where nothing proves the index (a
cursor over records, a resize's gathers, a loop to an `n` not tested
against the lengths) each access is one compare and branch more: the
record parse +25% natively and +45% on wasm32, `resize-bytes` +19% and
+21%, `ycc-bytes` +3% and +13%; the `span` and `simd` columns do not
change.

Neither `-D hxmc.native-array-outofbounds` nor `-D hxmc.span-checks`
changes these tests. Reads without a test, for code that proved its range
itself: `Bytes.fastGet(b.getData(), i)` (upstream's, unspecified out of
range: the BytesData's indexing, a NativeArray's, which
`-D hxmc.native-array-outofbounds` decides), a span in a kernel
(`ReadOnlySpan.ofBytes`, whose element checks `-D hxmc.span-checks=0`
drops), or the address in `@:hxmc.unsafe` code (`hxmc.unsafe.BytesPtr`).

**Storage outside the heap.** A mapped file's Bytes (`hxmc.MappedFile`,
[using.md](using.md#mapped-files)) has ordinary `T_BYTES` storage whose
header and bytes live outside the heap. `Os.mapFile` reserves a page plus
the file's size, keeps the first page anonymous and maps the file over the
rest (`MAP_PRIVATE | MAP_FIXED`, read and write). Windows reserves 64 KB,
commits its last page, then maps a `FILE_MAP_COPY` view after it, through
`WinRt.mapFile`.
`hxmc.rt.Bytes.external` writes the header in the last 8 bytes before the
data. To the collector this is the image's static objects again: an address
outside the nursery and the old space is never copied, scanned or counted,
in minor and major collections, the parallel ones, the census and
`objsize`. So the representation and every Bytes access stay the same, with
no flag and no indirection. `BytesReadBench` builds to the same machine
code with this change or without it. Nothing tracks whether such storage is
still reachable, so it is never unmapped. A program with compressed
references reads the file into the heap instead: its fields hold only
addresses below 32 GB, and the heap takes that range (`PosixSys.fileMap`,
`WinSys.fileMap`). The case `MappedBytes` checks all of this.

## Values of type parameters

A value of a type parameter is a tagged 64-bit word (issue #127,
JavaScriptCore's encoding): either a reference, as Dynamic holds it, or an
Int or Float in the word itself, so that storing a number in a `T` slot
allocates nothing. `Lower.lowerTy` gives a type parameter the IR type
`TRef(RTag)`. `Null<Int>` and `Null<Float>` (also optional arguments of
those types) are words too: their IR type stays `RNull(TI32)`/`RNull(TF64)`,
so arithmetic, ordering and defaults keep their null-aware rules, but the
representation is the word's (`Ir.isWord`, repr `t`): null is 0, a number
is encoded as its kind, a box from Dynamic is taken as it is, and
`Null<Bool>`/`Null<Int64>` still box (a Bool's word is its box anyway).
A `NativeArray<Null<Int>>` stays a view of its own (checked against
`NativeArray<Int>`'s storage), its elements boxed.

| Word | Value |
| --- | --- |
| `0x0000_xxxx_xxxx_xxxx` | a reference: null is 0, and every address (the heap, static data, the C heap) is below 2^48 |
| `0x0002_0000_0000_0000` to `0xFFF2_0000_0000_0000` | a Float: its bits plus 2^49; NaN is made canonical first (word `0x7FFA_0000_0000_0000`), so -0, the infinities and subnormals keep their bits |
| `0xFFFF_0000_xxxx_xxxx` | an Int: its 32 bits under the prefix 0xFFFF |

A Bool is its static box and an Int64 a box: references. A reference may
be a box too (a number that went through Dynamic), so decoding goes by the
tag first, then through the box as Dynamic's conversions do.

- **The collector** needs nothing: every scalar's word is at or above 2^49,
  outside every heap range, and forwarding tests addresses against its
  regions (`Gc.inYoung`, `inFrom`), as it skips the static boxes.
  WebAssembly's granule table covers 4 GB: `wasm/Gc.hx` reads it only for
  a word below that (`granOf`). With `RT_VERIFY=1` its heap walk accepts in
  a reference slot only null, an address, or a word of the encoding (an
  Int's, a canonical NaN's, not the nursery's pattern). The census counts
  such words apart (`tagged scalars`).
- **Code** encodes and decodes inline: the object-level operations `Tag` (an
  Int or Float to its word, without a branch) and `Untag` (a word to an
  Int, Float or Bool: the expected kind decoded inline, anything else by
  `hx_tag_int`, `hx_tag_float`, `hx_tag_bool`, `hx_tag_i64`; or to Dynamic:
  a reference as it is, a scalar boxed by `hx_tag_box`), lowered by
  `MemLower.tagFrom` and `untagTo`. The runtime's `hxmc.unsafe.Mem` has them
  as intrinsics (`tagInt`, `untagDynamic`, ...): the corpus's `TaggedWords`
  checks both against `Tagged`'s and the expected bits.
- **Where words live**: the locals, arguments and results of type `T`, the
  fields of type `T` of classes and the arguments of type `T` of enum
  constructors (Facts' field kind `t`: the runtime's `Dyn.boxSlot`,
  `Type.enumParameters`, `Type.enumEq` and `Std.string` box such a word or
  compare it as a number), closures' captures and arguments, and statics
  of `Null<Int>`/`Null<Float>` (kind `t` in the statics' table:
  `Dyn.staticGet`). Storage the
  runtime reads as Dynamic holds Dynamic, never a word: an `Array<T>`'s or
  `NativeArray<T>`'s elements (`Lower.stored`), a structure's fields (also
  where the shape's first object had a class's type there: shapes are
  shared by representation), and the arguments and results of what the
  runtime implements (an extern's signature, Array's and String's methods:
  `FnLower.hty`, also inside function types).
- **Conversions** (`FnLower.coerce`): an Int or Float to a word inline
  (`ETag`), a Bool or Int64 boxed (a Bool's box is static); a word to a
  number inline (`EUntag`, the other kind and boxes by the runtime, which
  allocates nothing); a word to Dynamic, `Null<T>`, a structure or an
  extern's instance boxed where it is a scalar's (`EUntag` to a reference: a
  test inline, `hx_tag_box` on the slow path only, which a cold site roots
  around, `Roots` and `GcPoints.cold`); a word to a class's, an enum's, an array's or a
  function's type as it is (no scalar is one: an explicit `ECast`); any
  reference to a word as it is. Reading an `Array<T>`'s element as a word
  encodes an Int or Float element rather than boxing it (`hx_aget_t_slow`).
  `Opt` folds a word decoded where it was just encoded (a scalar-replaced
  field, an inlined generic function).
- **`==` on `T`** (`FnLower.equality`, `MirBuild.tagEq`): equal words are
  equal values but NaN's word; two different Ints' words are not; anything
  else by `hx_tag_eq_slow`, which compares numbers of either kind and boxes
  by value and references as `hx_dyn_eq`, without boxing. So NaN != NaN, -0
  == 0, and a boxed 3 from Dynamic equals an encoded 3.
- **Signatures**: a closure's signature key has `t` for a word (`Ir.repr`),
  so a function of `T` and one of Dynamic or of a class differ and convert
  through an adapter (`FnLower.coerce`), which boxes or decodes. Where a
  closure of concrete reference types is passed to a generic function
  (`Lambda.map` with a function of `String`, an iterator of the port's)
  the words it gets are references of its types, so it is passed as it is
  (`FnLower.sameClosure`), without an adapter. A Dynamic converted to a
  function type (an `Array<Lexer->T>`'s element, Dynamic's) keeps a closure
  whose signature differs only in that safe direction, a word taken where
  a reference is given or a reference returned where a word is read
  (`hx_clos_of_sig`), rather than calling it through a dynamic adapter. A method implementing a
  declaration of `T` takes and returns words (`Lower.rootDecl`), so an
  override of concrete types decodes without allocating. The runtime's
  dynamic calls convert by the key (`DYN<s>` trampolines, `Dyn.anonCallSlow`).
- **Structural calls**: a structure's method signature has words where the
  structure is generic, a class's method may not (`Iterator<T>.next` on an
  Array's iterator, which returns Dynamic; `Iterator<Int>.next` on a generic
  class's). The inline cache takes a method of either signature and
  converts the result or the arguments as it calls (`Ir.anonAlternatives`,
  `MemLower.callAnon`); the slow path roots the references and words it
  passes in pushed slots (`hx_anon_call_slow_r`), since the runtime
  allocates before it has read them all. It boxes what it passes, which a
  struct value is not: a function taking or returning one is read as the
  field (a closure, or the class's method bound by `hx_anon_get_slow`, of
  the method table's signature, without the result's address) and called
  as a closure.
- **The build checks** every function's final IR for a word reaching
  Dynamic, a number, a structure's field or the runtime's arguments without
  a conversion (`hxmc.ir.TagCheck`): a missed boundary fails the build,
  naming the function and the expression, instead of crashing the program.
- **Verify mode** (`-D hxmc.verify-tags`): a word read as a reference ends
  the program with a message (`rt_tagged_access`). Each operation on objects
  tests the reference it dereferences (`MemLower.verifyRef`: fields, enum
  tags, type tests, unboxing, virtual, closure and structural calls,
  arrays, native arrays), and so does each `Mem.addr` of the runtime, the
  conversion every runtime function reading a Dynamic goes through. A
  missed conversion from a type parameter to Dynamic shows at the first such
  read, not as a crash later. The corpus's verify lanes build with it
  (`Corpus --verify-tags`, with `RT_VERIFY=1`: `make quick`, CI's corpus
  job).

## Where struct values are boxed

A `@:hxmc.struct` value is the address of its memory in a frame, an
object, a static or native memory ([interop.md](interop.md#struct-values)).
Storage that is not typed with the struct holds references: there the
value is copied into a box, an immutable object (8 bytes of header, then
the struct; 32 B for three Floats), on every store. By design: Array,
Vector, the maps and every type parameter are erased to element kinds that
are scalars or references, and `null` needs a reference.

| Boxed on every store or pass | Not boxed |
| --- | --- |
| `Array<S>` and `haxe.ds.Vector<S>` elements (a read copies out, without allocating) | locals, parameters, results (copied through the frame) |
| `Map<K, S>` values, any `T` of a generic class or function (not `@:generic`) | fields of classes and structs, statics |
| `Null<S>`: an optional argument `?s:S` when given, a `Null<S>` result or local | closures taking or returning `S` |
| `Dynamic`, `Std.string`, string interpolation, `trace` | `Slice<S>` and `Ptr` (native memory: [interop.md](interop.md#native-memory)) |
| an enum argument that escapes its function | a `for` over an array literal of struct values, even with a `continue` or `break` (`FnLower.structLiteralLoop`) |

The box is never written: `arr[i].x = 1` is a compile error (copy out,
change, store back). Escape analysis removes a box that does not leave its
function (an enum value switched on where it is made).

In a hot path:

- **Sequences**: a `Slice<S>` from an `Arena`, or an object with one field
  per element, rather than `Array<S>`; or parallel `Array<Float>`s.
- **Optional values**: a sentinel (`static final NONE = new Size(-1,
  -1)`, tested with a field) or a `Bool` result with an out parameter (a
  struct field of the caller's object, or a `Ptr`), rather than `Null<S>`.
  A `Null<S>` result is boxed even when the caller only tests it.
- **Optional arguments**: an overload or a second function without the
  argument, or the sentinel as the default, rather than `?s:S`.
- **Generic code**: `@:generic` (a copy per type) or an `inline` function,
  whose struct parameters stay structs.

Open: unboxed `Array<S>` storage and `Null<S>` as a presence flag beside
the value ([plans/lowlevel.md](plans/lowlevel.md#struct-values-in-generic-storage)).

## Null access

A read or write through null throws `"Null Access"`: a field, an enum's
tag, an Array, a String's methods, a Vector, Bytes, a map, a call through a
null function, a virtual or interface call. Dynamic access throws the same
(`d.x` too, where Eval gives null). A call of a null Dynamic throws `Cannot
call null`. Where hxmc words it differently from Eval: `field access on
null` for field reads and a String's length (a fault cannot tell those
apart), and a method called directly on null runs until it reads `this`.
`NullAccess` and `NullAccessThreads` check this against the reference.

### Native targets: the fault handler

Generated code reads through references without testing them. A null one
faults near address 0, and the fault handler (`rt/Faults.hx`: `sigaction`
on Linux, Android, macOS and iOS; a vectored exception handler on Windows)
turns the fault into a throw. It does not unwind itself: it changes the
interrupted context so the thread runs `rt_null_access` as if the faulting
instruction had called it, Go's way. Two rules keep this right: `Roots`
roots what a try's handlers read, and `Opt.forwardStores` keeps a store
before an access through a reference not yet dereferenced. With no fault
there is no cost.

A fault counts as a null access only when the hardware reported it, its
address is within 64 KB of 0, its instruction is in the program's image,
the thread is one of the runtime's running Haxe code (not in a safe region
or the stopped-world collector), and the innermost handler is at or above
the faulting frame. Any other fault goes to the previous action: the
process dies of the signal as before, or a host's handler runs. A shared
library puts the previous actions back when it ends. `RT_NULL_ACCESS=0`
installs nothing.

Limits: a large index into a null Vector without bounds tests lands beyond
64 KB and crashes; a fault outside the image (the glibc mode's C library, a
driver) crashes; a fault inside the runtime while it holds a lock would
leave the lock taken.

### Core dumps

The runtime reserves about 35 GB of address space natively (two 16 GB
old-space regions, the nursery, 1 GB stacks for the main thread). On Linux
and Android the reservations are marked `MADV_DONTDUMP`, except what the
program uses: each old-space region up to its limit, the nursery up to its
size, each stack's last 8 MB (threads' C stacks too), and the faulting thread's stacks. Without
this, a crash piped to systemd-coredump wrote tens of gigabytes. The corpus
case `CoreDumpSize` checks it.

### WebAssembly: explicit tests

WebAssembly has no faults to catch, so `-D hxmc.null-checks` (on by default
for `wasm32-wasi`) tests each dereference (`MirBuild.nullCheck`,
`MemLower.nullTest`). The tests share one block per try that calls
`rt_null_access`. A test is
dropped where the value is known non-null: data at a symbol, an object made
here, a value tested on every path. The cost is about 5% in size and
instructions.

## Maps

`IntMap`, `StringMap` and `ObjectMap` (`hxmc/std/haxe/ds`) are compact
insertion-ordered tables, as in Python and JavaScript: entries appended to
an array, found through an open-addressing index with linear probing, at
most half full, no tombstones. Each index slot holds what is compared
first (the key, a string's cached content hash, or an address hash) and the
entry number, so a miss reads only the index.

### String hashes

A string's content hash (`Str.hash`, cached in its header) takes 8 units
at a time: a chunk's low bytes as one little-endian word, its high bytes as
a second only where one is not 0 (a one-byte and a two-byte string of the
same units hash alike), each mixed in by a 64-bit multiply, the length
first, folded to 32 bits. The compiler computes the same for literals
(`DataGen`) and string switches (`FnLower.strHash`).

### Identity maps

`ObjectMap` (also `Map<SomeClass, V>`, maps of anonymous objects and
functions) hashes the key's address, as Go's `map[*T]V` does
(`hxmc.rt.IdHash`). The collector moves objects, so it counts collections
(`hxmc_gc_count`, `hxmc_gc_majors`). Each map records the count it is
current with and checks it first. After minor collections only the keys
that were young when added can have moved; the map lists those and
reindexes them. After a major collection every entry is reindexed. A map
shared by reading threads is updated by the first that finds it stale,
under `hxmc_idhash_lock`. `Map<SomeEnum, V>` is upstream's
`EnumValueMap`, not an identity map. `ObjectMapGc` checks maps across
collections; `make bench-micro WHICH=maps` measures them.

### Maps and threads

A map is not safe to use from several threads at once without a lock, as
on other targets. What hxmc adds is that such a race fails where it happens,
as Go's maps do, instead of damaging memory that something else uses
later:

- **Writes are marked.** `set`, `remove`, `clear` and `reserve` set the
  map's `writing` field for their duration. A write that finds it set
  throws `"concurrent map writes"`; a read (`get`, `exists`, `copy`,
  `toString`, an iterator's `next`) that finds it set throws
  `"concurrent map read and map write"`. The field is a plain one, not an
  atomic: it catches most races, not all (two writes can both find it
  clear).
- **The arrays are never left.** The maps' arrays (`hxmc.rt.MapSlots`) are
  read without testing each index, as the maps keep theirs in bounds. A
  race can break that: a thread can read a table's arrays before a growth
  and its counts after it. So each operation reads the arrays once, tests
  that they are as large as its counts say before it probes, and tests
  each entry the index names before reading it. Every probe loop stops
  after visiting each slot once (an index without an empty slot is a
  race's). Any of these throws `"concurrent map access"`.
  `ObjectMap.update`, which has no GC point and holds
  `hxmc_idhash_lock`, returns false instead and its caller throws.

All three are Strings, as `"Null Access"` is. A map that threw one may
be left in any state, and throws again. `MapRaces` (the corpus) races
four threads on each kind of map. The tests cost about 1 ns an operation
on a table in the cache (`make bench-micro WHICH=maps`: 8 to 25% of
operations of 4 to 35 ns); the compiler building itself takes the same
time, and 1% more memory at its peak (the field, in every map).

## Module cache

The compilation server's HXB module cache, made durable
(`ModuleCache.hx`, `ModuleCacheState.hx`, `WatchedCallbacks.hx`,
`CheckingHxbWriter.hx`, `Skeletons.hx`, `ModuleStore.hx`; the store:
`CacheStore.hx`, `CacheKey.hx`, `CacheDir.hx`). Usage:
[using.md](using.md#fast-rebuilds).

**The store** is `<cache>/modules/<layout>-<tool>/`, one directory per
build of the tool, in one layout for every user. Each entry is named by its
key (`CacheKey`: a kind, then a hash of its content and of what it depends
on):

- indexes (`i/<key>`): per working directory, class paths and std, the
  typed modules; per output, the objects its last build used and its
  up-to-date record; per command line, its Mir macros' objects. Each
  starts with a header naming the packs and objects it keeps;
- packs (`p/<name>.pk`): the modules' HXB, one per build that writes,
  written on a thread beside the build;
- objects (`o/`): a module's, named by the hash of its lowered IR and shared
  by every output, or a Mir macro function's. `<out>.hxmc/` holds them only
  where the cache cannot be written.

Once a day a build removes what has been unused for 14 days, and the packs
and objects no index names. The size cap holds as builds write: each build
appends its bytes to `modules/size.txt`, and past the cap it trims to 80%,
other tools' directories first (and those of an earlier layout, which no
build reads). Removal tolerates concurrent builds. `CacheCheck` tests the
store.

**Variants and keys.** An index keeps variants of each module, each with
the defines it read (its file's conditions, its macros'
`Context.defined`, and what the compiler read while typing it). A build
restores the variant whose reads match, so a define only some modules read
leaves the others restored. Up to four variants per module are kept, so
builds that alternate (native, wasm) each restore their own.

**Validation** is lazy, for the modules a build loads. A file is compared
by content hash where its date or size changed; its path must still
resolve to it; each dependency must have the hash it had: the hash of its
interface (`ModuleInterface.hx`: declarations without the bodies of
functions with written types), or of its whole content across contexts.
A module typed again whose interface did not change leaves its dependents
restored (early cutoff). An undone edit restores the earlier variant.
These make a module's key (`CacheKey` `TypedModule`: its file's content,
its reads, the hashes its dependencies had), and each module of the store
gets one verdict a build: restored, typed again with the same interface, or
typed again with a new one (`ModuleCacheState.verdicts`; `HXMC_STATS=1`
counts them).

**Macros.** Modules built by macros are restored. Static variables of
macro classes used during a module's typing are kept with it; if a later
macro uses that state, the build runs again with those modules typed
(`HXMC_MODULE_CACHE_RETYPE`). Such a module's fields may come from that
state (a registry other modules' macros fill), not from its file, so a
module typed again for it has no early cutoff: its dependents are typed
too, and if its fields changed while modules depending on it were already
restored, the build runs again with them typed. It is restored only
beside the same modules keeping state there as when it was typed, and in
the same program (the classes on the command line: the order its macros
ran in). A restored module that refers to a field its class no longer has
runs the build again from nothing. A callback registered during a module's
typing (`onGenerate`, ...) types that module every build. What a macro's
result depends on beyond the sources comes from hooks in the macro std
(`EvalStdLib.volatileHook`, `fileHook`, `envHook`): volatile calls make the
module typed every build; file and environment reads are recorded with
their values. HXB does not keep the modifiers of unbound monomorphs or the
type sort's walks; the cache keeps those too.

**Modules macros define** (`Context.defineType`, `defineModule`) are kept
with the module whose typing defined them: restored only when that module
is part of the build (restored, or typed again with the same content: the
defined module depends on it by content), never on their own (a later
`Context.getType` would bring the old definer, and what it depends on, into
a build that does not have it). A dependency on a defined module has no
early cutoff: it has no source to be typed again from, so its dependents are
typed again and their macros define it again. The store knows both edges by
the macro's own: the compiler keeps one edge per pair of modules, the last
one added, so a defined module whose code calls its definer, or a definer
whose code names what it defined (helder's `Jobs.run`: the job's wrapper
and its call site), ends with typing edges both ways; the store keeps the
macro's. A build that still finds a module only a macro makes asked for
from its source (restored modules refer to it, the macro that made it is
not run again) runs again from nothing, its index removed. What a callback a macro
registered (`onAfterTyping`, `onGenerate`) defines or adds as a dependency
outside the typing of a module is not kept: the compiler attributes it to
the macro API's current module, whichever module's typing made the macros'
context, and restored with that module it would come back into other
programs, or into a build whose callback defines it again ("Cannot
redefine module"). The callback runs every build and makes it again.

**The compilation server** (in memory) follows the same rule for what a
callback defines: the port does not make it a dependency of the macro
API's current module (`MacroContext.defineType`, `defineModule`; a
divergence from upstream, [porting.md](porting.md#divergences-from-the-reference)),
so a later compilation that reuses that module does not bring the
definition back beside what the callback, run again, defines (helder's
`Late_<hash>`: two generations of a class in one program, the old one's
code reading the new one's data). A callback a macro registered while a
module was typed is registered again only when that module is typed again,
so the module whose typing registered a callback that defined a module is
typed again in the server's next compilation (`ServerCallbacks.hx`,
`ServerCache.checkModuleHook`), as the module cache types such a module
every build.

A server has one macro interpreter for all its contexts (one per
signature: a check's `--no-output` and a build, a display request, another
program), each with its own modules. Upstream starts a macro class's
statics again from their initializers whenever the interpreter is handed
the class from another module than the last one, so builds that alternate
between two signatures reset its `@:persistent` statics at each switch,
while each context keeps reusing the modules whose macros set them. The
port keeps those values by the dropped module's signature and gives them
back when that same module comes back (`EvalPrototype.addTypes`, a
divergence from upstream,
[porting.md](porting.md#divergences-from-the-reference)): each context
sees what its own modules left (helder's `HostMacro.template`, ViewRuntime's
fields kept by its build macro: "the runtime's fields are not known" in
every build once a check and a build had alternated). A signature's values
go when the server removes its context (stale, `clear`, `softClear`).
An error in the macro context discards the interpreter, those values
with it (as upstream); the server then taints every cached module whose
typing ran macros or loaded the macro context's modules, in every context
(`CompilationCache.Cache.taintMacroModules`, a divergence from upstream),
so their macros run again in the next interpreter: else a module whose
build macro kept state there stays restored without it, and every later
build that reads the state fails.

**Not cached**: display requests, the server itself, several
compilations, init macros, deprecated defines, HXB libraries and output,
WASI. A callback registered outside a module's typing, or a macro setting
a define, makes the build write nothing. A module whose types share a path
(eval's `mbedtls.SslAuthmode`) is not kept.

`make test-module-cache` checks that outputs are byte-identical with and
without the cache; `make fixpoint` builds the tool cold, warm and off.
Open items: [plans/compiler.md](plans/compiler.md#cached-modules).

### What a compilation server keeps

Between requests a compilation server keeps a context per signature (the
typed modules of each program it built, and their macros' contexts),
hxmc the objects of each output it wrote (`Driver.memObjs`: wasm32's are
not kept on disk) and the macro interpreter. Measured with helder's
compiler as wasm32 (helder's todo, then its ts-todo, each built and then
edited): 285 MB live after todo, 494 MB after both; of those, the
contexts 271 MB (both programs'), the lowered bodies (since
no longer kept) 86 MB, the objects 21 MB, the program the last build lowered 21 MB, the macro
interpreter and the rest 75 MB.

- What one build sets for its code generation is released after it
  (`Driver.release`: the functions that may be inlined, the reference
  slots of the types).
- `-D hxmc.server-mb=<n>` (each compilation's own)
  caps what it keeps (`ServerMemory.hx`). A compilation's group is its signature at the start of its typing and the
  contexts it touched (and their children). When a compilation is of
  another group than the last request's, a major collection runs first,
  and if what is live, and as much again for its group when that is not
  kept, is more than n MB, the least recently used other groups are
  dropped, one by one, before it types anything. After a request, when the
  heap holds more than n MB and other groups are kept, a major collection,
  and the least recently used other groups are dropped while what is live
  is more. A group dropped is its contexts (not those a kept group uses),
  the objects of its outputs, the macro interpreter
  (made again by the next compilation's first macro) and the filters of
  the last macro context; its next build is a cold one. What one group
  keeps is never dropped: the cap is no limit on one program. `hxmc.stats`
  prints what is dropped; `make dev-check` builds two programs in turn
  under a cap of 1 MB, each build against a fresh one.

## Macros on the Mir interpreter

`-D hxmc.macros=mir`, in the native compiler (`haxe` with hxmc built in,
the npm package's: `bin/npm/native/<target>/haxe` for the six native
targets, below; not the WebAssembly one): macros run on the Mir interpreter (`hxmc.rt.Interp`), not
Eval. The macro context is typed for hxmc (its std in front, the hxmc
custom target: `MirMacros.setupPlatform`); a macro function, with what it
reaches, is lowered when a macro first calls it, in bundles the compiler
links into itself (`macro.Loader`), each function compiled for the
interpreter the first time it is called (below), and the std's functions the
compiler has alike (the same fingerprint, from the compiler's own table:
`macro.HostTable`) run as its native code. Macro values are the compiler's
own (`MacroApi.MacroNativeValues`). `-D hxmc.run=mir` (or `HXMC_RUN=mir`) runs
`--interp`/`--run` programs the same way, with hxmc's semantics. The choice is
made once a part's arguments are applied, hxml files included
(`compiler.Args.processedArgsHook`, `HaxeMain.runEngine`): the part becomes a
build for hxmc (`hxmc.interp` instead of `interp`, hxmc's std) that
`MirRun.run` runs instead of writing. `Sys.programPath()` gives Eval's answer,
the main file's full path (`hxmc.RunHost`).

A native build of a program that has `hxmc.interp.MirMacros` (the
compiler, `hxmc.HaxeMain`, and the tool) is a Mir host (`Options.mirHost`;
`hxmc.unsafe.Mem.mirHost()`, a constant the lowering folds, is 1 in its
code): every function stays, it carries the host table, the pools and
spare type, signature and global entries (`macro.MirHost`), and the
std's parts for code it loads (`EvalCompat`, the interpreter's `CALLX`)
are compiled in. Other programs lower none of it. There is no build
flavor: on linux-x86_64 this costs the compiler 4.4% raw and nothing
gzipped (plans/compiler.md, "Mir macros").

A bundle for the interpreter carries no native code, so interpreted code
never needs executable memory: its functions are descriptors
(`InterpGen`), its data and dispatch rows are in memory of malloc's, only
64-bit absolute relocations are applied, and nothing is mapped executable
or below 2 GB (the Loader throws if a bundle for the interpreter has code;
`HXMC_MACRO_STATS=1` reports its bytes, `make mir-check` checks them).
Every crossing goes through a register image, a buffer of words the
interpreter reads and writes, and functions of the compiler that move it
in and out of the ABI's registers (`interp.InterpAbi`):

- interpreted code calling native code (the compiler's functions, the C
  library) writes each argument where the calling convention puts it
  (`CallConv.place`, at compile time) and calls `hxmc_interp_callout_r`
  (or `_s`, with stack words), which loads every argument register from
  the image, calls, and stores the result registers back (taken as the
  parts of a struct result: `MIns.cRet`). An allocation's slow path calls
  `hxmc_alloc_slow` so; the instruction selections' expansions (atomics,
  float32 conversions) are the interpreter's own operations; the
  compiler's thread-local variables are read and set through accessors it
  carries (`hxmc_tls_get$<name>`, `hxmc_tls_set$<name>`).
- native code calling an interpreted function (a dispatch row, a method
  table, a closure, a maker of `Type.createInstance`, a signature's
  trampoline, a callback the compiler keeps) calls an entry of one of the
  compiler's pools (an integer or a double result, with or without stack
  words: 1024, 256, 128 and 32 entries, ten times the most measured, the
  formatter build's 70; an exhausted pool is an error that names it), which passes its arguments and
  its number to the interpreter (`hxmc_interp_pool_enter`: the function
  the Loader gave that entry, its arguments by the descriptor's parameter
  sources). The Loader gives an entry out the first time a function's
  address is needed (the formatter's macros: 70) and never takes it back.
- the signatures' dyn and bound trampolines are interpreted too, and so
  are the runtime's functions the compiler lacks.

The call-outs, the pools and the accessors are Mir, compiled into the
compiler by the target's own back end (81 KB of code on x86-64: the
pools' entries are 32 bytes each), so a
platform needs no machine code of its own for them: the per-ABI part is
`InterpAbi`'s. Each of those functions takes every argument register,
then stack words, whatever the function behind it takes
(`CallConv.ALL_REGS`): where integer and float arguments take registers
independently (System V x86-64, AAPCS64) that is the convention's own
placement; Win64 assigns them by position (rcx or xmm0 for the first, ...),
and there the entries take both registers of each of the first four
positions, so one pool serves every signature, and the call-outs pass both
from the argument's word (a variadic callee reads a float from the integer
register too). Apple's arm64 packs stack arguments by their C size and puts
variadic ones on the stack, both carried by the image's stack words as
they are; x18, the platform's register on Apple and Windows, is never
allocated. The macro context and `--run` take the compiler's own target.
The native compiler is cross-built for linux-x86_64, linux-arm64,
macos-x86_64, macos-arm64, windows-x86_64 and windows-arm64 (`make
bin/npm/native/<target>/haxe`), and CI's Linux x86-64 test job runs it
(the Mir lane): the corpus in it (`Corpus --mir-run`, as `make
mir-check`; the cases known to fail there: `Corpus.MIR_RUN_KNOWN`),
the macro cases with Mir macros against the reference (as `make
mir-check`: 66 of 67, Issue11631 uses Eval's `mbedtls`). The compiler carries the table of its
symbols and its functions' fingerprints and flags as data
(`macro.HostTable`, made at its link: 212 KB on linux-x86_64). Its
symbols are the ones code loaded at run time can name: not the
compiler's own classes' entities, which the macro context and `--run`
programs type again (20,439 of 63,450). A name is found through a
minimal perfect hash (PTHash's: a 16-bit pilot per bucket of the name's
64-bit hash, 21,078 slots) and checked against the 32-bit check of its
slot (a name the compiler lacks: one in 4 billion passes); the value is
32-bit and relative to its own place in the table (the link resolves
it, so the system's loader moves nothing), the kind four bits; the
fingerprints have their own perfect hash. A lookup takes about 0.23 µs,
2,500-7,000 per build. On Windows and macOS, where the C library is
imported from DLLs or bound from libSystem, the table also names the
compiler's imports (`HostTable.imports`: their thunks, or bound in place),
and a C function the compiler imports nothing of is looked up as the
system's loader would bind it (`Loader.systemSymbol`: `dlsym`, or
`GetProcAddress` in the DLL of its `@:hxmc.lib`). `<exe>.syms` is still written next to it, for
people (`RT_CENSUS_WHY`'s globals); nothing reads it.

What macro code sees as on Eval (`hxmc.rt.EvalCompat`: on while macro code
runs, off inside the API's functions): `Std.string` as `EvalPrinting.s_value`
prints (`{a: 1, b: x}`, the fields by their names' OCaml hashes; nesting
below depth 5 as `<...>`; `#fun`, `#closure`, `Class<C>`, `Enum<E>`; a
position as `#pos(file:line: characters a-b)`), `Reflect.fields` in that
order, `Type.getClassName` of a position's class `haxe.macro.Position`. A
caught typing error is a `haxe.macro.Error` with its `childErrors`; `$v{}`
of an integral Float is a Float. A compilation that types the macro context
again (`--next`, the compilation server) starts a new generation of bundles,
as Eval drops its prototypes, and a reused macro context runs its static
initializers again (`EvalMain.doReuse`), in the order of the classes' paths'
hashes as Eval's `static_prototypes#reset` walks them; statics without an
initializer keep their values. A bundle's static initializers run in the
order their classes were handed over (`EvalPrototype.addTypes`). Eval
drops only the prototypes of the types typed again, so a class of the new
generation whose module is the same as an earlier generation's carries
its statics over (`Loader`: the slot of a reference, the value of a
scalar) and does not run its initializer as it loads; this holds when the
macro context is typed again partway through a compilation too. Each
compilation hands over the types of the modules not typed again as other
objects of the same modules, which a generation lowers as the first ones
(`Lower.samePaths`). `Context.error` ends its macro only: the call has no
value, as Eval's `catch_exceptions` makes of `Abort`. `make
mir-check` (`hxmc/test/MirServerCheck.hx`, in the Mir lane but on
Windows) compares a server with Mir macros to the reference's through edits.

An uncaught exception of macro code is reported at the line of its
innermost frame of macro code, then each caller's line ("Called from
pack.Class.field", a frame repeated once with its count), the macro
call's position last; a `haxe.macro.Expr.Error` at its position with its
child errors; a callback the compiler calls (`Context.onAfterTyping`, ...)
without a macro call's position. The stacks are the runtime's
(`hxmc.rt.Stacks`, "Debugging"): the macro code is lowered with its lines
as a native build is (`Lower.lines`), InterpGen writes each function's
lines and name into its descriptor (`H_POSITIONS`), and an interpreted
frame links the one it was called from (`Stacks.interpCur`) and keeps the
call it makes. A walk puts each interpreted frame in the place of the
`Interp.exec` running it, so `haxe.CallStack`
(`callStack`, `exceptionStack`) works in macro code, and the frames of
the compiler around it are named through its table of functions and
lines, which a Mir host always has (its own throws record no stack:
`hxmc_stack_flags` 0). While interpreted code runs, a throw that reaches
one of its frames is recorded; the interpreter's catches that pass an
exception on keep that record (`Stacks.rethrowing`). A function without
calls of its own may be inlined, as natively: its throw is at its caller's
line. The lines do not count in a function's size for the cold
path (`COLD_WORDS`: its `Fingerprint` without positions), so the same
functions are optimized as without them. `MirServerCheck` checks the reports (`EXPECTED`). `haxe.Exception`'s
`stack` stays empty in macro code: it would record a stack for each of the
compiler's own exceptions while a macro runs.

The std and the runtime in the macro context: hxmc's std loads all of the
runtime (`Std` imports `hxmc.rt.Runtime`), and a macro reaches few of the
functions of the std's files the macro context loads, so their bodies are
parsed and typed when they are asked for (`interp.MacroRuntime`). A file
of the std (hxmc's, Haxe's: not the program's, whose errors stay where
they are) is parsed without its methods' block bodies (but constructors',
macros', dynamic, extern, abstract, overloaded and generic methods' and
those of abstracts): the lexer passes over the source up to the body's
closing brace (`Lexer.skipBlock`: its strings, comments and regular
expressions, its lines recorded as the rules would; the stream's tokens
when the body has a preprocessor directive), and an empty block at the
body's position stands for it (`ParserEntry.SkippedBodies`), parsed from
the source when the body is typed (positions as a parse of the whole file
gives them). A method of the std whose callers need only its signature
(its type written in full; not a macro, generic, overloaded, a coroutine,
a constructor or an `__init__`, nor of an interface or an extern class)
is not typed with its module (`TypeBinding.lazyBodyHook`): its `cf_expr`
is a function of its typed arguments whose body throws, an inline one's
type stays lazy (an inlined call forces it), and the typing waits in
`TypeBinding.lazyBodies`. Lowering defers such a body, and that of a class
not handed over yet (`Lower.bodyReady`); `MirMacros` has the deferred
bodies typed (`MacroRuntime.typeBodies`: the macro context finalized and
flushed, as for a macro's module, then the expression filters on the
bodies of the classes handed over before:
`MacroContext.lateFieldFilters`), then lowers them. The static
initializers' sort (`Finalization.sortTypes`) types the bodies it walks;
before a context's modules are encoded (the server's
`CommonCache.cacheContext`, the module cache) its bodies are typed
(`TypeBinding.typeLazyBodies`), so an encoded module has them all. A cold
trivial macro types 834 bodies in the macro context, the formatter's
build 926 (1,460-1,490 before; Eval 677 and 711).

A static function of the runtime the compiler has, whose declared
signature is all its callers need (no optional argument; its result's
type written, or no value returned: Void, from whether the source passed
over has a `return` of a value) and that the Mir inliner does not copy
into callers (its fingerprint's flags), is never typed: its body is one
that throws, marked `@:hxmc.hostCode` (`TypeBinding.untypedBodyHook`);
`Lower` makes it a function without body whose facts (no GC point, safe
region) are those of the compiler's code (`Lower.hostCode`), and its body
is never parsed either. `HXMC_MIR_TYPE_RUNTIME=1` types those too;
`HXMC_MIR_LAZY_BODIES=0` parses and types every body with its module.

A function is compiled for the interpreter the first time it is called. A
bundle has a stub of each function it reaches (`InterpGen.stub`: a
descriptor of the function's symbol, its parameters, flags and
parameters' sources from its signature, whose code is `LAZY k`), but for
the static initializers, which its load runs, and the functions whose
calls are no GC point (their callers keep references in registers across
them, which a collection while compiling would leave pointing at what it
moved); most functions a bundle reaches never run (the formatter's
macros: 65 of 212). A descriptor's header holds its parts as 64-bit
offsets from it, so a stub's header can be made its function's: on
`LAZY`, the interpreter calls the compiler back (`Interp.lazyHook`:
`MirMacros.compileLazy`, the call's arguments rooted meanwhile), which
compiles the function as its bundle would have, with its generation's
latest step (each step's `Prep` numbers the program's types again, in
the IR's objects), loads it alone (`Loader.loadLate`: linked against its
generation's bundles, a selector's latest dispatch row) and makes the
stub's header the function's (`Interp.become`); the frame then runs it,
and whatever holds the stub (a call's symbol table, a pool entry, a
static initializer's list) calls the function from then on, with no check
on the interpreter's call path. Macro code's threads take a lock there.
A trivial macro compiles 25 functions instead of 82 (one runs), the json
benchmark 71 instead of 143 (13 run), the formatter's build 105 instead of
212 (65 run): its bundles' bytes 2.8 MB to 0.4 MB, and 1.0 MB compiled
later. `HXMC_MIR_LAZY=0`: every function compiled with its bundle.

Checked with upstream's unit suite: `UpstreamTargets` with the native
compiler as the port (`HAXE_IN_HAXE_PORT="bin/npm/native/<host>/haxe -D
hxmc.macros=mir"`) compiles every target; the suite run (node, python3,
neko) fails one test, the static `Int` below. The differences from Eval:

- Maps iterate in hxmc's order (insertion), Eval's `StringMap` in its keys'
  descending order (an OCaml map), so what a macro generates by iterating a
  map comes in another order (utest's tests run in their declaration
  order); `Map.toString` separates entries with `, ` (Eval: `,`).
- Variable ids: the macro context types hxmc's std and takes other ids
  from the counter the program's typing shares (its bodies typed when
  they are asked for, so when a macro needs them), so what ids name or
  order differs (the order of coroutines' hoisted fields, their stack
  items, genpy's order by them).
- An uninitialised static `Int` reads 0 (Eval: null, Issue11096);
  `String.length` counts UTF-16 units (Eval: code points).
- A class handed over from another context's module (a server's builds of
  two signatures) starts its `@:persistent` statics again from their
  initializers, as upstream's Eval does; the port's Eval gives each
  context's values back ([module cache](#module-cache), the compilation
  server).
- Not available: `Context.getMacroStack`, macro arguments that are
  functions, Eval's packages (`eval.*`, `mbedtls`). `Sys` in macros is
  hxmc's, except where it has to behave like Eval's and goes through the
  compiler instead (`hxmc.MacroHost`): the output streams, arguments,
  `Sys.command` and `Sys.exit`. A macro also gets its own working directory,
  as on Eval: `Sys.setCwd` changes it for `Sys.getCwd`, file paths and
  processes, and leaves the compiler's alone. `sys.io.Process` uses the
  compiler's process code, so it behaves exactly as on Eval.
- A generation takes again the spare type entries (`MirHost.SPARE_TYPES`,
  2048), signatures and global slots of the earlier ones' whose facts are
  the same (`macro.Loader`: enums with their constructors, structures,
  closures' types, interfaces, the classes when all of a bundle's are);
  the others take new ones (a trivial macro's edit under a server: none,
  254 types and 94 globals each without that). Bundles are never
  unloaded: each generation's descriptors and data stay in memory (a
  trivial macro's: 21 KB), and so do the pool entries they were given.

Compiled functions are kept across builds (`interp.BundleCache`), in the
module cache's store (`<cache>/modules/<layout>-<tool>/o/<key>-mir.o`, per build of
the compiler, with the store's limits and trim; the list of a command
line's objects is what the trim keeps): each function a bundle compiles is
an object of its own, under the key of its `Fingerprint` (its lowered IR,
what `MirBuild` reads of the rest of the program, the digests of the
callees the Mir inliner may copy into it) with the compiler's target and
options; what its descriptor depends on besides (which of its calls by
symbol are of interpreted functions) is kept with it and checked before it
is used, and a function using a thread-local variable emulated with an
index of the process's is not kept. A function is looked for when it is
compiled (with its bundle, or when first called: its object then is all
that is loaded, a kept object's string literals named in the latest
step's `Prep`); a bundle names every function's object in its list, so
the trim keeps those a build did not call. The ids of the call sites the lowering writes
into the IR (`Lower.callSites`) are hashes of their positions, so a
function's IR and key do not depend on what was lowered before it. Off with
the module cache (`HXMC_MODULE_CACHE=0`, `-D hxmc.no-module-cache`);
`HXMC_MIR_CACHE=0` turns it off alone, `HXMC_MIR_CACHE=1` on without the
module cache; `HXMC_MACRO_STATS=1` reports the functions found and compiled.
`make mir-check` (`hxmc/test/MirCacheCheck.hx`, in the Mir lane):
every build prints what Eval's macros make it print, a warm build finds
every function, and an edit of a dependency, of a function the inliner
copies, a define and another build of the compiler compile again what they
change; objects that are not theirs (truncated, under another key) are not
used; a method its class brings into a first macro's bundle and that a
later macro first calls is found, its literals with it.

A function whose IR is larger than 8,000 words (its `Fingerprint`'s; the
giant functions macros that write code are made of, json2object's
`DataBuilder`: 9,000 to 73,000) is compiled without the optimizer
(`HXMC_MIR_COLD=<words>`, 0: every function optimized): it costs those most
of their compilation and gains them nothing measurable, as they run a few
times each; compute-bound macros' functions are far smaller (json's and
mandelbrot's: under 3,000 words).

### The native tier

On linux-x86_64, a function of code loaded at run time (Mir macros, `--run`
on Mir) that is called often is compiled to native code (`interp.Tier`):
the interpreter counts each descriptor's calls (a word of its header), and
every `HXMC_MIR_TIER` calls (a power of two, 1024 by default; 0: never) it
gives the function's number (in its flags' upper bits, from `Tier.add`)
and arguments to `Interp.tierHook`. The function is compiled as the
program's own code is (the optimizer on unless it is off for the
interpreter's compilation, Escape too: `InterpSet.nativeNow` makes it
native for that compilation), with its literals, empty arrays and
data bound to its generation's (with the tier, the Loader keeps every data
symbol of a bundle, so the native code has the same objects) and its
allocation stubs (`DataGen.allocStubs`), then loaded
(`Loader.loadNative`): its code right after the code loaded before it
(chunks of 256 KB; the pages it is written to are made writable for that,
executable again once it is relocated), its data beside the bundles'. Its descriptor is then made a
forwarder's (`Interp.become`): an interpreted function of its signature
whose one call is a call-out to the native code. Whatever holds the
descriptor (a call's symbol table, a pool entry, a static initializer's
list) reaches the native code through it from then on; frames running the
interpreted code finish on it. The native code calls interpreted
functions through their pool entries, as the compiler's code does, and the
compiler's functions and thread-local variables directly (the host table
keeps each thread-local variable's offset from the thread pointer on
linux-x86_64, made at the link as a local-exec relocation).

Native code there reaches the compiler's image, the bundles' memory and
itself with 32-bit displacements, as code linked with it would: with the
tier on, every bundle's memory is in a window below 2 GB above the image
(`Loader.alloc`, 0x40000000 to 0x7fff0000; the image is static from 4 MB),
and so is native code, whose null accesses throw as the image's do
(`Faults.addCode`). Nothing there is unmapped, as nothing is unloaded
(nor is it without the tier: bundles' memory is never freed). Once the
window is full, bundles take malloc's memory and the tier stops
(`Loader.full`: nothing is counted or compiled any more); the code loaded
before reaches only what was loaded before it. `HXMC_MIR_TIER_WINDOW=<KB>`
makes the window that small, to test it.

Stacks are the same whichever runs: an uncaught exception's report in a
macro and `haxe.CallStack` in macro code or `--run` name the same frames at
the same lines. The interpreter's frames are named through their
descriptors' lines (`InterpGen`, `Stacks.describeInterp`); native code
loaded at run time is not in the compiler's table of functions and lines,
so `Loader.loadNative` gives `hxmc.rt.Stacks` each of its functions' range,
Haxe name and lines (`Stacks.addMade`, from the records the program's table
is written from, `FuncRec.lines`). A walk goes through those frames as
through the image's, names them as it would the interpreted frames they
replace, and leaves out a forwarder's frame, which has no lines. The
uncaught-exception report keeps the frames of code loaded at run time,
interpreted or not (`Stacks.loaded`). The tier compiles a function with the
optimizer setting its interpreted code had, so the same calls are inlined,
and does not inline the closures a function calls where it makes them
(`Driver`: the interpreter keeps their frames). `make mir-check` runs
its uncaught exceptions and a `CallStack` on a server with
`HXMC_MIR_TIER=native` too, against the interpreter's output.

Compiling collects. The hook pushes the function's reference arguments on
the thread's shadow stack before anything is allocated (`Tier.root`,
inline: above the caller's frame, popped with it): what it reads from the
interpreter's registers is no root, and an allocation before it is rooted
may move the object, leaving a stale copy to be copied again
(`MirMacros.compileLazy` roots them the same way; a static array of roots
would be shared by threads calling stubs at once). It compiles only at a GC point: a function whose
calls are none (its callers keep references in registers across it,
`f.noGc && !f.blocks`) is noted without allocating and compiled when a
function that is one is counted. A stub (a function not compiled for the
interpreter yet) is compiled for the interpreter first, so the BundleCache
keeps its object. Nothing is compiled once a second thread has run
interpreted code (`Interp.threads`): another thread's caller reads a
descriptor's header in parts, which `become` rewrites. A function the tier
cannot compile or load (a symbol the compiler lacks, an emulated
thread-local variable, the pools' entries nearly given out: an eighth of
each is kept) stays interpreted. `HXMC_MIR_TIER_LOG=1` (or
`HXMC_MACRO_STATS=1`) names each function compiled and why one stays
interpreted; `HXMC_MIR_TIER_MAX=<n>` compiles at most n, to bisect.
`HXMC_MIR_TIER=native` skips the interpreter where it can: a function is
compiled to native code at its first call (its stub's, `Tier.compileStub`;
the interpreter's code only when that fails, or once a second thread runs
interpreted code; `--run` on Mir then has stubs too), and the functions
whose calls are no GC point, which have no stub, once their bundle is
loaded (`Tier.loaded`: the loader is a GC point); a function the
optimizer is off for (`HXMC_MIR_COLD`) is compiled so natively too. What
remains interpreted is each forwarder's one call-out, the static
initializers (run as their bundle loads) and what the tier cannot
compile. Functions compiled late share the data they define with their
generation (`Loader.share`: an empty array is one object). It pays where
hot code runs in a few long calls (mandelbrot as a macro, nbody), which
the counting tier leaves interpreted until OSR, and costs where much code
runs once (every function called is compiled, optimized).
`HXMC_MIR_TIER=1` compiles every function at its second call, a stress
test: `make mir-check` passes so with `RT_VERIFY=1` and nurseries of 16
to 64 KB, but for FrameChain, whose chain then passes through the
interpreter's frames between native ones; `mir-check` and
`mir-check` pass so too.

Measured (Intel Xeon E-2356G, 6 cores / 12 threads, Linux 6.1, the median
of five, tier off / on): json as a macro 2.18 / 0.72 s (Eval 5.3 s; five
functions compiled in 3 ms), `--run` sha256 1.7 / 0.32 s, binarytrees 5.7
/ 3.4 s; the formatter's build (two functions compiled, 1 ms), the trivial
macro and the server's edit unchanged. A loop in one call (mandelbrot,
nbody) is not helped: that needs entering native code in the middle of a
frame (plans/compiler.md, "Mir macros").

Cost (measured with the former MirBench harness, wall time, the median of five, Intel Xeon @ 2.10 GHz,
4 vCPUs, module cache off): a trivial macro (`macro 1` called from main,
`--js`) 0.20 s (Eval 0.16 s; 0.28 s while every function reached was
compiled and the std's bodies typed with their modules); the formatter
benchmark built with json2object's macros 0.74 s (Eval 0.61 s; was 0.89
s), compiling the functions json2object's `DataBuilder` is made of (six of
10,000 to 38,000 Mir values, each run once or twice) most of the
difference. With the module cache, which keeps the macro context typed, an
edit of the main module: the trivial macro 0.13 s (Eval 0.07 s), the
formatter 0.19 s (Eval 0.17 s); plans/compiler.md, "Mir macros".

## Targets

| Target | How |
| --- | --- |
| Linux | static ELF with musl's members. With `-D hxmc.libc=glibc` (`LinkDyn.hx`): dynamically linked, `PT_INTERP`, `DT_NEEDED`, imports with glibc 2.17's symbol versions bound at load time, a generated `_start` calling `__libc_start_main`, its own runtime objects (`<target>-glibc`) |
| Windows | PE over the UCRT, imports written directly from the import libraries |
| macOS | Mach-O against libSystem, ad hoc signed (`CodeSign.hx`) |
| Android | a shared library against Bionic, which a packager puts in an APK ([below](#android)) |
| iOS | macOS's Mach-O and runtime objects with the iOS platform ([below](#ios)) |
| wasm32-wasi | the whole runtime in Haxe; exceptions with `exnref` or, with `-D hxmc.wasm-eh=legacy`, `try`/`catch_all`/`rethrow` |

mbedtls 2.28 and libuv 1.48 (`hxmc/deps/deps.sh`) become `ssl.o` and
`uv.o`, linked only into programs that use `sys.ssl` or `eval.luv`.
`LinkCore.hx` is shared by the native linkers: resolution, dead sections,
GOT and import slots, placement and relocations.

### Target flags

A custom target starts from upstream's default platform configuration,
which defines `static`, `sys`, `utf16`, `target.unicode` and their
`target.*` forms, and `target.name` = `hxmc`. `TargetFlags.hx` adds
`target.threaded` on the native targets and `target.atomics` everywhere,
once the target is initialized and before init macros run. They are
defines only. wasm32-wasi is not `target.threaded`: creating a thread
throws there (`rt/wasm/Threads.hx`). When the build names its target,
`hxmc.os` is its system: `linux` (Android too), `macos` (iOS and Mac
Catalyst too), `windows` or `wasi` ([Reachability](#reachability)).

The macro context's defines leave out `hxmc.target`, `hxmc.libc` and `hxmc.os`, as
Haxe leaves the platforms' names out (`Common.macroDefinesHook`): the
macro context's target is Eval, or the compiler's own with
`-D hxmc.macros=mir`. A module typed there for a macro sees what it would
in a native build that names no target, so code behind
`#if (hxmc.target == "wasm32-wasi")` (hxmc's runtime, which Eval cannot
type or run) stays out of it. Macro code reads the program's target with
`Context.definedValue("hxmc.target")` (`test/cases/MacroTarget.hx`).

Such a module may still mention `hxmc.unsafe` (an import, a field's type,
a signature, a body no macro runs). Eval compiles every function of the
modules that loads, and hxmc's externs (`hxmc.unsafe.Mem`, `LibC`,
`Callback`, Ptr's extern methods, a program's `@:hxmc.c` classes) have no
fields there, which upstream's Eval rejects ("Field index for ult not found
on prototype hxmc.unsafe.Mem"). A port hook, `EvalJit.missingExternHook`,
lets `TargetFlags` give each such use a function that throws when a macro
calls it, naming it ("hxmc.unsafe.LibC.malloc is implemented by hxmc's code
generator or runtime: a macro on Eval cannot use it"). `Arena` and
`CString` keep hxmc's runtime out of Eval (`#if eval`). With
`-D hxmc.macros=mir` they run as in the program
(`test/cases/MacroUnsafe.hx`).

### Android

Android 10 (API 29) and later, the first Bionic with ELF thread-locals.

**The library** (`LinkDyn.hx`, shared with `-D hxmc.shared` in the glibc
mode): ET_DYN at address 0. The code is PC-relative already, so data
addresses become `R_*_RELATIVE` relocations and imports become GOT slots
bound at load (`BIND_NOW`). Thread-locals go through a linker-written
`hxmc_tls_base` stub: TLSDESC on arm64, `__tls_get_addr` on x86-64
(Bionic has no TLSDESC there). 16 KB segments (Android 15's pages).
`DT_HASH`, `DT_SONAME`, only the exports visible, section headers (Bionic's
linker reads `.dynamic` through them).

**Bionic**: the runtime's C calls are imports of `libc.so`, `libm.so` and
`libdl.so` with Bionic's symbol versions. The runtime objects hold the
table of what those export to API 29 apps, made by `mkrt.sh` from Bionic's
version scripts. `deps.sh` fetches Bionic's headers at a pinned AOSP commit
for mbedtls, libuv and `Layouts.hx`. `Mem.target()` 9 and 10 are Android;
`Platform.os()` is Linux's. Other libraries (`libandroid.so`, `liblog.so`,
`libEGL.so`) are imported unversioned.

**The app**: the program exports `ANativeActivity_onCreate` in no-GC Haxe
(it runs on the UI thread, which the runtime does not know); it starts the
program's thread, where the runtime starts.

**The APK**: a packager writes and signs it around the library
(`--custom-target hxmc=<dir>/libmain.so`), with any Java glue
([using.md](using.md#native-output-for-a-packager)).

### iOS

`ios-arm64` and `ios-sim-arm64` share macOS arm64's libSystem, layouts and
runtime objects (`Platform.os()` 1, `Platform.target()` 3; `Platform.apple()` 1 or 2
tells iOS from the simulator). The Mach-O carries the platform in
`LC_BUILD_VERSION` (minimum 15.0, SDK 26.0: `-D hxmc.ios-min-version`,
`-D hxmc.ios-sdk-version`). iOS 15 is the floor because `UILaunchScreen` is
iOS 14's and current Xcodes start at 15. The SDK is 26.0 because App Store
Connect takes uploads built with the iOS 26 SDK alone since 2026-04-28; a
packager's `Info.plist` (`DTSDKName`, `DTPlatformVersion`) should name the
same, as Xcode's always do.

A device's executable has what ld64 and lld write beside the code:
`LC_ENCRYPTION_INFO_64` (`cryptoff` one page, `__text` from there,
`cryptid` 0; App Store Connect refuses a binary without it, ITMS-90125),
`LC_FUNCTION_STARTS` (crash reports and profilers find functions by it in
a stripped binary) and an empty `LC_DATA_IN_CODE`. Its fixups are chains
(`LC_DYLD_CHAINED_FIXUPS`, `DYLD_CHAINED_PTR_64`, and
`LC_DYLD_EXPORTS_TRIE`), as ld64 and lld write them for iOS 13.4 and later;
the other Mach-O outputs keep `LC_DYLD_INFO_ONLY`'s opcodes, and `-D
hxmc.fixup-chains[=0]` makes either the other.

Every Mach-O output has `__unwind_info`, as ld64 writes it, which the
system's unwinder, the crash reporter and lldb read first: each function's
compact encoding (arm64's frame mode, x86-64's rbp frame mode, frameless
stubs; with Objective-C the personality and an LSDA entry), compressed
pages, the common encodings shared. A function no encoding describes (an
LLVM function's own CFI) names its FDE in `__eh_frame` (DWARF mode); the
generated code needs none. `-D hxmc.dsym` writes `<output>.dSYM` beside the
output, as dsymutil does: the output's UUID, its functions' symbol table
and, with `-debug`, the DWARF sections; crash reports are symbolicated with
it (atos, Xcode).

**The bundle**: a packager writes it (`Info.plist`,
`_CodeSignature/CodeResources`, the `.ipa`) around a plain executable.
It writes `Info.plist` and `CodeResources` first and passes them to the
link (`-D hxmc.codesign-*`): the linker writes the ad hoc
signature (`CodeSign.hx`), identified by the bundle id, whose special
slots bind the `Info.plist`, an empty requirement set, `CodeResources` and
the entitlements, as `codesign -s -` does.

**The app**: a program that defines `hxmc_ui_main` (`DataGen.UI_MAIN`) has
the generated `main` run that on the big main stack instead of the body,
and runs the body once the app has launched.

Device signing goes into `CodeSign.Identity`:
[plans/targets.md](plans/targets.md#ios).

### Mac Catalyst

`macos-catalyst-arm64` and `macos-catalyst-x86_64` are macOS's ABI,
libSystem and runtime objects (`Mem.target()` 3 or 2, `Mem.platform()`
3); only the platform differs (`Abi.uikit()`). `LC_BUILD_VERSION` says
`PLATFORM_MACCATALYST` (6) with iOS's versions, as clang's
`-target arm64-apple-ios<v>-macabi` writes them (minimum 15.0, SDK 26.0).
`hxmc_ui_main` applies as on iOS.

**Frameworks**: the frameworks of iOS that macOS has a twin of, or none,
are under `/System/iOSSupport`, and their Catalyst binary is there (UIKit
is `/System/iOSSupport/System/Library/Frameworks/UIKit.framework/Versions/A/UIKit`);
the shared ("zippered") ones keep macOS's install name (Foundation,
Core Graphics, AppKit). `ObjC.frameworkPath` maps `@:hxmc.framework`
names through a table written from the macOS SDK's `System/iOSSupport`
(the frameworks whose `.tbd` install name is there): hxmc does not need
the SDK to build.

**Running**: dyld runs the executable as it is; UIKit's views work
without an app (`ObjCUIKit`, the corpus's "Mac Catalyst" lane).
`UIApplicationMain` needs a bundle identifier, and the system gives an app
its scene only from a bundle; a packager writes it.

### WebAssembly

The playground runs the port as a wasm32-wasi module, and `make crosshost` checks that the tool built as one writes the same bytes as the native tool.

#### Memory

Linear memory only grows, and browsers refuse it early, so the runtime
(`rt/wasm/Heap.hx`, `Gc.hx`) takes only what it uses:

- The nursery's region is the nursery's size (4 MB, sized like the native
  one, up to 32 MB), grown in place or moved after a minor collection.
- The old space is 1 MB chunks taken as objects are promoted; `RT_OLD_MB`
  (32) is when the first major collection comes, not a reservation. A
  program that keeps most of what it allocates raises it before then with
  `Gc.setOldLimit` (`hxmc.NativeGc`, as natively; `RT_OLD_MB` wins), up to
  3 GB, where a compaction of the old space still fits in 4 GB, and within
  what `RT_MAX_MB` leaves (with `RT_COMPACT=0`, half of what the rest of
  the 4 GB leaves, where a copying major collection still fits).
- The shadow stack is `RT_STACK_MB` (4 MB; `wasi.mjs` sets it from node's
  `--stack-size`). The first time a frame goes deeper than since the last
  collection, it is checked against the end; an overflow exits with a
  message.
- The frame stack (`Mem.stack`, below `__stack_pointer`) is a region of the
  same size, checked in every prologue.
- Memory grows by an eighth of its size at a time when that is enough,
  because node collects its own heap after each `memory.grow`.
- Only memory handed out before and freed is zeroed: fresh memory from
  `memory.grow` is zero already.
- `RT_MAX_MB` is a budget: memory grows ahead (the eighth) only up to it,
  and a major collection's next limit leaves room in it for the memory
  taken at startup, the nursery, a nursery's promotion and a collection's
  tables (a 32nd of memory), so collections come sooner as what is live
  nears it. It is soft: memory still grows past it when what is live
  needs it.

A major collection compacts the old space where it is (`compactOld`)
unless the memory already free (free chunks and regions) holds a copy of
the old space's chunks whatever they hold, or memory grown for that copy
stays within `RT_GROW_MB` (256 MB; at most 2048) and `RT_MAX_MB`, when it
copies as before (growing memory first). Below that floor a growing
program trades footprint (up to about twice what is live) for speed (no
compaction's extra trace and walks); above it, or when the host refuses
`memory.grow`, it compacts. A
copy needs memory for all that is live beside the old space, so a copying
collection's peak is the old space and what is live (a resident compiler
keeping 500 MB live reached 1.8 GB); a compaction's is the old space and
a 64th of memory for the marks, and 4 bytes per live object (taken from
free chunks first). It runs a minor collection (the nursery into the old
space), marks what is live (the bits `reserveExact` uses), then, in the
order of the chunks' list: the plan gives each live object of a chunk its
new address, written over the upper half of its header (an identity
hash, a string's hash, an array's length: a chunk's object's size is in
the lower half; what was there kept aside, in the plan's order), each
chunk filled up to where the next object does not fit; every reference
of the roots and of the live objects is updated from those headers; the
objects slide towards the list's start (a move never overwrites an object
not moved yet), their headers restored; the chunks left empty go to the
free chunks. Large objects stay where they are. It costs about 1.7 times
a copying collection's time for as much live (two traces and three walks
of the chunks, against one trace). `RT_COMPACT=0` copies always;
`RT_COMPACT=2` compacts at every major collection (a test lane's).

Objects over 128 KB get a region of their own in the old space (aligned to
64 KB, the granule of the table that says which space an address is in).
A major collection promotes a reached one in place: its region joins the
to-space as it is, unmoved and uncopied, and the regions of those not
reached go back to the heap. So a 48 MB `Bytes` costs 48 MB, not 96 MB at
each major collection.

A large object's region comes from the freed regions; when none is large
enough, the free chunks are given back to them first (neighbours merge)
rather than memory grown for it.

A host may refuse `memory.grow` well below 4 GB (Chrome on Android), and a
copying collection cannot stop halfway, so each collection takes the
memory it may copy into before it starts (`Gc.reserveFor`):

- For the worst case: everything the nursery holds and, for a major
  collection, everything the old space's chunks hold (large objects stay
  in place), an eighth more for the chunks' ends, less the free chunks;
  the regions of the nursery's large objects. The to-space's list is sized
  too. What it does not use goes back after it.
- When memory cannot grow so far: a trace marks what the collection would
  copy, without copying (a bit per 8 bytes of memory, taken for the
  trace), and the reservation is for that. The nursery then shrinks to its
  floor and stops growing, and the limits get tighter (above).
- When a major collection cannot have even that, a minor one runs if it
  can (the program goes on past the limit; the next collection tries a
  major one again); when neither can, what is live does not fit, and the
  program ends before collecting.

The copy's stack (depth-first, an entry per level) needs no reservation:
when it cannot grow, the object stays off it and the to-space is scanned
again for what was left (`RT_VERIFY=1` keeps it at 16 entries, so that
path runs). With a reservation, nothing in a collection grows memory.
`-D hxmc.wasm-memory-max=<MB>` declares the module's maximum, which
`GcMemoryCap` uses to test this under node and wasmtime. Peak memory is
the old space, the nursery and the reservation; the reservation's unused
part is never touched, so it is address space more than resident memory.

When `memory.grow` fails outside a collection the runtime prints "out of
memory: linear memory is N MB, growing it by M MB failed" and exits. An
Array grown by doubling reaches about 134M Floats (1 GB of storage) before
its next growth no longer fits next to the old storage.

The collector does not recurse (its stacks are in linear memory), so a
collection needs no more of node's stack than the program's deepest
frame. node's `--stack-size` beyond the system's stack (`ulimit -s`)
crashes node with a segmentation fault on deep recursion instead of a
RangeError (`wasi.mjs` takes the shadow stack's size from it); the
Makefile runs node after `ulimit -s unlimited`.

On every target an Array's storage holds at most 268,435,453 elements
(`Boxes.MAX_CAP`, 2 GB of 8-byte elements); growing past that throws "out
of memory: an Array of N elements is longer than the longest". Natively, an
object that does not fit in the old space's region even after a major
collection exits with "out of memory: an object does not fit in the old
space's region (RT_REGION_MB)". The native to-space is the other region,
reserved whole, so a native collection never needs memory it does not have;
the limit keeps a nursery's room below the region's end, and a major
collection whose copy could still pass it (a nursery grown since) exits
before it starts ("what a major collection may copy does not fit in the old
space's region"). Natively, large objects are copied like any other.

## Debugging

**Frame pointers.** Every function keeps a frame record (x86-64: `push
rbp; mov rbp, rsp`, rbp out of register allocation; arm64: x29/x30, always),
so `perf record -g`, debuggers and `Mem.frame()` walk the stack. Below
the record, arm64 saves the callee-saved registers by pairs (x19/x20 ...
d14/d15, both when either is used), as Mach-O's compact encodings describe
them; Windows saves the used ones above the outgoing arguments, within its
unwind codes' reach.
`-D hxmc.frame-pointers=0` drops them on
x86-64.

**Unwind tables** are always written (`Unwind.hx`), from the frame records
the emitters keep (`Obj.FuncRec`): ELF `.eh_frame` with `.eh_frame_hdr`,
Mach-O `__unwind_info`'s compact encodings (`__eh_frame` for the
functions none describes), Windows `.pdata`/`.xdata` for
x86-64 and arm64. A function's frame is the same at every instruction of
its body: outgoing arguments are part of it and nothing allocates on the
stack dynamically. `hxmc_call_on_stack`, the main thread's stack switch,
runs on its frame pointer, which unwinders follow back.

**Return addresses** are signed with pointer authentication (Armv8.3)
in the functions whose frame holds memory C or raw stores write: a
`Mem.stack` area, a struct value's slot, a C struct passed by copy or
returned through memory (`MirWriter.exposedSlot`; an inlined callee's
slots count in its caller, and a slot the optimizer removes does not).
Safe code writes no frame memory by address; an overflow of such a slot
runs up the frame into the function's own saved x30 first, and the
function's return then faults instead of jumping where the overwrite
points. The prologue starts with `paciasp` (Windows: `pacibsp`, the key
its unwind codes name), the epilogue's `ldp x29, x30` is followed by
`autiasp` (`autibsp`): hint instructions, no-ops on cores before Armv8.3,
so one binary runs everywhere. The unwind tables describe it
(`DW_CFA_AARCH64_negate_ra_state`, Windows' `pac_sign_lr`) and
`Mem.strip` drops the signature from a frame record's return address
(`Stacks.retOf`: `xpaclri` in the stub `hxmc_strip`, as the signature
starts at the address space's size, 39 bits on most Android kernels).
On by default for arm64 on Linux, Android and Windows; not on Apple's
platforms, which run arm64 processes with the keys off (only arm64e
signs); `-D hxmc.pac=0` turns it off. The C libraries the runtime links
(mbedtls, libuv) are built with `-mbranch-protection=pac-ret`
(`hxmc/deps/deps.sh`).

**Source lines** flow from the typed AST: `SPos` statements
(`FnLower.stmt`), `MIns.pos` (an inlined copy takes its call's position),
`LIns.pos`, and a row per change in `FuncRec.lines`. Native builds always
record them (call stacks need them); no pass looks at them, so the code is
the same with or without. With `-debug` (or `-D hxmc.lines`) the linkers
write DWARF 4 (`Dwarf.hx`): `.debug_line`, `.debug_info` with a unit per
module and a subprogram per function named `pack.Class.field`,
`.debug_aranges`. In PE files this is MinGW's layout with a COFF symbol
table. `-debug` also writes the symbol table.

**Checks**: the corpus case `UnwindTables` compares the system's unwinders
with the frame-pointer chain. `hxmc/test/DebugCheck.hx` builds
`hxmc/test/debug/Lines.hx` with `-debug`, sets a breakpoint with gdb (or
lldb) and checks the backtrace's Haxe names and lines, then checks every
target's tables with readelf, llvm-readobj and llvm-dwarfdump.

### Call stacks

`haxe.CallStack.callStack()`, an exception's `stack`,
`exceptionStack()` and the report of an uncaught exception all go through
`hxmc.rt.Stacks`.

- **The table**: the linker writes the program's functions, their Haxe
  names and line rows at `hxmc_stacks` (`StackTable.hx`, from the same
  `FuncRec.lines` as `.debug_line`): 16 bytes per function, line rows as
  LEB128 deltas, each string once.
- **The walk** follows frame records while the return address is in a
  function of the table (a small cache, then binary search), so it stops at
  the first C frame. At most 256 frames. Frames without lines and the
  runtime's own are hidden.
- **Cost**: a program gets the table only when `haxe.NativeStackTrace`'s
  `toHaxe` or `toHaxeSkipping` is live after `Reach`. Functions marked
  `@:hxmc.withStacks` are live only then. `hxmc_stack_flags` says what the
  program reads, so one that reads neither walks no stack. A throw records
  only the frames up to the catching try.
- **Mir hosts** (the compiler, the tool) always have the table; their own
  throws record no stack. Interpreted frames have no code of their own:
  the interpreter links them (`Stacks.interpCur`) and a walk puts each in
  the place of its `Interp.exec`.
- **Exceptions**: `haxe.Exception` records its stack where it is made, or
  for a caught value where it was thrown; `stack` leaves out the
  exception's constructors.

Upstream's `TestExceptions.testExceptionStack` and `TestCallStack` pass
natively; `CallStacks` checks against the reference on Linux, Windows
(Wine) and arm64. Not done: WebAssembly (a module cannot read its own
stack), inlined frames, stacks without frame pointers, and the null-access
report's innermost line, which may be the statement before.

## Flags and environment variables

Each flag of the tool and the compiler is a define, `-D hxmc.x-y=v`
(`Options.flag`); empty is unset, `0` turns a switch off. Each build reads
them from its own defines, a server's too (`Options.apply`). A few are also
a variable, `HXMC_X_Y`, read when the define is not given: those the tests
and CI set (`HXMC_STATS`, `HXMC_DUMP`, `HXMC_REACH_WHY`, `HXMC_SYMBOLS`,
`HXMC_MODULE_CACHE_LOG`) and the Mir tier's and LLVM's switches
(`Options.VARS`). Those that change the code (`Options.FLAGS`): the object
cache's key has the ones a build sets, an up-to-date check's key their
variables. Four are read before any build, so only as the variable:
`HXMC_MIR_TIER`, `HXMC_MIR_TIER_WINDOW`, `HXMC_MIR_TYPE_RUNTIME`,
`HXMC_MIR_LAZY_BODIES`; `HXMC_STATS` for an up-to-date build too. The
passes have no switches of their own: `hxmc.opt=0` (or `hxmc.checked`)
turns the optimizer off.

| Define | Variable | Code | |
| --- | --- | --- | --- |
| `hxmc.opt=0` | | yes | no Mir optimizations |
| `hxmc.compact=0` | | yes | no compressed references: `@:hxmc.compact` changes nothing |
| `hxmc.inline=<flat>,<loop>,<runtime>,<IR nodes>,<depth>` | | yes | inlining limits (16,48,3,40,2; wasm 4,16,3,40,2); an empty field keeps its default |
| `hxmc.frame-pointers=0` | | yes | x86-64: no frame pointers |
| `hxmc.pac=0` | | yes | arm64: no signed return addresses ([Return addresses](#return-addresses)) |
| `hxmc.symbols` | `HXMC_SYMBOLS` | yes | a symbol table |
| `hxmc.checked` | | yes | a diagnostic build: checks on, no Mir optimizations ([using.md](using.md#options); the std reads it) |
| `hxmc.llvm[=O1\|O2\|O3\|Os]` | `HXMC_LLVM` | yes | (experimental) the functions LLVM takes compiled by clang ([plans/llvm.md](plans/llvm.md)) |
| `hxmc.llvm-rt` | `HXMC_LLVM_RT` | yes | the runtime's modules too |
| `hxmc.llvm-cpu=<cpu>` | `HXMC_LLVM_CPU` | yes | clang's -mcpu (arm64) or -march (x86-64) |
| `hxmc.llvm-whole`, `hxmc.llvm-consts`, `hxmc.llvm-release` | `HXMC_LLVM_WHOLE`, `..._CONSTS`, `..._RELEASE` | yes | the whole program one LLVM module; program-wide numbers as constants; both (not cached) |
| `hxmc.llvm-tbaa=1\|<list>` | `HXMC_LLVM_TBAA` | yes | Mir's memory classes as LLVM alias information |
| `hxmc.llvm-flags=<args>`, `hxmc.llvm-clang=<path>` | `HXMC_LLVM_FLAGS`, `HXMC_LLVM_CLANG` | yes | more of clang's arguments; the clang |
| `hxmc.llvm-pgo=gen\|<profile>` | `HXMC_LLVM_PGO` | yes | an instrumented program, or one compiled with the profile (the object cache's key has the file's time and size) |
| `hxmc.llvm-inline` | `HXMC_LLVM_INLINE` | yes | LLVM inlines in a program that reads its stacks too |
| `hxmc.jobs=<n>` | | no | parallel module compilations |
| `hxmc.stats` | `HXMC_STATS` | no | what the build did and how long it took |
| `hxmc.dump=<functions>` | `HXMC_DUMP` | no | print their machine code |
| `hxmc.reach-why=<fn>` | `HXMC_REACH_WHY` | no | why a function is kept |
| `hxmc.no-module-cache` | `HXMC_MODULE_CACHE=0` | no | no module cache ([using.md](using.md#fast-rebuilds); the tool sets the variable to run a build again) |
| `hxmc.module-cache-log` | `HXMC_MODULE_CACHE_LOG` | no | why each module was typed again |
| `hxmc.lower-only` | | no | stop after the lowering (HeaderCheck) |
| `hxmc.server-mb=<n>` | | no | a server keeps what it keeps between requests under n MB of live heap, dropping the least recently used other programs' ([above](#what-a-compilation-server-keeps)) |
| `hxmc.macro-stats`, `hxmc.macro-debug` | `HXMC_MACRO_STATS`, `HXMC_MACRO_DEBUG` | no | Mir macros ([above](#macros-on-the-mir-interpreter)): counts and times; the loader's log |
| `hxmc.mir-cache=0\|1`, `hxmc.mir-host=0` | `HXMC_MIR_CACHE`, `HXMC_MIR_HOST` | no | their compiled functions kept or not; all interpreted |
| `hxmc.mir-lazy=0`, `hxmc.mir-cold=<words>` | `HXMC_MIR_LAZY`, `HXMC_MIR_COLD` | no | every function compiled with its bundle; above this size without the optimizer |
| `hxmc.mir-tier-log`, `hxmc.mir-tier-max=<n>` | `HXMC_MIR_TIER_LOG`, `HXMC_MIR_TIER_MAX` | no | the native tier: what it compiles, at most n |
| | `HXMC_MIR_TIER`, `HXMC_MIR_TIER_WINDOW`, `HXMC_MIR_TYPE_RUNTIME`, `HXMC_MIR_LAZY_BODIES` | no | the native tier (calls, window); the runtime's functions typed, bodies parsed lazily (variable only) |

Plain variables of the tool: `HXMC_RT_DIR` (directories of runtime objects
searched first, before the compiler's own directory, which is npm's platform
package, its `rt/`, a checkout's `bin/hxmc/rt`, and the target's platform
package beside it: [using.md](using.md#cross-builds); the npm launcher adds the
installed platform packages), `HXMC_RT_OBJ` (one runtime object),
`HXMC_CACHE`, `HXMC_CACHE_SIZE` (the cache: [using.md](using.md#fast-rebuilds)).

For compiled programs (run time):

| Variable | |
| --- | --- |
| `RT_MINOR_KB` | a fixed nursery size (16 KB at least) |
| `RT_TLAB_KB` | the largest TLAB (64 KB) |
| `RT_OLD_MB`, `RT_OLD_GROWTH` | the old space's first limit, and its growth in percent of what is live |
| `RT_PREFAULT=0` | no prefault helper |
| `RT_STATS=1` | the collector's resizes and promotions |
| `RT_VERIFY=1` | fill the free nursery with a pattern; an allocation in a safe region is fatal |
| `RT_NULL_ACCESS=0` | no fault handler |
| `RT_STACK_MB` | wasm32: the shadow stack's and frame stack's size |
| `RT_MAX_MB` | wasm32: a budget for linear memory: collections come sooner as what is live nears it (soft: [WebAssembly](#memory)) |
| `RT_COMPACT=0` | wasm32: a major collection copies what is live always, rather than compacting the old space when free memory does not hold the copy (`=2`: it compacts always) |
| `RT_GROW_MB` | wasm32: below this much linear memory (256; 0: never) a major collection grows memory to copy rather than compacting ([WebAssembly](#memory)) |
| `RT_REGION_MB` | Windows: the old space's regions (2 GB by default); with compact types at most 15 GB ([compressed references](#compressed-references)) |
| `RT_LOADED_MB` | a Mir host with compact types: the room below 32 GB for the data of the code it loads (1024) ([compressed references](#compressed-references)) |
| `RT_PEER_BUDGET` | objects paired with Objective-C ones and boxes of ids gone to the old space since the last major collection that start the next (1000; 0: off; `RT_STATS` reports them) |
| `RT_CENSUS=1\|2` | with `-D hxmc.census`: the live heap by type at exit (2: after every major collection too), and allocations by type (`RT_CENSUS_TOP`: rows shown) |
| `RT_CENSUS_WHY=<type>` | also a path from a global to the first `RT_CENSUS_WHY_MAX` (8) objects of that type; global `i` is the symbol of value `8 * i` in `<exe>.syms` |
