package hxmc.es;

import generators.Gctx;
import core.TType;
import core.TFunctions.*;
import core.Meta;
import generators.Genjs;
import hxmc.es.Es;
import hxmc.es.Generator;
import hxmc.es.Dts;
import haxe.io.Path;

using StringTools;

// what a file's code names as types. `needs` maps other files' bindings to their file (-1: a module import).
class TypeNames {
	public final needs = new Map<Sym, Int>();
	public var enumValue = false;

	public function new() {}

	public function addTo(n:TypeNames) {
		for (s => from in needs) n.needs.set(s, from);
		if (enumValue) n.enumValue = true;
	}
}

// The writer for TypeScript output (an output file named .ts). On top of ModuleWriter it adds type
// annotations (Ts), field declarations, casts where TypeScript is stricter than Haxe, abstract types and
// _externs.d.ts. See docs/js.md.
class TsWriter extends ModuleWriter {
	// Imported from the runtime as a `unique symbol` so TypeScript can narrow `x[index]`.
	final indexSym = new Sym(SLocal, "index");
	public final indexFiles = new Map<Int, Bool>();
	public final enumValueType = new Sym(SLocal, "EnumValue");

	override public function index():Ex {
		rtUsed.set("index", true);
		rtFiles.set(current, true);
		indexFiles.set(current, true);
		return ex(EId(indexSym));
	}

	override public function enumIndex():Null<Sym> return indexSym;

	// what each file names as types, by file id. Only filled while nothing runs in parallel (namesOf).
	final typeNames = new Map<Int, TypeNames>();

	function namesOf(f:OutFile):TypeNames {
		var n = typeNames.get(f.id);
		if (n == null) typeNames.set(f.id, n = new TypeNames());
		return n;
	}

	// the bindings f names as types, mapped to their file (-1: a module import)
	public function typeNeeds(f:OutFile):Map<Sym, Int> {
		var n = typeNames.get(f.id);
		return n == null ? [] : n.needs;
	}

	// Files used only for types get `import type`, which does not run them.
	override function fileImports(b:StringBuf, f:OutFile, path:String) {
		super.fileImports(b, f, path);
		var typeFiles = [], typeNeeds = typeNeeds(f);
		for (s => from in typeNeeds) if (from >= 0 && from != f.id && !f.needs.exists(s) && !typeFiles.contains(from)) typeFiles.push(from);
		typeFiles.sort((a, b) -> Reflect.compare(this.files[a].path ?? "", this.files[b].path ?? ""));
		for (d in typeFiles) {
			var names = [for (s => from in typeNeeds) if (from == d && !f.needs.exists(s)) s.name];
			names.sort(Reflect.compare);
			b.add("import type { " + names.join(", ") + " } from " + Printer.quote(ModuleWriter.rel(path, this.files[d].path)) + ";\n");
		}
	}

	// so do modules used only for types
	override function requireKind(f:OutFile, s:Sym):Null<String> return f.needs.exists(s) ? "" : typeNeeds(f).exists(s) ? "type " : null;

	// the names of each part being printed
	final partNames = new haxe.ds.ObjectMap<Printer, TypeNames>();

	override function preparePrinter(p:Printer, f:OutFile, part:Bool) {
		var names = part ? new TypeNames() : namesOf(f);
		if (part) partNames.set(p, names);
		p.types = newTs(f, names);
		super.preparePrinter(p, f, part);
	}

	override function printed(f:OutFile, part:Printer) {
		partNames.get(part).addTo(namesOf(f));
		partNames.remove(part);
	}

	function newTs(f:OutFile, names:TypeNames):Ts return new Ts(t -> typeRef(f, names, t), () -> enumValueRef(names), this.props);

	public function enumValueRef(names:TypeNames):String {
		names.enumValue = true;
		return enumValueType.name;
	}

	// std externs that TypeScript's es2022 lib declares the same way, so the lib type is used.
	// ArrayBuffer is left out: a view's `buffer` is `ArrayBufferLike` in TypeScript, which Haxe's ArrayBuffer does not accept.
	static final TS_LIB = ["Int8Array", "Uint8Array", "Uint8ClampedArray", "Int16Array", "Uint16Array",
		"Int32Array", "Uint32Array", "Float32Array", "Float64Array", "BigInt64Array", "BigUint64Array"];

	// Returns null for `any`.
	public function typeRef(f:OutFile, names:TypeNames, t:ModuleType):Null<String> {
		switch t {
			// A module import is used as a type, except for whole-module imports and properties read off an import.
			case TClassDecl(c) if (isRequire(c)):
				var r = requires.get(dot(c.clPath));
				if (r.whole || (r.path != null && r.path.indexOf(".") >= 0)) return null;
				names.needs.set(r.sym, -1);
				return r.sym.name;
			case TClassDecl(c) if (hasClassFlag(c, CExtern)):
				var item = byPath.get(dot(c.clPath));
				if (item != null) return typeName(f, names, item.sym, item.file);
				var p = Genjs.getGeneratedClassPath(c);
				// TypeScript 5.7 typed arrays are generic and default to `ArrayBufferLike`, which `Blob` does not accept.
				return p.pack.length == 0 && TS_LIB.contains(p.name) && StringTools.startsWith(dot(c.clModule.mPath), "js.lib.") ? p.name + "<ArrayBuffer>" : null;
			case TAbstractDecl({aPath: {pack: [], name: "EnumValue"}}):
				return enumValueRef(names);
			case TAbstractDecl(a) if (Casts.branded(a)):
				var x = abstractTypes.get(a);
				if (x == null) return null;
				return typeName(f, names, x.sym, x.file) + (abstractClasses.exists(a) ? ".Self" : "");
			case TClassDecl({clKind: KAbstractImpl(_) | KModuleFields(_)}) | TAbstractDecl(_) | TTypeDecl(_):
				return null;
			case _:
		}
		var item = byPath.get(dot(tPath(t)));
		return item == null ? null : typeName(f, names, item.sym, item.file);
	}

	// Falls back to `import("../a/B.ts").B` when the name is taken in the file or exported by more than one module.
	function typeName(f:OutFile, names:TypeNames, s:Sym, file:Int):String {
		if (file == f.id) return s.name;
		var a = f.alias.get(s);
		if (a != null) return a;
		var exportCount = this.exportCount;
		if (!f.needs.exists(s) && f.taken != null && files[file].path != null
			&& (f.taken.exists(s.name) || (exportCount != null && exportCount.exists(s.name) && exportCount.get(s.name) > 1)))
			return "import(" + Printer.quote(ModuleWriter.rel(f.path, files[file].path)) + ")." + s.name;
		names.needs.set(s, file);
		return s.name;
	}

	override public function ownNames(pick:(Sym, String) -> Void) {
		pick(indexSym, "index$");
		pick(enumValueType, "EnumValue$");
	}

	// A split's runtime imports are needed by its caller too.
	override public function splitDone(split:Int, caller:Int) if (indexFiles.exists(split)) indexFiles.set(caller, true);

	override function runtimeImports(f:OutFile, names:Array<String>, as:(Sym, String) -> String) {
		if (indexFiles.exists(f.id)) names.push(as(indexSym, "index"));
		var n = typeNames.get(f.id);
		if (n != null && n.enumValue) names.push((names.length == 0 ? "" : "type ") + as(enumValueType, "EnumValue"));
	}

	// Typed as any: overloads, and the two-step constructors from ES6Ctors, which subclasses call without arguments.
	override public function method(f:TClassField, l:Fn) if (f.cfOverloads.length > 0 || Meta.has(Meta.Overload, f.cfMeta) || f.cfName == "_hx_constructor") widen(l);

	override public function constructor(c:TClass, l:Fn) if (Lambda.exists(c.clFields, x -> x.cfName == "_hx_constructor")) widen(l);

	static function widen(l:Fn) {
		for (p in l.params) p.type = TDynamic(null);
		if (l.ret != null) l.ret = TDynamic(null);
		l.optFrom = 0;
	}

	// Callers pass the abstract type, but the body uses the underlying type:
	// `m(self: A) { let this1: V = (self as any); ... }`
	override public function staticMethod(c:TClass, f:TClassField, l:Fn) {
		var a = switch c.clKind {
			case KAbstractImpl(a): a;
			case _: return;
		}
		// The implementation's statics need the abstract's type parameters as their own.
		if (a.aParams.length > 0) {
			var own = l.tparams == null ? [] : l.tparams.toArray();
			var all = [for (p in a.aParams) if (!Lambda.exists(own, x -> x.ttpName == p.ttpName)) p].concat(own);
			l.tparams = haxe.ds.Vector.fromArrayCopy(all);
		}
		if (!hasClassFieldFlag(f, CfImpl) || hasClassFieldFlag(f, CfAbstractConstructor) || l.params.length == 0 || !Casts.branded(a)) return;
		var p0 = l.params[0];
		var self = new Sym(SLocal, p0.hint + "$");
		self.type = TAbstract(a, haxe.ds.Vector.fromArrayCopy([for (p in a.aParams) p.ttpType]));
		l.params[0] = self;
		l.body.unshift(st(SVar(VLet, [{name: p0, init: p0.type != null ? ex(EReinterpret(ex(EId(self)), p0.type)) : ex(EAs(ex(EId(self))))}])));
	}

	override public function declarations(c:TClass, member:(Member, ?TClassField) -> Void) for (f in c.clFields) switch f.cfKind {
		case Var(_) if (isPhysicalField(f)):
			member(prot(f, readonly(f, MDeclare(fieldKey(f.cfName, ins(c)), f.cfType, false))), f);
		case Method(_) if (f.cfExpr == null && hasClassFlag(c, CAbstract)):
			member(prot(f, MAbstract(fieldKey(f.cfName, ins(c)), f.cfType, f.cfParams)));
		case _:
	}

	override public function staticDeclaration(c:TClass, f:TClassField):Null<Member>
		return prot(f, readonly(f, MDeclare(fieldKey(f.cfName, sns(c)), f.cfType, true)));

	// A static initialized outside its class must get past `protected` and `readonly`.
	override public function staticAssigned(item:Item, c:TClass, f:TClassField, target:Ex, value:Ex):{target:Ex, value:Ex} {
		var self = ex(EId(item.sym));
		return {
			target: Properties.readonlyVar(f) ? Lower.field(ex(EAs(self)), f.cfName, sns(c))
				: !hasClassFieldFlag(f, CfPublic) ? ex(EFriend(self, f.cfName))
				: Lower.field(self, f.cfName, sns(c)),
			value: lowerNow(l -> {
				l.cls = null;
				l.prepare(f.cfExpr);
				l.expr(f.cfExpr);
			})
		};
	}

	override public function enumConsts(a:TAbstract, c:TClass, name:String):Map<String, Ex> {
		var consts = new Map<String, Ex>();
		for (f in c.clStatics) {
			var v = Casts.enumConst(f);
			if (v != null) consts.set(f.cfName, Casts.enumConstEx(a, v, name, f.cfName));
		}
		return consts;
	}

	// Haxe allows a static to redefine an ancestor's static with another type. TypeScript rejects that.
	public static function staticClash(c:TClass):Bool {
		var s = c.clSuper;
		while (s != null) {
			for (f in c.clStatics) if (s.cls.clStatics.exists(f.cfName)) return true;
			s = s.cls.clSuper;
		}
		return false;
	}

	override public function fileTypes(file:OutFile, body:Array<St>) {
		var types = abstractTypesOf(file);
		for (i in 0...types.length) body.insert(i, types[i]);
	}

	// `export type A<T> = ...;` for each abstract, plus `declare const $brand: unique symbol;` if any is branded.
	// Casts.hx decides the shape of each type.
	function abstractTypesOf(file:OutFile):Array<St> {
		var out:Array<St> = [];
		var ts = newTs(file, namesOf(file));
		var branded = false;
		for (a => x in abstractTypes) if (x.file == file.id && Casts.branded(a)) {
			var d = abstractDecl(a, x.sym.name, (t, scope) -> {
				ts.scope = scope;
				ts.type(t);
			}, ps -> ts.params(ps), "$brand");
			if (d.branded) branded = true;
			if (d.values != null) out.push(st(SRaw("declare " + d.values)));
			// If the implementation stays a class, the type goes in a merged namespace as `A.Self`.
			out.push(st(SRaw(abstractClasses.exists(a) ? "export declare namespace " + x.sym.name + " { type Self" + d.decl + " }" : "export type " + x.sym.name + d.decl)));
		}
		if (branded) out.unshift(st(SRaw("declare const $brand: unique symbol;")));
		return out;
	}

	// Types for the runtime. The symbols are `unique symbol` because they are used as computed keys. The rest is `any`.
	static final RUNTIME_TYPES = "declare namespace Hx {
" + [
		for (s in ["name", "interfaces", "properties", "staticProperties", "isInterface", "fields", "index", "constructs", "enumOf", "closures"])
			"\tconst " + s + ": unique symbol;\n"
	].join("") + "	interface EnumValue {
		readonly [index]: number;
		readonly [enumOf]: object;
	}
	const EnumValue: abstract new () => EnumValue;
	type EnumInit<S> = S extends abstract new (...a: infer A) => any ? (this: any, ...a: A) => void : null;
	type EnumOf<D> = { [K in keyof D]: D[K] extends abstract new (...a: any) => infer R ? R : D[K] }[keyof D];
	function declareEnum<D>(spec: { [K in keyof D]: EnumInit<D[K]> } & { [name]?: string }, meta?: any, names?: string[]): D & { [Symbol.hasInstance](v: unknown): v is EnumOf<D> };
}
export type EnumValue = Hx.EnumValue;
";

	// The runtime is not type checked. Split files are loaded with the runtime's own extension, so this works
	// both as .ts and after compiling to .js.
	override function runtimeModule(source:String):String {
		var index = rtUsed.exists("index");
		if (source == "") source = "const $hx = {};\n";
		source = source.replace("new URL($hx.files[name] + \".js\", ", "new URL($hx.files[name] + import.meta.url.slice(import.meta.url.lastIndexOf(\".\")), ");
		return "// @ts-nocheck\n" + RUNTIME_TYPES + "export " + source.replace("const $hx = {", "const $hx: typeof Hx & { [k: string]: any } = {")
			+ (index ? "export const index: typeof Hx.index = $hx.index;\n" : "");
	}

	function globalExtern(c:TClass):Bool return !isRequire(c);

	// Writes _externs.d.ts, declaring the global externs the program uses (`React`, `a.b.C`) from their Haxe
	// definitions. Std externs are skipped because TypeScript's lib has them. A path declared by several externs
	// becomes `any`. `window.x` externs become properties of the Window interface.
	override function writeExterns(dir:String) {
		var globals = new Map<TClass, String>();
		for (t in com.types) switch t {
			case TClassDecl(c) if (hasClassFlag(c, CExtern) && c.clKind.match(KNormal | KGeneric) && globalExtern(c) && !byPath.exists(dot(c.clPath))):
				if (stdExtern(c)) continue;
				var p = Genjs.getGeneratedClassPath(c);
				var parts = p.pack.concat([p.name]);
				if (parts.length > 0 && !["window", "globalThis", "self", "global"].contains(parts[0])
					&& Lambda.foreach(parts, s -> validIdent(s) && !RESERVED.exists(s))) globals.set(c, parts.join("."));
			case _:
		}
		var count = new Map<String, Int>();
		for (p in globals) count.set(p, (count.exists(p) ? count.get(p) : 0) + 1);
		var shared:Array<String> = [];
		for (c => p in [for (c => p in globals) c => p]) if (count.get(p) > 1) {
			globals.remove(c);
			if (!shared.contains(p)) shared.push(p);
		}
		function ref(t:ModuleType):Null<String> {
			switch t {
				case TClassDecl(c) if (globals.exists(c)): return globals.get(c);
				case TClassDecl({clKind: KAbstractImpl(_) | KModuleFields(_)}) | TAbstractDecl(_) | TTypeDecl(_): return null;
				case _:
			}
			var item = byPath.get(dot(tPath(t)));
			if (item == null || files[item.file].path == null) return null;
			return "import(" + Printer.quote("./" + files[item.file].path) + ")." + item.sym.name;
		}
		var dts = new Dts(ref);
		var b = new StringBuf();
		var keys = [for (c => p in globals) {c: c, p: p}];
		keys.sort((a, b) -> Reflect.compare(a.p, b.p));
		// Skip statics that collide with a namespace holding other externs, e.g. `chrome.cast.media`.
		var namespaces = new Map<String, Bool>();
		for (k in keys) {
			var parts = k.p.split(".");
			for (i in 1...parts.length) namespaces.set(parts.slice(0, i).join("."), true);
		}
		for (k in keys) {
			var parts = k.p.split("."), n = parts.pop();
			var skip = (s:String) -> namespaces.exists(k.p + "." + s);
			if (parts.length == 0) dts.classDecl(b, k.c, "declare ", n, "", skip);
			else {
				b.add("declare namespace " + parts.join(".") + " {\n");
				dts.classDecl(b, k.c, "", n, "\t", skip);
				b.add("}\n");
			}
		}
		shared.sort(Reflect.compare);
		for (p in shared) {
			var parts = p.split("."), n = parts.pop();
			b.add(parts.length == 0 ? "declare var " + n + ": any;\n" : "declare namespace " + parts.join(".") + " {\n\tvar " + n + ": any;\n}\n");
		}
		var props = new Map<String, Bool>();
		for (t in com.types) switch t {
			case TClassDecl(c) if (hasClassFlag(c, CExtern)):
				var p = Genjs.getGeneratedClassPath(c);
				var bracket = ~/^window\[["']([A-Za-z_$][A-Za-z0-9_$]*)["']\]/;
				if (bracket.match(p.pack.concat([p.name]).join("."))) props.set(bracket.matched(1), true);
				if (p.pack.length > 1 && p.pack[0] == "window" && validIdent(p.pack[1])) props.set(p.pack[1], true);
				else if (p.pack.length == 1 && p.pack[0] == "window" && validIdent(p.name)) props.set(p.name, true);
			case _:
		}
		var names = [for (k in props.keys()) k];
		names.sort(Reflect.compare);
		if (names.length > 0) b.add("interface Window {\n" + [for (n in names) "\t" + n + ": any;\n"].join("") + "}\n");
		// Top-level names declared by included files and by externs' `__init__` code.
		var raw = includeGlobals();
		for (c in externInits) for (n in rawGlobals(externInitCode.get(c))) if (!raw.contains(n)) raw.push(n);
		raw.sort(Reflect.compare);
		for (n in raw) b.add("declare var " + n + ": any;\n");
		sys.io.File.saveContent(Path.join([dir, "_externs.d.ts"]), b.toString());
	}
}
