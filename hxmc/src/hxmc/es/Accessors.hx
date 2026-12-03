package hxmc.es;

import core.TType;
import generators.Gctx;
import hxmc.es.Es;
import hxmc.es.Generator;

using StringTools;

// Output for properties that become JavaScript accessors: class members, reads and writes, and reflection.
// Properties decides which ones change; docs/js.md#properties explains the scheme.
@:access(hxmc.es.Generator)
class Accessors {
	final gen:Generator;

	public function new(gen:Generator) {
		this.gen = gen;
	}

	// A static initialized after its class cannot use `#x` storage, since only the class body can reach it.
	public function decideProperties() {
		for (item in gen.items) for (f in item.statics) if (gen.props.mayBack(f) && !item.inBody.get(f)) gen.props.exclude(f, "a static set after its class");
		gen.props.decide();
		if (gen.options.properties.report) Sys.println(gen.props.report());
	}

	// Turns an accessor call into `o.x`, or `o.x = v` when the result is unused. Calls through `super` stay calls
	// when the family keeps its methods.
	public function accessorEx(a:TClassField, call:Ex, discarded:Bool):Ex {
		var f = gen.props == null ? null : gen.props.familyOf(a);
		if (f == null) return call;
		var getter = f.isGetter(a);
		return switch call.def {
			case ECall(m = {def: EField(o, _, _) | EFriend(o, _)}, args) if ((getter ? args.length == 0 : discarded && args.length == 1)
				&& !(o.def.match(ESuper) && f.keeps(getter))):
				var prop = switch m.def {
					case EField(_, _, ns): Lower.field(o, f.property.cfName, ns, m.pos);
					case _: ex(EFriend(o, f.property.cfName), m.pos);
				}
				getter ? prop : ex(EAssign("=", prop, args[0]), call.pos);
			case _: call;
		}
	}

	// A backed property's storage is the private field `o.#x`.
	public function backedEx(p:TClassField, field:Ex):Ex {
		if (gen.props == null || !gen.props.backed(p)) return field;
		return switch field.def {
			case EField(o, _, _) | EFriend(o, _): ex(EPrivate(o, p.cfName), field.pos);
			case _: field;
		}
	}

	public inline function isBacked(f:TClassField):Bool return gen.props != null && gen.props.backed(f);

	public function staticMember(c:TClass, f:TClassField, v:Null<Ex>):Member
		return isBacked(f) ? MField(KPrivate(f.cfName), v, true, f.cfType) : prot(f, readonly(f, MField(fieldKey(f.cfName, sns(c)), v, true, f.cfType)));

	// Accessor methods become `get x()`/`set x(v)`. If the family keeps its methods, JS accessors that call them are
	// added after the first one. A class that defines only one half of the pair also gets the other half calling
	// `super`, because a JS accessor hides both of the ancestor's. The `#x` storage fields go first.
	public function accessorMembers(item:Item, c:TClass, members:Array<Member>):Array<Member> {
		if (gen.props == null) return members;
		var out:Array<Member> = [];
		for (st in [false, true]) for (f in (st ? c.clStatics : c.clFields))
			if (isBacked(f) && !(st && item.statics.contains(f))) out.push(MField(KPrivate(f.cfName), null, st, f.cfType));
		for (i in 0...members.length) {
			var cf = item.memberFields[i];
			// already declared above as `#x`
			if (cf != null && isBacked(cf)) continue;
			var fam = cf == null ? null : gen.props.familyOf(cf);
			if (fam == null) {
				out.push(members[i]);
				continue;
			}
			var getter = fam.isGetter(cf);
			switch members[i] {
				case MMethod(_, fn, isStatic, MkMethod) if (!fam.keeps(getter)):
					// a TypeScript setter cannot return a value
					var f = getter || !gen.typed ? fn : withBody(fn, voidReturns(fn.body));
					out.push(prot(fam.property, MMethod(fieldKey(fam.property.cfName, isStatic ? sns(c) : ins(c)), f, isStatic, getter ? MkGet : MkSet)));
				case m:
					out.push(m);
			}
			if (firstAccessor(item, cf, fam)) for (m in jsAccessors(c, fam)) out.push(prot(fam.property, m));
		}
		return out;
	}

	static function withBody(f:Fn, body:Array<St>):Fn return {
		params: f.params,
		rest: f.rest,
		body: body,
		arrow: f.arrow,
		name: f.name,
		ret: f.ret,
		tparams: f.tparams,
		optFrom: f.optFrom,
		thisAny: f.thisAny,
		ctor: f.ctor,
		pos: f.pos,
		contextual: f.contextual
	};

	// `return v` becomes `v; return` (nested functions are left alone)
	static function voidReturns(body:Array<St>):Array<St> {
		var out = [];
		for (s in body) switch s.def {
			case SReturn(v) if (v != null):
				out.push(st(SExpr(v), s.pos));
				out.push(st(SReturn(null), s.pos));
			case _:
				out.push(st(switch s.def {
					case SIf(c, a, b): SIf(c, voidReturns(a), b == null ? null : voidReturns(b));
					case SBlock(b): SBlock(voidReturns(b));
					case SWhile(c, b): SWhile(c, voidReturns(b));
					case SDoWhile(b, c): SDoWhile(voidReturns(b), c);
					case SFor(i, t, u, b): SFor(i, t, u, voidReturns(b));
					case SForOf(k, v, o, b): SForOf(k, v, o, voidReturns(b));
					case STry(b, p, h): STry(voidReturns(b), p, voidReturns(h));
					case SSwitch(on, cases): SSwitch(on, [for (c in cases) ({tests: c.tests, body: voidReturns(c.body), comments: c.comments} : Case)]);
					case SLabel(l, b): SLabel(l, voidReturns([b])[0]);
					case d: d;
				}, s.pos));
		}
		return out;
	}

	static function firstAccessor(item:Item, cf:TClassField, fam:Properties.Family):Bool {
		for (x in item.memberFields) if (x != null && (fam.isGetter(x) || fam.setters.indexOf(x) >= 0)) return x == cf;
		return false;
	}

	// Unchanged properties are the ones listed in `$hx.properties`.
	public function reflected(p:TClassField):Bool return gen.props == null || gen.props.unchanged(p);

	// c's own accessor from the list, if it has a body
	static function ownAccessor(c:TClass, l:Array<TClassField>, isStatic:Bool):Null<TClassField> {
		for (x in (isStatic ? c.clStatics : c.clFields))
			if (x.cfKind.match(Method(_)) && x.cfExpr != null && x.cfExpr.eexpr.match(TFunction(_)) && l.indexOf(x) >= 0) return x;
		return null;
	}

	static function inheritedAccessor(c:TClass, l:Array<TClassField>):Bool {
		var s = c.clSuper;
		while (s != null) {
			if (ownAccessor(s.cls, l, false) != null) return true;
			s = s.cls.clSuper;
		}
		return false;
	}

	// The extra JS accessors c needs, only if c defines one of the family's accessors. Each one calls c's kept method
	// or goes through `super`.
	function jsAccessors(c:TClass, fam:Properties.Family):Array<Member> {
		var isStatic = fam.statics;
		var halves = [for (getter in [true, false]) {
			var l = getter ? fam.getters : fam.setters;
			if (l.length == 0) continue;
			{getter: getter, own: ownAccessor(c, l, isStatic), inherited: !isStatic && inheritedAccessor(c, l)};
		}];
		var out:Array<Member> = [];
		if (!Lambda.exists(halves, h -> h.own != null && (!fam.keeps(h.getter) || !h.inherited))) return out;
		var ns = isStatic ? sns(c) : ins(c), name = fam.property.cfName;
		for (h in halves) {
			if (h.own != null && !fam.keeps(h.getter)) continue;
			if (h.own == null && !h.inherited) continue;
			var on = ex(h.own != null ? EThis : ESuper);
			var v = new Sym(SLocal, "v");
			v.type = fam.property.cfType;
			var body = if (h.getter)
				[st(SReturn(h.own != null ? ex(ECall(Lower.field(on, h.own.cfName, ns), [])) : Lower.field(on, name, ns)))]
			else
				[st(SExpr(h.own != null ? ex(ECall(Lower.field(on, h.own.cfName, ns), [ex(EId(v))])) : ex(EAssign("=", Lower.field(on, name, ns), ex(EId(v))))))];
			out.push(MMethod(fieldKey(name, ns), {params: h.getter ? [] : [v], rest: false, arrow: false, body: body, ret: h.getter ? fam.property.cfType : null}, isStatic, h.getter ? MkGet : MkSet));
		}
		return out;
	}
}
