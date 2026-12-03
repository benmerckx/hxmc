package hxmc.es;

import core.TType;
import core.TFunctions.*;
import hxmc.es.Es;

// Decides where TypeScript output needs `(e as any)`: places where Haxe accepted a value that TypeScript would
// reject, such as untyped code, casts, GADT type parameters and extern signatures. Types are compared as Dts writes
// them. Structures and functions are assumed to agree, as they do in Haxe. Also classifies enum abstracts.
class Casts {
	// An enum abstract value's literal, typed per enumRep: `0 as $A.X` for an enum member, `0 as unknown as typeof $A.X`
	// for a unique symbol.
	public static function enumConstEx(a:TAbstract, c:TConstant, name:String, field:String):Ex {
		var lit = ex(switch c {
			case TInt(i): ENum(Std.string(i));
			case TFloat(s): ENum(s);
			case TString(s): EStr(s);
			case TBool(b): EBool(b);
			case _: ENull;
		});
		return switch Casts.enumRep(a) {
			case EEnum: ex(EAsType(lit, "$" + name + "." + field));
			case ESymbols: ex(EAsType(ex(EAsType(lit, "unknown")), "typeof $" + name + "." + field));
			case _: lit;
		}
	}

	// whether a value of type `from` needs a cast to go where `to` is expected
	public static function need(from:T, to:T, depth = 0):Bool {
		if (depth > 8) return false;
		var a = kind(from), b = kind(to);
		return switch [a, b] {
			case [KAny | KType, _] | [_, KAny | KType]: false;
			// Branded abstracts only convert by a cast, except through their `from`/`to` underlying type.
			case [KAbstract(x), KAbstract(y)]: x != y;
			case [KAbstract(x), _]: !toThis(x) || need(underlying(from), to, depth + 1);
			case [_, KAbstract(y)]: !Lambda.exists(froms(to), f -> !need(from, f, depth + 1));
			// TypeScript rejects extra fields in object literals; Haxe allows them.
			case [KOther, KOther]: extraFields(from, to) || ((mentionsBranded(from, 0) || mentionsBranded(to, 0)) && fieldsNeed(from, to, depth));
			// Haxe classes are nominal, so a structure only becomes one by a cast.
			case [KOther, KClass(_)]: true;
			case [KOther, KNumber | KString | KBool | KArray | KEnum(_)] | [KNumber | KString | KBool, KOther]: true;
			// TypeScript arrays lack Haxe's Array fields. An instance passed as a structure with type parameters is
			// bound in Haxe but not in TypeScript.
			case [KArray, KOther]: !to.match(TType({tPath: {pack: [], name: "Iterable"}}, _));
			case [KClass(_), KOther]: mentionsParam(to, 0) || mentionsBranded(to, 0);
			case [KOther, _] | [_, KOther]: false;
			case [KParam(x), KParam(y)]: x != y;
			case [_, KParam(_)] | [KParam(_), _]: true;
			case [KNumber, KNumber] | [KString, KString] | [KBool, KBool]: false;
			// type arguments differ only where a cast changed them
			case [KArray, KArray]: args(from, to, depth);
			case [KClass(c), KClass(d)]: !extendsClass(c, d) || (c == d && args(from, to, depth));
			case [KEnum(e), KEnum(f)]: e != f || args(from, to, depth);
			case [KEnum(_) | KEnumValue, KEnumValue]: false;
			case _: true;
		}
	}

	// Whether an abstract gets its own branded type in TypeScript (see abstractDecl). Core types are not branded, nor
	// are externs and multi-types like Map, whose values TypeScript could not tell apart.
	public static function branded(a:TAbstract):Bool {
		var m = a.aMeta;
		return !core.Meta.has(core.Meta.CoreType, m) && !core.Meta.has(core.Meta.MultiType, m) && !core.Meta.has(core.Meta.Extern, m)
			&& !(a.aPath.pack.length == 0 && a.aPath.name == "EnumValue")
			// haxe.Function is TypeScript's function type. haxe.Constructible is only used by @:generic code, which is
			// specialized before generation. An abstract over Dynamic is still branded.
			&& !(a.aPath.pack.length == 0 && a.aPath.name == "Any")
			&& !(a.aPath.pack.length == 1 && a.aPath.pack[0] == "haxe" && (a.aPath.name == "Function" || a.aPath.name == "Constructible"))
			// Rest is a plain array in JavaScript
			&& !(a.aPath.pack.length == 1 && a.aPath.pack[0] == "haxe" && a.aPath.name == "Rest");
	}

	// an abstract that is not `to` its underlying type, so using its value directly needs a cast
	public static function opaque(t:T):Bool return switch kind(t) {
		case KAbstract(a): !toThis(a);
		case _: false;
	}

	// An enum abstract's values as TypeScript literals (`0`, `"a"`). Null if any value is not a constant.
	public static function enumValues(a:TAbstract):Null<Array<String>> return enums.get(a);

	static final enums = new haxe.ds.ObjectMap<TAbstract, Array<String>>();
	static var named:Array<{name:String, c:TConstant}> = [];

	// Runs after typing, before DCE removes the inlined enum fields.
	public static function recordEnums(types:Array<ModuleType>) {
		enums.clear();
		literals.clear();
		fields.clear();
		for (t in types) switch t {
			case TAbstractDecl(a) if (a.aEnum && a.aImpl != null):
				named = [];
				var v = valuesOf(a.aImpl);
				if (v != null) {
					enums.set(a, v);
					fields.set(a, named);
				}
			case _:
		}
	}

	public static function enumFields(a:TAbstract):Array<{name:String, c:TConstant}> return fields.get(a) ?? [];

	static final fields = new haxe.ds.ObjectMap<TAbstract, Array<{name:String, c:TConstant}>>();

	static function valuesOf(impl:TClass):Null<Array<String>> {
		var out = [];
		for (f in impl.clStatics) if (core.Meta.has(core.Meta.Enum, f.cfMeta) && f.cfKind.match(Var(_))) {
			var c = constOf(f.cfExpr);
			var l = c == null ? null : literalOf(c);
			if (l == null) return null;
			out.push(l);
			literals.set(f, c);
			named.push({name: f.cfName, c: c});
		}
		return out.length == 0 ? null : out;
	}

	public static function enumConst(f:TClassField):Null<TConstant> return literals.get(f);

	static final literals = new haxe.ds.ObjectMap<TClassField, TConstant>();

	static function constOf(e:Null<TExpr>):Null<TConstant> {
		while (e != null && e.eexpr.match(TCast(_, _) | TParenthesis(_) | TMeta(_, _))) e = switch e.eexpr {
			case TCast(x, _) | TParenthesis(x) | TMeta(_, x): x;
			case _: e;
		}
		return switch e == null ? null : e.eexpr {
			case TConst(c): c;
			case _: null;
		}
	}

	public static function literalOf(c:TConstant):Null<String> return switch c {
		case TInt(i): Std.string(i);
		case TFloat(s): s;
		case TString(s): Printer.quote(s);
		case TBool(b): b ? "true" : "false";
		case TNull: "null";
		case _: null;
	}

	// Only direct `to`/`from`, not @:to or @:from functions.
	public static function toThis(a:TAbstract):Bool return Lambda.exists(a.aTo, t -> isThis(a, t));

	public static function fromThis(a:TAbstract):Bool return Lambda.exists(a.aFrom, t -> isThis(a, t));

	public static function isThis(a:TAbstract, t:T):Bool return core.TUnification.fastEq(follow(t), follow(a.aThis));

	// Whether a cast goes between an abstract and its underlying type, as for an inlined abstract method's `this`.
	// Null<T> counts as T, and type arguments are ignored because an inlined generic function keeps its parameters.
	public static function thisCast(from:T, to:T):Bool {
		function bare(t:T):T return switch follow(t) {
			case TAbstract({aPath: {pack: [], name: "Null"}}, [x]): bare(x);
			case x: x;
		}
		function same(a:T, b:T):Bool return core.TUnification.fastEq(bare(a), bare(b)) || switch [bare(a), bare(b)] {
			case [TInst(c, _), TInst(d, _)]: c == d;
			case [TAbstract(x, _), TAbstract(y, _)]: x == y;
			case _: false;
		}
		// core types like Int and Null have no underlying type
		function abs(t:T) return switch bare(t) {
			case TAbstract(a, _): !core.Meta.has(core.Meta.CoreType, a.aMeta);
			case _: false;
		}
		return (abs(from) && same(underlying(from), to)) || (abs(to) && same(underlying(to), from));
	}

	// Whether Haxe converts `from` to `to` implicitly through an abstract's `to`/`from` its underlying type. The typer
	// inserts such casts, for example for `@:forward`.
	public static function implicitThis(from:T, to:T):Bool {
		inline function same(a:T, b:T) return core.TUnification.fastEq(follow(a), follow(b));
		return switch [follow(from), follow(to)] {
			case [TAbstract(a, _), _] if (!isNullAbstract(a) && toThis(a) && same(underlying(from), to)): true;
			case [_, TAbstract(b, _)] if (!isNullAbstract(b) && fromThis(b) && same(underlying(to), from)): true;
			case _: false;
		}
	}

	// whether t is an abstract over Dynamic or Any (not Any itself)
	public static function overAny(t:T):Bool return switch follow(t) {
		case TAbstract({aPath: {pack: [], name: "Null"}}, [x]): overAny(x);
		case TAbstract(a, _) if (!(a.aPath.pack.length == 0 && a.aPath.name == "Any")):
			isDynamic(a.aThis) || follow(a.aThis).match(TAbstract({aPath: {pack: [], name: "Any"}}, _));
		case _: false;
	}

	// Whether t mentions a type parameter, an unbound monomorph or a structure. A cast written to such a type may name
	// something out of scope, like an inlined function's type parameter.
	public static function mentionsMonoOrParam(t:T, depth = 0):Bool {
		if (depth > 6) return true;
		return switch t {
			case TMono(m) if (m.tmType == null): true;
			case TMono(m): mentionsMonoOrParam(m.tmType, depth + 1);
			case TLazy(l): mentionsMonoOrParam(lazyType(l), depth + 1);
			case TInst({clKind: KTypeParameter(_)}, _): true;
			case TInst(_, ps) | TEnum(_, ps) | TAbstract(_, ps) | TType(_, ps): Lambda.exists(ps.toArray(), p -> mentionsMonoOrParam(p, depth + 1));
			case TFun(s): mentionsMonoOrParam(s.ret, depth + 1) || Lambda.exists(s.args.toArray(), a -> mentionsMonoOrParam(a.type, depth + 1));
			case TAnon(_): true;
			case _: false;
		}
	}

	public static function relatedClasses(a:T, b:T):Bool {
		function cls(t:T):Null<TClass> return switch follow(t) {
			case TAbstract({aPath: {pack: [], name: "Null"}}, [x]): cls(x);
			case TInst(c, _) if (!hasClassFlag(c, CInterface) && c.clKind.match(KNormal)): c;
			case _: null;
		}
		var x = cls(a), y = cls(b);
		return x != null && y != null && x != y && (extendsClass(x, y) || extendsClass(y, x));
	}

	static function isNullAbstract(a:TAbstract):Bool return a.aPath.pack.length == 0 && a.aPath.name == "Null";

	public static function underlying(t:T):T return switch follow(t) {
		case TAbstract({aPath: {pack: [], name: "Null"}}, [p]): underlying(p);
		case TAbstract(a, ps): applyParams(a.aParams, ps, a.aThis);
		case t: t;
	}

	static function froms(t:T):Array<T> return switch follow(t) {
		case TAbstract({aPath: {pack: [], name: "Null"}}, [p]): froms(p);
		case TAbstract(a, ps): [for (f in a.aFrom) applyParams(a.aParams, ps, f)];
		case _: [];
	}

	static function fieldsNeed(from:T, to:T, depth:Int):Bool return switch [follow(from), follow(to)] {
		case [TAnon(a), TAnon(b)]:
			var found = false;
			b.aFields.iter((n, g) -> if (!found && a.aFields.exists(n) && need(a.aFields.get(n).cfType, g.cfType, depth + 1)) found = true);
			found;
		case [TFun(s), TFun(t)]:
			if (need(s.ret, t.ret, depth + 1)) return true;
			for (i in 0...s.args.length) if (i < t.args.length && need(t.args[i].type, s.args[i].type, depth + 1)) return true;
			false;
		case _: false;
	}

	static function mentionsBranded(t:T, depth:Int):Bool {
		if (depth > 6) return false;
		return switch follow(t) {
			case TAbstract(a, _) if (branded(a)): true;
			case TAnon(a): Lambda.exists(a.aFields, f -> mentionsBranded(f.cfType, depth + 1));
			case TFun(s):
				if (mentionsBranded(s.ret, depth + 1)) return true;
				for (a in s.args) if (mentionsBranded(a.type, depth + 1)) return true;
				false;
			case _: false;
		}
	}

	// How an enum abstract's values are typed in TypeScript. Each value gets a unit type so that switches are exhaustive.
	// EEnum: a declared enum, for number or string values when the abstract is `to` its type. ESymbols: unique symbols,
	// when it is not `to` its type. ELiterals: plain literals otherwise. Null if a is not an enum abstract.
	public static function enumRep(a:TAbstract):Null<EnumRep> {
		if (enumValues(a) == null) return null;
		var to = toThis(a);
		if (to && fromThis(a)) return ELiterals;
		if (!to) return ESymbols;
		return Lambda.foreach(enumFields(a), v -> v.c.match(TInt(_) | TFloat(_) | TString(_))) ? EEnum : ELiterals;
	}

	// the enum abstract whose values a switch on t names in its cases (`case A.X:`)
	public static function enumCases(t:T):Null<TAbstract> return switch kind(t) {
		case KAbstract(a) if (enumRep(a) != null && enumRep(a) != ELiterals): a;
		case _: null;
	}

	// the enum abstract of t, used to print an inlined value by name (`A.X`)
	public static function enumOfValue(t:T):Null<TAbstract> return switch kind(t) {
		case KAbstract(a) if (enumRep(a) != null): a;
		case _: null;
	}

	public static function enumName(a:TAbstract, p:TExpr):Null<String> {
		var c = constOf(p);
		var l = c == null ? null : literalOf(c);
		if (l == null) return null;
		for (v in enumFields(a)) if (literalOf(v.c) == l) return v.name;
		return null;
	}

	public static function literalCast(t:T):Bool return switch kind(t) {
		case KAbstract(a): !fromThis(a);
		case _: false;
	}

	static function mentionsParam(t:T, depth:Int):Bool {
		if (depth > 6) return false;
		return switch follow(t) {
			case TInst({clKind: KTypeParameter(_)}, _): true;
			case TAnon(a): Lambda.exists(a.aFields, f -> mentionsParam(f.cfType, depth + 1));
			case TFun(s):
				if (mentionsParam(s.ret, depth + 1)) return true;
				for (a in s.args) if (mentionsParam(a.type, depth + 1)) return true;
				false;
			case _: false;
		}
	}

	static function extraFields(from:T, to:T, depth = 0):Bool {
		if (depth > 4) return false;
		return switch [follow(from), follow(to)] {
			case [TAnon(a), TAnon(b)] if (!b.aFields.isEmpty()):
				// nested structures are object literals too
				var extra = false;
				a.aFields.iter((n, f) -> if (!b.aFields.exists(n)) extra = true else if (extraFields(f.cfType, b.aFields.get(n).cfType, depth + 1)) extra = true);
				// a required field that is missing or optional also means a cast happened
				inline function optional(f:TClassField) return core.Meta.has(core.Meta.Optional, f.cfMeta);
				b.aFields.iter((n, g) -> if (!optional(g) && (!a.aFields.exists(n) || optional(a.aFields.get(n)))) extra = true);
				extra;
			case _: false;
		}
	}

	static function args(from:T, to:T, depth:Int):Bool {
		function params(t:T, depth = 0):Array<T> return depth > 20 ? [] : switch follow(t) {
			case TInst(_, p) | TEnum(_, p): p.toArray();
			case TAbstract({aPath: {pack: [], name: "Null"}}, [p]): params(p, depth + 1);
			case TAbstract(a, []) if (!core.Meta.has(core.Meta.CoreType, a.aMeta)): params(a.aThis, depth + 1);
			case _: [];
		}
		var a = params(from), b = params(to);
		if (a.length != b.length) return false;
		for (i in 0...a.length) if (need(a[i], b[i], depth + 1)) return true;
		return false;
	}

	// whether t is Dynamic or an unknown monomorph
	public static function isDynamic(t:T):Bool return switch t {
		case TMono(m): m.tmType == null || follow(m.tmType).match(TAnon(_)) || isDynamic(m.tmType);
		case TLazy(l): isDynamic(lazyType(l));
		case TType(_, _): isDynamic(follow(t));
		case TDynamic(_): true;
		case TAbstract({aPath: {pack: [], name: "Null"}}, [p]): isDynamic(p);
		case _: false;
	}

	// whether Dts types t as `any`
	public static function tsAny(t:T):Bool return kind(t).match(KAny);

	// enums and enum abstracts, whose values TypeScript narrows
	public static function enumLike(t:T):Bool return switch follow(t) {
		case TEnum(_, _): true;
		case TAbstract({aPath: {pack: [], name: "Null"}}, [p]): enumLike(p);
		case TAbstract(a, _): core.Meta.has(core.Meta.Enum, a.aMeta);
		case _: false;
	}

	// whether TypeScript would reject `a == b` because the types have no overlap
	public static function disjoint(a:T, b:T):Bool {
		var ka = kind(a), kb = kind(b);
		return switch [ka, kb] {
			case [KAny, _] | [_, KAny] | [KParam(_), _] | [_, KParam(_)] | [KOther, _] | [_, KOther]: false;
			case [KClass(_), KClass(_)] | [KEnum(_), KEnum(_)] | [KEnum(_), KEnumValue] | [KEnumValue, KEnum(_)]: false;
			case _: ka.getIndex() != kb.getIndex();
		}
	}

	public static function numeric(t:T):Bool return kind(t).match(KNumber | KAny);

	static function kind(t:T, depth = 0):Kind {
		if (depth > 20) return KAny;
		inline function sub(t:T) return kind(t, depth + 1);
		return switch t {
			// Dts writes free monomorphs and open structures as `any`
			case TMono(m): m.tmType == null || Dts.openStructure(m) ? KAny : sub(m.tmType);
			case TLazy(l): sub(lazyType(l));
			case TDynamic(_): KAny;
			case TType(_, _): sub(follow(t));
			case TAbstract({aPath: {pack: [], name: "Int" | "Float" | "UInt"}}, _): KNumber;
			case TAbstract({aPath: {pack: [], name: "Bool"}}, _): KBool;
			case TAbstract({aPath: {pack: [], name: "Null"}}, [p]): sub(p);
			case TAbstract({aPath: {pack: [], name: "EnumValue"}}, _): KEnumValue;
			case TAbstract({aPath: {pack: [], name: "Class" | "Enum"}}, _): KType;
			case TAbstract(a, _) if (branded(a)): KAbstract(a);
			case TAbstract(a, params): a.aParams.length == 0 && !core.Meta.has(core.Meta.CoreType, a.aMeta) ? sub(a.aThis) : KAny;
			case TInst({clKind: KTypeParameter(p)}, _): KParam(p.ttpName);
			case TInst({clPath: {pack: [], name: "String"}}, _): KString;
			case TInst({clPath: {pack: [], name: "Array"}}, _): KArray;
			case TInst(c, _) if (c.clKind.match(KModuleFields(_) | KAbstractImpl(_))): KAny;
			case TInst(c, _): KClass(c);
			case TEnum(e, _): KEnum(e);
			case TAnon({aStatus: ClassStatics(_) | EnumStatics(_) | AbstractStatics(_)}): KType;
			case TAnon(a) if (a.aFields.isEmpty()): KAny;
			case TAnon(_) | TFun(_): KOther;
		}
	}
}

enum EnumRep {
	EEnum;
	ESymbols;
	ELiterals;
}

private enum Kind {
	KAny;
	KNumber;
	KString;
	KBool;
	KArray;
	KParam(name:String);
	KClass(c:TClass);
	KEnum(e:TEnum);
	KEnumValue;
	// a class or an enum used as a value
	KType;
	// a branded abstract
	KAbstract(a:TAbstract);
	// structures and functions
	KOther;
}
