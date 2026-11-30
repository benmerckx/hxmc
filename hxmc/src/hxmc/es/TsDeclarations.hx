package hxmc.es;

import haxe.io.Path;
import core.Globals;
import core.Globals.*;
import core.Ast;
import core.TType;
import core.TFunctions.*;
import core.Meta;
import core.Error;
import core.Texpr;
import generators.Gctx;
import generators.Genjs;
import hxmc.es.Splits;
import hxmc.es.Es;
import hxmc.es.Es.EsTools.*;
import hxmc.es.Chunk;

using StringTools;

// (TypeScript) the declarations beside the code: the externs' (`_externs.d.ts`), the bundle's (-D dts), the abstracts' types
@:access(hxmc.es.Chunk)
class TsDeclarations {
	final chunk:Chunk;

	public function new(chunk:Chunk) {
		this.chunk = chunk;
	}

	// _externs.d.ts: the externs the program names by a global path (`React`, `a.b.C`), declared from the externs
	// themselves (Dts), global (a namespace per package), but the std's, whose TypeScript's library has (its own
	// declarations); a path several externs have is `any`, one of `window`'s a property of the Window interface;
	// the program's types they name by their modules (`import("./pack/A.ts").A`)
	public function externDeclarations(dir:String) {
		var globals = new Map<TClass, String>();
		for (t in chunk.com.types) switch t {
			case TClassDecl(c) if (hasClassFlag(c, CExtern) && c.clKind.match(KNormal | KGeneric) && !chunk.isRequire(c) && !chunk.byPath.exists(Chunk.dot(c.clPath))):
				if (chunk.stdExtern(c)) continue;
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
			var item = chunk.byPath.get(Chunk.dot(tPath(t)));
			if (item == null || chunk.files[item.file].path == null) return null;
			return "import(" + Printer.quote("./" + chunk.files[item.file].path) + ")." + item.sym.name;
		}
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
			if (parts.length == 0) Dts.classDecl(b, k.c, ref, "declare ", n, "", skip);
			else {
				b.add("declare namespace " + parts.join(".") + " {\n");
				Dts.classDecl(b, k.c, ref, "", n, "\t", skip);
				b.add("}\n");
			}
		}
		shared.sort(Reflect.compare);
		for (p in shared) {
			var parts = p.split("."), n = parts.pop();
			b.add(parts.length == 0 ? "declare var " + n + ": any;\n" : "declare namespace " + parts.join(".") + " {\n\tvar " + n + ": any;\n}\n");
		}
		var props = new Map<String, Bool>();
		for (t in chunk.com.types) switch t {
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
		var raw = chunk.includeGlobals();
		for (c in chunk.externInits) for (n in chunk.rawGlobals(chunk.externInitCode.get(c))) if (!raw.contains(n)) raw.push(n);
		raw.sort(Reflect.compare);
		for (n in raw) b.add("declare var " + n + ": any;\n");
		sys.io.File.saveContent(Path.join([dir, "_externs.d.ts"]), b.toString());
	}


	// `<output>.d.ts`: what @:expose puts on the global object, declared (global, a namespace per path): a class, its
	// public API (and its ancestors' that are not exposed themselves), a static function, a static variable (its value
	// when it is exposed); the types they name by the paths they are exposed at, the others `any`
	public function writeDts() {
		var exposedAt = new haxe.ds.ObjectMap<TClass, String>();
		var entries:Array<{path:String, c:TClass, f:Null<TClassField>}> = [];
		for (item in chunk.items) switch item.t {
			case TClassDecl(c) if (Chunk.fieldsModule(c) == null && !hasClassFlag(c, CInterface)):
				Genjs.processExpose(c.clMeta, () -> item.path, s -> {
					if (!exposedAt.exists(c)) exposedAt.set(c, s);
					entries.push({path: s, c: c, f: null});
				});
				for (f in c.clStatics) Genjs.processExpose(f.cfMeta, () -> item.path + "." + f.cfName, s -> entries.push({path: s, c: c, f: f}));
			case _:
		}
		// (an abstract: its type, under HxTypes, at its path; the abstracts it names too)
		var abstracts:Array<TAbstract> = [], wanted = new haxe.ds.ObjectMap<TAbstract, Bool>();
		function ref(t:ModuleType):Null<String> return switch t {
			case TClassDecl(c) if (exposedAt.exists(c)): exposedAt.get(c);
			case TAbstractDecl(a) if (Casts.branded(a)):
				if (!wanted.exists(a)) {
					wanted.set(a, true);
					abstracts.push(a);
				}
				"HxTypes." + Chunk.dot(a.aPath);
			case _: null;
		}
		var b = new StringBuf();
		b.add(chunk.header());
		for (e in entries) {
			var parts = e.path.split("."), n = parts.pop();
			if (!Lambda.foreach(parts.concat([n]), s -> validIdent(s) && !RESERVED.exists(s))) {
				b.add("// " + e.path + ": not a path TypeScript declares\n");
				continue;
			}
			var inNs = parts.length > 0, indent = inNs ? "\t" : "", head = inNs ? "" : "declare ";
			if (inNs) b.add("declare namespace " + parts.join(".") + " {\n");
			if (e.f == null) Dts.classDecl(b, e.c, ref, head, n, indent, null, chunk.props, true);
			else switch [e.f.cfKind, follow(e.f.cfType)] {
				case [Method(_), TFun(s)]:
					var scope = [for (p in e.f.cfParams) p.ttpName];
					b.add(indent + head + "function " + n + Dts.typeParams(e.f.cfParams, ref, scope) + "(" + Dts.args(s, ref, scope) + "): "
						+ Dts.type(s.ret, ref, scope) + ";\n");
				case _:
					b.add(indent + head + (hasClassFieldFlag(e.f, CfFinal) ? "const " : "let ") + n + ": " + Dts.type(e.f.cfType, ref, []) + ";\n");
			}
			if (inNs) b.add("}\n");
		}
		// (the abstracts: types only, of the brand `HxTypes.brand`)
		var i = 0, branded = false, types = new StringBuf();
		while (i < abstracts.length) {
			var a = abstracts[i++];
			var d = abstractDecl(a, a.aPath.name, (t, scope) -> Dts.type(t, ref, scope), ps -> Dts.typeParams(ps, ref, [for (p in ps) p.ttpName]), "HxTypes.brand");
			if (d.branded) branded = true;
			var parts = a.aPath.pack.copy();
			types.add("declare namespace HxTypes" + [for (p in parts) "." + p].join("") + " {\n" + (d.values == null ? "" : "\t" + d.values + "\n") + "\ttype " + a.aPath.name + d.decl + "\n}\n");
		}
		if (branded) b.add("declare namespace HxTypes {\n\tconst brand: unique symbol;\n}\n");
		b.add(types.toString());
		sys.io.File.saveContent(Path.withoutExtension(chunk.com.file) + ".d.ts", b.toString());
	}

	// (TypeScript) a file's abstracts' types: `declare const $brand: unique symbol;` and `export type A<T> = ...;` each
	// (Casts: `A(V) from V to V` V; `A(V) to V` V and the brand; `A(V) from V` the brand or V; `A(V)` the brand; other
	// `from` types' values too; an enum abstract its values' literals), the brand of the abstract's path
	public function abstractTypesOf(file:OutFile):Array<St> {
		var out:Array<St> = [];
		var ts = new Ts(t -> chunk.typeRef(file, file.names, t), () -> chunk.enumValueRef(file.names), chunk.props);
		var branded = false;
		for (a => x in chunk.abstractTypes) if (x.file == file.id) {
			var d = abstractDecl(a, x.sym.name, (t, scope) -> {
				ts.scope = scope;
				ts.type(t);
			}, ps -> ts.params(ps), "$brand");
			if (d.branded) branded = true;
			if (d.values != null) out.push(st(SRaw("declare " + d.values)));
			// (an implementation that stays a class: of its namespace, `A.Self`, which TypeScript merges with it)
			out.push(st(SRaw(chunk.abstractClasses.exists(a) ? "export declare namespace " + x.sym.name + " { type Self" + d.decl + " }" : "export type " + x.sym.name + d.decl)));
		}
		if (branded) out.unshift(st(SRaw("declare const $brand: unique symbol;")));
		return out;
	}

	// an abstract as TypeScript has it (Casts): its type parameters and what it is (`<T> = V & { ... };`), whether it is
	// branded; the brand of the abstract's path and of its underlying type, which tells `A<Int>` from `A<String>` (type: a
	// type's text, of the type parameters in scope; params: the type parameters'; brand: the brand symbol's name). An enum
	// abstract (Casts.enumRep): the union of its values' types, declared before it (`decl`'s `values`, ambient: of no code),
	// `$A` of its name (name)
	public static function abstractDecl(a:TAbstract, name:String, type:(T, Array<String>) -> String, params:TypeParams->String,
			brand:String):{decl:String, branded:Bool, values:Null<String>} {
		var scope = [for (p in a.aParams) p.ttpName];
		var v = type(a.aThis, scope);
		var to = Casts.toThis(a), from = Casts.fromThis(a), rep = Casts.enumRep(a);
		var values:Null<String> = null, parts;
		switch rep {
			case null | ELiterals:
				var lits = Casts.enumValues(a);
				var self = lits != null ? (lits.length > 1 ? "(" + lits.join(" | ") + ")" : lits[0]) : (v.indexOf("|") >= 0 || v.indexOf("=>") >= 0 ? "(" + v + ")" : v);
				var tag = "{ readonly [" + brand + "]: { readonly " + Printer.quote(Chunk.dot(a.aPath)) + ": " + v + " } }";
				parts = [if (to && from) v else if (to) self + " & " + tag else tag];
				if (from && !to) parts.push(v);
			case EEnum:
				values = "enum $" + name + " { " + [for (f in Casts.enumFields(a)) f.name + " = " + Casts.literalOf(f.c)].join(", ") + " }";
				parts = ["$" + name];
				if (from) parts.push(v);
			case ESymbols:
				values = "const $" + name + ": { " + [for (f in Casts.enumFields(a)) "readonly " + f.name + ": unique symbol;"].join(" ") + " };";
				parts = [[for (f in Casts.enumFields(a)) "typeof $" + name + "." + f.name].join(" | ")];
				if (from) parts.push(v);
		}
		// (but itself, with other type arguments (`from E<B, A>`): a type alias names itself only where TypeScript defers it)
		for (f in a.aFrom) if (!Casts.isThis(a, f) && !follow(f).match(TAbstract(_ == a => true, _))) parts.push(type(f, scope));
		return {
			decl: params(a.aParams) + " = " + [for (p in parts) parts.length > 1 && p.indexOf("=>") >= 0 ? "(" + p + ")" : p].join(" | ") + ";",
			branded: rep == null && !(to && from) || rep == ELiterals && !(to && from),
			values: values
		};
	}
}
