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

// TypeScript's output (es-modules, an output named `.ts`, docs/js.md): what the generator does beyond JavaScript's. The
// files' types as the printer asks for them (Ts), what Haxe's code declares implicitly (its classes' variables, abstract
// methods), the casts past what TypeScript checks and Haxe does not, the declarations beside the files (the externs', the
// abstracts' types). Its files are ModuleWriter's.
class TsWriter extends ModuleWriter {
	// a binding of its own, which TypeScript narrows `x[index]` by, imported from the runtime; the files that use it
	final indexSym = new Sym(SLocal, "index");
	public final indexFiles = new Map<Int, Bool>();
	// Haxe's `EnumValue`, the base of an enum's values' types, imported from the runtime as a type
	public final enumValueType = new Sym(SLocal, "EnumValue");

	// an enum value's index's key, in the file being lowered (Generator.current)
	override public function index():Ex {
		rtUsed.set("index", true);
		rtFiles.set(current, true);
		indexFiles.set(current, true);
		return ex(EId(indexSym));
	}

	override public function enumIndex():Null<Sym> return indexSym;

	// a printer's types, as file f names them (`names`: what it names, which the file then imports)
	override function preparePrinter(p:Printer, f:OutFile, names:TypeNames) {
		p.types = newTs(f, names);
		super.preparePrinter(p, f, names);
	}

	// file f's types (`names`: what it names)
	function newTs(f:OutFile, names:TypeNames):Ts return new Ts(t -> typeRef(f, names, t), () -> enumValueRef(names), this.props);

	// (code names it: TypeNames.enumValue, which its file's imports take)
	public function enumValueRef(names:TypeNames):String {
		names.enumValue = true;
		return enumValueType.name;
	}

	// std's externs of what TypeScript's lib declares alike (es2022), by name
	// (not the buffers: a view's `buffer` is TypeScript's `ArrayBufferLike`, which Haxe's ArrayBuffer would not take)
	static final TS_LIB = ["Int8Array", "Uint8Array", "Uint8ClampedArray", "Int16Array", "Uint16Array",
		"Int32Array", "Uint32Array", "Float32Array", "Float64Array", "BigInt64Array", "BigUint64Array"];

	// a type's name in file f (null: none, `any`), imported as a type where it is another's (`names`)
	public function typeRef(f:OutFile, names:TypeNames, t:ModuleType):Null<String> {
		switch t {
			// (a module's export, @:jsRequire's, @:js.import's: imported, as a type where nothing runs it; but a property of
			// one, which code reads off the import, and all of a module's, a namespace)
			case TClassDecl(c) if (isRequire(c)):
				var r = requires.get(dot(c.clPath));
				if (r.whole || (r.path != null && r.path.indexOf(".") >= 0)) return null;
				names.needs.set(r.sym, -1);
				return r.sym.name;
			case TClassDecl(c) if (hasClassFlag(c, CExtern)):
				// (an extern of a class the program has, by its @:native path: that class)
				var item = byPath.get(dot(c.clPath));
				if (item != null) return typeName(f, names, item.sym, item.file);
				// (std's extern of a class TypeScript's lib declares: that one)
				var p = Genjs.getGeneratedClassPath(c);
				// (over an ArrayBuffer, as Haxe has it: TypeScript's (5.7) are generic, `ArrayBufferLike` by default, which a `Blob` does not take)
				return p.pack.length == 0 && TS_LIB.contains(p.name) && StringTools.startsWith(dot(c.clModule.mPath), "js.lib.") ? p.name + "<ArrayBuffer>" : null;
			case TAbstractDecl({aPath: {pack: [], name: "EnumValue"}}):
				return enumValueRef(names);
			// (an abstract: its type, its module's, imported as a type where it is another's)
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

	// a binding's name as a type in file f: as the file has it (its own, imported as a value, aliased), else imported as a
	// type; by its module (`import("../a/B.ts").B`) where the file has the name or another export does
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

	// the names of its own bindings, apart from the program's
	override public function ownNames(pick:(Sym, String) -> Void) {
		pick(indexSym, "index$");
		pick(enumValueType, "EnumValue$");
	}

	// (the runtime's, which a split's code uses: imported by the caller too)
	override public function splitDone(split:Int, caller:Int) if (indexFiles.exists(split)) indexFiles.set(caller, true);

	// what file f imports of the runtime beside `$hx`
	override function runtimeImports(f:OutFile, names:Array<String>, as:(Sym, String) -> String) {
		if (indexFiles.exists(f.id)) names.push(as(indexSym, "index"));
		if (f.names.enumValue) names.push((names.length == 0 ? "" : "type ") + as(enumValueType, "EnumValue"));
	}

	// a function of any arguments, returning anything: one of several signatures (@:overload), a constructor in two steps
	// (filters.ES6Ctors: `_hx_constructor` and the constructor that calls it, which a subclass calls without its arguments)
	override public function method(f:TClassField, l:Fn) if (f.cfOverloads.length > 0 || Meta.has(Meta.Overload, f.cfMeta) || f.cfName == "_hx_constructor") widen(l);

	override public function constructor(c:TClass, l:Fn) if (Lambda.exists(c.clFields, x -> x.cfName == "_hx_constructor")) widen(l);

	static function widen(l:Fn) {
		for (p in l.params) p.type = TDynamic(null);
		if (l.ret != null) l.ret = TDynamic(null);
		l.optFrom = 0;
	}

	// an abstract's method: its `this` taken as the abstract, as its callers have it, its code's the underlying type, as
	// Haxe has it (`m(self: A) { let this1: V = (self as any); ... }`)
	override public function staticMethod(c:TClass, f:TClassField, l:Fn) {
		var a = switch c.clKind {
			case KAbstractImpl(a): a;
			case _: return;
		}
		// (a generic abstract's: its type parameters, a function's own, which its implementation's statics name)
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

	// a class's variables, declared; its abstract methods
	override public function declarations(c:TClass, member:(Member, ?TClassField) -> Void) for (f in c.clFields) switch f.cfKind {
		case Var(_) if (isPhysicalField(f)):
			member(prot(f, readonly(f, MDeclare(fieldKey(f.cfName, ins(c)), f.cfType, false))), f);
		case Method(_) if (f.cfExpr == null && hasClassFlag(c, CAbstract)):
			member(prot(f, MAbstract(fieldKey(f.cfName, ins(c)), f.cfType, f.cfParams)));
		case _:
	}

	// a static variable of no value in the class, declared, as Haxe has it
	override public function staticDeclaration(c:TClass, f:TClassField):Null<Member>
		return prot(f, readonly(f, MDeclare(fieldKey(f.cfName, sns(c)), f.cfType, true)));

	// a class's static assigned from outside it: past `protected` and `readonly`, its value lowered as code outside the
	// class (past `protected` too)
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

	// an enum abstract's values, constants of their own types (Casts.enumConstEx), by name
	override public function enumConsts(a:TAbstract, c:TClass, name:String):Map<String, Ex> {
		var consts = new Map<String, Ex>();
		for (f in c.clStatics) {
			var v = Casts.enumConst(f);
			if (v != null) consts.set(f.cfName, Casts.enumConstEx(a, v, name, f.cfName));
		}
		return consts;
	}

	// a class with a static of an ancestor's name, which Haxe lets differ and TypeScript's class checks as its own
	public static function staticClash(c:TClass):Bool {
		var s = c.clSuper;
		while (s != null) {
			for (f in c.clStatics) if (s.cls.clStatics.exists(f.cfName)) return true;
			s = s.cls.clSuper;
		}
		return false;
	}

	// a file's abstracts' types, first in it
	override public function fileTypes(file:OutFile, body:Array<St>) {
		var types = abstractTypesOf(file);
		for (i in 0...types.length) body.insert(i, types[i]);
	}

	// (TypeScript) a file's abstracts' types: `declare const $brand: unique symbol;` and `export type A<T> = ...;` each
	// (Casts: `A(V) from V to V` V; `A(V) to V` V and the brand; `A(V) from V` the brand or V; `A(V)` the brand; other
	// `from` types' values too; an enum abstract its values' literals), the brand of the abstract's path
	function abstractTypesOf(file:OutFile):Array<St> {
		var out:Array<St> = [];
		var ts = newTs(file, file.names);
		var branded = false;
		for (a => x in abstractTypes) if (x.file == file.id) {
			var d = abstractDecl(a, x.sym.name, (t, scope) -> {
				ts.scope = scope;
				ts.type(t);
			}, ps -> ts.params(ps), "$brand");
			if (d.branded) branded = true;
			if (d.values != null) out.push(st(SRaw("declare " + d.values)));
			// (an implementation that stays a class: of its namespace, `A.Self`, which TypeScript merges with it)
			out.push(st(SRaw(abstractClasses.exists(a) ? "export declare namespace " + x.sym.name + " { type Self" + d.decl + " }" : "export type " + x.sym.name + d.decl)));
		}
		if (branded) out.unshift(st(SRaw("declare const $brand: unique symbol;")));
		return out;
	}

	// (TypeScript) the runtime's type: its symbols unique (a class's computed keys), the base of enums' values (exported:
	// the files that name it import it), `declareEnum`'s; the rest `any`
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

	// the runtime's module: unchecked, its type declared, a split's file by its name and the runtime's own extension (`.ts`
	// as it is, `.js` compiled), the index's key as TypeScript narrows by it
	override function runtimeModule(source:String):String {
		var index = rtUsed.exists("index");
		if (source == "") source = "const $hx = {};\n";
		source = source.replace("new URL($hx.files[name] + \".js\", ", "new URL($hx.files[name] + import.meta.url.slice(import.meta.url.lastIndexOf(\".\")), ");
		return "// @ts-nocheck\n" + RUNTIME_TYPES + "export " + source.replace("const $hx = {", "const $hx: typeof Hx & { [k: string]: any } = {")
			+ (index ? "export const index: typeof Hx.index = $hx.index;\n" : "");
	}

	// whether an extern is a global (not a module's export: @:jsRequire's)
	function globalExtern(c:TClass):Bool return !isRequire(c);

	// _externs.d.ts: the externs the program names by a global path (`React`, `a.b.C`), declared from the externs
	// themselves (Dts), global (a namespace per package), but the std's, whose TypeScript's library has (its own
	// declarations); a path several externs have is `any`, one of `window`'s a property of the Window interface;
	// the program's types they name by their modules (`import("./pack/A.ts").A`)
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
		// (a class's static of the name of a namespace other externs are in (`chrome.cast`'s `media`): the namespace)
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
		// (what the included files and externs' `__init__`s declare at their top level: made global)
		var raw = includeGlobals();
		for (c in externInits) for (n in rawGlobals(externInitCode.get(c))) if (!raw.contains(n)) raw.push(n);
		raw.sort(Reflect.compare);
		for (n in raw) b.add("declare var " + n + ": any;\n");
		sys.io.File.saveContent(Path.join([dir, "_externs.d.ts"]), b.toString());
	}
}
