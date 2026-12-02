import Harness.*;
import sys.FileSystem;
import sys.io.File;

using StringTools;

// hxmc's output does not depend on the host it runs on: the tool built as a
// WebAssembly module (wasm32-wasi, run under node) must write the same bytes
// as the native tool.
//   <haxe> -cp hxmc/test -cp haxe/test --run Crosshost [--targets T,T,...] [--tool] [--shard I/N] [--wasm M] [-j N] [case ...]
// The native tool (bin/hxmc/hxmc) builds itself from source as a module
// (bin/hxmc-t/xhost/hxmc.wasm; --wasm reuses one, e.g. the stage0), then both
// build each corpus case (all when none is named) for each target (default:
// all seven, and Linux in the dynamic glibc mode: <target>-glibc) and the outputs are compared byte for byte; --tool also builds
// the tool itself both ways (for the host). --shard I/N keeps every Nth case
// from the I-th (0-based; CI's jobs), and the tool only in shard 0. Outputs
// that agree are deleted; differing ones stay in bin/hxmc-t/xhost/<target>/.
// The module's builds run in node workers, one per thread (wasi.mjs --serve:
// each build in a new instance of the module compiled once).
class Crosshost {
	static final OUT = "bin/hxmc-t/xhost";
	static final TARGETS = ["linux-x86_64", "linux-arm64", "windows-x86_64", "windows-arm64", "macos-x86_64", "macos-arm64", "wasm32-wasi",
		// the dynamic glibc mode (-D hxmc.libc=glibc)
		"linux-x86_64-glibc", "linux-arm64-glibc"];
	public static final TOOL_ARGS = ["-cp", "haxe/src", "-cp", "hxmc/src", "-main", "hxmc.Main", "-D", "disable-parallelism", "-D", "hih_no_generators"];

	static function main() {
		var a = parseArgs(Sys.args(), ["--targets", "--wasm", "-j", "--shard"]);
		var cases = a.rest;
		if (cases.length == 0) {
			cases = [for (f in FileSystem.readDirectory("hxmc/test/cases")) if (f.endsWith(".hx")) f.substr(0, f.length - 3)];
			cases.sort(compare);
		}
		var shard = 0;
		if (a.has("--shard")) {
			var p = a.get("--shard").split("/");
			var i:Null<Int> = Std.parseInt(p[0]), n:Null<Int> = p.length == 2 ? Std.parseInt(p[1]) : null;
			if (i == null || n == null || n < 1 || i < 0 || i >= n) fail("--shard I/N, 0 <= I < N: " + a.get("--shard"));
			shard = i;
			// (the cases with a C companion first: the slowest, Windows' most,
			// dealt out evenly)
			var c = [for (x in cases) if (companion(x)) x].concat([for (x in cases) if (!companion(x)) x]);
			cases = [for (k in 0...c.length) if (k % n == i) c[k]];
		}
		mkdirs(OUT);
		var t0 = now();
		var wasm = a.get("--wasm");
		if (wasm == null) {
			var b = build(null, OUT + "/hxmc.wasm", TOOL_ARGS, "wasm32-wasi");
			if (b.err != null) fail("the tool as a module: " + b.err);
			wasm = b.out;
			Sys.println('the tool as a module: ${FileSystem.stat(wasm).size} bytes, ${fixed(now() - t0)}s');
		}
		wasm = FileSystem.fullPath(wasm);
		// (the slowest first, so none is left to run alone at the end)
		var targets = a.get("--targets", TARGETS.join(",")).split(",");
		var jobs = [for (slow in [true, false]) for (t in targets) for (c in cases) if (companion(c) == slow) {target: t, name: c}];
		if (a.has("--tool") && shard == 0) jobs.unshift({target: host(), name: "TOOL"});
		var bad = 0;
		// (each job's seconds)
		parallel(jobs, a.int("-j", cpus()), j -> {
			var t = now();
			var r = compareOne(wasm, j.target, j.name);
			{ok: r.ok, detail: r.detail, seconds: now() - t};
		}, (j, r) -> {
			if (!r.ok) bad++;
			Sys.println(pad(j.target, 15) + " " + pad(j.name, 15) + " " + (r.ok ? "ok  " : "FAIL") + " " + pad(fixed(r.seconds) + "s", 7) + " " + r.detail);
		});
		for (w in idle) {
			w.stdin.close();
			w.close();
		}
		Sys.println('crosshost: ${jobs.length - bad}/${jobs.length} identical, ${Math.round(now() - t0)}s');
		Sys.exit(bad > 0 ? 1 : 0);
	}

	// a case built with a C file of its own (Corpus.nativeInputs)
	static function companion(name:String):Bool
		return FileSystem.exists('hxmc/test/cases/$name.c');

	// the workers no thread is using
	static var idle:Array<sys.io.Process> = [];
	static final idleMutex = new sys.thread.Mutex();

	// a build of the module's on a worker (one started when none is idle): its
	// exit code, its output in log (a worker that ends without an answer: -1)
	static function onWorker(wasm:String, args:Array<String>, env:Map<String, Null<String>>, log:String):Int {
		idleMutex.acquire();
		var w = idle.pop();
		idleMutex.release();
		if (w == null) {
			var cmd = nodeWasm("--serve");
			w = new sys.io.Process(cmd[0], cmd.slice(1).concat([wasm]));
		}
		var e = {};
		for (k => v in env) if (v != null) Reflect.setField(e, k, v);
		var code = try {
			w.stdin.writeString(haxe.Json.stringify({args: args, env: e, log: haxe.io.Path.isAbsolute(log) ? log : root + "/" + log}) + "\n");
			w.stdin.flush();
			Std.parseInt(w.stdout.readLine());
		} catch (_:Dynamic) null;
		if (code == null) {
			w.close();
			return -1;
		}
		idleMutex.acquire();
		idle.push(w);
		idleMutex.release();
		return code;
	}

	static function host():String {
		var m = exec(["uname", "-m"]).out.trim();
		var os = exec(["uname", "-s"]).out.trim() == "Darwin" ? "macos" : "linux";
		return os + "-" + (m == "aarch64" || m == "arm64" ? "arm64" : "x86_64");
	}

	public static function nodeWasm(arg:String):Array<String>
		return ["node", "--no-warnings", "--stack-size=65500", FileSystem.fullPath("hxmc/bootstrap/wasi.mjs"), arg];

	// (wasm: the module, built on a worker; otherwise the native tool)
	static function build(wasm:Null<String>, out:String, args:Array<String>, target:String):{out:String, err:Null<String>} {
		for (p in [out, out + ".exe"]) if (FileSystem.exists(p)) FileSystem.deleteFile(p);
		rmrf(out + ".hxmc");
		var env:Map<String, Null<String>> = [];
		// the module's own path says nothing about where the runtime objects are
		// (iOS's and Mac Catalyst's are macOS's: hxmc.Abi.rtName)
		var rt = target.startsWith("macos-catalyst-") ? "macos-" + target.substr("macos-catalyst-".length) : target.startsWith("ios-") ? "macos-arm64" : target;
		if (target != "wasm32-wasi") env["HXMC_RT_OBJ"] = FileSystem.fullPath('bin/hxmc/rt/$rt/rt.o');
		var glibc = target.endsWith("-glibc");
		var mode = glibc ? ["-D", "hxmc.target=" + target.substr(0, target.length - 6), "-D", "hxmc.libc=glibc"] : ["-D", 'hxmc.target=$target'];
		var argv = [out].concat(args).concat(["-cp", "bin/hxmc/std", "--custom-target", "hxmc"]).concat(mode);
		var r = if (wasm == null) exec(["bin/hxmc/hxmc"].concat(argv), {env: env, merge: true}) else {
			var log = out + ".log";
			var code = onWorker(wasm, argv, env, log);
			var text = readText(log);
			try FileSystem.deleteFile(log) catch (_:Dynamic) {}
			{code: code, out: text};
		}
		rmrf(out + ".hxmc");
		if (!FileSystem.exists(out) && FileSystem.exists(out + ".exe")) out += ".exe";
		if (r.code != 0 || !FileSystem.exists(out)) return {out: out, err: 'exit ${r.code}: ' + tail(r.out.trim(), 300)};
		return {out: out, err: null};
	}

	static function compareOne(wasm:String, target:String, name:String):{ok:Bool, detail:String} {
		var d = '$OUT/$target';
		mkdirs(d);
		var args = name == "TOOL" ? TOOL_ARGS : ["-cp", "hxmc/test/cases", "-main", name];
		if (name != "TOOL") {
			args = args.concat(Corpus.caseDefines("hxmc/test/cases/" + name + ".hx")).concat(Corpus.caseResources("hxmc/test/cases/" + name + ".hx"));
			if (target == "wasm32-wasi" && Corpus.wasmRejected(name) != null) return {ok: true, detail: "skipped: " + Corpus.wasmRejected(name)};
			// a case's C companions (Corpus.nativeInputs: built with zig, or skipped)
			var glibc = target.endsWith("-glibc");
			if (!glibc && Corpus.GLIBC_ONLY.exists(name)) return {ok: true, detail: "skipped: " + Corpus.GLIBC_ONLY[name]};
			if (!target.startsWith("linux") && Corpus.LINUX_ONLY.exists(name)) return {ok: true, detail: "skipped: " + Corpus.LINUX_ONLY[name]};
			if (!target.startsWith("macos") && Corpus.MACOS_ONLY.exists(name)) return {ok: true, detail: "skipped: " + Corpus.MACOS_ONLY[name]};
			if (!target.startsWith("macos") && !target.startsWith("ios") && Corpus.APPLE_ONLY.exists(name)) return {ok: true, detail: "skipped: " + Corpus.APPLE_ONLY[name]};
			if (!Corpus.uikit(target) && Corpus.UIKIT_ONLY.exists(name)) return {ok: true, detail: "skipped: " + Corpus.UIKIT_ONLY[name]};
			if (target.startsWith("windows") && Corpus.POSIX_LINKED.exists(name)) return {ok: true, detail: "skipped: " + Corpus.POSIX_LINKED[name]};
			if (!target.startsWith("windows") && Corpus.WINDOWS_ONLY.exists(name)) return {ok: true, detail: "skipped: " + Corpus.WINDOWS_ONLY[name]};
			if ((!target.startsWith("linux") || glibc) && Corpus.MUSL_ONLY.exists(name)) return {ok: true, detail: "skipped: " + Corpus.MUSL_ONLY[name]};
			var native = Corpus.nativeInputs({name: name, cps: ["hxmc/test/cases"], main: name}, glibc ? target.substr(0, target.length - 6) : target, d, glibc ? "glibc" : null);
			if (native.skip != null) return {ok: true, detail: "skipped: " + native.skip};
			if (native.links.length > 0) args = args.concat(["-D", "hxmc.link=" + native.links.join(",")]);
		}
		var n = build(null, '$d/$name-n', args, target);
		if (n.err != null) return {ok: false, detail: "native tool: " + n.err};
		var w = build(wasm, '$d/$name-w', args, target);
		if (w.err != null) return {ok: false, detail: "module: " + w.err};
		var x = File.getBytes(n.out), y = File.getBytes(w.out);
		if (x.compare(y) == 0) {
			FileSystem.deleteFile(n.out);
			FileSystem.deleteFile(w.out);
			return {ok: true, detail: '${x.length} bytes, identical'};
		}
		return {ok: false, detail: 'DIFFER: ${x.length} / ${y.length} bytes, first at offset ${firstDiff(x, y)} (${n.out}, ${w.out})'};
	}
}
