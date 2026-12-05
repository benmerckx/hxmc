package hxmc.es;

// The values of enum abstracts whose values are all constants, recorded after typing, before DCE removes the
// inlined fields. One per compilation (Generator.install).
class EnumValues {
	final values = new haxe.ds.ObjectMap<TAbstract, Array<{name:String, c:TConstant}>>();

	public function new() {}

	public function record(types:Array<ModuleType>) {
		for (t in types) switch t {
			case TAbstractDecl(a) if (a.aEnum && a.aImpl != null):
				var named = [];
				for (f in a.aImpl.clStatics) if (core.Meta.has(core.Meta.Enum, f.cfMeta) && f.cfKind.match(Var(_))) {
					var c = Casts.constOf(f.cfExpr);
					if (c == null || Casts.literalOf(c) == null) {
						named = [];
						break;
					}
					named.push({name: f.cfName, c: c});
				}
				if (named.length > 0) values.set(a, named);
			case _:
		}
	}

	// a's values (none if any is not a constant)
	public function fields(a:TAbstract):Array<{name:String, c:TConstant}> return values.get(a) ?? [];

	// a's values as TypeScript literals (`0`, `"a"`); null if any is not a constant
	public function literals(a:TAbstract):Null<Array<String>> return values.exists(a) ? [for (v in values.get(a)) Casts.literalOf(v.c)] : null;

	// How an enum abstract's values are typed in TypeScript. Each value gets a unit type so that switches are exhaustive.
	// EEnum: a declared enum, for number or string values when the abstract is `to` its type. ESymbols: unique symbols,
	// when it is not `to` its type. ELiterals: plain literals otherwise. Null if a is not an enum abstract.
	public function rep(a:TAbstract):Null<EnumRep> {
		if (!values.exists(a)) return null;
		var to = Casts.toThis(a);
		if (to && Casts.fromThis(a)) return ELiterals;
		if (!to) return ESymbols;
		return Lambda.foreach(fields(a), v -> v.c.match(TInt(_) | TFloat(_) | TString(_))) ? EEnum : ELiterals;
	}

	// the enum abstract whose values a switch on t names in its cases (`case A.X:`)
	public function cases(t:T):Null<TAbstract> {
		var a = Casts.abstractOf(t);
		return a != null && rep(a) != null && rep(a) != ELiterals ? a : null;
	}

	// the enum abstract of t, used to print an inlined value by name (`A.X`)
	public function ofValue(t:T):Null<TAbstract> {
		var a = Casts.abstractOf(t);
		return a != null && rep(a) != null ? a : null;
	}

	// the name of a's value that p is, if p is a constant
	public function name(a:TAbstract, p:TExpr):Null<String> {
		var c = Casts.constOf(p);
		var l = c == null ? null : Casts.literalOf(c);
		if (l == null) return null;
		for (v in fields(a)) if (Casts.literalOf(v.c) == l) return v.name;
		return null;
	}

	// a value's literal, typed per rep: `0 as $A.X` for an enum member, `0 as unknown as typeof $A.X` for a unique symbol
	public function constEx(a:TAbstract, c:TConstant, name:String, field:String):Ex {
		var lit = ex(switch c {
			case TInt(i): ENum(Std.string(i));
			case TFloat(s): ENum(s);
			case TString(s): EStr(s);
			case TBool(b): EBool(b);
			case _: ENull;
		});
		return switch rep(a) {
			case EEnum: ex(EAsType(lit, "$" + name + "." + field));
			case ESymbols: ex(EAsType(ex(EAsType(lit, "unknown")), "typeof $" + name + "." + field));
			case _: lit;
		}
	}
}

enum EnumRep {
	EEnum;
	ESymbols;
	ELiterals;
}
