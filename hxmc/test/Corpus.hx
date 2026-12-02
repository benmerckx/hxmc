import Harness.*;
import sys.FileSystem;
import sys.io.File;

using StringTools;

// The hxmc test corpus (docs/testing.md): every program compiled by
// hxmc, run, and its output compared with its golden file.
//   bin/hxmc/hxmc -cp hxmc/test -cp haxe/test --run Corpus [-j N] [-v] [--target T] [--wasm-eh legacy] [--libc glibc] [--interp] [--mir-run] [--verify-tags] [--known <case,...>] [--stage DIR] [--bless] [case ...]
// The cases are the programs of hxmc/test/cases (<Name>.hx with class <Name>)
// and the fuzzer programs frozen in hxmc/test/fuzz-1000.zip (extracted to
// bin/hxmc-fuzz, cases fuzz-<seed>). Each case's HXB archive is written once
// by the tool as the compiler (`-cp bin/hxmc/std --custom-target hxmc`;
// cached, rewritten when a source is newer); the tool compiles it and the
// output ("exit <code>" and stdout) must equal hxmc/test/expected/<case>.txt.
// The golden files are frozen: a new case gets one with --bless (written from
// hxmc's own output, to be checked by hand). A `// define: <name>[=<value>]`
// line of a case's source adds that -D to its build, a `// resource:
// <file>@<name>` line that resource (the file next to the source), a `//
// build-seconds: <n>` line a bound on hxmc's time to build it, a `//
// not-live: <function> ...` line functions reachability must drop when the
// case is built from its source (notLive). --target cross-builds
// for another target (linux-arm64 runs under qemu-aarch64-static, windows-x86_64 under
// wine64, wasm32-wasi under node or, with HXMC_WASM_RUNNER=wasmtime,
// wasmtime; --wasm-eh legacy: built with -D hxmc.wasm-eh=legacy, run under
// node without exnref; --libc glibc: Linux, dynamically linked against the
// system's glibc, -D hxmc.libc=glibc, arm64 under qemu-aarch64-static -L
// /usr/aarch64-linux-gnu, the cross C library's root, or QEMU_LD_PREFIX;
// the cases that must be rejected are of the default mode); --stage only
// builds and copies each executable with
// its golden file to DIR/<case>/ (Check runs them on the target's machine);
// --interp builds every case with -D hxmc.interp (the program's functions
// run by the interpreter in it: hxmc.rt.Interp), in bin/hxmc-t-interp;
// --mir-run runs every case inside the native compiler, `haxe` with hxmc
// built in (HXMC_HAXE, default the host's bin/npm/native/<host>/haxe: make
// mir-check) with -D hxmc.run=mir --run
// (hxmc.interp.MirRun: no executable), in bin/hxmc-t-mir; the cases known to
// fail there are MIR_RUN_KNOWN's.
// --verify-tags builds every case with -D hxmc.verify-tags (references tested
// not to be the tagged word of a scalar before they are read as references:
// docs/hxmc.md, "Values of type parameters"; the verify lanes, with RT_VERIFY=1).
// --known <case,...>: cases known to fail in this mode (its documented
// differences): each still runs; its failure is `known`, which does not fail
// the run, and its passing does (the list is out of date).
class Corpus {
	static var OUT = "bin/hxmc-t";
	static final STD = "bin/hxmc/std";
	static final CASES = "hxmc/test/cases";
	static final REJECT = "hxmc/test/reject";
	static final WARN = "hxmc/test/warn";
	static final EXPECTED = "hxmc/test/expected";
	static final FUZZ_ZIP = "hxmc/test/fuzz-1000.zip";
	static final FUZZ = "bin/hxmc-fuzz";
	// the cases a WebAssembly module cannot run
	// the cases the compiler rejects for wasm32-wasi (Crosshost skips them there):
	// -D hxmc.gc=low-latency, native only
	public static function wasmRejected(name:String):Null<String>
		return caseDefines(CASES + "/" + name + ".hx").contains("hxmc.gc=low-latency") ? WASM_EXCLUDED[name] ?? "-D hxmc.gc=low-latency: native only" : null;

	static final WASM_EXCLUDED = ["CompactRefs" => "threads, and an object's size (compressed references: native only)", "CompactParGc" => "threads (the native collector's parallel collections)", "CompactRefsChecked" => "CompactRefs's (threads, an object's size)", "CompactParGcChecked" => "CompactParGc's (threads)", "ParGcStress" => "threads (the native collector's parallel collections)", "IncrementalGc" => "threads (the low-latency collector's marking against them)", "CompactEnumsLow" => "-D hxmc.gc=low-latency: native only, wasm32 keeps its copying collector (docs/hxmc.md, \"Low latency\")", "CompactGcLow" => "-D hxmc.gc=low-latency: native only, wasm32 keeps its copying collector (docs/hxmc.md, \"Low latency\")", "CompactParGcLow" => "-D hxmc.gc=low-latency: native only, wasm32 keeps its copying collector (docs/hxmc.md, \"Low latency\")", "CompactRefsLow" => "-D hxmc.gc=low-latency: native only, wasm32 keeps its copying collector (docs/hxmc.md, \"Low latency\")", "DeepGcLow" => "-D hxmc.gc=low-latency: native only, wasm32 keeps its copying collector (docs/hxmc.md, \"Low latency\")", "GcCountersLow" => "-D hxmc.gc=low-latency: native only, wasm32 keeps its copying collector (docs/hxmc.md, \"Low latency\")", "GcLargeObjectsLow" => "-D hxmc.gc=low-latency: native only, wasm32 keeps its copying collector (docs/hxmc.md, \"Low latency\")", "GcOldLimitLow" => "-D hxmc.gc=low-latency: native only, wasm32 keeps its copying collector (docs/hxmc.md, \"Low latency\")", "GcReleaseLow" => "-D hxmc.gc=low-latency: native only, wasm32 keeps its copying collector (docs/hxmc.md, \"Low latency\")", "HeaderEnumsLow" => "-D hxmc.gc=low-latency: native only, wasm32 keeps its copying collector (docs/hxmc.md, \"Low latency\")", "IncrementalGcLow" => "-D hxmc.gc=low-latency: native only, wasm32 keeps its copying collector (docs/hxmc.md, \"Low latency\")", "MappedBytesLow" => "-D hxmc.gc=low-latency: native only, wasm32 keeps its copying collector (docs/hxmc.md, \"Low latency\")", "NativeArraysLow" => "-D hxmc.gc=low-latency: native only, wasm32 keeps its copying collector (docs/hxmc.md, \"Low latency\")", "ObjCDeallocLow" => "-D hxmc.gc=low-latency: native only, wasm32 keeps its copying collector (docs/hxmc.md, \"Low latency\")", "ObjCWeakLow" => "-D hxmc.gc=low-latency: native only, wasm32 keeps its copying collector (docs/hxmc.md, \"Low latency\")", "ObjectMapGcLow" => "-D hxmc.gc=low-latency: native only, wasm32 keeps its copying collector (docs/hxmc.md, \"Low latency\")", "ParGcStressLow" => "-D hxmc.gc=low-latency: native only, wasm32 keeps its copying collector (docs/hxmc.md, \"Low latency\")", "ForeignPeersLow" => "-D hxmc.gc=low-latency: native only, wasm32 keeps its copying collector (docs/hxmc.md, \"Low latency\")", "ThreadNativesLow" => "-D hxmc.gc=low-latency: native only, wasm32 keeps its copying collector (docs/hxmc.md, \"Low latency\")", "FastCallbackDies" => "no safe regions on wasm32-wasi: a callback has no wrapper", "ForeignKinds" => "foreign objects: the native runtime only (docs/plans/foreign-objects.md)", "ThreadNatives" => "no threads on wasm32-wasi", "ThreadLocal" => "no threads on wasm32-wasi", "ConditionTimedWait" => "no threads on wasm32-wasi", "BufferClose" => "no threads on wasm32-wasi", "NetNatives" => "no sockets on wasm32-wasi", "NetConnectAsync" => "no sockets on wasm32-wasi", "NetPoll" => "no sockets on wasm32-wasi", "NetPollWait" => "no sockets on wasm32-wasi", "NetPollFds" => "no processes nor poll on wasm32-wasi", "ProcessCwdEnv" => "no processes on wasm32-wasi", "ProcessSignals" => "no processes on wasm32-wasi", "NonBlockingRead" => "no processes on wasm32-wasi",
		"NullAccessThreads" => "no threads on wasm32-wasi", "MapRaces" => "no threads on wasm32-wasi", "TlsSymbol" => "native TLS symbols: wasm32-wasi uses linker cells", "BlockingCalls" => "no threads on wasm32-wasi", "NestedRegions" => "no threads on wasm32-wasi", "BlockingFunctions" => "no threads on wasm32-wasi", "KernelFunctions" => "no threads on wasm32-wasi", "KernelSafe" => "no threads on wasm32-wasi", "SpanInflate" => "no threads on wasm32-wasi", "SafeRegionAlloc" => "no processes nor safe regions on wasm32-wasi", "SafeRegionRoots" => "no threads nor processes on wasm32-wasi", "CallStacks" => "no call stacks on wasm32-wasi (docs/hxmc.md, \"Debugging\")", "SignedFrames" => "no call stacks on wasm32-wasi (docs/hxmc.md, \"Debugging\")", "CallStacksGc" => "no call stacks on wasm32-wasi (docs/hxmc.md, \"Debugging\")", "ThrowStacks" => "no call stacks nor processes on wasm32-wasi", "NullAccessCrash" => "no memory protection on wasm32-wasi (a read of an address beyond the memory traps)", "RandomSeed" => "no threads nor processes on wasm32-wasi", "SafepointPoll" => "no threads on wasm32-wasi", "SafepointAuto" => "no threads on wasm32-wasi", "CBindingsFds" => "POSIX descriptors (a C library's, not WASI's)"];
	// the cases of Linux and macOS only (Windows ends a crash with the exception's code)
	static final POSIX_ONLY = ["NullAccessCrash" => "a fault's exit status: Windows reports the exception's code", "ComElsewhere" => "COM's operations where there is no COM (they throw)"];
	// the cases iOS cannot run: they start other programs (the simulator's are
	// macOS's, and an iPhone starts none)
	public static final IOS_EXCLUDED = [for (n in ["FileTimes", "NetPollFds", "SysNatives"]) n => "starts other programs: iOS runs none"];
	// the cases of Apple's systems only (Objective-C: libobjc and Foundation, on
	// macOS and the iOS simulator), and of macOS only (AppKit)
	public static final APPLE_ONLY = [for (n in ["ObjCMessages", "ObjCDeclarations", "ObjCSubclass", "ObjCOwnership", "ObjCBoxes", "ObjCUncaught", "ObjCWeak", "ObjCWeakLow", "ObjCDeallocLow", "ObjCIdentity", "ObjCCaptures", "ObjCBlocks", "ObjCThreads", "ObjCStrings", "ObjCStress", "ObjCProtocols", "ObjCGenerics", "ObjCConstants", "ObjCCoreGraphics", "ObjCCBlocks", "ObjCClassMethods", "ObjCAdopt", "ObjCDealloc", "ObjCVariadic", "ObjCFast", "ObjCAbstracts", "ObjCExceptions", "ObjCStatics", "ObjCDetach", "ObjCMode", "ObjCModeWeak", "ObjCUnowned", "ObjCModeClassMethods", "ObjCModeSelf", "ObjCUnownedCheck", "ObjCTyped", "ObjCCFTyped", "ObjCAvailable"]) n => "Objective-C: Apple's systems only"];
	public static final MACOS_ONLY = [for (n in ["ObjCInit", "ObjCProperties", "ObjCSuper", "ObjCHierarchy"]) n => "AppKit: macOS only"];
	// the cases of UIKit's targets only (the iOS simulator, Mac Catalyst)
	public static final UIKIT_ONLY = ["ObjCUIKit" => "UIKit: iOS and Mac Catalyst only"];

	// UIKit's targets: iOS, its simulator, Mac Catalyst (a macOS process, which runs macOS's cases too)
	public static function uikit(t:String):Bool
		return t.startsWith("ios") || t.startsWith("macos-catalyst");
	// the cases of Windows only (COM: ole32 and oleaut32, the system's COM objects)
	public static final WINDOWS_ONLY = [for (n in ["ComCalls", "ComObjects", "ComDemos", "ComThreads", "ComTyped"]) n => "COM: Windows only"];
	// the cases wine runs only with a display (DISPLAY: xvfb-run), and wine's fonts (fonts-wine): the file dialog's controls, DirectWrite's layouts
	static final WINE_DISPLAY = ["ComDemos" => "the file dialog and DirectWrite: wine needs a display (xvfb-run) and its fonts"];
	// the cases of Linux only (hxmc.unsafe.Linux: a compile error elsewhere)
	// the cases that link POSIX symbols Windows lacks (Crosshost skips them there too)
	public static final POSIX_LINKED = ["CBindingsFds" => "POSIX's read, write and pipe: no such symbols on Windows"];
	public static final LINUX_ONLY = ["LinuxSyscall" => "Linux's system calls (hxmc.unsafe.Linux)", "LinuxVarargs" => "Linux's system calls (hxmc.unsafe.Linux)"];
	// the cases of the static mode on Linux only (musl's members in rt.o: glibc 2.17, the dynamic mode's floor, lacks them)
	public static final MUSL_ONLY = ["LinuxEntropy" => "getentropy and getrandom: musl's, the static mode on Linux only"];
	// the cases of the dynamic glibc mode only (shared libraries of the system)
	public static final GLIBC_ONLY = ["SharedLibs" => "shared libraries: the dynamic glibc mode only (--libc glibc)"];
	// the cases that embed a JVM (JNI: hxmc.java): Linux x86-64 in the dynamic
	// glibc mode (libjvm opened at run time), with a JDK (javac compiles
	// <Name>.java and the glue JniGlue writes from the program's manifest;
	// JAVA_HOME's JVM runs them: jdk()); not staged (JniCheck runs them on CI)
	public static final JNI = [for (n in ["JniCalls", "JniArrays", "JniRefs", "JniPeers", "JniThreads"]) n => true];
	// the cases the interpreter cannot build when its code is loaded at run
	// time (--mir-run: no call-out stubs, only the register image)
	static final MIR_RUN_EXCLUDED = ["SimdFfi" => "C's native vectors by value: the register image of the interpreter's calls of native code has no vector registers (docs/plans/simd.md, \"ABIs\")"];
	// the cases known to fail under --mir-run (as --known: still run, their
	// failure does not fail the run, their passing does)
	static final MIR_RUN_KNOWN = [
		"CallStacks" => "interpreted frames are not in native call stacks",
		"CallStacksGc" => "interpreted frames are not in native call stacks",
		"ThrowStacks" => "interpreted frames are not in native call stacks, and its uncaught case runs itself as a child (Sys.programPath): under --mir-run that is the main file, as on Eval",
		"MethodAdapters" => "a function converted to another function type compares unequal to what it adapts"
	];

	static var tool:String;
	static var target:Null<String>;
	static var stage:Null<String>;
	static var wasmEh:Null<String>; // --wasm-eh legacy: -D hxmc.wasm-eh=legacy
	static var libc:Null<String>; // --libc glibc: -D hxmc.libc=glibc
	static var bless = false;
	static var interp = false; // --interp: -D hxmc.interp
	static var mirRun = false; // --mir-run: in the native compiler (HXMC_HAXE), -D hxmc.run=mir
	static var verifyTags = false; // --verify-tags: -D hxmc.verify-tags

	static function main() {
		var a = parseArgs(Sys.args(), ["-j", "--target", "--stage", "--wasm-eh", "--libc", "--known"]);
		var known = [for (k in a.get("--known", "").split(",")) if (k != "") k];
		if (a.has("--mir-run"))
			for (k in MIR_RUN_KNOWN.keys())
				known.push(k);
		var stale = [];
		tool = Sys.getEnv("HXMC_TOOL") ?? "bin/hxmc/hxmc";
		// (--mir-run on a target's machine has no tool: macOS's full path of a missing file fails)
		if (FileSystem.exists(tool)) tool = FileSystem.fullPath(tool);
		target = a.get("--target");
		stage = a.get("--stage");
		wasmEh = a.get("--wasm-eh");
		libc = a.get("--libc");
		bless = a.has("--bless");
		interp = a.has("--interp");
		if (interp) OUT = "bin/hxmc-t-interp";
		mirRun = a.has("--mir-run");
		verifyTags = a.has("--verify-tags");
		if (mirRun) OUT = "bin/hxmc-t-mir";
		var verbose = a.has("-v");
		if (!FileSystem.exists(STD + "/.stamp")) fail("Corpus: bin/hxmc/std is missing (make std)");
		var cases = caseList(a.rest);
		var t0 = now();
		var bad = 0, excluded = 0, knownFailed = 0;
		parallel(cases, a.int("-j", cpus()), runCase, (c, r) -> {
			if (known.contains(r.name)) {
				if (r.status == "ok") {
					stale.push(r.name);
					bad++;
				} else if (r.status != "excluded") {
					r.status = "known";
					knownFailed++;
				}
			}
			var good = r.status == "ok" || r.status == "blessed" || r.status == "excluded" || r.status == "known";
			Sys.println(pad(r.name, 24) + " " + pad(r.status, 12) + " " + (good || !verbose ? r.detail : ""));
			if (r.status == "excluded") excluded++ else if (r.status != "ok" && r.status != "blessed" && r.status != "known") {
				bad++;
				if (verbose) Sys.println("    " + r.detail.replace("\n", "\n    "));
			}
		});
		Sys.println('${cases.length - bad - excluded - knownFailed}/${cases.length - excluded} ok' + (excluded > 0 ? ' ($excluded excluded)' : '')
			+ (knownFailed > 0 ? ' ($knownFailed known to fail)' : '') + (stale.length > 0 ? '; known to fail but did not (--known): ${stale.join(", ")}' : '')
			+ ', ${fixed(now() - t0)}s');
		Sys.exit(bad > 0 ? 1 : 0);
	}

	static function fuzzPrograms():Array<String> {
		var stamp = FUZZ + "/.stamp";
		if (!FileSystem.exists(stamp) || mtime(stamp) < mtime(FUZZ_ZIP)) {
			rmrf(FUZZ);
			mkdirs(FUZZ);
			var z = readZip(FUZZ_ZIP);
			for (n in z.names) {
				if (n.endsWith("/")) continue;
				var p = FUZZ + "/" + (n.startsWith("./") ? n.substr(2) : n);
				mkdirs(haxe.io.Path.directory(p));
				File.saveBytes(p, z.data[n]);
			}
			File.saveContent(stamp, "");
		}
		var r = [for (d in FileSystem.readDirectory(FUZZ)) if (FileSystem.exists(FUZZ + "/" + d + "/Main.hx")) d];
		r.sort(compare);
		return r;
	}

	static function caseList(names:Array<String>):Array<CorpusCase> {
		var cases:Array<CorpusCase> = [];
		var files = [for (f in FileSystem.readDirectory(CASES)) if (f.endsWith(".hx")) f.substr(0, f.length - 3)];
		files.sort(compare);
		for (f in files) cases.push({name: f, cps: [CASES], main: f});
		// programs the compiler must reject (@:hxmc.unsafe, raw addresses, C types): reject-<Name>
		var rejects = [for (f in FileSystem.readDirectory(REJECT)) if (f.endsWith(".hx")) f.substr(0, f.length - 3)];
		rejects.sort(compare);
		for (f in rejects) cases.push({name: "reject-" + f, cps: [REJECT], main: f});
		// programs the compiler must build with warnings (raw memory outside @:hxmc.unsafe): warn-<Name>
		var warns = [for (f in FileSystem.readDirectory(WARN)) if (f.endsWith(".hx")) f.substr(0, f.length - 3)];
		warns.sort(compare);
		for (f in warns) cases.push({name: "warn-" + f, cps: [WARN], main: f});
		for (d in fuzzPrograms()) cases.push({name: "fuzz-" + d, cps: [FUZZ + "/" + d], main: "Main"});
		if (names.length == 0) return cases;
		var known = [for (c in cases) c.name => c];
		var bad = [for (n in names) if (!known.exists(n)) n];
		if (bad.length > 0) fail("Corpus: unknown case(s): " + bad.join(", "));
		return [for (n in names) known[n]];
	}

	static function runCase(c:CorpusCase):CorpusResult {
		var d = OUT + "/" + c.name;
		mkdirs(d);
		var wasm = target != null && target.startsWith("wasm");
		if (c.name.startsWith("reject-")) return stage != null || libc != null || mirRun ? {name: c.name, status: "excluded", detail: "a compile error"} : rejectCase(c);
		if (c.name.startsWith("warn-")) return stage != null || libc != null || mirRun ? {name: c.name, status: "excluded", detail: "compile warnings"} : rejectCase(c);
		var t = target != null ? target : hostTarget();
		if (!t.startsWith("windows") && WINDOWS_ONLY.exists(c.name)) return {name: c.name, status: "excluded", detail: WINDOWS_ONLY[c.name]};
		var native = nativeInputs(c, t, d);
		if (native.skip != null) return {name: c.name, status: "excluded", detail: native.skip};
		if (wasm && WASM_EXCLUDED.exists(c.name)) return {name: c.name, status: "excluded", detail: WASM_EXCLUDED[c.name]};
		if (libc != "glibc" && GLIBC_ONLY.exists(c.name)) return {name: c.name, status: "excluded", detail: GLIBC_ONLY[c.name]};
		if (JNI.exists(c.name)) {
			if (t != "linux-x86_64" || libc != "glibc" || stage != null || interp || mirRun)
				return {name: c.name, status: "excluded", detail: "JNI: an embedded JVM, linux-x86_64 in the glibc mode (--libc glibc; CI: JniCheck)"};
			if (jdk() == null) return {name: c.name, status: "excluded", detail: "JNI: needs a JDK (JAVA_HOME, or javac on PATH)"};
		}
		if (!t.startsWith("linux") && LINUX_ONLY.exists(c.name)) return {name: c.name, status: "excluded", detail: LINUX_ONLY[c.name]};
		if (t.startsWith("ios") && IOS_EXCLUDED.exists(c.name)) return {name: c.name, status: "excluded", detail: IOS_EXCLUDED[c.name]};
		if (!t.startsWith("macos") && MACOS_ONLY.exists(c.name)) return {name: c.name, status: "excluded", detail: MACOS_ONLY[c.name]};
		if (!t.startsWith("macos") && !t.startsWith("ios") && APPLE_ONLY.exists(c.name)) return {name: c.name, status: "excluded", detail: APPLE_ONLY[c.name]};
		if (!uikit(t) && UIKIT_ONLY.exists(c.name)) return {name: c.name, status: "excluded", detail: UIKIT_ONLY[c.name]};
		if ((!t.startsWith("linux") || libc == "glibc") && MUSL_ONLY.exists(c.name)) return {name: c.name, status: "excluded", detail: MUSL_ONLY[c.name]};
		if (t.startsWith("windows") && POSIX_ONLY.exists(c.name)) return {name: c.name, status: "excluded", detail: POSIX_ONLY[c.name]};
		if (t.startsWith("windows") && POSIX_LINKED.exists(c.name)) return {name: c.name, status: "excluded", detail: POSIX_LINKED[c.name]};
		if (t == "windows-x86_64" && stage == null && Sys.systemName() != "Windows" && Sys.getEnv("DISPLAY") == null && WINE_DISPLAY.exists(c.name))
			return {name: c.name, status: "excluded", detail: WINE_DISPLAY[c.name]};
		if (mirRun && MIR_RUN_EXCLUDED.exists(c.name)) return {name: c.name, status: "excluded", detail: MIR_RUN_EXCLUDED[c.name]};
		if (mirRun) return mirRunCase(c, d, native.links.length > 0);
		var hxb = d + "/" + (wasm ? 'prog-$target.hxb.zip' : "prog.hxb.zip");
		var defines = caseDefines(c.cps[0] + "/" + c.main + ".hx");
		if (interp) defines = defines.concat(["-D", "hxmc.interp"]);
		var t0 = now();
		// (WebAssembly: the program is typed for it, with its runtime)
		if (!FileSystem.exists(hxb) || mtime(hxb) < Math.max(newest(c.cps), mtime(STD + "/.stamp"))) {
			var cmd = [tool];
			// (absolute class paths: positions name the files relative to them)
			for (cp in c.cps) cmd = cmd.concat(["-cp", FileSystem.fullPath(cp)]);
			cmd = cmd.concat(["-cp", FileSystem.fullPath(STD), "-main", c.main, "--custom-target", 'hxmc=$d/x', "--hxb", hxb, "-D", "disable-parallelism", "--no-output"]);
			if (wasm) cmd = cmd.concat(["-D", "hxmc.target=" + target]);
			// (a case with Mir macros, `// define: hxmc.macros=mir`: they need hxmc's std, MirMacros)
			var r = exec(cmd.concat(defines), defines.contains("hxmc.macros=mir") ? {env: ["HXMC_STD" => FileSystem.fullPath(STD)]} : null);
			if (r.code != 0) return {name: c.name, status: "hxb-fail", detail: tail(r.out + r.err, 1500)};
			// (a type parameter the HXB writer finds unbound: an expression of hxmc's std
			// or the case whose type left its scope, the archive keeping a type of nothing)
			if ((r.out + r.err).indexOf("WUnboundTypeParameter") >= 0) {
				FileSystem.deleteFile(hxb);
				return {name: c.name, status: "hxb-warning", detail: tail(r.out + r.err, 1500)};
			}
		}
		var expected = EXPECTED + "/" + c.name + ".txt";
		if (!FileSystem.exists(expected) && !bless)
			return {name: c.name, status: "no-golden", detail: '$expected is missing (--bless writes it from hxmc\'s output)'};
		var exe = d + "/" + (target != null ? "m-" + target : "m");
		if (libc != null) exe += "-" + libc;
		if (target != null && target.startsWith("windows")) exe += ".exe";
		if (wasm) exe += (wasmEh != null ? "-" + wasmEh : "") + ".wasm";
		var cmd = [tool, exe, "--hxb-lib", hxb, "-main", c.main, "--custom-target", "hxmc", "-D", "disable-parallelism"];
		if (target != null) cmd = cmd.concat(["-D", "hxmc.target=" + target]);
		if (libc != null) cmd = cmd.concat(["-D", "hxmc.libc=" + libc]);
		if (native.links.length > 0) cmd = cmd.concat(["-D", "hxmc.link=" + native.links.join(",")]);
		if (wasm && wasmEh != null) cmd = cmd.concat(["-D", "hxmc.wasm-eh=" + wasmEh]);
		if (verifyTags) cmd = cmd.concat(["-D", "hxmc.verify-tags"]);
		// (CORPUS_DEFINES="a b=c": more defines for every build, as -D a -D b=c)
		var more = Sys.getEnv("CORPUS_DEFINES");
		if (more != null) for (m in more.split(" ")) if (m != "") cmd = cmd.concat(["-D", m]);
		// (its resources: caseResources; the defines: caseDefines, as when typing)
		var src = c.cps[0] + "/" + c.main + ".hx";
		cmd = cmd.concat(caseResources(src));
		// (a `// build-seconds: <n>` line: hxmc must build the case in less time,
		// and is stopped there, so a build that never ends fails too)
		var limit = caseLine(src, "build-seconds");
		var r = exec(cmd.concat(defines), {env: ["HXMC_STATS" => "1"], timeout: limit != null ? Std.parseFloat(limit) : null});
		File.saveContent(d + "/hxmc.log", r.out + r.err);
		if (r.timedOut) return {name: c.name, status: "slow-build", detail: 'stopped after $limit s: ' + tail(r.out, 1500)};
		if (r.code != 0) return {name: c.name, status: "hxmc-fail", detail: tail(r.out + r.err, 2000)};
		if (limit != null && r.seconds > Std.parseFloat(limit))
			return {name: c.name, status: "slow-build", detail: 'built in ${Std.int(r.seconds)} s, more than $limit s: ' + tail(r.out, 1500)};
		var notLive = caseLine(src, "not-live");
		if (notLive != null) {
			var live = liveFrom(c, d + "/src-" + haxe.io.Path.withoutDirectory(exe), notLive, cmd.slice(6).concat(defines));
			if (live != null) return {name: c.name, status: "live", detail: live};
		}
		for (kind in ["span-checks", "range-checks", "bytes-checks"]) {
			var checks = caseLine(src, kind);
			// (Bytes' tests and ranges: of the default build; -D hxmc.verify-tags tests the
			// references read between two accesses, which reloads the length)
			if (checks != null && target == null && libc == null && (kind == "span-checks" || !verifyTags)) {
				var bad = spanChecks(d, cmd.concat(defines), checks, kind);
				if (bad != null) return {name: c.name, status: kind, detail: bad};
			}
		}
		// (a JNI case: its Java classes, and the glue of its manifest, compiled)
		if (JNI.exists(c.name)) {
			var err = javaClasses(c, exe, d);
			if (err != null) return {name: c.name, status: "javac-fail", detail: err};
		}
		var re = ~/hxmc: ([0-9]+) functions/;
		var nf = re.match(r.out) ? re.matched(1) + " functions" : "";
		if (stage != null) {
			// cross builds: the executable and the expected output, run elsewhere (Check)
			var sd = stage + "/" + c.name;
			mkdirs(sd);
			File.copy(exe, sd + "/m" + (exe.endsWith(".exe") ? ".exe" : exe.endsWith(".wasm") ? ".wasm" : ""));
			File.copy(expected, sd + "/expected.txt");
			for (f in native.copy)
				File.copy(f, sd + "/" + haxe.io.Path.withoutDirectory(f));
			return {name: c.name, status: "ok", detail: "staged " + nf};
		}
		var runner = switch target {
			case "linux-arm64" if (libc == "glibc"): ["qemu-aarch64-static", "-L", Sys.getEnv("QEMU_LD_PREFIX") ?? "/usr/aarch64-linux-gnu"];
			case "linux-arm64": ["qemu-aarch64-static"];
			case "windows-x86_64": ["/usr/lib/wine/wine64"];
			case "ios-sim-arm64": ["xcrun", "simctl", "spawn", iosDevice()];
			case _ if (wasm): wasmRunner();
			case _: [];
		}
		// a small nursery: frequent collections, so a missing or stale root shows
		var r = exec(runner.concat([FileSystem.fullPath(exe)]), {cwd: d, timeout: 120, env: ["RT_MINOR_KB" => Sys.getEnv("RT_MINOR_KB") ?? "64", "WINEDEBUG" => "-all", "HXMC_WASM_IMPORTS" => native.host,
			// (legacy exception handling: node without exnref, hxmc/bootstrap/wasi.mjs)
			"HXMC_WASM_EXNREF" => wasmEh == "legacy" ? "0" : Sys.getEnv("HXMC_WASM_EXNREF"),
			// (the iOS simulator passes its child the variables with this prefix)
			"SIMCTL_CHILD_RT_MINOR_KB" => Sys.getEnv("RT_MINOR_KB") ?? "64", "SIMCTL_CHILD_RT_VERIFY" => Sys.getEnv("RT_VERIFY"),
			// (a JNI case: the JVM of the JDK that compiled its classes, Jvm.libjvm)
			"JAVA_HOME" => JNI.exists(c.name) ? jdk() : Sys.getEnv("JAVA_HOME")]});
		if (r.timedOut) return {name: c.name, status: "timeout", detail: ""};
		var got = 'exit ${r.code}\n' + r.out;
		if (bless && !FileSystem.exists(expected)) {
			File.saveContent(expected, got);
			return {name: c.name, status: "blessed", detail: 'wrote $expected (check it)'};
		}
		if (got != File.getContent(expected)) {
			File.saveContent(d + "/got.txt", got + r.err);
			return {name: c.name, status: "differs", detail: 'diff $expected $d/got.txt\n' + tail(r.err, 800)};
		}
		return {name: c.name, status: "ok", detail: '${fixed(now() - t0)}s $nf'};
	}

	// A `// not-live: <function>` case built from its source, as programs are
	// (the archive's build loads only the modules its program reaches, so
	// what typing a module loads and DCE keeps, such as an std override,
	// shows only here): null when reachability drops the function (named as
	// HXMC_REACH_WHY takes it: pack.Class.method, or the symbol), else why
	// not. (exe: where to write it; args: the archive build's own, after its -main)
	static function liveFrom(c:CorpusCase, exe:String, name:String, args:Array<String>):Null<String> {
		if (FileSystem.exists(exe)) FileSystem.deleteFile(exe);
		var cmd = [tool, exe];
		for (cp in c.cps) cmd = cmd.concat(["-cp", FileSystem.fullPath(cp)]);
		cmd = cmd.concat(["-cp", FileSystem.fullPath(STD), "-main", c.main]).concat(args);
		var names = [for (n in name.split(" ")) if (n != "") n];
		var r = exec(cmd, {env: ["HXMC_REACH_WHY" => names.join(",")]});
		if (r.code != 0) return "the build from source failed: " + tail(r.out + r.err, 2000);
		if (FileSystem.exists(exe)) FileSystem.deleteFile(exe);
		var lines = r.out.split("\n");
		var live = [for (n in names) if (lines.indexOf("hxmc: reach: why " + n) >= 0) n];
		if (live.length > 0) return live.join(", ") + (live.length == 1 ? " is" : " are") + " live:\n" + tail(r.out, 1500);
		return null;
	}

	// A `// span-checks: <Class.function>=<n> ...` line: the span element
	// checks left in each function's code once optimized (Opt.condProp drops
	// those its loop proves), counted in the Mir HXMC_DUMP prints (the calls
	// of SpanSupport.outOfRange), from a build that compiles every function
	// (a cache of its own): null when each count is the one named, else why
	// not. A `// range-checks:` line: the same of the range checks (sub,
	// fill, blit: the calls of SpanSupport.badRange). A `// bytes-checks:`
	// line: the same of haxe.io.Bytes' accesses
	// (the loads of haxe.io.Error.OutsideBounds they throw: one per access
	// whose test is left). (cmd: the case's build)
	static function spanChecks(d:String, cmd:Array<String>, spec:String, kind:String):Null<String> {
		var mark = switch kind {
			case "span-checks": "call F_hxmc_SpanSupport_outOfRange";
			case "range-checks": "call F_hxmc_SpanSupport_badRange";
			case _: "<haxe.io.Error.OutsideBounds> = load";
		}
		var want = new Map<String, Int>();
		for (w in spec.split(" "))
			if (w != "") {
				var kv = w.split("=");
				want.set("F_" + kv[0].replace(".", "_"), Std.parseInt(kv[1]));
			}
		var cache = d + "/" + kind + "-cache", out = d + "/" + kind;
		rmrf(cache);
		var args = cmd.copy();
		args[1] = out;
		var r = exec(args, {env: ["HXMC_DUMP" => [for (k in want.keys()) k].join(","), "HXMC_CACHE" => cache]});
		rmrf(cache);
		if (FileSystem.exists(out)) FileSystem.deleteFile(out);
		if (r.code != 0) return "the build with HXMC_DUMP failed: " + tail(r.out + r.err, 1500);
		var got = new Map<String, Int>(), fn = null;
		for (l in r.out.split("\n")) {
			if (l.startsWith("func ")) {
				fn = l.substr(5, l.indexOf("(") - 5);
				got.set(fn, 0);
			} else if (fn != null && l.indexOf(mark) >= 0) got.set(fn, got.get(fn) + 1);
		}
		var bad = [for (k => n in want) if (got.get(k) != n) '$k: $n checks expected, ${got.exists(k) ? Std.string(got.get(k)) : "no code"} found'];
		bad.sort(compare);
		return bad.length == 0 ? null : bad.join("\n");
	}

	// a case run inside the compiler (--mir-run): typed, compiled for the Mir
	// interpreter and run in the native compiler's process, its output against the golden file
	static function mirRunCase(c:CorpusCase, d:String, links:Bool):CorpusResult {
		if (links) return {name: c.name, status: "excluded", detail: "C objects: not linked into the running compiler"};
		if (APPLE_ONLY.exists(c.name) || MACOS_ONLY.exists(c.name) || UIKIT_ONLY.exists(c.name))
			return {name: c.name, status: "excluded", detail: "Objective-C: its class and selector references are the linker's"};
		var expected = EXPECTED + "/" + c.name + ".txt";
		if (!FileSystem.exists(expected)) return {name: c.name, status: "no-golden", detail: expected + " is missing"};
		var haxe = FileSystem.fullPath(Sys.getEnv("HXMC_HAXE") ?? "bin/npm/native/" + hostTarget() + "/haxe");
		var slot = takeSlot();
		var cmd = [haxe];
		var fuzz = c.name.startsWith("fuzz-");
		for (cp in (fuzz ? [slot.fuzz(c.cps[0])] : c.cps)) cmd = cmd.concat(["-cp", FileSystem.fullPath(cp)]);
		cmd = cmd.concat(caseDefines(c.cps[0] + "/" + c.main + ".hx")).concat(["-D", "hxmc.run=mir"]);
		var src = c.cps[0] + "/" + c.main + ".hx";
		if (FileSystem.exists(src))
			for (l in File.getContent(src).split("\n"))
				if (l.trim().startsWith("// resource: ")) {
					var r = l.trim().substr(13).split("@");
					cmd = cmd.concat(["--resource", FileSystem.fullPath(c.cps[0] + "/" + r[0]) + (r.length > 1 ? "@" + r[1] : "")]);
				}
		cmd = cmd.concat(["--run", c.main]);
		var t0 = now();
		// (a small nursery, as the executables get: the compiler's collector is the program's)
		// (HXMC_MACRO_STATS=1: the bundle's sizes on stderr, its code 0 bytes: interp.InterpAbi)
		var r = exec(cmd, {
			cwd: slot.dir,
			timeout: 120,
			env: [
				"RT_MINOR_KB" => Sys.getEnv("RT_MINOR_KB") ?? "64",
				"HXMC_STD" => FileSystem.fullPath(STD),
				"HAXE_STD_PATH" => FileSystem.fullPath("haxe/upstream/std"),
				"HXMC_MACRO_STATS" => "1"
			]
		});
		freeSlots.push(slot);
		if (r.timedOut) return {name: c.name, status: "timeout", detail: ""};
		if (r.err.indexOf("hxmc mir-run: ") < 0 || r.err.indexOf(" 0 bytes of code,") < 0)
			return {name: c.name, status: "differs", detail: "no bundle without native code (HXMC_MACRO_STATS): " + tail(r.err, 400)};
		var got = 'exit ${r.code}\n' + r.out;
		if (got != File.getContent(expected)) {
			File.saveContent(d + "/got.txt", got + r.err);
			return {name: c.name, status: "differs", detail: 'diff $expected $d/got.txt\n' + lineDiff(File.getContent(expected), got, 12).join("\n") + "\n" + tail(r.err, 800)};
		}
		return {name: c.name, status: "ok", detail: '${fixed(now() - t0)}s'};
	}

	// --mir-run's working directories, one per thread at most (Harness.parallel
	// has no thread index: a slot is taken from those free): the module cache
	// keys a build's typed modules by its working directory and class paths,
	// so a case in a directory of its own typed hxmc's std again (~0.9 s of a
	// case's ~1 s); the slot is emptied before each case. A fuzz program (a
	// class path of its own) is copied into one of the slot's FUZZ_DIRS,
	// taken in turn, each only in a later second than its last copy: the
	// cache trusts a file whose time (POSIX: whole seconds) and size are
	// those it typed, and a program copied over another in the same second
	// would find its files' modules.
	static final FUZZ_DIRS = 4;
	static final freeSlots = new sys.thread.Deque<MirSlot>();
	static var slotCount = 0;
	static final slotMutex = new sys.thread.Mutex();

	static function takeSlot():MirSlot {
		var s = freeSlots.pop(false);
		if (s == null) {
			slotMutex.acquire();
			var k = slotCount++;
			slotMutex.release();
			s = new MirSlot(OUT + "/slot" + k);
		}
		rmrf(s.dir);
		mkdirs(s.dir);
		return s;
	}

	// Per-case defines must apply to typing as well as code generation.
	// the value of a case's `// <key>: <value>` line, if it has one
	static function caseLine(src:String, key:String):Null<String> {
		if (FileSystem.exists(src))
			for (l in File.getContent(src).split("\n"))
				if (l.trim().startsWith("// " + key + ": ")) return l.trim().substr(key.length + 5).trim();
		return null;
	}

	// a case's `// resource: <file>@<name>` lines as --resource arguments (the
	// file next to the source)
	public static function caseResources(src:String):Array<String> {
		var result = [];
		if (FileSystem.exists(src))
			for (l in File.getContent(src).split("\n"))
				if (l.trim().startsWith("// resource: ")) {
					var r = l.trim().substr(13).split("@");
					result = result.concat(["--resource", FileSystem.fullPath(haxe.io.Path.directory(src) + "/" + r[0]) + (r.length > 1 ? "@" + r[1] : "")]);
				}
		return result;
	}

	public static function caseDefines(src:String):Array<String> {
		var result = [];
		if (FileSystem.exists(src))
			for (l in File.getContent(src).split("\n"))
				// ($CASE_DIR: the case's directory, absolute: a define naming it whatever the compiler's working directory)
				if (l.trim().startsWith("// define: "))
					result = result.concat(["-D", l.trim().substr(11).split("$CASE_DIR").join(haxe.io.Path.directory(FileSystem.fullPath(src)))]);
		return result;
	}

	// A case the compiler must reject: every `// expect: <text>` line of its
	// source names a part of the error; or one it must build with warnings:
	// every `// warns: <text>` line a part of them.
	static function rejectCase(c:CorpusCase):CorpusResult {
		var src = File.getContent(c.cps[0] + "/" + c.main + ".hx");
		var want = [for (l in src.split("\n")) if (l.trim().startsWith("// expect: ")) l.trim().substr(11)];
		var warns = [for (l in src.split("\n")) if (l.trim().startsWith("// warns: ")) l.trim().substr(10)];
		if (want.length == 0 && warns.length == 0) return {name: c.name, status: "no-golden", detail: "no `// expect: ` line"};
		var d = OUT + "/" + c.name;
		mkdirs(d);
		var cmd = [tool, d + "/m", "-cp", FileSystem.fullPath(c.cps[0]), "-cp", FileSystem.fullPath(STD), "-main", c.main, "--custom-target", "hxmc", "-D", "disable-parallelism"];
		// (`// target: <target>`: the target the case is about, whatever the host)
		var own = [for (l in src.split("\n")) if (l.trim().startsWith("// target: ")) l.trim().substr(11)];
		if (own.length > 0) cmd = cmd.concat(["-D", "hxmc.target=" + own[0]]) else if (target != null) cmd = cmd.concat(["-D", "hxmc.target=" + target]);
		var r = exec(cmd.concat(caseDefines(c.cps[0] + "/" + c.main + ".hx")));
		var out = r.out + r.err;
		if (warns.length > 0) {
			if (r.code != 0) return {name: c.name, status: "differs", detail: "rejected, but must compile:\n" + tail(out, 1500)};
			for (w in warns)
				if (out.indexOf(w) < 0) return {name: c.name, status: "differs", detail: 'the warnings lack "$w":\n' + tail(out, 1500)};
			return {name: c.name, status: "ok", detail: "warned"};
		}
		if (r.code == 0) return {name: c.name, status: "differs", detail: "compiled, but must be rejected"};
		for (w in want)
			if (out.indexOf(w) < 0) return {name: c.name, status: "differs", detail: 'the error lacks "$w":\n' + tail(out, 1500)};
		return {name: c.name, status: "ok", detail: "rejected"};
	}

	public static function hostTarget():String {
		var m = exec(["uname", "-m"]).out.trim();
		var os = Sys.systemName() == "Mac" ? "macos" : Sys.systemName() == "Windows" ? "windows" : "linux";
		return os + "-" + (m == "aarch64" || m == "arm64" || m == "ARM64" ? "arm64" : "x86_64");
	}

	static var zigOk:Null<Bool>;

	static function zig():Null<String> {
		var z = Sys.getEnv("ZIG") ?? "zig";
		if (zigOk == null) zigOk = try exec([z, "version"]).code == 0 catch (_:Dynamic) false;
		return zigOk ? z : null;
	}

	// The C companions of a case, built for the target with zig (skipped
	// cleanly without zig): <Name>.c, an object linked statically;
	// <Name>_dyn.c, the dynamic library <name>dyn (a DLL next to the
	// executable on Windows, a dylib on macOS, a shared object next to it in
	// the dynamic glibc mode; an object linked statically on Linux otherwise,
	// whose executables are static). WebAssembly modules have no
	// C objects: their C functions are imports.
	public static function nativeInputs(c:CorpusCase, target:String, d:String, ?libcMode:String):{links:Array<String>, copy:Array<String>, skip:Null<String>, host:Null<String>} {
		var r = {links: [], copy: [], skip: null, host: null};
		var src = c.cps[0] + "/" + c.main + ".c";
		var dyn = c.cps[0] + "/" + c.main + "_dyn.c";
		// <Name>.cjs: the host of a WebAssembly program's imports (node only:
		// HXMC_WASM_IMPORTS, hxmc/bootstrap/wasi.mjs), copied as host.cjs
		var cjs = c.cps[0] + "/" + c.main + ".cjs";
		if (FileSystem.exists(cjs)) {
			if (!target.startsWith("wasm")) r.skip = "WebAssembly only (imports from a host)";
			else if (stage == null && Sys.getEnv("HXMC_WASM_RUNNER") == "wasmtime") r.skip = "needs node (the host is JavaScript)";
			else {
				File.copy(cjs, d + "/host.cjs");
				r.host = FileSystem.fullPath(d + "/host.cjs");
				r.copy.push(d + "/host.cjs");
			}
			return r;
		}
		if (!FileSystem.exists(src) && !FileSystem.exists(dyn)) return r;
		if (target.startsWith("wasm")) {
			r.skip = "C objects: none in a WebAssembly module (C functions are imports there)";
			return r;
		}
		var z = zig();
		if (z == null) {
			r.skip = "needs zig to build " + src;
			return r;
		}
		var glibc = (libcMode ?? libc) == "glibc" && target.startsWith("linux");
		var triple = switch target {
			case "linux-x86_64" if (glibc): "x86_64-linux-gnu.2.17";
			case "linux-arm64" if (glibc): "aarch64-linux-gnu.2.17";
			case "linux-x86_64": "x86_64-linux-musl";
			case "linux-arm64": "aarch64-linux-musl";
			case "windows-x86_64": "x86_64-windows-gnu";
			case "windows-arm64": "aarch64-windows-gnu";
			case "macos-x86_64" | "macos-catalyst-x86_64": "x86_64-macos";
			case _: "aarch64-macos";
		}
		var flags = ["-O2", "-g0", "-fno-stack-protector"].concat(glibc ? ["-fPIE"] : target.startsWith("linux") ? ["-fno-pic", "-fno-pie"] : []);
		function build(file:String, out:String, extra:Array<String>):Bool {
			if (FileSystem.exists(out) && mtime(out) >= mtime(file)) return true;
			var b = exec([z, "cc", "-target", triple].concat([for (f in flags) if (f != "-fPIE" || extra.indexOf("-shared") < 0) f]).concat(extra).concat([file, "-o", out]));
			if (b.code != 0) {
				r.skip = "zig cc failed: " + tail(b.out + b.err, 400);
				return false;
			}
			return true;
		}
		if (FileSystem.exists(src)) {
			var o = FileSystem.fullPath(d) + '/${c.main}-$target' + (glibc ? "-glibc" : "") + ".o";
			if (!build(src, o, ["-c"])) return r;
			r.links.push(o);
		}
		if (FileSystem.exists(dyn)) {
			var lib = c.main.toLowerCase() + "dyn";
			if (target.startsWith("linux") && !glibc) {
				var o = FileSystem.fullPath(d) + '/${c.main}_dyn-$target.o';
				if (!build(dyn, o, ["-c"])) return r;
				r.links.push(o);
			} else {
				// (one directory per target: the library keeps its file name)
				var ld = d + "/" + target + (glibc ? "-glibc" : "");
				mkdirs(ld);
				var f = target.startsWith("windows") ? '$ld/$lib.dll' : glibc ? '$ld/lib$lib.so' : '$ld/lib$lib.dylib';
				var extra = target.startsWith("windows") || glibc ? ["-shared"] : ["-shared", "-Wl,-install_name,@rpath/lib" + lib + ".dylib"];
				if (glibc) extra.push("-fPIC");
				if (!build(dyn, f, extra)) return r;
				// next to the executable
				File.copy(f, d + "/" + haxe.io.Path.withoutDirectory(f));
				r.copy.push(f);
			}
		}
		return r;
	}

	// the JDK: JAVA_HOME (or CI's JAVA_HOME_21_X64, JAVA_HOME_17_X64), else
	// the one javac on PATH is of; null: none
	static var jdkHome:Null<String>;
	static var jdkKnown = false;

	public static function jdk():Null<String> {
		if (jdkKnown) return jdkHome;
		jdkKnown = true;
		for (v in ["JAVA_HOME", "JAVA_HOME_21_X64", "JAVA_HOME_17_X64"]) {
			var h = Sys.getEnv(v);
			if (h != null && h != "" && FileSystem.exists(h + "/bin/javac")) return jdkHome = h;
		}
		var r = try exec(["sh", "-c", "readlink -f \"$(command -v javac)\""]) catch (_:Dynamic) null;
		if (r != null && r.code == 0 && r.out.trim().endsWith("/bin/javac")) {
			var h = r.out.trim();
			return jdkHome = h.substr(0, h.length - "/bin/javac".length);
		}
		return null;
	}

	// a JNI case's Java classes in <d>/classes: <Name>.java and the glue of
	// its manifest (<exe>.jni.json: JniGlue), compiled by the JDK's javac;
	// null, or what javac said
	public static function javaClasses(c:CorpusCase, exe:String, d:String):Null<String> {
		var classes = d + "/classes";
		rmrf(classes);
		mkdirs(classes);
		var sources = JniGlue.generate(exe + ".jni.json", d + "/glue");
		var own = c.cps[0] + "/" + c.main + ".java";
		if (FileSystem.exists(own)) sources.push(own);
		var r = exec([jdk() + "/bin/javac", "-nowarn", "-d", classes].concat(sources), {env: ["JAVA_TOOL_OPTIONS" => null]});
		return r.code == 0 ? null : tail(r.out + r.err, 1500);
	}

	// ios-sim-arm64: an iPhone simulator (the first available one of an iOS
	// runtime, Xcode's), booted if it is not (headless), whose executables
	// `xcrun simctl spawn` runs; null: none (no Xcode, no iOS runtime)
	static var iosUdid:Null<String>;

	public static function iosDevice():Null<String> {
		if (iosUdid != null) return iosUdid;
		var r = try exec(["xcrun", "simctl", "list", "devices", "available", "--json"]) catch (_:Dynamic) null;
		if (r == null || r.code != 0) return null;
		var devices:haxe.DynamicAccess<Array<{udid:String, name:String, state:String}>> = haxe.Json.parse(r.out).devices;
		var runtimes = [for (k in devices.keys()) if (k.indexOf("SimRuntime.iOS") >= 0) k];
		runtimes.sort(Reflect.compare);
		for (k in runtimes)
			for (d in devices[k])
				if (d.name.startsWith("iPhone")) {
					if (d.state != "Booted") exec(["xcrun", "simctl", "boot", d.udid]);
					return iosUdid = d.udid;
				}
		return null;
	}

	// wasm32-wasi: node (hxmc/bootstrap/wasi.mjs) or, with HXMC_WASM_RUNNER=wasmtime, wasmtime
	public static function wasmRunner():Array<String> {
		if (Sys.getEnv("HXMC_WASM_RUNNER") == "wasmtime") return ["wasmtime", "run", "-W", "exceptions=y", "--dir", ".", "--dir", "/", "--env", "RT_MINOR_KB"];
		return ["node", "--no-warnings", FileSystem.fullPath("hxmc/bootstrap/wasi.mjs")];
	}

}

typedef CorpusCase = {name:String, cps:Array<String>, main:String}

class MirSlot {
	public final dir:String;

	var next = 0;
	final copied:Array<Float> = [];

	public function new(dir:String)
		this.dir = dir;

	// the program's files in the next of the slot's fuzz directories
	public function fuzz(src:String):String {
		var k = next;
		next = (next + 1) % @:privateAccess Corpus.FUZZ_DIRS;
		var to = dir + "-fuzz" + k;
		if (copied[k] != null) while (Math.ffloor(Sys.time()) <= copied[k]) Sys.sleep(0.05);
		rmrf(to);
		copyTree(src, to);
		copied[k] = Math.ffloor(Sys.time());
		return to;
	}
}
typedef CorpusResult = {name:String, status:String, detail:String}
