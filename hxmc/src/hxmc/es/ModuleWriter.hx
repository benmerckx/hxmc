package hxmc.es;

import hxmc.es.Options;
import hxmc.es.StaticsPlacement;
import core.Message.WarningCode;
import generators.Genjs;

// The modules output: one ES module per Haxe module, a runtime module (`_hx.js`), and an entry file that runs the main
// code. See docs/js.md for the layout.
class ModuleWriter extends Generator {
	public final order:ModuleOrder;
	final moduleFiles = new Map<String, Int>();
	// The order ES finishes running the files, as simulated by ModuleOrder.
	public final finished = new Map<Int, Int>();
	// `__init__`s that cannot run in their own module. The entry runs them instead.
	final lateInits:Array<St> = [];

	public function new(com:Gctx, options:Options) {
		super(com, options);
		order = new ModuleOrder(this);
		this.files[0].path = Path.withoutDirectory(this.com.file);
	}

	public function runsBefore(a:Int, b:Int):Bool {
		var x = finished.get(a), y = finished.get(b);
		return x != null && y != null && x < y;
	}

	override function place() {
		super.place();
		lowerLateInits();
	}

	function lowerLateInits() {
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

	override function exp(s:St):St return st(SExport(s));

	override function collect() {
		super.collect();
		order.entryClash();
		order.breakCycles();
	}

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

	// Interfaces have no runtime value, so a file of only interfaces defines nothing.
	override function hasValue(f:OutFile):Bool {
		if (barrelMembers.exists(f.id)) return true;
		for (item in f.items) switch item.t {
			case TClassDecl(c) if (hasClassFlag(c, CInterface) && !runtimeInterfaces):
			case _: return true;
		}
		// Enum abstracts have a values object.
		for (a in enumObjects) if (abstractTypes.get(a).file == f.id) return true;
		return false;
	}

	// Some import cycles contain a class whose super class is in another file of the cycle. No import order can then
	// run every super class first. For example, `Ast` defines `NodeDefault`, which classes in `AstGenerated` and `Flow`
	// extend, and `Ast` imports both back.
	// The files of such a cycle import each other through a barrel file `_cycle<n>`. It re-exports them with super
	// classes first.
	public final barrelOf = new Map<Int, Int>();
	public final barrelMembers = new Map<Int, Array<Int>>();

	// Replaces imports of cycle members with their barrel.
	public function barrelDeps(f:OutFile, deps:Array<Int>):Array<Int> {
		var out = [];
		for (d in deps) {
			var b = barrelOf.get(d);
			var to = b == null || barrelMembers.exists(f.id) ? d : b;
			if (to != f.id && !out.contains(to)) out.push(to);
		}
		return out;
	}

	// The import path of `to`, relative to `from`'s directory.
	public static function rel(from:String, to:String):String {
		var a = Path.directory(from).split("/").filter(s -> s != ""), b = to.split("/");
		var i = 0;
		while (i < a.length && i < b.length - 1 && a[i] == b[i]) i++;
		var up = [for (_ in i...a.length) ".."];
		var r = up.concat(b.slice(i)).join("/");
		return up.length == 0 && !r.startsWith("../") ? "./" + r : r;
	}

	var RUNTIME(get, never):String;

	inline function get_RUNTIME() return "_hx" + ext;

	static inline final INCLUDE = "_hx_include.js";

	// A rough scan: only declarations at the start of a line count.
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

	public function includeGlobals():Array<String> {
		var names = [];
		for (f in this.com.includeFiles) topLevelNames(sys.io.File.getContent(f.file), names);
		return names;
	}

	// Top-level declarations in a script are global, but in a module they are local. Untyped `__init__` code may rely on
	// them being global, so we copy them to `globalThis`.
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

	override function globalized(init:Array<St>):Array<St> {
		return [for (n in rawGlobals(init)) st(SRaw((typed ? "(globalThis as any)." : "globalThis.") + n + " = " + n + ";"))];
	}

	// Every dependency is imported, even with nothing to name, because import order is run order.
	function imports(f:OutFile, path:String):String {
		var b = new StringBuf();
		function as(s:Sym, n:String) return s.name == n ? n : n + " as " + s.name;
		var rtNames = rtFiles.exists(f.id) ? ["$hx"] : [];
		runtimeImports(f, rtNames, as);
		if (rtNames.length > 0)
			b.add("import " + (rtFiles.exists(f.id) ? "" : "type ") + "{ " + rtNames.join(", ") + " } from " + Printer.quote(rel(path, RUNTIME)) + ";\n");
		if (barrelMembers.exists(f.id)) {
			// A barrel re-exports its members in run order.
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
		fileImports(b, f, path);
		// @:jsRequire and @:js.import modules. A CommonJS module's `module.exports` is its default export. Relative paths
		// are relative to the main output file, as in Genjs's single file.
		for (r in requires) {
			var type = requireKind(f, r.sym);
			if (type == null) continue;
			var mod = r.module.startsWith("./") || r.module.startsWith("../") ? rel(path, Path.normalize(r.module)) : r.module;
			var from = " from " + Printer.quote(mod) + ";\n";
			if (r.path == null || r.path == "default") b.add("import " + type + (r.whole ? "* as " : "") + r.sym.name + from) else {
				var parts = r.path.split(".");
				var first = parts.shift();
				if (parts.length == 0) b.add("import " + type + "{ " + (first == r.sym.name ? first : first + " as " + r.sym.name) + " }" + from) else {
					b.add("import { " + first + " as " + r.sym.name + "$" + first + " }" + from);
					b.add("const " + r.sym.name + " = " + r.sym.name + "$" + first + "." + parts.join(".") + ";\n");
				}
			}
		}
		return b.toString();
	}

	// how f imports the module bound to s: "" for its values, null if it does not
	function requireKind(f:OutFile, s:Sym):Null<String> return f.needs.exists(s) ? "" : null;

	// the program's files f imports, in run order
	function fileImports(b:StringBuf, f:OutFile, path:String) {
		for (d in f.deps) {
			var syms = [for (s => from in f.needs) if (from == d || (barrelMembers.exists(d) && barrelOf.get(from) == d)) s];
			syms.sort((a, b) -> Reflect.compare(a.name, b.name));
			var names = [for (s in syms) f.alias.exists(s) ? s.name + " as " + f.alias.get(s) : s.name];
			var target = Printer.quote(rel(path, this.files[d].path));
			b.add(names.length == 0 ? "import " + target + ";\n" : "import { " + names.join(", ") + " } from " + target + ";\n");
		}
	}

	// ------------------------------------------------------------------ @:expose

	// The entry file exports what @:expose names, under the last part of its path, so that a package's API is the entry's
	// exports: a class or module-level field from its file (`export { Circle } from "./lib/Circle.js"`), a static's value
	// (`field`) once the program has loaded (`export const version = Circle.version;`, as Genjs exposes it). Nothing goes
	// on the global object.
	final entryExports:Array<{name:String, sym:Sym, file:Int, pos:Pos, field:Null<TClassField>}> = [];

	function entryExport(path:String, sym:Sym, file:Int, pos:Pos, ?field:TClassField) {
		var name = path.substr(path.lastIndexOf(".") + 1);
		for (e in entryExports) if (e.name == name) {
			// (hot reload assembles a changed file again)
			if (e.sym == sym && e.field == field) return;
			com.warning(WGenerator, [], "@:expose: " + name + " is also exported here", e.pos);
			Error.abort("@:expose: the entry file already exports " + name, pos);
		}
		entryExports.push({name: name, sym: sym, file: file, pos: pos, field: field});
	}

	override function expose(body:Array<St>, later:Array<St>, c:TClass, item:Item) {
		Genjs.processExpose(c.clMeta, () -> item.path, s -> entryExport(s, item.sym, item.file, c.clPos));
		for (f in c.clStatics) Genjs.processExpose(f.cfMeta, () -> item.path + "." + f.cfName, s -> {
			if (item.file != 0) files[0].needs.set(item.sym, item.file);
			entryExport(s, item.sym, item.file, f.cfPos, f);
		});
	}

	override function exposeModuleField(body:Array<St>, exposed:Array<St>, item:Item, m:ModuleDef, f:TClassField, late:Bool)
		Genjs.processExpose(f.cfMeta, () -> dot(m.mPath) + "." + f.cfName, s -> entryExport(s, moduleField(m, f), item.file, f.cfPos));

	function entryExportLines(entry:String):String {
		var b = new StringBuf();
		// (the entry file exports its own items already, so one under its own name needs no line)
		for (e in entryExports) if (e.field == null && !(e.file == 0 && e.sym.name == e.name)) {
			var names = e.sym.name == e.name ? e.name : e.sym.name + " as " + e.name;
			b.add(e.file == 0 ? "export { " + names + " };\n" : "export { " + names + " } from " + Printer.quote(rel(entry, files[e.file].path)) + ";\n");
		}
		return b.toString();
	}

	// `export const version = Circle.version;`, or `const version$1 = ...; export { version$1 as version };` where the
	// entry has the name already
	function exposedStatics(taken:Map<String, Bool>):Array<St> {
		var out:Array<St> = [];
		for (e in entryExports) if (e.field != null) {
			var local = e.name, i = 1;
			while (taken.exists(local)) local = e.name + "$" + i++;
			taken.set(local, true);
			var s = new Sym(SLocal, local);
			s.type = e.field.cfType;
			var decl = st(SVar(VConst, [{name: s, init: Lower.member(typed ? ex(EAs(ex(EId(e.sym)))) : ex(EId(e.sym)), e.field.cfName)}]));
			if (local == e.name) out.push(st(SExport(decl))) else {
				out.push(decl);
				out.push(st(SRaw("export { " + local + " as " + e.name + " };")));
			}
		}
		return out;
	}

	// ------------------------------------------------------------------ layout hooks

	// A split's call site loads the modules its code needs.
	override function preparePrinter(p:Printer, f:OutFile, part:Bool) p.splitImport = id -> splitImports.splitImport(f.id, id);

	override function declared(file:OutFile, item:Item, pieces:Array<St>, decl:Null<ClassDecl>, object:Null<Array<Prop>>, enumArgs:Null<Array<Ex>>) {}

	override function writtenClass(item:Item, cls:ClassDecl):ClassDecl return cls;

	override function beforeModuleFields(item:Item, c:TClass, deferredStatics:Array<St>) {}

	// ------------------------------------------------------------------ TsWriter overrides these

	function runtimeImports(f:OutFile, names:Array<String>, as:(Sym, String) -> String) {}

	function runtimeModule(source:String):String return "export " + source;

	function writeExterns(dir:String) {}

	// A static that cannot be initialized when its module runs. It is initialized on first access instead:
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

	// An abstract without an implementation class still needs a type for TypeScript, and an enum abstract needs its
	// values object.
	override function noImpl(t:ModuleType, a:TAbstract) {
		if (!Casts.branded(a)) return;
		var values = Casts.enumValues(a) != null;
		if (typed || values) {
			var s = new Sym(SType(t), a.aPath.name);
			typeOnly.push(s);
			abstractTypes.set(a, {sym: s, file: moduleFile(a.aModule.mPath)});
			if (values) enumObjects.push(a);
		}
	}

	// ------------------------------------------------------------------ names

	// Names taken in every file: reserved words, globals, words in untyped code, the runtime's names.
	var nameBase:Null<Map<String, Bool>> = null;

	// Each declaration only has to avoid the names in its own file. `named` holds items Genjs already named because
	// untyped code uses them.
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

	// Renames imports that clash with a file's own names (`import { A as A$1 }`). Also records each file's taken names,
	// which type-only imports found later while printing must avoid.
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
			// Splits have no file of their own, so their code lands in this file and its imports must not clash either.
			var seen = [for (s in imported) s => true];
			for (g in this.files) if (g.path == null && g.id != f.id) for (s => from in g.needs) if (from > 0 && from != f.id && !seen.exists(s)) {
				seen.set(s, true);
				imported.push(s);
			}
			imported.sort((a, b) -> Reflect.compare(a.name, b.name));
			for (s in imported) {
				// Keep the original name if untyped code uses it.
				var n = s.name, i = 1;
				while (used.exists(n) && !(n == s.name && rawWords.exists(n) && !localsOf(f.id).exists(n) && !ownNames.exists(n)))
					n = s.name + "$" + (i++);
				used.set(n, true);
				if (n != s.name) f.alias.set(s, n);
			}
			f.taken = used;
		}
	}

	// How many files export each name. A type-only import whose name is exported more than once is written as
	// `import("./a/B.ts").B`.
	public var exportCount:Null<Map<String, Int>> = null;

	// ------------------------------------------------------------------ the output

	function writeFiles() {
		var dir = Path.directory(this.com.file);
		if (dir != "") sys.FileSystem.createDirectory(dir);
		var docs = assemble();
		aliases();
		newMaps();
		writeOutput(dir, printAll(docs));
	}

	// Runs before `aliases`, so names are not settled yet.
	function assemble():Array<Array<St>> {
		splitImports.nameSplitKeys();
		var docs = [for (f in this.files) {
			current = f.id;
			body(f);
		}];
		current = 0;
		return docs;
	}

	function runtimeValues():Map<String, String> return new Map();

	function writeOutput(dir:String, decls:Array<String>) {
		var files = this.files, rtUsed = rtUsed, byPath = byPath;
		// Printing can find more dependencies, such as interfaces in class heads.
		for (f in files) for (s => from in f.needs) if (from >= 0 && from != f.id && !f.deps.contains(from) && hasValue(files[from])) f.deps.push(from);
		for (f in files) if (!barrelMembers.exists(f.id)) f.deps = barrelDeps(f, f.deps);
		// Types the runtime refers to (like `{js.Boot}`) are registered by their modules in `$hx.types`.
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
		// EnumValue's toString uses js.Boot.__string_rec, so js.Boot must be registered too.
		if (hasStringRec) {
			var boot = byPath.get("js.Boot");
			registered.set(boot.index, true);
			rtFiles.set(boot.file, true);
			rtUsed.set("types", true);
		}
		// Generate the runtime again, now that `types` may be used.
		if (hasStringRec) rtValues.set("EnumValue", enumValueClass("$hx.types." + byPath.get("js.Boot").sym.name));
		rtSource = runtime.source(rtUsed, n -> {
			var item = byPath.get(n);
			item == null ? null : "$hx.types." + item.sym.name;
		}, rtValues, runtimeField, tight);
		var written = new Map<String, Bool>();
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
		var rt = new StringBuf();
		rt.add(header());
		rt.add(runtimeModule(rtSource));
		sys.io.File.saveContent(Path.join([dir, RUNTIME]), rt.toString());
		writeExterns(dir);
		// Included files go into one module that the entry imports before anything else.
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
			// Make their top-level names global, as they would be in a script.
			for (n in includeGlobals()) code.add("globalThis." + n + " = " + n + ";\n");
			sys.io.File.saveContent(Path.join([dir, INCLUDE]), code.toString());
			b.add("import " + Printer.quote("./" + INCLUDE) + ";\n");
		}
		b.add(imports(files[0], entry));
		b.add(entryExportLines(entry));
		b.add("\n");
		b.add(decls[0]);
		for (item in files[0].items) if (registered.exists(item.index)) b.add("$hx.types." + item.sym.name + " = " + item.sym.name + ";\n");
		var p = printer(files[0]);
		p.statements(lateInits);
		p.statements(exposedStatics(files[0].taken ?? []));
		p.statements(mainCode);
		b.add(p.toString());
		save(this.com.file, b.toString(), files[0].smap);
		if (splits.hasSplits()) prune(dir, written);
	}
}
