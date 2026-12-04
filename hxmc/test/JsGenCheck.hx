import Harness.*;
import sys.FileSystem;
import sys.io.File;

using StringTools;

// hxmc's JavaScript generator (hxmc/src/hxmc/es, docs/js.md): each case of
// hxmc/test/jsgen/cases, built by the port's generator (where js.Bundle.split
// runs its initializer itself) and by hxmc's in each mode, run under node,
// prints the same; a case that splits makes a file per split.
// And -D js.mode=hot's cases (hxmc/test/jsgen/hot: versions of a program, a
// running one patched).
//   make jsgen-check (the compiler: bin/jsgen/haxe, make jsgen; the outputs
//   in bin/test/jsgen; CASES="Basic Features" for some, CASES=hot for the hot
//   cases, CASES=hot/methods for one)
class JsGenCheck {
	static final CASES = "hxmc/test/jsgen/cases";
	static final OUT = "bin/test/jsgen";
	static final HOT = "hxmc/test/jsgen/hot";
	static final TSC = "bin/test/upstream-suites/typescript-5.9.3/node_modules/.bin/tsc";
	static var failures = 0;
	static var haxe:String;

	static function check(what:String, ok:Bool, ?detail:String) {
		Sys.println((ok ? "ok    " : "FAIL  ") + what);
		if (!ok) {
			failures++;
			if (detail != null) Sys.println(tail(detail, 3000));
		}
	}

	static function build(main:String, dir:String, extra:Array<String>):{ok:Bool, out:String} {
		rmrf(dir);
		FileSystem.createDirectory(dir);
		// (-D hxmc.check.ts: TypeScript's output, `main.ts`, which node runs)
		var js = dir + (extra.contains("hxmc.check.ts") ? "/main.ts" : "/main.js");
		var c = exec([haxe, "-cp", CASES, "-cp", "hxmc/portable", "-main", main, "--js", js].concat(extra), {merge: true});
		if (c.code != 0) return {ok: false, out: c.out};
		// (ES modules for node: js.mode=modules)
		if (extra.contains("js.mode=modules")) File.saveContent(dir + "/package.json", "{\"type\": \"module\"}\n");
		// (-D hxmc.check.wrapped: run inside a function a module calls later, as a page that wraps the
		// program does: no current script, no __filename; the split files from the stack)
		if (extra.contains("hxmc.check.wrapped")) {
			var wrapped = dir + "/main-wrapped.mjs";
			File.saveContent(wrapped, "setTimeout(() => {\n" + File.getContent(js) + "\n}, 0);\n");
			js = wrapped;
		}
		var r = exec(["node", js], {merge: true});
		return {ok: r.code == 0, out: r.out};
	}

	static function rmrf(path:String) {
		if (!FileSystem.exists(path)) return;
		if (FileSystem.isDirectory(path)) {
			for (n in FileSystem.readDirectory(path)) rmrf(path + "/" + n);
			FileSystem.deleteDirectory(path);
		} else FileSystem.deleteFile(path);
	}

	// the names of the splits of a case: a file each
	static function splitsIn(src:String):Int {
		var names = new Map<String, Bool>(), re = ~/js\.Bundle\.split\("([^"]*)"/g;
		re.map(src, r -> {
			names.set(r.matched(1), true);
			return "";
		});
		return Lambda.count(names);
	}

	// the sources of a case's package (`cases/lazies` of Lazies), whose splits are the case's too
	static function caseModules(name:String):String {
		var dir = '$CASES/${name.toLowerCase()}';
		if (!FileSystem.exists(dir) || !FileSystem.isDirectory(dir)) return "";
		var b = new StringBuf();
		for (f in FileSystem.readDirectory(dir)) if (StringTools.endsWith(f, ".hx")) b.add(File.getContent('$dir/$f'));
		return b.toString();
	}

	static function main() {
		haxe = Sys.getEnv("HXMC_JSGEN");
		if (haxe == null || haxe == "") haxe = "bin/jsgen/haxe";
		if (Sys.getEnv("HAXE_STD_PATH") == null) Sys.putEnv("HAXE_STD_PATH", FileSystem.fullPath("haxe/upstream/std"));
		var only = Sys.args();
		var names = [for (f in FileSystem.readDirectory(CASES)) if (f.endsWith(".hx")) f.substr(0, f.length - 3)];
		names.sort(Reflect.compare);
		for (name in names) {
			if (only.length > 0 && !only.contains(name)) continue;
			var src = File.getContent('$CASES/$name.hx');
			var plain = build(name, '$OUT/$name/plain', []);
			check('$name: plain', plain.ok, plain.out);
			if (!plain.ok) continue;
			// (no `require` in an ES module: the wrapped run is one; no `import` in a function)
			var wrappable = src.indexOf("@:jsRequire") < 0 && src.indexOf("@:js.import") < 0;
			for (v in [{tag: "es", args: ["-D", "js.mode=bundled"]}, {tag: "es-es5", args: ["-D", "js.mode=bundled", "-D", "js-es=5"]},
				{tag: "es-min", args: ["-D", "js.mode=bundled", "-D", "js.minify"]},
				{tag: "es-fields", args: ["-D", "js.mode=bundled", "-D", "js.minify", "-D", "js.minify.fields"]},
				{tag: "es-aside", args: ["-D", "js.mode=bundled", "-D", "js.minify=aside", "-D", "js.chunk.hash_length=5"]},
				{tag: "es-debug", args: ["-D", "js.mode=bundled", "--debug"]},
				{tag: "es-fields-debug", args: ["-D", "js.mode=bundled", "-D", "js.minify", "-D", "js.minify.fields", "--debug"]},
				{tag: "es-wrapped", args: ["-D", "js.mode=bundled", "-D", "hxmc.check.wrapped"]},
				{tag: "es-modules", args: ["-D", "js.mode=modules"]}, {tag: "es-modules-debug", args: ["-D", "js.mode=modules", "--debug"]},
				{tag: "es-full", args: ["-D", "js.mode=bundled", "--dce", "full"]}, {tag: "es-modules-full", args: ["-D", "js.mode=modules", "--dce", "full"]},
				{tag: "es-dts", args: ["-D", "js.mode=bundled", "-D", "js.dts"]},
				{tag: "es-modules-ts", args: ["-D", "js.mode=modules", "-D", "hxmc.check.ts"]}
			]) {
				if (v.tag == "es-wrapped" && !wrappable) continue;
				// (-D js.dts: where the case says what its declarations have)
				if (v.tag == "es-dts" && src.indexOf("// dts has: ") < 0) continue;
				// (TypeScript: where the case says what TypeScript checks of it)
				if (v.tag == "es-modules-ts" && src.indexOf("// ts: ") < 0) continue;
				var dir = '$OUT/$name/${v.tag}';
				var r = build(name, dir, v.args);
				check('$name: ${v.tag} runs', r.ok, r.out);
				if (!r.ok) continue;
				check('$name: ${v.tag} prints as plain', r.out == plain.out, "plain:\n" + plain.out + "\n" + v.tag + ":\n" + r.out);
				var files = [for (f in FileSystem.readDirectory(dir)) if (~/_[0-9a-f]{8}\.js$/.match(f) || (v.tag == "es-aside" && ~/_[0-9a-f]{5}\.js$/.match(f))) f];
				// (es-modules: a split imports the modules it needs, no file of its own)
				var want = v.tag.startsWith("es-modules") ? 0 : splitsIn(src + caseModules(name));
				check('$name: ${v.tag} has ${want} split files', files.length == want, files.join(" "));
				// (TypeScript's output: tsc on it and on `check.ts`, the case's `// ts: <line>`s, which `// @ts-expect-error` lines
				// say what it rejects)
				if (v.tag == "es-modules-ts") {
					var lines = [], re = ~/^\/\/ ts: (.*)$/gm, pos = 0;
					while (re.matchSub(src, pos)) {
						lines.push(re.matched(1));
						var m = re.matchedPos();
						pos = m.pos + m.len;
					}
					File.saveContent(dir + "/check.ts", lines.join("\n") + "\n");
					// (what the case says its module has, or lacks: `// ts output has: [<file>.ts: ]<text>`, in <case>.ts but
					// where it names another)
					var re = ~/^\/\/ ts output (has|lacks): (?:([A-Za-z0-9_\/]+\.ts): )?(.*)$/gm;
					pos = 0;
					while (re.matchSub(src, pos)) {
						var file = dir + "/" + (re.matched(2) ?? name + ".ts"), code = FileSystem.exists(file) ? File.getContent(file) : "";
						check('$name: ${v.tag} ' + re.matched(1) + " `" + re.matched(3) + "`", (code.indexOf(re.matched(3)) >= 0) == (re.matched(1) == "has"), code);
						var m = re.matchedPos();
						pos = m.pos + m.len;
					}
					// (as the upstream suites': strict but for null checks)
					File.saveContent(dir + "/tsconfig.json", '{"compilerOptions": {"target": "es2022", "module": "nodenext", "moduleResolution": "nodenext", "strict": true, '
						+ '"strictNullChecks": false, "noEmit": true, "allowImportingTsExtensions": true, "erasableSyntaxOnly": true, "skipLibCheck": true, '
						+ '"lib": ["es2022", "dom"], "types": []}}');
					var tsc = Sys.getEnv("HXMC_TSC");
					if (tsc == null && FileSystem.exists(TSC)) tsc = FileSystem.fullPath(TSC);
					if (tsc != null) {
						var t = exec([tsc, "-p", dir], {merge: true});
						check('$name: ${v.tag} checks with tsc', t.code == 0, t.out);
					}
				}
				// (-D js.dts: what the case says the declarations have, or lack; TypeScript reads them, with tsc: HXMC_TSC, else the
				// upstream suites')
				if (v.tag == "es-dts") {
					var re = ~/^\/\/ dts (has|lacks): (.*)$/gm, pos = 0, dts = FileSystem.exists(dir + "/main.d.ts") ? File.getContent(dir + "/main.d.ts") : "";
					while (re.matchSub(src, pos)) {
						check('$name: ${v.tag} ' + re.matched(1) + " `" + re.matched(2) + "`", (dts.indexOf(re.matched(2)) >= 0) == (re.matched(1) == "has"), dts);
						var m = re.matchedPos();
						pos = m.pos + m.len;
					}
					var tsc = Sys.getEnv("HXMC_TSC");
					if (tsc == null && FileSystem.exists(TSC)) tsc = TSC;
					if (tsc != null) {
						var t = exec([tsc, "--noEmit", "--strict", dir + "/main.d.ts"], {merge: true});
						check('$name: ${v.tag} main.d.ts checks', t.code == 0, t.out);
					}
				}
				// (what the case says its output has, or lacks: `// output has: <text>`, `// output lacks: <text>`, in the plain es
				// output's main.js; `// modules output has: <text>` in the es-modules entry, main.js)
				if (v.tag == "es" || v.tag == "es-modules") {
					var re = v.tag == "es" ? ~/^\/\/ output (has|lacks): (.*)$/gm : ~/^\/\/ modules output (has|lacks): (.*)$/gm;
					var pos = 0, code = File.getContent(dir + "/main.js");
					while (re.matchSub(src, pos)) {
						var has = re.matched(1) == "has";
						check('$name: ${v.tag} ' + re.matched(1) + " `" + re.matched(2) + "`", (code.indexOf(re.matched(2)) >= 0) == has);
						var m = re.matchedPos();
						pos = m.pos + m.len;
					}
				}
				if (v.tag == "es-aside") {
					// (beside them the minified program, main.min.js, with split files of its own)
					var mins = [for (f in FileSystem.readDirectory(dir)) if (~/_[0-9a-f]{5}\.min\.js$/.match(f)) f];
					check('$name: ${v.tag} has ${want} minified split files', mins.length == want, mins.join(" "));
					var m = exec(["node", dir + "/main.min.js"], {merge: true});
					check('$name: ${v.tag} main.min.js prints as plain', m.code == 0 && m.out == plain.out, m.out);
				}
				if (v.tag.endsWith("-debug")) {
					check('$name: ${v.tag} maps main.js', FileSystem.exists(dir + "/main.js.map") && File.getContent(dir + "/main.js").indexOf("//# sourceMappingURL=main.js.map") >= 0);
					var maps = [for (f in files) if (FileSystem.exists(dir + "/" + f + ".map") && File.getContent(dir + "/" + f).indexOf("//# sourceMappingURL=" + f + ".map") >= 0) f];
					check('$name: ${v.tag} maps every split file', maps.length == files.length, maps.join(" "));
				}
			}
		}
		// (es-modules: an output named as a module's file but for case, `basic.js` of Basic's `Basic.js`, which one file
		// is where file names are case-insensitive: an error, at the module's class)
		if (only.length == 0 || only.contains("Basic")) {
			var dir = '$OUT/Basic/es-modules-case';
			rmrf(dir);
			FileSystem.createDirectory(dir);
			var c = exec([haxe, "-cp", CASES, "-cp", "hxmc/portable", "-main", "Basic", "--js", dir + "/basic.js", "-D", "js.mode=modules"], {merge: true});
			check("Basic: es-modules to basic.js fails, at Basic", c.code != 0 && c.out.indexOf("Basic.hx:3: characters 7-12") >= 0
				&& c.out.indexOf("but for case") >= 0, c.out);
			// (an output named .ts: modules, without -D js.mode; not bundled)
			var c = exec([haxe, "-cp", CASES, "-cp", "hxmc/portable", "-main", "Basic", "--js", dir + "/ts/main.ts"], {merge: true});
			check("Basic: an output named .ts is modules", c.code == 0 && FileSystem.exists(dir + "/ts/Basic.ts"), c.out);
			var c = exec([haxe, "-cp", CASES, "-cp", "hxmc/portable", "-main", "Basic", "--js", dir + "/ts-bundled/main.ts", "-D", "js.mode=bundled"], {merge: true});
			check("Basic: an output named .ts, bundled, fails", c.code != 0 && c.out.indexOf("js.mode=bundled: an output named .ts") >= 0, c.out);
		}
		// (-D js.mode=hot: each case of hot/, through its versions in one process, prints what it expects: hot/run.mjs)
		for (name in FileSystem.readDirectory(HOT)) {
			var dir = '$HOT/$name';
			if (!FileSystem.isDirectory(dir) || (only.length > 0 && !only.contains("hot") && !only.contains("hot/" + name))) continue;
			var out = new StringBuf(), i = 0;
			for (steps in File.getContent('$dir/steps').trim().split("\n")) {
				var r = exec(["node", '$HOT/run.mjs', haxe, dir, '$OUT/hot/$name/${i++}', "hxmc/portable"].concat(steps.trim().split(" ")), {merge: true});
				out.add(r.out);
			}
			var want = File.getContent('$dir/expected.txt');
			check('hot/$name: prints expected.txt', out.toString() == want, "expected:\n" + want + "\nprinted:\n" + out);
		}
		// (hot: es-modules's JavaScript only, an error with TypeScript's output)
		if (only.length == 0 || only.contains("hot")) {
			var dir = '$OUT/hot/ts';
			rmrf(dir);
			FileSystem.createDirectory(dir);
			var c = exec([haxe, "-cp", '$HOT/methods/v1', "-cp", '$HOT/methods/common', "-cp", "hxmc/portable", "-main", "Main", "--js", dir + "/index.ts",
				"-D", "js.mode=hot"], {merge: true});
			check("hot: with an output named .ts fails", c.code != 0 && c.out.indexOf("js.mode=hot: not with an output named .ts") >= 0, c.out);
		}
		Sys.println(failures == 0 ? "all passed" : '$failures failed');
		Sys.exit(failures == 0 ? 0 : 1);
	}
}
