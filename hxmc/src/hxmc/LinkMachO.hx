package hxmc;

import haxe.io.Bytes;
import hxmc.Obj;
import hxmc.Abi;

// hxmc's linker for macOS and iOS: objects (the program's, the runtime object of
// MkRt.macho) -> a Mach-O executable (MH_EXECUTE, position-independent as
// arm64 macOS requires) that loads /usr/lib/libSystem.B.dylib, written
// without the SDK or ld64, or (-D hxmc.shared) a dylib (MH_DYLIB: the image
// at 0, no __PAGEZERO, dyld or LC_MAIN, its LC_ID_DYLIB and the exports,
// Abi.exports, in the export trie; hxmc dev's builds on macOS and iOS):
//   __PAGEZERO (4 GB), __TEXT (headers, code, import stubs, read-only data,
//   the generated functions' unwind tables in __eh_frame and __unwind_info:
//   Unwind), __DATA
//   (import slots, data with pointers, thread-local descriptors and
//   templates, zero-fill), with -debug __DWARF (Dwarf; read-only, nothing
//   reads it at run time), __LINKEDIT (dyld's rebase and bind opcodes, an
//   export trie, the symbol table of the imports, the code signature).
// Addresses are kept relative to the image (vm offset == file offset in
// __TEXT and __DATA); absolute pointers get BASE added and a rebase entry.
// Whatever the objects leave undefined is bound from libSystem (two-level
// namespace, ordinal 1) with its Mach-O name (`_` + the C name): calls go
// through a stub per function, address loads through slots in __got. An
// address taken in code (Mem.sym: adrp and add, lea) is loaded from the
// symbol's slot instead (the instruction made a load, as LinkDyn does for a
// shared library's variable): an import may be a variable
// (_NSConcreteStackBlock, _dispatch_main_q), whose stub would be no address of it.
// arm64 executables must be signed: an ad-hoc, linker-signed code signature
// (a CodeDirectory of SHA-256 page hashes) ends __LINKEDIT.
// Thread-local variables: the runtime's descriptors (__thread_vars: thunk
// bound to _tlv_bootstrap, key, offset in the template) get their offsets
// here; generated code reaches a variable at its template offset from the
// thread's copy (hxmc_tls_base, through hxmc_tls_start, a descriptor of
// offset 0 defined here). Resolution, the slots and the relocations: LinkCore.
class LinkMachO extends LinkCore {
	static inline var BASE_HI = 1; // the image at 0x100000000 (above __PAGEZERO)
	static inline var HEADER_RESERVE = 0x1000; // load commands (padded)

	var abi:Abi;
	var PAGE:Int;

	public var symbols = false; // a symbol table of the code (profilers, debuggers)
	// the code signature (linker-signed by default; ad hoc with a bundle's
	// inputs: -D hxmc.codesign-*, CodeSign.adhoc)
	public var sign = new CodeSign();
	// iOS: the oldest version the output runs on (15.0: UILaunchScreen is
	// 14's, and 15 is the floor of current Xcodes and the App Store's
	// devices: A9 and later), and the SDK version it declares (26.0: App
	// Store Connect takes uploads built with the iOS 26 SDK alone since
	// 2026-04-28; the packager's Info.plist (DTSDKName, DTPlatformVersion)
	// names the same, as Xcode's always match; UIKit asks for UIScene of an
	// SDK after 26's)
	public static inline var IOS_MIN = 0x000F0000;
	public static inline var IOS_SDK = 0x001A0000;
	public var minos = IOS_MIN; // (-D hxmc.ios-min-version, -D hxmc.macos-min-version: Options.minos)
	public var sdk = IOS_SDK; // (iOS, Mac Catalyst: -D hxmc.ios-sdk-version, Options.iosSdk)

	// macOS's floor: 11.0 on arm64 (the first on Apple silicon), 10.15 on x86-64
	public static function macosMin(arm:Bool):Int
		return arm ? 0x000B0000 : 0x000A0F00;

	// imports bound weakly (0 where the system lacks them): declarations newer
	// than the deployment target (@:hxmc.available, CInterop.WEAK)
	public var weak = new Map<String, Bool>();
	// dyld's fixups as chains (LC_DYLD_CHAINED_FIXUPS, DYLD_CHAINED_PTR_64,
	// and LC_DYLD_EXPORTS_TRIE) instead of the rebase and bind opcodes of
	// LC_DYLD_INFO_ONLY: an iPhone's by default (ld64's and lld's for iOS
	// 13.4 and later), any with -D hxmc.fixup-chains (Options.fixupChains)
	public var fixupChains:Null<Bool> = null;
	// (-D hxmc.dsym) the output's debug symbols as dsymutil writes them
	// (dsymFile), set by link: what crash reports are symbolicated with
	public var wantDsym = false;
	public var dsym:Null<Bytes> = null;
	// imports from other dylibs than libSystem (@:hxmc.lib): symbol -> install name
	public var dylibs = new Map<String, String>();
	// dylibs loaded whatever the program imports from them (an Objective-C
	// category's framework: hxmc.ir.CInterop.LOADS), after those it imports from
	public var loads:Array<String> = [];

	// a program with compressed references (Mem.compact: Driver): an
	// executable whose __HXHEAP segment reserves HEAP_WINDOW_SIZE bytes of
	// address space at HEAP_WINDOW (plus the image's slide), mapped with no
	// access and no file, where hxmc.rt.Gc.init places the heap. The kernel
	// maps it with the image, before anything in the process can take that
	// range (malloc reserves 24 GB at random addresses from 12 GB up), so the
	// heap is below 32 GB on every launch: under __PAGEZERO's 4 GB nothing
	// can be mapped, and arm64's dyld shared cache is at 6 to 12 GB
	public var heapWindow = false;
	public static inline var HEAP_WINDOW_HI = 3; // 0x300000000: 12 GB
	public static inline var HEAP_WINDOW_SIZE_HI = 4; // + 0xF0000000: 19.75 GB, to 31.75 GB
	public static inline var HEAP_WINDOW_SIZE_LO = 0xF0000000;

	// a dylib (-D hxmc.shared): its install name
	public var installName = "";
	var dylib = false;
	// the high word of the image's addresses (an executable's at 4 GB, a dylib's at 0)
	var baseHi = BASE_HI;

	public function new(objs:Array<Obj>, abi:Abi) {
		super(objs, abi.arm);
		this.abi = abi;
		PAGE = abi.segAlign;
		dylib = abi.output == SharedLibrary;
		if (dylib) baseHi = 0;
		else if (abi.output != Executable) throw "hxmc: " + abi.output + " output is not supported yet on macOS";
	}

	static function isBranch(k:RelKind):Bool
		return k == RCall32 || k == RA64Call26 || k == RA64Jump26;

	static function isTlvSection(s:Section):Bool
		return StringTools.endsWith(s.name, "__thread_vars");

	static function isObjcSection(s:Section):Bool
		return s.name == "__DATA,__objc_classrefs" || s.name == "__DATA,__objc_selrefs";

	// an address of an import taken in code (adrp and add, lea): loaded from its
	// slot (false: another relocation, a call's)
	static function relaxToGot(s:Section, r:Reloc):Bool {
		switch r.kind {
			case RA64AdrPage21:
				r.kind = RA64GotPage21;
			case RA64AddLo12:
				var w = s.buf.get32(r.offset);
				if ((w & 0xffc00000) != 0x91000000) throw "hxmc: link: the address of " + r.sym.name + ", an import, in an instruction other than add";
				s.buf.set32(r.offset, 0xf9400000 | (w & 0x3ff)); // ldr xd, [xn, :got_lo12:]
				r.kind = RA64GotLo12;
			case RPc32 if (r.offset >= 2 && s.kind == Text && s.buf.get8(r.offset - 2) == 0x8D):
				s.buf.set8(r.offset - 2, 0x8B); // lea -> mov from the slot
				r.kind = RGotPcRel32;
			case _:
				return false;
		}
		return true;
	}

	var bounded = new Map<String, {start:Section, end:Section}>();

	public function link(entry:String):Bytes {
		// (whichever signature the driver set: a dylib's is not a main binary's)
		sign.mainBinary = !dylib;
		// __dso_handle (as ld64 defines it): the image's Mach-O header, the
		// start of __TEXT; libuv and mbedtls refer to it (atexit handlers).
		// Its section is not laid out: it is placed at 0 below.
		var header = new Section("__TEXT,__mach_header", RoData, 1);
		var dso = new Obj();
		dso.define("__dso_handle", header, 0, 0);
		objs.push(dso);
		// section$start$<segment>$<section> and section$end$..., as ld64
		// makes them (LLVM's profile runtime walks __llvm_prf_*): an empty
		// section of that name before the others of the name and one after
		// them, laid out together (bounded); a section no object has is empty
		var bounds = new Obj();
		for (o in objs.copy())
			for (sy in o.symbols)
				if (sy.section == null && !sy.abs && (StringTools.startsWith(sy.name, "section$start$") || StringTools.startsWith(sy.name, "section$end$"))) {
					var parts = sy.name.split("$");
					if (parts.length != 4) continue;
					var name = parts[2] + "," + parts[3];
					if (bounded.exists(name)) continue;
					var al = 1;
					for (o2 in objs)
						for (s2 in o2.sections)
							if (s2.name == name && s2.align > al) al = s2.align;
					var a = new Section(name, Data, al), z = new Section(name, Data, 1);
					bounds.sections.push(a);
					bounds.sections.push(z);
					bounds.define("section$start$" + parts[2] + "$" + parts[3], a, 0, 0);
					bounds.define("section$end$" + parts[2] + "$" + parts[3], z, 0, 0);
					bounded.set(name, {start: a, end: z});
				}
		if (bounds.sections.length > 0) objs.push(bounds);
		resolve();
		// (the sections nothing reaches left out: LinkCore.gc; a dylib's exports are roots)
		if (dylib) roots = [for (n in abi.exports) if (globals.exists(n)) n];
		// (Objective-C: the personality of the Haxe functions, whose
		// language-specific data is the stub it resumes a frame in,
		// DataGen.objcCaught)
		var landing = globals.get(MirBuild.STUB_LANDING);
		var personality = landing != null ? globals.get("rt_objc_personality") : null;
		if (personality != null) roots.push(personality.name);
		gc(entry);
		// imports: what stays undefined (by name), and whether each is weak
		var importWeak = new Map<String, Bool>();
		var importOrder:Array<String> = [];
		function imported(s:Symbol):Bool {
			if (target(s) != null) return false;
			var w = s.weak || weak.exists(s.name);
			if (!importWeak.exists(s.name)) {
				importWeak.set(s.name, w);
				importOrder.push(s.name);
			} else if (!w) importWeak.set(s.name, false);
			return true;
		}
		// the template-start descriptor (hxmc_tls_start), and the first
		// thread-local section it points at
		var tls = [for (o in objs) for (s in o.sections) if (s.kind == Tdata && isLive(s)) s].concat([for (o in objs) for (s in o.sections) if (s.kind == Tbss && isLive(s)) s]);
		var extra = new Obj();
		var tlv0 = new Section("__DATA,__thread_vars", Data, 8);
		if (tls.length > 0) {
			var start = new Symbol(".Ltls_start");
			start.global = false;
			start.section = tls[0];
			tlv0.buf.zeros(24);
			tlv0.relocs.push(new Reloc(0, RAbs64, extra.sym("_tlv_bootstrap"), 0));
			tlv0.relocs.push(new Reloc(16, RAbs64, start, 0));
			extra.sections.push(tlv0);
			extra.define("hxmc_tls_start", tlv0, 0, 24);
			// hxmc_tls_base: the address of this thread's copy of the template,
			// what the descriptor's thunk returns (it takes the descriptor in
			// rdi / x0): a tail call of it
			var base = new Section("__TEXT,__text", Text, 16);
			if (arm) {
				base.buf.u32(0x90000000); // adrp x0, hxmc_tls_start
				base.relocs.push(new Reloc(0, RA64AdrPage21, extra.sym("hxmc_tls_start"), 0));
				base.buf.u32(0x91000000); // add x0, x0, :lo12:hxmc_tls_start
				base.relocs.push(new Reloc(4, RA64AddLo12, extra.sym("hxmc_tls_start"), 0));
				base.buf.u32(0xF9400010); // ldr x16, [x0]
				base.buf.u32(0xD61F0200); // br x16
			} else {
				for (b in [0x48, 0x8D, 0x3D, 0, 0, 0, 0]) // lea rdi, [rip + hxmc_tls_start]
					base.buf.u8(b);
				base.relocs.push(new Reloc(3, RPc32, extra.sym("hxmc_tls_start"), -4));
				base.buf.u8(0xFF); // jmp qword [rdi]
				base.buf.u8(0x27);
			}
			extra.sections.push(base);
			extra.define("hxmc_tls_base", base, 0, base.buf.len);
		}
		var stubs = new Section("__TEXT,__stubs", Text, 16);
		got = new Section("__DATA,__got", Data, 8);
		extra.sections.push(stubs);
		extra.sections.push(got);
		// Objective-C (DataGen.objcRefs): with selector or class references,
		// the image info (version 0, flags 0x40 as clang's) that has the loader
		// hand the image to libobjc, which then fixes up its selectors
		if (Lambda.exists(objs, o -> Lambda.exists(o.sections, s -> isLive(s) && isObjcSection(s)))) {
			var info = new Section("__DATA,__objc_imageinfo", Data, 4);
			info.buf.u32(0);
			info.buf.u32(0x40);
			extra.sections.push(info);
		}
		keep(extra);
		if (tls.length > 0) {
			globals.set("hxmc_tls_start", extra.sym("hxmc_tls_start"));
			globals.set("hxmc_tls_base", extra.sym("hxmc_tls_base"));
		}
		// slots (gotKey) and stubs
		var stubOf = new Map<String, Int>();
		function stub(name:String):Int {
			var at = stubOf.get(name);
			if (at != null) return at;
			at = stubs.buf.len;
			stubOf.set(name, at);
			// (patched once the slots have addresses)
			if (arm) {
				stubs.buf.u32(0x90000010); // adrp x16, slot
				stubs.buf.u32(0xF9400210); // ldr x16, [x16, :lo12:slot]
				stubs.buf.u32(0xD61F0200); // br x16
			} else {
				stubs.buf.u8(0xff); // jmp [rip + slot]
				stubs.buf.u8(0x25);
				stubs.buf.u32(0);
			}
			return at;
		}
		var stubSlot = new Map<String, Int>();
		for (o in objs)
			for (s in o.sections)
				if (isLive(s))
					for (r in s.relocs) {
						var imp = imported(r.sym);
						if (LinkCore.isGotRel(r.kind)) slot(r.sym);
						else if (imp && relaxToGot(s, r)) slot(r.sym);
						else if (imp && r.kind != RAbs64) {
							// code (a call, or an address taken pc-relatively): the stub
							stub(r.sym.name);
							if (!stubSlot.exists(r.sym.name)) stubSlot.set(r.sym.name, slot(r.sym));
						}
					}
		// ---- layout
		var text = [], ro = [], roData = [], data = [], init = [], fini = [], tlv = [], tdata = [], tbss = [], bss = [];
		var classrefs = [], selrefs = [], imageinfo = [];
		for (o in objs)
			for (s in o.sections) {
				if (!isLive(s)) continue;
				switch s.kind {
					case Text: if (s != stubs) text.push(s);
					case RoData:
						// read-only data with absolute addresses goes where dyld can write
						var abs = false;
						for (r in s.relocs)
							if (r.kind == RAbs64 || r.kind == RAbs32 || r.kind == RAbs32S) {
								var t = target(r.sym);
								if (t == null || !t.abs) abs = true;
							}
						if (abs) roData.push(s) else ro.push(s);
					case Data:
						if (isTlvSection(s)) tlv.push(s);
						else if (s.name == "__DATA,__objc_classrefs") classrefs.push(s);
						else if (s.name == "__DATA,__objc_selrefs") selrefs.push(s);
						else if (s.name == "__DATA,__objc_imageinfo") imageinfo.push(s);
						else if (s != got) data.push(s);
					case InitArray: init.push(s);
					case FiniArray: fini.push(s);
					case Tdata: tdata.push(s);
					case Tbss: tbss.push(s);
					case Bss: bss.push(s);
				}
			}
		text.push(stubs);
		text = islands(text);
		// (the sections of a bounded name together, between their bounds)
		if (bounded.keys().hasNext()) {
			var rest = [for (s in data) if (!bounded.exists(s.name)) s];
			var names = [for (n in bounded.keys()) n];
			names.sort(Reflect.compare);
			for (n in names) {
				var b = bounded.get(n);
				rest.push(b.start);
				for (s in data)
					if (s.name == n && s != b.start && s != b.end) rest.push(s);
				rest.push(b.end);
			}
			data = rest;
		}
		// the unwind tables (the system's unwinder and lldb find __eh_frame by name)
		// (Unwind.NONE: an LLVM function without unwind information)
		// (a compact unwind encoding where one describes the function, else
		// an FDE: Unwind.compact)
		var recs = [for (o in objs) for (r in o.funcs) if (r.sym.section != null && isLive(r.sym.section) && !Unwind.none(r.ops)) r];
		var encs = [for (r in recs) Unwind.compact(r.ops, arm)];
		var cfi = [for (k in 0...recs.length) if (encs[k] == 0) recs[k]];
		var frame = cfi.length > 0 ? Unwind.ehFrame(cfi, arm, "__TEXT,__eh_frame", personality, landing) : null;
		var eh = frame?.sec;
		// (the personality of compact entries: a pointer to it, a slot)
		var compactP = false;
		if (personality != null)
			for (k in 0...recs.length)
				if (encs[k] != 0 && !Unwind.passes(recs[k].ops)) compactP = true;
		if (compactP) slot(personality);
		addr.set(header, 0);
		// (an iPhone's: __text from the first page after the header's, the
		// pages LC_ENCRYPTION_INFO_64 names, as ld64 lays them out)
		var pos = abi.platform == "ios" ? PAGE : HEADER_RESERVE;
		function group(list:Array<Section>):{start:Int, end:Int} {
			if (list.length > 0) pos = LinkCore.align(pos, list[0].align);
			var start = pos;
			pos = place(list, pos);
			return {start: start, end: pos};
		}
		// __TEXT
		pos = LinkCore.align(pos, 16);
		var oText = group(text);
		var oConst = group(ro);
		var oEh = group(eh != null ? [eh] : []);
		// __unwind_info (Unwind.unwindInfo), as ld64 and lld write it beside
		// __eh_frame: each function's entry (the code's symbols, the import
		// stubs: none), its compact encoding (with the personality and the
		// language-specific data where it has them) or DWARF mode naming its
		// FDE, and the end of the code
		var unwind:Null<Buf> = null, oUnwind = {start: pos, end: pos};
		if (recs.length > 0) {
			var dwarfMode = arm ? 0x03000000 : 0x04000000;
			var lsda = landing != null ? addr.get(landing.section) + landing.offset : -1;
			var encAt = new Map<Int, Int>();
			var j = 0;
			for (k in 0...recs.length) {
				var e = encs[k];
				if (e == 0) {
					var fde = frame.fdes[j++];
					if (fde >= 0x1000000) throw "hxmc: link: __eh_frame over 16 MB (an FDE beyond compact unwind's reach)";
					e = dwarfMode | fde;
				} else if (compactP && !Unwind.passes(recs[k].ops)) e |= Unwind.COMPACT_PERSONALITY | Unwind.COMPACT_LSDA;
				encAt.set(addr.get(recs[k].sym.section) + recs[k].sym.offset, e);
			}
			var starts = new Map<Int, Bool>();
			codeSymbols(s -> starts.set(addr.get(s.section) + s.offset, true));
			for (a in encAt.keys())
				starts.set(a, true);
			if (stubs.size() > 0) starts.set(addr.get(stubs), true);
			var list = [for (a in starts.keys()) a];
			list.sort((a, b) -> a - b);
			unwind = Unwind.unwindInfo([
				for (a in list) {
					var e = encAt.exists(a) ? encAt.get(a) : 0;
					{start: a, enc: e, lsda: e & Unwind.COMPACT_LSDA != 0 ? lsda : 0};
				}
			], addr.get(stubs) + stubs.size(), compactP ? 0 : -1);
			pos = LinkCore.align(pos, 4);
			oUnwind = {start: pos, end: pos + unwind.len};
			pos = oUnwind.end;
		}
		var textEnd = LinkCore.align(pos, PAGE);
		// __DATA
		pos = textEnd;
		var dataStart = pos;
		var oGot = group([got]);
		var oDConst = group(roData);
		var oData = group(data);
		var oClassrefs = group(classrefs);
		var oSelrefs = group(selrefs);
		var oImageinfo = group(imageinfo);
		var oInit = group(init);
		var oFini = group(fini);
		var oTlv = group(tlv);
		pos = LinkCore.align(pos, 16);
		var oTdata = group(tdata);
		var dataFileEnd = pos;
		var oTbss = group(tbss);
		tlsStart = tdata.length > 0 ? addr.get(tdata[0]) : tbss.length > 0 ? addr.get(tbss[0]) : 0;
		var oBss = group(bss);
		var dataEnd = LinkCore.align(pos, PAGE);
		if (dataEnd == dataStart) dataEnd += PAGE;
		var stubAddr = addr.get(stubs);
		var gotAddr = addr.get(got);
		if (compactP) unwind.set32(unwind.get32(12), this.gotAddr(personality));
		symAddr = function(s:Symbol):Int {
			var t = target(s);
			if (t == null) {
				var st = stubOf.get(s.name);
				if (st != null) return stubAddr + st;
				if (s.weak) return 0;
				throw 'hxmc: link: undefined symbol ${s.name}';
			}
			if (t.abs) return t.offset;
			return addr.get(t.section) + t.offset;
		};
		// the stubs, now that slots have addresses
		for (name => at in stubOf)
			LinkCore.patchStub(stubs.buf, at, arm, gotAddr + stubSlot.get(name), stubAddr + at);
		// (the thread-local descriptors: secRel)
		for (s in tlv) {
			var m = new Map<Int, Reloc>();
			for (r in s.relocs)
				m.set(r.offset, r);
			descRel.set(s, m);
		}
		// relocations; rebase and bind entries (absolute): the slots, then the sections
		for (at => s in gotHeld) {
			var t = target(s);
			if (t == null) binds.push({at: gotAddr + at, name: s.name, addend: 0});
			else if (t.abs) got.buf.set64(at, t.offset, 0);
			else {
				got.buf.set64(at, symAddr(s), baseHi);
				rebases.push(gotAddr + at);
			}
		}
		var all = text.concat(ro).concat(eh != null ? [eh] : []).concat(roData).concat(data).concat(classrefs).concat(selrefs).concat(imageinfo).concat(init).concat(fini).concat(tlv).concat(tdata);
		for (s in all)
			applyRelocs(s);
		// (-debug) the DWARF sections, between __DATA and __LINKEDIT in the file
		var dwarf = Dwarf.sections(objs, r -> r.sym.section != null && addr.exists(r.sym.section), r -> symAddr(r.sym), baseHi);
		// ---- __LINKEDIT
		var le = new Buf(1 << 16);
		// the dylibs: libSystem (ordinal 1), then the others in order of use
		var libs = ["/usr/lib/libSystem.B.dylib"];
		var ordinal = new Map<String, Int>();
		for (name in importOrder) {
			var d = dylibs.get(name);
			if (d == null) {
				ordinal.set(name, 1);
				continue;
			}
			var k = libs.indexOf(d);
			if (k < 0) {
				k = libs.length;
				libs.push(d);
			}
			ordinal.set(name, k + 1);
		}
		for (d in loads)
			if (libs.indexOf(d) < 0) libs.push(d);
		rebases.sort((a, b) -> a - b);
		binds.sort((a, b) -> a.at - b.at);
		var chained = fixupChains ?? (abi.platform == "ios");
		var rebaseOff = 0, rebaseSize = 0, bindOff = 0, bindSize = 0, fixupsOff = 0, fixupsSize = 0;
		var chain:Array<{at:Int, bind:Int, addend:Int}> = [];
		if (chained) {
			// (the segments, in their load commands' order)
			var segCount = (dylib ? 0 : 1) + 2 + (dwarf.length > 0 ? 1 : 0) + 1 + (heapWindow && !dylib ? 1 : 0);
			fixupsOff = le.len;
			chain = chainedFixups(le, ordinal, importWeak, segCount, dylib ? 1 : 2, dataStart, dataFileEnd);
			fixupsSize = le.len - fixupsOff;
		} else {
			// rebase opcodes: runs of adjacent pointers
			rebaseOff = le.len;
			if (rebases.length > 0) {
				le.u8(0x11); // REBASE_OPCODE_SET_TYPE_IMM pointer
				var k = 0;
				while (k < rebases.length) {
					var n = 1;
					while (k + n < rebases.length && rebases[k + n] == rebases[k] + 8 * n)
						n++;
					le.u8(0x20 | (dylib ? 1 : 2)); // SET_SEGMENT_AND_OFFSET_ULEB __DATA (a dylib has no __PAGEZERO)
					uleb(le, rebases[k] - dataStart);
					le.u8(0x60); // DO_REBASE_ULEB_TIMES
					uleb(le, n);
					k += n;
				}
			}
			le.u8(0);
			le.align(8);
			rebaseSize = le.len - rebaseOff;
			// bind opcodes (non-lazy: all at load)
			bindOff = le.len;
			if (binds.length > 0) {
				var curOrd = 1;
				le.u8(0x11); // BIND_OPCODE_SET_DYLIB_ORDINAL_IMM 1
				le.u8(0x51); // BIND_OPCODE_SET_TYPE_IMM pointer
				var cur = "";
				var curAddend = 0;
				for (b in binds) {
					var ord = ordinal.exists(b.name) ? ordinal.get(b.name) : 1;
					if (ord != curOrd) {
						if (ord < 16) le.u8(0x10 | ord) // BIND_OPCODE_SET_DYLIB_ORDINAL_IMM
						else {
							le.u8(0x20); // BIND_OPCODE_SET_DYLIB_ORDINAL_ULEB
							uleb(le, ord);
						}
						curOrd = ord;
					}
					if (b.name != cur) {
						le.u8(0x40 | (importWeak.get(b.name) ? 1 : 0)); // SET_SYMBOL_TRAILING_FLAGS_IMM
						le.str("_" + b.name);
						le.u8(0);
						cur = b.name;
					}
					if (b.addend != curAddend) {
						le.u8(0x60); // SET_ADDEND_SLEB
						sleb(le, b.addend);
						curAddend = b.addend;
					}
					le.u8(0x70 | (dylib ? 1 : 2)); // SET_SEGMENT_AND_OFFSET_ULEB __DATA
					uleb(le, b.at - dataStart);
					le.u8(0x90); // DO_BIND
				}
			}
			le.u8(0);
			le.align(8);
			bindSize = le.len - bindOff;
		}
		// the export trie: __mh_execute_header at 0; a dylib's exports
		var exportOff = le.len;
		if (dylib) {
			var names = [for (n in abi.exports) if (target(entrySymOrNull(n)) != null) n];
			exportTrie(le, [for (n in names) {name: "_" + n, addr: symAddr(globals.get(n))}]);
		} else {
			le.u8(0); // root: not terminal
			le.u8(1); // one edge
			le.str("__mh_execute_header");
			le.u8(0);
			le.u8(23); // the child's offset in the trie (just after this byte)
			le.u8(2); // terminal: 2 bytes of information
			le.u8(0); // flags: regular
			le.u8(0); // address 0
			le.u8(0); // no children
		}
		le.align(8);
		var exportSize = le.len - exportOff;
		// the functions' starts (LC_FUNCTION_STARTS: ULEB deltas from the
		// header's address, ascending, 0-terminated), as ld64 and lld write
		// them: what crash reports, symbolication and profilers find
		// functions by in a stripped binary
		var starts = [];
		codeSymbols(s -> starts.push(addr.get(s.section) + s.offset));
		starts.sort((a, b) -> a - b);
		var startsOff = le.len, prev = 0;
		for (a in starts)
			if (a != prev) {
				uleb(le, a - prev);
				prev = a;
			}
		le.u8(0);
		le.align(8);
		var startsSize = le.len - startsOff;
		// (LC_DATA_IN_CODE: no data among the code: empty, as ld64 and lld
		// write it then)
		var dataInCodeOff = le.len;
		// the symbol table: (with `symbols`) the functions as locals, then the
		// imports (undefined, from ordinal 1)
		var strtab = new Buf(4096);
		strtab.u8(0x20);
		strtab.u8(0);
		var symtabOff = le.len;
		var nlocals = 0;
		if (symbols)
			codeSymbols(s -> {
				le.u32(strtab.len);
				strtab.str("_" + s.name);
				strtab.u8(0);
				le.u8(0x0e); // N_SECT, local
				le.u8(1); // __text
				le.u16(0);
				le.u64(addr.get(s.section) + s.offset, baseHi);
				nlocals++;
			});
		var nimports = 0;
		for (name in importOrder) {
			le.u32(strtab.len);
			strtab.str("_" + name);
			strtab.u8(0);
			le.u8(0x01); // N_UNDF | N_EXT
			le.u8(0);
			le.u16((ordinal.get(name) << 8) | (importWeak.get(name) ? 0x40 : 0));
			le.u64(0, 0);
			nimports++;
		}
		var nsyms = nlocals + nimports;
		var strOff = le.len;
		le.buf(strtab);
		le.align(16);
		var sigOffInLe = le.len;
		var dwarfOff = dataFileEnd > dataStart ? LinkCore.align(dataFileEnd, PAGE) : dataStart;
		var dwarfSize = 0;
		for (d in dwarf)
			dwarfSize += d.data.len;
		// ---- the file
		var leFileOff = dwarf.length > 0 ? LinkCore.align(dwarfOff + dwarfSize, PAGE) : dwarfOff;
		// (__DWARF, read-only, mapped between __DATA and __LINKEDIT: its sections
		// have addresses, as dsymutil's)
		var dwarfVm = dataEnd;
		var leVm = dataEnd + LinkCore.align(dwarfSize, PAGE);
		var sigLen = sign.size(leFileOff + sigOffInLe);
		var fileSize = leFileOff + sigOffInLe + sigLen;
		var out = new Buf(fileSize + 16);
		out.zeros(fileSize);
		for (s in all.concat([got]))
			out.b.blit(addr.get(s), s.buf.b, 0, s.buf.len);
		if (unwind != null) out.b.blit(oUnwind.start, unwind.b, 0, unwind.len);
		// the chains: each fixup's pointer made its entry, linked to the next
		// in its page (DYLD_CHAINED_PTR_64: a rebase's target the address it
		// holds, a bind's import and inline addend; next in 4-byte strides)
		for (k in 0...chain.length) {
			var f = chain[k], at = f.at;
			var same = k + 1 < chain.length && Std.int((chain[k + 1].at - dataStart) / PAGE) == Std.int((at - dataStart) / PAGE);
			var next = same ? (chain[k + 1].at - at) >> 2 : 0;
			if (f.bind < 0) {
				var lo = out.b.getInt32(at), hi = out.b.getInt32(at + 4);
				if (hi & 0x00FFFFF0 != 0) throw "hxmc: link: a rebased pointer beyond a chained fixup's reach";
				out.b.setInt32(at, lo);
				out.b.setInt32(at + 4, (hi & 0xF) | (((hi >>> 24) & 0xff) << 4) | (next << 19));
			} else {
				out.b.setInt32(at, f.bind | (f.addend << 24));
				out.b.setInt32(at + 4, (next << 19) | 0x80000000);
			}
		}
		var dsects = [], dwarfAddr = [];
		var at = dwarfOff;
		for (d in dwarf) {
			out.b.blit(at, d.data.b, 0, d.data.len);
			dsects.push({name: "__" + d.name, start: at, end: at + d.data.len, flags: 0x02000000, zerofill: false, align: 1}); // S_ATTR_DEBUG
			dwarfAddr.push(dwarfVm + at - dwarfOff);
			at += d.data.len;
		}
		out.b.blit(leFileOff, le.b, 0, le.len);
		// load commands
		var h = new Buf(HEADER_RESERVE);
		h.u32(0xfeedfacf);
		h.u32(arm ? 0x0100000c : 0x01000007);
		h.u32(arm ? 0 : 3);
		h.u32(dylib ? 6 : 2); // MH_DYLIB, MH_EXECUTE
		var ncmdsAt = h.len;
		h.u32(0);
		h.u32(0); // sizeofcmds
		// NOUNDEFS | DYLDLINK | TWOLEVEL | PIE (a dylib: NO_REEXPORTED_DYLIBS
		// instead) (| HAS_TLV_DESCRIPTORS: dyld sets up the descriptors of
		// __thread_vars only with it)
		h.u32((dylib ? 0x00100085 : 0x00200085) | (tlv.length > 0 ? 0x00800000 : 0));
		h.u32(0);
		var ncmds = 0;
		function seg(name:String, vm:Int, vmsize:Int, fileoff:Int, filesize:Int, prot:Int, sects:Array<{name:String, start:Int, end:Int, flags:Int, zerofill:Bool, align:Int}>) {
			ncmds++;
			var live = [for (x in sects) if (x.end > x.start || x.name == "__text") x];
			h.u32(0x19);
			h.u32(72 + 80 * live.length);
			fixed(h, name, 16);
			h.u64(vm, name == "__PAGEZERO" ? 0 : baseHi);
			h.u64(vmsize, name == "__PAGEZERO" ? 1 : 0);
			var k = 0;
			h.u64(fileoff, 0);
			h.u64(filesize, 0);
			h.u32(prot);
			h.u32(prot);
			h.u32(live.length);
			h.u32(0);
			for (x in live) {
				fixed(h, x.name, 16);
				fixed(h, name, 16);
				h.u64(name == "__DWARF" ? dwarfAddr[k++] : x.start, baseHi);
				h.u64(x.end - x.start, 0);
				h.u32(x.zerofill ? 0 : x.start);
				h.u32(log2(x.align));
				h.u32(0);
				h.u32(0);
				h.u32(x.flags);
				h.u32(0);
				h.u32(0);
				h.u32(0);
			}
		}
		inline function sec(name, o:{start:Int, end:Int}, flags, zerofill = false, al = 16)
			return {name: name, start: o.start, end: o.end, flags: flags, zerofill: zerofill, align: al};
		if (!dylib) seg("__PAGEZERO", 0, 0, 0, 0, 0, []);
		seg("__TEXT", 0, textEnd, 0, textEnd, 5, [
			sec("__text", {start: oText.start, end: addr.get(stubs) + stubs.size()}, 0x80000400),
			sec("__const", oConst, 0),
			sec("__eh_frame", oEh, 0x6800000b, false, 8),
			sec("__unwind_info", oUnwind, 0, false, 4)
		]);
		seg("__DATA", dataStart, dataEnd - dataStart, dataStart, dataFileEnd - dataStart, 3, [
			sec("__got", oGot, 0, false, 8),
			sec("__const", oDConst, 0),
			sec("__data", oData, 0),
			// (S_ATTR_NO_DEAD_STRIP; the selectors' S_LITERAL_POINTERS)
			sec("__objc_classrefs", oClassrefs, 0x10000000, false, 8),
			sec("__objc_selrefs", oSelrefs, 0x10000005, false, 8),
			sec("__objc_imageinfo", oImageinfo, 0, false, 4),
			sec("__mod_init_func", oInit, 9, false, 8),
			sec("__mod_term_func", oFini, 0xa, false, 8),
			sec("__thread_vars", oTlv, 0x13, false, 8),
			sec("__thread_data", oTdata, 0x11),
			sec("__thread_bss", oTbss, 0x12, true),
			sec("__bss", oBss, 1, true)
		]);
		if (dwarf.length > 0) seg("__DWARF", dwarfVm, leVm - dwarfVm, dwarfOff, dwarfSize, 1, dsects);
		seg("__LINKEDIT", leVm, LinkCore.align(sigOffInLe + sigLen, PAGE), leFileOff, sigOffInLe + sigLen, 1, []);
		if (heapWindow && !dylib) {
			// __HXHEAP: address space only (no sections, no file), no access
			// until the runtime maps the heap over it; maxprot read and write
			ncmds++;
			h.u32(0x19);
			h.u32(72);
			fixed(h, "__HXHEAP", 16);
			h.u64(0, HEAP_WINDOW_HI);
			h.u64(HEAP_WINDOW_SIZE_LO, HEAP_WINDOW_SIZE_HI);
			h.u64(0, 0);
			h.u64(0, 0);
			h.u32(3);
			h.u32(0);
			h.u32(0);
			h.u32(0);
		}
		if (chained) {
			// the chained fixups, the export trie
			ncmds++;
			h.u32(0x80000034); // LC_DYLD_CHAINED_FIXUPS
			h.u32(16);
			h.u32(leFileOff + fixupsOff);
			h.u32(fixupsSize);
			ncmds++;
			h.u32(0x80000033); // LC_DYLD_EXPORTS_TRIE
			h.u32(16);
			h.u32(leFileOff + exportOff);
			h.u32(exportSize);
		} else {
			// dyld info
			ncmds++;
			h.u32(0x80000022);
			h.u32(48);
			h.u32(leFileOff + rebaseOff);
			h.u32(rebaseSize);
			h.u32(leFileOff + bindOff);
			h.u32(bindSize);
			h.u32(0);
			h.u32(0);
			h.u32(0);
			h.u32(0);
			h.u32(leFileOff + exportOff);
			h.u32(exportSize);
		}
		// symbol tables
		ncmds++;
		h.u32(0x2);
		h.u32(24);
		h.u32(leFileOff + symtabOff);
		h.u32(nsyms);
		h.u32(leFileOff + strOff);
		h.u32(strtab.len);
		ncmds++;
		h.u32(0xb);
		h.u32(80);
		h.u32(0); // ilocalsym
		h.u32(nlocals);
		h.u32(nlocals); // iextdefsym
		h.u32(0);
		h.u32(nlocals); // iundefsym
		h.u32(nimports);
		for (_ in 0...12)
			h.u32(0);
		// the dynamic linker (a dylib: its identity instead)
		if (dylib) {
			ncmds++;
			var id = installName;
			var il = LinkCore.align(24 + id.length + 1, 8);
			h.u32(0xd); // LC_ID_DYLIB
			h.u32(il);
			h.u32(24);
			h.u32(2); // timestamp
			h.u32(0x00010000); // current version 1.0.0
			h.u32(0x00010000); // compatibility 1.0.0
			fixed(h, id, il - 24);
		} else {
			ncmds++;
			var dyld = "/usr/lib/dyld";
			var dl = LinkCore.align(12 + dyld.length + 1, 8);
			h.u32(0xe);
			h.u32(dl);
			h.u32(12);
			fixed(h, dyld, dl - 12);
		}
		// UUID (filled below)
		ncmds++;
		h.u32(0x1b);
		h.u32(24);
		var uuidAt = h.len;
		h.zeros(16);
		// build version: macOS, minimum 11.0 (arm64) / 10.15 (x86-64) or
		// -D hxmc.macos-min-version's, built against the same SDK, 11.0 at
		// least (to a program of an older SDK, macOS says it is 10.16, also
		// dyld's _availability_version_check: hxmc.Platform.supports); iOS,
		// its simulator and Mac Catalyst (abi.platform), minimum IOS_MIN or
		// -D hxmc.ios-min-version's, built against sdk (IOS_SDK: what UIKit's
		// linked-on-or-after behaviours
		// go by; Catalyst's versions are iOS's, as clang's -target
		// <arch>-apple-ios<v>-macabi writes them)
		ncmds++;
		h.u32(0x32);
		h.u32(32);
		// PLATFORM_IOS, PLATFORM_IOSSIMULATOR, PLATFORM_MACCATALYST, PLATFORM_MACOS
		h.u32(abi.platform == "ios" ? 2 : abi.platform == "ios-simulator" ? 7 : abi.platform == "maccatalyst" ? 6 : 1);
		h.u32(minos);
		h.u32(abi.uikit() ? sdk : minos < 0x000B0000 ? 0x000B0000 : minos); // sdk
		h.u32(1);
		h.u32(3); // TOOL_LD
		h.u32(0x00010000);
		// an iPhone's: LC_ENCRYPTION_INFO_64, __TEXT's pages after the
		// header's, not encrypted (cryptid 0): the App Store encrypts them
		// (FairPlay) and refuses a binary without the command (ITMS-90125,
		// "not built with Apple's linker"); the simulator's and Mac
		// Catalyst's have none, as ld64's
		if (abi.platform == "ios") {
			ncmds++;
			h.u32(0x2c);
			h.u32(24);
			h.u32(PAGE); // cryptoff
			h.u32(textEnd - PAGE); // cryptsize
			h.u32(0); // cryptid
			h.u32(0);
		}
		// main
		if (!dylib) {
			ncmds++;
			var e = target(entrySym(entry));
			h.u32(0x80000028);
			h.u32(24);
			h.u64(symAddr(e), 0);
			h.u64(0, 0);
		}
		// libSystem
		ncmds++;
		var lib = "/usr/lib/libSystem.B.dylib";
		var ll = LinkCore.align(24 + lib.length + 1, 8);
		h.u32(0xc);
		h.u32(ll);
		h.u32(24);
		h.u32(2);
		h.u32(0x05276403); // current version 1319.100.3
		h.u32(0x00010000); // compatibility 1.0.0
		fixed(h, lib, ll - 24);
		// the other dylibs (@:hxmc.lib); @rpath/ names are looked for next to the executable
		var rpath = false;
		for (k in 1...libs.length) {
			var d = libs[k];
			if (StringTools.startsWith(d, "@rpath/")) rpath = true;
			ncmds++;
			var dl = LinkCore.align(24 + d.length + 1, 8);
			h.u32(0xc);
			h.u32(dl);
			h.u32(24);
			h.u32(2);
			h.u32(0);
			h.u32(0);
			fixed(h, d, dl - 24);
		}
		if (rpath) {
			ncmds++;
			var r = "@executable_path";
			var rl = LinkCore.align(12 + r.length + 1, 8);
			h.u32(0x8000001c); // LC_RPATH
			h.u32(rl);
			h.u32(12);
			fixed(h, r, rl - 12);
		}
		// the functions' starts, the data in code (none)
		ncmds++;
		h.u32(0x26); // LC_FUNCTION_STARTS
		h.u32(16);
		h.u32(leFileOff + startsOff);
		h.u32(startsSize);
		ncmds++;
		h.u32(0x29); // LC_DATA_IN_CODE
		h.u32(16);
		h.u32(leFileOff + dataInCodeOff);
		h.u32(0);
		// the code signature
		ncmds++;
		h.u32(0x1d);
		h.u32(16);
		h.u32(leFileOff + sigOffInLe);
		h.u32(sigLen);
		if (h.len > HEADER_RESERVE) throw "hxmc: link: Mach-O load commands too large";
		h.set32(ncmdsAt, ncmds);
		h.set32(ncmdsAt + 4, h.len - 32);
		out.b.blit(0, h.b, 0, h.len);
		// UUID: a digest of the file (with a zero UUID), as a version-4 UUID
		var digest = haxe.crypto.Md5.make(out.b.sub(0, leFileOff + sigOffInLe));
		digest.set(6, (digest.get(6) & 0x0f) | 0x40);
		digest.set(8, (digest.get(8) & 0x3f) | 0x80);
		out.b.blit(uuidAt, digest, 0, 16);
		// the signature (CodeSign: linker-signed, or a bundle's)
		var codeLimit = leFileOff + sigOffInLe;
		var sig = sign.sign(out.b, codeLimit, textEnd);
		out.b.blit(codeLimit, sig, 0, sig.length);
		if (wantDsym) {
			var funcs = [];
			codeSymbols(s -> funcs.push({name: "_" + s.name, addr: addr.get(s.section) + s.offset}));
			funcs.sort((a, b) -> a.addr - b.addr);
			dsym = dsymFile(digest, minos, abi.uikit() ? sdk : minos, funcs, {start: oText.start, end: addr.get(stubs) + stubs.size()}, textEnd, dataStart,
				dataEnd, leVm, dwarf);
		}
		return out.toBytes();
	}

	// a dSYM's binary (MH_DSYM, as dsymutil writes it; Contents/Resources/DWARF/
	// of the bundle Driver writes): the output's UUID and build version, its
	// segments' addresses without their contents (__text's section header,
	// for the symbols), the functions in a symbol table (local, __text's),
	// and with -debug the DWARF sections (__DWARF), so that a crash report's
	// addresses are given names (atos, Xcode, llvm-symbolizer) whatever the
	// output itself keeps
	function dsymFile(uuid:Bytes, minos:Int, sdk:Int, funcs:Array<{name:String, addr:Int}>, text:{start:Int, end:Int}, textEnd:Int, dataStart:Int,
			dataEnd:Int, leVm:Int, dwarf:Array<{name:String, data:Buf}>):Bytes {
		var strtab = new Buf(4096);
		strtab.u8(0x20);
		strtab.u8(0);
		var syms = new Buf(16 * funcs.length + 16);
		for (f in funcs) {
			syms.u32(strtab.len);
			strtab.str(f.name);
			strtab.u8(0);
			syms.u8(0x0e); // N_SECT, local
			syms.u8(1); // __text
			syms.u16(0);
			syms.u64(f.addr, baseHi);
		}
		strtab.align(8);
		var h = new Buf(HEADER_RESERVE);
		h.u32(0xfeedfacf);
		h.u32(arm ? 0x0100000c : 0x01000007);
		h.u32(arm ? 0 : 3);
		h.u32(0xa); // MH_DSYM
		var ncmdsAt = h.len;
		h.u32(0);
		h.u32(0);
		h.u32(0); // flags
		h.u32(0);
		var ncmds = 0;
		ncmds++;
		h.u32(0x1b); // LC_UUID
		h.u32(24);
		h.bytes(uuid);
		ncmds++;
		h.u32(0x32); // LC_BUILD_VERSION, no tools
		h.u32(24);
		h.u32(abi.platform == "ios" ? 2 : abi.platform == "ios-simulator" ? 7 : abi.platform == "maccatalyst" ? 6 : 1);
		h.u32(minos);
		h.u32(sdk);
		h.u32(0);
		ncmds++;
		var symtabAt = h.len;
		h.u32(0x2); // LC_SYMTAB (offsets below)
		h.u32(24);
		h.zeros(16);
		// (the segments: addresses, no contents but __LINKEDIT's and __DWARF's)
		var dsects = [];
		function seg(name:String, vm:Int, vmsize:Int, fileoff:Int, filesize:Int, prot:Int, sects:Array<{name:String, start:Int, end:Int, off:Int, flags:Int}>) {
			ncmds++;
			h.u32(0x19);
			h.u32(72 + 80 * sects.length);
			fixed(h, name, 16);
			h.u64(vm, name == "__PAGEZERO" ? 0 : baseHi);
			h.u64(vmsize, name == "__PAGEZERO" ? 1 : 0);
			h.u64(fileoff, 0);
			h.u64(filesize, 0);
			h.u32(prot);
			h.u32(prot);
			h.u32(sects.length);
			h.u32(0);
			for (x in sects) {
				fixed(h, x.name, 16);
				fixed(h, name, 16);
				h.u64(x.start, baseHi);
				h.u64(x.end - x.start, 0);
				h.u32(x.off);
				h.u32(0);
				h.u32(0);
				h.u32(0);
				h.u32(x.flags);
				h.u32(0);
				h.u32(0);
				h.u32(0);
			}
		}
		// (the file: the header, the symbol table and its names, the DWARF sections)
		var symOff = HEADER_RESERVE, strOff = symOff + syms.len, dwarfOff = LinkCore.align(strOff + strtab.len, PAGE);
		var at = dwarfOff, dwarfVm = dataEnd, dwarfSize = 0;
		for (d in dwarf) {
			dsects.push({name: "__" + d.name, start: dwarfVm + at - dwarfOff, end: dwarfVm + at - dwarfOff + d.data.len, off: at, flags: 0x02000000});
			at += d.data.len;
			dwarfSize += d.data.len;
		}
		if (!dylib) seg("__PAGEZERO", 0, 0, 0, 0, 0, []);
		seg("__TEXT", 0, textEnd, 0, 0, 5, [{name: "__text", start: text.start, end: text.end, off: 0, flags: 0x80000400}]);
		seg("__DATA", dataStart, dataEnd - dataStart, 0, 0, 3, []);
		seg("__LINKEDIT", leVm, LinkCore.align(syms.len + strtab.len, PAGE), symOff, syms.len + strtab.len, 1, []);
		if (dwarf.length > 0) seg("__DWARF", dwarfVm, LinkCore.align(dwarfSize, PAGE), dwarfOff, dwarfSize, 1, dsects);
		if (h.len > HEADER_RESERVE) throw "hxmc: link: dSYM load commands too large";
		h.set32(symtabAt + 8, symOff);
		h.set32(symtabAt + 12, funcs.length);
		h.set32(symtabAt + 16, strOff);
		h.set32(symtabAt + 20, strtab.len);
		h.set32(ncmdsAt, ncmds);
		h.set32(ncmdsAt + 4, h.len - 32);
		var out = new Buf(at + 16);
		out.zeros(at);
		out.b.blit(0, h.b, 0, h.len);
		out.b.blit(symOff, syms.b, 0, syms.len);
		out.b.blit(strOff, strtab.b, 0, strtab.len);
		var k = dwarfOff;
		for (d in dwarf) {
			out.b.blit(k, d.data.b, 0, d.data.len);
			k += d.data.len;
		}
		return out.toBytes();
	}

	// ---- the slots: by target (a defined symbol: a global's name, a local
	// itself), or an import's name; what each holds, filled at load time
	// (rebase or bind entries)
	var slotKeys = new Map<String, Symbol>();
	var gotHeld = new Map<Int, Symbol>(); // offset -> the symbol it holds

	override function gotKey(s:Symbol):Symbol {
		var t = target(s);
		if (t != null && !t.global) return t;
		var k = (t == null ? "imp:" : "sym:") + s.name;
		var c = slotKeys.get(k);
		if (c == null) slotKeys.set(k, c = s);
		return c;
	}

	override function gotFill(at:Int, key:Symbol, s:Symbol)
		gotHeld.set(at, s);

	// ---- relocations

	var rebases:Array<Int> = [];
	var binds:Array<{at:Int, name:String, addend:Int}> = [];
	var tlsStart = 0;
	// the thread-local descriptors' relocations by offset (descRel)
	var descRel = new Map<Section, Map<Int, Reloc>>();

	// the thread-local template offset of a variable: its descriptor's
	// third word refers to its storage
	override function secRel(s:Symbol):Int {
		var t = target(s);
		if (t == null || t.section == null || !descRel.exists(t.section)) throw "hxmc: link: " + s.name + " is not a thread-local variable";
		var r = descRel.get(t.section).get(t.offset + 16);
		if (r == null) throw "hxmc: link: no storage for the thread-local variable " + s.name;
		return symAddr(r.sym) + r.addend - tlsStart;
	}

	// an absolute address: a descriptor's offset in the template, an
	// import's (bound), a number, or an address in the image (rebased)
	override function absolute(s:Section, r:Reloc, P:Int) {
		var buf = s.buf, A = r.addend;
		var t = target(r.sym);
		if (r.kind != RAbs64) {
			if (t == null || !t.abs) throw "hxmc: link: a 32-bit absolute address of " + r.sym.name + " (position-independent output)";
			buf.set32(r.offset, t.offset + A);
		} else if (isTlvSection(s) && r.offset % 24 == 16) {
			buf.set64(r.offset, symAddr(r.sym) + A - tlsStart, 0);
		} else if (t == null) {
			buf.set64(r.offset, 0, 0);
			binds.push({at: P, name: r.sym.name, addend: A});
		} else if (t.abs) {
			var v = t.offset + A;
			buf.set64(r.offset, v, v < 0 ? -1 : 0);
		} else {
			buf.set64(r.offset, symAddr(r.sym) + A, baseHi);
			rebases.push(P);
		}
	}

	// LC_DYLD_CHAINED_FIXUPS' data (mach-o/fixup-chains.h, as lld writes
	// it): the header, the starts in the image (each segment's, 0: none),
	// __DATA's starts (each page's first fixup, DYLD_CHAINED_PTR_START_NONE
	// 0xFFFF for a page without), the imports (DYLD_CHAINED_IMPORT, or
	// _ADDEND when an addend is beyond a pointer's 8 bits) and their names.
	// The fixups by address, the pointers' entries written once the file is
	// (link): a rebase's bind -1, a bind's import and inline addend
	function chainedFixups(le:Buf, ordinal:Map<String, Int>, importWeak:Map<String, Bool>, segCount:Int, dataSeg:Int, dataStart:Int,
			dataFileEnd:Int):Array<{at:Int, bind:Int, addend:Int}> {
		var imports:Array<{name:String, addend:Int}> = [], importOf = new Map<String, Int>();
		var fixups = [for (at in rebases) {at: at, bind: -1, addend: 0}];
		var outline = false;
		for (b in binds) {
			var small = b.addend >= 0 && b.addend < 256;
			if (!small) outline = true;
			var key = b.name + (small ? "" : "+" + b.addend);
			var k = importOf.get(key);
			if (k == null) {
				importOf.set(key, k = imports.length);
				imports.push({name: b.name, addend: small ? 0 : b.addend});
			}
			fixups.push({at: b.at, bind: k, addend: small ? b.addend : 0});
		}
		fixups.sort((a, b) -> a.at - b.at);
		for (f in fixups)
			if (f.at & 3 != 0 || f.at < dataStart || f.at + 8 > dataFileEnd) throw "hxmc: link: a fixup outside __DATA's file, or unaligned (chained fixups)";
		var start = le.len;
		// dyld_chained_fixups_header (version 0; its offsets below)
		var headerAt = le.len;
		le.zeros(28);
		le.align(8);
		var startsOffset = le.len - start;
		le.u32(segCount);
		var segInfoAt = le.len;
		for (_ in 0...segCount)
			le.u32(0);
		le.align(8);
		if (fixups.length > 0) {
			le.set32(segInfoAt + 4 * dataSeg, le.len - start - startsOffset);
			var pageCount = Std.int((fixups[fixups.length - 1].at - dataStart) / PAGE) + 1;
			var segAt = le.len;
			le.u32(0); // size (below)
			le.u16(PAGE);
			le.u16(2); // DYLD_CHAINED_PTR_64
			le.u64(dataStart, 0); // segment_offset: from the header
			le.u32(0); // max_valid_pointer (32-bit only)
			le.u16(pageCount);
			var pagesAt = le.len;
			for (_ in 0...pageCount)
				le.u16(0xFFFF);
			for (k in 0...fixups.length) {
				var page = Std.int((fixups[k].at - dataStart) / PAGE);
				if (k == 0 || Std.int((fixups[k - 1].at - dataStart) / PAGE) != page) le.set16(pagesAt + 2 * page, fixups[k].at - dataStart - page * PAGE);
			}
			le.align(8);
			le.set32(segAt, le.len - segAt);
		}
		// the imports, their names
		var importsOffset = le.len - start;
		var names = new Buf(256), nameAt = [];
		for (im in imports) {
			nameAt.push(names.len);
			names.str("_" + im.name);
			names.u8(0);
		}
		if (names.len >= 1 << 23) throw "hxmc: link: the imports' names over 8 MB (chained fixups)";
		for (k in 0...imports.length) {
			var im = imports[k], ord = ordinal.exists(im.name) ? ordinal.get(im.name) : 1;
			if (ord > 0xF0) throw "hxmc: link: over 240 dylibs (chained fixups)";
			le.u32(ord | (importWeak.get(im.name) ? 0x100 : 0) | (nameAt[k] << 9));
			if (outline) le.u32(im.addend);
		}
		var symbolsOffset = le.len - start;
		le.buf(names);
		le.align(8);
		le.set32(headerAt, 0); // fixups_version
		le.set32(headerAt + 4, startsOffset);
		le.set32(headerAt + 8, importsOffset);
		le.set32(headerAt + 12, symbolsOffset);
		le.set32(headerAt + 16, imports.length);
		le.set32(headerAt + 20, outline ? 2 : 1); // DYLD_CHAINED_IMPORT(_ADDEND)
		le.set32(headerAt + 24, 0); // the names uncompressed
		return fixups;
	}

	function entrySymOrNull(name:String):Null<Symbol> {
		var s = globals.get(name);
		return s == null ? new Symbol(name) : s;
	}

	// an export trie of these names (with their `_`) at their addresses:
	// the root's edges, one per name, each to a terminal node
	static function exportTrie(le:Buf, items:Array<{name:String, addr:Int}>) {
		inline function ulebLen(v:Int):Int {
			var n = 1;
			while (v >= 0x80) {
				v >>>= 7;
				n++;
			}
			return n;
		}
		// (the children's offsets, and so the root's size, until stable)
		var rootSize = 2;
		var offs = new haxe.ds.Vector<Int>(items.length);
		for (_ in 0...4) {
			var at = rootSize;
			for (k in 0...items.length) {
				offs[k] = at;
				at += 1 + 1 + ulebLen(items[k].addr) + 1; // terminal size, flags, address, no children
			}
			var size = 2;
			for (k in 0...items.length)
				size += haxe.io.Bytes.ofString(items[k].name).length + 1 + ulebLen(offs[k]);
			if (size == rootSize) break;
			rootSize = size;
		}
		le.u8(0); // root: not terminal
		le.u8(items.length);
		for (k in 0...items.length) {
			le.str(items[k].name);
			le.u8(0);
			uleb(le, offs[k]);
		}
		for (it in items) {
			le.u8(1 + ulebLen(it.addr));
			le.u8(0); // flags: regular
			uleb(le, it.addr);
			le.u8(0);
		}
	}

	static function log2(v:Int):Int {
		var k = 0;
		while ((1 << k) < v)
			k++;
		return k;
	}

	static function fixed(h:Buf, s:String, n:Int) {
		var b = Bytes.ofString(s);
		if (b.length > n) throw "hxmc: link: name too long: " + s;
		h.bytes(b);
		h.zeros(n - b.length);
	}

	static function uleb(b:Buf, v:Int) {
		while (true) {
			var c = v & 0x7f;
			v >>>= 7;
			if (v != 0) b.u8(c | 0x80) else {
				b.u8(c);
				return;
			}
		}
	}

	static function sleb(b:Buf, v:Int) {
		while (true) {
			var c = v & 0x7f;
			v >>= 7;
			if ((v == 0 && (c & 0x40) == 0) || (v == -1 && (c & 0x40) != 0)) {
				b.u8(c);
				return;
			}
			b.u8(c | 0x80);
		}
	}
}

// big-endian words over a Buf (code signatures)
class BeBuf {
	public var b = new Buf(1 << 16);

	public function new() {}

	public inline function u8(v:Int)
		b.u8(v);

	public function u32(v:Int) {
		b.u8(v >>> 24);
		b.u8((v >> 16) & 0xff);
		b.u8((v >> 8) & 0xff);
		b.u8(v & 0xff);
	}

	public function u64(v:Int) {
		u32(v < 0 ? -1 : 0);
		u32(v);
	}

	public inline function toBytes():haxe.io.Bytes
		return b.toBytes();
}
