package hxmc.es;

import hxmc.es.Options;
import generators.Gctx;
import haxe.io.Path;
import core.Globals;
import core.TType;
import core.TFunctions.*;
import hxmc.es.Es;
import hxmc.es.Generator;
import hxmc.es.StaticsPlacement;

using StringTools;

// The modules output (-D hxmc.js=es-modules): an ES module per Haxe module, of its path (`pack/A.js`), which imports what
// it uses of the others; the runtime's module (`_hx.js`); the entry, the main module's file (com.file), which runs the
// `__init__`s its module cannot (StaticsPlacement) and the main code. A split's code is where it is called, the modules it
// needs loaded there (`import()`, SplitImports). The files' order is the order ES runs them in (ModuleOrder).
class ModuleWriter extends Generator {
	// the files' order (ModuleOrder)
	public final order:ModuleOrder;
	final moduleFiles = new Map<String, Int>();
	// the order in which the files run, simulated (ModuleOrder)
	public final finished = new Map<Int, Int>();
	// the `__init__`s the entry runs (ModulePlacement, lowerLateInits)
	final lateInits:Array<St> = [];

	public function new(com:Gctx, options:Options) {
		super(com, options);
		order = new ModuleOrder(this);
		// (the entry is the main module's file, when they have one path)
		this.files[0].path = Path.withoutDirectory(this.com.file);
	}

	// whether file a has run when file b runs (the order simulated: ModuleOrder)
	public function runsBefore(a:Int, b:Int):Bool {
		var x = finished.get(a), y = finished.get(b);
		return x != null && y != null && x < y;
	}

	// the `__init__`s that cannot run as their module does (ModulePlacement), lowered as the entry's code
	override function lowerLateInits() {
		for (item in items) if (item.initLate) {
			current = 0;
			var init = item.cls.clInit.cfExpr;
			lateInits.push(st(SComment(item.path + ".__init__")));
			for (s in initStatements(lowerNow(lower -> {
				lower.prepare(init);
				lower.statements(init);
			}, true)))
				lateInits.push(s);
		}
		current = 0;
	}

	function newPlacement():StaticsPlacement return new ModulePlacement(this);

	function itemFile(t:ModuleType, m:ModuleDef):Int return moduleFile(m.mPath);

	override function orderFiles() order.order();

	// (after the types are collected: the entry's clash with a module, the cycles of super classes, the abstracts' types)
	override function collected() {
		order.entryClash();
		order.breakCycles();
		collectAbstracts();
	}

	// the file of a Haxe module
	public function moduleFile(p:GlobalTypePath):Int {
		var k = dot(p);
		var i = moduleFiles.get(k);
		if (i == null) {
			if (p.pack.concat([p.name + ext]).join("/") == this.files[0].path) {
				moduleFiles.set(k, 0);
				return 0;
			}
			i = this.files.length;
			var f = new OutFile(i, null);
			f.path = p.pack.concat([p.name + ext]).join("/");
			this.files.push(f);
			moduleFiles.set(k, i);
		}
		return i;
	}

	// whether a file defines anything (an interface without a value does not)
	override function hasValue(f:OutFile):Bool {
		if (barrelMembers.exists(f.id)) return true;
		for (item in f.items) switch item.t {
			case TClassDecl(c) if (hasClassFlag(c, CInterface) && !runtimeInterfaces):
			case _: return true;
		}
		// (an enum abstract's values' object)
		for (a in enumObjects) if (abstractTypes.get(a).file == f.id) return true;
		return false;
	}

	// a cycle of files where one's class extends another's (`Ast`'s `NodeDefault`, extended by classes of `AstGenerated`
	// and `Flow`, which `Ast` imports back) that no order of ES imports runs every super class first in, as whichever file
	// starts first starts the others while it has not run (late: the files that ran too early). Its files import each other
	// through a file of their own instead, `_cycle<n>`, which re-exports them in the order their classes extend each other
	// (super classes first): every file imports the cycle's, and what its own code runs at load time is all that runs then.
	public final barrelOf = new Map<Int, Int>();
	public final barrelMembers = new Map<Int, Array<Int>>();

	// the files f imports, the cycles' files through their cycle's file
	public function barrelDeps(f:OutFile, deps:Array<Int>):Array<Int> {
		var out = [];
		for (d in deps) {
			var b = barrelOf.get(d);
			var to = b == null || barrelMembers.exists(f.id) ? d : b;
			if (to != f.id && !out.contains(to)) out.push(to);
		}
		return out;
	}

	// the path of `to` relative to `from`'s directory, for an import
	public static function rel(from:String, to:String):String {
		var a = Path.directory(from).split("/").filter(s -> s != ""), b = to.split("/");
		var i = 0;
		while (i < a.length && i < b.length - 1 && a[i] == b[i]) i++;
		var up = [for (_ in i...a.length) ".."];
		var r = up.concat(b.slice(i)).join("/");
		return up.length == 0 ? "./" + r : r;
	}

	var RUNTIME(get, never):String;

	inline function get_RUNTIME() return "_hx" + ext;

	static inline final INCLUDE = "_hx_include.js";

	// the names code declares at its top level (a line's start: `var x = …`, `function f() {…}`, `class C {}`)
	static function topLevelNames(code:String, names:Array<String>):Array<String> {
		var re = ~/^(?:var|let|const|function|class)\s+([A-Za-z_$][A-Za-z0-9_$]*)/gm;
		var pos = 0;
		while (re.matchSub(code, pos)) {
			if (!names.contains(re.matched(1))) names.push(re.matched(1));
			var m = re.matchedPos();
			pos = m.pos + m.len;
		}
		return names;
	}

	// what the included files declare at their top level
	public function includeGlobals():Array<String> {
		var names = [];
		for (f in this.com.includeFiles) topLevelNames(sys.io.File.getContent(f.file), names);
		return names;
	}

	// the names untyped code of an extern's `__init__` declares at its top level (`var x = …`, `function f() {…}`), which
	// a module keeps to itself: Genjs's script makes them global
	public function rawGlobals(init:Array<St>):Array<String> {
		var names = [];
		for (s in init) {
			var code = switch s.def {
				case SExpr({def: ERaw(parts)}): [for (p in parts) switch p {
					case RText(t): t;
					case RValue(_): "";
				}].join("");
				case SRaw(code): code;
				case _: continue;
			}
			topLevelNames(code, names);
		}
		return names;
	}

	// `globalThis.x = x` for those names
	override function globalized(init:Array<St>):Array<St> {
		return [for (n in rawGlobals(init)) st(SRaw((typed ? "(globalThis as any)." : "globalThis.") + n + " = " + n + ";"))];
	}

	// a file's imports: the runtime, then what it needs of the files it imports (in their order, all of them: the
	// order they run in), the @:jsRequire modules
	function imports(f:OutFile, path:String):String {
		var b = new StringBuf();
		function as(s:Sym, n:String) return s.name == n ? n : n + " as " + s.name;
		var rtNames = rtFiles.exists(f.id) ? ["$hx"] : [];
		runtimeImports(f, rtNames, as);
		if (rtNames.length > 0)
			b.add("import " + (rtFiles.exists(f.id) ? "" : "type ") + "{ " + rtNames.join(", ") + " } from " + Printer.quote(rel(path, RUNTIME)) + ";\n");
		if (barrelMembers.exists(f.id)) {
			// (a cycle's file: its files' bindings that others import, in the order they run)
			for (d in f.deps) {
				var syms = new Map<String, Bool>();
				for (o in this.files) for (s => from in o.needs) if (from == d && o.id != d) syms.set(s.name, true);
				var names = [for (k in syms.keys()) k];
				names.sort(Reflect.compare);
				var target = Printer.quote(rel(path, this.files[d].path));
				b.add(names.length == 0 ? "import " + target + ";\n" : "export { " + names.join(", ") + " } from " + target + ";\n");
			}
			return b.toString();
		}
		for (d in f.deps) {
			var syms = [for (s => from in f.needs) if (from == d || (barrelMembers.exists(d) && barrelOf.get(from) == d)) s];
			syms.sort((a, b) -> Reflect.compare(a.name, b.name));
			// (as another of its names where the file has that one: aliases)
			var names = [for (s in syms) f.alias.exists(s) ? s.name + " as " + f.alias.get(s) : s.name];
			var target = Printer.quote(rel(path, this.files[d].path));
			b.add(names.length == 0 ? "import " + target + ";\n" : "import { " + names.join(", ") + " } from " + target + ";\n");
		}
		// (TypeScript: the types it names only, which nothing runs)
		var typeFiles = [];
		for (s => from in f.names.needs) if (from != f.id && !f.needs.exists(s) && !typeFiles.contains(from)) typeFiles.push(from);
		typeFiles.sort((a, b) -> Reflect.compare(this.files[a].path ?? "", this.files[b].path ?? ""));
		for (d in typeFiles) {
			var names = [for (s => from in f.names.needs) if (from == d && !f.needs.exists(s)) s.name];
			names.sort(Reflect.compare);
			b.add("import type { " + names.join(", ") + " } from " + Printer.quote(rel(path, this.files[d].path)) + ";\n");
		}
		// (an ES module's exports: its default export, `"default"`; a named one, `"A"`, and its properties, `"A.B"`; all of
		// them, wholeModule. A CommonJS module's `module.exports` is its default export)
		for (r in requires) if (f.needs.exists(r.sym)) {
			var from = " from " + Printer.quote(r.module) + ";\n";
			if (r.path == null || r.path == "default") b.add("import " + (r.whole ? "* as " : "") + r.sym.name + from) else {
				var parts = r.path.split(".");
				var first = parts.shift();
				if (parts.length == 0) b.add("import { " + (first == r.sym.name ? first : first + " as " + r.sym.name) + " }" + from) else {
					b.add("import { " + first + " as " + r.sym.name + "$" + first + " }" + from);
					b.add("const " + r.sym.name + " = " + r.sym.name + "$" + first + "." + parts.join(".") + ";\n");
				}
			}
		}
		return b.toString();
	}

	// ------------------------------------------------------------------ what the files' declarations are, by the layout

	// a printer of file f's code (`names`: what a part of it names, TsWriter): a split's call loads the modules its code needs
	override function preparePrinter(p:Printer, f:OutFile, names:TypeNames) p.splitImport = id -> splitImports.splitImport(f.id, id);

	// (an item's declaration, as written in its file: `pieces`, its class, object or enum)
	override function declared(file:OutFile, item:Item, pieces:Array<St>, decl:Null<ClassDecl>, object:Null<Array<Prop>>, enumArgs:Null<Array<Ex>>) {}

	// a class's declaration as its file has it
	override function writtenClass(item:Item, cls:ClassDecl):ClassDecl return cls;

	// (a module's fields, before their declarations: what else the file has of them, `deferredStatics`)
	override function beforeModuleFields(item:Item, c:TClass, deferredStatics:Array<St>) {}

	// ------------------------------------------------------------------ what TypeScript's output adds (TsWriter): nothing here

	// what file f imports of the runtime beside `$hx`
	function runtimeImports(f:OutFile, names:Array<String>, as:(Sym, String) -> String) {}

	// the runtime's module
	function runtimeModule(source:String):String return "export " + source;

	// (after the files: what else is beside them)
	function writeExterns(dir:String) {}

	// a static its module cannot initialize as it runs: initialized when first read, its value in a #private field
	//   static #x; static #x_ready = false;
	//   static get x() { if (!C.#x_ready) { C.#x_ready = true; C.#x = <value>; } return C.#x; }
	//   static set x(v) { C.#x_ready = true; C.#x = v; }
	override function lazy(item:Item, f:TClassField, v:Ex):Array<Member> {
		var n = ~/[^A-Za-z0-9_$]/g.replace(f.cfName, "_");
		var self = ex(EId(item.sym));
		var value = ex(EPrivate(self, n)), ready = ex(EPrivate(self, n + "_ready"));
		var param = new Sym(SLocal, "value");
		param.type = f.cfType;
		return [
			MField(KPrivate(n), null, true, f.cfType),
			MField(KPrivate(n + "_ready"), ex(EBool(false)), true, null),
			MMethod(fieldKey(f.cfName, switch item.t {
				case TClassDecl(c): sns(c);
				case _: NGlobal;
			}), {
				params: [],
				rest: false,
				arrow: false,
				body: [
					st(SIf(ex(EUnary("!", ready)), [st(SExpr(ex(EAssign("=", ready, ex(EBool(true)))))), st(SExpr(ex(EAssign("=", value, v))))], null)),
					st(SReturn(value))
				]
			}, true, MkGet),
			MMethod(fieldKey(f.cfName, switch item.t {
				case TClassDecl(c): sns(c);
				case _: NGlobal;
			}), {
				params: [param],
				rest: false,
				arrow: false,
				body: [st(SExpr(ex(EAssign("=", ready, ex(EBool(true)))))), st(SExpr(ex(EAssign("=", value, ex(EId(param))))))]
			}, true, MkSet)
		];
	}

	// ------------------------------------------------------------------ abstracts
	//
	// An abstract's implementation is an object of its functions (`export const A = { f(this1, ...) {...}, ... }`), not a
	// class: its module has, beside it, the abstract as a type of its own of the same name (TypeScript: `export type A`,
	// abstractTypesOf), one import bringing both. A type of no implementation (its functions inline) is its module's still.
	// An implementation an object cannot have (#private statics, a static block: lazy statics, @:isVar's) stays a class,
	// its type `A.Self` (a namespace TypeScript merges with the class).

	function collectAbstracts() {
		for (t in this.com.types) switch t {
			case TAbstractDecl(a) if (Casts.branded(a)):
				var item = a.aImpl == null ? null : byPath.get(dot(a.aImpl.clPath));
				// (an enum abstract of no implementation, its functions inline: its values' object, of its type's name)
				var values = Casts.enumValues(a) != null;
				if (item != null) abstractTypes.set(a, {sym: item.sym, file: item.file}) else if (typed || values) {
					var s = new Sym(SType(t), a.aPath.name);
					typeOnly.push(s);
					abstractTypes.set(a, {sym: s, file: moduleFile(a.aModule.mPath)});
					if (values) enumObjects.push(a);
				}
			case _:
		}
	}

	// ------------------------------------------------------------------ names

	// the names every file has (reserved words, globals, untyped code's words, the runtime's)
	var nameBase:Null<Map<String, Bool>> = null;

	// each file's declarations named apart from what it has, its locals; another's imported by its name, as another of its
	// names where the file has that one (imports). `named`: the items named already (by Genjs's names untyped code has)
	function layoutNames(taken:Map<String, Bool>, named:Map<Int, Bool>, pick:(Sym, String, Map<String, Bool>) -> Void) {
		nameBase = [for (k => v in taken) k => v];
		var fileTaken = [for (f in this.files) [for (k => v in taken) k => v]];
		for (f in this.files) for (k in localsOf(f.id).keys()) fileTaken[f.id].set(k, true);
		for (item in items) if (!named.exists(item.index)) pick(item.sym, core.Path.flatPath(tPath(item.t)), fileTaken[item.file]);
		for (s in typeOnly) {
			var file = 0;
			for (a => x in abstractTypes) if (x.sym == s) file = x.file;
			pick(s, s.hint + "$", fileTaken[file]);
		}
		for (k => s in moduleFields) {
			var owner = moduleFieldOwner.get(k);
			pick(s, k.split(".").join("_"), owner == null ? taken : fileTaken[owner.file]);
		}
	}

	// the names a file has for the bindings it imports where its own are theirs (`import { A as A$1 }`), and the names it
	// has, which a type it imports only (TypeScript, found as it prints) may not be: aliases
	function aliases() {
		if (nameBase == null) return;
		var exported = new Map<String, Int>();
		for (f in this.files) for (item in f.items) exported.set(item.sym.name, (exported.exists(item.sym.name) ? exported.get(item.sym.name) : 0) + 1);
		for (s in typeOnly) exported.set(s.name, (exported.exists(s.name) ? exported.get(s.name) : 0) + 1);
		for (k => s in moduleFields) exported.set(s.name, (exported.exists(s.name) ? exported.get(s.name) : 0) + 1);
		exportCount = exported;
		for (f in this.files) {
			var used = [for (k => v in nameBase) k => v];
			for (k in localsOf(f.id).keys()) used.set(k, true);
			var ownNames = new Map<String, Bool>();
			for (item in f.items) {
				used.set(item.sym.name, true);
				ownNames.set(item.sym.name, true);
			}
			for (s in typeOnly) for (a => x in abstractTypes) if (x.sym == s && x.file == f.id) used.set(s.name, true);
			for (k => s in moduleFields) {
				var owner = moduleFieldOwner.get(k);
				if (owner != null && owner.file == f.id) used.set(s.name, true);
			}
			var imported = [for (s => from in f.needs) if (from >= 0 && from != f.id) s];
			// (and those a split's code takes of the modules it loads, which the file's code names: a split has no file)
			var seen = [for (s in imported) s => true];
			for (g in this.files) if (g.path == null && g.id != f.id) for (s => from in g.needs) if (from > 0 && from != f.id && !seen.exists(s)) {
				seen.set(s, true);
				imported.push(s);
			}
			imported.sort((a, b) -> Reflect.compare(a.name, b.name));
			for (s in imported) {
				// (its own name where untyped code has it: the binding the code names, Genjs's name for it)
				var n = s.name, i = 1;
				while (used.exists(n) && !(n == s.name && rawWords.exists(n) && !localsOf(f.id).exists(n) && !ownNames.exists(n)))
					n = s.name + "$" + (i++);
				used.set(n, true);
				if (n != s.name) f.alias.set(s, n);
			}
			f.taken = used;
		}
	}

	// how often a name is a binding's the files export: a type imported only, of a name another has, is named by its
	// module (`import("./a/B.ts").B`)
	public var exportCount:Null<Map<String, Int>> = null;

	// ------------------------------------------------------------------ the output

	// a module per Haxe module, the runtime, the entry (com.file)
	function writeFiles() {
		var dir = Path.directory(this.com.file);
		if (dir != "") sys.FileSystem.createDirectory(dir);
		var docs = assemble();
		aliases();
		newMaps();
		writeOutput(dir, printAll(docs));
	}

	// each file's code, assembled as the file being lowered (its names not settled yet: aliases)
	function assemble():Array<Array<St>> {
		splitImports.nameSplitKeys();
		var docs = [for (f in this.files) {
			current = f.id;
			body(f);
		}];
		current = 0;
		return docs;
	}

	// what the runtime's functions take of the build (Runtime.source's values): none
	function runtimeValues():Map<String, String> return new Map();

	// the files, printed (decls), written: the modules, the runtime, the entry
	function writeOutput(dir:String, decls:Array<String>) {
		var files = this.files, rtUsed = rtUsed, byPath = byPath;
		// (what the printing found the files use (class heads' interfaces): imported too)
		for (f in files) for (s => from in f.needs) if (from >= 0 && from != f.id && !f.deps.contains(from) && hasValue(files[from])) f.deps.push(from);
		for (f in files) if (!barrelMembers.exists(f.id)) f.deps = barrelDeps(f, f.deps);
		// (the types the runtime names) (`{js.Boot}`): registered by their modules in `$hx.types`)
		if (rtUsed.exists("load")) {
			rtUsed.remove("load");
			rtUsed.set("loadModule", true);
		}
		var registered = new Map<Int, Bool>();
		var rtValues = runtimeValues();
		var rtSource = runtime.source(rtUsed, n -> {
			var item = byPath.get(n);
			if (item == null) return null;
			registered.set(item.index, true);
			rtFiles.set(item.file, true);
			rtUsed.set("types", true);
			"$hx.types." + item.sym.name;
		}, rtValues, runtimeField, tight);
		var hasStringRec = byPath.exists("js.Boot") && byPath.get("js.Boot").cls.clStatics.exists("__string_rec");
		// (EnumValue's toString, below: js.Boot's __string_rec, registered as the runtime's `{js.Boot}`)
		if (hasStringRec) {
			var boot = byPath.get("js.Boot");
			registered.set(boot.index, true);
			rtFiles.set(boot.file, true);
			rtUsed.set("types", true);
		}
		// (again: with `types`, if registered)
		if (hasStringRec) rtValues.set("EnumValue", enumValueClass("$hx.types." + byPath.get("js.Boot").sym.name));
		rtSource = runtime.source(rtUsed, n -> {
			var item = byPath.get(n);
			item == null ? null : "$hx.types." + item.sym.name;
		}, rtValues, runtimeField, tight);
		var written = new Map<String, Bool>();
		// (the modules, in parallel)
		var head = header();
		var mods = [for (f in files) if (f.id != 0 && f.path != null && (hasValue(f) || typed)) f];
		for (f in mods) sys.FileSystem.createDirectory(Path.directory(Path.join([dir, f.path])));
		parallel(mods, f -> {
			var b = new StringBuf();
			b.add(head);
			b.add(imports(f, f.path));
			if (b.length > 0) b.add("\n");
			b.add(decls[f.id]);
			for (item in f.items) if (registered.exists(item.index)) b.add("$hx.types." + item.sym.name + " = " + item.sym.name + ";\n");
			save(Path.join([dir, f.path]), b.toString(), f.smap);
		});
		// (no files of splits: a split's code is where it is called, the modules it needs imported there: splitImport)
		// (the runtime)
		var rt = new StringBuf();
		rt.add(header());
		rt.add(runtimeModule(rtSource));
		sys.io.File.saveContent(Path.join([dir, RUNTIME]), rt.toString());
		writeExterns(dir);
		// (the entry: the included files first, as they are, a module the entry imports before anything else)
		var entry = Path.withoutDirectory(this.com.file);
		var b = new StringBuf();
		b.add(header());
		if (this.com.includeFiles.length > 0) {
			var code = new StringBuf();
			for (f in this.com.includeFiles) {
				var s = sys.io.File.getBytes(f.file).toString();
				code.add(s);
				if (!StringTools.endsWith(s, "\n")) code.add("\n");
			}
			// (what they declare at their top level, which a module keeps to itself: global, as in Genjs's script)
			for (n in includeGlobals()) code.add("globalThis." + n + " = " + n + ";\n");
			sys.io.File.saveContent(Path.join([dir, INCLUDE]), code.toString());
			b.add("import " + Printer.quote("./" + INCLUDE) + ";\n");
		}
		b.add(imports(files[0], entry));
		b.add("\n");
		b.add(decls[0]);
		for (item in files[0].items) if (registered.exists(item.index)) b.add("$hx.types." + item.sym.name + " = " + item.sym.name + ";\n");
		var p = printer(files[0]);
		p.statements(lateInits);
		p.statements(mainCode);
		b.add(p.toString());
		save(this.com.file, b.toString(), files[0].smap);
		if (splits.hasSplits()) prune(dir, written);
	}
}
