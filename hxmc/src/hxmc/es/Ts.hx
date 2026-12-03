package hxmc.es;

import core.TType;
import core.TFunctions.*;
import hxmc.es.Es;

// How the printer writes TypeScript types. The type mapping itself is in Dts. `ref` gives a type's name in the
// current file and records the import it needs (null means `any`).
interface Types {
	var scope:Array<String>;
	function type(t:T):String;
	function params(ps:TypeParams):String;
	function signature(t:T):String;
	function interfaceDecl(c:TClass, name:String, indent:String):String;
	// `decl` is the type argument for `$hx.declareEnum`. `after` is the enum's union type and one interface per
	// constructor, which a switch on `x[index]` narrows to.
	function enumTypes(en:TEnum, name:String, index:String, indent:String, exported:Bool):{decl:String, after:String};
}

class Ts implements Types {
	final ref:ModuleType->Null<String>;
	final dts:Dts;
	final enumValue:Void->String;
	// Properties emitted as JS accessors. Interfaces declare the property, not the get_/set_ methods.
	final props:Null<Properties>;

	public var scope:Array<String> = [];

	public function new(ref, enumValue, ?props, ?dts:Dts) {
		this.ref = ref;
		this.dts = dts ?? new Dts(ref, true);
		this.enumValue = enumValue;
		this.props = props;
	}

	public function type(t:T):String return dts.type(t, scope);

	public function params(ps:TypeParams):String return dts.typeParams(ps, scope);

	public function signature(t:T):String return switch follow(t) {
		case TFun(s): "(" + dts.args(s, scope) + "): " + dts.type(s.ret, scope);
		case _: "(...args: any[]): any";
	}

	public function interfaceDecl(c:TClass, name:String, indent:String):String {
		var b = new StringBuf();
		var own = [for (p in c.clParams) p.ttpName];
		var outer = scope;
		scope = outer.concat(own);
		b.add("interface " + name + params(c.clParams));
		var supers = [for (i in c.clImplements) {
			var r = ref(TClassDecl(i.cls));
			if (r != null) r + dts.typeArgs(i.params, scope);
		}];
		if (supers.length > 0) b.add(" extends " + supers.join(", "));
		b.add(" {\n");
		for (f in c.clFields) {
			var n = validIdent(f.cfName) ? f.cfName : Printer.quote(f.cfName);
			var opt = core.Meta.has(core.Meta.Optional, f.cfMeta) ? "?" : "";
			switch [f.cfKind, follow(f.cfType)] {
				// Properties are declared as `get n(): T` / `set n(v: T)` so readers of the output can tell them from
				// variables. Optional ones stay variables because TypeScript accessors cannot be optional.
				case [Var(v), _] if (isPhysicalField(f) || (props != null && !props.unchanged(f))):
					if (opt == "" && (v.vRead.match(AccCall) || v.vWrite.match(AccCall))) {
						if (v.vRead.match(AccCall | AccNormal)) b.add(indent + "\tget " + n + "(): " + type(f.cfType) + ";\n");
						if (v.vWrite.match(AccCall | AccNormal)) b.add(indent + "\tset " + n + "(v: " + type(f.cfType) + ");\n");
					} else {
						var ro = Properties.readonlyVar(f) || (props != null && props.readonlyProperty(f)) ? "readonly " : "";
						b.add(indent + "\t" + ro + n + opt + ": " + type(f.cfType) + ";\n");
					}
				case [Method(_), TFun(_)] if (!jsAccessor(f)):
					var inner = scope;
					scope = inner.concat([for (p in f.cfParams) p.ttpName]);
					b.add(indent + "\t" + n + opt + params(f.cfParams) + signature(f.cfType) + ";\n");
					scope = inner;
				case _:
			}
		}
		b.add(indent + "}");
		scope = outer;
		return b.toString();
	}

	function jsAccessor(f:TClassField):Bool {
		var fam = props == null ? null : props.familyOf(f);
		return fam != null && !fam.keeps(fam.isGetter(f));
	}

	// See "Enums" in docs/js.md. A constructor's interface takes the enum's type parameters plus any of its own
	// that the result type does not fix. GADT constructors like `IntLit(i:Int):Expr<Int>` appear in the union
	// only when the enum's arguments match.
	public function enumTypes(en:TEnum, name:String, index:String, indent:String, exported:Bool):{decl:String, after:String} {
		var outer = scope;
		var eps = en.eParams.toArray();
		var enumNames = [for (p in eps) p.ttpName];
		var names = [for (n in en.eConstrs.names()) n];
		names.sort((a, b) -> en.eConstrs.find(a).efIndex - en.eConstrs.find(b).efIndex);
		function isParam(t:T, p:TypedTypeParam) return switch [t, p.ttpType] {
			case [TInst(a, _), TInst(b, _)]: a == b;
			case _: false;
		}
		function fieldKey(n:String) return validIdent(n) ? n : Printer.quote(n);
		var ifaces = [];
		// `value` marks a nullary constructor of a generic enum that is not GADT-constrained.
		var members:Array<{key:String, text:String, value:Bool}> = [];
		for (n in names) {
			var f = en.eConstrs.find(n);
			var own = f.efParams.toArray();
			var sig = switch follow(f.efType) {
				case TFun(s): s;
				case _: null;
			}
			var ret = sig == null ? f.efType : sig.ret;
			var fixedOwn:Array<TypedTypeParam> = [];
			var fixedTo:Array<T> = [];
			var conds:Array<{i:Int, t:T}> = [];
			switch follow(ret) {
				case TEnum(_, args):
					for (i in 0...args.length) {
						if (i >= eps.length) break;
						var a = args[i];
						var o = Lambda.find(own, p -> isParam(a, p));
						if (o != null && !fixedOwn.contains(o)) {
							fixedOwn.push(o);
							fixedTo.push(eps[i].ttpType);
						} else if (!isParam(a, eps[i]))
							conds.push({i: i, t: a});
					}
				case _:
			}
			var rest = [for (p in own) if (!fixedOwn.contains(p) && !enumNames.contains(p.ttpName)) p];
			if (sig == null) {
				scope = outer;
				members.push({key: fieldKey(n), text: type(ret), value: conds.length == 0 && eps.length > 0});
			} else {
				var tps = eps.concat([for (p in own) if (!enumNames.contains(p.ttpName)) p]);
				scope = outer.concat([for (p in tps) p.ttpName]);
				var s = "(" + dts.args(sig, scope) + ") => " + type(ret);
				// Drop enum parameters a GADT constructor does not use.
				tps = [for (p in tps) if (new EReg("\\b" + p.ttpName + "\\b", "").match(s)) p];
				members.push({key: fieldKey(n), text: "new " + params(haxe.ds.Vector.fromArrayCopy(tps)) + s, value: false});
			}
			scope = outer.concat(enumNames).concat([for (p in rest) p.ttpName]);
			function fixed(t:T) return fixedOwn.length == 0 ? t : applyParams(haxe.ds.Vector.fromArrayCopy(fixedOwn), haxe.ds.Vector.fromArrayCopy(fixedTo), t);
			var fields = sig == null ? [] : [for (a in sig.args) {key: fieldKey(a.name), type: type(fixed(a.type))}];
			var tparams = params(haxe.ds.Vector.fromArrayCopy(eps.concat(rest)));
			scope = outer.concat(enumNames);
			var cond = conds.length == 0 ? null : "[" + [for (c in conds) eps[c.i].ttpName].join(", ") + "] extends [" + [for (c in conds) type(c.t)].join(", ") + "]";
			ifaces.push({
				ctor: n,
				index: f.efIndex,
				tparams: tparams,
				fields: fields,
				cond: cond,
				args: eps.length + rest.length == 0 ? "" : "<" + enumNames.concat([for (_ in rest) "any"]).join(", ") + ">",
				arity: eps.length + rest.length
			});
		}
		scope = outer;
		// Rename an interface if its name would shadow a type its fields use. An empty enum's type is `null`.
		var words = new Map<String, Bool>();
		for (i in ifaces) for (f in i.fields) ~/[A-Za-z_$][A-Za-z0-9_$]*/g.map(f.type, r -> {
			words.set(r.matched(0), true);
			"";
		});
		var base = ifaces.length > 0 ? enumValue() : "";
		words.set(base, true);
		var taken = new Map<String, Bool>();
		var b = new StringBuf();
		var exp = exported ? "export " : "";
		var union = [for (i in ifaces) {
			var n = validIdent(i.ctor) && !RESERVED.exists(i.ctor) ? i.ctor : "C" + i.index;
			while (words.exists(n) || taken.exists(n) || n == name) n += "$";
			taken.set(n, true);
			i.ctor = n;
			var m = name + "." + n + i.args;
			i.cond == null ? m : "(" + i.cond + " ? " + m + " : never)";
		}];
		var decl = new StringBuf();
		decl.add("{\n");
		// For a GADT, a nullary value is typed as the union of the unconditional members only. With `any` arguments
		// a `[Q] extends [E]` condition resolves to both branches, which generic code like `Step<Item, Q>` rejects.
		var plain = [for (i in ifaces) if (i.cond == null) name + "." + i.ctor + "<" + [for (_ in 0...i.arity) "any"].join(", ") + ">"];
		var gadt = Lambda.exists(ifaces, i -> i.cond != null);
		for (m in members)
			decl.add(indent + "\treadonly " + m.key + ": " + (m.value && gadt ? plain.join(" | ") : m.text) + ";\n");
		decl.add(indent + "}");
		b.add(indent + exp + "type " + name + params(en.eParams) + " = " + (union.length == 0 ? "null" : union.join(" | ")) + ";\n");
		if (ifaces.length > 0) {
			b.add(indent + exp + "declare namespace " + name + " {\n");
			for (i in ifaces) {
				b.add(indent + "\tinterface " + i.ctor + i.tparams + " extends " + base + " {\n");
				b.add(indent + "\t\treadonly [" + index + "]: " + i.index + ";\n");
				for (f in i.fields) b.add(indent + "\t\treadonly " + f.key + ": " + f.type + ";\n");
				b.add(indent + "\t}\n");
			}
			b.add(indent + "}\n");
		}
		return {decl: decl.toString(), after: b.toString()};
	}
}
