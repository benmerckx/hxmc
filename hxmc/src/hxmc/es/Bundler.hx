package hxmc.es;

import generators.Gctx;
import haxe.io.Path;
import core.TType;
import core.TFunctions.*;
import hxmc.es.Es;
import hxmc.es.Options;
import hxmc.es.Generator;
import hxmc.es.StaticsPlacement;
import hxmc.es.Dts;

using StringTools;

// The writer for -D js.mode=bundled: one main file plus one file per js.Bundle.split. See docs/js.md.
//
// The main file works both as a classic script and as a module, so its code sits in a block to keep it off
// the global scope. Split files are modules that read the bindings they need from `$hx.scope` and add the
// ones later files need.
class Bundler extends Generator {
	public final bundled:Bundling;

	public static function fileName(name:String):String {
		var b = new StringBuf();
		for (i in 0...name.length) {
			var c = StringTools.fastCodeAt(name, i);
			b.addChar(if ((c >= "a".code && c <= "z".code) || (c >= "A".code && c <= "Z".code) || (c >= "0".code && c <= "9".code) || c == "-".code || c == "_".code) c else "_".code);
		}
		var s = b.toString();
		return s == "" ? "split" : s;
	}

	public function new(com:Gctx, options:Options, bundled:Bundling) {
		this.bundled = bundled;
		super(com, options);
	}

	function newPlacement():StaticsPlacement return new BundledPlacement(this);

	// Everything shares one scope, so type names must avoid locals and the globals the runtime uses
	// (tsc-haxe has a type named `Symbol`).
	static final RUNTIME_GLOBALS = ["Symbol", "Object", "Array", "Function", "Map", "URL"];

	override function reserveNames(taken:Map<String, Bool>) {
		for (k in localNames.keys()) taken.set(k, true);
		for (k in RUNTIME_GLOBALS) taken.set(k, true);
	}

	override function splitsInline():Bool return false;

	override function splitInits(unit:(Int, Lowering->Void)->Void) {
		for (f in files) if (isSplit(f)) unit(f.id, u -> for (s in f.chunk.splits) {
			var lower = u.lower();
			var fn:TFunc = {
				tfArgs: haxe.ds.Vector.fromArrayCopy([for (v in s.captures) {variable: v, defaultValue: (null : TExpr)}]),
				tfType: s.fn.tfType,
				tfExpr: s.fn.tfExpr
			};
			lower.prepare(s.fn.tfExpr);
			f.inits[s.index] = lower.func(fn, true, s.call.epos);
			u.done(lower);
		});
	}

	function itemFile(t:ModuleType, m:ModuleDef):Int {
		if (!splits.hasSplits()) return 0;
		var info = splits.info(t);
		return info != null && info.chunk != null ? info.chunk.id : 0;
	}

	function layoutNames(taken:Map<String, Bool>, named:Map<Int, Bool>, pick:(Sym, String, Map<String, Bool>) -> Void) {
		for (s in typeOnly) pick(s, s.hint + "$", taken);
		for (item in items) if (!named.exists(item.index)) pick(item.sym, core.Path.flatPath(tPath(item.t)), taken);
		for (k => s in moduleFields) pick(s, k.split(".").join("_"), taken);
	}

	function writeFiles() {
		var dir = Path.directory(this.com.file);
		if (dir != "") sys.FileSystem.createDirectory(dir);
		var files = this.files;
		var written = new Map<String, Bool>();
		// js.minify=aside writes both a plain and a .min.js build.
		var passes = bundled.minify == Aside ? [false, true] : [bundled.minify == On];
		timed("fields", prepareFieldNames);
		for (min in passes) {
			var suffix = min && bundled.minify == Aside ? ".min.js" : ".js";
			if (min) timed("shorten", shorten);
			tight = min;
			splitImports.nameSplitKeys();
			// `current` must be set while assembling so cross-file uses are recorded against the right file.
			var docs = [];
			timed("assemble", () -> {
				docs = [for (f in files) {
					current = f.id;
					this.body(f);
				}];
				current = 0;
			});
			newMaps();
			var decls:Array<String> = [];
			timed("print", () -> decls = printAll(docs));
			var exported = [for (f in files) f.id => new Map<Sym, Bool>()];
			for (f in files) for (s => from in f.needs) {
				// Requires live in the main file.
				var home = from < 0 ? 0 : from;
				if (home != f.id) exported.get(home).set(s, true);
			}
			var bodies = [for (f in files) decls[f.id] + tail(f, exported.get(f.id))];
			// Splits are written first because their file names hash their code and the main file lists them.
			var splitFiles = [for (f in files) if (isSplit(f)) f];
			var codes = [for (f in splitFiles) splitFile(f, bodies[f.id])];
			var saved:Array<Array<String>> = [for (_ in splitFiles) null];
			timed("splits", () -> parallel([for (i in 0...splitFiles.length) i], i -> {
				var f = splitFiles[i], r = finish(codes[i], f.smap);
				f.file = fileName(f.chunk.name) + "_" + haxe.crypto.Md5.encode(r.code).substr(0, bundled.hashLength) + suffix;
				var w = [f.file];
				saveFinished(Path.join([dir, f.file]), r, w);
				saved[i] = w;
			}));
			for (w in saved) for (n in w) written.set(n, true);
			timed("main", () -> {
				var main = mainFile(bodies[0]);
				save(suffix == ".js" ? this.com.file : Path.withoutExtension(this.com.file) + suffix, main, files[0].smap);
			});
		}
		if (bundled.dts) writeDts(items, props, header(), Path.withoutExtension(this.com.file) + ".d.ts");
		if (splits.hasSplits()) prune(dir, written);
	}

	function mainFile(body:String):String {
		var out = new StringBuf();
		out.add(header());
		// @:js.import makes the output an ES module, as in Genjs. Imports must come first.
		for (r in requires) if (r.esm) {
			var from = " from " + Printer.quote(r.module) + ";\n";
			out.add(r.whole ? "import * as " + r.sym.name + from : r.path == "default" ? "import " + r.sym.name + from
				: "import { " + (r.path == r.sym.name ? r.path : r.path + " as " + r.sym.name) + " }" + from);
		}
		// The directive must precede the included files, or a classic script would ignore it.
		out.add("\"use strict\";\n");
		for (f in this.com.includeFiles) if (f.position == "top") out.add(sys.io.File.getBytes(f.file).toString() + "\n;\n");
		out.add("{\n");
		for (f in this.com.includeFiles) if (f.position != "top") out.add(sys.io.File.getBytes(f.file).toString() + "\n;\n");
		for (r in requires) if (!r.esm) {
			var req = "require(" + Printer.quote(r.module) + ")" + (r.path == null ? "" : "." + r.path);
			out.add("const " + r.sym.name + " = " + req + ";\n");
		}
		if (splits.hasSplits()) {
			rtUsed.set("load", true);
			rtUsed.set("scope", true);
		}
		var byPath = this.byPath;
		var hasStringRec = byPath.exists("js.Boot") && byPath.get("js.Boot").cls.clStatics.exists("__string_rec");
		// `base` is where split files are loaded from: js.chunk.base, or the main file's own URL.
		var values = new Map<String, String>();
		if (splits.hasSplits()) {
			values.set("files", splitImports.splitTable(f -> f.file));
			var base = bundled.chunkBase;
			if (base == null)
				base = "typeof document != \"undefined\" && document.currentScript && document.currentScript.src || typeof __filename != \"undefined\" && require(\"url\").pathToFileURL(__filename).href || (/(?:https?|file):\\/\\/[^\\s)]*?(?=:\\d+:\\d+)/.exec(new Error().stack) || [\"\"])[0]";
			values.set("base", base);
		}
		if (hasStringRec) values.set("EnumValue", enumValueClass(byPath.get("js.Boot").sym.name));
		var rtSource = runtime.source(rtUsed, n -> {
			var i = byPath.get(n);
			i == null ? null : i.sym.name;
		}, values, runtimeField, tight);
		out.add(rtSource);
		if (rtSource != "") out.add("\n");
		out.add(body);
		out.add("}\n");
		return out.toString();
	}

	// The default export takes `$hx`, defines the split's types and returns its initializers.
	function splitFile(f:OutFile, body:String):String {
		var out = new StringBuf();
		out.add(header());
		var params:Array<Prop> = [];
		var names = [for (s in f.needs.keys()) s];
		names.sort((a, b) -> Reflect.compare(a.name, b.name));
		for (s in names) params.push({key: KName(s.name), value: ex(EId(s))});
		out.add("export default ($hx) => {\n");
		var p = printer(f);
		if (params.length > 0) p.statement(st(SVar(VConst, [{name: new Sym(SLocal, "{ " + [for (s in names) s.name].join(", ") + " }"), init: rt("scope")}])));
		out.add(p.toString());
		out.add(body);
		var inits = printer(f);
		inits.statement(st(SReturn(ex(EArray([for (fn in f.inits) ex(EFn(fn))])))));
		out.add(inits.toString());
		out.add("};\n");
		return out.toString();
	}

	function tail(file:OutFile, exported:Map<Sym, Bool>):String {
		var body = printer(file);
		if (exported.iterator().hasNext()) {
			var syms = [for (s in exported.keys()) s];
			syms.sort((a, b) -> Reflect.compare(a.name, b.name));
			body.statement(st(SExpr(ex(ECall(ex(EMember(ex(EId(global("Object"))), "assign")),
				[rt("scope"), ex(EObject([for (s in syms) ({key: KName(s.name), value: ex(EId(s))} : Prop)]))])))));
		}
		if (file.id == 0) body.statements(mainCode);
		return body.toString();
	}

	// ------------------------------------------------------------------ minified names

	var fieldsFinished = false;

	// Runs after lowering, once all field uses are known.
	function prepareFieldNames() {
		if (fieldNames == null || fieldsFinished) return;
		fieldsFinished = true;
		var o = bundled.fieldNames;
		fieldsDebug = o.debug;
		fieldNames.finish();
		if (o.report != null) Sys.println(fieldNames.report(o.report.names));
	}

	// Minified names. Top-level names go shortest-first to the most used. Then each scope's locals restart from
	// the shortest names, skipping the top-level names that scope uses. Names that untyped code mentions are kept
	// and never reused, and globals are avoided.
	function shorten() {
		prepareFieldNames();
		var avoid = new Map<String, Bool>();
		for (k in RESERVED.keys()) avoid.set(k, true);
		for (k in globals.keys()) avoid.set(k, true);
		for (k in rawWords.keys()) avoid.set(k, true);
		avoid.set("$hx", true);
		inline function keep(s:Sym) return rawWords.exists(s.name);
		var tops:Array<Sym> = [for (r in requires) r.sym];
		for (item in items) tops.push(item.sym);
		for (s in moduleFields) tops.push(s);
		inline function count(s:Sym) return useCount.exists(s) ? useCount.get(s) : 0;
		tops.sort((a, b) -> count(b) - count(a));
		var top = new Map<String, Bool>();
		for (s in tops) if (keep(s)) top.set(s.name, true);
		var n = 0;
		for (s in tops) if (!keep(s)) {
			var name;
			do name = shortName(n++) while (avoid.exists(name) || top.exists(name));
			s.name = name;
			top.set(name, true);
		}
		// Scopes that share a local are merged and named together.
		var groups = new Map<Int, {locals:Array<Sym>, uses:Map<Sym, Bool>}>();
		for (i in 0...scopes.length) {
			var root = find(i);
			var g = groups.get(root);
			if (g == null) groups.set(root, g = {locals: [], uses: new Map()});
			for (s in scopes[i].locals) g.locals.push(s);
			for (s in scopes[i].uses.keys()) g.uses.set(s, true);
		}
		for (scope in groups) {
			var taken = new Map<String, Bool>();
			for (s in scope.uses.keys()) taken.set(s.name, true);
			for (s in scope.locals) if (keep(s)) taken.set(s.name, true);
			var i = 0;
			for (s in scope.locals) if (!keep(s)) {
				var name;
				do name = shortName(i++) while (avoid.exists(name) || taken.exists(name));
				s.name = name;
				taken.set(name, true);
			}
		}
	}

	// The scope of the field being lowered (see Generator.replay).
	var scope:Null<{locals:Array<Sym>, uses:Map<Sym, Bool>}> = null;
	final scopes:Array<{locals:Array<Sym>, uses:Map<Sym, Bool>}> = [];
	final useCount = new Map<Sym, Int>();

	final symScope = new Map<Sym, Int>();
	final scopeParent:Array<Int> = [];

	function find(i:Int):Int {
		while (scopeParent[i] != i) i = scopeParent[i] = scopeParent[scopeParent[i]];
		return i;
	}

	override function used(s:Sym) {
		useCount.set(s, (useCount.exists(s) ? useCount.get(s) : 0) + 1);
		if (scope != null) scope.uses.set(s, true);
	}

	override function enterScope() {
		scope = {locals: [], uses: new Map()};
		scopeParent.push(scopes.length);
		scopes.push(scope);
	}

	override function declare(s:Sym) {
		if (scope == null) return;
		var cur = scopes.length - 1;
		var owner = symScope.get(s);
		if (owner == null) {
			symScope.set(s, cur);
			scope.locals.push(s);
		} else {
			var a = find(owner), b = find(cur);
			if (a != b) scopeParent[a] = b;
		}
	}

	static final FIRST = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_$";
	static final REST = FIRST + "0123456789";

	public static function shortName(i:Int):String {
		var s = FIRST.charAt(i % FIRST.length);
		i = Std.int(i / FIRST.length);
		while (i > 0) {
			i--;
			s += REST.charAt(i % REST.length);
			i = Std.int(i / REST.length);
		}
		return s;
	}
}
