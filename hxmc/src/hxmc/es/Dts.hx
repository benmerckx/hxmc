package hxmc.es;

import core.Globals;
import core.TType;
import core.TFunctions.*;
import generators.Genjs;

using StringTools;

// Haxe's types as TypeScript's: numbers, strings, booleans, arrays, functions, structures, `T | null` for Null<T>, the
// program's classes and enums by their names (`ref`, which notes the import a name needs; null: `any`); typedefs and
// abstracts are what they stand for; externs and what has no TypeScript counterpart are `any`. The declarations
// (TsDeclarations: `_externs.d.ts`, -D dts) and TypeScript's output (Ts) write them.
class Dts {
	final ref:ModuleType->Null<String>;
	// a structure's property as its accessor methods, which the code calls (Ts); else as the property (declarations)
	final accessors:Bool;

	public function new(ref:ModuleType->Null<String>, accessors = false) {
		this.ref = ref;
		this.accessors = accessors;
	}

	// head: before `class` (`export declare `, `declare `, `` in a namespace); name: the declared name (else ref's)
	// (props: the properties JavaScript has as accessors, which it declares as properties, not their accessor methods)
	public function classDecl(b:StringBuf, c:TClass, head = "export declare ", ?name:String, indent = "",
			?skip:String->Bool, ?props:Properties, inherit = false) {
		var n = name != null ? name : ref(TClassDecl(c));
		if (n == null) return;
		var isExtern = hasClassFlag(c, CExtern);
		var scope = [for (p in c.clParams) p.ttpName];
		var params = typeParams(c.clParams, scope);
		var iface = hasClassFlag(c, CInterface);
		b.add(indent + head + (iface ? "interface " : "class ") + n + params);
		var sup = c.clSuper != null ? ref(TClassDecl(c.clSuper.cls)) : null;
		if (sup != null) b.add(" extends " + sup + typeArgs(c.clSuper.params, scope));
		// (inherit: an ancestor of no name here, the program's own: its members the class's; an extern's are not declared)
		var inherited:Array<TClassField> = [];
		if (sup == null && inherit && !isExtern) {
			var s = c.clSuper;
			while (s != null && ref(TClassDecl(s.cls)) == null && !hasClassFlag(s.cls, CExtern)) {
				for (f in s.cls.clFields) if (!c.clFields.exists(f.cfName) && !Lambda.exists(inherited, x -> x.cfName == f.cfName)) inherited.push(f);
				s = s.cls.clSuper;
			}
		}
		var impls = [for (i in c.clImplements) {
			var r = ref(TClassDecl(i.cls));
			if (r != null) r + typeArgs(i.params, scope);
		}];
		// (a class implements its interfaces as Haxe checks them; TypeScript's checks differ, as for
		// properties: interfaces extend theirs only)
		if (impls.length > 0 && iface) b.add((sup != null ? ", " : " extends ") + impls.join(", "));
		b.add(" {\n");
		if (c.clConstructor != null && !iface) for (f in [c.clConstructor].concat(c.clConstructor.cfOverloads)) switch follow(f.cfType) {
			case TFun(s): b.add(indent + "\tconstructor(" + args(s, scope) + ");\n");
			case _:
		}
		for (f in c.clFields) member(b, f, false, scope, isExtern, indent, props);
		for (f in inherited) member(b, f, false, scope, false, indent, props);
		if (!iface) for (f in c.clStatics) if (skip == null || !skip(f.cfName)) member(b, f, true, scope, isExtern, indent, props);
		b.add(indent + "}\n");
	}

	// (an extern's: by its native name, with its overloads, but its inline methods, which JavaScript has not)
	function member(b:StringBuf, f:TClassField, isStatic:Bool, scope:Array<String>, isExtern = false,
			indent = "", ?props:Properties) {
		if (!hasClassFieldFlag(f, CfPublic) && !isExtern) return;
		// (the program's property: a JS accessor, its name's, or its accessor methods, and its storage, if it has one)
		if (!isExtern && f.cfKind.match(Var(_)) && Properties.isProperty(f) && (props == null || props.unchanged(f)) && !isPhysicalField(f)) return;
		if (!isExtern && props != null) switch props.familyOf(f) {
			case null:
			case fam if (!fam.keeps(fam.isGetter(f))): return;
			case _:
		}
		if (isExtern && f.cfKind.match(Method(MethInline) | Var({vRead: AccInline}))) return;
		var n = f.cfName;
		if (isExtern) try n = core.Native.getNativeName(f.cfMeta).name catch (_:core.ds.NotFound) {}
		var name = Genjs.validJsIdent(n) ? n : "\"" + n + "\"";
		var fields = isExtern ? [f].concat(f.cfOverloads) : [f];
		for (f in fields) {
			var scope = scope.concat([for (p in f.cfParams) p.ttpName]);
			b.add(indent + "\t" + (isStatic ? "static " : ""));
			switch [f.cfKind, follow(f.cfType)] {
				case [Method(_), TFun(s)]:
					b.add(name + typeParams(f.cfParams, scope) + "(" + args(s, scope) + "): " + type(s.ret, scope) + ";\n");
				// (one written only in the class, its constructor, or not at all: `final`, `(get, never)`, `(default, null)`)
				case [Var({vWrite: AccNever | AccNo | AccCtor | AccInline}), _]:
					b.add("readonly " + name + ": " + type(f.cfType, scope) + ";\n");
				case _:
					b.add(name + ": " + type(f.cfType, scope) + ";\n");
			}
		}
	}

	// (with their constraints: `T extends A & B`)
	public function typeParams(ps:TypeParams, scope:Array<String>):String
		return ps.length == 0 ? "" : "<" + [for (p in ps) p.ttpName + switch getConstraints(p) {
			case c if (c.length == 0): "";
			case c: " extends " + [for (t in c) type(t, scope)].join(" & ");
		}].join(", ") + ">";

	public function typeArgs(ps:TParams, scope:Array<String>):String return ps.length == 0 ? "" : "<" + [for (p in ps) type(p, scope)].join(", ") + ">";

	// (TypeScript's rules: distinct names, nothing required after an optional one)
	public function args(s:TSignature, scope:Array<String>, depth = 0):String {
		var out = [], seen = new Map<String, Bool>(), optional = false;
		for (i in 0...s.args.length) {
			var a = s.args[i], n = safeName(a.name);
			if (seen.exists(n)) n += i;
			seen.set(n, true);
			optional = optional || a.optional;
			// (the last a `haxe.Rest<T>`: the rest of the arguments)
			var rest = i == s.args.length - 1 ? switch follow(a.type) {
				case TAbstract({aPath: {pack: ["haxe"], name: "Rest"}}, [p]): p;
				case _: null;
			} : null;
			out.push(rest != null ? "..." + n + ": Array<" + type(rest, scope, depth) + ">" : n + (optional ? "?" : "") + ": " + type(a.type, scope, depth));
		}
		return out.join(", ");
	}

	static function safeName(n:String):String return n == "" || Genjs.isKeyword(n) || hxmc.es.Es.EsTools.RESERVED.exists(n) || !Genjs.validJsIdent(n) ? "_" + n.replace("$", "_") : n;

	// whether Haxe bound m to the structure of the fields code read off it, m being free
	public static function openStructure(m:core.TType.TMono):Bool {
		for (x in m.tmModifiers) if (x.match(MOpenStructure)) return true;
		return false;
	}

	public function type(t:T, scope:Array<String>, depth = 0):String {
		if (depth > 20) return "any";
		inline function sub(t) return type(t, scope, depth + 1);
		return switch t {
			// (a free one, or one Haxe bound to the structure of the fields code read off it (an open structure, a free one's
			// guess), no type; any other, its type)
			case TMono(m): m.tmType == null || openStructure(m) ? "any" : sub(m.tmType);
			case TLazy(l): sub(lazyType(l));
			case TDynamic(_): "any";
			// (what the code iterates with $getIterator: an array too)
			case TType({tPath: {pack: [], name: "Iterable"}}, [p]): "(" + sub(follow(t)) + " | Array<" + sub(p) + ">)";
			case TType(_, _): sub(follow(t));
			case TFun(s): "(" + args(s, scope, depth + 1) + ") => " + sub(s.ret);
			// (`{}`: an object of any fields, as Haxe has it)
			case TAnon(a) if (a.aFields.isEmpty()): "any";
			// (a class itself, an abstract's implementation: its constructor)
			case TAnon({aStatus: ClassStatics(c) | AbstractStatics({aImpl: c})}) if (c != null):
				var r = ref(TClassDecl(c));
				r == null ? "any" : "typeof " + r;
			case TAnon({aStatus: EnumStatics(_) | AbstractStatics(_)}): "any";
			case TAnon(a):
				// (a field without a name: any other name, tink_hxx's `data-*`; a property, where `accessors`: its accessor
				// methods, which the code calls)
				var out = [];
				for (f in a.aFields) {
					if (f.cfName == "") {
						out.push("[key: string]: any");
						continue;
					}
					var n = Genjs.validJsIdent(f.cfName) ? f.cfName : "\"" + f.cfName + "\"";
					var opt = core.Meta.has(core.Meta.Optional, f.cfMeta) ? "?" : "";
					switch f.cfKind {
						case Var(v) if (accessors && (v.vRead.match(AccCall) || v.vWrite.match(AccCall))):
							if (v.vRead.match(AccCall)) out.push("get_" + f.cfName + opt + "(): " + sub(f.cfType));
							if (v.vWrite.match(AccCall)) out.push("set_" + f.cfName + opt + "(v: " + sub(f.cfType) + "): " + sub(f.cfType));
							if (!v.vRead.match(AccCall | AccNever | AccNo) || core.Meta.has(core.Meta.IsVar, f.cfMeta)) out.push(n + opt + ": " + sub(f.cfType));
						case _:
							out.push(n + opt + ": " + sub(f.cfType));
					}
				}
				"{" + out.join(", ") + "}";
			case TAbstract({aPath: {pack: [], name: "Int" | "Float" | "UInt"}}, _): "number";
			case TAbstract({aPath: {pack: [], name: "Bool"}}, _): "boolean";
			case TAbstract({aPath: {pack: [], name: "Void"}}, _): "void";
			case TAbstract({aPath: {pack: [], name: "Null"}}, [p]):
				// (a function type in parentheses: its return type would take the `| null`)
				var s = sub(p);
				(follow(p).match(TFun(_)) ? "(" + s + ")" : s) + " | null";
			// (the runtime's, where ref names it)
			case TAbstract(a = {aPath: {pack: [], name: "EnumValue"}}, _): ref(TAbstractDecl(a)) ?? "EnumValue";
			// (a brand of its own, where ref names it: TypeScript's output, Ts.abstractDecl)
			// (any function: TypeScript's)
			case TAbstract({aPath: {pack: ["haxe"], name: "Function"}}, _): "((...args: any[]) => any)";
			case TAbstract(a, params) if (Casts.branded(a) && ref(TAbstractDecl(a)) != null):
				ref(TAbstractDecl(a)) + (params.length == 0 ? "" : "<" + [for (p in params) sub(p)].join(", ") + ">");
			case TAbstract(a, params):
				// (what it stands for, where that names no type parameter of its own)
				a.aParams.length == 0 && !hasCoreMeta(a) ? sub(a.aThis) : "any";
			case TInst({clKind: KTypeParameter(p)}, _): scope.contains(p.ttpName) ? p.ttpName : "any";
			case TInst({clPath: {pack: [], name: "String"}}, _): "string";
			case TInst({clPath: {pack: [], name: "Array"}}, [p]): "Array<" + sub(p) + ">";
			case TInst({clPath: {pack: [], name: "Date"}}, _): "Date";
			case TInst({clPath: {pack: ["js", "lib"], name: "Promise"}}, [p]): "Promise<" + sub(p) + ">";
			case TInst(c, params):
				var r = ref(TClassDecl(c));
				r == null ? "any" : r + (params.length == 0 ? "" : "<" + [for (p in params) sub(p)].join(", ") + ">");
			case TEnum(e, params):
				var r = ref(TEnumDecl(e));
				r == null ? "any" : r + (params.length == 0 ? "" : "<" + [for (p in params) sub(p)].join(", ") + ">");
		}
	}

	static function hasCoreMeta(a:TAbstract):Bool return core.Meta.has(core.Meta.CoreType, a.aMeta);
}
